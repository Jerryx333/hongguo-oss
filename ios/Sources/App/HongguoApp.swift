import SwiftUI

@main
struct HongguoApp: App {
    /// Supplies the orientation lock used by 全屏观看.
    @UIApplicationDelegateAdaptor(HongguoAppDelegate.self) private var appDelegate
    @StateObject private var model: AppModel
    @StateObject private var library = LibraryStore.shared
    /// The default cache is small; covers are preloaded into it, and are about 50 KB each.
    init() {
        let launch = SwipeMeasurement(kind: "launch")
        URLCache.shared = URLCache(memoryCapacity: 32 * 1024 * 1024, diskCapacity: 200 * 1024 * 1024)
        let appModel = AppModel()
        _model = StateObject(wrappedValue: appModel)
        #if DEBUG && targetEnvironment(simulator)
        if ProcessInfo.processInfo.arguments.contains("-debug.loadingDelayDemo") { return }
        #endif
        if appModel.theme == .immersive {
            appModel.home.load(feed: HomeFeedStore.recommended, reset: true, launch: launch)
        } else {
            HomeFeedStore.warmConnections()
        }
    }
    var body: some Scene {
        WindowGroup {
            #if DEBUG && targetEnvironment(simulator)
            if ProcessInfo.processInfo.arguments.contains("-debug.loadingDelayDemo") {
                LoadingDelayDemo()
            } else {
                RootView(home: model.home).environmentObject(model).environmentObject(library)
            }
            #else
            RootView(home: model.home).environmentObject(model).environmentObject(library)
            #endif
        }
    }
}

struct RootView: View {
    @ObservedObject var home: HomeFeedStore
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var library: LibraryStore
    @Environment(\.colorScheme) private var systemScheme
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        tabs
        .fullScreenCover(item: $model.playback) { request in PlayerScreen(request: request, model: model).environmentObject(library) }
        .overlay { openingOverlay }
        .alert("暂时无法播放", isPresented: openErrorVisible) { Button("好") { model.openError = nil } } message: { Text(model.openError ?? "") }
        .onChange(of: model.windowStyle) { _, _ in model.applyWindowStyle() }
        .onAppear { model.startAppearanceTracking() }
        .onChange(of: systemScheme) { _, _ in model.refreshSystemAppearance() }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { library.flush() }
            if phase == .background {
                model.home.background()
                SwipeTimingStore.shared.flush()
            }
            if phase == .active {
                model.startAppearanceTracking()
                model.home.becameActive()
                if !home.launchPending { AccountService.shared.resumePendingUploads() }
            }
        }
        .onChange(of: model.tab) { _, tab in if tab != 0 { model.home.finishLaunch() } }
        .task(id: home.launchPending) {
            guard !home.launchPending, scenePhase != .background else { return }
            AccountService.shared.resumePendingUploads()
            if AccountService.shared.hasCredentials { await AccountService.shared.verify() }
        }
    }

    // Kept out of `body`: the release runner's compiler times out type-checking long inline modifier chains.
    private var tabs: some View {
        let immersive = model.appearance == .immersive
        return TabView(selection: $model.tab) {
            stack { HomeView(loader: model.home.loader, home: model.home) }.tabItem { Label("首页", systemImage: "house") }.tag(0)
            stack { DiscoverView() }.tabItem { Label(immersive ? "剧场" : "发现", systemImage: "safari") }.tag(1)
            stack { LibraryView() }.tabItem { Label(immersive ? "追剧" : "片单", systemImage: "rectangle.stack") }.tag(2)
            stack { MyView(home: model.home) }.tabItem { Label("我的", systemImage: "person.crop.circle") }.tag(3)
        }
        .tint(model.appearance.accent)
        .toolbarBackground(model.appearance.background, for: .tabBar)
        .toolbarBackground(.visible, for: .tabBar)
        .environment(\.colorScheme, model.isDark ? .dark : .light)
    }
    private var openingOverlay: some View {
        ZStack {
            if model.openingDramaID != nil {
                Color.clear.ignoresSafeArea().contentShape(Rectangle())
            }
            if model.openError == nil {
                DelayedLoading(waiting: model.openingDramaID != nil, announcement: "正在获取选集") {
                    ZStack {
                        Color.black.opacity(0.12).ignoresSafeArea()
                        ProgressView("正在获取选集…").padding(23)
                            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 19))
                    }
                }
            }
        }
    }
    private var openErrorVisible: Binding<Bool> { Binding(get: { model.openError != nil }, set: { if !$0 { model.openError = nil } }) }

    private func stack<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        NavigationStack { content().navigationDestination(for: Drama.self) { DetailView(drama: $0) } }
    }
}
