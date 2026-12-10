import Foundation
import UIKit
import os

/// 把 `ParsedBook` 按阅读页的实际排版切成「页」。
///
/// 关键点：测量用的字体 / 行距 / 字距必须和 `SelectableReaderText` 里的
/// `makeAttributedString()` 完全一致，否则分页边界和屏幕上看见的对不上，
/// 又会出现「最后一行被页脚裁掉」。
enum BookPaginator {
    struct Style {
        let fontSize: CGFloat
        let lineSpacing: CGFloat
        let tracking: CGFloat
        let kerning: CGFloat
        let bold: Bool
        let fontFamily: String
        let justified: Bool

        /// 一行的实际高度（字高 + 行距）：分页留白与页脚定位都按它算。
        var lineHeight: CGFloat { BookPaginator.font(self).lineHeight + lineSpacing }
    }

    struct PageLink: Equatable {
        /// 页内的 UTF-16 Range（相对该页文本）。
        let range: NSRange
        /// 全局页号（0 基）。
        let targetPage: Int
        /// 目标锚点在目标页里的字符偏移（用于进入页面后滚动到锚点）。
        let anchorOffsetInPage: Int?
        /// 注释正文：非 nil 时不跳页，由阅读页弹窗显示（Readest 的 noteref 路径）。
        let footnoteText: String?
        /// 图标型 noteref：这 1 个字符画成小图标而不是文字。
        let isIcon: Bool
        /// 图标的 zip 条目路径（可能为 nil：data URI 图标，或条目丢了只剩字节）。
        let iconPath: String?
        /// 图标图片字节：渲染层按它画书中真实位图；为 nil 时回退 SF Symbol 箭头。
        let iconData: Data?

        init(range: NSRange, targetPage: Int, anchorOffsetInPage: Int?,
             footnoteText: String? = nil, isIcon: Bool = false,
             iconPath: String? = nil, iconData: Data? = nil) {
            self.range = range
            self.targetPage = targetPage
            self.anchorOffsetInPage = anchorOffsetInPage
            self.footnoteText = footnoteText
            self.isIcon = isIcon
            self.iconPath = iconPath
            self.iconData = iconData
        }
    }

    /// 一页里的一张图片：`offsetInPage` 是页文本里 U+FFFC 的位置。
    struct PageImage: Equatable {
        let offsetInPage: Int
        let path: String
        let alt: String
        let caption: String
        let data: Data
    }

    struct Page {
        let chapterIndex: Int
        let chapterTitle: String
        let pageInChapter: Int
        let pagesInChapter: Int
        let text: String
        let links: [PageLink]
        /// 章节稳定标识 + 本页在章节文本里的起始 UTF-16 偏移（跨排版定位串用）。
        let chapterKey: String
        let startOffset: Int
        let images: [PageImage]
    }

    struct Result {
        let pages: [Page]
        let chapterStartPage: [Int]
    }

    // MARK: - 主入口

    static func paginate(book: ParsedBook, width: CGFloat, height: CGFloat, style: Style) -> Result {
        let safeWidth = max(width, 1)
        let safeHeight = max(height, 1)

        // 逐章测量（TextKit 线性分容器，比「二分 + 反复布局」快一个量级）。
        // 测量失败（TextKit 给不出可用行范围）时对这一章改用保守估算切页：
        // 页面内不再允许上下滚动，整章一页必然丢字，估算切页至少保证每页装得下。
        let chapterRanges: [[NSRange]] = book.chapters.map { chapter in
            let measured = pageRanges(
                for: attributedString(
                    chapter.text, style: style,
                    width: safeWidth, images: chapter.images,
                    imageMaxHeight: safeHeight
                ),
                width: safeWidth,
                height: safeHeight
            )
            if measured.isEmpty, !chapter.text.isEmpty {
                return estimatedRanges(for: chapter.text, width: safeWidth, height: safeHeight, style: style)
            }
            return measured
        }
        return assemble(book: book, chapterRanges: chapterRanges)
    }

