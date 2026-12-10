import XCTest
import UIKit
@testable import Bookself

/// 图标型 noteref（`<a epub:type="noteref"><img class="epub-footnote"/></a>`）的渲染回归测试，
/// 对齐 Android 的 ImageSpan 实现：
///  · 图标字节按书内条目（含 `../` 相对路径、`%20` 编码、data URI）解析出来；
///  · 有字节时渲染成书中真实位图（宽高比不变、不撑行高、不比一个字更宽）；
///  · 字节缺失 / 解码失败时回退 SF Symbol 箭头，且那 1 个字符仍然可点；
///  · 图标永远不进插图列表，也不会被分页器单独成页。
final class FootnoteIconRenderTests: XCTestCase {
    private var temporaryDirectory: URL!

    override func setUpWithError() throws {
        temporaryDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("FootnoteIconRenderTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: temporaryDirectory)
    }

    // MARK: - Fixtures

    private func makeEPUB(_ entries: [(String, Data)]) throws -> URL {
        let url = temporaryDirectory.appendingPathComponent("book-\(UUID().uuidString).epub")
        try StoredZip.make(entries).write(to: url)
        return url
    }

    private func html(_ text: String) -> Data { Data(text.utf8) }

    private func container() -> String {
        """
        <?xml version="1.0" encoding="UTF-8"?>
        <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
          <rootfiles><rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/></rootfiles>
        </container>
        """
    }

    private func opf() -> String {
        """
        <?xml version="1.0" encoding="UTF-8"?>
        <package version="3.0" xmlns="http://www.idpf.org/2007/opf" unique-identifier="id">
          <metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:title>图标脚注</dc:title></metadata>
          <manifest>
            <item id="c1" href="text/ch1.xhtml" media-type="application/xhtml+xml"/>
            <item id="n1" href="text/notes.xhtml" media-type="application/xhtml+xml"/>
          </manifest>
          <spine>
            <itemref idref="c1"/>
            <itemref idref="n1" linear="no"/>
          </spine>
        </package>
        """
    }

    /// 小尺寸、非方形的 PNG：只有真实位图才能保持 6:18 的宽高比（方形箭头做不到）。
    private func makePNG(width: CGFloat = 6, height: CGFloat = 18) -> Data {
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format)
        let image = renderer.image { context in
            UIColor.systemRed.setFill()
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }
        return image.pngData() ?? Data()
    }

    private func chapterHTML(iconSrc: String) -> String {
        """
        <html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops"><body>
          <p>正文<a epub:type="noteref" href="#icon1"><img src="\(iconSrc)" alt="注释全文" class="epub-footnote"/></a>继续。</p>
          <aside epub:type="footnote" id="icon1">注释正文。</aside>
        </body></html>
        """
    }

    private func parse(_ epub: URL) throws -> ParsedBook {
        try XCTUnwrap(BookFileParser.parseBook(at: epub, format: .epub), "EPUB 解析失败")
    }

    private func iconLinks(in chapter: ParsedChapter) -> [ParsedLink] {
        chapter.links.filter { $0.hasIcon }
    }

    // MARK: - 图标资源路径解析

    func testIconEntryBytesAreDecodedForRenderer() throws {
        let png = makePNG()
        let epub = try makeEPUB([
            ("META-INF/container.xml", html(container())),
            ("OEBPS/content.opf", html(opf())),
            ("OEBPS/text/ch1.xhtml", html(chapterHTML(iconSrc: "../images/marker.png"))),
            ("OEBPS/text/notes.xhtml", html("<html><body></body></html>")),
            ("OEBPS/images/marker.png", png),
        ])
        let ch = try XCTUnwrap(try parse(epub).chapters.first)
        let link = try XCTUnwrap(iconLinks(in: ch).first)
        XCTAssertEqual(link.iconPath, "OEBPS/images/marker.png", "../ 相对路径要归一到 zip 条目")
        let data = try XCTUnwrap(link.iconData, "图标字节必须随链接传给渲染层")
        XCTAssertEqual(Array(data.prefix(4)), [0x89, 0x50, 0x4E, 0x47], "应解码出真实 PNG 字节")
        XCTAssertTrue(ch.images.isEmpty, "图标不能进插图列表")
        XCTAssertEqual(link.range.length, 1, "占位符口径仍是 1 个码元")
    }

