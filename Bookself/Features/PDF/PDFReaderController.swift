//
//  PDFReaderController.swift
//
//  PDF 阅读器的状态与记录接线：文档加载、页码、阅读模式、划线标注、
//  阅读记录保存（本机直写 / 服务器走 ReaderSyncCoordinator 的串行队列）。
//
//  这里刻意**不**复用 EPUB 的分页 / 重排 / locator 逻辑：PDF 的页码就是
//  PDFDocument 的真实页索引，进度 = (pageIndex + 1) / pageCount。
//

import Foundation
import PDFKit
import SwiftUI
import UIKit

/// 一个文件级的串行写入队列：同一本书的进度 / 标注 / 删除都按顺序
/// load → mutate → save，避免后写的一方拿旧快照覆盖前面的字段。
/// ReaderView 里的同名实现是 private，这里独立一份，语义一致。
@MainActor
private enum PDFRecordWriteQueue {
    private static var chains: [String: (id: UUID, task: Task<Void, Never>)] = [:]

    static func enqueue(key: String, _ work: @escaping @MainActor () async -> Void) {
        let previous = chains[key]?.task
        let id = UUID()
        let task = Task { @MainActor in
            _ = await previous?.value
            guard !Task.isCancelled else { return }
            await work()
        }
        chains[key] = (id, task)
        Task { @MainActor in
            _ = await task.value
            if chains[key]?.id == id { chains[key] = nil }
        }
    }
}

/// PDF 阅读器的两种加载结果。
enum PDFReaderLoadState: Equatable {
    case loading
    case ready
    case failed(String)
}

/// PDF 自带目录（`outlineRoot`）展开后的条目。仅内存使用，不参与记录同步。
struct PDFOutlineItem: Identifiable, Hashable {
    let id = UUID()
    let title: String
    /// 0-based 页索引；`nil` 表示这一条只有分组标题、没有落点。
    let pageIndex: Int?
    let children: [PDFOutlineItem]
}

/// PDF 末页自动完成的纯判定（P1-6 半条 + P2-B 一起收口）。
///
/// 和 EPUB 的 `ReaderCompletionLogic.shouldAutoFinish` 同口径：真实停在末页、这本书
/// 还没读完、并且没有**外部**取消事实 → 自动完成（`LibraryStore.markFinished` 幂等）。
///
/// 「外部取消事实」必须和本机自己翻页造成的取消分开：`markOpened(progress < 1)`
/// 会把一本已读完的书翻回未读完（`LibraryStore.swift:604-614`），那是用户自己的动作，
/// 不能当成「谁在别处取消了」——否则「已读完 → 滚回中间 → 滚回末页」永远回不到已读完。
/// 控制器用 `selfCausedUnfinishAt` 剔除后再传进来。
enum PDFFinishLogic {
    static func shouldMarkFinished(
        atLastPage: Bool,
        isFinished: Bool,
        hasExternalCancel: Bool
    ) -> Bool {
        guard atLastPage, !isFinished else { return false }
        return !hasExternalCancel
    }

    /// 完成事件时间只写一次：记录里还没有任何完成事件时才写。
    ///
    /// 记录里已有事件（本机上次完成 / 另一台设备的完成或取消）一概不碰。这是
    /// 「末页批注 / 落盘不刷新事件、不反杀更晚取消」的硬保证：本机永远不可能写出
    /// 比记录里那条更晚的事件。
    static func shouldStampEvent(existingRecordEvent: Date?, progress: Double) -> Bool {
        guard progress.isFinite, progress >= 1 else { return false }
        return existingRecordEvent == nil
    }
}

/// PDF 阅读页的单一状态源。
///
/// 全部方法都在主线程调用（SwiftUI / PDFKit 回调本身就在主线程）；
/// 文档解析与记录读取在 async 方法里 hop 回主线程后写 `@Published`。
@MainActor
final class PDFReaderController: NSObject, ObservableObject {

    // MARK: - Public state

    let book: Book

    /// 本机「已读完状态」的最后修改时间（由阅读页在 load 前注入）。本机刚取消已读完时，
    /// 打开书用本机 pending 的 <1 进度，而不是服务器还残留的旧 1.0（P0-2）。
    var localCancelledAt: Date?

    /// 本次会话「真实首次到达末页」的完成事件时间（由阅读页在 markFinished 后回填）。
    /// 记录里还没有任何完成事件时，落盘只写这一个值；之后永不按落盘时刻改写（P2-B）。
    private var finishEventToWrite: Date?

    /// 本机自己翻页（`markOpened` 的自动取消）造成的「已读完 → 未读完」时刻。
    /// 书架状态时间等于它时不算外部取消事实（见 `PDFFinishLogic`）。
    private var selfCausedUnfinishAt: Date?

    @Published private(set) var document: PDFDocument?
    @Published private(set) var loadState: PDFReaderLoadState = .loading
    @Published private(set) var pageCount = 0
    @Published private(set) var pageIndex = 0
    @Published private(set) var marks: [PDFMark] = []
    @Published var mode: PDFReadingMode {
        didSet {
            guard mode != oldValue else { return }
            PDFReadingModeStore.set(mode)
        }
    }
    @Published var tool: PDFReaderTool = .read
    @Published var colorHex: String = PDFMarkPalette.defaultHex
    @Published private(set) var hasSelection = false
    /// 沉浸阅读：点一下阅读页收起顶栏 + 底栏，只留正文；再点一下恢复。
    @Published private(set) var isChromeHidden = false
    @Published private(set) var previewPageIndex: Int?
    @Published var pendingDeletion: PDFMark?
    @Published private(set) var toast: String?
    /// 手划线宽（归一到页面宽度 0…1）；界面提供细 / 标准 / 粗三档。
    @Published var inkLineWidth: Double = PDFMarkPalette.inkLineWidth
    /// PDF 自带目录；空数组表示这份 PDF 没有目录。
    @Published private(set) var outline: [PDFOutlineItem] = []

    /// 用户自己翻页 / 拖进度条跳页后的回调（用于刷新书库卡片进度）。
    /// 程序化恢复位置不会触发。
    var onPageChangedByUser: ((Int, Int) -> Void)?

    /// 当前显示页（拖动进度条时先显示预览页，不写入记录）。
    var displayPageIndex: Int { previewPageIndex ?? pageIndex }

    // MARK: - Internals

    private weak var pdfView: PDFView?
    private var observers: [NSObjectProtocol] = []
    private let overlayProvider = PDFInkOverlayProvider()
    private var eraseTap: UITapGestureRecognizer?
    private var doubleTap: UITapGestureRecognizer?
    private var singleTap: UITapGestureRecognizer?
    /// 触摸按下时是否已有文本选区。PDFKit 自己也会在单击时清选区，
    /// 只看 tap 回调执行时的 currentSelection 会误判成「没选区 → 切面板」。
    private var tapStartedWithSelection = false
    /// 已登记「单击必须等它失败」的 PDFKit 内部点按 / 双击手势 id。
    private var wiredTapFailures: Set<ObjectIdentifier> = []

    /// 自由划线 / 橡皮期间被临时压住的 PDFKit 内部手势与滚动开关。
    /// 只在「我们改过」的条目上恢复，PDFKit 自己禁用的保持原样。
    private var suppressedGestures: [(recognizer: UIGestureRecognizer, wasEnabled: Bool)] = []
    private var suppressedScrollViews: [(scroll: UIScrollView, wasScrollEnabled: Bool)] = []

