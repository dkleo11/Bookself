//
//  SelectableReaderText.swift
//  Bookself
//
//  阅读页正文：用 UITextView 渲染（可选中），并自带一套 Apple 图书风格的
//  竖向玻璃菜单（重点标示 / 加入笔记 / 翻译 / 搜索 / 复制 / 共享…）。
//
//  对外 API 与父视图（ReaderView.pageText）保持完全不变。
//

import SwiftUI
import UIKit
import os
import Translation

// MARK: - 对外入口

/// 页内可点击的内部链接：页内 Range + 自定义 URL（bookself://open?page=N&anchor=O）。
struct ReaderPageLink: Equatable {
    let range: NSRange
    let url: URL
    /// 图标型 noteref：这 1 个字符在渲染时换成小图标（点击仍是这个 Range）。
    var isIcon: Bool = false
    /// 图标图片字节（EPUB 条目或 data URI 解出来的真实位图）。nil / 解码失败时回退箭头。
    var iconData: Data? = nil
    /// 装饰性链接：`<a>` 有 href 但目标不可解析（无跳转目标）。渲染成链接蓝，
    /// 但不挂 `.link` —— 点击无动作、不影响正文选字，也不会出现下划线。
    var isDecorative: Bool = false
}

/// 页内图片（含图注）：`offset` 是页文本里 U+FFFC 占位符的位置。
struct ReaderPageImage: Equatable {
    let offset: Int
    let data: Data
    let alt: String
    let caption: String
}

/// 图标型 noteref 的绘制单元：优先书中真实位图（与 Android 的 ImageSpan 同口径），
/// 取不到 / 解码失败时回退 SF Symbol 箭头。
///
/// 尺寸约定：高度不超字体行框（`ascender - descender`），宽度不超 1 个字（`pointSize`），
/// 等比缩放、垂直居中在行框里 → 分页器按纯文本算的行高与渲染时实际行高一致，不会挤行。
enum ReaderFootnoteIcon {
    enum Kind: Equatable { case bitmap, symbol }

    struct Sprite {
        let image: UIImage
        /// attachment 的 bounds（相对基线，负值在基线下方）。
        let bounds: CGRect
        let kind: Kind
    }

    static func sprite(for data: Data?, font: UIFont) -> Sprite {
        if let data, let bitmap = bitmapSprite(data: data, font: font) { return bitmap }
        return symbolSprite(font: font)
    }

    /// 回退：沿用原有小箭头的外观与位置（这一步不会改变行高）。
    static func symbolSprite(font: UIFont) -> Sprite {
        let symbol = UIImage(
            systemName: "arrow.up.right",
            withConfiguration: UIImage.SymbolConfiguration(
                pointSize: max(9, font.pointSize * 0.72), weight: .semibold
            )
        )?.withTintColor(.systemBlue, renderingMode: .alwaysOriginal) ?? UIImage()
        return Sprite(
            image: symbol,
            bounds: CGRect(
                x: 0, y: (font.capHeight - font.pointSize) / 2,
                width: font.pointSize, height: font.pointSize
            ),
            kind: .symbol
        )
    }

    /// 真实位图：按书里图标的宽高比缩放，装进「1 个字宽 × 一行高」的框里。
    /// 解不出来（字节坏了 / 不是图片）返回 nil，由调用方回退箭头。
    static func bitmapSprite(data: Data, font: UIFont) -> Sprite? {
        guard let image = UIImage(data: data), image.size.width > 0, image.size.height > 0 else {
            return nil
        }
        let boxWidth = max(font.pointSize, 1)
        let boxHeight = max(font.ascender - font.descender, 1)
        let scale = min(boxWidth / image.size.width, boxHeight / image.size.height)
        let size = CGSize(
            width: max(1, min(image.size.width * scale, boxWidth)),
            height: max(1, min(image.size.height * scale, boxHeight))
        )
        // 底线对齐：图标底边落在 descender 线上，顶端不越过 ascender（行框高度不变）。
        let y = font.descender + (boxHeight - size.height) / 2
        return Sprite(
            image: image,
            bounds: CGRect(origin: CGPoint(x: 0, y: y), size: size),
            kind: .bitmap
        )
    }
}

struct SelectableReaderText: View {
    let text: String
    let pageIndex: Int
    /// 当前页所属章节的稳定 key / 页首在章节里的 UTF-16 偏移。
    /// 新标注用它们生成 `ep:` 定位串，换字号后另一端仍能落到原句。
    let chapterKey: String
    let chapterStartOffset: Int
    let allPages: [String]
    let bookKey: String
    let fontSize: CGFloat
    let lineSpacing: CGFloat
    let tracking: CGFloat
    let kerning: CGFloat
    let textColor: Color
    let isBold: Bool
    let onJumpToPage: (Int) -> Void
    /// 正文文本层可用的精确高度；菜单 overlay 不受这个高度裁切。
    var contentHeight: CGFloat = .infinity
    /// 正文文本层的精确宽度（与分页器 `Style` 测量用的版心宽度相同）。
    /// 把它钉死给 TextKit，避免 UIView 挂载瞬间 `bounds.width` 尚未落定时按
    /// 另一个宽度排版，两端对齐按行分摊多余宽度造成落定后字距轻微跳动。
    var contentWidth: CGFloat = .infinity
    /// 阅读字体：系统目录 id，或 `imported:` 前缀的本机导入字体 id。
    var fontFamily: String = "system"
    /// 自订主题文字对齐：left / justified。
    var textAlignment: String = "left"
    /// 辅助使用：关闭后即使选了两端对齐也强制左对齐。
    var allowJustify: Bool = true
    /// 选区/菜单活跃时通知父视图：翻页拖拽必须让位给文字选择。
    var onInteractionActiveChange: (Bool) -> Void = { _ in }
    /// 正文文本层是否接收触摸。拖动进度条期间由父视图置 false：手指从轨道
    /// 移进正文时，UITextView 的选区 / 滚动 / 链接手势不会把拖动抢走；
    /// 其余时间保持 true，长按选字与标注的既有路径不变。
    var interactionEnabled: Bool = true
    /// 页内可点击的内部链接（目录章节、脚注等）。
    var links: [ReaderPageLink] = []
    /// 页内图片（含图注）；分页与渲染共用同一套尺寸。
    var images: [ReaderPageImage] = []
    /// 轻点链接时回调；父视图据此跳页并维护「返回」栈。
    var onOpenLink: (URL) -> Void = { _ in }
    /// 笔记笔形图标的主色（跟随阅读主题 accent；填充圆底 + 白色笔杆，深浅色都可读）。
    var notePenTint: Color = BooksTheme.accent
    /// 父视图用来打断进行中的 Pencil 划线（目录弹出 / 设置打开 / 进后台等）。
    /// 数值变化即取消当前笔迹，不提交半截标注。
    var pencilCancelToken: Int = 0

    /// 正文 + 图片/图标附件 + 链接属性的组装。抽成静态纯函数，渲染口径可以被单测锁住
    /// （图标是书中真实位图还是回退箭头、占位符是否仍是 1 个码元、回退后是否还可点）。
    static func makeBodyString(
        text: String,
        links: [ReaderPageLink],
        images: [ReaderPageImage],
        font: UIFont,
        color: UIColor,
        kerning: CGFloat,
        paragraphStyle: NSParagraphStyle,
        attachmentWidth: CGFloat,
        attachmentMaxHeight: CGFloat
    ) -> NSMutableAttributedString {
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: color,
            .kern: kerning,
            .paragraphStyle: paragraphStyle,
        ]

        let string = NSMutableAttributedString(string: text)
        // 图片占位符 U+FFFC → NSTextAttachment。尺寸走 BookPaginator 的同一口径，
        // 分页器预留的高度与这里实际绘制的高度一致；图注并进同一个 attachment，
        // 不会出现图片在本页、图注被挤到下一页。
        if !images.isEmpty {
            let nsText = string.string as NSString
            for image in images.sorted(by: { $0.offset > $1.offset }) {
                guard image.offset >= 0, image.offset < nsText.length,
                      nsText.character(at: image.offset) == 0xFFFC else { continue }
                let attachmentString = NSAttributedString(
                    attachment: BookPaginator.imageAttachment(
                        data: image.data,
                        caption: image.caption,
                        maxWidth: attachmentWidth,
                        maxHeight: attachmentMaxHeight
                    )
                )
                string.replaceCharacters(in: NSRange(location: image.offset, length: 1),
                                         with: attachmentString)
            }
        }

        // 图标型 noteref 的 1 个可点字符：正文里要留 1 个 UTF-16 占位（与 Android 的
        // offset 口径一致），直接画会变成豆腐块/空白。换成书中真实图标的附件；取不到
        // 图片时回退 SF Symbol 箭头。两者宽度都按 ≤1 个字算，分页宽度不变；链接属性
        // 随后覆盖这 1 个字符，点击范围与文字型标记一致。
        for link in links where link.isIcon && link.range.length == 1 {
            guard link.range.location >= 0, link.range.location < string.length else { continue }
            let sprite = ReaderFootnoteIcon.sprite(for: link.iconData, font: font)
            let attachment = NSTextAttachment()
            attachment.image = sprite.image
            attachment.bounds = sprite.bounds
            string.replaceCharacters(in: NSRange(location: link.range.location, length: 1),
                                     with: NSAttributedString(attachment: attachment))
        }

        let fullRange = NSRange(location: 0, length: string.length)
        string.addAttributes(attributes, range: fullRange)

