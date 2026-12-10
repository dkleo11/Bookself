import XCTest
@testable import Bookself

/// 文件夹浏览器导航路由的纯逻辑回归测试。
///
/// 对应两个真实回归：
/// 1. 浏览器用裸 `String` 做 `NavigationLink(value:)` 的负载，服务器详情页那个
///    sheet 里的 NavigationStack 没有注册 String 目的地，点子文件夹被静默丢弃；
///    现在所有层级共用专属的 `FolderRoute`，每个栈各注册一次即可。
/// 2. 上一级 / 面包屑 / 目录名原来在视图里各算一套 `String`，容易在根目录、
///    尾斜杠、`.`/`..` 上算错；现在统一由 `FolderRoute` 派生。
final class FolderRouteTests: XCTestCase {

    // MARK: - 规范化

    func testInitNormalizesPaths() {
        XCTAssertEqual(FolderRoute(path: "").path, "/")
        XCTAssertEqual(FolderRoute(path: "图书").path, "/图书")
        XCTAssertEqual(FolderRoute(path: "/图书/").path, "/图书")
        XCTAssertEqual(FolderRoute(path: "//图书//小说//").path, "/图书/小说")
        XCTAssertEqual(FolderRoute(path: "/图书/./小说").path, "/图书/小说")
        XCTAssertEqual(FolderRoute(path: "/图书/小说/..").path, "/图书")
        XCTAssertEqual(FolderRoute(path: "/图书/小说/../..").path, "/")
        XCTAssertEqual(FolderRoute(path: "图书\\小说").path, "/图书/小说")
        XCTAssertEqual(FolderRoute(path: "  /图书  ").path, "/图书")
    }

    /// 服务器返回的路径已经由 `SMBClient.normalizedPath` 规范化过；路由再规范化一次必须幂等，
    /// 否则面包屑 / 上一级会在多层之后漂移。
    func testNormalizationIsIdempotentOnServerPaths() {
        let serverPaths = ["/", "/图书", "/图书/小说", "/图书/连载 小说", "/图书/小说/2024"]
        for path in serverPaths {
            let once = FolderRoute(path: path)
            XCTAssertEqual(once.path, path, "规范化必须幂等：\(path)")
            XCTAssertEqual(FolderRoute(path: once.path), once)
        }
    }

    // MARK: - 根目录

    func testRootHasNoParent() {
        XCTAssertTrue(FolderRoute.root.isRoot)
        XCTAssertNil(FolderRoute.root.parent, "根目录不能有上一级，否则栈底会再压一个根")
        XCTAssertEqual(FolderRoute.root.name, "共享根目录")
        XCTAssertEqual(FolderRoute.root.breadcrumb, "共享根目录")
    }

    // MARK: - 逐级进入

    func testParentWalksBackToRoot() {
        XCTAssertEqual(FolderRoute(path: "/图书").parent, FolderRoute.root)
        XCTAssertEqual(FolderRoute(path: "/图书/小说").parent?.path, "/图书")
        XCTAssertEqual(FolderRoute(path: "/图书/小说/2024").parent?.path, "/图书/小说")

        // 多层子目录必须能一路退回根目录，且每一步都往前走。
        var route = FolderRoute(path: "/图书/小说/2024")
        var depth = 0
        while let parent = route.parent {
            XCTAssertLessThan(parent.path.count, route.path.count, "每退一级路径必须变短")
            route = parent
            depth += 1
            XCTAssertLessThanOrEqual(depth, 3)
        }
        XCTAssertEqual(route, FolderRoute.root)
        XCTAssertEqual(depth, 3)
    }

    func testNameAndBreadcrumbForEachLevel() {
        XCTAssertEqual(FolderRoute(path: "/图书").name, "图书")
        XCTAssertEqual(FolderRoute(path: "/图书").breadcrumb, "共享根目录 › 图书")
        XCTAssertEqual(FolderRoute(path: "/图书/小说").name, "小说")
        XCTAssertEqual(FolderRoute(path: "/图书/小说").breadcrumb, "共享根目录 › 图书 › 小说")
        XCTAssertEqual(FolderRoute(path: "/图书/小说/2024").breadcrumb,
                       "共享根目录 › 图书 › 小说 › 2024")
    }

    /// 带空格 / 中文 / 表情的目录名不能被拆分或改写。
    func testUnicodeAndSpaceNamesSurvive() {
        let route = FolderRoute(path: "/图书/连载 小说/2024 合集")
        XCTAssertEqual(route.name, "2024 合集")
        XCTAssertEqual(route.parent?.path, "/图书/连载 小说")
        XCTAssertEqual(route.breadcrumb, "共享根目录 › 图书 › 连载 小说 › 2024 合集")
    }

    // MARK: - 路由值语义

    /// 路径数组按 Hashable 值去重 / 判断入栈，等价路径必须相等。
    func testEquivalentPathsAreEqual() {
        XCTAssertEqual(FolderRoute(path: "图书/小说"), FolderRoute(path: "/图书/小说/"))
        XCTAssertEqual(FolderRoute(path: "/图书/../图书/小说"), FolderRoute(path: "/图书/小说"))
        XCTAssertEqual(Set([FolderRoute(path: "/图书"), FolderRoute(path: "图书/")]).count, 1)
        XCTAssertNotEqual(FolderRoute(path: "/图书"), FolderRoute(path: "/图书/小说"))
    }
}
