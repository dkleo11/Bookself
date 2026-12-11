import XCTest
@testable import Bookself

/// 「选中服务器位置导入 → 自动上传 + 建服务器阅读记录」的纯逻辑契约。
///
/// 网络链路（SMBClient / SidecarStore）不在单测里执行；这里固定的是：
/// 位置判定、远端路径拼法、初始记录形状、本机书 → 服务器书的改写、
/// 以及 bookKey 与 sidecar 路径口径一致。
final class ServerImportShelfTests: XCTestCase {

    private let identity = "smb://nas.local:445/books/Books"

    // MARK: - 位置判定

    func testAllLocationKeepsLocalOnlyImport() {
        // 「全部」不是服务器位置：导入仍只进本机书库（当前快照 UI 没有这一档，
        // 保留策略给之后的多来源视图用）。
        XCTAssertEqual(
            ServerImportService.placement(for: .all, serverConfigured: true),
            .localOnly
        )
        XCTAssertFalse(LibraryLocation.all.importsToServer)
    }

    func testLocalLocationKeepsLocalOnlyImport() {
        XCTAssertEqual(
            ServerImportService.placement(for: .local, serverConfigured: true),
            .localOnly
        )
        XCTAssertFalse(LibraryLocation.local.importsToServer)
    }

    func testConfiguredServerLocationUploads() {
        XCTAssertEqual(
            ServerImportService.placement(
                for: .server(shelfIdentity: identity),
                serverConfigured: true
            ),
            .uploadToServer
        )
        XCTAssertTrue(LibraryLocation.server(shelfIdentity: identity).importsToServer)
    }

    func testServerLocationWithoutConfigurationFallsBackToLocal() {
        XCTAssertEqual(
            ServerImportService.placement(
                for: .server(shelfIdentity: ""),
                serverConfigured: false
            ),
            .localOnlyServerUnconfigured
        )
    }

    // MARK: - 远端目标路径

    func testRemotePathMatchesShelfListingShape() {
        XCTAssertEqual(
            ServerImportService.remotePath(folderPath: "/", fileName: "围城.epub"),
            "/围城.epub"
        )
        XCTAssertEqual(
            ServerImportService.remotePath(folderPath: "/Books", fileName: "围城.epub"),
            "/Books/围城.epub"
        )
        // 配置里常见尾斜杠 / 反斜杠 / 相对写法，必须归一到同一个远端路径。
        XCTAssertEqual(
            ServerImportService.remotePath(folderPath: "Books/", fileName: "围城.epub"),
            "/Books/围城.epub"
        )
        XCTAssertEqual(
            ServerImportService.remotePath(folderPath: "\\Books\\", fileName: "围城.epub"),
            "/Books/围城.epub"
        )
        XCTAssertEqual(
            ServerImportService.remotePath(folderPath: "/Books/../Archive", fileName: "围城.epub"),
            "/Archive/围城.epub"
        )
        XCTAssertEqual(
            ServerImportService.remotePath(folderPath: "/Books", fileName: "  围城.epub  "),
            "/Books/围城.epub"
        )
    }

    func testBookKeyUsesSameNormalizedRemotePathAsShelfListing() {
        let listed = ServerImportService.remotePath(folderPath: "/Books/", fileName: "围城.epub")
        XCTAssertEqual(listed, "/Books/围城.epub")
        XCTAssertEqual(
            SidecarStore.bookKey(forRelativePath: listed),
            SidecarStore.bookKey(forRelativePath: "/Books/围城.epub")
        )
    }

    // MARK: - 初始阅读记录

    func testInitialRecordIsZeroProgressFirstPageFromThisDevice() {
        let now = Date(timeIntervalSince1970: 1_790_000_000)
        let path = "/Books/围城.epub"
        let key = SidecarStore.bookKey(forRelativePath: path)
        let record = ServerImportService.initialRecord(
            bookKey: key,
            relativePath: path,
            title: "围城",
            deviceName: "Leo 的 iPhone",
            now: now
        )

        XCTAssertEqual(record.bookKey, key)
        XCTAssertEqual(record.relativePath, path)
        XCTAssertEqual(record.title, "围城")
        XCTAssertEqual(record.progress, 0)
        XCTAssertEqual(record.page, 0)
        XCTAssertEqual(record.updatedAt, now)
        XCTAssertEqual(record.deviceName, "Leo 的 iPhone")
        XCTAssertTrue(record.bookmarks.isEmpty)
        XCTAssertTrue(record.notes.isEmpty)
        XCTAssertTrue(record.highlights.isEmpty)
        XCTAssertNil(record.deletions)
        XCTAssertNil(record.locator)
    }

