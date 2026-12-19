import Foundation

// MARK: - 书库位置与导入落地策略

/// 书库左上角「位置」选择器的语义值。
///
/// 当前 iOS 快照只有「本机 / 当前激活的那台服务器」两档；`.all` 预留给之后
/// 的多来源合并视图。`all` 与 `local` 的导入行为一致：只进本机书库，不上传。
enum LibraryLocation: Equatable {
    case all
    case local
    case server(shelfIdentity: String)

    /// 这个位置是否要求「导入后自动上传到服务器」。
    var importsToServer: Bool {
        if case .server = self { return true }
        return false
    }
}

/// 一次导入的落地方式（纯逻辑，不碰网络 / 磁盘）。
enum ImportPlacement: Equatable {
    /// 「全部」/「本机」：保持原有纯本机导入。
    case localOnly
    /// 选中某台已配置的服务器：导入本机后自动上传并登记为服务器书。
    case uploadToServer
    /// 选中了服务器但配置不完整：只能留在本机，并向用户说明原因。
    case localOnlyServerUnconfigured
}

// MARK: - 错误

enum ServerImportError: LocalizedError, Equatable {
    case notConfigured
    case localFileMissing(String)
    case emptyFile(String)
    case nameConflict(String)
    case uploadSizeMismatch(String, expected: Int64, actual: Int64)

    var errorDescription: String? {
        switch self {
        case .notConfigured:
            return "还没有配置服务器，无法上传"
        case .localFileMissing(let name):
            return "「\(name)」的本机文件不存在，无法上传"
        case .emptyFile(let name):
            return "「\(name)」是空文件，无法上传"
        case .nameConflict(let name):
            return "服务器上已经有同名文件「\(name)」，为避免覆盖没有上传"
        case .uploadSizeMismatch(let name, let expected, let actual):
            return "「\(name)」上传后大小不一致（本机 \(expected) 字节，服务器 \(actual) 字节）"
        }
    }
}

// MARK: - 上传结果

struct ServerImportResult: Equatable {
    /// 可直接写入 `LibraryStore.books` 的服务器书（origin = .server）。
    let book: Book
    /// 与该 server 书路径对应的 sidecar bookKey。
    let bookKey: String
    /// 上传成功但阅读记录写入失败时的提示；nil 表示记录已写入。
    let recordWriteFailure: String?
}

// MARK: - 服务

/// 「书库位置选中服务器时，导入本地文件自动上传并建阅读记录」。
///
/// 上传复用现有 SMB 链路：`SMBClient.connect` + `write` + `fileAttributes` 回读校验；
/// 阅读记录复用 `SidecarStore.saveRecord`（`.bookself/records/<bookKey>.json`），
/// 不引入第二套记录格式。
enum ServerImportService {

    // MARK: 纯逻辑

    /// 位置 + 服务器配置 → 导入落地方式。
    static func placement(
        for location: LibraryLocation,
        serverConfigured: Bool
    ) -> ImportPlacement {
        guard location.importsToServer else { return .localOnly }
        return serverConfigured ? .uploadToServer : .localOnlyServerUnconfigured
    }

