import XCTest
import UIKit
import CoreText
@testable import Bookself

/// 字体导入 / 注册 / 回退的回归测试。
///
/// 真字体取证：用随包的 OFL 楷体（霞鹜文楷）读 name 表；再复制一份改名成
/// `BSFontTestA`（测试专用 fixture，OFL 允许修改），走**与导入仓耳今楷04 完全相同的**
/// 核对 → 落盘 → CoreText 注册 → 取字体 → 删除注销流程。这样不依赖用户未授权的
/// 商业字体文件，也能证明这条路径真的把字装上并画得出来。
final class ReaderFontLibraryTests: XCTestCase {
    private var directory: URL!
    private var library: ReaderFontLibrary!
    private let testSlot = "testFontSlot"

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ReaderFontLibraryTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        library = ReaderFontLibrary(directory: directory)
    }

    override func tearDownWithError() throws {
        _ = library.removeImported(optionId: testSlot)
        _ = library.removeImported(optionId: ReaderFontCatalog.cangerJinkai04Id)
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: - name 表（真实字体文件）

    func testReadsRealOFLFontNameTable() throws {
        let info = try FontNameTable.read(try bundledFontData())
        XCTAssertEqual(info.familyName, "LXGW WenKai")
        XCTAssertEqual(info.postScriptName, "LXGWWenKai-Regular")
        XCTAssertTrue(info.embeddable, "OFL 楷体 fsType 应为 0（可嵌入）")
        XCTAssertEqual(info.fsType & 0x000F, 0)
        XCTAssertFalse(info.isBold)
        XCTAssertTrue(info.licenseText.contains("SIL Open Font License"),
                      "许可原文应来自文件自身 name 表：\(info.licenseText)")
    }

    func testNoUnlicensedFontIsBundled() throws {
        let resources = Bundle.main.urls(forResourcesWithExtension: nil, subdirectory: nil) ?? []
        let names = resources.map { $0.lastPathComponent.lowercased() }
        XCTAssertFalse(names.contains { $0.contains("tsanger") || $0.contains("仓耳") },
                       "仓耳今楷04 未获分发授权，不能随包提供")
    }

    func testRejectsInvalidFontBytes() {
        XCTAssertThrowsError(try FontNameTable.read(Data(repeating: 0, count: 4))) { error in
            guard case FontFileError.tooSmall = error else {
                return XCTFail("期望 tooSmall，实际 \(error)")
            }
        }
        var garbage = Data(repeating: 0x41, count: 8192)
        garbage[0] = 0x00; garbage[1] = 0x01; garbage[2] = 0x00; garbage[3] = 0x00
        XCTAssertThrowsError(try FontNameTable.read(garbage)) { error in
            // 合法 sfnt 头但没有 name 表 → 无法核对字体名。
            guard case FontFileError.missingNameTable = error else {
                return XCTFail("期望 missingNameTable，实际 \(error)")
            }
        }
    }

    // MARK: - 仓耳今楷04 的 family / 型号核对

    func testJinkai04AcceptsFamilyWeightsAndRejectsOtherModels() {
        let slot = ReaderFontCatalog.cangerJinkai04Id
        // Android 已实测的 W02 以及同家族合法字重。
        for name in ["TsangerJinKai04 W02", "TsangerJinKai04-W02", "TsangerJinKai04 W03",
                     "TsangerJinKai04-W04", "Tsanger JinKai 04", "仓耳今楷04", "仓耳今楷 04 W02"] {
            XCTAssertTrue(ReaderFontCatalog.matchesTargetFamily(optionId: slot, fontNames: [name]),
                          "\(name) 应被认成仓耳今楷04")
        }
        // 别的型号 / 别的字体一律拒绝。
        for name in ["TsangerJinKai05 W02", "LXGW WenKai", "仓耳今楷05", "Songti SC"] {
            XCTAssertFalse(ReaderFontCatalog.matchesTargetFamily(optionId: slot, fontNames: [name]),
                           "\(name) 不应被认成仓耳今楷04")
        }
    }

    func testLegacyAndAndroidAliases() {
        XCTAssertEqual(ReaderFontCatalog.normalize(id: "tsangerjinkai04-w02"),
                       ReaderFontCatalog.cangerJinkai04Id)
        XCTAssertEqual(ReaderFontCatalog.normalize(id: "cangerJinkai04"),
                       ReaderFontCatalog.cangerJinkai04Id)
        XCTAssertEqual(ReaderFontCatalog.normalize(id: "sans-serif"), ReaderFontCatalog.systemId)
        XCTAssertEqual(ReaderFontCatalog.normalize(id: "bogus"), ReaderFontCatalog.systemId)
        XCTAssertEqual(ReaderFontCatalog.normalize(id: nil), ReaderFontCatalog.systemId)
    }

    func testUnimportedJinkai04FallsBackToSystemWithReason() {
        let option = ReaderFontCatalog.option(id: ReaderFontCatalog.cangerJinkai04Id)
        XCTAssertNotNil(option)
        let resolution = library.resolve(familyKey: ReaderFontCatalog.cangerJinkai04Id,
                                         bold: false, size: 20)
        XCTAssertTrue(resolution.isFallback, "没导入文件不能假装可用")
        XCTAssertEqual(resolution.resolvedId, ReaderFontCatalog.cangerJinkai04Id)
        XCTAssertEqual(resolution.source, .systemDefault)
        XCTAssertTrue(resolution.fallbackReason?.contains("仓耳今楷04") == true)
        XCTAssertFalse(library.isAvailable(familyKey: ReaderFontCatalog.cangerJinkai04Id))
        // 回退时画出来的确实是系统字体，而不是别的字体冒充。
        XCTAssertEqual(resolution.font.fontName,
                       UIFont.systemFont(ofSize: 20).fontName)
    }

    // MARK: - 导入：核对 → 落盘 → 注册

    func testImportRejectsDifferentFontForJinkai04() throws {
        let source = try writeScratch(try bundledFontData(), name: "plain.ttf")
        XCTAssertThrowsError(try library.importFont(from: source, optionId: ReaderFontCatalog.cangerJinkai04Id)) {
            error in
            guard case ReaderFontLibrary.ImportError.wrongFamily(let actual, let expected) = error else {
                return XCTFail("期望 wrongFamily，实际 \(error)")
            }
            XCTAssertTrue(actual.contains("LXGW WenKai"), "应报出文件里的真实字体名：\(actual)")
            XCTAssertEqual(expected, "仓耳今楷04")
        }
        XCTAssertTrue(library.installedFonts(optionId: ReaderFontCatalog.cangerJinkai04Id).isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath:
            ReaderFontLibrary.defaultDirectory.appendingPathComponent("LXGWWenKai-Regular.ttf").path),
            "被拒绝的文件不能落到正式目录")
    }

    func testImportRegistersFontAndRendersWithItsOwnMetrics() throws {
        let data = try renamedFontData(psName: "BSFontTest-Regular", family: "BSFontTestA")
        let source = try writeScratch(data, name: "bsfont.ttf")

        let target = makeTestTarget()
        let face = try library.importFont(from: source, target: target)
        XCTAssertEqual(face.optionId, testSlot)
        XCTAssertEqual(face.info.familyName, "BSFontTestA")
        XCTAssertEqual(face.info.postScriptName, "BSFontTest-Regular")
        XCTAssertTrue(FileManager.default.fileExists(atPath: face.url.path), "字体必须落盘到本机")
        XCTAssertTrue(face.url.path.hasPrefix(directory.path))

        // 真的注册进 CoreText：能按 PostScript 名取到同名字体，而不是回退系统字体。
        let ready = try XCTUnwrap(
            ReaderFontLibrary.registeredFont(postScriptName: "BSFontTest-Regular",
                                             families: ["BSFontTestA"], size: 20),
            "字体没有真正注册进 CoreText"
        )
        XCTAssertEqual(ready.fontName, "BSFontTest-Regular")
        XCTAssertEqual(ready.familyName, "BSFontTestA")

        let resolution = library.resolve(familyKey: testSlot, bold: false, size: 20)
        XCTAssertFalse(resolution.isFallback)
        XCTAssertEqual(resolution.source, .importedFile)
        XCTAssertEqual(resolution.faceName, "BSFontTestA Regular")
        XCTAssertEqual(resolution.font.fontName, "BSFontTest-Regular")

        // 字形度量与系统字体不同 → 分页用的确实是这份字体文件，而不是系统字体顶替。
        let sample = "漢字排版宽度的真实差异"
        let custom = (sample as NSString).size(withAttributes: [.font: resolution.font]).width
        let system = (sample as NSString).size(
            withAttributes: [.font: UIFont.systemFont(ofSize: 20)]).width
        XCTAssertGreaterThan(abs(custom - system), system * 0.02,
                             "导入字体的行宽应与系统字体明显不同（custom=\(custom) system=\(system)）")

        // 分页器与预览共用同一入口（走 App 的 shared 库）：同一份字体装进 shared 再验证。
        _ = try ReaderFontLibrary.shared.importFont(from: source, target: target)
        defer { ReaderFontLibrary.shared.removeImported(optionId: testSlot) }
        let style = BookPaginator.Style(fontSize: 20, lineSpacing: 0, tracking: 0, kerning: 0,
                                        bold: false, fontFamily: testSlot, justified: false)
        XCTAssertEqual(BookPaginator.font(style).fontName, "BSFontTest-Regular")
        XCTAssertTrue(BookPaginator.isFamilyAvailable(testSlot))
        let chapter = ParsedChapter(
            title: "章", text: String(repeating: sample, count: 60),
            key: "ch1", links: [], anchors: [:]
        )
        let paginated = BookPaginator.paginate(
            book: ParsedBook(chapters: [chapter], format: .epub),
            width: 320, height: 480, style: style
        )
        XCTAssertFalse(paginated.pages.isEmpty)
        XCTAssertEqual(paginated.pages.first?.text.isEmpty, false)

        // 新进程（新实例）重新扫描正式目录时仍然可用（启动注册路径）。
        let reopened = ReaderFontLibrary(directory: ReaderFontLibrary.defaultDirectory)
        reopened.registerTarget(target)
        reopened.registerInstalledFonts()
        XCTAssertEqual(reopened.installedFonts(optionId: testSlot).count, 1)
        XCTAssertFalse(reopened.resolve(familyKey: testSlot, bold: false, size: 20).isFallback)
    }

    func testSameFamilyBoldWeightIsUsedForBoldRequests() throws {
        let regular = try writeScratch(
            try renamedFontData(psName: "BSFontTest-Regular", family: "BSFontTestA"),
            name: "regular.ttf")
        let bold = try writeScratch(
            try renamedFontData(psName: "BSFontTest-BoldXXX", family: "BSFontTestA", bold: true),
            name: "bold.ttf")
        let target = makeTestTarget()
        _ = try library.importFont(from: regular, target: target)
        let boldFace = try library.importFont(from: bold, target: target)
        XCTAssertTrue(boldFace.info.isBold)

        XCTAssertEqual(library.resolve(familyKey: testSlot, bold: true, size: 20).font.fontName,
                       "BSFontTest-BoldXXX")
        XCTAssertEqual(library.resolve(familyKey: testSlot, bold: false, size: 20).font.fontName,
                       "BSFontTest-Regular")
    }

    // MARK: - 删除 / 回退

    func testGenericImportAcceptsAnyCoreTextLoadableExtension() throws {
        // 设置页 / 自订主题的真实入口是 `importFont(from:)`（无固定槽位）。
        // 用旧白名单之外的容器后缀 .otc，证明准入判断不看扩展名、只看字体本身。
        let source = try writeScratch(
            try renamedFontData(psName: "BSFontTest-Regular", family: "BSFontTestA"),
            name: "bsfont.otc")
        let face = try library.importFont(from: source)
        let optionId = ReaderFontCatalog.importedFontId(familyName: "BSFontTestA")
        defer { _ = library.removeImported(optionId: optionId) }

        XCTAssertEqual(face.optionId, optionId, "通用导入必须按文件里的真实 family 生成槽位")
        XCTAssertEqual(face.info.familyName, "BSFontTestA")
        XCTAssertTrue(face.fileName.hasSuffix(".otc"), "落盘要保留原容器后缀：\(face.fileName)")
        XCTAssertTrue(FileManager.default.fileExists(atPath: face.url.path))

        let ready = try XCTUnwrap(
            ReaderFontLibrary.registeredFont(postScriptName: "BSFontTest-Regular",
                                             families: ["BSFontTestA"], size: 20),
            "非白名单后缀也必须真正注册进 CoreText"
        )
        XCTAssertEqual(ready.fontName, "BSFontTest-Regular")

        // 启动重扫路径（新进程）仍归到同一个导入槽位，菜单里能再次选到。
        library.registerInstalledFonts()
        XCTAssertEqual(library.installedFonts(optionId: optionId).count, 1)
        XCTAssertTrue(library.importedFontOptions().contains { $0.id == optionId })
        XCTAssertFalse(library.resolve(familyKey: optionId, bold: false, size: 20).isFallback)
    }

    func testGenericImportRejectsWebOnlyFontFormats() throws {
        // WOFF 是网页字体封装，SFNT 名字表解析必拒；必须映射成「不支持的格式」
        // 而不是落盘后才在 CoreText 注册阶段失败。
        var data = Data("wOFF".utf8)
        data.append(Data(repeating: 0, count: 256))
        let source = try writeScratch(data, name: "web.woff")
        XCTAssertThrowsError(try library.importFont(from: source)) { error in
            guard case ReaderFontLibrary.ImportError.unsupportedFileType = error else {
                return XCTFail("期望 unsupportedFileType，实际 \(error)")
            }
        }
        XCTAssertTrue(library.importedFontOptions().isEmpty, "被拒的文件不能留下安装记录")
    }

    func testRemovalUnregistersAndFallsBackToSystem() throws {
        let source = try writeScratch(
            try renamedFontData(psName: "BSFontTest-Regular", family: "BSFontTestA"),
            name: "bsfont.ttf")
        _ = try library.importFont(from: source, target: makeTestTarget())
        XCTAssertNotNil(ReaderFontLibrary.registeredFont(postScriptName: "BSFontTest-Regular",
                                                        families: ["BSFontTestA"], size: 20))

        let removed = library.removeImported(optionId: testSlot)
        XCTAssertEqual(removed, ["BSFontTestA Regular"])
        XCTAssertTrue(library.installedFonts(optionId: testSlot).isEmpty)
        // CoreText 注销后进程内可能仍缓存着 UIFont 对象，所以以「注册表 + 解析结果」为准：
        // 注册表里必须没有它，解析必须回退系统字体（不能继续拿缓存的那款字去排版）。
        XCTAssertFalse(ReaderFontLibrary.isRegistered(postScriptName: "BSFontTest-Regular"),
                       "删除后必须注销 CoreText 注册")
        // CoreText 侧也确认：按该名字再也取不到这个字，而不是拿到占位字体。
        let probe = CTFontCreateWithName("BSFontTest-Regular" as CFString, 20, nil)
        XCTAssertNotEqual(CTFontCopyPostScriptName(probe) as String, "BSFontTest-Regular")

        let resolution = library.resolve(familyKey: testSlot, bold: false, size: 20)
        XCTAssertTrue(resolution.isFallback)
        XCTAssertTrue(resolution.fallbackReason?.contains("系统字体") == true)
        XCTAssertEqual(resolution.font.fontName,
                       UIFont.systemFont(ofSize: 20).fontName)
        XCTAssertFalse(library.isAvailable(familyKey: testSlot))
    }

    // MARK: - fixture

    private func makeTestTarget() -> ReaderFontLibrary.ImportTarget {
        ReaderFontLibrary.ImportTarget(optionId: testSlot, label: "测试字体",
                                       tokens: ["bsfonttest"])
    }

    private func writeScratch(_ data: Data, name: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("scratch-\(UUID().uuidString)-\(name)")
        try data.write(to: url, options: .atomic)
        return url
    }

    private func bundledFontData() throws -> Data {
        let bundles = [Bundle.main, Bundle(for: ReaderFontLibrary.self)]
        for bundle in bundles {
            if let url = bundle.url(forResource: "LXGWWenKai-Regular", withExtension: "ttf") {
                return try Data(contentsOf: url)
            }
            if let url = bundle.url(forResource: "LXGWWenKai-Regular", withExtension: "ttf",
                                    subdirectory: "Fonts") {
                return try Data(contentsOf: url)
            }
        }
        throw XCTSkip("App 包内没有 OFL 楷体资源，无法读取真实字体文件")
    }

    /// 复制 OFL 楷体并改掉 family / PostScript 名（等长替换，避免重算 name 表偏移）。
    /// 目的是让测试字体与随包已注册的那份不撞名，从而能独立注册 / 注销。
    private func renamedFontData(psName: String, family: String, bold: Bool = false) throws -> Data {
        var data = try bundledFontData()

        replaceUTF16(in: &data, target: "LXGW WenKai", with: family)
        replaceUTF16(in: &data, target: "LXGWWenKai-Regular", with: psName)
        if bold {
            replaceUTF16(in: &data, target: "Regular", with: "Bold   ")
            if let os2 = tableOffset(in: data, tag: 0x4F532F32) {
                let offset = os2 + 62
                let current = UInt16(data[offset]) << 8 | UInt16(data[offset + 1])
                let updated = current | 0x0020
                data[offset] = UInt8(updated >> 8)
                data[offset + 1] = UInt8(updated & 0xFF)
            }
        }
        return data
    }

    /// UTF-16BE 等长替换（只用于测试 fixture）。
    private func replaceUTF16(in data: inout Data, target: String, with replacement: String) {
        var needle = Data()
        for scalar in target.utf16 {
            needle.append(UInt8(scalar >> 8))
            needle.append(UInt8(scalar & 0xFF))
        }
        var replacementBytes: [UInt8] = []
        for scalar in replacement.utf16 {
            replacementBytes.append(UInt8(scalar >> 8))
            replacementBytes.append(UInt8(scalar & 0xFF))
        }
        guard replacementBytes.count == needle.count else {
            XCTFail("替换串必须等长：\(target) vs \(replacement)")
            return
        }

        var searchStart = data.startIndex
        while searchStart < data.endIndex,
              let range = data.range(of: needle, in: searchStart..<data.endIndex) {
            for (offset, byte) in replacementBytes.enumerated() {
                data[range.lowerBound + offset] = byte
            }
            searchStart = range.upperBound
        }
    }

    private func tableOffset(in data: Data, tag: Int) -> Int? {
        func u16(_ offset: Int) -> Int { Int(data[offset]) << 8 | Int(data[offset + 1]) }
        func u32(_ offset: Int) -> Int {
            Int(data[offset]) << 24 | Int(data[offset + 1]) << 16
                | Int(data[offset + 2]) << 8 | Int(data[offset + 3])
        }
        let count = u16(4)
        for index in 0..<count {
            let record = 12 + index * 16
            if u32(record) == tag { return u32(record + 8) }
        }
        return nil
    }
}
