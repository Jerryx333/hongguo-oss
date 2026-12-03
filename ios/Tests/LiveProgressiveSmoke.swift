// SPDX-License-Identifier: GPL-3.0-only
// Explicit public-media smoke test. Never prints playback URLs, identities, cookies or keys.
#if os(iOS)
import XCTest

@MainActor
final class LiveProgressiveSmoke: XCTestCase {
    func testFeed() throws {
        continueAfterFailure = false
        guard ProcessInfo.processInfo.environment["HONGGUO_LIVE_FEED"] == "1" else {
            throw XCTSkip("通过 scripts/test-progressive-live.sh --live --feed 显式启动")
        }
        let app = XCUIApplication(bundleIdentifier: "com.ooiua.hongguo.ios")
        app.launchArguments = ["--live", "--feed", "-theme", "immersive", "-hasChosenTheme", "YES",
                               "-updates.checkOnLaunch", "NO"]
        for dwell in [3.0, 1.0] {
            let launchedAt = ProcessInfo.processInfo.systemUptime
            app.launch()
            let feed = app.scrollViews["immersive_feed"]
            let probe = app.staticTexts["feed.probe"]
            guard probe.waitForExistence(timeout: 40) else {
                failFeed(app, "等待 feed.probe 超时（停留 \(dwell) 秒组）")
                return
            }
            var previousID = "-"
            for index in 0..<10 {
                let start = index == 0 ? launchedAt : ProcessInfo.processInfo.systemUptime
                if index > 0 {
                    if feed.exists {
                        feed.swipeUp(velocity: .fast)
                    } else {
                        let window = app.windows.firstMatch
                        guard window.exists else {
                            failFeed(app, "第 \(index + 1) 页找不到可上划的窗口（停留 \(dwell) 秒组）")
                            return
                        }
                        window.swipeUp(velocity: .fast)
                    }
                }
                let departedID = previousID
                let page = NSPredicate { _, _ in
                    guard probe.exists else { return false }
                    let fields = probe.label.split(separator: " ")
                    return fields.count == 4 && fields[0] != "-" && fields[0] != departedID
                }
                guard XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: page, object: nil)], timeout: 15) == .completed else {
                    failFeed(app, "等待第 \(index + 1) 页切换超时（停留 \(dwell) 秒组）")
                    return
                }
                Thread.sleep(forTimeInterval: dwell)
                let fields = probe.exists ? probe.label.split(separator: " ").map(String.init) : []
                guard fields.count == 4, ["prerolled", "prefetched", "cold", "pending"].contains(fields[1]) else {
                    failFeed(app, "第 \(index + 1) 页探针格式异常（停留 \(dwell) 秒组）")
                    return
                }
                previousID = fields[0]
                func milliseconds(_ field: String) -> String {
                    guard let time = Double(field) else { return "-" }
                    return String(Int(max(0, time - start) * 1000))
                }
                let mode = fields[1] == "pending" ? "cold" : fields[1]
                print("feed_dwell_s=\(dwell) page=\(index + 1) drama=\(fields[0]) mode=\(mode) first_frame_ms=\(milliseconds(fields[2])) playing_ms=\(milliseconds(fields[3]))")
            }
            app.terminate()
        }
    }

    private func failFeed(_ app: XCUIApplication, _ message: String) {
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "推荐流失败截图"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        let tree = XCTAttachment(string: app.debugDescription)
        tree.name = "推荐流失败元素树"
        tree.lifetime = .keepAlways
        add(tree)
        XCTFail(message)
    }

    func testSwitches() throws {
        continueAfterFailure = false
        let app = XCUIApplication(bundleIdentifier: "com.ooiua.hongguo.ios")
        guard ProcessInfo.processInfo.environment["HONGGUO_LIVE_SWITCHES"] == "1" else {
            throw XCTSkip("通过 scripts/test-progressive-live.sh --live --switches 显式启动")
        }
        var lateSwitchReusedPreparation = false
        for seconds in [2.0, 5.0, 10.0, 12.0] {
            app.launchArguments = ["--live", "--switches", "-theme", "warm", "-hasChosenTheme", "YES",
                                   "-updates.checkOnLaunch", "NO", "-preloadNext", "YES", "-speed", "1",
                                   "-playback.prefersHD", "NO"]
            app.launch()
            let play = app.buttons["立即播放"].firstMatch
            XCTAssertTrue(play.waitForExistence(timeout: 40))
            play.tap()
            let position = app.staticTexts["switch.position"]
            let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                let fields = position.label.split(separator: " ")
                guard fields.count == 2, fields[0] == "1", let elapsed = Double(fields[1]) else { return false }
                return elapsed >= seconds
            }, object: nil)
            XCTAssertTrue(position.waitForExistence(timeout: 40))
            XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 45), .completed)
            let before = position.label
            let drama = app.buttons["player.dramaTitle"].label
            app.buttons["下一集"].tap()
            let second = NSPredicate(format: "label BEGINSWITH %@", "2 ")
            XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: second, object: position)], timeout: 15), .completed)
            let result = app.staticTexts["switch.result"]
            let reported = NSPredicate(format: "label BEGINSWITH %@", "mode=")
            XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: reported, object: result)], timeout: 40), .completed)
            let measurements = result.label
            XCTAssertTrue(["local", "partial", "index", "cold"].contains { measurements.hasPrefix("mode=\($0) ") })
            XCTAssertTrue(measurements.contains("target=720"))
            if !measurements.hasPrefix("mode=cold ") {
                XCTAssertTrue(measurements.contains("read_index=false"))
                if seconds >= 10 { lateSwitchReusedPreparation = true }
            }
            print("switch_after_s=\(seconds) before=\(before) \(measurements) drama=\(drama)")
            let screenshot = XCTAttachment(screenshot: app.screenshot())
            screenshot.name = "switch-\(Int(seconds))-episode-2"
            screenshot.lifetime = .keepAlways
            add(screenshot)
            app.buttons["关闭播放器"].tap()
            app.terminate()
        }
        XCTAssertTrue(lateSwitchReusedPreparation, "10 秒和 12 秒两组均未接管已准备的片源")
    }
}
#else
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
            let preferHD = CommandLine.arguments.contains("--prefer-hd")
            let useHTTP3 = CommandLine.arguments.contains("--http3")
            let transportOnly = CommandLine.arguments.contains("--transport-only")
            if preferHD || useHTTP3 {
                let defaults = UserDefaults.standard
                var arguments = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
                if preferHD { arguments[VideoTrack.prefersHDKey] = true }
                if useHTTP3 { arguments["playback.tryHTTP3"] = true }
                defaults.removeVolatileDomain(forName: UserDefaults.argumentDomain)
                defaults.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
            }
            let resources = URL(fileURLWithPath: CommandLine.arguments.last!, isDirectory: true)
            let api = DramaAPI(resourceDirectory: resources)
            stage = "track"
            func argument(_ prefix: String) -> String? {
                CommandLine.arguments.first(where: { $0.hasPrefix(prefix) }).map { String($0.dropFirst(prefix.count)) }
            }
            let drama: Drama
            if let id = argument("--series=") {
                guard ProtocolJSON.identifier(id) != nil else { throw HGError.message("剧集编号无效") }
                drama = Drama(id: id, title: "", coverURL: "", summary: "", episodeCount: 0)
            } else {
                let page = try await api.home(feed: "hot", offset: 0)
                guard let first = page.dramas.first else { throw MediaError.unavailable }
                drama = first
            }
            let detail = try await api.detail(drama: drama)
            let number = Int(argument("--number=") ?? "1") ?? 0
            guard number > 0, detail.episodes.indices.contains(number - 1) else { throw MediaError.unavailable }
            let requested = argument("--episode=") ?? detail.episodes[number - 1].id
            let seriesID = detail.episodes.contains(where: { $0.id == requested }) ? detail.drama.id : nil
            let trackStarted = ProcessInfo.processInfo.systemUptime
            let track: VideoTrack
            do {
                track = try await api.track(episodeID: requested, seriesID: seriesID)
            } catch {
                print("playback_trace=\(await api.playbackTrace(episodeID: requested))")
                throw error
            }
            print("playback_trace=\(await api.playbackTrace(episodeID: requested)) quality=\(track.definition)")
            if CommandLine.arguments.contains("--track-only") { return }
            stage = "range-index"
            let started = ProcessInfo.processInfo.systemUptime
            let timings = RouteTimings()
            let routeCount = 1 + track.backupURLs.count
            defer { timings.report(count: routeCount) }
            print("episode=\(requested) definition=\(track.definition)")
            let source = try await ProgressiveSource.open(track: track, episodeID: requested,
                cache: ProgressiveCache(root: cacheRoot), prefetch: transportOnly, routeTiming: { timings.record($0, $1) })
            if let startup = await source.startupTiming {
                let firstByte = startup.firstByte.map { String(format: "%.1f", $0 * 1_000) } ?? "-"
                let reused = startup.reusedConnection.map { String($0) } ?? "-"
                print("http3_hint=\(useHTTP3) protocol=\(startup.networkProtocol ?? "-") reused_connection=\(reused) selected_first_byte_ms=\(firstByte)")
            }
            if transportOnly {
                await source.close()
                print("PASS live progressive transport")
                return
            }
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
    @MainActor private static func play(url: URL, fullSpeed: Bool = false,
                                              didDecode: (TimeInterval) async -> Void = { _ in }) async throws
        -> (firstFrame: TimeInterval, playingAt: TimeInterval, duration: Double, waits: Int) {
        let player = AVPlayer(playerItem: AVPlayerItem(url: url))
        guard let item = player.currentItem else { throw MediaError.invalidMedia }
        player.isMuted = true
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        item.add(output)
        let start = ProcessInfo.processInfo.systemUptime
        var firstFrame: TimeInterval?
        var playingAt: TimeInterval?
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
            if playingAt == nil, player.timeControlStatus == .playing, position.seconds > 0 { playingAt = now }
            guard now - start < (firstFrame == nil ? 30 : max(60, duration + 30)) else { throw MediaError.transport }
            if firstFrame == nil, duration.isFinite, duration > 0,
               output.copyPixelBuffer(forItemTime: position, itemTimeForDisplay: nil) != nil {
                firstFrame = now
                run.didDecode()
                await didDecode(now)
            }
            if let firstFrame, let playingAt {
                let snapshot = run.snapshot()
                if !fullSpeed || snapshot.ended { return (firstFrame, playingAt, duration, snapshot.waits) }
            }
        }
    }

}

#endif
