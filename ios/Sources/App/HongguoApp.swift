import SwiftUI

@main
struct HongguoApp: App {
    /// Supplies the orientation lock used by 全屏观看.
    @UIApplicationDelegateAdaptor(HongguoAppDelegate.self) private var appDelegate
    @StateObject private var model: AppModel
    @StateObject private var library = LibraryStore.shared
    /// The default cache is small; covers are preloaded into it, and are about 50 KB each.
    init() {
        URLCache.shared = URLCache(memoryCapacity: 32 * 1024 * 1024, diskCapacity: 200 * 1024 * 1024)
        let appModel = AppModel()
        _model = StateObject(wrappedValue: appModel)
        #if DEBUG && targetEnvironment(simulator)
        if ProcessInfo.processInfo.arguments.contains("-debug.loadingDelayDemo") { return }
        #endif
        HomeFeedStore.warmConnections()
    }
    var body: some Scene {
        WindowGroup {
            #if DEBUG && targetEnvironment(simulator)
            if ProcessInfo.processInfo.arguments.contains("-debug.loadingDelayDemo") {
                LoadingDelayDemo()
            } else {
                RootView().environmentObject(model).environmentObject(library)
            }
            #else
            RootView().environmentObject(model).environmentObject(library)
            #endif
        }
    }
}

struct RootView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var library: LibraryStore
    @Environment(\.colorScheme) private var systemScheme
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("hasChosenTheme") private var hasChosenTheme = false
    @State private var welcomeVisible = false
    @State private var pendingTheme = AppTheme.warm

    var body: some View {
        tabs
        .fullScreenCover(item: $model.playback) { request in PlayerScreen(request: request, model: model).environmentObject(library) }
        .overlay { openingOverlay }
        .alert("暂时无法播放", isPresented: openErrorVisible) { Button("好") { model.openError = nil } } message: { Text(model.openError ?? "") }
        .sheet(isPresented: $welcomeVisible, onDismiss: { hasChosenTheme = true }) { themeWelcome }
        .onChange(of: model.windowStyle) { _, _ in model.applyWindowStyle() }
        .onAppear { model.startAppearanceTracking(); if !hasChosenTheme { pendingTheme = model.theme; welcomeVisible = true } }
        .onChange(of: systemScheme) { _, _ in model.refreshSystemAppearance() }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { library.flush() }
            if phase == .background {
                model.home.background()
                SwipeTimingStore.shared.flush()
            }
            if phase == .active { model.startAppearanceTracking(); AccountService.shared.resumePendingUploads() }
        }
        .task { if AccountService.shared.hasCredentials { await AccountService.shared.verify() } }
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

    private var themeWelcome: some View {
        NavigationStack {
            ScrollView { VStack(alignment: .leading, spacing: 18) { Text("选择喜欢的界面风格").font(.title2.bold()).foregroundStyle(model.appearance.ink); Text("三种风格，同样精彩。之后可在「我的 › 设置 › 主题样式」随时切换。").font(.subheadline).foregroundStyle(model.appearance.muted); ForEach(AppTheme.allCases) { theme in Button { pendingTheme = theme } label: { ThemePreview(theme: theme, selected: pendingTheme == theme) }.buttonStyle(.plain) }; Button { model.theme = pendingTheme; hasChosenTheme = true; welcomeVisible = false } label: { Text("开始发现好故事").font(.headline).frame(maxWidth: .infinity).padding(.vertical, 8) }.buttonStyle(.borderedProminent).tint(model.appearance.accent); Button("暂不选择，保持当前风格") { hasChosenTheme = true; welcomeVisible = false }.font(.caption).frame(maxWidth: .infinity).foregroundStyle(model.appearance.muted) }.padding(22) }.background(model.appearance.background).toolbar { ToolbarItem(placement: .confirmationAction) { Button("稍后") { hasChosenTheme = true; welcomeVisible = false } } }
        }.presentationDragIndicator(.visible)
    }
}
