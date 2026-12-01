import Foundation
import AVFoundation
import Combine
import UIKit
import SwiftUI
import OSLog

private let feedLog = Logger(subsystem: "com.ooiua.hongguo.ios", category: "feed")

/// A light tap felt when long-press 2× starts, in the feed and the full player.
@MainActor enum Haptics {
    static func holdSpeedBegan() { let generator = UIImpactFeedbackGenerator(style: .medium); generator.prepare(); generator.impactOccurred() }
}

/// Shared by episode switching and the feed. The caller owns cancellation and the player.
@MainActor
func prerollPlayer(rate: Float, player getPlayer: () -> AVPlayer?,
                   completed: @escaping @Sendable (Bool) -> Void = { _ in }) async {
    for _ in 0..<100 {
        guard !Task.isCancelled else { return }
        if let player = getPlayer() {
            if player.status == .failed || player.currentItem?.status == .failed { return }
            if player.status == .readyToPlay {
                player.preroll(atRate: rate, completionHandler: completed)
                return
            }
        } else { return }
        try? await Task.sleep(for: .milliseconds(50))
    }
}

/// The feed owns a sliding window of sources and only gives players to the current and neighboring pages.

@MainActor
final class FeedPreview: ObservableObject {
    @Published private(set) var dramaID: String?
    @Published private(set) var player: AVPlayer?
    @Published private(set) var rendered = false
    @Published private(set) var buffering = false
    @Published private(set) var paused = false
    @Published private(set) var ended = false
    @Published private(set) var failed = false
    @Published private(set) var holding = false
    private(set) var detail: DramaDetail?
    private(set) var episodeOffset = 0
    var episode: Episode? { episode(at: episodeOffset) }
    var nextEpisode: Episode? { episode(at: episodeOffset + 1) }

    private func episode(at offset: Int) -> Episode? {
        guard let episodes = detail?.episodes, episodes.indices.contains(offset) else { return nil }
        return episodes[offset]
    }
    private struct Address {
        let detail: DramaDetail
        let episodeID: String
        let track: VideoTrack
        let expires: Date
        let detailTime: TimeInterval
        let addressTime: TimeInterval
    }

    @MainActor private final class Prepared {
        let address: Address
        let stream: ProgressivePlayback?
        let local: URL?
        let url: URL
        var player: AVPlayer?
        var preroll: Task<Void, Never>?
        var prerolled = false
        var ended = false
        var timing: ProgressiveSource.StartupTiming?

        init(address: Address, stream: ProgressivePlayback) {
            self.address = address
            self.stream = stream
            local = nil
            url = stream.url
        }

        init(address: Address, local: URL) {
            self.address = address
            stream = nil
            self.local = local
            url = local
        }

        func releasePlayer() {
            if player != nil {
                feedLog.info("player release episode=\(self.address.episodeID, privacy: .public)")
            }
            preroll?.cancel()
            preroll = nil
            player?.cancelPendingPrerolls()
            player?.pause()
            player?.replaceCurrentItem(with: nil)
            player = nil
            prerolled = false
        }

        func close() {
            releasePlayer()
            stream?.close()
            if let local { Task { await MediaPreparer.shared.unpin(local) } }
        }
    }

    private var task: Task<Void, Never>?
    private var nextTask: Task<Void, Never>?
    private var preparedNext: Prepared?
    private var nextPreparationFailed = false
    private var stall: (date: Date, started: TimeInterval, position: Double)?
    private var continuationStarted: (date: Date, started: TimeInterval, drama: String, episode: Int)?
    private var cacheTask: Task<Void, Never>?
    private var ticket = UUID()
    private var currentEntry: Prepared?
    private var previousID: String?
    private var upcoming: [Drama] = []
    private var retained: [String: Prepared] = [:]
    private var addresses: [String: Address] = [:]
    private var addressTasks: [String: Task<Address, Error>] = [:]
    private var skipped: Set<String> = []
    private var dataTask: Task<Void, Never>?
    private var dataID: String?
    private var retryWake: Task<Void, Never>?
    private var homeExit: Task<Void, Never>?
    private var priming = false
    private var suspended = false
    private var measurement: SwipeMeasurement?
    private var launchMeasurement: SwipeMeasurement?
    var onFirstFrame: ((String) -> Void)?
    var onFirstEpisode: ((String, String) -> Void)?

    func prefixCandidate(for id: String) -> (track: VideoTrack, episodeID: String)? {
        guard let address = retained[id]?.address ?? addresses[id],
              let expiry = address.track.playbackExpiry, expiry > Date() else { return nil }
        // A prepared progressive preview already writes its first four blocks through ProgressiveCache.
        if retained[id] != nil { return nil }
        return (address.track, address.episodeID)
    }
    private var dataRetries: [String: (failures: Int, nextAttemptAt: ContinuousClock.Instant)] = [:]

