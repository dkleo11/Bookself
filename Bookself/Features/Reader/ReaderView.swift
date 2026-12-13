import SwiftUI
import UIKit
import os

/// 注释面板状态：正文 + 可选跳转目标（`targetPage < 0` / nil = 目标不在正文页序里）。
struct ReaderFootnotePopup: Equatable {
    let text: String
    let targetPage: Int?
    let anchor: Int?
}

/// 目录面板「标注」区的一行：高亮 / 笔记 / 书签共用同一套信息层级。
/// `title` 是高亮原文、笔记正文或书签页；`subtitle` 是「章节 · 第 N 页」。
private struct ReaderAnnotationItem: Identifiable {
    enum Kind { case highlight, note, bookmark }

    let id: String
    let kind: Kind
    let title: String
    let subtitle: String?
    /// 当前排版里的目标页（0 基）；nil = 解析不到，行保留但不可跳转。
    let pageIndex: Int?
    let colorHex: String?
}

/// 高亮色点用的十六进制颜色解析（目录「标注」区不依赖正文渲染层的私有实现）。
private func readerAnnotationColor(hex: String) -> Color {
    var value = hex.trimmingCharacters(in: .whitespacesAndNewlines)
    if value.hasPrefix("#") { value.removeFirst() }
    guard value.count == 6 || value.count == 8, let raw = UInt64(value, radix: 16) else {
        return BooksTheme.accent
    }
    let r: Double
    let g: Double
    let b: Double
    if value.count == 8 {
        r = Double((raw >> 24) & 0xFF) / 255
        g = Double((raw >> 16) & 0xFF) / 255
        b = Double((raw >> 8) & 0xFF) / 255
    } else {
        r = Double((raw >> 16) & 0xFF) / 255
        g = Double((raw >> 8) & 0xFF) / 255
        b = Double(raw & 0xFF) / 255
    }
    return Color(red: r, green: g, blue: b)
}

/// 目录面板顶部的四个分段：章节 / 高亮 / 笔记 / 书签。
/// 顺序固定（章节排第一、作为默认分段）；数量只影响角标，不决定分段是否可点。
enum ReaderContentsTab: String, CaseIterable, Identifiable {
    case chapters, highlights, notes, bookmarks

    var id: String { rawValue }

    var title: String {
        switch self {
        case .chapters: return "章节"
        case .highlights: return "高亮"
        case .notes: return "笔记"
        case .bookmarks: return "书签"
        }
    }

    /// 每个分段自己的空态标题：某一类为空只影响这一页，不会让整个面板消失。
    func emptyTitle(bookFormat: BookFormat) -> String {
        switch self {
        case .chapters:
            return bookFormat == .pdf ? "该 PDF 无章节" : "暂无章节"
        case .highlights: return "暂无高亮"
        case .notes: return "暂无笔记"
        case .bookmarks: return "暂无书签"
        }
    }

    /// 空态补充说明：告诉用户这一类内容从哪里产生。
    func emptyDetail(bookFormat: BookFormat) -> String {
        switch self {
        case .chapters:
            return bookFormat == .pdf
                ? "PDF 没有章节结构，可用页脚进度条跳页。"
                : "EPUB 解析未产生章节，可用页脚进度条跳页。"
        case .highlights: return "在正文中选中文字并添加高亮后，会列在这里。"
        case .notes: return "在正文中添加笔记后，会列在这里。"
        case .bookmarks: return "添加书签后，会列在这里。"
        }
    }

    /// VoiceOver 读法：标题 + 数量（0 项也明确读出，不静默隐藏）。
    func accessibilityLabel(count: Int) -> String {
        count > 0 ? "\(title)，\(count) 项" : "\(title)，暂无内容"
    }

    /// 分段上的文字：数量常显（含 0）——「高亮 0」比静默隐藏更诚实，段宽也不会随数量跳动。
    /// 402pt 宽的 iPhone 上「章节 19 / 高亮 0 / 笔记 0 / 书签 1」仍放得下；更窄时由系统
    /// 分段控件自行缩字号 / 截断，不靠隐藏 0 来省地方。
    func segmentTitle(count: Int) -> String {
        "\(title) \(max(count, 0))"
    }
}

/// 目录分段状态：默认「章节」；数量为 0 的分段仍然可选中并显示该分类空态。
/// 纯值类型，分段切换 / 角标 / 空态规则都由这里单一决定，便于回归测试。
struct ReaderContentsTabState: Equatable {
    private(set) var selected: ReaderContentsTab

    /// 各分段数量快照（角标数据源）。
    var counts: [ReaderContentsTab: Int]

    init(selected: ReaderContentsTab = .chapters,
         counts: [ReaderContentsTab: Int] = [:]) {
        self.selected = selected
        self.counts = counts
    }

    func count(for tab: ReaderContentsTab) -> Int {
        max(counts[tab] ?? 0, 0)
    }

    func isSelected(_ tab: ReaderContentsTab) -> Bool { selected == tab }

    /// 空分类不置灰：按钮永远可点，点进去由该分类自己的空态提示。
    /// 不能因为某一类为空就让其它分类也切不过去。
    func isSelectable(_ tab: ReaderContentsTab) -> Bool { true }

    var selectedIsEmpty: Bool { count(for: selected) == 0 }

    mutating func select(_ tab: ReaderContentsTab) { selected = tab }
}

/// 阅读器自动完成的纯判定：进度真正到 100% 且这本书还没标记已读完时才触发。
///
/// 抽成无状态逻辑便于单测，也明确排除 NaN/∞；真正的「只写一次」由
/// `LibraryStore.markFinished` 的幂等 guard 兜底，已读完的书再翻到末页不会重复写。
enum ReaderCompletionLogic {
    static func shouldAutoFinish(progress: Double, isFinished: Bool) -> Bool {
        guard !isFinished, progress.isFinite else { return false }
        return progress >= 1.0
    }
}

/// 打开书时「记录 → 恢复位置」的纯决策（P0-2）。
///
/// 背景：取消已读完会把 <1 的新进度写回记录，但服务器上还残留一条旧的
/// `progress=1.0`。`ReaderView.applyRecord` / `adoptRestoredPage` 若照旧按它落末页
/// 并以 1.0 调 `markOpened`，卡片会重新变成 100%，下一次翻页又自动「已读完」。
/// 这里把「这条记录是不是取消前的旧 100%」抽成可单测的纯函数：
/// 本机未读完 + 有完成状态修改时间 + 记录事件时间不晚于它 → 视为陈旧，
/// 不用记录的 page / progress / locator，改用本机取消后的进度恢复。
enum ReaderOpenRestore {
    struct Plan: Equatable {
        /// 用于恢复落页的进度（0…1）。
        var progress: Double
        /// 记录页号（1 基）；nil = 不按页号恢复（取消后的旧末页页码必须丢弃）。
        var pageNumber: Int?
        /// 跨排版定位串；nil = 不复用（旧 locator 指向读完时的末页）。
        var locator: String?
        /// true = 这次是程序化恢复（已读完重读 / 刚取消重开），不得回写书架进度。
        var suppressRestoreWrite: Bool
    }

    /// 记录是否是「本机取消 / 状态变更之后仍残留的旧 100%」。
    static func isStaleHundred(
        progress: Double,
        eventAt: Date?,
        knownStateAt: Date?,
        localIsFinished: Bool
    ) -> Bool {
        guard !localIsFinished, progress.isFinite, progress >= 1,
              let knownStateAt else { return false }
        guard let eventAt else { return true }
        // 侧车 / home 的时间戳只有整秒：完成侧必须**严格更晚**（整秒）才算真实
        // 重读完，同秒并列一律判陈旧 —— 取消赢（P2-A），同一份 1.0 记录每轮重新
        // 到达也不会反复把书翻回已完成。
        return !SidecarStore.finishBeatsCancel(eventAt, cancelAt: knownStateAt)
    }

    static func plan(
        record: BookRecord,
        localBook: Book,
        cancellationStateAt: Date?
    ) -> Plan {
        let recordProgress = record.progress.isFinite
            ? min(max(record.progress, 0), 1) : 0
        // 1.0 的陈旧判定只认明确的完成**事件**时间（`finishedChangedAt`）。
        // `updatedAt` 是队列写入 / 推送时刻：延迟推送的旧 100% 会带着晚于取消的
        // 写入时间，退回它就是允许旧完成反杀新取消（复审 §2.3）。没有事件时间的
        // 1.0 在本机有取消状态时一律视为陈旧；旧客户端更晚的真实完成要写事件时间
        // 才能生效（与 `LibraryStore.applyReadingRecord` 同一口径）。
        let explicitEventAt = record.finishedChangedAt
        let staleHundred = isStaleHundred(
            progress: recordProgress,
            eventAt: explicitEventAt,
            knownStateAt: cancellationStateAt,
            localIsFinished: localBook.isFinished
        )
        // 这条记录的事件时间不晚于本机取消：无论它是不是旧 100%，恢复落页都是
        // 程序化定位，不能回写书架进度（否则取消后的 42% 会被下一页比例写回，
        // 极端情况落到末页就是 100%，下一次翻页又自动完成）。
        // <1 的普通阅读记录没有事件时间时，仍可退回写入时间比较「记录早于取消」。
        // 同秒并列按「记录不晚于取消」处理（P2-A）：取消赢。
        let recordOlderThanCancel = !localBook.isFinished
            && cancellationStateAt.map {
                SidecarStore.stateEventOrder(explicitEventAt ?? record.updatedAt, versus: $0) != .later
            } ?? false
        let suppress = staleHundred || recordOlderThanCancel
        var plan = Plan(
            progress: staleHundred
                ? (localBook.progress.isFinite ? min(max(localBook.progress, 0), 1) : 0)
                : recordProgress,
            pageNumber: staleHundred ? nil : ((record.page ?? 0) > 0 ? record.page : nil),
            locator: staleHundred ? nil : record.locator,
            suppressRestoreWrite: suppress
        )
        // 已读完的书恢复落页本来就是程序化定位，等用户真的翻页再取消已读完。
        if localBook.isFinished { plan.suppressRestoreWrite = true }
        return plan
    }

    /// 程序化落页的写回（生产阅读器 `adoptRestoredPage` 的真实实现）。
    ///
    /// 已读完重读 / 刚取消重开都不写书架进度：恢复出的页号可能是旧排版口径，
    /// 写回去会把取消后的 42% 变成 100%，下一次翻页又自动完成（P0-2）。
    @MainActor
    static func adoptRestoredPage(
        library: LibraryStore,
        book: Book,
        index: Int,
        pageCount: Int,
        suppressRestoreWrite: Bool
    ) {
        let count = max(pageCount, 1)
        let clamped = min(max(index, 0), count - 1)
        guard !suppressRestoreWrite else { return }
        UserDefaults.standard.set(clamped, forKey: LegacyRecordSeed.pageDefaultsKey(bookID: book.id))
        library.markOpened(book, progress: Double(clamped + 1) / Double(count))
    }
}

/// 进度条命中层的可起手形状：把整页宽的命中带拆成若干横向分段（页面坐标，
/// 调用方已减去命中层自身原点）。分段之间的空隙正是左右两个 44pt 按钮，
/// 既不挡按钮点击，也保留整页宽的左右拖动余量。
private struct ReaderScrubHitShape: Shape {
    let rects: [CGRect]

