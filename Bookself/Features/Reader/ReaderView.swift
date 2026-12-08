import SwiftUI
import UIKit
import os

/// 「小回跳钮」的目标位置：页码 + 跨排版 locator（换字号/重排后优先按 locator 落页）。
struct ReaderJumpBackAnchor {
    let pageIndex: Int
    let locator: String?
}

/// Reader screen modelled on Apple Books (Leo's device screenshots):
/// - iPhone: single page, 48pt margins, running-head in the chrome, page label at bottom.
/// - iPad landscape: two-page spread with running heads, per-page numbers and a gutter progress bar.
/// - Tap the middle to toggle chrome, tap edges / swipe to turn pages.
/// - "…" opens 主题与设定.
struct ReaderView: View {
    let book: Book
    @EnvironmentObject private var library: LibraryStore

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var menuGlassNamespace

    @State private var pageIndex = 0
    @State private var chromeVisible = true
    @State private var showSettings = false
    @AppStorage("bookself.reader.theme") private var themeRaw = ReaderTheme.original.rawValue
    @AppStorage("bookself.reader.fontSize") private var fontSizeStored: Double = 20
    @AppStorage("bookself.reader.lineHeight") private var lineMultiplierStored: Double = 2.0
    @AppStorage("bookself.reader.charSpacing") private var characterSpacingStored: Double = 0
    @AppStorage("bookself.reader.kerning") private var kerningStored: Double = 0
    @AppStorage("bookself.reader.pageMargin") private var pageMarginStored: Double = 0.02
    @AppStorage("bookself.reader.bold") private var customBold = false
    @AppStorage("bookself.reader.appearance") private var appearanceRaw = "system"
    @AppStorage("bookself.reader.customFont") private var customFontRaw = "system"
    /// 字体目录版本号（导入 / 删除字体后自增）：同一字体 id 重新导入也要触发重排。
    @AppStorage(ReaderFontLibrary.revisionKey) private var fontRevisionStored = 0
    @AppStorage("bookself.reader.customAlignment") private var customAlignmentRaw = "left"
    @AppStorage("bookself.reader.allowJustify") private var allowJustifyRaw = 1
    @AppStorage("bookself.reader.pageTurn") private var pageTurnRaw = PageTurnMode.slide.rawValue

    @State private var showCustomTheme = false
    @State private var showReaderMenu = false
    // Card-slide state. `dragOffset` is the live horizontal travel of the
    // current page card; `isTurning` means the destination page is mounted
    // underneath; `isSettling` covers the release animation so a second drag
    // cannot interrupt it. `turnFrom`/`turnTo` only commit at the end.
    @State private var dragOffset: CGFloat = 0
    @State private var isDraggingPage = false
    @State private var dragLockedOut = false
    @State private var isTurning = false
    @State private var isSettling = false
    @State private var turnFromIndex = 0
    @State private var turnToIndex = 0
    @State private var fadeProgress: CGFloat = 0
    /// 每次翻页收尾的令牌。0.19/0.21/0.23/0.29 秒的延时闭包会捕获它，触发时
    /// 令牌不匹配就什么都不做——旧翻页（或已经关闭的阅读页）绝不能改写新状态。
    @State private var turnToken = 0
    /// 正在收尾的这次翻页最终是「落定」还是「弹回」；视图消失时用它立即结算。
    @State private var pendingTurnCommit = false
    /// 选区/菜单活跃时禁止翻页拖拽，避免和 UITextView 的长按选字抢手势。
    @State private var textInteractionActive = false
    @State private var readingStartedAt: Date?
    @State private var bookmarks: [BookBookmark] = []
    @State private var toast: String?
    @State private var toastTask: Task<Void, Never>?

    // MARK: 真实正文 + 记录路由
    /// 解析出的真实页内容（nil = 还在排版）。示例文本只在解析失败/没有文件时回退。
    @State private var loadedPages: [String]?
    @State private var isPreparingBook = true
    /// 带链接/锚点的章节数据（分页原料）。
    @State private var parsedBook: ParsedBook?
    /// 真实分页结果（nil 时退回「一章一页」的旧行为）。
    @State private var paginated: BookPaginator.Result?
    /// 还有一次「按记录恢复位置」没落定：分页完成（口径变成「页」而不是「章」）后才算。
    @State private var awaitingPageRestore = false
    /// 记录里的进度比例：页码越界 / 记录只写了进度时用它换算恢复位置。
    @State private var recordProgress: Double = 0
    /// 用户动作（翻页 / 内部链接 / 搜索结果）引发的页号变更。
    /// `.onChange(of: pageIndex)` 只有命中它才写进度：恢复落页、旋转 / 改字号重排、
    /// 排版完成后补落页都是程序化改页，写进记录就是污染（详见 ReaderPageLogic）。
    @State private var userPageChange: Int?
    /// 这次打开真的翻过页：退出 / 进后台时才把进度写进记录。
    @State private var userMovedPage = false
    /// 已算过的分页签名：翻页时 `singleBody` 会重建，避免每翻一页都重排整本。
    @State private var lastPaginationKey = ""
    /// 进入带锚点的目标页后要滚动到的页内偏移。
    @State private var scrollTarget: (page: Int, offset: Int)?
    /// 点内部链接跳转前的来路页号，供「返回」用。
    @State private var jumpBackStack: [Int] = []
    /// 10 秒滚动窗口内的用户主动翻页事件：累计 > 10 页时提供「回跳」。
    @State private var turnEvents: [ReaderPageLogic.TurnEvent] = []
    /// 「小回跳钮」的目标：快速翻页批次开始页 / 进度拖动前页。锚点优先用跨排版 locator。
    @State private var jumpBackAnchor: ReaderJumpBackAnchor?
    /// 进度条拖动预览位置（0...1）；nil = 未在拖动。
    @State private var scrubFraction: Double?
    /// 进度拖动开始前的页号：提交后「回到拖动前位置」用它设跳回锚点。
    @State private var scrubPrePage: Int?
    /// 本次拖动已被判定为竖滑而取消，结束后不再提交。
    @State private var scrubCanceled = false
    /// 服务器书没下载到本机：整页提示下载，不再拿示例文本冒充正文。
    @State private var contentUnavailableMessage: String?
    /// 记录里的页号（1 基）。页面解析完成后再落到 pageIndex。
    @State private var recordPageNumber: Int?
    /// 记录里的跨排版定位串（章节 key + 章内字符偏移 + 可校验片段）。
    /// 新记录优先用它恢复；解析失败（旧记录 / 章节被重新解析）才回退页号/进度。
    @State private var recordLocator: String?
    /// 阅读页版心的唯一真源：分页、正文框、页脚全部从这里算。
    /// 这里只要有一处和视图不一致，就会出现「最后一行被切掉半截」。
    private struct ReaderPageMetrics: Equatable {
        let pageSize: CGSize
        let horizontalInset: CGFloat
        let topInset: CGFloat
        let bottomInset: CGFloat

        static func phone(size: CGSize, pageMargin: CGFloat) -> ReaderPageMetrics {
            ReaderPageMetrics(
                pageSize: size,
                horizontalInset: 48 + size.width * pageMargin,
                topInset: 52,
                bottomInset: ReaderFooterLayout.buttonBottomInset + ReaderFooterLayout.buttonSize + 24
            )
        }

        var textWidth: CGFloat { max(pageSize.width - horizontalInset * 2, 1) }
        var textHeight: CGFloat { max(pageSize.height - topInset - bottomInset, 1) }
        var textRect: CGRect {
            CGRect(x: horizontalInset, y: topInset, width: textWidth, height: textHeight)
        }
    }
    /// 选区/标注变化前后的指纹：只在真的变了才推记录，避免每次收起菜单都写一次服务器。
    @State private var lastAnnotationSignature = ""
    /// 服务器未配置、记录临时存在本机时的提示（只提示一次）。
    @State private var didShowLocalFallbackNotice = false

    private var theme: ReaderTheme { ReaderTheme(rawValue: themeRaw) ?? .original }
    private var fontSize: CGFloat { Self.clamped(fontSizeStored, 14...32) }
    private var lineMultiplier: CGFloat { Self.clamped(lineMultiplierStored, 1...3) }
    private var characterSpacing: CGFloat { Self.clamped(characterSpacingStored, 0...10) }
    private var kerning: CGFloat { Self.clamped(kerningStored, 0...5) }
    private var pageMargin: CGFloat { Self.clamped(pageMarginStored, 0...0.10) }

    /// @AppStorage 里的排版参数可能来自旧版本或手改的 plist：NaN / 越界值会让
    /// 正文行高、页边完全失控（面板上的滑块也会卡在范围外）。读取时统一夹到
    /// 控件自己的合法区间，写回仍然按用户操作走。
    private static func clamped(_ value: Double, _ range: ClosedRange<CGFloat>) -> CGFloat {
        let raw = CGFloat(value)
        guard raw.isFinite else { return range.lowerBound }
        return min(max(raw, range.lowerBound), range.upperBound)
    }
    /// Old installs may still hold "curl"/"scroll" in UserDefaults; anything
    /// that is not a current mode falls back to the card slide.
    private var pageTurn: PageTurnMode { PageTurnMode(rawValue: pageTurnRaw) ?? .slide }
    private var pageTurnBinding: Binding<PageTurnMode> {
        Binding(get: { pageTurn }, set: { pageTurnRaw = $0.rawValue })
    }

    /// Monotonic curves only — no spring, no overshoot. Fade keeps its original 0.2s.
    private var turnDuration: TimeInterval { pageTurn == .fade ? 0.2 : 0.34 }
    private var turnAnimation: Animation {
        pageTurn == .fade
            ? .easeInOut(duration: 0.2)
            : .timingCurve(0.22, 0.61, 0.36, 1, duration: 0.34)
    }

    private var forcedScheme: ColorScheme? {
        switch appearanceRaw {
        case "dark": return .dark
        case "light": return .light
        default: return nil
        }
    }

    private var themeBinding: Binding<ReaderTheme> {
        Binding(get: { theme }, set: { themeRaw = $0.rawValue })
    }
    private var fontSizeBinding: Binding<CGFloat> {
        Binding(get: { fontSize }, set: { fontSizeStored = Double($0) })
    }
    private var lineMultiplierBinding: Binding<CGFloat> {
        Binding(get: { lineMultiplier }, set: { lineMultiplierStored = Double($0) })
    }
    private var characterSpacingBinding: Binding<CGFloat> {
        Binding(get: { characterSpacing }, set: { characterSpacingStored = Double($0) })
    }
    private var kerningBinding: Binding<CGFloat> {
        Binding(get: { kerning }, set: { kerningStored = Double($0) })
    }
    private var pageMarginBinding: Binding<CGFloat> {
        Binding(get: { pageMargin }, set: { pageMarginStored = Double($0) })
    }
    private var forcedSchemeBinding: Binding<ColorScheme?> {
        Binding(
            get: { forcedScheme },
            set: { newValue in
                switch newValue {
                case .dark: appearanceRaw = "dark"
                case .light: appearanceRaw = "light"
                default: appearanceRaw = "system"
                }
            }
        )
    }

    /// 正文页：本机书读 `Documents/Books`，服务器书读 BookCache；都拿不到时才由
    /// `loadContent()` 回退示例文本（并在页首标《示例内容》）。
    private var pages: [String] {
        if let paginated, !paginated.pages.isEmpty {
            return paginated.pages.map(\.text)
        }
        return loadedPages ?? [""]
    }

    /// 有真实内容才允许写进度：整页「尚未下载」时不能把 progress 写成 100%。
    private var isContentAvailable: Bool {
        contentUnavailableMessage == nil && loadedPages != nil
    }

    private var currentPageNumber: Int { pageIndex + 1 }

    // MARK: 跨排版定位（章节 key + 章内字符偏移）

    /// 章节数组下标 → 章节稳定 key（空 key 的兜底与 BookPaginator 同一口径）。
    private var chapterKeys: [String] {
        guard let parsedBook else { return [] }
        return parsedBook.chapters.enumerated().map {
            $0.element.key.isEmpty ? "idx/\($0.offset)" : $0.element.key
        }
    }

