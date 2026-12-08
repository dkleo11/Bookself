import Foundation
import SwiftUI

/// 检查更新：从官方自托管的 AltStore 兼容软件源读取最新版本。
/// 设置 › 软件更新 的「自动检查更新」开启后，App 启动 / 回到前台时静默检查；
/// 发现比本机新的版本时弹一次窗，同一个版本（版本号 + 构建号）只提示一次。
/// 只提示，不下载、不安装 —— 更新仍走 AltStore / 侧载工具。
///
/// 软件源与发布页地址硬编码为官方地址（与 Lietae 一致），设置里不提供修改入口。
@MainActor
final class UpdateChecker: ObservableObject {
    static let shared = UpdateChecker()

    /// iOS 渠道标识：匹配软件源里的 `bundleIdentifier`，与 Android 条目分开。
    static let channelBundleID = "com.leo.bookself"
    /// 官方软件源（AltStore 兼容 source.json），托管在 Bookself 仓库的 GitHub Pages。
    static let officialFeedURL = URL(string: "https://dkleo11.github.io/Bookself/source.json")!
    /// 官方发布页；更新弹窗的「前往下载」跳这里。
    static let officialReleasePageURL = URL(string: "https://github.com/dkleo11/Bookself/releases/latest")!
    /// 自动检查节流：两小时内不重复请求网络；手动检查不受限。
    static let autoCheckInterval: TimeInterval = 2 * 3600

    struct Prompt: Identifiable, Equatable {
        let version: String
        let build: String
        let notes: String
        let releasePageURL: URL

        var id: String { "\(version)/\(build)" }
    }

    enum ManualResult: Equatable {
        case upToDate(String)       // 已是最新（本机版本号 x (y)）
        case prompted(String)       // 发现新版本，弹窗交给根视图
        case alreadyNotified(String)
        case failed(String)         // 手动检查的错误文案
    }

    enum CheckFailure: LocalizedError {
        case http(Int)
        case offline

        var errorDescription: String? {
            switch self {
            case .http(let code): return "更新源返回 HTTP \(code)，请稍后重试。"
            case .offline: return "暂时无法检查更新，请确认网络后重试。"
            }
        }
    }

    /// 有新版本待提示时由根视图弹窗消费。
    @Published var prompt: Prompt?
    @Published private(set) var isChecking = false
    /// 最近一次检查的结论，设置页就地显示。
    @Published private(set) var lastOutcome: String?

    private let defaults: UserDefaults
    private let fetch: (URL) async throws -> Data

    init(defaults: UserDefaults = .standard, fetch: ((URL) async throws -> Data)? = nil) {
        self.defaults = defaults
        self.fetch = fetch ?? UpdateChecker.fetchOverNetwork
    }

    // MARK: - 配置

    var autoCheckEnabled: Bool {
        guard defaults.object(forKey: UpdateDefaults.autoCheck) != nil else { return true }
        return defaults.bool(forKey: UpdateDefaults.autoCheck)
    }

    /// 当前生效的软件源：官方地址硬编码；DEBUG 下可用 UPDATE_CHECK_SOURCE_URL
    /// 指向本地 mock 源联调（simctl launch 时注入环境变量）。
    var feedURL: URL {
        #if DEBUG
        if let raw = ProcessInfo.processInfo.environment["UPDATE_CHECK_SOURCE_URL"],
           let url = UpdateChecker.url(from: raw) {
            return url
        }
        #endif
        return Self.officialFeedURL
    }

    /// 发布页（硬编码官方地址；弹窗「前往下载」跳这里）。
    var releasePageURL: URL { Self.officialReleasePageURL }

    private static func url(from raw: String?) -> URL? {
        guard let text = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty,
              let url = URL(string: text), let scheme = url.scheme?.lowercased(),
              ["http", "https", "file"].contains(scheme) else { return nil }
        return url
    }

    // MARK: - 检查

    /// 自动检查（启动 / 回前台调用）：开关关闭或处于节流窗口时直接跳过。
    func checkIfDue() async {
        guard !isChecking else { return }
        let last = defaults.object(forKey: UpdateDefaults.lastCheckAt) as? Date
        guard UpdateLogic.shouldCheck(lastCheckAt: last,
                                       now: Date(),
                                       autoEnabled: autoCheckEnabled,
                                       interval: Self.autoCheckInterval) else { return }
        _ = await runCheck()
    }