    /// 记录里的原始快照（主要用于和服务器合并；标注本身以 `marks` 为准）。
    private var record: BookRecord?
    private var didStartLoad = false
    private var pendingInitialJump = true
    private var lastAppliedMode: PDFReadingMode?
    private var lastAppliedTool: PDFReaderTool?
    /// 本次会话用户是否真的改过位置 / 划过线。打开即退出不写记录：
    /// 否则一次「只看一眼」也会把 updatedAt 推到最新，可能用旧标注覆盖另一台设备的新标注。
    private var userChangedPosition = false
    private var marksDirty = false
    /// 本机删掉的 PDF 划线 id：写入 `pdfMarkDeletions` 墓碑，避免另一端并集复活。
    private var deletedMarkIDs: Set<UUID> = []
    /// 初始恢复落页的后台校验任务（见 `scheduleInitialRestore`）。
    private var initialRestoreTask: Task<Void, Never>?
    private var saveTask: Task<Void, Never>?
    private var toastTask: Task<Void, Never>?

    /// 高亮标注在 PDFPage 上的投影。仅存在于内存（不写回 PDF 文件），
    /// 每页可有多条（一行一条），统一按 mark id 记录以便删除。
    private var highlightAnnotations: [UUID: [(page: PDFPage, annotation: PDFAnnotation)]] = [:]

    init(book: Book) {
        self.book = book
        self.mode = PDFReadingModeStore.mode()
        super.init()
        overlayProvider.controller = self
    }

    deinit {
        let center = NotificationCenter.default
        for observer in observers { center.removeObserver(observer) }
    }

    // MARK: - Load

    func load() async {
        guard !didStartLoad else { return }
        didStartLoad = true
        guard case .loading = loadState else { return }

        guard let url = await BookFileLocator.fileURL(for: book) else {
            fail(book.originResolved == .server
                 ? "《\(book.title)》的文件还没有下载到本机。回到详情页点「下载到本机」，保存离线副本后再打开。"
                 : "这本书没有可读取的 PDF 文件。")
            return
        }

        // PDFDocument(url:) 会在主线程上把整棵页面树读进来；大文件必须放到后台，
        // 否则打开一本书期间界面完全卡住。
        let loaded = await Task.detached(priority: .userInitiated) {
            PDFDocument(url: url)
        }.value
        guard let loaded, loaded.pageCount > 0 else {
            fail("PDF 文件无法打开（可能已损坏或没有页面）。")
            return
        }

        document = loaded
        pageCount = loaded.pageCount
        pageIndex = 0
        outline = Self.outlineItems(from: loaded)

        var loadedRecord: BookRecord?
        do {
            loadedRecord = try await ReaderSyncCoordinator.shared.loadReadingRecord(
                for: book, localCancelledAt: localCancelledAt
            )
        } catch {
            // 服务器离线时 loadReadingRecord 会抛错（没有 pending 可回退）：
            // 再试一次这本书自己的记录后端，能读到本机副本就先用它。
            let route = RecordRouter.route(for: book)
            if !route.isBlocked {
                loadedRecord = try? await route.backend.load(key: route.key)
            }
            showToast("读取阅读记录失败：\(error.localizedDescription)")
        }
        record = loadedRecord
        deletedMarkIDs = Set((loadedRecord?.pdfMarkDeletions ?? []).compactMap { UUID(uuidString: $0) })
        marks = Self.sanitizedMarks(loadedRecord?.pdfMarks ?? [], pageCount: loaded.pageCount)
            .filter { !deletedMarkIDs.contains($0.id) }
        // 已读完的书重读：从标记前的进度开始，不要按记录里的 100%/末页落页
        // （LibraryStore 在用户翻页写进度时会自动取消 isFinished）。
        var resumePage = loadedRecord?.page
        var resumeProgress = loadedRecord?.progress ?? 0
        if book.isFinished || resumeProgress >= 1 {
            resumePage = nil
            resumeProgress = book.progressBeforeFinish ?? 0
        }
        pageIndex = PDFReaderProgress.pageIndex(
            recordPage: resumePage,
            progress: resumeProgress,
            pageCount: loaded.pageCount
        )
        pendingInitialJump = true
        rebuildHighlightAnnotations()
        loadState = .ready

        // 断网留下的待重试记录：打开书是最好的重试时机（与 EPUB 阅读器一致）。
        if book.originResolved == .server,
           ReaderSyncCoordinator.shared.state(for: book) == .pending {
            ReaderSyncCoordinator.shared.retryPendingIfNeeded(books: [book], force: true)
        }
    }

    private func fail(_ message: String) {
        loadState = .failed(message)
    }

    private static func sanitizedMarks(_ input: [PDFMark], pageCount: Int) -> [PDFMark] {
        var seen = Set<UUID>()
        return input.compactMap(\.sanitized).filter { mark in
            guard mark.page >= 0, mark.page < pageCount else { return false }
            guard !seen.contains(mark.id) else { return false }
            seen.insert(mark.id)
            return true
        }
    }

    // MARK: - View attachment / configuration

