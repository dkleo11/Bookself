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
        let chapterRanges: [[NSRange]] = book.chapters.map { chapter in
            pageRanges(
                for: attributedString(chapter.text, style: style),
                width: safeWidth,
                height: safeHeight
            )
        }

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

                pages.append(Page(
                    chapterIndex: chapterIndex,
                    chapterTitle: chapter.title,
                    pageInChapter: pageInChapter,
                    pagesInChapter: ranges.count,
                    text: text,
                    links: pageLinks,
                    chapterKey: chapter.key.isEmpty ? "idx/\(chapterIndex)" : chapter.key,
                    startOffset: range.location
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

    static func attributedString(_ text: String, style: Style) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = style.lineSpacing
        paragraph.lineBreakMode = .byWordWrapping
        paragraph.alignment = style.justified ? .justified : .left

        let attributes: [NSAttributedString.Key: Any] = [
            .font: font(style),
            .kern: style.kerning + style.tracking,
            .paragraphStyle: paragraph,
        ]
        return NSAttributedString(string: text, attributes: attributes)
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