        // 内部链接：目录章节、脚注。轻点由 UITextView 的 delegate 接管，
        // 不会和父视图的「1/6 翻页 / 中间切工具栏」手势打架。
        // 装饰性链接（`<a>` 的 href 指不到任何章）只加前景色，不加 `.link`：
        // 对齐 Android ReaderLinkSpan / Apple Books 的链接蓝，但不产生点击与下划线。
        for link in links {
            let range = NSIntersectionRange(link.range, fullRange)
            guard range.length > 0 else { continue }
            if link.isDecorative {
                string.addAttribute(.foregroundColor, value: UIColor.systemBlue, range: range)
            } else {
                string.addAttribute(.link, value: link.url, range: range)
            }
        }
        return string
    }

    /// 一条笔记笔形图标的绘制锚点：图标画在 `rect`（UITextView 坐标系），
    /// 不向正文写入任何字符——locator 的页内偏移与绘制前完全一致。
    struct ReaderNotePenAnchor: Equatable {
        let noteID: UUID
        let locator: String
        let rect: CGRect
    }

    /// 本页每条「从本页开始」的笔记首字字形框 → 笔形图标矩形。
    ///
    /// 纯绘制层计算：只读取 TextKit 排版结果，不修改 attributed string。
    /// 跨页笔记的续段（本页只是后半截）不在页首重复画笔。
    static func notePenAnchors(
        notes: [BookNote],
        pageIndex: Int,
        chapterKey: String,
        chapterStartOffset: Int,
        in textView: UITextView
    ) -> [ReaderNotePenAnchor] {
        let pageText = textView.text ?? ""
        let length = (pageText as NSString).length
        guard length > 0, textView.attributedText?.length == length else { return [] }

        let manager = textView.layoutManager
        let container = textView.textContainer
        if manager.numberOfGlyphs == 0 {
            manager.ensureLayout(for: container)
        }
        guard manager.numberOfGlyphs > 0 else { return [] }

        let inset = textView.textContainerInset
        var anchors: [ReaderNotePenAnchor] = []
        for note in notes {
            guard ReaderPageLogic.noteStartsOnPage(
                locator: ReaderLocator.parse(note.locator),
                pageIndex: pageIndex,
                chapterKey: chapterKey,
                chapterStartOffset: chapterStartOffset
            ) else { continue }
            guard let range = ReaderLocator.localRange(
                locator: note.locator,
                pageIndex: pageIndex,
                chapterKey: chapterKey,
                chapterStartOffset: chapterStartOffset,
                pageLength: length
            ), range.location >= 0, range.location < length else { continue }

            let glyphRange = manager.glyphRange(
                forCharacterRange: NSRange(location: range.location, length: 1),
                actualCharacterRange: nil
            )
            guard glyphRange.length > 0 else { continue }
            let glyphRect = manager
                .boundingRect(forGlyphRange: glyphRange, in: container)
                .offsetBy(dx: inset.left, dy: inset.top)
            let font = (textView.attributedText?.attribute(.font, at: range.location, effectiveRange: nil) as? UIFont)
                ?? UIFont.systemFont(ofSize: 17)
            let iconRect = ReaderPageLogic.notePenIconRect(
                glyphRect: glyphRect, pointSize: font.pointSize
            )
            anchors.append(ReaderNotePenAnchor(noteID: note.id, locator: note.locator, rect: iconRect))
        }
        return anchors
    }


    @Environment(\.colorScheme) private var colorScheme

    @State private var selection: ReaderTextSelection?
    /// 已高亮文字的菜单：再次轻点高亮区域时弹出，首行是「移除重点标示」。
    @State private var highlightMenu: ReaderTextHighlightMenu?
    @State private var menuVisible = false
    @State private var showColorPicker = false
    @State private var pendingSheet: ReaderTextSheet?
    @State private var highlights: [BookHighlight] = []
    @State private var notes: [BookNote] = []
    @State private var clearSelectionToken = 0
    @State private var toastText: String?
    @State private var toastTask: Task<Void, Never>?
    @State private var handle = ReaderTextHandle()

    var body: some View {
        // 阅读页永远只显示「一页」：正文必须裁在版心内，页内不允许上下滚动。
        textSurface.clipped()
            .overlay(alignment: .topLeading) { menuOverlay }
        .overlay(alignment: .bottom) { toastOverlay }
        .onAppear { loadAnnotations() }
        .onChange(of: pageIndex) { _, _ in
            dismissSelection()
        }
        .onChange(of: bookKey) { _, _ in
            loadAnnotations()
            dismissSelection()
        }
        .onDisappear {
            toastTask?.cancel()
            // 视图被移除时如果还停在「选区活跃」，父视图的翻页拖拽会一直锁着。
            onInteractionActiveChange(false)
        }
        .sheet(item: $pendingSheet, onDismiss: { dismissSelection() }) { payload in
            sheetContent(payload)
        }
    }

    private var textSurface: some View {
        SelectableReaderTextView(
            text: text,
            pageIndex: pageIndex,
            chapterKey: chapterKey,
            chapterStartOffset: chapterStartOffset,
            contentHeight: contentHeight,
            contentWidth: contentWidth,
            interactionEnabled: interactionEnabled,
            fontSize: fontSize,
            lineSpacing: lineSpacing,
            tracking: tracking,
            kerning: kerning,
            color: resolvedTextColor,
            isBold: isBold,
            fontFamily: fontFamily,
            textAlignment: textAlignment,
            allowJustify: allowJustify,
            highlights: highlights,
            notes: notes,
            signature: renderSignature,
            clearSelectionToken: clearSelectionToken,
            menuVisible: isMenuVisible,
            menuRect: currentMenuRect,
            highlightMenuActive: highlightMenu != nil,
            handle: handle,
            onSelectionChange: handleSelectionChange,
            onOutsideTap: dismissSelection,
            onHighlightTap: handleHighlightTap,
            onNoteIconTap: handleNoteIconTap,
            notePenColor: resolvedNotePenColor,
            links: links,
            images: images,
            onOpenLink: onOpenLink,
            onPencilHighlight: { range in handlePencilHighlight(range) },
            onPencilActivityChange: onInteractionActiveChange,
            pencilCancelToken: pencilCancelToken
        )
        // 高度必须「钉死」成版心高度：maxHeight 只是上限，若内容自然高度略小，
        // 页脚就会浮到正文中间；略大则最后一行被裁成半截。固定高度后两者都不会发生。
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .frame(height: contentHeight.isFinite ? contentHeight : nil, alignment: .topLeading)
    }

    // MARK: 渲染

    /// 显式解析成具体颜色，避免动态色在属性字符串里被缓存成上一次的外观。
    private var resolvedTextColor: UIColor {
        UIColor(textColor).resolvedColor(
            with: UITraitCollection(userInterfaceStyle: colorScheme == .dark ? .dark : .light)
        )
    }

    /// 笔形图标主色：同样先解析成具体 UIColor（深色主题下不会拿到旧外观）。
    private var resolvedNotePenColor: UIColor {
        UIColor(notePenTint).resolvedColor(
            with: UITraitCollection(userInterfaceStyle: colorScheme == .dark ? .dark : .light)
        )
    }

    /// 只有这一串东西变了才重建 attributed string——否则每次选区变化都重建会把选区打断。
    private var renderSignature: String {
        var parts: [String] = [
            text,
            "page=\(pageIndex)",
            "chapter=\(chapterKey)",
            "chapterOffset=\(chapterStartOffset)",
            "size=\(fontSize)",
            "line=\(lineSpacing)",
            "track=\(tracking)",
            "kern=\(kerning)",
            "bold=\(isBold)",
            "font=\(fontFamily)",
            "align=\(textAlignment)",
            "justify=\(allowJustify)",
            "width=\(contentWidth.isFinite ? Int(contentWidth.rounded()) : -1)"
        ]
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        resolvedTextColor.getRed(&r, green: &g, blue: &b, alpha: &a)
        parts.append(String(format: "color=%.4f/%.4f/%.4f/%.4f", r, g, b, a))
        for highlight in highlights {
            parts.append("h|\(highlight.locator)|\(highlight.colorHex)")
        }
        for note in notes {
            parts.append("n|\(note.locator)")
        }
        for image in images {
            parts.append("i|\(image.offset)|\(image.data.count)")
        }
        return parts.joined(separator: "\u{1F}")
    }

    // MARK: 选区

    private func handleSelectionChange(_ info: ReaderTextSelection?) {
        if let info {
            selection = info
            highlightMenu = nil
            menuVisible = true
            onInteractionActiveChange(true)
        } else {
            selection = nil
            menuVisible = false
            showColorPicker = false
            onInteractionActiveChange(false)
        }
    }

    private func dismissSelection() {
        showColorPicker = false
        menuVisible = false
        selection = nil
        highlightMenu = nil
        clearSelectionToken += 1
        handle.clearSelection()
        onInteractionActiveChange(false)
    }

    /// 轻点命中已高亮文字：收起普通菜单/色板，改弹「已高亮」形态的菜单。
    private func handleHighlightTap(_ highlight: BookHighlight, anchor: ReaderTextSelection) {
        showColorPicker = false
        menuVisible = false
        selection = nil
        onInteractionActiveChange(true)
        UISelectionFeedbackGenerator().selectionChanged()
        withAnimation(.easeOut(duration: 0.14)) {
            highlightMenu = ReaderTextHighlightMenu(highlight: highlight, anchor: anchor)
        }
    }

    /// 轻点笔记首字的笔形图标：打开这条笔记的查看/编辑面板（复用「加入笔记」sheet）。
    /// 图标只是绘制层，点击判定按图标矩形走（不碰正文偏移、也不改选区）。
    private func handleNoteIconTap(_ note: BookNote, anchor: ReaderTextSelection) {
        showColorPicker = false
        menuVisible = false
        highlightMenu = nil
        selection = nil
        onInteractionActiveChange(true)
        UISelectionFeedbackGenerator().selectionChanged()
        pendingSheet = ReaderTextSheet(kind: .editNote, selection: anchor, note: note)
    }

    // MARK: 菜单

    private var menuOverlay: some View {
        Group {
            if let highlightMenu, let origin = menuOrigin(for: highlightMenu.anchor) {
                menuCard(for: highlightMenu.anchor, existingHighlight: highlightMenu.highlight)
                    .offset(x: origin.x, y: origin.y)
                    .transition(.opacity)
            } else if menuVisible, let selection, let origin = menuOrigin(for: selection) {
                menuCard(for: selection)
                    .offset(x: origin.x, y: origin.y)
                    .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.14), value: isMenuVisible)
    }

    /// 普通选区菜单和「已高亮」菜单都算菜单在场——外点收起的手势由这个状态驱动。
    private var isMenuVisible: Bool {
        highlightMenu != nil || (menuVisible && selection != nil)
    }

    private var currentMenuRect: CGRect? {
        guard let anchor = activeMenuAnchor, let origin = menuOrigin(for: anchor) else { return nil }
        return CGRect(origin: origin, size: CGSize(width: ReaderTextMenu.width, height: ReaderTextMenu.height))
    }

    private var activeMenuAnchor: ReaderTextSelection? {
        if let highlightMenu { return highlightMenu.anchor }
        if menuVisible, let selection { return selection }
        return nil
    }

    private func menuOrigin(for info: ReaderTextSelection) -> CGPoint? {
        let container = info.containerSize
        guard container.width > 1, container.height > 1 else { return nil }

        let width = ReaderTextMenu.width
        let height = ReaderTextMenu.height
        let gap = ReaderTextMenu.gap

        var x = info.rect.midX - width / 2
        if container.width >= width + 12 {
            x = max(6, min(x, container.width - width - 6))
        } else {
            x = max(0, (container.width - width) / 2)
        }

        var y: CGFloat
        let above = info.rect.minY - gap - height
        if above >= 6 {
            y = above
        } else {
            let below = info.rect.maxY + gap
            if below + height <= container.height - 6 {
                y = below
            } else {
                y = max(6, min(above, container.height - height - 6))
            }
        }

        // 再用「屏幕可视区域」在文本视图坐标系里的范围收一次，保证菜单不出屏。
        // 底部预留阅读工具栏/进度条/更多按钮的高度，避免选区菜单压到下面导航栏。
        let visible = info.visibleRect
        let bottomChromeInset = ReaderTextMenu.bottomChromeClearance
        if visible.height > height + 12 {
            let bottomLimit = visible.maxY - bottomChromeInset - height - 6
            let upper = max(visible.minY + 6, bottomLimit)
            y = max(visible.minY + 6, min(y, upper))
        }
        if visible.width > width + 12 {
            x = max(visible.minX + 6, min(x, visible.maxX - width - 6))
        }
        return CGPoint(x: x, y: y)
    }

    private func menuCard(for selection: ReaderTextSelection, existingHighlight: BookHighlight? = nil) -> some View {
        VStack(spacing: 0) {
            if let existingHighlight {
                // 已高亮文字：第一行直接提供撤销入口（对应 1.png 里的「移除」行）。
                menuRow("移除重点标示", systemImage: "xmark", destructive: true) {
                    removeHighlight(existingHighlight)
                }
            } else if showColorPicker {
                colorDotsRow(for: selection)
            } else {
                menuRow("重点标示", systemImage: "highlighter") {
                    withAnimation(.easeInOut(duration: 0.15)) { showColorPicker = true }
                }
            }

            menuRow("加入笔记", systemImage: "note.text") {
                presentSheet(.note, for: selection)
            }

            menuDivider()

            menuRow("翻译", systemImage: "character.bubble") {
                presentSheet(.translate, for: selection)
            }
            menuRow("搜索", systemImage: "magnifyingglass") {
                presentSheet(.search, for: selection)
            }
            menuRow("复制", systemImage: "doc.on.doc") {
                copySelection(selection)
            }

            menuDivider()

            menuRow("共享…", systemImage: "square.and.arrow.up") {
                shareSelection(selection)
            }
        }
        .padding(.vertical, ReaderTextMenu.verticalPadding)
        .frame(width: ReaderTextMenu.width)
        .modifier(OfficialGlassPanel(cornerRadius: ReaderTextMenu.cornerRadius))
        // 深色玻璃观感：菜单固定按深色渲染（系统玻璃/材料与 primary/secondary 一起变白），
        // 不受浅色页面影响。iOS 26+ 由系统 Liquid Glass 渲染，旧系统用系统 `.regularMaterial`；
        // 已移除自建白色描边与额外阴影。
        .environment(\.colorScheme, .dark)
    }

    private func menuRow(_ title: String, systemImage: String, destructive: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: systemImage)
                    .font(.system(size: 16, weight: .regular))
                    .frame(width: 24, alignment: .center)
                Text(title)
                    .font(.system(size: 16))
                Spacer(minLength: 0)
            }
            .foregroundStyle(destructive ? Color(uiColor: .systemRed) : Color.primary)
            .padding(.horizontal, 16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: ReaderTextMenu.rowHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(ReaderTextMenuRowStyle())
    }

    private func menuDivider() -> some View {
        Rectangle()
            .fill(Color.primary.opacity(0.12))
            .frame(height: ReaderTextMenu.dividerHeight)
            .padding(.horizontal, 14)
    }

    private func colorDotsRow(for selection: ReaderTextSelection) -> some View {
        let currentHex = highlights.first(where: { $0.locator == locatorString(for: selection) })?.colorHex
        return HStack(spacing: 6) {
            ForEach(readerTextHighlightPalette) { swatch in
                Button {
                    applyHighlight(hex: swatch.hex, to: selection)
                } label: {
                    Circle()
                        .fill(swatch.color)
                        .frame(width: 28, height: 28)
                        .overlay(
                            Circle().strokeBorder(
                                currentHex == swatch.hex ? Color.white : Color.primary.opacity(0.18),
                                lineWidth: currentHex == swatch.hex ? 2 : 0.5
                            )
                        )
                        .frame(width: 34, height: ReaderTextMenu.rowHeight)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("用\(swatch.name)重点标示")
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: ReaderTextMenu.rowHeight)
    }

    // MARK: 菜单动作

    /// 打开 sheet 前先把菜单收掉（选区保留在载荷里），避免菜单和 sheet 抢同一层点击。
    private func presentSheet(_ kind: ReaderTextSheet.Kind, for selection: ReaderTextSelection) {
        showColorPicker = false
        menuVisible = false
        highlightMenu = nil
        pendingSheet = ReaderTextSheet(kind: kind, selection: selection)
    }

    private func copySelection(_ selection: ReaderTextSelection) {
        UIPasteboard.general.string = selection.text
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        dismissSelection()
        showToast("已复制")
    }

    private func shareSelection(_ selection: ReaderTextSelection) {
        guard let presenter = topViewController() else {
            showToast("暂时无法打开共享面板")
            return
        }
        let activity = UIActivityViewController(activityItems: [selection.text], applicationActivities: nil)
        if let popover = activity.popoverPresentationController {
            popover.sourceView = presenter.view
            if let rectInWindow = handle.windowRect(for: selection.rect) {
                popover.sourceRect = presenter.view.convert(rectInWindow, from: nil)
            } else {
                popover.sourceRect = CGRect(x: presenter.view.bounds.midX,
                                            y: presenter.view.bounds.midY,
                                            width: 1, height: 1)
            }
            popover.permittedArrowDirections = [.up, .down]
        }
        dismissSelection()
        presenter.present(activity, animated: true)
    }

    private func localRange(for locator: String) -> NSRange? {
        ReaderLocator.localRange(
            locator: locator,
            pageIndex: pageIndex,
            chapterKey: chapterKey,
            chapterStartOffset: chapterStartOffset,
            pageLength: (text as NSString).length
        )
    }

    /// 同一段文字的既有标注：先按新 locator 精确命中，再按「本页页内区间相同」命中旧
    /// `page:` 标注（命中后升级 locator，避免同一句话出现新旧两条重复标注）。
    private func existingHighlightIndex(for selection: ReaderTextSelection) -> Int? {
        let locator = locatorString(for: selection)
        if let index = highlights.firstIndex(where: { $0.locator == locator }) { return index }
        guard !chapterKey.isEmpty else { return nil }
        return highlights.firstIndex { highlight in
            guard case .legacyPage(_, _, _)? = ReaderLocator.parse(highlight.locator),
                  let range = localRange(for: highlight.locator) else { return false }
            return range == selection.range
        }
    }

    private func existingNoteIndex(for selection: ReaderTextSelection) -> Int? {
        let locator = locatorString(for: selection)
        if let index = notes.firstIndex(where: { $0.locator == locator }) { return index }
        guard !chapterKey.isEmpty else { return nil }
        return notes.firstIndex { note in
            guard case .legacyPage(_, _, _)? = ReaderLocator.parse(note.locator),
                  let range = localRange(for: note.locator) else { return false }
            return range == selection.range
        }
    }

    private func applyHighlight(hex: String, to selection: ReaderTextSelection) {
        let locator = locatorString(for: selection)
        if let index = existingHighlightIndex(for: selection) {
            highlights[index].locator = locator
            highlights[index].colorHex = hex
        } else {
            highlights.append(
                BookHighlight(locator: locator, text: selection.text, colorHex: hex)
            )
        }
        saveHighlights()
        UISelectionFeedbackGenerator().selectionChanged()
        dismissSelection()
        showToast("已标示")
    }

    /// Pencil 划线命中后的提交路径：与「选中文字 → 重点标示」完全同一条链路，
    /// 只是 Range 来自 HitTester 而不是 UITextView 选择。
    ///
    /// 绝不向正文插入字符：只追加 BookHighlight（overlay 由现有 backgroundColor
    /// 属性绘制），locator 仍是 `ep:` 章节偏移 + 长度 + 片段。
    private func handlePencilHighlight(_ range: NSRange) {
        let length = (text as NSString).length
        guard range.location >= 0, range.length > 0,
              range.location + range.length <= length else { return }
        let quote = (text as NSString).substring(with: range)
        guard !quote.isEmpty else { return }

        let locator = locatorString(for: range, quote: quote)
        if let index = highlights.firstIndex(where: { $0.locator == locator }) {
            // 同一段文字的重复划线：只校正颜色，不产生第二条。
            highlights[index].colorHex = "#FFD54A"
        } else {
            highlights.append(
                BookHighlight(locator: locator, text: quote, colorHex: "#FFD54A")
            )
        }
        saveHighlights()
        UISelectionFeedbackGenerator().selectionChanged()

        // 与菜单「重点标示」一致：收起选区/菜单并让 ReaderView 把本地标注
        // 按 id 合并进 BookRecord（sidecar + ReaderSyncCoordinator）。
        dismissSelection()
        showToast("已标示")
    }

    private func removeHighlight(_ highlight: BookHighlight) {
        let locator = highlight.locator
        guard highlights.contains(where: { $0.locator == locator }) else {
            dismissSelection()
            return
        }
        highlights.removeAll { $0.locator == locator }
        saveHighlights()

        // 高亮移除后整条菜单结束，必须把「交互活跃」交还给父视图；旧实现只清了
        // 自己的 selection/menu 状态，ReaderView 的 textInteractionActive 一直是
        // true，于是移除高亮之后滑动翻页会永久失效（只剩点边缘能翻）。
        withAnimation(.easeOut(duration: 0.14)) {
            dismissSelection()
        }

        UINotificationFeedbackGenerator().notificationOccurred(.success)
        showToast("已移除重点标示")
    }

    private func saveNote(_ note: String, for selection: ReaderTextSelection) {
        let trimmed = note.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let locator = locatorString(for: selection)
        if let index = existingNoteIndex(for: selection) {
            notes[index].locator = locator
            notes[index].text = trimmed
            notes[index].quote = selection.text
            notes[index].updatedAt = Date()
        } else {
            notes.append(BookNote(locator: locator, text: trimmed, quote: selection.text))
        }
        saveNotes()
        showToast("已保存笔记")
    }

    /// 编辑既有笔记：按 id 原地更新，locator 与 quote 保持原样。
    /// 跨页笔记的 quote 在本页只是截断的续段，重算 locator 会改变长度/片段，
    /// 因此这里绝不重写 locator——标注在另一端仍落在同一句。
    private func updateNote(_ text: String, id: UUID) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let index = notes.firstIndex(where: { $0.id == id }) else { return }
        notes[index].text = trimmed
        notes[index].updatedAt = Date()
        saveNotes()
        showToast("已保存笔记")
    }

    // MARK: Sheet

    @ViewBuilder
    private func sheetContent(_ payload: ReaderTextSheet) -> some View {
        switch payload.kind {
        case .note:
            ReaderTextNoteSheet(
                quote: payload.selection.text,
                existing: existingNoteIndex(for: payload.selection).map { notes[$0].text } ?? ""
            ) { note in
                saveNote(note, for: payload.selection)
            }
        case .editNote:
            if let note = payload.note {
                ReaderTextNoteSheet(
                    quote: note.quote ?? payload.selection.text,
                    existing: note.text,
                    title: "笔记"
                ) { text in
                    updateNote(text, id: note.id)
                }
            }
        case .search:
            ReaderTextSearchSheet(
                query: payload.selection.text.trimmingCharacters(in: .whitespacesAndNewlines),
                pages: allPages
            ) { page in
                pendingSheet = nil
                onJumpToPage(page)
            }
        case .translate:
            // Apple「翻译」框架是 iOS 18 引入的；iOS 17 上给一个明确说明，
            // 不要静默失败或误显示空白 sheet。
            if #available(iOS 18.0, *) {
                ReaderTextTranslateSheet(sourceText: payload.selection.text)
            } else {
                ReaderTextTranslateUnavailableSheet(sourceText: payload.selection.text)
            }
        }
    }

    // MARK: Toast

    private var toastOverlay: some View {
        Group {
            if let toastText {
                Text(toastText)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .modifier(OfficialGlassCapsule())
                    .padding(.bottom, 6)
                    .transition(.opacity)
                    .allowsHitTesting(false)
            }
        }
    }

    private func showToast(_ message: String) {
        toastTask?.cancel()
        withAnimation(.easeInOut(duration: 0.18)) { toastText = message }
        toastTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.6))
            guard !Task.isCancelled else { return }
            withAnimation(.easeInOut(duration: 0.2)) { toastText = nil }
        }
    }

    // MARK: 持久化

    private var highlightsDefaultsKey: String { "bookself.reader.highlights.\(bookKey)" }
    private var notesDefaultsKey: String { "bookself.reader.notes.\(bookKey)" }

    private func loadAnnotations() {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let data = UserDefaults.standard.data(forKey: highlightsDefaultsKey),
           let decoded = try? decoder.decode([BookHighlight].self, from: data) {
            highlights = decoded
        } else {
            highlights = []
        }
        if let data = UserDefaults.standard.data(forKey: notesDefaultsKey),
           let decoded = try? decoder.decode([BookNote].self, from: data) {
            notes = decoded
        } else {
            notes = []
        }
    }

    private func saveHighlights() {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(highlights) else { return }
        UserDefaults.standard.set(data, forKey: highlightsDefaultsKey)
    }

    private func saveNotes() {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(notes) else { return }
        UserDefaults.standard.set(data, forKey: notesDefaultsKey)
    }

    // MARK: 工具

    /// 与 SidecarStore 的定位串约定一致：
    /// - 新格式：`ep:<章节 key>:<章内字符偏移>:<长度>:<选区原文>`（跨排版）。
    /// - 章节 key 缺失（示例文本）：退回 `page:<页号>:<起始>:<长度>`，与旧版兼容。
    private func locatorString(for selection: ReaderTextSelection) -> String {
        locatorString(for: selection.range, quote: selection.text)
    }

    private func locatorString(for range: NSRange, quote: String) -> String {
        guard !chapterKey.isEmpty else {
            return "page:\(pageIndex):\(range.location):\(range.length)"
        }
        return ReaderLocator.encode(
            chapterKey: chapterKey,
            offset: chapterStartOffset + range.location,
            length: range.length,
            quote: quote
        )
    }

    private func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let activeWindow = scenes.first(where: { $0.activationState == .foregroundActive })?.keyWindow
            ?? scenes.first(where: { $0.activationState == .foregroundInactive })?.keyWindow
            ?? scenes.first?.keyWindow
        guard var controller = activeWindow?.rootViewController else { return nil }
        while let presented = controller.presentedViewController, !presented.isBeingDismissed {
            controller = presented
        }
        return controller
    }
}