    func attach(pdfView: PDFView) {
        guard self.pdfView !== pdfView else { return }
        // 换新 PDFView（视图重建）时先恢复旧视图上被压住的手势，避免残留引用。
        restoreInternalGestures()
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        self.pdfView = pdfView
        pdfView.pageOverlayViewProvider = overlayProvider
        pdfView.autoScales = true

        let center = NotificationCenter.default
        let pageObserver = center.addObserver(
            forName: .PDFViewPageChanged, object: pdfView, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.pdfViewPageDidChange() }
        }
        let selectionObserver = center.addObserver(
            forName: .PDFViewSelectionChanged, object: pdfView, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.pdfViewSelectionDidChange() }
        }
        observers = [pageObserver, selectionObserver]

        let tap = UITapGestureRecognizer(target: self, action: #selector(handleEraseTap(_:)))
        tap.delegate = self
        tap.cancelsTouchesInView = false
        tap.isEnabled = false
        pdfView.addGestureRecognizer(tap)
        eraseTap = tap

        // 「预览」式双击缩放：阅读模式下双击在「适合宽度」与约 2.4× 之间切换，
        // 放大时以双击点为中心。文字划线模式保留这个手势只是为了让单击
        // 等它失败（避免双击选词时误切面板），动作本身在文字模式下不执行。
        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        doubleTap.delegate = self
        doubleTap.cancelsTouchesInView = false
        pdfView.addGestureRecognizer(doubleTap)
        self.doubleTap = doubleTap

        // 沉浸阅读：单击页面切换顶栏 / 底栏。必须排在双击之后并
        // require(toFail:)，保证双击缩放 / 选词优先；单击最多晚 0.3s 生效。
        let singleTap = UITapGestureRecognizer(target: self, action: #selector(handleReaderTap(_:)))
        singleTap.numberOfTapsRequired = 1
        singleTap.delegate = self
        singleTap.cancelsTouchesInView = false
        singleTap.require(toFail: doubleTap)
        pdfView.addGestureRecognizer(singleTap)
        self.singleTap = singleTap

        // PDFKit 缩放 / 换页 / 模式切换后会重建内部滚动视图与手势。布局回调
        // 用来把自由划线 / 橡皮模式下的 pan 抑制重新应用，避免「这一页能画、
        // 下一页或缩放后画不出来」。
        if let host = pdfView as? BookselfPDFView {
            host.onLayoutSubviews = { [weak self, weak pdfView] in
                MainActor.assumeIsolated {
                    guard let self, let pdfView else { return }
                    self.pdfViewDidLayout(pdfView)
                }
            }
        }
    }

    /// 每次 SwiftUI update 调用：设置文档 / 应用模式 / 工具，必要时恢复初始页。
    func configure(_ view: PDFView) {
        attach(pdfView: view)

        if let document, view.document !== document {
            view.autoScales = true
            view.document = document
            applyDisplayMode(to: view)
            lastAppliedMode = mode
            view.layoutDocumentView()
            jump(to: pageIndex, in: view)
            scheduleInitialRestore(in: view)
        } else if lastAppliedMode != mode {
            applyDisplayMode(to: view)
            lastAppliedMode = mode
            view.autoScales = true
            view.layoutDocumentView()
            jump(to: pageIndex, in: view)
            // 模式切换会重建内部滚动 / 翻页视图：手划模式的 pan 屏蔽要重新应用，
            // 否则新页容器仍可滚动，单指画线会变成翻页。
            applyToolState(to: view)
            lastAppliedTool = tool
        }

        if pendingInitialJump, view.document != nil {
            jump(to: pageIndex, in: view)
            scheduleInitialRestore(in: view)
        }

        if lastAppliedTool != tool {
            lastAppliedTool = tool
            applyToolState(to: view)
        } else if tool != .read {
            // 标注模式：翻页 / 滚动容器在缩放、换页后可能重建，重新压住 pan，
            // 保证「标注模式不翻页」不是一次性的。
            applyToolState(to: view)
        }
        eraseTap?.isEnabled = tool == .erase
        singleTap?.isEnabled = tool == .read || tool == .text
        // 文字划线模式也让双击「存在」但动作空转：单击 require(toFail: doubleTap)
        // 才能等双击判定失败后再切面板，双击选词不会误触发沉浸切换。
        doubleTap?.isEnabled = tool == .read || tool == .text
        // PDFKit 内部的双击（选词 / 缩放）也要让单击等它失败，避免双击选词
        // 的第二下被当成沉浸切换。内部手势可能重建，layout 回调会补登记。
        wireSingleTapDependencies(in: view)
    }

    private func applyDisplayMode(to view: PDFView) {
        switch mode {
        case .singlePage:
            view.displayMode = .singlePage
            view.displayDirection = .horizontal
            view.pageBreakMargins = .zero
            view.usePageViewController(
                true,
                withViewOptions: [UIPageViewController.OptionsKey.interPageSpacing: 16]
            )
        case .continuous:
            view.usePageViewController(false, withViewOptions: nil)
            view.displayMode = .singlePageContinuous
            view.displayDirection = .vertical
            // 「预览」式页间距：页与页之间留出底色间隙；页影由 pageShadowsEnabled 负责。
            view.pageBreakMargins = UIEdgeInsets(top: 12, left: 8, bottom: 12, right: 8)
        }
    }

    private func applyToolState(to view: PDFView) {
        // 自由划线需要 overlay 接管单指手势。`isInMarkupMode` 是 PDFKit 的公开
        // 开关：打开后 page overlay 才会被 hit-test 并收到手势；关闭时 PDFView
        // 自己接收手势（文本选择），overlay 上的拖动会被抢走 —— 这是「手划
        // 有时画不出来」的第一根因（PDFView.h: 「If YES, page overlay views
        // will be hit tested... If NO, PDFView will receive gestures, namely
        // those for text selection.」）。橡皮只要点按 PDFView，不需要改 hit-test。
        let handwriting = tool == .ink
        if view.isInMarkupMode != handwriting {
            view.isInMarkupMode = handwriting
        }
        overlayProvider.setDrawingEnabled(handwriting)

        // 标注模式（自由划线 / 橡皮）下压住 PDFView 内部的滚动 / 翻页 / 文本
        // 选择手势：单指拖动只画线，不再被 scrollView 的 pan 或选区手势吃掉。
        // 双指捏合是独立手势，不受影响。退出标注模式恢复原状。
        if tool == .ink || tool == .erase {
            suppressInternalGestures(in: view)
        } else {
            restoreInternalGestures()
        }
    }

    /// `configure` 之后 PDFKit 仍可能在布局里重建内部视图；每次 layout 都把
    /// 新出现的 pan / 长按再压一次。已压住的条目只做幂等检查，不打断手势。
    private func pdfViewDidLayout(_ view: PDFView) {
        guard loadState == .ready else { return }
        // 恢复闸门兜底：document 刚挂上 / 布局重建时 go(to:) 可能还没生效，
        // 在每次布局回调里重试落页，直到 PDFView 真的停在记录页再解除闸门。
        if pendingInitialJump, view.document != nil {
            jump(to: pageIndex, in: view)
            scheduleInitialRestore(in: view)
        }
        wireSingleTapDependencies(in: view)
        guard tool == .ink || tool == .erase else { return }
        suppressInternalGestures(in: view)
    }

    /// 让沉浸单击排在 PDFKit 自己的点按 / 双击之后：内置单击负责链接跳转，
    /// 双击负责选词 / 缩放；它们先判定，成功时沉浸单击自动失败。
    /// 否则内置单击会抢走普通页面上的单击，出现「点一下不隐藏」的间歇失效。
    /// 逐个登记，PDFKit 重建手势后由 layout 回调补登记。
    private func wireSingleTapDependencies(in view: PDFView) {
        guard let singleTap else { return }
        // PDFKit 的链接单击 / 双击都挂在 PDFView 或页面子视图上。
        // 单击只登记 PDFView 自身的内置点按（避免误绑某个「总是识别」的页面级
        // 单击导致我们永远等不到失败）；双击则子视图里的也一并登记。
        for subview in [view] + Self.allSubviews(in: view) {
            guard let recognizers = subview.gestureRecognizers else { continue }
            for recognizer in recognizers {
                guard let tap = recognizer as? UITapGestureRecognizer,
                      tap !== doubleTap,
                      tap !== singleTap,
                      tap !== eraseTap,
                      tap.numberOfTouchesRequired == 1,
                      tap.numberOfTapsRequired >= 1 else { continue }
                if tap.numberOfTapsRequired == 1, subview !== view { continue }
                let id = ObjectIdentifier(tap)
                if wiredTapFailures.insert(id).inserted {
                    singleTap.require(toFail: tap)
                }
            }
        }
    }

    /// 让新显示的 overlay（换页 / 模式切换 / 缩放后出现）立即拿到当前工具状态。
    /// 由 `PDFInkOverlayProvider.willDisplayOverlayView` 调用。
    func overlayDidDisplay(page: PDFPage) {
        guard let view = pdfView, tool == .ink || tool == .erase else { return }
        // 只补手势抑制：工具的其它状态已在 configure / toggleTool 时应用过，
        // 这里在 PDFKit 的布局回调里再做一次，确保新页也能单指画线。
        suppressInternalGestures(in: view)
    }

    private func suppressInternalGestures(in view: PDFView) {
        var knownGestures = Set(suppressedGestures.map { ObjectIdentifier($0.recognizer) })
        var knownScrolls = Set(suppressedScrollViews.map { ObjectIdentifier($0.scroll) })

        for scroll in Self.scrollViews(in: view) {
            let id = ObjectIdentifier(scroll)
            if knownScrolls.contains(id) {
                if scroll.isScrollEnabled { scroll.isScrollEnabled = false }
            } else {
                suppressedScrollViews.append((scroll, scroll.isScrollEnabled))
                knownScrolls.insert(id)
                scroll.isScrollEnabled = false
            }
        }

        for subview in [view] + Self.allSubviews(in: view) {
            guard let recognizers = subview.gestureRecognizers else { continue }
            for recognizer in recognizers where Self.shouldSuppress(recognizer) {
                let id = ObjectIdentifier(recognizer)
                if knownGestures.contains(id) {
                    if recognizer.isEnabled { recognizer.isEnabled = false }
                } else {
                    suppressedGestures.append((recognizer, recognizer.isEnabled))
                    knownGestures.insert(id)
                    recognizer.isEnabled = false
                }
            }
        }
    }

    private static func shouldSuppress(_ recognizer: UIGestureRecognizer) -> Bool {
        // 只压 PDFKit 内部的平移 / 长按（翻页、滚动、文本选择）；
        // 捏合缩放（UIPinchGestureRecognizer）与点按不动。
        guard recognizer is UIPanGestureRecognizer
                || recognizer is UILongPressGestureRecognizer else { return false }
        // 页面 overlay 自己的画笔手势不动。
        if recognizer.view is PDFInkOverlayView { return false }
        return true
    }

    private func restoreInternalGestures() {
        for entry in suppressedGestures where entry.wasEnabled {
            entry.recognizer.isEnabled = true
        }
        suppressedGestures.removeAll()
        for entry in suppressedScrollViews where entry.wasScrollEnabled {
            entry.scroll.isScrollEnabled = true
        }
        suppressedScrollViews.removeAll()
    }

    private static func allSubviews(in view: UIView) -> [UIView] {
        var result: [UIView] = []
        for subview in view.subviews {
            result.append(subview)
            result.append(contentsOf: allSubviews(in: subview))
        }
        return result
    }

    private static func scrollViews(in view: UIView) -> [UIScrollView] {
        var result: [UIScrollView] = []
        for subview in view.subviews {
            if let scroll = subview as? UIScrollView { result.append(scroll) }
            result.append(contentsOf: scrollViews(in: subview))
        }
        return result
    }

    private func jump(to index: Int, in view: PDFView) {
        guard let document, document.pageCount > 0 else { return }
        let clamped = min(max(index, 0), document.pageCount - 1)
        guard let page = document.page(at: clamped) else { return }
        view.go(to: page)
        // 恢复闸门期间不要在这里解除：go(to:) 之后 PDFKit 还可能做一次布局并把
        // 当前页重置回第 1 页（实测 58 ms 后），必须由 `scheduleInitialRestore`
        // 在落点稳定后解除。
    }

    /// 初始恢复落页：deferred 到首次布局完成后再 go(to:)，并反复校验落点；
    /// 只有 `view.currentPage` 在延迟检查后仍等于记录页才解除恢复闸门。
    /// 期间忽略 PDFKit 发来的页面变化通知，避免「0 页通知 → pageIndex 被改 0
    /// → 再 jump 到第 1 页 → 退出写回 progress 0.0035」的覆盖（实测 46 → 1）。
    private func scheduleInitialRestore(in view: PDFView) {
        guard pendingInitialJump else { return }
        initialRestoreTask?.cancel()
        initialRestoreTask = Task { @MainActor [weak self, weak view] in
            try? await Task.sleep(nanoseconds: 150_000_000)
            guard let self, let view, !Task.isCancelled, self.pendingInitialJump,
                  view.document != nil else { return }
            for _ in 0..<6 {
                view.layoutDocumentView()
                self.jump(to: self.pageIndex, in: view)
                try? await Task.sleep(nanoseconds: 200_000_000)
                if Task.isCancelled { return }
                if let current = view.currentPage,
                   view.document?.index(for: current) == self.pageIndex {
                    self.pendingInitialJump = false
                    return
                }
            }
            // 多次仍落不到记录页：解除闸门，保证用户仍然可以正常翻页。
            self.pendingInitialJump = false
        }
    }

    // MARK: - Zoom (double tap)

    /// 双击缩放：已在放大状态 → 回到适合宽度；否则以双击点为中心放大 2.4×。
    /// 只由 PDFView 自带手势负责捏合，这里不接管 pinch。
    @objc private func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
        guard tool == .read, let view = gesture.view as? PDFView,
              view.document != nil else { return }
        let fitScale = view.scaleFactorForSizeToFit
        guard fitScale > 0, fitScale.isFinite else { return }
        if view.scaleFactor > fitScale * 1.35 {
            view.autoScales = true
            return
        }
        let location = gesture.location(in: view)
        guard let page = view.page(for: location, nearest: true) else { return }
        let pagePoint = view.convert(location, to: page)
        view.autoScales = false
        view.scaleFactor = min(view.maxScaleFactor, max(view.minScaleFactor, fitScale * 2.4))
        view.go(to: PDFDestination(page: page, at: pagePoint))
    }

    // MARK: - Immersive chrome

    /// 沉浸阅读的单击：有文本选中时先取消选择（不切面板）；否则切换顶栏 / 底栏。
    /// 它与双击缩放通过 `require(toFail:)` 共存：双击优先，单击等双击失败后才执行。
    @objc private func handleReaderTap(_ gesture: UITapGestureRecognizer) {
        guard let view = gesture.view as? PDFView else { return }
        let selectedNow = view.currentSelection?.string?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let hadSelection = tapStartedWithSelection
        tapStartedWithSelection = false
        if hadSelection || !selectedNow.isEmpty || hasSelection {
            clearSelection()
            return
        }
        guard tool == .read || tool == .text else { return }
        setChromeHidden(!isChromeHidden)
    }

    // MARK: - Outline

    private static func outlineItems(from document: PDFDocument) -> [PDFOutlineItem] {
        guard let root = document.outlineRoot else { return [] }
        return outlineItems(from: root, document: document, depth: 0)
    }

    private static func outlineItems(
        from node: PDFOutline,
        document: PDFDocument,
        depth: Int
    ) -> [PDFOutlineItem] {
        guard depth < 12, node.numberOfChildren > 0 else { return [] }
        var items: [PDFOutlineItem] = []
        for index in 0..<node.numberOfChildren {
            guard let child = node.child(at: index) else { continue }
            let raw = (child.label ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            var targetIndex: Int?
            if let page = child.destination?.page {
                let pageNumber = document.index(for: page)
                if pageNumber >= 0, pageNumber < document.pageCount {
                    targetIndex = pageNumber
                }
            }
            items.append(
                PDFOutlineItem(
                    title: raw.isEmpty ? "未命名章节" : raw,
                    pageIndex: targetIndex,
                    children: outlineItems(from: child, document: document, depth: depth + 1)
                )
            )
        }
        return items
    }

    // MARK: - Page / selection tracking

    private func pdfViewPageDidChange() {
        guard let view = pdfView, let document, document.pageCount > 0,
              let current = view.currentPage else { return }
        let index = document.index(for: current)
        guard index >= 0, index < pageCount, index != pageIndex else { return }
        // 恢复闸门：PDFView 挂上 document 时先发一次「当前页 = 0」，随后布局完成
        // 又可能把刚 go(to:) 的页面重置回 0。恢复期间一律不采信页面变化；
        // 由 `scheduleInitialRestore` 反复落页并在落点稳定后解除闸门。
        guard !pendingInitialJump else { return }
        pageIndex = index
        previewPageIndex = nil
        pageChangeHandled(index)
    }

    private func pdfViewSelectionDidChange() {
        let selected = pdfView?.currentSelection?.string?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let active = !selected.isEmpty
        // 自由划线 / 橡皮模式不允许文本选择抢走手势；万一 PDFKit 仍抛来选区，
        // 直接清掉，避免调色板与画笔 / 橡皮状态互相打架。
        if active, tool == .ink || tool == .erase {
            pdfView?.clearSelection()
            if hasSelection { hasSelection = false }
            return
        }
        if hasSelection != active { hasSelection = active }
        // 沉浸时选中文字 → 先把顶栏 / 底栏露出来，否则用户看不到高亮按钮。
        if active, isChromeHidden { isChromeHidden = false }
    }

    private func pageChangeHandled(_ index: Int) {
        userChangedPosition = true
        scheduleProgressSave()
        onPageChangedByUser?(index, pageCount)
    }

    // MARK: - Page navigation (progress bar / mode)

    func previewPage(_ index: Int) {
        guard pageCount > 0 else { return }
        previewPageIndex = min(max(index, 0), pageCount - 1)
    }

    func go(toPage index: Int, userInitiated: Bool) {
        guard pageCount > 0 else { return }
        let clamped = min(max(index, 0), pageCount - 1)
        previewPageIndex = nil
        if let view = pdfView, view.document != nil {
            pageIndex = clamped
            jump(to: clamped, in: view)
            if userInitiated { pageChangeHandled(clamped) }
        } else {
            pageIndex = clamped
        }
    }

    func removePagePreview() {
        previewPageIndex = nil
    }

    func toggleMode() {
        mode = mode.toggled
    }

    func setMode(_ newMode: PDFReadingMode) {
        guard mode != newMode else { return }
        mode = newMode
    }

    /// 同一工具再点一次回到阅读模式；点另一个工具直接切过去。
    /// 进入标注工具时一定把顶栏 / 底栏露出来，否则用户无法退出该模式。
    func toggleTool(_ next: PDFReaderTool) {
        let newTool = tool == next ? .read : next
        guard newTool != tool else { return }
        tool = newTool
        if newTool != .read, isChromeHidden {
            isChromeHidden = false
        }
    }

    /// 沉浸阅读：单击阅读页切换顶栏 / 底栏。
    func toggleChrome() {
        guard tool == .read || tool == .text else { return }
        setChromeHidden(!isChromeHidden)
    }

    private func setChromeHidden(_ hidden: Bool) {
        guard hidden != isChromeHidden else { return }
        // 自由划线 / 橡皮模式下顶栏必须可见（否则退不出工具），不允许沉浸。
        guard !hidden || tool == .read || tool == .text else { return }
        isChromeHidden = hidden
    }

    /// 清掉文本选择（进入手划 / 橡皮时调用，避免选区工具条压住标注调色板）。
    func clearSelection() {
        pdfView?.clearSelection()
        if hasSelection { hasSelection = false }
    }

    // MARK: - Text highlight

    /// 选中文本 → PDFAnnotation(.highlight)。多行选区按行拆成 rects，
    /// 跨页时每页一条 PDFMark（同一段文字）。
    func highlightSelection() {
        guard let view = pdfView, let document else { return }
        guard let selection = view.currentSelection,
              let rawText = selection.string,
              !rawText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            showToast("先在页面上选中文字，再点「高亮选中文字」")
            return
        }

        var rectsByPage: [Int: [PDFMarkRect]] = [:]
        for line in selection.selectionsByLine() {
            guard let page = line.pages.first else { continue }
            let index = document.index(for: page)
            guard index >= 0, index < pageCount else { continue }
            let pageBounds = page.bounds(for: .mediaBox)
            let bounds = line.bounds(for: page)
            guard bounds.width > 0.5, bounds.height > 0.5 else { continue }
            rectsByPage[index, default: []].append(
                PDFMarkGeometry.normalizedRect(bounds, in: pageBounds)
            )
        }
        if rectsByPage.isEmpty, let page = selection.pages.first {
            let index = document.index(for: page)
            let pageBounds = page.bounds(for: .mediaBox)
            focusOn: do {
                guard index >= 0, index < pageCount else { break focusOn }
                rectsByPage[index] = [
                    PDFMarkGeometry.normalizedRect(selection.bounds(for: page), in: pageBounds)
                ]
            }
        }
        guard !rectsByPage.isEmpty else {
            showToast("未取到选中文字的位置，请重新选择")
            return
        }

        let text = String(rawText.prefix(2000))
        let color = colorHex
        for (index, rects) in rectsByPage {
            let mark = PDFMark(
                page: index, type: .highlight, color: color,
                text: text, rects: rects, points: []
            )
            if let clean = mark.sanitized { marks.append(clean) }
        }
        view.clearSelection()
        hasSelection = false
        marksDirty = true
        rebuildHighlightAnnotations()
        persist(includeMarks: true)
        showToast("已高亮选中文字")
    }

    // MARK: - Ink

    /// overlay 手指画完一条折线后调用。`points` 已是归一化页面坐标。
    func addInkMark(page: Int, points: [PDFMarkPoint], colorHex: String) {
        guard page >= 0, page < pageCount, points.count >= 2 else { return }
        let mark = PDFMark(
            page: page, type: .ink, color: colorHex,
            points: points, lineWidth: inkLineWidth
        )
        guard let clean = mark.sanitized else { return }
        marks.append(clean)
        marksDirty = true
        overlayProvider.redrawAll()
        persist(includeMarks: true)
        showToast("已添加手划")
    }

    // MARK: - Delete

    private func requestDeletion(at viewPoint: CGPoint) {
        guard let view = pdfView, let document else { return }
        guard let page = view.page(for: viewPoint, nearest: true) else {
            showToast("这里没有可删除的划线")
            return
        }
        let index = document.index(for: page)
        guard index >= 0, index < pageCount else { return }
        let pageBounds = page.bounds(for: .mediaBox)
        let pagePoint = view.convert(viewPoint, to: page)
        guard pageBounds.insetBy(dx: -10, dy: -10).contains(pagePoint) else {
            showToast("这里没有可删除的划线")
            return
        }
        let candidates = marks.filter { $0.page == index }
        guard let hit = candidates.reversed().first(where: {
            PDFMarkGeometry.hitTest(pagePoint, mark: $0, in: pageBounds, tolerance: 8)
        }) else {
            showToast("这里没有可删除的划线")
            return
        }
        pendingDeletion = hit
    }

    func confirmDeletion() {
        guard let mark = pendingDeletion else { return }
        pendingDeletion = nil
        marks.removeAll { $0.id == mark.id }
        deletedMarkIDs.insert(mark.id)
        marksDirty = true
        rebuildHighlightAnnotations()
        overlayProvider.redrawAll()
        persist(includeMarks: true)
        showToast("已删除划线")
    }

    func cancelDeletion() {
        pendingDeletion = nil
    }

    @objc private func handleEraseTap(_ gesture: UITapGestureRecognizer) {
        guard tool == .erase, let view = gesture.view as? PDFView else { return }
        requestDeletion(at: gesture.location(in: view))
    }

    // MARK: - Highlight annotation projection

    /// 把 `marks` 里的 highlight 投影成 PDFPage 上的 PDFAnnotation。
    /// 删除 / 合并后整组重建，不做增量（标注量级下开销可忽略）。
    private func rebuildHighlightAnnotations() {
        var touched: [PDFPage] = []
        for entries in highlightAnnotations.values {
            for entry in entries {
                entry.page.removeAnnotation(entry.annotation)
                touched.append(entry.page)
            }
        }
        highlightAnnotations = [:]

        if let document {
            for mark in marks where mark.type == .highlight {
                guard mark.page >= 0, mark.page < document.pageCount,
                      let page = document.page(at: mark.page) else { continue }
                let pageBounds = page.bounds(for: .mediaBox)
                var entries: [(page: PDFPage, annotation: PDFAnnotation)] = []
                for rect in mark.rects {
                    let pageRect = PDFMarkGeometry.pageRect(rect, in: pageBounds)
                    guard pageRect.width > 0.5, pageRect.height > 0.5 else { continue }
                    let annotation = PDFAnnotation(
                        bounds: pageRect, forType: .highlight, withProperties: nil
                    )
                    annotation.color = PDFMarkPalette.uiColor(hex: mark.color)
                        .withAlphaComponent(0.55)
                    // 用 /NM（annotation name）存 mark id：PDFViewAnnotationHit 能读回，
                    // 也避免把内部 id 显示成弹窗文字。删除仍以 marks 数组为准。
                    _ = annotation.setValue(mark.id.uuidString, forAnnotationKey: .name)
                    annotation.contents = mark.text
                    page.addAnnotation(annotation)
                    entries.append((page, annotation))
                }
                if !entries.isEmpty {
                    highlightAnnotations[mark.id] = entries
                    touched.append(contentsOf: entries.map(\.page))
                }
            }
        }

        guard let view = pdfView else { return }
        var notified: Set<ObjectIdentifier> = []
        for page in touched where notified.insert(ObjectIdentifier(page)).inserted {
            view.annotationsChanged(on: page)
        }
    }

    // MARK: - Persistence

    /// 本机翻页把一本「已读完」的书翻回「未读完」时由阅读页调用（`markOpened` 的自动
    /// 取消）。参数是 `markOpened` 刚写下的状态时刻；它出现在书架状态时间上时不算
    /// 外部取消事实，用户滚回末页仍能重新完成（需求①）。
    func noteLibraryUnfinishByPaging(at date: Date?) {
        guard let date else { return }
        selfCausedUnfinishAt = date
    }

    /// 用户真实翻页后问一次：这次翻页是否构成「真实到达末页」的自动完成（P1-6 半条）。
    ///
    /// - Parameters:
    ///   - pageIndex: 当前页索引（0 基）。
    ///   - pageCount: 总页数。
    ///   - isFinished: 书架里这本书**当前**是否已读完（打开书时的 `book` 快照会过期）。
    ///   - stateDate: 书架记下的「已读完状态」最后变化时刻（取消时刻）。
    /// - Returns: true = 调用方应 `library.markFinished(book, previousProgress:)`，
    ///   再把书架新的状态时刻交给 `commitFinishEvent(_:)`。
    @discardableResult
    func noteFinishArrival(
        pageIndex: Int,
        pageCount: Int,
        isFinished: Bool,
        stateDate: Date?
    ) -> Bool {
        guard pageCount > 0 else { return false }
        let hasExternalCancel = !isFinished && stateDate != nil && stateDate != selfCausedUnfinishAt
        return PDFFinishLogic.shouldMarkFinished(
            atLastPage: pageIndex == pageCount - 1,
            isFinished: isFinished,
            hasExternalCancel: hasExternalCancel
        )
    }

    /// 阅读页完成 `markFinished` 后回填「这次真实完成」的事件时间。
    /// 之后落盘只写它（且记录里已有事件时一律不覆盖），绝不按落盘时刻续写。
    func commitFinishEvent(_ eventAt: Date?) {
        guard let eventAt else { return }
        finishEventToWrite = eventAt
    }

    /// 把完成事件写进记录：**只**写本次会话真实到达末页那一次的时间。
    ///
    /// 旧实现每次落盘都写 `max(now, 旧 + 1ms)`：用户在末页加批注 / 划线 / 再落盘就把
    /// `finishedChangedAt` 一路推后，另一台设备更晚的取消被按「陈旧」放行、徽标被反杀
    /// （P2-B）。现在：
    /// - `eventAt == nil` → 完全不动（已在末页的批注 / 滚动 / 落盘都走这条）；
    /// - 记录里已有**别的**事件（另一台设备的完成或取消）→ 不覆盖，本机永远写不出
    ///   比记录更晚的事件；
    /// - 记录里没有事件（或就是本次这个值）→ 写入（同一会话重复落盘写的是同一个值）。
    nonisolated static func applyPDFFinishEvent(
        to record: inout BookRecord,
        progress: Double,
        eventAt: Date?
    ) {
        guard let eventAt,
              PDFFinishLogic.shouldStampEvent(
                  existingRecordEvent: record.finishedChangedAt, progress: progress
              ) else { return }
        record.finishedChangedAt = eventAt
    }

    /// 翻页后本机记录立刻落盘（服务器书只在退出 / 进后台 / 标注变更时写，
    /// 避免每翻一页一次 SMB 往返，与 EPUB 阅读器一致）。
    private func scheduleProgressSave() {
        saveTask?.cancel()
        saveTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard !Task.isCancelled, let self else { return }
            let route = RecordRouter.route(for: self.book)
            guard !route.isBlocked, route.origin == .local || route.usedLocalFallback else { return }
            self.saveDirect(route: route, includeMarks: false)
        }
    }

    /// 退出 / 进后台：把当前页和全部划线写进记录；服务器书写服务器侧车。
    /// 没改动过就完全不写（避免「打开看一下」用旧标注覆盖另一台设备的新标注）。
    func persistFinal() {
        saveTask?.cancel()
        saveTask = nil
        guard loadState == .ready, pageCount > 0 else { return }
        guard userChangedPosition || marksDirty else { return }
        persist(includeMarks: marksDirty)
    }

    /// 标注变更立即保存（需求：标注也要跨端同步）。
    private func persist(includeMarks: Bool) {
        guard loadState == .ready, pageCount > 0 else { return }
        let route = RecordRouter.route(for: book)
        guard !route.isBlocked else {
            showToast("这本书属于另一台服务器，当前配置无法写入；请在设置里切回原服务器")
            return
        }
        let page = PDFReaderProgress.recordPage(forPageIndex: pageIndex)
        let progress = PDFReaderProgress.progress(pageIndex: pageIndex, pageCount: pageCount)
        let marksSnapshot = includeMarks ? marks : nil
        let markDeletions = includeMarks
            ? (deletedMarkIDs.isEmpty ? nil : deletedMarkIDs.map { $0.uuidString.lowercased() }.sorted())
            : nil
        let mutate: (inout BookRecord) -> Void = { record in
            record.page = page
            record.progress = progress
            record.locator = "pdf:\(page)"
            record.cancelled = nil
            let finishEvent = self.finishEventToWrite
            Self.applyPDFFinishEvent(to: &record, progress: progress, eventAt: finishEvent)
            if let marksSnapshot {
                record.pdfMarks = marksSnapshot
                record.pdfMarkDeletions = markDeletions
            }
        }

        if route.origin == .server, !route.usedLocalFallback, route.usesCurrentServer {
            // 服务器书：复用现有 ReaderSyncCoordinator（内部就是 performReaderSave：
            // 先落 pending，再读远端合并，失败留待重试）。
            ReaderSyncCoordinator.shared.enqueueReaderSave(book: book, mutate: mutate)
        } else {
            saveDirect(route: route, includeMarks: includeMarks)
        }
    }

    private func saveDirect(route: RecordRoute, includeMarks: Bool) {
        let title = book.title
        let relativePath = book.remotePath ?? ""
        let page = PDFReaderProgress.recordPage(forPageIndex: pageIndex)
        let progress = PDFReaderProgress.progress(pageIndex: pageIndex, pageCount: pageCount)
        let marksSnapshot = includeMarks ? marks : nil
        let markDeletions = includeMarks
            ? (deletedMarkIDs.isEmpty ? nil : deletedMarkIDs.map { $0.uuidString.lowercased() }.sorted())
            : nil
        let key = route.key
        let finishEvent = finishEventToWrite

        PDFRecordWriteQueue.enqueue(key: key) { [weak self] in
            var record = (try? await route.backend.load(key: key))
                ?? BookRecord(bookKey: key, relativePath: relativePath, title: title)
            record.page = page
            record.progress = progress
            record.locator = "pdf:\(page)"
            record.cancelled = nil
            Self.applyPDFFinishEvent(to: &record, progress: progress, eventAt: finishEvent)
            if let marksSnapshot {
                record.pdfMarks = marksSnapshot
                record.pdfMarkDeletions = markDeletions
            }
            record.bookKey = key
            if record.relativePath.isEmpty { record.relativePath = relativePath }
            if record.title.isEmpty { record.title = title }
            record.updatedAt = Date()
            record.deviceName = SidecarStore.deviceName
            do {
                try await route.backend.save(record)
            } catch {
                NSLog("Bookself: PDF 阅读记录写入失败（\(title)）：\(error.localizedDescription)")
                self?.showToast(route.origin == .server ? "阅读记录未能写入服务器" : "阅读记录未能写入本机")
            }
        }
    }

    // MARK: - Toast

    func showToast(_ message: String) {
        toastTask?.cancel()
        toast = message
        toastTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            guard !Task.isCancelled else { return }
            self?.toast = nil
        }
    }
}