    /// 手动检查（设置页「立即检查更新」）：不受节流限制。
    func checkNow() async -> ManualResult {
        await runCheck()
    }

    private func runCheck() async -> ManualResult {
        guard !isChecking else { return .failed("正在检查更新，请稍候。") }
        let url = feedURL

        isChecking = true
        defer { isChecking = false }
        // 先落检查时间再发请求：无论成败，两小时节流窗口都从这次尝试算起。
        defaults.set(Date(), forKey: UpdateDefaults.lastCheckAt)

        do {
            let data = try await fetch(url)
            let remote = try UpdateFeed.latest(in: data, channel: .ios, bundleID: Self.channelBundleID)
            let local = BookselfVersion.info

            guard UpdateLogic.isNewer(remoteVersion: remote.version,
                                      remoteBuild: remote.build,
                                      localVersion: local.version,
                                      localBuild: local.build) else {
                lastOutcome = "已是最新版本（\(local.text)）"
                return .upToDate(local.text)
            }

            let key = UpdateLogic.promptKey(version: remote.version, build: remote.build)
            if defaults.string(forKey: UpdateDefaults.prompted) == key {
                lastOutcome = "新版本 \(remote.version) 此前已提示过"
                return .alreadyNotified(remote.version)
            }
            // 先落记录再弹窗：同一个版本无论检查多少次都只提示一次。
            defaults.set(key, forKey: UpdateDefaults.prompted)
            lastOutcome = "发现新版本 \(remote.version)（构建 \(remote.build)）"
            prompt = Prompt(version: remote.version,
                            build: remote.build,
                            notes: remote.notes,
                            releasePageURL: releasePageURL)
            return .prompted(remote.version)
        } catch {
            let message = (error as? LocalizedError)?.errorDescription
                ?? "暂时无法检查更新，请确认网络后重试。"
            lastOutcome = message
            return .failed(message)
        }
    }

    private static func fetchOverNetwork(_ url: URL) async throws -> Data {
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.cachePolicy = .reloadIgnoringLocalCacheData
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            if let http = response as? HTTPURLResponse,
               !(200..<300).contains(http.statusCode) {
                throw CheckFailure.http(http.statusCode)
            }
            return data
        } catch let failure as CheckFailure {
            throw failure
        } catch let failure as UpdateFeedError {
            throw failure
        } catch {
            throw CheckFailure.offline
        }
    }
}

// MARK: - 界面接线

/// App 启动 / 回到前台时自动检查，发现新版本弹一次窗。
/// 弹窗只在有新版且该版本未提示过时出现；「前往下载」固定跳官方发布页。
struct UpdateCheckLifecycle: ViewModifier {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    @ObservedObject private var checker = UpdateChecker.shared

    func body(content: Content) -> some View {
        content
            .task { await checker.checkIfDue() }
            .onChange(of: scenePhase) { _, phase in
                guard phase == .active else { return }
                Task { await checker.checkIfDue() }
            }
            .alert(alertTitle, isPresented: promptBinding, presenting: checker.prompt) { prompt in
                Button("前往下载") { openURL(prompt.releasePageURL) }
                Button("以后再说", role: .cancel) {}
            } message: { prompt in
                Text(alertMessage(for: prompt))
            }
    }

    private var promptBinding: Binding<Bool> {
        Binding(
            get: { checker.prompt != nil },
            set: { showing in if !showing { checker.prompt = nil } }
        )
    }

    private var alertTitle: String {
        if let prompt = checker.prompt { return "发现新版本 \(prompt.version)" }
        return "发现新版本"
    }

    private func alertMessage(for prompt: UpdateChecker.Prompt) -> String {
        var parts: [String] = []
        if !prompt.notes.isEmpty { parts.append(prompt.notes) }
        parts.append("在 AltStore / 侧载工具里刷新软件源即可更新，也可以点「前往下载」打开发布页。")
        parts.append("新版本 \(prompt.version)（构建 \(prompt.build)）。")
        return parts.joined(separator: "\n\n")
    }
}
