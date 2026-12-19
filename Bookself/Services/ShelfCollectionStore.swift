import Foundation

struct ShelfCollection: Identifiable, Codable, Equatable {
    let id: String
    var name: String
    var bookKeys: [String] = []

    static func bookKey(bookID: String, remotePath: String?, folder: String?) -> String? {
        guard let folder else { return remotePath == nil ? bookID : nil }
        guard let remotePath else { return nil }
        let root = SMBClient.normalizedPath(folder)
        let prefix = root == "/" ? "/" : root + "/"
        let path = SMBClient.normalizedPath(remotePath)
        guard path.hasPrefix(prefix), path.count > prefix.count else { return nil }
        return String(path.dropFirst(prefix.count))
    }
}

/// 一次收藏夹改动要写回远端时的「意图」。
///
/// 收藏夹文件是整份 `collections-v1.json`，SMB 没有 CAS：只把本机改完的快照整份写回，
/// 会覆盖另一台设备刚建的收藏夹 / 刚加进去的书（用户只看到「收藏夹里少了一本」，
/// 没有任何错误）。所以写前重读远端，并按意图合并：
/// - 本机有、远端没有的收藏夹整份并入（新建不会丢）；
/// - 目标收藏夹的成员按「加 / 移出」显式意图作用在**远端最新**那一份上；
/// - 没被这次操作碰到的收藏夹一律保留远端版本（不把另一台设备的移出复活）。
enum ShelfCollectionEdit: Equatable {
    case create(collectionID: String)
    case add(bookKey: String, collectionID: String)
    case remove(bookKey: String, collectionID: String)
    case delete(collectionID: String)
    case rename(collectionID: String, newName: String)
}

/// 收藏夹的纯合并逻辑（无 IO，可单测）。
enum ShelfCollectionMerge {
    static func apply(
        local: [ShelfCollection],
        remote: [ShelfCollection],
        edit: ShelfCollectionEdit
    ) -> [ShelfCollection] {
        var result = remote

        switch edit {
        case .create(let collectionID):
            guard let localItem = local.first(where: { $0.id == collectionID }) else { return result }
            // 同 id 已在远端（另一台设备先同步了这一份）：成员取并集。
            if let index = result.firstIndex(where: { $0.id == collectionID }) {
                var keys = result[index].bookKeys
                for key in localItem.bookKeys where !keys.contains(key) { keys.append(key) }
                result[index].bookKeys = keys
                return result
            }
            // 远端已有同名收藏夹：把成员并进去，不建第二份重名收藏夹。
            if let index = result.firstIndex(where: { $0.name == localItem.name }) {
                var keys = result[index].bookKeys
                for key in localItem.bookKeys where !keys.contains(key) { keys.append(key) }
                result[index].bookKeys = keys
                return result
            }
            result.append(localItem)
            return result

        case .add(let bookKey, let collectionID):
            // 本机新建、远端快照里还没有的收藏夹：整份并入（不能因为「远端没有」就丢掉）。
            Self.appendLocalOnly(&result, local: local)
            guard let index = result.firstIndex(where: { $0.id == collectionID }) else { return result }
            if !result[index].bookKeys.contains(bookKey) {
                result[index].bookKeys.append(bookKey)
            }
            return result

        case .remove(let bookKey, let collectionID):
            Self.appendLocalOnly(&result, local: local)
            guard let index = result.firstIndex(where: { $0.id == collectionID }) else { return result }
            result[index].bookKeys.removeAll { $0 == bookKey }
            return result

        case .delete(let collectionID):
            // 意图是「这份收藏夹不存在了」：从远端最新快照移除，其它收藏夹保持远端版本。
            // 本机新建、远端还没有的收藏夹照常并入；被删的那份不能在并入时复活。
            result.removeAll { $0.id == collectionID }
            for item in local where item.id != collectionID
                && !result.contains(where: { $0.id == item.id }) {
                result.append(item)
            }
            return result

        case .rename(let collectionID, let newName):
            // 远端最新快照里找 id 改名；找不到就不动（另一台设备可能已删掉它）。
            guard let index = result.firstIndex(where: { $0.id == collectionID }) else { return result }
            // 改后与远端另一份收藏夹重名：成员取并集并进同名那份，移除原 id ——
            // 收藏夹文件里不能出现两份同名（下次 create 还会按名字合并，列表会错乱）。
            if let duplicate = result.firstIndex(where: { $0.id != collectionID && $0.name == newName }) {
                var keys = result[duplicate].bookKeys
                for key in result[index].bookKeys where !keys.contains(key) { keys.append(key) }
                result[duplicate].bookKeys = keys
                result.remove(at: index)
                return result
            }
            result[index].name = newName
            return result
        }
    }