    private func chapterKey(forPage index: Int) -> String {
        if let paginated, paginated.pages.indices.contains(index) {
            return paginated.pages[index].chapterKey
        }
        if chapterKeys.indices.contains(index) { return chapterKeys[index] }
        return "idx/\(index)"
    }

    private func chapterOffset(forPage index: Int) -> Int {
        if let paginated, paginated.pages.indices.contains(index) {
            return paginated.pages[index].startOffset
        }
        return 0
    }

    /// 当前排版的页锚点表：只依赖「章节 key + 章内起点 + 页长」，与 UI 无关。
    private func pageAnchors() -> [ReaderLocator.PageAnchor] {
        if let paginated, !paginated.pages.isEmpty {
            return paginated.pages.map {
                ReaderLocator.PageAnchor(
                    chapterKey: $0.chapterKey,
                    startOffset: $0.startOffset,
                    length: ($0.text as NSString).length
                )
            }
        }
        guard let parsedBook else { return [] }
        return parsedBook.chapters.enumerated().map { index, chapter in
            ReaderLocator.PageAnchor(
                chapterKey: chapter.key.isEmpty ? "idx/\(index)" : chapter.key,
                startOffset: 0,
                length: (chapter.text as NSString).length
            )
        }
    }

    /// 页首可校验片段：从页文本开头截一小段（折空白），另一端用它纠正偏移。
    private func pageLocator(_ index: Int) -> String? {
        guard parsedBook != nil, pages.indices.contains(index) else { return nil }
        let key = chapterKey(forPage: index)
        guard !key.isEmpty else { return nil }
        return ReaderLocator.encode(
            chapterKey: key,
            offset: chapterOffset(forPage: index),
            length: 0,
            quote: ReaderLocator.snippet(of: pages[index], at: 0, limit: 32)
        )
    }

    /// 记录里的跨排版定位串 → 当前排版的页下标；解析不出/片段对不上返回 nil。
    private func pageFromRecordLocator() -> Int? {
        guard let raw = recordLocator,
              case .chapter(let key, let offset, _, let quote) = ReaderLocator.parse(raw),
              let parsedBook,
              let chapterIndex = chapterKeys.firstIndex(of: key) else { return nil }
        let text = parsedBook.chapters[chapterIndex].text
        guard let resolved = ReaderLocator.resolveOffset(
            chapterText: text, recordedOffset: offset, quote: quote
        ) else { return nil }
        return ReaderLocator.pageIndex(chapterKey: key, offset: resolved, anchors: pageAnchors())
    }

    /// 书签 → 当前排版的页下标。新书签按章节偏移解析，旧书签保留页码口径。
    private func bookmarkPageIndex(_ bookmark: BookBookmark) -> Int? {
        if case .chapter(let key, let offset, _, let quote)? = ReaderLocator.parse(bookmark.locator),
           let parsedBook,
           let chapterIndex = chapterKeys.firstIndex(of: key) {
            let text = parsedBook.chapters[chapterIndex].text
            let resolved = ReaderLocator.resolveOffset(
                chapterText: text, recordedOffset: offset, quote: quote
            ) ?? offset
            if let page = ReaderLocator.pageIndex(chapterKey: key, offset: resolved, anchors: pageAnchors()) {
                return page
            }
        }
        if case .legacyPage(let page, _, _)? = ReaderLocator.parse(bookmark.locator), page > 0 {
            return min(max(page - 1, 0), max(pages.count - 1, 0))
        }
        if let page = bookmark.page, page > 0 {
            return min(max(page - 1, 0), max(pages.count - 1, 0))
        }
        return nil
    }

    /// 真正分好页了吗：nil / 空结果时页面退回「一章一页」，这种页必须能页内滚动。
    private var hasPagination: Bool {
        if let paginated, !paginated.pages.isEmpty { return true }
        return false
    }

    private var isCurrentPageBookmarked: Bool {
        bookmarks.contains { bookmarkPageIndex($0) == pageIndex }
    }

