import XCTest
import UIKit
import CoreText
@testable import Bookself

/// 字体目录 / 导入 / 注册 / 回退的回归测试。
///
/// 真字体取证：用随包的 OFL 楷体（霞鹜文楷）读 name 表；再复制一份改名成
/// `BSFontTestA`（测试专用 fixture，OFL 允许修改），走**与通用导入完全相同的**
/// 核对 → 落盘 → CoreText 注册 → 取字体 → 删除注销流程。这样不依赖任何商业字体
/// 文件，也能证明这条路径真的把字装上并画得出来。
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
                       "商业授权字体未获分发授权，不能随包提供")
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

    // MARK: - 目录：固定项已移除，通用入口仍在

    func testCatalogNoLongerContainsRetiredFixedFont() {
        let retiredId = ReaderFontCatalog.cangerJinkai04Id
        XCTAssertNil(ReaderFontCatalog.option(id: retiredId), "已下线的固定项不能再出现在目录里")
        XCTAssertFalse(ReaderFontCatalog.options.contains { $0.id == retiredId })
        // 菜单 / 设置页直接迭代 options，因此这里不允许再出现任何固定商业字体名文案。
        for option in ReaderFontCatalog.options {
            XCTAssertFalse(option.label.contains("仓耳"))
            XCTAssertFalse(option.menuLabel.contains("仓耳"))
            XCTAssertFalse(option.detail.contains("仓耳"))
            XCTAssertFalse(option.label.lowercased().contains("tsanger"))
            XCTAssertFalse(option.menuLabel.lowercased().contains("tsanger"))
        }
        XCTAssertTrue(ReaderFontCatalog.options.allSatisfy { !$0.supportsImport },
                      "目录里不应再有固定导入槽位；导入统一走通用入口")
        XCTAssertFalse(ReaderFontCatalog.matchesTargetFamily(
            optionId: retiredId, fontNames: ["TsangerJinKai04 W02"]
        ), "已下线的固定项不应再参与导入校验")
    }

    func testLegacyAliasesStillMapExistingOptions() {
        XCTAssertEqual(ReaderFontCatalog.normalize(id: "serif"), ReaderFontCatalog.songtiId)
        XCTAssertEqual(ReaderFontCatalog.normalize(id: "sans-serif"), ReaderFontCatalog.systemId)
        XCTAssertEqual(ReaderFontCatalog.normalize(id: "kaishu"), ReaderFontCatalog.kaitiId)
        XCTAssertEqual(ReaderFontCatalog.normalize(id: "songti"), ReaderFontCatalog.songtiId)
        XCTAssertEqual(ReaderFontCatalog.normalize(id: "bogus"), ReaderFontCatalog.systemId)
        XCTAssertEqual(ReaderFontCatalog.normalize(id: nil), ReaderFontCatalog.systemId)
    }

    // MARK: - 随包字体：存在、登记、可用

    func testSongtiAndYuantiRemainSelectableBuiltIns() throws {
        let songti = try XCTUnwrap(ReaderFontCatalog.option(id: ReaderFontCatalog.songtiId))
        let yuanti = try XCTUnwrap(ReaderFontCatalog.option(id: ReaderFontCatalog.yuantiId))
        XCTAssertEqual(songti.label, "宋体")
        XCTAssertEqual(yuanti.label, "圆体")
        XCTAssertTrue(songti.bundledInBuild, "宋体必须随包内置 OFL 字体，不能依赖系统 Songti SC")
        XCTAssertTrue(yuanti.bundledInBuild, "圆体必须随包内置 OFL 字体，不能依赖系统 Yuanti SC")
        XCTAssertEqual(songti.detail, "内置思源宋体 SC（OFL 1.1）")
        XCTAssertEqual(yuanti.detail, "内置寒蝉圆体（OFL 1.1）")
        XCTAssertEqual(songti.regularNames.first, "NotoSerifCJKsc-Regular")
        XCTAssertEqual(yuanti.regularNames.first, "ChillRoundGothic_Regular")
        // 系统字体只作额外 fallback 留在后面，不能排到随包字体之前。
        XCTAssertTrue(songti.regularNames.dropFirst().contains("STSongti-SC-Regular"))
        XCTAssertTrue(yuanti.regularNames.dropFirst().contains("STYuanti-SC-Regular"))

        let bundle = Bundle(for: ReaderFontLibrary.self)
        let registrations = BundledFontRegistry.registerAll(bundle: bundle)
        for optionId in [ReaderFontCatalog.songtiId, ReaderFontCatalog.yuantiId] {
            let registration = try XCTUnwrap(registrations.first { $0.asset.optionId == optionId })
            XCTAssertTrue(registration.isRegistered,
                          "随包字体必须登记成功：\(registration.failureReason ?? "")")
            let asset = registration.asset
            let font = try XCTUnwrap(
                ReaderFontLibrary.registeredFont(postScriptName: asset.postScriptName,
                                                 families: asset.familyNames, size: 20),
                "注册后必须能按 PostScript 名取到真字形：\(asset.postScriptName)"
            )
            XCTAssertEqual(font.fontName, asset.postScriptName)

            let plan = library.resolve(familyKey: optionId, bold: false, size: 20)
            XCTAssertFalse(plan.isFallback, "渲染 plan 不能回退系统字体：\(plan)")
            XCTAssertEqual(plan.resolvedId, optionId)
            XCTAssertEqual(plan.font.fontName, asset.postScriptName,
                           "必须用随包字体文件渲染，而不是系统字体顶替")
            XCTAssertNotEqual(plan.font.fontName, UIFont.systemFont(ofSize: 20).fontName)
        }
    }

    func testBundledFontAssetsAndLicensesAreInTheBuild() throws {
        let bundle = Bundle(for: ReaderFontLibrary.self)
        let required = [
            ReaderFontCatalog.songtiId: "NotoSerifCJKsc-Regular",
            ReaderFontCatalog.yuantiId: "ChillRoundGothic_Regular",
        ]
        for (optionId, expectedPostScript) in required {
            let asset = try XCTUnwrap(BundledFontRegistry.asset(forOptionId: optionId))
            XCTAssertEqual(asset.postScriptName, expectedPostScript,
                           "目录里的 PostScript 名必须与实测 name 表一致")

            let fontURL = try XCTUnwrap(
                BundledFontRegistry.resourceURL(forFileNamed: asset.fileName, in: bundle),
                "App 包里缺少随包字体 \(asset.fileName)"
            )
            let info = try FontNameTable.read(try Data(contentsOf: fontURL))
            XCTAssertEqual(info.postScriptName, asset.postScriptName)
            XCTAssertTrue(asset.familyNames.contains(info.familyName),
                          "name 表族名 \(info.familyName) 不在登记清单 \(asset.familyNames) 里")
            XCTAssertTrue(info.embeddable, "OFL 字体 fsType 必须允许嵌入：\(info.fsType)")
            XCTAssertTrue(info.licenseText.contains("SIL Open Font License"),
                          "字体文件 name 表应声明 OFL：\(info.licenseText)")

            let licenseURL = try XCTUnwrap(
                BundledFontRegistry.licenseURL(for: asset, bundle: bundle),
                "App 包里缺少许可证文本 \(asset.licenseFileName)"
            )
            let licenseText = try String(contentsOf: licenseURL, encoding: .utf8)
            XCTAssertTrue(licenseText.localizedCaseInsensitiveContains("SIL Open Font License"),
                          "\(asset.licenseFileName) 必须是 OFL 1.1 原文")
        }
    }

    func testBundledFontsRegisterAndRenderPlanIsNotFallback() throws {
        let bundle = Bundle(for: ReaderFontLibrary.self)
        let results = BundledFontRegistry.registerAll(bundle: bundle)
        XCTAssertEqual(results.count, BundledFontRegistry.assets.count)
        XCTAssertTrue(results.allSatisfy { $0.isRegistered },
                      "所有随包字体都必须登记成功：\(results.map { "\($0.asset.fileName): \($0.failureReason ?? "ok")" })")

        for optionId in [ReaderFontCatalog.songtiId, ReaderFontCatalog.yuantiId] {
            let asset = try XCTUnwrap(BundledFontRegistry.asset(forOptionId: optionId))
            let registration = try XCTUnwrap(results.first { $0.asset.optionId == optionId })
            XCTAssertNotNil(registration.url, "登记应定位到包内文件 URL")

            // 注册后 PostScript 名可解析：CoreText 与 UIFont 都必须是真名字。
            let ctFont = CTFontCreateWithName(asset.postScriptName as CFString, 20, nil)
            XCTAssertEqual(CTFontCopyPostScriptName(ctFont) as String, asset.postScriptName)
            let uiFont = try XCTUnwrap(UIFont(name: asset.postScriptName, size: 20))
            XCTAssertEqual(uiFont.fontName, asset.postScriptName)

            // 渲染 plan 非 fallback，且字形来自随包字体文件。
            let plan = ReaderFontLibrary.shared.resolve(familyKey: optionId, bold: false, size: 20)
            XCTAssertFalse(plan.isFallback, "\(optionId) 渲染 plan 回退了：\(plan)")
            XCTAssertEqual(plan.resolvedId, optionId)
            XCTAssertEqual(plan.font.fontName, asset.postScriptName)
        }
    }

    func testMissingBundledFontAssetFallsBackWithReason() throws {
        // 资源没打进构建时不能崩，也不能假装可用：必须返回明确原因。
        let asset = try XCTUnwrap(BundledFontRegistry.asset(forOptionId: ReaderFontCatalog.songtiId))
        let testBundle = Bundle(for: ReaderFontLibraryTests.self)
        let result = BundledFontRegistry.register(asset, bundle: testBundle)
        XCTAssertFalse(result.isRegistered)
        XCTAssertNil(result.url)
        let reason = try XCTUnwrap(result.failureReason)
        XCTAssertTrue(reason.contains("缺少"), "原因要说明资源缺失：\(reason)")
        XCTAssertTrue(reason.contains(asset.fileName), "原因要指出具体文件：\(reason)")
    }

    // MARK: - 老用户存值迁移

    func testRetiredFixedFontStoredValueFallsBackToSystemDefault() {
        // 旧版本 / Android 存过的各种写法都必须安全落地，不能崩、不能指向不存在的选项。
        for raw in ["tsangerJinKai04", "TsangerJinKai04", "tsangerjinkai04-w02",
                    "tsangerjinkai04-w04", "cangerJinkai04", "canger"] {
            XCTAssertEqual(ReaderFontCatalog.normalize(id: raw), ReaderFontCatalog.systemId,
                           "\(raw) 应回退系统默认")
            XCTAssertEqual(library.normalizeSelection(raw), ReaderFontCatalog.systemId,
                           "\(raw) 迁移后应是系统默认")
        }

        // 渲染层同样不能崩：明确回退，且原因里不出现旧固定项的名字。
        let resolution = library.resolve(familyKey: "tsangerJinKai04", bold: false, size: 20)
        XCTAssertTrue(resolution.isFallback)
        XCTAssertEqual(resolution.resolvedId, ReaderFontCatalog.systemId)
        XCTAssertEqual(resolution.source, .systemDefault)
        XCTAssertFalse(resolution.fallbackReason?.contains("仓耳") == true)
        XCTAssertFalse(resolution.fallbackReason?.lowercased().contains("tsanger") == true)
        XCTAssertEqual(resolution.font.fontName, UIFont.systemFont(ofSize: 20).fontName)
    }

    func testRetiredSlotTokensCanStillAdoptLegacyImportedFile() throws {
        // 旧槽位下线后，老用户之前导入的文件会在重扫时变成通用导入字体。
        // 迁移靠旧槽位的特征词在字体 name 表里认出它，而不是写死展示名。
        let tokens = try XCTUnwrap(ReaderFontCatalog.retiredTokens(for: "tsangerJinKai04"))
        let target = ReaderFontLibrary.ImportTarget(optionId: "legacySlot", label: "旧槽位",
                                                    tokens: tokens)
        for name in ["TsangerJinKai04 W02", "TsangerJinKai04-W04", "仓耳今楷04"] {
            XCTAssertTrue(target.matches(fontNames: [name]), "\(name) 应能接回旧槽位")
        }
        for name in ["TsangerJinKai05 W02", "LXGW WenKai", "Songti SC"] {
            XCTAssertFalse(target.matches(fontNames: [name]), "\(name) 不应被旧槽位认领")
        }
        XCTAssertNil(ReaderFontCatalog.retiredTokens(for: "songti"))
    }

    // MARK: - 导入字体项的通用命名

    func testImportedFontOptionsUseGenericNames() throws {
        // 纯目录层：单款显示「导入字体」，多款带序号；标题与说明行都不出现字体族名。
        let single = ReaderFontCatalog.importedOption(
            id: "imported:fonta", faceCount: 1
        )
        XCTAssertEqual(single.label, "导入字体")
        XCTAssertFalse(single.label.contains("SomeFontFamily"))
        XCTAssertFalse(single.label.lowercased().contains("tsanger"))
        XCTAssertTrue(single.menuLabel.contains("导入字体"))
        XCTAssertEqual(single.detail, "本机导入字体文件",
                       "说明行只能是通用文案，不得回显真实族名")

        let first = ReaderFontCatalog.importedOption(
            id: "imported:fonta", faceCount: 2, index: 0, total: 2
        )
        let second = ReaderFontCatalog.importedOption(
            id: "imported:fontb", faceCount: 1, index: 1, total: 2
        )
        XCTAssertEqual(first.label, "导入字体 1")
        XCTAssertEqual(second.label, "导入字体 2")
        XCTAssertEqual(first.detail, "本机导入字体文件（2 个文件）")
        XCTAssertEqual(second.detail, "本机导入字体文件")

        // 真实导入路径：任意字体文件经通用入口导入后，菜单项也只是「导入字体」，
        // 真实族名只进日志，不进 label / menuLabel / detail。
        let source = try writeScratch(
            try renamedFontData(psName: "BSFontTest-Regular", family: "BSFontTestA"),
            name: "bsfont.ttf")
        let face = try library.importFont(from: source)
        defer { _ = library.removeImported(optionId: face.optionId) }
        let options = library.importedFontOptions()
        let option = try XCTUnwrap(options.first { $0.id == face.optionId })
        XCTAssertEqual(options.count, 1)
        XCTAssertEqual(option.label, "导入字体")
        XCTAssertFalse(option.label.contains("BSFontTestA"), "标题不写死字体族名")
        XCTAssertFalse(option.detail.contains("BSFontTestA"),
                       "说明行不得出现字体文件里的真实族名")
        XCTAssertTrue(option.detail.contains("本机导入字体文件"))
    }

    // MARK: - 导入：核对 → 落盘 → 注册

    func testTargetedImportRejectsDifferentFamily() throws {
        let source = try writeScratch(try bundledFontData(), name: "plain.ttf")
        XCTAssertThrowsError(try library.importFont(from: source, target: makeTestTarget())) {
            error in
            guard case ReaderFontLibrary.ImportError.wrongFamily(let actual, let expected) = error else {
                return XCTFail("期望 wrongFamily，实际 \(error)")
            }
            XCTAssertTrue(actual.contains("LXGW WenKai"), "应报出文件里的真实字体名：\(actual)")
            XCTAssertEqual(expected, "测试字体")
        }
        XCTAssertTrue(library.installedFonts(optionId: testSlot).isEmpty)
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
        let options = library.importedFontOptions()
        XCTAssertTrue(options.contains { $0.id == optionId })
        XCTAssertTrue(options.contains { $0.label == "导入字体" })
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
