import PDFKit
import UIKit
import XCTest
@testable import Bookself

/// PDF 封面回归测试：首页渲染、文件名契约、以及「服务器 PDF 下载到本机后」
/// 是否还能被补封面流程看见。
///
/// 背景：iOS 的 `ensureLocalCovers` 以前只按 `CoverStore.canExtract(for:)`
/// （仅认 `Documents/Books/<fileName>`）过滤候选。服务器书的 `fileName` 是 nil，
/// 下载到 `BookCache` 后依然拿不到文件，于是 PDF 永远停在渐变封面。这里锁住
/// 「已下载的服务器书能解析出本机文件」这一判据，以及 PDF 首页确实被渲染。
final class CoverExtractorTests: XCTestCase {
    // MARK: - PDF 首页

    func testPDFCoverRendersFirstPageAndKeepsBookIDFileName() async throws {
        let bookID = UUID()
        // 第一页红、第二页蓝：只有真的渲染第一页，封面才会偏红。
        let pdfURL = try makePDF(pages: [.systemRed, .systemBlue])
        defer { try? FileManager.default.removeItem(at: pdfURL) }

        let name = await CoverStore.makeCover(fromFileAt: pdfURL, bookID: bookID, format: .pdf)
        XCTAssertEqual(name, bookID.uuidString + ".jpg", "封面文件名契约必须仍是 <bookID>.jpg")
        let unwrapped = try XCTUnwrap(name, "PDF 首页没有生成封面")
        let coverURL = CoverStore.fileURL(forCoverNamed: unwrapped)
        defer { try? FileManager.default.removeItem(at: coverURL) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: coverURL.path),
                      "封面应写入 Documents/Covers/<bookID>.jpg")

        let image = try XCTUnwrap(UIImage(contentsOfFile: coverURL.path), "写出的封面不是有效图片")
        // 页面 400×600 → 缩略图 900 宽、1350 高（未超过 1400 的最长边上限，不再二次缩放）。
        XCTAssertEqual(image.size.width, 900, accuracy: 2)
        XCTAssertEqual(image.size.height, 1350, accuracy: 2)

