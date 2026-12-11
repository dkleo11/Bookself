import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// 「自订主题」面板，复刻 Apple 图书 (IMG_5306 / IMG_5307 / IMG_8931 / IMG_8932)：
/// 大小预览 + 字号滑块、文字（字体 / 粗体 / 辅助使用与布局选项）、
/// 行距 / 字符间距 / 字距 / 页边、直栏 / 文字对齐，底部红色重设按钮。
///
/// 外层由 ReaderView 的 customThemeOverlay 提供 scrim 与四周留白，
/// 这里只负责卡片本体（圆角 material 卡片 + 可滚动内容）。
///
/// 自订主题新增的持久化 key（全部用 @AppStorage）：
/// - "bookself.reader.customFont"      String：system / songti / pingfang / yuanti / `imported:<family>`
/// - "bookself.reader.customColumns"   String：automatic / single / double
/// - "bookself.reader.customAlignment" String：left / justified
/// - "bookself.reader.autoWrapLines"   Int 0/1：自动换行
/// - "bookself.reader.allowJustify"    Int 0/1：允许两端对齐
/// - "bookself.reader.showPageMarginGuides" Int 0/1：显示页边参考线
/// - "bookself.reader.accessibilityOptionsExpanded" Int 0/1：选项组展开记忆（仅本页 UI）
///
/// 其中 customFont / customColumns / customAlignment 以及三个布局开关目前只驱动
/// 本页预览，ReaderView 与 SelectableReaderText 尚未读取；父代理接线用的 key
/// 已写在对应属性注释里。
struct ReaderCustomThemeView: View {
    let previewText: String
    @Binding var fontFamily: String
    let themeUsesBold: Bool
    @Binding var fontSize: CGFloat
    @Binding var lineMultiplier: CGFloat
    @Binding var characterSpacing: CGFloat
    @Binding var pageMargin: CGFloat
    @Binding var isBold: Bool
    @Binding var kerning: CGFloat

    var onApply: () -> Void
    var onClose: () -> Void
    var onReset: () -> Void

    @Environment(\.horizontalSizeClass) private var sizeClass

    // MARK: - 新增的持久化自订项目

    /// 直栏：automatic / single / double。
    /// 父代理接线 key：`bookself.reader.customColumns`
    @AppStorage("bookself.reader.customColumns")
    private var customColumnsRaw = ReaderColumnOption.automatic.rawValue

    /// 文字对齐：left / justified。
    /// 父代理接线 key：`bookself.reader.customAlignment`
    @AppStorage("bookself.reader.customAlignment")
    private var customAlignmentRaw = ReaderCustomTextAlignment.left.rawValue

    /// 自动换行（1 = 开，0 = 关）。父代理接线 key：`bookself.reader.autoWrapLines`
    @AppStorage("bookself.reader.autoWrapLines")
    private var autoWrapLinesValue = 1

    /// 允许两端对齐（1 = 开，0 = 关）。父代理接线 key：`bookself.reader.allowJustify`
    @AppStorage("bookself.reader.allowJustify")
    private var allowJustifyValue = 1

    /// 显示页边参考线（1 = 开，0 = 关）。父代理接线 key：`bookself.reader.showPageMarginGuides`
    @AppStorage("bookself.reader.showPageMarginGuides")
    private var showPageMarginGuidesValue = 0

    /// 辅助使用与布局选项展开状态（1 = 展开，0 = 收起）。
    /// 仅本页 UI 记忆，阅读页无需接线。
    @AppStorage("bookself.reader.accessibilityOptionsExpanded")
    private var accessibilityOptionsExpandedValue = 0

    /// 本机字体目录的版本号：导入 / 删除字体后自增，阅读器据此重排（阅读页也读这个 key）。
    @AppStorage(ReaderFontLibrary.revisionKey)
    private var fontRevision = 0

