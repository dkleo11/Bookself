import Foundation

/// 阅读字体目录（与 Android `ReaderFonts.kt` 同一套选项与 id）。
///
/// 设计原则和 Android 一致：**字体的来源必须说得清**。每个选项要么有随包字体、
/// 要么明确是系统字体族；缺字体时回退系统字体并给出原因，绝不拿别的字体渲染
/// 却显示一个并不存在的字体名。
///
/// 商业授权字体不写进本目录、不随包分发：用户自己的字体一律走
/// `ReaderFontLibrary.importFont(from:)` 通用导入，菜单里只出现通用的「导入字体」。
struct ReaderFontOption: Identifiable, Equatable, Sendable {
    let id: String
    let label: String
    let menuLabel: String
    /// 系统字体族按优先级尝试的 PostScript 名（常规 / 粗体）。
    let regularNames: [String]
    let boldNames: [String]
    /// 导入校验：字体名必须命中的特征词（空 = 该固定选项不支持导入）。
    /// 目前目录里没有固定导入槽位；用户任意导入字体走
    /// `ReaderFontLibrary.importFont(from:)`，不经过这里的特征词，
    /// 因此不会再写死某一个商业字体名。
    let importTokens: [String]
    /// 是否随构建内置（宋体 / 圆体 / 楷体均为随包 OFL 字体文件）。
    let bundledInBuild: Bool
    /// 面板上的一句话说明（实际用的是哪一款字）。
    let detail: String

    var supportsImport: Bool { !importTokens.isEmpty }
}

enum ReaderFontCatalog {
    /// 与 iOS 既有 `bookself.reader.customFont` 存值逐字一致，不能改名，
    /// 否则老用户已选的字体会被重置。
    static let systemId = "system"
    static let songtiId = "songti"
    static let pingfangId = "pingfang"
    static let yuantiId = "yuanti"
    static let kaitiId = "kaiti"
    /// 旧版本内置过的固定导入槽位 id。已从 `options` 下线，不再出现在任何菜单；
    /// 常量与 `legacyAliases` 只保留给 UserDefaults 里的历史存值做解析 / 迁移，
    /// 不能改值（改了老用户的存值就对不上了）。
    static let cangerJinkai04Id = "tsangerJinKai04"
    static let georgiaId = "georgia"
    static let baskervilleId = "baskerville"
    static let palatinoId = "palatino"

    static let defaultId = systemId

    /// 用户自己导入的任意字体：id 以这个前缀开头，和内置 / 系统字体选项不会撞。
    /// 同一个家族的多个字重（Regular / Bold）会归到同一个 id，阅读时按需取字重。
    static let importedFontPrefix = "imported:"

    static func isImportedFontId(_ id: String?) -> Bool {
        guard let id else { return false }
        return id.hasPrefix(importedFontPrefix)
    }

    /// 导入字体的稳定 id：按字体文件里真实的 family name 归一化。
    /// 重启后重新扫描同一份文件会得到同一个 id，不依赖额外的清单文件。
    static func importedFontId(familyName: String) -> String {
        let token = normalizedToken(familyName)
        return importedFontPrefix + (token.isEmpty ? "font" : token)
    }

    /// 把本机已导入的字体包装成与系统字体同一种菜单选项。
    /// 标题一律用通用「导入字体」：不写死任何商业字体名，也不把用户的字体文件
    /// 名当成固定目录项。同时导入多款时带序号，便于区分；说明行同样只用
    /// 通用文案 + 文件数。真实族名只允许出现在 NSLog / 调试日志，不进任何 UI。
    static func importedOption(
        id: String,
        faceCount: Int,
        index: Int = 0,
        total: Int = 1
    ) -> ReaderFontOption {
        let title = total > 1 ? "导入字体 \(index + 1)" : "导入字体"
        let detail = faceCount > 1
            ? "本机导入字体文件（\(faceCount) 个文件）"
            : "本机导入字体文件"
        return ReaderFontOption(
            id: id,
            label: title,
            menuLabel: "\(title)（已导入）",
            regularNames: [],
            boldNames: [],
            importTokens: [],
            bundledInBuild: false,
            detail: detail
        )
    }