    func testPercentEncodedIconEntryStillDecodes() throws {
        let png = makePNG()
        let epub = try makeEPUB([
            ("META-INF/container.xml", html(container())),
            ("OEBPS/content.opf", html(opf())),
            ("OEBPS/text/ch1.xhtml", html(chapterHTML(iconSrc: "../images/marker%20one.png"))),
            ("OEBPS/text/notes.xhtml", html("<html><body></body></html>")),
            ("OEBPS/images/marker one.png", png),
        ])
        let ch = try XCTUnwrap(try parse(epub).chapters.first)
        let link = try XCTUnwrap(iconLinks(in: ch).first)
        XCTAssertNotNil(link.iconPath)
        XCTAssertNotNil(link.iconData, "%20 编码的条目名也要能取到字节")
    }

    func testDataURIIconStaysClickable() throws {
        let base64 = makePNG().base64EncodedString()
        let epub = try makeEPUB([
            ("META-INF/container.xml", html(container())),
            ("OEBPS/content.opf", html(opf())),
            ("OEBPS/text/ch1.xhtml", html(chapterHTML(iconSrc: "data:image/png;base64,\(base64)"))),
            ("OEBPS/text/notes.xhtml", html("<html><body></body></html>")),
        ])
        let ch = try XCTUnwrap(try parse(epub).chapters.first)
        let link = try XCTUnwrap(iconLinks(in: ch).first)
        XCTAssertEqual(link.range.length, 1, "data URI 图标也要留 1 个可点占位符")
        XCTAssertNil(link.iconPath, "data URI 没有 zip 路径")
        XCTAssertNotNil(link.iconData, "data URI 要直接解码成字节")
        XCTAssertTrue(ch.images.isEmpty)
    }

    func testMissingIconEntryKeepsPathAndFallsBackLater() throws {
        // 书里引用了这张图，但 zip 条目丢了：路径仍在（可点），字节为 nil（渲染回退箭头）。
        let epub = try makeEPUB([
            ("META-INF/container.xml", html(container())),
            ("OEBPS/content.opf", html(opf())),
            ("OEBPS/text/ch1.xhtml", html(chapterHTML(iconSrc: "../images/missing.png"))),
            ("OEBPS/text/notes.xhtml", html("<html><body></body></html>")),
        ])
        let ch = try XCTUnwrap(try parse(epub).chapters.first)
        let link = try XCTUnwrap(iconLinks(in: ch).first)
        XCTAssertEqual(link.iconPath, "OEBPS/images/missing.png")
        XCTAssertNil(link.iconData, "条目缺失时没有字节")
        XCTAssertEqual(link.range.length, 1, "图标缺失也要留可点占位符")
        XCTAssertNotNil(link.footnoteText, "图标缺失不影响弹注释")
    }

    // MARK: - 绘制单元

    func testBitmapSpriteKeepsAspectRatioAndFitsLineHeight() throws {
        let font = UIFont.systemFont(ofSize: 17)
        let sprite = try XCTUnwrap(
            ReaderFootnoteIcon.bitmapSprite(data: makePNG(width: 6, height: 18), font: font),
            "有效 PNG 必须画出真实位图，而不是回退箭头"
        )
        XCTAssertEqual(sprite.kind, .bitmap)
        XCTAssertEqual(sprite.bounds.width / sprite.bounds.height, 6 / 18, accuracy: 0.02,
                       "必须按书中图标的宽高比绘制")
        XCTAssertLessThanOrEqual(sprite.bounds.width, font.pointSize + 0.01, "图标不能比一个字更宽")
        XCTAssertLessThanOrEqual(sprite.bounds.maxY, font.ascender + 0.01, "图标不能撑高行框")
        XCTAssertGreaterThanOrEqual(sprite.bounds.minY, font.descender - 0.01, "图标不能掉到行框下沿之下")
    }

    func testWideIconIsFittedIntoOneCharacterBox() throws {
        let font = UIFont.systemFont(ofSize: 17)
        let sprite = try XCTUnwrap(ReaderFootnoteIcon.bitmapSprite(data: makePNG(width: 40, height: 10), font: font))
        XCTAssertLessThanOrEqual(sprite.bounds.width, font.pointSize + 0.01)
        XCTAssertEqual(sprite.bounds.width / sprite.bounds.height, 4, accuracy: 0.02, "缩放要等比，不能压扁")
    }