    private static func appendLocalOnly(_ result: inout [ShelfCollection], local: [ShelfCollection]) {
        for item in local where !result.contains(where: { $0.id == item.id }) {
            result.append(item)
        }
    }
}

/// 同一收藏夹文件的写入闸门：同一身份同一时刻只允许一条 load→merge→save。
///
/// `LibraryView` 已经用 Task 链把界面上连续点出的操作串起来了，但那条链只在那个
/// 视图实例里有效（刷新、App 重启、另一条入口都会另起一条）。Store 层再串一次，
/// 保证任何调用方都不会让两次整份写交错。
actor ShelfCollectionWriteGate {
    static let shared = ShelfCollectionWriteGate()

    /// 用引用类型包一层，才能判断「字典里那一条还是不是我自己」。
    /// `Task` 是 struct 且不是 `Equatable`，没法直接比对。
    private final class TailBox {
        let task: Task<Void, Never>
        init(_ task: Task<Void, Never>) { self.task = task }
    }

    private var tails: [String: TailBox] = [:]

    func run(
        key: String,
        _ work: @escaping @Sendable () async throws -> [ShelfCollection]
    ) async throws -> [ShelfCollection] {
        let previous = tails[key]?.task
        let task = Task { () -> Result<[ShelfCollection], Error> in
            _ = await previous?.value
            do { return .success(try await work()) } catch { return .failure(error) }
        }
        let box = TailBox(Task { _ = await task.value })
        tails[key] = box
        let result = await task.value
        // 完成后只有「字典尾部仍是我」时才清：否则每本书 / 每个服务器目录的 key
        // 都会留一个已完成的 Task 在长驻进程中永不释放（字典只增不减）。
        if tails[key] === box { tails[key] = nil }
        return try result.get()
    }
}

struct ShelfCollectionStore {
    private let client: SMBClient?
    private let folder: String?
    private let defaultsKey: String

    init(
        settings: ServerSettings? = nil,
        password: String = "",
        defaultsKey: String = "bookself.localShelfCollections.v1",
        userInitiated: Bool = false
    ) {
        self.folder = settings.map { SMBClient.normalizedPath($0.folderPath) }
        self.client = settings.map {
            SMBClient(
                settings: $0, password: password, userInitiatedByDefault: userInitiated
            )
        }
        self.defaultsKey = defaultsKey
        if let settings {
            let host = settings.host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let share = settings.share.trimmingCharacters(in: .whitespacesAndNewlines)
            let port = settings.port == 0 ? 445 : settings.port
            let folder = SMBClient.normalizedPath(settings.folderPath)
            self.gateKey = "smb://\(host):\(port)/\(share)\(folder)/.bookself/collections-v1.json"
        } else {
            self.gateKey = "local:" + defaultsKey
        }
    }

    private var directory: String {
        SMBClient.normalizedPath((folder ?? "/") + "/.bookself")
    }

    private var filePath: String { directory + "/collections-v1.json" }

    /// 串行闸门的 key：按文件身份而不是对象实例（每次调用方都可能新建 store）。
    /// 必须带上完整服务器身份（host / port / share）：只用 `filePath` 时，两台 NAS
    /// 恰好有同名目录（`/books/.bookself/collections-v1.json` 非常常见）就会串门排队，
    /// 一台服务器卡住时另一台的收藏夹保存被无故串行化。
    /// 本机书库把 defaults key 也算进身份：单测用独立 key 时不会和 App 的写入互相排队。
    private let gateKey: String

    func load() async throws -> [ShelfCollection] {
        let data: Data
        if let client {
            do {
                data = try await client.data(at: filePath)
            } catch SMBClientError.notFound {
                // 主文件不在时也看一眼 `.bak`：rename 覆盖失败被回滚的窗口里，
                // 服务器上可能只剩 `writeAtomically` 留的那一份。
                if let recovered = try await backupCollections() { return recovered }
                return []
            }
            do {
                return try JSONDecoder().decode([ShelfCollection].self, from: data)
            } catch {
                // 主文件损坏：`writeAtomically` 每次写前都会把上一版留在 `.bak`，
                // 有就恢复（并把恢复结果写回主文件），否则收藏夹整份打不开。
                guard let recovered = try await backupCollections() else { throw error }
                try? await client.writeAtomically(try JSONEncoder().encode(recovered), to: filePath)
                return recovered
            }
        }
        guard let stored = UserDefaults.standard.data(forKey: defaultsKey) else { return [] }
        // 损坏就抛错：不能当成「没有收藏夹」再写一份空的覆盖掉服务器上的列表。
        return try JSONDecoder().decode([ShelfCollection].self, from: stored)
    }

