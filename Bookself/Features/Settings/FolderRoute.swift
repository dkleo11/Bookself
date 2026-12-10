import Foundation

/// 文件夹浏览器专用的导航路由值。
///
/// 之前 `FolderLevelView` 用裸 `String` 作为 `NavigationLink(value:)` 的负载，
/// 只有自己声明了 `navigationDestination(for: String.self)` 的那个
/// `NavigationStack` 才会响应它。设置页根栈里声明了，所以「图书文件夹 › 浏览…」
/// 能逐级进入；但「管理服务器 → 服务器详情」是一个 sheet，sheet 里另起了一个
/// 没有任何导航目的地注册的 `NavigationStack`，在那里点文件夹时 SwiftUI
/// 找不到 String 的目的地，点击不报错、也不入栈，表现为「点了没反应」。
///
/// 换成专属类型后：
/// 1. 与其它 `String` 路由彻底解耦，不会互相抢占同类型注册；
/// 2. 承载浏览器的每个栈只要声明一次 `navigationDestination(for: FolderRoute.self)`
///    就能逐级进入，并且可以在各自的闭包里传入自己的 `SMBClient`（例如
///    服务器详情页里尚未保存的 draft 配置，而不是当前生效的那台服务器）。
struct FolderRoute: Hashable {
    /// 共享根目录下的绝对路径：以 "/" 开头、无尾斜杠、无 "." / ".." 段。
    let path: String

    init(path: String) {
        self.path = Self.normalize(path)
    }

    /// SMB 共享根目录。
    static let root = FolderRoute(path: "/")

    var isRoot: Bool { path == "/" }

    /// 当前目录名；根目录显示为「共享根目录」。
    var name: String {
        let parts = path.split(separator: "/").map(String.init)
        return parts.last ?? "共享根目录"
    }

    /// 面包屑：`共享根目录 › 图书 › 小说`。
    var breadcrumb: String {
        let parts = path.split(separator: "/").map(String.init)
        if parts.isEmpty { return "共享根目录" }
        return (["共享根目录"] + parts).joined(separator: " › ")
    }

    /// 上一级目录；根目录没有上一级（返回 `nil`，避免在栈底再压一个相同的根）。
    var parent: FolderRoute? {
        guard !isRoot else { return nil }
        var parts = path.split(separator: "/").map(String.init)
        guard let last = parts.popLast(), !last.isEmpty else { return nil }
        return FolderRoute(path: parts.isEmpty ? "/" : "/" + parts.joined(separator: "/"))
    }

    /// 规范化规则与 `SMBClient.normalizedPath` 完全一致：反斜杠转正斜杠、补前导 "/"、
    /// 丢掉空段与 "."、遇 ".." 回退一段。服务器返回的路径已经规范过，这里再规范一次
    /// 是幂等的，用来兜住调用方直接塞进来的原始字符串。
    static func normalize(_ raw: String) -> String {
        var value = raw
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
}