    func testIconSpriteFallsBackToArrowWhenDataIsMissingOrBroken() throws {
        let font = UIFont.systemFont(ofSize: 17)
        let missing = ReaderFootnoteIcon.sprite(for: nil, font: font)
        XCTAssertEqual(missing.kind, .symbol, "没有字节时要回退箭头")
        XCTAssertGreaterThan(missing.image.size.width, 0)

        let broken = ReaderFootnoteIcon.sprite(for: Data("not-an-image".utf8), font: font)
        XCTAssertEqual(broken.kind, .symbol, "解不出图时要回退箭头")
        XCTAssertGreaterThan(broken.image.size.width, 0)
    }

    // MARK: - 组装后的富文本

    func testIconDecorationKeepsOneCharacterAndStaysClickable() throws {
        let text = "正文\u{FFFC}继续。"
        let url = try XCTUnwrap(URL(string: "bookself://open?page=3"))
        let iconRange = NSRange(location: 2, length: 1)
        let paragraph = NSMutableParagraphStyle()

        let withBitmap = SelectableReaderText.makeBodyString(
            text: text,
            links: [ReaderPageLink(range: iconRange, url: url, isIcon: true, iconData: makePNG(width: 6, height: 18))],
            images: [],
            font: .systemFont(ofSize: 17),
            color: .black,
            kerning: 0,
            paragraphStyle: paragraph,
            attachmentWidth: 320,
            attachmentMaxHeight: 400
        )
        XCTAssertEqual(withBitmap.length, (text as NSString).length, "占位符仍是 1 个码元")
        let attachment = try XCTUnwrap(
            withBitmap.attribute(.attachment, at: iconRange.location, effectiveRange: nil) as? NSTextAttachment
        )
        XCTAssertEqual(attachment.bounds.width / attachment.bounds.height, 6 / 18, accuracy: 0.02,
                       "attachment 必须是书中位图（保持宽高比），不是方形箭头")
        XCTAssertEqual(withBitmap.attribute(.link, at: iconRange.location, effectiveRange: nil) as? URL, url,
                       "图标字符必须仍然可点")

        let fallback = SelectableReaderText.makeBodyString(
            text: text,
            links: [ReaderPageLink(range: iconRange, url: url, isIcon: true, iconData: nil)],
            images: [],
            font: .systemFont(ofSize: 17),
            color: .black,
            kerning: 0,
            paragraphStyle: paragraph,
            attachmentWidth: 320,
            attachmentMaxHeight: 400
        )
        XCTAssertEqual(fallback.length, (text as NSString).length)
        XCTAssertNotNil(fallback.attribute(.attachment, at: iconRange.location, effectiveRange: nil),
                        "回退也必须画一个箭头，不能留豆腐块")
        XCTAssertEqual(fallback.attribute(.link, at: iconRange.location, effectiveRange: nil) as? URL, url,
                       "回退后仍然可点")
    }

    func testIllustrationAttachmentStillWorksNextToIcon() throws {
        let text = "正文\u{FFFC}继续\u{FFFC}。"
        let iconRange = NSRange(location: 2, length: 1)
        // 第二张是普通插图（带图注），必须仍然走图片 attachment。
        let imageOffset = 5
        let url = try XCTUnwrap(URL(string: "bookself://open?page=3"))
        let string = SelectableReaderText.makeBodyString(
            text: text,
            links: [ReaderPageLink(range: iconRange, url: url, isIcon: true, iconData: makePNG())],
            images: [ReaderPageImage(offset: imageOffset, data: makePNG(width: 80, height: 60), alt: "图", caption: "图注")],
            font: .systemFont(ofSize: 17),
            color: .black,
            kerning: 0,
            paragraphStyle: NSMutableParagraphStyle(),
            attachmentWidth: 320,
            attachmentMaxHeight: 400
        )
        XCTAssertEqual(string.length, (text as NSString).length)
        let illustration = try XCTUnwrap(
            string.attribute(.attachment, at: imageOffset, effectiveRange: nil) as? NSTextAttachment
        )
        XCTAssertGreaterThan(illustration.bounds.height, 17, "插图的 attachment 高度不能被图标的 1em 口径影响")
    }

    // MARK: - 真实样书（样本外验证，设置 BOOKSELF_ICON_SNAPSHOT=<epub 路径> 才跑）