// MARK: - Gesture delegate

extension PDFReaderController: UIGestureRecognizerDelegate {
    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        // 两个平移手势绝不并行：自由划线时页面不能同时滚动 / 翻页；
        // 点按、双击、捏合则允许与 PDFKit 内部手势共存。
        if gestureRecognizer is UIPanGestureRecognizer,
           otherGestureRecognizer is UIPanGestureRecognizer {
            return false
        }
        return true
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === eraseTap {
            return tool == .erase
        }
        if gestureRecognizer === singleTap {
            return tool == .read || tool == .text
        }
        if gestureRecognizer === doubleTap {
            return tool == .read || tool == .text
        }
        return true
    }

    /// 触摸按下先快照「是否已有文本选区」：PDFKit 可能在 tap 回调前就把选区清掉，
    /// 快照能保证有选区的这一下只取消选择、不切面板。
    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldReceive touch: UITouch
    ) -> Bool {
        if gestureRecognizer === singleTap {
            let selected = pdfView?.currentSelection?.string?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            tapStartedWithSelection = !selected.isEmpty
        }
        return true
    }
}

// MARK: - Overlay provider / ink view

/// 扫描件无文本层时的手划叠层：PDFPageOverlayViewProvider（iOS 16+）给每一页
/// 挂一个透明 UIView，手指拖动画折线。已有 ink 标注也在这里绘制，因此缩放 /
/// 滚动时与页面严格同步（坐标系换算全部走 PDFView.convert）。
///
/// 覆盖范围由 PDFKit 的约束保证（overlay 会被约束到整页）。`willDisplay`
/// 是 PDFKit 明确允许「给 overlay 配手势失败关系」的时机，这里用它把当前
/// 工具状态再应用一次，保证换页 / 模式切换后新出现的页面叠层立刻可画。
final class PDFInkOverlayProvider: NSObject, PDFPageOverlayViewProvider {
    weak var controller: PDFReaderController?
    private var overlays: [ObjectIdentifier: PDFInkOverlayView] = [:]
    private var drawingEnabled = false

