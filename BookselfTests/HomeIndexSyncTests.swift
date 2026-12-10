import XCTest
@testable import Bookself

/// 首页记录里「已读完」状态的跨端契约（与 Android `HomeIndexSyncTest` 逐条对应）：
///
/// - 旧 home.json（没有 `isFinished`）解码为未读完，新格式旧端也能忽略未知键；
/// - 冲突口径：`updatedAt` 更晚的完成状态获胜，时间相同未读完获胜（可以取消已读）；
/// - 普通翻页只刷新 `lastOpened`/`progress`，另一台设备更晚的完成状态及其
///   `updatedAt` 必须保留；
/// - 最近阅读排序只看 `lastOpened`，与完成状态、`updatedAt` 无关。
final class HomeIndexSyncTests: XCTestCase {

    private func entry(
        key: String = "k1",
        path: String = "/书.epub",
        lastOpened: String = "2026-01-01T10:00:00Z",
        updatedAt: String? = nil,
        progress: Double = 0.4,
        isFinished: Bool = false
    ) -> HomeIndexEntry {
        HomeIndexEntry(
            bookKey: key,
            relativePath: path,
            title: "书",
            lastOpened: lastOpened,
            progress: progress,
            updatedAt: updatedAt ?? lastOpened,
            deviceName: "device",
            isFinished: isFinished
        )
    }

    private func decode(_ json: String) throws -> HomeIndex {
        try JSONDecoder().decode(HomeIndex.self, from: Data(json.utf8))
    }

    // MARK: - 兼容格式

    func testOldRecordWithoutIsFinishedDecodesAsUnfinished() throws {
        // 旧端（1.0）写出的真实形状：没有 isFinished 键，更新时间和打开时间相同。
        let oldJson = """
        {"version":1,"books":[{"bookKey":"k1","relativePath":"/书.epub","title":"书",
        "lastOpened":"2026-01-01T10:00:00Z","progress":0.4,
        "updatedAt":"2026-01-01T10:00:00Z","deviceName":"old"}],
        "updatedAt":"2026-01-01T10:00:00Z"}
        """
        let index = try decode(oldJson)
        XCTAssertEqual(index.books.count, 1)
        let decoded = index.books[0]
        XCTAssertFalse(decoded.isFinished)
        XCTAssertEqual(decoded.updatedAt, "2026-01-01T10:00:00Z")
        XCTAssertEqual(decoded.progress, 0.4, accuracy: 0.0)
    }

    func testNewRecordRoundTripsWithStableWireKeys() throws {
        let index = HomeIndex(
            version: 1,
            books: [
                entry(updatedAt: "2026-01-02T09:30:00Z", progress: 1.0, isFinished: true),
                entry(key: "k2", path: "/另一本.epub"),
            ],
            updatedAt: "2026-01-02T10:00:00Z"
        )
        let data = try JSONEncoder().encode(index)
        let text = String(decoding: data, as: UTF8.self)
        // 旧端按 key 名读取；新增字段名必须与 Android JSON key 完全一致。
        XCTAssertTrue(text.contains("\"isFinished\":true"))
        XCTAssertTrue(text.contains("\"isFinished\":false"))
        XCTAssertTrue(text.contains("\"updatedAt\""))

        let decoded = try JSONDecoder().decode(HomeIndex.self, from: data)
        XCTAssertEqual(decoded, index)
    }

    func testUnknownKeysFromFutureClientsAreIgnored() throws {
        let futureJson = """
        {"version":1,"books":[{"bookKey":"k1","relativePath":"/书.epub","title":"书",
        "lastOpened":"2026-01-01T10:00:00Z","progress":0.4,"updatedAt":"2026-01-01T10:00:00Z",
        "deviceName":"d","isFinished":true,"finishedAt":"2026-01-01T11:00:00Z"}],
        "updatedAt":"2026-01-01T10:00:00Z"}
        """
        let index = try decode(futureJson)
        XCTAssertTrue(index.books[0].isFinished)
    }

    // MARK: - 完成状态冲突

    func testNewerStateWinsAcrossDevicesEvenWithOlderLastOpened() {
        // A 设备 11:00 标记已读完；B 设备 12:00 又打开过（lastOpened 更新）。
        let local = entry(lastOpened: "2026-01-01T10:00:00Z", updatedAt: "2026-01-01T11:00:00Z", progress: 1.0, isFinished: true)
        let remote = entry(lastOpened: "2026-01-01T12:00:00Z", updatedAt: "2026-01-01T11:00:00Z", progress: 0.4, isFinished: true)

        let out = HomeIndex.merged(HomeIndex(version: 1, books: [local]), HomeIndex(version: 1, books: [remote])).books[0]

        XCTAssertTrue(out.isFinished)
        XCTAssertEqual(out.lastOpened, "2026-01-01T12:00:00Z")
        XCTAssertEqual(out.updatedAt, "2026-01-01T11:00:00Z")
        XCTAssertEqual(out.progress, 0.4, accuracy: 0.0)
    }