// MARK: - 选区快照

private struct ReaderTextSelection {
    let range: NSRange
    let text: String
    /// 选区在 UITextView 坐标系里的外接矩形。
    let rect: CGRect
    /// 屏幕可视区域（已扣安全区）映射到 UITextView 坐标系里的范围。
    let visibleRect: CGRect
    let containerSize: CGSize
}

/// 轻点已高亮文字后弹出的菜单状态：高亮项 + 该高亮 range 的合并矩形锚点。
private struct ReaderTextHighlightMenu {
    let highlight: BookHighlight
    let anchor: ReaderTextSelection
}

// MARK: - 菜单常量 / 色板

private enum ReaderTextMenu {
    static let width: CGFloat = 208
    static let rowHeight: CGFloat = 44
    static let gap: CGFloat = 8
    static let verticalPadding: CGFloat = 6
    static let dividerHeight: CGFloat = 0.5
    static let cornerRadius: CGFloat = 18
    /// 底部阅读工具栏（进度条 + 页码 + 更多按钮）占用的高度；选区菜单要停在这条线以上。
    static let bottomChromeClearance: CGFloat = 112
    /// 6 行 + 2 条分隔线 + 上下内边距（重点标示那一行换成色点时高度不变）。
    /// 旧值按 7 行算，比实际菜单高 44pt：menuRect 会多出一块「点了不收起」的死区，
    /// 菜单也会被推得离选区过远。
    static let height: CGFloat = rowHeight * 6 + dividerHeight * 2 + verticalPadding * 2
}

