import SwiftUI
import UIKit

struct SwipeTiming: Codable, Identifiable, Sendable {
    var id = UUID()
    var date = Date()
    var kind: String
    var mode = "cold"
    var frameMS: Int?
    var playingMS: Int?
    var profileMS: Int?
    var registrationMS: Int?
    var recommendTabMS: Int?
    var recommendChangeMS: Int?
    var detailMS: Int?
    var addressMS: Int?
    var routeMS: Int?
    var indexMS: Int?
    var blockMS: Int?
    var firstByteMS: Int?
    var quality: String?
    var networkProtocol: String?
    var reusedConnection: Bool?
    var takeover: String?
    var handoffWaitMS: Int?
    var readyBytes: Int?

    static var now: TimeInterval { ProcessInfo.processInfo.systemUptime }
    static func ms(_ seconds: TimeInterval?) -> Int? {
        seconds.map { Int((max(0, $0) * 1_000).rounded()) }
    }
    static func text(_ value: Int?) -> String { value.map { "\($0) ms" } ?? "—" }

    var summary: String {
        let label = kind == "launch" ? "冷启动（launch）" : kind
        return "\(label) · \(mode) · 首帧 \(Self.text(frameMS)) · 播放 \(Self.text(playingMS))"
    }
    var handoffSummary: String? {
        guard let takeover else { return nil }
        let bytes = readyBytes.map { "\($0.formatted()) B" } ?? "—"
        return "接管 \(takeover) · 等待后台 \(Self.text(handoffWaitMS)) · 已就绪 \(bytes)"
    }
    var recommendationSummary: String? {
        guard kind == "launch" else { return nil }
        return "设备档案 \(Self.text(profileMS)) · 注册 \(Self.text(registrationMS)) · 推荐 tab \(Self.text(recommendTabMS)) · cell/change \(Self.text(recommendChangeMS))"
    }
    var stages: String {
        let connection = reusedConnection.map { $0 ? " · 连接复用" : " · 新连接" } ?? ""
        return "详情 \(Self.text(detailMS)) · 地址 \(Self.text(addressMS)) · 线路 \(Self.text(routeMS)) · 索引 \(Self.text(indexMS)) · 首块 \(Self.text(blockMS)) · 首字节 \(Self.text(firstByteMS)) · 画质 \(quality ?? "—") · \(networkProtocol ?? "—")\(connection)"
    }
}

@MainActor
final class SwipeTimingStore: ObservableObject {
    static let shared = SwipeTimingStore()
    static let overlayKey = "playback.swipeTimingOverlay"
    private static let key = "playback.swipeTimings.v1"
    private let saveQueue = DispatchQueue(label: "playback.swipeTimingStorage", qos: .utility)
    private var dirty = false
    @Published private(set) var entries: [SwipeTiming]

    private init() {
        entries = UserDefaults.standard.data(forKey: Self.key)
            .flatMap { try? JSONDecoder().decode([SwipeTiming].self, from: $0) }?
            .filter { $0.frameMS != nil || $0.playingMS != nil } ?? []
    }

    func record(_ entry: SwipeTiming) {
        if let index = entries.firstIndex(where: { $0.id == entry.id }) {
            entries[index] = entry
        } else {
            let index = entries.firstIndex { $0.date <= entry.date } ?? entries.endIndex
            guard index < 100 else { return }
            entries.insert(entry, at: index)
            if entries.count > 100 { entries.removeLast() }
        }
        dirty = true
    }

    func clear() {
        entries.removeAll()
        dirty = true
        flush()
    }

    func flush() {
        guard dirty else { return }
        dirty = false
        let snapshot = entries
        let key = Self.key
        saveQueue.async {
            if let encoded = try? JSONEncoder().encode(snapshot) {
                UserDefaults.standard.set(encoded, forKey: key)
            }
        }
    }
}

@MainActor
final class SwipeMeasurement {
    private let started: TimeInterval
    private var entry: SwipeTiming
    var isLaunch: Bool { entry.kind == "launch" }

    init(kind: String, started: TimeInterval = SwipeTiming.now) {
        self.started = started
        entry = SwipeTiming(kind: kind)
    }