    var body: some View {
        GeometryReader { geo in
            let spread = sizeClass == .regular && geo.size.width > geo.size.height
            let metrics = ReaderPageMetrics.phone(size: geo.size, pageMargin: pageMargin)
            ZStack {
                theme.background(colorScheme).ignoresSafeArea()

                if isPreparingBook || (awaitingPageRestore && contentUnavailableMessage == nil) {
                    // 解析正文期间先显示「正在排版…」：不先挂载正文视图，
                    // 选区/标注的首次读取才能读到从记录里恢复的那份。
                    VStack(spacing: 14) {
                        ProgressView()
                            .tint(.secondary)
                        Text("正在排版…")
                            .font(.system(size: 15))
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let contentUnavailableMessage {
                    contentUnavailableView(contentUnavailableMessage)
                } else {
                    pageDeck(size: geo.size, spread: spread)
                    .contentShape(Rectangle())
                    .simultaneousGesture(
                        SpatialTapGesture().onEnded { value in
                            handleTap(value.location, size: geo.size)
                        }
                    )
                    // Simultaneous, so the body UITextView keeps its own long-press
                    // selection and drag handles; only horizontal-dominant drags
                    // are allowed to move the page card.
                    .simultaneousGesture(
                        DragGesture(minimumDistance: 12)
                            .onChanged { value in
                                handleDragChanged(value, size: geo.size, spread: spread)
                            }
                            .onEnded { value in
                                handleDragEnded(value, size: geo.size, spread: spread)
                            }
                    )

                    if chromeVisible {
                        chrome(spread: spread)
                            .transition(.opacity)
                    }

                    footer(spread: spread, availableWidth: geo.size.width)
                        .zIndex(2)

                    readerMenus
                        .zIndex(3)

                    if showCustomTheme {
                        customThemeOverlay
                            .transition(.opacity)
                            .zIndex(5)
                    }
                }

                if let toast {
                    Text(toast)
                        .font(.system(size: 13, weight: .medium))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(.regularMaterial, in: Capsule())
                        .padding(.top, 52)
                        .frame(maxHeight: .infinity, alignment: .top)
                        .transition(.opacity)
                        .zIndex(6)
                }
            }
            .task(id: paginationKey(metrics: metrics, spread: spread)) {
                await repaginate(metrics: metrics, spread: spread)
            }
        }
        .preferredColorScheme(forcedScheme)
        .onAppear {
            ScreenBrightness.beginSession()
            startReadingSession()
            // Migrate UserDefaults values from the removed curl/scroll modes.
            if PageTurnMode(rawValue: pageTurnRaw) == nil {
                pageTurnRaw = PageTurnMode.slide.rawValue
            }
            // 上一次退出时记录没写成功（SMB 断线/超时）：本机进度已经保存过，
            // 但要告诉用户「另一台设备看到的是旧进度」，而不是把失败完全吞掉。
            if UserDefaults.standard.bool(forKey: pageSyncFailedKey) {
                UserDefaults.standard.set(false, forKey: pageSyncFailedKey)
                showToast("上次的阅读进度未能同步到服务器，已保存在本机")
            }
            prepareBook()
            // 用户选的字体需要导入本机文件、而文件已被删除/从未导入：明确提示回退，
            // 不静默伪装。导入入口在「自订主题 → 字体」。
            if ReaderFontCatalog.option(id: customFontRaw)?.supportsImport == true {
                let resolution = ReaderFontLibrary.shared.resolve(
                    familyKey: customFontRaw, bold: customBold, size: fontSize
                )
                if let reason = resolution.fallbackReason {
                    showToast(reason + " · 可在自订主题中导入")
                }
            }
        }
        .onChange(of: pageIndex) { _, newValue in
            // 正常翻页（不是链接跳转）时清掉残留的锚点滚动目标。
            if scrollTarget?.page != newValue { scrollTarget = nil }
            // 只有用户动作引起的改页才写进度。恢复落页 / 旋转重排 / 排版完成后补落页
            // 都可能是用旧排版口径算出来的页号，写进记录会把进度改成错的（最典型是
            // 越界时夹到最后一页 → 100%，整本书被标成已读完）。
            guard userPageChange == newValue else { return }
            userPageChange = nil
            userMovedPage = true
            persistPageProgress(newValue)
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                startReadingSession()
            } else {
                stopReadingSession()
                // 进入后台后 App 可能被系统回收，onDisappear 不一定会再来：
                // 在真正进入 background 时把记录（进度 + 标注）落盘。
                if phase == .background {
                    syncAnnotationsIfNeeded()
                    flushReadingRecord()
                }
            }
        }
        .onDisappear {
            // 关闭阅读页时可能还有一个翻页动画没跑完：先按它即将落定的方向立即结算，
            // 再把页号写回记录。否则延时闭包会在视图消失后改掉 pageIndex，
            // 本地页号与记录就一前一后对不上。
            settlePendingTurn()
            stopReadingSession()
            persistPageProgress(pageIndex)
            syncAnnotationsIfNeeded()
            flushReadingRecord()
            toastTask?.cancel()
            ScreenBrightness.endSession()
        }
    }

    /// 服务器书没有离线副本时的整页提示：明确说清去哪儿下载，不显示示例正文冒充。
    private func contentUnavailableView(_ message: String) -> some View {
        VStack(spacing: 14) {
            Image(systemName: "arrow.down.circle")
                .font(.system(size: 40, weight: .light))
                .foregroundStyle(.tertiary)
            Text("尚未下载到本机")
                .font(.system(size: 19, weight: .semibold))
            Text(message)
                .font(.system(size: 14))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 44)
            Button {
                dismiss()
            } label: {
                Text("返回")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 140, height: 44)
                    .background(BooksTheme.accent, in: Capsule())
            }
            .buttonStyle(.plain)
            .padding(.top, 6)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: Bookmarks

    private func startReadingSession() {
        guard readingStartedAt == nil else { return }
        readingStartedAt = Date()
    }

    private func stopReadingSession() {
        guard let started = readingStartedAt else { return }
        readingStartedAt = nil
        ReadingPlan.recordReading(seconds: Date().timeIntervalSince(started))
    }

    private var pageProgressKey: String {
        "bookself.reader.page.\(book.id.uuidString)"
    }

    // MARK: 正文与记录（按来源路由）

    /// 打开这本书：先恢复记录（含旧 UserDefaults 的一次性种子化），再解析正文，
    /// 最后把页号落到解析结果上。解析期间界面显示「正在排版…」。
    private func prepareBook() {
        guard isPreparingBook, loadedPages == nil else { return }
        Task { @MainActor in
            let route = RecordRouter.route(for: book)
            var record: BookRecord?
            do {
                // 服务器书读侧车时顺带合并本机待重试的进度：断网期间读到的页号
                // 不会退回上一次成功同步的位置。
                record = try await ReaderSyncCoordinator.shared.loadReadingRecord(for: book)
            } catch {
                showToast("读取阅读记录失败：\(error.localizedDescription)")
            }

            // 本机书第一次打开、而记录文件还不存在：用旧 UserDefaults 里的
            // 页码 / 书签 / 标注种子化一次，之后以文件为准。
            if record == nil, (route.origin == .local || route.usedLocalFallback),
               let seeded = LegacyRecordSeed.makeRecord(book: book, key: route.key) {
                do {
                    try await route.backend.save(seeded)
                    record = seeded
                } catch {
                    showToast("创建本机阅读记录失败：\(error.localizedDescription)")
                }
            }

            if let record {
                applyRecord(record)
            } else {
                loadBookmarks()
                if let legacy = LegacyRecordSeed.legacyPageIndex(bookID: book.id) {
                    recordPageNumber = legacy + 1
                }
            }

            let content = await loadContent()
            loadedPages = content.pages
            parsedBook = content.parsed
            contentUnavailableMessage = content.unavailableMessage
            isPreparingBook = false
            applyInitialPage()
            if let message = content.toast { showToast(message) }
            if route.usedLocalFallback, !didShowLocalFallbackNotice {
                didShowLocalFallbackNotice = true
                showToast("服务器未配置，阅读记录暂存在本机")
            }
            // 打开书是最好的重试时机：上次断网留下的待重试记录先补上去，
            // 页号、书签、标注才不会和另一台设备长期分叉。
            if route.origin == .server, !route.usedLocalFallback,
               ReaderSyncCoordinator.shared.state(for: book) == .pending {
                ReaderSyncCoordinator.shared.retryPendingIfNeeded(books: [book], force: true)
            }
        }
    }

    private struct ReaderContent {
        var pages: [String]
        var parsed: ParsedBook? = nil
        var unavailableMessage: String? = nil
        var toast: String? = nil
    }

    /// local → `Documents/Books/<fileName>`；server → BookCache 命中才读，
    /// 未缓存就整页提示下载（绝不拿示例文本冒充正文）。
    private func loadContent() async -> ReaderContent {
        if let cached = await ReaderPageCache.shared.parsedBook(for: book.id) {
            return ReaderContent(pages: cached.chapters.map(\.text), parsed: cached)
        }
        if let cachedPages = await ReaderPageCache.shared.pages(for: book.id) {
            return ReaderContent(pages: cachedPages)
        }
        guard let url = await BookFileLocator.fileURL(for: book) else {
            if book.originResolved == .server {
                return ReaderContent(
                    pages: [""],
                    unavailableMessage: "《\(book.title)》的文件还没有下载到本机。回到详情页点「下载到本机」，保存离线副本后再打开。"
                )
            }
            // 本机书但没有正文文件（历史样书）：回退示例文本，页首标《示例内容》。
            return ReaderContent(pages: Self.markedSamplePages,
                                 toast: "这本书没有正文文件，当前显示的是示例内容")
        }
        let format = book.format
        let parsed = await Task.detached(priority: .userInitiated) {
            BookFileParser.parseBook(at: url, format: format)
        }.value
        if let parsed, !parsed.chapters.isEmpty {
            await ReaderPageCache.shared.store(parsed, for: book.id)
            return ReaderContent(pages: parsed.chapters.map(\.text), parsed: parsed)
        }
        // 兼容路径：只拿到纯文本（无链接）也照常能读。
        let legacy = await Task.detached(priority: .userInitiated) {
            BookFileParser.pages(at: url, format: format)
        }.value
        guard let legacy, !legacy.isEmpty else {
            return ReaderContent(pages: Self.markedSamplePages,
                                 toast: "正文解析失败，当前显示的是示例内容")
        }
        await ReaderPageCache.shared.store(legacy, for: book.id)
        return ReaderContent(pages: legacy)
    }

    /// 记录 → 界面：书签、页号，以及把记录里的重点标示/笔记写回本机 UserDefaults
    ///（正文视图只读那份；之后由 `syncAnnotationsIfNeeded()` 按 id 合并推回记录）。
    private func applyRecord(_ record: BookRecord) {
        bookmarks = record.bookmarks
        if let page = record.page, page > 0 {
            recordPageNumber = page
        }
        recordLocator = record.locator
        // 页码越界 / 记录里只有进度时靠它把位置换算回来（见 restorePosition）。
        recordProgress = record.progress.isFinite ? min(max(record.progress, 0), 1) : 0
        let defaults = UserDefaults.standard
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        if !record.highlights.isEmpty, let data = try? encoder.encode(record.highlights) {
            defaults.set(data, forKey: LegacyRecordSeed.highlightsDefaultsKey(bookID: book.id))
        }
        if !record.notes.isEmpty, let data = try? encoder.encode(record.notes) {
            defaults.set(data, forKey: LegacyRecordSeed.notesDefaultsKey(bookID: book.id))
        }
        lastAnnotationSignature = annotationSignature()
    }

    /// 页内容解析完成后才落页号：解析期间 `pages` 只有占位 1 页，提前 clamp 会丢页号。
    private func applyInitialPage() {
        if parsedBook != nil {
            // 此刻 `pages` 是「章」不是「页」，页数要等分页结果；先只标记待落定。
            awaitingPageRestore = true
            return
        }
        let index: Int
        if recordPageNumber != nil || recordProgress > 0 {
            index = ReaderPageLogic.restorePosition(
                pageNumber: recordPageNumber, progress: recordProgress, pageCount: pages.count
            )
        } else {
            // 还没有记录：沿用旧 key（0 基）里的页号。
            index = LegacyRecordSeed.legacyPageIndex(bookID: book.id) ?? 0
        }
        adoptRestoredPage(index, pageCount: pages.count)
    }

    /// 落定「按记录恢复」的位置：只刷新旧 key 与书库卡片，**不写阅读记录**。
    /// 恢复出的页号可能是另一套排版算出来的，写回去会把用户的进度改成错的。
    private func adoptRestoredPage(_ index: Int, pageCount: Int) {
        let count = max(pageCount, 1)
        let clamped = min(max(index, 0), count - 1)
        // 程序化落页（恢复 / 重排）不进入快速翻页统计。
        turnEvents.removeAll()
        // 整页「尚未下载」时 loadedPages 只是占位空串，绝不能把 0/1 反而写成 100%。
        if isContentAvailable {
            UserDefaults.standard.set(clamped, forKey: pageProgressKey)
            library.markOpened(book, progress: Double(clamped + 1) / Double(count))
        }
        guard clamped != pageIndex else { return }
        pageIndex = clamped
    }

    // MARK: 分页 / 内部链接

    private func paginationKey(metrics: ReaderPageMetrics, spread: Bool) -> String {
        [
            book.id.uuidString,
            spread ? "spread" : "single",
            "\(Int(metrics.textWidth.rounded()))x\(Int(metrics.textHeight.rounded()))",
            "\(fontSize)", "\(lineMultiplier)", "\(characterSpacing)", "\(kerning)",
            customBold ? "bold" : "regular",
            customFontRaw, "fontRev\(fontRevisionStored)", customAlignmentRaw, "\(allowJustifyRaw)", "\(pageMargin)",
            theme.isBold ? "themeBold" : "themeRegular",
            parsedBook == nil ? "noParsed" : "parsed",
        ].joined(separator: "|")
    }

    /// 按实际排版把章节切成页；失败 / iPad 双页时退回「一章一页」。
    private func repaginate(metrics: ReaderPageMetrics, spread: Bool) async {
        guard let parsedBook, !parsedBook.chapters.isEmpty else { return }
        let key = paginationKey(metrics: metrics, spread: spread)
        // 同一套排版参数只算一次：翻页会重建 singleBody，不能每页重排整本。
        if key == lastPaginationKey, paginated != nil || spread { return }
        guard !spread else {
            lastPaginationKey = key
            if paginated != nil { paginated = nil }
            if awaitingPageRestore {
                awaitingPageRestore = false
                // 双页 / 一整章一页时 pages 就是章节数组，页锚点直接由 parsedBook 建。
                let index = pageFromRecordLocator() ?? ReaderPageLogic.restorePosition(
                    pageNumber: recordPageNumber, progress: recordProgress, pageCount: pages.count
                )
                adoptRestoredPage(index, pageCount: pages.count)
            }
            return
        }

        // 与 singleBody 完全一致的版心：直接取 ReaderPageMetrics。
        let width = metrics.textWidth
        guard width > 40 else {
            finishInitialPageWithoutPagination()
            return
        }

        let style = BookPaginator.Style(
            fontSize: fontSize,
            lineSpacing: fontSize * (lineMultiplier - 1),
            tracking: characterSpacing,
            kerning: kerning,
            bold: theme.isBold || customBold,
            fontFamily: customFontRaw,
            justified: customAlignmentRaw == "justified" && allowJustifyRaw != 0
        )

        // TextKit 可能把末行分配给已接近填满的容器，给完整行片段留出余量。
        let height = metrics.textHeight - ceil(BookPaginator.font(style).lineHeight + style.lineSpacing)
        guard height > 80 else {
            finishInitialPageWithoutPagination()
            return
        }

        // 旧位置：优先「章节 + 章内比例」，换字号/换设备后不跳到别的地方。
        let oldChapter: Int?
        let oldFraction: Double
        if let old = paginated, old.pages.indices.contains(pageIndex) {
            oldChapter = old.pages[pageIndex].chapterIndex
            oldFraction = Double(old.pages[pageIndex].pageInChapter)
                / Double(max(old.pages[pageIndex].pagesInChapter, 1))
        } else if let loaded = loadedPages, loaded.indices.contains(pageIndex) {
            oldChapter = pageIndex
            oldFraction = 0
        } else {
            oldChapter = nil
            oldFraction = 0
        }

        let book = parsedBook
        let result = await Task.detached(priority: .userInitiated) {
            BookPaginator.paginate(book: book, width: width, height: height, style: style)
        }.value
        guard !Task.isCancelled else { return }
        guard !result.pages.isEmpty else {
            finishInitialPageWithoutPagination()
            return
        }
        Logger(subsystem: "com.leo.bookself", category: "pag").info("FONTPAG size=\(style.fontSize) point=\(BookPaginator.font(style).pointSize) ls=\(style.lineSpacing) kern=\(style.kerning + style.tracking) w=\(Int(width)) h=\(Int(height))")

        var newIndex = 0
        if awaitingPageRestore {
            // 新记录优先按「章节 + 章内字符偏移」落页：换字号 / 换设备后仍停在原句。
            // 旧记录（page:）或片段校验失败时才按页号/进度回书里——越界不能夹到最后一页。
            newIndex = pageFromRecordLocator() ?? ReaderPageLogic.restorePosition(
                pageNumber: recordPageNumber, progress: recordProgress, pageCount: result.pages.count
            )
        } else if let old = paginated, old.pages.indices.contains(pageIndex) {
            // 改字号 / 旋转重排：按旧页的「章节 key + 章内起点」落到新排版的页，
            // 比「章内比例」精确（比例会在页边界上漂一页）。
            let anchors = result.pages.map {
                ReaderLocator.PageAnchor(
                    chapterKey: $0.chapterKey, startOffset: $0.startOffset,
                    length: ($0.text as NSString).length
                )
            }
            if let exact = ReaderLocator.pageIndex(
                chapterKey: old.pages[pageIndex].chapterKey,
                offset: old.pages[pageIndex].startOffset,
                anchors: anchors
            ) {
                newIndex = exact
            } else if let chapter = oldChapter, chapter < result.chapterStartPage.count {
                let start = result.chapterStartPage[chapter]
                let next = chapter + 1 < result.chapterStartPage.count
                    ? result.chapterStartPage[chapter + 1]
                    : result.pages.count
                let count = max(next - start, 1)
                newIndex = start + Int((oldFraction * Double(max(count - 1, 0))).rounded())
            }
        } else if let chapter = oldChapter, chapter < result.chapterStartPage.count {
            let start = result.chapterStartPage[chapter]
            let next = chapter + 1 < result.chapterStartPage.count
                ? result.chapterStartPage[chapter + 1]
                : result.pages.count
            let count = max(next - start, 1)
            newIndex = start + Int((oldFraction * Double(max(count - 1, 0))).rounded())
        }

        paginated = result
        lastPaginationKey = key
        awaitingPageRestore = false
        scrollTarget = nil
        adoptRestoredPage(newIndex, pageCount: result.pages.count)
    }

    private func finishInitialPageWithoutPagination() {
        guard awaitingPageRestore else { return }
        awaitingPageRestore = false
        let index = pageFromRecordLocator() ?? ReaderPageLogic.restorePosition(
            pageNumber: recordPageNumber, progress: recordProgress, pageCount: pages.count
        )
        adoptRestoredPage(index, pageCount: pages.count)
    }

    /// 当前页要渲染成链接的 Range（页内坐标）。
    private func linksForPage(_ index: Int) -> [ReaderPageLink] {
        if let paginated, paginated.pages.indices.contains(index) {
            return paginated.pages[index].links.compactMap { link in
                guard let url = Self.internalURL(page: link.targetPage, anchor: link.anchorOffsetInPage) else {
                    return nil
                }
                return ReaderPageLink(range: link.range, url: url)
            }
        }
        // 未分页（回退 / 双页）：页 = 章。
        guard let parsedBook, parsedBook.chapters.indices.contains(index) else { return [] }
        let chapter = parsedBook.chapters[index]
        return chapter.links.compactMap { link in
            guard let targetChapter = link.targetChapter,
                  parsedBook.chapters.indices.contains(targetChapter) else { return nil }
            let anchorOffset = link.anchor.flatMap { parsedBook.chapters[targetChapter].anchors[$0] }
            guard let url = Self.internalURL(page: targetChapter, anchor: anchorOffset) else { return nil }
            return ReaderPageLink(range: link.range, url: url)
        }
    }

    private static func internalURL(page: Int, anchor: Int?) -> URL? {
        var components = URLComponents()
        components.scheme = "bookself"
        components.host = "open"
        var items = [URLQueryItem(name: "page", value: "\(page)")]
        if let anchor { items.append(URLQueryItem(name: "anchor", value: "\(anchor)")) }
        components.queryItems = items
        return components.url
    }

    private func openInternalLink(_ url: URL) {
        guard url.scheme == "bookself",
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let rawPage = components.queryItems?.first(where: { $0.name == "page" })?.value,
              let target = Int(rawPage) else { return }
        let anchor = components.queryItems?.first(where: { $0.name == "anchor" })?.value.flatMap(Int.init)
        let clamped = min(max(target, 0), max(pages.count - 1, 0))
        // 单次目录 / 内部链接跳转不计入「快速翻页」批次，也清掉旧批次锚点。
        turnEvents.removeAll()
        jumpBackAnchor = nil

        if clamped == pageIndex {
            if let anchor { scrollTarget = (pageIndex, anchor) }
            return
        }
        if jumpBackStack.last != pageIndex { jumpBackStack.append(pageIndex) }
        scrollTarget = anchor.map { (clamped, $0) }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            userPageChange = clamped
            userMovedPage = true
            pageIndex = clamped
        }
    }

