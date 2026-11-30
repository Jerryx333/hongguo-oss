// SPDX-License-Identifier: GPL-3.0-only
// Explicit public-media smoke test. Never prints playback URLs, identities, cookies or keys.
import Foundation
import AVFoundation
import CoreVideo

private final class RouteTimings: @unchecked Sendable {
    private let lock = NSLock()
    private var seconds: [Int: TimeInterval] = [:]

    func record(_ route: Int, _ elapsed: TimeInterval?) {
        guard let elapsed else { return }
        lock.lock()
        seconds[route] = elapsed
        lock.unlock()
    }

    func elapsed(_ route: Int) -> TimeInterval {
        lock.lock()
        defer { lock.unlock() }
        return seconds[route, default: 0]
    }

    func report(count: Int) {
        lock.lock()
        defer { lock.unlock() }
        for route in 0..<count {
            if let elapsed = seconds[route] {
                print(String(format: "route=%d ttfb_ms=%.1f", route, elapsed * 1_000))
            } else {
                print("route=\(route) ttfb_ms=unavailable")
            }
        }
    }
}

private final class PlaybackRun: @unchecked Sendable {
    private let lock = NSLock()
    private var began = false
    private var reachedEnd = false
    private var waits = 0

    func didDecode() { lock.lock(); began = true; lock.unlock() }
    func didEnd() { lock.lock(); reachedEnd = true; lock.unlock() }
    func enteredWaiting() { lock.lock(); if began && !reachedEnd { waits += 1 }; lock.unlock() }
    func snapshot() -> (ended: Bool, waits: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (reachedEnd, waits)
    }
}

