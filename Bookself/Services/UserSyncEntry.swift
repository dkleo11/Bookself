import Foundation

/// 用户点按触发的 SMB 入口（P1-B）。
///
/// 这四条入口（设置页「立即同步阅读计划」、书库卡片「同步阅读记录」、冲突面板的
/// 「用本机 / 用服务器」、书库内收藏夹读取）复用的是协调器缓存的 target —— 也就是
/// **同一条** `SMBClient`（`makeTarget()` 默认 `userInitiated == false`）。所以饱和
/// （退役箱触顶）时它们会被自动恢复闸当成「自动同步」挡回来：用户刚点了按钮，却
/// 收到「自动同步已暂停：下一次自动重试将在稍后进行」，收藏夹还会静默变成空列表。
///
/// 修法不是给协调器加参数（`makeTarget()` 是 private，调用方根本拿不到 target），
/// 而是统一把整条链路包进 `SMBClient.withUserInitiated { }`：作用域内发生的每一次
/// 建连（含 `SidecarStore` 内部重试）都走 `allowedUser`，与设置页「测试连接」
/// 「立即同步」同一条准入路径。收藏夹直接给 `ShelfCollectionStore` 传
/// `userInitiated: true`（它的 client 是自己的）。
///
/// 视图层只准通过这里进 SMB —— 单测就是拿同一批函数跑「饱和 + 用户点按」的用例，
/// 谁把某一入口改回裸调协调器，对应用例立刻变红。
@MainActor
enum UserSyncEntry {
    /// 设置页「立即同步阅读计划」（以及目标分钟数防抖上传）。
    static func syncReadingPlanNow() async -> ReadingPlanSyncResult {
        await SMBClient.withUserInitiated {
            await ReaderSyncCoordinator.shared.syncReadingPlanNow(force: true)
        }
    }

    /// 书库卡片「同步阅读记录」。
    static func syncNow(book: Book) async -> SyncOutcome? {
        await SMBClient.withUserInitiated {
            await ReaderSyncCoordinator.shared.syncNow(book: book)
        }
    }

    /// 冲突面板「用本机 / 用服务器」：用户正在等这次裁决落地。
    static func resolve(
        _ prompt: SyncConflictPrompt,
        choice: ConflictChoice
    ) async -> SyncOutcome? {
        await SMBClient.withUserInitiated {
            await ReaderSyncCoordinator.shared.resolve(prompt, choice: choice)
        }
    }

    /// 书库内收藏夹的 store：读 / 写都要按用户点按准入，否则饱和时收藏夹静默为空。
    static func collectionStore(
        settings: ServerSettings,
        password: String
    ) -> ShelfCollectionStore {
        ShelfCollectionStore(settings: settings, password: password, userInitiated: true)
    }
}

/// App 启动时的后台刷新。
///
/// 这是**自动**行为，不是用户点击（P2-B）：它必须走 `.automatic`，否则饱和时既
/// 绕开自动恢复预算，又给用户显示「这是你手动发起的操作」这种与事实相反的提示。
/// 单独抽出来是为了让这条口径有一条能真跑的用例 —— 原来它只存在于
/// `BookselfApp` 的 `.task` 里，SwiftUI 视图体测不到，改回默认值也不会红。
@MainActor
enum LaunchRefresh {
    /// 启动刷新的准入意图（单一事实来源）。
    static let intent: LibraryStore.RefreshIntent = .automatic

    static func run(library: LibraryStore) async {
        await library.refreshRemoteLibrary(intent: intent)
    }
}
