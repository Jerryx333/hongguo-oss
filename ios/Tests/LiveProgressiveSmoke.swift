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
            playback = await ProgressivePlayback.make(source: source)
            guard let playback else { throw MediaError.unavailable }
            let initial = await source.metrics()
            print("encrypted=\(track.encrypted) total_bytes=\(initial.length) index_network_bytes=\(initial.networkBytes)")
            stage = "decode"
            let tracks = try await playback.asset.load(.tracks)
            let reader = try AVAssetReader(asset: playback.asset)
            reader.timeRange = CMTimeRange(start: .zero, duration: CMTime(seconds: 3, preferredTimescale: 600))
            var video: AVAssetReaderTrackOutput?, audio: AVAssetReaderTrackOutput?
            for item in tracks {
                if item.mediaType == .video && video == nil {
                    let output = AVAssetReaderTrackOutput(track: item, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String:kCVPixelFormatType_32BGRA])
                    reader.add(output); video = output
                } else if item.mediaType == .audio && audio == nil {
                    let output = AVAssetReaderTrackOutput(track: item, outputSettings: [AVFormatIDKey:kAudioFormatLinearPCM])
                    reader.add(output); audio = output
                }
            }
            guard let video, reader.startReading(), let first = video.copyNextSampleBuffer(), CMSampleBufferGetImageBuffer(first) != nil else { throw MediaError.unavailable }
            let decoded = ProcessInfo.processInfo.systemUptime
            print(String(format: "first_frame_ms=%.1f track_to_frame_ms=%.1f", (decoded - started) * 1_000, (decoded - trackStarted) * 1_000))
            let firstFrame = await source.metrics()
            print("first_frame_network_bytes=\(firstFrame.networkBytes) fraction=\(Double(firstFrame.networkBytes) / Double(firstFrame.length))")
            print("first_frame_before_download=\(firstFrame.availableBytes < firstFrame.length)")
            var frames = 1, buffers = 0, videoDone = false, audioDone = audio == nil
            while !videoDone || !audioDone {
                if !videoDone { if video.copyNextSampleBuffer() != nil { frames += 1 } else { videoDone = true } }
                if !audioDone { if audio?.copyNextSampleBuffer() != nil { buffers += 1 } else { audioDone = true } }
            }
            guard reader.status == .completed, frames > 1, audio == nil || buffers > 0 else { throw MediaError.unavailable }
            stage = "continuous-download"
            let duration = try await playback.asset.load(.duration).seconds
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
            print("PASS live progressive: video_frames=\(frames), audio_buffers=\(buffers)")
        } catch {
            print("FAIL progressive: stage=\(stage) kind=\(String(reflecting: type(of: error)))")
            exit(1)
        }
    }
}
