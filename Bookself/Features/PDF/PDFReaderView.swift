//
//  PDFReaderView.swift
//
//  真正的 PDF 阅读器（PDFKit）：单页翻页 / 竖向连续两种模式，文本层选中高亮、
//  扫描件手划，划线存进 BookRecord.pdfMarks 并随服务器阅读记录跨端同步。
//  不再把 PDF 转成 EPUB 文本流重排。
//
//  观感对齐 iOS「预览」：系统分组背景、白页居中带轻阴影、玻璃圆形工具按钮、
//  底部页码 + 可拖动进度条；标注模式（手划 / 橡皮）下禁掉翻页手势。
//

import SwiftUI

struct PDFReaderView: View {
    let book: Book

    @EnvironmentObject private var library: LibraryStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase

    @StateObject private var controller: PDFReaderController
    @State private var readingStartedAt: Date?
    @State private var jumpPageText = ""
    @State private var showJumpPrompt = false
    @State private var showOutline = false

    init(book: Book) {
        self.book = book
        _controller = StateObject(wrappedValue: PDFReaderController(book: book))
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            Color(uiColor: .systemGroupedBackground)
                .ignoresSafeArea()

            VStack(spacing: 0) {
                if !controller.isChromeHidden {
                    topBar
                        .transition(.opacity)
                }
                stage
                if controller.loadState == .ready, !controller.isChromeHidden {
                    bottomBar
                        .transition(.opacity)
                }
            }

            // 标注调色板 / 选区高亮条：浮在正文之上，不挤占页面高度。
            // 沉浸模式下随顶栏 / 底栏一起隐藏，只留阅读内容。
            if !controller.isChromeHidden {
                floatingTools
                    .padding(.horizontal, 12)
                    .padding(.bottom, 54)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            if let toast = controller.toast {
                toastView(toast)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: controller.isChromeHidden)
        .animation(.easeInOut(duration: 0.18), value: controller.hasSelection)
        .animation(.easeInOut(duration: 0.18), value: controller.tool)
        // 沉浸时连状态栏一起收起，整屏只剩阅读内容。
        .statusBarHidden(controller.isChromeHidden)
        .task {
            controller.localCancelledAt = book.isFinished
                ? nil
                : library.finishedStateChangeDate(for: book.id)
            await controller.load()
        }
        .onAppear {
            startReadingSession()
            controller.onPageChangedByUser = { index, count in
                guard count > 0 else { return }
                // 末页自动完成要把「完成前进度」交给 markFinished：必须在 markOpened 之前
                // 取（markOpened 会把进度写成 1.0，快照就失效了），与 EPUB
                // `persistPageProgress` 同一顺序。
                let previousProgress = library.books.first(where: { $0.id == book.id })?.progress
                let wasFinished = library.books.first(where: { $0.id == book.id })?.isFinished
                library.markOpened(
                    book,
                    progress: Double(index + 1) / Double(count)
                )
                // markOpened 把一本已读完的书翻成未读完 = 本机自己翻页造成的取消，
                // 不是外部取消事实；告诉控制器，滚回末页时才能重新完成。
                if wasFinished == true,
                   library.books.first(where: { $0.id == book.id })?.isFinished == false {
                    controller.noteLibraryUnfinishByPaging(
                        at: library.finishedStateChangeDate(for: book.id)
                    )
                }
                let live = library.books.first(where: { $0.id == book.id })
                let isFinished = live?.isFinished ?? book.isFinished
                // 需求①：PDF 读到最后一页就当场「已读完」，与 EPUB 末页自动完成同口径。
                guard controller.noteFinishArrival(
                    pageIndex: index,
                    pageCount: count,
                    isFinished: isFinished,
                    stateDate: isFinished ? nil : library.finishedStateChangeDate(for: book.id)
                ) else { return }
                library.markFinished(book, previousProgress: previousProgress)
                // 完成事件时间只写一次：用书架记下的那次状态变更时刻，不是落盘时刻（P2-B）。
                controller.commitFinishEvent(library.finishedStateChangeDate(for: book.id))
            }
        }
        .onDisappear {
            stopReadingSession()
            controller.persistFinal()
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .active:
                startReadingSession()
            case .inactive:
                // IOS-P1-08：通知中心下拉、来电、多任务切换都会先进 `.inactive`。
                // 旧实现只在 `.background` 停表，从 inactive 直接回 active 时这段
                // 「没在看书」的时间会被算进阅读时长，长期把阅读统计虚高。
                // 这里在 inactive 就结账并落盘，回 active 再重新起表。
                stopReadingSession()
                controller.persistFinal()
            case .background:
                stopReadingSession()
                controller.persistFinal()
            default:
                break
            }
        }
        .alert(
            "删除这处划线？",
            isPresented: Binding(
                get: { controller.pendingDeletion != nil },
                set: { if !$0 { controller.cancelDeletion() } }
            ),
            presenting: controller.pendingDeletion
        ) { _ in
            Button("删除", role: .destructive) { controller.confirmDeletion() }
            Button("取消", role: .cancel) { controller.cancelDeletion() }
        } message: { mark in
            Text(mark.type == .highlight
                 ? "高亮删除后无法恢复；已同步到服务器的记录也会同步删除。"
                 : "手划删除后无法恢复；已同步到服务器的记录也会同步删除。")
        }
        .alert("跳转到页面", isPresented: $showJumpPrompt) {
            TextField("页码", text: $jumpPageText)
                .keyboardType(.numberPad)
            Button("跳转") { commitJump() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("输入 1 到 \(max(controller.pageCount, 1)) 之间的页码。")
        }
        .sheet(isPresented: $showOutline) {
            PDFOutlineSheet(items: controller.outline) { index in
                showOutline = false
                controller.go(toPage: index, userInitiated: true)
            }
        }
    }

    // MARK: - Top bar（预览式：返回 / 标题 / 标注工具组）

    private var topBar: some View {
        HStack(spacing: 8) {
            glassToolButton("chevron.left", label: "返回", active: false) {
                dismiss()
            }

            titleCluster
                .padding(.horizontal, 6)

            HStack(spacing: 6) {
                // 三个工具语义互斥：文字划线 / 自由划线 / 橡皮。
                glassToolButton(
                    "highlighter",
                    label: "文字划线",
                    hint: "选中文字后点高亮；再点一次退出",
                    active: controller.tool == .text
                ) {
                    selectTool(.text)
                }
                glassToolButton(
                    "pencil.tip",
                    label: "自由划线",
                    hint: "在页面上任意手写；再点一次退出",
                    active: controller.tool == .ink
                ) {
                    selectTool(.ink)
                }
                glassToolButton(
                    "eraser",
                    label: "橡皮",
                    hint: "点按划线删除，删除前会确认；再点一次退出",
                    active: controller.tool == .erase
                ) {
                    selectTool(.erase)
                }
                moreMenu
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 54)
    }

    private var titleCluster: some View {
        VStack(spacing: 1) {
            Text(book.title)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.middle)
            if controller.loadState == .ready {
                Text("\(controller.displayPageIndex + 1) / \(max(controller.pageCount, 1))")
                    .font(.system(size: 11, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
    }

    private var moreMenu: some View {
        Menu {
            Picker("阅读模式", selection: Binding(
                get: { controller.mode },
                set: { controller.setMode($0) }
            )) {
                ForEach(PDFReadingMode.allCases) { mode in
                    Label(mode.title, systemImage: mode.icon).tag(mode)
                }
            }

            Divider()

            Button {
                presentJumpPrompt()
            } label: {
                Label("跳转到页面…", systemImage: "number")
            }

            if !controller.outline.isEmpty {
                Button {
                    showOutline = true
                } label: {
                    Label("目录", systemImage: "list.bullet.indent")
                }
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.primary)
                .frame(width: 40, height: 40)
                .modifier(OfficialGlassCircle())
                // 命中区必须写在玻璃之后：整块玻璃圆都要可点。
                .glassHitArea(.circle)
        }
        .accessibilityLabel("更多")
    }

    /// 顶栏玻璃圆钮。选中态用强调色 tint + 浅浅的强调色底，仍然是
    /// OfficialGlass* 的玻璃，不叠自建高光 / 描边。
    private func glassToolButton(
        _ systemName: String,
        label: String,
        hint: String? = nil,
        active: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(active ? BooksTheme.accent : Color.primary)
                .frame(width: 40, height: 40)
                .background(
                    active ? BooksTheme.accent.opacity(0.16) : Color.clear,
                    in: Circle()
                )
                .modifier(OfficialGlassCircle())
                .glassHitArea(.circle)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityHint(hint ?? "")
        .accessibilityAddTraits(active ? .isSelected : AccessibilityTraits())
    }

    // MARK: - Stage

    @ViewBuilder
    private var stage: some View {
        switch controller.loadState {
        case .ready:
            PDFKitStage(controller: controller)
                // 沉浸时去掉外留白：页面铺满整屏，不被顶栏 / 底栏遮挡。
                .padding(.horizontal, controller.isChromeHidden ? 0 : 10)
                .padding(.vertical, controller.isChromeHidden ? 0 : 6)
                .ignoresSafeArea(edges: controller.isChromeHidden ? .all : [])
                // 单页模式：白页居中，四周露底色，页下轻阴影（连续模式由
                // PDFKit 的 pageShadowsEnabled 画页影，不重复叠）。
                .shadow(
                    color: controller.mode == .singlePage
                        ? Color.black.opacity(0.16) : Color.clear,
                    radius: 8, x: 0, y: 3
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .loading:
            VStack(spacing: 12) {
                ProgressView()
                Text("正在打开 PDF…")
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .failed(let message):
            VStack(spacing: 16) {
                Image(systemName: "doc.text.magnifyingglass")
                    .font(.system(size: 42))
                    .foregroundStyle(.tertiary)
                Text(message)
                    .font(.system(size: 15))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 28)
                Button("返回") { dismiss() }
                    .buttonStyle(.borderedProminent)
                    .tint(BooksTheme.accent)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: - Bottom bar（页码 + 进度条）

    private var bottomBar: some View {
        HStack(spacing: 12) {
            Text("\(controller.displayPageIndex + 1) / \(max(controller.pageCount, 1))")
                .font(.system(size: 12, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(width: 76, alignment: .leading)
                .accessibilityLabel(
                    "第 \(controller.displayPageIndex + 1) 页，共 \(max(controller.pageCount, 1)) 页"
                )

            PDFPageProgressBar(
                pageIndex: controller.displayPageIndex,
                pageCount: controller.pageCount,
                onPreview: { controller.previewPage($0) },
                onCommit: { controller.go(toPage: $0, userInitiated: true) }
            )
        }
        .padding(.horizontal, 20)
        .padding(.top, 6)
        .padding(.bottom, 8)
    }

    // MARK: - Floating annotation tools

    @ViewBuilder
    private var floatingTools: some View {
        if controller.hasSelection {
            controlCapsule {
                colorDots { controller.colorHex = $0 }
                Divider().frame(height: 18)
                capsuleTextButton("高亮", systemImage: "highlighter") {
                    controller.highlightSelection()
                }
            }
        } else if controller.tool == .text {
            controlCapsule {
                Text("选中文字后点「高亮」")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                Divider().frame(height: 18)
                capsuleTextButton("完成") { controller.tool = .read }
            }
        } else if controller.tool == .ink {
            controlCapsule {
                colorDots { controller.colorHex = $0 }
                Divider().frame(height: 18)
                inkWidthPicker
            }
        } else if controller.tool == .erase {
            controlCapsule {
                Text("点按划线删除")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                Divider().frame(height: 18)
                capsuleTextButton("完成") { controller.tool = .read }
            }
        }
    }

    private func controlCapsule<Content: View>(
        @ViewBuilder content: () -> Content
    ) -> some View {
        HStack(spacing: 10) {
            content()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .modifier(OfficialGlassCapsule())
    }

    private func colorDots(onPick: @escaping (String) -> Void) -> some View {
        HStack(spacing: 6) {
            ForEach(PDFMarkPalette.hexes, id: \.self) { hex in
                let selected = controller.colorHex == hex
                Button {
                    onPick(hex)
                } label: {
                    Circle()
                        .fill(Color(pdfHex: hex))
                        .frame(width: 20, height: 20)
                        .overlay(
                            Circle().stroke(
                                selected ? BooksTheme.accent : Color.secondary.opacity(0.3),
                                lineWidth: selected ? 2 : 1
                            )
                        )
                        .frame(width: 26, height: 30)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(colorName(hex))划线")
                .accessibilityAddTraits(selected ? .isSelected : AccessibilityTraits())
            }
        }
    }

    private var inkWidthPicker: some View {
        HStack(spacing: 5) {
            ForEach(PDFMarkPalette.inkLineWidths.indices, id: \.self) { index in
                let width = PDFMarkPalette.inkLineWidths[index]
                let selected = abs(controller.inkLineWidth - width) < 0.0001
                let diameter = 5 + CGFloat(index) * 2.5
                Button {
                    controller.inkLineWidth = width
                } label: {
                    Circle()
                        .fill(selected ? BooksTheme.accent : Color.secondary.opacity(0.55))
                        .frame(width: diameter, height: diameter)
                        .frame(width: 24, height: 30)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(["细线", "标准线", "粗线"][min(index, 2)])
                .accessibilityAddTraits(selected ? .isSelected : AccessibilityTraits())
            }
        }
    }

    private func capsuleTextButton(
        _ title: String,
        systemImage: String? = nil,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if let systemImage {
                    Image(systemName: systemImage)
                }
                Text(title)
            }
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(BooksTheme.accent)
            .padding(.horizontal, 8)
            .frame(height: 30)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    private func colorName(_ hex: String) -> String {
        switch hex {
        case "#FFD54F": return "黄色"
        case "#A5D6A7": return "绿色"
        case "#90CAF9": return "蓝色"
        case "#F48FB1": return "粉色"
        default: return hex
        }
    }

    private func toastView(_ message: String) -> some View {
        Text(message)
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(.primary)
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .modifier(OfficialGlassCapsule())
            .padding(.bottom, 112)
            .transition(.opacity)
            .allowsHitTesting(false)
    }

    // MARK: - Actions

    private func selectTool(_ next: PDFReaderTool) {
        // 进入自由划线 / 橡皮前清掉文本选区；进入文字划线时保留选区
        // （用户可能已经选好文字，直接点「文字划线」就是为了高亮它）。
        if next == .ink || next == .erase {
            controller.clearSelection()
        }
        controller.toggleTool(next)
        guard controller.tool == next else { return }
        switch next {
        case .text:
            controller.showToast("文字划线：选中文字后点「高亮」；再点荧光笔退出")
        case .ink:
            controller.showToast("自由划线：单指画线，双指缩放；再点画笔退出")
        case .erase:
            controller.showToast("橡皮：点按划线删除（会先确认）；再点橡皮退出")
        case .read:
            break
        }
    }

    private func presentJumpPrompt() {
        jumpPageText = "\(controller.displayPageIndex + 1)"
        showJumpPrompt = true
    }

    private func commitJump() {
        let trimmed = jumpPageText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard controller.pageCount > 0, let page = Int(trimmed) else {
            controller.showToast("请输入有效页码")
            return
        }
        let clamped = min(max(page, 1), controller.pageCount)
        controller.go(toPage: clamped - 1, userInitiated: true)
    }

    // MARK: - Reading time

    private func startReadingSession() {
        guard readingStartedAt == nil else { return }
        readingStartedAt = Date()
    }

    private func stopReadingSession() {
        guard let started = readingStartedAt else { return }
        readingStartedAt = nil
        ReadingPlan.recordReading(seconds: Date().timeIntervalSince(started))
    }
}

// MARK: - Progress bar

/// 底部页码进度条：只用轨道自己的局部坐标 clamp 到 0…1，再换算页索引。
/// 不经过 EPUB 那套页面 / 版心几何换算，拖动不会出现「越拖越偏」。
private struct PDFPageProgressBar: View {
    let pageIndex: Int
    let pageCount: Int
    let onPreview: (Int) -> Void
    let onCommit: (Int) -> Void

    @State private var dragFraction: Double?

    var body: some View {
        GeometryReader { geometry in
            let width = max(geometry.size.width, 1)
            let baseFraction = pageCount <= 1
                ? 0
                : Double(pageIndex) / Double(pageCount - 1)
            let fraction = min(max(dragFraction ?? baseFraction, 0), 1)

            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.secondary.opacity(0.22))
                    .frame(height: 4)
                Capsule()
                    .fill(BooksTheme.accent)
                    .frame(width: max(4, width * CGFloat(fraction)), height: 4)
                Circle()
                    .fill(Color.white)
                    .frame(width: 13, height: 13)
                    .overlay(Circle().stroke(BooksTheme.accent, lineWidth: 1.5))
                    .shadow(color: .black.opacity(0.18), radius: 2, x: 0, y: 1)
                    .offset(x: min(max(width * CGFloat(fraction) - 6.5, 0), width - 13))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0, coordinateSpace: .local)
                    .onChanged { value in
                        let raw = Double(value.location.x / width)
                        let clamped = min(max(raw, 0), 1)
                        dragFraction = clamped
                        onPreview(PDFReaderProgress.pageIndex(fraction: clamped, pageCount: pageCount))
                    }
                    .onEnded { value in
                        let raw = Double(value.location.x / width)
                        let clamped = min(max(raw, 0), 1)
                        dragFraction = nil
                        onCommit(PDFReaderProgress.pageIndex(fraction: clamped, pageCount: pageCount))
                    }
            )
            .accessibilityElement()
            .accessibilityLabel("阅读进度")
            .accessibilityValue("第 \(pageIndex + 1) 页，共 \(pageCount) 页")
        }
        .frame(height: 24)
    }
}

// MARK: - Outline sheet

private struct PDFOutlineSheet: View {
    let items: [PDFOutlineItem]
    let onSelect: (Int) -> Void

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Group {
                if items.isEmpty {
                    ContentUnavailableView(
                        "没有目录",
                        systemImage: "list.bullet.indent",
                        description: Text("这份 PDF 没有内嵌目录，可以用「更多 → 跳转到页面」翻页。")
                    )
                } else {
                    List {
                        ForEach(items) { item in
                            PDFOutlineRow(item: item, onSelect: onSelect)
                        }
                    }
                    .listStyle(.plain)
                }
            }
            .navigationTitle("目录")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}

private struct PDFOutlineRow: View {
    let item: PDFOutlineItem
    let onSelect: (Int) -> Void

    @State private var isExpanded = false

    var body: some View {
        if item.children.isEmpty {
            Button {
                if let pageIndex = item.pageIndex {
                    onSelect(pageIndex)
                }
            } label: {
                row
            }
            .disabled(item.pageIndex == nil)
        } else {
            // IOS-P1-08：带子项的父节点原本只有 DisclosureGroup，label 的点击被用来
            // 展开/收起，章节本身「点不动」——用户点章节名没反应。拆成「点标题=跳转、
            // 点独立箭头=展开」，两个动作都保留。
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 4) {
                    Button {
                        if let pageIndex = item.pageIndex {
                            onSelect(pageIndex)
                        }
                    } label: {
                        row
                    }
                    .buttonStyle(.plain)
                    .disabled(item.pageIndex == nil)

                    Button {
                        withAnimation(.snappy(duration: 0.18)) { isExpanded.toggle() }
                    } label: {
                        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 28, height: 28)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(isExpanded ? "收起子目录" : "展开子目录")
                }
                if isExpanded {
                    ForEach(item.children) { child in
                        PDFOutlineRow(item: child, onSelect: onSelect)
                            .padding(.leading, 14)
                    }
                }
            }
        }
    }

    private var row: some View {
        HStack(spacing: 8) {
            Text(item.title)
                .foregroundStyle(
                    item.pageIndex == nil && item.children.isEmpty
                        ? Color.secondary : Color.primary
                )
                .lineLimit(1)
            Spacer(minLength: 4)
            if let pageIndex = item.pageIndex {
                Text("\(pageIndex + 1)")
                    .font(.system(size: 12))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
        }
        .contentShape(Rectangle())
    }
}

extension Color {
    /// `#RRGGBB`（与 PDFMarkPalette 同一口径）。
    init(pdfHex: String) {
        let ui = UIColor(pdfHex: pdfHex) ?? .systemYellow
        self.init(uiColor: ui)
    }
}

#Preview {
    PDFReaderView(book: Book.samples[0])
        .environmentObject(LibraryStore.preview)
}