    func path(in rect: CGRect) -> Path {
        var path = Path()
        for item in rects {
            path.addRect(CGRect(
                x: rect.minX + item.minX,
                y: rect.minY + item.minY,
                width: item.width,
                height: item.height
            ))
        }
        return path
    }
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
    /// 目录面板：目录来自真实解析出的章节（标题优先取 EPUB nav/NCX）。
    @State private var showContents = false
    /// Pencil 划线的打断令牌：目录/设置/菜单弹出、进后台时自增，正文层据此
    /// 取消进行中的笔迹（不提交半截标注）。
    @State private var pencilInterruptToken = 0
    /// 目录面板当前选中的分段（章节 / 高亮 / 笔记 / 书签），打开时重置为「章节」。
    @State private var contentsTabs = ReaderContentsTabState()
    /// 脚注 / 尾注弹窗（点击正文里的 noteref 时设置，不跳页）。
    /// 同文件 / aside / 图标型 → 弹面板；面板里再给「跳到注释」，跨文档尾注不会走到这里。
    @State private var footnotePopup: ReaderFootnotePopup?
    /// 最近一次点中正文内链的时刻：外层的整页轻点手势（1/6 翻页 / 中间切工具栏）
    /// 与 UITextView 的链接轻点是并行的，同一次点击两者都会触发；链接动作发生后
    /// 这么短时间内的页面轻点一律放弃，避免「点脚注号弹出注释的同时又翻了一页」。
    @State private var lastLinkAction: Date?
    /// 打开时记录里已有的标注 id：删除后靠基线差集把删除同步回记录。
    @State private var annotationBaselineHighlights: Set<UUID> = []
    @State private var annotationBaselineNotes: Set<UUID> = []

    // MARK: 真实正文 + 记录路由
    /// 解析出的真实页内容（nil = 还在排版）。示例文本只在解析失败/没有文件时回退。
    @State private var loadedPages: [String]?
    @State private var isPreparingBook = true
    /// 带链接/锚点的章节数据（分页原料）。
    @State private var parsedBook: ParsedBook?
    /// 真实分页结果（nil = 还没算出第一份可用分页；正文不显示，只显示「正在排版…」）。
    @State private var paginated: BookPaginator.Result?
    /// 正在按新的排版参数重排：保留上一份可横向翻的页，并叠「正在排版…」提示。
    @State private var isPaginating = true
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
    /// 回跳来路栈：链跳（目录 / 内部链接）、进度拖动提交、快翻提交都 push 到这里，
    /// 页脚唯一的回跳钮按「最近一次来路」优先，连点逐条回退。两类来路不会再互相清空。
    @State private var jumpBackHistory = ReaderPageLogic.JumpBackHistory()
    /// 10 秒滚动窗口内的用户主动翻页事件：累计 > 10 页时提供「回跳」。
    @State private var turnEvents: [ReaderPageLogic.TurnEvent] = []
    /// 进度条拖动预览位置（0...1）；nil = 未在拖动。
    @State private var scrubFraction: Double?
    /// 本次触摸已被判定为「拖动进度条」的会话锁。pageDeck 的翻页 DragGesture
    /// 与 scrub 同时识别时，它必须先看这把锁：拖动期间翻页手势完全不动作，
    /// 不置 isTurning / isSettling，否则 scrub 会被自己的 guard 卡死（自动松开）。
    @State private var scrubSessionActive = false
    /// 拖动预览目标页（0 基）：`handleScrubChanged` 与 `scrubFraction` 同时固化。
    /// 页脚页码 / 章节提示 / 松手提交都读它，保证「看到哪页就提交哪页」，
    /// 不再让 onEnded 的手指坐标在最后一帧后多跨几页。
    @State private var scrubPreviewTarget: Int?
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
    /// 这次打开读取的是「本机刚取消已读完之后仍残留的旧 100%」记录：
    /// 恢复落页只定位、不写书架进度（否则卡片会重新变成 100%，P0-2）。
    @State private var restoringCancelledRecord = false
    /// 阅读页版心的唯一真源：分页、正文框、页脚全部从这里算。
    /// 这里只要有一处和视图不一致，就会出现「最后一行被切掉半截」。
    private struct ReaderPageMetrics: Equatable {
        let pageSize: CGSize
        let horizontalInset: CGFloat
        let topInset: CGFloat
        let bottomInset: CGFloat
        /// 正文自然行高（不含行距）：页脚间隙按它缩放。
        let lineHeight: CGFloat
        let safeArea: ReaderPageLayout.SafeArea

        /// 版心只从 `ReaderPageLayout` 取数：页眉 52、页脚按钮带 12+44 都是那边算出来的；
        /// 正文与页脚之间的间隙按正文自然行高缩放（字号越大留白越大，不再用死值）。
        /// `safeArea` 只在容器把内容铺到屏幕边缘（没有缩进安全区）时补上真实 inset，
        /// 避免「第一行钻进灵动岛 / 页码压在 Home 指示器」；正常呈现时是 0，不会重复预留。
        static func phone(size: CGSize, pageMargin: CGFloat, lineHeight: CGFloat,
                          safeArea: ReaderPageLayout.SafeArea = .none) -> ReaderPageMetrics {
            ReaderPageMetrics(
                pageSize: size,
                horizontalInset: 48 + size.width * pageMargin,
                topInset: ReaderPageLayout.topInset + safeArea.extraTop,
                bottomInset: ReaderPageLayout.footerReserve(lineHeight: lineHeight) + safeArea.extraBottom,
                lineHeight: lineHeight,
                safeArea: safeArea
            )
        }

