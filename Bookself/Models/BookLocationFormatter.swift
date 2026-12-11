import Foundation

/// 详情页「位置」的展示文案。纯函数，方便单测。
/// 本机书固定「本机」；服务器书按 `remoteShelfIdentity` 找回对应 profile
/// 的友好名，找不到（服务器已删除 / 无身份老书）回退「服务器」；
/// 书的来源信息缺失时显示「—」。
enum BookLocationFormatter {
    /// profile 的匹配输入：稳定服务器身份 + 用户可见名称。
    /// 调用方从 `ServerSettingsStore.profiles` 构造，匹配逻辑本身不碰单例。
    struct ServerEntry: Equatable {
        let identity: String
        let displayName: String

        init(identity: String, displayName: String) {
            self.identity = identity
            self.displayName = displayName
        }
    }

    static func string(origin: BookOrigin?,
                       shelfIdentity: String?,
                       servers: [ServerEntry]) -> String {
        switch origin {
        case .local:
            return "本机"
        case .server:
            guard let identity = shelfIdentity?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !identity.isEmpty,
                  let matched = servers.first(where: {
                      $0.identity.trimmingCharacters(in: .whitespacesAndNewlines) == identity
                  }),
                  !matched.displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else {
                return "服务器"
            }
            return matched.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        case nil:
            return "—"
        }
    }
}
