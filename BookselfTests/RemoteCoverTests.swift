import XCTest
import UIKit
@testable import Bookself

/// 用本地文件伪装「远端按范围读取」，验证 RemoteZipReader 的 ZIP 解析、
/// EPUBCoverExtractor 的封面选择与解压，和本地 `ZipReader` 的结果必须逐字节一致。
///
/// 运行方式（源文件路径由环境变量给出，拿不到就跳过，不影响常规测试）：
///   TEST_RUNNER_BOOKSELF_TEST_EPUB=/path/to/book.epub xcodebuild test …
final class RemoteCoverTests: XCTestCase {
    func testRemoteZipReaderMatchesLocalExtraction() async throws {
        let env = ProcessInfo.processInfo.environment
        // 优先用环境变量给的路径；模拟器沙盒读不到宿主路径时，回退到测试 bundle
        // 里的 fixture.epub（拷进去即可，不需要改 project.yml）。
        var fixtureURL: URL?
        if let epubPath = env["BOOKSELF_TEST_EPUB"], FileManager.default.fileExists(atPath: epubPath) {
            fixtureURL = URL(fileURLWithPath: epubPath)
        } else {
            fixtureURL = Bundle(for: RemoteCoverTests.self).url(forResource: "fixture", withExtension: "epub")
        }
        guard let url = fixtureURL else {
            throw XCTSkip("没有可用的 EPUB：设置 BOOKSELF_TEST_EPUB，或把 fixture.epub 放进测试 bundle")
        }
        let size = (try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
        XCTAssertGreaterThan(size, 22)

        // 1) 远端路径：只通过 readRange 读取（不允许整本加载）
        let rangeReader = LocalFileRangeReader(url: url)
        let openedZip = await RemoteZipReader.open(reader: rangeReader, path: url.path, size: size)
        let remoteZip = try XCTUnwrap(openedZip, "远端 ZIP 中央目录解析失败")
        XCTAssertFalse(remoteZip.names.isEmpty)
        let remoteCover: Data? = await EPUBCoverExtractor.coverData(names: remoteZip.names) { (name: String) -> Data? in
            await remoteZip.data(for: name)
        }
        let remoteData = try XCTUnwrap(remoteCover, "远端路径没抽到封面")

        // 2) 本地路径：同一套解析逻辑，结果必须一致
        let localZip = try XCTUnwrap(ZipReader(url: url))
        let localCover: Data? = await EPUBCoverExtractor.coverData(names: localZip.names) { (name: String) -> Data? in
            localZip.data(for: name)
        }
        let localData = try XCTUnwrap(localCover, "本地路径没抽到封面")
        XCTAssertEqual(remoteData, localData)
        XCTAssertNotNil(UIImage(data: remoteData), "抽到的字节不是有效图片")

        // 3) 只读少量区间，不是整本下载：尾部 + 中央目录 + 封面条目（封面图本身计入）。
        //    实测一本 648KB 的书约读 42%，而整本下载会是 100%。
        XCTAssertLessThan(rangeReader.totalBytesRead, size * 3 / 4,
                          "远端读取字节过多：\(rangeReader.totalBytesRead) / \(size)，说明退化成整本下载")
    }

    func testRemoteZipReaderRejectsNonZip() async throws {
        let tmp = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("not-a-zip.bin")
        try Data(repeating: 0x41, count: 4096).write(to: tmp)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let reader = LocalFileRangeReader(url: tmp)
        let zip = await RemoteZipReader.open(reader: reader, path: tmp.path, size: 4096)
        XCTAssertNil(zip)
    }
}

/// 把本地文件包装成 RemoteRangeReader —— 与 SMBClient 的 readRange 同语义。
private final class LocalFileRangeReader: RemoteRangeReader {
    let url: URL
    private(set) var totalBytesRead: Int64 = 0

    init(url: URL) { self.url = url }

    func readRange(_ path: String, offset: Int64, length: Int) async throws -> Data {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(offset))
        let data = try handle.read(upToCount: length) ?? Data()
        totalBytesRead += Int64(data.count)
        return data
    }
}