    private func jumpBack() {
        guard let previous = jumpBackStack.popLast() else { return }
        scrollTarget = nil
        turnEvents.removeAll()
        jumpBackAnchor = nil
        var transaction = Transaction()
        transaction.disablesAnimations = true
        let clamped = min(max(previous, 0), max(pages.count - 1, 0))
        withTransaction(transaction) {
            guard clamped != pageIndex else { return }
            userPageChange = clamped
            userMovedPage = true
            pageIndex = clamped
        }
    }

    /// 页脚中间那行字：分页后显示「章节 · 页/章内页数」，未分页保持旧文案。
    private var chromeCenterLabel: String {
        if let paginated, paginated.pages.indices.contains(pageIndex) {
            let page = paginated.pages[pageIndex]
            return "\(page.chapterTitle) · \(page.pageInChapter + 1)/\(page.pagesInChapter)"
        }
        return "本章还有 \(max(pages.count - pageIndex - 1, 0)) 页"
    }

    private func persistPageProgress(_ index: Int) {
        guard !awaitingPageRestore, canPersistProgress else { return }
        UserDefaults.standard.set(index, forKey: pageProgressKey)
        let progress = Double(index + 1) / Double(max(pages.count, 1))
        library.markOpened(book, progress: progress)
        // 本机记录随翻页即时落盘（纯本地文件，断网也不丢）；服务器记录只在退出 /
        // 进后台时写，避免每翻一页一次 SMB 往返。
        let route = RecordRouter.route(for: book)
        if route.origin == .local || route.usedLocalFallback {
            saveProgressToRecord(page: index + 1, progress: progress)
        }
    }

    /// 现在这一页能不能写进记录：正文真加载了、不是「尚未下载」占位、而且这次改页
    /// 来自用户自己翻页（不是恢复 / 重排落页）。
    private var canPersistProgress: Bool {
        ReaderPageLogic.canWriteProgress(
            contentLoaded: loadedPages != nil,
            contentAvailable: contentUnavailableMessage == nil,
            userMovedPage: userMovedPage
        )
    }

    /// 退出 / 进后台：把进度与标注一起落进这本书自己的记录后端。
    private func flushReadingRecord() {
        // 标注与页号无关：书签 / 笔记该存还是要存。
        guard !awaitingPageRestore else { return }
        syncAnnotationsIfNeeded()
        // 页号只在用户这次真的翻过页时才写：否则「打开就退出」也会把
        // 恢复出的（可能是旧排版口径的）页号写回记录。
        guard canPersistProgress else { return }
        let progress = Double(currentPageNumber) / Double(max(pages.count, 1))
        saveProgressToRecord(page: currentPageNumber, progress: progress)
    }

    /// 上一次退出时记录写失败留下的标记（key 按书区分）。
    /// 与协调器共用同一口径：阅读器写入失败（已暂存待重试）时由协调器置位。
    private var pageSyncFailedKey: String {
        ReaderSyncCoordinator.failureFlagKey(bookID: book.id)
    }

    /// 同一本书的记录写入统一排进串行队列：书签切换、进度、标注是三个独立入口，
    /// 每个都 load → 改 → save，交错时后写的一方会拿旧快照把刚写进去的字段覆盖掉。
    ///
    /// 服务器书不再直接 `backend.save`，而是交给 `ReaderSyncCoordinator`：
    /// 那是挂在单例上的长期队列，阅读页消失后仍然跑完；断网失败会落成本机
    /// 待重试文件（含整条书签 / 标注），下次打开或点「同步阅读记录」可重放。
    /// 直接 save 失败后视图已被销毁，没有人能补这次写入——进度就静默丢了。
    private func queueRecordUpdate(_ mutate: @escaping (inout BookRecord) -> Void) {
        let route = RecordRouter.route(for: book)
        if route.origin == .server, !route.usedLocalFallback {
            ReaderSyncCoordinator.shared.enqueueReaderSave(book: book, mutate: mutate)
            return
        }

        let title = book.title
        let relativePath = book.remotePath ?? ""
        ReaderRecordQueue.enqueue(key: route.key) {
            var record = (try? await route.backend.load(key: route.key))
                ?? BookRecord(bookKey: route.key, relativePath: relativePath, title: title)
            mutate(&record)
            record.bookKey = route.key
            if record.relativePath.isEmpty { record.relativePath = relativePath }
            if record.title.isEmpty { record.title = title }
            record.updatedAt = Date()
            record.deviceName = SidecarStore.deviceName
            do {
                try await route.backend.save(record)
            } catch {
                NSLog("Bookself: 阅读记录写入失败（\(title)）：\(error.localizedDescription)")
                showToast("阅读记录未能写入本机")
            }
        }
    }

    private func saveProgressToRecord(page: Int, progress: Double) {
        // 位置同时写「跨排版定位串」（能解析时）：另一端换字号后按章节字符偏移落页；
        // 旧版客户端读 page/progress，仍能回到大致位置。
        let pageLocator = pageLocator(page - 1) ?? "page:\(page)"
        queueRecordUpdate { record in
            record.page = page
            record.progress = progress
            record.locator = pageLocator
        }
    }

    // MARK: 标注（重点标示 / 笔记）

    /// 正文视图把标注存在本机 UserDefaults（按 book.id 隔离）；这里在打开时从记录
    /// 恢复、在选区菜单收起 / 退出 / 进后台时按 id 合并推回记录，走同一套 router。
    private func annotationSignature() -> String {
        let annotations = LegacyRecordSeed.legacyAnnotations(bookID: book.id)
        let highlights = annotations.highlights.map { "\($0.id.uuidString)#\($0.locator)#\($0.colorHex)" }
        let notes = annotations.notes.map { "\($0.id.uuidString)#\($0.locator)#\($0.text)" }
        return highlights.joined(separator: "|") + "//" + notes.joined(separator: "|")
    }

    private func syncAnnotationsIfNeeded() {
        let signature = annotationSignature()
        guard signature != lastAnnotationSignature else { return }
        lastAnnotationSignature = signature
        let annotations = LegacyRecordSeed.legacyAnnotations(bookID: book.id)
        guard !annotations.highlights.isEmpty || !annotations.notes.isEmpty else { return }
        queueRecordUpdate { record in
            record.highlights = Self.mergedByID(record.highlights, annotations.highlights,
                                                newer: { $0.createdAt >= $1.createdAt })
            record.notes = Self.mergedByID(record.notes, annotations.notes,
                                           newer: { $0.updatedAt >= $1.updatedAt })
        }
    }

    private static func mergedByID<T: Identifiable & Equatable>(
        _ base: [T], _ addition: [T], newer: (T, T) -> Bool
    ) -> [T] where T.ID == UUID {
        var result = base
        for item in addition {
            if let index = result.firstIndex(where: { $0.id == item.id }) {
                if newer(item, result[index]) { result[index] = item }
            } else {
                result.append(item)
            }
        }
        return result
    }

    private func loadBookmarks() {
        bookmarks = LegacyRecordSeed.legacyBookmarks(bookID: book.id)
    }

    private func toggleBookmark() {
        if let index = bookmarks.firstIndex(where: { bookmarkPageIndex($0) == pageIndex }) {
            bookmarks.remove(at: index)
            showToast("已移除书签")
        } else {
            let bookmark = BookBookmark(
                locator: pageLocator(pageIndex) ?? "page:\(currentPageNumber)",
                page: currentPageNumber,
                label: "第 \(currentPageNumber) 页"
            )
            bookmarks.append(bookmark)
            showToast("已添加书签")
        }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        saveBookmarksToRecord()
    }

    private func showToast(_ text: String) {
        toastTask?.cancel()
        withAnimation(.easeInOut(duration: 0.18)) { toast = text }
        toastTask = Task {
            try? await Task.sleep(nanoseconds: 1_400_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                withAnimation(.easeInOut(duration: 0.2)) { toast = nil }
            }
        }
    }

    /// 书签走同一套 router：本机书 → `Documents/Records/<id>.json`，服务器书 → sidecar。
    /// 服务器书即使已「下载到本机」也仍然写服务器（多设备共享）。
    private func saveBookmarksToRecord() {
        let snapshot = bookmarks
        queueRecordUpdate { record in
            record.bookmarks = snapshot
        }
    }

    private var menuAnimation: Animation {
        reduceMotion ? .easeInOut(duration: 0.16) : .smooth(duration: 0.38)
    }

