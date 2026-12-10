import SwiftUI

enum AppTab: String, CaseIterable, Hashable {
    case home, library, search, settings
}

/// Root container. Apple Books keeps a three-zone structure on iPhone:
/// Home (currently reading), Library (the grid), Search.
/// The project intentionally has no Book Store and no Audiobooks.
struct RootView: View {
    @AppStorage("bookself.selectedTab") private var storedTab: String = AppTab.home.rawValue
    /// 上次停留的 Tab 在 `init` 里就读回来：以前写死 `.home`、等到 `onAppear` 才回填，
    /// 首帧已经画了首页，用户会看到「先闪首页，再跳到上次的 Tab」。
    @State private var selection: AppTab
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.scenePhase) private var scenePhase
    @EnvironmentObject private var library: LibraryStore

    init() {
        let stored = UserDefaults.standard.string(forKey: "bookself.selectedTab")
        _selection = State(initialValue: AppTab(rawValue: stored ?? "") ?? .home)
    }

    var body: some View {
        TabView(selection: $selection) {
            HomeView()
                .tabItem { Label("首页", systemImage: "house") }
                .tag(AppTab.home)
            LibraryView()
                .tabItem { Label("书库", systemImage: "books.vertical") }
                .tag(AppTab.library)
            SearchView()
                .tabItem { Label("搜索", systemImage: "magnifyingglass") }
                .tag(AppTab.search)
            SettingsView()
                .tabItem { Label("设置", systemImage: "gearshape") }
                .tag(AppTab.settings)
        }
        .onChange(of: selection) { _, newValue in
            storedTab = newValue.rawValue
        }
        .tint(.primary)
        // 前台被动同步：启动即注册并跑一次，之后每 ~3 分钟推 pending / 拉记录、
        // 阅读计划与 home.json。阅读页退出 / 进后台的即时上传由协调器自己的队列完成。
        .task { ReaderSyncCoordinator.shared.attach(library: library) }
        .onChange(of: scenePhase) { _, phase in
            ReaderSyncCoordinator.shared.setForegroundActive(phase == .active)
        }
    }
}

#Preview {
    RootView()
        .environmentObject(LibraryStore.preview)
}