    func pdfView(_ view: PDFView, overlayViewFor page: PDFPage) -> UIView? {
        MainActor.assumeIsolated {
            let key = ObjectIdentifier(page)
            if let existing = overlays[key] { return existing }
            guard let controller else { return nil }
            let overlay = PDFInkOverlayView(pdfView: view, page: page, controller: controller)
            overlay.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            overlay.setDrawingEnabled(drawingEnabled)
            overlays[key] = overlay
            return overlay
        }
    }

    func pdfView(
        _ pdfView: PDFView,
        willDisplayOverlayView overlayView: UIView,
        for page: PDFPage
    ) {
        MainActor.assumeIsolated {
            overlayView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            if let ink = overlayView as? PDFInkOverlayView {
                ink.setDrawingEnabled(drawingEnabled)
            }
            // 新页面 overlay 显示时重新应用工具状态：换页 / 缩放 / 模式切换
            // 后新出现的 scrollView 与手势也要被压住，不能只依赖首次 configure。
            controller?.overlayDidDisplay(page: page)
        }
    }

    func pdfView(
        _ pdfView: PDFView,
        willEndDisplayingOverlayView overlayView: UIView,
        for page: PDFPage
    ) {
        MainActor.assumeIsolated {
            (overlayView as? PDFInkOverlayView)?.setDrawingEnabled(false)
            overlays[ObjectIdentifier(page)] = nil
        }
    }

