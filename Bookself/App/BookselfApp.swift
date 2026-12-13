import SwiftUI
import CoreText

@main
struct BookselfApp: App {
    @StateObject private var library: LibraryStore
    /// 整个 App 界面的深浅色。与阅读页自己的 `bookself.reader.appearance` 分开存储，
    /// 互不影响：这里只改 App 界面，阅读页书页配色仍由 ReaderView 自己控制。
    @AppStorage("bookself.appearanceMode") private var appearanceMode = "system"

    init() {
        // 排序方式必须在首帧前就进内存：`LibraryStore` 的默认值是「最近阅读」，
        // 只靠 `LibraryView.onAppear` 回读会让首帧网格和「排序方式」选择器先显示
        // 旧顺序再跳一次（用户上次选的是书名排序时尤其明显）。
        // 读取口径与书库页的 `@AppStorage` 共用 `LibrarySortPreference` 的 key。
        let store = LibraryStore()
        if let stored = LibrarySortPreference.stored(), store.sortOrder != stored {
            store.sortOrder = stored
        }
        _library = StateObject(wrappedValue: store)
        // 随包的 OFL 楷体（霞鹜文楷）不写进 Info.plist 的 UIAppFonts，
        // 启动时用 CoreText 动态注册。分页测量、正文渲染、预览共用同一款字。
        BundledFonts.registerAll()
        // 用户导入的字体（仓耳今楷04 等）同样不写进 Info.plist：每次启动重新扫描
        // Application Support/ReaderFonts 并注册，升级 / 重启后仍然可用。
        ReaderFontLibrary.shared.registerInstalledFonts()
        #if DEBUG
        ReaderFontLibrary.runDebugImportIfRequested()
        #endif
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(library)
                .modifier(UpdateCheckLifecycle())
                // 只设「首选」配色，不写 \.colorScheme 硬环境，避免连带改掉阅读页书页主题。
                .preferredColorScheme(schemeFor(appearanceMode))
                // 启动时异步同步一次服务器书库：本地缓存只存了上次看到的书架，
                // 不刷新的话「服务器上新加的书」要等用户手动进设置页才会出现。
                // 这是自动行为，不是用户点击：`LaunchRefresh.intent` 固定
                // `.automatic`（单测 `testLaunchRefreshEntryStaysAutomatic` 锁死），
                // 否则饱和时它不仅绕开自动恢复预算，还会给用户显示
                // 「这是你手动发起的操作」这种与事实相反的提示（P2-B）。
                .task { await LaunchRefresh.run(library: library) }
        }
    }

    private func schemeFor(_ mode: String) -> ColorScheme? {
        switch mode {
        case "light": return .light
        case "dark": return .dark
        default: return nil
        }
    }
}

/// 随包字体注册（OFL 楷体「霞鹜文楷」）。
enum BundledFonts {
    static func registerAll() {
        let candidates = [
            Bundle.main.url(forResource: "LXGWWenKai-Regular", withExtension: "ttf"),
            Bundle.main.url(forResource: "LXGWWenKai-Regular", withExtension: "ttf", subdirectory: "Fonts"),
        ].compactMap { $0 }
        for url in candidates {
            var error: Unmanaged<CFError>?
            _ = CTFontManagerRegisterFontsForURL(url as CFURL, .process, &error)
            if let error {
                NSLog("Bookself: 字体注册失败 \(url.lastPathComponent): \(error.takeRetainedValue())")
            }
        }
        #if DEBUG
        NSLog("Bookself fonts: LXGW=\(UIFont(name: "LXGWWenKai-Regular", size: 12) != nil) kaitiFamily=\(BookPaginator.isFamilyAvailable("kaiti")) tsanger=\(BookPaginator.isFamilyAvailable("tsangerJinKai04"))")
        #endif
    }
}