    /// 整本书的保守估算分页：真实分页结果为空（或调用方拿到异常结果）时使用。
    /// 参数口径与 `paginate` 相同，`height` 是正文框可用高度（调用方已扣页底余量）。
    static func estimatedPaginate(book: ParsedBook, width: CGFloat, height: CGFloat, style: Style) -> Result {
        let safeWidth = max(width, 1)
        let safeHeight = max(height, 1)
        let chapterRanges: [[NSRange]] = book.chapters.map { chapter in
            guard !chapter.text.isEmpty else { return [] }
            return estimatedRanges(for: chapter.text, width: safeWidth, height: safeHeight, style: style)
        }
        return assemble(book: book, chapterRanges: chapterRanges)
    }

    /// 单个章节的保守估算切页：字符宽度按「字号 + 字距 + 字偶距」再放大 15%，
    /// 行高用真实字体度量（与分页/渲染同一款字）。偏大的宽度估算只会让每页字数更少，
    /// 不会让正文溢出可视区。
    private static func estimatedRanges(
        for text: String, width: CGFloat, height: CGFloat, style: Style
    ) -> [NSRange] {
        let lineHeight = ceil(font(style).lineHeight + style.lineSpacing)
        let characterWidth = style.fontSize * 1.15 + abs(style.kerning) + abs(style.tracking)
        return ReaderPageLogic.estimatedPageRanges(
            text: text,
            textWidth: width,
            textHeight: height,
            lineHeight: lineHeight,
            characterWidth: characterWidth
        ).ranges
    }

    /// 页范围 → 完整的 `Page`（链接、锚点、插图、章节 key / 章内起点都在这里换算）。
    /// 正常分页与估算分页共用，避免两条路径对 locator / 插图的口径分叉。
    private static func assemble(book: ParsedBook, chapterRanges: [[NSRange]]) -> Result {
        var chapterStartPage: [Int] = []
        var running = 0
        for ranges in chapterRanges {
            chapterStartPage.append(running)
            running += ranges.count
        }

        func pageIndex(chapter: Int, offset: Int) -> (page: Int, offsetInPage: Int)? {
            guard chapter >= 0, chapter < chapterRanges.count else { return nil }
            let ranges = chapterRanges[chapter]
            guard let first = ranges.first else { return nil }
            if offset <= first.location { return (chapterStartPage[chapter], 0) }
            if let index = ranges.firstIndex(where: { index in
                let end = NSMaxRange(index)
                return offset >= index.location && offset < end
            }) {
                return (chapterStartPage[chapter] + index, offset - ranges[index].location)
            }
            // 落在章末之后：归到最后一页
            let last = ranges.count - 1
            return (chapterStartPage[chapter] + last, max(0, offset - ranges[last].location))
        }

        var pages: [Page] = []
        pages.reserveCapacity(running)

        for (chapterIndex, chapter) in book.chapters.enumerated() {
            let ranges = chapterRanges[chapterIndex]
            for (pageInChapter, range) in ranges.enumerated() {
                let text = (chapter.text as NSString).substring(with: range)

                var pageLinks: [PageLink] = []
                for link in chapter.links {
                    let clipped = NSIntersectionRange(link.range, range)
                    guard clipped.length > 0 else { continue }

                    // 注释：弹窗显示正文；面板里的「跳到注释」仍用目标页/锚点。
                    // 目标在 linear=no 文档里时 targetChapter 可能是 nil → targetPage = -1，只弹窗。
                    if let footnote = link.footnoteText, !footnote.isEmpty {
                        var notePage = -1
                        var noteAnchorOffset: Int?
                        if let targetChapter = link.targetChapter,
                           targetChapter >= 0, targetChapter < book.chapters.count {
                            notePage = chapterStartPage[targetChapter]
                            if let anchor = link.anchor,
                               let offset = book.chapters[targetChapter].anchors[anchor],
                               let resolved = pageIndex(chapter: targetChapter, offset: offset) {
                                notePage = resolved.page
                                noteAnchorOffset = resolved.offsetInPage
                            }
                        }
                        pageLinks.append(PageLink(
                            range: NSRange(location: clipped.location - range.location, length: clipped.length),
                            targetPage: notePage,
                            anchorOffsetInPage: noteAnchorOffset,
                            footnoteText: footnote,
                            isIcon: link.hasIcon,
                            iconPath: link.iconPath,
                            iconData: link.iconData
                        ))
                        continue
                    }

                    guard let targetChapter = link.targetChapter,
                          targetChapter >= 0, targetChapter < book.chapters.count else { continue }

                    var targetPage = chapterStartPage[targetChapter]
                    var anchorOffsetInPage: Int?
                    if let anchor = link.anchor,
                       let offset = book.chapters[targetChapter].anchors[anchor],
                       let resolved = pageIndex(chapter: targetChapter, offset: offset) {
                        targetPage = resolved.page
                        anchorOffsetInPage = resolved.offsetInPage
                    }

                    pageLinks.append(PageLink(
                        range: NSRange(location: clipped.location - range.location, length: clipped.length),
                        targetPage: targetPage,
                        anchorOffsetInPage: anchorOffsetInPage
                    ))
                }

                var pageImages: [PageImage] = []
                for image in chapter.images
                where image.offset >= range.location && image.offset < NSMaxRange(range) {
                    pageImages.append(PageImage(
                        offsetInPage: image.offset - range.location,
                        path: image.path,
                        alt: image.alt,
                        caption: image.caption,
                        data: image.data
                    ))
                }

                pages.append(Page(
                    chapterIndex: chapterIndex,
                    chapterTitle: chapter.title,
                    pageInChapter: pageInChapter,
                    pagesInChapter: ranges.count,
                    text: text,
                    links: pageLinks,
                    chapterKey: chapter.key.isEmpty ? "idx/\(chapterIndex)" : chapter.key,
                    startOffset: range.location,
                    images: pageImages
                ))
            }
        }

        return Result(pages: pages, chapterStartPage: chapterStartPage)
    }