    func setDrawingEnabled(_ enabled: Bool) {
        MainActor.assumeIsolated {
            drawingEnabled = enabled
            for overlay in overlays.values { overlay.setDrawingEnabled(enabled) }
        }
    }

    func redrawAll() {
        MainActor.assumeIsolated {
            for overlay in overlays.values {
                overlay.reloadInk()
                overlay.setNeedsDisplay()
            }
        }
    }

    func overlayView(for page: PDFPage) -> PDFInkOverlayView? {
        MainActor.assumeIsolated { overlays[ObjectIdentifier(page)] }
    }
}

/// 单页手划叠层。归一化点 ↔ overlay 坐标经「页面坐标 → PDFView → overlay」
/// 三级换算，页面旋转 / 缩放 / 滚动都保持笔画跟随。
final class PDFInkOverlayView: UIView, UIGestureRecognizerDelegate {
    private weak var pdfView: PDFView?
    private let page: PDFPage
    private weak var controller: PDFReaderController?
    private var pan: UIPanGestureRecognizer?
    private var activePoints: [PDFMarkPoint] = []
    private var activeColor: String = PDFMarkPalette.defaultHex
    private var activeLineWidth: Double = PDFMarkPalette.inkLineWidth
    private var lastTouchPoint: CGPoint = .zero
    private var drawingEnabled = false
    /// 实时笔画预览层。直接画在 `draw(_:)` 里会在落笔 / 落盘切换的一帧闪空，
    /// 用 CAShapeLayer 单独承载「正在画的这一笔」，落盘后再交给 draw 的持久层。
    private let liveLayer = CAShapeLayer()