        let average = Self.averageColor(of: image)
        XCTAssertGreaterThan(average.red, 0.5, "封面不是第一页（应偏红）")
        XCTAssertLessThan(average.blue, 0.5, "封面可能渲染到了第二页（偏蓝）")
    }

    func testEPUBCoverIsNotReplacedByPDFPath() async throws {
        // 一个没有封面条目的「zip」：PDF 分支不该被调用，结果应为 nil（调用方退回渐变封面）。
        // 这里只验证「格式分派」：同样的文件按 .epub 解析不会误走 PDFKit 生成图。
        let notAZip = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("cover-not-epub-\(UUID().uuidString).bin")
        try Data(repeating: 0x41, count: 512).write(to: notAZip)
        defer { try? FileManager.default.removeItem(at: notAZip) }

        let bookID = UUID()
        let name = await CoverStore.makeCover(fromFileAt: notAZip, bookID: bookID, format: .epub)
        XCTAssertNil(name)
        XCTAssertFalse(CoverStore.coverFileExists(bookID.uuidString + ".jpg"))
    }

    // MARK: - 服务器书下载后的可见性

    func testDownloadedServerBookResolvesToLocalFile() async throws {
        let remotePath = "/Books/cover-fixture-\(UUID().uuidString).pdf"
        let payload = Data(repeating: 0x25, count: 2048)
        // 走真实 BookCache 写入：证明「下载到本机」之后，补封面流程能拿到这个文件。
        _ = try await BookCache.shared.store(payload, key: remotePath, fileExtension: "pdf")

        var book = Book(title: "服务器 PDF", author: "tester")
        book.origin = .server
        book.remotePath = remotePath
        book.format = .pdf
        book.fileName = nil
        book.remoteShelfIdentity = "smb://example.local:445/share/Books"

        let url = await BookFileLocator.fileURL(for: book)
        let resolved = try XCTUnwrap(
            url,
            "已下载的服务器书必须能解析出本机文件，否则 ensureLocalCovers 永远跳过它"
        )
        XCTAssertEqual(try Data(contentsOf: resolved), payload)
    }

    func testUndownloadedServerBookHasNoLocalFile() async throws {
        var book = Book(title: "未下载", author: "tester")
        book.origin = .server
        book.remotePath = "/Books/never-downloaded-\(UUID().uuidString).pdf"
        book.format = .pdf
        book.fileName = nil

        let url = await BookFileLocator.fileURL(for: book)
        XCTAssertNil(url, "未下载的服务器书不该有本机文件（保持渐变封面）")
        XCTAssertFalse(CoverStore.canExtract(for: book))
    }

    // MARK: - B：未下载 / 未提取封面的 PDF 占位

    func testPDFWithoutCoverShowsPlaceholderBadge() {
        XCTAssertTrue(GeneratedCover.showsPDFBadge(format: .pdf, coverName: nil))
        XCTAssertTrue(GeneratedCover.showsPDFBadge(format: .pdf, coverName: "   "),
                      "空白封面名等同于没有封面")
    }

    func testPDFWithRealCoverDoesNotShowPlaceholderBadge() {
        XCTAssertFalse(GeneratedCover.showsPDFBadge(format: .pdf, coverName: "abc.jpg"))
    }

    func testEPUBWithoutCoverNeverShowsPDFBadge() {
        XCTAssertFalse(GeneratedCover.showsPDFBadge(format: .epub, coverName: nil))
    }

    // MARK: - C：打开服务器 PDF 时下载 + 封面写回

    func testOpenAutoDownloadsOnlyForPDFThatHasNotFailed() {
        XCTAssertTrue(ServerPDFOpenPolicy.autoDownloadsOnOpen(
            format: .pdf, isConfigured: true, previouslyFailed: false
        ))
        XCTAssertFalse(ServerPDFOpenPolicy.autoDownloadsOnOpen(
            format: .pdf, isConfigured: true, previouslyFailed: true
        ), "打开下载失败过一次后不能再自动重试，只能由用户手动重试")
        XCTAssertFalse(ServerPDFOpenPolicy.autoDownloadsOnOpen(
            format: .epub, isConfigured: true, previouslyFailed: false
        ), "EPUB 已有 SMB range 封面，打开不整本下载")
        XCTAssertFalse(ServerPDFOpenPolicy.autoDownloadsOnOpen(
            format: .pdf, isConfigured: false, previouslyFailed: false
        ), "服务器未配置时不能自动下载")
    }

    func testDownloadedPDFBackfillsCoverName() async throws {
        let bookID = UUID()
        let pdfURL = try makePDF(pages: [.systemGreen])
        defer { try? FileManager.default.removeItem(at: pdfURL) }

        let extracted = await CoverStore.makeCover(fromFileAt: pdfURL, bookID: bookID, format: .pdf)
        let coverURL = CoverStore.fileURL(forCoverNamed: bookID.uuidString + ".jpg")
        defer { try? FileManager.default.removeItem(at: coverURL) }

        var book = Book(title: "服务器 PDF", author: "tester")
        book.id = bookID
        book.format = .pdf
        let writeBack = try XCTUnwrap(
            ServerPDFOpenPolicy.coverNameToWriteBack(extracted: extracted, existing: book.coverName),
            "下载后提取到的封面名必须写回 Book.coverName"
        )
        XCTAssertEqual(writeBack, bookID.uuidString + ".jpg")
        book.coverName = writeBack
        XCTAssertEqual(book.coverName, writeBack)
        XCTAssertFalse(GeneratedCover.showsPDFBadge(format: book.format, coverName: book.coverName),
                       "写回封面后列表应显示真封面，不再是 PDF 占位")
    }

    func testFailedPDFExtractionDoesNotWriteCoverOrRetry() async throws {
        let bookID = UUID()
        // 不是 PDF 的字节：PDFKit 打不开 → 提取失败。调用方应保持 coverName 为 nil。
        let notPDF = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("bad-cover-\(UUID().uuidString).pdf")
        try Data(repeating: 0x41, count: 512).write(to: notPDF)
        defer { try? FileManager.default.removeItem(at: notPDF) }

        let extracted = await CoverStore.makeCover(fromFileAt: notPDF, bookID: bookID, format: .pdf)
        XCTAssertNil(extracted)
        XCTAssertNil(ServerPDFOpenPolicy.coverNameToWriteBack(extracted: extracted, existing: nil),
                     "提取失败不能写 coverName")
        XCTAssertFalse(CoverStore.coverFileExists(bookID.uuidString + ".jpg"))
        XCTAssertTrue(GeneratedCover.showsPDFBadge(format: .pdf, coverName: nil),
                      "失败后降级到 PDF 占位")
    }

    // MARK: - EPUB 封面条目名兜底

    /// OPF 里写的 href 与 zip 里真实条目名写法不一致（百分号编码 / 大小写）时，
    /// 封面仍必须抽得出来——否则只会静默退回生成封面，用户看不到任何错误。
    func testEPUBCoverFindsEntryWithPercentEncodedName() async {
        let image = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x11, 0x22])
        let files: [String: Data] = [
            "META-INF/container.xml": Data(containerXML(opf: "OEBPS/content.opf").utf8),
            "OEBPS/content.opf": Data(opf(coverID: "cover-img", href: "images/page one.jpg").utf8),
            // zip 条目名是百分号编码写法，OPF 里写的是空格。
            "OEBPS/images/page%20one.jpg": image,
        ]
        let data = await EPUBCoverExtractor.coverData(names: Array(files.keys)) { files[$0] }
        XCTAssertEqual(data, image, "条目名带 %20 时封面条目命中失败")
    }

    func testEPUBCoverFindsEntryWithDifferentCase() async {
        let image = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x33, 0x44])
        let files: [String: Data] = [
            "META-INF/container.xml": Data(containerXML(opf: "OEBPS/content.opf").utf8),
            "OEBPS/content.opf": Data(opf(coverID: "cover-img", href: "images/pageA.jpg").utf8),
            // 条目名大小写与 OPF 不同。
            "OEBPS/images/pagea.jpg": image,
        ]
        let data = await EPUBCoverExtractor.coverData(names: Array(files.keys)) { files[$0] }
        XCTAssertEqual(data, image, "条目名大小写不同时封面条目命中失败")
    }

    private func containerXML(opf: String) -> String {
        """
        <?xml version="1.0" encoding="utf-8"?>
        <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
          <rootfiles>
            <rootfile full-path="\(opf)" media-type="application/oebps-package+xml"/>
          </rootfiles>
        </container>
        """
    }

    private func opf(coverID: String, href: String) -> String {
        """
        <?xml version="1.0" encoding="utf-8"?>
        <package xmlns="http://www.idpf.org/2007/opf" version="2.0">
          <metadata>
            <meta name="cover" content="\(coverID)"/>
          </metadata>
          <manifest>
            <item id="\(coverID)" href="\(href)" media-type="image/jpeg"/>
            <item id="text" href="text.xhtml" media-type="application/xhtml+xml"/>
          </manifest>
        </package>
        """
    }

    // MARK: - Helpers

    /// 生成纯色多页 PDF（每页一种颜色），用来断言渲染的是哪一页。
    private func makePDF(pages: [UIColor]) throws -> URL {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("cover-fixture-\(UUID().uuidString).pdf")
        let bounds = CGRect(x: 0, y: 0, width: 400, height: 600)
        let renderer = UIGraphicsPDFRenderer(bounds: bounds)
        try renderer.writePDF(to: url) { context in
            for color in pages {
                context.beginPage()
                color.setFill()
                context.fill(bounds)
            }
        }
        return url
    }

    /// 把整张图缩成 1×1 取平均色（JPEG 压缩后仍有明显倾向，阈值取宽容值）。
    private static func averageColor(of image: UIImage) -> (red: CGFloat, green: CGFloat, blue: CGFloat) {
        var pixel = [UInt8](repeating: 0, count: 4)
        guard let cgImage = image.cgImage,
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else { return (0, 0, 0) }
        context.interpolationQuality = .medium
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return (CGFloat(pixel[0]) / 255, CGFloat(pixel[1]) / 255, CGFloat(pixel[2]) / 255)
    }

    // MARK: - 本机导入 id / 拷贝（P1-12）

    /// 同名同字节数、内容不同的两本书必须得到不同 id：
    /// 旧公式只按「文件名 + 字节数」，第二次导入会覆盖第一本的文件与元数据。
    func testLocalFileIDDistinguishesSameNameSameSizeBooks() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BookselfImportID-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let first = directory.appendingPathComponent("book.epub")
        let second = directory.appendingPathComponent("book-copy.epub")
        try Data("EPUB-CONTENT-ONE".utf8).write(to: first)
        try Data("EPUB-CONTENT-TWO".utf8).write(to: second)

        let fingerprintA = ImportService.contentFingerprint(at: first)
        let fingerprintB = ImportService.contentFingerprint(at: second)
        XCTAssertFalse(fingerprintA.isEmpty)
        XCTAssertNotEqual(fingerprintA, fingerprintB, "内容不同时抽样摘要必须不同")

        let idA = Book.localFileID(
            fileName: "book.epub", byteCount: 16, contentFingerprint: fingerprintA
        )
        let idB = Book.localFileID(
            fileName: "book.epub", byteCount: 16, contentFingerprint: fingerprintB
        )
        XCTAssertNotEqual(idA, idB, "同名同大小的不同书被合并成了同一本")

        // 同一文件重导仍然幂等：同一个 id。
        XCTAssertEqual(
            Book.localFileID(fileName: "book.epub", byteCount: 16, contentFingerprint: fingerprintA),
            idA
        )
    }

    /// 重导失败时旧文件必须原样保留（旧实现先删目标再拷贝）。
    func testImportCopyFailureKeepsExistingFile() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BookselfImportCopy-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let destination = directory.appendingPathComponent("existing.epub")
        try Data("原书内容".utf8).write(to: destination)
        let missingSource = directory.appendingPathComponent("missing.epub")

        XCTAssertThrowsError(
            try ImportService.copy(from: missingSource, to: destination, displayName: "missing.epub")
        )
        let kept = try Data(contentsOf: destination)
        XCTAssertEqual(kept, Data("原书内容".utf8), "导入失败把书架上原来能读的书删掉了")
    }

    /// 成功时新内容替换旧内容，且不留临时文件。
    func testImportCopyReplacesExistingFileAndLeavesNoTemp() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BookselfImportCopy-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let source = directory.appendingPathComponent("source.epub")
        let destination = directory.appendingPathComponent("target.epub")
        try Data("新内容".utf8).write(to: source)
        try Data("旧内容".utf8).write(to: destination)

        try ImportService.copy(from: source, to: destination, displayName: "source.epub")

        XCTAssertEqual(try Data(contentsOf: destination), Data("新内容".utf8))
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            .filter { $0.hasPrefix(".import-") }
        XCTAssertTrue(leftovers.isEmpty, "临时文件残留：\(leftovers)")
    }

    // MARK: - 旧 id 公式导入过的同一份文件

    /// 旧公式算出的 id 必须永远不变（旧安装的 library.json 里存的就是这个值：
    /// 改了它，旧书的记录 / 收藏 / 封面全部对不上）。
    func testLegacyIDFormulaIsStable() {
        XCTAssertEqual(
            Book.localFileID(fileName: "book.epub", byteCount: 16).uuidString.lowercased(),
            "cb47b7df-0245-16f7-5ed7-4c66cbf796f4"
        )
    }

    /// 指纹读不出来时退回旧公式（而不是算出第三种 id）：同一份文件不会因为
    /// 「一次读不到内容」而变成一条新书。
    func testLocalFileIDFallsBackToLegacyWhenFingerprintMissing() {
        XCTAssertEqual(
            Book.localFileID(fileName: "book.epub", byteCount: 16, contentFingerprint: ""),
            Book.localFileID(fileName: "book.epub", byteCount: 16)
        )
        XCTAssertNotEqual(
            Book.localFileID(fileName: "book.epub", byteCount: 16, contentFingerprint: "aaaa"),
            Book.localFileID(fileName: "book.epub", byteCount: 16),
            "有指纹时 id 必须带内容维度，否则同名同大小的两本书会撞成一本"
        )
    }

    private func importedBook(storedName: String, title: String = "书", id: UUID = UUID()) -> Book {
        var book = Book(title: title, author: "", format: .epub, fileName: storedName, origin: .local)
        book.id = id
        return book
    }

    private func signature(_ size: Int64, _ fingerprint: String) -> ImportService.LocalBookFileSignature {
        ImportService.LocalBookFileSignature(byteCount: size, fingerprint: fingerprint)
    }

    /// 升级后重导同一文件会算出新 id：必须并回旧条目（旧 id / 旧阅读状态），
    /// 不能多出一条同名、进度为 0 的副本。
    @MainActor
    func testLegacyDuplicateRecognisesSameFileUnderOldIDPrefix() {
        let legacyName = "0123456789ab-book.epub"
        let newName = "fedcba987654-book.epub"
        let legacy = importedBook(storedName: legacyName)
        let imported = importedBook(storedName: newName)
        let signatures = [
            legacyName: signature(16, "aaaa"),
            newName: signature(16, "aaaa")
        ]

        let match = LibraryStore.legacyDuplicateBook(
            of: imported, in: [legacy], signature: { signatures[$0] }
        )
        XCTAssertEqual(match?.id, legacy.id, "同一份文件（同尾缀 + 同字节数 + 同指纹）必须认回旧条目")
    }

    /// 同名同字节数但内容不同：旧公式分不开的两本书，不能被这条兼容判据合并。
    @MainActor
    func testLegacyDuplicateRejectsSameNameSameSizeDifferentContent() {
        let legacyName = "0123456789ab-book.epub"
        let newName = "fedcba987654-book.epub"
        let legacy = importedBook(storedName: legacyName)
        let imported = importedBook(storedName: newName)
        let signatures = [
            legacyName: signature(16, "aaaa"),
            newName: signature(16, "bbbb")
        ]

        XCTAssertNil(
            LibraryStore.legacyDuplicateBook(of: imported, in: [legacy], signature: { signatures[$0] }),
            "内容指纹不同就是两本不同的书，合并会把前一本书的进度与文件一起盖掉"
        )
    }

    @MainActor
    func testLegacyDuplicateIgnoresServerBooksAndOtherNames() {
        let imported = importedBook(storedName: "fedcba987654-book.epub")
        var serverBook = importedBook(storedName: "0123456789ab-book.epub")
        serverBook.origin = .server
        serverBook.remotePath = "/book.epub"
        let otherName = importedBook(storedName: "0123456789ab-other.epub")
        let signatures = [
            imported.fileName!: signature(16, "aaaa"),
            serverBook.fileName!: signature(16, "aaaa"),
            otherName.fileName!: signature(16, "aaaa")
        ]

        let match = LibraryStore.legacyDuplicateBook(
            of: imported, in: [serverBook, otherName], signature: { signatures[$0] }
        )
        XCTAssertNil(match, "只认本机书、且存储文件名尾缀必须相同")
    }

    /// 文件读不到（signature 为 nil）时按新书处理：宁可多一条也不能误合并。
    @MainActor
    func testLegacyDuplicateWithoutSignatureTreatsAsNewBook() {
        let imported = importedBook(storedName: "fedcba987654-book.epub")
        let legacy = importedBook(storedName: "0123456789ab-book.epub")

        XCTAssertNil(
            LibraryStore.legacyDuplicateBook(of: imported, in: [legacy], signature: { _ in nil })
        )
    }
}