    /// 单章按页切分（也供纯逻辑探针调用）。
    static func pageRanges(for attributed: NSAttributedString, width: CGFloat, height: CGFloat) -> [NSRange] {
        guard attributed.length > 0 else { return [] }

        let storage = NSTextStorage(attributedString: attributed)
        let layoutManager = NSLayoutManager()
        storage.addLayoutManager(layoutManager)

        var ranges: [NSRange] = []
        var consumed = 0

        while consumed < attributed.length {
            let container = NSTextContainer(size: CGSize(width: max(width, 1), height: max(height, 1)))
            container.lineFragmentPadding = 0
            container.lineBreakMode = .byWordWrapping
            container.widthTracksTextView = false
            layoutManager.addTextContainer(container)
            layoutManager.ensureLayout(for: container)

            let glyphRange = layoutManager.glyphRange(for: container)
            guard glyphRange.length > 0 else { break }
            let charRange = layoutManager.characterRange(forGlyphRange: glyphRange, actualGlyphRange: nil)
            guard charRange.length > 0, charRange.location >= consumed else { break }

            ranges.append(charRange)
            consumed = NSMaxRange(charRange)
        }

        if ranges.isEmpty {
            ranges = [NSRange(location: 0, length: attributed.length)]
        }
        // 最后一段余量并进最后一页，保证「不丢字」。
        if let last = ranges.last, NSMaxRange(last) < attributed.length {
            ranges[ranges.count - 1] = NSRange(location: last.location, length: attributed.length - last.location)
        }
        return ranges
    }

    // MARK: - 排版属性（必须与正文视图一致）

    static func attributedString(_ text: String, style: Style, width: CGFloat = 0,
                                 images: [ParsedImage] = [],
                                 imageMaxHeight: CGFloat = 420,
                                 captionColor: UIColor = .secondaryLabel) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = style.lineSpacing
        paragraph.lineBreakMode = .byWordWrapping
        paragraph.alignment = style.justified ? .justified : .left

