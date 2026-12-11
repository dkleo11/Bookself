import XCTest
@testable import Bookself

/// 「位置」纯函数：本机 / 服务器友好名 / 回退「服务器」/ 未知「—」。
final class BookLocationFormatterTests: XCTestCase {

    private func entry(_ identity: String, _ name: String) -> BookLocationFormatter.ServerEntry {
        BookLocationFormatter.ServerEntry(identity: identity, displayName: name)
    }

    func testLocalBookAlwaysShowsLocal() {
        XCTAssertEqual(
            BookLocationFormatter.string(origin: .local, shelfIdentity: nil, servers: []),
            "本机"
        )
        XCTAssertEqual(
            BookLocationFormatter.string(origin: .local, shelfIdentity: "smb://nas:445/share/", servers: []),
            "本机"
        )
    }

    func testServerBookMatchesProfileDisplayName() {
        let servers = [
            entry("smb://nas-a:445/books/", "家庭服务器"),
            entry("smb://nas-b:445/books/", "书房 NAS"),
        ]
        XCTAssertEqual(
            BookLocationFormatter.string(origin: .server, shelfIdentity: "smb://nas-b:445/books/", servers: servers),
            "书房 NAS"
        )
    }

    func testServerBookTrimsIdentityBeforeMatching() {
        let servers = [entry("smb://nas-a:445/books/", "家庭服务器")]
        XCTAssertEqual(
            BookLocationFormatter.string(origin: .server, shelfIdentity: "  smb://nas-a:445/books/ \n", servers: servers),
            "家庭服务器"
        )
    }

    func testServerBookWithoutMatchFallsBackToServer() {
        let servers = [entry("smb://nas-a:445/books/", "家庭服务器")]
        XCTAssertEqual(
            BookLocationFormatter.string(origin: .server, shelfIdentity: "smb://gone:445/books/", servers: servers),
            "服务器"
        )
        // 老书没有身份、身份为空、profile 名称为空：都回退「服务器」。
        XCTAssertEqual(
            BookLocationFormatter.string(origin: .server, shelfIdentity: nil, servers: servers),
            "服务器"
        )
        XCTAssertEqual(
            BookLocationFormatter.string(origin: .server, shelfIdentity: "  ", servers: servers),
            "服务器"
        )
        XCTAssertEqual(
            BookLocationFormatter.string(origin: .server, shelfIdentity: "smb://nas-a:445/books/",
                                        servers: [entry("smb://nas-a:445/books/", "   ")]),
            "服务器"
        )
    }

    func testMissingOriginShowsDash() {
        XCTAssertEqual(
            BookLocationFormatter.string(origin: nil, shelfIdentity: nil, servers: []),
            "—"
        )
    }
}