private struct ReaderTextHighlightSwatch: Identifiable {
    let hex: String
    let name: String
    var id: String { hex }
    var color: Color { readerTextColor(hex: hex) }
}

/// 菜单行的按下反馈：Apple 图书那种淡淡的一层，而不是系统 Button 的默认高亮。
private struct ReaderTextMenuRowStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(configuration.isPressed ? Color.primary.opacity(0.10) : Color.clear)
    }
}

private let readerTextHighlightPalette: [ReaderTextHighlightSwatch] = [
    ReaderTextHighlightSwatch(hex: "#FFD54A", name: "黄色"),
    ReaderTextHighlightSwatch(hex: "#FF9EB5", name: "粉色"),
    ReaderTextHighlightSwatch(hex: "#9BC7FF", name: "蓝色"),
    ReaderTextHighlightSwatch(hex: "#A8E6A1", name: "绿色"),
    ReaderTextHighlightSwatch(hex: "#D5B8FF", name: "紫色"),
]

private func readerTextColor(hex: String) -> Color {
    Color(uiColor: readerTextUIColor(hex: hex))
}

private func readerTextUIColor(hex: String) -> UIColor {
    var value = hex.trimmingCharacters(in: .whitespacesAndNewlines)
    if value.hasPrefix("#") { value.removeFirst() }
    guard value.count == 6 || value.count == 8, let raw = UInt64(value, radix: 16) else {
        return .systemYellow
    }
    let r: CGFloat
    let g: CGFloat
    let b: CGFloat
    let a: CGFloat
    if value.count == 8 {
        r = CGFloat((raw >> 24) & 0xFF) / 255
        g = CGFloat((raw >> 16) & 0xFF) / 255
        b = CGFloat((raw >> 8) & 0xFF) / 255
        a = CGFloat(raw & 0xFF) / 255
    } else {
        r = CGFloat((raw >> 16) & 0xFF) / 255
        g = CGFloat((raw >> 8) & 0xFF) / 255
        b = CGFloat(raw & 0xFF) / 255
        a = 1
    }
    return UIColor(red: r, green: g, blue: b, alpha: a)
}

// MARK: - UIKit 桥梁

private final class ReaderTextHandle {
    weak var textView: UITextView?

    func clearSelection() {
        guard let textView else { return }
        textView.selectedRange = NSRange(location: 0, length: 0)
        if textView.isFirstResponder {
            textView.resignFirstResponder()
        }
    }

    func windowRect(for rectInTextView: CGRect) -> CGRect? {
        guard let textView, let window = textView.window else { return nil }
        return textView.convert(rectInTextView, to: window)
    }
}

/// 只读、可选中的正文视图；系统编辑菜单被彻底关掉，菜单由 SwiftUI 画。
///
/// 笔记笔形图标画在 draw 层（`super.draw` 之后覆盖）：不插入字符、不占用
/// UTF-16 偏移，locator 与分页口径保持逐字节一致。点击命中按图标矩形判定。
final class SelectableBodyTextView: UITextView {
    typealias NotePenAnchor = SelectableReaderText.ReaderNotePenAnchor

    var notePenAnchors: [NotePenAnchor] = []
    var notePenColor: UIColor = .systemOrange

    /// Pencil 实时预览矩形（视图坐标）。只画在正文下方，不重建 attributedText。
    private(set) var pencilPreviewRects: [CGRect] = []
    /// 预览用和正式高亮同一色系（#FFD54A），略透明显得更「荧光笔」。
    var pencilPreviewColor = UIColor(red: 1.0, green: 0.835, blue: 0.29, alpha: 0.55)

    func updatePencilPreview(_ rects: [CGRect]) {
        guard rects != pencilPreviewRects else { return }
        let oldRects = pencilPreviewRects
        pencilPreviewRects = rects
        // 按行矩形列表做 diff：只失效真正变化的行，未变化的行保持干净。
        // 不能用 old∪new 包围盒——跨行笔画时它会把起点到终点的整页标脏。
        let dirty = PencilPreviewInvalidation.dirtyRects(from: oldRects, to: rects)
        guard !dirty.isEmpty else { return }
        for rect in dirty {
            setNeedsDisplay(rect.insetBy(dx: -2, dy: -2))
        }
    }

