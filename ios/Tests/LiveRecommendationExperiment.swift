// SPDX-License-Identifier: GPL-3.0-only
import AVFoundation
import Foundation

@main
struct LiveRecommendationExperiment {
    @MainActor static func main() async {
        do {
            let args = CommandLine.arguments
            guard args.count == 6, args[1] == "--live", ["compare", "personalize"].contains(args[2]) else {
                throw HGError.message("请使用 test-recommend-live.sh --live compare|personalize")
            }
            let resources = URL(fileURLWithPath: args[3], isDirectory: true)
            let profiles = URL(fileURLWithPath: args[4], isDirectory: true)
            let work = URL(fileURLWithPath: args[5], isDirectory: true)
            let catalog = DramaAPI(resourceDirectory: resources)
            func device(_ name: String) -> DramaAPI {
                DramaAPI(resourceDirectory: resources, profile: profiles.appendingPathComponent(name + ".json"))
            }

            if args[2] == "compare" {
                let recommended = try await recommendations(device("compare"), label: "推荐")
                var ranked: [Drama] = []
                for number in 1...3 {
                    let page = try await catalog.rank(board: .all, page: number)
                    guard !page.entries.isEmpty else { throw HGError.message("热度榜第 \(number) 页为空") }
                    ranked.append(contentsOf: page.entries.map(\.drama))
                    print("分页 样本=热度榜 页=\(number) 条目=\(page.entries.count)")
                }
                compare(recommended, ranked, label: "推荐/热度榜")
                var labels: [String: [String]] = [:]
                try await distribution(recommended, label: "推荐", catalog: catalog, labels: &labels)
                try await distribution(ranked, label: "热度榜", catalog: catalog, labels: &labels)
            } else {
                let a = device("A"), b = device("B")
                let beforeA = try await recommendations(a, label: "A前")
                let beforeB = try await recommendations(b, label: "B前")
                let costume = try await candidates("古装", via: catalog, excluding: [])
                let urban = try await candidates("都市", via: catalog, excluding: Set(costume.map { $0.drama.id }))
                for (name, api, works) in [("A", a, costume), ("B", b, urban)] {
                    for (index, workItem) in works.enumerated() {
                        guard let episode = workItem.episodes.first else { throw HGError.message("候选剧集无分集") }
                        let topic = name == "A" ? "古装" : "都市"
                        do {
                            let track = try await api.track(episodeID: episode.id, preview: true)
                            let (seconds, bytes, total) = try await watch(track, episode: episode, work: work)
                            print("播放 档案=\(name) 题材=\(topic) 序号=\(index + 1) 剧集=\(workItem.drama.id) 分集=\(episode.id) 秒=\(format(seconds)) 下载字节=\(bytes) 总字节=\(total)")
                        } catch {
                            print("跳过 档案=\(name) 题材=\(topic) 序号=\(index + 1) 剧集=\(workItem.drama.id) 原因=\(error.localizedDescription)")
                        }
                    }
                }
                let afterA = try await recommendations(a, label: "A后")
                let afterB = try await recommendations(b, label: "B后")
                compare(beforeA, beforeB, label: "A前/B前")
                compare(afterA, afterB, label: "A后/B后")
                compare(beforeA, afterA, label: "A前/A后")
                compare(beforeB, afterB, label: "B前/B后")
                var labels: [String: [String]] = [:]
                for (name, sample) in [("A前", beforeA), ("B前", beforeB), ("A后", afterA), ("B后", afterB)] {
                    try await distribution(sample, label: name, catalog: catalog, labels: &labels)
                }
            }
            print("结果=成功")
        } catch {
            print("结果=失败 原因=\(error.localizedDescription)")
            exit(1)
        }
    }

    private static func recommendations(_ api: DramaAPI, label: String) async throws -> [Drama] {
        var cursor: RecommendationCursor?
        var dramas: [Drama] = []
        for number in 1...3 {
            let page = try await api.recommend(cursor: cursor)
            guard !page.dramas.isEmpty, number == 3 || page.nextCursor != nil else {
                throw HGError.message("样本 \(label) 推荐在第 \(number) 页提前结束")
            }
            print("分页 样本=\(label) 页=\(number) 条目=\(page.dramas.count)")
            dramas += page.dramas
            cursor = page.nextCursor
        }
        return dramas
    }

