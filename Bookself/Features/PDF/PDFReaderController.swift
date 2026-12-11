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

/// PDF 阅读页的单一状态源。
///
/// 全部方法都在主线程调用（SwiftUI / PDFKit 回调本身就在主线程）；
/// 文档解析与记录读取在 async 方法里 hop 回主线程后写 `@Published`。
@MainActor
final class PDFReaderController: NSObject, ObservableObject {

    // MARK: - Public state

    let book: Book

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
            loadedRecord = try await ReaderSyncCoordinator.shared.loadReadingRecord(for: book)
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
        marks = Self.sanitizedMarks(loadedRecord?.pdfMarks ?? [], pageCount: loaded.pageCount)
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
        // 放大时以双击点为中心。标注模式禁用，避免与画线 / 删除冲突。
        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        doubleTap.delegate = self
        doubleTap.cancelsTouchesInView = false
        pdfView.addGestureRecognizer(doubleTap)
        self.doubleTap = doubleTap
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
            pendingInitialJump = false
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
            pendingInitialJump = false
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
        doubleTap?.isEnabled = tool == .read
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
        let annotationMode = tool != .read
        overlayProvider.setDrawingEnabled(tool == .ink)
        // 标注模式（手划 / 橡皮）下关掉 PDFView 内部滚动视图的 pan：单指滑动
        // 不再翻页 / 滚动，避免画线和点按删除时误触；双指捏合缩放走独立的
        // pinch 手势，不受影响。退出标注模式恢复。
        for scroll in Self.scrollViews(in: view) {
            scroll.panGestureRecognizer.isEnabled = !annotationMode
        }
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
        pageIndex = index
        previewPageIndex = nil
        pageChangeHandled(index)
    }

    private func pdfViewSelectionDidChange() {
        let selected = pdfView?.currentSelection?.string?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let active = !selected.isEmpty
        if hasSelection != active { hasSelection = active }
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
    func toggleTool(_ next: PDFReaderTool) {
        tool = tool == next ? .read : next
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
        let mutate: (inout BookRecord) -> Void = { record in
            record.page = page
            record.progress = progress
            record.locator = "pdf:\(page)"
            if let marksSnapshot { record.pdfMarks = marksSnapshot }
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
        let key = route.key

        PDFRecordWriteQueue.enqueue(key: key) { [weak self] in
            var record = (try? await route.backend.load(key: key))
                ?? BookRecord(bookKey: key, relativePath: relativePath, title: title)
            record.page = page
            record.progress = progress
            record.locator = "pdf:\(page)"
            if let marksSnapshot { record.pdfMarks = marksSnapshot }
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
        // 橡皮擦的 tap 只在 erase 模式启用；允许与 PDFView 自己的手势共存，
        // 不阻断滚动 / 缩放。
        true
    }
}

// MARK: - Overlay provider / ink view

/// 扫描件无文本层时的手划叠层：PDFPageOverlayViewProvider（iOS 16+）给每一页
/// 挂一个透明 UIView，手指拖动画折线。已有 ink 标注也在这里绘制，因此缩放 /
/// 滚动时与页面严格同步（坐标系换算全部走 PDFView.convert）。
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
            overlay.setDrawingEnabled(drawingEnabled)
            overlays[key] = overlay
            return overlay
        }
    }

    func pdfView(
        _ pdfView: PDFView,
        willEndDisplayingOverlayView overlayView: UIView,
        for page: PDFPage
    ) {
        MainActor.assumeIsolated {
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
            for overlay in overlays.values { overlay.setNeedsDisplay() }
        }
    }

    func overlayView(for page: PDFPage) -> PDFInkOverlayView? {
        MainActor.assumeIsolated { overlays[ObjectIdentifier(page)] }
    }
}

/// 单页手划叠层。归一化点 ↔ overlay 坐标经「页面坐标 → PDFView → overlay」
/// 三级换算，页面旋转 / 缩放 / 滚动都保持笔画跟随。
final class PDFInkOverlayView: UIView {
    private weak var pdfView: PDFView?
    private let page: PDFPage
    private weak var controller: PDFReaderController?
    private var pan: UIPanGestureRecognizer?
    private var activePoints: [PDFMarkPoint] = []
    private var activeColor: String = PDFMarkPalette.defaultHex
    private var activeLineWidth: Double = PDFMarkPalette.inkLineWidth
    private var lastTouchPoint: CGPoint = .zero
    private var drawingEnabled = false

    init(pdfView: PDFView, page: PDFPage, controller: PDFReaderController) {
        self.pdfView = pdfView
        self.page = page
        self.controller = controller
        super.init(frame: .zero)
        backgroundColor = .clear
        isOpaque = false
        clipsToBounds = true
        isMultipleTouchEnabled = false
        let recognizer = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        recognizer.maximumNumberOfTouches = 1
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
        drawingEnabled = enabled
        isUserInteractionEnabled = enabled
        pan?.isEnabled = enabled
        if !enabled { activePoints = [] }
        setNeedsDisplay()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        setNeedsDisplay()
    }

    // MARK: - Drawing

    override func draw(_ rect: CGRect) {
        guard !activePoints.isEmpty || hasInk else { return }
        guard let controller else { return }
        let marks = MainActor.assumeIsolated {
            controller.marks.filter { $0.page == pageIndex && $0.type == .ink }
        }
        for mark in marks {
            stroke(points: mark.points, colorHex: mark.color, lineWidth: mark.lineWidth)
        }
        if activePoints.count >= 2 {
            stroke(
                points: activePoints, colorHex: activeColor,
                lineWidth: activeLineWidth
            )
        }
    }

    private var pageIndex: Int {
        pdfView?.document?.index(for: page) ?? 0
    }

    private var hasInk: Bool {
        guard let controller else { return false }
        return MainActor.assumeIsolated {
            controller.marks.contains { $0.page == pageIndex && $0.type == .ink }
        }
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
            if let normalized = normalizedPoint(for: point) {
                activePoints = [normalized]
            }
            setNeedsDisplay()
        case .changed:
            let distance = hypot(point.x - lastTouchPoint.x, point.y - lastTouchPoint.y)
            guard distance >= 1.5 else { return }
            lastTouchPoint = point
            if let normalized = normalizedPoint(for: point) {
                // 抽稀：归一化距离过近的点丢弃，避免一条线存几千个点。
                if let last = activePoints.last,
                   hypot(normalized.x - last.x, normalized.y - last.y) < 0.002 {
                    return
                }
                activePoints.append(normalized)
                setNeedsDisplay()
            }
        case .ended, .cancelled, .failed:
            let finished = activePoints
            activePoints = []
            setNeedsDisplay()
            guard finished.count >= 2 else { return }
            let length = zip(finished, finished.dropFirst()).reduce(0.0) { partial, pair in
                partial + hypot(pair.1.x - pair.0.x, pair.1.y - pair.0.y)
            }
            guard length > 0.004 else { return }
            MainActor.assumeIsolated {
                controller.addInkMark(page: pageIndex, points: finished, colorHex: activeColor)
            }
        default:
            break
        }
    }
}
