import AMSMB2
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

    /// 把远端文件流式下载到临时文件，再交给 `BookCache` 落进缓存。
    ///
    /// 以前是 `client.data(at:)`：整本书（200 MB 的 PDF 很常见）先变成一份 `Data`
    /// 常驻内存，再复制给 `BookCache.store` 写盘 —— 峰值内存 ≈ 2 倍文件大小，
    /// 后台被系统杀掉就是「下载到一半闪退 / 回到未下载状态」，而且卡在主线程之外
    /// 也没用（OOM 与线程无关）。现在磁盘到磁盘，峰值内存只跟 AMSMB2 的分块大小有关。
    func download(_ entry: RemoteEntry) async throws -> URL {
        guard entry.isBookFile else {
            throw SMBClientError.ioFailed("「\(entry.name)」不是 EPUB 或 PDF 文件")
        }

        let suffix = entry.fileExtension.isEmpty ? "bin" : entry.fileExtension
        let staging = FileManager.default.temporaryDirectory
            .appendingPathComponent("bookself-dl-\(UUID().uuidString).\(suffix)", isDirectory: false)
        // `storeFromFile` 成功会把 staging 搬走（rename），这里只负责失败时收尾。
        defer { try? FileManager.default.removeItem(at: staging) }

        try await client.streamDownload(
            remotePath: entry.path,
            to: staging,
            expectedSize: entry.size > 0 ? entry.size : nil,
            userInitiated: userInitiated
        )

        let written = (try? staging.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        guard written > 0 else {
            throw SMBClientError.ioFailed("服务器上的「\(entry.name)」是空文件")
        }

        do {
            return try await BookCache.shared.storeFromFile(
                staging, key: entry.path, fileExtension: entry.fileExtension
            )
        } catch let error as SMBClientError {
            throw error
        } catch {
            throw SMBClientError.ioFailed("写入设备缓存失败：\(error.localizedDescription)")
        }
    }
}

// MARK: - SMBClient 流式读写（WS-D 契约）

/// 流式读写：远端文件 ↔ 本机文件，磁盘到磁盘。
///
/// 契约（见 `docs/AGENT-IOS-WS-D-FIX-REPORT.md`）：`SMBClient.swift` 归 WS-E，
/// 这里用 extension 把「整包 `Data` 读 / 写」换成分块流式接口，**只依赖 SMBClient 的
/// internal 成员**（`withManager(userInitiated:_:)`）以及 AMSMB2 的
/// `downloadItem` / `uploadItem`（内部按 1 MiB 分块，内存峰值与文件大小无关）。
/// 私有成员 `mapFile` / `shouldRetireConnection` 都不访问：错误映射在这里自带一份。
extension SMBClient {
    /// 远端 → 本机文件。
    ///
    /// - Parameters:
    ///   - expectedSize: 远端字节数（`RemoteEntry.size`）。给了就做完整性校验：
    ///     AMSMB2 的 progress 回调返回 `false` 会「干净地」提前收尾并当成成功，
    ///     取消 / 半截连接都可能留下截断文件，必须用长度核对兜住。
    /// - Returns: 实际写入本机的字节数。
    @discardableResult
    func streamDownload(
        remotePath: String,
        to localURL: URL,
        expectedSize: Int64? = nil,
        userInitiated: Bool? = nil
    ) async throws -> Int64 {
        let target = Self.normalizedPath(remotePath)
        do {
            try await withManager(userInitiated: userInitiated) { manager in
                try await manager.downloadItem(atPath: target, to: localURL, progress: { _, _ in
                    !Task.isCancelled
                })
            }
        } catch let error as SMBClientError {
            throw error
        } catch {
            throw Self.streamError(error, path: target)
        }
        let written = (try? localURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        if let expectedSize, expectedSize > 0, Int64(written) != expectedSize {
            throw SMBClientError.ioFailed(
                "下载不完整：「\(target)」应为 \(expectedSize) 字节，实际 \(written) 字节（可能已取消或连接中断）"
            )
        }
        return Int64(written)
    }

    /// 本机文件 → 远端。
    ///
    /// - Important: `remotePath` 必须是**新路径**：AMSMB2 的流式写入只在目标不存在时创建，
    ///   追加到已有文件会留下旧尾巴。调用方先写临时名，再用 `moveItem` 改名。
    @discardableResult
    func streamUpload(
        localURL: URL,
        toPath remotePath: String,
        userInitiated: Bool? = nil
    ) async throws -> Int64 {
        let target = Self.normalizedPath(remotePath)
        let expected = (try? localURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        do {
            try await withManager(userInitiated: userInitiated) { manager in
                try await manager.uploadItem(at: localURL, toPath: target, progress: { _ in
                    !Task.isCancelled
                })
            }
        } catch let error as SMBClientError {
            throw error
        } catch {
            throw Self.streamError(error, path: target)
        }
        // 半截写入在这里拦下，避免「服务器上看起来有文件、内容却缺一半」。
        if expected > 0 {
            let remote = try? await fileSize(target)
            if let remote, remote != Int64(expected) {
                throw SMBClientError.ioFailed(
                    "上传不完整：「\(target)」应为 \(expected) 字节，服务器上是 \(remote) 字节"
                )
            }
        }
        return Int64(expected)
    }

    /// 流式路径的错误映射。与 SMBClient 私有的 `mapFile` 保持一致的对外语义
    /// （`ENOENT` → `notFound`，权限 / 空间 → `ioFailed`），但不去碰私有成员。
    private static func streamError(_ error: any Error, path: String) -> SMBClientError {
        if let posix = error as? POSIXError {
            switch posix.code {
            case .ENOENT: return .notFound(path)
            case .EACCES, .EPERM: return .ioFailed("没有权限访问「\(path)」")
            case .ENOSPC: return .ioFailed("服务器空间不足")
            default: break
            }
        }
        return .ioFailed(error.localizedDescription)
    }
}
