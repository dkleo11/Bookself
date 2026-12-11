import Foundation
import CoreText

/// 字体文件自身的 `name` / `OS/2` 表读取结果。
///
/// 用途只有一个：**不照着文件名猜字体**。面板上要显示「实际用的这一款字叫什么」、
/// 导入时要核对「这个文件到底是不是用户所说的那款字」，都必须从字体文件的 name 表读出真名。
/// 纯 Foundation 实现，可脱离 iOS/模拟器直接跑（见 `probes/fontface`）。
struct FontFaceInfo: Equatable, Sendable {
    /// 排版族名（name ID 16，没有则 ID 1）。界面显示用的首选名。
    let familyName: String
    /// 字重/字形名（name ID 17，没有则 ID 2），例如 `W02`、`Regular`、`Bold`。
    let styleName: String
    /// 完整名（name ID 4）。
    let fullName: String
    /// PostScript 名（name ID 6），`UIFont(name:)` / CoreText 注册后用它取字体。
    let postScriptName: String
    /// 许可原文（name ID 13 / 14），用于核对「这个字体能不能随包分发」。
    let licenseText: String
    /// OS/2 `fsType`：最低 4 位为 0 表示允许嵌入。
    let fsType: Int
    /// OS/2 `usWeightClass`（100–900，取不到时为 0）。
    let weightClass: Int
    let isBold: Bool
    let isItalic: Bool
    /// 所有候选名（family/full/postscript/本地化族名），用于导入校验的多语言匹配。
    let aliases: [String]
    /// 只含族名 / 完整名 / 字重名（不含 PostScript 名），用于确认「取到的字体属于这个家族」。
    let familyAliases: [String]

    var embeddable: Bool { (fsType & 0x000F) == 0 }

    /// 「字体族 字重」这样的展示名；字重名已经在族名里时不重复拼接。
    var displayName: String {
        let family = familyName.isEmpty ? fullName : familyName
        let style = styleName.trimmingCharacters(in: .whitespaces)
        guard !style.isEmpty else { return family }
        if family.range(of: style, options: .caseInsensitive) != nil { return family }
        return "\(family) \(style)"
    }
}

enum FontFileError: LocalizedError, Equatable {
    case tooSmall(Int)
    case unsupportedFormat
    case missingNameTable
    case missingFamilyName

    var errorDescription: String? {
        switch self {
        case .tooSmall(let size): return "字体文件过小（\(size) 字节），不是有效字体"
        case .unsupportedFormat: return "不是 TrueType / OpenType 字体文件"
        case .missingNameTable: return "字体文件缺少 name 表，无法核对字体名"
        case .missingFamilyName: return "字体文件没有可读的字体名"
        }
    }
}

/// SFNT（TrueType / OpenType / TTC 集合）的 name 与 OS/2 表解析。
enum FontNameTable {
    private static let tagName: Int = 0x6E616D65 // 'name'
    private static let tagOS2: Int = 0x4F532F32  // 'OS/2'
    private static let tagTTCF: Int = 0x74746366 // 'ttcf'
    private static let validSfntVersions: Set<Int> = [
        0x00010000, // TrueType
        0x4F54544F, // 'OTTO'
        0x74727565, // 'true'
    ]