    /// 样本书 `猫的多元宇宙.epub`：190 处图标型 noteref，全部要能取到真实图标字节。
    func testSampleBookIconNoterefsDecodeAllBits() throws {
        let path = ProcessInfo.processInfo.environment["BOOKSELF_ICON_SNAPSHOT"]
            ?? "/tmp/BookselfIconSample.epub"
        guard FileManager.default.fileExists(atPath: path) else {
            throw XCTSkip("样本书不在 \(path)，设置 BOOKSELF_ICON_SNAPSHOT 或先拷贝到 /tmp/BookselfIconSample.epub")
        }
        let book = try XCTUnwrap(BookFileParser.parseBook(at: URL(fileURLWithPath: path), format: .epub))
        let links = book.chapters.flatMap { $0.links }.filter { $0.hasIcon }
        XCTAssertGreaterThanOrEqual(links.count, 190, "样本书应有 190 处图标型 noteref，实际 \(links.count)")
        let decoded = links.filter { ($0.iconData?.count ?? 0) > 0 }
        XCTAssertEqual(decoded.count, links.count, "每个图标都要解出字节（缺失 \(links.count - decoded.count) 个）")
        let illustrations = book.chapters.flatMap { $0.images }
        XCTAssertFalse(illustrations.contains { $0.path.contains("image_028") && $0.data.isEmpty })
    }

    /// 用真实样书的一页渲染成 PNG：图标必须是书中位图（与回退箭头并排对比）。
    func testSampleBookPageRendersIconBitmap() throws {
        let path = ProcessInfo.processInfo.environment["BOOKSELF_ICON_SNAPSHOT"]
            ?? "/tmp/BookselfIconSample.epub"
        guard FileManager.default.fileExists(atPath: path) else {
            throw XCTSkip("样本书不在 \(path)，设置 BOOKSELF_ICON_SNAPSHOT 或先拷贝到 /tmp/BookselfIconSample.epub")
        }
        let book = try XCTUnwrap(BookFileParser.parseBook(at: URL(fileURLWithPath: path), format: .epub))
        let style = BookPaginator.Style(
            fontSize: 17, lineSpacing: 5, tracking: 0, kerning: 0,
            bold: false, fontFamily: "system", justified: false
        )
        let size = CGSize(width: 340, height: 560)
        let paginated = BookPaginator.paginate(book: book, width: size.width, height: size.height, style: style)
        guard let page = paginated.pages.first(where: { p in
            p.links.contains { $0.isIcon && $0.iconData != nil }
        }) else { return XCTFail("样本书没有带图标的分页") }
        let font = BookPaginator.font(style)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = style.lineSpacing

        func render(useBitmap: Bool) throws -> URL {
            let links = page.links.compactMap { link -> ReaderPageLink? in
                guard link.isIcon, link.footnoteText != nil else { return nil }
                let url = URL(string: "bookself://note?page=\(link.targetPage)")!
                return ReaderPageLink(range: link.range, url: url, isIcon: true,
                                      iconData: useBitmap ? link.iconData : nil)
            }
            let images = page.images.map {
                ReaderPageImage(offset: $0.offsetInPage, data: $0.data, alt: $0.alt, caption: $0.caption)
            }
            let text = SelectableReaderText.makeBodyString(
                text: page.text, links: links, images: images, font: font, color: .black,
                kerning: 0, paragraphStyle: paragraph,
                attachmentWidth: size.width,
                attachmentMaxHeight: size.height - ceil((font.lineHeight + style.lineSpacing) * 2)
            )
            let view = UITextView(frame: CGRect(origin: .zero, size: size))
            view.backgroundColor = .white
            view.textContainerInset = .zero
            view.textContainer.lineFragmentPadding = 0
            view.attributedText = text
            let format = UIGraphicsImageRendererFormat.default()
            format.scale = 2
            let image = UIGraphicsImageRenderer(size: size, format: format).image { _ in
                view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)
            }
            let url = URL(fileURLWithPath: "/tmp/footnote-icon-\(useBitmap ? "bitmap" : "fallback").png")
            try XCTUnwrap(image.pngData()).write(to: url)
            return url
        }
        let bitmapURL = try render(useBitmap: true)
        let fallbackURL = try render(useBitmap: false)
        print("SNAPSHOT bitmap=\(bitmapURL.path) fallback=\(fallbackURL.path)")
    }

    // MARK: - 分页

    func testIconIsNotAnIllustrationAfterPagination() throws {
        let png = makePNG()
        let epub = try makeEPUB([
            ("META-INF/container.xml", html(container())),
            ("OEBPS/content.opf", html(opf())),
            ("OEBPS/text/ch1.xhtml", html(chapterHTML(iconSrc: "../images/marker.png"))),
            ("OEBPS/text/notes.xhtml", html("<html><body></body></html>")),
            ("OEBPS/images/marker.png", png),
        ])
        let book = try parse(epub)
        let style = BookPaginator.Style(
            fontSize: 17, lineSpacing: 4, tracking: 0, kerning: 0,
            bold: false, fontFamily: "system", justified: false
        )
        let result = BookPaginator.paginate(book: book, width: 320, height: 460, style: style)
        let page = try XCTUnwrap(result.pages.first)
        XCTAssertTrue(page.images.isEmpty, "图标不能被分页器当成插图单独成页")
        let iconLink = try XCTUnwrap(page.links.first(where: { $0.isIcon }), "图标链接必须活到渲染层")
        XCTAssertNotNil(iconLink.iconData, "图标字节要一路传到 PageLink")
        XCTAssertEqual((page.text as NSString).character(at: iconLink.range.location), 0xFFFC,
                       "占位符口径不变（U+FFFC 仍是 1 个码元）")
        let chapter = try XCTUnwrap(book.chapters.first)
        XCTAssertEqual(page.text.utf16.count, chapter.text.utf16.count,
                       "单页章节的 UTF-16 长度不能被图标撑多")
    }
}