        var textWidth: CGFloat { max(pageSize.width - horizontalInset * 2, 1) }
        var textHeight: CGFloat { max(pageSize.height - topInset - bottomInset, 1) }
        var textRect: CGRect {
            CGRect(x: horizontalInset, y: topInset, width: textWidth, height: textHeight)
        }
        /// 坐标盒子：正文 / 页眉带 / 页脚带 / 进度条 / 页码 / 命中区都从它取。
        var box: ReaderPageLayout.Box {
            ReaderPageLayout.Box(pageSize: pageSize, horizontalInset: horizontalInset,
                                 lineHeight: lineHeight, safeArea: safeArea)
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

    /// 分页 / 渲染 / 页脚间距共用的排版参数：字体、字号、行距、字距、对齐只有这一份，
    /// 任何一处单独改都会让分页边界和屏幕上的行数对不上。
    private var readerStyle: BookPaginator.Style {
        BookPaginator.Style(
            fontSize: fontSize,
            lineSpacing: fontSize * (lineMultiplier - 1),
            tracking: characterSpacing,
            kerning: kerning,
            bold: theme.isBold || customBold,
            fontFamily: customFontRaw,
            justified: customAlignmentRaw == "justified" && allowJustifyRaw != 0
        )
    }

    /// 正文自然行高（不含行距）：页脚间隙按它缩放，字号 14 / 20 / 32 三档的间距按比例变化。
    private var readerTextLineHeight: CGFloat {
        BookPaginator.font(readerStyle).lineHeight
    }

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

    /// 正文页：分页结果（真实分页或保守估算）是唯一可显示的「页」。
    /// 还没算出分页时返回空串占位，界面由「正在排版…」分支接管——绝不把整章当一页。
    private var pages: [String] {
        if let paginated {
            return paginated.pages.map(\.text)
        }
        return [""]
    }

    /// 有真实内容才允许写进度：整页「尚未下载」时不能把 progress 写成 100%。
    private var isContentAvailable: Bool {
        contentUnavailableMessage == nil && loadedPages != nil
    }

    /// 这次打开的是「已读完」的书：恢复落页不写书架进度，等用户真的翻页时
    /// `markOpened` 才自动取消已读完并写入新进度。
    private var isOpeningFinishedBook: Bool {
        (library.books.first(where: { $0.id == book.id }) ?? book).isFinished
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

    /// 分页结果的逐页锚点表：用当前这次分页（`result.pages`）生成，绝不依赖
    /// `paginated` 状态——首次恢复时 `paginated` 还没赋值，旧实现会回退成
    /// 「每章一条、startOffset=0」的章节级锚点，locator 只能解到章起始页。
    private static func pageAnchors(for pages: [BookPaginator.Page]) -> [ReaderLocator.PageAnchor] {
        pages.map {
            ReaderLocator.PageAnchor(
                chapterKey: $0.chapterKey,
                startOffset: $0.startOffset,
                length: ($0.text as NSString).length
            )
        }
    }

    /// 当前排版的页锚点表：只依赖「章节 key + 章内起点 + 页长」，与 UI 无关。
    private func pageAnchors() -> [ReaderLocator.PageAnchor] {
        if let paginated, !paginated.pages.isEmpty {
            return Self.pageAnchors(for: paginated.pages)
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
    ///
    /// `pages` 是**本次刚算出的分页结果**（首次恢复时 `paginated` 还没赋值，
    /// 不能读状态）；不传时退回当前状态（书签 / 回跳等已分页场景）。
    private func pageFromRecordLocator(pages pageList: [BookPaginator.Page]? = nil) -> Int? {
        guard let raw = recordLocator,
              case .chapter(let key, let offset, _, let quote) = ReaderLocator.parse(raw),
              let parsedBook,
              let chapterIndex = chapterKeys.firstIndex(of: key) else { return nil }
        let text = parsedBook.chapters[chapterIndex].text
        guard let resolved = ReaderLocator.resolveOffset(
            chapterText: text, recordedOffset: offset, quote: quote
        ) else { return nil }
        let anchors = pageList.map { Self.pageAnchors(for: $0) } ?? pageAnchors()
        return ReaderLocator.pageIndex(chapterKey: key, offset: resolved, anchors: anchors)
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

    private var isCurrentPageBookmarked: Bool {
        bookmarks.contains { bookmarkPageIndex($0) == pageIndex }
    }

    var body: some View {
        GeometryReader { geo in
            let spread = sizeClass == .regular && geo.size.width > geo.size.height
            // 版心 / 页眉 / 页脚共用同一份坐标：`geo.size` 是否已缩进安全区由内容在
            // 窗口里的起点判断（见 `ReaderPageLayout.SafeArea`），两种情况都不会重复或漏预留。
            let safeArea = ReaderPageLayout.SafeArea(
                top: geo.safeAreaInsets.top,
                bottom: geo.safeAreaInsets.bottom,
                contentOriginInWindow: geo.frame(in: .global).minY
            )
            let metrics = ReaderPageMetrics.phone(size: geo.size, pageMargin: pageMargin,
                                                  lineHeight: readerTextLineHeight, safeArea: safeArea)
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
                    pageDeck(size: geo.size, spread: spread, metrics: metrics)
                    .contentShape(Rectangle())
                    .simultaneousGesture(
                        SpatialTapGesture().onEnded { value in
                            handleTap(value.location, size: geo.size, box: metrics.box)
                        }
                    )
                    // Simultaneous, so the body UITextView keeps its own long-press
                    // selection and drag handles; only horizontal-dominant drags
                    // are allowed to move the page card. 起点落在进度条命中带里的
                    // 触摸一律交给 scrub（见 handleDragChanged 开头的互斥 guard）。
                    .simultaneousGesture(
                        DragGesture(minimumDistance: 12)
                            .onChanged { value in
                                handleDragChanged(value, size: geo.size, spread: spread, box: metrics.box)
                            }
                            .onEnded { value in
                                handleDragEnded(value, size: geo.size, spread: spread, box: metrics.box)
                            }
                    )

                    if chromeVisible {
                        chrome(spread: spread)
                            .transition(.opacity)
                    }

                    footer(spread: spread, box: metrics.box)
                        .zIndex(2)

                    // 重排（改字号 / 旋转 / 首次分页）期间保留上一份已经分好的页：
                    // 页面照常可以横向翻，只叠一条不可点的提示，绝不显示能上下滚的整章页。
                    if isPaginating, paginated != nil {
                        Text("正在排版…")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .modifier(OfficialGlassCapsule())
                            .allowsHitTesting(false)
                            .transition(.opacity)
                            .zIndex(4)
                    }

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
                        .modifier(OfficialGlassCapsule())
                        // 浮层只落在页脚按钮带里（`floatingRect`），绝不压正文：
                        // 原来固定 `padding(.top, 52)`，正好盖住正文第一行。
                        .padding(.bottom, ReaderPageLayout.footerButtonBottomInset)
                        .frame(maxHeight: .infinity, alignment: .bottom)
                        .transition(.opacity)
                        .zIndex(6)
                }

                if let footnotePopup {
                    footnotePopupView(footnotePopup)
                        .zIndex(7)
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
            #if DEBUG
            // 截图验收钩子：模拟器里长按选字/点脚注链接不可靠，用
            // BOOKSELF_UI_DEMO=footnote 启动即可直接呈现脚注弹窗（仅 DEBUG）。
            if ProcessInfo.processInfo.environment["BOOKSELF_UI_DEMO"] == "footnote" {
                footnotePopup = ReaderFootnotePopup(
                    text: "注释示例：孙中山《伦敦蒙难记》英文原著于 1897 年 1 月在伦敦出版，"
                        + "本页脚注面板用于展示官方玻璃面板的渲染效果。",
                    targetPage: nil,
                    anchor: nil
                )
            }
            #endif
            // 用户选的字体需要导入本机文件、而文件已被删除/从未导入：明确提示回退，
            // 不静默伪装。导入入口在「自订主题 → 字体」或「设置 → 阅读字体」。
            // 已下线的旧固定槽位（retiredTokens：旧 id / 别名）也要纳入：本机没有
            // 对应文件时同样给一次通用提示，且文案里不出现具体字体名。
            let retired = ReaderFontCatalog.retiredTokens(for: customFontRaw) != nil
            if ReaderFontCatalog.option(id: customFontRaw)?.supportsImport == true
                || ReaderFontCatalog.isImportedFontId(customFontRaw)
                || retired {
                let resolution = ReaderFontLibrary.shared.resolve(
                    familyKey: customFontRaw, bold: customBold, size: fontSize
                )
                if let reason = resolution.fallbackReason {
                    showToast(retired ? reason : reason + " · 可在设置 → 阅读字体中导入")
                }
            }
        }
        .onChange(of: pageIndex) { _, newValue in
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
                // 失活/后台：进行中的 Pencil 笔迹立即作废（不提交）。
                pencilInterruptToken += 1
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
        .sheet(isPresented: $showContents) {
            contentsSheet
        }
        // 目录 / 设置 / 阅读菜单 / 自订主题弹出：打断进行中的 Pencil 划线。
        .onChange(of: showContents) { _, open in
            if open { pencilInterruptToken += 1 }
        }
        .onChange(of: showSettings) { _, open in
            if open { pencilInterruptToken += 1 }
        }
        .onChange(of: showReaderMenu) { _, open in
            if open { pencilInterruptToken += 1 }
        }
        .onChange(of: showCustomTheme) { _, open in
            if open { pencilInterruptToken += 1 }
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
                    // 命中区 = 整块实心胶囊，不只是「返回」两个字。
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .padding(.top, 6)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: 目录 / 注释

    /// 目录面板：顶部四个并列分段（章节 / 高亮 / 笔记 / 书签）切换下方列表。
    /// 章节来自真实解析结果；三类标注与 Android 同一数据源口径，行内点击跳回位置。
    /// 分段切换统一把列表重置到顶部（`.id(tabs.selected)`），不保留各自滚动位置。
    private var contentsSheet: some View {
        let highlights = annotationItems(of: .highlight)
        let notes = annotationItems(of: .note)
        let bookmarks = annotationItems(of: .bookmark)
        let chapters: [ParsedChapter] = parsedBook?.chapters ?? []
        let tabs = contentsTabSnapshot(
            chapterCount: chapters.count,
            highlightCount: highlights.count,
            noteCount: notes.count,
            bookmarkCount: bookmarks.count
        )
        return NavigationStack {
            VStack(spacing: 0) {
                contentsTabBar(tabs)
                    .padding(.horizontal, 16)
                    .padding(.top, 10)
                    .padding(.bottom, 10)
                Divider()
                    .opacity(0.4)
                List {
                    contentsTabContent(
                        tabs.selected,
                        chapters: chapters,
                        highlights: highlights,
                        notes: notes,
                        bookmarks: bookmarks
                    )
                }
                .listStyle(.plain)
                // 分段切换统一回到列表顶部（不保留各类别滚动位置），行为一致、可预期。
                .id(tabs.selected)
            }
            .navigationTitle("目录")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { showContents = false }
                }
            }
        }
    }

    /// 把当前 @State 的选中项和本轮渲染的数量拼成一个只读快照，供分段栏与列表共用。
    private func contentsTabSnapshot(chapterCount: Int, highlightCount: Int,
                                     noteCount: Int, bookmarkCount: Int) -> ReaderContentsTabState {
        ReaderContentsTabState(
            selected: contentsTabs.selected,
            counts: [
                .chapters: chapterCount,
                .highlights: highlightCount,
                .notes: noteCount,
                .bookmarks: bookmarkCount,
            ]
        )
    }

    /// 顶部四分段：苹果官方系统分段控件——SwiftUI `Picker` + `.pickerStyle(.segmented)`，
    /// 与 Metrodo 同一套实现。这里不叠任何自定义玻璃 / 材质 / 分隔线 / 胶囊：
    /// iOS 26 由系统自动呈现官方 Liquid Glass 分段外观，iOS 17–18 自动回退到
    /// 系统默认分段外观（系统控件自带的默认外观就是苹果官方给旧系统的回退）。
    /// 数量为 0 时只显示标题，>0 时附在标题后（「章节 15」），避免「章节 0」这种噪声；
    /// 空分类仍然可点（分段控件不置灰），点进去由该分类自己的空态提示。
    /// 选中切换仍只写 `contentsTabs.select`，段内高亮动画由系统控件负责；
    /// 列表重置沿用 0.18s、reduceMotion 时直接切换。
    private func contentsTabBar(_ tabs: ReaderContentsTabState) -> some View {
        Picker("目录分类", selection: contentsTabBinding()) {
            ForEach(ReaderContentsTab.allCases) { tab in
                Text(contentsTabTitle(tab, count: tabs.count(for: tab)))
                    .tag(tab)
                    // 视觉上「高亮 0」，VoiceOver 读「高亮，暂无内容」：数量与空态都不丢。
                    .accessibilityLabel(tab.accessibilityLabel(count: tabs.count(for: tab)))
            }
        }
        .pickerStyle(.segmented)
        .accessibilityHint("切换目录内容：章节、高亮、笔记或书签")
    }

    /// Picker 的选中绑定：读当前 @State，写回时按 reduceMotion 决定是否带动画。
    /// 仍然走 `isSelectable` / `isSelected` 的模型规则（空分类永远可点、不重复选中）。
    private func contentsTabBinding() -> Binding<ReaderContentsTab> {
        Binding(
            get: { contentsTabs.selected },
            set: { tab in
                guard tab != contentsTabs.selected, contentsTabs.isSelectable(tab) else { return }
                if reduceMotion {
                    contentsTabs.select(tab)
                } else {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        contentsTabs.select(tab)
                    }
                }
            }
        )
    }

    /// 分段标题：数量常显（含 0）——与旧「含 0 常显」口径一致，0 项不再静默隐藏。
    private func contentsTabTitle(_ tab: ReaderContentsTab, count: Int) -> String {
        tab.segmentTitle(count: count)
    }

    /// 当前分段对应的列表内容：只显示该类别；空分类显示自己的空态。
    @ViewBuilder
    private func contentsTabContent(_ tab: ReaderContentsTab,
                                    chapters: [ParsedChapter],
                                    highlights: [ReaderAnnotationItem],
                                    notes: [ReaderAnnotationItem],
                                    bookmarks: [ReaderAnnotationItem]) -> some View {
        switch tab {
        case .chapters:
            if chapters.isEmpty {
                contentsEmptyRow(tab)
            } else {
                Section {
                    ForEach(chapters.indices, id: \.self) { index in
                        contentsChapterRow(index, chapters[index])
                    }
                }
            }
        case .highlights:
            contentsAnnotationSection(tab, items: highlights)
        case .notes:
            contentsAnnotationSection(tab, items: notes)
        case .bookmarks:
            contentsAnnotationSection(tab, items: bookmarks)
        }
    }

    private func contentsChapterRow(_ index: Int, _ chapter: ParsedChapter) -> some View {
        Button {
            showContents = false
            jumpToChapter(index)
        } label: {
            HStack(spacing: 10) {
                Text(chapter.title)
                    .font(.system(size: 15))
                    .lineLimit(2)
                Spacer(minLength: 0)
                if chapterIndex(forPage: pageIndex) == index {
                    Text("当前位置")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func contentsAnnotationSection(_ tab: ReaderContentsTab,
                                           items: [ReaderAnnotationItem]) -> some View {
        if items.isEmpty {
            contentsEmptyRow(tab)
        } else {
            Section {
                ForEach(items) { annotationRow($0) }
            }
        }
    }

    /// 单个分段的空态（不影响其它分段）：标题按分类/格式区分，下面一句说明内容怎么产生。
    private func contentsEmptyRow(_ tab: ReaderContentsTab) -> some View {
        Section {
            VStack(spacing: 6) {
                Text(tab.emptyTitle(bookFormat: book.format))
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(.secondary)
                Text(tab.emptyDetail(bookFormat: book.format))
                    .font(.system(size: 13))
                    .foregroundStyle(.tertiary)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 26)
            .accessibilityElement(children: .combine)
            .listRowSeparator(.hidden)
        }
    }

    private func annotationRow(_ item: ReaderAnnotationItem) -> some View {
        Button {
            guard let page = item.pageIndex else { return }
            showContents = false
            jumpToPageIndex(page)
        } label: {
            HStack(alignment: .top, spacing: 10) {
                annotationIcon(item)
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.title.isEmpty ? "（无内容）" : item.title)
                        .font(.system(size: 14))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    if let subtitle = item.subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
                if item.pageIndex != nil {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .padding(.top, 3)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(item.pageIndex == nil)
    }

    @ViewBuilder
    private func annotationIcon(_ item: ReaderAnnotationItem) -> some View {
        switch item.kind {
        case .highlight:
            Circle()
                .fill(readerAnnotationColor(hex: item.colorHex ?? "#FFD54A"))
                .frame(width: 9, height: 9)
                .frame(width: 20, height: 20)
        case .note:
            Image(systemName: "note.text")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(BooksTheme.accent)
                .frame(width: 20, height: 20)
        case .bookmark:
            Image(systemName: "bookmark.fill")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(BooksTheme.accent)
                .frame(width: 20, height: 20)
        }
    }

    /// 当前记录里的全部标注（与 Android 的 buildSpannable / 目录面板同一数据源口径：
    /// 高亮取原文、笔记取笔记正文、书签取页码/章节）。
    private func annotationItems(of kind: ReaderAnnotationItem.Kind) -> [ReaderAnnotationItem] {
        let annotations = LegacyRecordSeed.legacyAnnotations(bookID: book.id)
        let total = max(pages.count, 1)
        var items: [ReaderAnnotationItem] = []
        switch kind {
        case .highlight:
            for highlight in annotations.highlights {
                let page = pageIndex(forLocator: highlight.locator)
                items.append(ReaderAnnotationItem(
                    id: "h-\(highlight.id.uuidString)",
                    kind: .highlight,
                    title: Self.annotationSnippet(highlight.text),
                    subtitle: locationLine(page: page, locator: highlight.locator),
                    pageIndex: page,
                    colorHex: highlight.colorHex
                ))
            }
        case .note:
            for note in annotations.notes {
                let page = pageIndex(forLocator: note.locator)
                items.append(ReaderAnnotationItem(
                    id: "n-\(note.id.uuidString)",
                    kind: .note,
                    title: Self.annotationSnippet(note.text),
                    subtitle: locationLine(page: page, locator: note.locator),
                    pageIndex: page,
                    colorHex: nil
                ))
            }
        case .bookmark:
            for bookmark in bookmarks {
                let page = bookmarkPageIndex(bookmark)
                let clamped = page.map { min(max($0, 0), total - 1) }
                let pageLabel = clamped.map { "第 \($0 + 1) 页" }
                let title = bookmark.label.isEmpty ? (pageLabel ?? "书签") : Self.annotationSnippet(bookmark.label)
                items.append(ReaderAnnotationItem(
                    id: "b-\(bookmark.id.uuidString)",
                    kind: .bookmark,
                    title: title,
                    subtitle: locationLine(page: clamped, locator: bookmark.locator),
                    pageIndex: clamped,
                    colorHex: nil
                ))
            }
        }
        // 同一类里按页序排列（解析不到页的排最后），目录里更接近正文顺序。
        return items.sorted {
            ($0.pageIndex ?? Int.max) < ($1.pageIndex ?? Int.max)
        }
    }

    /// 章节名 · 第 N 页：位置行的唯一写法（两端一致）。
    private func locationLine(page: Int?, locator: String) -> String? {
        var parts: [String] = []
        if let chapter = chapterTitle(forLocator: locator, page: page), !chapter.isEmpty {
            parts.append(chapter)
        }
        if let page {
            parts.append("第 \(page + 1) 页")
        }
        return parts.isEmpty ? "位置不可用" : parts.joined(separator: " · ")
    }

    private func chapterTitle(forLocator locator: String, page: Int?) -> String? {
        if case .chapter(let key, _, _, _) = ReaderLocator.parse(locator),
           let index = chapterKeys.firstIndex(of: key),
           let parsedBook, parsedBook.chapters.indices.contains(index) {
            return parsedBook.chapters[index].title
        }
        if let page, let index = chapterIndex(forPage: page),
           let parsedBook, parsedBook.chapters.indices.contains(index) {
            return parsedBook.chapters[index].title
        }
        return nil
    }

    /// 标注 locator（新 `ep:` / 旧 `page:`）→ 当前排版的页下标。
    /// 解析不到时返回 nil（该行仍列出，但不可跳转）。
    private func pageIndex(forLocator locator: String) -> Int? {
        switch ReaderLocator.parse(locator) {
        case .chapter(let key, let offset, _, let quote):
            guard let parsedBook,
                  let chapterIndex = chapterKeys.firstIndex(of: key) else { return nil }
            let text = parsedBook.chapters[chapterIndex].text
            let resolved = ReaderLocator.resolveOffset(
                chapterText: text, recordedOffset: offset, quote: quote
            ) ?? offset
            return ReaderLocator.pageIndex(chapterKey: key, offset: resolved, anchors: pageAnchors())
        case .legacyPage(let page, _, _):
            guard page >= 0, !pages.isEmpty else { return nil }
            return min(max(page, 0), pages.count - 1)
        default:
            return nil
        }
    }

    /// 标注摘要：折成单行并限长，列表里不会因为一段长笔记撑爆行高。
    private static func annotationSnippet(_ text: String, limit: Int = 80) -> String {
        let single = text
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard single.count > limit else { return single }
        return String(single.prefix(limit)) + "…"
    }

    /// 当前页属于第几章（分页结果优先；「一章一页」时页号就是章下标）。
    private func chapterIndex(forPage index: Int) -> Int? {
        if let paginated, paginated.pages.indices.contains(index) {
            return paginated.pages[index].chapterIndex
        }
        if let parsedBook, parsedBook.chapters.indices.contains(index) { return index }
        return nil
    }

    private func pageForChapter(_ chapter: Int) -> Int {
        if let paginated, paginated.chapterStartPage.indices.contains(chapter) {
            return paginated.chapterStartPage[chapter]
        }
        return min(max(chapter, 0), max(pages.count - 1, 0))
    }

    private func jumpToChapter(_ chapter: Int) {
        jumpToPageIndex(pageForChapter(chapter))
    }

    /// 目录 / 标注 / 书签共用的跳页：只改页号，不写「用户翻页」事件，跳前把来路压进回跳栈。
    private func jumpToPageIndex(_ target: Int) {
        guard !isTurning, !isSettling else { return }
        let clamped = min(max(target, 0), max(pages.count - 1, 0))
        guard clamped != pageIndex else { return }
        turnEvents.removeAll()
        jumpBackHistory.push(
            pageIndex: pageIndex,
            locator: pageLocator(pageIndex),
            source: .link
        )
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            userPageChange = clamped
            userMovedPage = true
            pageIndex = clamped
        }
    }

    /// 注释弹窗：同文件 / aside / 图标型 noteref 只显示正文，不跳页；
    /// 面板里保留「跳到注释 / 关闭」（与 Android 的 FootnotePopup 一致）。
    private func footnotePopupView(_ popup: ReaderFootnotePopup) -> some View {
        ZStack {
            Color.black.opacity(0.28)
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture { footnotePopup = nil }
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("注释")
                        .font(.system(size: 15, weight: .semibold))
                    Spacer(minLength: 0)
                    Button { footnotePopup = nil } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 13, weight: .semibold))
                            .frame(width: 30, height: 30)
                            .background(.quaternary, in: Circle())
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                }
                ScrollView {
                    Text(popup.text)
                        .font(.system(size: 15))
                        .foregroundStyle(.primary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                }
                .frame(maxHeight: 320)
                HStack(spacing: 12) {
                    Spacer(minLength: 0)
                    if let page = popup.targetPage,
                       let url = Self.internalURL(page: page, anchor: popup.anchor) {
                        Button("跳到注释") {
                            footnotePopup = nil
                            openInternalLink(url)
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.tint)
                    }
                    Button("关闭") { footnotePopup = nil }
                        .buttonStyle(.plain)
                        .font(.system(size: 14, weight: .semibold))
                }
            }
            .padding(16)
            .frame(maxWidth: 420)
            .modifier(OfficialGlassPanel(cornerRadius: 18))
            .padding(.horizontal, 24)
        }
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
            if route.isBlocked {
                showToast("这本书属于另一台服务器，本机已找不到它的配置；本次阅读记录不会写入任何服务器")
            } else if route.origin == .server, !route.usedLocalFallback, !route.usesCurrentServer {
                let name = route.serverName ?? "原服务器"
                showToast("正在读取「\(name)」的阅读记录；保存会写回该服务器，不会动当前书库的服务器")
            }
            // 打开时这本书是不是「已读完」：决定恢复落页与是否把记录进度回写书架。
            // 已读完的书重新打开时先按完成前进度落页，等用户真的翻页再取消已读完。
            // 还要取「已读完状态」的最后修改时间：本机刚取消过的书，服务器可能还残留
            // 一条旧 100% 记录，打开时必须识别出来（P0-2）。
            let openingBook = library.books.first(where: { $0.id == book.id }) ?? book
            let resumingFinished = openingBook.isFinished
            let cancellationStateAt = resumingFinished
                ? nil
                : library.finishedStateChangeDate(for: book.id)

            var record: BookRecord?
            do {
                // 服务器书读侧车时顺带合并本机待重试的进度：断网期间读到的页号
                // 不会退回上一次成功同步的位置。刚取消已读完的本机 pending 优先于
                // 服务器旧 1.0，否则取消会被反杀（P0-2）。
                record = try await ReaderSyncCoordinator.shared.loadReadingRecord(
                    for: book, localCancelledAt: cancellationStateAt
                )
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

            // 打开时这本书是不是「已读完」：决定恢复落页与是否把记录进度回写书架。
            // 已读完的书重新打开时先按完成前进度落页，等用户真的翻页再取消已读完。
            if let record {
                let restorePlan = ReaderOpenRestore.plan(
                    record: record,
                    localBook: openingBook,
                    cancellationStateAt: cancellationStateAt
                )
                // 本机刚取消过、这条记录是取消前的旧 100%：恢复落页不写书架进度。
                restoringCancelledRecord = !resumingFinished && restorePlan.suppressRestoreWrite
                applyRecord(record, restore: restorePlan)
                // 服务器记录（66%）与本机 library.json（2%）经常不一致：打开就
                // 以记录为准回写书架，详情页 / 书库卡片立刻显示服务器进度，
                // 不等分页完成（分页失败时也不会停在 2%）。
                // 已读完的书例外：记录里的 progress 往往是 100%，回写会让书库
                // 在用户翻页前就被改成中间百分比，状态仍是「已读完」自相矛盾。
                // 刚取消的书也例外：旧 100% 记录在 applyReadingRecord 里按事件时间
                // 判 stale，只会刷新最近打开，不会把进度改回 100%。
                if !resumingFinished {
                    applyRecordProgressToLibrary(record)
                }
            } else {
                restoringCancelledRecord = false
                loadBookmarks()
                // 服务器记录被删除（墓碑）或本机还没有记录：本机 UserDefaults 里可能
                // 残留删除前的旧标注。把标注基线设成「当前值」，确保只是打开、没改
                // 标注时，退出 flush 不会把删除前的标注 / 旧进度重放回服务器；用户
                // 真的新增或删除标注时签名变化，仍会正常保存（删除后重读可重建）。
                let legacy = LegacyRecordSeed.legacyAnnotations(bookID: book.id)
                annotationBaselineHighlights = Set(legacy.highlights.map(\.id))
                annotationBaselineNotes = Set(legacy.notes.map(\.id))
                lastAnnotationSignature = annotationSignature()
                if let legacy = LegacyRecordSeed.legacyPageIndex(bookID: book.id) {
                    recordPageNumber = legacy + 1
                }
            }

            if resumingFinished {
                applyFinishedResumePosition(from: openingBook)
            }

            let content = await loadContent()
            loadedPages = content.pages
            // 解析器只给出纯文本（旧回退路径）时也合成一份「章节」：分页、估算切页、
            // 页码/locator 都走同一条链路，页面永远不会退回「一整章一页」。
            parsedBook = content.parsed ?? (
                content.unavailableMessage == nil
                    ? Self.syntheticBook(pages: content.pages, format: book.format)
                    : nil
            )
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

    /// 纯文本回退页 → 合成章节：每页一段、key 用 idx/<下标>（与 BookPaginator 的兜底一致）。
    /// 只用于解析器拿不到结构化章节的旧文件，不影响 EPUB / PDF 的正常解析结果。
    private static func syntheticBook(pages: [String], format: BookFormat) -> ParsedBook {
        ParsedBook(
            chapters: pages.enumerated().map { index, text in
                ParsedChapter(title: "第 \(index + 1) 页", text: text,
                              key: "idx/\(index)", links: [], anchors: [:])
            },
            format: format
        )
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
        // 多 profile：A 书的正文缓存 key 由当前激活服务器的身份决定；当前是 B 时
        // 绝不能拿 B 的同路径缓存冒充 A 的正文。内存里已解析好的内容可以用，
        // 需要重新读文件时必须先切回所属服务器。
        if book.originResolved == .server {
            let route = RecordRouter.route(for: book)
            if route.isBlocked || (!route.usedLocalFallback && !route.usesCurrentServer) {
                return ReaderContent(
                    pages: [""],
                    unavailableMessage: "《\(book.title)》属于另一台服务器，当前书库连接的不是它。为避免打开错误服务器的同路径文件，请先在设置里切换到它所属的服务器。"
                )
            }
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
    ///
    /// 页号 / 进度 / locator 来自 `restore`：刚取消已读完时它们是本机取消后的进度，
    /// 而不是记录里残留的旧末页（P0-2）。
    private func applyRecord(_ record: BookRecord, restore: ReaderOpenRestore.Plan) {
        bookmarks = record.bookmarks
        recordPageNumber = restore.pageNumber
        recordLocator = restore.locator
        // 页码越界 / 记录里只有进度时靠它把位置换算回来（见 restorePosition）。
        recordProgress = restore.progress
        let defaults = UserDefaults.standard
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        // 记录为空时也必须写空数组：否则本机残留的旧标注会「复活」，
        // 并在下一次合并时被推回记录（删除永远同步不出去）。
        if let data = try? encoder.encode(record.highlights) {
            defaults.set(data, forKey: LegacyRecordSeed.highlightsDefaultsKey(bookID: book.id))
        }
        if let data = try? encoder.encode(record.notes) {
            defaults.set(data, forKey: LegacyRecordSeed.notesDefaultsKey(bookID: book.id))
        }
        annotationBaselineHighlights = Set(record.highlights.map(\.id))
        annotationBaselineNotes = Set(record.notes.map(\.id))
        lastAnnotationSignature = annotationSignature()
    }

    /// 打开书时把记录里的阅读进度 / 页码应用回 `LibraryStore`。
    ///
    /// 服务器记录 progress=0.655 / page=154，本机 `library.json` 还停在
    /// progress=0.0232（旧版本打开书只按章节级 locator 落到第 12 页，adoptRestoredPage
    /// 又把 12/560=2% 写回书架）。打开书必须以服务器记录为准回写：
    /// 详情页和书库卡片显示 66%，而不是等下一次同步或永远停在 2%。
    ///
    /// 只应用正进度：`progress <= 0` 的空记录不是权威（P1-2），不能把本机有效进度
    /// 抹成 0；页码由 `record.page` 一并回写。
    private func applyRecordProgressToLibrary(_ record: BookRecord) {
        guard record.progress.isFinite else { return }
        let progress = min(max(record.progress, 0), 1)
        // 0 进度取消记录同样是权威：跨设备取消到达时进度就是 0，不能按「空记录」
        // 丢弃（复审 4 P0-2）。普通空记录（没有取消事实）仍不写，避免历史毒
        // 记录把本机有效进度抹成 0（P1-2）。
        guard progress > 0 || record.cancelled == true else { return }
        library.applyReadingRecord(
            bookID: book.id,
            progress: progress,
            page: record.page,
            touchLastOpened: true,
            recordUpdatedAt: record.updatedAt,
            recordFinishedAt: record.finishedChangedAt,
            recordCancelled: record.cancelled == true
        )
    }

    /// 重新打开一本「已读完」的书：恢复落页优先用标记完成前的进度快照，
    /// 没有快照就回到第一页，绝不按记录里的 100% / 末页页码直接落到书末。
    ///
    /// 只覆盖本次恢复用的页码 / locator / progress，不改书架状态：`isFinished`
    /// 保持到用户真的翻页（`markOpened` 在写入 progress < 1 时才自动取消）。
    private func applyFinishedResumePosition(from current: Book) {
        let resume = ReaderPageLogic.resumeProgressAfterFinish(
            progressBeforeFinish: current.progressBeforeFinish
        )
        recordProgress = resume
        recordPageNumber = nil
        // locator 指向的是「读完时」的末页位置，重新阅读不能用它恢复。
        recordLocator = nil
        // 旧版本 UserDefaults 里缓存的页号同样是末页口径，清掉避免下次无记录时复活。
        UserDefaults.standard.removeObject(forKey: pageProgressKey)
    }

    /// 页内容解析完成后才落页号：解析期间 `pages` 只有占位，提前 clamp 会丢页号。
    /// 正文可用时一律等分页结果（分页成功或保守估算成功）再把记录里的位置落成页号；
    /// 还没算出可用页时保持「正在排版…」，绝不把「章」当成「页」显示。
    private func applyInitialPage() {
        awaitingPageRestore = parsedBook != nil && contentUnavailableMessage == nil
    }

    /// 落定「按记录恢复」的位置：只刷新旧 key 与书库卡片，**不写阅读记录**。
    /// 恢复出的页号可能是另一套排版算出来的，写回去会把用户的进度改成错的。
    ///
    /// 写回口径与 `ReaderOpenRestore.adoptRestoredPage`（同一个生产实现）一致：
    /// 已读完重读 / 刚取消重开 / 正文不可用都只恢复页码，不写书架进度。
    private func adoptRestoredPage(_ index: Int, pageCount: Int) {
        let count = max(pageCount, 1)
        let clamped = min(max(index, 0), count - 1)
        // 程序化落页（恢复 / 重排）不进入快速翻页统计。
        turnEvents.removeAll()
        // 整页「尚未下载」时 loadedPages 只是占位空串，绝不能把 0/1 反而写成 100%。
        // 已读完的书重新打开、以及刚取消已读完后重开也一样：恢复落页是程序化定位，
        // 不写书架进度，等用户真的翻页（persistPageProgress）再取消 / 完成。
        ReaderOpenRestore.adoptRestoredPage(
            library: library,
            book: book,
            index: clamped,
            pageCount: count,
            suppressRestoreWrite: isOpeningFinishedBook
                || restoringCancelledRecord
                || !isContentAvailable
        )
        guard clamped != pageIndex else { return }
        pageIndex = clamped
    }

    // MARK: 分页 / 内部链接

    /// 分页签名：任何会改变行布局的输入都必须让缓存失效（含单/双页各自的实际版心）。
    private func paginationKey(metrics: ReaderPageMetrics, spread: Bool) -> String {
        let width = spread ? spreadColumnWidth(metrics) : metrics.textWidth
        let height = spread ? spreadColumnHeight(metrics) : metrics.textHeight
        return [
            book.id.uuidString,
            spread ? "spread" : "single",
            "\(Int(width.rounded()))x\(Int(height.rounded()))",
            "\(fontSize)", "\(lineMultiplier)", "\(characterSpacing)", "\(kerning)",
            customBold ? "bold" : "regular",
            customFontRaw, "fontRev\(fontRevisionStored)", customAlignmentRaw, "\(allowJustifyRaw)", "\(pageMargin)",
            theme.isBold ? "themeBold" : "themeRegular",
            parsedBook == nil ? "noParsed" : "parsed",
        ].joined(separator: "|")
    }

    /// 双页每栏正文宽度：与 `spreadBody` 里的 `columnWidth` 完全相同（少一项都会裁字）。
    /// 公式只在 `ReaderPageLayout.spreadPageLayout` 维护一份，分页 / 渲染 / 测试同源。
    private func spreadColumnWidth(_ metrics: ReaderPageMetrics) -> CGFloat {
        ReaderPageLayout.spreadPageLayout(pageWidth: metrics.pageSize.width,
                                          pageMargin: pageMargin).columnWidth
    }

    /// 双页每栏正文高度：栏顶书名页眉之外的全部空间（与 `spreadBody` 同一口径）。
    private func spreadColumnHeight(_ metrics: ReaderPageMetrics) -> CGFloat {
        metrics.box.spreadColumnTextHeight(runningHeadHeight: spreadRunningHeadHeight)
    }

    /// 按实际排版把章节切成页；TextKit 给不出可用结果时改用保守估算切页。
    /// 单页与双页都走真实分页：页面内禁止上下滚动，一整章一页必然丢字。
    private func repaginate(metrics: ReaderPageMetrics, spread: Bool) async {
        guard let parsedBook, !parsedBook.chapters.isEmpty else { return }
        let key = paginationKey(metrics: metrics, spread: spread)
        // 同一套排版参数只算一次：翻页会重建 singleBody，不能每页重排整本。
        if key == lastPaginationKey, paginated != nil { return }

        let width = spread ? spreadColumnWidth(metrics) : metrics.textWidth
        let fullHeight = spread ? spreadColumnHeight(metrics) : metrics.textHeight
        // 版心还没量准（窗口过渡 / 旋转 / 键盘中间帧）就先别排：保留上一份页或
        // 「正在排版…」，绝不拿几十 pt 的高度排出「一行一页」。
        guard width >= 80, fullHeight >= 120 else { return }

        let style = readerStyle
        // TextKit 可能把末行分配给已接近填满的容器：页底留两行余量。
        let lineHeight = ceil(BookPaginator.font(style).lineHeight + style.lineSpacing)
        let height = fullHeight - lineHeight * 2
        guard height > 80 else { return }

        // 旧位置：优先「章节 + 章内比例」，换字号/换设备后不跳到别的地方。
        let oldChapter: Int?
        let oldFraction: Double
        if let old = paginated, old.pages.indices.contains(pageIndex) {
            oldChapter = old.pages[pageIndex].chapterIndex
            oldFraction = Double(old.pages[pageIndex].pageInChapter)
                / Double(max(old.pages[pageIndex].pagesInChapter, 1))
        } else {
            oldChapter = nil
            oldFraction = 0
        }

        isPaginating = true
        defer { isPaginating = false }

        let book = parsedBook
        let measured = await Task.detached(priority: .userInitiated) {
            BookPaginator.paginate(book: book, width: width, height: height, style: style)
        }.value
        guard !Task.isCancelled else { return }

        // 分页真正失败（TextKit 没有给出可用页）时用保守估算切页：按当前字体的行高 /
        // 页高算出每页最大行数，再按字符宽度估算每行字数，切成整页。每页都能被正文框
        // 完整装下，只允许横向翻页。
        let result: BookPaginator.Result
        if measured.pages.isEmpty {
            result = await Task.detached(priority: .userInitiated) {
                BookPaginator.estimatedPaginate(book: book, width: width, height: height, style: style)
            }.value
            guard !Task.isCancelled else { return }
            guard !result.pages.isEmpty else {
                paginated = result
                lastPaginationKey = key
                awaitingPageRestore = false
                return
            }
        } else {
            result = measured
        }
        Logger(subsystem: "com.leo.bookself", category: "pag").info("FONTPAG size=\(style.fontSize) point=\(BookPaginator.font(style).pointSize) ls=\(style.lineSpacing) kern=\(style.kerning + style.tracking) w=\(Int(width)) h=\(Int(height))")

        var newIndex = 0
        if awaitingPageRestore {
            // 恢复位置以 progress / page 为主：书库卡片显示 66%，打开就必须落在
            // 66% 附近。locator 用**本次分页结果**逐页锚点解析（不再回退章节级锚点），
            // 但只在 progress 缺失时兜底，或与 progress 换算页相差不超过
            // max(2, 2% 总页数) 时采用；偏差大说明 locator 锚错（旧记录 / 字符比例
            // 与页数比例口径不同），直接弃用（见 ReaderPageLogic.resolveRestoredPage）。
            newIndex = ReaderPageLogic.resolveRestoredPage(
                pageNumber: recordPageNumber,
                progress: recordProgress,
                pageCount: result.pages.count,
                locatorPage: pageFromRecordLocator(pages: result.pages)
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
        adoptRestoredPage(newIndex, pageCount: result.pages.count)
    }

    /// 当前页要渲染成链接的 Range（页内坐标）。
    private func linksForPage(_ index: Int) -> [ReaderPageLink] {
        if let paginated, paginated.pages.indices.contains(index) {
            let page = paginated.pages[index]
            let realLinks = page.links.compactMap { link -> ReaderPageLink? in
                if let footnote = link.footnoteText {
                    let page = link.targetPage >= 0 ? link.targetPage : nil
                    guard let url = Self.noteURL(footnote, targetPage: page,
                                                 anchor: link.anchorOffsetInPage) else { return nil }
                    return ReaderPageLink(range: link.range, url: url, isIcon: link.isIcon,
                                          iconData: link.iconData)
                }
                guard let url = Self.internalURL(page: link.targetPage, anchor: link.anchorOffsetInPage) else {
                    return nil
                }
                return ReaderPageLink(range: link.range, url: url)
            }
            // 装饰性链接没有目标页，分页器不会收录；按章内 Range 裁到本页后补进来。
            // 只影响颜色（见 makeBodyString），不跳页、不打断选字。
            var decorativeLinks: [ReaderPageLink] = []
            if let parsedBook, parsedBook.chapters.indices.contains(page.chapterIndex) {
                let pageRange = NSRange(location: page.startOffset,
                                        length: (page.text as NSString).length)
                for link in parsedBook.chapters[page.chapterIndex].links where link.isDecorative {
                    let clipped = NSIntersectionRange(link.range, pageRange)
                    guard clipped.length > 0 else { continue }
                    decorativeLinks.append(ReaderPageLink(
                        range: NSRange(location: clipped.location - pageRange.location,
                                       length: clipped.length),
                        url: Self.decorativeURL,
                        isDecorative: true
                    ))
                }
            }
            return realLinks + decorativeLinks
        }
        // 未分页（回退 / 双页）：页 = 章。
        guard let parsedBook, parsedBook.chapters.indices.contains(index) else { return [] }
        let chapter = parsedBook.chapters[index]
        return chapter.links.compactMap { link in
            if link.isDecorative {
                return ReaderPageLink(range: link.range, url: Self.decorativeURL, isDecorative: true)
            }
            if let footnote = link.footnoteText {
                let targetChapter = link.targetChapter.flatMap {
                    parsedBook.chapters.indices.contains($0) ? $0 : nil
                }
                let anchorOffset = targetChapter.flatMap { chapter in
                    link.anchor.flatMap { parsedBook.chapters[chapter].anchors[$0] }
                }
                guard let url = Self.noteURL(footnote, targetPage: targetChapter,
                                             anchor: anchorOffset) else { return nil }
                return ReaderPageLink(range: link.range, url: url, isIcon: link.hasIcon,
                                      iconData: link.iconData)
            }
            guard let targetChapter = link.targetChapter,
                  parsedBook.chapters.indices.contains(targetChapter) else { return nil }
            let anchorOffset = link.anchor.flatMap { parsedBook.chapters[targetChapter].anchors[$0] }
            guard let url = Self.internalURL(page: targetChapter, anchor: anchorOffset) else { return nil }
            return ReaderPageLink(range: link.range, url: url)
        }
    }

    /// 当前页的图片（含图注）。分页结果优先；未分页时页 = 章，按章内偏移直接给。
    private func imagesForPage(_ index: Int) -> [ReaderPageImage] {
        if let paginated, paginated.pages.indices.contains(index) {
            return paginated.pages[index].images.map {
                ReaderPageImage(offset: $0.offsetInPage, data: $0.data, alt: $0.alt, caption: $0.caption)
            }
        }
        guard let parsedBook, parsedBook.chapters.indices.contains(index) else { return [] }
        return parsedBook.chapters[index].images.map {
            ReaderPageImage(offset: $0.offset, data: $0.data, alt: $0.alt, caption: $0.caption)
        }
    }

    /// 装饰性链接的占位 URL。渲染层不会把它挂成 `.link`，只用来满足 ReaderPageLink 的构造；
    /// 即使未来误挂，`openInternalLink` 也会因为 host 不是 `open`/`note` 直接返回，不跳页。
    private static let decorativeURL = URL(string: "bookself://decorative")!

    private static func internalURL(page: Int, anchor: Int?) -> URL? {
        var components = URLComponents()
        components.scheme = "bookself"
        components.host = "open"
        var items = [URLQueryItem(name: "page", value: "\(page)")]
        if let anchor { items.append(URLQueryItem(name: "anchor", value: "\(anchor)")) }
        components.queryItems = items
        return components.url
    }

    /// 注释链接：正文随 URL 带到阅读页（上限 1200 字）；面板里「跳到注释」用目标页/锚点。
    private static func noteURL(_ text: String, targetPage: Int?, anchor: Int?) -> URL? {
        var components = URLComponents()
        components.scheme = "bookself"
        components.host = "note"
        var items = [URLQueryItem(name: "text", value: String(text.prefix(1200)))]
        if let targetPage { items.append(URLQueryItem(name: "page", value: "\(targetPage)")) }
        if let anchor { items.append(URLQueryItem(name: "anchor", value: "\(anchor)")) }
        components.queryItems = items
        return components.url
    }

    private func openInternalLink(_ url: URL) {
        guard url.scheme == "bookself",
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return }
        // 记下链接动作时刻：并行的手势里，页面级轻点随后会收到同一次点击。
        lastLinkAction = Date()
        // 注释（脚注 / 尾注）：只弹窗显示正文，不改变页码；面板里的「跳到注释」另行跳页。
        if components.host == "note" {
            if let text = components.queryItems?.first(where: { $0.name == "text" })?.value,
               !text.isEmpty {
                let page = components.queryItems?.first(where: { $0.name == "page" })?.value
                    .flatMap(Int.init)
                let anchor = components.queryItems?.first(where: { $0.name == "anchor" })?.value
                    .flatMap(Int.init)
                footnotePopup = ReaderFootnotePopup(text: text, targetPage: page, anchor: anchor)
            }
            return
        }
        guard let rawPage = components.queryItems?.first(where: { $0.name == "page" })?.value,
              let target = Int(rawPage) else { return }
        let clamped = min(max(target, 0), max(pages.count - 1, 0))
        // 单次目录 / 内部链接跳转不计入「快速翻页」批次。
        turnEvents.removeAll()

        if clamped == pageIndex {
            return
        }
        jumpBackHistory.push(
            pageIndex: pageIndex,
            locator: pageLocator(pageIndex),
            source: .link
        )
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            userPageChange = clamped
            userMovedPage = true
            pageIndex = clamped
        }
    }

    /// 点页脚唯一的回跳钮：回到**最近一次**来路（链跳 / 拖动提交 / 快翻提交同一个栈）。
    ///
    /// 连点逐条回退。落页解析不出、或解析回当前页的条目直接丢弃继续往前，不会卡在原地；
    /// 只有真的换了页才落定，旧实现「回链跳来路顺带清掉较新拖动来路」的问题不再存在。
    private func jumpBack() {
        guard !jumpBackHistory.isEmpty else { return }
        turnEvents.removeAll()
        var target: Int?
        while let entry = jumpBackHistory.pop() {
            let resolved = resolveAnchorPage(entry)
            if resolved != pageIndex {
                target = resolved
                break
            }
        }
        guard let target else { return }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            userPageChange = target
            userMovedPage = true
            pageIndex = target
        }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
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
        // 末页自动完成会把进度写成 1.0；先读上一页的真实进度传给 markFinished，
        // 否则「完成前进度」快照是 1.0（无效），取消已读完只能回到第一页。
        let previousProgress = library.books.first(where: { $0.id == book.id })?.progress
        let progress = Double(index + 1) / Double(max(pages.count, 1))
        library.markOpened(book, progress: progress)
        // 只有真实用户翻页会走到这里（恢复落页 / 重排 / 拖动预览都被
        // canPersistProgress 挡掉）。读到最后一页即自动完成；已读完时
        // markFinished 直接返回，不会因为重复翻到末页而循环写盘。
        let isFinished = library.books.first(where: { $0.id == book.id })?.isFinished
            ?? book.isFinished
        if ReaderCompletionLogic.shouldAutoFinish(progress: progress, isFinished: isFinished) {
            library.markFinished(book, previousProgress: previousProgress)
        }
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
        if route.isBlocked {
            showToast("这本书属于另一台服务器，当前配置无法写入；请在设置里切回原服务器后再标记")
            return
        }
        if route.origin == .server, !route.usedLocalFallback {
            if route.usesCurrentServer {
                ReaderSyncCoordinator.shared.enqueueReaderSave(book: book, mutate: mutate)
                return
            }
            // 归属其它 profile 的服务器书：用该 profile 自己的连接直接写回，
            // 绝不交给按当前身份分区的同步队列（否则会被当成“不属于当前服务器”丢掉）。
            if let name = route.serverName {
                NSLog("Bookself: 阅读记录写回所属服务器「\(name)」")
            }
            // fall through to the direct backend save below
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
                showToast(route.origin == .server ? "阅读记录未能写入服务器" : "阅读记录未能写入本机")
            }
        }
    }

    private func saveProgressToRecord(page: Int, progress: Double) {
        // 位置同时写「跨排版定位串」（能解析时）：另一端换字号后按章节字符偏移落页；
        // 旧版客户端读 page/progress，仍能回到大致位置。
        let pageLocator = pageLocator(page - 1) ?? "page:\(page)"
        // 到末页时记下完成**事件**时间（LibraryStore 自动完成那一刻），供跨端按事件
        // 时间决胜；不能用这里的写入时刻，否则离线读完延迟上传会晚于另一台设备的取消（P1-2）。
        let finishedEventAt: Date? = progress.isFinite && progress >= 1
            ? (library.finishedStateChangeDate(for: book.id) ?? Date())
            : nil
        queueRecordUpdate { record in
            record.page = page
            record.progress = progress
            record.locator = pageLocator
            // 用户已经产生新的阅读位置：取消事实不再代表当前状态，清掉标记
            // （`finishedChangedAt` 保留取消事件时间，继续挡住取消前的旧 1.0）。
            record.cancelled = nil
            if let finishedEventAt {
                record.finishedChangedAt = finishedEventAt
            }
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
        // 本地已经删空也要继续：删除本身就是要推回记录的变更（旧实现提前
        // return，导致「移除最后一条标注」永远同步不出去）。
        let localHighlights = annotations.highlights
        let localNotes = annotations.notes
        let baselineHighlights = annotationBaselineHighlights
        let baselineNotes = annotationBaselineNotes
        queueRecordUpdate { record in
            // 打开时存在、现在本地没有的 id = 用户删除；只删这些，
            // 另一台设备新增、本次从未加载的 id 仍保留。
            // 同时落墓碑：合并时另一台设备手里的旧副本不会把删除复活。
            let removedHighlights = baselineHighlights.subtracting(Set(localHighlights.map(\.id)))
            let removedNotes = baselineNotes.subtracting(Set(localNotes.map(\.id)))
            let now = Date()
            for item in record.highlights where removedHighlights.contains(item.id) {
                record.addDeletion(id: item.id, kind: .highlight, at: max(now, item.createdAt))
            }
            for item in record.notes where removedNotes.contains(item.id) {
                record.addDeletion(id: item.id, kind: .note, at: max(now, item.updatedAt))
            }
            record.highlights = Self.mergedByID(
                record.highlights, localHighlights, removing: removedHighlights,
                newer: { $0.createdAt >= $1.createdAt }
            )
            record.notes = Self.mergedByID(
                record.notes, localNotes, removing: removedNotes,
                newer: { $0.updatedAt >= $1.updatedAt }
            )
        }
        annotationBaselineHighlights = Set(localHighlights.map(\.id))
        annotationBaselineNotes = Set(localNotes.map(\.id))
    }

    private static func mergedByID<T: Identifiable & Equatable>(
        _ base: [T], _ addition: [T], removing removedIDs: Set<UUID> = [],
        newer: (T, T) -> Bool
    ) -> [T] where T.ID == UUID {
        var result = base.filter { !removedIDs.contains($0.id) }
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
        var removedBookmark: BookBookmark?
        if let index = bookmarks.firstIndex(where: { bookmarkPageIndex($0) == pageIndex }) {
            removedBookmark = bookmarks.remove(at: index)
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
        saveBookmarksToRecord(removed: removedBookmark)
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
    private func saveBookmarksToRecord(removed: BookBookmark? = nil) {
        let snapshot = bookmarks
        queueRecordUpdate { record in
            record.bookmarks = snapshot
            if let removed {
                // 墓碑保证「并集合并」不会从另一台设备的旧副本里把已删书签捞回来。
                record.addDeletion(id: removed.id, kind: .bookmark, at: max(Date(), removed.createdAt))
            }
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
                    // 每次打开目录都从「章节」开始（分段切换只影响本次面板）。
                    contentsTabs.select(.chapters)
                    showContents = true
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
    private func pageDeck(size: CGSize, spread: Bool, metrics: ReaderPageMetrics) -> some View {
        ZStack {
            if isTurning {
                pageLayer(index: turnToIndex, size: size, spread: spread, metrics: metrics)
                    .opacity(pageTurn == .fade ? Double(fadeProgress) : 1)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }

            pageCard(size: size, spread: spread, metrics: metrics)
        }
        .frame(width: size.width, height: size.height)
        .allowsHitTesting(!isSettling)
    }

    private var deckCardIndex: Int { isTurning ? turnFromIndex : pageIndex }

    /// Opaque page-coloured card with rounded corners only on the edge being
    /// exposed, plus a shadow thrown to that side. Every value is a no-op at
    /// rest (radius 0, shadow 0, offset 0), which is what keeps the view
    /// identity stable across turn boundaries.
    private func pageCard(size: CGSize, spread: Bool, metrics: ReaderPageMetrics) -> some View {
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

        return pageLayer(index: deckCardIndex, size: size, spread: spread, metrics: metrics)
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
    private func pageLayer(index: Int, size: CGSize, spread: Bool, metrics: ReaderPageMetrics) -> some View {
        Group {
            if spread {
                spreadBody(index: index, size: size, metrics: metrics)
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
                 contentWidth: metrics.textWidth)
            .frame(width: metrics.textWidth, height: metrics.textHeight)
            .padding(.top, metrics.topInset)
            .frame(width: metrics.pageSize.width, height: metrics.pageSize.height, alignment: .top)
    }

    private func spreadBody(index: Int, size: CGSize, metrics: ReaderPageMetrics) -> some View {
        // 双页永远以「偶数页」为左页。单页阅读留下的奇数页号（例如第 4 页）
        // 落在跨页里时，旧算法会把同一页画在左右两栏。
        let safeIndex = min(max(index, 0), max(pages.count - 1, 0))
        let left = safeIndex - safeIndex % 2
        let right = min(left + 1, pages.count - 1)
        let gutter = ReaderPageLayout.spreadGutter
        // 栏宽 / 外边距 / 栏高与分页用的是同一对函数：任何一项不同，「刚好 N 行」就会变 N+1 行。
        let spreadLayout = ReaderPageLayout.spreadPageLayout(pageWidth: size.width,
                                                             pageMargin: pageMargin)
        let outerInset = spreadLayout.outerInset
        let columnWidth = spreadLayout.columnWidth
        let columnTextHeight = spreadColumnHeight(metrics)

        return VStack(spacing: 0) {
            HStack(alignment: .top, spacing: gutter) {
                spreadPage(index: left, runningHead: book.title, width: columnWidth,
                           textHeight: columnTextHeight)
                if right == left {
                    // 总页数是奇数时最后一跨只有一页：右栏留白，绝不把同一页画两遍。
                    Color.clear.frame(width: columnWidth, height: columnTextHeight)
                } else {
                    // 右栏页眉不能写死：原来固定显示「第一章」，读到任何一章的右页都是错的。
                    spreadPage(index: right, runningHead: book.title, width: columnWidth,
                               textHeight: columnTextHeight)
                }
            }
            .padding(.horizontal, outerInset)
            // 与页眉带（0…48）对齐：原来 44，标题顶部 4pt 被关闭/书签圆钮盖住。
            .padding(.top, metrics.topInset)

            Spacer(minLength: 0)
        }
        .frame(width: size.width, height: size.height)
    }

    /// 双页页眉行高（11pt 行高 + 20 间距），栏内正文高度靠它换算。
    private var spreadRunningHeadHeight: CGFloat {
        ceil(UIFont.systemFont(ofSize: 11).lineHeight) + 20
    }

    private func spreadPage(index: Int, runningHead: String, width: CGFloat, textHeight: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(runningHead)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .frame(maxWidth: .infinity)
                .padding(.bottom, 20)
            // 正文高度必须精确到「这一栏剩余空间」：UITextView 会按整段文字的高度
            // 自己排下去，不约束就会画到下面的进度条上；多扣反而白扔正文（原来多扣 70）。
            pageText(index: index,
                     contentHeight: max(0, textHeight),
                     contentWidth: width)
                .frame(width: width, height: max(0, textHeight), alignment: .topLeading)
        }
        .frame(width: width, alignment: .leading)
    }

    private func pageText(index: Int, contentHeight: CGFloat = .infinity, contentWidth: CGFloat = .infinity) -> some View {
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
            // 拖动进度条期间正文 UITextView 完全不接收触摸：手指移出轨道进入
            // 正文时，长按/选区/滚动等 UIKit 手势不会把这次拖动抢走。
            interactionEnabled: scrubFraction == nil && !scrubSessionActive,
            links: linksForPage(index),
            images: imagesForPage(index),
            onOpenLink: { url in openInternalLink(url) },
            pencilCancelToken: pencilInterruptToken
        )
    }

    // MARK: Chrome

    private func chrome(spread: Bool) -> some View {
        VStack {
            HStack(spacing: 12) {
                readerCircle("xmark") { dismiss() }
                    .accessibilityLabel("关闭阅读页")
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
                .accessibilityLabel(isCurrentPageBookmarked ? "移除本页书签" : "添加本页书签")
            }
            .padding(.horizontal, 18)
            .padding(.top, 4)

            Spacer(minLength: 0)
        }
    }

    /// 页脚：进度条 / 页码 / 底部按钮全部按 `box` 的绝对矩形落位。
    ///
    /// 旧实现是 `VStack(spacing: 6)` + `offset(y: 10)`（双页再 `offset(y: 20)`）：
    /// 页码被整体下推越出 44pt 按钮带，双页进度条落到按钮带中心以下 20pt，
    /// 而 30pt 拖动命中层以 3pt 轨道为轴上下各探出 13.5pt、能压到正文最后一行。
    /// 现在轨道 / 页码 / 命中区 / 按钮带各由 `Box` 的矩形决定，和正文区 `textRect`
    /// 同源计算，互相不重叠（`Box.violations` 与纯逻辑测试逐项断言）。
    private func footer(spread: Bool, box: ReaderPageLayout.Box) -> some View {
        ZStack(alignment: .topLeading) {
            // 进度条视觉（3pt 轨道）。
            progressBar
                .frame(width: box.trackRect.width, height: box.trackRect.height)
                .position(x: box.trackRect.midX, y: box.trackRect.midY)
                .allowsHitTesting(false)
                .accessibilityHidden(true)

            // 命中区是独立的 48pt 透明层：横向铺满整页（x = 0），纵向以轨道为
            // 中轴但底部被夹在正文区之下 (`scrubHitRect` / `scrubHitLayerRect`)，
            // 不再像 overlay 那样向上探进最后一行字。可起手区域再扣掉左右两个
            // 44pt 按钮 (`scrubHitRects`)：按钮在上层优先接收点击，命中层不与其几何交叠。
            if chromeVisible {
                Color.clear
                    .frame(width: box.scrubHitLayerRect.width, height: box.scrubHitLayerRect.height)
                    .contentShape(ReaderScrubHitShape(rects: box.scrubHitRects.map {
                        $0.offsetBy(dx: -box.scrubHitLayerRect.minX,
                                    dy: -box.scrubHitLayerRect.minY)
                    }))
                    .position(x: box.scrubHitLayerRect.midX, y: box.scrubHitLayerRect.midY)
                    .gesture(scrubGesture(trackRect: box.trackRect))
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("阅读进度")
                    .accessibilityValue(footerPageLabelText(spread: spread))
                    .accessibilityAdjustableAction { direction in
                        adjustPageForVoiceOver(direction)
                    }
            }

            // 页码：竖屏与双页共用竖屏的同一个 `labelRect`（轨道正下方、按钮带内），
            // 双页不再隐藏。双页文案取跨页左页，两页可见时显示 `147–148 / 340`；
            // 竖屏分支仍然逐字使用 `pageLabelText`，视觉零回归。
            Text(footerPageLabelText(spread: spread))
                .font(.system(size: 12))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .foregroundStyle(theme.text(colorScheme).opacity(0.45))
                .frame(width: box.labelRect.width, height: box.labelRect.height)
                .clipped()
                .allowsHitTesting(false)
                .position(x: box.labelRect.midX, y: box.labelRect.midY)
                .accessibilityHidden(!chromeVisible)

            // 双页拖动时在进度条上方浮出章节提示（不占布局）。
            if spread, let hint = spreadScrubHint {
                Text(hint)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .modifier(OfficialGlassCapsule())
                    .fixedSize()
                    .position(x: box.trackRect.midX, y: max(box.trackRect.minY - 12, 0))
                    .allowsHitTesting(false)
            }

            // 底部两个圆钮落在按钮带内（`footerBand`），点击区域与视觉一致。
            footerButtons
                .frame(width: box.footerBand.width, height: box.footerBand.height)
                .position(x: box.footerBand.midX, y: box.footerBand.midY)
        }
        .frame(width: box.pageSize.width, height: box.pageSize.height, alignment: .topLeading)
        // 轨道的 `Box` 矩形、进度条视觉与命中层都按整页坐标 `.position(...)`。
        // 给页脚命名坐标空间后，拖动落点与 `trackRect` 处在同一套坐标里，
        // `scrubFraction` 减去轨道左边缘就能得到「轨道最左 = 0 / 最右 = 1」。
        .coordinateSpace(name: ReaderPageLogic.scrubCoordinateSpaceName)
    }

    private var footerButtons: some View {
        HStack {
            // 左槽位只有一个回跳钮：链跳 / 拖动提交 / 快翻提交共用一个来路栈，
            // 按钮永远指向最近一次来路，连点逐条回退；不再在左上角 chrome 重复显示。
            if let recent = jumpBackHistory.mostRecent {
                readerGlassCircle("arrow.uturn.backward", action: jumpBack)
                    .accessibilityLabel(recent.source.accessibilityLabel)
                    .accessibilityValue(
                        jumpBackHistory.count > 1
                            ? "还有 \(jumpBackHistory.count - 1) 次来路"
                            : "最后一次"
                    )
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

    /// 页脚页码文案：竖屏保持原来的 `pageLabelText`（逐像素不回归）；
    /// 双页取跨页左页，两页可见时显示 `147–148 / 340`。拖动预览时按落点所在
    /// 跨页取左页，口径与松手后 `spreadBody` 的「偶数下标为左页」一致。
    private func footerPageLabelText(spread: Bool) -> String {
        guard spread else { return pageLabelText }
        let anchor: Int
        if let target = scrubPreviewTarget {
            anchor = target
        } else {
            anchor = pageIndex
        }
        return ReaderPageLogic.spreadFooterLabel(pageIndex: anchor, pageCount: pages.count)
    }

    /// 拖动预览时页脚先显示目标页号；松手才真正翻页。
    /// 目标页在 `handleScrubChanged` 已固化为 `scrubPreviewTarget`，这里只读不算，
    /// 页脚显示的页码与松手提交的页码因此严格同源。
    private var pageLabelText: String {
        if let target = scrubPreviewTarget {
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

    /// 双页拖动时在进度条上方浮出章节提示（页脚页码已显示预览跨页，不再重复页码）。
    private var spreadScrubHint: String? {
        guard let target = scrubPreviewTarget else { return nil }
        return scrubChapterHint(forPage: target)
    }

    /// 进度条拖动手势（命中层由调用方给足触摸高度）。
    ///
    /// 坐标空间必须是页脚命名空间：命中层经 `.position(...)` 后 `.local` 是整页
    /// （`.position` 包装视图铺满父容器），而 `trackRect` 只有 210pt 宽；旧代码
    /// 拿整页横坐标除以轨道宽，向右一拖就夹到 1（最后一页）。`scrubFraction`
    /// 在命名空间里再减去 `trackRect.minX`，落点严格对应可见轨道。
    private func scrubGesture(trackRect: CGRect) -> some Gesture {
        DragGesture(minimumDistance: 8,
                    coordinateSpace: .named(ReaderPageLogic.scrubCoordinateSpaceName))
            .onChanged { handleScrubChanged($0, trackRect: trackRect) }
            .onEnded { handleScrubEnded($0, trackRect: trackRect) }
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
                .modifier(OfficialGlassCircle())
                // 命中区必须写在玻璃之后：整块玻璃圆都要可点，不能只有符号本身。
                .glassHitArea(.circle)
        }
        .buttonStyle(.plain)
    }

    private func readerGlassCircle(_ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.primary)
                .frame(width: ReaderFooterLayout.buttonSize, height: ReaderFooterLayout.buttonSize)
                .modifier(OfficialGlassCircle())
                .glassHitArea(.circle)
        }
        .buttonStyle(.plain)
    }

    // MARK: Interaction

    private func handleTap(_ location: CGPoint, size: CGSize, box: ReaderPageLayout.Box) {
        guard !isTurning, !isSettling, !scrubSessionActive else { return }
        // 整页宽的进度条命中带会与 pageDeck 的轻点手势重叠：落在页脚带里的
        // 轻点不再触发 1/6 翻页或切工具栏（否则点进度条 / 页脚空白会误翻页）；
        // 回跳与更多按钮由上层按钮自己处理。
        guard !box.scrubHitLayerRect.contains(location) else { return }
        // 刚刚发生过内链点击（脚注 / 章节跳转）：这次轻点是同一次触摸的并行手势，
        // 不能再翻页或切工具栏，否则注释弹出的同时页码也被带走。
        if ReaderLinkRouter.shouldSuppressPageTap(lastLinkAction: lastLinkAction) { return }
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
        // 累计严格大于 10 页才出现。同一批快翻只入栈一次（栈顶已是快翻来路就不再压），
        // 但拖动提交 / 链跳会先清空事件，之后的新批次照常作为更新的来路入栈。
        if jumpBackHistory.mostRecent?.source != .rapidTurn,
           let anchorPage = ReaderPageLogic.rapidJumpBackAnchor(events: turnEvents, now: now) {
            jumpBackHistory.push(
                pageIndex: anchorPage,
                locator: pageLocator(anchorPage),
                source: .rapidTurn
            )
        }
    }

    /// 来路 → 当前排版的页下标：优先按跨排版 locator（重排后用 ReaderLocator 落页），
    /// 解析不出再回退记录页号。解析规则在 ReaderPageLogic 里单一实现并直接单测。
    private func resolveAnchorPage(_ anchor: ReaderPageLogic.JumpBackEntry) -> Int {
        ReaderPageLogic.resolveJumpBackPage(
            anchor,
            pageCount: pages.count,
            anchors: pageAnchors(),
            chapterText: { key in
                guard let parsedBook,
                      let chapterIndex = chapterKeys.firstIndex(of: key),
                      parsedBook.chapters.indices.contains(chapterIndex) else { return nil }
                return parsedBook.chapters[chapterIndex].text
            }
        )
    }

    private func handleScrubChanged(_ value: DragGesture.Value, trackRect: CGRect) {
        // 旋转 / 首布局瞬间轨道可能变成 0 宽：此时没有可映射的落点，
        // 直接忽略本次拖动，不进入预览；若拖动中途宽度归零，同时清掉
        // 预览状态（比例 + 固化目标页），避免松手时拿旧比例或 0 兜底去
        // 提交（会误跳首页）。
        guard trackRect.width.isFinite, trackRect.width > 0 else {
            scrubFraction = nil
            scrubPreviewTarget = nil
            scrubPrePage = nil
            scrubSessionActive = false
            return
        }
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
            // 会话锁在「判定为拖动进度」的第一帧就落下：pageDeck 的翻页手势
            // 从这一刻起完全不动作，不会 beginTurn / 置 isTurning。
            scrubSessionActive = true
        } else if ReaderPageLogic.shouldCancelScrub(dx: dx, dy: dy) {
            scrubCanceled = true
            scrubFraction = nil
            scrubPreviewTarget = nil
            return
        }
        // 落点是页脚坐标：减去轨道左边缘再除以轨道宽，轨道最左 = 0、最右 = 1。
        let fraction = ReaderPageLogic.scrubFraction(
            locationX: value.location.x,
            trackMinX: trackRect.minX,
            trackWidth: trackRect.width
        )
        // 同一帧只算一次目标页，比例与目标页一起固化：页脚预览与松手提交
        // 都读 scrubPreviewTarget，二者不会再各自重算而分叉。
        scrubFraction = fraction
        scrubPreviewTarget = ReaderPageLogic.scrubTargetIndex(
            fraction: fraction,
            pageCount: pages.count
        )
    }

    private func handleScrubEnded(_ value: DragGesture.Value, trackRect: CGRect) {
        // 松手即解除会话锁：下一帧正文触摸与翻页手势立即恢复；提交只用
        // 拖动期间已固化的预览 target，不再受后续手势影响。
        scrubSessionActive = false
        let preview = scrubPreviewTarget
        let previewFraction = scrubFraction
        let pre = scrubPrePage
        let canceled = scrubCanceled
        scrubFraction = nil
        scrubPreviewTarget = nil
        scrubPrePage = nil
        scrubCanceled = false
        // 0 宽轨道没有有效映射：只清理状态，绝不把纯函数的 0 兜底当成
        // 0% 提交（否则松手会误跳首页）。取消（竖滑）或从未进入预览也不跳。
        guard trackRect.width.isFinite, trackRect.width > 0 else { return }
        guard !canceled, let preview, let pre else { return }
        // 抬手落点只作为「预览未建立时」的兜底候选；预览 target 一旦存在，
        // `scrubCommitTarget` 就原样提交它。最后一帧到 onEnded 之间 1–2pt 的
        // 位移（210pt 轨道 ≈ 3–6 页）不再改变提交页。
        let measuredEnd = ReaderPageLogic.scrubFraction(
            locationX: value.location.x,
            trackMinX: trackRect.minX,
            trackWidth: trackRect.width
        )
        // 微位移容忍：0.5% 轨道宽（约 1pt）以内的抬手位移连测量值都丢弃，
        // 明确「不重新算」；更大的位移也只留在兜底路径，预览页始终优先。
        let endFraction = ReaderPageLogic.scrubEndDeltaIsJitter(
            previewFraction: previewFraction,
            endFraction: measuredEnd
        ) ? nil : measuredEnd
        guard let target = ReaderPageLogic.scrubCommitTarget(
            previewTarget: preview,
            endFraction: endFraction,
            pageCount: pages.count
        ) else { return }
        commitScrub(target: target, prePage: pre)
    }

    /// 松手提交一次：只在这里改页号；提交后把「拖动前位置」压进回跳栈（最近来路优先）。
    /// 提交页由调用方给定（拖动路径传固化的预览 target，VoiceOver 传按 fraction
    /// 换算的目标页），避免两套落点口径。
    private func commitScrub(target: Int, prePage: Int) {
        guard target != pageIndex else { return }
        jumpBackHistory.push(
            pageIndex: prePage,
            locator: pageLocator(prePage),
            source: .scrub
        )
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
        guard let target = ReaderPageLogic.scrubCommitTarget(
            previewTarget: nil,
            endFraction: fraction,
            pageCount: pages.count
        ) else { return }
        commitScrub(target: target, prePage: pageIndex)
    }

    // MARK: Swipe

    private func handleDragChanged(_ value: DragGesture.Value, size: CGSize, spread: Bool,
                                   box: ReaderPageLayout.Box) {
        // 进度条拖动会话互斥：scrub 已建立预览 / 本次触摸已判定为拖进度时，
        // pageDeck 的翻页手势完全不动作。绝不能在这里 beginTurn —— 它会把
        // isTurning / isSettling 置位，而 scrub 的 handleScrubChanged 开头有
        // `guard !isTurning, !isSettling`，结果是用户拖到一半「自动松开」。
        guard ReaderPageLogic.pageDeckDragAllowed(
            scrubSessionActive: scrubSessionActive,
            scrubFraction: scrubFraction
        ) else {
            isDraggingPage = false
            dragLockedOut = false
            return
        }
        // 起点落在进度条命中带里的触摸一律归 scrub；这一条比会话锁更早生效，
        // 覆盖 scrub 尚未到 12pt 起手阈值、pageDeck 已到 12pt 的同一帧竞态。
        guard !box.scrubHitLayerRect.contains(value.startLocation) else {
            isDraggingPage = false
            dragLockedOut = false
            return
        }
        guard !isSettling else { return }
        // 直接切页模式不跟手：不显示卡片位移，松手时一次落定。
        if pageTurn == .direct { return }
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

    private func handleDragEnded(_ value: DragGesture.Value, size: CGSize, spread: Bool,
                                 box: ReaderPageLayout.Box) {
        // 与 handleDragChanged 同一套互斥：拖动进度条的那次触摸绝不在这里
        // 提交翻页（也不让残留的 isDraggingPage 状态影响下一次触摸）。
        guard ReaderPageLogic.pageDeckDragAllowed(
            scrubSessionActive: scrubSessionActive,
            scrubFraction: scrubFraction
        ) else {
            isDraggingPage = false
            dragLockedOut = false
            return
        }
        guard !box.scrubHitLayerRect.contains(value.startLocation) else {
            isDraggingPage = false
            dragLockedOut = false
            return
        }
        let wasDragging = isDraggingPage
        isDraggingPage = false
        dragLockedOut = false

        // 直接切页：不经过跟手卡片，按位移/轻扫速度一次判定、一次落定。
        if pageTurn == .direct {
            guard !textInteractionActive, !isSettling else { return }
            let width = max(size.width, 1)
            let dx = value.translation.width
            let dy = value.translation.height
            guard abs(dx) > abs(dy) * 1.2 else { return }
            let forward = dx < 0
            let travel = abs(dx)
            let predicted = value.predictedEndTranslation.width
            let predictedAgrees = (predicted < 0) == forward
            let commit = travel >= width / 4
                || (predictedAgrees && abs(predicted) >= width * 0.45 && travel > 8)
            guard commit else { return }
            turn(forward: forward, spread: spread, width: width)
            return
        }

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
        // 直接切页：不挂目标页、不跑动画，一帧内提交新页号。
        if pageTurn == .direct {
            finishTurn()
            return
        }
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
    case slide, fade, direct

    var id: String { rawValue }

    var label: String {
        switch self {
        case .slide: return "卡片滑动（轻扫）"
        case .fade: return "快速淡化（渐变）"
        case .direct: return "直接切页（无动画）"
        }
    }

    var shortLabel: String {
        switch self {
        case .slide: return "轻扫"
        case .fade: return "渐变"
        case .direct: return "切页"
        }
    }

    var icon: String {
        switch self {
        case .slide: return "rectangle.on.rectangle"
        case .fade: return "circle.lefthalf.filled"
        case .direct: return "arrow.left.and.right"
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

/// Both menu levels share a glass ID so the panel can morph when its content changes.
/// iOS 26+ 直接用系统 Liquid Glass；iOS 17–18 只用系统 `.regularMaterial`，
/// 不再额外加阴影（阴影不是玻璃，旧系统按 HIG 用系统材质默认外观即可）。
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
            content.background(.regularMaterial, in: shape)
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
            // 每个格子整块可点：只靠图标/文字的字形框会让格子四周变死区。
            .contentShape(Rectangle())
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
                        // 半块胶囊整片可点，而不是只有「小」字本身。
                        .contentShape(Rectangle())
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
                        .contentShape(Rectangle())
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
                        // 半个胶囊都是命中区，不是只有图标本身。
                        .contentShape(Rectangle())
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
                .contentShape(Rectangle())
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
                .contentShape(Rectangle())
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
            // 整条胶囊可点：Text/Image 的字形框之外也是命中区。
            .contentShape(Capsule())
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