    /// 读取 `.bak`；没有或同样解不开就返回 nil（由调用方决定是空列表还是抛错）。
    private func backupCollections() async throws -> [ShelfCollection]? {
        guard let client else { return nil }
        guard let backup = try? await client.data(at: filePath + ".bak"), !backup.isEmpty else {
            return nil
        }
        return try? JSONDecoder().decode([ShelfCollection].self, from: backup)
    }

    func create(_ name: String, bookKey: String? = nil) async throws -> [ShelfCollection] {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 80 else { throw CollectionError.invalidName }
        return try await ShelfCollectionWriteGate.shared.run(key: gateKey) { [self] in
            let collections = try await load()
            guard !collections.contains(where: { $0.name == trimmed }) else {
                throw CollectionError.duplicateName
            }
            let new = ShelfCollection(
                id: UUID().uuidString.lowercased(),
                name: trimmed,
                bookKeys: bookKey.map { [$0] } ?? []
            )
            return try await save(collections + [new], edit: .create(collectionID: new.id))
        }
    }

    func toggle(_ bookKey: String, in id: String) async throws -> [ShelfCollection] {
        try await ShelfCollectionWriteGate.shared.run(key: gateKey) { [self] in
            var collections = try await load()
            guard let index = collections.firstIndex(where: { $0.id == id }) else {
                throw CollectionError.missing
            }
            let adding: Bool
            if collections[index].bookKeys.contains(bookKey) {
                collections[index].bookKeys.removeAll { $0 == bookKey }
                adding = false
            } else {
                collections[index].bookKeys.append(bookKey)
                adding = true
            }
            let edit: ShelfCollectionEdit = adding
                ? .add(bookKey: bookKey, collectionID: id)
                : .remove(bookKey: bookKey, collectionID: id)
            return try await save(collections, edit: edit)
        }
    }

    /// 删除一份收藏夹。只删收藏夹本身，成员书目的文件留在书库。
    func delete(_ id: String) async throws -> [ShelfCollection] {
        try await ShelfCollectionWriteGate.shared.run(key: gateKey) { [self] in
            var collections = try await load()
            guard collections.contains(where: { $0.id == id }) else {
                throw CollectionError.missing
            }
            collections.removeAll { $0.id == id }
            return try await save(collections, edit: .delete(collectionID: id))
        }
    }

    /// 重命名一份收藏夹。校验与 create 对齐：去空白后 1 至 80 字符、不与其它收藏夹重名。
    func rename(_ id: String, to newName: String) async throws -> [ShelfCollection] {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 80 else { throw CollectionError.invalidName }
        return try await ShelfCollectionWriteGate.shared.run(key: gateKey) { [self] in
            var collections = try await load()
            guard let index = collections.firstIndex(where: { $0.id == id }) else {
                throw CollectionError.missing
            }
            guard !collections.contains(where: { $0.id != id && $0.name == trimmed }) else {
                throw CollectionError.duplicateName
            }
            collections[index].name = trimmed
            return try await save(collections, edit: .rename(collectionID: id, newName: trimmed))
        }
    }

    /// 写整份文件：写前重读远端最新，按意图合并后再原子写回。
    /// 旧实现直接写本机快照，两台设备同时改 / 本机连点会静默丢成员。
    private func save(_ collections: [ShelfCollection], edit: ShelfCollectionEdit) async throws -> [ShelfCollection] {
        let latest = try await load()
        let merged = ShelfCollectionMerge.apply(local: collections, remote: latest, edit: edit)
        let data = try JSONEncoder().encode(merged)
        if let client {
            try await client.createDirectory(directory)
            // 原子写：截断的 collections-v1.json 会让收藏夹整份无法加载。
            try await client.writeAtomically(data, to: filePath)
        } else {
            UserDefaults.standard.set(data, forKey: defaultsKey)
        }
        return merged
    }

    private enum CollectionError: LocalizedError {
        case invalidName, duplicateName, missing

        var errorDescription: String? {
            switch self {
            case .invalidName: "收藏夹名称需为 1 至 80 个字符。"
            case .duplicateName: "当前书库已有同名收藏夹。"
            case .missing: "这个收藏夹已不存在，请刷新书库后重试。"
            }
        }
    }
}
