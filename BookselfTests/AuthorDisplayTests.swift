import XCTest
@testable import Bookself

/// 作者栏：作者-来源文案、服务器书建书不再写占位作者、远端 OPF dc:creator 解析。
final class AuthorDisplayTests: XCTestCase {

    // MARK: - displayAuthor 纯函数

    func testDisplayAuthorJoinsAuthorAndSource() {
        XCTAssertEqual(Book.displayAuthor(author: "钱钟书", sourceName: "家庭服务器"), "钱钟书-家庭服务器")
        XCTAssertEqual(Book.displayAuthor(author: "钱钟书", sourceName: "本机"), "钱钟书-本机")
        XCTAssertEqual(Book.displayAuthor(author: "钱钟书", sourceName: "书房 NAS"), "钱钟书-书房 NAS")
    }

    func testDisplayAuthorShowsOnlySourceWhenAuthorIsEmpty() {
        XCTAssertEqual(Book.displayAuthor(author: "", sourceName: "家庭服务器"), "家庭服务器")
        XCTAssertEqual(Book.displayAuthor(author: "   \n", sourceName: "本机"), "本机")
        // 空作者 + 无来源：只剩「未知作者」，绝不出现「未知作者-服务器」。
        XCTAssertEqual(Book.displayAuthor(author: "", sourceName: nil), "未知作者")
        XCTAssertEqual(Book.displayAuthor(author: " ", sourceName: "  "), "未知作者")
    }

    func testDisplayAuthorShowsOnlyAuthorWhenSourceIsNil() {
        XCTAssertEqual(Book.displayAuthor(author: "钱钟书", sourceName: nil), "钱钟书")
        XCTAssertEqual(Book.displayAuthor(author: "  钱钟书  ", sourceName: nil), "钱钟书")
        XCTAssertEqual(Book.displayAuthor(author: "钱钟书", sourceName: "  "), "钱钟书")
    }

    func testDisplayAuthorTrimsBothSides() {
        XCTAssertEqual(Book.displayAuthor(author: " 钱钟书 ", sourceName: " 家庭服务器 "), "钱钟书-家庭服务器")
    }

    // MARK: - 来源名（本机 / 服务器 / 找不到）

    @MainActor
    func testSourceDisplayNameLocalAndUnknownServer() {
        let store = ServerSettingsStore.shared
        let local = Book(title: "本机书", author: "")
        XCTAssertEqual(store.sourceDisplayName(for: local), "本机")

        var server = Book(title: "服务器书", author: "")
        server.origin = .server
        server.remoteShelfIdentity = "smb://unknown-host:445/share/folder"
        XCTAssertEqual(store.sourceDisplayName(for: server), "服务器")
    }

    // MARK: - 建书作者：空串起步，旧占位迁移

    @MainActor
    func testRemoteBookAuthorStartsEmpty() {
        let entry = RemoteEntry(
            path: "/Books/围城.epub", name: "围城.epub",
            isDirectory: false, size: 42_000, modified: nil
        )
        let book = LibraryStore.remoteBook(
            for: entry, shelfIdentity: "smb://nas:445/share/Books", existing: nil
        )
        XCTAssertEqual(book.author, "", "服务器书建书时不能再把服务器名写进作者字段")
        XCTAssertEqual(book.title, "围城")
        XCTAssertEqual(book.format, .epub)
        XCTAssertEqual(book.originResolved, .server)
        XCTAssertEqual(book.remotePath, "/Books/围城.epub")
    }

    @MainActor
    func testRemoteBookMigratesLegacyPlaceholderButKeepsRealAuthor() {
        let entry = RemoteEntry(
            path: "/Books/围城.epub", name: "围城.epub",
            isDirectory: false, size: 42_000, modified: nil
        )
        var legacy = Book(title: "围城", author: Book.legacyServerAuthorPlaceholder)
        legacy.origin = .server
        let migrated = LibraryStore.remoteBook(
            for: entry, shelfIdentity: "smb://nas:445/share/Books", existing: legacy
        )
        XCTAssertEqual(migrated.author, "")

        var real = Book(title: "围城", author: "钱钟书")
        real.origin = .server
        let kept = LibraryStore.remoteBook(
            for: entry, shelfIdentity: "smb://nas:445/share/Books", existing: real
        )
        XCTAssertEqual(kept.author, "钱钟书")
    }

    func testNeedsServerAuthorCompletion() {
        var book = Book(title: "围城", author: "")
        book.origin = .server
        XCTAssertTrue(LibraryStore.needsServerAuthorCompletion(book))

        book.author = Book.legacyServerAuthorPlaceholder
        XCTAssertTrue(LibraryStore.needsServerAuthorCompletion(book))

        book.author = "钱钟书"
        XCTAssertFalse(LibraryStore.needsServerAuthorCompletion(book))

        book.author = ""
        book.format = .pdf
        XCTAssertFalse(LibraryStore.needsServerAuthorCompletion(book), "PDF 不整本下载，不参与补全")

        book.format = .epub
        book.origin = .local
        XCTAssertFalse(LibraryStore.needsServerAuthorCompletion(book))
    }

    // MARK: - OPF dc:creator

    func testOPFCreatorParsing() {
        let opf = """
        <?xml version="1.0" encoding="utf-8"?>
        <package xmlns="http://www.idpf.org/2007/opf" version="2.0" unique-identifier="id">
          <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
            <dc:title>围城</dc:title>
            <dc:creator opf:role="aut" opf:file-as="Qian, Zhongshu">钱钟书</dc:creator>
            <dc:language>zh</dc:language>
          </metadata>
        </package>
        """
        XCTAssertEqual(RemoteMetadataExtractor.author(inOPFText: opf), "钱钟书")
    }