    /// 本机已导入的字体清单（导入 / 删除后刷新）。
    @State private var installedFonts: [ReaderFontLibrary.InstalledFont] = []
    /// 用户自己导入的任意字体（以通用「导入字体」命名，不写死商业字体名）。
    @State private var importedOptions: [ReaderFontOption] = []
    @State private var importCandidate: ReaderFontOption?
    /// 用户点了「选择字体文件」后真正要导入到的固定槽位。alert 关闭时
    /// `importCandidate` 会被清空，所以必须单独记住它，否则指定槽位的校验会被当成通用导入。
    @State private var pendingImportOption: ReaderFontOption?
    @State private var removeCandidate: ReaderFontOption?
    @State private var showFileImporter = false
    @State private var importing = false
    @State private var fontStatusNote: String?

    /// 导入 / 删除结果回传阅读页（用阅读页统一的 toast 提示，不在这里另造一套弹层）。
    var onFontMessage: (String) -> Void = { _ in }

    private var isRegular: Bool { sizeClass == .regular }
    private var cardCorner: CGFloat { isRegular ? 40 : 32 }
    private var cardMaxHeight: CGFloat { isRegular ? 620 : 650 }

    private var selectedFont: ReaderFontOption {
        ReaderFontLibrary.shared.option(id: fontFamily) ?? ReaderFontCatalog.options[0]
    }

    private var selectedFontResolution: ReaderFontLibrary.Resolution {
        ReaderFontLibrary.shared.resolve(
            familyKey: fontFamily,
            bold: isBold || themeUsesBold,
            size: Self.clamp(fontSize, 14...32)
        )
    }

    private func isInstalled(_ option: ReaderFontOption) -> Bool {
        installedFonts.contains { $0.optionId == option.id }
    }

    private func installedFaceName(_ option: ReaderFontOption) -> String? {
        installedFonts.first { $0.optionId == option.id }?.info.displayName
    }

    private var selectedColumns: ReaderColumnOption {
        ReaderColumnOption(rawValue: customColumnsRaw) ?? .automatic
    }

    private var selectedAlignment: ReaderCustomTextAlignment {
        ReaderCustomTextAlignment(rawValue: customAlignmentRaw) ?? .left
    }

    private var autoWrapLines: Bool {
        autoWrapLinesValue != 0
    }

    private var allowJustify: Bool {
        allowJustifyValue != 0
    }

    private var showPageMarginGuides: Bool {
        showPageMarginGuidesValue != 0
    }

    private var accessibilityExpanded: Bool {
        accessibilityOptionsExpandedValue != 0
    }

    private var autoWrapLinesBinding: Binding<Bool> {
        Binding(
            get: { autoWrapLinesValue != 0 },
            set: { autoWrapLinesValue = $0 ? 1 : 0 }
        )
    }

    private var allowJustifyBinding: Binding<Bool> {
        Binding(
            get: { allowJustifyValue != 0 },
            set: { allowJustifyValue = $0 ? 1 : 0 }
        )
    }

    private var showPageMarginGuidesBinding: Binding<Bool> {
        Binding(
            get: { showPageMarginGuidesValue != 0 },
            set: { showPageMarginGuidesValue = $0 ? 1 : 0 }
        )
    }