    init(pdfView: PDFView, page: PDFPage, controller: PDFReaderController) {
        self.pdfView = pdfView
        self.page = page
        self.controller = controller
        super.init(frame: .zero)
        backgroundColor = .clear
        isOpaque = false
        clipsToBounds = true
        isMultipleTouchEnabled = false
        liveLayer.fillColor = nil
        liveLayer.lineJoin = .round
        liveLayer.lineCap = .round
        liveLayer.frame = bounds
        layer.addSublayer(liveLayer)
        let recognizer = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        recognizer.minimumNumberOfTouches = 1
        recognizer.maximumNumberOfTouches = 1
        recognizer.cancelsTouchesInView = true
        recognizer.delegate = self
        recognizer.isEnabled = false
        addGestureRecognizer(recognizer)
        pan = recognizer
        isUserInteractionEnabled = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setDrawingEnabled(_ enabled: Bool) {
        guard drawingEnabled != enabled else { return }
        drawingEnabled = enabled
        isUserInteractionEnabled = enabled
        pan?.isEnabled = enabled
        if !enabled {
            activePoints = []
            liveLayer.path = nil
        }
        setNeedsDisplay()
    }

    /// 外部标注数组变化（新落一笔 / 删除 / 同步合并）后重画持久层。
    func reloadInk() {
        setNeedsDisplay()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        liveLayer.frame = bounds
        // 缩放 / 滚动后 overlay 尺寸变化：实时笔画用归一化点重新换算，不跟着漂。
        refreshLiveLayer()
        setNeedsDisplay()
    }

    // MARK: - Drawing

    override func draw(_ rect: CGRect) {
        guard let controller else {
            liveLayer.path = nil
            return
        }
        let marks = MainActor.assumeIsolated {
            controller.marks.filter { $0.page == pageIndex && $0.type == .ink }
        }
        for mark in marks {
            stroke(points: mark.points, colorHex: mark.color, lineWidth: mark.lineWidth)
        }
        // 一笔已落盘：等这一轮 draw 把持久笔画画出来后再清实时层，避免闪空。
        if activePoints.isEmpty, liveLayer.path != nil {
            liveLayer.path = nil
        }
    }

    private var pageIndex: Int {
        pdfView?.document?.index(for: page) ?? 0
    }

    private func stroke(points: [PDFMarkPoint], colorHex: String, lineWidth: Double) {
        guard points.count >= 2 else { return }
        let path = UIBezierPath()
        var started = false
        for point in points {
            guard let converted = overlayPoint(for: point) else { continue }
            if started { path.addLine(to: converted) } else { path.move(to: converted); started = true }
        }
        guard started else { return }
        let color = PDFMarkPalette.uiColor(hex: colorHex).withAlphaComponent(0.92)
        color.setStroke()
        path.lineWidth = max(1.5, CGFloat(lineWidth) * bounds.width)
        path.lineJoinStyle = .round
        path.lineCapStyle = .round
        path.stroke()
    }

    /// 用归一化点重建实时预览路径；缩放 / 滚动后坐标换算自动跟随页面。
    private func refreshLiveLayer() {
        guard bounds.width > 0 else {
            liveLayer.path = nil
            return
        }
        let path = UIBezierPath()
        var started = false
        for point in activePoints {
            guard let converted = overlayPoint(for: point) else { continue }
            if started { path.addLine(to: converted) } else { path.move(to: converted); started = true }
        }
        guard started else {
            liveLayer.path = nil
            return
        }
        liveLayer.path = path.cgPath
        liveLayer.lineWidth = max(1.5, CGFloat(activeLineWidth) * bounds.width)
        liveLayer.strokeColor = PDFMarkPalette.uiColor(hex: activeColor)
            .withAlphaComponent(0.92).cgColor
    }

    private func overlayPoint(for point: PDFMarkPoint) -> CGPoint? {
        guard let pdfView, bounds.width > 0 else { return nil }
        let pageBounds = page.bounds(for: .mediaBox)
        let pagePoint = PDFMarkGeometry.pagePoint(point, in: pageBounds)
        let viewPoint = pdfView.convert(pagePoint, from: page)
        return convert(viewPoint, from: pdfView)
    }

    private func normalizedPoint(for viewPoint: CGPoint) -> PDFMarkPoint? {
        guard let pdfView else { return nil }
        let pageBounds = page.bounds(for: .mediaBox)
        let pagePoint = pdfView.convert(viewPoint, to: page)
        guard pageBounds.insetBy(dx: -4, dy: -4).contains(pagePoint) else { return nil }
        return PDFMarkGeometry.normalizedPoint(pagePoint, in: pageBounds)
    }

    // MARK: - Touch

    @objc private func handlePan(_ gesture: UIPanGestureRecognizer) {
        guard drawingEnabled, let pdfView, let controller else { return }
        let point = gesture.location(in: pdfView)

        switch gesture.state {
        case .began:
            activeColor = MainActor.assumeIsolated { controller.colorHex }
            activeLineWidth = MainActor.assumeIsolated { controller.inkLineWidth }
            lastTouchPoint = point
            activePoints = []
            if let normalized = normalizedPoint(for: point) {
                activePoints = [normalized]
            }
            refreshLiveLayer()
        case .changed:
            let distance = hypot(point.x - lastTouchPoint.x, point.y - lastTouchPoint.y)
            guard distance >= 1.5 else { return }
            lastTouchPoint = point
            guard let normalized = normalizedPoint(for: point) else { return }
            // 抽稀：归一化距离过近的点丢弃，避免一条线存几千个点。
            if let last = activePoints.last,
               hypot(normalized.x - last.x, normalized.y - last.y) < 0.002 {
                return
            }
            activePoints.append(normalized)
            refreshLiveLayer()
        case .ended, .cancelled, .failed:
            let finished = activePoints
            activePoints = []
            // ≥2 个点且总长度超过页面宽度的 0.4%（约 2pt）才算一笔，单击 / 误触不落标注。
            let length = zip(finished, finished.dropFirst()).reduce(0.0) { partial, pair in
                partial + hypot(pair.1.x - pair.0.x, pair.1.y - pair.0.y)
            }
            if finished.count >= 2, length > 0.004 {
                // 先把这一笔写进 marks 并持久化，再让实时层等 draw 画出持久笔画后清空。
                MainActor.assumeIsolated {
                    controller.addInkMark(page: pageIndex, points: finished, colorHex: activeColor)
                }
            } else {
                liveLayer.path = nil
            }
        default:
            break
        }
    }

    // MARK: - Gesture coexistence

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        // 只与点按 / 捏合共存；不与任何平移手势同时识别（画线时页面不能滚）。
        !(otherGestureRecognizer is UIPanGestureRecognizer)
    }

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard drawingEnabled else { return false }
        if let pan = gestureRecognizer as? UIPanGestureRecognizer,
           pan.numberOfTouches > 1 {
            return false
        }
        return true
    }
}
