import Foundation

/// Lists books in the chosen server folder and downloads them into BookCache.
///
/// P1-2：本类型**只被「用户可见的书库刷新」使用**（`LibraryStore.refreshRemoteLibrary`，
/// 由下拉刷新 / 设置保存 / 首页重试 / 立即同步触发）。饱和（退役箱触顶）时的恢复闸
/// 会拒绝自动路径，而用户此刻正在等这份列表，所以这里默认按用户显式操作放行：
/// `SMBClient` 走 `allowedUser`，不受自动恢复预算/节流限制（每次仍先做一次纯 TCP
/// 探测，服务器真的不可达时快速失败，也不会产生退役会话）。
///
/// 被动路径（30 秒首页/记录同步）用的是 `SidecarStore` 的普通 client，默认
/// `userInitiated == false`，仍然受预算与节流约束。
actor RemoteLibrary {
    let client: SMBClient
    let folderPath: String
    /// 这次列举是否属于用户显式操作（见上）。
    let userInitiated: Bool

    init(client: SMBClient = .shared, folderPath: String, userInitiated: Bool = true) {
        self.client = client
        self.folderPath = folderPath
        self.userInitiated = userInitiated
    }

    /// EPUB/PDF files in the folder, one level deep. Extensions are matched
    /// case-insensitively, so `.EPUB` and `.PDF` are included.
    func listBooks() async throws -> [RemoteEntry] {
        let entries = try await client.list(folderPath, userInitiated: userInitiated)
        return entries
            .filter { !$0.isDirectory && $0.isBookFile }
            .sorted { lhs, rhs in
                let result = lhs.name.localizedStandardCompare(rhs.name)
                if result == .orderedSame { return lhs.path < rhs.path }
                return result == .orderedAscending
            }
    }

    /// Reads the file over SMB and stores it in the on-device cache, returning
    /// the local file URL to open.
    func download(_ entry: RemoteEntry) async throws -> URL {
        guard entry.isBookFile else {
            throw SMBClientError.ioFailed("「\(entry.name)」不是 EPUB 或 PDF 文件")
        }

        let data = try await client.data(at: entry.path, userInitiated: userInitiated)
        guard !data.isEmpty else {
            throw SMBClientError.ioFailed("服务器上的「\(entry.name)」是空文件")
        }

        do {
            return try await BookCache.shared.store(
                data, key: entry.path, fileExtension: entry.fileExtension
            )
        } catch let error as SMBClientError {
            throw error
        } catch {
            throw SMBClientError.ioFailed("写入设备缓存失败：\(error.localizedDescription)")
        }
    }
}