// MARK: - 最小 stored ZIP 写入器（测试专用）

private enum StoredZip {
    static func make(_ entries: [(String, Data)]) -> Data {
        var output = Data()
        var directory = Data()
        var offsets: [Int] = []

        for (name, data) in entries {
            let nameData = Data(name.utf8)
            let crc = crc32(data)
            offsets.append(output.count)
            output.append(contentsOf: le32(0x0403_4B50))
            output.append(contentsOf: le16(20))
            output.append(contentsOf: le16(0))
            output.append(contentsOf: le16(0))
            output.append(contentsOf: le16(0))
            output.append(contentsOf: le16(0))
            output.append(contentsOf: le32(crc))
            output.append(contentsOf: le32(UInt32(data.count)))
            output.append(contentsOf: le32(UInt32(data.count)))
            output.append(contentsOf: le16(UInt16(nameData.count)))
            output.append(contentsOf: le16(0))
            output.append(nameData)
            output.append(data)
        }

        for (index, entry) in entries.enumerated() {
            let nameData = Data(entry.0.utf8)
            let crc = crc32(entry.1)
            directory.append(contentsOf: le32(0x0201_4B50))
            directory.append(contentsOf: le16(20))
            directory.append(contentsOf: le16(20))
            directory.append(contentsOf: le16(0))
            directory.append(contentsOf: le16(0))
            directory.append(contentsOf: le16(0))
            directory.append(contentsOf: le16(0))
            directory.append(contentsOf: le32(crc))
            directory.append(contentsOf: le32(UInt32(entry.1.count)))
            directory.append(contentsOf: le32(UInt32(entry.1.count)))
            directory.append(contentsOf: le16(UInt16(nameData.count)))
            directory.append(contentsOf: le16(0))
            directory.append(contentsOf: le16(0))
            directory.append(contentsOf: le16(0))
            directory.append(contentsOf: le16(0))
            directory.append(contentsOf: le32(0))
            directory.append(contentsOf: le32(UInt32(offsets[index])))
            directory.append(nameData)
        }

        let directoryOffset = output.count
        output.append(directory)
        output.append(contentsOf: le32(0x0605_4B50))
        output.append(contentsOf: le16(0))
        output.append(contentsOf: le16(0))
        output.append(contentsOf: le16(UInt16(entries.count)))
        output.append(contentsOf: le16(UInt16(entries.count)))
        output.append(contentsOf: le32(UInt32(directory.count)))
        output.append(contentsOf: le32(UInt32(directoryOffset)))
        output.append(contentsOf: le16(0))
        return output
    }

    private static func le16(_ value: UInt16) -> [UInt8] {
        [UInt8(value & 0xFF), UInt8((value >> 8) & 0xFF)]
    }

    private static func le32(_ value: UInt32) -> [UInt8] {
        [UInt8(value & 0xFF), UInt8((value >> 8) & 0xFF),
         UInt8((value >> 16) & 0xFF), UInt8((value >> 24) & 0xFF)]
    }

    private static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0..<8 {
                crc = (crc & 1) != 0 ? (crc >> 1) ^ 0xEDB8_8320 : crc >> 1
            }
        }
        return crc ^ 0xFFFF_FFFF
    }
}