    var body: some View {
        VStack(spacing: 0) {
            header
                .padding(.bottom, 16)

            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 18) {
                    sizeSection
                    textSection
                    spacingSection
                    columnsSection
                    resetButton
                }
                .padding(.bottom, 2)
            }
        }
        .padding(20)
        .frame(maxWidth: 1000, maxHeight: cardMaxHeight)
        .modifier(OfficialGlassPanel(cornerRadius: cardCorner))
        .onAppear {
            normalizeStoredValues()
            normalizeFontSelection()
            refreshInstalledFonts()
        }
        .onChange(of: fontRevision) { _, _ in
            refreshInstalledFonts()
        }
    }

    // MARK: - 数值安全

    /// @AppStorage 里的值可能来自旧版本或手改的 plist：`Int(Double)` 碰到 NaN/∞
    /// 会直接 trap，越界值还会让 Slider 卡在范围外拖不动。显示与回写都先夹到
    /// 控件自己的合法区间。
    private static func clamp(_ value: CGFloat, _ range: ClosedRange<CGFloat>) -> CGFloat {
        guard value.isFinite else { return range.lowerBound }
        return min(max(value, range.lowerBound), range.upperBound)
    }

    private func normalizeStoredValues() {
        let size = Self.clamp(fontSize, 14...32)
        let line = Self.clamp(lineMultiplier, 1...3)
        let spacing = Self.clamp(characterSpacing, 0...10)
        let kern = Self.clamp(kerning, 0...5)
        let margin = Self.clamp(pageMargin, 0...0.10)
        if size != fontSize { fontSize = size }
        if line != lineMultiplier { lineMultiplier = line }
        if spacing != characterSpacing { characterSpacing = spacing }
        if kern != kerning { kerning = kern }
        if margin != pageMargin { pageMargin = margin }
    }

    /// 旧存值（Android 别名 / 已下线的固定槽位）→ 当前可用字体。
    /// 只改字体 id；字号 / 行距 / 字距等偏好原样保留。
    private func normalizeFontSelection() {
        let normalized = ReaderFontLibrary.shared.normalizeSelection(fontFamily)
        if normalized != fontFamily { fontFamily = normalized }
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 12) {
            circleButton("xmark", pointSize: 13, label: "关闭", action: onClose)

            Spacer(minLength: 0)

            Text("自订主题")
                .font(.system(size: 18, weight: .bold))
                .lineLimit(1)

            Spacer(minLength: 0)

            circleButton("checkmark", pointSize: 15, label: "套用", action: onApply)
        }
    }

    private func circleButton(
        _ symbol: String,
        pointSize: CGFloat,
        label: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: pointSize, weight: .semibold))
                .foregroundStyle(.primary)
                .frame(width: 40, height: 40)
                .background(.quaternary, in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    // MARK: - 大小 + 预览

    private var sizeSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionTitle("大小", value: "\(Int(Self.clamp(fontSize, 14...32)))")

            previewSample

            HStack(spacing: 12) {
                Button {
                    fontSize = max(14, fontSize - 1)
                } label: {
                    Text("A")
                        .font(.system(size: 13, weight: .medium))
                        .frame(width: 34, height: 34)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.primary)
                .accessibilityLabel("缩小字号")

                Slider(value: $fontSize, in: 14...32, step: 1)
                    .tint(.primary)

                Button {
                    fontSize = min(32, fontSize + 1)
                } label: {
                    Text("A")
                        .font(.system(size: 22, weight: .medium))
                        .frame(width: 34, height: 34)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.primary)
                .accessibilityLabel("放大字号")
            }
        }
    }

    /// 用当前字体 / 字号 / 行距 / 字符间距 / 字距 / 粗体 / 对齐 / 直栏实时渲染的示例文字。
    /// 用 UILabel 承载 attributed string，才能拿到 SwiftUI Text 没有的 `.justified`
    /// 两端对齐，并直接使用 UIFont（不可用时自动回退系统字体）。
    @State private var previewWidth: CGFloat = 0

    private var previewSample: some View {
        let inset = 14 + Self.clamp(pageMargin, 0...0.10) * previewWidth
        let lineLimit = autoWrapLines ? 3 : 1

        return Group {
            if usesTwoColumns {
                let split = previewText.index(previewText.startIndex, offsetBy: previewText.count / 2)
                HStack(alignment: .top, spacing: 18) {
                    previewColumn(text: String(previewText[..<split]), lineLimit: lineLimit)
                    previewColumn(text: String(previewText[split...]), lineLimit: lineLimit)
                }
            } else {
                previewColumn(text: previewText, lineLimit: lineLimit)
            }
        }
        .padding(.vertical, 14)
        .padding(.horizontal, inset)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { previewWidth = $0 }
        .overlay {
            if showPageMarginGuides {
                GeometryReader { proxy in
                    let guideHeight = max(proxy.size.height - 28, 0)
                    HStack(spacing: 0) {
                        marginGuide(height: guideHeight)
                        Spacer(minLength: 0)
                        marginGuide(height: guideHeight)
                    }
                    .padding(.horizontal, inset)
                    .padding(.vertical, 14)
                }
                .allowsHitTesting(false)
            }
        }
    }

    private func previewColumn(text: String, lineLimit: Int) -> some View {
        AttributedPreviewLabel(
            text: text,
            font: BookPaginator.font(.init(
                fontSize: Self.clamp(fontSize, 14...32), lineSpacing: 0, tracking: 0, kerning: 0,
                bold: isBold || themeUsesBold, fontFamily: fontFamily, justified: false
            )),
            lineSpacing: max(Self.clamp(fontSize, 14...32) * (Self.clamp(lineMultiplier, 1...3) - 1), 0),
            tracking: Self.clamp(characterSpacing, 0...10),
            kerning: Self.clamp(kerning, 0...5),
            alignment: previewAlignment,
            lineLimit: lineLimit,
            lineBreakMode: .byTruncatingTail
        )
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// 宽屏（iPad / regular size class）才把预览排成双栏；iPhone 只更新标签与保存值。
    private var usesTwoColumns: Bool {
        switch selectedColumns {
        case .automatic, .double:
            return isRegular
        case .single:
            return false
        }
    }

    private var previewAlignment: NSTextAlignment {
        if selectedAlignment == .justified, allowJustify {
            return .justified
        }
        return .left
    }

    private func marginGuide(height: CGFloat) -> some View {
        Path { path in
            path.move(to: CGPoint(x: 0.5, y: 0))
            path.addLine(to: CGPoint(x: 0.5, y: height))
        }
        .stroke(
            Color.secondary.opacity(0.45),
            style: StrokeStyle(lineWidth: 1, dash: [5, 4])
        )
        .frame(width: 1, height: height)
    }

    // MARK: - 文字

    private var textSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionTitle("文字")

            groupedCard {
                fontRow

                rowDivider

                settingRow {
                    Image(systemName: "bold")
                        .font(.system(size: 14))
                        .frame(width: 20, alignment: .leading)
                    Text("粗体文字")
                    Spacer(minLength: 8)
                    Toggle("", isOn: $isBold)
                        .labelsHidden()
                        .tint(.green)
                        .accessibilityLabel("粗体文字")
                }

                rowDivider

                accessibilityHeaderRow

                if accessibilityExpanded {
                    rowDivider

                    layoutToggleRow(
                        title: "自动换行",
                        icon: "arrow.turn.down.right",
                        isOn: autoWrapLinesBinding
                    )

                    rowDivider

                    layoutToggleRow(
                        title: "允许两端对齐",
                        icon: "text.justify",
                        isOn: allowJustifyBinding
                    )

                    rowDivider

                    layoutToggleRow(
                        title: "显示页边参考线",
                        icon: "ruler",
                        isOn: showPageMarginGuidesBinding
                    )
                }
            }
        }
    }

    private var fontRow: some View {
        VStack(spacing: 0) {
            menuRow(icon: "textformat", title: "字体", value: fontRowValue) {
                ForEach(ReaderFontCatalog.options) { option in
                    if option.supportsImport {
                        if isInstalled(option) {
                            menuChoice("\(option.label)（已导入：\(installedFaceName(option) ?? "本机文件")）",
                                       isSelected: selectedFont.id == option.id) {
                                select(option)
                            }
                            Button(role: .destructive) {
                                removeCandidate = option
                            } label: {
                                Label("删除已导入的\(option.label)", systemImage: "trash")
                            }
                        } else {
                            Button {
                                importCandidate = option
                            } label: {
                                Label("导入\(option.label)字体文件…", systemImage: "square.and.arrow.down")
                            }
                        }
                    } else {
                        menuChoice(option.menuLabel,
                                   isSelected: selectedFont.id == option.id,
                                   enabled: fontIsAvailable(option)) {
                            select(option)
                        }
                    }
                }

                // 用户自己导入的字体：统一用通用「导入字体」命名（多个时带序号），
                // 不写死任何一个商业字体名。
                if !importedOptions.isEmpty {
                    Divider()
                    ForEach(importedOptions) { option in
                        menuChoice(option.menuLabel,
                                   isSelected: selectedFont.id == option.id) {
                            select(option)
                        }
                        Button(role: .destructive) {
                            removeCandidate = option
                        } label: {
                            Label("删除已导入的\(option.label)", systemImage: "trash")
                        }
                    }
                }

                Divider()
                Button {
                    importCandidate = nil
                    pendingImportOption = nil
                    DispatchQueue.main.async { showFileImporter = true }
                } label: {
                    Label("导入字体文件…", systemImage: "square.and.arrow.down")
                }
            }

            rowDivider

            fontStatusRow
        }
        .alert(
            "导入\(importCandidate?.label ?? "字体")",
            isPresented: Binding(
                get: { importCandidate != nil },
                set: { if !$0 { importCandidate = nil } }
            ),
            presenting: importCandidate
        ) { option in
            Button("选择字体文件") {
                pendingImportOption = option
                DispatchQueue.main.async { showFileImporter = true }
            }
            Button("取消", role: .cancel) {}
        } message: { option in
            Text(importExplanation(for: option))
        }
        .alert(
            "删除\(removeCandidate?.label ?? "字体")？",
            isPresented: Binding(
                get: { removeCandidate != nil },
                set: { if !$0 { removeCandidate = nil } }
            ),
            presenting: removeCandidate
        ) { option in
            Button("删除并从本机移除", role: .destructive) { deleteImported(option) }
            Button("取消", role: .cancel) {}
        } message: { option in
            Text("只会删除你导入到本机的那份字体文件，之后正文改用系统字体；\(option.label) 的授权文件可以再次导入。")
        }
        .fileImporter(
            isPresented: $showFileImporter,
            allowedContentTypes: Self.acceptedFontTypes,
            allowsMultipleSelection: false
        ) { result in
            handleImportResult(result)
        }
    }

    private var fontRowValue: String {
        if selectedFont.supportsImport, !isInstalled(selectedFont) {
            return "未导入（系统字体）"
        }
        return selectedFont.label
    }

    private func fontIsAvailable(_ option: ReaderFontOption) -> Bool {
        ReaderFontLibrary.shared.isAvailable(familyKey: option.id)
    }

    private func select(_ option: ReaderFontOption) {
        guard option.supportsImport ? isInstalled(option) : fontIsAvailable(option) else { return }
        fontFamily = option.id
        fontStatusNote = nil
        UISelectionFeedbackGenerator().selectionChanged()
    }

    /// 字体来源必须看得见：内置 / 已导入 / 系统族 / 缺文件回退。缺文件时给导入入口。
    private var fontStatusRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(statusText)
                    .font(.system(size: 12))
                    .foregroundStyle(selectedFontResolution.isFallback ? Color.red : Color.secondary)
                    .lineLimit(2)
                    .minimumScaleFactor(0.85)

                Spacer(minLength: 4)

                if selectedFont.supportsImport, !isInstalled(selectedFont), !importing {
                    Button("导入文件") { importCandidate = selectedFont }
                        .font(.system(size: 12, weight: .semibold))
                        .buttonStyle(.plain)
                        .foregroundStyle(.primary)
                }
                if importing {
                    ProgressView().controlSize(.mini)
                }
            }

            if let fontStatusNote {
                Text(fontStatusNote)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .accessibilityElement(children: .combine)
    }

    private var statusText: String {
        let resolution = selectedFontResolution
        if let reason = resolution.fallbackReason {
            return "当前实际使用：\(reason)"
        }
        if selectedFont.supportsImport, isInstalled(selectedFont) {
            return "当前实际使用：\(resolution.faceName) · 本机导入文件"
        }
        return "当前实际使用：\(resolution.faceName)（\(resolution.source.label)）"
    }

    private func importExplanation(for option: ReaderFontOption) -> String {
        var text = "\(option.label) 是商业授权字体，不随 App 分发。请选择你自己已获书面授权的字体文件（支持同家族合法字重）。导入时会读取文件里的真实字体名核对，名字或型号对不上会被拒绝。"
        if let installed = installedFaceName(option) {
            text += "\n已导入：\(installed)"
        }
        return text
    }

    private func handleImportResult(_ result: Result<[URL], Error>) {
        let catalogOption = pendingImportOption
        pendingImportOption = nil
        switch result {
        case .failure(let error):
            importCandidate = nil
            let message = "选择字体文件失败：\(error.localizedDescription)"
            fontStatusNote = message
            onFontMessage(message)
        case .success(let urls):
            guard let url = urls.first else {
                importCandidate = nil
                return
            }
            importCandidate = nil
            importing = true
            Task {
                let outcome: Result<ReaderFontLibrary.InstalledFont, Error>
                do {
                    let face = try await Task.detached(priority: .userInitiated) {
                        if let catalogOption {
                            return try ReaderFontLibrary.shared.importFont(
                                from: url, optionId: catalogOption.id
                            )
                        }
                        return try ReaderFontLibrary.shared.importFont(from: url)
                    }.value
                    outcome = .success(face)
                } catch {
                    outcome = .failure(error)
                }
                await MainActor.run {
                    importing = false
                    switch outcome {
                    case .success(let face):
                        fontFamily = face.optionId
                        fontStatusNote = "已导入：\(face.info.displayName)（\(face.fileName)）"
                        refreshInstalledFonts()
                        UISelectionFeedbackGenerator().selectionChanged()
                        if let catalogOption {
                            onFontMessage("已导入\(catalogOption.label)（\(face.info.displayName)）")
                        } else {
                            onFontMessage("已导入\(face.info.displayName)")
                        }
                    case .failure(let error):
                        fontStatusNote = error.localizedDescription
                        refreshInstalledFonts()
                        onFontMessage(error.localizedDescription)
                    }
                }
            }
        }
    }

    private func deleteImported(_ option: ReaderFontOption) {
        removeCandidate = nil
        let removed = ReaderFontLibrary.shared.removeImported(optionId: option.id)
        guard !removed.isEmpty else { return }
        if fontFamily == option.id || ReaderFontCatalog.normalize(id: fontFamily) == option.id {
            fontFamily = ReaderFontCatalog.systemId
        }
        fontStatusNote = "已删除\(option.label)，正文已回退系统字体"
        refreshInstalledFonts()
        onFontMessage("已删除\(option.label)，已回退系统字体")
    }

    private func refreshInstalledFonts() {
        installedFonts = ReaderFontLibrary.shared.installedFonts()
        importedOptions = ReaderFontLibrary.shared.importedFontOptions()
    }

    /// 文件选择器按 UTI 过滤；支持范围与服务层的格式校验共用同一份定义。
    private static let acceptedFontTypes: [UTType] = {
        var types: [UTType] = [.font]
        for ext in ReaderFontLibrary.supportedExtensions {
            if let type = UTType(filenameExtension: ext), !types.contains(type) {
                types.append(type)
            }
        }
        return types
    }()

    private var accessibilityHeaderRow: some View {
        Button {
            withAnimation(.easeInOut(duration: 0.18)) {
                accessibilityOptionsExpandedValue = accessibilityExpanded ? 0 : 1
            }
        } label: {
            settingRow {
                Image(systemName: "accessibility")
                    .font(.system(size: 14))
                    .frame(width: 20, alignment: .leading)
                Text("辅助使用与布局选项")
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                Spacer(minLength: 8)
                Image(systemName: "chevron.down")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.tertiary)
                    .rotationEffect(.degrees(accessibilityExpanded ? 180 : 0))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("辅助使用与布局选项")
        .accessibilityValue(accessibilityExpanded ? "已展开" : "已收起")
    }

    private func layoutToggleRow(
        title: String,
        icon: String,
        isOn: Binding<Bool>
    ) -> some View {
        settingRow {
            Image(systemName: icon)
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .frame(width: 18, alignment: .leading)
            Text(title)
                .font(.system(size: 14))
                .lineLimit(1)
                .minimumScaleFactor(0.85)
            Spacer(minLength: 8)
            Toggle("", isOn: isOn)
                .labelsHidden()
                .tint(.green)
                .accessibilityLabel(title)
        }
        .padding(.leading, 10)
    }

    // MARK: - 行距 / 字符间距 / 字距 / 页边

    private var spacingSection: some View {
        VStack(spacing: 0) {
            sliderRow(
                title: "行距",
                icon: "arrow.up.and.down.text.horizontal",
                value: String(format: "%.2f", Self.clamp(lineMultiplier, 1...3))
            ) {
                Slider(value: $lineMultiplier, in: 1.0...3.0)
                    .tint(.primary)
            }

            rowDivider

            sliderRow(
                title: "字符间距",
                icon: "text.word.spacing",
                value: "\(Int(Self.clamp(characterSpacing, 0...10)))%"
            ) {
                Slider(value: $characterSpacing, in: 0...10)
                    .tint(.primary)
            }

            rowDivider

            sliderRow(
                title: "字距",
                icon: "character.textbox",
                value: "\(Int(Self.clamp(kerning, 0...5)))%"
            ) {
                Slider(value: $kerning, in: 0...5)
                    .tint(.primary)
            }

            rowDivider

            sliderRow(
                title: "左右页边距",
                icon: "rectangle.inset.filled",
                value: "\(Int((Self.clamp(pageMargin, 0...0.10) * 100).rounded()))%"
            ) {
                Slider(value: $pageMargin, in: 0...0.10)
                    .tint(.primary)
            }
        }
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func sliderRow<Control: View>(
        title: String,
        icon: String,
        value: String,
        @ViewBuilder control: () -> Control
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.system(size: 13))
                .foregroundStyle(.secondary)

            HStack(spacing: 10) {
                Image(systemName: icon)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .frame(width: 18, alignment: .leading)

                control()

                Text(value)
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .frame(width: 40, alignment: .trailing)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    // MARK: - 直栏 / 文字对齐

    private var columnsSection: some View {
        groupedCard {
            menuRow(icon: nil, title: "直栏", value: selectedColumns.label) {
                ForEach(ReaderColumnOption.allCases) { option in
                    menuChoice(option.label, isSelected: selectedColumns == option) {
                        customColumnsRaw = option.rawValue
                    }
                }
            }

            rowDivider

            menuRow(icon: nil, title: "文字对齐", value: selectedAlignment.label) {
                ForEach(ReaderCustomTextAlignment.allCases) { option in
                    menuChoice(option.label, isSelected: selectedAlignment == option) {
                        customAlignmentRaw = option.rawValue
                    }
                }
            }
        }
    }

    // MARK: - 重设

    private var resetButton: some View {
        Button(action: resetAll) {
            Text("重设主题")
                .font(.system(size: 15))
                .foregroundStyle(.red)
                .frame(maxWidth: .infinity)
                .frame(height: 44)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    /// 现有绑定由 ReaderView 的 onReset 复原；本页新增的 key 在这里一起回到默认值。
    private func resetAll() {
        fontFamily = ReaderFontCatalog.systemId
        customColumnsRaw = ReaderColumnOption.automatic.rawValue
        customAlignmentRaw = ReaderCustomTextAlignment.left.rawValue
        autoWrapLinesValue = 1
        allowJustifyValue = 1
        showPageMarginGuidesValue = 0
        accessibilityOptionsExpandedValue = 0
        onReset()
    }

    // MARK: - Building blocks

    private func sectionTitle(_ text: String, value: String? = nil) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(text)
                .font(.system(size: 13))
                .foregroundStyle(.secondary)

            Spacer(minLength: 0)

            if let value {
                Text(value)
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
        }
    }

    private func groupedCard<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(spacing: 0) {
            content()
        }
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func settingRow<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        HStack(alignment: .center, spacing: 10) {
            content()
        }
        .font(.system(size: 15))
        .foregroundStyle(.primary)
        .frame(minHeight: 42)
        .padding(.horizontal, 12)
    }

    private func menuRow<MenuContent: View>(
        icon: String?,
        title: String,
        value: String,
        @ViewBuilder menuContent: () -> MenuContent
    ) -> some View {
        Menu {
            menuContent()
        } label: {
            HStack(spacing: 10) {
                if let icon {
                    Image(systemName: icon)
                        .font(.system(size: 14))
                        .frame(width: 20, alignment: .leading)
                }

                Text(title)

                Spacer(minLength: 8)

                Text(value)
                    .font(.system(size: 15))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            .font(.system(size: 15))
            .foregroundStyle(.primary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(minHeight: 42)
            .padding(.horizontal, 12)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .tint(.primary)
        .accessibilityLabel("\(title)，当前\(value)")
    }

    private func menuChoice(
        _ title: String,
        isSelected: Bool,
        enabled: Bool = true,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            if isSelected {
                Label(title, systemImage: "checkmark")
            } else {
                Text(title)
            }
        }
        .disabled(!enabled)
    }

    private var rowDivider: some View {
        Rectangle()
            .fill(Color.primary.opacity(0.08))
            .frame(height: 0.5)
            .padding(.horizontal, 12)
    }
}

// MARK: - 预览文字（UILabel + attributed string）

/// SwiftUI 的 Text 没有两端对齐，且无法直接指定 UIFont；用 UILabel 渲染
/// attributed string 可以同时得到正确的字体、字距、行距与 `.justified`。
/// sizeThatFits 让它在 ScrollView 里按可用宽度自行换行、高度自适应。
private struct AttributedPreviewLabel: UIViewRepresentable {
    let text: String
    let font: UIFont
    let lineSpacing: CGFloat
    let tracking: CGFloat
    let kerning: CGFloat
    let alignment: NSTextAlignment
    let lineLimit: Int
    let lineBreakMode: NSLineBreakMode

    func makeUIView(context: Context) -> UILabel {
        let label = UILabel()
        label.backgroundColor = .clear
        label.numberOfLines = lineLimit
        label.lineBreakMode = lineBreakMode
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return label
    }

    func updateUIView(_ label: UILabel, context: Context) {
        label.numberOfLines = lineLimit
        label.lineBreakMode = lineBreakMode

        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = alignment
        paragraph.lineBreakMode = lineBreakMode
        paragraph.lineSpacing = max(lineSpacing, 0)

        var attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: UIColor.label,
            .paragraphStyle: paragraph,
        ]

        let totalTracking = tracking + kerning
        if totalTracking != 0 {
            attributes[.kern] = totalTracking
        }

        label.attributedText = NSAttributedString(string: text, attributes: attributes)
        label.accessibilityLabel = text
    }

    func sizeThatFits(
        _ proposal: ProposedViewSize,
        uiView label: UILabel,
        context: Context
    ) -> CGSize? {
        guard let width = proposal.width, width.isFinite, width > 0 else {
            return nil
        }
        label.preferredMaxLayoutWidth = width
        let height = label.sizeThatFits(
            CGSize(width: width, height: .greatestFiniteMagnitude)
        ).height
        return CGSize(width: width, height: ceil(height))
    }
}

// MARK: - 直栏选项

private enum ReaderColumnOption: String, CaseIterable, Identifiable {
    case automatic
    case single
    case double

    var id: String { rawValue }

    var label: String {
        switch self {
        case .automatic: return "自动设定"
        case .single: return "单栏"
        case .double: return "双栏"
        }
    }
}

// MARK: - 文字对齐选项

private enum ReaderCustomTextAlignment: String, CaseIterable, Identifiable {
    case left
    case justified

    var id: String { rawValue }

    var label: String {
        switch self {
        case .left: return "左对齐"
        case .justified: return "两端对齐"
        }
    }
}
