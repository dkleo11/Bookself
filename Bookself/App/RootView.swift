import SwiftUI

enum AppTab: String, CaseIterable, Hashable {
    case home, library, search, settings
}

/// Root container. Apple Books keeps a three-zone structure on iPhone:
/// Home (currently reading), Library (the grid), Search.
/// The project intentionally has no Book Store and no Audiobooks.
struct RootView: View {
    @AppStorage("bookself.selectedTab") private var storedTab: String = AppTab.home.rawValue
    @State private var selection: AppTab = .home
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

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
        .onAppear {
            selection = AppTab(rawValue: storedTab) ?? .home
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
