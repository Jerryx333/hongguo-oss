import SwiftUI
import UIKit

struct HomeView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var library: LibraryStore
    @ObservedObject var loader: CatalogLoader
    let home: HomeFeedStore
    @State private var feed = HomeFeedStore.recommended
    @Environment(\.scenePhase) private var scenePhase
    // 推荐 is the default channel and sits at the far right; the row opens scrolled to it.
    private let feeds = [("recommend", "热度精选"), ("latest", "最新短剧"), ("comic", "漫剧榜单"), (HomeFeedStore.recommended, "推荐")]
    private var gridDramas: [Drama] {
        let featuredCount = model.theme == .warm ? 1 : model.theme == .cards ? 3 : 0
        return Array(loader.dramas.dropFirst(featuredCount))
    }

    var body: some View {
        Group {
            if model.appearance == .immersive {
                ImmersiveFeed(loader: loader, preview: home.preview, feed: $feed, feeds: [("recommend", "热度"), ("latest", "最新"), ("comic", "漫剧"), (HomeFeedStore.recommended, "推荐")],
                              load: { load(reset: $0) }).toolbar(.hidden, for: .navigationBar)
            } else {
                classicHome.appBackground(model.appearance).tabRoot(model.appearance)
            }
        }
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: scenePhase) {
            guard scenePhase == .active, loader.dramas.isEmpty, !loader.isLoading else { return }
            load(reset: true)
        }
        .onChange(of: feed) { _, _ in load(reset: true) }
    }

    private var refreshButton: some View {
        Button { load(reset: true) } label: { HeaderIcon(symbol: "arrow.clockwise") }.buttonStyle(.plain).accessibilityLabel("刷新首页")
    }

    private var classicHome: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                HStack(spacing: 10) {
                    Image("BrandLogo").resizable().scaledToFit().frame(width: 40, height: 40).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) { Text("红果剧场").font(.title2.bold()).foregroundStyle(model.appearance.ink); Text("好故事，随时接着看").font(.caption).foregroundStyle(model.appearance.muted) }
                    Spacer()
                    refreshButton
                }
                SearchEntry()
                if let first = loader.dramas.first, model.appearance == .warm { featured(first) }
                if !library.history.isEmpty { continueWatching }
                feedSelector
                if model.appearance == .cards && !loader.dramas.isEmpty { ranking }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: model.appearance == .warm ? 104 : 145), spacing: 12)], alignment: .leading, spacing: 20) {
                    ForEach(gridDramas) { drama in NavigationLink { DetailView(drama: drama) } label: { DramaPoster(drama: drama) }.buttonStyle(.plain).accessibilityIdentifier("home.grid.\(drama.id)").onAppear { loader.itemAppeared(drama) { load() } } }
                }
                if loader.dramas.isEmpty && !loader.isLoading && loader.error == nil { EmptyStateView(symbol: "sparkles.tv", title: "这一页暂时没有剧集", message: "可以刷新，或切换上方的内容类型。") }
                LoadMoreView(loader: loader, delaysLoading: true) { load(reset: loader.dramas.isEmpty) }
            }.padding(.horizontal, 20).padding(.top, 8).padding(.bottom, 24)
        }.refreshable { load(reset: true) }
    }

    private var feedSelector: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 9) { ForEach(feeds, id: \.0) { value, name in ChoiceChip(title: name, selected: feed == value) { feed = value } } }
        }.defaultScrollAnchor(.trailing)
    }

    private func featured(_ drama: Drama) -> some View {
        NavigationLink { DetailView(drama: drama) } label: {
            ZStack(alignment: .bottomLeading) {
                AsyncImage(url: URL(string: drama.coverURL)) { image in image.resizable().scaledToFill() } placeholder: { model.appearance.soft }
                    .frame(height: 210).frame(maxWidth: .infinity).clipped()
                LinearGradient(colors: [.clear, .black.opacity(0.86)], startPoint: .top, endPoint: .bottom)
                VStack(alignment: .leading, spacing: 7) {
                    Text("今日推荐").font(.caption.weight(.semibold)).foregroundStyle(.white.opacity(0.85))
                    Text(drama.title).font(.title3.bold()).foregroundStyle(.white).lineLimit(2)
                    HStack { Text(drama.episodeCount > 0 ? "全 \(drama.episodeCount) 集" : "精彩短剧").font(.caption).foregroundStyle(.white.opacity(0.8)); Spacer(); Button { model.play(drama) } label: { Label("立即播放", systemImage: "play.fill").font(.caption.bold()).padding(.horizontal, 13).padding(.vertical, 10).background(.white, in: Capsule()).foregroundStyle(Color(hex: 0xA9341F)) }.buttonStyle(.plain) }
                }.padding(18)
            }.frame(height: 210).clipShape(RoundedRectangle(cornerRadius: 20))
        }.buttonStyle(.plain).accessibilityIdentifier("home.featured.\(drama.id)")
    }

    private var continueWatching: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack { SectionHeading(title: "继续观看", subtitle: "本机"); NavigationLink("全部") { PlayHistoryView(startLocal: true) }.font(.caption).foregroundStyle(model.appearance.muted) }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 12) {
                    ForEach(Array(library.history.prefix(8))) { entry in
                        Button { model.play(entry.drama) } label: {
                            HStack(spacing: 11) {
                                PosterView(drama: entry.drama, ratio: 0.8).frame(width: 57)
                                VStack(alignment: .leading, spacing: 7) { Text(entry.drama.title).font(.subheadline.weight(.semibold)).foregroundStyle(model.appearance.ink).lineLimit(2); Text("第 \(entry.episodeIndex) 集 · \(timeLabel(entry.position))").font(.caption).foregroundStyle(model.appearance.muted); Label("接着看", systemImage: "play.fill").font(.caption.weight(.semibold)).foregroundStyle(model.appearance.accent) }.frame(maxWidth: .infinity, alignment: .leading)
                            }.padding(12).frame(width: 264).background(model.appearance.surface, in: RoundedRectangle(cornerRadius: 16))
                        }.buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private var ranking: some View {
        VStack(alignment: .leading, spacing: 13) {
            SectionHeading(title: feed == "guess" ? "为你推荐" : "热度榜", subtitle: feed == "guess" ? "猜你喜欢" : "大家都在追")
            ForEach(Array(loader.dramas.prefix(3).enumerated()), id: \.element.id) { index, drama in
                NavigationLink { DetailView(drama: drama) } label: { HStack(spacing: 12) { Text("\(index + 1)").font(.title2.bold().italic()).foregroundStyle(model.appearance.accent).frame(width: 24); Text(drama.title).font(.subheadline.weight(.medium)).foregroundStyle(model.appearance.ink).lineLimit(1); Spacer(); Image(systemName: "chevron.right").font(.caption).foregroundStyle(model.appearance.muted) }.frame(minHeight: 38).contentShape(Rectangle()) }.buttonStyle(.plain).accessibilityIdentifier("home.ranking.\(drama.id)")
            }
        }.padding(16).background(model.appearance.surface, in: RoundedRectangle(cornerRadius: 18))
    }

    private func load(reset: Bool = false) {
        home.load(feed: feed, reset: reset)
    }
}

@MainActor
final class HomeFeedStore: ObservableObject {
    static let recommended = "guess"

    let loader = CatalogLoader()
    let preview = FeedPreview()
    @Published private(set) var recommendationUsesHotFeed = false
    @Published private(set) var launchPending = false
    private var launchPriming = false
    private var viewed = Set<String>()
    private lazy var cached: [CachedRecommendation] = {
        guard let data = try? Data(contentsOf: Self.cacheURL), data.count <= 512 * 1024,
              let entries = try? JSONDecoder().decode([CachedRecommendation].self, from: data) else { return [] }
        var ids = Set<String>()
        return Array(entries.filter { ids.insert($0.drama.id).inserted }.prefix(20))
    }()
    private var prefixTask: Task<Void, Never>?
    private var episodeBackfill: Task<Void, Never>?
    private var attemptedEpisodeIDs = Set<String>()
    private var isBackground = false
    private var activeFeed = HomeFeedStore.recommended

    private struct CachedRecommendation: Codable {
        var drama: Drama
        let fetchedAt: Date
    }

    private static let cacheURL = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("RecommendedStartup-v1.json")
    private static let cacheLifetime: TimeInterval = 24 * 60 * 60

    init() {
        preview.onFirstFrame = { [weak self] id in
            guard let self else { return }
            self.viewed.insert(id)
            self.persistRecommendations()
            self.finishLaunch()
        }
        preview.onFirstEpisode = { [weak self] id, episodeID in
            self?.saveFirstEpisode(episodeID, for: id)
        }
    }

    func finishLaunch() {
        guard launchPending else { return }
        launchPending = false
        launchPriming = false
        Self.warmConnections()
        backfillFirstEpisodes()
    }

    func becameActive() {
        isBackground = false
        prefixTask?.cancel()
        backfillFirstEpisodes()
    }

    func background() {
        isBackground = true
        episodeBackfill?.cancel()
        launchPriming = false
        launchPending = false
        persistRecommendations()
        prefixTask?.cancel()
        let candidate = cached.first.flatMap { preview.prefixCandidate(for: $0.drama.id) }
        preview.stop()
        guard let candidate else { return }
        let app = UIApplication.shared
        var assertion = UIBackgroundTaskIdentifier.invalid
        func endAssertion() {
            guard assertion != .invalid else { return }
            app.endBackgroundTask(assertion)
            assertion = .invalid
        }
        assertion = app.beginBackgroundTask(withName: "推荐首块") { [weak self] in
            self?.prefixTask?.cancel()
            endAssertion()
        }
        guard assertion != .invalid else { return }
        prefixTask = Task(priority: .utility) {
            defer { endAssertion() }
            guard let expiry = candidate.track.playbackExpiry, expiry > Date(), !Task.isCancelled else { return }
            if let source = try? await ProgressiveSource.open(track: candidate.track, episodeID: candidate.episodeID,
                    prefetch: true, prefetchPrefix: false, useRememberedRoute: true) {
                try? await source.cacheStartupPrefix()
                await source.close()
            }
        }
    }

    static func warmConnections() {
        MediaConnections.warmRecent()
        Task { await DramaAPI.shared.warmConnections() }
    }

    private func persistRecommendations(adding page: [Drama] = []) {
        let now = Date()
        let watched = viewed.union(LibraryStore.shared.history.map(\.id))
        var existing = Set<String>()
        let previous = Dictionary(uniqueKeysWithValues: cached.map { ($0.drama.id, $0.drama) })
        let fresh = page.map { drama -> CachedRecommendation in
            var drama = drama
            drama.firstEpisodeID = drama.firstEpisodeID ?? previous[drama.id]?.firstEpisodeID
            return CachedRecommendation(drama: drama, fetchedAt: now)
        }
        var byID: [String: CachedRecommendation] = [:]
        for item in fresh { byID[item.drama.id] = item }
        let ordered = cached.map { byID[$0.drama.id] ?? $0 } + fresh
        cached = Array(ordered.filter {
            let age = now.timeIntervalSince($0.fetchedAt)
            return age >= 0 && age < Self.cacheLifetime && !watched.contains($0.drama.id)
                && existing.insert($0.drama.id).inserted
        }.prefix(20))
        if let data = try? JSONEncoder().encode(cached), data.count <= 512 * 1024 {
            try? data.write(to: Self.cacheURL, options: .atomic)
        }
    }

    private func saveFirstEpisode(_ episodeID: String, for id: String) {
        guard let index = cached.firstIndex(where: { $0.drama.id == id }),
              cached[index].drama.firstEpisodeID != episodeID else { return }
        cached[index].drama.firstEpisodeID = episodeID
        persistRecommendations()
    }

    private func backfillFirstEpisodes() {
        guard !launchPending, !isBackground, activeFeed == Self.recommended, episodeBackfill == nil,
              cached.contains(where: { $0.drama.firstEpisodeID == nil && !attemptedEpisodeIDs.contains($0.drama.id) }) else { return }
        episodeBackfill = Task(priority: .utility) { [weak self] in
            defer {
                self?.episodeBackfill = nil
                self?.backfillFirstEpisodes()
            }
            // Give the existing playback window first use of the detail endpoint.
            do { try await Task.sleep(for: .seconds(1)) }
            catch { return }
            while let self, !Task.isCancelled,
                  let drama = self.cached.first(where: {
                      $0.drama.firstEpisodeID == nil && !self.attemptedEpisodeIDs.contains($0.drama.id)
                  })?.drama {
                let detail = try? await DramaAPI.shared.detail(drama: drama)
                guard !Task.isCancelled else { return }
                self.attemptedEpisodeIDs.insert(drama.id)
                if let first = detail?.episodes.first, first.index == 1 {
                    self.saveFirstEpisode(first.id, for: drama.id)
                }
            }
        }
    }

    func load(feed: String, reset: Bool, launch: SwipeMeasurement? = nil) {
        var seed: [Drama] = []
        if reset {
            activeFeed = feed
            episodeBackfill?.cancel()
            launchPriming = launch != nil
            preview.stop()
            if let launch {
                launchPending = true
                let watched = Set(LibraryStore.shared.history.map(\.id))
                let now = Date()
                seed = cached.filter {
                    let age = now.timeIntervalSince($0.fetchedAt)
                    return age >= 0 && age < Self.cacheLifetime && !watched.contains($0.drama.id)
                }.map(\.drama)
                primeLaunch(seed, launch: launch)
            } else {
                finishLaunch()
            }
        }
        guard feed == Self.recommended else {
            loader.load(reset: reset) { try await DramaAPI.shared.home(feed: feed, offset: $0) }
            return
        }
        let timing: DramaAPI.RecommendationTiming?
        if let launch {
            timing = { stage, elapsed in launch.recommendation(stage, elapsed: elapsed) }
        } else {
            timing = nil
        }
        let onPreload: DramaAPI.RecommendationPreload = { [weak self] dramas in
            guard let self, !Task.isCancelled, self.activeFeed == Self.recommended else { return }
            if let launch { self.primeLaunch(dramas, launch: launch) }
            self.loader.append(dramas)
            self.persistRecommendations(adding: dramas)
            self.backfillFirstEpisodes()
        }
        loader.loadRecommendation(reset: reset, seed: seed) { [weak self] offset, cursor in
            let api = DramaAPI.shared
            do {
                let page = try await api.home(feed: feed, offset: offset, cursor: cursor, timing: timing, onPreload: onPreload)
                let usedHotFeed = await api.recommendationUsesHotFeed
                try Task.checkCancellation()
                if usedHotFeed { self?.recommendationUsesHotFeed = true }
                if let launch { self?.primeLaunch(page.dramas, launch: launch) }
                self?.persistRecommendations(adding: page.dramas)
                self?.backfillFirstEpisodes()
                if self?.loader.dramas.isEmpty == true, page.dramas.isEmpty { self?.finishLaunch() }
                return page
            } catch {
                let usedHotFeed = await api.recommendationUsesHotFeed
                if !Task.isCancelled {
                    if usedHotFeed { self?.recommendationUsesHotFeed = true }
                    if self?.loader.dramas.isEmpty == true { self?.finishLaunch() }
                }
                throw error
            }
        }
    }

    private func primeLaunch(_ dramas: [Drama], launch: SwipeMeasurement) {
        guard launchPriming, !dramas.isEmpty else { return }
        launchPriming = false
        preview.prime(dramas, launch: launch)
    }
}

/// 沉浸暗场首页：一屏一部，上下滑动切换（对齐 Android ImmersiveHome）。
private struct ImmersiveFeed: View {
    @ObservedObject var loader: CatalogLoader
    @ObservedObject var preview: FeedPreview
    @Binding var feed: String
    let feeds: [(String, String)]
    let load: (Bool) -> Void
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var library: LibraryStore
    @State private var current: String?
    @State private var fingerDown = false
    @State private var swipeOrigin: String?
    @State private var releasedAt: TimeInterval?
    private let swipeSettleWindow: TimeInterval = 2
    @State private var visible = false
    @State private var automaticDestination: String?
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        GeometryReader { outer in
            let insets = outer.safeAreaInsets
            ZStack(alignment: .top) {
                Color.black
                if loader.dramas.isEmpty {
                    placeholder.frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView(.vertical) {
                        LazyVStack(spacing: 0) {
                            ForEach(Array(loader.dramas.enumerated()), id: \.element.id) { index, drama in
                                ImmersivePage(drama: drama, index: index, insets: insets,
                                              roomy: outer.size.height + insets.top + insets.bottom >= 640, preview: preview)
                                    .frame(width: outer.size.width + insets.leading + insets.trailing,
                                           height: outer.size.height + insets.top + insets.bottom)
                                    .id(drama.id)
                            }
                        }.scrollTargetLayout()
                        .background(FeedPanObserver { state in
                            if state == .began {
                                automaticDestination = nil
                                preview.warmSwipeCandidates()
                                fingerDown = true
                                swipeOrigin = preview.dramaID
                                releasedAt = nil
                            } else {
                                fingerDown = false
                                releasedAt = state == .ended ? SwipeTiming.now : nil
                                syncPreview()
                            }
                        })
                    }
                    .scrollTargetBehavior(.paging)
                    .scrollIndicators(.hidden)
                    // Anchored at the top so folding or unfolding iPhone Duo keeps the current page whole after the resize.
                    .scrollPosition(id: $current, anchor: .top)
                    .ignoresSafeArea()
                    .accessibilityIdentifier("immersive_feed")
                    if isLast {
                        VStack(spacing: 0) {
                            if !loader.isLoading, let banner {
                                endBanner(banner)
                            } else {
                                DelayedLoading(waiting: loader.error == nil && loader.isLoading, announcement: "正在加载更多") {
                                    endBanner(("正在加载更多…", nil, {}))
                                }
                            }
                        }.padding(.top, insets.top + 64)
                    }
                }
                // Side insets too: the iPhone Duo cover screen puts the status bar and camera along the trailing edge.
                topBar.padding(.top, insets.top).padding(.leading, insets.leading).padding(.trailing, insets.trailing)
            }.ignoresSafeArea()
        }
        #if DEBUG && targetEnvironment(simulator)
        .overlay(alignment: .topLeading) {
            if FeedPreview.probeEnabled {
                Text(verbatim: preview.probe)
                    .font(.caption2.monospaced()).foregroundStyle(.white).background(.black)
                    .accessibilityIdentifier("feed.probe").allowsHitTesting(false)
            }
        }
        #endif
        .overlay(alignment: .topLeading) { SwipeTimingOverlay().padding(.leading, 8).padding(.top, 48) }
        .onChange(of: current) { _, _ in prefetch(); syncPreview() }
        .onChange(of: model.home.launchPending) { _, pending in if !pending { prefetch() } }
        .onChange(of: preview.failed) { _, failed in if failed { model.home.finishLaunch() } }
        .onChange(of: preview.ended) { _, ended in if ended { syncPreview() } }
        .task(id: preview.ended ? releasedAt : nil) {
            guard feed == HomeFeedStore.recommended, preview.ended, let releasedAt else { return }
            let remaining = max(0, swipeSettleWindow - (SwipeTiming.now - releasedAt))
            do { try await Task.sleep(for: .seconds(remaining)) }
            catch { return }
            syncPreview()
        }
        .onChange(of: loader.dramas.count) { _, _ in syncPreview() }
        .onChange(of: loader.dramas.first?.id) { _, _ in
            releasedAt = nil
            fingerDown = false
            swipeOrigin = nil
            current = loader.dramas.first?.id; syncPreview()
        }
        // Short interruptions keep the active entry. Backgrounding releases the preview window.
        .onAppear {
            visible = true; model.feedOnScreen = true
            fingerDown = false
            swipeOrigin = nil
            releasedAt = nil
            syncPreview()
        }
        .onDisappear {
            visible = false; model.feedOnScreen = false; model.refreshSystemAppearance()
            if scenePhase != .background { preview.leaveHome() }
            SwipeTimingStore.shared.flush()
        }
        .onChange(of: model.playback == nil) { _, _ in syncPreview() }
        .onChange(of: model.openingDramaID) { _, id in if id == nil, preview.ended { syncPreview() } }
        .onChange(of: scenePhase) { _, _ in syncPreview() }
    }

    private func syncPreview() {
        if scenePhase == .background { preview.stop(); return }
        if model.playback != nil {
            preview.leaveHome()
            SwipeTimingStore.shared.flush()
            return
        }
        if scenePhase == .inactive {
            if preview.dramaID != nil { preview.suspend() }
            return
        }
        guard visible, !fingerDown, loader.dramas.indices.contains(index) else { return }
        preview.resume()
        let destination = loader.dramas[index].id
        let release = destination != swipeOrigin ? releasedAt.flatMap { SwipeTiming.now - $0 < swipeSettleWindow ? $0 : nil } : nil
        if destination != swipeOrigin { releasedAt = nil }
        let advancingDrama = automaticDestination == destination && preview.dramaID != destination
        automaticDestination = nil
        preview.show(loader.dramas, at: index, releasedAt: release,
                     autoContinue: feed == HomeFeedStore.recommended, advancingDrama: advancingDrama)
        // A released gesture can still change the page while paging settles.
        if feed == HomeFeedStore.recommended, preview.ended, model.openingDramaID == nil,
           releasedAt.map({ SwipeTiming.now - $0 >= swipeSettleWindow }) ?? true {
            advanceRecommendation()
        }
    }

    private func advanceRecommendation() {
        if preview.nextEpisode != nil {
            preview.playNextEpisode(loader.dramas[index])
        } else if loader.dramas.indices.contains(index + 1) {
            releasedAt = nil
            swipeOrigin = nil
            let nextID = loader.dramas[index + 1].id
            automaticDestination = nextID
            withAnimation(.easeInOut(duration: 0.3)) { current = nextID }
        } else if loader.hasMore, loader.error == nil, !loader.isLoading {
            load(false)
        }
    }

    private var index: Int { current.flatMap { id in loader.dramas.firstIndex { $0.id == id } } ?? 0 }
    private var isLast: Bool { index >= loader.dramas.count - 1 }

    private func prefetch() {
        guard scenePhase == .active, !model.home.launchPending else { return }
        if loader.dramas.indices.contains(index) { loader.preloadCovers(after: loader.dramas[index]) }
        if index >= loader.dramas.count - 3 && loader.hasMore && loader.error == nil && !loader.isLoading { load(false) }
    }

    private var topBar: some View {
        HStack(spacing: 0) {
            Button { load(true) } label: { Image(systemName: "arrow.clockwise").font(.system(size: 18, weight: .semibold)).frame(width: 44, height: 44) }
                .accessibilityLabel("刷新推荐")
            HStack(spacing: 16) {
                ForEach(feeds, id: \.0) { value, name in
                    let selected = feed == value
                    Button { feed = value } label: {
                        VStack(spacing: 4) {
                            Text(name).font(.system(size: selected ? 17 : 16, weight: selected ? .bold : .medium))
                                .foregroundStyle(.white.opacity(selected ? 1 : 0.7)).fixedSize()
                            Capsule().fill(selected ? Color.white : .clear).frame(width: 18, height: 3)
                        }.frame(minHeight: 44)
                    }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
                }
            }.frame(maxWidth: .infinity)
            NavigationLink { SearchView() } label: { Image(systemName: "magnifyingglass").font(.system(size: 18, weight: .semibold)).frame(width: 44, height: 44) }
                .accessibilityLabel("搜索")
        }.foregroundStyle(.white).padding(.horizontal, 8).padding(.top, 2)
    }

    private var placeholder: some View {
        VStack(spacing: 0) {
            if !loader.isLoading {
                VStack(spacing: 12) {
                    Text(loader.error ?? "这一组暂时没有剧集").font(.subheadline).foregroundStyle(.white).multilineTextAlignment(.center)
                    Button("重新加载") { load(true) }.buttonStyle(.bordered).tint(.white)
                }.padding(24)
            } else {
                DelayedLoading(waiting: loader.isLoading, announcement: "正在准备推荐") {
                    HStack(spacing: 12) { ProgressView().tint(.white); Text("正在准备推荐…").font(.subheadline).foregroundStyle(.white.opacity(0.8)) }
                }
            }
        }
    }

    private var banner: (String, String?, () -> Void)? {
        if let error = loader.error { return (error, "重试", { load(false) }) }
        if !loader.hasMore { return ("已经看到最后一部了", "刷新", { load(true) }) }
        return nil
    }

    private func endBanner(_ banner: (String, String?, () -> Void)) -> some View {
        HStack(spacing: 4) {
            Text(banner.0).font(.footnote).foregroundStyle(.white).lineLimit(2).padding(.vertical, 8)
            if let action = banner.1 { Button(action, action: banner.2).font(.footnote.weight(.semibold)).foregroundStyle(Color(hex: 0xFFC56B)) }
        }.padding(.leading, 16).padding(.trailing, banner.1 == nil ? 16 : 8).frame(minHeight: 40)
            .background(.black.opacity(0.62), in: RoundedRectangle(cornerRadius: 20)).padding(.horizontal, 24)
    }
}

