//
//  PDFReaderView.swift
//
//  真正的 PDF 阅读器（PDFKit）：单页翻页 / 竖向连续两种模式，文本层选中高亮、
//  扫描件手划，划线存进 BookRecord.pdfMarks 并随服务器阅读记录跨端同步。
//  不再把 PDF 转成 EPUB 文本流重排。
//

import SwiftUI

struct PDFReaderView: View {
    let book: Book

    @EnvironmentObject private var library: LibraryStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase

    @StateObject private var controller: PDFReaderController
    @State private var readingStartedAt: Date?

    init(book: Book) {
        self.book = book
        _controller = StateObject(wrappedValue: PDFReaderController(book: book))
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            Color(uiColor: .systemBackground).ignoresSafeArea()

            VStack(spacing: 0) {
                topBar
                stage
                if controller.loadState == .ready {
                    bottomBar
                }
            }

            if let toast = controller.toast {
                Text(toast)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(.regularMaterial, in: Capsule())
                    .padding(.bottom, 140)
                    .transition(.opacity)
                    .allowsHitTesting(false)
            }
        }
        .task {
            await controller.load()
        }
        .onAppear {
            startReadingSession()
            controller.onPageChangedByUser = { index, count in
                guard count > 0 else { return }
                library.markOpened(
                    book,
                    progress: Double(index + 1) / Double(count)
                )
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
    }

    // MARK: - Top bar

    private var topBar: some View {
        HStack(spacing: 10) {
            Button {
                dismiss()
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 17, weight: .semibold))
                    .frame(width: 40, height: 40)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("返回")

            VStack(alignment: .leading, spacing: 1) {
                Text(book.title)
                    .font(.system(size: 16, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(controller.mode.title)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 6)

            if controller.loadState == .ready {
                Text("\(controller.displayPageIndex + 1) / \(max(controller.pageCount, 1))")
                    .font(.system(size: 13, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("第 \(controller.displayPageIndex + 1) 页，共 \(controller.pageCount) 页")

                Button {
                    controller.toggleMode()
                } label: {
                    Image(systemName: controller.mode.icon)
                        .font(.system(size: 15, weight: .semibold))
                        .frame(width: 38, height: 38)
                        .background(BooksTheme.circleButtonFill, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(controller.mode == .singlePage ? "切换为竖向连续滚动" : "切换为单页翻页")
            }
        }
        .padding(.horizontal, 10)
        .frame(minHeight: 52)
        .background(.ultraThinMaterial)
    }

    // MARK: - Stage

    @ViewBuilder
    private var stage: some View {
        switch controller.loadState {
        case .ready:
            PDFKitStage(controller: controller)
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

    // MARK: - Bottom bar

    private var bottomBar: some View {
        VStack(spacing: 8) {
            if controller.hasSelection {
                Button {
                    controller.highlightSelection()
                } label: {
                    Label("高亮选中文字", systemImage: "highlighter")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 16)
                        .frame(height: 36)
                        .background(BooksTheme.accent, in: Capsule())
                }
                .buttonStyle(.plain)
                .transition(.opacity)
                .accessibilityHint("给 PDF 文本层中选中的文字加上黄色高亮")
            }

            HStack(spacing: 10) {
                toolButtons
                Divider().frame(height: 18)
                colorSwatches
                Spacer(minLength: 4)
                Text("第 \(controller.displayPageIndex + 1) 页 · 共 \(max(controller.pageCount, 1)) 页")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }

            PDFPageProgressBar(
                pageIndex: controller.displayPageIndex,
                pageCount: controller.pageCount,
                onPreview: { controller.previewPage($0) },
                onCommit: { controller.go(toPage: $0, userInitiated: true) }
            )
        }
        .padding(.horizontal, 14)
        .padding(.top, 8)
        .padding(.bottom, 4)
        .background(.ultraThinMaterial)
    }

    private var toolButtons: some View {
        HStack(spacing: 4) {
            ForEach(PDFReaderTool.allCases) { tool in
                Button {
                    controller.tool = tool
                } label: {
                    Image(systemName: tool.icon)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(controller.tool == tool ? BooksTheme.accent : Color.secondary)
                        .frame(width: 32, height: 30)
                        .background(
                            controller.tool == tool ? BooksTheme.circleButtonFill : Color.clear,
                            in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                        )
                }
                .buttonStyle(.plain)
                .accessibilityLabel(tool.title)
                .accessibilityHint(toolAccessibilityHint(tool))
            }
        }
    }

    private func toolAccessibilityHint(_ tool: PDFReaderTool) -> String {
        switch tool {
        case .read: return "滚动页面、选中文字；选中后出现高亮按钮"
        case .ink: return "在扫描件上用手指直接画线"
        case .erase: return "点按已有划线删除"
        }
    }

    private var colorSwatches: some View {
        HStack(spacing: 6) {
            ForEach(PDFMarkPalette.hexes, id: \.self) { hex in
                Button {
                    controller.colorHex = hex
                } label: {
                    Circle()
                        .fill(Color(pdfHex: hex))
                        .frame(width: 20, height: 20)
                        .overlay(
                            Circle().stroke(
                                controller.colorHex == hex ? BooksTheme.accent : Color.secondary.opacity(0.35),
                                lineWidth: controller.colorHex == hex ? 2 : 1
                            )
                        )
                        .frame(width: 26, height: 26)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("划线颜色 \(hex)")
            }
        }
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
                    .frame(height: 3)
                Capsule()
                    .fill(BooksTheme.accent)
                    .frame(width: max(4, width * CGFloat(fraction)), height: 3)
                Circle()
                    .fill(Color(uiColor: .systemBackground))
                    .frame(width: 13, height: 13)
                    .overlay(Circle().stroke(BooksTheme.accent, lineWidth: 1.5))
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