    /// 服务器上的目标路径：规范化文件夹 + 文件名，始终以 `/` 开头。
    /// 与 `SMBClient.list` 返回的 `RemoteEntry.path` 同口径，保证 sidecar bookKey 对得上。
    static func remotePath(folderPath: String, fileName: String) -> String {
        let folder = SMBClient.normalizedPath(folderPath)
        let name = fileName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return folder }
        return folder == "/" ? "/" + name : folder + "/" + name
    }

    /// 服务器阅读记录的初始值（纯逻辑）。
    ///
    /// 新上传的书必须马上有一条「本机刚建档」的记录，另一台设备拉到后才不会
    /// 把它当成「没有记录的新书」。page 用 0（0-based 第一页），progress 0。
    /// 服务器书的**初始**阅读记录。
    ///
    /// `page` 是 **1-based** 页号（与 `LocalRecordStore` 迁移出的 `page:<n>` locator、
    /// PDF 阅读器的页码一致），`0` 只表示「未知 / 没读过」，不是「第 0 页」。
    /// 上传路径必须传入本机已有进度（见 `performUpload`），否则用户在本机读了一半的书
    /// 上传后会以 0 进度写进服务器记录 —— 另一端同步下来就从头开始。
    static func initialRecord(
        bookKey: String,
        relativePath: String,
        title: String,
        deviceName: String = SidecarStore.deviceName,
        now: Date = Date(),
        progress: Double = 0,
        page: Int = 0
    ) -> BookRecord {
        var record = BookRecord(
            bookKey: bookKey,
            relativePath: relativePath,
            title: title,
            progress: progress,
            page: page
        )
        record.updatedAt = now
        record.deviceName = deviceName
        return record
    }

    // MARK: 上传

    /// 把一个已导入本机的书上传到 `settings.folderPath`，并创建初始阅读记录。
    ///
    /// - 调用前 `book` 必须已经由 `ImportService.importBook` 落地（本机文件存在）。
    /// - 同名文件存在时抛 `.nameConflict`，绝不覆盖服务器上的书。
    /// - 上传后回读大小校验；不一致按失败处理。
    /// - 记录写失败不算上传失败：返回 `recordWriteFailure` 让 UI 提示，
    ///   书本身已经是服务器书，不该退回本机。
    static func upload(
        book: Book,
        originalFileName: String,
        settings: ServerSettings,
        password: String
    ) async throws -> ServerImportResult {
        guard settings.isConfigured else { throw ServerImportError.notConfigured }
        guard let localURL = BookFileLocator.localFileURL(for: book),
              book.fileName != nil else {
            throw ServerImportError.localFileMissing(book.title)
        }

        // 只取大小，不把整本书读进内存：200 MB 的 PDF 在这里直接 `Data(contentsOf:)`
        // 会让「上传」在真机上被 jetsam 杀掉（P0-01 的上传侧）。实际传输走流式接口。
        let byteCount = Int64(
            (try? localURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        )
        guard byteCount > 0 else {
            throw ServerImportError.emptyFile(originalFileName)
        }

        let folder = SMBClient.normalizedPath(settings.folderPath)
        let remoteName = ImportService.storableName(originalFileName)
        let target = remotePath(folderPath: folder, fileName: remoteName)
        let shelfIdentity = ReaderSyncCoordinator.identity(for: settings)

        // 上传是用户点出来的显式操作：放行饱和恢复闸（与 RemoteLibrary 同口径），
        // 否则一次传输失败后进了退避窗口，用户重试按钮会直接被 `attemptSuppressed` 挡掉。
        let client = SMBClient(settings: settings, password: password, userInitiatedByDefault: true)
        do {
            let result = try await performUpload(
                book: book,
                localURL: localURL,
                byteCount: byteCount,
                target: target,
                folder: folder,
                shelfIdentity: shelfIdentity,
                client: client,
                settings: settings,
                password: password
            )
            let drop = await client.disconnect()
            if drop == .retiredNow {
                NSLog("Bookself: 服务器导入完成后断开失败，连接已退役保活（不重试）")
            }
            return result
        } catch {
            let drop = await client.disconnect()
            if drop == .retiredNow {
                NSLog("Bookself: 服务器导入失败后断开也失败，连接已退役保活")
            }
            throw error
        }
    }

    private static func performUpload(
        book: Book,
        localURL: URL,
        byteCount: Int64,
        target: String,
        folder: String,
        shelfIdentity: String,
        client: SMBClient,
        settings: ServerSettings,
        password: String
    ) async throws -> ServerImportResult {
        try await client.connect(settings, password: password)
        // 文件夹不存在时建出来（已存在是 no-op）；配置写错时也能快速失败。
        try await client.createDirectory(folder)

        // 同名冲突：不覆盖服务器上的同名书，保留本机书并让用户看到提示。
        if try await client.exists(target) {
            throw ServerImportError.nameConflict((target as NSString).lastPathComponent)
        }

        // 流式上传（磁盘 → SMB，内存峰值与文件大小无关）。
        // 失败时把半截文件删掉：留在服务器上会让下次上传报「同名冲突」，
        // 而用户看到的是一个打不开的文件。
        do {
            try await client.streamUpload(localURL: localURL, toPath: target)
        } catch {
            try? await client.removeFile(target)
            throw error
        }

        // 回读校验：写成功但大小不对（半文件 / 服务端异常）一律按失败处理。
        let attributes = try await client.fileAttributes(target)
        let expected = byteCount
        guard attributes.byteCount == expected else {
            throw ServerImportError.uploadSizeMismatch(
                (target as NSString).lastPathComponent,
                expected: expected,
                actual: attributes.byteCount
            )
        }

        let serverBook = LibraryStore.serverBook(
            forImported: book,
            remotePath: target,
            remoteSize: attributes.byteCount,
            shelfIdentity: shelfIdentity
        )
        let bookKey = SidecarStore.bookKey(forRelativePath: target)

        // 立即缓存上传内容：书库卡片/详情页不用先下载就能打开。
        // 本机文件仍在书库目录里，缓存要的是另一份副本，所以先复制到临时文件再交给
        // `storeFromFile`（它会 rename 走，不会动到书库里的原件）。
        let cacheStaging = FileManager.default.temporaryDirectory
            .appendingPathComponent("bookself-upload-\(UUID().uuidString).\(book.format.rawValue)")
        do {
            try FileManager.default.copyItem(at: localURL, to: cacheStaging)
            _ = try await BookCache.shared.storeFromFile(
                cacheStaging, key: target, fileExtension: book.format.rawValue
            )
        } catch {
            try? FileManager.default.removeItem(at: cacheStaging)
            NSLog("Bookself: 导入上传后写缓存失败（打开时会重新下载）：\(error.localizedDescription)")
        }

        // 阅读记录：复用 SidecarStore 的原子写 + 合并策略，不另造格式。
        var recordWriteFailure: String?
        do {
            // 本机已经读过的书：把本机进度带进服务器记录，否则上传即归零。
            let localProgress = book.progress.isFinite ? min(max(book.progress, 0), 1) : 0
            let record = initialRecord(
                bookKey: bookKey,
                relativePath: target,
                title: book.title,
                progress: localProgress,
                page: book.currentPage > 0 ? book.currentPage : 1
            )
            try await SidecarStore(client: client, folderPath: folder).saveRecord(record)
        } catch {
            NSLog("Bookself: 导入后创建服务器阅读记录失败：\(error.localizedDescription)")
            recordWriteFailure = error.localizedDescription
        }

        return ServerImportResult(
            book: serverBook,
            bookKey: bookKey,
            recordWriteFailure: recordWriteFailure
        )
    }
}
