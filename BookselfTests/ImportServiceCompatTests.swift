import XCTest
@testable import Bookself

/// IOS-P0-02 / IOS-P1-02 的导入回归用例。
///
/// **依赖**：本文件引用 `BookFileParser.strippingNonContentBlocks` 与
/// `ImportService.decodeText` / `ImportService.resolvedFormat`，这些 API 由 WS-D 在
/// `Bookself/Services/ImportService.swift` 引入。合并顺序必须 **WS-D 先、本线后**，
/// 否则本文件编译失败。用例文本来自 WS-D 报告
/// `docs/AGENT-IOS-WS-D-FIX-REPORT.md` 的 IOS-P0-02 / P1-02 章节。
final class ImportServiceCompatTests: XCTestCase {

    /// 旧实现用 `(a|b|c)…</(a|b|c)>` 的分组替代反向引用：script 先闭合就让整段正则
    /// 过早收尾，`<title>` / `<meta description>` 全被当成正文留在结果里。
    func testNonContentBlocksStripsHeadEvenWhenScriptClosesEarly() throws {
        let html = """
        <html><head><script>var a=1;</script><title>围城</title>\
        <meta name="description" content="钱钟书"><style>p{color:red}</style></head>\
        <body><p>第一章 方鸿渐回国</p></body></html>
        """
        let stripped = BookFileParser.strippingNonContentBlocks(html)
        XCTAssertFalse(stripped.contains("围城"), "书名不能漏进正文")
        XCTAssertFalse(stripped.contains("钱钟书"))
        XCTAssertFalse(stripped.contains("color:red"))
        XCTAssertFalse(stripped.contains("var a=1"))
        XCTAssertTrue(stripped.contains("方鸿渐回国"), "正文必须保留")
    }

    /// 老中文 EPUB 常是 GB18030；直接走 UTF-8 失败后旧实现只兜 Latin-1 → 乱码。
    func testDecodeTextFallsBackToGB18030BeforeLatin1() throws {
        let gbk = Data([0xB5, 0xDA, 0xD2, 0xBB, 0xD5, 0xC2])
        XCTAssertEqual(ImportService.decodeText(gbk), "第一章")
        XCTAssertEqual(ImportService.decodeText(Data("第一章".utf8)), "第一章")
    }

    /// 无扩展名 / 扩展名被改过的文件必须按魔数判格式，扩展名只做兜底。
    func testResolvedFormatUsesMagicBytesFirst() throws {
        let pdf = Data("%PDF-1.7\n".utf8)
        XCTAssertEqual(ImportService.resolvedFormat(fileName: "下载的文件", header: pdf)?.rawValue, "pdf")
        XCTAssertEqual(ImportService.resolvedFormat(fileName: "围城.epub", header: pdf)?.rawValue, "pdf")
        XCTAssertEqual(
            ImportService.resolvedFormat(fileName: "围城.epub", header: Data("PK\u{03}\u{04}".utf8))?.rawValue,
            "epub"
        )
    }
}