    func testOPFCreatorStripsMarkupAndEntities() {
        let opf = """
        <metadata><dc:creator><span>钱</span>&amp;钟书</dc:creator></metadata>
        """
        XCTAssertEqual(RemoteMetadataExtractor.author(inOPFText: opf), "钱&钟书")
    }

    func testOPFCreatorMissingOrEmptyReturnsNil() {
        XCTAssertNil(RemoteMetadataExtractor.author(inOPFText: "<metadata><dc:title>围城</dc:title></metadata>"))
        XCTAssertNil(RemoteMetadataExtractor.author(inOPFText: "<metadata><dc:creator>   </dc:creator></metadata>"))
        XCTAssertNil(RemoteMetadataExtractor.author(inOPFText: "<metadata><dc:creator><br/></dc:creator></metadata>"))
    }

    // MARK: - 远端 ZIP：container.xml → OPF → dc:creator

    func testRemoteAuthorExtractionFromInMemoryZip() async throws {
        let containerXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
          <rootfiles>
            <rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/>
          </rootfiles>
        </container>
        """
        let opf = """
        <?xml version="1.0" encoding="utf-8"?>
        <package xmlns="http://www.idpf.org/2007/opf" version="2.0">
          <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
            <dc:title>围城</dc:title>
            <dc:creator>钱钟书</dc:creator>
          </metadata>
        </package>
        """
        let zipData = Self.makeStoredZip([
            ("META-INF/container.xml", Data(containerXML.utf8)),
            ("OEBPS/content.opf", Data(opf.utf8)),
        ])
        let reader = DataRangeReader(data: zipData)

        let author = await RemoteMetadataExtractor.author(
            reader: reader, path: "/Books/围城.epub",
            size: Int64(zipData.count), format: .epub
        )
        XCTAssertEqual(author, "钱钟书")

        let pdfAuthor = await RemoteMetadataExtractor.author(
            reader: reader, path: "/Books/围城.pdf",
            size: Int64(zipData.count), format: .pdf
        )
        XCTAssertNil(pdfAuthor, "PDF 不整本下载，远端应返回 nil")
    }

    // MARK: - 内存 ZIP 夹具（stored，无压缩）

    private static func makeStoredZip(_ entries: [(String, Data)]) -> Data {
        var output = Data()
        var central = Data()

        for (name, content) in entries {
            let nameData = Data(name.utf8)
            let localOffset = UInt32(output.count)

            // Local file header
            output.append(uint32(0x0403_4b50))
            output.append(uint16(20))              // version needed
            output.append(uint16(0))               // flags
            output.append(uint16(0))               // method: stored
            output.append(uint16(0))               // mod time
            output.append(uint16(0))               // mod date
            output.append(uint32(0))               // crc32（远端读取器不校验）
            output.append(uint32(UInt32(content.count)))
            output.append(uint32(UInt32(content.count)))
            output.append(uint16(UInt16(nameData.count)))
            output.append(uint16(0))               // extra length
            output.append(nameData)
            output.append(content)

            // Central directory entry
            central.append(uint32(0x0201_4b50))
            central.append(uint16(20))             // version made by
            central.append(uint16(20))             // version needed
            central.append(uint16(0))              // flags
            central.append(uint16(0))              // method
            central.append(uint16(0))              // mod time
            central.append(uint16(0))              // mod date
            central.append(uint32(0))              // crc32
            central.append(uint32(UInt32(content.count)))
            central.append(uint32(UInt32(content.count)))
            central.append(uint16(UInt16(nameData.count)))
            central.append(uint16(0))              // extra
            central.append(uint16(0))              // comment
            central.append(uint16(0))              // disk start
            central.append(uint16(0))              // internal attrs
            central.append(uint32(0))              // external attrs
            central.append(uint32(localOffset))
            central.append(nameData)
        }

        let centralOffset = UInt32(output.count)
        output.append(central)

        // End of central directory
        output.append(uint32(0x0605_4b50))
        output.append(uint16(0))                   // disk number
        output.append(uint16(0))                   // cd start disk
        output.append(uint16(UInt16(entries.count)))
        output.append(uint16(UInt16(entries.count)))
        output.append(uint32(UInt32(central.count)))
        output.append(uint32(centralOffset))
        output.append(uint16(0))                   // comment length
        return output
    }

    private static func uint16(_ value: UInt16) -> Data {
        Data([UInt8(value & 0xFF), UInt8((value >> 8) & 0xFF)])
    }

    private static func uint32(_ value: UInt32) -> Data {
        Data([
            UInt8(value & 0xFF),
            UInt8((value >> 8) & 0xFF),
            UInt8((value >> 16) & 0xFF),
            UInt8((value >> 24) & 0xFF),
        ])
    }
}

/// 内存中的字节数组伪装成远端 range 读取。
private struct DataRangeReader: RemoteRangeReader {
    let data: Data

    func readRange(_ path: String, offset: Int64, length: Int) async throws -> Data {
        let start = Int(offset)
        guard start >= 0, start <= data.count else { return Data() }
        let end = min(data.count, start + length)
        let lower = data.startIndex + start
        let upper = data.startIndex + end
        return data.subdata(in: lower..<upper)
    }
}
