import Foundation

/// Home-server connection + local cache preferences.
///
/// A profile is one named SMB endpoint (host + share + books folder). Users can
/// keep several profiles side by side and switch the active one; the library,
/// home shelves, records and caches are all scoped to the selected profile's
/// server identity, so switching never mixes two servers' books.
struct ServerSettings: Codable, Equatable, Identifiable {
    /// Stable id of the profile. The migrated pre-profile config uses `legacy`.
    var profileID: String = ""
    /// User-visible name, e.g. "书房 NAS". Empty falls back to `displayName`.
    var name: String = ""
    /// Hostname or IP of the SMB server (e.g. 192.168.1.20 or nas.local).
    var host: String = ""
    var port: Int = 445
    /// SMB share name (e.g. personal_folder).
    var share: String = ""
    var username: String = ""
    /// Directory inside the share that holds the books. "/" means the share root.
    var folderPath: String = "/"
    /// Max bytes kept on device for downloaded books.
    var cacheLimitBytes: Int64 = CacheLimitOption.defaultOption.bytes

    init() {}

    var id: String { profileID.isEmpty ? "legacy" : profileID }

    /// Tolerant decoder: older/partial UserDefaults payloads must not reset the
    /// whole server configuration just because a new field was added later.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        profileID = try container.decodeIfPresent(String.self, forKey: .profileID) ?? ""
        name = try container.decodeIfPresent(String.self, forKey: .name) ?? ""
        host = try container.decodeIfPresent(String.self, forKey: .host) ?? ""
        port = try container.decodeIfPresent(Int.self, forKey: .port) ?? 445
        share = try container.decodeIfPresent(String.self, forKey: .share) ?? ""
        username = try container.decodeIfPresent(String.self, forKey: .username) ?? ""
        folderPath = try container.decodeIfPresent(String.self, forKey: .folderPath) ?? "/"
        cacheLimitBytes = try container.decodeIfPresent(Int64.self, forKey: .cacheLimitBytes)
            ?? CacheLimitOption.defaultOption.bytes
    }

    var isConfigured: Bool {
        !host.trimmingCharacters(in: .whitespaces).isEmpty &&
        !share.trimmingCharacters(in: .whitespaces).isEmpty &&
        !username.trimmingCharacters(in: .whitespaces).isEmpty
    }

    var serverURLText: String {
        "smb://\(host)\(port == 445 ? "" : ":\(port)")/\(share)"
    }

    var folderDisplay: String {
        folderPath == "/" || folderPath.isEmpty ? "共享根目录" : folderPath
    }

    /// 主屏只显示这个名称；没有自定义名称时退回共享名 / 「家庭服务器」。
    var displayName: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        let shareName = share.trimmingCharacters(in: .whitespacesAndNewlines)
        return shareName.isEmpty ? "家庭服务器" : shareName
    }

    /// 书库左上角选择器的主文案：自定义名称优先；未命名时回退服务器地址
    /// （不能退回共享名，用户要看到自己起的名字，没有名字才看到地址）。
    var selectorTitle: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? serverURLText : trimmed
    }

    /// 一行地址说明，绝不包含用户名或密码。
    var endpointSummary: String {
        if !isConfigured { return "尚未配置" }
        return "\(serverURLText) · \(folderDisplay)"
    }
}

/// Options exposed in Settings for the on-device book cache.
struct CacheLimitOption: Identifiable, Hashable {
    let bytes: Int64
    let label: String
    var id: Int64 { bytes }

    static let all: [CacheLimitOption] = [
        .init(bytes: 10 * 1024 * 1024, label: "10 MB"),
        .init(bytes: 50 * 1024 * 1024, label: "50 MB"),
        .init(bytes: 100 * 1024 * 1024, label: "100 MB"),
        .init(bytes: 300 * 1024 * 1024, label: "300 MB"),
        .init(bytes: 500 * 1024 * 1024, label: "500 MB"),
        .init(bytes: 1024 * 1024 * 1024, label: "1 GB"),
        .init(bytes: 1536 * 1024 * 1024, label: "1.5 GB"),
        .init(bytes: 2048 * 1024 * 1024, label: "2 GB"),
    ]

    static let defaultOption = CacheLimitOption(bytes: 300 * 1024 * 1024, label: "300 MB")

