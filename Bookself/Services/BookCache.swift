import CryptoKit
import Foundation

/// 缓存写入失败（目录不可写、磁盘满了等）。
enum BookCacheError: LocalizedError {
    case writeFailed(String)

    var errorDescription: String? {
        switch self {
        case .writeFailed(let message): return "缓存写入失败：\(message)"
        }
    }
}

/// On-device LRU cache for downloaded book files and covers.
/// Settings shows usage, Reader asks for files.
///
/// 目录布局：
///   Library/Caches/BookCache/Books/<SHA256(key) 前 32 位>.<ext>
///   Library/Caches/BookCache/Covers/<SHA256(key) 前 32 位>.<ext>
///
/// 缓存文件名只由 key 决定、不含原文件名：避开非法字符 / 超长文件名 / 大小写冲突，
/// 同一本书在任何设备上都落到同一个缓存文件。扩展名统一小写。
///
/// LRU 口径：淘汰按文件 contentModificationDate 升序；`cachedFile` 命中时会刷新
/// 修改时间，所以“最近打开过的书”自然排到队尾，最后才被清掉。
actor BookCache {
    static let shared = BookCache()

    struct Usage: Sendable, Equatable {
        let bytes: Int64
        let fileCount: Int

        static let zero = Usage(bytes: 0, fileCount: 0)
    }

    private(set) var limitBytes: Int64

    private let fileManager = FileManager.default
    private let rootURL: URL
    private let booksURL: URL
    private let coversURL: URL

    /// 这些扩展名归入 Covers，其余（epub/pdf/…）归入 Books。
    private static let coverExtensions: Set<String> = [
        "jpg", "jpeg", "png", "heic", "heif", "webp", "gif", "bmp", "tif", "tiff",
    ]

    init() {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        let root = base.appendingPathComponent("BookCache", isDirectory: true)
        rootURL = root
        booksURL = root.appendingPathComponent("Books", isDirectory: true)
        coversURL = root.appendingPathComponent("Covers", isDirectory: true)
        limitBytes = Self.persistedLimit()
    }

    /// 冷启动时把用户上次在设置里选的上限带回来。上限存在 `ServerSettings`
    /// （UserDefaults key "bookself.serverSettings"）里，这里读同一份，保证
    /// 即使没人调用 `setLimit`，第一次淘汰也按用户选的值而不是默认 300 MB。
    private static func persistedLimit() -> Int64 {
        guard let data = UserDefaults.standard.data(forKey: "bookself.serverSettings"),
              let stored = try? JSONDecoder().decode(ServerSettings.self, from: data),
              stored.cacheLimitBytes > 0 else {
            return CacheLimitOption.defaultOption.bytes
        }
        return stored.cacheLimitBytes
    }

    // MARK: - Limit

    func setLimit(_ bytes: Int64) async {
        limitBytes = max(0, bytes)
        // 换上限后立刻按新上限淘汰，别等下一次写入才清理：
        // 用户把 300 MB 改成 50 MB 时应当马上看到占用降下来。
        evict(preserving: [])
    }

    func currentLimit() -> Int64 { limitBytes }

    // MARK: - Paths

    private func ensureDirectories() throws {
        var isDirectory: ObjCBool = false
        for url in [booksURL, coversURL] {
            if fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue {
                continue
            }
            do {
                try fileManager.createDirectory(at: url, withIntermediateDirectories: true)
            } catch {
                throw BookCacheError.writeFailed(error.localizedDescription)
            }
        }
    }

    private func normalizedExtension(_ fileExtension: String) -> String {
        fileExtension
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
            .lowercased()
    }

    private func fileURL(forKey key: String, fileExtension: String) -> URL {
        let identities = Self.persistedIdentities()
        return fileURL(forKey: key, identity: identities.current, fileExtension: fileExtension)
    }

    private func fileURL(forKey key: String, identity: String, fileExtension: String) -> URL {
        let ext = normalizedExtension(fileExtension)
        let directory = Self.coverExtensions.contains(ext) ? coversURL : booksURL
        return directory.appendingPathComponent(Self.fileName(forKey: scopedKey(key, identity: identity), ext: ext), isDirectory: false)
    }

    /// 旧口径算出来的缓存位置；口径没变时返回 nil。
    private func legacyFileURL(forKey key: String, fileExtension: String) -> URL? {
        let identities = Self.persistedIdentities()
        guard !identities.legacy.isEmpty, identities.legacy != identities.current else { return nil }
        return fileURL(forKey: key, identity: identities.legacy, fileExtension: fileExtension)
    }

    /// 缓存 key 必须带服务端身份：只按「共享内相对路径」做 key 时，
    /// 两台服务器的同名同路径书会共用一份缓存 —— 换服务器后详情页显示「已下载」，
    /// 打开却是另一台服务器的内容。缓存按设备隔离，不带身份的老文件只会退化成
    /// 「没下载过」，重新下载即可。
    private func scopedKey(_ key: String, identity: String) -> String {
        identity.isEmpty ? key : identity + "\u{0}" + key
    }

    /// 当前口径与旧口径的服务器身份。
    ///
    /// 新口径直接复用 `ReaderSyncCoordinator.identity(for:)`：host 小写、port 0 → 445、
    /// folder 走 `SMBClient.normalizedPath`。以前这里自己拼字符串（host 保持原大小写、
    /// port 原样保留 0、folder 只 trim `/`），用户把地址从 `NAS` 改成 `nas` 或把端口
    /// 留空填成 445，同一台服务器就被当成两台，缓存整库失效、要重新下载。
    private static func persistedIdentities() -> (current: String, legacy: String) {
        guard let data = UserDefaults.standard.data(forKey: "bookself.serverSettings"),
              let stored = try? JSONDecoder().decode(ServerSettings.self, from: data) else {
            return ("", "")
        }
        return (
            current: serverIdentity(
                host: stored.host, port: stored.port, share: stored.share, folderPath: stored.folderPath
            ),
            legacy: legacyServerIdentity(
                host: stored.host, port: stored.port, share: stored.share, folderPath: stored.folderPath
            )
        )
    }

    /// `smb://host:port/share/folder`；不含用户名 / 密码，换密码不该让整库缓存失效。
    /// 归一化口径必须与 `ReaderSyncCoordinator.identity(for:)` 完全一致，否则同一台服务器
    /// 在「同步记录」与「文件缓存」两处会得到两个不同的身份。
    static func serverIdentity(host: String, port: Int, share: String, folderPath: String) -> String {
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let trimmedShare = share.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty, !trimmedShare.isEmpty else { return "" }
        let resolvedPort = port == 0 ? 445 : port
        let folder = SMBClient.normalizedPath(folderPath)
        return "smb://\(trimmedHost):\(resolvedPort)/\(trimmedShare)\(folder)"
    }

    /// v1.1.3 及以前的旧口径（未小写 host、未归一 port 0、folder 只 trim `/`）。
    /// 只用于把老缓存文件迁移到新文件名，不要在新代码里使用。
    static func legacyServerIdentity(host: String, port: Int, share: String, folderPath: String) -> String {
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedShare = share.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty, !trimmedShare.isEmpty else { return "" }
        let folder = folderPath
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let path = folder.isEmpty ? "/" : "/" + folder
        return "smb://\(trimmedHost):\(port)/\(trimmedShare)\(path)"
    }

    private static func fileName(forKey key: String, ext: String) -> String {
        let digest = SHA256.hash(data: Data(key.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        let base = String(hex.prefix(32))
        return ext.isEmpty ? base : base + "." + ext
    }

    // MARK: - Lookup

    /// 命中即刷新修改时间（见类型注释里的 LRU 口径）。
    func cachedFile(forKey key: String, fileExtension: String, touch: Bool = true) -> URL? {
        let url = fileURL(forKey: key, fileExtension: fileExtension)
        guard fileManager.fileExists(atPath: url.path) else {
            return migrateLegacyCacheFile(forKey: key, fileExtension: fileExtension, touch: touch)
        }
        // 0 字节 = 上次写入中断留下的残骸：当成未缓存并清掉，
        // 否则阅读器只会拿到空文件报「解析失败」，用户这边看起来是「已下载但打不开」。
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        if size <= 0 {
            try? fileManager.removeItem(at: url)
            return migrateLegacyCacheFile(forKey: key, fileExtension: fileExtension, touch: touch)
        }
        if touch { refreshModificationDate(of: url) }
        return url
    }

    /// 把旧口径命名的缓存文件改名成新口径（只 rename，不复制），命中即迁移。
    /// 迁移失败（权限 / 被占用）就当没缓存：缓存永远不是数据源，重新下载即可。
    private func migrateLegacyCacheFile(forKey key: String, fileExtension: String, touch: Bool) -> URL? {
        guard let legacy = legacyFileURL(forKey: key, fileExtension: fileExtension),
              fileManager.fileExists(atPath: legacy.path) else { return nil }
        let size = (try? legacy.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        guard size > 0 else {
            try? fileManager.removeItem(at: legacy)
            return nil
        }
        let url = fileURL(forKey: key, fileExtension: fileExtension)
        do {
            try fileManager.moveItem(at: legacy, to: url)
        } catch {
            return nil
        }
        if touch { refreshModificationDate(of: url) }
        return url
    }

    private func refreshModificationDate(of url: URL) {
        try? fileManager.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
    }

    // MARK: - Writing

    /// 原子写入（`Data.write` 的 `.atomic` 先写临时文件再替换），同名 key 直接覆盖。
    /// 写完后立刻执行同一套淘汰策略，但保护刚写入的这一个文件：单个文件本身就超过
    /// 上限时也要先留着，否则返回的 URL 当场失效、这本书就打不开了。
    func store(_ data: Data, key: String, fileExtension: String) async throws -> URL {
        // 空文件写进缓存只会留下一个打不开的 0 字节条目（命中路径会把它们清掉），
        // 这里直接报错，让调用方给用户看到真实原因。
        guard !data.isEmpty else { throw BookCacheError.writeFailed("空文件不能写入缓存") }
        let url = fileURL(forKey: key, fileExtension: fileExtension)
        try ensureDirectories()
        do {
            try data.write(to: url, options: .atomic)
        } catch {
            throw BookCacheError.writeFailed(error.localizedDescription)
        }
        evict(preserving: [url])
        return url
    }

    func touch(key: String, fileExtension: String) {
        let url = fileURL(forKey: key, fileExtension: fileExtension)
        guard fileManager.fileExists(atPath: url.path) else { return }
        refreshModificationDate(of: url)
    }

    /// 把已经落盘的临时文件**搬进**缓存（流式下载的落点），全程不读进内存。
    ///
    /// 以前下载先 `Data(contentsOf:)` / 整包 `Data` 再写缓存，一本 200 MB 的 PDF
    /// 在 iPhone 上就是「读一半被系统杀掉」。调用方先把 SMB 内容流式写进临时文件，
    /// 这里只做「同卷 rename + 原子替换」，峰值内存与文件大小无关。
    ///
    /// - Important: 成功后源文件已被移走（rename 语义），调用方不要再访问 `sourceURL`。
    func storeFromFile(_ sourceURL: URL, key: String, fileExtension: String) async throws -> URL {
        let sourceSize = (try? sourceURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        guard sourceSize > 0 else { throw BookCacheError.writeFailed("空文件不能写入缓存") }
        let url = fileURL(forKey: key, fileExtension: fileExtension)
        try ensureDirectories()
        let staging = url.deletingLastPathComponent()
            .appendingPathComponent(".incoming-\(UUID().uuidString)", isDirectory: false)
        do {
            do {
                try fileManager.moveItem(at: sourceURL, to: staging)
            } catch {
                // 跨卷（临时目录在别的 volume 上）时 rename 会失败，退回「复制 + 删源」。
                try fileManager.copyItem(at: sourceURL, to: staging)
                try? fileManager.removeItem(at: sourceURL)
            }
            if fileManager.fileExists(atPath: url.path) {
                do {
                    _ = try fileManager.replaceItemAt(url, withItemAt: staging)
                } catch {
                    try? fileManager.removeItem(at: url)
                    try fileManager.moveItem(at: staging, to: url)
                }
            } else {
                try fileManager.moveItem(at: staging, to: url)
            }
        } catch {
            // 失败时目标位置的旧缓存原样保留，只清掉这次写入的半成品。
            try? fileManager.removeItem(at: staging)
            throw BookCacheError.writeFailed(error.localizedDescription)
        }
        evict(preserving: [url])
        return url
    }

    // MARK: - Usage

    func usage() async -> Usage {
        let entries = cacheEntries()
        return Usage(bytes: entries.reduce(Int64(0)) { $0 + $1.bytes }, fileCount: entries.count)
    }

    private struct CacheEntry {
        let url: URL
        let bytes: Int64
        let modified: Date
    }

    private func cacheEntries() -> [CacheEntry] {
        var entries: [CacheEntry] = []
        let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]
        for directory in [booksURL, coversURL] {
            guard let urls = try? fileManager.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: Array(keys),
                options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants]
            ) else { continue }
            for url in urls {
                guard let values = try? url.resourceValues(forKeys: keys),
                      values.isRegularFile == true else { continue }
                entries.append(CacheEntry(
                    url: url,
                    bytes: Int64(values.fileSize ?? 0),
                    modified: values.contentModificationDate ?? .distantPast
                ))
            }
        }
        return entries
    }

    // MARK: - Eviction

    func evictIfNeeded() async {
        evict(preserving: [])
    }

    /// 按修改时间升序删除，直到总量 ≤ limitBytes。
    /// 只遍历一次排好序的列表，不反复重扫目录，所以文件删不掉或全是 0 字节时也不会死循环：
    /// 列表走完就停。
    private func evict(preserving protected: Set<URL>) {
        let entries = cacheEntries()
        var total = entries.reduce(Int64(0)) { $0 + $1.bytes }
        guard total > limitBytes else { return }
        let now = Date()

        for entry in entries.sorted(by: { $0.modified < $1.modified }) {
            guard total > limitBytes else { break }
            guard !protected.contains(entry.url) else { continue }
            // 60 秒内动过的文件（刚写入 / 刚被读者打开过）先别删：
            // 读者手里可能正拿着这个 URL，删掉会变成「打开到一半文件没了」。
            guard entry.modified < now.addingTimeInterval(-60) else { continue }
            do {
                try fileManager.removeItem(at: entry.url)
                total -= entry.bytes
            } catch {
                // 删不掉的（被占用 / 权限）跳过这一条，继续试下一条。
                continue
            }
        }
    }

    // MARK: - Clearing

    /// 删除两个目录里的全部内容并重建目录。不可恢复，调用方负责二次确认。
    func clear() async {
        for directory in [booksURL, coversURL] {
            guard let urls = try? fileManager.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: nil
            ) else { continue }
            for url in urls {
                try? fileManager.removeItem(at: url)
            }
        }
        try? ensureDirectories()
    }
}