    @ViewBuilder
    private var readerMenus: some View {
        if #available(iOS 26.0, *) {
            GlassEffectContainer(spacing: 0) { readerMenuLayers }
        } else {
            readerMenuLayers
        }
    }

    private var readerMenuLayers: some View {
        ZStack(alignment: .bottomTrailing) {
            if showReaderMenu {
                readerMenuOverlay
                    .transition(.opacity)
                    .zIndex(1)
            }

            if showSettings {
                Color.black.opacity(0.6)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture(perform: closeReaderSettings)
                    .transition(.opacity)
                    .zIndex(2)

                ReaderSettingsPanel(
                    theme: themeBinding,
                    fontSize: fontSizeBinding,
                    lineMultiplier: lineMultiplierBinding,
                    forcedScheme: forcedSchemeBinding,
                    pageTurn: pageTurnBinding,
                    glassNamespace: menuGlassNamespace,
                    onCustomize: {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            showSettings = false
                            showCustomTheme = true
                        }
                    },
                    onClose: closeReaderSettings
                )
                .transition(reduceMotion ? .opacity : .offset(x: 28, y: 24).combined(with: .opacity))
                .zIndex(3)
            }
        }
        .allowsHitTesting(showReaderMenu || showSettings)
    }

    private var readerMenuOverlay: some View {
        ZStack(alignment: .bottomTrailing) {
            Color.clear
                .contentShape(Rectangle())
                .ignoresSafeArea()
                .onTapGesture(perform: closeReaderMenu)

            ReaderMenuPopover(
                glassNamespace: menuGlassNamespace,
                onGuide: {
                    closeReaderMenu()
                    showToast("逐行导读：暂未实现")
                },
                onShare: {
                    closeReaderMenu()
                    showToast("共享：请先在正文中选中文字")
                },
                onContents: {
                    closeReaderMenu()
                    showToast("目录：等待真实 EPUB 章节")
                },
                onSearch: {
                    closeReaderMenu()
                    showToast("搜索书籍：等待真实 EPUB 全文")
                },
                onThemes: {
                    withAnimation(menuAnimation) {
                        showReaderMenu = false
                        showSettings = true
                    }
                }
            )
            .padding(.trailing, 16)
            .padding(.bottom, sizeClass == .regular ? 68 : 98)
            .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.94, anchor: .bottomTrailing)))
        }
    }

    private func closeReaderMenu() {
        withAnimation(menuAnimation) { showReaderMenu = false }
    }

    private func closeReaderSettings() {
        withAnimation(menuAnimation) { showSettings = false }
    }

    // MARK: Page transition

    /// Deck of pages. The top layer is always the current page drawn as a card;
    /// while turning, the destination page sits still underneath and only the
    /// card moves (slide) or cross-fades (fade). The card keeps the same view
    /// identity from rest through the whole turn, so the UITextView inside it
    /// is never rebuilt mid-gesture.
    @ViewBuilder
    private func pageDeck(size: CGSize, spread: Bool) -> some View {
        ZStack {
            if isTurning {
                pageLayer(index: turnToIndex, size: size, spread: spread)
                    .opacity(pageTurn == .fade ? Double(fadeProgress) : 1)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }

            pageCard(size: size, spread: spread)
        }
        .frame(width: size.width, height: size.height)
        .allowsHitTesting(!isSettling)
    }

    private var deckCardIndex: Int { isTurning ? turnFromIndex : pageIndex }

    /// Opaque page-coloured card with rounded corners only on the edge being
    /// exposed, plus a shadow thrown to that side. Every value is a no-op at
    /// rest (radius 0, shadow 0, offset 0), which is what keeps the view
    /// identity stable across turn boundaries.
    private func pageCard(size: CGSize, spread: Bool) -> some View {
        let radius = cardCornerRadius
        let leading: CGFloat = cardTranslation > 0 ? radius : 0
        let trailing: CGFloat = cardTranslation < 0 ? radius : 0
        let shape = UnevenRoundedRectangle(
            topLeadingRadius: leading,
            bottomLeadingRadius: 0,
            bottomTrailingRadius: 0,
            topTrailingRadius: trailing,
            style: .continuous
        )

        return pageLayer(index: deckCardIndex, size: size, spread: spread)
            // No `.clipShape` / `.clipped()` on the page: SelectableReaderText
            // draws its selection menu in a SwiftUI overlay that must be free
            // to extend past the text block (a page-level clip cuts it off).
            // The card shape therefore lives entirely in the background.
            .background {
                ZStack {
                    shape
                        .fill(theme.background(colorScheme))
                        .shadow(
                            // 深色主题不能用黑色阴影：它会落到右侧下一页的正文上，
                            // 看起来就是「一块黑色挡住」。改用一圈极细的亮边做层次。
                            color: .black.opacity(colorScheme == .dark ? 0 : cardElevation * 0.22),
                            radius: 20,
                            x: cardShadowX,
                            y: 0
                        )
                    // On a black page (dark theme) the card needs a few percent
                    // of lift to read as a separate surface; the reference card
                    // sits at #1A1A1C over #000.
                    // 深色主题只需要极轻的表面抬升，让滑动的页像一张卡片；
                    // 0.09 比原来的 0.10 更克制，不会在页脚带压出明显黑边。
                    shape.fill(Color.white.opacity(colorScheme == .dark ? 0.09 * cardElevation : 0))
                    if colorScheme == .dark, cardElevation > 0.01 {
                        // 只描边不给阴影：卡片边界清楚，又不会压暗下一页的文字。
                        shape.strokeBorder(Color.white.opacity(0.10 * cardElevation), lineWidth: 0.6)
                    }
                }
                // The page text stays inside the safe area; only the card
                // surface runs full-bleed like the reference.
                .ignoresSafeArea()
            }
            .offset(x: cardTranslation)
            .opacity(cardOpacity)
    }

    /// Horizontal travel of the card. Fade never moves the page.
    private var cardTranslation: CGFloat {
        (pageTurn == .slide && isTurning) ? dragOffset : 0
    }

    private var cardOpacity: Double {
        (pageTurn == .fade && isTurning) ? Double(1 - fadeProgress) : 1
    }

    private var cardElevation: Double {
        guard pageTurn == .slide, isTurning else { return 0 }
        return min(1, Double(abs(dragOffset) / 48))
    }

    /// 24pt at full travel; grows over the first ~16pt so the corners do not
    /// pop into existence when the drag starts.
    private var cardCornerRadius: CGFloat {
        guard pageTurn == .slide, isTurning else { return 0 }
        return min(28, abs(dragOffset) * 2.4)
    }

    /// Shadow falls on the exposed side: card moving left → shadow to the right.
    private var cardShadowX: CGFloat {
        dragOffset < 0 ? 12 : -12
    }

    private var previewParagraph: String {
        guard pages.indices.contains(pageIndex) else { return "" }
        return pages[pageIndex].split(whereSeparator: \.isNewline)
            .lazy.map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty } ?? ""
    }

    private var customThemeOverlay: some View {
        ZStack(alignment: .bottom) {
            Color.black.opacity(0.6)
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture {
                    withAnimation(.easeInOut(duration: 0.2)) { showCustomTheme = false }
                }

            ReaderCustomThemeView(
                previewText: previewParagraph,
                fontFamily: $customFontRaw,
                themeUsesBold: theme.isBold,
                fontSize: fontSizeBinding,
                lineMultiplier: lineMultiplierBinding,
                characterSpacing: characterSpacingBinding,
                pageMargin: pageMarginBinding,
                isBold: $customBold,
                kerning: kerningBinding,
                onApply: {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        showCustomTheme = false
                        showSettings = false
                    }
                },
                onClose: {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        showCustomTheme = false
                        showSettings = true
                    }
                },
                onReset: {
                    fontSizeStored = 20
                    lineMultiplierStored = 2.0
                    characterSpacingStored = 0
                    kerningStored = 0
                    pageMarginStored = 0.02
                    customBold = false
                },
                onFontMessage: { message in showToast(message) }
            )
            .padding(.horizontal, sizeClass == .regular ? 44 : 20)
            .padding(.bottom, sizeClass == .regular ? 28 : 12)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        .ignoresSafeArea(.container, edges: .bottom)
    }

    // MARK: Pages

    @ViewBuilder
    private func pageLayer(index: Int, size: CGSize, spread: Bool) -> some View {
        let metrics = ReaderPageMetrics.phone(size: size, pageMargin: pageMargin)
        Group {
            if spread {
                spreadBody(index: index, size: size)
            } else {
                singleBody(index: index, metrics: metrics)
            }
        }
        .frame(width: size.width, height: size.height)
    }

    /// 当前页和待翻出的目标页共用外层几何，动画只改变位置和透明度。
    private func singleBody(index: Int, metrics: ReaderPageMetrics) -> some View {
        pageText(index: index,
                 contentHeight: metrics.textHeight,
                 contentWidth: metrics.textWidth,
                 allowsScrolling: ReaderPageLogic.needsInternalScrolling(spread: false, paginated: hasPagination))
            .frame(width: metrics.textWidth, height: metrics.textHeight)
            .padding(.top, metrics.topInset)
            .frame(width: metrics.pageSize.width, height: metrics.pageSize.height, alignment: .top)

    }

    private func spreadBody(index: Int, size: CGSize) -> some View {
        // 双页永远以「偶数页」为左页。单页阅读留下的奇数页号（例如第 4 页）
        // 落在跨页里时，旧算法会把同一页画在左右两栏。
        let safeIndex = min(max(index, 0), max(pages.count - 1, 0))
        let left = safeIndex - safeIndex % 2
        let right = min(left + 1, pages.count - 1)
        let gutter: CGFloat = 56
        let outerInset = 28 + size.width * pageMargin
        let columnWidth = max((size.width - 2 * outerInset - gutter) / 2, 1)

        return VStack(spacing: 0) {
            HStack(alignment: .top, spacing: gutter) {
                spreadPage(index: left, runningHead: book.title, width: columnWidth)
                if right == left {
                    // 总页数是奇数时最后一跨只有一页：右栏留白，绝不把同一页画两遍。
                    Color.clear.frame(width: columnWidth)
                } else {
                    // 右栏页眉不能写死：原来固定显示「第一章」，读到任何一章的右页都是错的。
                    spreadPage(index: right, runningHead: book.title, width: columnWidth)
                }
            }
            .padding(.horizontal, outerInset)
            .padding(.top, 44)

            HStack(spacing: 12) {
                Spacer()
                ZStack {
                    progressBar
                        .frame(width: 160, height: 3)
                }
                .frame(width: 160, height: 26)
                .overlay(alignment: .top) {
                    // 双页没有页码文本：拖动时浮出「第 N 章」提示，overlay 不占布局，
                    // 不会压缩正文高度，也不会动进度条坐标。
                    if let hint = spreadScrubHint {
                        Text(hint)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(.ultraThinMaterial, in: Capsule())
                            .frame(maxWidth: 160)
                            .clipped()
                            .offset(y: -24)
                            .allowsHitTesting(false)
                    }
                }
                .contentShape(Rectangle())
                .gesture(scrubGesture(trackWidth: 160), including: chromeVisible ? .all : .none)
                .allowsHitTesting(chromeVisible)
                .accessibilityElement()
                .accessibilityLabel("阅读进度")
                .accessibilityValue(pageLabelText)
                .accessibilityHidden(!chromeVisible)
                .accessibilityAdjustableAction { direction in
                    adjustPageForVoiceOver(direction)
                }
                Spacer()
            }
            .padding(.top, 18)
            .padding(.bottom, 26)
            .offset(y: ReaderFooterLayout.spreadInfoOffset)
            .opacity(bottomInfoOpacity)
            .animation(.easeOut(duration: 0.16), value: isTurning)
        }
        .frame(width: size.width, height: size.height)
    }

    private func spreadPage(index: Int, runningHead: String, width: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(runningHead)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .frame(maxWidth: .infinity)
                .padding(.bottom, 20)
            // 正文高度必须精确到「这一栏剩余空间减去页脚留白」：UITextView 会按
            // 整段文字的高度自己排下去，不约束就会画到下面的进度条上。
            GeometryReader { proxy in
                pageText(index: index,
                         contentHeight: max(0, proxy.size.height - 70),
                         contentWidth: width,
                         allowsScrolling: ReaderPageLogic.needsInternalScrolling(spread: true, paginated: hasPagination))
            }
        }
        .frame(width: width, alignment: .leading)
    }

    private func pageText(index: Int, contentHeight: CGFloat = .infinity, contentWidth: CGFloat = .infinity, allowsScrolling: Bool = false) -> some View {
        SelectableReaderText(
            text: pages.indices.contains(index) ? pages[index] : "",
            pageIndex: index,
            chapterKey: chapterKey(forPage: index),
            chapterStartOffset: chapterOffset(forPage: index),
            allPages: pages,
            bookKey: book.id.uuidString,
            fontSize: fontSize,
            lineSpacing: fontSize * (lineMultiplier - 1),
            tracking: characterSpacing,
            kerning: kerning,
            textColor: theme.text(colorScheme),
            isBold: theme.isBold || customBold,
            onJumpToPage: { newIndex in
                let clamped = min(max(newIndex, 0), pages.count - 1)
                guard !isTurning, clamped != pageIndex else { return }
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    userPageChange = clamped
                    userMovedPage = true
                    pageIndex = clamped
                }
            },
            contentHeight: contentHeight,
            contentWidth: contentWidth,
            fontFamily: customFontRaw,
            textAlignment: customAlignmentRaw,
            allowJustify: allowJustifyRaw != 0,
            onInteractionActiveChange: { active in
                textInteractionActive = active
                // 选区菜单收起后，重点标示 / 笔记可能刚被改过：按 id 合并推回记录。
                if !active { syncAnnotationsIfNeeded() }
            },
            links: linksForPage(index),
            onOpenLink: { url in openInternalLink(url) },
            scrollTargetOffset: scrollTarget?.page == index ? scrollTarget?.offset : nil,
            allowsScrolling: allowsScrolling
        )
    }

    // MARK: Chrome

    private func chrome(spread: Bool) -> some View {
        VStack {
            HStack(spacing: 12) {
                readerCircle("xmark") { dismiss() }
                if !jumpBackStack.isEmpty {
                    // 内部链接跳转后的来路入口（Readest 的 JumpReturn 同思路）。
                    readerCircle("arrow.uturn.backward") { jumpBack() }
                }
                Spacer()
                VStack(spacing: 2) {
                    Text(spread ? book.title : chromeCenterLabel)
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                readerCircle(isCurrentPageBookmarked ? "bookmark.fill" : "bookmark",
                             tint: isCurrentPageBookmarked ? .red : .primary) {
                    toggleBookmark()
                }
            }
            .padding(.horizontal, 18)
            .padding(.top, 4)

            Spacer(minLength: 0)
        }
    }

    private func footer(spread: Bool, availableWidth: CGFloat) -> some View {
        let sideClearance = ReaderFooterLayout.sideInset + ReaderFooterLayout.buttonSize + 12
        let trackWidth = min(210, max(1, availableWidth - 2 * sideClearance))
        return ZStack {
            if !spread {
                singlePageFooter(trackWidth: trackWidth)
                    .offset(y: ReaderFooterLayout.infoOffset)
            }
            footerButtons
        }
        .frame(height: ReaderFooterLayout.buttonSize)
        .padding(.horizontal, ReaderFooterLayout.sideInset)
        .padding(.bottom, ReaderFooterLayout.buttonBottomInset)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
    }

    private var footerButtons: some View {
        HStack {
            if jumpBackAnchor != nil {
                readerGlassCircle("arrow.uturn.backward", action: performJumpBack)
                    .accessibilityLabel("回到这一批操作前的位置")
                    .transition(.opacity)
            }
            Spacer(minLength: 0)
            if chromeVisible {
                readerGlassCircle("ellipsis") {
                    withAnimation(menuAnimation) { showReaderMenu.toggle() }
                }
                .accessibilityLabel("更多")
                .transition(.opacity)
            }
        }
    }

    private func singlePageFooter(trackWidth: CGFloat) -> some View {
        VStack(spacing: 6) {
            progressBar
                .frame(width: trackWidth, height: 3)
                .overlay {
                    if chromeVisible {
                        Color.clear
                            .frame(width: trackWidth, height: 30)
                            .contentShape(Rectangle())
                            .gesture(scrubGesture(trackWidth: trackWidth))
                            .accessibilityHidden(true)
                    }
                }
                .allowsHitTesting(chromeVisible)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("阅读进度")
                .accessibilityValue(pageLabelText)
                .accessibilityHidden(!chromeVisible)
                .accessibilityAdjustableAction { direction in
                    adjustPageForVoiceOver(direction)
                }
            Text(pageLabelText)
                .font(.system(size: 12))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .foregroundStyle(theme.text(colorScheme).opacity(0.45))
                .frame(width: trackWidth)
                .clipped()
                .allowsHitTesting(false)
                .accessibilityHidden(!chromeVisible)
        }
    }

    private var progressBar: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(.primary.opacity(0.16))
                Capsule().fill(.primary.opacity(0.55))
                    .frame(width: ReaderPageLogic.progressFillWidth(
                        trackWidth: g.size.width,
                        fraction: displayedProgressFraction
                    ))
            }
            // 拖动时像 iOS 音量条一样略微加粗：只缩放绘制层，不改布局，
            // 进度条命中区与坐标（trackWidth）保持原样，正文和回跳钮不被挤压。
            .frame(width: g.size.width, height: g.size.height, alignment: .leading)
            .clipped()
            .scaleEffect(x: 1, y: isScrubbing ? 1.8 : 1, anchor: .center)
            .animation(.spring(response: 0.22, dampingFraction: 0.86), value: isScrubbing)
        }
    }

    /// 正在拖动进度条预览（松手 / 竖滑取消后自动复原）。
    private var isScrubbing: Bool { scrubFraction != nil }

    /// 拖动预览时用预览落点，否则显示真实进度。
    private var displayedProgressFraction: Double {
        scrubFraction ?? progressFraction
    }

    /// 拖动预览时页脚先显示目标页号；松手才真正翻页。
    private var pageLabelText: String {
        if let fraction = scrubFraction {
            let target = ReaderPageLogic.scrubTargetIndex(fraction: fraction, pageCount: pages.count)
            // 保留已有页码；EPUB 有章节元数据时在页码前实时显示「第 N 章」（附真实标题）。
            return ReaderPageLogic.scrubPreviewLabel(
                pageNumber: target + 1,
                pageCount: pages.count,
                chapterHint: scrubChapterHint(forPage: target)
            )
        }
        return "\(pageIndex + 1) / \(pages.count)"
    }

    /// 预览页所属章节的提示：PDF / 没有章节元数据返回 nil，只保留页码。
    private func scrubChapterHint(forPage index: Int) -> String? {
        guard book.format != .pdf,
              let paginated,
              paginated.pages.indices.contains(index) else { return nil }
        let page = paginated.pages[index]
        return ReaderPageLogic.scrubChapterHint(
            chapterTitle: page.chapterTitle,
            chapterIndex: page.chapterIndex,
            hasChapterMetadata: true
        )
    }

    /// 双页页脚没有页码文本，拖动时在进度条上方浮出章节提示（不占布局）。
    private var spreadScrubHint: String? {
        guard let fraction = scrubFraction else { return nil }
        let target = ReaderPageLogic.scrubTargetIndex(fraction: fraction, pageCount: pages.count)
        return scrubChapterHint(forPage: target)
    }

    /// 进度条拖动手势（命中层由调用方给足触摸高度）。
    private func scrubGesture(trackWidth: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 8, coordinateSpace: .local)
            .onChanged { handleScrubChanged($0, trackWidth: trackWidth) }
            .onEnded { handleScrubEnded($0, trackWidth: trackWidth) }
    }

    private var progressFraction: Double {
        Double(pageIndex + 1) / Double(max(pages.count, 1))
    }

    /// The bottom progress bar and page number step aside while the card moves.
    private var bottomInfoOpacity: Double { isTurning ? 0 : 1 }

    private func readerCircle(_ symbol: String, tint: Color = .primary, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 44, height: 44)
                .contentShape(Circle())
                .background(.ultraThinMaterial, in: Circle())
        }
        .buttonStyle(.plain)
    }

    private func readerGlassCircle(_ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.primary)
                .frame(width: ReaderFooterLayout.buttonSize, height: ReaderFooterLayout.buttonSize)
                .contentShape(Circle())
                .modifier(ReaderCircleGlass())
        }
        .buttonStyle(.plain)
    }

    // MARK: Interaction

    private func handleTap(_ location: CGPoint, size: CGSize) {
        guard !isTurning, !isSettling else { return }
        // 选区菜单在场时，落在页面上的轻点先交给菜单的「外点收起」，
        // 不再顺带翻页/切换工具栏（否则点菜单边缘会把页翻走或让工具栏闪现）。
        guard !textInteractionActive else { return }
        // Only the outer sixth of the page turns pages (Apple Books style);
        // tapping the middle two thirds toggles the reader chrome.
        let edge = size.width / 6
        if location.x < edge {
            turn(forward: false, spread: isSpreadNow(size), width: size.width)
        } else if location.x > size.width - edge {
            turn(forward: true, spread: isSpreadNow(size), width: size.width)
        } else {
            withAnimation(.easeInOut(duration: 0.2)) { chromeVisible.toggle() }
        }
    }

    private func isSpreadNow(_ size: CGSize) -> Bool {
        sizeClass == .regular && size.width > size.height
    }

    // MARK: 快速翻页回跳 / 进度条拖动

    /// 记录一次「用户主动翻页」，并按 10 秒滚动窗口判断是否出回跳钮。
    /// 只有翻页（点击 / 轻扫 / 翻页动画落定）走这里——目录 / 进度 / 恢复都不记录。
    private func recordUserTurn(from: Int, to: Int) {
        let advanced = abs(to - from)
        guard advanced > 0 else { return }
        let now = Date()
        turnEvents.removeAll { now.timeIntervalSince($0.time) > 12 }
        turnEvents.append(.init(time: now, fromPage: from, pagesAdvanced: advanced))
        // 累计严格大于 10 页才出现；已有锚点（进度拖动设置）不覆盖，避免被快速翻页顶掉。
        if jumpBackAnchor == nil,
           let anchorPage = ReaderPageLogic.rapidJumpBackAnchor(events: turnEvents, now: now) {
            jumpBackAnchor = ReaderJumpBackAnchor(pageIndex: anchorPage, locator: pageLocator(anchorPage))
        }
    }

    /// 锚点 → 当前排版的页下标：优先按跨排版 locator（重排后用 ReaderLocator 落页），
    /// 解析不出再回退记录页号。
    private func resolveAnchorPage(_ anchor: ReaderJumpBackAnchor) -> Int {
        if let locator = anchor.locator,
           case .chapter(let key, let offset, _, let quote) = ReaderLocator.parse(locator),
           let parsedBook,
           let chapterIndex = chapterKeys.firstIndex(of: key) {
            let text = parsedBook.chapters[chapterIndex].text
            if let resolved = ReaderLocator.resolveOffset(
                chapterText: text, recordedOffset: offset, quote: quote
            ), let page = ReaderLocator.pageIndex(
                chapterKey: key, offset: resolved, anchors: pageAnchors()
            ) {
                return min(max(page, 0), max(pages.count - 1, 0))
            }
        }
        return min(max(anchor.pageIndex, 0), max(pages.count - 1, 0))
    }

    /// 点「回跳」：回到该批操作之前的正文锚点。跳完清空事件与锚点，不再反复触发。
    private func performJumpBack() {
        guard let anchor = jumpBackAnchor else { return }
        jumpBackAnchor = nil
        turnEvents.removeAll()
        let target = resolveAnchorPage(anchor)
        guard target != pageIndex else { return }
        scrollTarget = nil
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            userPageChange = target
            userMovedPage = true
            pageIndex = target
        }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    private func handleScrubChanged(_ value: DragGesture.Value, trackWidth: CGFloat) {
        guard !isTurning, !isSettling, !textInteractionActive, !scrubCanceled else { return }
        let dx = value.translation.width
        let dy = value.translation.height
        if scrubFraction == nil {
            // 竖滑 / 空点：不进入预览。
            if ReaderPageLogic.shouldCancelScrub(dx: dx, dy: dy) {
                scrubCanceled = true
                return
            }
            guard ReaderPageLogic.shouldBeginScrub(dx: dx, dy: dy) else { return }
            scrubPrePage = pageIndex
        } else if ReaderPageLogic.shouldCancelScrub(dx: dx, dy: dy) {
            scrubCanceled = true
            scrubFraction = nil
            return
        }
        let width = max(trackWidth, 1)
        scrubFraction = min(max(Double(value.location.x / width), 0), 1)
    }

    private func handleScrubEnded(_ value: DragGesture.Value, trackWidth: CGFloat) {
        let fraction = scrubFraction
        let pre = scrubPrePage
        let canceled = scrubCanceled
        scrubFraction = nil
        scrubPrePage = nil
        scrubCanceled = false
        // 取消（竖滑）或从未进入预览：不跳。
        guard !canceled, let fraction, let pre else { return }
        commitScrub(fraction: fraction, prePage: pre)
    }

    /// 松手提交一次：只在这里改页号；提交后设「回到拖动前位置」的锚点。
    private func commitScrub(fraction: Double, prePage: Int) {
        let target = ReaderPageLogic.scrubTargetIndex(fraction: fraction, pageCount: pages.count)
        guard target != pageIndex else { return }
        jumpBackAnchor = ReaderJumpBackAnchor(pageIndex: prePage, locator: pageLocator(prePage))
        turnEvents.removeAll()
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            userPageChange = target
            userMovedPage = true
            pageIndex = target
        }
        UISelectionFeedbackGenerator().selectionChanged()
    }

    private func adjustPageForVoiceOver(_ direction: AccessibilityAdjustmentDirection) {
        guard chromeVisible else { return }
        let delta = direction == .increment ? 1 : (direction == .decrement ? -1 : 0)
        guard delta != 0 else { return }
        let fraction = Double(pageIndex + 1 + delta) / Double(max(pages.count, 1))
        commitScrub(fraction: fraction, prePage: pageIndex)
    }

    // MARK: Swipe

    private func handleDragChanged(_ value: DragGesture.Value, size: CGSize, spread: Bool) {
        guard !isSettling else { return }
        guard !textInteractionActive else {
            dragLockedOut = true
            return
        }
        let width = max(size.width, 1)

        if !isDraggingPage {
            let dx = abs(value.translation.width)
            let dy = abs(value.translation.height)
            if dx > 10, dx > dy * 1.2 {
                isDraggingPage = true
            } else if dy > 14, dy > dx * 1.2 {
                // Clearly vertical — the text view keeps that gesture.
                dragLockedOut = true
            }
            guard isDraggingPage, !dragLockedOut else { return }
        }
        guard !dragLockedOut else { return }

        let forward = value.translation.width < 0
        guard beginTurn(forward: forward, spread: spread) else {
            // Hard boundary (first page dragged back / last page dragged on).
            // Clamped straight to zero — never pulled out and sprung back.
            dragOffset = 0
            fadeProgress = 0
            isTurning = false
            return
        }

        let clamped = min(max(value.translation.width, -width), width)
        dragOffset = clamped
        if pageTurn == .fade {
            fadeProgress = min(1, abs(clamped) / max(width * 0.55, 1))
        }
    }

    private func handleDragEnded(_ value: DragGesture.Value, size: CGSize, spread: Bool) {
        let wasDragging = isDraggingPage
        isDraggingPage = false
        dragLockedOut = false
        guard !textInteractionActive, wasDragging, !isSettling, isTurning else { return }

        let width = max(size.width, 1)
        let forward = dragOffset < 0
        let travel = abs(dragOffset)
        let predicted = value.predictedEndTranslation.width
        let predictedAgrees = (predicted < 0) == forward
        // A quarter of the screen commits; a fast flick commits sooner.
        // Both are monotonic curves — no spring, no overshoot.
        let commit = travel >= width / 4
            || (predictedAgrees && abs(predicted) >= width * 0.45 && travel > 8)

        guard beginTurn(forward: forward, spread: spread) else {
            cancelTurn()
            return
        }

        isSettling = true
        pendingTurnCommit = commit
        if pageTurn == .fade {
            withAnimation(.easeInOut(duration: commit ? 0.16 : 0.18)) {
                fadeProgress = commit ? 1 : 0
            }
            scheduleTurnCompletion(after: commit ? 0.19 : 0.21) {
                if commit { finishTurn() } else { cancelTurn() }
            }
        } else if commit {
            withAnimation(.timingCurve(0.22, 0.61, 0.36, 1, duration: 0.26)) {
                dragOffset = forward ? -width : width
            }
            scheduleTurnCompletion(after: 0.29) {
                finishTurn()
            }
        } else {
            withAnimation(.easeOut(duration: 0.2)) {
                dragOffset = 0
            }
            scheduleTurnCompletion(after: 0.23) {
                cancelTurn()
            }
        }
    }

    /// 翻页收尾的延时闭包一律带令牌：触发时令牌已被后续翻页/结算改掉，
    /// 旧闭包就什么都不做，不会用几十毫秒前的方向覆盖新状态。
    private func scheduleTurnCompletion(after delay: TimeInterval, _ action: @escaping () -> Void) {
        turnToken += 1
        let token = turnToken
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            guard token == turnToken else { return }
            action()
        }
    }

    /// onDisappear 时可能还有一个翻页动画没跑完：按它即将落定的方向立即结算，
    /// 并让所有延时闭包失效。视图已经消失，它们不许再改 pageIndex。
    private func settlePendingTurn() {
        guard isTurning else {
            turnToken += 1
            return
        }
        if pendingTurnCommit {
            finishTurn()
        } else {
            cancelTurn()
        }
    }

    /// Mounts the destination page underneath. Returns false when there is no
    /// page in that direction (hard boundary, no rubber band).
    @discardableResult
    private func beginTurn(forward: Bool, spread: Bool) -> Bool {
        // 双页以偶数页为左页：页面可能带着单页模式留下的奇数页号进来，
        // 起步点先归一到当前跨页的第一页，否则「左翻」会算出 -1 被边界挡掉。
        let base = spread ? pageIndex - pageIndex % 2 : pageIndex
        let step = spread ? 2 : 1
        let target = forward ? base + step : base - step
        guard target >= 0, target < pages.count else { return false }
        if !isTurning {
            turnFromIndex = pageIndex
            dragOffset = 0
            fadeProgress = 0
            isTurning = true
        }
        turnToIndex = target
        return true
    }

    private func turn(forward: Bool, spread: Bool, width: CGFloat) {
        guard !isTurning, !isSettling else { return }
        guard beginTurn(forward: forward, spread: spread) else { return }
        isSettling = true
        pendingTurnCommit = true
        let duration = turnDuration
        let animation = turnAnimation
        // Let the deck mount both layers first, then drive one monotonic curve.
        // pageIndex commits only at the end so the slide never doubles back.
        turnToken += 1
        let token = turnToken
        DispatchQueue.main.async {
            // 这一帧里视图可能已经被关掉（点 X 的同时点了翻页区），令牌作废时不再起步。
            guard token == turnToken else { return }
            withAnimation(animation) {
                if pageTurn == .fade { fadeProgress = 1 }
                else { dragOffset = forward ? -width : width }
            }
            scheduleTurnCompletion(after: duration + 0.03) {
                finishTurn()
            }
        }
    }

    private func finishTurn() {
        turnToken += 1
        pendingTurnCommit = false
        guard isTurning else {
            isSettling = false
            return
        }
        let from = turnFromIndex
        let to = turnToIndex
        // 这是一次用户主动翻页：计入 10 秒滚动窗口（程序化落页不经过这里）。
        recordUserTurn(from: from, to: to)
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            // 这是用户自己翻到的页：退出时要把这一页写进记录。
            userPageChange = turnToIndex
            userMovedPage = true
            pageIndex = turnToIndex
            turnFromIndex = turnToIndex
            dragOffset = 0
            fadeProgress = 0
            isTurning = false
            isSettling = false
        }
    }

    /// Snap-back finished at offset 0. The card layer is dropped without
    /// animation: the base page underneath is the current page again, and at
    /// zero offset the card had already lost its corners and shadow.
    private func cancelTurn() {
        turnToken += 1
        pendingTurnCommit = false
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            dragOffset = 0
            fadeProgress = 0
            turnFromIndex = pageIndex
            turnToIndex = pageIndex
            isTurning = false
            isSettling = false
        }
    }

    // MARK: Sample text (public domain)

    static let samplePages: [String] = [
        """
        晋太元中，武陵人捕鱼为业。缘溪行，忘路之远近。忽逢桃花林，夹岸数百步，中无杂树，芳草鲜美，落英缤纷。渔人甚异之，复前行，欲穷其林。

        林尽水源，便得一山，山有小口，仿佛若有光。便舍船，从口入。初极狭，才通人。复行数十步，豁然开朗。土地平旷，屋舍俨然，有良田美池桑竹之属。阡陌交通，鸡犬相闻。其中往来种作，男女衣着，悉如外人。黄发垂髫，并怡然自乐。

        见渔人，乃大惊，问所从来。具答之。便要还家，设酒杀鸡作食。村中闻有此人，咸来问讯。自云先世避秦时乱，率妻子邑人来此绝境，不复出焉，遂与外人间隔。
        """,
        """
        问今是何世，乃不知有汉，无论魏晋。此人一一为具言所闻，皆叹惋。余人各复延至其家，皆出酒食。停数日，辞去。此中人语云：「不足为外人道也。」

        既出，得其船，便扶向路，处处志之。及郡下，诣太守，说如此。太守即遣人随其往，寻向所志，遂迷，不复得路。

        南阳刘子骥，高尚士也，闻之，欣然规往。未果，寻病终。后遂无问津者。
        """,
        """
        这一页是占位正文，用来检查版心、行距、页边距与翻页手感。真实版本会把 EPUB 章节按屏幕尺寸分页，并保留 Apple 图书那样的页眉书名、页脚页码和页角阴影。

        阅读时轻点正文可隐藏工具栏；左右轻扫翻页；再次轻点中间呼出工具栏。
        """,
        """
        翻页有两种手感：卡片滑动会让整页像一张卡片一样跟着手指走，松手超过四分之一屏宽就滑到相邻页；快速淡化则是直接渐变过去。两种都不会回弹。

        书库、搜索、详情三个页面由子代理负责，阅读页与主题面板由主代理维护。
        """,
    ]

    /// 解析失败 / 没有正文文件时的回退页：第一页页首明确标《示例内容》，
    /// 不让用户以为这是书的真实正文。
    static var markedSamplePages: [String] {
        var pages = samplePages
        guard !pages.isEmpty else { return ["《示例内容》\n\n这本书暂时无法显示正文。"] }
        pages[0] = "《示例内容》\n\n" + pages[0]
        return pages
    }
}