    /// Android 与旧版本的别名口径：迁移时不能丢用户已选的字。
    /// 目标 id 不在 `options` 里时（例如已下线的旧固定槽位），`normalize` 会继续
    /// 落到系统默认，而不会返回一个并不存在的选项。
    private static let legacyAliases: [String: String] = [
        "serif": songtiId,
        "sans": systemId,
        "sans-serif": systemId,
        "kaishu": kaitiId,
        "kai": kaitiId,
        "tsangerjinkai04": cangerJinkai04Id,
        "tsangerjinkai04-w02": cangerJinkai04Id,
        "tsangerjinkai04-w04": cangerJinkai04Id,
        "cangerjinkai04": cangerJinkai04Id,
        "canger": cangerJinkai04Id,
    ]

    /// 已下线的固定导入槽位：旧存值迁移时用它把老用户已导入的同一款字接回来。
    /// 只在内部核对字体 name 表用，不会出现在选项 / 菜单 / 任何用户可见文案里。
    private static let retiredSlotTokens: [String: [String]] = [
        cangerJinkai04Id.lowercased(): ["tsangerjinkai04", "仓耳今楷04"],
    ]

    /// 旧存值（含 Android 别名）指向一个已下线的固定导入槽位时，返回它的特征词；
    /// 其他 id 返回 nil。大小写与别名都按 `legacyAliases` 归一口径处理。
    static func retiredTokens(for id: String?) -> [String]? {
        let key = id?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        guard !key.isEmpty else { return nil }
        let canonical = legacyAliases[key] ?? key
        return retiredSlotTokens[canonical.lowercased()]
    }

    static let options: [ReaderFontOption] = {
        // 随包字体（宋体 / 圆体 / 楷体）在这里登记一次：目录是启动扫描、字体菜单、
        // 测试共同的最早入口，BookselfApp 只管历史上的 LXGW 登记；登记本身幂等。
        BundledFontRegistry.ensureRegistered()
        return [
        ReaderFontOption(
            id: systemId,
            label: "系统默认",
            menuLabel: "系统默认",
            regularNames: [],
            boldNames: [],
            importTokens: [],
            bundledInBuild: false,
            detail: "iOS 系统默认字体"
        ),
        ReaderFontOption(
            id: songtiId,
            label: "宋体",
            menuLabel: "宋体（思源宋体 SC）",
            // 首选随包思源宋体（OFL 1.1），系统 Songti SC 只作额外 fallback：
            // 模拟器 / 未预装字体的设备也必须能画出真实宋体字形。
            regularNames: ["NotoSerifCJKsc-Regular", "STSongti-SC-Regular", "SongtiSC-Regular"],
            boldNames: ["STSongti-SC-Bold", "SongtiSC-Bold", "NotoSerifCJKsc-Regular"],
            importTokens: [],
            bundledInBuild: true,
            detail: "内置思源宋体 SC（OFL 1.1）"
        ),
        ReaderFontOption(
            id: pingfangId,
            label: "黑体",
            menuLabel: "黑体（PingFang SC）",
            regularNames: ["PingFangSC-Regular"],
            boldNames: ["PingFangSC-Semibold", "PingFangSC-Medium"],
            importTokens: [],
            bundledInBuild: false,
            detail: "系统黑体 PingFang SC"
        ),
        ReaderFontOption(
            id: yuantiId,
            label: "圆体",
            menuLabel: "圆体（寒蝉圆体）",
            // 首选随包寒蝉圆体（OFL 1.1），系统 Yuanti SC 只作额外 fallback。
            // 注意实测 PostScript 名是下划线形式 `ChillRoundGothic_Regular`。
            regularNames: ["ChillRoundGothic_Regular", "STYuanti-SC-Regular", "YuantiSC-Regular"],
            boldNames: ["STYuanti-SC-Bold", "YuantiSC-Bold", "ChillRoundGothic_Regular"],
            importTokens: [],
            bundledInBuild: true,
            detail: "内置寒蝉圆体（OFL 1.1）"
        ),
        ReaderFontOption(
            id: kaitiId,
            label: "楷体",
            menuLabel: "楷体（KaiTi / 霞鹜文楷）",
            // 优先系统楷体；没有时回退随包 OFL 楷体（霞鹜文楷），保证是真楷体。
            regularNames: ["Kaiti SC", "STKaitiSC-Regular", "KaitiSC-Regular",
                           "LXGWWenKai-Regular"],
            boldNames: ["STKaitiSC-Bold", "KaitiSC-Bold",
                        "LXGWWenKai-Medium", "LXGWWenKai-Regular"],
            importTokens: [],
            bundledInBuild: true,
            detail: "系统楷体；本机没有系统楷体时用随包霞鹜文楷（SIL OFL 1.1）"
        ),
        ReaderFontOption(
            id: georgiaId, label: "Georgia", menuLabel: "Georgia",
            regularNames: ["Georgia"], boldNames: ["Georgia-Bold", "Georgia"],
            importTokens: [], bundledInBuild: false, detail: "系统字体 Georgia"
        ),
        ReaderFontOption(
            id: baskervilleId, label: "Baskerville", menuLabel: "Baskerville",
            regularNames: ["Baskerville"], boldNames: ["Baskerville-Bold", "Baskerville"],
            importTokens: [], bundledInBuild: false, detail: "系统字体 Baskerville"
        ),
        ReaderFontOption(
            id: palatinoId, label: "Palatino", menuLabel: "Palatino",
            regularNames: ["Palatino-Roman", "Palatino"],
            boldNames: ["Palatino-Bold", "Palatino-Roman"],
            importTokens: [], bundledInBuild: false, detail: "系统字体 Palatino"
        ),
        ]
    }()