    func prime(_ dramas: [Drama], launch: SwipeMeasurement) {
        guard dramaID == nil, !dramas.isEmpty else {
            feedLog.info("prime skipped: current page selected or empty page")
            return
        }
        feedLog.info("prime count=\(dramas.count)")
        priming = true
        launchMeasurement = launch
        upcoming = Array(dramas.prefix(1))
        pump()
    }

    func suspend(releaseNeighbors: Bool = false) {
        feedLog.info("suspend releaseNeighbors=\(releaseNeighbors)")
        suspended = true
        stall = nil
        continuationStarted = nil
        setForegroundReady(false)
        retryWake?.cancel()
        retryWake = nil
        endHold()
        player?.pause()
        stream?.pause()
        if releaseNeighbors {
            dataTask?.cancel()
            for entry in retained.values { entry.releasePlayer() }
            preparedNext?.releasePlayer()
        }
    }

    func leaveHome() {
        suspend(releaseNeighbors: true)
        guard homeExit == nil else { return }
        homeExit = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(30)) }
            catch { return }
            self?.stop()
        }
    }

    func warmSwipeCandidates() {
        guard foregroundReady, !suspended else { return }
        let candidates = Array(upcoming.prefix(2)).map(\.id) + [previousID].compactMap { $0 }
        for id in candidates {
            guard let address = retained[id]?.address ?? addresses[id], address.expires > Date() else { continue }
            for url in [address.track.url] + address.track.backupURLs.prefix(2) { MediaConnections.warm(url) }
        }
    }

    func resume() {
        homeExit?.cancel()
        homeExit = nil
        guard suspended else { return }
        suspended = false
        if !paused, !ended { stream?.resume(); player?.play() }
        pump()
    }
    private var foregroundReady = false
    private var foregroundLoading = false
    private var foregroundDownloaded = false
    private var autoContinue = false
    private var lastForegroundMiss = 0.0
    private var observations: [NSKeyValueObservation] = []
    private var endObserver: NSObjectProtocol?
    private var timeObserver: Any?
    private var stream: ProgressivePlayback? { currentEntry?.stream }

    static let probeEnabled = ProcessInfo.processInfo.arguments.contains("--live")
        && ProcessInfo.processInfo.arguments.contains("--feed")
    @Published private var probeFrame: Double?
    @Published private var probePlaying: Double?
    @Published private var probeMode = "pending"
    var probe: String {
        "\(dramaID ?? "-") \(probeMode) \(probeFrame.map { String($0) } ?? "-") \(probePlaying.map { String($0) } ?? "-")"
    }

    var position: Double { player.map { max(0, $0.currentTime().seconds.isFinite ? $0.currentTime().seconds : 0) } ?? 0 }

    func show(_ dramas: [Drama], at index: Int, releasedAt: TimeInterval? = nil,
              autoContinue: Bool = false, advancingDrama: Bool = false) {
        priming = false
        self.autoContinue = autoContinue
        let drama = dramas[index]
        previousID = index > 0 ? dramas[index - 1].id : nil
        upcoming = Array(dramas.dropFirst(index + 1).prefix(5))
        let window = Set(upcoming.map(\.id) + [drama.id] + [previousID].compactMap { $0 })
        for id in Set(retained.keys).subtracting(window) {
            feedLog.info("retained release id=\(id, privacy: .public) reason=outside-window")
            retained.removeValue(forKey: id)?.close()
        }
        let playerWindow = Set(upcoming.prefix(2).map(\.id) + [drama.id] + [previousID].compactMap { $0 })
        for (id, entry) in retained where !playerWindow.contains(id) {
            entry.releasePlayer()
        }
        for id in Set(addressTasks.keys).subtracting(window) { addressTasks[id]?.cancel() }
        addresses = addresses.filter { window.contains($0.key) }
        skipped.formIntersection(window)
        dataRetries = dataRetries.filter { window.contains($0.key) }
        if let dataID, !window.contains(dataID) { dataTask?.cancel() }
        if dramaID != drama.id {
            let oldID = dramaID
            let old = detach(selecting: drama.id)
            if advancingDrama { beginContinuation(drama: drama, episode: 1) }
            measurement = releasedAt.map { SwipeMeasurement(kind: "推荐划动", started: $0) }
                ?? (index == 0 ? launchMeasurement : nil)
            launchMeasurement = nil
            if let oldID, oldID == previousID, let old, episodeOffset == 0, !old.ended,
               old.player?.currentItem?.status == .readyToPlay {
                old.prerolled = rendered
                feedLog.info("retained write id=\(oldID, privacy: .public) reason=previous-page")
                retained[oldID] = old
            } else if let oldID, window.contains(oldID), let old, episodeOffset == 0, !failed {
                old.releasePlayer()
                feedLog.info("retained write id=\(oldID, privacy: .public) reason=previous-page")
                retained[oldID] = old
            } else { old?.close() }
            foregroundReady = false
            foregroundLoading = true
            lastForegroundMiss = 0
            dramaID = drama.id
            episodeOffset = 0
            detail = nil
            rendered = false
            paused = false
            ended = false
            failed = false
            holding = false
            if Self.probeEnabled { probeFrame = nil; probePlaying = nil; probeMode = "pending" }
            play(drama)
        }
        if episodeOffset == 0, currentEntry == nil, addressTasks.count < 2, addresses[drama.id] == nil, retained[drama.id] == nil,
           addressTasks[drama.id] == nil, !skipped.contains(drama.id) { _ = startAddress(drama) }
        pump()
    }

    func playNextEpisode(_ drama: Drama) {
        guard dramaID == drama.id, ended, let nextEpisode else { return }
        // Keep the warmed source and its player alive across detaching the old item.
        let prepared = preparedNext
        preparedNext = nil
        detach()?.close()
        beginContinuation(drama: drama, episode: nextEpisode.index)
        episodeOffset += 1
        measurement = nil
        rendered = false
        paused = false
        ended = false
        lastForegroundMiss = 0
        play(drama, retry: true, preparedNext: prepared)
    }

    func play(_ drama: Drama) {
        play(drama, retry: true, preparedNext: nil)
    }

    private func play(_ drama: Drama, retry: Bool, preparedNext: Prepared? = nil) {
        if failed {
            detach()?.close()
            rendered = false
            paused = false
            holding = false
        }
        let token = UUID()
        ticket = token
        task?.cancel()
        failed = false
        let continuation: (DramaDetail, Episode)?
        if episodeOffset > 0, let detail, let episode { continuation = (detail, episode) }
        else { continuation = nil }
        let availableAtSelection = preparedNext != nil || (continuation == nil && retained[drama.id] != nil)
        foregroundLoading = true
        task = Task { [weak self] in
            var pendingNext = preparedNext
            defer { pendingNext?.close() }
            do {
                try Task.checkCancellation()
                guard let self, self.ticket == token else { return }
                if continuation == nil, self.addressTasks.count < 2, self.addresses[drama.id] == nil, self.retained[drama.id] == nil, self.addressTasks[drama.id] == nil {
                    _ = self.startAddress(drama)
                }
                let background = self.dataTask
                if self.dataID == drama.id {
                    await background?.value
                    try Task.checkCancellation()
                } else {
                    self.setForegroundReady(false)
                }
                var entry = continuation == nil ? self.retained.removeValue(forKey: drama.id) : pendingNext
                pendingNext = nil
                if entry != nil {
                    feedLog.info("retained release id=\(drama.id, privacy: .public) reason=selected")
                }
                if let prepared = entry, prepared.local == nil,
                   let expiry = prepared.address.track.playbackExpiry, expiry <= Date() {
                    feedLog.info("prepared discard id=\(drama.id, privacy: .public) reason=expired")
                    prepared.close()
                    entry = nil
                }
                let mode: String
                if let prepared = entry {
                    if prepared.prerolled && prepared.player?.currentItem?.status == .readyToPlay { mode = "prerolled" }
                    else { mode = availableAtSelection ? "prefetched" : "cold" }
                } else {
                    mode = "cold"
                }
                feedLog.info("show id=\(drama.id, privacy: .public) mode=\(mode, privacy: .public) retainedAtSelection=\(availableAtSelection)")
                let hadPreparedEntry = entry != nil
                if Self.probeEnabled { self.probeMode = mode }
                if entry == nil {
                    await background?.value
                    try Task.checkCancellation()
                    let address: Address
                    if let (detail, episode) = continuation {
                        address = try await Self.resolveAddress(detail: detail, episode: episode, detailTime: 0)
                    } else {
                        address = try await self.address(drama)
                    }
                    try Task.checkCancellation()
                    entry = try await self.prepare(address, preview: false)
                }
                guard let entry else { return }
                guard self.ticket == token, !Task.isCancelled else { entry.close(); return }
                if self.measurement?.isLaunch == true, entry.player == nil {
                    entry.player = self.makePlayer(entry)
                }
                self.currentEntry = entry
                self.measurement?.prepared(mode: mode, quality: entry.address.track.definition,
                    detail: entry.address.detailTime, address: entry.address.addressTime, media: entry.timing)
                entry.preroll?.cancel()
                entry.player?.cancelPendingPrerolls()
                if let stream = entry.stream {
                    await stream.activatePreview { [weak self] in
                        Task { @MainActor in
                            guard let self, self.ticket == token else { return }
                            self.lastForegroundMiss = ProcessInfo.processInfo.systemUptime
                            self.setForegroundReady(false)
                        }
                    }
                    guard self.ticket == token, !Task.isCancelled else { return }
                    self.cacheTask = Task(priority: .utility) { [weak self] in
                        do {
                            try await stream.source.waitUntilComplete()
                            guard !Task.isCancelled, let self, self.ticket == token else { return }
                            self.foregroundDownloaded = true
                            self.updateForegroundReadiness()
                            try await MediaPreparer.shared.storeCompleted(source: stream.source,
                                track: entry.address.track, episodeID: entry.address.episodeID)
                        } catch {}
                    }
                }
                entry.ended = false
                self.detail = entry.address.detail
                self.install(entry, ticket: token, prepared: hadPreparedEntry)
            } catch {
                guard let self, self.ticket == token, !Task.isCancelled else { return }
                self.foregroundLoading = false
                if continuation == nil { self.addresses[drama.id] = nil }
                self.pump()
                if retry, !(error is DramaAPI.PlaybackRefusal), !(error is PublicEpisodeSource.Failure) {
                    try? await Task.sleep(for: .seconds(2))
                    guard self.ticket == token, !Task.isCancelled else { return }
                    self.play(drama, retry: false)
                } else {
                    self.finishContinuation(reason: Self.isNetworkError(error) ? "网络错误" : "接下一集", action: "播放失败")
                    self.failed = true
                }
            }
        }
    }

    private func address(_ drama: Drama) async throws -> Address {
        if let address = addresses[drama.id], address.expires > Date() {
            return address
        }
        if let task = addressTasks[drama.id], !task.isCancelled { return try await task.value }
        // Reserve one address slot for the current page when a new page takes priority.
        let farthest = upcoming.reversed().first { addressTasks[$0.id] != nil }?.id
        let outsideWindow = addressTasks.keys.first { id in
            id != previousID && !upcoming.contains { $0.id == id }
        }
        if addressTasks.count >= 2, let id = outsideWindow ?? farthest ?? previousID, let task = addressTasks[id] {
            task.cancel()
            _ = await task.result
            try Task.checkCancellation()
            if addressTasks[id]?.isCancelled == true { addressTasks[id] = nil }
        }
        return try await startAddress(drama).value
    }

    private func startAddress(_ drama: Drama) -> Task<Address, Error> {
        let id = drama.id
        let request = Task<Address, Error> {
            let started = SwipeTiming.now
            let firstID = launchMeasurement != nil || measurement?.isLaunch == true ? drama.firstEpisodeID : nil
            async let speculative = Self.speculativeTrack(episodeID: firstID, seriesID: id)
            let detail = try await DramaAPI.shared.detail(drama: drama)
            let detailTime = SwipeTiming.now - started
            guard let first = detail.episodes.first else { throw HGError.message("这部剧暂时没有可播放剧集") }
            try Task.checkCancellation()
            if first.index == 1 { onFirstEpisode?(id, first.id) }
            if first.id == firstID, let (track, elapsed) = await speculative,
               track.playbackExpiry.map({ $0 > Date() }) ?? true {
                return Address(detail: detail, episodeID: first.id, track: track, expires: track.prefetchDeadline(),
                               detailTime: detailTime, addressTime: elapsed)
            }
            return try await Self.resolveAddress(detail: detail, episode: first, detailTime: detailTime)
        }
        addressTasks[id] = request
        Task { [weak self] in
            let result = await request.result
            guard let self, self.addressTasks[id] == request else { return }
            self.addressTasks[id] = nil
            if !request.isCancelled {
                switch result {
                case .success(let address):
                    self.addresses[id] = address
                    feedLog.info("address complete id=\(id, privacy: .public) detailMS=\(Int(address.detailTime * 1000)) addressMS=\(Int(address.addressTime * 1000))")
                case .failure:
                    feedLog.info("address failed id=\(id, privacy: .public)")
                    self.skipped.insert(id)
                }
            } else {
                feedLog.info("address cancelled id=\(id, privacy: .public)")
            }
            self.pump()
        }
        return request
    }

    private static func speculativeTrack(episodeID: String?, seriesID: String) async -> (VideoTrack, TimeInterval)? {
        guard let episodeID else { return nil }
        let started = SwipeTiming.now
        guard let track = try? await DramaAPI.shared.track(episodeID: episodeID, seriesID: seriesID, preview: true) else { return nil }
        return (track, SwipeTiming.now - started)
    }

    private static func resolveAddress(detail: DramaDetail, episode: Episode, detailTime: TimeInterval) async throws -> Address {
        let started = SwipeTiming.now
        let track = try await DramaAPI.shared.track(episodeID: episode.id, seriesID: detail.drama.id, preview: true)
        try Task.checkCancellation()
        guard track.playbackExpiry.map({ $0 > Date() }) ?? true else { throw MediaError.unavailable }
        return Address(detail: detail, episodeID: episode.id, track: track, expires: track.prefetchDeadline(),
            detailTime: detailTime, addressTime: SwipeTiming.now - started)
    }

    private func prepare(_ address: Address, preview: Bool, episodePrefix: Bool = false) async throws -> Prepared {
        if let url = try await MediaPreparer.shared.cachedPlayback(track: address.track, episodeID: address.episodeID) {
            try Task.checkCancellation()
            await MediaPreparer.shared.pin(url)
            return Prepared(address: address, local: url)
        }
        let source = try await ProgressiveSource.open(track: address.track, episodeID: address.episodeID,
            prefetch: preview, prefetchPrefix: !episodePrefix, retryPreferredUnavailable: true, useRememberedRoute: true)
        do {
            if episodePrefix { try await source.prefetchEpisodePrefix() }
            try Task.checkCancellation()
        } catch {
            await source.close()
            throw error
        }
        if preview { await source.deferUncachedReads() }
        let stream = try await ProgressivePlayback.make(source: source)
        let entry = Prepared(address: address, stream: stream)
        entry.timing = await source.startupTiming
        return entry
    }

    private func pump() {
        retryWake?.cancel()
        retryWake = nil
        guard !suspended, dramaID != nil || priming else {
            feedLog.debug("pump skipped suspended=\(self.suspended) priming=\(self.priming)")
            return
        }
        if measurement?.isLaunch == true, !rendered { return }
        guard !foregroundLoading, priming || foregroundReady else { return }
        if let entry = preparedNext, entry.local == nil, entry.address.expires <= Date() {
            entry.close()
            preparedNext = nil
        }
        if !ended, autoContinue, let detail, let nextEpisode, preparedNext == nil, !nextPreparationFailed {
            if dataTask == nil, nextTask == nil { prepareNext(detail, episode: nextEpisode) }
            return
        }
        if let entry = preparedNext, entry.player == nil { warm(entry) }
        let addressLimit = 2
        for drama in upcoming where addressTasks.count < addressLimit {
            if addresses[drama.id] == nil, retained[drama.id] == nil, addressTasks[drama.id] == nil, !skipped.contains(drama.id) {
                _ = startAddress(drama)
            }
        }
        if !priming {
            for drama in upcoming.prefix(2) {
                if let entry = retained[drama.id], entry.player == nil, !entry.ended { warm(entry) }
            }
        }
        guard dataTask == nil, nextTask == nil else { return }
        let now = ContinuousClock.now
        var nextWake: ContinuousClock.Instant?
        var candidate: (String, Address)?
        for drama in (priming ? Array(upcoming.prefix(1)) : upcoming) {
            let id = drama.id
            if retained[id] != nil {
                feedLog.debug("pump skipped id=\(id, privacy: .public) reason=retained")
                continue
            }
            if skipped.contains(id) {
                feedLog.debug("pump skipped id=\(id, privacy: .public) reason=failed")
                continue
            }
            if let next = dataRetries[id]?.nextAttemptAt, next > now {
                feedLog.debug("pump skipped id=\(id, privacy: .public) reason=backoff")
                nextWake = min(nextWake ?? next, next)
                continue
            }
            // Address lookups overlap, but a farther page must not take the
            // single data slot while the nearest eligible page resolves.
            guard let address = addresses[id] else {
                feedLog.debug("pump waiting id=\(id, privacy: .public) reason=address")
                break
            }
            if address.expires <= Date() {
                feedLog.debug("pump waiting id=\(id, privacy: .public) reason=expired-address")
                addresses[id] = nil
                if addressTasks[id] == nil, addressTasks.count < addressLimit { _ = startAddress(drama) }
                break
            }
            candidate = (id, address)
            break
        }
        guard let (id, address) = candidate else {
            if let nextWake {
                retryWake = Task { [weak self] in
                    do { try await Task.sleep(until: nextWake, clock: .continuous) }
                    catch { return }
                    self?.pump()
                }
            }
            return
        }
        feedLog.info("pump selected id=\(id, privacy: .public) priming=\(self.priming)")
        let isLaunch = priming
        dataID = id
        dataTask = Task(priority: .utility) { [weak self] in
            guard let self else { return }
            defer {
                self.dataTask = nil
                self.dataID = nil
                self.pump()
            }
            do {
                try Task.checkCancellation()
                feedLog.info("prefetch start id=\(id, privacy: .public)")
                if self.upcoming.prefix(2).contains(where: { $0.id == id }) {
                    MediaConnections.warm(address.track.url)
                }
                let entry = try await self.prepare(address, preview: true)
                guard !Task.isCancelled else { entry.close(); throw CancellationError() }
                feedLog.info("prefetch complete id=\(id, privacy: .public)")
                feedLog.info("retained write id=\(id, privacy: .public) reason=prefetch")
                self.retained[id] = entry
                if isLaunch, !self.suspended { self.warm(entry) }
                self.dataRetries[id] = nil
            } catch {
                if Task.isCancelled {
                    feedLog.info("prefetch cancelled id=\(id, privacy: .public)")
                    return
                }
                let reason = (error as? MediaError).map { String(describing: $0) } ?? "other"
                feedLog.info("prefetch failed id=\(id, privacy: .public) reason=\(reason, privacy: .public)")
                if let media = error as? MediaError, [.transport, .temporaryCDNFailure].contains(media) {
                    let failures = (self.dataRetries[id]?.failures ?? 0) + 1
                    if failures <= 3 {
                        self.dataRetries[id] = (failures, ContinuousClock.now + .seconds(1 << (failures - 1)))
                        return
                    }
                }
                self.skipped.insert(id)
            }
        }
    }

    private func prepareNext(_ detail: DramaDetail, episode: Episode) {
        let token = ticket
        nextTask = Task(priority: .utility) { [weak self] in
            guard let self else { return }
            defer {
                if self.ticket == token {
                    self.nextTask = nil
                    self.pump()
                }
            }
            do {
                let address = try await Self.resolveAddress(detail: detail, episode: episode, detailTime: 0)
                try Task.checkCancellation()
                let entry = try await self.prepare(address, preview: true, episodePrefix: true)
                guard !Task.isCancelled, self.ticket == token else { entry.close(); return }
                self.preparedNext = entry
                self.warm(entry)
            } catch {
                if !Task.isCancelled, self.ticket == token { self.nextPreparationFailed = true }
            }
        }
    }

    private func warm(_ entry: Prepared) {
        let player = makePlayer(entry)
        entry.stream?.resume()
        player.isMuted = true
        entry.player = player
        let episodeID = entry.address.episodeID
        feedLog.info("player prebuild episode=\(episodeID, privacy: .public)")
        entry.preroll = Task { [weak entry, weak player] in
            await prerollPlayer(rate: 1, player: { player }) { [weak entry, weak player] ready in
                Task { @MainActor in
                    guard let player, entry?.player === player else { return }
                    feedLog.info("player preroll episode=\(episodeID, privacy: .public) ready=\(ready)")
                    if ready { entry?.prerolled = true }
                }
            }
        }
    }

    private func makePlayer(_ entry: Prepared) -> AVPlayer {
        AVPlayer(playerItem: AVPlayerItem(url: entry.url))
    }

    private func install(_ entry: Prepared, ticket: UUID, prepared: Bool) {
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        try? AVAudioSession.sharedInstance().setActive(true)
        if entry.player?.currentItem?.status == .failed { entry.releasePlayer() }
        let player = entry.player ?? makePlayer(entry)
        guard let item = player.currentItem else { return }
        entry.player = player
        player.isMuted = false
        player.automaticallyWaitsToMinimizeStalling = !prepared
        observations.append(item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
            Task { @MainActor in
                guard let self, self.ticket == ticket, item.status == .failed else { return }
                let failedReadAt = await self.stream?.source.lastNetworkReadFailure
                guard self.ticket == ticket else { return }
                let network = Self.isNetworkError(item.error) || failedReadAt.map {
                    ProcessInfo.processInfo.systemUptime - $0 < 5
                } == true
                self.finishStall(reason: network ? "网络错误" : "缓冲空", action: "播放失败")
                self.finishContinuation(reason: network ? "网络错误" : "接下一集", action: "播放失败")
                self.failed = true
                self.stream?.pause()
                self.setForegroundReady(false)
            }
        })
        observations.append(player.observe(\.timeControlStatus, options: [.initial, .old, .new]) { [weak self] player, change in
            let status = change.newValue
            let observedAt = ProcessInfo.processInfo.systemUptime
            Task { @MainActor in
                guard let self, self.ticket == ticket else { return }
                let waiting = player.timeControlStatus == .waitingToPlayAtSpecifiedRate
                if self.buffering != waiting { self.buffering = waiting }
                if status == .waitingToPlayAtSpecifiedRate, self.rendered, !self.paused, !self.suspended, !self.ended {
                    if self.stall == nil, self.continuationStarted == nil {
                        self.stall = (Date(), observedAt, self.position)
                    }
                } else if status == .playing {
                    self.finishStall(reason: "缓冲空", action: "恢复播放", at: observedAt)
                    if self.rendered { self.finishContinuation(at: observedAt) }
                    self.measurement?.playing(at: observedAt)
                    if Self.probeEnabled, self.probePlaying == nil { self.probePlaying = observedAt }
                }
                self.updateForegroundReadiness()
            }
        })
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.25, preferredTimescale: 600), queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.ticket == ticket else { return }
                self.updateForegroundReadiness()
            }
        }
        endObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.ticket == ticket else { return }
                self.endHold()
                self.ended = true
                self.currentEntry?.ended = true
                self.paused = true
                self.stream?.pause()
                self.updateForegroundReadiness()
            }
        }
        self.player = player
        foregroundLoading = false
        if suspended { stream?.pause() }
        else if prepared || measurement?.isLaunch == true { player.playImmediately(atRate: 1) }
        else { player.play() }
    }

    private func updateForegroundReadiness() {
        let now = position
        let ahead = player?.currentItem?.loadedTimeRanges.map(\.timeRangeValue)
            .filter { $0.start.seconds <= now && now <= CMTimeRangeGetEnd($0).seconds }
            .map { CMTimeRangeGetEnd($0).seconds - now }.max() ?? 0
        let complete = foregroundDownloaded || currentEntry?.local != nil
        let recovered = ProcessInfo.processInfo.systemUptime - lastForegroundMiss >= 0.5
        setForegroundReady(rendered && !suspended && !failed
            && (complete || (!paused && player?.timeControlStatus == .playing && ahead >= 10 && recovered)))
    }

    private func setForegroundReady(_ ready: Bool, selecting: String? = nil) {
        if foregroundReady != ready {
            foregroundReady = ready
            let neighbors = Array(retained.values) + [preparedNext].compactMap { $0 }
            for entry in neighbors where entry.player != nil {
                if ready { entry.stream?.resume() } else { entry.stream?.pause() }
            }
        }
        if ready { pump() }
        else {
            nextTask?.cancel()
            let foregroundID = selecting ?? dramaID
            if dataID != foregroundID { dataTask?.cancel() }
            for (id, request) in addressTasks where id != foregroundID { request.cancel() }
        }
    }

    private func beginContinuation(drama: Drama, episode: Int) {
        continuationStarted = (Date(), ProcessInfo.processInfo.systemUptime, drama.title, episode)
    }

    private func finishContinuation(reason: String = "接下一集", action: String = "恢复播放",
                                    at time: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard let start = continuationStarted else { return }
        continuationStarted = nil
        let duration = max(0, time - start.started)
        // Fast handoffs do not reach the feed's delayed loading indicator.
        guard duration >= DelayedLoading<EmptyView>.delay || action == "播放失败" else { return }
        PlaybackDiagnostics.append(PlaybackStall(time: start.date, drama: start.drama,
            episode: "第\(episode?.index ?? start.episode)集", position: 0, reason: reason,
            duration: duration, action: action, source: "推荐流"))
    }

    private func finishStall(reason: String, action: String,
                             at time: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard let start = stall else { return }
        stall = nil
        recordStall(date: start.date, position: start.position, duration: max(0, time - start.started),
                    reason: reason, action: action)
    }

    private func recordStall(date: Date, position: Double, duration: TimeInterval, reason: String, action: String) {
        guard let detail, let episode else { return }
        PlaybackDiagnostics.append(PlaybackStall(time: date, drama: detail.drama.title,
            episode: "第\(episode.index)集", position: position, reason: reason, duration: duration,
            action: action, source: "推荐流"))
    }

    private static func isNetworkError(_ error: Error?) -> Bool {
        if let media = error as? MediaError { return media == .transport || media == .temporaryCDNFailure }
        guard let error = error as NSError? else { return false }
        if error.domain == NSURLErrorDomain { return true }
        return isNetworkError(error.userInfo[NSUnderlyingErrorKey] as? Error)
    }

    func markRendered(_ player: AVPlayer, at time: TimeInterval) {
        guard self.player === player else { return }
        let firstFrame = !rendered
        rendered = true
        measurement?.frame(at: time)
        if player.timeControlStatus == .playing {
            measurement?.playing()
            finishContinuation()
        }
        if firstFrame { updateForegroundReadiness() }
        if firstFrame, let dramaID { onFirstFrame?(dramaID) }
        if Self.probeEnabled, probeFrame == nil { probeFrame = time }
    }

    /// Long-press anywhere on the picture: 2× while held, back to normal on release. Paused or ended previews ignore it.
    func beginHold() {
        guard let player, rendered, !paused, !ended, !holding else { return }
        holding = true; player.rate = 2
        Haptics.holdSpeedBegan()
    }

    func endHold() {
        guard holding else { return }
        holding = false
        if !paused, let player { player.rate = 1 }
    }

    func toggle() {
        endHold()
        guard let player, !ended else { return }
        if paused { stream?.resume(); player.play() } else { player.pause(); stream?.pause() }
        paused.toggle()
        if paused { stall = nil; continuationStarted = nil }
        updateForegroundReadiness()
    }

    private func detach(selecting: String? = nil) -> Prepared? {
        setForegroundReady(false, selecting: selecting)
        nextTask?.cancel()
        nextTask = nil
        preparedNext?.close()
        preparedNext = nil
        nextPreparationFailed = false
        foregroundDownloaded = false
        continuationStarted = nil
        stall = nil
        cacheTask?.cancel()
        cacheTask = nil
        task?.cancel()
        task = nil
        ticket = UUID()
        observations.removeAll()
        buffering = false
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = nil
        if let player, let timeObserver { player.removeTimeObserver(timeObserver) }
        timeObserver = nil
        player?.pause()
        stream?.parkForPreview()
        player = nil
        let old = currentEntry
        currentEntry = nil
        return old
    }

    func stop() {
        homeExit?.cancel()
        homeExit = nil
        retryWake?.cancel()
        retryWake = nil
        detach()?.close()
        measurement = nil
        launchMeasurement = nil
        priming = false
        suspended = false
        dramaID = nil
        episodeOffset = 0
        detail = nil
        rendered = false
        paused = false
        ended = false
        failed = false
        holding = false
        foregroundReady = false
        foregroundLoading = false
        upcoming = []
        dataTask?.cancel()
        for request in addressTasks.values { request.cancel() }
        addresses.removeAll()
        skipped.removeAll()
        dataRetries.removeAll()
        for (id, entry) in retained {
            feedLog.info("retained release id=\(id, privacy: .public) reason=stop")
            entry.close()
        }
        retained.removeAll()
    }

}