// MARK: - Screen brightness

/// UIScreen brightness is a public API — no permission prompt is involved.
/// We only use it while the reader's settings panel is on screen.
@MainActor
enum ScreenBrightness {
    /// 进入阅读器后、第一次真正改亮度之前的原值。退出阅读器时还原它，
    /// 否则「在书里调暗」会一直留在整个设备上，关掉书还是暗的。
    private static var baseline: CGFloat?

    static var screen: UIScreen? {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first?.screen
    }

    static var current: Double {
        Double(screen?.brightness ?? 0.5)
    }

    /// 新的一次阅读会话：清掉上一次没还原成功（例如进程被杀）的旧基准。
    static func beginSession() {
        baseline = nil
    }

    static func set(_ value: Double) {
        guard let screen else { return }
        // 只在阅读器自己第一次改亮度时采样，这样用户从控制中心调的亮度
        // 不会被退出时的「还原」覆盖回进书前的值。
        if baseline == nil { baseline = screen.brightness }
        screen.brightness = CGFloat(min(max(value, 0), 1))
    }

    static func endSession() {
        if let baseline, let screen {
            screen.brightness = baseline
        }
        baseline = nil
    }
}

// MARK: - Record write queue

/// 同一本书的服务器记录写入串行化。ReaderView 有两个独立入口会写同一条记录
/// （书签切换、退出时的进度），SidecarStore 的 load → merge → save 不是原子的：
/// 两个 Task 交错时，后写的一方会拿旧快照把另一方刚写的字段覆盖掉。
/// 这里给每个 bookKey 维护一条任务链，后一次永远在前一次完成之后才读记录。
@MainActor
private enum ReaderRecordQueue {
    private static var chains: [String: (id: UUID, task: Task<Void, Never>)] = [:]

