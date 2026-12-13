import XCTest
@testable import Bookself

/// 用户 SMB 入口的准入口径（P1-B / P2-B）。
///
/// 背景：设置页「立即同步阅读计划」、书库卡片「同步阅读记录」、冲突面板「用本机 / 用服务器」、
/// 书库内收藏夹四条入口复用的是协调器缓存里的**同一条** target，靠 `userInitiatedByDefault`
/// 区分不出来。饱和（退役箱触顶）时它们会被自动恢复闸当成自动同步挡回来：用户刚点了按钮，
/// 却收到「自动同步已暂停」，收藏夹还会静默变空。
///
/// 这里的测试锁**准入意图**这条链路：作用域是否开合、是否泄漏到兄弟任务、启动刷新是否
/// 仍算自动、四条入口的函数面是否还在。真实「饱和闸门放行 / 拦截」需要 SMB 服务器，
/// 由 `SMBClientConcurrencyTests` 的饱和用例覆盖。
@MainActor
final class UserSyncEntryTests: XCTestCase {

    // MARK: - withUserInitiated 作用域

    func testUserInitiatedScopeOpensAndCloses() async {
        XCTAssertFalse(
            SMBClient.isUserInitiatedScopeActive,
            "作用域外必须按自动处理"
        )
        let inside = await SMBClient.withUserInitiated {
            SMBClient.isUserInitiatedScopeActive
        }
        XCTAssertTrue(inside, "用户点按的链路必须按用户发起处理")
        XCTAssertFalse(
            SMBClient.isUserInitiatedScopeActive,
            "作用域结束后必须恢复自动，不能污染后续同步"
        )
    }

    func testUserInitiatedScopeSurvivesNestedBodyAndRestoresAfterThrow() async {
        let nested = await SMBClient.withUserInitiated {
            await SMBClient.withUserInitiated {
                SMBClient.isUserInitiatedScopeActive
            }
        }
        XCTAssertTrue(nested, "嵌套作用域仍应是用户发起")

        struct Boom: Error {}
        let recovered = await SMBClient.withUserInitiated { () async -> Bool in
            do {
                throw Boom()
            } catch {
                return SMBClient.isUserInitiatedScopeActive
            }
        }
        XCTAssertTrue(recovered, "作用域内抛错后，作用域本身在 body 结束前仍有效")
        XCTAssertFalse(
            SMBClient.isUserInitiatedScopeActive,
            "body 返回后必须恢复自动（否则之后的自动同步会误用用户预算）"
        )
    }

    /// `TaskLocal` 只能顺着任务传递，不能横向泄漏给兄弟任务 —— 否则后台同步会被
    /// 误判成用户操作，饱和闸门的自动恢复预算就被绕开了。
    func testScopeDoesNotLeakToSiblingTasks() async {
        async let inside: Bool = SMBClient.withUserInitiated {
            try? await Task.sleep(nanoseconds: 30_000_000)
            return SMBClient.isUserInitiatedScopeActive
        }
        XCTAssertFalse(
            SMBClient.isUserInitiatedScopeActive,
            "兄弟任务不能继承用户发起作用域"
        )
        let insideValue = await inside
        XCTAssertTrue(insideValue)
    }

    // MARK: - 启动刷新仍是自动

    func testLaunchRefreshIsAutomaticNotUserInitiated() {
        XCTAssertEqual(
            LaunchRefresh.intent, .automatic,
            "App 启动刷新是自动行为：既不能绕开自动恢复预算，也不能显示「这是你手动发起的操作」"
        )
    }

    // MARK: - 四条入口的函数面（改名 / 删参数会让这里编不过）

    func testUserSyncEntrySurfaceIsIntact() {
        let plan: () async -> ReadingPlanSyncResult = UserSyncEntry.syncReadingPlanNow
        let sync: (Book) async -> SyncOutcome? = UserSyncEntry.syncNow(book:)
        let resolve: (SyncConflictPrompt, ConflictChoice) async -> SyncOutcome? =
            UserSyncEntry.resolve(_:choice:)
        let shelf: (ServerSettings, String) -> ShelfCollectionStore =
            UserSyncEntry.collectionStore(settings:password:)
        _ = (plan, sync, resolve, shelf)
    }
}