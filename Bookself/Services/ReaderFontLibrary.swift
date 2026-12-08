import Foundation
import CoreText
import UIKit
import os

/// 阅读字体在本机的安装与解析（iOS 侧）。
///
/// 与 Android `ReaderTypefaces.kt` 同一职责：
/// - 用户导入自己已获授权的字体文件 → 核对 name 表里的真实 family / 型号 →
///   落盘到 `Application Support/ReaderFonts/` → 用 CoreText 动态注册；
/// - App 每次启动重新扫描并注册（卸载重装、系统回收后仍然可用）；
/// - 删除文件即注销注册，解析回退系统字体并给出原因。
///
/// 分页测量（`BookPaginator`）、正文渲染（`SelectableReaderText`）、
/// 预览（`ReaderCustomThemeView`）全部通过 `resolve(...)` 取同一个字体，
/// 所以「测得准、画得对、显示的名字是真的」。
final class ReaderFontLibrary {
    enum Source: Equatable {
        case systemDefault
        case systemFamily
        case bundledFile
        case importedFile

        var label: String {
            switch self {
            case .systemDefault: return "系统默认字体"
            case .systemFamily: return "系统字体族"
            case .bundledFile: return "随包字体文件"
            case .importedFile: return "本机导入字体文件"
            }
        }
    }

    struct Resolution {
        let requestedId: String
        let resolvedId: String
        let font: UIFont
        /// 真实字形名（来自字体文件 name 表 / 系统字体自身），不是照选项名编的。
        let faceName: String
        let source: Source
        /// 不可用时的原因：界面据此提示「已回退系统字体」，绝不静默冒充。
        let fallbackReason: String?

        var isFallback: Bool { fallbackReason != nil }
    }

    struct InstalledFont: Equatable {
        let optionId: String
        let info: FontFaceInfo
        let url: URL

        var fileName: String { url.lastPathComponent }
    }

    /// 一次导入的目标槽位：选项 id + 面板名 + 必须命中的字体名特征词。
    /// 测试可以构造自己的 target，用真实字体文件跑同一套「核对 → 落盘 → 注册」流程。
    struct ImportTarget {
        let optionId: String
        let label: String
        let tokens: [String]

        init(optionId: String, label: String, tokens: [String]) {
            self.optionId = optionId
            self.label = label
            self.tokens = tokens
        }

        init(option: ReaderFontOption) {
            self.init(optionId: option.id, label: option.label, tokens: option.importTokens)
        }

        /// 字体文件里的名字是否命中这个槽位的特征词。
        func matches(fontNames: [String]) -> Bool {
            let names = fontNames.map(ReaderFontCatalog.normalizedToken)
            let words = tokens.map(ReaderFontCatalog.normalizedToken).filter { !$0.isEmpty }
            guard !words.isEmpty else { return false }
            return names.contains { name in words.contains(where: name.contains) }
        }
    }

    enum ImportError: LocalizedError {
        case unknownOption
        case optionDoesNotSupportImport(String)
        case unreadable
        case wrongFamily(actual: String, expected: String)
        case cannotRegister(String)
        case cannotStore(String)

        var errorDescription: String? {
            switch self {
            case .unknownOption: return "未知字体选项"
            case .optionDoesNotSupportImport(let label): return "\(label)不支持导入"
            case .unreadable: return "读不到字体文件"
            case .wrongFamily(let actual, let expected):
                return "这个文件是「\(actual)」，不是 \(expected)"
            case .cannotRegister(let reason): return "字体无法注册：\(reason)"
            case .cannotStore(let reason): return "字体文件保存失败：\(reason)"
            }
        }
    }

    /// 字体目录变化（导入 / 删除）后自增，阅读器据此重排。
    static let revisionKey = "bookself.reader.fontRevision"
    static let directoryName = "ReaderFonts"

    static let shared = ReaderFontLibrary(directory: defaultDirectory)