    static func enqueue(key: String, _ work: @escaping @MainActor () async -> Void) {
        let previous = chains[key]?.task
        let id = UUID()
        let task = Task { @MainActor in
            _ = await previous?.value
            await work()
        }
        chains[key] = (id, task)
        // 链尾完成后把自己摘掉，避免长期阅读时按书堆积已完成的 Task。
        Task { @MainActor in
            _ = await task.value
            if chains[key]?.id == id {
                chains[key] = nil
            }
        }
    }
}

enum PageTurnMode: String, CaseIterable, Identifiable {
    case slide, fade

    var id: String { rawValue }

    var label: String {
        switch self {
        case .slide: return "卡片滑动（轻扫）"
        case .fade: return "快速淡化（渐变）"
        }
    }

    var shortLabel: String {
        switch self {
        case .slide: return "轻扫"
        case .fade: return "渐变"
        }
    }

    var icon: String {
        switch self {
        case .slide: return "rectangle.on.rectangle"
        case .fade: return "circle.lefthalf.filled"
        }
    }
}

// MARK: - Themes

enum ReaderTheme: String, CaseIterable, Identifiable {
    case original, quiet, paper, bold, calm, focus

    var id: String { rawValue }

    var label: String {
        switch self {
        case .original: return "原始"
        case .quiet: return "低调"
        case .paper: return "纸张"
        case .bold: return "粗体"
        case .calm: return "平静"
        case .focus: return "专注"
        }
    }