    /// 读字体文件第一个字形集的名字信息。TTC 集合只取第一个 face。
    static func read(_ data: Data) throws -> FontFaceInfo {
        guard data.count >= 12 else { throw FontFileError.tooSmall(data.count) }

        var faceOffset = 0
        let headerVersion = readU32(data, 0)
        if headerVersion == tagTTCF {
            guard data.count >= 16 else { throw FontFileError.unsupportedFormat }
            let first = readU32(data, 12)
            guard first > 0, first < data.count else { throw FontFileError.unsupportedFormat }
            faceOffset = first
        } else if !validSfntVersions.contains(headerVersion) {
            throw FontFileError.unsupportedFormat
        }

        guard let nameTable = tableOffset(data, face: faceOffset, tag: tagName) else {
            throw FontFileError.missingNameTable
        }
        let os2 = tableOffset(data, face: faceOffset, tag: tagOS2)

        let fsType = os2.map { readU16(data, $0 + 8) } ?? 0
        let weightClass = os2.map { readU16(data, $0 + 4) } ?? 0
        let selection = os2.map { readU16(data, $0 + 62) } ?? 0
        let italic = (selection & 0x0001) != 0
        let boldBit = (selection & 0x0020) != 0

        let entries = nameEntries(data, at: nameTable)
        guard !entries.isEmpty else { throw FontFileError.missingNameTable }

        let family = pick(entries, ids: [16, 1]) ?? pick(entries, ids: [4])
        guard let family, !family.trimmingCharacters(in: CharacterSet.whitespaces).isEmpty else {
            throw FontFileError.missingFamilyName
        }
        let style = pick(entries, ids: [17, 2]) ?? ""
        let full = pick(entries, ids: [4]) ?? family
        let postScript = pick(entries, ids: [6]) ?? ""
        let license = entries
            .filter { $0.nameId == 13 || $0.nameId == 14 }
            .sorted { ($0.nameId, $0.platformId) < ($1.nameId, $1.platformId) }
            .map(\.text)
            .joined(separator: "\n")

        let boldName = style.range(of: "bold", options: .caseInsensitive) != nil
            || style.range(of: "black", options: .caseInsensitive) != nil
            || style.range(of: "heavy", options: .caseInsensitive) != nil
            || style.range(of: "demi", options: .caseInsensitive) != nil

        // 所有名字都留一份：中文字体常用中文族名，英文名可能带空格 / 型号后缀，
        // 两边都要能对上。
        let aliases = Set(entries.filter { [1, 2, 4, 6, 16, 17, 18, 21, 22].contains($0.nameId) }
            .map { $0.text.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty })
        let familyAliases = Set(entries.filter { [1, 2, 4, 16, 17, 21, 22].contains($0.nameId) }
            .map { $0.text.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty })

        return FontFaceInfo(
            familyName: family.trimmingCharacters(in: .whitespaces),
            styleName: style.trimmingCharacters(in: .whitespaces),
            fullName: full.trimmingCharacters(in: .whitespaces),
            postScriptName: postScript.trimmingCharacters(in: .whitespaces),
            licenseText: license,
            fsType: fsType,
            weightClass: weightClass,
            isBold: boldBit || boldName || weightClass >= 600,
            isItalic: italic,
            aliases: Array(aliases),
            familyAliases: Array(familyAliases)
        )
    }

    // MARK: - name 表

    private struct NameEntry {
        let nameId: Int
        let platformId: Int
        let languageId: Int
        let text: String
    }

    private static func nameEntries(_ data: Data, at offset: Int) -> [NameEntry] {
        guard offset >= 0, offset + 6 <= data.count else { return [] }
        let count = readU16(data, offset + 2)
        let strings = offset + readU16(data, offset + 4)
        guard count > 0, count <= 1024 else { return [] }

        var entries: [NameEntry] = []
        entries.reserveCapacity(count)
        for index in 0..<count {
            let record = offset + 6 + index * 12
            guard record + 12 <= data.count else { break }
            let platformId = readU16(data, record)
            let languageId = readU16(data, record + 4)
            let nameId = readU16(data, record + 6)
            let length = readU16(data, record + 8)
            let start = strings + readU16(data, record + 10)
            guard length > 0, start >= 0, start + length <= data.count else { continue }
            guard let text = decode(data, start: start, length: length, platformId: platformId) else {
                continue
            }
            entries.append(NameEntry(nameId: nameId, platformId: platformId,
                                     languageId: languageId, text: text))
        }
        return entries
    }

    /// Windows 英文记录优先，其次任意 Windows 记录，再退回 Mac 记录。
    private static func pick(_ entries: [NameEntry], ids: [Int]) -> String? {
        for id in ids {
            let candidates = entries.filter {
                $0.nameId == id && !$0.text.trimmingCharacters(in: .whitespaces).isEmpty
            }
            if let english = candidates.first(where: { $0.platformId == 3 && $0.languageId == 0x0409 }) {
                return english.text
            }
            if let windows = candidates.first(where: { $0.platformId == 3 }) {
                return windows.text
            }
            if let other = candidates.first {
                return other.text
            }
        }
        return nil
    }

    private static func decode(_ data: Data, start: Int, length: Int, platformId: Int) -> String? {
        let bytes = data.subdata(in: start..<(start + length))
        switch platformId {
        case 0, 3:
            return utf16BE(bytes)
        case 1:
            return String(data: bytes, encoding: .macOSRoman)
        default:
            return nil
        }
    }

    private static func utf16BE(_ bytes: Data) -> String? {
        guard bytes.count >= 2, bytes.count % 2 == 0 else { return nil }
        var scalars: [UInt16] = []
        scalars.reserveCapacity(bytes.count / 2)
        var index = bytes.startIndex
        while index < bytes.endIndex {
            let value = UInt16(bytes[index]) << 8 | UInt16(bytes[index + 1])
            scalars.append(value)
            index += 2
        }
        return String(decoding: scalars, as: UTF16.self)
    }