    func testNewerUnfinishedStateCancelsFinishedOnOtherDevice() {
        let finishedEarlier = entry(updatedAt: "2026-01-01T11:00:00Z", progress: 1.0, isFinished: true)
        let cancelledLater = entry(lastOpened: "2026-01-01T09:00:00Z", updatedAt: "2026-01-01T13:00:00Z", progress: 0.55, isFinished: false)

        let out = HomeIndex.merged(
            HomeIndex(version: 1, books: [finishedEarlier]),
            HomeIndex(version: 1, books: [cancelledLater])
        ).books[0]

        XCTAssertFalse(out.isFinished)
        XCTAssertEqual(out.updatedAt, "2026-01-01T13:00:00Z")
        // 阅读位置仍取更晚打开的那条。
        XCTAssertEqual(out.lastOpened, "2026-01-01T10:00:00Z")
    }

    func testSameStateTimestampPrefersUnfinished() {
        let finished = entry(updatedAt: "2026-01-01T11:00:00Z", isFinished: true)
        let unfinished = entry(updatedAt: "2026-01-01T11:00:00Z", isFinished: false)

        let out = HomeIndex.merged(
            HomeIndex(version: 1, books: [finished]),
            HomeIndex(version: 1, books: [unfinished])
        ).books[0]

        XCTAssertFalse(out.isFinished)
        XCTAssertEqual(out.updatedAt, "2026-01-01T11:00:00Z")
    }

    func testPageTurnRefreshKeepsNewerFinishedStateAndItsTimestamp() {
        // 本机刚翻页：lastOpened 更晚，但完成状态与其时间都来自 10:00 的另一条。
        let pagedHere = entry(lastOpened: "2026-01-01T14:00:00Z", updatedAt: "2026-01-01T08:00:00Z", progress: 0.7, isFinished: false)
        let finishedThere = entry(lastOpened: "2026-01-01T09:00:00Z", updatedAt: "2026-01-01T10:00:00Z", progress: 1.0, isFinished: true)

        let out = HomeIndex.merged(
            HomeIndex(version: 1, books: [pagedHere]),
            HomeIndex(version: 1, books: [finishedThere])
        ).books[0]

        XCTAssertTrue(out.isFinished)
        XCTAssertEqual(out.updatedAt, "2026-01-01T10:00:00Z")
        XCTAssertEqual(out.lastOpened, "2026-01-01T14:00:00Z")
        XCTAssertEqual(out.progress, 0.7, accuracy: 0.0)
    }

    func testMergeIsCommutativeForFinishedState() {
        let a = entry(updatedAt: "2026-01-01T11:00:00Z", isFinished: true)
        let b = entry(updatedAt: "2026-01-01T13:00:00Z", isFinished: false)

        let forward = HomeIndex.merged(HomeIndex(version: 1, books: [a]), HomeIndex(version: 1, books: [b])).books[0]
        let backward = HomeIndex.merged(HomeIndex(version: 1, books: [b]), HomeIndex(version: 1, books: [a])).books[0]

        XCTAssertEqual(forward.isFinished, backward.isFinished)
        XCTAssertEqual(forward.updatedAt, backward.updatedAt)
        XCTAssertFalse(forward.isFinished)
    }

    // MARK: - 最近打开排序

    func testRecentOrderIgnoresFinishState() {
        let recentlyFinishedOldOpen = entry(
            key: "finished", lastOpened: "2026-01-01T08:00:00Z", updatedAt: "2026-01-01T16:00:00Z", isFinished: true
        )
        let openedLater = entry(
            key: "opened", lastOpened: "2026-01-01T09:00:00Z", updatedAt: "2026-01-01T09:00:00Z"
        )

        let merged = HomeIndex.merged(
            HomeIndex(version: 1, books: [recentlyFinishedOldOpen]),
            HomeIndex(version: 1, books: [openedLater])
        )

        XCTAssertEqual(merged.books.map(\.bookKey), ["opened", "finished"])
    }

    // MARK: - 边界

    func testProgressIsClampedAndNegativeBecomesZeroBoundary() {
        let out = HomeIndex.merged(
            HomeIndex(version: 1, books: [entry(progress: 1.7)]),
            HomeIndex(version: 1, books: [entry(progress: -0.5)])
        ).books[0]
        XCTAssertEqual(out.progress, 1.0, accuracy: 0.0)
    }

    func testBlankBookKeyAndNullIndexesAreIgnored() {
        let blank = entry(key: "")
        let merged = HomeIndex.merged(HomeIndex(version: 1, books: [blank]), nil)
        XCTAssertTrue(merged.books.isEmpty)

        let onlyRemote = HomeIndex.merged(nil, HomeIndex(version: 1, books: [entry()]))
        XCTAssertEqual(onlyRemote.books[0].bookKey, "k1")
    }
}
