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

    // MARK: - 删除 / 重命名合并

    /// 删除只移除目标 id；远端其它收藏夹（包括另一台设备刚加的成员）保持原样。
    func testMergeDeleteRemovesOnlyTarget() {
        let remote = [
            ShelfCollection(id: "A", name: "想读", bookKeys: ["x.epub"]),
            ShelfCollection(id: "B", name: "已读完", bookKeys: ["y.epub"]),
        ]
        let local = [ShelfCollection(id: "B", name: "已读完", bookKeys: ["y.epub"])]
        let merged = ShelfCollectionMerge.apply(
            local: local, remote: remote,
            edit: .delete(collectionID: "A")
        )
        XCTAssertEqual(merged.map(\.id), ["B"])
        XCTAssertEqual(merged[0].bookKeys, ["y.epub"])
    }

    /// 删除时本机新建、远端还没有的收藏夹照常并入；被删的 id 不能借并入复活。
    func testMergeDeleteKeepsLocalOnlyCollectionsWithoutResurrectingTarget() {
        let remote = [ShelfCollection(id: "A", name: "想读", bookKeys: [])]
        // 本机快照里可能还留着被删项（防御性）：merge 也不能把它加回来。
        let local = [
            ShelfCollection(id: "A", name: "想读", bookKeys: [] as [String]),
            ShelfCollection(id: "B", name: "本机新建", bookKeys: ["z.epub"]),
        ]
        let merged = ShelfCollectionMerge.apply(
            local: local, remote: remote,
            edit: .delete(collectionID: "A")
        )
        XCTAssertEqual(merged.map(\.id), ["B"])
        XCTAssertEqual(merged[0].bookKeys, ["z.epub"])
    }

    /// 重命名作用在远端最新快照上：另一台设备刚加的成员不会被本机旧快照覆盖。
    func testMergeRenameUsesLatestRemoteSnapshot() {
        let remote = [ShelfCollection(id: "A", name: "想读", bookKeys: ["x.epub", "y.epub"])]
        let local = [ShelfCollection(id: "A", name: "想读", bookKeys: ["x.epub"])]
        let merged = ShelfCollectionMerge.apply(
            local: local, remote: remote,
            edit: .rename(collectionID: "A", newName: "读过")
        )
        XCTAssertEqual(merged.count, 1)
        XCTAssertEqual(merged[0].name, "读过")
        XCTAssertEqual(merged[0].bookKeys.sorted(), ["x.epub", "y.epub"])
    }

    /// 改名撞上远端另一份同名收藏夹：成员并进同名项、移除原 id，不留下两份同名。
    func testMergeRenameCollisionUnionsMembersAndRemovesOriginal() {
        let remote = [
            ShelfCollection(id: "A", name: "想读", bookKeys: ["x.epub"]),
            ShelfCollection(id: "B", name: "已读完", bookKeys: ["y.epub"]),
        ]
        let merged = ShelfCollectionMerge.apply(
            local: remote, remote: remote,
            edit: .rename(collectionID: "B", newName: "想读")
        )
        XCTAssertEqual(merged.map(\.id), ["A"])
        XCTAssertEqual(merged[0].name, "想读")
        XCTAssertEqual(merged[0].bookKeys.sorted(), ["x.epub", "y.epub"], "重名合并时成员丢了")
    }

    // MARK: - Store 校验（删除 / 重命名）

    /// 空名与超长名称在 Store 层拒绝（trim 后判断）。
    func testStoreRenameRejectsInvalidNames() async {
        let key = "bookself.test.collections.\(UUID().uuidString)"
        defer { UserDefaults.standard.removeObject(forKey: key) }
        let store = ShelfCollectionStore(defaultsKey: key)

        let blank = await asyncError { try await store.rename("missing", to: "   ") }
        XCTAssertEqual(blank?.localizedDescription, "收藏夹名称需为 1 至 80 个字符。")

        let tooLong = await asyncError {
            try await store.rename("missing", to: String(repeating: "书", count: 81))
        }
        XCTAssertEqual(tooLong?.localizedDescription, "收藏夹名称需为 1 至 80 个字符。")
    }

    /// 改名与其它收藏夹重名时拒绝，且列表不变。
    func testStoreRenameRejectsDuplicateName() async throws {
        let key = "bookself.test.collections.\(UUID().uuidString)"
        defer { UserDefaults.standard.removeObject(forKey: key) }
        let store = ShelfCollectionStore(defaultsKey: key)

        let first = try await store.create("想读")
        let idA = try XCTUnwrap(first.first?.id)
        let second = try await store.create("已读完")
        let idB = try XCTUnwrap(second.first { $0.name == "已读完" }?.id)

        let error = await asyncError { try await store.rename(idB, to: " 想读 ") }
        XCTAssertEqual(error?.localizedDescription, "当前书库已有同名收藏夹。")

        let unchanged = try await store.load()
        XCTAssertEqual(unchanged.map(\.name), ["想读", "已读完"])
        XCTAssertEqual(unchanged.first { $0.id == idB }?.name, "已读完")
        XCTAssertEqual(unchanged.first { $0.id == idA }?.name, "想读")
    }

    /// 改名成功：立即返回新名字，并已落盘。
    func testStoreRenameUpdatesNameAndPersists() async throws {
        let key = "bookself.test.collections.\(UUID().uuidString)"
        defer { UserDefaults.standard.removeObject(forKey: key) }
        let store = ShelfCollectionStore(defaultsKey: key)

        let created = try await store.create("想读")
        let id = try XCTUnwrap(created.first?.id)
        let renamed = try await store.rename(id, to: "读过")
        XCTAssertEqual(renamed.first { $0.id == id }?.name, "读过")
        let persisted = try await store.load()
        XCTAssertEqual(persisted.first?.name, "读过")
    }

    /// 删除成功：目标消失、其它收藏夹保留并落盘；不存在的 id 会报错。
    func testStoreDeleteRemovesTargetAndPersists() async throws {
        let key = "bookself.test.collections.\(UUID().uuidString)"
        defer { UserDefaults.standard.removeObject(forKey: key) }
        let store = ShelfCollectionStore(defaultsKey: key)

        let created = try await store.create("想读")
        let idA = try XCTUnwrap(created.first?.id)
        _ = try await store.create("已读完")

        let after = try await store.delete(idA)
        XCTAssertEqual(after.map(\.name), ["已读完"])
        let persisted = try await store.load()
        XCTAssertEqual(persisted.map(\.name), ["已读完"])

        let missing = await asyncError { try await store.delete(idA) }
        XCTAssertEqual(missing?.localizedDescription, "这个收藏夹已不存在，请刷新书库后重试。")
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

/// 跑一个 async 闭包并返回抛出的错误；没抛错则让测试失败。
private func asyncError<T>(
    file: StaticString = #filePath,
    line: UInt = #line,
    _ operation: () async throws -> T
) async -> Error? {
    do {
        _ = try await operation()
        XCTFail("预期抛出错误，但没有", file: file, line: line)
        return nil
    } catch {
        return error
    }
}