/// Tap and long-press for a feed page. No pan recognizer: vertical paging stays with the scroll view, and a
/// finger that moves before the hold fires lets the scroll view take over.
struct FeedGestureView: UIViewRepresentable {
    let tap: () -> Void
    let holdBegan: () -> Void
    let holdEnded: () -> Void
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIView(context: Context) -> UIView {
        let view = UIView(); view.backgroundColor = .clear
        let hold = UILongPressGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.hold(_:)))
        hold.minimumPressDuration = 0.35; hold.allowableMovement = 18
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.tapped)); tap.require(toFail: hold)
        view.addGestureRecognizer(hold); view.addGestureRecognizer(tap)
        return view
    }
    func updateUIView(_ uiView: UIView, context: Context) { context.coordinator.parent = self }
    static func dismantleUIView(_ uiView: UIView, coordinator: Coordinator) { coordinator.parent.holdEnded() }
    @MainActor final class Coordinator: NSObject {
        var parent: FeedGestureView
        init(_ parent: FeedGestureView) { self.parent = parent }
        @objc func tapped() { parent.tap() }
        @objc func hold(_ gesture: UILongPressGestureRecognizer) {
            if gesture.state == .began { parent.holdBegan() }
            if [.ended, .cancelled, .failed].contains(gesture.state) { parent.holdEnded() }
        }
    }
}