    func updateNotePenAnchors(_ anchors: [NotePenAnchor]) {
        guard anchors != notePenAnchors else { return }
        notePenAnchors = anchors
        setNeedsDisplay()
    }

    /// 命中判定：按图标矩形（外加 4pt 触控余量），不读字符、不改选区。
    func notePenAnchor(at point: CGPoint) -> NotePenAnchor? {
        notePenAnchors.first { $0.rect.insetBy(dx: -4, dy: -4).contains(point) }
    }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool { false }

    override func draw(_ rect: CGRect) {
        // Pencil 预览先铺在正文下方：super.draw 的正文永远压在上面，
        // 不遮挡文字，也不需要改 attributedText 或插入任何字符。
        if !pencilPreviewRects.isEmpty {
            pencilPreviewColor.setFill()
            for previewRect in pencilPreviewRects where previewRect.intersects(rect) {
                UIBezierPath(roundedRect: previewRect, cornerRadius: 2).fill()
            }
        }
        super.draw(rect)
        guard !notePenAnchors.isEmpty else { return }
        for anchor in notePenAnchors {
            drawNotePen(in: anchor.rect)
        }
    }

    /// 圆底 accent + 白色笔杆/笔尖：浅色、深色主题下都与正文有对比。
    private func drawNotePen(in rect: CGRect) {
        let side = min(rect.width, rect.height)
        guard side > 2 else { return }
        let circle = CGRect(x: rect.midX - side / 2, y: rect.midY - side / 2, width: side, height: side)

        notePenColor.setFill()
        UIBezierPath(ovalIn: circle).fill()

        UIColor.white.setStroke()
        let body = UIBezierPath()
        body.move(to: CGPoint(x: circle.minX + side * 0.30, y: circle.minY + side * 0.72))
        body.addLine(to: CGPoint(x: circle.minX + side * 0.74, y: circle.minY + side * 0.26))
        body.lineWidth = max(1, side * 0.13)
        body.lineCapStyle = .round
        body.stroke()

        let tip = UIBezierPath()
        tip.move(to: CGPoint(x: circle.minX + side * 0.17, y: circle.minY + side * 0.84))
        tip.addLine(to: CGPoint(x: circle.minX + side * 0.31, y: circle.minY + side * 0.70))
        tip.addLine(to: CGPoint(x: circle.minX + side * 0.39, y: circle.minY + side * 0.79))
        tip.close()
        UIColor.white.setFill()
        tip.fill()
    }
}

private struct SelectableReaderTextView: UIViewRepresentable {
    let text: String
    let pageIndex: Int
    let chapterKey: String
    let chapterStartOffset: Int
    let contentHeight: CGFloat
    let contentWidth: CGFloat
    /// 父视图拖动进度条时置 false：正文 UITextView 不接收触摸，避免抢手势。
    let interactionEnabled: Bool
    let fontSize: CGFloat
    let lineSpacing: CGFloat
    let tracking: CGFloat
    let kerning: CGFloat
    let color: UIColor
    let isBold: Bool
    let fontFamily: String
    let textAlignment: String
    let allowJustify: Bool
    let highlights: [BookHighlight]
    let notes: [BookNote]
    let signature: String
    let clearSelectionToken: Int
    let menuVisible: Bool
    let menuRect: CGRect?
    /// 「已高亮文字」菜单在场：外点手势要放过落在高亮上的轻点，避免刚弹出就被关掉。
    let highlightMenuActive: Bool
    let handle: ReaderTextHandle
    let onSelectionChange: (ReaderTextSelection?) -> Void
    let onOutsideTap: () -> Void
    let onHighlightTap: (BookHighlight, ReaderTextSelection) -> Void
    /// 轻点笔记首字笔形图标：打开该笔记的查看/编辑面板。
    let onNoteIconTap: (BookNote, ReaderTextSelection) -> Void
    /// 笔形图标主色（accent）。
    let notePenColor: UIColor
    let links: [ReaderPageLink]
    let images: [ReaderPageImage]
    let onOpenLink: (URL) -> Void
    /// Pencil 划线命中后的提交回调（页内 UTF-16 Range）。
    let onPencilHighlight: (NSRange) -> Void
    /// Pencil 笔迹进行中锁住父视图的翻页/切工具栏手势。
    let onPencilActivityChange: (Bool) -> Void
    /// 父视图打断信号：数值变化 → 取消当前笔迹（目录/设置/进后台等）。
    let pencilCancelToken: Int

    func makeUIView(context: Context) -> SelectableBodyTextView {
        let view = SelectableBodyTextView(frame: .zero)
        view.delegate = context.coordinator
        view.isEditable = false
        view.isSelectable = true
        view.backgroundColor = .clear
        // 可滚动页靠 UIKit 自身裁剪：外层 SwiftUI 的 clipped() 只对分页页使用，
        // 否则章末文字会在滚出来之前被宿主层切掉。
        view.clipsToBounds = true
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        view.textContainer.widthTracksTextView = true
        // 正文框限制滚动视口；文字容器高度按内容自然高度，
        // 分页模式下只裁切、不允许竖向滚动（见 isScrollEnabled）。
        view.textContainer.heightTracksTextView = false
        pinTextContainerWidth(view)
        view.contentInsetAdjustmentBehavior = .never
        view.textContainer.lineBreakMode = .byWordWrapping
        view.showsVerticalScrollIndicator = false
        // 阅读页永远是分好页的一页：正文必须钉死在版心内、禁止页内上下滚动。
        // 分页与渲染同参时不该有溢出；万一有，也只允许横向翻页（宁可裁在页边，
        // 也不让用户拖出「一整章一页」的滚动阅读模式）。
        view.isScrollEnabled = false
        view.alwaysBounceVertical = false
        view.linkTextAttributes = [
            .foregroundColor: UIColor.systemBlue,
            .underlineStyle: 0,
        ]
        view.adjustsFontForContentSizeCategory = false
        view.textDragInteraction?.isEnabled = false
        view.dataDetectorTypes = []
        view.setContentHuggingPriority(.defaultLow, for: .horizontal)
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.isUserInteractionEnabled = interactionEnabled
        handle.textView = view
        context.coordinator.textView = view
        context.coordinator.installHighlightTap(on: view)
        context.coordinator.installNotePenTap(on: view)
        context.coordinator.installPencilHighlight(on: view)
        return view
    }

    func updateUIView(_ view: SelectableBodyTextView, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self

        // 进度条拖动期间关闭正文触摸：同一次拖动向上移进正文时，UITextView 的
        // 选区 / 滚动 / 链接长按不会抢走手势；拖动结束后父视图立即恢复 true。
        view.isUserInteractionEnabled = interactionEnabled

        // 尺寸/单双页切换可能改变 contentHeight：正文始终禁止竖向滚动。
        view.isScrollEnabled = false

        // 排版版本变了（翻页 / 字号 / 页宽 / 主题 / 标注变化）：先取消进行中的
        // Pencil 笔迹，绝不把旧坐标画到新排版上。
        if coordinator.appliedSignature != signature {
            let pageChanged = coordinator.appliedPageIndex != pageIndex
            coordinator.cancelPencilStroke(pageChanged ? .pageChanged : .layoutChanged)
            coordinator.appliedSignature = signature
            coordinator.appliedPageIndex = pageIndex

            // 赋值 attributedText 前先把文字容器宽度钉死成分页器用的版心宽度：
            // 否则 UIView 初次挂载时 bounds.width 可能还是 0 / 提案值，TextKit 会按
            // 另一个宽度排版，两端对齐按行分摊空余导致落定后字距跳动。
            pinTextContainerWidth(view)
            let savedRange = view.selectedRange
            coordinator.suppressSelectionEvents = true
            view.attributedText = makeAttributedString()
            coordinator.suppressSelectionEvents = false

            let length = (view.text as NSString).length
            if !pageChanged, savedRange.length > 0, savedRange.location + savedRange.length <= length {
                coordinator.suppressSelectionEvents = true
                view.selectedRange = savedRange
                coordinator.suppressSelectionEvents = false
                if let info = coordinator.selectionInfo(for: savedRange) {
                    DispatchQueue.main.async {
                        coordinator.parent.onSelectionChange(info)
                    }
                }
            } else if pageChanged {
                coordinator.suppressSelectionEvents = true
                view.selectedRange = NSRange(location: 0, length: 0)
                coordinator.suppressSelectionEvents = false
            }
        }

        // 目录/设置/工具栏弹出、进后台：父视图递增 token → 取消当前笔迹。
        if coordinator.lastPencilCancelToken != pencilCancelToken {
            coordinator.lastPencilCancelToken = pencilCancelToken
            coordinator.cancelPencilStroke(.contentsOpened)
        }
        coordinator.updatePencilLayoutToken(signature)

        if coordinator.lastClearToken != clearSelectionToken {
            coordinator.lastClearToken = clearSelectionToken
            coordinator.suppressSelectionEvents = true
            view.selectedRange = NSRange(location: 0, length: 0)
            coordinator.suppressSelectionEvents = false
            if view.isFirstResponder { view.resignFirstResponder() }
        }

        Logger(subsystem: "com.leo.bookself", category: "pag").info("VIEW bounds=\(Int(view.bounds.width))x\(Int(view.bounds.height)) cs=\(Int(view.contentSize.height)) textLen=\((view.text as NSString?)?.length ?? -1) page=\(pageIndex)")

        coordinator.updateMenuOverlay(visible: menuVisible, rect: menuRect)

        // 笔记笔形图标：按当前 TextKit 排版算绘制矩形（只画，不碰正文）。
        // 每次 update 都重算：字号 / 页宽 / 主题变化时图标位置跟着首字走。
        view.notePenColor = notePenColor
        let anchors = SelectableReaderText.notePenAnchors(
            notes: notes,
            pageIndex: pageIndex,
            chapterKey: chapterKey,
            chapterStartOffset: chapterStartOffset,
            in: view
        )
        view.updateNotePenAnchors(anchors)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: SelectableBodyTextView, context: Context) -> CGSize? {
        let width: CGFloat
        if contentWidth.isFinite, contentWidth > 1 {
            width = contentWidth
        } else if let proposed = proposal.width, proposed.isFinite, proposed > 1 {
            width = proposed
        } else if uiView.bounds.width > 1 {
            width = uiView.bounds.width
        } else {
            return nil
        }
        if contentHeight.isFinite {
            return CGSize(width: width, height: contentHeight)
        }
        guard !text.isEmpty else { return CGSize(width: width, height: 0) }
        let attributed: NSAttributedString
        if let stored = uiView.attributedText, stored.length > 0 {
            attributed = stored
        } else {
            attributed = makeAttributedString()
        }
        return CGSize(width: width, height: ReaderTextMeasurer.height(of: attributed, width: width))
    }