        let attributes: [NSAttributedString.Key: Any] = [
            .font: font(style),
            .kern: style.kerning + style.tracking,
            .paragraphStyle: paragraph,
        ]

        let string = NSMutableAttributedString(string: text)
        // 图片占位符 U+FFFC 换成 attachment：分页器按图片的真实高度分行，
        // 渲染端用同一个 `imageAttachment`，两边边界才对得上。图注并进同一个
        // attachment（一个 glyph），分页不可能把图片和它拆到两页。
        if !images.isEmpty {
            let ns = string.string as NSString
            for image in images.sorted(by: { $0.offset > $1.offset }) {
                guard image.offset >= 0, image.offset < ns.length,
                      ns.character(at: image.offset) == 0xFFFC else { continue }
                let attachmentString = NSAttributedString(
                    attachment: imageAttachment(
                        data: image.data,
                        caption: image.caption,
                        maxWidth: width,
                        maxHeight: imageMaxHeight,
                        captionColor: captionColor
                    )
                )
                string.replaceCharacters(in: NSRange(location: image.offset, length: 1),
                                         with: attachmentString)
            }
        }
        string.addAttributes(attributes, range: NSRange(location: 0, length: string.length))
        return string
    }

    /// 图片显示尺寸的唯一口径：分页测量与正文渲染共用，避免「分页留了 3 行、渲染占 4 行」。
    /// 宽度不超过版心；高度按原始比例缩放并受**本次页高**约束，超过页高的图会让
    /// TextKit 放不进一页，分页器退化成「整章一页」，最后被裁掉半章。
    /// 图注和图片合成同一个 attachment：尺寸 = 图片 + 间距 + 图注文字高度。
    static func imageAttachment(
        data: Data,
        caption: String = "",
        maxWidth: CGFloat,
        maxHeight: CGFloat = 420,
        captionColor: UIColor = .secondaryLabel
    ) -> NSTextAttachment {
        let attachment = NSTextAttachment()
        guard let image = UIImage(data: data) else { return attachment }
        let natural = image.size
        guard natural.width > 0, natural.height > 0 else { return attachment }

        let cap = maxWidth > 1 ? maxWidth : natural.width
        let widthScale = min(1, cap / natural.width)
        let limit = maxHeight > 1 ? maxHeight : 420
        let captionText = caption.trimmingCharacters(in: .whitespacesAndNewlines)
        let captionFont = UIFont.systemFont(ofSize: 12)
        let captionParagraph = NSMutableParagraphStyle()
        captionParagraph.alignment = .center
        captionParagraph.lineBreakMode = .byWordWrapping
        let captionAttributes: [NSAttributedString.Key: Any] = [
            .font: captionFont,
            .foregroundColor: captionColor,
            .paragraphStyle: captionParagraph,
        ]
        // 图注最多占页高 45%：极端长图注也不能把「图片 + 图注」顶出整页高度。
        let rawCaptionHeight: CGFloat = captionText.isEmpty ? 0 : ceil(
            (captionText as NSString).boundingRect(
                with: CGSize(width: cap, height: .greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                attributes: captionAttributes,
                context: nil
            ).height
        )
        let captionHeight = min(rawCaptionHeight, max(captionFont.lineHeight, limit * 0.45))
        let gap: CGFloat = captionText.isEmpty ? 0 : 6
        // 图片可用的高度 = 页高预算 - 图注占位；绝不让合成后的 attachment 高于页高。
        let availableImageHeight = max(8, limit - captionHeight - gap)
        let heightScale = min(widthScale, availableImageHeight / natural.height)
        let displaySize = CGSize(
            width: floor(natural.width * heightScale),
            height: floor(natural.height * heightScale)
        )

        guard !captionText.isEmpty else {
            attachment.image = image
            attachment.bounds = CGRect(origin: .zero, size: displaySize)
            return attachment
        }
        return CaptionedImageAttachment(
            image: image,
            caption: captionText,
            imageSize: displaySize,
            captionWidth: cap,
            captionFont: captionFont,
            captionColor: captionColor,
            captionHeight: captionHeight,
            gap: gap
        )
    }

    static func font(_ style: Style) -> UIFont {
        ReaderFontLibrary.shared.resolve(
            familyKey: style.fontFamily, bold: style.bold, size: style.fontSize
        ).font
    }

    /// 字体家族 key → 实际可用的 PostScript 名；返回 nil 表示这个家族在当前设备/安装上
    /// 确实不可用（含「用户选了需要导入的字体，但本机没有文件」）。
    /// 分页器、正文渲染、预览三处都通过 `font(_:)` 取字体，保证测量与显示是同一款字。
    static func postScriptName(forFamily family: String, bold: Bool) -> String? {
        let resolution = ReaderFontLibrary.shared.resolve(familyKey: family, bold: bold, size: 12)
        guard !resolution.isFallback, resolution.source != .systemDefault else { return nil }
        return resolution.font.fontName
    }

    /// 这个字体家族在当前安装上是否有真实字形可用（用于菜单可用性判断）。
    /// 已导入的字体只要文件还在、注册成功，就返回 true；文件被删除后立刻变回 false。
    static func isFamilyAvailable(_ family: String) -> Bool {
        ReaderFontLibrary.shared.isAvailable(familyKey: family)
    }
}

