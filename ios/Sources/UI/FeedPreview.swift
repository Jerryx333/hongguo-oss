import Foundation
import AVFoundation
import Combine
import UIKit
import SwiftUI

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
    private var routeHost: String?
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

    func show(_ dramas: [Drama], at index: Int) {
        let drama = dramas[index]
        previousID = index > 0 ? dramas[index - 1].id : nil
        upcoming = Array(dramas.dropFirst(index + 1).prefix(3))
        let window = Set(upcoming.map(\.id) + [drama.id] + [previousID].compactMap { $0 })
        for id in Set(retained.keys).subtracting(window) { retained.removeValue(forKey: id)?.close() }
        for (id, entry) in retained where id != previousID && id != upcoming.first?.id && id != drama.id {
            entry.releasePlayer()
        }
        for id in Set(addressTasks.keys).subtracting(window) { addressTasks[id]?.cancel() }
        addresses = addresses.filter { window.contains($0.key) }
        skipped.formIntersection(window)
        if let dataID, !window.contains(dataID) { dataTask?.cancel() }
        if dramaID != drama.id {
            let oldID = dramaID
            let old = detach()
            if let oldID, oldID == previousID, let old, !old.ended,
               old.player?.currentItem?.status == .readyToPlay {
                old.prerolled = rendered
                retained[oldID] = old
            } else if let oldID, window.contains(oldID), let old, !failed {
                old.releasePlayer()
                retained[oldID] = old
            } else { old?.close() }
            foregroundReady = false
            foregroundLoading = false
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
        task = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(300))
                guard let self, self.ticket == token else { return }
                self.foregroundLoading = true
                let background = self.dataTask
                if self.dataID == drama.id {
                    await background?.value
                    try Task.checkCancellation()
                } else {
                    self.setForegroundReady(false)
                }
                var entry = self.retained.removeValue(forKey: drama.id)
                if let prepared = entry, prepared.local == nil,
                   let expiry = prepared.address.track.playbackExpiry, expiry <= Date() {
                    prepared.close()
                    entry = nil
                }
                let mode: String
                if let prepared = entry {
                    mode = prepared.prerolled && prepared.player?.currentItem?.status == .readyToPlay ? "prerolled" : "prefetched"
                } else {
                    mode = "cold"
                }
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
                self.install(entry, ticket: token, mode: mode)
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
            let detail = try await DramaAPI.shared.detail(drama: drama)
            guard let first = detail.episodes.first else { throw HGError.message("这部剧暂时没有可播放剧集") }
            try Task.checkCancellation()
            let track = try await DramaAPI.shared.track(episodeID: first.id, seriesID: detail.drama.id, preview: true)
            try Task.checkCancellation()
            guard track.playbackExpiry.map({ $0 > Date() }) ?? true else { throw MediaError.unavailable }
            return Address(detail: detail, episodeID: first.id, track: track, expires: track.prefetchDeadline())
        }
        addressTasks[id] = request
        Task { [weak self] in
            let result = await request.result
            guard let self, self.addressTasks[id] == request else { return }
            self.addressTasks[id] = nil
            if !request.isCancelled {
                switch result {
                case .success(let address): self.addresses[id] = address
                case .failure: self.skipped.insert(id)
                }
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
        let track = address.track.preferringRoute(routeHost)
        let source = try await ProgressiveSource.open(track: track, episodeID: address.episodeID,
            prefetch: preview, preferPrimary: routeHost != nil && track.url.host?.lowercased() == routeHost,
            retryPreferredUnavailable: true)
        if let host = await source.selectedRoute()?.host?.lowercased(), !Task.isCancelled { routeHost = host }
        if Task.isCancelled {
            await source.close()
            throw CancellationError()
        }
        if preview { await source.deferUncachedReads() }
        let stream = try await ProgressivePlayback.make(source: source)
        return Prepared(address: address, stream: stream)
    }

    private func pump() {
        guard dramaID != nil else { return }
        let addressLimit = foregroundLoading && addressTasks[dramaID ?? ""] == nil ? 1 : 2
        for drama in upcoming where addressTasks.count < addressLimit {
            if addresses[drama.id] == nil, retained[drama.id] == nil, addressTasks[drama.id] == nil, !skipped.contains(drama.id) {
                _ = startAddress(drama)
            }
        }
        guard dataTask == nil, !foregroundLoading, currentEntry == nil || foregroundReady else { return }
        let next = upcoming.first?.id
        if let next, let entry = retained[next], entry.player == nil, !entry.ended { warm(entry) }
        guard let drama = upcoming.first(where: { retained[$0.id] == nil && !skipped.contains($0.id) }),
              let address = addresses[drama.id] else { return }
        let id = drama.id
        if address.expires <= Date() {
            addresses[id] = nil
            if addressTasks[id] == nil, addressTasks.count < addressLimit { _ = startAddress(drama) }
            return
        }
        dataID = id
        dataTask = Task(priority: .utility) { [weak self] in
            guard let self else { return }
            defer { self.dataTask = nil; self.dataID = nil; self.pump() }
            do {
                let entry = try await self.prepare(address, preview: true)
                guard !Task.isCancelled else { entry.close(); return }
                self.retained[id] = entry
            } catch {
                if !Task.isCancelled { self.skipped.insert(id) }
            }
        }
    }

    private func warm(_ entry: Prepared) {
        let player = makePlayer(entry)
        entry.stream?.resume()
        player.isMuted = true
        entry.player = player
        entry.preroll = Task { [weak entry, weak player] in
            await prerollPlayer(rate: 1, player: { player }) { [weak entry, weak player] ready in
                Task { @MainActor in
                    if let player, entry?.player === player, ready { entry?.prerolled = true }
                }
            }
        }
    }

    private func makePlayer(_ entry: Prepared) -> AVPlayer {
        AVPlayer(playerItem: AVPlayerItem(url: entry.url))
    }

    private func install(_ entry: Prepared, ticket: UUID, mode: String) {
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        try? AVAudioSession.sharedInstance().setActive(true)
        if entry.player?.currentItem?.status == .failed { entry.releasePlayer() }
        let player = entry.player ?? makePlayer(entry)
        guard let item = player.currentItem else { return }
        entry.player = player
        player.isMuted = false
        player.automaticallyWaitsToMinimizeStalling = mode == "cold"
        observations.append(item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
            Task { @MainActor in
                guard let self, self.ticket == ticket, item.status == .failed else { return }
                self.failed = true
                self.stream?.pause()
                self.setForegroundReady(false)
            }
        })
        observations.append(player.observe(\.timeControlStatus, options: [.new]) { [weak self] _, change in
            let playbackStarted = change.newValue == .playing
            let observedAt = ProcessInfo.processInfo.systemUptime
            Task { @MainActor in
                guard let self, self.ticket == ticket else { return }
                if playbackStarted {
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
        if mode == "cold" { player.play() } else { player.playImmediately(atRate: 1) }
    }

    private func setForegroundReady(_ ready: Bool) {
        foregroundReady = ready
        if ready { pump() }
        else { dataTask?.cancel() }
    }

    func markRendered(_ player: AVPlayer) {
        guard self.player === player else { return }
        rendered = true
        if Self.probeEnabled, probeFrame == nil { probeFrame = ProcessInfo.processInfo.systemUptime }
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
        detach()?.close()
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
        for entry in retained.values { entry.close() }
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