    static func label(for bytes: Int64) -> String {
        all.first(where: { $0.bytes == bytes })?.label ?? ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

/// Persists the list of `ServerSettings` profiles in UserDefaults and one SMB
/// password per profile in Keychain. `settings` is the active profile and keeps
/// the pre-profile call sites (`SMBClient`, `RemoteLibrary`, `BookCache`, …)
/// working unchanged.
@MainActor
final class ServerSettingsStore: ObservableObject {
    static let shared = ServerSettingsStore()

    /// 迁移前的老配置固定使用这个 id，服务器身份 / 书 id / 缓存 key 因此不变。
    static let legacyProfileID = "legacy"

    /// The active profile. Edits made through this property are written back to
    /// the matching entry in `profiles` and persisted immediately.
    @Published var settings: ServerSettings {
        didSet { persistActiveSettings() }
    }

    @Published private(set) var profiles: [ServerSettings] = []
    @Published private(set) var activeProfileID: String = ""

    private let profilesKey = "bookself.serverProfiles"
    private let activeKey = "bookself.activeServerProfileID"
    /// 仍然写一份老单配置，供 BookCache / 旧版本 App 读取，升级可回退。
    private let legacyDefaultsKey = "bookself.serverSettings"
    private let legacyPasswordKey = "bookself.smbPassword"
    private func passwordKey(for profile: ServerSettings) -> String {
        "bookself.smbPassword.\(profile.id)"
    }

    private init() {
        let loaded: (profiles: [ServerSettings], activeID: String)
        if let data = UserDefaults.standard.data(forKey: profilesKey),
           let decoded = try? JSONDecoder().decode([ServerSettings].self, from: data),
           !decoded.isEmpty {
            let normalized = Self.normalizedProfiles(decoded)
            let storedActive = UserDefaults.standard.string(forKey: activeKey)
            let active = normalized.contains(where: { $0.id == storedActive })
                ? (storedActive ?? normalized[0].id)
                : normalized[0].id
            loaded = (normalized, active)
        } else {
            // 单配置 → 多配置迁移：保留原值，写死 legacy id，首次启动即可见。
            var legacy = Self.loadLegacySettings()
            legacy.profileID = Self.legacyProfileID
            if legacy.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                legacy.name = "家庭服务器"
            }
            loaded = ([legacy], legacy.id)
        }
        profiles = loaded.profiles
        activeProfileID = loaded.activeID
        settings = loaded.profiles.first(where: { $0.id == loaded.activeID }) ?? loaded.profiles[0]

        // 老密码复制到按 profile 分区的 Keychain 键；老键继续保留。
        let legacyStored = KeychainStore.string(for: legacyPasswordKey) ?? ""
        let scoped = KeychainStore.string(for: passwordKey(for: settings)) ?? ""
        if scoped.isEmpty, !legacyStored.isEmpty {
            KeychainStore.set(legacyStored, for: passwordKey(for: settings))
        }
        saveProfiles()
        saveActive()
    }

    private static func loadLegacySettings() -> ServerSettings {
        let key = "bookself.serverSettings"
        guard let data = UserDefaults.standard.data(forKey: key),
              let decoded = try? JSONDecoder().decode(ServerSettings.self, from: data) else {
            return ServerSettings()
        }
        return decoded
    }

    /// 空 id 的旧条目补一个稳定 id；重复 id 只保留第一条。
    private static func normalizedProfiles(_ list: [ServerSettings]) -> [ServerSettings] {
        var seen = Set<String>()
        return list.compactMap { profile in
            var profile = profile
            if profile.profileID.trimmingCharacters(in: .whitespaces).isEmpty {
                profile.profileID = UUID().uuidString
            }
            guard seen.insert(profile.id).inserted else { return nil }
            return profile
        }
    }

    // MARK: - Password

    var password: String {
        password(for: settings)
    }

    func password(for profile: ServerSettings) -> String {
        if let scoped = KeychainStore.string(for: passwordKey(for: profile)), !scoped.isEmpty {
            return scoped
        }
        if profile.id == Self.legacyProfileID {
            return KeychainStore.string(for: legacyPasswordKey) ?? ""
        }
        return ""
    }

    func setPassword(_ value: String) {
        setPassword(value, for: settings)
    }

    func setPassword(_ value: String, for profile: ServerSettings) {
        KeychainStore.set(value, for: passwordKey(for: profile))
        if profile.id == Self.legacyProfileID {
            // 兼容仍读老键的 BookCache / 旧版本。
            KeychainStore.set(value, for: legacyPasswordKey)
        }
        objectWillChange.send()
    }

    // MARK: - Profiles

    /// 切换当前服务器。调用方负责刷新书库 / 同步协调器。
    func activate(_ id: String) {
        guard let profile = profiles.first(where: { $0.id == id }), id != activeProfileID else { return }
        activeProfileID = id
        settings = profile
        saveActive()
    }

    /// 新增一台服务器（未配置状态），默认名「服务器 N」。不自动切换当前服务器，
    /// 避免用户取消编辑后首页突然变空。
    @discardableResult
    func addProfile(name: String? = nil) -> ServerSettings {
        var profile = ServerSettings()
        profile.profileID = UUID().uuidString
        let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        profile.name = trimmed.isEmpty ? "服务器 \(profiles.count + 1)" : trimmed
        profile.cacheLimitBytes = settings.cacheLimitBytes
        profiles.append(profile)
        saveProfiles()
        return profile
    }

    /// 更新某台服务器的全部字段（编辑器保存时使用）。
    func updateProfile(_ profile: ServerSettings) {
        guard let index = profiles.firstIndex(where: { $0.id == profile.id }) else { return }
        var updated = profile
        updated.profileID = profile.id
        profiles[index] = updated
        if updated.id == activeProfileID {
            // 赋值会触发 didSet → persistActiveSettings，把同一份值写回与持久化。
            settings = updated
        } else {
            saveProfiles()
        }
    }

    func renameProfile(_ id: String, to name: String) {
        guard var profile = profiles.first(where: { $0.id == id }) else { return }
        profile.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        updateProfile(profile)
    }

    /// 删除配置。服务器上的书/记录不删；仅从本机书架隐藏该服务器。
    func deleteProfile(_ id: String) {
        guard profiles.count > 1 else { return }
        profiles.removeAll { $0.id == id }
        var removed = ServerSettings()
        removed.profileID = id
        KeychainStore.set("", for: passwordKey(for: removed))
        if id == Self.legacyProfileID {
            KeychainStore.set("", for: legacyPasswordKey)
        }
        if activeProfileID == id, let next = profiles.first {
            activeProfileID = ""
            activate(next.id)
        } else {
            saveProfiles()
        }
    }

    func profile(id: String) -> ServerSettings? {
        profiles.first(where: { $0.id == id })
    }

    // MARK: - Display names

    /// 服务器身份 → 服务器显示名；找不到（服务器已删除 / 老书没有身份）返回 nil。
    func displayName(forShelfIdentity identity: String?) -> String? {
        guard let identity = identity?.trimmingCharacters(in: .whitespacesAndNewlines),
              !identity.isEmpty else { return nil }
        return profiles.first {
            ReaderSyncCoordinator.identity(for: $0) == identity
        }?.displayName
    }

    /// 书的作者栏来源名：本机书固定「本机」；服务器书按 `remoteShelfIdentity`
    /// 找回对应 profile 的显示名，找不到（服务器已删除 / 无身份老书）回退「服务器」。
    func sourceDisplayName(for book: Book) -> String {
        if book.originResolved == .local { return "本机" }
        return displayName(forShelfIdentity: book.remoteShelfIdentity) ?? "服务器"
    }

    // MARK: - Persistence

    private func persistActiveSettings() {
        var updated = settings
        if updated.profileID.isEmpty {
            updated.profileID = activeProfileID.isEmpty ? Self.legacyProfileID : activeProfileID
        }
        if let index = profiles.firstIndex(where: { $0.id == updated.id }) {
            profiles[index] = updated
        } else {
            profiles.append(updated)
        }
        if activeProfileID.isEmpty { activeProfileID = updated.id }
        saveProfiles()
        saveActive()
    }

    private func saveProfiles() {
        guard let data = try? JSONEncoder().encode(profiles) else { return }
        UserDefaults.standard.set(data, forKey: profilesKey)
        // 兼容层：把当前服务器也写进老键（BookCache 与旧版 App 读它）。
        if let active = profiles.first(where: { $0.id == activeProfileID }) ?? profiles.first,
           let legacy = try? JSONEncoder().encode(active) {
            UserDefaults.standard.set(legacy, forKey: legacyDefaultsKey)
        }
    }

    private func saveActive() {
        UserDefaults.standard.set(activeProfileID, forKey: activeKey)
    }
}

/// Minimal Keychain wrapper for the SMB password.
enum KeychainStore {
    private static func baseQuery(for key: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: key,
            kSecAttrService as String: "com.leo.bookself",
        ]
    }