@main struct LiveProgressiveSmoke {
    static func main() async {
        var stage = "initializing"
        var playback: ProgressivePlayback?
        let cacheRoot = FileManager.default.temporaryDirectory.appendingPathComponent("hongguo-progressive-live-" + UUID().uuidString)
        defer { playback?.close(); try? FileManager.default.removeItem(at: cacheRoot) }
        do {
            guard CommandLine.arguments.contains("--live"), CommandLine.arguments.count >= 3 else { return }
            if CommandLine.arguments.contains("--prefer-hd") {
                let defaults = UserDefaults.standard
                var arguments = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
                arguments[VideoTrack.prefersHDKey] = true
                defaults.removeVolatileDomain(forName: UserDefaults.argumentDomain)
                defaults.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
            }
            let resources = URL(fileURLWithPath: CommandLine.arguments.last!, isDirectory: true)
            let api = DramaAPI(resourceDirectory: resources)
            stage = "track"
            let page = try await api.home(feed: "hot", offset: 0)
            guard let drama = page.dramas.first else { throw MediaError.unavailable }
            let detail = try await api.detail(drama: drama)
            if CommandLine.arguments.contains("--switches") {
                stage = "episode-switches"
                try await measureSwitches(detail: detail, api: api, cacheRoot: cacheRoot)
                return
            }
            guard let episode = detail.episodes.first else { throw MediaError.unavailable }
            let requested = CommandLine.arguments.first(where: { $0.hasPrefix("--episode=") })?.dropFirst("--episode=".count).description ?? episode.id
            let seriesID = detail.episodes.contains(where: { $0.id == requested }) ? detail.drama.id : nil
            let trackStarted = ProcessInfo.processInfo.systemUptime
            let track = try await api.track(episodeID: requested, seriesID: seriesID)
            print("playback_trace=\(await api.lastPlaybackTrace)")
            stage = "range-index"
            let started = ProcessInfo.processInfo.systemUptime
            let timings = RouteTimings()
            let routeCount = 1 + track.backupURLs.count
            defer { timings.report(count: routeCount) }
            print("episode=\(requested) definition=\(track.definition)")
            let source = try await ProgressiveSource.open(track: track, episodeID: requested,
                cache: ProgressiveCache(root: cacheRoot), routeTiming: { timings.record($0, $1) })
            playback = try await ProgressivePlayback.make(source: source)
            guard let playback else { throw MediaError.unavailable }
            let initial = await source.metrics()
            print("encrypted=\(track.encrypted) total_bytes=\(initial.length) index_network_bytes=\(initial.networkBytes)")
            stage = "decode"
            let fullSpeed = CommandLine.arguments.contains("--1x")
            let playbackResult = try await play(url: playback.url, fullSpeed: fullSpeed) { decoded in
                print(String(format: "first_frame_ms=%.1f track_to_frame_ms=%.1f", (decoded - started) * 1_000, (decoded - trackStarted) * 1_000))
                let firstFrame = await source.metrics()
                print("first_frame_network_bytes=\(firstFrame.networkBytes) fraction=\(Double(firstFrame.networkBytes) / Double(firstFrame.length))")
                print("first_frame_before_download=\(firstFrame.availableBytes < firstFrame.length)")
            }
            let decoded = playbackResult.firstFrame
            print("actual_1x_wait_count=\(playbackResult.waits) full_episode=\(fullSpeed)")
            guard !fullSpeed || playbackResult.waits == 0 else { throw MediaError.transport }
            stage = "continuous-download"
            let duration = playbackResult.duration
            guard duration.isFinite, duration > 0 else { throw MediaError.invalidMedia }
            let deadline = started + 120
            var timing = await source.downloadTiming()
            while timing.completedAt == nil, ProcessInfo.processInfo.systemUptime < deadline {
                try await Task.sleep(nanoseconds: 100_000_000)
                timing = await source.downloadTiming()
            }
            guard let completed = timing.completedAt else { throw MediaError.transport }
            var waits = 0
            var waitSeconds = 0.0
            for (index, time) in timing.readyAt.sorted(by: { $0.key < $1.key }) {
                let offset = index * ProgressiveCache.blockSize
                let expected = decoded + duration * Double(offset) / Double(initial.length) + waitSeconds
                if time > expected {
                    waits += 1
                    waitSeconds += time - expected
                }
            }
            print(String(format: "full_download_ms=%.1f simulated_1x_wait_count=%d simulated_1x_wait_ms=%.1f",
                         (completed - started) * 1_000, waits, waitSeconds * 1_000))
            playback.close()
            await source.close()
            print("PASS live progressive playback")
        } catch {
            print("FAIL progressive: stage=\(stage) kind=\(String(reflecting: type(of: error)))")
            exit(1)
        }
    }
    private static func measureSwitches(detail: DramaDetail, api: DramaAPI, cacheRoot: URL) async throws {
        guard detail.episodes.count >= 4 else { throw MediaError.unavailable }
        for warmed in [false, true] {
            let cache = ProgressiveCache(root: cacheRoot.appendingPathComponent(warmed ? "warm" : "cold"))
            // Establish the same starting episode in both passes before timing three subsequent selections.
            for (index, episode) in detail.episodes.prefix(4).enumerated() {
                let usePrefetch = warmed && index > 0
                let clock = ContinuousClock()
                let addressStart = clock.now
                let track = try await api.track(episodeID: episode.id, seriesID: detail.drama.id)
                let addressTime = addressStart.duration(to: clock.now)
                let deadline = track.prefetchDeadline()
                let timing = RouteTimings()
                let openStart = clock.now
                let source = try await ProgressiveSource.open(track: track, episodeID: episode.id, cache: cache,
                    prefetch: usePrefetch, bootstrapTiming: { timing.record(0, $0) }, indexTiming: { timing.record(1, $0) })
                let openTime = openStart.duration(to: clock.now)
                let prepared = await source.metrics()
                let switchStart = usePrefetch ? clock.now : addressStart
                do {
                    guard !usePrefetch || deadline > Date() else { throw MediaError.unavailable }
                    let playback = try await ProgressivePlayback.make(source: source)
                    defer { playback.close() }
                    if usePrefetch { await source.activate(readAhead: true, progress: { _, _ in }) }
                    let preparedPlayer = usePrefetch ? try await preroll(url: playback.url) : nil
                    let switchStart = usePrefetch ? clock.now : switchStart
                    let frameStart = clock.now
                    _ = try await play(url: playback.url, prepared: preparedPlayer)
                    let frame = clock.now
                    if index > 0 {
                        let route = timing.elapsed(0) * 1_000
                        let indexTime = timing.elapsed(1) * 1_000
                        let prefix = max(0, milliseconds(openTime) - route - indexTime)
                        print(String(format: "mode=%@ switch=%d track_ms=%.1f route_ms=%.1f index_ms=%.1f first_frame_ms=%.1f total_ms=%.1f prefetch_track_ms=%.1f prefetch_route_ms=%.1f prefetch_index_ms=%.1f prefetch_prefix_ms=%.1f prefetch_bytes=%d",
                            warmed ? "warm" : "cold", index, warmed ? 0 : milliseconds(addressTime), warmed ? 0 : route,
                            warmed ? 0 : indexTime, milliseconds(frameStart.duration(to: frame)),
                            milliseconds(switchStart.duration(to: frame)), warmed ? milliseconds(addressTime) : 0,
                            warmed ? route : 0, warmed ? indexTime : 0, warmed ? prefix : 0, warmed ? prepared.networkBytes : 0))
                    }
                } catch {
                    await source.close()
                    throw error
                }
                await source.close()
            }
        }
        print("PASS live episode switches")
    }