private struct ImmersivePage: View {
    let drama: Drama
    let index: Int
    let insets: EdgeInsets
    let roomy: Bool
    @ObservedObject var preview: FeedPreview
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var library: LibraryStore

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            // The cover only paints the page; a fill-scaled image must not widen the layout of the overlays.
            Color.black.overlay {
                AsyncImage(url: URL(string: drama.coverURL)) { phase in
                    if let image = phase.image { image.resizable().scaledToFill() }
                    else { LinearGradient(colors: [Color(hex: 0x3A2A26), Color(hex: 0x141416)], startPoint: .top, endPoint: .bottom) }
                }.opacity(active && preview.rendered ? 0 : 1)
            }.clipped()
            if active, let player = preview.player {
                PlayerLayerView(player: player) { preview.markRendered(player, at: $0) }
                    .id(ObjectIdentifier(player)).opacity(preview.rendered ? 1 : 0)
            }
            if active && preview.player != nil {
                FeedGestureView(tap: preview.toggle, holdBegan: preview.beginHold, holdEnded: preview.endHold)
            } else if active && preview.failed {
                FeedGestureView(tap: { preview.play(drama) }, holdBegan: {}, holdEnded: {})
            }
            if active && preview.paused && !preview.ended {
                Image(systemName: "play.fill").font(.system(size: 54)).foregroundStyle(.white.opacity(0.8))
                    .frame(maxWidth: .infinity, maxHeight: .infinity).allowsHitTesting(false)
            }
            if active && !preview.failed && !preview.ended && !preview.paused {
                DelayedLoading(waiting: !preview.rendered || preview.buffering, announcement: nil) {
                    ProgressView().tint(.white).accessibilityHidden(true)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            if active && preview.holding {
                HoldSpeedBadge()
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top).padding(.top, insets.top + 64)
                    .allowsHitTesting(false).transition(.opacity)
            }
            VStack(spacing: 0) {
                LinearGradient(colors: [.black.opacity(0.6), .clear], startPoint: .top, endPoint: .bottom).frame(height: 180)
                Spacer(minLength: 0)
                LinearGradient(colors: [.clear, .black.opacity(0.88)], startPoint: .top, endPoint: .bottom).frame(height: 380)
            }.allowsHitTesting(false)
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .bottom, spacing: 12) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(drama.title).font(.system(size: 20, weight: .bold)).foregroundStyle(.white).lineLimit(2)
                        Text([active && preview.player != nil ? preview.episode.map { "第 \($0.index) 集" } : nil, drama.episodeCount > 0 ? "全 \(drama.episodeCount) 集" : nil].compactMap { $0 }.joined(separator: " · "))
                            .font(.footnote).foregroundStyle(.white.opacity(0.8))
                        if roomy && !drama.summary.isEmpty { Text(drama.summary).font(.footnote).foregroundStyle(.white.opacity(0.82)).lineLimit(2) }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                    VStack(spacing: roomy ? 14 : 4) {
                        let favorite = library.isFavorite(drama)
                        Button { library.toggleFavorite(drama) } label: { rail(favorite ? "star.fill" : "star", favorite ? "已追" : "追剧", tint: favorite ? Color(hex: 0xFFC56B) : .white) }
                            .accessibilityIdentifier("immersive_favorite_\(index)")
                        NavigationLink { DetailView(drama: drama) } label: { rail("square.grid.2x2", "选集") }.accessibilityIdentifier("immersive_episodes_\(index)")
                        if roomy { NavigationLink { DetailView(drama: drama) } label: { rail("info.circle", "详情") }.accessibilityIdentifier("immersive_detail_\(index)") }
                    }.buttonStyle(.plain)
                }
                // Channels without automatic advancement offer the next episode here.
                let continues = continueEpisode != nil
                Button { playFull() } label: {
                    ZStack {
                        HStack(spacing: 6) {
                            Image(systemName: continues ? "forward.end.fill" : "play.fill")
                                .opacity(model.openingDramaID == drama.id ? 0 : 1)
                                .overlay {
                                    if model.openError == nil {
                                        DelayedLoading(waiting: model.openingDramaID == drama.id, announcement: nil) {
                                            ProgressView().tint(.white).accessibilityHidden(true)
                                        }
                                    }
                                }
                            Text(continues ? "继续播放" : "立即播放").font(.system(size: 15, weight: .semibold))
                            if let next = continueEpisode { Text(verbatim: "· 第 \(next.index) 集").font(.system(size: 14)).foregroundStyle(.white.opacity(0.85)) }
                            else if drama.episodeCount > 0 { Text(verbatim: "· 全 \(drama.episodeCount) 集").font(.system(size: 14)).foregroundStyle(.white.opacity(0.75)) }
                        }.id(continues)
                            .transition(.asymmetric(insertion: .move(edge: .bottom).combined(with: .opacity), removal: .move(edge: .top).combined(with: .opacity)))
                    }.foregroundStyle(.white).frame(maxWidth: .infinity, minHeight: 48)
                        .background(continues ? Color(hex: 0xC94426) : Color.white.opacity(0.16), in: RoundedRectangle(cornerRadius: 12))
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                        .scaleEffect(continues ? 1.02 : 1)
                }.buttonStyle(.plain).padding(.trailing, 6).accessibilityIdentifier("immersive_play_\(index)")
                    .accessibilityValue(model.openingDramaID == drama.id ? "正在打开" : "")
                    .disabled(model.openingDramaID == drama.id)
                    .animation(.spring(response: 0.45, dampingFraction: 0.78), value: continues)
                if roomy { Text("上滑看下一部").font(.caption2).foregroundStyle(.white.opacity(0.55)).frame(maxWidth: .infinity) }
            }.padding(.leading, 16 + insets.leading).padding(.trailing, 10 + insets.trailing).padding(.bottom, 16 + insets.bottom)
        }.animation(.easeOut(duration: 0.2), value: preview.holding)
    }

    private var active: Bool { preview.dramaID == drama.id }
    private var continueEpisode: Episode? { active && preview.ended ? preview.nextEpisode : nil }

    private func playFull() {
        if continueEpisode != nil, let detail = preview.detail {
            model.playback = PlaybackRequest(detail: detail, index: preview.episodeOffset + 1, position: 0, recordsLocalHistory: true)
        } else if active, let detail = preview.detail, !preview.ended {
            model.playback = PlaybackRequest(detail: detail, index: preview.episodeOffset, position: preview.position, recordsLocalHistory: true)
        } else { model.play(drama) }
    }

    private func rail(_ symbol: String, _ label: String, tint: Color = .white) -> some View {
        VStack(spacing: 3) {
            Image(systemName: symbol).font(.system(size: 26)).foregroundStyle(tint).frame(height: 32)
            Text(label).font(.system(size: 12, weight: .semibold)).foregroundStyle(.white)
        }.frame(minWidth: 52, minHeight: 52).contentShape(Rectangle())
    }
}