/// Observe the paging scroll view's own pan without installing a competing recognizer.
struct FeedPanObserver: UIViewRepresentable {
    var stateChanged: (UIGestureRecognizer.State) -> Void

    func makeUIView(context: Context) -> Probe {
        let view = Probe()
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ view: Probe, context: Context) {
        view.stateChanged = stateChanged
        view.attach()
    }

    static func dismantleUIView(_ view: Probe, coordinator: ()) { view.detach() }

    final class Probe: UIView {
        var stateChanged: ((UIGestureRecognizer.State) -> Void)?
        private weak var pan: UIPanGestureRecognizer?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil { attach() } else { detach() }
        }

        func attach() {
            var parent = superview
            while let view = parent {
                if let scroll = view as? UIScrollView {
                    let recognizer = scroll.panGestureRecognizer
                    if pan !== recognizer {
                        detach()
                        recognizer.addTarget(self, action: #selector(panChanged(_:)))
                        pan = recognizer
                    }
                    return
                }
                parent = view.superview
            }
        }

        func detach() {
            pan?.removeTarget(self, action: #selector(panChanged(_:)))
            pan = nil
        }

        @objc private func panChanged(_ pan: UIPanGestureRecognizer) {
            switch pan.state {
            case .began, .ended, .cancelled, .failed: stateChanged?(pan.state)
            default: break
            }
        }
    }
}