    @MainActor private static func preroll(url: URL) async throws -> AVPlayer {
        let player = AVPlayer(playerItem: AVPlayerItem(url: url))
        player.isMuted = true
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(15)
        while player.status != .readyToPlay {
            guard player.status != .failed, clock.now < deadline else { throw MediaError.unavailable }
            try await Task.sleep(for: .milliseconds(40))
        }
        player.preroll(atRate: 1) { _ in }
        while player.currentItem?.isPlaybackLikelyToKeepUp != true,
              player.currentItem?.isPlaybackBufferFull != true, clock.now < deadline {
            try await Task.sleep(for: .milliseconds(40))
        }
        player.cancelPendingPrerolls()
        return player
    }

    @MainActor private static func play(url: URL, fullSpeed: Bool = false, prepared: AVPlayer? = nil,
                                              didDecode: (TimeInterval) async -> Void = { _ in }) async throws
        -> (firstFrame: TimeInterval, duration: Double, waits: Int) {
        let player = prepared ?? AVPlayer(playerItem: AVPlayerItem(url: url))
        guard let item = player.currentItem else { throw MediaError.invalidMedia }
        player.isMuted = true
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        item.add(output)
        let start = ProcessInfo.processInfo.systemUptime
        var firstFrame: TimeInterval?
        let run = PlaybackRun()
        let end = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { _ in
            run.didEnd()
        }
        let status = player.observe(\.timeControlStatus, options: [.old, .new]) { _, change in
            if change.newValue == .waitingToPlayAtSpecifiedRate && change.oldValue != change.newValue {
                run.enteredWaiting()
            }
        }
        player.play()
        defer {
            status.invalidate()
            NotificationCenter.default.removeObserver(end)
            player.pause()
            player.replaceCurrentItem(with: nil)
        }
        while true {
            try await Task.sleep(for: .milliseconds(40))
            if item.status == .failed { throw MediaError.invalidMedia }
            let position = player.currentTime()
            let duration = item.duration.seconds
            let now = ProcessInfo.processInfo.systemUptime
            guard now - start < (firstFrame == nil ? 30 : max(60, duration + 30)) else { throw MediaError.transport }
            if firstFrame == nil, duration.isFinite, duration > 0,
               output.copyPixelBuffer(forItemTime: position, itemTimeForDisplay: nil) != nil {
                firstFrame = now
                run.didDecode()
                await didDecode(now)
            }
            if let firstFrame {
                let snapshot = run.snapshot()
                if !fullSpeed || snapshot.ended { return (firstFrame, duration, snapshot.waits) }
            }
        }
    }

    private static func milliseconds(_ duration: Duration) -> Double {
        let value = duration.components
        return Double(value.seconds) * 1_000 + Double(value.attoseconds) / 1e15
    }
}