    private static func compare(_ left: [Drama], _ right: [Drama], label: String) {
        let a = Set(left.map(\.id)), b = Set(right.map(\.id))
        let common = a.intersection(b).count, total = a.union(b).count
        print("重合 样本=\(label) 左=\(a.count) 右=\(b.count) 交集=\(common) 并集=\(total) 交并比=\(format(100 * Double(common) / Double(total)))%")
    }

    private static func distribution(_ dramas: [Drama], label: String, catalog: DramaAPI,
                                     labels: inout [String: [String]]) async throws {
        var seen = Set<String>(), counts: [String: Int] = [:], missing = 0
        for drama in dramas where seen.insert(drama.id).inserted {
            if labels[drama.id] == nil {
                do { labels[drama.id] = try await catalog.detail(drama: drama).topicTags }
                catch {
                    print("题材读取失败 剧集=\(drama.id) 原因=\(error.localizedDescription)")
                    labels[drama.id] = []
                }
            }
            let tags = Set(labels[drama.id] ?? [])
            if tags.isEmpty { missing += 1 }
            for tag in tags { counts[tag, default: 0] += 1 }
        }
        let tags = counts.keys.sorted().map { "\($0)=\(counts[$0, default: 0])" }.joined(separator: " ")
        print("题材 样本=\(label) 剧集=\(seen.count) 缺失=\(missing) \(tags)")
        guard missing < seen.count else { throw HGError.message("样本 \(label) 的题材标签全部缺失") }
    }

    private static func candidates(_ topic: String, via api: DramaAPI, excluding: Set<String>) async throws -> [DramaDetail] {
        let groups = try await api.filters(genre: "short_play")
        guard let group = groups.first(where: { $0.options.contains { $0.name == topic && !$0.id.isEmpty } }),
              let option = group.options.first(where: { $0.name == topic && !$0.id.isEmpty }) else {
            throw HGError.message("筛选服务未返回题材 \(topic)")
        }
        var selected: [DramaDetail] = []
        var seen = excluding
        var offset = 0
        for _ in 0..<3 {
            let page = try await api.browse(genre: "short_play", filters: [group.id: option.id, "sort": "hot_score"], offset: offset)
            for drama in page.dramas where seen.insert(drama.id).inserted {
                let detail = try await api.detail(drama: drama)
                if detail.topicTags.contains(topic), !detail.episodes.isEmpty { selected.append(detail) }
                if selected.count == 10 { return selected }
            }
            guard page.hasMore, page.nextOffset > offset else { break }
            offset = page.nextOffset
        }
        throw HGError.message("题材 \(topic) 仅找到 \(selected.count) 部已核实作品")
    }

    @MainActor private static func watch(_ track: VideoTrack, episode: Episode, work: URL) async throws -> (Double, Int, Int) {
        let cache = ProgressiveCache(root: work.appendingPathComponent(episode.id, isDirectory: true))
        let source = try await ProgressiveSource.open(track: track, episodeID: episode.id, cache: cache,
                                                      prefetch: true, prefetchPrefix: false)
        await source.activate(readAhead: false) { _, _ in }
        let playback = try await ProgressivePlayback.make(source: source)
        do {
            let seconds = try await playPrefix(playback.url)
            playback.close()
            await source.close()
            let metrics = await source.metrics()
            return (seconds, metrics.networkBytes, metrics.length)
        } catch {
            playback.close()
            await source.close()
            throw error
        }
    }

    @MainActor private static func playPrefix(_ url: URL) async throws -> Double {
        let item = AVPlayerItem(url: url)
        item.preferredForwardBufferDuration = 2
        item.forwardPlaybackEndTime = CMTime(seconds: 30, preferredTimescale: 600)
        let player = AVPlayer(playerItem: item)
        player.isMuted = true
        player.play()
        defer { player.pause(); player.replaceCurrentItem(with: nil) }
        let start = ProcessInfo.processInfo.systemUptime
        while ProcessInfo.processInfo.systemUptime - start < 75 {
            try await Task.sleep(for: .milliseconds(100))
            guard item.status != .failed else { throw HGError.message("媒体前缀播放失败") }
            let position = player.currentTime().seconds
            if position >= 29.9 { return position }
            if item.duration.seconds.isFinite, item.duration.seconds < 29.9 {
                throw HGError.message("候选分集不足 30 秒")
            }
        }
        throw HGError.message("媒体前缀未在时限内播完")
    }

    private static func format(_ value: Double) -> String {
        String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), value)
    }
}