    // MARK: - 表目录

    private static func tableOffset(_ data: Data, face: Int, tag: Int) -> Int? {
        guard face >= 0, face + 12 <= data.count else { return nil }
        let count = readU16(data, face + 4)
        guard count > 0, count <= 512 else { return nil }
        for index in 0..<count {
            let record = face + 12 + index * 16
            guard record + 16 <= data.count else { return nil }
            if readU32(data, record) == tag {
                let offset = readU32(data, record + 8)
                guard offset >= 0, offset < data.count else { return nil }
                return offset
            }
        }
        return nil
    }

    private static func readU16(_ data: Data, _ offset: Int) -> Int {
        guard offset >= 0, offset + 1 < data.count else { return 0 }
        return Int(data[offset]) << 8 | Int(data[offset + 1])
    }

    private static func readU32(_ data: Data, _ offset: Int) -> Int {
        guard offset >= 0, offset + 3 < data.count else { return 0 }
        return Int(data[offset]) << 24 | Int(data[offset + 1]) << 16
            | Int(data[offset + 2]) << 8 | Int(data[offset + 3])
    }
}

// MARK: - 随包字体登记

/// 一份随包字体资源：文件、实测 PostScript 名、真实族名与许可证文本。
///
/// 所有名字都来自字体文件自身的 `name` 表（2026-12 用 fontTools 实测），
/// 不按文件名猜：
/// - `NotoSerifCJKsc-Regular.otf` → family「Noto Serif CJK SC」，
///   PostScript「NotoSerifCJKsc-Regular」，OS/2 fsType=0，许可 SIL OFL 1.1。
/// - `ChillRoundGothic-Regular.ttf` → family「Chill Round Gothic」/「寒蝉圆黑体」/
///   「寒蟬圓黑體」，PostScript「ChillRoundGothic_Regular」（下划线，不是连字符），
///   OS/2 fsType=0，许可 SIL OFL 1.1。
/// - `LXGWWenKai-Regular.ttf` → family「LXGW WenKai」，PostScript
///   「LXGWWenKai-Regular」，OS/2 fsType=0，许可 SIL OFL 1.1。
struct BundledFontAsset: Equatable, Sendable {
    let optionId: String
    let fileName: String
    let postScriptName: String
    /// 族名候选（英文 + 中文），登记后用它们核对取到的是不是这份文件里的字。
    let familyNames: [String]
    let licenseFileName: String

    var resourceBaseName: String { (fileName as NSString).deletingPathExtension }
    var resourceExtension: String { (fileName as NSString).pathExtension }
}

/// 随包字体文件的登记（与 `BookselfApp.BundledFonts` 的 LXGW 登记同一口径，
/// 额外覆盖宋体 / 圆体）。登记失败不抛错、不崩：返回原因，让解析链回退系统字体。
enum BundledFontRegistry {
    struct Registration: Equatable, Sendable {
        let asset: BundledFontAsset
        let url: URL?
        let isRegistered: Bool
        /// 不可用时的明确原因（日志 / 测试据此说明为什么回退）。
        let failureReason: String?
    }

    static let assets: [BundledFontAsset] = [
        BundledFontAsset(
            optionId: ReaderFontCatalog.kaitiId,
            fileName: "LXGWWenKai-Regular.ttf",
            postScriptName: "LXGWWenKai-Regular",
            familyNames: ["LXGW WenKai", "霞鹜文楷", "霞鶩文楷"],
            licenseFileName: "OFL-LXGWWenKai.txt"
        ),
        BundledFontAsset(
            optionId: ReaderFontCatalog.songtiId,
            fileName: "NotoSerifCJKsc-Regular.otf",
            postScriptName: "NotoSerifCJKsc-Regular",
            familyNames: ["Noto Serif CJK SC", "思源宋体", "思源宋體"],
            licenseFileName: "OFL-NotoSerifCJKsc.txt"
        ),
        BundledFontAsset(
            optionId: ReaderFontCatalog.yuantiId,
            fileName: "ChillRoundGothic-Regular.ttf",
            postScriptName: "ChillRoundGothic_Regular",
            familyNames: ["Chill Round Gothic", "寒蝉圆黑体", "寒蟬圓黑體"],
            licenseFileName: "ChillRoundGothic-OFL.txt"
        ),
    ]

    private static let lock = NSLock()
    private static var cached: [Registration]?

