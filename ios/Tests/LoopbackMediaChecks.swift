// SPDX-License-Identifier: GPL-3.0-only
import Foundation

private actor ReadProbe {
    var started = false
    var cancelled = false
    func read(_ offset: Int, _ count: Int) async throws -> Data {
        if offset == 101 {
            started = true
            do { try await Task.sleep(for: .seconds(20)) }
            catch { cancelled = true; throw error }
        }
        return Data((offset..<(offset + count)).map { UInt8(truncatingIfNeeded: $0) })
    }
}

func loopbackChecks() async throws {
    let probe = ReadProbe()
    let server = try LoopbackMediaServer(length: 600_000) { try await probe.read($0, $1) }
    defer { server.close() }
    let url = try await server.start()
    precondition(url.host == "127.0.0.1")
    let session = URLSession(configuration: .ephemeral)
    defer { session.invalidateAndCancel() }
    @Sendable func request(_ method: String = "GET", _ range: String? = nil, at location: URL = url) async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: location, timeoutInterval: 5)
        request.httpMethod = method
        request.setValue(range, forHTTPHeaderField: "Range")
        let (body, response) = try await session.data(for: request)
        return (body, response as! HTTPURLResponse)
    }

    let (head, metadata) = try await request("HEAD")
    precondition(head.isEmpty && metadata.statusCode == 200)
    precondition(metadata.value(forHTTPHeaderField: "Content-Length") == "600000")
    precondition(metadata.value(forHTTPHeaderField: "Accept-Ranges") == "bytes")
    let (whole, ok) = try await request()
    precondition(ok.statusCode == 200 && whole.count == 600_000 && whole.last == UInt8(truncatingIfNeeded: 599_999))

    async let first = request("GET", "bytes=2-4")
    async let last = request("GET", "bytes=-4")
    let ((slice, partial), (tail, suffix)) = try await (first, last)
    precondition(partial.statusCode == 206 && slice == Data([2, 3, 4]))
    precondition(partial.value(forHTTPHeaderField: "Content-Range") == "bytes 2-4/600000")
    precondition(partial.value(forHTTPHeaderField: "Content-Length") == "3")
    precondition(suffix.statusCode == 206 && tail == whole.suffix(4))
    let (end, open) = try await request("GET", "bytes=599998-")
    precondition(open.statusCode == 206 && end == whole.suffix(2))
    let (_, invalid) = try await request("GET", "bytes=600000-")
    precondition(invalid.statusCode == 416 && invalid.value(forHTTPHeaderField: "Content-Range") == "bytes */600000")
    let (_, wrongPath) = try await request(at: url.deletingLastPathComponent())
    precondition(wrongPath.statusCode == 404)
    let abandoned = Task { try await request("GET", "bytes=101-102") }
    for _ in 0..<50 {
        if await probe.started { break }
        try await Task.sleep(for: .milliseconds(20))
    }
    let started = await probe.started
    precondition(started)
    abandoned.cancel()
    do { _ = try await abandoned.value; preconditionFailure("Cancelled request completed") }
    catch is URLError {}
    for _ in 0..<50 {
        if await probe.cancelled { break }
        try await Task.sleep(for: .milliseconds(20))
    }
    let cancelled = await probe.cancelled
    precondition(cancelled)
    print("PASS loopback HTTP HEAD, whole GET, Range, bounds, concurrent reads and client cancellation")
}

func watchdogChecks() throws {
    var watchdog = PlaybackWatchdog()
    precondition(watchdog.sample(waiting: true, position: 3, now: 0) == nil)
    precondition(watchdog.sample(waiting: true, position: 3, now: 14.9) == nil)
    precondition(watchdog.sample(waiting: true, position: 4, now: 15) == nil)
    precondition(watchdog.sample(waiting: false, position: 4, now: 28) == nil)
    precondition(watchdog.sample(waiting: true, position: 4, now: 40) == nil)
    precondition(watchdog.sample(waiting: true, position: 4, now: 55) == .backup)
    precondition(watchdog.nextRecovery() == .refresh)
    precondition(watchdog.nextRecovery() == .refresh)
    precondition(watchdog.nextRecovery() == nil)
    precondition(watchdog.exhausted)
    _ = watchdog.sample(waiting: false, position: 5, now: 60, playing: true)
    _ = watchdog.sample(waiting: false, position: 10, now: 119.9, playing: true)
    precondition(watchdog.exhausted)
    _ = watchdog.sample(waiting: false, position: 10, now: 120)
    _ = watchdog.sample(waiting: false, position: 10, now: 130, playing: true)
    _ = watchdog.sample(waiting: false, position: 70, now: 190, playing: true)
    precondition(!watchdog.exhausted && watchdog.attempts == 0)
    precondition(watchdog.nextRecovery() == .backup)
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let url = URL(string: "https://test.qznovelvod.com/movie?expires=1800000060")!
    let track = VideoTrack(url: url, spadeA: "", encrypted: false, definition: "test")
    precondition(track.playbackExpiry == now && track.prefetchDeadline(now: now) == now)
    print("PASS watchdog timing, progress, pause, recovery budget and 60-second expiry margin")
}

func pictureInPictureHandoffMarksInlineFirstFrame() {
    precondition(PlayerSessionPolicy.canMarkFirstFrame(ready: true, preparing: false,
        surfaceDisplayed: true, pictureInPicture: false, position: 0))
    precondition(!PlayerSessionPolicy.canMarkFirstFrame(ready: true, preparing: false,
        surfaceDisplayed: false, pictureInPicture: false, position: 2))
    precondition(PlayerSessionPolicy.canMarkFirstFrame(ready: true, preparing: false,
        surfaceDisplayed: false, pictureInPicture: true, position: 2))
    print("PASS pictureInPictureHandoffMarksInlineFirstFrame")
}

func inlineFirstFrameIsRetriedWhenItemBecomesReady() {
    precondition(!PlayerSessionPolicy.canMarkFirstFrame(ready: false, preparing: false,
        surfaceDisplayed: true, pictureInPicture: false, position: 0))
    precondition(!PlayerSessionPolicy.canMarkFirstFrame(ready: true, preparing: true,
        surfaceDisplayed: true, pictureInPicture: false, position: 0))
    precondition(PlayerSessionPolicy.canMarkFirstFrame(ready: true, preparing: false,
        surfaceDisplayed: true, pictureInPicture: false, position: 0))
    print("PASS inlineFirstFrameIsRetriedWhenItemBecomesReady")
}

func pictureInPicturePreparationFailureAllowsRetryAfterDelay() {
    var retry = PictureInPicturePreparationRetry()
    precondition(retry.allowsAttempt(at: 10))
    retry.failed(at: 10)
    precondition(!retry.allowsAttempt(at: 12.9))
    precondition(retry.allowsAttempt(at: 13))
    retry.failed(at: 13)
    precondition(!retry.allowsAttempt(at: 13.5))
    print("PASS pictureInPicturePreparationFailureAllowsRetryAfterDelay")
}

func explicitLoadAdoptsOnlyTheRequestedQueuedEpisode() {
    precondition(!PlayerSessionPolicy.canAdoptQueuedNext(current: 3, requested: 3))
    precondition(!PlayerSessionPolicy.canAdoptQueuedNext(current: 3, requested: 5))
    precondition(PlayerSessionPolicy.canAdoptQueuedNext(current: 3, requested: 4))
    precondition(PlayerSessionPolicy.canAdoptQueuedNext(current: 3, requested: nil))
    print("PASS explicitLoadAdoptsOnlyTheRequestedQueuedEpisode")
}