    /// 写入 / 清除一项。空值 = 删除。
    ///
    /// 旧实现「先 `SecItemDelete` 再 `SecItemAdd`」：`SecItemAdd` 失败（设备未解锁、
    /// 钥匙串暂时不可用、配额满）时旧密码已经被删掉，用户既连不上服务器、也找不回密码，
    /// 而日志里只有一行警告。现在先原地 `SecItemUpdate`，只有「条目不存在」才 `Add`；
    /// 更新失败时原值保持不变。
    static func set(_ value: String, for key: String) {
        let query = baseQuery(for: key)
        guard !value.isEmpty else {
            let status = SecItemDelete(query as CFDictionary)
            if status != errSecSuccess && status != errSecItemNotFound {
                NSLog("Bookself: Keychain 删除失败（\(key)），OSStatus=\(status)")
            }
            return
        }
        let attributes: [String: Any] = [
            kSecValueData as String: Data(value.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]
        var status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var add = query
            add.merge(attributes) { _, new in new }
            status = SecItemAdd(add as CFDictionary, nil)
        }
        if status != errSecSuccess {
            // 写失败会让「密码看起来保存了，下次连服务器却报登录失败」，必须留痕。
            NSLog("Bookself: Keychain 写入失败（\(key)），OSStatus=\(status)")
        }
    }

    static func string(for key: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: key,
            kSecAttrService as String: "com.leo.bookself",
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
