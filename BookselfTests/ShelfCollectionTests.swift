import XCTest
@testable import Bookself

final class ShelfCollectionTests: XCTestCase {
    func testRemoteMembershipSurvivesMovingLibraryFolder() {
        XCTAssertEqual(ShelfCollection.bookKey(bookID: "unused", remotePath: "/Old/Novel.epub", folder: "/Old"), ShelfCollection.bookKey(bookID: "unused", remotePath: "/New/Novel.epub", folder: "/New"))
        XCTAssertNil(ShelfCollection.bookKey(bookID: "unused", remotePath: "/Old-B/Novel.epub", folder: "/Old"))
        XCTAssertEqual(ShelfCollection.bookKey(bookID: "book-1", remotePath: nil, folder: nil), "book-1")
    }

    // MARK: - 写前合并（P1-7）

    /// 两台设备同时往不同收藏夹加书：后写的一方不能拿旧快照整份覆盖，
    /// 远端刚加的成员必须保留。
    func testMergeKeepsRemoteMemberAddedByAnotherDevice() {
        let remote = [ShelfCollection(id: "A", name: "想读", bookKeys: ["x.epub"])]
        // 本机基于「旧快照」只看到自己的改动。
        let local = [ShelfCollection(id: "A", name: "想读", bookKeys: ["y.epub"])]
        let merged = ShelfCollectionMerge.apply(
            local: local, remote: remote,
            edit: .add(bookKey: "y.epub", collectionID: "A")
        )
        XCTAssertEqual(merged.count, 1)
        XCTAssertEqual(merged[0].bookKeys.sorted(), ["x.epub", "y.epub"], "远端成员被本机快照覆盖了")
        XCTAssertEqual(merged[0].name, "想读")
    }

    /// 本机新建的收藏夹即使远端快照里没有，也不能被写回时丢掉。
    func testMergeKeepsCollectionCreatedOnThisDevice() {
        let remote = [ShelfCollection(id: "A", name: "想读", bookKeys: [])]
        let local = remote + [ShelfCollection(id: "B", name: "已读完", bookKeys: [])]
        let merged = ShelfCollectionMerge.apply(
            local: local, remote: remote,
            edit: .create(collectionID: "B")
        )
        XCTAssertEqual(merged.map(\.id).sorted(), ["A", "B"])
    }

    /// 远端已有同名收藏夹时不重复建第二份（同 id 时成员取并集）。
    func testMergeCreateDeduplicatesNameAndUnionsSameID() {
        let local = [ShelfCollection(id: "B", name: "想读", bookKeys: ["z.epub"])]
        let remote = [
            ShelfCollection(id: "A", name: "想读", bookKeys: ["x.epub"])
        ]
        let sameName = ShelfCollectionMerge.apply(
            local: local, remote: remote, edit: .create(collectionID: "B")
        )
        XCTAssertEqual(sameName.map(\.id), ["A"], "同名收藏夹应保留远端那一份")

        let sameID = ShelfCollectionMerge.apply(
            local: [ShelfCollection(id: "A", name: "想读", bookKeys: ["z.epub"])],
            remote: remote,
            edit: .create(collectionID: "A")
        )
        XCTAssertEqual(sameID[0].bookKeys.sorted(), ["x.epub", "z.epub"])
    }

    /// 移出作用在远端最新那一份上：另一台设备刚加的别的书不受影响。
    func testMergeRemoveUsesLatestRemoteSnapshot() {
        let remote = [ShelfCollection(id: "A", name: "想读", bookKeys: ["x.epub", "y.epub", "z.epub"])]
        let local = [ShelfCollection(id: "A", name: "想读", bookKeys: ["x.epub", "z.epub"])]
        let merged = ShelfCollectionMerge.apply(
            local: local, remote: remote,
            edit: .remove(bookKey: "y.epub", collectionID: "A")
        )
        XCTAssertEqual(merged[0].bookKeys.sorted(), ["x.epub", "z.epub"])
    }

    /// 未被本次操作碰到的收藏夹保留远端版本（不把另一台设备的移出复活）。
    func testMergeLeavesUntouchedCollectionsAlone() {
        let remote = [
            ShelfCollection(id: "A", name: "想读", bookKeys: ["x.epub"]),
            ShelfCollection(id: "B", name: "已读完", bookKeys: [] as [String]),
        ]
        let local = [
            ShelfCollection(id: "A", name: "想读", bookKeys: ["x.epub"]),
            ShelfCollection(id: "B", name: "已读完", bookKeys: ["gone.epub"]),
        ]
        let merged = ShelfCollectionMerge.apply(
            local: local, remote: remote,
            edit: .add(bookKey: "new.epub", collectionID: "A")
        )
        XCTAssertEqual(merged.first { $0.id == "B" }?.bookKeys, [] as [String])
    }

    // MARK: - Store 层串行（P1-7）

    /// 同一份收藏夹文件的两次整份写必须串行：并发时后写的一方基于旧快照会互相覆盖。
    func testWriteGateSerializesSameFile() async throws {
        let gate = ShelfCollectionWriteGate.shared
        let key = "gate-test-\(UUID().uuidString)"
        let recorder = OverlapRecorder()

        try await withThrowingTaskGroup(of: [ShelfCollection].self) { group in
            for index in 0..<4 {
                group.addTask {
                    try await gate.run(key: key) {
                        recorder.enter()
                        try await Task.sleep(nanoseconds: 40_000_000)
                        recorder.exit()
                        return [ShelfCollection(id: "\(index)", name: "c\(index)", bookKeys: [])]
                    }
                }
            }
            for try await _ in group {}
        }

        XCTAssertEqual(recorder.maxActive, 1, "同一收藏夹文件的写入出现了并行重叠")
    }

    /// 不同文件各自串行、互不排队。
    func testWriteGateAllowsDifferentFilesConcurrently() async throws {
        let gate = ShelfCollectionWriteGate.shared
        let token = UUID().uuidString
        let recorder = OverlapRecorder()

        try await withThrowingTaskGroup(of: [ShelfCollection].self) { group in
            for index in 0..<2 {
                group.addTask {
                    try await gate.run(key: "gate-test-\(token)-\(index)") {
                        recorder.enter()
                        try await Task.sleep(nanoseconds: 80_000_000)
                        recorder.exit()
                        return []
                    }
                }
            }
            for try await _ in group {}
        }

        XCTAssertEqual(recorder.maxActive, 2, "不同收藏夹文件不应互相排队")
    }
}

/// 并发重叠探针：记录同一时刻最多有几个闭包在跑。
final class OverlapRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var active = 0
    private var peak = 0

    var maxActive: Int {
        lock.lock(); defer { lock.unlock() }
        return peak
    }

    func enter() {
        lock.lock(); defer { lock.unlock() }
        active += 1
        peak = max(peak, active)
    }

    func exit() {
        lock.lock(); defer { lock.unlock() }
        active -= 1
    }
}
