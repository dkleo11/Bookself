import XCTest
@testable import Bookself

/// 「文件大小」格式化纯函数：nil/0、B 与 KB 边界、MB/GB 单位切换与一位小数。
final class BookFileSizeFormatterTests: XCTestCase {

    func testNilAndZeroRenderDash() {
        XCTAssertEqual(BookFileSizeFormatter.string(bytes: nil), "—")
        XCTAssertEqual(BookFileSizeFormatter.string(bytes: 0), "—")
        // 负数是坏数据，按未知处理，不显示负数大小。
        XCTAssertEqual(BookFileSizeFormatter.string(bytes: -5), "—")
    }

    func testBytesBelowOneKilobyteStayIntegerB() {
        XCTAssertEqual(BookFileSizeFormatter.string(bytes: 999), "999 B")
        XCTAssertEqual(BookFileSizeFormatter.string(bytes: 1000), "1000 B")
    }

    func testKilobyteBoundaryUsesOneDecimal() {
        XCTAssertEqual(BookFileSizeFormatter.string(bytes: 1024), "1.0 KB")
        XCTAssertEqual(BookFileSizeFormatter.string(bytes: 742 * 1024), "742.0 KB")
    }

    func testMegabyteAndGigabyteBoundaries() {
        XCTAssertEqual(BookFileSizeFormatter.string(bytes: 1_048_576), "1.0 MB")
        XCTAssertEqual(BookFileSizeFormatter.string(bytes: 9_487_168), "9.0 MB")
        XCTAssertEqual(BookFileSizeFormatter.string(bytes: 1_234_567_890), "1.1 GB")
    }
}