    /// 目录 / 菜单第一次访问时调用：每个进程只登记一次，重复调用直接复用结果。
    @discardableResult
    static func ensureRegistered(bundle: Bundle = .main) -> [Registration] {
        lock.lock()
        defer { lock.unlock() }
        if let cached { return cached }
        let results = registerAll(bundle: bundle)
        cached = results
        return results
    }

    /// 逐份登记并核对：返回的 `isRegistered` 以「按 PostScript 名能取到真字形」为准，
    /// 不只信 `CTFontManagerRegisterFontsForURL` 的返回值（重复注册是正常重扫）。
    @discardableResult
    static func registerAll(bundle: Bundle = .main) -> [Registration] {
        assets.map { register($0, bundle: bundle) }
    }

    static func asset(forOptionId optionId: String) -> BundledFontAsset? {
        assets.first { $0.optionId == optionId }
    }

    static func registration(forOptionId optionId: String,
                             bundle: Bundle = .main) -> Registration? {
        ensureRegistered(bundle: bundle).first { $0.asset.optionId == optionId }
    }

    static func resourceURL(forFileNamed fileName: String, in bundle: Bundle = .main) -> URL? {
        let base = (fileName as NSString).deletingPathExtension
        let ext = (fileName as NSString).pathExtension
        if let url = bundle.url(forResource: base, withExtension: ext) { return url }
        return bundle.url(forResource: base, withExtension: ext, subdirectory: "Fonts")
    }

    static func licenseURL(for asset: BundledFontAsset, bundle: Bundle = .main) -> URL? {
        resourceURL(forFileNamed: asset.licenseFileName, in: bundle)
    }

    /// 单份字体：定位资源 → 注册 → 按 PostScript 名核对真字形。任何一步失败都返回原因。
    static func register(_ asset: BundledFontAsset, bundle: Bundle = .main) -> Registration {
        guard let url = resourceURL(forFileNamed: asset.fileName, in: bundle) else {
            let reason = "App 包内缺少 \(asset.fileName)（资源没有打进构建）"
            NSLog("Bookself: 随包字体登记失败 \(asset.fileName)：\(reason)")
            return Registration(asset: asset, url: nil, isRegistered: false,
                                failureReason: reason)
        }

        var error: Unmanaged<CFError>?
        _ = CTFontManagerRegisterFontsForURL(url as CFURL, .process, &error)
        // 重复登记（105 / 305）是正常重扫，不算失败；真正能否用由下面的字形核对决定。
        var registrationNote: String?
        if let cfError = error?.takeRetainedValue() {
            let nsError = cfError as Error as NSError
            let tolerated = nsError.code == CTFontManagerError.alreadyRegistered.rawValue
                || nsError.code == 305
            if !tolerated {
                registrationNote = "\(nsError.domain) \(nsError.code)"
            }
        }

        if let failure = verificationFailure(for: asset) {
            let reason = registrationNote.map { "\(failure)；注册返回：\($0)" } ?? failure
            NSLog("Bookself: 随包字体登记失败 \(asset.fileName)：\(reason)")
            return Registration(asset: asset, url: url, isRegistered: false,
                                failureReason: reason)
        }
        return Registration(asset: asset, url: url, isRegistered: true, failureReason: nil)
    }

    /// 登记核对：必须拿到 PostScript 名严格一致的字体，且族名属于文件声明的族。
    /// 缺字体时 CoreText 会返回一个占位 / 回退字体，这两项都能把它拆穿。
    private static func verificationFailure(for asset: BundledFontAsset) -> String? {
        let probe = CTFontCreateWithName(asset.postScriptName as CFString, 12, nil)
        let actualPostScript = CTFontCopyPostScriptName(probe) as String
        let expected = ReaderFontCatalog.normalizedToken(asset.postScriptName)
        guard ReaderFontCatalog.normalizedToken(actualPostScript) == expected else {
            return "按 PostScript 名取不到真字形（期望 \(asset.postScriptName)，实际 \(actualPostScript)）"
        }

        let actualFamily = CTFontCopyFamilyName(probe) as String
        let familyToken = ReaderFontCatalog.normalizedToken(actualFamily)
        let expectedFamilies = asset.familyNames.map(ReaderFontCatalog.normalizedToken)
        // 要求族名严格命中（占位字体的族名就是被请求的 PostScript 名，会多出 Regular 尾巴）。
        guard expectedFamilies.contains(where: { !$0.isEmpty && $0 == familyToken }) else {
            return "登记后的族名与文件不符（期望 \(asset.familyNames.joined(separator: " / "))，实际 \(actualFamily)）"
        }
        return nil
    }
}