struct DiscoverView: View {
    @EnvironmentObject private var model: AppModel
    @StateObject private var loader = CatalogLoader()
    @State private var genre = "short_play"
    @State private var groups: [FilterGroup] = []
    @State private var selection: [String: String] = [:]
    @State private var draft: [String: String] = [:]
    @State private var filtersVisible = false
    @State private var filtersError: String?
    @State private var filtersLoading = false
    private let genres = [("short_play", "短剧"), ("comic_series", "漫剧"), ("ai_series", "AI 剧")]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                TabHeader(title: model.appearance == .immersive ? "剧场" : "发现")
                HStack(spacing: 10) {
                    SearchEntry(title: "搜索剧名或关键词")
                    NavigationLink { RankView() } label: {
                        Label("榜单", systemImage: "chart.bar.fill").font(.subheadline.weight(.semibold)).foregroundStyle(model.appearance.accent)
                            .padding(.horizontal, 12).frame(minHeight: 44).background(model.appearance.surface, in: Capsule())
                    }.buttonStyle(.plain).accessibilityLabel("榜单")
                }
                HStack(spacing: 10) { ForEach(genres, id: \.0) { value, name in ChoiceChip(title: name, selected: genre == value) { genre = value } }; Spacer(minLength: 0) }
                Button { draft = selection; filtersVisible = true } label: {
                    HStack(spacing: 12) { Image(systemName: "slider.horizontal.3").font(.title3); VStack(alignment: .leading, spacing: 4) { Text("筛选条件").font(.subheadline.weight(.semibold)); Text(selection.isEmpty ? "按题材、排序等条件查找" : "已应用 \(selection.count) 项条件").font(.caption).foregroundStyle(model.appearance.muted) }; Spacer(); Text("筛选").font(.subheadline.weight(.medium)); Image(systemName: "chevron.down").font(.caption) }.foregroundStyle(model.appearance.ink).padding(17).background(model.appearance.surface, in: RoundedRectangle(cornerRadius: 17))
                }.buttonStyle(.plain)
                if model.appearance == .cards {
                    LazyVStack(spacing: 12) { ForEach(loader.dramas) { drama in DramaListRow(drama: drama).onAppear { loader.itemAppeared(drama) { load() } } } }
                } else {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: model.appearance == .immersive ? 100 : 140), spacing: 12)], spacing: 20) { ForEach(loader.dramas) { drama in NavigationLink { DetailView(drama: drama) } label: { DramaPoster(drama: drama) }.buttonStyle(.plain).onAppear { loader.itemAppeared(drama) { load() } } } }
                }
                if loader.dramas.isEmpty && !loader.isLoading && loader.error == nil { EmptyStateView(symbol: "line.3.horizontal.decrease.circle", title: "没有符合条件的剧集", message: "试试减少筛选条件，或切换内容类型。") }
                LoadMoreView(loader: loader, delaysLoading: true) { load(reset: loader.dramas.isEmpty) }
            }.padding(.horizontal, 20).padding(.top, 8).padding(.bottom, 20)
        }.navigationTitle(model.appearance == .immersive ? "剧场" : "发现")
            .appBackground(model.appearance).tabRoot(model.appearance)
            .refreshable { load(reset: true) }
            .task(id: model.tab == 1 ? genre : nil) {
                guard model.tab == 1 else { return }
                selection = [:]; draft = [:]; load(reset: true); await loadFilters()
            }
            .sheet(isPresented: $filtersVisible) { filterSheet }
    }

    private var filterSheet: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if filtersError == nil {
                        DelayedLoading(waiting: filtersLoading, announcement: "正在读取筛选条件") {
                            ProgressView("正在读取筛选条件…")
                                .padding(.bottom, !groups.isEmpty || !filtersLoading ? 23 : 0)
                        }
                    }
                    VStack(alignment: .leading, spacing: 23) {
                        if let filtersError { FailureView(message: filtersError) { Task { await loadFilters() } } }
                        ForEach(groups, id: \.id) { group in
                            VStack(alignment: .leading, spacing: 10) {
                                Text(group.name).font(.headline).foregroundStyle(model.appearance.ink)
                                ScrollView(.horizontal, showsIndicators: false) {
                                    HStack(spacing: 8) {
                                        ChoiceChip(title: "全部", selected: draft[group.id] == nil) { draft.removeValue(forKey: group.id) }
                                        ForEach(group.options.filter { !$0.id.isEmpty }, id: \.id) { option in ChoiceChip(title: option.name, selected: draft[group.id] == option.id) { if draft[group.id] == option.id { draft.removeValue(forKey: group.id) } else { draft[group.id] = option.id } } }
                                    }
                                }
                            }
                        }
                        if groups.isEmpty && !filtersLoading && filtersError == nil { Text("当前类型暂无更多筛选条件。").foregroundStyle(model.appearance.muted) }
                    }
                }.padding(20)
            }.appBackground(model.appearance).navigationTitle("筛选").navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("取消") { filtersVisible = false } } }
                .safeAreaInset(edge: .bottom) { HStack(spacing: 12) { Button("重置") { draft = [:] }.buttonStyle(.bordered).frame(maxWidth: .infinity); Button("查看结果") { selection = draft; filtersVisible = false; load(reset: true) }.buttonStyle(.borderedProminent).frame(maxWidth: .infinity) }.tint(model.appearance.accent).controlSize(.large).padding().background(model.appearance.surface) }
        }.presentationDetents([.medium, .large]).presentationDragIndicator(.visible)
    }

    private func load(reset: Bool = false) { let kind = genre, filters = selection; loader.load(reset: reset) { try await DramaAPI.shared.browse(genre: kind, filters: filters, offset: $0) } }
    private func loadFilters() async {
        filtersLoading = true; filtersError = nil
        let selected = genre
        do { let result = try await DramaAPI.shared.filters(genre: selected); guard !Task.isCancelled, selected == genre else { return }; groups = result; filtersLoading = false }
        catch { guard !Task.isCancelled, selected == genre else { return }; filtersError = friendlyError(error); groups = []; filtersLoading = false }
    }
}

