// SPDX-License-Identifier: GPL-3.0-only
// Explicit public-media smoke test. Never prints playback URLs, identities, cookies or keys.
import Foundation
import AVFoundation
import CoreVideo

private actor RangeTimings {
    private var samples: [(Range<Int>, Int, TimeInterval, TimeInterval, TimeInterval)] = []

    func record(_ range: Range<Int>, reply: MediaRangeReply) {
        samples.append((range, reply.data.count, reply.startedAt, reply.firstByteAt, reply.completedAt))
    }

    func report() {
        var bytes = 0
        var elapsed = 0.0
        var end = 0.0
        for (range, count, start, first, finish) in samples.sorted(by: { $0.2 < $1.2 }) {
            bytes += count
            elapsed += max(0, finish - max(start, end))
            end = max(end, finish)
            print(String(format: "range_offset=%d bytes=%d ttfb_ms=%.1f transfer_ms=%.1f", range.lowerBound, count, (first - start) * 1_000, (finish - first) * 1_000))
        }
        if elapsed > 0 { print(String(format: "range_average_mib_per_s=%.2f", Double(bytes) / elapsed / 1_048_576)) }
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
            let timings = RangeTimings()
            let ranges = MediaRangeSession(url: track.url, backups: track.encrypted ? [] : track.backupURLs)
            print("episode=\(requested) definition=\(track.definition)")
            let source = try await ProgressiveSource.open(track: track, episodeID: requested, cache: ProgressiveCache(root: cacheRoot), fetch: { range in
                let reply = try await ranges.read(range)
                await timings.record(range, reply: reply)
                return reply
            })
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
            guard firstFrame.networkBytes < firstFrame.length else { throw MediaError.invalidMedia }
            var frames = 1, buffers = 0, videoDone = false, audioDone = audio == nil
            while !videoDone || !audioDone {
                if !videoDone { if video.copyNextSampleBuffer() != nil { frames += 1 } else { videoDone = true } }
                if !audioDone { if audio?.copyNextSampleBuffer() != nil { buffers += 1 } else { audioDone = true } }
            }
            guard reader.status == .completed, frames > 1, audio == nil || buffers > 0 else { throw MediaError.unavailable }
            playback.close(); await source.close()
            await timings.report()
            print("PASS live progressive: first frame before complete download, video_frames=\(frames), audio_buffers=\(buffers)")
        } catch {
            print("FAIL progressive: stage=\(stage) kind=\(String(reflecting: type(of: error)))")
            exit(1)
        }
    }
}
