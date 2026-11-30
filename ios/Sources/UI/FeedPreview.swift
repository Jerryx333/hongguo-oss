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
    private var dataRetries: [String: (failures: Int, nextAttemptAt: ContinuousClock.Instant)] = [:]

    func prime(_ dramas: [Drama]) {
        guard dramaID == nil, !suspended else {
            feedLog.info("prime skipped: current page selected or suspended")
            return
        }
        feedLog.info("prime count=\(dramas.count)")
        priming = true
        upcoming = Array(dramas.prefix(5))
        pump()
    }

    func suspend(releaseNeighbors: Bool = false) {
        feedLog.info("suspend releaseNeighbors=\(releaseNeighbors)")
        suspended = true
        retryWake?.cancel()
        retryWake = nil
        endHold()
        player?.pause()
        stream?.pause()
        if releaseNeighbors {
            dataTask?.cancel()
            for entry in retained.values { entry.releasePlayer() }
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

    func show(_ dramas: [Drama], at index: Int, releasedAt: TimeInterval? = nil) {
        priming = false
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
            let old = detach()
            measurement = releasedAt.map { SwipeMeasurement(kind: "推荐划动", started: $0) }
            if let oldID, oldID == previousID, let old, !old.ended,
               old.player?.currentItem?.status == .readyToPlay {
                old.prerolled = rendered
                feedLog.info("retained write id=\(oldID, privacy: .public) reason=previous-page")
                retained[oldID] = old
            } else if let oldID, window.contains(oldID), let old, !failed {
                old.releasePlayer()
                feedLog.info("retained write id=\(oldID, privacy: .public) reason=previous-page")
                retained[oldID] = old
            } else { old?.close() }
            foregroundReady = false
            foregroundLoading = true
            lastForegroundMiss = 0
            dramaID = drama.id
            detail = nil
            rendered = false
            paused = false
            ended = false
            failed = false
            holding = false
            if Self.probeEnabled { probeFrame = nil; probePlaying = nil; probeMode = "pending" }
            play(drama)
        }
        if currentEntry == nil, addressTasks.count < 2, addresses[drama.id] == nil, retained[drama.id] == nil,
           addressTasks[drama.id] == nil, !skipped.contains(drama.id) { _ = startAddress(drama) }
        pump()
    }

    func play(_ drama: Drama, retry: Bool = true) {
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
        let availableAtSelection = retained[drama.id] != nil
        task = Task { [weak self] in
            do {
                try Task.checkCancellation()
                guard let self, self.ticket == token else { return }
                self.foregroundLoading = true
                if self.addressTasks.count < 2, self.addresses[drama.id] == nil && self.addressTasks[drama.id] == nil {
                    _ = self.startAddress(drama)
                }
                let background = self.dataTask
                if self.dataID == drama.id {
                    await background?.value
                    try Task.checkCancellation()
                } else {
                    self.setForegroundReady(false)
                }
                var entry = self.retained.removeValue(forKey: drama.id)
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
                    let address = try await self.address(drama)
                    try Task.checkCancellation()
                    entry = try await self.prepare(address, preview: false)
                }
                guard let entry else { return }
                guard self.ticket == token, !Task.isCancelled else { entry.close(); return }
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
                    self.cacheTask = Task(priority: .utility) {
                        try? await stream.cacheCompleted(track: entry.address.track, episodeID: entry.address.episodeID)
                    }
                }
                entry.ended = false
                self.detail = entry.address.detail
                self.install(entry, ticket: token, prepared: hadPreparedEntry)
            } catch {
                guard let self, self.ticket == token, !Task.isCancelled else { return }
                self.foregroundLoading = false
                self.addresses[drama.id] = nil
                self.pump()
                if retry, !(error is DramaAPI.PlaybackRefusal), !(error is PublicEpisodeSource.Failure) {
                    try? await Task.sleep(for: .seconds(2))
                    guard self.ticket == token, !Task.isCancelled else { return }
                    self.play(drama, retry: false)
                } else {
                    self.failed = true
                }
            }
        }
    }

    private func address(_ drama: Drama) async throws -> Address {
        if let address = addresses[drama.id], address.expires > Date() {
            return address
        }
        if let task = addressTasks[drama.id] { return try await task.value }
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
            let detail = try await DramaAPI.shared.detail(drama: drama)
            let addressedAt = SwipeTiming.now
            guard let first = detail.episodes.first else { throw HGError.message("这部剧暂时没有可播放剧集") }
            try Task.checkCancellation()
            let track = try await DramaAPI.shared.track(episodeID: first.id, seriesID: detail.drama.id, preview: true)
            try Task.checkCancellation()
            guard track.playbackExpiry.map({ $0 > Date() }) ?? true else { throw MediaError.unavailable }
            return Address(detail: detail, episodeID: first.id, track: track, expires: track.prefetchDeadline(),
                detailTime: addressedAt - started, addressTime: SwipeTiming.now - addressedAt)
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

    private func prepare(_ address: Address, preview: Bool) async throws -> Prepared {
        if let url = try await MediaPreparer.shared.cachedPlayback(track: address.track, episodeID: address.episodeID) {
            try Task.checkCancellation()
            await MediaPreparer.shared.pin(url)
            return Prepared(address: address, local: url)
        }
        let source = try await ProgressiveSource.open(track: address.track, episodeID: address.episodeID,
            prefetch: preview, retryPreferredUnavailable: true, useRememberedRoute: true)
        if Task.isCancelled {
            await source.close()
            throw CancellationError()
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
        let addressLimit = foregroundLoading && addressTasks[dramaID ?? ""] == nil ? 1 : 2
        for drama in upcoming where addressTasks.count < addressLimit {
            if addresses[drama.id] == nil, retained[drama.id] == nil, addressTasks[drama.id] == nil, !skipped.contains(drama.id) {
                _ = startAddress(drama)
            }
        }
        guard !foregroundLoading, currentEntry == nil || foregroundReady else {
            feedLog.debug("pump skipped reason=foreground loading=\(self.foregroundLoading)")
            return
        }
        if !priming {
            for drama in upcoming.prefix(2) {
                if let entry = retained[drama.id], entry.player == nil, !entry.ended { warm(entry) }
            }
        }
        guard dataTask == nil else {
            feedLog.debug("pump skipped reason=data-in-flight")
            return
        }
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
                self.failed = true
                self.stream?.pause()
                self.setForegroundReady(false)
            }
        })
        observations.append(player.observe(\.timeControlStatus, options: [.initial, .old, .new]) { [weak self] player, change in
            let isInitial = change.oldValue == nil
            let playbackStarted = change.newValue == .playing
            let observedAt = ProcessInfo.processInfo.systemUptime
            Task { @MainActor in
                guard let self, self.ticket == ticket else { return }
                let waiting = player.timeControlStatus == .waitingToPlayAtSpecifiedRate
                if self.buffering != waiting { self.buffering = waiting }
                guard !isInitial else { return }
                if playbackStarted {
                    self.measurement?.playing(at: observedAt)
                    if Self.probeEnabled, self.probePlaying == nil { self.probePlaying = observedAt }
                } else { self.setForegroundReady(false) }
            }
        })
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.25, preferredTimescale: 600), queue: .main) { [weak self, weak player] _ in
            MainActor.assumeIsolated {
                guard let self, let player, self.ticket == ticket else { return }
                let now = self.position
                let duration = item.duration.seconds
                let neededUntil = duration.isFinite ? min(now + 1, duration) : now + 1
                let ahead = item.loadedTimeRanges.map(\.timeRangeValue).contains {
                    $0.start.seconds <= now && CMTimeRangeGetEnd($0).seconds >= neededUntil
                }
                let recovered = ProcessInfo.processInfo.systemUptime - self.lastForegroundMiss >= 0.5
                self.setForegroundReady(self.rendered && player.timeControlStatus == .playing
                    && (entry.local != nil || (ahead && recovered)))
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
                self.setForegroundReady(true)
            }
        }
        self.player = player
        foregroundLoading = false
        if suspended { stream?.pause() }
        else if prepared { player.playImmediately(atRate: 1) }
        else { player.play() }
    }

    private func setForegroundReady(_ ready: Bool) {
        foregroundReady = ready
        if ready { pump() }
        else { dataTask?.cancel() }
    }

    func markRendered(_ player: AVPlayer, at time: TimeInterval) {
        guard self.player === player else { return }
        rendered = true
        measurement?.frame(at: time)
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
        if paused { setForegroundReady(true) }
    }

    private func detach() -> Prepared? {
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
        priming = false
        suspended = false
        dramaID = nil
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
