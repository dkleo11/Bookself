import Foundation

/// Home-server connection + local cache preferences.
struct ServerSettings: Codable, Equatable {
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

    /// Tolerant decoder: older/partial UserDefaults payloads must not reset the
    /// whole server configuration just because a new field was added later.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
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

/// Persists `ServerSettings` in UserDefaults and the SMB password in Keychain.
@MainActor
final class ServerSettingsStore: ObservableObject {
    static let shared = ServerSettingsStore()

    @Published var settings: ServerSettings {
        didSet { save() }
    }

    private let defaultsKey = "bookself.serverSettings"
    private let passwordKey = "bookself.smbPassword"

    private init() {
        if let data = UserDefaults.standard.data(forKey: defaultsKey),
           let decoded = try? JSONDecoder().decode(ServerSettings.self, from: data) {
            settings = decoded
        } else {
            settings = ServerSettings()
        }
    }

    var password: String {
        KeychainStore.string(for: passwordKey) ?? ""
    }

    func setPassword(_ value: String) {
        KeychainStore.set(value, for: passwordKey)
        objectWillChange.send()
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(settings) else { return }
        UserDefaults.standard.set(data, forKey: defaultsKey)
    }
}

/// Minimal Keychain wrapper for the SMB password.
enum KeychainStore {
    static func set(_ value: String, for key: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: key,
            kSecAttrService as String: "com.leo.bookself",
        ]
        SecItemDelete(query as CFDictionary)
        guard !value.isEmpty else { return }
        var add = query
        add[kSecValueData as String] = value.data(using: .utf8)!
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let status = SecItemAdd(add as CFDictionary, nil)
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