    static func option(id: String?) -> ReaderFontOption? {
        let key = id?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        guard !key.isEmpty else { return nil }
        return options.first { $0.id.lowercased() == key }
    }

    /// 只做旧版本 / Android 别名映射；未知值返回 nil（不把未知悄悄当成系统字体）。
    static func aliasTarget(id raw: String?) -> String? {
        let key = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        guard !key.isEmpty else { return nil }
        return legacyAliases[key]
    }

    /// 旧值 / 未知值 → 目录里的 id；未知一律回到系统字体（不猜相似字体）。
    /// 别名指向已下线的固定槽位时，同样回退系统默认。
    static func normalize(id raw: String?) -> String {
        let key = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !key.isEmpty else { return defaultId }
        if let option = option(id: key) { return option.id }
        if let alias = legacyAliases[key.lowercased()], option(id: alias) != nil { return alias }
        return defaultId
    }

    /// 导入校验：字体名必须命中该选项的特征词。
    /// 目录里已没有固定导入槽位，所以对现有选项恒为 false；保留给将来可能新增的
    /// 固定槽位 / 测试槽位，避免为一次校验另造一套匹配逻辑。
    static func matchesTargetFamily(optionId: String, fontNames: [String]) -> Bool {
        guard let option = option(id: optionId), option.supportsImport else { return false }
        let candidates = fontNames.map(normalizedToken)
        let tokens = option.importTokens.map(normalizedToken)
        return candidates.contains { name in
            name.contains(oneOf: tokens)
        }
    }

    static func normalizedToken(_ value: String) -> String {
        value.lowercased()
            .replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: "-", with: "")
            .replacingOccurrences(of: "_", with: "")
            .replacingOccurrences(of: ".", with: "")
    }
}

private extension String {
    func contains(oneOf tokens: [String]) -> Bool {
        tokens.contains { !$0.isEmpty && contains($0) }
    }
}
