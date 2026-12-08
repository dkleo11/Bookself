import Foundation
import AMSMB2

/// A file or folder on the SMB server.
struct RemoteEntry: Identifiable, Hashable {
    let path: String
    let name: String
    let isDirectory: Bool
    let size: Int64
    let modified: Date?

    var id: String { path }

    /// Lower-cased extension without the dot ("epub", "pdf", …).
    var fileExtension: String { (name as NSString).pathExtension.lowercased() }

    var isBookFile: Bool {
        ["epub", "pdf"].contains(fileExtension)
    }
}

enum SMBClientError: LocalizedError {
    case notConfigured
    case connectionFailed(String)
    case authenticationFailed(String)
    case timeout(String)
    case notFound(String)
    case ioFailed(String)

    var errorDescription: String? {
        switch self {
        case .notConfigured: return "还没有配置服务器"
        case .connectionFailed(let message): return "连接失败：\(message)"
        case .authenticationFailed(let message): return "登录失败：\(message)"
        case .timeout(let message): return "连接超时：\(message)"
        case .notFound(let path): return "找不到 \(path)"
        case .ioFailed(let message): return "读写失败：\(message)"
        }
    }

    /// Message without the Chinese prefix, for composing longer hints.
    var detail: String {
        switch self {
        case .notConfigured: return "还没有配置服务器"
        case .connectionFailed(let message), .authenticationFailed(let message),
             .timeout(let message), .ioFailed(let message):
            return message
        case .notFound(let path):
            return "找不到 \(path)"
        }
    }
}