    static func dismantleUIView(_ uiView: SelectableBodyTextView, coordinator: Coordinator) {
        coordinator.tearDown()
        // 旋转 / 单双页切换时 SwiftUI 会先建新视图再拆旧视图：只在仍指向自己时才置空。
        if coordinator.parent.handle.textView === uiView {
            coordinator.parent.handle.textView = nil
        }
    }

    /// 把文字容器宽度钉死成分页器用的版心宽度（widthTracksTextView = false），
    /// 让 TextKit 在任何挂载时序下都用同一宽度排版；两端对齐的行内空余分摊才稳定。
    private func pinTextContainerWidth(_ view: SelectableBodyTextView) {
        if contentWidth.isFinite, contentWidth > 1 {
            view.textContainer.widthTracksTextView = false
            view.textContainer.size = CGSize(width: contentWidth,
                                             height: .greatestFiniteMagnitude)
        } else {
            view.textContainer.widthTracksTextView = true
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    // MARK: Attributed string

    private func makeAttributedString() -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = lineSpacing
        paragraph.lineBreakMode = .byWordWrapping
        paragraph.alignment = (textAlignment == "justified" && allowJustify) ? .justified : .left

        let font = BookPaginator.font(.init(
            fontSize: fontSize, lineSpacing: lineSpacing, tracking: tracking, kerning: kerning,
            bold: isBold, fontFamily: fontFamily, justified: paragraph.alignment == .justified
        ))
        Logger(subsystem: "com.leo.bookself", category: "pag").info("FONTVIEW size=\(fontSize) point=\(font.pointSize) family=\(font.familyName) name=\(font.fontName) ls=\(lineSpacing) kern=\(kerning + tracking) width=\(handle.textView?.bounds.width ?? -1)")

        // 图片 attachment 的尺寸口径（与分页器一致：正文可用高度减去页底两行余量）。
        let attachmentWidth: CGFloat = {
            if contentWidth.isFinite, contentWidth > 1 { return contentWidth }
            if let width = handle.textView?.bounds.width, width > 1 { return width }
            return 320
        }()
        let attachmentMaxHeight: CGFloat = {
            guard contentHeight.isFinite, contentHeight > 1 else { return 420 }
            return max(60, contentHeight - ceil((font.lineHeight + lineSpacing) * 2))
        }()

        let string = SelectableReaderText.makeBodyString(
            text: text,
            links: links,
            images: images,
            font: font,
            color: color,
            kerning: kerning + tracking,
            paragraphStyle: paragraph,
            attachmentWidth: attachmentWidth,
            attachmentMaxHeight: attachmentMaxHeight
        )

        for highlight in highlights {
            guard let range = pageRange(for: highlight.locator, length: string.length) else { continue }
            string.addAttribute(.backgroundColor, value: readerTextUIColor(hex: highlight.colorHex), range: range)
        }
        for note in notes {
            guard let range = pageRange(for: note.locator, length: string.length) else { continue }
            string.addAttributes([
                .underlineStyle: NSUnderlineStyle.single.rawValue,
                .underlineColor: UIColor.systemBlue.withAlphaComponent(0.55)
            ], range: range)
        }
        return string
    }

    private func pageRange(for locator: String, length: Int) -> NSRange? {
        // 新/旧 locator 统一换算成本页 Range：`ep:` 按章节偏移映射，
        // 存量 `page:` 仍按原页号渲染（不丢旧标注）。
        ReaderLocator.localRange(
            locator: locator,
            pageIndex: pageIndex,
            chapterKey: chapterKey,
            chapterStartOffset: chapterStartOffset,
            pageLength: length
        )
    }

    // MARK: Coordinator

    final class Coordinator: NSObject, UITextViewDelegate, UIGestureRecognizerDelegate {
        var parent: SelectableReaderTextView
        weak var textView: SelectableBodyTextView?

        var appliedSignature = "\u{0}never"
        var appliedPageIndex = Int.min
        var suppressSelectionEvents = false
        var lastClearToken = 0

        private var dismissTap: UITapGestureRecognizer?
        private var highlightTap: UITapGestureRecognizer?
        private var notePenTap: UITapGestureRecognizer?
        private var pencilRecognizer: PencilHighlightGestureRecognizer?
        var lastPencilCancelToken = Int.min
        private var menuRectInWindow: CGRect = .zero

        init(_ parent: SelectableReaderTextView) {
            self.parent = parent
        }

        // MARK: 选区

        func textViewDidChangeSelection(_ textView: UITextView) {
            guard !suppressSelectionEvents else { return }
            let range = textView.selectedRange
            guard range.location != NSNotFound else {
                parent.onSelectionChange(nil)
                return
            }
            if range.length == 0 {
                parent.onSelectionChange(nil)
            } else if let info = selectionInfo(for: range) {
                parent.onSelectionChange(info)
            }
        }

        func textView(_ textView: UITextView, editMenuForTextIn range: NSRange,
                      suggestedActions: [UIMenuElement]) -> UIMenu? {
            // 系统编辑菜单一律不弹，改由 SwiftUI 的玻璃菜单承担。
            nil
        }

        // MARK: 内部链接（目录章节 / 脚注）

        func textView(_ textView: UITextView, shouldInteractWith URL: URL,
                      in characterRange: NSRange, interaction: UITextItemInteraction) -> Bool {
            parent.onOpenLink(URL)
            return false
        }

        @available(iOS 17.0, *)
        func textView(_ textView: UITextView, primaryActionFor textItem: UITextItem,
                      defaultAction: UIAction) -> UIAction? {
            if case .link(let url) = textItem.content {
                return UIAction { [weak self] _ in
                    self?.parent.onOpenLink(url)
                }
            }
            return defaultAction
        }

        // MARK: 轻点已高亮文字

        func installHighlightTap(on view: UITextView) {
            guard highlightTap == nil else { return }
            let tap = UITapGestureRecognizer(target: self, action: #selector(handleHighlightTap(_:)))
            // 与 UITextView 自身的点按/长按并行，不吞掉触摸，选区与拉杆保持原样。
            tap.cancelsTouchesInView = false
            tap.delaysTouchesEnded = false
            tap.delegate = self
            view.addGestureRecognizer(tap)
            highlightTap = tap
        }

        /// 轻点笔记首字笔形图标：与 highlightTap 同一套并行手势，只在图标矩形内参与识别。
        func installNotePenTap(on view: UITextView) {
            guard notePenTap == nil else { return }
            let tap = UITapGestureRecognizer(target: self, action: #selector(handleNotePenTap(_:)))
            tap.cancelsTouchesInView = false
            tap.delaysTouchesEnded = false
            tap.delegate = self
            view.addGestureRecognizer(tap)
            notePenTap = tap
        }

        // MARK: Pencil 划线高亮

        /// 独立 Pencil recognizer：只吃 .pencil，手指与系统选字完全不经过它。
        func installPencilHighlight(on view: SelectableBodyTextView) {
            guard pencilRecognizer == nil else { return }
            let recognizer = PencilHighlightGestureRecognizer()
            recognizer.onPreviewChange = { [weak view] rects in
                view?.updatePencilPreview(rects)
            }
            recognizer.onCommit = { [weak self] range in
                guard let self else { return }
                self.parent.onPencilHighlight(range)
            }
            recognizer.selectionConflictCheck = { [weak self, weak view] in
                // 菜单/系统选字正在进行时，让位给现有选择链路，Pencil 不抢注。
                guard let self else { return true }
                if self.parent.menuVisible || self.parent.highlightMenuActive { return true }
                guard let view else { return true }
                return view.selectedRange.length > 0
            }
            recognizer.onStrokeActivityChange = { [weak self] active in
                // Pencil 笔迹期间锁住 SwiftUI 的翻页拖动/轻点（否则一笔横向划线
                // 会被整页 DragGesture 当成翻页）。手指完全不受影响。
                self?.parent.onPencilActivityChange(active)
            }
            view.addGestureRecognizer(recognizer)
            pencilRecognizer = recognizer
        }

        func cancelPencilStroke(_ reason: PencilStrokeCancelReason) {
            pencilRecognizer?.cancelStroke(reason)
        }

        func updatePencilLayoutToken(_ token: String) {
            pencilRecognizer?.layoutToken = token
        }

        @objc private func handleHighlightTap(_ recognizer: UITapGestureRecognizer) {
            guard recognizer.state == .ended else { return }
            guard let textView, let stored = textView.text, !stored.isEmpty else { return }
            // 正在拖选 / 已有选区时完全不碰 UIKit 的选区状态。
            guard textView.selectedRange.length == 0 else { return }
            let point = recognizer.location(in: textView)
            // 笔形图标压在高亮文字上：这一下属于「打开笔记」，不再弹高亮菜单。
            guard textView.notePenAnchor(at: point) == nil else { return }
            guard let hit = highlightRange(at: point),
                  let info = selectionInfo(for: hit.range) else { return }
            parent.onHighlightTap(hit.highlight, info)
        }

        /// 笔形图标命中 → 打开该笔记的查看/编辑面板（面板由 SwiftUI 侧 present）。
        @objc private func handleNotePenTap(_ recognizer: UITapGestureRecognizer) {
            guard recognizer.state == .ended else { return }
            guard let textView, let stored = textView.text, !stored.isEmpty else { return }
            guard textView.selectedRange.length == 0 else { return }
            let point = recognizer.location(in: textView)
            guard let anchor = textView.notePenAnchor(at: point),
                  let note = parent.notes.first(where: { $0.id == anchor.noteID }) else { return }
            let length = (stored as NSString).length
            guard let range = parent.pageRange(for: note.locator, length: length),
                  range.location >= 0, range.location < length,
                  range.length > 0,
                  let info = selectionInfo(for: range) else { return }
            parent.onNoteIconTap(note, info)
        }

        /// 点按位置对应的高亮项：按字符位置判断是否落在 pageRange 内。
        private func highlightRange(at point: CGPoint) -> (highlight: BookHighlight, range: NSRange)? {
            guard let textView, let stored = textView.text else { return nil }
            let length = (stored as NSString).length
            guard length > 0, let offset = characterOffset(at: point, in: textView) else { return nil }

            var best: (highlight: BookHighlight, range: NSRange)?
            for highlight in parent.highlights {
                guard let range = parent.pageRange(for: highlight.locator, length: length) else { continue }
                guard NSLocationInRange(offset, range) else { continue }
                // 重叠高亮取最短的一段，命中更精确。
                if let current = best, current.range.length <= range.length { continue }
                best = (highlight, range)
            }
            return best
        }

        /// 点落在哪个字符上。点在行尾空白 / 行间空白（没有字形）时返回 nil，
        /// 避免把「点在高亮旁边」误判成点在高亮上。
        private func characterOffset(at point: CGPoint, in textView: UITextView) -> Int? {
            guard let stored = textView.text else { return nil }
            let length = (stored as NSString).length
            guard length > 0 else { return nil }

            let manager = textView.layoutManager
            let container = textView.textContainer
            let inset = textView.textContainerInset
            if manager.numberOfGlyphs == 0 {
                manager.ensureLayout(for: container)
            }
            guard manager.numberOfGlyphs > 0 else { return nil }

            let pointInContainer = CGPoint(x: point.x - inset.left, y: point.y - inset.top)
            var fraction: CGFloat = 0
            let glyphIndex = manager.glyphIndex(
                for: pointInContainer,
                in: container,
                fractionOfDistanceThroughGlyph: &fraction
            )
            guard glyphIndex < manager.numberOfGlyphs else { return nil }

            let glyphRect = manager
                .boundingRect(forGlyphRange: NSRange(location: glyphIndex, length: 1), in: container)
                .offsetBy(dx: inset.left, dy: inset.top)
            guard glyphRect.insetBy(dx: -1, dy: -2).contains(point) else { return nil }

            let index = manager.characterIndexForGlyph(at: glyphIndex)
            guard index >= 0, index < length else { return nil }
            return index
        }

        func selectionInfo(for range: NSRange) -> ReaderTextSelection? {
            guard let textView, let stored = textView.text else { return nil }
            let length = (stored as NSString).length
            guard range.length > 0, range.location >= 0, range.location + range.length <= length else { return nil }

            var rects: [CGRect] = []
            if let start = textView.position(from: textView.beginningOfDocument, offset: range.location),
               let end = textView.position(from: start, offset: range.length),
               let textRange = textView.textRange(from: start, to: end) {
                for selectionRect in textView.selectionRects(for: textRange) {
                    let rect = selectionRect.rect
                    if rect.width > 0.5 || rect.height > 0.5 {
                        rects.append(rect)
                    }
                }
            }

            var union = CGRect.null
            for rect in rects { union = union.union(rect) }
            if union.isNull {
                var lineHeight: CGFloat = 20
                if let attributed = textView.attributedText, attributed.length > 0,
                   let font = attributed.attribute(.font, at: 0, effectiveRange: nil) as? UIFont {
                    lineHeight = font.lineHeight
                }
                union = CGRect(x: 0, y: 0, width: max(textView.bounds.width, 1), height: lineHeight)
            }

            let selectedText = (stored as NSString).substring(with: range)
            return ReaderTextSelection(
                range: range,
                text: selectedText,
                rect: union,
                visibleRect: visibleContainerRect(for: textView),
                containerSize: textView.bounds.size
            )
        }

        private func visibleContainerRect(for textView: UITextView) -> CGRect {
            guard let window = textView.window else {
                return CGRect(origin: .zero, size: textView.bounds.size)
            }
            let insets = window.safeAreaInsets
            let windowRect = CGRect(
                x: 0,
                y: insets.top,
                width: window.bounds.width,
                height: max(0, window.bounds.height - insets.top - insets.bottom)
            )
            return textView.convert(windowRect, from: nil)
        }

        // MARK: 菜单外点按收起

        func updateMenuOverlay(visible: Bool, rect: CGRect?) {
            guard let textView else { return }
            guard visible, let rect, let window = textView.window else {
                removeDismissTap()
                return
            }
            menuRectInWindow = textView.convert(rect, to: window)
            if dismissTap == nil {
                let tap = UITapGestureRecognizer(target: self, action: #selector(handleOutsideTap(_:)))
                tap.cancelsTouchesInView = false
                tap.delegate = self
                window.addGestureRecognizer(tap)
                dismissTap = tap
            }
        }

        private func removeDismissTap() {
            if let dismissTap {
                dismissTap.view?.removeGestureRecognizer(dismissTap)
            }
            dismissTap = nil
        }

        @objc private func handleOutsideTap(_ recognizer: UITapGestureRecognizer) {
            guard recognizer.state == .ended || recognizer.state == .recognized else { return }
            parent.onOutsideTap()
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            if gestureRecognizer === notePenTap {
                // 只有落在笔形图标矩形里的点按才让这个识别器参与：普通轻点 / 选字 /
                // 翻页区完全不经过它，图标之外的行为保持原样。
                guard let textView, !textView.text.isEmpty,
                      textView.selectedRange.length == 0 else { return false }
                return textView.notePenAnchor(at: touch.location(in: textView)) != nil
            }

            if gestureRecognizer === highlightTap {
                // 只有真的落在高亮文字上的点按才让这个识别器参与：
                // 普通文字的轻点完全不经过它，选区 / 拉杆 / 复制 / 共享保持原样。
                guard let textView, let stored = textView.text, !stored.isEmpty,
                      textView.selectedRange.length == 0 else { return false }
                let point = touch.location(in: textView)
                if textView.notePenAnchor(at: point) != nil { return false }
                return highlightRange(at: point) != nil
            }

            guard let dismissTap, gestureRecognizer === dismissTap, let view = gestureRecognizer.view else {
                return true
            }
            let point = touch.location(in: view)
            if menuRectInWindow.contains(point) { return false }

            // 「已高亮」菜单在场时，落在高亮文字上的轻点交给 highlightTap 重新定位菜单，
            // 不让外点手势把它关掉（两个识别器会并行识别，先后顺序不可控）。
            if parent.highlightMenuActive, let textView, textView.selectedRange.length == 0 {
                let pointInText = textView.convert(point, from: view)
                if highlightRange(at: pointInText) != nil { return false }
            }
            return true
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            // 只放开新增的轻点识别器，其余手势关系保持系统默认。
            gestureRecognizer === highlightTap || otherGestureRecognizer === highlightTap
                || gestureRecognizer === notePenTap || otherGestureRecognizer === notePenTap
        }

        func tearDown() {
            // 视图被移除/页面重建：进行中的 Pencil 笔迹一律作废，不提交。
            pencilRecognizer?.cancelStroke(.viewTornDown)
            if let pencilRecognizer {
                pencilRecognizer.view?.removeGestureRecognizer(pencilRecognizer)
            }
            pencilRecognizer = nil
            removeDismissTap()
            if let highlightTap {
                highlightTap.view?.removeGestureRecognizer(highlightTap)
            }
            highlightTap = nil
            if let notePenTap {
                notePenTap.view?.removeGestureRecognizer(notePenTap)
            }
            notePenTap = nil
        }
    }
}

// MARK: - 文字高度测量

private enum ReaderTextMeasurer {
    static func height(of string: NSAttributedString, width: CGFloat) -> CGFloat {
        guard string.length > 0 else { return 0 }
        let storage = NSTextStorage(attributedString: string)
        let layoutManager = NSLayoutManager()
        let container = NSTextContainer(size: CGSize(width: max(1, width), height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        container.maximumNumberOfLines = 0
        container.lineBreakMode = .byWordWrapping
        layoutManager.addTextContainer(container)
        storage.addLayoutManager(layoutManager)
        layoutManager.ensureLayout(for: container)
        let used = layoutManager.usedRect(for: container)
        return ceil(used.height) + 1
    }
}

// MARK: - Sheet 载荷

private struct ReaderTextSheet: Identifiable {
    enum Kind { case note, editNote, search, translate }
    let id = UUID()
    let kind: Kind
    let selection: ReaderTextSelection
    /// 编辑已有笔记时带上原笔记：按 id 更新，跨页笔记不重算 locator。
    var note: BookNote? = nil
}

// MARK: - 加入笔记

private struct ReaderTextNoteSheet: View {
    let quote: String
    /// 面板标题：新建「加入笔记」，从笔形图标进入的是查看/编辑「笔记」。
    let title: String
    let onSave: (String) -> Void

    @State private var text: String
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Bool

    init(quote: String, existing: String, title: String = "加入笔记", onSave: @escaping (String) -> Void) {
        self.quote = quote
        self.title = title
        self.onSave = onSave
        _text = State(initialValue: existing)
    }

    private var canSave: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("原文")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Text(quote)
                            .font(.system(size: 15))
                            .foregroundStyle(.primary)
                            .lineLimit(8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(12)
                            .background(
                                Color.primary.opacity(0.06),
                                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                            )
                    }

                    ZStack(alignment: .topLeading) {
                        TextEditor(text: $text)
                            .font(.system(size: 16))
                            .scrollContentBackground(.hidden)
                            .padding(8)
                            .frame(minHeight: 160)
                            .background(
                                Color.primary.opacity(0.06),
                                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                            )
                            .focused($focused)
                        if text.isEmpty {
                            Text("写点什么…")
                                .font(.system(size: 16))
                                .foregroundStyle(.tertiary)
                                .padding(.horizontal, 13)
                                .padding(.vertical, 16)
                                .allowsHitTesting(false)
                        }
                    }
                }
                .padding(20)
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("保存") {
                        // 中文输入法在点「保存」的瞬间可能还有未上屏的候选：先收键盘
                        // 让输入法把 marked text 提交进 binding，再在下一拍读 @State。
                        // 旧实现直接读 text，会把拼音字母 / 半截词存成笔记。
                        focused = false
                        DispatchQueue.main.async {
                            onSave(text)
                            dismiss()
                        }
                    }
                    .disabled(!canSave)
                    .fontWeight(.semibold)
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .onAppear { focused = true }
    }
}

// MARK: - 搜索

private struct ReaderTextSearchHit: Identifiable {
    let id: String
    let page: Int
    let prefix: String
    let match: String
    let suffix: String
}

private struct ReaderTextSearchSheet: View {
    let query: String
    let hits: [ReaderTextSearchHit]
    let pageCount: Int
    let onSelect: (Int) -> Void

    @Environment(\.dismiss) private var dismiss

    init(query: String, pages: [String], onSelect: @escaping (Int) -> Void) {
        self.query = query
        self.hits = Self.buildHits(query: query, pages: pages)
        self.pageCount = pages.count
        self.onSelect = onSelect
    }

    var body: some View {
        NavigationStack {
            Group {
                if hits.isEmpty {
                    ContentUnavailableView(
                        "没有找到匹配",
                        systemImage: "magnifyingglass",
                        description: Text("「\(query)」在全书 \(pageCount) 页正文中没有出现。")
                    )
                } else {
                    List {
                        Section {
                            ForEach(hits) { hit in
                                Button {
                                    onSelect(hit.page)
                                    dismiss()
                                } label: {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text("第 \(hit.page + 1) 页")
                                            .font(.system(size: 12, weight: .medium))
                                            .foregroundStyle(.secondary)
                                        Text(line(for: hit))
                                            .lineLimit(1)
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        } header: {
                            Text("「\(query)」共 \(hits.count) 处")
                        }
                    }
                    .listStyle(.insetGrouped)
                }
            }
            .navigationTitle("搜索")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
        }
        .presentationDetents([.large])
    }

    private func line(for hit: ReaderTextSearchHit) -> AttributedString {
        var prefix = AttributedString(hit.prefix)
        prefix.font = .system(size: 15)
        prefix.foregroundColor = .primary

        var match = AttributedString(hit.match)
        match.font = .system(size: 15, weight: .semibold)
        match.foregroundColor = BooksTheme.accent

        var suffix = AttributedString(hit.suffix)
        suffix.font = .system(size: 15)
        suffix.foregroundColor = .primary

        return prefix + match + suffix
    }

    static func buildHits(query: String, pages: [String]) -> [ReaderTextSearchHit] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return [] }

        func clean(_ text: String) -> String {
            text.replacingOccurrences(of: "\u{2028}", with: " ")
                .replacingOccurrences(of: "\u{2029}", with: " ")
                .replacingOccurrences(of: "\n", with: " ")
                .replacingOccurrences(of: "\r", with: " ")
        }

        var hits: [ReaderTextSearchHit] = []
        for (page, pageText) in pages.enumerated() {
            let source = pageText as NSString
            guard source.length > 0 else { continue }
            var searchRange = NSRange(location: 0, length: source.length)
            var found = 0
            while searchRange.length > 0, searchRange.location < source.length {
                let result = source.range(
                    of: needle,
                    options: [.caseInsensitive, .diacriticInsensitive],
                    range: searchRange
                )
                if result.location == NSNotFound { break }

                let lead = 18
                let trail = 26
                let start = max(0, result.location - lead)
                let end = min(source.length, result.location + result.length + trail)

                let prefix = (start > 0 ? "…" : "")
                    + clean(source.substring(with: NSRange(location: start, length: result.location - start)))
                        .trimmingCharacters(in: .whitespaces)
                let suffix = clean(source.substring(with: NSRange(
                    location: result.location + result.length,
                    length: max(0, end - (result.location + result.length))
                ))).trimmingCharacters(in: .whitespaces) + (end < source.length ? "…" : "")

                hits.append(ReaderTextSearchHit(
                    id: "\(page)-\(result.location)",
                    page: page,
                    prefix: prefix,
                    match: clean(source.substring(with: result)),
                    suffix: suffix
                ))

                let next = result.location + max(result.length, 1)
                guard next > searchRange.location else { break }
                searchRange = NSRange(location: next, length: source.length - next)
                found += 1
                if found > 400 { break }
            }
        }
        return hits
    }
}

// MARK: - 翻译

/// iOS 17 的兜底：系统翻译框架（Translation）需要 iOS 18+，这里只说明与提供替代路径。
private struct ReaderTextTranslateUnavailableSheet: View {
    let sourceText: String

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("系统翻译需要 iOS 18 或更新版本")
                            .font(.system(size: 17, weight: .semibold))
                        Text("可以先用「共享」把这段文字发到其它翻译 App，或在系统「翻译」App 里粘贴。")
                            .font(.system(size: 14))
                            .foregroundStyle(.secondary)
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("原文")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.secondary)
                        Text(sourceText)
                            .font(.system(size: 16))
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(14)
                    .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .padding(20)
            }
            .navigationTitle("翻译")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}

@available(iOS 18.0, *)
private struct ReaderTextTranslateSheet: View {
    enum Direction {
        case toEnglish
        case toChinese
    }

    let sourceText: String

    @Environment(\.dismiss) private var dismiss
    @State private var direction: Direction
    @State private var configuration: TranslationSession.Configuration?
    @State private var output: String?
    @State private var errorMessage: String?
    @State private var isWorking = false
    @State private var hasStarted = false

    init(sourceText: String) {
        self.sourceText = sourceText
        _direction = State(initialValue: Self.prefersEnglishTarget(for: sourceText) ? .toEnglish : .toChinese)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    languageBar

                    block(title: "原文") {
                        Text(sourceText)
                            .font(.system(size: 16))
                            .foregroundStyle(.primary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }

                    block(title: "译文") {
                        VStack(alignment: .leading, spacing: 10) {
                            if isWorking {
                                HStack(spacing: 8) {
                                    ProgressView()
                                    Text("正在翻译…")
                                        .font(.system(size: 15))
                                        .foregroundStyle(.secondary)
                                }
                            } else if let output {
                                Text(output)
                                    .font(.system(size: 16))
                                    .foregroundStyle(.primary)
                                    .textSelection(.enabled)
                            } else if let errorMessage {
                                VStack(alignment: .leading, spacing: 10) {
                                    Label {
                                        Text(errorMessage)
                                            .font(.system(size: 14))
                                    } icon: {
                                        Image(systemName: "exclamationmark.triangle")
                                    }
                                    .foregroundStyle(.secondary)
                                    Button("重试") { start(force: true) }
                                        .font(.system(size: 15, weight: .semibold))
                                }
                            } else {
                                Text("等待翻译")
                                    .font(.system(size: 15))
                                    .foregroundStyle(.tertiary)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }

                    Text("由系统「翻译」框架在设备上完成；若语言包未下载，系统会先要求下载。")
                        .font(.footnote)
                        .foregroundStyle(.tertiary)
                }
                .padding(20)
            }
            .navigationTitle("翻译")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .translationTask(configuration) { session in
            await performTranslation(with: session)
        }
        .onAppear {
            guard !hasStarted else { return }
            hasStarted = true
            start(force: false)
        }
    }

    private var languageBar: some View {
        HStack(spacing: 12) {
            Text(sourceName)
                .font(.system(size: 14, weight: .medium))
            Image(systemName: "arrow.right")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.secondary)
            Text(targetName)
                .font(.system(size: 14, weight: .medium))
            Spacer()
            Button {
                direction = (direction == .toEnglish) ? .toChinese : .toEnglish
                start(force: true)
            } label: {
                Label("换方向", systemImage: "arrow.left.arrow.right")
                    .font(.system(size: 13, weight: .medium))
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(Color.primary.opacity(0.06), in: Capsule())
    }

    private func block<Content: View>(title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.secondary)
            content()
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                .background(
                    Color.primary.opacity(0.06),
                    in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                )
        }
    }

    // MARK: 方向 / 语言

    private var sourceName: String { direction == .toEnglish ? "中文" : "英文" }
    private var targetName: String { direction == .toEnglish ? "英文" : "中文" }

    private var sourceLanguage: Locale.Language {
        Locale.Language(identifier: direction == .toEnglish ? "zh-Hans" : "en")
    }

    private var targetLanguage: Locale.Language {
        Locale.Language(identifier: direction == .toEnglish ? "en" : "zh-Hans")
    }

    private static func prefersEnglishTarget(for text: String) -> Bool {
        let scalars = text.unicodeScalars
        guard !scalars.isEmpty else { return true }
        var cjk = 0
        for scalar in scalars {
            let value = scalar.value
            if (0x4E00...0x9FFF).contains(value) || (0x3400...0x4DBF).contains(value)
                || (0x3000...0x303F).contains(value) || (0xFF00...0xFFEF).contains(value) {
                cjk += 1
            }
        }
        return cjk * 2 >= scalars.count
    }

    // MARK: 翻译流程

    private func start(force: Bool) {
        guard force || configuration == nil else { return }
        output = nil
        errorMessage = nil
        isWorking = true
        var config = TranslationSession.Configuration(source: sourceLanguage, target: targetLanguage)
        // invalidate() 让同一个 configuration 也能重新触发 translationTask。
        config.invalidate()
        configuration = config
    }

    @MainActor
    private func performTranslation(with session: TranslationSession) async {
        isWorking = true
        errorMessage = nil
        output = nil

        let availability = LanguageAvailability()
        let status = await availability.status(from: sourceLanguage, to: targetLanguage)
        if status == .unsupported {
            errorMessage = "系统暂不支持\(sourceName)到\(targetName)的翻译。可以换个方向再试。"
            isWorking = false
            return
        }

        do {
            try await session.prepareTranslation()
            let response = try await session.translate(sourceText)
            output = response.targetText
        } catch {
            errorMessage = message(for: error)
        }
        isWorking = false
    }

    private func message(for error: Error) -> String {
        if #available(iOS 26.0, *), let message = messageForAddedCases(error) {
            return message
        }
        switch error {
        case TranslationError.unsupportedLanguagePairing:
            return "系统不支持\(sourceName)与\(targetName)之间的翻译。"
        case TranslationError.unsupportedSourceLanguage:
            return "系统不支持把\(sourceName)作为原文语言。"
        case TranslationError.unsupportedTargetLanguage:
            return "系统不支持把\(targetName)作为译文语言。"
        case TranslationError.unableToIdentifyLanguage:
            return "没能识别这段文字的语言，换一段再试。"
        case TranslationError.nothingToTranslate:
            return "这段文字没有可翻译的内容。"
        default:
            // iOS 26 才新增的 notInstalled / alreadyCancelled 在旧系统上不会出现；
            // 这里按文案兜底，语言包缺失时仍能给出可操作的提示。
            let description = error.localizedDescription
            if description.localizedCaseInsensitiveContains("not installed")
                || description.contains("未安装") || description.contains("没下载") {
                return "\(sourceName)–\(targetName)的语言包还没下载。请在系统「设置 › 翻译」里下载后重试。"
            }
            return "翻译没有完成：\(description)"
        }
    }

    @available(iOS 26.0, *)
    private func messageForAddedCases(_ error: Error) -> String? {
        switch error {
        case TranslationError.notInstalled:
            return "\(sourceName)–\(targetName)的语言包还没下载。请在系统「设置 › 翻译」里下载后重试。"
        case TranslationError.alreadyCancelled:
            return "翻译已取消。"
        default:
            return nil
        }
    }
}
