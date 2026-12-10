import Foundation

/// 阅读字体目录（与 Android `ReaderFonts.kt` 同一套选项与 id）。
///
/// 设计原则和 Android 一致：**字体的来源必须说得清**。每个选项要么有随包字体、
/// 要么有用户导入的落盘文件、要么明确是系统字体族；缺字体时回退系统字体并给出
/// 原因，绝不拿宋体渲染却显示「仓耳今楷04」。
///
/// 许可事实：仓耳今楷04 的 name 表写明「无论以何种方式使用该字体，您必须事先获得
/// 北京仓耳文字技术有限公司的正式书面许可」，官网只授权个人非商业使用，
/// 因此**不随包内置**，只能由用户导入自己已获授权的文件。
struct ReaderFontOption: Identifiable, Equatable, Sendable {
    let id: String
    let label: String
    let menuLabel: String
    /// 系统字体族按优先级尝试的 PostScript 名（常规 / 粗体）。
    let regularNames: [String]
    let boldNames: [String]
    /// 导入校验：字体名必须命中的特征词（空 = 该固定选项不支持导入）。
    /// 注意：用户任意导入字体走 `ReaderFontLibrary.importFont(from:)`，
    /// 不经过这里的特征词，因此不会再写死某一个商业字体名。
    let importTokens: [String]
    /// 是否随构建内置（目前只有 OFL 楷体）。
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
    static func importedOption(id: String, displayName: String, faceCount: Int) -> ReaderFontOption {
        ReaderFontOption(
            id: id,
            label: displayName,
            menuLabel: "\(displayName)（已导入）",
            regularNames: [],
            boldNames: [],
            importTokens: [],
            bundledInBuild: false,
            detail: faceCount > 1
                ? "本机导入字体文件（\(faceCount) 个文件）"
                : "本机导入字体文件"
        )
    }

    /// Android 与旧版本的别名口径：迁移时不能丢用户已选的字。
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

    static let options: [ReaderFontOption] = [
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
            menuLabel: "宋体（Songti SC）",
            regularNames: ["STSongti-SC-Regular", "SongtiSC-Regular"],
            boldNames: ["STSongti-SC-Bold", "SongtiSC-Bold"],
            importTokens: [],
            bundledInBuild: false,
            detail: "系统衬线体 Songti SC"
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
            menuLabel: "圆体（Yuanti SC）",
            regularNames: ["STYuanti-SC-Regular", "YuantiSC-Regular"],
            boldNames: ["STYuanti-SC-Bold", "YuantiSC-Bold"],
            importTokens: [],
            bundledInBuild: false,
            detail: "系统圆体 Yuanti SC"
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
            id: cangerJinkai04Id,
            label: "仓耳今楷04",
            menuLabel: "仓耳今楷04（需导入已授权文件）",
            regularNames: [],
            boldNames: [],
            // 只认 04 这一型号：TsangerJinKai05 之类不会被当成 04。
            importTokens: ["tsangerjinkai04", "仓耳今楷04"],
            bundledInBuild: false,
            detail: "仓耳今楷04 W02 · 需导入你已获授权的字体文件"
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
    static func normalize(id raw: String?) -> String {
        let key = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !key.isEmpty else { return defaultId }
        if let option = option(id: key) { return option.id }
        if let alias = legacyAliases[key.lowercased()] { return alias }
        return defaultId
    }

    /// 导入校验：字体名必须命中该选项的特征词。
    /// 把名字里的空格、连字符、点都去掉再比，`TsangerJinKai04 W02` /
    /// `TsangerJinKai04-W04` / `仓耳今楷 04` 都能对上；`TsangerJinKai05` 对不上。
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
