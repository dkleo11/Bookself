import Foundation

struct ShelfCollection: Identifiable, Codable, Equatable {
    let id: String
    let name: String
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

struct ShelfCollectionStore {
    private let client: SMBClient?
    private let folder: String?
    private let defaultsKey = "bookself.localShelfCollections.v1"

    init(settings: ServerSettings? = nil, password: String = "") {
        self.folder = settings.map { SMBClient.normalizedPath($0.folderPath) }
        self.client = settings.map { SMBClient(settings: $0, password: password) }
    }

    private var directory: String {
        SMBClient.normalizedPath((folder ?? "/") + "/.bookself")
    }

    func load() async throws -> [ShelfCollection] {
        let data: Data
        if let client {
            do {
                data = try await client.data(at: directory + "/collections-v1.json")
            } catch SMBClientError.notFound {
                return []
            }
        } else {
            guard let stored = UserDefaults.standard.data(forKey: defaultsKey) else { return [] }
            data = stored
        }
        return try JSONDecoder().decode([ShelfCollection].self, from: data)
    }

    func create(_ name: String, bookKey: String? = nil) async throws -> [ShelfCollection] {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 80 else { throw CollectionError.invalidName }
        var collections = try await load()
        guard !collections.contains(where: { $0.name == trimmed }) else { throw CollectionError.duplicateName }
        collections.append(ShelfCollection(id: UUID().uuidString.lowercased(), name: trimmed, bookKeys: bookKey.map { [$0] } ?? []))
        try await save(collections)
        return collections
    }

    func toggle(_ bookKey: String, in id: String) async throws -> [ShelfCollection] {
        var collections = try await load()
        guard let index = collections.firstIndex(where: { $0.id == id }) else { throw CollectionError.missing }
        if collections[index].bookKeys.contains(bookKey) {
            collections[index].bookKeys.removeAll { $0 == bookKey }
        } else {
            collections[index].bookKeys.append(bookKey)
        }
        try await save(collections)
        return collections
    }

    private func save(_ collections: [ShelfCollection]) async throws {
        let data = try JSONEncoder().encode(collections)
        if let client {
            try await client.createDirectory(directory)
            try await client.write(data, to: directory + "/collections-v1.json")
        } else {
            UserDefaults.standard.set(data, forKey: defaultsKey)
        }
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