/// 图片 + figcaption 合成一个 attachment：它们共享同一个 glyph 与同一个高度，
/// TextKit 分页只能整块放页内，不会把图片留在上一页、图注拆到下一页。
private final class CaptionedImageAttachment: NSTextAttachment {
    private let sourceImage: UIImage
    private let caption: NSString
    private let captionAttributes: [NSAttributedString.Key: Any]
    private let imageRect: CGRect
    private let captionRect: CGRect
    private let combinedSize: CGSize
    private var renderedImage: UIImage?

    init(
        image: UIImage,
        caption: String,
        imageSize: CGSize,
        captionWidth: CGFloat,
        captionFont: UIFont,
        captionColor: UIColor,
        captionHeight: CGFloat,
        gap: CGFloat
    ) {
        self.sourceImage = image
        self.caption = caption as NSString
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.lineBreakMode = .byWordWrapping
        self.captionAttributes = [
            .font: captionFont,
            .foregroundColor: captionColor,
            .paragraphStyle: paragraph,
        ]
        let width = max(imageSize.width, captionWidth)
        self.combinedSize = CGSize(width: width, height: imageSize.height + gap + captionHeight)
        self.imageRect = CGRect(
            x: (width - imageSize.width) / 2,
            y: 0,
            width: imageSize.width,
            height: imageSize.height
        )
        self.captionRect = CGRect(
            x: 0,
            y: imageSize.height + gap,
            width: width,
            height: captionHeight
        )
        super.init(data: nil, ofType: nil)
        bounds = CGRect(origin: .zero, size: combinedSize)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func attachmentBounds(
        for textContainer: NSTextContainer?,
        proposedLineFragment lineFrag: CGRect,
        glyphPosition position: CGPoint,
        characterIndex charIndex: Int
    ) -> CGRect {
        CGRect(origin: .zero, size: combinedSize)
    }

    override func image(
        forBounds bounds: CGRect,
        textContainer: NSTextContainer?,
        characterIndex charIndex: Int
    ) -> UIImage? {
        if let renderedImage { return renderedImage }
        let format = UIGraphicsImageRendererFormat.default()
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(size: combinedSize, format: format)
        let image = renderer.image { _ in
            sourceImage.draw(in: imageRect)
            caption.draw(
                with: captionRect,
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                attributes: captionAttributes,
                context: nil
            )
        }
        renderedImage = image
        return image
    }
}