    func testInitialRecordEncodesToSidecarJSONAndRoundTrips() throws {
        let now = Date(timeIntervalSince1970: 1_790_000_000)
        let path = "/Books/围城.epub"
        let key = SidecarStore.bookKey(forRelativePath: path)
        let record = ServerImportService.initialRecord(
            bookKey: key,
            relativePath: path,
            title: "围城",
            deviceName: "Leo 的 iPhone",
            now: now
        )

        let data = SidecarStore.encodeRecord(record)
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: data) as? [String: Any]
        )
        XCTAssertEqual(object["bookKey"] as? String, key)
        XCTAssertEqual(object["relativePath"] as? String, path)
        XCTAssertEqual(object["title"] as? String, "围城")
        XCTAssertEqual((object["progress"] as? NSNumber)?.doubleValue, 0)
        XCTAssertEqual((object["page"] as? NSNumber)?.intValue, 0)
        XCTAssertEqual(object["deviceName"] as? String, "Leo 的 iPhone")
        XCTAssertNotNil(object["updatedAt"] as? String, "updatedAt 必须是 ISO8601 字符串")

        let decoded = try XCTUnwrap(try SidecarStore.decodeRecord(data))
        XCTAssertEqual(decoded, record)
    }

    // MARK: - 本机书 → 服务器书改写

    func testServerBookRewriteCarriesMetadataAndServerIdentity() {
        var imported = Book(title: "围城", author: "钱钟书", format: .epub)
        imported.fileName = "ABCDEF12-345-围城.epub"
        imported.coverName = "cover-a.jpg"
        imported.progress = 0.12
        imported.currentPage = 7
        imported.pageCount = 320

        let server = LibraryStore.serverBook(
            forImported: imported,
            remotePath: "/Books/围城.epub",
            remoteSize: 123_456,
            shelfIdentity: identity
        )

        XCTAssertEqual(server.title, "围城")
        XCTAssertEqual(server.author, "钱钟书")
        XCTAssertEqual(server.format, .epub)
        XCTAssertEqual(server.origin, .server)
        XCTAssertEqual(server.remotePath, "/Books/围城.epub")
        XCTAssertEqual(server.remoteSize, 123_456)
        XCTAssertEqual(server.remoteShelfIdentity, identity)
        XCTAssertNil(server.fileName, "服务器书正文只能来自 BookCache / SMB")
        XCTAssertEqual(server.coverName, "cover-a.jpg")
        XCTAssertEqual(server.progress, 0.12)
        XCTAssertEqual(server.currentPage, 7)
        XCTAssertEqual(server.pageCount, 320)
    }

    func testServerBookIDIsStableAcrossDevicesAndUniquePerShelf() {
        let imported = Book(title: "围城", author: "钱钟书")

        let first = LibraryStore.serverBook(
            forImported: imported,
            remotePath: "/Books/围城.epub",
            remoteSize: 100,
            shelfIdentity: identity
        )
        let sameAgain = LibraryStore.serverBook(
            forImported: imported,
            remotePath: "/Books/围城.epub",
            remoteSize: 100,
            shelfIdentity: identity
        )
        let otherShelf = LibraryStore.serverBook(
            forImported: imported,
            remotePath: "/Books/围城.epub",
            remoteSize: 100,
            shelfIdentity: "smb://other:445/books/Books"
        )
        let otherPath = LibraryStore.serverBook(
            forImported: imported,
            remotePath: "/Books/洗澡.epub",
            remoteSize: 100,
            shelfIdentity: identity
        )

        XCTAssertEqual(first.id, sameAgain.id)
        XCTAssertNotEqual(first.id, otherShelf.id)
        XCTAssertNotEqual(first.id, otherPath.id)
    }

    // MARK: - 失败提示

    func testNameConflictDescriptionMentionsFileName() {
        let error = ServerImportError.nameConflict("围城.epub")
        XCTAssertTrue(error.localizedDescription.contains("围城.epub"))
        XCTAssertTrue(error.localizedDescription.contains("同名"))
    }

    func testUnconfiguredDescriptionIsExplicit() {
        XCTAssertTrue(
            ServerImportError.notConfigured.localizedDescription.contains("配置服务器")
        )
    }
}