    static var defaultDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent(directoryName, isDirectory: true)
    }

    private let directory: URL
    private let fileManager: FileManager
    private let lock = NSLock()
    private var installed: [InstalledFont] = []
    private var directoryStamp: Date?
    private var didScan = false
    /// 除目录以外的导入槽位（仅供测试 / 将来的扩展字体）。目录里的文件按它归属。
    private var extraTargets: [ImportTarget] = []

    init(directory: URL, fileManager: FileManager = .default) {
        self.directory = directory
        self.fileManager = fileManager
    }

    // MARK: - 启动注册

    /// 启动时调用：扫描目录并逐项注册。可重复调用（已注册的文件跳过）。
    func registerInstalledFonts() {
        lock.lock()
        defer { lock.unlock() }
        scanLocked(force: true)
    }

    /// 本机已导入的字体（按选项分组）。
    func installedFonts(optionId: String? = nil) -> [InstalledFont] {
        lock.lock()
        defer { lock.unlock() }
        refreshIfDirectoryChangedLocked()
        guard let optionId else { return installed }
        return installed.filter { $0.optionId == optionId }
    }

    func isInstalled(optionId: String) -> Bool {
        !installedFonts(optionId: optionId).isEmpty
    }

    // MARK: - 导入 / 删除

    func importFont(from url: URL, optionId: String) throws -> InstalledFont {
        guard let option = ReaderFontCatalog.option(id: optionId) else {
            throw ImportError.unknownOption
        }
        guard option.supportsImport else {
            throw ImportError.optionDoesNotSupportImport(option.label)
        }
        return try importFont(from: url, target: ImportTarget(option: option))
    }

    /// 导入用户自己已获授权的字体文件。先解析、再核对 family/型号，最后才落盘注册。
    func importFont(from url: URL, target: ImportTarget) throws -> InstalledFont {
        guard !target.tokens.isEmpty else {
            throw ImportError.optionDoesNotSupportImport(target.label)
        }

        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }

        guard let data = try? Data(contentsOf: url) else { throw ImportError.unreadable }

        let info: FontFaceInfo
        do {
            info = try FontNameTable.read(data)
        } catch let error as FontFileError {
            throw ImportError.cannotRegister(error.localizedDescription)
        } catch {
            throw ImportError.cannotRegister(error.localizedDescription)
        }

        // 只认族名 / 完整名（与 Android 一致）：PostScript 名可以单独被改，
        // 拿它当唯一依据就能把别的字体改名冒充成仓耳今楷04。
        let names = [info.familyName, info.fullName] + info.familyAliases
        guard target.matches(fontNames: names) else {
            throw ImportError.wrongFamily(actual: info.displayName, expected: target.label)
        }

        let storedURL = directory.appendingPathComponent(
            fileName(for: info, sourceExtension: url.pathExtension), isDirectory: false
        )
        lock.lock()
        defer { lock.unlock() }
        if !extraTargets.contains(where: { $0.optionId == target.optionId && $0.tokens == target.tokens }) {
            extraTargets.append(target)
        }

        do {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            let staged = storedURL.appendingPathExtension("tmp")
            try data.write(to: staged, options: .atomic)
            if fileManager.fileExists(atPath: storedURL.path) {
                _ = try? fileManager.removeItem(at: storedURL)
            }
            try fileManager.moveItem(at: staged, to: storedURL)
        } catch {
            throw ImportError.cannotStore(error.localizedDescription)
        }

        guard register(url: storedURL), verify(info, at: storedURL) else {
            try? fileManager.removeItem(at: storedURL)
            scanLocked(force: true)
            throw ImportError.cannotRegister("CoreText 没有接受这个字体文件")
        }

        scanLocked(force: true)
        guard let installedFace = installed.first(where: { $0.url == storedURL && $0.optionId == target.optionId }) else {
            throw ImportError.cannotRegister("字体已写入但无法解析")
        }
        bumpRevisionLocked()
        Logger(subsystem: "com.leo.bookself", category: "fonts")
            .info("import ok id=\(target.optionId) family=\(info.familyName, privacy: .public) ps=\(info.postScriptName, privacy: .public) file=\(storedURL.lastPathComponent, privacy: .public)")
        return installedFace
    }

    /// 删除某选项下所有已导入字体：注销注册 → 删文件 → 回退系统字体。
    /// 返回被删除的字形名（用于提示）。
    @discardableResult
    func removeImported(optionId: String) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        refreshIfDirectoryChangedLocked()
        let victims = installed.filter { $0.optionId == optionId }
        guard !victims.isEmpty else { return [] }
        for face in victims {
            var error: Unmanaged<CFError>?
            let ok = CTFontManagerUnregisterFontsForURL(face.url as CFURL, .process, &error)
            if !ok, let error {
                let nsError = error.takeRetainedValue() as Error as NSError
                // 201 = 该字体本来就不在本进程注册表里（重复删除 / 已被回收），属正常。
                if nsError.code != 201 {
                    Logger(subsystem: "com.leo.bookself", category: "fonts")
                        .warning("unregister failed \(face.fileName, privacy: .public): \(nsError, privacy: .public)")
                }
            }
            try? fileManager.removeItem(at: face.url)
        }
        scanLocked(force: true)
        bumpRevisionLocked()
        Logger(subsystem: "com.leo.bookself", category: "fonts")
            .info("removed \(victims.count, privacy: .public) imported font(s) for \(optionId, privacy: .public); fallback to system")
        return victims.map { $0.info.displayName }
    }

    #if DEBUG
    /// 验收钩子（仅 DEBUG）：`xcrun simctl spawn <device> defaults write com.leo.bookself \
    /// bookself.debug.importFont "<optionId>|<绝对路径>"`，下次启动时用**与文件选择器
    /// 完全相同的 `importFont`** 导入一份字体并把选项切换过去。模拟器里的「文件」App
    /// 没有可浏览的来源，只能用它把真实导入路径跑通；Release 不编译这段。
    static func runDebugImportIfRequested() {
        let key = "bookself.debug.importFont"
        guard let value = UserDefaults.standard.string(forKey: key) else { return }
        UserDefaults.standard.removeObject(forKey: key)
        let parts = value.split(separator: "|", maxSplits: 1).map(String.init)
        guard parts.count == 2, FileManager.default.fileExists(atPath: parts[1]) else {
            NSLog("Bookself debug import: 参数无效或文件不存在 \(value)")
            return
        }
        do {
            let face = try shared.importFont(from: URL(fileURLWithPath: parts[1]), optionId: parts[0])
            UserDefaults.standard.set(parts[0], forKey: "bookself.reader.customFont")
            NSLog("Bookself debug import ok: id=\(parts[0]) face=\(face.info.displayName) file=\(face.fileName)")
        } catch {
            NSLog("Bookself debug import failed: \(error.localizedDescription)")
        }
    }
    #endif

    // MARK: - 解析

    /// 请求的字体 → 实际可用的 UIFont。永不返回 nil：不可用时返回系统字体 + 原因。
    func resolve(familyKey: String?, bold: Bool, size: CGFloat) -> Resolution {
        let raw = familyKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        // 目录内的 id 与旧版本别名；未知值不是「猜一个相似字体」，而是明确回退系统字体。
        if let option = ReaderFontCatalog.option(id: raw)
            ?? ReaderFontCatalog.option(id: ReaderFontCatalog.aliasTarget(id: raw) ?? "") {
            return resolve(option: option, requested: raw, bold: bold, size: size)
        }
        return resolveAdHocSlot(optionId: raw, bold: bold, size: size)
    }

    private func resolve(option: ReaderFontOption, requested raw: String,
                         bold: Bool, size: CGFloat) -> Resolution {
        let pointSize = max(size, 1)

        if option.id == ReaderFontCatalog.systemId {
            let font = UIFont.systemFont(ofSize: pointSize, weight: bold ? .bold : .regular)
            return Resolution(requestedId: raw, resolvedId: option.id, font: font,
                              faceName: font.familyName, source: .systemDefault,
                              fallbackReason: nil)
        }

        if option.supportsImport {
            lock.lock()
            refreshIfDirectoryChangedLocked()
            let faces = installed.filter { $0.optionId == option.id }
            lock.unlock()

            if let face = preferredFace(in: faces, bold: bold),
               let font = Self.registeredFont(postScriptName: face.info.postScriptName,
                                               families: face.info.familyAliases, size: pointSize) {
                let styled = bold && !face.info.isBold ? syntheticBold(font) : font
                return Resolution(requestedId: raw, resolvedId: option.id, font: styled,
                                  faceName: face.info.displayName, source: .importedFile,
                                  fallbackReason: nil)
            }
            let font = UIFont.systemFont(ofSize: pointSize, weight: bold ? .bold : .regular)
            let reason = "\(option.label) 未导入，已用系统字体显示"
            return Resolution(requestedId: raw, resolvedId: option.id, font: font,
                              faceName: font.familyName, source: .systemDefault,
                              fallbackReason: reason)
        }

        let candidates = bold ? option.boldNames : option.regularNames
        for name in candidates {
            guard let base = systemFace(named: name, size: pointSize) else { continue }
            let source: Source = name.hasPrefix("LXGWWenKai") ? .bundledFile : .systemFamily
            return Resolution(requestedId: raw, resolvedId: option.id, font: base,
                              faceName: base.familyName, source: source, fallbackReason: nil)
        }

        let font = UIFont.systemFont(ofSize: pointSize, weight: bold ? .bold : .regular)
        return Resolution(requestedId: raw, resolvedId: option.id, font: font,
                          faceName: font.familyName, source: .systemDefault,
                          fallbackReason: "\(option.label) 在本机不可用，已用系统字体显示")
    }

    /// 目录外的槽位（测试 / 将来扩展的导入字体）：只认已经落盘并注册的字体，
    /// 没有文件就回退系统字体并说明，绝不假装可用。
    private func resolveAdHocSlot(optionId: String, bold: Bool, size: CGFloat) -> Resolution {
        let pointSize = max(size, 1)
        lock.lock()
        refreshIfDirectoryChangedLocked()
        let faces = installed.filter { $0.optionId.caseInsensitiveCompare(optionId) == .orderedSame }
        lock.unlock()

        if !faces.isEmpty, let face = preferredFace(in: faces, bold: bold),
           let font = Self.registeredFont(postScriptName: face.info.postScriptName,
                                           families: face.info.familyAliases, size: pointSize) {
            let styled = bold && !face.info.isBold ? syntheticBold(font) : font
            return Resolution(requestedId: optionId, resolvedId: face.optionId, font: styled,
                              faceName: face.info.displayName, source: .importedFile,
                              fallbackReason: nil)
        }
        let font = UIFont.systemFont(ofSize: pointSize, weight: bold ? .bold : .regular)
        let reason = optionId.isEmpty
            ? "未指定字体，已用系统字体显示"
            : "字体「\(optionId)」未安装，已用系统字体显示"
        return Resolution(requestedId: optionId, resolvedId: ReaderFontCatalog.systemId,
                          font: font, faceName: font.familyName, source: .systemDefault,
                          fallbackReason: reason)
    }

    /// 测试 / 扩展用：先登记一个目录外槽位，再用 `registerInstalledFonts()` 重新扫描归属。
    func registerTarget(_ target: ImportTarget) {
        lock.lock()
        defer { lock.unlock() }
        guard !extraTargets.contains(where: { $0.optionId == target.optionId }) else { return }
        extraTargets.append(target)
    }

    /// 这个字体家族当前是否真有字形可用（菜单可用性 / 启动日志）。
    func isAvailable(familyKey: String) -> Bool {
        !resolve(familyKey: familyKey, bold: false, size: 12).isFallback
    }

    /// 按 PostScript 名取「真的已注册」的字体。
    ///
    /// 不能用 `UIFont(name:) != nil` 判断可用性：iOS 26 上取名的字体不存在时也会返回一个
    /// 占了该名字的占位字体（字形其实是系统字体），正是「看着选了仓耳、画的却是黑体」
    /// 的来源。这里要求 PostScript 名严格一致，否则视为未注册。
    static func registeredFont(postScriptName name: String, size: CGFloat) -> UIFont? {
        guard let font = UIFont(name: name, size: max(size, 1)) else { return nil }
        guard ReaderFontCatalog.normalizedToken(font.fontName)
            == ReaderFontCatalog.normalizedToken(name) else { return nil }
        return font
    }

    /// 同上，并且要求字体确实属于这份字体文件声明的家族（族名 / 完整名之一）。
    /// 占位字体的 family 就是被请求的那个 PostScript 名，用它和文件里的族名一比就能拆穿。
    static func registeredFont(postScriptName name: String, families: [String],
                               size: CGFloat) -> UIFont? {
        guard let font = registeredFont(postScriptName: name, size: size) else { return nil }
        let actual = ReaderFontCatalog.normalizedToken(font.familyName)
        guard !actual.isEmpty else { return nil }
        let expected = families.map(ReaderFontCatalog.normalizedToken).filter { !$0.isEmpty }
        return expected.contains { $0 == actual || $0.contains(actual) || actual.contains($0) }
            ? font : nil
    }

    /// 字体菜单里「实际用的是什么」的一句话说明。
    func description(familyKey: String?, bold: Bool = false) -> String {
        let resolution = resolve(familyKey: familyKey, bold: bold, size: 12)
        if let reason = resolution.fallbackReason { return reason }
        return "\(resolution.faceName)（\(resolution.source.label)）"
    }

    // MARK: - 内部

    private func fileName(for info: FontFaceInfo, sourceExtension: String) -> String {
        let base = info.postScriptName.isEmpty ? info.familyName : info.postScriptName
        let sanitized = base
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let stem = sanitized.isEmpty ? UUID().uuidString : sanitized
        // 保留原文件的容器格式：OTF / TTC 存成 .ttf 会让面板显示的文件名与真实格式不符。
        let ext = ["ttf", "otf", "ttc"].contains(sourceExtension.lowercased())
            ? sourceExtension.lowercased()
            : "ttf"
        return "\(stem).\(ext)"
    }

    /// 同一家族可能有多个合法字重：粗体优先取真粗体，否则取常规再合成粗体。
    private func preferredFace(in faces: [InstalledFont], bold: Bool) -> InstalledFont? {
        if bold, let trueBold = faces.first(where: { $0.info.isBold }) { return trueBold }
        if let regular = faces.first(where: { !$0.info.isItalic && !$0.info.isBold }) { return regular }
        return faces.first(where: { !$0.info.isItalic }) ?? faces.first
    }

    private func syntheticBold(_ font: UIFont) -> UIFont {
        guard let descriptor = font.fontDescriptor.withSymbolicTraits(.traitBold) else { return font }
        return UIFont(descriptor: descriptor, size: font.pointSize)
    }

    private func scanLocked(force: Bool) {
        let stamp = directoryModificationDate()
        if !force, didScan, stamp == directoryStamp { return }
        didScan = true
        directoryStamp = stamp

        installed.removeAll()
        let urls = (try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )) ?? []

        for url in urls {
            let ext = url.pathExtension.lowercased()
            guard ["ttf", "otf", "ttc"].contains(ext) else { continue }
            guard let info = try? FontNameTable.read(Data(contentsOf: url)) else {
                Logger(subsystem: "com.leo.bookself", category: "fonts")
                    .warning("skip unreadable font file \(url.lastPathComponent, privacy: .public)")
                continue
            }
            let names = [info.familyName, info.fullName] + info.familyAliases
            let targets = ReaderFontCatalog.options.compactMap {
                $0.supportsImport ? ImportTarget(option: $0) : nil
            } + extraTargets
            guard let target = targets.first(where: { $0.matches(fontNames: names) }) else { continue }

            if register(url: url) || Self.registeredFont(postScriptName: info.postScriptName, size: 12) != nil {
                installed.append(InstalledFont(optionId: target.optionId, info: info, url: url))
                Logger(subsystem: "com.leo.bookself", category: "fonts")
                    .info("registered imported font id=\(target.optionId, privacy: .public) family=\(info.familyName, privacy: .public)")
            } else {
                Logger(subsystem: "com.leo.bookself", category: "fonts")
                    .error("cannot register imported font \(url.lastPathComponent, privacy: .public)")
            }
        }
    }

    private func refreshIfDirectoryChangedLocked() {
        let stamp = directoryModificationDate()
        if didScan, stamp == directoryStamp { return }
        scanLocked(force: true)
    }

    private func directoryModificationDate() -> Date? {
        (try? fileManager.attributesOfItem(atPath: directory.path)[.modificationDate]) as? Date
    }

    @discardableResult
    private func register(url: URL) -> Bool {
        var error: Unmanaged<CFError>?
        if CTFontManagerRegisterFontsForURL(url as CFURL, .process, &error) { return true }
        guard let cfError = error?.takeRetainedValue() else {
            NSLog("Bookself: 字体注册无错误对象 \(url.lastPathComponent)")
            return false
        }
        let nsError = cfError as Error as NSError
        // 105 = alreadyRegistered（同一进程已注册过这款字），305 = 同名重复。
        // 两者都说明「系统里已经有同名同族的字形」，交给 verify() 核对是不是这一款，
        // 属于正常重扫，不该在日志里报成注册失败。
        let tolerated = nsError.code == CTFontManagerError.alreadyRegistered.rawValue
            || nsError.code == 305
        if !tolerated {
            NSLog("Bookself: 字体注册失败 \(url.lastPathComponent) code=\(nsError.code) domain=\(nsError.domain)")
        }
        return tolerated
    }

    /// 本进程已注册的 PostScript 名（CoreText 的真实注册表，不受 UIFont 名称缓存影响）。
    static func isRegistered(postScriptName name: String) -> Bool {
        let descriptors = CTFontManagerCopyRegisteredFontDescriptors(.process, true) as? [CTFontDescriptor]
        guard let descriptors else { return false }
        let target = ReaderFontCatalog.normalizedToken(name)
        return descriptors.contains { descriptor in
            guard let value = CTFontDescriptorCopyAttribute(descriptor, kCTFontNameAttribute) as? String else {
                return false
            }
            return ReaderFontCatalog.normalizedToken(value) == target
        }
    }

    /// 注册后确认「查到的正是这个文件里的这一款字」，而不是被别的同名字体顶替。
    private func verify(_ info: FontFaceInfo, at url: URL) -> Bool {
        guard let font = Self.registeredFont(postScriptName: info.postScriptName, size: 12) else {
            return false
        }
        let family = ReaderFontCatalog.normalizedToken(font.familyName)
        guard !family.isEmpty else { return false }
        let expected = info.familyAliases.map(ReaderFontCatalog.normalizedToken)
        return expected.contains { $0.contains(family) || family.contains($0) }
    }

    /// 系统字体族按「族名 / PostScript 名」查，拒绝 CoreText 的占位回退
    /// （拿不到字形时它会给一个以 `.` 开头的系统字体，那等于没装上）。
    private func systemFace(named name: String, size: CGFloat) -> UIFont? {
        guard let font = UIFont(name: name, size: size) else { return nil }
        let ps = ReaderFontCatalog.normalizedToken(font.fontName)
        guard !ps.hasPrefix(".") else { return nil }
        let family = ReaderFontCatalog.normalizedToken(font.familyName)
        let requested = ReaderFontCatalog.normalizedToken(name)
        guard family.contains(requested) || requested.contains(family) || ps == requested else {
            return nil
        }
        return font
    }

    private func bumpRevisionLocked() {
        let defaults = UserDefaults.standard
        defaults.set(defaults.integer(forKey: Self.revisionKey) + 1, forKey: Self.revisionKey)
    }
}
