import Foundation

/// 更新检查相关 UserDefaults 键。设置页用同名字符串绑定 `@AppStorage`，
/// 检查器每次检查时重新读取，改开关立即生效。
/// 软件源与发布页地址不在这里：它们硬编码在 `UpdateChecker.officialFeedURL` /
/// `officialReleasePageURL`，设置里不提供修改入口。
enum UpdateDefaults {
    /// 自动检查开关（默认开，与 Lietae 同键名）
    static let autoCheck = "autoUpdateCheck"
    /// 上次自动检查时间（节流用）
    static let lastCheckAt = "updateLastCheckAt"
    /// 已提示过的版本键："<version>/<build>"
    static let prompted = "updatePromptedVersion"
}

/// 本机版本号（CFBundleShortVersionString / CFBundleVersion）。
enum BookselfVersion {
    static var short: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
    }

    static var build: String {
        Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
    }

    static var info: UpdateVersionInfo {
        UpdateVersionInfo(version: short, build: build)
    }
}

struct UpdateVersionInfo: Equatable {
    let version: String
    let build: String

    var text: String { "\(version) (\(build))" }
}

/// 平台渠道：iOS 与 Android 的条目在同一份软件源里按各自字段匹配，互不误用。
enum UpdateChannel {
    case ios
    case android
}

/// 版本 / 构建号比较与节流判定的纯逻辑（不依赖网络与 UI，可直接单测）。
enum UpdateLogic {
    /// 「1.2.3」→ [1,2,3]；任一段不是整数就整体判为无法解析。
    static func numericComponents(_ raw: String?) -> [Int]? {
        guard let text = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        var parts: [Int] = []
        for piece in text.split(separator: ".", omittingEmptySubsequences: false) {
            guard let value = Int(piece) else { return nil }
            parts.append(value)
        }
        return parts
    }

    /// 按段数值比较，缺位补 0：「1.0」与「1.0.0」视为相同。
    static func compareNumeric(_ lhs: [Int], _ rhs: [Int]) -> Int {
        for index in 0..<max(lhs.count, rhs.count) {
            let left = index < lhs.count ? lhs[index] : 0
            let right = index < rhs.count ? rhs[index] : 0
            if left != right { return left > right ? 1 : -1 }
        }
        return 0
    }

    static func buildNumber(_ raw: String?) -> Int? {
        guard let text = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return Int(text)
    }

    /// 是否有更新：先比版本号（跨版本时以版本号为准，避免「旧版本号 + 更大构建号」误报），
    /// 版本号相同再比构建号（同版本重新打包、构建号更大的算新版本）。
    /// 两个版本号都无法解析时才只看构建号；都不可解析一律判「没有新版」，宁可漏提示也不误报。
    static func isNewer(remoteVersion: String, remoteBuild: String, localVersion: String, localBuild: String) -> Bool {
        if let remote = numericComponents(remoteVersion), let local = numericComponents(localVersion) {
            let order = compareNumeric(remote, local)
            if order != 0 { return order > 0 }
        }
        guard let remote = buildNumber(remoteBuild), let local = buildNumber(localBuild) else { return false }
        return remote > local
    }

    /// 一次性提示键：版本号 + 构建号都变才算下一个版本。
    static func promptKey(version: String, build: String) -> String {
        "\(version.trimmingCharacters(in: .whitespacesAndNewlines))/\(build.trimmingCharacters(in: .whitespacesAndNewlines))"
    }

    /// 自动检查节流：开关关闭不检查；从未检查过则检查；间隔内跳过。手动检查不走这里。
    static func shouldCheck(lastCheckAt: Date?, now: Date, autoEnabled: Bool, interval: TimeInterval) -> Bool {
        guard autoEnabled else { return false }
        guard let last = lastCheckAt else { return true }
        return now.timeIntervalSince(last) >= interval
    }
}

/// 软件源（AltStore source.json 的子集）解析。
/// 宽松读取：`version` / `buildVersion` 可能是字符串也可能是数字。
struct UpdateFeedVersion: Equatable {
    let version: String
    let build: String
    let notes: String
}

enum UpdateFeedError: LocalizedError {
    case unreadable
    case channelMissing(String)

    var errorDescription: String? {
        switch self {
        case .unreadable:
            return "更新源内容无法解析，请检查软件源地址。"
        case .channelMissing(let identifier):
            return "更新源里没有 \(identifier) 的版本信息，请检查软件源地址。"
        }
    }
}

enum UpdateFeed {
    /// AltStore 约定 `versions[0]` 是最新版，发布流程总把新版本放在最前面。
    static func latest(in data: Data, channel: UpdateChannel, bundleID: String) throws -> UpdateFeedVersion {
        guard let root = try? JSONSerialization.jsonObject(with: data),
              let object = root as? [String: Any],
              let apps = object["apps"] as? [[String: Any]] else {
            throw UpdateFeedError.unreadable
        }
        for app in apps where matches(app, channel: channel, bundleID: bundleID) {
            guard let versions = app["versions"] as? [[String: Any]],
                  let first = versions.first else { continue }
            return UpdateFeedVersion(
                version: scalarText(first["version"]),
                build: scalarText(first["buildVersion"]),
                notes: (first["localizedDescription"] as? String)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            )
        }
        throw UpdateFeedError.channelMissing(bundleID)
    }

    /// 渠道分开匹配：Android 只认同 `androidPackageName`（或显式 platform=android 的条目），
    /// iOS 只认 `bundleIdentifier` 且不是 Android 条目 —— 同一个包名两端共存时各取各的版本。
    private static func matches(_ app: [String: Any], channel: UpdateChannel, bundleID: String) -> Bool {
        let platform = (app["platform"] as? String)?.lowercased()
        switch channel {
        case .ios:
            guard platform != "android" else { return false }
            return (app["bundleIdentifier"] as? String) == bundleID
        case .android:
            if let packageName = app["androidPackageName"] as? String, packageName == bundleID {
                return true
            }
            return platform == "android" && (app["bundleIdentifier"] as? String) == bundleID
        }
    }

    private static func scalarText(_ value: Any?) -> String {
        switch value {
        case let text as String: return text.trimmingCharacters(in: .whitespacesAndNewlines)
        case let number as NSNumber: return number.stringValue
        default: return ""
        }
    }
}
