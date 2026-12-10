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
    }
}

#Preview {
    RootView()
        .environmentObject(LibraryStore.preview)
}