struct SearchView: View {
    @EnvironmentObject private var model: AppModel
    @StateObject private var loader = CatalogLoader()
    @State private var query = ""
    @State private var submitted = ""
    @State private var suggestions: [String] = []
    @FocusState private var focused: Bool
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack(spacing: 10) {
                    HStack { Image(systemName: "magnifyingglass").foregroundStyle(model.appearance.muted); TextField("搜索剧名或关键词", text: $query).submitLabel(.search).focused($focused).onSubmit(submit); if !query.isEmpty { Button { query = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(model.appearance.muted) }.accessibilityLabel("清空搜索词") } }.padding(13).background(model.appearance.surface, in: RoundedRectangle(cornerRadius: 14))
                    Button("搜索", action: submit).font(.subheadline.bold()).disabled(query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty).buttonStyle(.borderedProminent).tint(model.appearance.accent)
                }
                if !suggestions.isEmpty {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(suggestions, id: \.self) { suggestion in
                            Button { query = suggestion; submit() } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: "magnifyingglass").font(.footnote).foregroundStyle(model.appearance.muted)
                                    Text(suggestion).font(.subheadline).foregroundStyle(model.appearance.ink).lineLimit(1)
                                    Spacer(minLength: 0)
                                }.frame(minHeight: 44).contentShape(Rectangle())
                            }.buttonStyle(.plain)
                        }
                    }.padding(.horizontal, 12).background(model.appearance.surface, in: RoundedRectangle(cornerRadius: 14))
                }
                if submitted.isEmpty { EmptyStateView(symbol: "magnifyingglass", title: "寻找你的下一部好剧", message: "输入剧名或关键词，发现喜欢的故事。") }
                else {
                    SectionHeading(title: "“\(submitted)”的结果", subtitle: "\(loader.dramas.count) 部")
                    LazyVStack(spacing: 12) { ForEach(loader.dramas) { drama in DramaListRow(drama: drama).onAppear { loader.itemAppeared(drama) { load() } } } }
                    if loader.dramas.isEmpty && !loader.isLoading && loader.error == nil { EmptyStateView(symbol: "doc.text.magnifyingglass", title: "没有找到相关短剧", message: "换一个关键词再试试。") }
                    LoadMoreView(loader: loader) { load(reset: loader.dramas.isEmpty) }
                }
            }.padding(20)
        }.navigationTitle("搜索").navigationBarTitleDisplayMode(.inline).appBackground(model.appearance).onDisappear { focused = false }
            // Optional help while typing: a failure simply shows no suggestions.
            .task(id: query) {
                let value = query.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !value.isEmpty, value != submitted else { suggestions = []; return }
                try? await Task.sleep(nanoseconds: 250_000_000)
                guard !Task.isCancelled else { return }
                let rows = (try? await DramaAPI.shared.suggestions(query: value)) ?? []
                if !Task.isCancelled { suggestions = rows }
            }
    }
    private func submit() { let value = query.trimmingCharacters(in: .whitespacesAndNewlines); guard !value.isEmpty else { return }; suggestions = []; focused = false; submitted = value; load(reset: true) }
    private func load(reset: Bool = false) { let value = submitted; loader.load(reset: reset) { try await DramaAPI.shared.search(query: value, offset: $0) } }
}

struct DramaListRow: View {
    let drama: Drama
    @EnvironmentObject private var model: AppModel
    var body: some View {
        NavigationLink { DetailView(drama: drama) } label: {
            HStack(alignment: .top, spacing: 14) {
                PosterView(drama: drama).frame(width: 88)
                VStack(alignment: .leading, spacing: 9) {
                    Text(drama.title).font(.headline).foregroundStyle(model.appearance.ink).lineLimit(2)
                    if drama.episodeCount > 0 { Text("全 \(drama.episodeCount) 集").font(.caption).foregroundStyle(model.appearance.accent) }
                    Text(drama.summary.isEmpty ? "点开查看剧集，开启一段新故事。" : drama.summary).font(.caption).foregroundStyle(model.appearance.muted).lineLimit(3)
                    Label("查看选集", systemImage: "play.circle").font(.caption.weight(.semibold)).foregroundStyle(model.appearance.accent)
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.padding(12).background(model.appearance.surface, in: RoundedRectangle(cornerRadius: 17))
        }.buttonStyle(.plain)
    }
}