    func prepared(mode: String, quality: String, detail: TimeInterval? = nil, address: TimeInterval? = nil,
                  media: ProgressiveSource.StartupTiming? = nil) {
        entry.mode = mode
        entry.quality = quality
        if let detail { entry.detailMS = SwipeTiming.ms(detail) }
        if let address { entry.addressMS = SwipeTiming.ms(address) }
        if let media {
            entry.routeMS = SwipeTiming.ms(media.route)
            entry.indexMS = SwipeTiming.ms(media.index)
            entry.blockMS = SwipeTiming.ms(media.firstBlock)
            entry.firstByteMS = SwipeTiming.ms(media.firstByte)
            entry.networkProtocol = media.networkProtocol
            entry.reusedConnection = media.reusedConnection
        }
    }

    func recommendation(_ stage: DramaAPI.RecommendationStage, elapsed: TimeInterval) {
        let ms = SwipeTiming.ms(elapsed)
        switch stage {
        case .profile: entry.profileMS = ms
        case .registration: entry.registrationMS = ms
        case .tab: entry.recommendTabMS = ms
        case .change: entry.recommendChangeMS = ms
        }
        if entry.frameMS != nil || entry.playingMS != nil { publish() }
    }

    func frame(at time: TimeInterval = SwipeTiming.now) {
        guard entry.frameMS == nil else { return }
        entry.frameMS = SwipeTiming.ms(time - started)
        publish()
    }

    func handoffWait(_ elapsed: TimeInterval) {
        entry.handoffWaitMS = SwipeTiming.ms(elapsed)
    }

    func takeover(_ mode: String, readyBytes: Int?) {
        entry.takeover = mode
        entry.readyBytes = readyBytes
        if entry.handoffWaitMS == nil { entry.handoffWaitMS = 0 }
    }

    func playing(at time: TimeInterval = SwipeTiming.now) {
        guard entry.playingMS == nil else { return }
        entry.playingMS = SwipeTiming.ms(time - started)
        publish()
    }

    private func publish() {
        let store = SwipeTimingStore.shared
        store.record(entry)
        // AVPlayer may report playing before its layer displays the first frame.
        if entry.frameMS != nil, entry.playingMS != nil { store.flush() }
    }
}

struct SwipeTimingView: View {
    @ObservedObject private var store = SwipeTimingStore.shared
    @AppStorage(SwipeTimingStore.overlayKey) private var showOverlay = false

    var body: some View {
        List {
            Section {
                let swipes = store.entries.filter { $0.kind != "launch" }
                Text(statistics("划动首帧", swipes.compactMap(\.frameMS)))
                Text(statistics("划动开始播放", swipes.compactMap(\.playingMS)))
                Toggle("在播放页显示最近一次耗时", isOn: $showOverlay)
                Button("复制最近记录") {
                    UIPasteboard.general.string = store.entries.map {
                        ["\($0.date.formatted()) · \($0.summary)", $0.recommendationSummary, $0.handoffSummary, $0.stages]
                            .compactMap { $0 }.joined(separator: "\n")
                    }.joined(separator: "\n\n")
                }.disabled(store.entries.isEmpty)
                Button("清空记录", role: .destructive) { store.clear() }.disabled(store.entries.isEmpty)
            }
            Section("最近 \(store.entries.count) 次") {
                ForEach(store.entries) { entry in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(entry.summary)
                        if let handoff = entry.handoffSummary { Text(handoff) }
                        if let recommendation = entry.recommendationSummary { Text(recommendation).foregroundStyle(.secondary) }
                        Text(entry.stages).foregroundStyle(.secondary)
                        Text(entry.date.formatted()).foregroundStyle(.secondary)
                    }.font(.footnote)
                }
            }
        }.navigationTitle("划动计时")
    }

    private func statistics(_ label: String, _ values: [Int]) -> String {
        let sorted = values.sorted()
        guard !sorted.isEmpty else { return "\(label) · 暂无完成记录" }
        let middle = (sorted[(sorted.count - 1) / 2] + sorted[sorted.count / 2]) / 2
        let p90 = sorted[Int(ceil(Double(sorted.count) * 0.9)) - 1]
        return "\(label) · 中位数 \(middle) ms · P90 \(p90) ms（\(sorted.count) 次）"
    }
}

struct SwipeTimingOverlay: View {
    @AppStorage(SwipeTimingStore.overlayKey) private var enabled = false

    var body: some View {
        if enabled { LatestSwipeTiming() }
    }
}

private struct LatestSwipeTiming: View {
    @ObservedObject private var store = SwipeTimingStore.shared

    var body: some View {
        if let entry = store.entries.first(where: { $0.frameMS != nil || $0.playingMS != nil }) {
            Text(entry.summary)
                .font(.caption2.monospacedDigit()).foregroundStyle(.white)
                .padding(4).background(.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 4))
                .allowsHitTesting(false)
        }
    }
}