    var isBold: Bool { self == .bold }

    func background(_ scheme: ColorScheme) -> Color {
        switch self {
        case .original:
            return Color(uiColor: .systemBackground)
        case .quiet:
            return scheme == .dark ? Color(red: 0.11, green: 0.11, blue: 0.12) : Color(red: 0.93, green: 0.93, blue: 0.94)
        case .paper:
            return scheme == .dark ? Color(red: 0.09, green: 0.09, blue: 0.10) : Color(red: 0.97, green: 0.94, blue: 0.88)
        case .bold:
            return Color(uiColor: .systemBackground)
        case .calm:
            return scheme == .dark ? Color(red: 0.13, green: 0.14, blue: 0.11) : Color(red: 0.93, green: 0.92, blue: 0.87)
        case .focus:
            return scheme == .dark ? Color(red: 0.10, green: 0.08, blue: 0.07) : Color(red: 0.98, green: 0.96, blue: 0.93)
        }
    }

    func text(_ scheme: ColorScheme) -> Color {
        switch self {
        case .original, .quiet, .paper, .bold:
            return Color(uiColor: .label)
        case .calm:
            return scheme == .dark ? Color(red: 0.87, green: 0.86, blue: 0.79) : Color(red: 0.20, green: 0.20, blue: 0.17)
        case .focus:
            return scheme == .dark ? Color(red: 0.91, green: 0.88, blue: 0.83) : Color(red: 0.18, green: 0.16, blue: 0.14)
        }
    }

    /// Swatch preview fill for the settings sheet (independent of current scheme).
    var swatchColor: Color {
        switch self {
        case .original: return .black
        case .quiet: return Color(red: 0.11, green: 0.11, blue: 0.12)
        case .paper: return Color(red: 0.22, green: 0.21, blue: 0.19)
        case .bold: return .black
        case .calm: return Color(red: 0.25, green: 0.24, blue: 0.18)
        case .focus: return Color(red: 0.18, green: 0.14, blue: 0.11)
        }
    }
}

private enum ReaderFooterLayout {
    static let buttonSize: CGFloat = 44
    static let sideInset: CGFloat = 18
    static let buttonBottomInset: CGFloat = 12
    // Keep the track, its drag target, and the page label moving together.
    static let infoOffset: CGFloat = 10
    static let spreadInfoOffset: CGFloat = 20
}

// MARK: - Reader menu (second level)

/// 圆形玻璃钮（iOS 26+ 系统原生玻璃，旧系统回退 `.ultraThinMaterial`）。
private struct ReaderCircleGlass: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.glassEffect(.regular.interactive(), in: Circle())
        } else {
            content.background(.ultraThinMaterial, in: Circle())
        }
    }
}

/// Both menu levels share a glass ID so the panel can morph when its content changes.
private struct ReaderMenuGlass: ViewModifier {
    let cornerRadius: CGFloat
    let namespace: Namespace.ID
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @ViewBuilder
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        if #available(iOS 26.0, *) {
            content.glassEffect(.regular, in: shape)
                .glassEffectID("readerMenuPanel", in: namespace)
                .glassEffectTransition(reduceMotion ? .identity : .matchedGeometry)
        } else {
            content
                .background(.regularMaterial, in: shape)
                .shadow(color: .black.opacity(0.3), radius: 18, x: 0, y: 8)
        }
    }
}

struct ReaderMenuPopover: View {
    var glassNamespace: Namespace.ID
    var onGuide: () -> Void
    var onShare: () -> Void
    var onContents: () -> Void
    var onSearch: () -> Void
    var onThemes: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                topButton("text.alignleft", "逐行导读", action: onGuide)
                Rectangle().fill(.primary.opacity(0.12)).frame(width: 1, height: 40)
                topButton("square.and.arrow.up", "共享", action: onShare)
            }
            .padding(.vertical, 6)

            Rectangle().fill(.primary.opacity(0.12)).frame(height: 0.5)

            row("list.bullet", "目录", action: onContents)
            row("magnifyingglass", "搜索书籍", action: onSearch)
            row("textformat.size", "主题与设定", action: onThemes)

            Spacer(minLength: 0)
        }
        .padding(8)
        .frame(width: 250, height: 250, alignment: .top)
        .modifier(ReaderMenuGlass(cornerRadius: 18, namespace: glassNamespace))
    }

    private func topButton(_ symbol: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Image(systemName: symbol)
                    .font(.system(size: 18))
                Text(label)
                    .font(.system(size: 13))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .buttonStyle(.plain)
        .foregroundStyle(.primary)
    }

    private func row(_ symbol: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: symbol)
                    .font(.system(size: 17))
                    .frame(width: 22)
                Text(label)
                    .font(.system(size: 16))
                Spacer()
            }
            .padding(.horizontal, 10)
            .frame(height: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.primary)
    }
}

// MARK: - Settings panel

/// Floating "主题与设定" panel modelled on Apple Books (IMG_5305 / IMG_8930):
/// dimmed page, dark-glass card with 20pt side margins, header X + title,
/// 小/大 pill + icon pill, brightness slider, 3×2 (iPhone) or 1×6 (iPad)
/// theme tiles with the label inside the tile and a white border + asterisk.
struct ReaderSettingsPanel: View {
    @Binding var theme: ReaderTheme
    @Binding var fontSize: CGFloat
    @Binding var lineMultiplier: CGFloat
    @Binding var forcedScheme: ColorScheme?
    @Binding var pageTurn: PageTurnMode
    var glassNamespace: Namespace.ID
    var onCustomize: () -> Void
    var onClose: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var brightness: Double = 0.5

    private var isRegular: Bool { sizeClass == .regular }
    private var panelCorner: CGFloat { isRegular ? 40 : 30 }

    private var columns: [GridItem] {
        Array(
            repeating: GridItem(.flexible(), spacing: isRegular ? 14 : 9),
            count: isRegular ? 6 : 3
        )
    }

    var body: some View {
        panel
            .padding(.horizontal, isRegular ? 44 : 20)
            .padding(.bottom, isRegular ? 28 : 12)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
            .ignoresSafeArea(.container, edges: .bottom)
            .onAppear { brightness = ScreenBrightness.current }
    }

    private var panel: some View {
        VStack(alignment: .leading, spacing: isRegular ? 18 : 16) {
            header
            sizeRow
            brightnessRow
            LazyVGrid(columns: columns, spacing: isRegular ? 14 : 10) {
                ForEach(ReaderTheme.allCases) { item in
                    swatch(item)
                }
            }
            customButton
        }
        .padding(isRegular ? 20 : 18)
        .frame(maxWidth: isRegular ? 1000 : .infinity, alignment: .leading)
        .modifier(ReaderMenuGlass(cornerRadius: panelCorner, namespace: glassNamespace))
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 12) {
            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 13, weight: .semibold))
                    .frame(width: 40, height: 40)
                    .background(.quaternary, in: Circle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.primary)
            .accessibilityLabel("关闭主题与设定")

            Text("主题与设定")
                .font(.system(size: 18, weight: .bold))

            Spacer()
        }
    }

    // MARK: Size + layout

    private var sizeRow: some View {
        HStack(spacing: 10) {
            HStack(spacing: 0) {
                Button {
                    fontSize = max(14, fontSize - 2)
                    UISelectionFeedbackGenerator().selectionChanged()
                } label: {
                    Text("小")
                        .font(.system(size: 16))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                Rectangle()
                    .fill(.primary.opacity(0.15))
                    .frame(width: 1, height: 20)
                Button {
                    fontSize = min(32, fontSize + 2)
                    UISelectionFeedbackGenerator().selectionChanged()
                } label: {
                    Text("大")
                        .font(.system(size: 24))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(height: 40)
            .background(.quaternary, in: Capsule())
            .buttonStyle(.plain)
            .foregroundStyle(.primary)

            HStack(spacing: 0) {
                Menu {
                    Picker("翻页方式", selection: $pageTurn) {
                        ForEach(PageTurnMode.allCases) { mode in
                            Label(mode.label, systemImage: mode.icon).tag(mode)
                        }
                    }
                } label: {
                    Image(systemName: "rectangle.portrait.and.arrow.right")
                        .font(.system(size: 16))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .foregroundStyle(.primary)

                Rectangle()
                    .fill(.primary.opacity(0.15))
                    .frame(width: 1, height: 20)
                appearanceToggleButton
            }
            .frame(width: isRegular ? 120 : 104, height: 40)
            .background(.quaternary, in: Capsule())
        }
    }

    /// Half-black / half-white circle: toggles Bookself's own light/dark appearance.
    /// It never touches the system appearance.
    private var appearanceToggleButton: some View {
        Button {
            let effective = forcedScheme ?? colorScheme
            forcedScheme = effective == .dark ? .light : .dark
        } label: {
            Image(systemName: "circle.lefthalf.filled")
                .font(.system(size: 16))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .buttonStyle(.plain)
        .foregroundStyle(.primary)
        .accessibilityLabel("切换书内深色浅色")
    }

    private func iconButton(_ symbol: String) -> some View {
        Button {
        } label: {
            Image(systemName: symbol)
                .font(.system(size: 16))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .buttonStyle(.plain)
        .foregroundStyle(.primary)
    }

    // MARK: Brightness

    private var brightnessRow: some View {
        HStack(spacing: 10) {
            Image(systemName: "sun.min")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
            Slider(value: $brightness)
                .tint(.primary)
                .onChange(of: brightness) { _, newValue in
                    // 面板 onAppear 只是回显当前亮度，不算用户调节：回写同一个值会
                    // 顺手把「原亮度」记成这一刻的值，退出阅读器时就还原不到进书前的亮度。
                    guard abs(newValue - ScreenBrightness.current) > 0.001 else { return }
                    ScreenBrightness.set(newValue)
                }
            Image(systemName: "sun.max")
                .font(.system(size: 18))
                .foregroundStyle(.secondary)
        }
    }

    // MARK: Theme swatches

    private func swatch(_ item: ReaderTheme) -> some View {
        Button {
            withAnimation(.easeInOut(duration: 0.15)) { theme = item }
            UISelectionFeedbackGenerator().selectionChanged()
        } label: {
            ZStack(alignment: .topTrailing) {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(item.background(colorScheme))

                VStack(spacing: 4) {
                    HStack(alignment: .lastTextBaseline, spacing: 2) {
                        Text("大")
                            .font(.system(size: isRegular ? 26 : 24,
                                          weight: item.isBold ? .bold : .regular))
                        Text("小")
                            .font(.system(size: 10))
                    }
                    Text(item.label)
                        .font(.system(size: isRegular ? 13 : 12))
                }
                .foregroundStyle(item.text(colorScheme))
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                if theme == item {
                    Text("*")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(item.text(colorScheme))
                        .padding(8)
                }
            }
            .aspectRatio(isRegular ? 1.2 : 1.0, contentMode: .fit)
            .overlay {
                if theme == item {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(item.text(colorScheme), lineWidth: 2.5)
                }
            }
        }
        .buttonStyle(.plain)
    }

    // MARK: Customize

    private var customButton: some View {
        Button {
            onCustomize()
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "gearshape")
                Text("自订")
                    .font(.system(size: 17, weight: .semibold))
            }
            .frame(maxWidth: isRegular ? 380 : .infinity)
            .frame(height: 48)
            .background(.quaternary, in: Capsule())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.primary)
        .frame(maxWidth: .infinity, alignment: .center)
    }
}

#Preview {
    ReaderView(book: Book.samples[0])
        .environmentObject(LibraryStore.preview)
}