/// Async wrapper around AMSMB2. One connection is reused per share; every call
/// re-connects from the saved settings when the app has not connected yet.
actor SMBClient {
    static let shared = SMBClient()
    private let fixedSettings: ServerSettings?
    private let fixedPassword: String

    init(settings: ServerSettings? = nil, password: String = "") {
        fixedSettings = settings
        fixedPassword = password
    }

    private struct ConnectionKey: Equatable {
        let host: String
        let port: Int
        let share: String
        let username: String
        let password: String
    }

    private var manager: SMB2Manager?
    private var activeKey: ConnectionKey?
    private var pendingConnect: (id: UUID, key: ConnectionKey, task: Task<Void, Error>)?

    /// Short timeout while opening the connection so a wrong address fails fast.
    private let connectTimeout: TimeInterval = 20
    /// Longer timeout for file transfers on slow home servers.
    private let transferTimeout: TimeInterval = 60

    // MARK: Connection

    /// Connects (or reuses a live connection) to the configured share.
    func connect(_ settings: ServerSettings, password: String) async throws {
        let host = settings.host.trimmingCharacters(in: .whitespacesAndNewlines)
        let share = settings.share.trimmingCharacters(in: .whitespacesAndNewlines)

        guard !host.isEmpty else { throw SMBClientError.notConfigured }
        guard !share.isEmpty else {
            throw SMBClientError.connectionFailed("共享名称不能为空，请填写服务器上的共享名（如 personal_folder）")
        }
        guard !share.contains("/"), !share.contains("\\") else {
            throw SMBClientError.connectionFailed("共享名称只填共享本身，不要带文件夹路径")
        }

        let port = settings.port == 0 ? 445 : settings.port
        guard (1...65535).contains(port) else {
            throw SMBClientError.connectionFailed("端口 \(settings.port) 无效，应在 1–65535 之间")
        }

        let key = ConnectionKey(
            host: host.lowercased(), port: port, share: share,
            username: settings.username, password: password
        )
        if activeKey == key, manager != nil { return }
        // 已有同一个服务器的连接尝试：直接等它，不要自己再开一个。
        if let pending = pendingConnect, pending.key == key {
            try await pending.task.value
            return
        }

        await dropConnection()
        try await startConnection(key: key)
    }

    /// 串行化连接建立：并发调用同一个服务器时共用一个进行中的连接任务。
    /// 直接并行 `openConnection` 会各自建一个 SMB2Manager，输的那一路连接
    /// 泄漏，并且会把 `manager` 覆盖成另一条 socket。
    private func startConnection(key: ConnectionKey) async throws {
        if activeKey == key, manager != nil { return }
        if let pending = pendingConnect {
            if pending.key == key {
                try await pending.task.value
                return
            }
            // Wait out an in-flight connection to another server before replacing it.
            _ = try? await pending.task.value
        }

        let id = UUID()
        let task = Task { try await self.openConnection(key: key) }
        pendingConnect = (id, key, task)
        defer {
            if pendingConnect?.id == id { pendingConnect = nil }
        }
        try await task.value
    }

    /// Opens candidate URLs: `host:port` first for non-default ports, then the
    /// plain host. AMSMB2 4.x forwards the port to libsmb2, so the second
    /// attempt only matters when the server rejects the custom port.
    private func openConnection(key: ConnectionKey) async throws {
        let candidates = Self.candidateURLs(host: key.host, port: key.port)
        guard !candidates.isEmpty else {
            throw SMBClientError.connectionFailed("服务器地址格式不对，请填 IP 或主机名（如 192.168.1.20）")
        }

        var failure: SMBClientError?
        for url in candidates {
            let credential = URLCredential(
                user: key.username, password: key.password, persistence: .forSession
            )
            guard let newManager = SMB2Manager(url: url, credential: credential) else {
                failure = .connectionFailed("无法创建到 \(key.host) 的 SMB 连接")
                continue
            }
            newManager.timeout = connectTimeout
            do {
                try await newManager.connectShare(name: key.share)
                newManager.timeout = transferTimeout
                manager = newManager
                activeKey = key
                return
            } catch {
                try? await newManager.disconnectShare(gracefully: false)
                failure = Self.mapConnection(error, share: key.share)
            }
        }

        if let failure {
            if key.port != 445, candidates.count > 1, case .connectionFailed(let message) = failure {
                throw SMBClientError.connectionFailed(
                    "\(message)（已尝试端口 \(key.port)，服务器可能只接受默认端口 445）"
                )
            }
            throw failure
        }
        throw SMBClientError.connectionFailed("连不上 \(key.host)")
    }

    func disconnect() async {
        await dropConnection()
    }

    private func dropConnection() async {
        if let manager {
            try? await manager.disconnectShare(gracefully: true)
        }
        manager = nil
        activeKey = nil
    }

    /// Returns the live manager, connecting from saved settings on first use.
    private func currentManager() async throws -> SMB2Manager {
        let settings: ServerSettings
        let password: String
        if let fixedSettings {
            settings = fixedSettings
            password = fixedPassword
        } else {
            (settings, password) = await MainActor.run {
                let store = ServerSettingsStore.shared
                return (store.settings, store.password)
            }
        }
        guard settings.isConfigured else { throw SMBClientError.notConfigured }
        // 总是走 connect：设置里换了服务器/共享/账号时，旧连接会在这里被换掉。
        // 旧实现只要 `manager != nil` 就直接复用，用户在设置里改了服务器后
        // 仍会读到上一台服务器的内容。
        try await connect(settings, password: password)
        guard let manager else { throw SMBClientError.notConfigured }
        return manager
    }

    /// Runs an operation, rebuilding the connection once if the socket died.
    private func withManager<T>(_ operation: (SMB2Manager) async throws -> T) async throws -> T {
        let manager: SMB2Manager
        do {
            manager = try await currentManager()
        } catch let error as SMBClientError {
            throw error
        } catch {
            throw Self.mapConnection(error, share: activeKey?.share ?? "")
        }

        do {
            return try await operation(manager)
        } catch {
            guard Self.looksDisconnected(error), let key = activeKey else { throw error }
            await dropConnection()
            // 走 startConnection 而不是裸 openConnection：并发重连时共用一条
            // 连接任务，避免两条 socket 互相覆盖 + 泄漏。
            try await startConnection(key: key)
            guard let fresh = self.manager else {
                throw SMBClientError.connectionFailed("与服务器的连接已断开，请重试")
            }
            return try await operation(fresh)
        }
    }

    // MARK: Files

    /// Lists one directory (non-recursive). `path` is relative to the share root;
    /// `"/"` is the share root. Hidden (dot-prefixed) items are skipped and
    /// folders sort before files.
    func list(_ path: String) async throws -> [RemoteEntry] {
        let target = Self.normalizedPath(path)
        do {
            let items = try await withManager { manager in
                try await manager.contentsOfDirectory(atPath: target)
            }
            let entries = items.compactMap { item -> RemoteEntry? in
                guard let name = item.name, !name.isEmpty, !name.hasPrefix(".") else {
                    return nil
                }
                let itemPath = item.path ?? (target == "/" ? "/\(name)" : "\(target)/\(name)")
                return RemoteEntry(
                    path: Self.normalizedPath(itemPath),
                    name: name,
                    isDirectory: item.isDirectory,
                    size: item.fileSize ?? 0,
                    modified: item.contentModificationDate
                )
            }
            return entries.sorted(by: Self.orderEntries)
        } catch let error as SMBClientError {
            throw error
        } catch {
            throw Self.mapFile(error, path: target)
        }
    }

    func data(at path: String) async throws -> Data {
        let target = Self.normalizedPath(path)
        do {
            return try await withManager { manager in
                try await manager.contents(atPath: target, range: 0..<UInt64.max) as Data
            }
        } catch let error as SMBClientError {
            throw error
        } catch {
            throw Self.mapFile(error, path: target)
        }
    }

    /// 只读文件的一段：抽远端 EPUB 封面这类「读 ZIP 尾部 + 少量条目」的场景，
    /// 每本只要几十 KB，不必整本下载。
    func readRange(_ path: String, offset: Int64, length: Int) async throws -> Data {
        let target = Self.normalizedPath(path)
        guard offset >= 0, length > 0 else { return Data() }
        let start = UInt64(offset)
        let end = start &+ UInt64(length)
        do {
            return try await withManager { manager in
                try await manager.contents(atPath: target, range: start..<end) as Data
            }
        } catch let error as SMBClientError {
            throw error
        } catch {
            throw Self.mapFile(error, path: target)
        }
    }

    /// 远端文件大小（列表里拿不到时补一次）。
    func fileSize(_ path: String) async throws -> Int64 {
        let target = Self.normalizedPath(path)
        do {
            let attributes = try await withManager { manager in
                try await manager.attributesOfItem(atPath: target)
            }
            return attributes.fileSize ?? 0
        } catch let error as SMBClientError {
            throw error
        } catch {
            throw Self.mapFile(error, path: target)
        }
    }

    func write(_ data: Data, to path: String) async throws {
        let target = Self.normalizedPath(path)
        do {
            try await withManager { manager in
                // AMSMB2's append truncates first and requires an existing file.
                do {
                    try await manager.write(data: data, toPath: target) { _ in true }
                } catch where Self.isExisting(error) {
                    try await manager.append(data: data, toPath: target, offset: 0) { _ in true }
                }
            }
        } catch let error as SMBClientError {
            throw error
        } catch {
            throw Self.mapFile(error, path: target)
        }
    }

    /// Creates the folder and any missing parents, ignoring ones that exist.
    func createDirectory(_ path: String) async throws {
        let target = Self.normalizedPath(path)
        guard target != "/" else { return }

        var current = ""
        for part in target.split(separator: "/") {
            let candidate = current + "/" + String(part)
            current = candidate

            let alreadyExists: Bool
            do {
                let attributes = try await withManager { manager in
                    try await manager.attributesOfItem(atPath: candidate)
                }
                guard attributes.isDirectory else {
                    throw SMBClientError.ioFailed("\(candidate) 已存在，但不是文件夹")
                }
                alreadyExists = true
            } catch let error as SMBClientError {
                throw error
            } catch {
                if Self.isMissing(error) {
                    alreadyExists = false
                } else {
                    throw Self.mapFile(error, path: candidate)
                }
            }

            if alreadyExists { continue }

            do {
                try await withManager { manager in
                    try await manager.createDirectory(atPath: candidate)
                }
            } catch let error as SMBClientError {
                throw error
            } catch {
                if Self.isExisting(error) { continue }
                throw Self.mapFile(error, path: candidate)
            }
        }
    }

    func removeFile(_ path: String) async throws {
        let target = Self.normalizedPath(path)
        guard target != "/" else {
            throw SMBClientError.ioFailed("不能删除共享根目录")
        }
        do {
            try await withManager { manager in
                try await manager.removeFile(atPath: target)
            }
        } catch let error as SMBClientError {
            throw error
        } catch {
            throw Self.mapFile(error, path: target)
        }
    }

    func exists(_ path: String) async throws -> Bool {
        let target = Self.normalizedPath(path)
        if target == "/" { return true }
        do {
            _ = try await withManager { manager in
                try await manager.attributesOfItem(atPath: target)
            }
            return true
        } catch let error as SMBClientError {
            throw error
        } catch {
            if Self.isMissing(error) { return false }
            throw Self.mapFile(error, path: target)
        }
    }

    // MARK: Paths

    /// Collapses `.`/`..` and duplicate separators. The share root is `"/"`.
    static func normalizedPath(_ path: String) -> String {
        var value = path
            .replacingOccurrences(of: "\\", with: "/")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !value.hasPrefix("/") { value = "/" + value }

        var parts: [String] = []
        for part in value.split(separator: "/", omittingEmptySubsequences: true) {
            if part == "." { continue }
            if part == ".." {
                if !parts.isEmpty { parts.removeLast() }
                continue
            }
            parts.append(String(part))
        }
        return "/" + parts.joined(separator: "/")
    }

    private static func candidateURLs(host: String, port: Int) -> [URL] {
        let cleaned = sanitizedHost(host)
        guard !cleaned.isEmpty else { return [] }

        var strings: [String] = []
        if port != 445 { strings.append("smb://\(cleaned):\(port)") }
        strings.append("smb://\(cleaned)")
        return strings.compactMap { URL(string: $0) }
    }

    private static func sanitizedHost(_ raw: String) -> String {
        var host = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if host.lowercased().hasPrefix("smb://") { host = String(host.dropFirst(6)) }
        if let slash = host.firstIndex(where: { $0 == "/" || $0 == "\\" }) {
            host = String(host[..<slash])
        }

        // A port typed into the host field ("192.168.1.20:1445") is dropped;
        // the port comes from settings.
        let colonCount = host.filter { $0 == ":" }.count
        if colonCount == 1, let colon = host.lastIndex(of: ":") {
            let suffix = host[host.index(after: colon)...]
            if !suffix.isEmpty, suffix.allSatisfy({ $0.isNumber }) {
                host = String(host[..<colon])
            }
        }

        // Bare IPv6 literals need brackets inside a URL.
        if host.contains(":"), !host.hasPrefix("[") { host = "[\(host)]" }
        return host
    }

    private static func orderEntries(_ lhs: RemoteEntry, _ rhs: RemoteEntry) -> Bool {
        if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
        let result = lhs.name.localizedStandardCompare(rhs.name)
        if result == .orderedSame { return lhs.path < rhs.path }
        return result == .orderedAscending
    }

    // MARK: Error mapping

    private static func mapConnection(_ error: any Error, share: String) -> SMBClientError {
        let message = readable(error)
        let lower = message.lowercased()

        if lower.contains("logon") || lower.contains("password") || lower.contains("认证")
            || lower.contains("access_denied") || lower.contains("access denied")
            || lower.contains("permission") {
            return .authenticationFailed("用户名或密码不正确，请检查账号和密码")
        }
        if lower.contains("timed_out") || lower.contains("timed out") || lower.contains("timeout")
            || lower.contains("超时") {
            return .timeout("服务器没有响应，请检查网络和地址")
        }
        if lower.contains("bad_network_name") || lower.contains("bad network name")
            || lower.contains("no such") || lower.contains("not found") || lower.contains("not_found") {
            let shareText = share.isEmpty ? "该共享" : "共享「\(share)」"
            return .connectionFailed("\(shareText)不存在，请检查共享名称")
        }
        return .connectionFailed(message)
    }

    private static func mapFile(_ error: any Error, path: String) -> SMBClientError {
        if isMissing(error) { return .notFound(path) }
        return .ioFailed(readable(error))
    }

    private static func readable(_ error: any Error) -> String {
        if let error = error as? SMBClientError { return error.detail }
        let message = error.localizedDescription
        return message.isEmpty ? "未知错误" : message
    }

    private static func posixCode(_ error: any Error) -> POSIXErrorCode? {
        let ns = error as NSError
        guard ns.domain == NSPOSIXErrorDomain else { return nil }
        return POSIXErrorCode(rawValue: Int32(ns.code))
    }

    private static func isMissing(_ error: any Error) -> Bool {
        guard let code = posixCode(error) else { return false }
        return code == .ENOENT || code == .ENOTDIR
    }

    private static func isExisting(_ error: any Error) -> Bool {
        posixCode(error) == .EEXIST
    }

    private static func looksDisconnected(_ error: any Error) -> Bool {
        guard let code = posixCode(error) else { return false }
        switch code {
        case .ENOTCONN, .ECONNRESET, .EPIPE, .EBADF,
             .ETIMEDOUT, .ECONNABORTED, .ENETDOWN, .ENETRESET, .EHOSTUNREACH, .ENETUNREACH:
            return true
        default: return false
        }
    }
}
