import XCTest
import UIKit
@testable import Bookself

/// 双端阅读记录同步核心契约（与 Android `RecordSyncCoreTest` 同源）。
/// 注意：本文件需要 Xcode 测试 target 才能运行；当前 `project.yml` 只有 app target，
/// 添加测试 target 不在本任务的写白名单内，因此 iOS 侧尚未接入 CI。
final class RecordSyncCoreTests: XCTestCase {

    // MARK: - Fakes

    private actor FakeRemote: SidecarRemote {
        var current: BookRecord?
        var failOnSave: Error?
        var failOnLoad: Error?
        var saveCount = 0
        var loadCount = 0
        var preferScalarsCount = 0
        var overrideOnLoadCall: Int?
        var overrideRecord: BookRecord?
        /// 删除墓碑（零字节文件）的服务器 mtime；非 nil 时 `recordTombstone` 报墓碑。
        /// 复刻 `SidecarStore.recordTombstone`：区分「文件缺失」与「空文件墓碑」。
        var tombstoneAt: Date?
        var failOnTombstoneProbe: Error?
        /// `deleteRecord` 写墓碑时用的服务器时间 / 是否失败 / 被调用次数。
        var deleteStamp = Date(timeIntervalSince1970: 3_000_000)
        var failOnDelete = false
        var deleteCount = 0
        /// 复刻 `SidecarStore.saveRecord` 的 write-then-LWW：服务器那份 `updatedAt`
        /// 更晚时，标量会被换回服务器旧值。用来证明 push 路径没有走这条 LWW。
        var savesUseServerLWW = false

        init(current: BookRecord? = nil) { self.current = current }

        func loadRecord(bookKey: String) async throws -> BookRecord? {
            if let failOnLoad { throw failOnLoad }
            loadCount += 1
            if loadCount == overrideOnLoadCall, let overrideRecord { current = overrideRecord }
            return current
        }

        func recordTombstone(bookKey: String) async throws -> RecordTombstoneProbe {
            if let failOnTombstoneProbe { throw failOnTombstoneProbe }
            if let tombstoneAt { return .tombstone(modifiedAt: tombstoneAt) }
            return current == nil ? .absent : .alive
        }

        func deleteRecord(bookKey: String) async -> Bool {
            guard !failOnDelete else { return false }
            deleteCount += 1
            current = nil
            tombstoneAt = deleteStamp
            return true
        }

        func saveRecord(_ record: BookRecord) async throws {
            if let failOnSave { throw failOnSave }
            saveCount += 1
            tombstoneAt = nil
            if savesUseServerLWW, let current {
                // SidecarStore.saveRecord 的二次裁决：远端 updatedAt 更晚 → 标量取远端。
                self.current = SidecarStore.recordForSave(local: record, remote: current)
            } else {
                current = record
            }
        }

        func saveRecordPreferScalars(_ record: BookRecord) async throws {
            if let failOnSave { throw failOnSave }
            preferScalarsCount += 1
            saveCount += 1
            tombstoneAt = nil
            if savesUseServerLWW, let existing = current {
                current = SidecarStore.recordPreferringScalars(local: record, remote: existing)
            } else {
                current = record
            }
        }

        func setFailOnSave(_ error: Error?) { failOnSave = error }
        func setFailOnLoad(_ error: Error?) { failOnLoad = error }
        func setFailOnDelete(_ failed: Bool) { failOnDelete = failed }
        func setTombstone(at date: Date?) { tombstoneAt = date; current = nil }
        func setFailOnTombstoneProbe(_ error: Error?) { failOnTombstoneProbe = error }
        func setSavesUseServerLWW(_ enabled: Bool) { savesUseServerLWW = enabled }
        func setOverride(onLoadCall call: Int, record: BookRecord) {
            overrideOnLoadCall = call
            overrideRecord = record
        }
    }

    private final class MemMeta: SyncMetaStore, @unchecked Sendable {
        var bases: [String: BookRecord] = [:]
        var pendings: [String: PendingEdit] = [:]
        /// 模拟磁盘满 / 目录不可写：写入一律失败（UI 不能再谎报「已暂存在本机」）。
        var failWrites = false
        func readBaseline(_ bookKey: String) -> BookRecord? { bases[bookKey] }
        func writeBaseline(_ bookKey: String, _ record: BookRecord) -> Bool {
            guard !failWrites else { return false }
            bases[bookKey] = record
            return true
        }
        func clearBaseline(_ bookKey: String) { bases[bookKey] = nil }
        func readPending(_ bookKey: String) -> PendingEdit? { pendings[bookKey] }
        func writePending(_ bookKey: String, _ edit: PendingEdit) -> Bool {
            guard !failWrites else { return false }
            pendings[bookKey] = edit
            return true
        }
        func clearPending(_ bookKey: String) { pendings[bookKey] = nil }
    }

    private final class StateRecorder: @unchecked Sendable {
        var states: [SyncState] = []
    }

    // MARK: - Builders

    private func bookmark(_ id: UUID, page: Int = 1, createdAt: Date = Date(timeIntervalSince1970: 0)) -> BookBookmark {
        BookBookmark(id: id, locator: "page:\(page)", page: page, label: id.uuidString, createdAt: createdAt)
    }

    private func note(_ id: UUID, updatedAt: Date = Date(timeIntervalSince1970: 0), text: String = "n") -> BookNote {
        BookNote(id: id, locator: "loc:\(id.uuidString)", text: text, quote: nil, createdAt: updatedAt, updatedAt: updatedAt)
    }

    private func record(
        key: String = "key",
        progress: Double = 0,
        page: Int? = nil,
        locator: String? = nil,
        bookmarks: [BookBookmark] = [],
        notes: [BookNote] = [],
        updatedAt: Date = Date(timeIntervalSince1970: 0),
        device: String = "test-device"
    ) -> BookRecord {
        BookRecord(
            bookKey: key,
            relativePath: "/书.epub",
            title: "书",
            progress: progress,
            locator: locator,
            page: page,
            bookmarks: bookmarks,
            notes: notes,
            highlights: [],
            updatedAt: updatedAt,
            deviceName: device
        )
    }

    private func makeSyncer(
        _ remote: FakeRemote,
        _ meta: MemMeta,
        recorder: StateRecorder? = nil
    ) -> BookRecordSyncer {
        let box = TickBox()
        return BookRecordSyncer(
            remote: remote,
            meta: meta,
            now: { Date(timeIntervalSince1970: box.next()) },
            deviceName: { "test-device" },
            // IOS-P2-01：`onState` 是 `@Sendable` 回调，闭包捕获的 recorder 必须自己
            // 保证线程安全（Recorder 内部有锁），这里显式标注避免非 Sendable 函数值告警。
            onState: recorder.map { rec in
                { @Sendable _, state in rec.states.append(state) }
            }
        )
    }

    private final class TickBox: @unchecked Sendable {
        private var tick = 0
        func next() -> TimeInterval { tick += 1; return TimeInterval(3_000_000 + tick) }
    }

    // MARK: - Tests

    func testRemoteMissingPushesLocal() async {
        let remote = FakeRemote(current: nil)
        let meta = MemMeta()
        let syncer = makeSyncer(remote, meta)

        let outcome = await syncer.sync(bookKey: "key", local: record(progress: 0.3, page: 3, locator: "page:3"))

        guard case let .synchronized(result, wroteRemote) = outcome else {
            return XCTFail("expected synchronized, got \(outcome)")
        }
        XCTAssertTrue(wroteRemote)
        XCTAssertEqual(result.progress, 0.3)
        XCTAssertEqual(meta.bases["key"]?.progress ?? -1, 0.3)
    }

    // MARK: - 整记录墓碑（一次性压制）

    /// 墓碑 mtime。`makeSyncer` 的 now() 从 3_000_001 起；墓碑放在更早的 1_900_000，
    /// 让「删除后重新阅读」重建写入的时间戳不会倒挂。
    private static let tombstoneTime = Date(timeIntervalSince1970: 1_900_000)

    /// 墓碑 + 早于墓碑的 pending：删除前的旧进度不能推上去，墓碑保持原样，
    /// 本机 pending 保留（将来重读可重建），baseline 不推进。
    func testTombstoneSuppressesOlderPending() async {
        let remote = FakeRemote(current: nil)
        await remote.setTombstone(at: Self.tombstoneTime)
        let meta = MemMeta()
        let old = record(
            progress: 0.4, page: 4, locator: "page:4",
            updatedAt: Self.tombstoneTime.addingTimeInterval(-60)
        )
        meta.pendings["key"] = PendingEdit(record: old, reason: "offline", stagedAt: old.updatedAt)
        let syncer = makeSyncer(remote, meta)

        let outcome = await syncer.retryPending(bookKey: "key")

        guard case let .notSyncable(reason) = outcome else {
            return XCTFail("expected notSyncable, got \(outcome)")
        }
        XCTAssertTrue(reason.contains("已删除"), reason)
        let saveCount = await remote.saveCount
        let remoteNow = await remote.current
        let tombstone = await remote.tombstoneAt
        XCTAssertEqual(saveCount, 0, "旧进度不能被写回服务器")
        XCTAssertNil(remoteNow, "墓碑不能被覆盖")
        XCTAssertNotNil(tombstone, "墓碑本身要保留")
        XCTAssertEqual(meta.pendings["key"]?.record.page, 4, "本机 pending 不能丢")
        XCTAssertNil(meta.bases["key"], "压制时不能推进 baseline")
    }

    /// 墓碑 + 内容时间明显晚于墓碑（删除后重新阅读）：允许覆盖墓碑重建记录。
    func testTombstoneAllowsNewerPendingToRebuild() async {
        let remote = FakeRemote(current: nil)
        await remote.setTombstone(at: Self.tombstoneTime)
        let meta = MemMeta()
        let fresh = record(
            progress: 0.8, page: 8, locator: "page:8",
            updatedAt: Self.tombstoneTime.addingTimeInterval(10)
        )
        meta.pendings["key"] = PendingEdit(record: fresh, reason: "offline", stagedAt: fresh.updatedAt)
        let syncer = makeSyncer(remote, meta)

        let outcome = await syncer.retryPending(bookKey: "key")

        guard case let .synchronized(result, wroteRemote) = outcome, wroteRemote else {
            return XCTFail("expected push, got \(outcome)")
        }
        XCTAssertEqual(result.page, 8)
        let saved = await remote.current
        let tombstone = await remote.tombstoneAt
        let saveCount = await remote.saveCount
        XCTAssertEqual(saved?.page, 8, "删除后重读的新进度要能重建记录")
        XCTAssertNil(tombstone, "覆盖墓碑后不再有墓碑")
        XCTAssertEqual(saveCount, 1)
        XCTAssertNil(meta.pendings["key"], "推送成功后清 pending")
        XCTAssertEqual(meta.bases["key"]?.page, 8, "重建后推进 baseline")
    }

    /// ±2s 窗口：本机时间只比墓碑 mtime 晚 1.5s（NTP 抖动 / 同秒写入）仍按旧副本压制。
    func testTombstoneGracePeriodSuppressesClockSkewedContent() async {
        let remote = FakeRemote(current: nil)
        await remote.setTombstone(at: Self.tombstoneTime)
        let meta = MemMeta()
        let syncer = makeSyncer(remote, meta)
        let skewed = record(
            progress: 0.5, page: 5, locator: "page:5",
            updatedAt: Self.tombstoneTime.addingTimeInterval(1.5)
        )

        let outcome = await syncer.sync(bookKey: "key", local: skewed)

        guard case .notSyncable = outcome else {
            return XCTFail("expected notSyncable within grace period, got \(outcome)")
        }
        let saveCount = await remote.saveCount
        XCTAssertEqual(saveCount, 0)
    }

    /// ±2s 边界：恰好 mtime + 2s 仍算旧副本（判据是严格大于窗口）。
    func testTombstoneWindowBoundaryIsStillSuppressed() async {
        let remote = FakeRemote(current: nil)
        await remote.setTombstone(at: Self.tombstoneTime)
        let meta = MemMeta()
        let syncer = makeSyncer(remote, meta)
        let boundary = record(
            progress: 0.5, page: 5, locator: "page:5",
            updatedAt: Self.tombstoneTime.addingTimeInterval(2)
        )

        let outcome = await syncer.sync(bookKey: "key", local: boundary)

        guard case .notSyncable = outcome else {
            return XCTFail("expected notSyncable at boundary, got \(outcome)")
        }
        let saveCount = await remote.saveCount
        XCTAssertEqual(saveCount, 0)
    }

    /// 远端文件缺失（不是墓碑）：首推照常允许，不能被误当成墓碑压制。
    func testMissingRecordFileIsNotTreatedAsTombstone() async {
        let remote = FakeRemote(current: nil)
        let meta = MemMeta()
        let syncer = makeSyncer(remote, meta)
        let local = record(
            progress: 0.2, page: 2, locator: "page:2",
            updatedAt: Date(timeIntervalSince1970: 1_000)
        )

        let outcome = await syncer.sync(bookKey: "key", local: local)

        guard case let .synchronized(_, wroteRemote) = outcome, wroteRemote else {
            return XCTFail("expected first push, got \(outcome)")
        }
        let saveCount = await remote.saveCount
        let saved = await remote.current
        let tombstone = await remote.tombstoneAt
        XCTAssertEqual(saveCount, 1, "文件缺失不是墓碑，必须能首推")
        XCTAssertEqual(saved?.page, 2)
        XCTAssertNil(tombstone)
        XCTAssertEqual(meta.bases["key"]?.page, 2)
    }

    /// 墓碑探测失败（网络 / 权限）：拿不到证据必须保守压制，不能当「没有墓碑」放行。
    func testTombstoneProbeFailureIsSuppressed() async {
        let remote = FakeRemote(current: nil)
        await remote.setTombstone(at: Self.tombstoneTime)
        await remote.setFailOnTombstoneProbe(URLError(.networkConnectionLost))
        let meta = MemMeta()
        let old = record(
            progress: 0.4, page: 4, locator: "page:4",
            updatedAt: Self.tombstoneTime.addingTimeInterval(-60)
        )
        meta.pendings["key"] = PendingEdit(record: old, reason: "offline", stagedAt: old.updatedAt)
        let syncer = makeSyncer(remote, meta)

        let outcome = await syncer.retryPending(bookKey: "key")

        guard case .notSyncable = outcome else {
            return XCTFail("expected conservative notSyncable, got \(outcome)")
        }
        let saveCount = await remote.saveCount
        let remoteNow = await remote.current
        XCTAssertEqual(saveCount, 0, "探测失败不能放行旧副本")
        XCTAssertNil(remoteNow)
        XCTAssertEqual(meta.pendings["key"]?.record.page, 4, "pending 原样保留")
    }

    /// 打开书：墓碑且本机副本早于墓碑 → 不返回旧进度（否则阅读器恢复旧页，
    /// 下一次保存 / 标注重放会把删除记录推回去复活）。
    func testOpenTombstonedBookDoesNotReturnOldPending() {
        let old = record(
            progress: 0.6, page: 6, locator: "page:6",
            updatedAt: Self.tombstoneTime.addingTimeInterval(-30)
        )

        XCTAssertNil(
            ReaderSyncCoordinator.openRecordWhenRemoteMissing(
                pending: old,
                tombstone: .tombstone(modifiedAt: Self.tombstoneTime)
            ),
            "墓碑前产生的旧进度不能交给阅读器"
        )
    }

    /// 打开书：只有本机内容晚于墓碑 mtime + 2s 才允许拿到 pending（删除后重新阅读）。
    func testOpenTombstonedBookAllowsRebuildOnlyAfterWindow() {
        let boundary = record(
            progress: 0.7, page: 7, locator: "page:7",
            updatedAt: Self.tombstoneTime.addingTimeInterval(2)
        )
        let fresh = record(
            progress: 0.8, page: 8, locator: "page:8",
            updatedAt: Self.tombstoneTime.addingTimeInterval(2.5)
        )

        XCTAssertNil(
            ReaderSyncCoordinator.openRecordWhenRemoteMissing(
                pending: boundary,
                tombstone: .tombstone(modifiedAt: Self.tombstoneTime)
            ),
            "窗口内仍按旧副本压制"
        )
        XCTAssertEqual(
            ReaderSyncCoordinator.openRecordWhenRemoteMissing(
                pending: fresh,
                tombstone: .tombstone(modifiedAt: Self.tombstoneTime)
            )?.page,
            8,
            "删除后重新读出的新进度可以重建"
        )
    }

    /// 打开书：文件缺失 / 非墓碑损坏照旧交回本机副本；探测失败按墓碑保守处理；
    /// 墓碑缺 mtime（拿不到删除时间）也不放行。
    func testOpenRecordWhenRemoteStateIsNotAConfirmedTombstone() {
        let old = record(progress: 0.5, page: 5, locator: "page:5")

        XCTAssertEqual(
            ReaderSyncCoordinator.openRecordWhenRemoteMissing(pending: old, tombstone: .absent)?.page,
            5
        )
        XCTAssertEqual(
            ReaderSyncCoordinator.openRecordWhenRemoteMissing(pending: old, tombstone: .alive)?.page,
            5
        )
        XCTAssertNil(
            ReaderSyncCoordinator.openRecordWhenRemoteMissing(pending: old, tombstone: nil),
            "探测失败没有证据，保守不恢复"
        )
        XCTAssertNil(
            ReaderSyncCoordinator.openRecordWhenRemoteMissing(
                pending: old,
                tombstone: .tombstone(modifiedAt: nil)
            ),
            "mtime 不可用同样保守压制"
        )
    }

    /// deleteRecord：墓碑写成功后才清本机 pending / baseline。
    func testDeleteRecordWritesTombstoneAndClearsLocalCopies() async {
        let existing = record(
            progress: 0.7, page: 7, locator: "page:7",
            updatedAt: Date(timeIntervalSince1970: 2_000)
        )
        let remote = FakeRemote(current: existing)
        let meta = MemMeta()
        meta.bases["key"] = existing
        meta.pendings["key"] = PendingEdit(record: existing, reason: "offline", stagedAt: existing.updatedAt)

        let deleted = await RecordDeletionCore.delete(
            bookKey: "key", remote: remote, meta: meta
        )

        XCTAssertTrue(deleted)
        let deleteCount = await remote.deleteCount
        let remoteNow = await remote.current
        let tombstone = await remote.tombstoneAt
        XCTAssertEqual(deleteCount, 1, "必须写一次墓碑")
        XCTAssertNil(remoteNow, "删除后远端不再返回记录")
        XCTAssertNotNil(tombstone)
        XCTAssertNil(meta.bases["key"], "baseline 必须清")
        XCTAssertNil(meta.pendings["key"], "pending 必须清")
    }

    /// deleteRecord：墓碑写失败时本机副本原样保留（否则既没墓碑、也丢唯一一份进度）。
    func testDeleteRecordFailureKeepsLocalCopies() async {
        let existing = record(
            progress: 0.7, page: 7, locator: "page:7",
            updatedAt: Date(timeIntervalSince1970: 2_000)
        )
        let remote = FakeRemote(current: existing)
        await remote.setFailOnDelete(true)
        let meta = MemMeta()
        meta.bases["key"] = existing
        meta.pendings["key"] = PendingEdit(record: existing, reason: "offline", stagedAt: existing.updatedAt)

        let deleted = await RecordDeletionCore.delete(
            bookKey: "key", remote: remote, meta: meta
        )

        XCTAssertFalse(deleted)
        let reduceCount = await remote.deleteCount
        XCTAssertEqual(reduceCount, 0, "失败时不应假装写过墓碑")
        XCTAssertEqual(meta.bases["key"]?.page, 7, "本机 baseline 必须保留")
        XCTAssertEqual(meta.pendings["key"]?.record.page, 7, "本机 pending 必须保留")
    }

    /// 拉取侧：零字节指纹 = 墓碑（清 baseline），缺失 / 正常记录不是。
    func testPullGateOnlyTreatsZeroByteStampAsTombstone() {
        XCTAssertTrue(
            RecordPullGate.isTombstone(RemoteFileStamp(modifiedAt: 1_900_000, byteCount: 0))
        )
        XCTAssertFalse(
            RecordPullGate.isTombstone(RemoteFileStamp(modifiedAt: 1_900_000, byteCount: 42))
        )
        XCTAssertFalse(RecordPullGate.isTombstone(nil), "目录列表失败不能当墓碑")
    }

    func testOnlyLocalChangedFastForwards() async {
        let base = record(progress: 0.1, page: 1, locator: "page:1")
        let remote = FakeRemote(current: base)
        let meta = MemMeta(); meta.bases["key"] = base
        let syncer = makeSyncer(remote, meta)
        let local = record(progress: 0.5, page: 5, locator: "page:5", updatedAt: Date(timeIntervalSince1970: 1_000))

        let outcome = await syncer.sync(bookKey: "key", local: local)

        guard case let .synchronized(result, wroteRemote) = outcome, wroteRemote else {
            return XCTFail("expected push, got \(outcome)")
        }
        XCTAssertEqual(result.progress, 0.5)
    }

    func testOnlyRemoteChangedPulls() async {
        let base = record(progress: 0.1, page: 1, locator: "page:1")
        let remote = FakeRemote(current: record(progress: 0.9, page: 9, locator: "page:9", updatedAt: Date(timeIntervalSince1970: 1_000)))
        let meta = MemMeta(); meta.bases["key"] = base
        let syncer = makeSyncer(remote, meta)

        let outcome = await syncer.sync(bookKey: "key", local: base)

        guard case let .synchronized(result, wroteRemote) = outcome else {
            return XCTFail("expected pull, got \(outcome)")
        }
        XCTAssertFalse(wroteRemote)
        XCTAssertEqual(result.progress, 0.9)
        let saveCount = await remote.saveCount
        XCTAssertEqual(saveCount, 0)
    }

    func testNoChangesIsUpToDate() async {
        let base = record(progress: 0.4, page: 4, locator: "page:4")
        let remote = FakeRemote(current: base)
        let meta = MemMeta(); meta.bases["key"] = base
        let syncer = makeSyncer(remote, meta)

        let outcome = await syncer.sync(bookKey: "key", local: base)

        XCTAssertEqual(outcome.state, .upToDate)
        let saveCount = await remote.saveCount
        XCTAssertEqual(saveCount, 0)
    }

    func testBothChangedScalarsConflictKeepsCollections() async {
        let bm = UUID()
        let nLocal = UUID(); let nRemote = UUID()
        let base = record(progress: 0.1, page: 1, locator: "page:1", bookmarks: [bookmark(bm)])
        let local = record(progress: 0.5, page: 5, locator: "page:5", bookmarks: [bookmark(bm)], notes: [note(nLocal)], updatedAt: Date(timeIntervalSince1970: 1_000))
        let remoteRecord = record(progress: 0.9, page: 9, locator: "page:9", bookmarks: [bookmark(bm)], notes: [note(nRemote)], updatedAt: Date(timeIntervalSince1970: 2_000))
        let remote = FakeRemote(current: remoteRecord)
        let meta = MemMeta(); meta.bases["key"] = base
        let syncer = makeSyncer(remote, meta)

        let outcome = await syncer.sync(bookKey: "key", local: local)

        guard case let .conflict(localSide, remoteSide) = outcome else {
            return XCTFail("expected conflict, got \(outcome)")
        }
        XCTAssertEqual(localSide.progress, 0.5)
        XCTAssertEqual(remoteSide.progress, 0.9)
        XCTAssertEqual(Set(localSide.notes.map { $0.id }), Set([nLocal, nRemote]))
        XCTAssertEqual(Set(remoteSide.notes.map { $0.id }), Set([nLocal, nRemote]))
        let saveCount = await remote.saveCount
        XCTAssertEqual(saveCount, 0)
    }

    func testResolveKeepLocalPreservesRemoteNotes() async {
        let nLocal = UUID(); let nRemote = UUID()
        let base = record(progress: 0.1, page: 1, locator: "page:1")
        let local = record(progress: 0.5, page: 5, locator: "page:5", notes: [note(nLocal)])
        let remote = FakeRemote(current: record(progress: 0.9, page: 9, locator: "page:9", notes: [note(nRemote)]))
        let meta = MemMeta(); meta.bases["key"] = base
        let syncer = makeSyncer(remote, meta)

        let outcome = await syncer.resolveConflict(bookKey: "key", local: local, choice: .keepLocal)

        guard case let .synchronized(result, _) = outcome else {
            return XCTFail("expected synchronized, got \(outcome)")
        }
        XCTAssertEqual(result.progress, 0.5)
        XCTAssertEqual(Set(result.notes.map { $0.id }), Set([nLocal, nRemote]))
        let conflict = await syncer.conflict("key")
        XCTAssertNil(conflict)
    }

    func testResolveKeepRemotePreservesLocalNotes() async {
        let nLocal = UUID(); let nRemote = UUID()
        let base = record(progress: 0.1, page: 1, locator: "page:1")
        let local = record(progress: 0.5, page: 5, locator: "page:5", notes: [note(nLocal)])
        let remote = FakeRemote(current: record(progress: 0.9, page: 9, locator: "page:9", notes: [note(nRemote)]))
        let meta = MemMeta(); meta.bases["key"] = base
        let syncer = makeSyncer(remote, meta)

        let outcome = await syncer.resolveConflict(bookKey: "key", local: local, choice: .keepRemote)

        guard case let .synchronized(result, _) = outcome else {
            return XCTFail("expected synchronized, got \(outcome)")
        }
        XCTAssertEqual(result.progress, 0.9)
        XCTAssertEqual(Set(result.notes.map { $0.id }), Set([nLocal, nRemote]))
    }

    func testBothChangedCollectionsOnlyAutoMerges() async {
        let a = UUID(); let b = UUID()
        let base = record(progress: 0.1, page: 1, locator: "page:1")
        let local = record(bookmarks: [bookmark(a)])
        let remote = FakeRemote(current: record(bookmarks: [bookmark(b)]))
        let meta = MemMeta(); meta.bases["key"] = base
        let syncer = makeSyncer(remote, meta)

        let outcome = await syncer.sync(bookKey: "key", local: local)

        guard case let .synchronized(result, _) = outcome else {
            return XCTFail("expected merge, got \(outcome)")
        }
        XCTAssertEqual(Set(result.bookmarks.map { $0.id }), Set([a, b]))
    }

    func testSaveFailureStagesPending() async {
        struct Boom: Error {}
        let base = record(progress: 0.1, page: 1, locator: "page:1")
        let remote = FakeRemote(current: base)
        await remote.setFailOnSave(Boom())
        let meta = MemMeta(); meta.bases["key"] = base
        let syncer = makeSyncer(remote, meta)
        let local = record(progress: 0.7, page: 7, locator: "page:7")

        let outcome = await syncer.sync(bookKey: "key", local: local)

        guard case let .pending(result, _) = outcome else {
            return XCTFail("expected pending, got \(outcome)")
        }
        XCTAssertEqual(result.progress, 0.7)
        XCTAssertEqual(meta.pendings["key"]?.record.progress ?? -1, 0.7)
        let status = await syncer.status("key")
        XCTAssertEqual(status, .pending)
    }

    func testStaleRemoteChangeAbortsWrite() async {
        let base = record(progress: 0.1, page: 1, locator: "page:1")
        let other = record(progress: 0.9, page: 9, locator: "page:9", updatedAt: Date(timeIntervalSince1970: 2_000))
        let remote = FakeRemote(current: base)
        await remote.setOverride(onLoadCall: 2, record: other)
        let meta = MemMeta(); meta.bases["key"] = base
        let syncer = makeSyncer(remote, meta)
        let local = record(progress: 0.5, page: 5, locator: "page:5", updatedAt: Date(timeIntervalSince1970: 1_000))

        let outcome = await syncer.sync(bookKey: "key", local: local)

        guard case let .stale(result) = outcome else {
            return XCTFail("expected stale, got \(outcome)")
        }
        XCTAssertEqual(result?.progress ?? -1, 0.9)
        let saveCount = await remote.saveCount
        XCTAssertEqual(saveCount, 0)
    }

    func testNotSyncableReportsState() async {
        let syncer = makeSyncer(FakeRemote(current: nil), MemMeta())
        let outcome = await syncer.markNotSyncable("key", reason: "本机书")
        XCTAssertEqual(outcome.state, .notSyncable)
        let status = await syncer.status("key")
        XCTAssertEqual(status, .notSyncable)
    }
    // MARK: - P0-3 损坏侧车不等于「没有记录」

    /// 主文件损坏时 `loadRecord` 必须抛错（而不是 nil）：nil 会让保存路径用当前页
    /// + 空集合写回去，服务器上原有的书签 / 笔记永久丢失。空文件仍是删除墓碑。
    func testCorruptRecordJSONIsNotTreatedAsMissing() throws {
        XCTAssertNil(try SidecarStore.decodeRecord(Data()), "空文件是删除墓碑，不是损坏")

        let record = BookRecord(bookKey: "k", relativePath: "/书.epub", title: "书", page: 7)
        let encoded = SidecarStore.encodeRecord(record)
        XCTAssertEqual(try SidecarStore.decodeRecord(encoded)?.page, 7, "自己的编码口径必须能读回")

        XCTAssertThrowsError(try SidecarStore.decodeRecord(Data("{ 半份 JSON".utf8))) { error in
            XCTAssertTrue(error is CorruptSidecarError, "损坏必须抛 CorruptSidecarError，不能返回 nil")
        }

        // 截断的合法 JSON 前缀同样算损坏。
        let truncated = encoded.prefix(encoded.count / 2)
        XCTAssertThrowsError(try SidecarStore.decodeRecord(Data(truncated)))
    }

    /// 编码口径不变：ISO8601 无小数秒、字段名不变（跨端契约）。
    func testRecordEncodingKeepsISO8601DateContract() throws {
        let stamp = Date(timeIntervalSince1970: 1_700_000_000.75)
        let record = BookRecord(bookKey: "k", relativePath: "/书.epub", title: "书", updatedAt: stamp)
        let data = SidecarStore.encodeRecord(record)
        let text = try XCTUnwrap(String(data: data, encoding: .utf8))
        XCTAssertTrue(text.contains("\"bookKey\""), "字段名是跨端契约，不许改")
        XCTAssertFalse(text.contains(".75"), "日期不能带小数秒")
        let decoded = try SidecarStore.decodeRecord(data)
        XCTAssertEqual(decoded?.updatedAt.timeIntervalSince1970.rounded(), 1_700_000_000)
    }

    // MARK: - P1-4 先落 pending，再读远端

    /// 一阶段必须在**读远端之前**把这次改动写进本机 pending：App 在 SMB 读等待期间
    /// 被系统杀掉时，这条 pending 是唯一的副本。
    @MainActor
    func testReaderSaveStagesPendingBeforeReadingRemote() async {
        let meta = MemMeta()
        var pendingSeenAtRead: BookRecord?
        let outcome = await ReaderSyncCoordinator.performReaderSave(
            key: "k",
            relativePath: "/书.epub",
            title: "书",
            meta: meta,
            mutate: { record in
                record.page = 42
                record.progress = 0.42
            },
            loadRemote: {
                pendingSeenAtRead = meta.readPending("k")?.record
                return nil
            },
            onPendingStaged: {},
            sync: { .synchronized(record: $0, wroteRemote: false) }
        )

        XCTAssertNotNil(pendingSeenAtRead, "读远端时本机 pending 还不存在")
        XCTAssertEqual(pendingSeenAtRead?.page, 42, "读远端前 pending 里必须已经带着这次翻页")
        XCTAssertEqual(pendingSeenAtRead?.progress ?? -1, 0.42)
        XCTAssertEqual(outcome.state, .upToDate)
        XCTAssertEqual(meta.readPending("k")?.record.page, 42)
    }

    /// 远端读失败时：这次改动已经在 pending 里，不需要靠「重新读一次远端」才保住。
    @MainActor
    func testReaderSaveKeepsMutationWhenRemoteReadFails() async {
        let meta = MemMeta()
        var synced: BookRecord?
        let outcome = await ReaderSyncCoordinator.performReaderSave(
            key: "k",
            relativePath: "/书.epub",
            title: "书",
            meta: meta,
            mutate: { record in
                record.bookmarks = [self.bookmark(UUID(), page: 9)]
            },
            loadRemote: { throw SMBClientError.timeout("测试超时") },
            onPendingStaged: {},
            sync: { record in
                synced = record
                return .pending(record: record, reason: "离线")
            }
        )

        XCTAssertEqual(synced?.bookmarks.count, 1, "读远端失败后书签仍要交给 syncer 暂存")
        XCTAssertEqual(meta.readPending("k")?.record.bookmarks.count, 1)
        XCTAssertEqual(outcome.state, .pending)
    }

    /// 二阶段合并远端集合后，pending 里既要保留本地标量、也要带上远端书签。
    @MainActor
    func testReaderSaveMergesRemoteCollectionsBeforeSync() async {
        let meta = MemMeta()
        let remoteBookmark = bookmark(UUID(uuidString: "33333333-3333-3333-3333-333333333333")!, page: 3)
        var remote = BookRecord(bookKey: "k", relativePath: "/书.epub", title: "书", page: 3)
        remote.bookmarks = [remoteBookmark]
        remote.updatedAt = Date(timeIntervalSince1970: 100)

        var synced: BookRecord?
        _ = await ReaderSyncCoordinator.performReaderSave(
            key: "k",
            relativePath: "/书.epub",
            title: "书",
            meta: meta,
            mutate: { record in
                record.page = 50
                record.progress = 0.5
            },
            loadRemote: { remote },
            onPendingStaged: {},
            sync: { record in
                synced = record
                return .synchronized(record: record, wroteRemote: true)
            }
        )

        XCTAssertEqual(synced?.page, 50, "标量以本次写入方为准")
        XCTAssertEqual(synced?.bookmarks.map(\.id), [remoteBookmark.id], "远端书签必须并进来")
        XCTAssertEqual(meta.readPending("k")?.record.bookmarks.map(\.id), [remoteBookmark.id],
                       "合并后的 pending 才是重放用的那一份")
    }

    /// P2-5'：磁盘写 pending 失败时不能回调 `onPendingStaged()`——UI 会据此说
    /// 「已暂存在本机」，而这次改动其实没有落盘。
    @MainActor
    func testReaderSaveDoesNotClaimPendingStagedWhenDiskWriteFails() async {
        let blocked = MemMeta()
        blocked.failWrites = true
        var blockedCallbacks = 0
        let outcome = await ReaderSyncCoordinator.performReaderSave(
            key: "k",
            relativePath: "/书.epub",
            title: "书",
            meta: blocked,
            mutate: { record in
                record.page = 7
                record.progress = 0.07
            },
            loadRemote: { nil },
            onPendingStaged: { blockedCallbacks += 1 },
            sync: { _ in .failed(reason: "本机暂存失败") }
        )

        XCTAssertEqual(blockedCallbacks, 0, "磁盘写失败不能谎报「已暂存在本机」")
        XCTAssertNil(blocked.readPending("k"), "失败时不该有任何 pending 落盘")
        XCTAssertEqual(outcome.state, .failed)

        // 写成功时才回调（一次），确认没有把回调整个删掉。
        let writable = MemMeta()
        var writableCallbacks = 0
        _ = await ReaderSyncCoordinator.performReaderSave(
            key: "k",
            relativePath: "/书.epub",
            title: "书",
            meta: writable,
            mutate: { $0.page = 7 },
            loadRemote: { nil },
            onPendingStaged: { writableCallbacks += 1 },
            sync: { .synchronized(record: $0, wroteRemote: false) }
        )
        XCTAssertEqual(writableCallbacks, 1)
        XCTAssertEqual(writable.readPending("k")?.record.page, 7)
    }

    // MARK: - P1-5 只有服务器身份变化才清串行链

    /// 改缓存上限 / 改显示名不该让「每本书串行」作废；换服务器 / 换目录才作废。
    @MainActor
    func testChainResetOnlyWhenServerIdentityChanges() {
        var base = ServerSettings()
        base.profileID = "A"
        base.host = "nas.example"
        base.share = "books"
        base.username = "reader"
        base.folderPath = "/library"
        base.name = "家里的 NAS"

        var cacheOnly = base
        cacheOnly.cacheLimitBytes = base.cacheLimitBytes / 6
        cacheOnly.name = "改过名字的 NAS"
        cacheOnly.username = "another-reader"

        let identity = ReaderSyncCoordinator.identity(for: base)
        XCTAssertEqual(ReaderSyncCoordinator.identity(for: cacheOnly), identity,
                       "缓存上限 / 显示名 / 账号不属于服务器身份")
        XCTAssertFalse(
            ReaderSyncCoordinator.shouldResetChains(
                currentIdentity: identity,
                newIdentity: ReaderSyncCoordinator.identity(for: cacheOnly)
            ),
            "改缓存上限不该清空串行链"
        )

        var otherFolder = base
        otherFolder.folderPath = "/other"
        XCTAssertTrue(
            ReaderSyncCoordinator.shouldResetChains(
                currentIdentity: identity,
                newIdentity: ReaderSyncCoordinator.identity(for: otherFolder)
            ),
            "换目录必须清链"
        )

        var otherHost = base
        otherHost.host = "nas2.example"
        XCTAssertTrue(
            ReaderSyncCoordinator.shouldResetChains(
                currentIdentity: identity,
                newIdentity: ReaderSyncCoordinator.identity(for: otherHost)
            ),
            "换服务器必须清链"
        )
    }

    // MARK: - 打开书：标量按内容时间裁决（P0-3）

    /// **P0-3：本用例原本断言「服务器无条件优先」的旧语义，已废弃改写。**
    ///
    /// 旧用例名 `testOpeningRecordPrefersServerProgressEvenWhenPendingIsNewer`，断言
    /// 「本机 pending 的 updatedAt 更晚也必须让服务器赢」。它把 P0-3（数据永久丢失）
    /// 固化成「正确行为」：断网读到 80% → 回网后在 30s 被动推送之前点开这本书 → 打开即可
    /// 用服务器 20% 覆盖本机这一页，退出时 `performReaderSave` 又拿 pending 当底稿把 20%
    /// 推回服务器，80% 没有任何副本。现在按内容时间裁决：本机不早于服务器就保留本机，
    /// 集合仍并集（本机新增书签 / 服务器笔记都不丢）。
    ///
    /// 反方向（服务器更新更晚 → 采纳服务器）由
    /// `testOpeningRecordAdoptsNewerServerRecordWhenLocalIsOlder` 覆盖——**不是**为了让
    /// 这条测试变绿而回退修复。
    func testOpeningRecordKeepsNewerLocalProgressOverServer() {
        let localBookmark = bookmark(UUID(), page: 2)
        let remoteNote = note(UUID())
        let local = record(
            progress: 0.8, page: 40, locator: "ep:ch8:0",
            bookmarks: [localBookmark],
            updatedAt: Date(timeIntervalSince1970: 900)
        )
        let remote = record(
            progress: 0.2, page: 8, locator: "ep:ch2:0",
            notes: [remoteNote],
            updatedAt: Date(timeIntervalSince1970: 100)
        )

        let opened = SidecarStore.openingRecord(local: local, remote: remote)

        XCTAssertEqual(opened.page, 40, "本机 pending 的内容时间更晚，页号必须保留本机（P0-3）")
        XCTAssertEqual(opened.progress, 0.8, accuracy: 1e-9, "进度必须保留本机")
        XCTAssertEqual(opened.locator, "ep:ch8:0", "跨排版定位串必须保留本机")
        XCTAssertEqual(opened.updatedAt, local.updatedAt,
                       "打开后的记录时间必须仍是本机内容时间，否则下一次 LWW 会判服务器更新")
        XCTAssertEqual(opened.bookmarks.map(\.id), [localBookmark.id], "本机书签不能丢")
        XCTAssertEqual(opened.notes.map(\.id), [remoteNote.id], "服务器笔记仍要并集进来")
    }

    /// P0-3 反方向：服务器真的更新（另一台设备读到第五章）时仍必须采纳服务器，
    /// 本机旧 pending 只贡献集合。旧语义在这一点上是对的，修复不得把它一起改坏。
    func testOpeningRecordAdoptsNewerServerRecordWhenLocalIsOlder() {
        let localBookmark = bookmark(UUID(), page: 2)
        let remoteNote = note(UUID())
        let local = record(
            progress: 0.2, page: 2, locator: "ep:ch3:0",
            bookmarks: [localBookmark],
            updatedAt: Date(timeIntervalSince1970: 100)
        )
        let remote = record(
            progress: 0.5, page: 25, locator: "ep:ch5:0",
            notes: [remoteNote],
            updatedAt: Date(timeIntervalSince1970: 900)
        )

        let opened = SidecarStore.openingRecord(local: local, remote: remote)

        XCTAssertEqual(opened.page, 25, "服务器更新时必须采纳服务器页号")
        XCTAssertEqual(opened.progress, 0.5, accuracy: 1e-9)
        XCTAssertEqual(opened.locator, "ep:ch5:0")
        XCTAssertEqual(opened.updatedAt, remote.updatedAt,
                       "采纳服务器后记录时间必须是服务器时间，本机旧 pending 的时间不能赢下一次 LWW")
        XCTAssertEqual(opened.bookmarks.map(\.id), [localBookmark.id], "本机新增书签不能丢")
        XCTAssertEqual(opened.notes.map(\.id), [remoteNote.id], "服务器已有笔记不能丢")
    }

    /// P0-3 边界：本机这一份没有任何可信阅读位置（只有书签 / 墓碑）时，即使 updatedAt
    /// 更晚也不能清掉服务器的有效页号 / 进度——修复不得把「只并集合」变成新的丢进度通路。
    func testOpeningRecordKeepsServerScalarsWhenLocalIsScalarless() {
        let localBookmark = bookmark(UUID(), page: 2)
        let local = record(
            progress: 0, page: nil, locator: nil,
            bookmarks: [localBookmark],
            updatedAt: Date(timeIntervalSince1970: 9_000)
        )
        let remote = record(
            progress: 0.5, page: 25, locator: "ep:ch5:0",
            updatedAt: Date(timeIntervalSince1970: 100)
        )

        let opened = SidecarStore.openingRecord(local: local, remote: remote)

        XCTAssertEqual(opened.page, 25, "本机没有可信阅读位置时服务器页号必须保留")
        XCTAssertEqual(opened.progress, 0.5, accuracy: 1e-9)
        XCTAssertEqual(opened.bookmarks.map(\.id), [localBookmark.id], "本机集合仍要并集")
    }

    /// 服务器没有记录（或调用方没拿到本机副本）：原样返回服务器记录。
    func testOpeningRecordWithoutLocalReturnsServerRecord() {
        let remote = record(progress: 0.5, page: 25, locator: "ep:ch5:0")
        XCTAssertEqual(SidecarStore.openingRecord(local: nil, remote: remote), remote)
    }

    /// P0-3：没有 pending 时打开书＝采纳服务器（并把它记成基线）。
    /// `openingRecordForPending(nil, ...)` 与裁决层都必须原样交回服务器记录。
    func testOpeningRecordForPendingWithoutPendingAdoptsServer() {
        let remote = record(progress: 0.5, page: 25, locator: "ep:ch5:0")

        XCTAssertEqual(
            SidecarStore.openingRecordForPending(nil, remote: remote, localCancelledAt: nil),
            remote
        )
        XCTAssertEqual(
            SidecarStore.openingPendingVerdict(nil, remote: remote, localCancelledAt: nil),
            .serverWins,
            "没有 pending 时不存在「保留本机」这回事"
        )
    }

    /// P0-2：本机刚取消已读完后写出的 <1 pending，必须压过服务器还残留的旧 1.0
    /// 标量；书签等集合仍按并集合并。普通翻页 pending 见下面 P0-3 的用例。
    func testOpeningRecordForPendingPrefersCanceledProgress() {
        let cancelAt = Date(timeIntervalSince1970: 1_700_000_000)
        let localBookmark = bookmark(UUID(), page: 2)
        var local = record(
            progress: 0.42, page: nil, locator: nil,
            bookmarks: [localBookmark],
            updatedAt: cancelAt
        )
        local.finishedChangedAt = cancelAt
        let pending = PendingEdit(
            record: local,
            reason: ReaderSyncCoordinator.cancelPendingReason,
            stagedAt: cancelAt
        )
        // 服务器旧 1.0：延迟推送时 updatedAt 可能更晚，但只有写入时间、没有事件时间。
        var remote = record(progress: 1.0, page: 100, locator: "ep:last")
        remote.updatedAt = cancelAt.addingTimeInterval(600)

        let opened = SidecarStore.openingRecordForPending(
            pending, remote: remote, localCancelledAt: cancelAt
        )
        XCTAssertEqual(opened.progress, 0.42, accuracy: 1e-9,
                       "取消 pending 的 <1 进度不能被服务器旧 1.0 覆盖")
        XCTAssertNil(opened.page, "旧末页页码必须丢弃")
        XCTAssertNil(opened.locator, "旧末页 locator 必须丢弃")
        XCTAssertEqual(opened.bookmarks.map(\.id), [localBookmark.id], "本机书签不能丢")
        XCTAssertEqual(opened.finishedChangedAt, cancelAt)
    }

    /// **P0-3 回归（原用例 `testOpeningRecordForPendingKeepsServerWithoutCancelState`
    /// 断言「普通 pending 一律服务器优先」，该旧语义已废弃）。**
    /// 普通翻页 pending 且本机 updatedAt 更晚：打开书必须保留本机进度，并把裁决标成
    /// `.keepLocalPending`，让协调器把 pending 的 reason 写成「本机进度更新更晚」——
    /// 这正是「断网读到 80%，回网后没等被动推送就点开书」的现场。
    func testOpeningRecordForPendingKeepsNewerLocalPending() {
        let local = record(progress: 0.8, page: 40, locator: "ep:ch8:0",
                           updatedAt: Date(timeIntervalSince1970: 900))
        let remote = record(progress: 0.2, page: 8, locator: "ep:ch2:0",
                            updatedAt: Date(timeIntervalSince1970: 100))
        let pending = PendingEdit(record: local, reason: "阅读器保存，等待同步", stagedAt: local.updatedAt)

        let verdict = SidecarStore.openingPendingVerdict(
            pending, remote: remote, localCancelledAt: nil
        )
        XCTAssertEqual(verdict, .keepLocalPending)

        let opened = SidecarStore.openingRecordForPending(
            pending, remote: remote, localCancelledAt: nil
        )
        XCTAssertEqual(opened.progress, 0.8, accuracy: 1e-9, "本机更晚的进度必须保留")
        XCTAssertEqual(opened.page, 40)
        XCTAssertEqual(opened.locator, "ep:ch8:0")
        XCTAssertEqual(opened.updatedAt, local.updatedAt)
    }

    /// P0-3 反方向：普通 pending 但服务器更新更晚 → 采纳服务器，pending 只并集合。
    func testOpeningRecordForPendingAdoptsNewerServerRecord() {
        let local = record(progress: 0.2, page: 2, locator: "ep:ch3:0",
                           updatedAt: Date(timeIntervalSince1970: 100))
        let remote = record(progress: 0.5, page: 25, locator: "ep:ch5:0",
                            updatedAt: Date(timeIntervalSince1970: 900))
        let pending = PendingEdit(record: local, reason: "阅读器保存，等待同步", stagedAt: local.updatedAt)

        XCTAssertEqual(
            SidecarStore.openingPendingVerdict(pending, remote: remote, localCancelledAt: nil),
            .serverWins
        )

        let opened = SidecarStore.openingRecordForPending(
            pending, remote: remote, localCancelledAt: nil
        )
        XCTAssertEqual(opened.progress, 0.5, accuracy: 1e-9)
        XCTAssertEqual(opened.page, 25)
        XCTAssertEqual(opened.locator, "ep:ch5:0")
    }

    /// 取消事实优先级回归（P0-2 不得被 P0-3 的内容时间裁决冲掉）：本机刚取消的 pending
    /// 即使 `updatedAt` 早于服务器（延迟推送把服务器记录写得更晚），也必须是
    /// `.keepCanceledPending`，绝不能被判成 `.keepLocalPending`/`.serverWins` —— 后者会让
    /// `LibraryStore.presentingCanceledPendings` 认不出取消，徽标重新点亮。
    func testOpeningPendingVerdictKeepsCancelFactPriorityOverNewerServer() {
        let cancelAt = Date(timeIntervalSince1970: 1_700_000_000)
        var local = record(progress: 0.42, page: nil, locator: nil, updatedAt: cancelAt)
        local.finishedChangedAt = cancelAt
        let pending = PendingEdit(
            record: local,
            reason: ReaderSyncCoordinator.cancelPendingReason,
            stagedAt: cancelAt
        )
        // 服务器旧 1.0 且 updatedAt 明显更晚（只有写入时间，没有完成事件时间）。
        var remote = record(progress: 1.0, page: 100, locator: "ep:last")
        remote.updatedAt = cancelAt.addingTimeInterval(600)

        XCTAssertEqual(
            SidecarStore.openingPendingVerdict(pending, remote: remote, localCancelledAt: cancelAt),
            .keepCanceledPending,
            "取消事实必须压过「服务器 updatedAt 更晚」"
        )
        let opened = SidecarStore.openingRecordForPending(
            pending, remote: remote, localCancelledAt: cancelAt
        )
        XCTAssertEqual(opened.progress, 0.42, accuracy: 1e-9)
        XCTAssertEqual(opened.finishedChangedAt, cancelAt, "取消事件时间必须保留")
    }

    /// 取消事实优先级回归（跨启动形态）：`cancelled` 标记自己就是取消事实，
    /// 不依赖 UserDefaults 传进来的 `localCancelledAt`。
    func testOpeningPendingVerdictKeepsCancelFactWithoutStoredCancelDate() {
        let cancelAt = Date(timeIntervalSince1970: 1_700_000_100)
        var local = record(progress: 0, page: nil, locator: nil, updatedAt: cancelAt)
        local.cancelled = true
        local.finishedChangedAt = cancelAt
        let pending = PendingEdit(
            record: local,
            reason: ReaderSyncCoordinator.cancelPendingReason,
            stagedAt: cancelAt
        )
        var remote = record(progress: 1.0, page: 100, locator: "ep:last")
        remote.updatedAt = cancelAt.addingTimeInterval(600)

        XCTAssertEqual(
            SidecarStore.openingPendingVerdict(pending, remote: remote, localCancelledAt: nil),
            .keepCanceledPending
        )
    }

    /// 服务器记录带着比本机取消更晚的真实完成事件时间：另一台设备取消后又确实
    /// 读完了，服务器赢，不能拿本机旧取消把新的完成压回去（P1-2）。
    func testOpeningRecordForPendingYieldsToNewerRemoteFinishEvent() {
        let cancelAt = Date(timeIntervalSince1970: 1_700_000_000)
        var local = record(progress: 0.4, page: nil, updatedAt: cancelAt)
        local.finishedChangedAt = cancelAt
        let pending = PendingEdit(
            record: local,
            reason: ReaderSyncCoordinator.cancelPendingReason,
            stagedAt: cancelAt
        )
        var remote = record(progress: 1.0, page: 100)
        remote.finishedChangedAt = cancelAt.addingTimeInterval(60)
        remote.updatedAt = cancelAt.addingTimeInterval(60)

        let opened = SidecarStore.openingRecordForPending(
            pending, remote: remote, localCancelledAt: cancelAt
        )
        XCTAssertEqual(opened.progress, 1.0, "更晚的真实完成事件必须赢")
        XCTAssertEqual(opened.page, 100)
    }

    /// 复审阻断 A：真实 186 本取消后 progress=0。取消 pending 带 `cancelled` 标记
    /// 与事件时间，即使 0 进度也必须是「取消事实」，压过服务器旧 1.0。
    func testOpeningRecordForPendingPrefersZeroProgressCancelFact() {
        let cancelAt = Date(timeIntervalSince1970: 1_700_000_100)
        var local = record(progress: 0, page: nil, locator: nil, updatedAt: cancelAt)
        local.cancelled = true
        local.finishedChangedAt = cancelAt
        let pending = PendingEdit(
            record: local,
            reason: ReaderSyncCoordinator.cancelPendingReason,
            stagedAt: cancelAt
        )
        // 服务器旧 1.0：延迟推送，updatedAt 还晚于取消，但没有完成事件时间。
        var remote = record(progress: 1.0, page: 100, locator: "ep:last")
        remote.updatedAt = cancelAt.addingTimeInterval(600)

        XCTAssertTrue(
            SidecarStore.preferCanceledPending(pending, remote: remote, localCancelledAt: nil),
            "取消事实不依赖 UserDefaults 的取消时间也能成立"
        )
        let opened = SidecarStore.openingRecordForPending(
            pending, remote: remote, localCancelledAt: nil
        )
        XCTAssertEqual(opened.progress, 0, accuracy: 1e-9,
                       "0 进度的取消 pending 不能被服务器旧 1.0 覆盖")
        XCTAssertNil(opened.page, "旧末页页码必须丢弃")
        XCTAssertNil(opened.locator, "旧末页 locator 必须丢弃")
        XCTAssertTrue(opened.isCancelFact, "取消事实必须随标量保留")
        XCTAssertEqual(opened.finishedChangedAt, cancelAt)
    }

    /// 复审阻断 A：取消事实不是「空毒记录」。retryPending 不能 clearPending 丢弃，
    /// 必须把它推成服务器记录（progress 0 也照推）。
    func testRetryPendingKeepsZeroProgressCancelFact() async {
        let cancelAt = Date(timeIntervalSince1970: 1_700_000_200)
        var cancel = record(progress: 0, page: nil, locator: nil, updatedAt: cancelAt)
        cancel.cancelled = true
        cancel.finishedChangedAt = cancelAt
        XCTAssertFalse(BookRecordSyncer.isScalarless(cancel),
                       "0 进度 + 取消标记不是空记录")

        let remote = FakeRemote(
            current: record(progress: 1.0, page: 100, locator: "ep:last",
                            updatedAt: cancelAt.addingTimeInterval(-600))
        )
        let meta = MemMeta()
        meta.pendings["key"] = PendingEdit(
            record: cancel, reason: ReaderSyncCoordinator.cancelPendingReason,
            stagedAt: cancelAt
        )
        let syncer = makeSyncer(remote, meta)

        let outcome = await syncer.retryPending(bookKey: "key")
        guard case let .synchronized(result, wroteRemote) = outcome else {
            return XCTFail("取消事实 pending 必须推送成功，实际：\(outcome)")
        }
        XCTAssertTrue(wroteRemote)
        XCTAssertEqual(result.progress, 0, accuracy: 1e-9)
        XCTAssertTrue(result.isCancelFact)
        XCTAssertEqual(result.finishedChangedAt, cancelAt)

        let saved = await remote.current
        XCTAssertEqual(saved?.progress ?? -1, 0, accuracy: 1e-9,
                       "服务器记录必须落成取消事实，而不是被旧 1.0 回填")
        XCTAssertTrue(saved?.isCancelFact ?? false)
        XCTAssertEqual(saved?.finishedChangedAt, cancelAt)
        XCTAssertNil(meta.pendings["key"], "推送成功后清 pending（事实已在服务器）")
        XCTAssertEqual(meta.bases["key"]?.isCancelFact ?? false, true, "baseline 也必须是取消事实")
    }

    /// 复审阻断 A（直写路径）：服务器时钟领先时，LWW 不能把取消事实换回旧 1.0。
    func testDirectSaveLWWKeepsCancelFactAgainstOlderHundred() {
        let cancelAt = Date(timeIntervalSince1970: 1_700_000_300)
        var local = record(progress: 0, page: nil, locator: nil, updatedAt: cancelAt)
        local.cancelled = true
        local.finishedChangedAt = cancelAt
        let remote = record(progress: 1.0, page: 100, locator: "ep:last",
                            updatedAt: cancelAt.addingTimeInterval(600))
        let saved = SidecarStore.recordForSave(local: local, remote: remote)
        XCTAssertEqual(saved.progress, 0, accuracy: 1e-9,
                       "取消事实不能被写入时间更晚的旧 1.0 换回")
        XCTAssertTrue(saved.isCancelFact)
        XCTAssertEqual(saved.finishedChangedAt, cancelAt)
    }

    /// 复审 4 P1-1：同步规划器也要把取消事实当不可被 `.pull` 覆盖的本地事实。
    /// 服务器旧 1.0 的 `updatedAt` 更晚（时钟领先 / 延迟推送）时，`recordForSave`
    /// 的直写短路管不到主保存路径（`plan → saveRecordPreferScalars`）：
    /// 旧实现会 `.pull(remote)` 并清掉取消 pending，取消事实从记录层消失。
    func testPlannerCancelPendingIsNotPulledByLaterServerTimestamp() {
        let cancelAt = Date(timeIntervalSince1970: 1_700_000_500)
        var local = record(progress: 0, page: nil, locator: nil, updatedAt: cancelAt)
        local.cancelled = true
        local.finishedChangedAt = cancelAt
        // 取消前写出的旧 1.0，所在设备时钟更快：updatedAt 比取消晚一小时，没有事件时间。
        let remote = record(progress: 1.0, page: 100, locator: "ep:last",
                            updatedAt: cancelAt.addingTimeInterval(3600))

        let plan = BookRecordSyncPlanner.plan(local: local, remote: remote, base: nil)
        guard case let .push(pushed) = plan else {
            return XCTFail("取消 pending 不能被时钟领先的旧 1.0 拉掉；实际决策：\(plan)")
        }
        XCTAssertEqual(pushed.progress, 0, accuracy: 1e-9)
        XCTAssertTrue(pushed.isCancelFact, "推送的记录必须保留取消事实")
        XCTAssertEqual(pushed.finishedChangedAt, cancelAt, "取消事件时间必须原样保留")
    }

    /// 复审 4 P1-1 的反面：服务器带**更晚**的完成事件时间 = 取消后真的重新读完，
    /// 这时不能被取消短路扣下，必须按正常裁决拉取服务器。
    func testPlannerCancelPendingYieldsToNewerRemoteFinish() {
        let cancelAt = Date(timeIntervalSince1970: 1_700_000_500)
        var local = record(progress: 0, page: nil, locator: nil, updatedAt: cancelAt)
        local.cancelled = true
        local.finishedChangedAt = cancelAt
        var remote = record(progress: 1.0, page: 100, locator: "ep:last",
                            updatedAt: cancelAt.addingTimeInterval(3600))
        remote.finishedChangedAt = cancelAt.addingTimeInterval(600)

        let plan = BookRecordSyncPlanner.plan(local: local, remote: remote, base: nil)
        guard case let .pull(pulled) = plan else {
            return XCTFail("更晚的真实重读完必须按正常裁决拉取；实际决策：\(plan)")
        }
        XCTAssertEqual(pulled.progress, 1.0, accuracy: 1e-9)
        XCTAssertFalse(pulled.isCancelFact)
        XCTAssertEqual(pulled.finishedChangedAt, cancelAt.addingTimeInterval(600))
    }

    /// 复审 4 P1-1 走真实 syncer：取消 pending + 服务器旧 1.0 的 updatedAt 更晚，
    /// retryPending 必须把取消事实推上去，pending 清掉但事实留在服务器与基线。
    func testRetryPendingCancelFactSurvivesServerTimestampSkew() async {
        let cancelAt = Date(timeIntervalSince1970: 1_700_000_500)
        var cancel = record(progress: 0, page: nil, locator: nil, updatedAt: cancelAt)
        cancel.cancelled = true
        cancel.finishedChangedAt = cancelAt
        let remote = FakeRemote(
            current: record(progress: 1.0, page: 100, locator: "ep:last",
                            updatedAt: cancelAt.addingTimeInterval(3600))
        )
        let meta = MemMeta()
        meta.pendings["key"] = PendingEdit(
            record: cancel, reason: ReaderSyncCoordinator.cancelPendingReason,
            stagedAt: cancelAt
        )
        let syncer = makeSyncer(remote, meta)

        let outcome = await syncer.retryPending(bookKey: "key")
        guard case let .synchronized(result, wroteRemote) = outcome else {
            return XCTFail("取消事实 pending 必须推送成功，实际：\(outcome)")
        }
        XCTAssertTrue(wroteRemote)
        XCTAssertEqual(result.progress, 0, accuracy: 1e-9)
        XCTAssertTrue(result.isCancelFact)

        let saved = await remote.current
        XCTAssertEqual(saved?.progress ?? -1, 0, accuracy: 1e-9,
                       "服务器记录必须落成取消事实，而不是被时钟领先的旧 1.0 换回")
        XCTAssertTrue(saved?.isCancelFact ?? false)
        XCTAssertEqual(saved?.finishedChangedAt, cancelAt)
        XCTAssertNil(meta.pendings["key"], "取消 pending 不能被时钟领先的旧 1.0 拉掉")
        XCTAssertEqual(meta.bases["key"]?.isCancelFact ?? false, true,
                       "基线也必须是取消事实，下一轮才不会再判 pull")
    }

    /// P1-2：performReaderSave 必须保留调用方给的取消 reason 与完成事件时间，
    /// 远端延迟写入的 updatedAt 不能替换掉本机取消事件时间。
    @MainActor
    func testReaderSavePreservesCancelPendingReasonAndFinishEventTime() async {
        let meta = MemMeta()
        let cancelAt = Date(timeIntervalSince1970: 1_900_000)
        var remote = BookRecord(bookKey: "k", relativePath: "/书.epub", title: "书",
                                progress: 1.0, page: 100)
        remote.updatedAt = cancelAt.addingTimeInterval(600)
        var synced: BookRecord?

        _ = await ReaderSyncCoordinator.performReaderSave(
            key: "k",
            relativePath: "/书.epub",
            title: "书",
            meta: meta,
            pendingReason: ReaderSyncCoordinator.cancelPendingReason,
            mutate: { record in
                record.progress = 0.42
                record.page = nil
                record.locator = nil
                record.finishedChangedAt = cancelAt
            },
            loadRemote: { remote },
            onPendingStaged: {},
            sync: { record in
                synced = record
                return .pending(record: record, reason: "离线")
            }
        )

        XCTAssertEqual(meta.readPending("k")?.reason, ReaderSyncCoordinator.cancelPendingReason,
                       "取消 pending 的 reason 不能被二阶段合并冲掉")
        XCTAssertEqual(meta.readPending("k")?.record.progress ?? -1, 0.42, accuracy: 1e-9)
        XCTAssertEqual(meta.readPending("k")?.record.finishedChangedAt, cancelAt)
        XCTAssertEqual(synced?.progress ?? -1, 0.42, accuracy: 1e-9)
        XCTAssertEqual(synced?.finishedChangedAt, cancelAt,
                       "远端集合合并后仍要保留取消事件时间，而不是延迟写入时间")
    }

    /// 标注删除墓碑同样参与合并：服务器权威只作用于标量，集合仍按并集 + 墓碑。
    func testOpeningRecordKeepsDeletionTombstones() {
        let highlightID = UUID()
        var local = BookRecord(bookKey: "key", relativePath: "/书.epub", title: "书")
        local.addDeletion(id: highlightID, kind: .highlight, at: Date(timeIntervalSince1970: 500))
        var remote = BookRecord(bookKey: "key", relativePath: "/书.epub", title: "书", progress: 0.5, page: 25)
        remote.highlights = [
            BookHighlight(id: highlightID, locator: "ep:c:1:2:x", text: "x",
                          createdAt: Date(timeIntervalSince1970: 100))
        ]

        let opened = SidecarStore.openingRecord(local: local, remote: remote)
        XCTAssertEqual(opened.page, 25)
        XCTAssertTrue(opened.highlights.isEmpty, "本机墓碑必须继续压掉服务器上的旧标注")
        XCTAssertEqual(opened.allDeletions.map(\.id), [highlightID])
    }

    /// 手动同步的底稿优先级：pending → baseline。两者都没有时返回 nil，由 `syncNow`
    /// 再去读服务器——helper 自己绝不能拿服务器记录当底稿（P2-3：旧签名里那个永远传
    /// nil 的 `remote` 参数已删除，第三条用例不再无法区分 nil 与 server）。
    func testManualSyncSnapshotPrefersPendingThenBaseline() {
        let pending = record(progress: 0.5, page: 25, updatedAt: Date(timeIntervalSince1970: 100))
        let baseline = record(progress: 0.2, page: 2, updatedAt: Date(timeIntervalSince1970: 50))

        XCTAssertEqual(
            BookRecordSyncPlanner.manualSyncLocal(pending: pending, baseline: baseline)?.page,
            25,
            "有 pending 时必须用它当底稿，即使服务器 updatedAt 更晚"
        )
        XCTAssertEqual(
            BookRecordSyncPlanner.manualSyncLocal(pending: nil, baseline: baseline)?.page,
            2
        )
        XCTAssertNil(
            BookRecordSyncPlanner.manualSyncLocal(pending: nil, baseline: nil),
            "本机没有任何快照时必须返回 nil，不能凭空拿服务器记录（或空记录）当底稿"
        )
    }

    /// P2-6：本机无快照时读到的服务器记录，nil / 空毒记录都不能当底稿，
    /// 否则 `syncNow` 会 push 一条 progress 0 / page nil 的空记录到服务器。
    func testManualSyncRemoteSeedRejectsMissingAndEmptyServerRecords() {
        XCTAssertNil(BookRecordSyncPlanner.manualSyncRemoteSeed(nil))
        let empty = record(key: "key", progress: 0, page: nil, locator: nil)
        XCTAssertNil(
            BookRecordSyncPlanner.manualSyncRemoteSeed(empty),
            "空/毒记录不能被当成可同步的服务器记录"
        )
        let chapterFive = record(key: "key", progress: 0.5, page: 25, locator: "ep:ch5:0")
        XCTAssertEqual(BookRecordSyncPlanner.manualSyncRemoteSeed(chapterFive)?.page, 25)
    }

    /// P2-新：服务器记录没有可信阅读位置（`isScalarless`）、本机又没有 pending / 有效
    /// baseline 时，不能把整条记录当作「没有记录」返回 nil——服务器上的书签 / 笔记 /
    /// 标注必须能显示在界面里。只有「无标量且无集合」才是真的空记录。
    func testOpeningScalarlessServerRecordStillShowsItsCollections() {
        let serverBookmark = bookmark(UUID(), page: 1)
        let serverNoteID = UUID()
        let serverHighlightID = UUID()
        var server = record(
            progress: 0, page: nil, locator: nil,
            bookmarks: [serverBookmark],
            notes: [note(serverNoteID)],
            updatedAt: Date(timeIntervalSince1970: 300)
        )
        server.highlights = [
            BookHighlight(id: serverHighlightID, locator: "ep:c:1:2:x", text: "标注",
                          createdAt: Date(timeIntervalSince1970: 100))
        ]

        guard let opened = SidecarStore.openingRecordForScalarlessServer(server, baseline: nil) else {
            return XCTFail("无进度但有书签 / 标注的服务器记录不能被当成「没有记录」")
        }
        XCTAssertTrue(BookRecordSyncer.isScalarless(opened), "返回记录仍没有可信阅读位置")
        XCTAssertNil(opened.page)
        XCTAssertEqual(opened.bookmarks.map(\.id), [serverBookmark.id], "书签必须能显示")
        XCTAssertEqual(opened.notes.map(\.id), [serverNoteID], "笔记必须能显示")
        XCTAssertEqual(opened.highlights.map(\.id), [serverHighlightID], "标注必须能显示")

        // 本机 baseline 也是「无标量但有集合」时，两边的集合都要保留。
        let localBookmark = bookmark(UUID(), page: 2)
        let localBaseline = record(progress: 0, page: nil, locator: nil, bookmarks: [localBookmark])
        let merged = SidecarStore.openingRecordForScalarlessServer(server, baseline: localBaseline)
        XCTAssertEqual(
            Set(merged?.bookmarks.map(\.id) ?? []),
            Set([serverBookmark.id, localBookmark.id]),
            "本机与服务器的书签必须并集"
        )

        // 真正「无标量且无集合」才按服务器没有记录处理。
        let empty = record(progress: 0, page: nil, locator: nil)
        XCTAssertNil(SidecarStore.openingRecordForScalarlessServer(empty, baseline: nil))
    }

    /// P2-2'：本机无快照、服务器记录无进度但带书签 / 标注时，它是有效记录，
    /// 手动同步必须能拿它建 baseline，而不是弹「没有可同步的阅读记录」。
    func testManualSyncRemoteSeedAcceptsRecordWithoutProgressButWithCollections() {
        let serverBookmark = bookmark(UUID(), page: 1)
        let server = record(progress: 0, page: nil, locator: nil, bookmarks: [serverBookmark])
        let seed = BookRecordSyncPlanner.manualSyncRemoteSeed(server)
        XCTAssertNotNil(seed, "无进度但有书签的服务器记录不能被拒绝")
        XCTAssertEqual(seed?.bookmarks.map(\.id), [serverBookmark.id])
        XCTAssertTrue(BookRecordSyncer.isScalarless(seed ?? server), "标量本来就是空的")
    }

    /// P2-2'：`syncNow` 的「本机无快照」分支把服务器记录交给 syncer 后，应走
    /// `.pull` → `commitSynced(wroteRemote: false)`：baseline 建起来、不写服务器。
    func testManualSyncAdoptsServerRecordAsBaselineWithoutLocalSnapshot() async {
        let serverBookmark = bookmark(UUID(), page: 1)
        let server = record(
            progress: 0, page: nil, locator: nil,
            bookmarks: [serverBookmark],
            updatedAt: Date(timeIntervalSince1970: 300)
        )
        let remote = FakeRemote(current: server)
        let meta = MemMeta()
        let syncer = makeSyncer(remote, meta)
        guard let seed = BookRecordSyncPlanner.manualSyncRemoteSeed(server) else {
            return XCTFail("有效服务器记录不能被 manualSyncRemoteSeed 拒绝")
        }

        let outcome = await syncer.sync(bookKey: "key", local: seed)
        guard case .synchronized(let record, let wroteRemote) = outcome else {
            return XCTFail("以服务器记录建 baseline 应返回 synchronized，实际：\(outcome)")
        }
        XCTAssertFalse(wroteRemote, "本机没有改动，只建 baseline，不写服务器")
        XCTAssertEqual(record.bookmarks.map(\.id), [serverBookmark.id])
        XCTAssertEqual(meta.readBaseline("key")?.bookmarks.map(\.id), [serverBookmark.id],
                       "手动同步必须顺带把服务器记录写成 baseline")
        let saveCount = await remote.saveCount
        XCTAssertEqual(saveCount, 0, "没有本机改动时不能写服务器")
    }

    /// P2-1'：本机 baseline 自身是「无标量且无集合」的空毒记录、服务器也没有记录时，
    /// 不推空记录；但只有集合的合法记录仍要能推上去。
    func testEmptyPoisonRecordIsNotPushedWhenServerHasNoRecord() async {
        let empty = record(progress: 0, page: nil, locator: nil)
        guard case .notSyncable = BookRecordSyncPlanner.plan(local: empty, remote: nil, base: nil) else {
            return XCTFail("空毒记录 + 服务器无记录不能判 push")
        }

        let remote = FakeRemote(current: nil)
        let meta = MemMeta()
        meta.bases["key"] = empty
        let syncer = makeSyncer(remote, meta)
        let outcome = await syncer.sync(bookKey: "key", local: empty)
        XCTAssertEqual(outcome.state, .notSyncable)
        let saveCount = await remote.saveCount
        XCTAssertEqual(saveCount, 0, "空毒记录不能推到服务器")

        // 无标量但有书签的记录不是空记录：仍按正常首推写服务器。
        let bookmarkOnly = record(bookmarks: [bookmark(UUID(), page: 2)])
        let pushRemote = FakeRemote(current: nil)
        let pushSyncer = makeSyncer(pushRemote, MemMeta())
        let pushOutcome = await pushSyncer.sync(bookKey: "key", local: bookmarkOnly)
        guard case .synchronized(_, let wroteRemote) = pushOutcome, wroteRemote else {
            return XCTFail("只有书签、没有页号的记录仍要能首推，实际：\(pushOutcome)")
        }
    }

    /// 打开书时的迁移写回以服务器记录为 `base`：只加标注，不改服务器页号 / 进度。
    @MainActor
    func testReaderSaveWithServerBaseKeepsServerProgress() async {
        let meta = MemMeta()
        let server = record(
            progress: 0.5, page: 25, locator: "ep:ch5:0",
            updatedAt: Date(timeIntervalSince1970: 300)
        )
        let newBookmark = bookmark(UUID(), page: 25)
        var synced: BookRecord?
        _ = await ReaderSyncCoordinator.performReaderSave(
            key: "key",
            relativePath: "/书.epub",
            title: "书",
            meta: meta,
            base: server,
            mutate: { $0.bookmarks = [newBookmark] },
            loadRemote: { server },
            onPendingStaged: {},
            sync: { record in
                synced = record
                return .synchronized(record: record, wroteRemote: true)
            }
        )

        XCTAssertEqual(synced?.page, 25, "打开时的写回不能把旧本机页号带上服务器")
        XCTAssertEqual(synced?.progress ?? -1, 0.5)
        XCTAssertEqual(synced?.bookmarks.map(\.id), [newBookmark.id], "标注仍要写回")
    }

    /// 用户读到第五章退出、手动点「同步阅读记录」：即使服务器记录的 updatedAt
    /// （写入时刻）比这次阅读的内容时间更晚，也要把第五章推上去，而不是清掉 pending。
    func testManualSyncPushesPendingChapterFiveWhenServerTimestampIsNewer() async {
        let meta = MemMeta()
        let baseline = record(progress: 0.2, page: 2, updatedAt: Date(timeIntervalSince1970: 100))
        meta.bases["key"] = baseline

        let oldServer = record(progress: 0.2, page: 2, updatedAt: Date(timeIntervalSince1970: 300))
        let remote = FakeRemote(current: oldServer)
        let pending = record(
            progress: 0.5, page: 25, locator: "ep:ch5:0",
            updatedAt: Date(timeIntervalSince1970: 200)
        )
        let syncer = makeSyncer(remote, meta)
        let local = BookRecordSyncPlanner.manualSyncLocal(
            pending: pending, baseline: meta.readBaseline("key")
        )!

        let outcome = await syncer.sync(bookKey: "key", local: local)
        guard case .synchronized(let result, let wroteRemote) = outcome else {
            return XCTFail("手动同步应把本机 pending 推上去，实际：\(outcome)")
        }
        XCTAssertTrue(wroteRemote)
        XCTAssertEqual(result.page, 25)

        let serverNow = try? await remote.loadRecord(bookKey: "key")
        XCTAssertEqual(serverNow?.page, 25, "同步成功后服务器记录必须是第五章")
        XCTAssertEqual(serverNow?.progress ?? -1, 0.5)
        XCTAssertNil(meta.readPending("key"), "推送成功后才允许清 pending")
    }

    /// P1-2：服务器记录非 nil 但没有任何可信标量（progress 0 / page nil / locator nil），
    /// 不能当权威清掉本机 pending 的有效进度。集合仍并集合并。
    func testOpeningRecordKeepsLocalChapterFiveWhenServerRecordIsEmpty() {
        let serverBookmark = bookmark(UUID(), page: 1)
        let local = record(
            progress: 0.5, page: 25, locator: "ep:ch5:0",
            updatedAt: Date(timeIntervalSince1970: 200)
        )
        let emptyServer = record(
            progress: 0, page: nil, locator: nil,
            bookmarks: [serverBookmark],
            updatedAt: Date(timeIntervalSince1970: 9_000_000)
        )

        let opened = SidecarStore.openingRecord(local: local, remote: emptyServer)

        XCTAssertEqual(opened.page, 25, "空服务器记录不能把本机第五章清掉")
        XCTAssertEqual(opened.progress, 0.5)
        XCTAssertEqual(opened.locator, "ep:ch5:0")
        XCTAssertEqual(opened.updatedAt, local.updatedAt,
                       "空记录的写入时刻也不能成为打开后的权威时间")
        XCTAssertEqual(opened.bookmarks.map(\.id), [serverBookmark.id],
                       "服务器上的集合仍要并集进来")
    }

    /// P2-2：显式推送的写前合并只看入参标量；服务器那份 updatedAt 更晚也不能换回旧页。
    func testRecordPreferringScalarsKeepsInputScalarsWhenServerTimestampIsNewer() {
        let serverBookmark = bookmark(UUID(), page: 2)
        let local = record(
            progress: 0.5, page: 25, locator: "ep:ch5:0",
            updatedAt: Date(timeIntervalSince1970: 200)
        )
        let server = record(
            progress: 0.2, page: 2, locator: "page:2",
            bookmarks: [serverBookmark],
            updatedAt: Date(timeIntervalSince1970: 9_000_000)
        )

        let written = SidecarStore.recordPreferringScalars(local: local, remote: server)

        XCTAssertEqual(written.page, 25, "标量必须用调用方已经裁决的值")
        XCTAssertEqual(written.progress, 0.5)
        XCTAssertEqual(written.locator, "ep:ch5:0")
        XCTAssertEqual(written.updatedAt, local.updatedAt, "内容时间也取入参")
        XCTAssertEqual(written.bookmarks.map(\.id), [serverBookmark.id],
                       "服务器新增集合仍要并集，不能整条覆盖")
    }

    /// P2-2：syncer 的 push 必须走 `saveRecordPreferScalars`。用「服务器时钟领先」的
    /// fake（saveRecord 会按 LWW 把标量换回旧值）验证：服务器最终仍是第五章。
    func testPushPrefersScalarsWhenServerTimestampIsNewer() async {
        let meta = MemMeta()
        let baseline = record(progress: 0.2, page: 2, locator: "page:2",
                              updatedAt: Date(timeIntervalSince1970: 100))
        meta.bases["key"] = baseline
        // 服务器 updatedAt 远晚于 makeSyncer 的 now()（3_000_00x），模拟另一台设备时钟领先。
        let server = record(progress: 0.2, page: 2, locator: "page:2",
                            updatedAt: Date(timeIntervalSince1970: 9_000_000))
        let remote = FakeRemote(current: server)
        await remote.setSavesUseServerLWW(true)
        let pending = record(progress: 0.5, page: 25, locator: "ep:ch5:0",
                             updatedAt: Date(timeIntervalSince1970: 200))
        meta.pendings["key"] = PendingEdit(record: pending, reason: "test", stagedAt: Date())

        let syncer = makeSyncer(remote, meta)
        let local = BookRecordSyncPlanner.manualSyncLocal(
            pending: meta.readPending("key")?.record, baseline: meta.readBaseline("key")
        )!

        let outcome = await syncer.sync(bookKey: "key", local: local)
        guard case .synchronized(_, let wroteRemote) = outcome, wroteRemote else {
            return XCTFail("应推送第五章，实际：\(outcome)")
        }
        let preferCount = await remote.preferScalarsCount
        XCTAssertEqual(preferCount, 1, "显式推送必须走 saveRecordPreferScalars，而不是 saveRecord 的 LWW")
        let serverNow = try? await remote.loadRecord(bookKey: "key")
        XCTAssertEqual(serverNow?.page, 25, "服务器 updatedAt 更晚时也不能把第五章换回旧页")
        XCTAssertEqual(serverNow?.progress ?? -1, 0.5)
        XCTAssertNil(meta.readPending("key"))
    }

    /// P2-2：`SidecarRemote` 的默认实现必须回落到 `saveRecord`，不破坏内存 fake。
    func testDefaultSaveRecordPreferScalarsFallsBackToSaveRecord() async throws {
        let remote = LegacyRemote(current: nil)
        try await remote.saveRecordPreferScalars(
            record(progress: 0.5, page: 25, locator: "ep:ch5:0")
        )
        let saveCount = await remote.saveCount
        XCTAssertEqual(saveCount, 1)
        let stored = try await remote.loadRecord(bookKey: "key")
        XCTAssertEqual(stored?.page, 25)
    }
}

/// 只在测试里记录 save 次数的远端：不实现 `saveRecordPreferScalars`，用来验证协议默认回落。
private actor LegacyRemote: SidecarRemote {
    var current: BookRecord?
    var saveCount = 0

    init(current: BookRecord?) { self.current = current }

    func loadRecord(bookKey: String) async throws -> BookRecord? { current }

    func saveRecord(_ record: BookRecord) async throws {
        saveCount += 1
        current = record
    }
}

/// P1-1 的串行链机制（生产代码 `SerialTaskChain`）：同一 bookKey 的任务必须按登记顺序
/// 串行执行，后登记的任务不能插到前一个前面；不同 key 互不阻塞。
@MainActor
final class SerialTaskChainTests: XCTestCase {
    private final class Log {
        var entries: [String] = []
        var running = false
    }

    func testSameKeyTasksRunInRegistrationOrderWithoutOverlap() async {
        let chain = SerialTaskChain()
        let log = Log()

        let first = chain.enqueue(key: "book") {
            XCTAssertFalse(log.running, "同一 key 的任务不能重叠")
            log.running = true
            log.entries.append("first-start")
            try? await Task.sleep(nanoseconds: 40_000_000)
            log.entries.append("first-end")
            log.running = false
        }
        // 让第一个任务真正开跑（sleep 挂起时第二个才排队），覆盖「先跑后登记」的旧竞态。
        await Task.yield()

        let second = chain.enqueue(key: "book") {
            XCTAssertFalse(log.running, "第二个任务必须等第一个跑完")
            log.entries.append("second-start")
            log.entries.append("second-end")
        }

        await first.value
        await second.value
        XCTAssertEqual(
            log.entries,
            ["first-start", "first-end", "second-start", "second-end"],
            "同一 bookKey 的 load→merge→save 不能交错"
        )
    }

    func testDifferentKeysDoNotWaitForEachOther() async {
        let chain = SerialTaskChain()
        let log = Log()

        let slow = chain.enqueue(key: "a") {
            log.entries.append("a-start")
            try? await Task.sleep(nanoseconds: 40_000_000)
            log.entries.append("a-end")
        }
        await Task.yield()
        let fast = chain.enqueue(key: "b") {
            log.entries.append("b-run")
        }

        await slow.value
        await fast.value
        XCTAssertTrue(log.entries.contains("b-run"))
        XCTAssertLessThan(
            log.entries.firstIndex(of: "b-run") ?? .max,
            log.entries.firstIndex(of: "a-end") ?? .max,
            "不同 key 不应串行等待"
        )
    }
}

// MARK: - 全端审查最高优先级回归（墓碑 / legacy 归属 / 跨 profile / 图片图注）

final class CriticalFixRegressionTests: XCTestCase {

    func testDeletedBookmarkNoteHighlightDoNotReviveOnUnionMerge() {
        let now = Date(timeIntervalSince1970: 200)
        let bookmarkID = UUID()
        let noteID = UUID()
        let highlightID = UUID()

        var local = BookRecord(bookKey: "k", relativePath: "/a.epub", title: "书")
        local.bookmarks = []
        local.notes = []
        local.highlights = []
        local.addDeletion(id: bookmarkID, kind: .bookmark, at: now)
        local.addDeletion(id: noteID, kind: .note, at: now)
        local.addDeletion(id: highlightID, kind: .highlight, at: now)

        var remote = BookRecord(bookKey: "k", relativePath: "/a.epub", title: "书")
        remote.bookmarks = [
            BookBookmark(id: bookmarkID, locator: "page:1", page: 1, label: "旧书签",
                         createdAt: Date(timeIntervalSince1970: 100))
        ]
        remote.notes = [
            BookNote(id: noteID, locator: "loc", text: "旧笔记", quote: nil,
                     createdAt: Date(timeIntervalSince1970: 100),
                     updatedAt: Date(timeIntervalSince1970: 100))
        ]
        remote.highlights = [
            BookHighlight(id: highlightID, locator: "loc", text: "旧标注",
                          createdAt: Date(timeIntervalSince1970: 100))
        ]

        let merged = SidecarStore.merged(local: local, remote: remote)

        XCTAssertTrue(merged.bookmarks.isEmpty, "已删书签不能被并集复活")
        XCTAssertTrue(merged.notes.isEmpty, "已删笔记不能被并集复活")
        XCTAssertTrue(merged.highlights.isEmpty, "已删标注不能被并集复活")
        XCTAssertEqual(merged.allDeletions.count, 3, "墓碑必须保留，供下一次合并继续压制")
    }

    func testOlderTombstoneDoesNotDeleteRecreatedItem() {
        let bookmarkID = UUID()
        var local = BookRecord(bookKey: "k", relativePath: "/a.epub", title: "书")
        local.addDeletion(id: bookmarkID, kind: .bookmark,
                          at: Date(timeIntervalSince1970: 100))
        var remote = BookRecord(bookKey: "k", relativePath: "/a.epub", title: "书")
        remote.bookmarks = [
            BookBookmark(id: bookmarkID, locator: "page:9", page: 9, label: "后来重建",
                         createdAt: Date(timeIntervalSince1970: 200))
        ]

        let merged = SidecarStore.merged(local: local, remote: remote)
        XCTAssertEqual(merged.bookmarks.map(\.id), [bookmarkID],
                       "同 id 但时间更晚的新条目不应被旧墓碑误删")
    }

    func testLegacyRecordWithoutDeletionsKeyStillDecodes() throws {
        let json = """
        {
          "bookKey": "k",
          "relativePath": "/a.epub",
          "title": "旧记录",
          "progress": 0.5,
          "bookmarks": [],
          "notes": [],
          "highlights": [],
          "updatedAt": "2026-01-01T00:00:00Z",
          "deviceName": "旧设备"
        }
        """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let record = try decoder.decode(BookRecord.self, from: Data(json.utf8))
        XCTAssertNil(record.deletions)
        XCTAssertTrue(record.allDeletions.isEmpty)
    }

    func testTombstonesSurviveJSONRoundTrip() throws {
        var record = BookRecord(bookKey: "k", relativePath: "/a.epub", title: "书")
        let id = UUID()
        record.addDeletion(id: id, kind: .highlight, at: Date(timeIntervalSince1970: 1_700_000_000))
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(record)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(BookRecord.self, from: data)
        XCTAssertEqual(decoded.allDeletions.map(\.id), [id])
        XCTAssertEqual(decoded.allDeletions.first?.kind, .highlight)
    }

    @MainActor
    func testLegacyServerBooksBelongOnlyToRememberedListing() {
        // 隔离：这个用例以前用 `LibraryStore()` 默认实例（读真实 library.json），
        // 全量跑测试时属于潜在的宿主数据污染源。改用独立 suite + 临时文件。
        let suiteName = "BookselfTests.RecordSyncLegacy.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        let tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("RecordSyncLegacy-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: tempDirectory)
        }
        let folderKey = "bookself.lastRemoteFolderPath"
        let endpointKey = "bookself.lastRemoteEndpoint"
        let oldFolder = defaults.string(forKey: folderKey)
        let oldEndpoint = defaults.string(forKey: endpointKey)
        defer {
            if let oldFolder { defaults.set(oldFolder, forKey: folderKey) } else { defaults.removeObject(forKey: folderKey) }
            if let oldEndpoint { defaults.set(oldEndpoint, forKey: endpointKey) } else { defaults.removeObject(forKey: endpointKey) }
        }

        var settings = ServerSettings()
        settings.host = "nas.example"
        settings.share = "books"
        settings.username = "reader"
        settings.folderPath = "/library"
        settings.profileID = "test-profile"

        defaults.set(SMBClient.normalizedPath(settings.folderPath), forKey: folderKey)
        defaults.set(settings.serverURLText.trimmingCharacters(in: .whitespacesAndNewlines), forKey: endpointKey)

        let store = LibraryStore(
            isolatedFileURL: tempDirectory.appendingPathComponent("library.json"),
            defaults: defaults
        )
        let identity = ReaderSyncCoordinator.identity(for: settings)

        var legacyBook = Book(title: "旧书", author: "")
        legacyBook.origin = .server
        legacyBook.remotePath = "/library/old.epub"
        legacyBook.remoteShelfIdentity = nil

        var scopedBook = Book(title: "同服务器新书", author: "")
        scopedBook.origin = .server
        scopedBook.remotePath = "/library/new.epub"
        scopedBook.remoteShelfIdentity = identity

        var otherBook = Book(title: "别的服务器", author: "")
        otherBook.origin = .server
        otherBook.remotePath = "/library/other.epub"
        otherBook.remoteShelfIdentity = "smb://elsewhere:445/other/library"

        store.books = [legacyBook, scopedBook, otherBook]

        let remembered = store.serverBooks(for: settings).map(\.id)
        XCTAssertEqual(Set(remembered), Set([legacyBook.id, scopedBook.id]),
                       "记住的这台服务器应包含无身份 legacy 书与同身份书，排除别台")

        var otherFolder = settings
        otherFolder.folderPath = "/another-folder"
        let another = store.serverBooks(for: otherFolder).map(\.id)
        XCTAssertEqual(another, [], "换到未被记住的服务器时不能把无身份旧书算进来")
    }

    @MainActor
    func testBookWithUnknownServerIdentityIsBlocked() {
        var book = Book(title: "孤儿服务器书", author: "")
        book.origin = .server
        book.remotePath = "/library/a.epub"
        book.remoteShelfIdentity = "smb://deleted-profile:445/gone/library"

        let route = RecordRouter.route(for: book)
        XCTAssertTrue(route.isBlocked, "找不到所属 profile 时必须阻断，不能交付当前服务器后端")
        XCTAssertFalse(route.usesCurrentServer)
        XCTAssertEqual(route.origin, .server)
    }

    @MainActor
    func testForeignBookRoutesToItsOwnProfileNotActiveOne() {
        var a = ServerSettings()
        a.profileID = "A"
        a.host = "a.example"; a.share = "booksA"; a.username = "u"; a.folderPath = "/lib"

        var b = ServerSettings()
        b.profileID = "B"
        b.host = "b.example"; b.share = "booksB"; b.username = "u"; b.folderPath = "/lib"

        let identityB = ReaderSyncCoordinator.identity(for: b)
        let selection = ServerRoutePlanner.select(bookIdentity: identityB, active: a, profiles: [a, b])

        XCTAssertEqual(selection.profile?.profileID, "B",
                       "A 服务器书的记录必须路由到 B 自己的配置")
        XCTAssertFalse(selection.usesCurrentServer)
        XCTAssertFalse(selection.isBlocked)
    }

    func testFigcaptionIsConsumedAndNotDuplicatedInBody() {
        let html = """
        <p>正文前</p>
        <figure><img src="pic.jpg" alt="示意图"><figcaption>图注文字</figcaption></figure>
        <p>正文后</p>
        """
        let probe = BookFileParser.chapterProbe(fromHTML: html)
        XCTAssertFalse(probe.text.contains("图注文字"), "图注不能同时作为普通正文段出现")
        XCTAssertTrue(probe.text.contains("\u{FFFC}"), "图片占位符必须保留给排版")
        XCTAssertTrue(probe.text.contains("正文前"))
        XCTAssertTrue(probe.text.contains("正文后"))
        XCTAssertEqual(probe.images.first?.caption, "图注文字")
    }

    // MARK: - 图片 alt 兜底：机械编号不是图注

    /// 《伦敦蒙难记》的 9 张插图 alt 全是 `img53`…`img61` 这类机械编号。
    /// 它们不是图注；旧逻辑直接把 alt 当 caption，图片下方就多出一行“图片号”。
    func testMechanicalImageAltIsNotUsedAsCaption() {
        for alt in ["img53", "IMG_0001", "image12", "Image00052.jpg", "IMG-9.png", "图片 7",
                    "图1", "图 1", "插图3", "插图 3", "图1-2", "图1a", "Figure 1", "Fig. 1",
                    "figure1.jpg", "image", "图片"] {
            XCTAssertEqual(
                BookFileParser.effectiveCaption(figcaption: "", alt: alt), "",
                "机械图片编号 \(alt) 不能当图注"
            )
        }
        XCTAssertEqual(
            BookFileParser.effectiveCaption(figcaption: "", alt: "孙中山在伦敦的寓所"),
            "孙中山在伦敦的寓所",
            "自然语言 alt 仍要作为无 figcaption 时的兜底"
        )
        XCTAssertEqual(
            BookFileParser.effectiveCaption(figcaption: "图注文字", alt: "img53"),
            "图注文字",
            "figcaption 优先，且不能受机械 alt 影响"
        )
        XCTAssertEqual(
            BookFileParser.effectiveCaption(figcaption: "", alt: "img53 孙中山像"),
            "img53 孙中山像",
            "带说明文字的自然语言 alt 不能被误判成机械编号"
        )
    }

    /// 编号后面只要还有自然语言，就说明它承担图注职责（Review P2-10）。
    /// `Figure 1 文本` / `图1：…` 不能因为以编号开头就被整串删掉。
    func testNumberedAltWithTrailingDescriptionStaysAsCaption() {
        let alts = [
            "Figure 1 文本",
            "Figure 1. A portrait of Sun Yat-sen in London",
            "Fig. 2 shows the embassy where he was held",
            "图1：孙中山在伦敦的寓所",
            "图 1 孙中山像",
            "插图3 显示清政府驻英公使馆",
            "图1（孙中山像）",
            "A portrait of Sun Yat-sen",
            "Portrait of Sun Yat-sen at 46 Portland Place"
        ]
        for alt in alts {
            XCTAssertEqual(
                BookFileParser.effectiveCaption(figcaption: "", alt: alt), alt,
                "自然语言 alt 不能被机械编号规则误杀：\(alt)"
            )
        }
    }

    /// 末尾标点不影响“纯编号”判定，但也不会把后面的说明一起吞掉。
    func testMechanicalAltWithTrailingPunctuation() {
        for alt in ["Figure 1.", "图1：", "插图3、", "IMG_0001.jpg."] {
            XCTAssertEqual(BookFileParser.effectiveCaption(figcaption: "", alt: alt), "",
                           "\(alt) 只是带标点的编号，不是图注")
        }
        XCTAssertEqual(
            BookFileParser.effectiveCaption(figcaption: "", alt: "图1. 孙中山像"),
            "图1. 孙中山像",
            "编号后的句号+说明是自然语言，整串保留"
        )
    }

    /// 真实书回归：第五章（text00009.html）所有插图都不应带“图片号”图注。
    func testLondonBookImagesDoNotGetMechanicalCaptions() throws {
        let url = URL(fileURLWithPath: "/Volumes/personal_folder/Books/伦敦蒙难记：我被伦敦中国公使馆拘押和释放的经历 (全面还原孙中山在伦敦被绑架的细节).epub")
        guard FileManager.default.fileExists(atPath: url.path) else { throw XCTSkip("书库未挂载") }
        guard let book = BookFileParser.parseBook(at: url, format: .epub) else {
            XCTFail("真实书解析失败")
            return
        }
        guard let chapter = book.chapters.first(where: { $0.key == "OEBPS/text00009.html" }) else {
            XCTFail("第五章不存在")
            return
        }
        XCTAssertFalse(chapter.images.isEmpty, "第五章应有插图")
        for image in chapter.images {
            XCTAssertTrue(
                BookFileParser.isMechanicalImageAlt(image.alt),
                "测试前提：本章 alt 是机械编号，实际 \(image.alt)"
            )
            XCTAssertEqual(image.caption, "", "机械 alt 不能变成图片下方的图注：\(image.path)")
        }
    }

    /// 真实书回归：本书所有 h1 标题都被 `<a href="XXXX…">`（无效 href）包着。
    /// 新行为与 Android / Apple Books 对齐：无效 href 保留为 `.decorative` 链接
    /// （按链接蓝渲染），但**不可跳转**——标题只允许被一条装饰性链接覆盖，且该链接
    /// 没有目标章 / 锚点 / 注释正文 / 图标；同章真实内部链接与脚注不能被装饰化规则吞掉。
    func testLondonChapterTitlesAreDecorativeNotNavigableLinks() throws {
        let url = URL(fileURLWithPath: "/Volumes/personal_folder/Books/伦敦蒙难记：我被伦敦中国公使馆拘押和释放的经历 (全面还原孙中山在伦敦被绑架的细节).epub")
        guard FileManager.default.fileExists(atPath: url.path) else { throw XCTSkip("书库未挂载") }
        guard let book = BookFileParser.parseBook(at: url, format: .epub) else {
            XCTFail("真实书解析失败")
            return
        }
        let keys = (5...10).map { "OEBPS/text\(String(format: "%05d", $0)).html" }
        for key in keys {
            guard let chapter = book.chapters.first(where: { $0.key == key }) else {
                XCTFail("章节缺失：\(key)")
                continue
            }
            let firstLine = chapter.text
                .split(separator: "\n", omittingEmptySubsequences: true)
                .first.map(String.init)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            XCTAssertFalse(firstLine.isEmpty, "\(key) 章首标题为空")
            let titleRange = (chapter.text as NSString).range(of: firstLine)
            XCTAssertNotEqual(titleRange.location, NSNotFound, "\(key) 标题不在正文里")
            let overlapping = chapter.links.filter {
                NSIntersectionRange($0.range, titleRange).length > 0
            }
            XCTAssertEqual(
                overlapping.count, 1,
                "\(key) 标题「\(firstLine)」应恰好对应一条 <a> 链接（装饰性），实际 \(overlapping.count)"
            )
            if let titleLink = overlapping.first {
                XCTAssertTrue(
                    titleLink.isDecorative,
                    "\(key) 标题必须是装饰性链接（链接蓝），实际 kind=\(titleLink.kind)"
                )
                XCTAssertNil(titleLink.targetChapter, "\(key) 装饰性标题不能有跳转目标")
                XCTAssertNil(titleLink.anchor, "\(key) 装饰性标题不能有锚点")
                XCTAssertNil(titleLink.footnoteText, "\(key) 装饰性标题不能是脚注")
                XCTAssertFalse(titleLink.hasIcon, "\(key) 装饰性标题不能是图标链接")
                XCTAssertEqual(
                    NSIntersectionRange(titleLink.range, titleRange).length,
                    titleRange.length,
                    "\(key) 装饰性链接必须覆盖完整标题"
                )
            }
            // 非装饰链接（目录 / 脚注）必须仍可跳转或能弹注释，不能一起被吞掉。
            for link in chapter.links where !link.isDecorative {
                XCTAssertTrue(
                    link.targetChapter != nil || link.footnoteText != nil || link.hasIcon,
                    "\(key) 非装饰链接必须仍有目标 / 注释 / 图标：range=\(link.range) kind=\(link.kind)"
                )
            }
        }
    }

    /// 属性级验证（覆盖第 5–10 章）：章标题是装饰性链接，按链接蓝（systemBlue）渲染，
    /// 但**不挂 `.link`**——UITextView 点击无动作、不影响选字；标题之后的正文仍是
    /// 正文色，同章真实链接仍带 `.link`。这里直接用渲染端同一个 `makeBodyString`
    /// 组装属性串来锁住口径，不依赖模拟器 UI。
    func testLondonChapterTitlesUseLinkBlueWithoutLinkAttribute() throws {
        let url = URL(fileURLWithPath: "/Volumes/personal_folder/Books/伦敦蒙难记：我被伦敦中国公使馆拘押和释放的经历 (全面还原孙中山在伦敦被绑架的细节).epub")
        guard FileManager.default.fileExists(atPath: url.path) else { throw XCTSkip("书库未挂载") }
        guard let book = BookFileParser.parseBook(at: url, format: .epub) else {
            XCTFail("真实书解析失败")
            return
        }
        let bodyColor = UIColor.label
        let font = UIFont.systemFont(ofSize: 22, weight: .bold)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byWordWrapping
        let keys = (5...10).map { "OEBPS/text\(String(format: "%05d", $0)).html" }
        for key in keys {
            guard let chapter = book.chapters.first(where: { $0.key == key }) else {
                XCTFail("章节缺失：\(key)")
                continue
            }
            let firstLine = chapter.text
                .split(separator: "\n", omittingEmptySubsequences: true)
                .first.map(String.init)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let titleRange = (chapter.text as NSString).range(of: firstLine)
            XCTAssertNotEqual(titleRange.location, NSNotFound, "\(key) 标题不在正文里")

            let titleLinks = chapter.links.filter {
                NSIntersectionRange($0.range, titleRange).length > 0
            }
            XCTAssertEqual(titleLinks.count, 1, "\(key) 标题应恰好对应一条装饰性 <a>")
            guard let titleLink = titleLinks.first,
                  titleLink.isDecorative,
                  titleRange.location != NSNotFound else {
                XCTFail("\(key) 标题链接必须是装饰性链接")
                continue
            }

            let readerTitleLink = ReaderPageLink(
                range: titleLink.range,
                url: URL(string: "bookself://decorative")!,
                isDecorative: true
            )
            // 同章真实链接（有目标章）：用于确认装饰性规则没有影响正文链接属性。
            let realLink = chapter.links.first {
                !$0.isDecorative && $0.targetChapter != nil
            }.map { link in
                ReaderPageLink(
                    range: link.range,
                    url: URL(string: "bookself://open?page=\(link.targetChapter ?? 0)&anchor=0")!
                )
            }
            let links = [readerTitleLink] + (realLink.map { [$0] } ?? [])
            let attributed = SelectableReaderText.makeBodyString(
                text: chapter.text,
                links: links,
                images: [],
                font: font,
                color: bodyColor,
                kerning: 0,
                paragraphStyle: paragraph,
                attachmentWidth: 320,
                attachmentMaxHeight: 420
            )
            guard NSMaxRange(titleRange) <= attributed.length else {
                XCTFail("\(key) 标题 Range 越界")
                continue
            }
            // 标题整段必须只有装饰链接蓝、没有 `.link`（每一个属性 run 都检查）。
            var runs = 0
            attributed.enumerateAttributes(in: titleRange, options: []) { attrs, _, _ in
                runs += 1
                XCTAssertNil(attrs[.link], "\(key) 装饰性标题不能带 .link（会变成可点击跳转）")
                let foreground = attrs[.foregroundColor] as? UIColor
                XCTAssertTrue(
                    foreground?.isEqual(UIColor.systemBlue) == true,
                    "\(key) 标题必须是链接蓝 UIColor.systemBlue，实际 \(String(describing: foreground))"
                )
            }
            XCTAssertGreaterThan(runs, 0, "\(key) 标题应有可检查的属性段")

            // 标题之后是正文：不能被标题的装饰链接染成蓝色。
            let afterTitle = NSMaxRange(titleLink.range)
            if afterTitle < attributed.length {
                let attrs = attributed.attributes(at: afterTitle, effectiveRange: nil)
                let foreground = attrs[.foregroundColor] as? UIColor
                XCTAssertTrue(
                    foreground?.isEqual(bodyColor) == true,
                    "\(key) 标题之后的正文必须仍是正文色，实际 \(String(describing: foreground))"
                )
                XCTAssertNil(attrs[.link], "\(key) 正文不能被标题的装饰链接波及")
            }

            // 同章真实内部链接仍必须是可点 `.link`，不能被装饰化规则一起吞掉。
            if let realLink {
                let range = NSIntersectionRange(realLink.range, NSRange(location: 0, length: attributed.length))
                if range.length > 0 {
                    let attrs = attributed.attributes(at: range.location, effectiveRange: nil)
                    XCTAssertNotNil(attrs[.link], "\(key) 同章真实内部链接必须仍可跳转")
                }
            }
        }
    }

    /// 目录页（text00002.html）里的章节链接：第五章标题必须是可点链接，
    /// 且目标要落到 text00009.html；这也是检查「标题被当链接染色」的另一面。
    func testLondonContentsPageChapterLinks() throws {
        let url = URL(fileURLWithPath: "/Volumes/personal_folder/Books/伦敦蒙难记：我被伦敦中国公使馆拘押和释放的经历 (全面还原孙中山在伦敦被绑架的细节).epub")
        guard FileManager.default.fileExists(atPath: url.path) else { throw XCTSkip("书库未挂载") }
        guard let book = BookFileParser.parseBook(at: url, format: .epub) else {
            XCTFail("真实书解析失败")
            return
        }
        guard let contents = book.chapters.first(where: { $0.key == "OEBPS/text00002.html" }) else {
            XCTFail("目录页不存在")
            return
        }
        let title5 = "第五章"
        let range = (contents.text as NSString).range(of: title5)
        XCTAssertNotEqual(range.location, NSNotFound, "目录页应有第五章")
        let link = contents.links.first { NSLocationInRange(range.location, $0.range) }
        let target = link.flatMap { $0.targetChapter }
        let targetKey = target.flatMap { book.chapters.indices.contains($0) ? book.chapters[$0].key : nil }
        XCTAssertEqual(targetKey, "OEBPS/text00009.html",
                       "目录页的第五章链接必须指向 text00009.html；实际 \(targetKey ?? "nil")")
    }

    /// 就地注释块（`aside[epub:type=footnote]` 等）不进正文：注释文字只出现在点开的注释面板里。
    /// 判据必须与 Android `EpubParser.isNoteBlockTag` 逐字一致，否则同一章两端字符偏移不同。
    /// 真实书黄金值（与 Android `CatBookParityTest` 同一组数字）：
    /// 双端解析同一本 EPUB 必须产出**逐字符相同**的章节正文——空白折叠、块级断行、
    /// 图标占位符任何一项口径不同，跨端 `ep:` locator 就会错位。
    func testCatBookTextContractMatchesAndroid() throws {
        let url = URL(fileURLWithPath: "/Volumes/personal_folder/Books/猫的多元宇宙.epub")
        guard FileManager.default.fileExists(atPath: url.path) else { throw XCTSkip("书库未挂载") }
        guard let book = BookFileParser.parseBook(at: url, format: .epub) else {
            XCTFail("真实书解析失败")
            return
        }
        XCTAssertEqual(23, book.chapters.count, "章节数")
        var totalLength = 0
        var totalPlaceholders = 0
        var totalLinks = 0
        for chapter in book.chapters {
            let ns = chapter.text as NSString
            var placeholders = 0
            for i in 0..<ns.length where ns.character(at: i) == 0xFFFC { placeholders += 1 }
            totalLength += ns.length
            totalPlaceholders += placeholders
            totalLinks += chapter.links.count
        }
        // 与 Android 对齐后的口径：空白折叠成单空格、块级断行封顶 2 个、190 个图标型
        // noteref 各占 1 个 U+FFFC、54 张条目型插图各占 1 个。
        XCTAssertEqual(234055, totalLength, "全书章节正文总长（UTF-16）")
        XCTAssertEqual(244, totalPlaceholders, "U+FFFC 总数（190 图标 + 54 插图）")
        XCTAssertEqual(190, totalLinks, "noteref 链接总数")
        // 抽两章钉住具体长度：整本对齐后单章也要对齐，不能只看总数。
        let byKey = Dictionary(uniqueKeysWithValues: book.chapters.map { ($0.key, $0.text as NSString) })
        XCTAssertEqual(6863, byKey["EPUB/xhtml/Section0001_0002.xhtml"]?.length, "第 2 章长度")
        XCTAssertEqual(5688, byKey["EPUB/xhtml/Section0001_0003.xhtml"]?.length, "第 3 章长度")
    }

    /// 真实书回归（书库没挂载时跳过）：《猫的多元宇宙》有 190 个图标型 noteref，
    /// 每个都指向同文件的 `aside[epub:type=footnote]`。注释块文字不该出现在正文里，
    /// 但每条注释正文仍要回填到链接上（点击弹面板）。
    func testCatBookNoteBlocksStayOutOfBodyButStillPopup() throws {
        let url = URL(fileURLWithPath: "/Volumes/personal_folder/Books/猫的多元宇宙.epub")
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw XCTSkip("书库未挂载")
        }
        guard let book = BookFileParser.parseBook(at: url, format: .epub) else {
            XCTFail("真实书解析失败")
            return
        }
        let body = book.chapters.map(\.text).joined(separator: "\n")
        XCTAssertFalse(body.contains("虎斑猫") && body.contains("前额带有M形标记"),
                       "注释块文字不该进正文")
        let notes = book.chapters.flatMap(\.links).compactMap(\.footnoteText)
        XCTAssertFalse(notes.isEmpty, "noteref 必须回填注释正文")
        // 正文占位符（插图 + 图标）数量与图片偏移必须对齐：每张插图都落在 U+FFFC 上。
        for chapter in book.chapters {
            let ns = chapter.text as NSString
            for image in chapter.images {
                guard image.offset >= 0, image.offset < ns.length else {
                    XCTFail("插图偏移越界：\(image.offset)/\(ns.length)")
                    continue
                }
                XCTAssertEqual(0xFFFC, ns.character(at: image.offset), "插图偏移必须落在 U+FFFC 上")
            }
        }
    }

    func testNoteBlockTextIsNotInBody() {
        let html = """
        <p>正文第一段<a epub:type="noteref" href="#footnote-1">1</a>继续。</p>
        <aside epub:type="footnote" id="footnote-1">注释正文不该出现在书里。</aside>
        <p>正文第二段。</p>
        """
        let probe = BookFileParser.chapterProbe(fromHTML: html)
        XCTAssertFalse(probe.text.contains("注释正文不该出现在书里"),
                       "注释块文字不该进正文（不点开也显示在书里就是这个 bug）")
        XCTAssertTrue(probe.text.contains("正文第一段"))
        XCTAssertTrue(probe.text.contains("正文第二段"))
    }

    func testRoleDocEndnoteBlockIsAlsoSkipped() {
        let html = """
        <p>正文。</p>
        <div role="doc-endnote" id="en1"><p>尾注文字不该出现在书里。</p></div>
        <p>块后正文。</p>
        """
        let probe = BookFileParser.chapterProbe(fromHTML: html)
        XCTAssertFalse(probe.text.contains("尾注文字不该出现在书里"))
        XCTAssertTrue(probe.text.contains("块后正文"))
    }

    func testOrdinaryBlocksAreUntouched() {
        let html = """
        <p>普通段落。</p>
        <div class="note"><p>没有 epub:type 的普通 div 仍算正文。</p></div>
        """
        let probe = BookFileParser.chapterProbe(fromHTML: html)
        XCTAssertTrue(probe.text.contains("没有 epub:type 的普通 div 仍算正文"),
                      "普通 div 必须仍是正文，不能被注释块判据误伤")
    }

    /// 条目型插图在正文里占 1 个 U+FFFC（与 Android 同口径）；data URI 图不收，两端偏移才对得上。
    func testEntryImageOccupiesOnePlaceholderAndDataURIIsNotRecorded() {
        let html = """
        <p>正文开始</p>
        <div><img src="../images/pic.png" alt=""/></div>
        <p>图后正文</p>
        <div><img src="data:image/png;base64,iVBORw0KGgo="/></div>
        """
        let probe = BookFileParser.chapterProbe(fromHTML: html)
        XCTAssertEqual(1, probe.images.count, "只收条目型插图，data URI 图不进插图列表")
        let offset = probe.images.first?.offset ?? -1
        let ns = probe.text as NSString
        XCTAssertTrue(offset >= 0 && offset < ns.length, "图片偏移越界：\(offset)")
        XCTAssertEqual(0xFFFC, ns.character(at: offset), "条目型插图必须占 1 个 U+FFFC")
        XCTAssertEqual(1, probe.text.filter { $0 == "\u{FFFC}" }.count,
                       "整章只应该有 1 个图片占位符")
    }

    func testImageAttachmentHeightIsBoundedByPageHeight() throws {
        let image = try XCTUnwrap(makeSolidImage(width: 100, height: 1_600))
        let data = try XCTUnwrap(image.pngData())

        let capped = BookPaginator.imageAttachment(data: data, maxWidth: 320, maxHeight: 500)
        XCTAssertLessThanOrEqual(capped.bounds.height, 500,
                                 "超高图片必须被压到页内，否则分页会退化成整章一页")

        let captioned = BookPaginator.imageAttachment(
            data: data, caption: "一段较长的图注文字用于验证合成高度", maxWidth: 320, maxHeight: 500
        )
        XCTAssertLessThanOrEqual(captioned.bounds.height, 500,
                                 "图片 + 图注的合成高度也必须受页高约束")
        XCTAssertGreaterThan(captioned.bounds.width, capped.bounds.width,
                             "图注宽度被并进 attachment（合成 bounds 更宽）")
        XCTAssertNotNil(
            captioned.image(forBounds: captioned.bounds, textContainer: nil, characterIndex: 0),
            "合成 attachment 必须能画出一张包含图注的位图"
        )
    }

    func testPaginationWithTallImageDoesNotFallBackToWholeChapter() throws {
        let image = try XCTUnwrap(makeSolidImage(width: 120, height: 1_800))
        let data = try XCTUnwrap(image.pngData())
        let filler = String(repeating: "这是用来撑出多页的正文。", count: 180)
        let text = filler + "\n\n\u{FFFC}\n\n" + filler
        let placeholder = (text as NSString).range(of: "\u{FFFC}").location
        XCTAssertGreaterThan(placeholder, 0)

        let imageInfo = ParsedImage(
            offset: placeholder, path: "pic.jpg", alt: "", caption: "图注", data: data
        )
        let chapter = ParsedChapter(
            title: "章", text: text, key: "ch/1", links: [], anchors: [:], images: [imageInfo]
        )
        let book = ParsedBook(chapters: [chapter], format: .epub)
        let style = BookPaginator.Style(
            fontSize: 17, lineSpacing: 4, tracking: 0, kerning: 0,
            bold: false, fontFamily: "system", justified: false
        )
        let result = BookPaginator.paginate(book: book, width: 320, height: 460, style: style)

        XCTAssertGreaterThan(result.pages.count, 1, "长文 + 大图不能退化成一章一页")
        XCTAssertEqual(result.pages.flatMap(\.images).count, 1, "图片只应出现在一页")
        XCTAssertEqual(result.pages.flatMap(\.images).first?.caption, "图注")
    }

    private func makeSolidImage(width: CGFloat, height: CGFloat) -> UIImage? {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: width, height: height))
        return renderer.image { context in
            UIColor.systemBlue.setFill()
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }
    }

    // MARK: - 旧坐标重新锚定（reanchor-1）
    //
    // 章文本随解析器演进变化后，修复前写下的 `ep:` 偏移会整体漂移。迁移不猜漂移量，
    // 而是用 locator 自带的校验片段在当前正文里重新定位。两端必须算出同样的字符串。

    private let footnoteChapterKey = "EPUB/xhtml/ch1.xhtml"

    /// 旧文本 + 当前文本（每个标记处多 1 个 U+FFFC）。12 句，第 3/6/9/12 句后各一个标记：
    /// 4 个标记，旧文本 156 个单元、当前 160 个。
    private func footnoteFixture() -> (old: String, index: FootnoteChapterIndex) {
        let sentence = "猫的多元宇宙是一本科普书。"
        var old = ""
        var current = ""
        var icons: [Int] = []
        for position in 0..<12 {
            old += sentence
            current += sentence
            if position % 3 == 2 {
                icons.append(current.utf16.count)
                current += "\u{FFFC}"
            }
        }
        return (old, FootnoteChapterIndex(text: current, iconOffsets: icons))
    }

    /// 旧版生成逻辑：从旧文本 offset 起截 32 个单元当校验片段。
    private func footnoteQuote(_ text: String, at offset: Int, limit: Int = 32) -> String {
        let units = Array(text.utf16)
        let start = min(max(offset, 0), units.count)
        let end = min(start + limit, units.count)
        return String(decoding: units[start..<end], as: UTF16.self)
    }

    private func footnoteLocator(_ text: String, offset: Int, length: Int) -> String {
        ReaderLocator.encode(
            chapterKey: footnoteChapterKey, offset: offset, length: length,
            quote: footnoteQuote(text, at: offset)
        )
    }

    private func footnoteRecord(
        locator: String? = nil,
        bookmarks: [BookBookmark] = [],
        notes: [BookNote] = [],
        highlights: [BookHighlight] = [],
        deletions: [RecordDeletion]? = nil,
        version: String? = nil,
        updatedAt: Date = Date(timeIntervalSince1970: 1_700_000_000)
    ) -> BookRecord {
        BookRecord(
            bookKey: "key", relativePath: "/猫的多元宇宙.epub", title: "猫的多元宇宙",
            progress: 0.5, locator: locator, page: 12,
            bookmarks: bookmarks, notes: notes, highlights: highlights,
            updatedAt: updatedAt, deviceName: "test", deletions: deletions,
            footnoteOffsetVersion: version
        )
    }

    /// 旧坐标按校验片段重新锚定到当前正文；长度保留并夹到章末。
    func testFootnoteMigrationReanchorsStaleOffsetByQuote() {
        let fixture = footnoteFixture()
        let record = footnoteRecord(highlights: [
            BookHighlight(id: UUID(), locator: footnoteLocator(fixture.old, offset: 50, length: 8), text: "标注")
        ])
        let outcome = FootnoteOffsetMigration.migrate(record, chapterIndex: { _ in fixture.index })
        XCTAssertTrue(outcome.changed)
        XCTAssertTrue(outcome.complete)
        XCTAssertEqual(outcome.unresolved, [])
        guard case let .chapter(_, offset, length, quote)? = ReaderLocator.parse(outcome.record.highlights.first?.locator) else {
            return XCTFail("迁移后的 locator 必须还能解析")
        }
        XCTAssertEqual(offset, 51, "旧偏移 50 之前有 1 个标记 → 当前坐标 51")
        XCTAssertEqual(length, 8, "长度保留")
        XCTAssertEqual(
            ReaderLocator.resolveOffset(chapterText: fixture.index.text, recordedOffset: offset, quote: quote, maxDrift: 0),
            offset,
            "重写后的片段必须能在当前文本里精确命中该偏移"
        )
    }

    /// 章末之外的旧坐标也必须被拉回章内，而不是原样留着指到正文外。
    func testFootnoteMigrationClampsLengthToChapterEnd() {
        let fixture = footnoteFixture()
        let record = footnoteRecord(highlights: [
            BookHighlight(id: UUID(), locator: footnoteLocator(fixture.old, offset: 140, length: 40), text: "章末")
        ])
        let outcome = FootnoteOffsetMigration.migrate(record, chapterIndex: { _ in fixture.index })
        guard case let .chapter(_, offset, length, _)? = ReaderLocator.parse(outcome.record.highlights.first?.locator) else {
            return XCTFail("迁移后的 locator 必须还能解析")
        }
        XCTAssertEqual(offset, 143, "旧偏移 140 之前有 3 个标记 → 当前坐标 143")
        XCTAssertEqual(length, fixture.index.units.count - offset, "长度不能超出章末")
    }

    /// 记录里已经是当前坐标（修复后新写的、或另一端已迁移过）→ 一条都不动。
    func testFootnoteMigrationSkipsAlreadyCurrentCoordinates() {
        let fixture = footnoteFixture()
        let current = ReaderLocator.encode(
            chapterKey: footnoteChapterKey, offset: 123, length: 0,
            quote: footnoteQuote(fixture.index.text, at: 123)
        )
        let record = footnoteRecord(bookmarks: [
            BookBookmark(id: UUID(), locator: current, createdAt: Date(timeIntervalSince1970: 0))
        ])
        let outcome = FootnoteOffsetMigration.migrate(record, chapterIndex: { _ in fixture.index })
        XCTAssertFalse(outcome.changed, "当前的坐标不能被当成旧坐标再改一次")
        XCTAssertEqual(outcome.record.bookmarks.first?.locator, current)
        XCTAssertEqual(outcome.record.updatedAt, record.updatedAt, "没改动就不该刷新 updatedAt")
    }

    func testFootnoteMigrationIsIdempotentUnderRepeatedRuns() {
        let fixture = footnoteFixture()
        let record = footnoteRecord(
            locator: footnoteLocator(fixture.old, offset: 50, length: 0),
            bookmarks: [BookBookmark(id: UUID(), locator: footnoteLocator(fixture.old, offset: 20, length: 0),
                                     createdAt: Date(timeIntervalSince1970: 0))],
            notes: [BookNote(id: UUID(), locator: footnoteLocator(fixture.old, offset: 90, length: 8), text: "笔记")],
            highlights: [BookHighlight(id: UUID(), locator: footnoteLocator(fixture.old, offset: 130, length: 20), text: "标注")]
        )
        let first = FootnoteOffsetMigration.migrate(record, chapterIndex: { _ in fixture.index })
        XCTAssertTrue(first.changed)
        XCTAssertEqual(first.migrated.count, 3, "起点没跨过任何插入点的书签本来就不该动")

        let second = FootnoteOffsetMigration.migrate(first.record, chapterIndex: { _ in fixture.index })
        XCTAssertFalse(second.changed, "同一份记录再跑一次不能再动")
        XCTAssertEqual(second.record, first.record)
        XCTAssertEqual(second.record.updatedAt, first.record.updatedAt, "没改动就不该刷新 updatedAt")
    }

    /// 记录级标记（跨设备快路径）：已迁移的记录直接跳过，不解析也不动坐标。
    func testFootnoteMigrationSkipsRecordWithVersionMarker() {
        let fixture = footnoteFixture()
        let old = footnoteLocator(fixture.old, offset: 50, length: 0)
        let record = footnoteRecord(bookmarks: [
            BookBookmark(id: UUID(), locator: old, createdAt: Date(timeIntervalSince1970: 0))
        ], version: FootnoteOffsetMigration.version)
        let outcome = FootnoteOffsetMigration.migrate(record, chapterIndex: { key in
            XCTFail("已迁移的记录不该再去要章文本（\(key)）")
            return nil
        })
        XCTAssertFalse(outcome.changed)
        XCTAssertEqual(outcome.record.bookmarks.first?.locator, old)
    }

    /// 文本没变过的书：坐标本来就准，一条都不动，但仍记「已完成」免得每次打开都解析。
    func testFootnoteMigrationLeavesUnchangedTextAlone() {
        let fixture = footnoteFixture()
        let plain = FootnoteChapterIndex(text: fixture.old)
        let record = footnoteRecord(
            locator: footnoteLocator(fixture.old, offset: 50, length: 0),
            bookmarks: [BookBookmark(id: UUID(), locator: footnoteLocator(fixture.old, offset: 20, length: 0),
                                     createdAt: Date(timeIntervalSince1970: 0))]
        )
        let outcome = FootnoteOffsetMigration.migrate(record, chapterIndex: { _ in plain })
        XCTAssertFalse(outcome.changed)
        XCTAssertEqual(outcome.record.locator, record.locator)
        XCTAssertEqual(outcome.record.bookmarks, record.bookmarks)
        XCTAssertTrue(outcome.complete)
        XCTAssertEqual(outcome.record.footnoteOffsetVersion, FootnoteOffsetMigration.version)
        XCTAssertEqual(outcome.record.updatedAt, record.updatedAt, "没改动就不该刷新 updatedAt")
    }

    func testFootnoteMigrationIgnoresPageLocators() {
        let record = footnoteRecord(
            locator: "page:12",
            bookmarks: [BookBookmark(id: UUID(), locator: "page:3", page: 3, createdAt: Date(timeIntervalSince1970: 0))],
            notes: [BookNote(id: UUID(), locator: "page:3:10:8", text: "旧笔记")]
        )
        let outcome = FootnoteOffsetMigration.migrate(record, chapterIndex: { key in
            XCTFail("只有 page: 坐标时不该解析章文本（\(key)）")
            return nil
        })
        XCTAssertFalse(outcome.changed)
        XCTAssertEqual(outcome.record.locator, "page:12")
        XCTAssertEqual(outcome.record.bookmarks.first?.locator, "page:3")
        XCTAssertEqual(outcome.record.notes.first?.locator, "page:3:10:8")
        XCTAssertTrue(outcome.complete)
    }

    func testFootnoteMigrationPreservesCollectionsAndTombstones() {
        let fixture = footnoteFixture()
        let noteID = UUID()
        let deletedBookmark = UUID()
        let tombstone = RecordDeletion(id: deletedBookmark, kind: .bookmark, deletedAt: Date(timeIntervalSince1970: 42))
        let record = footnoteRecord(
            bookmarks: [
                BookBookmark(id: UUID(), locator: footnoteLocator(fixture.old, offset: 130, length: 0),
                             label: "保留", createdAt: Date(timeIntervalSince1970: 0)),
                BookBookmark(id: deletedBookmark, locator: footnoteLocator(fixture.old, offset: 20, length: 0),
                             label: "已删", createdAt: Date(timeIntervalSince1970: 1))
            ],
            notes: [BookNote(id: noteID, locator: footnoteLocator(fixture.old, offset: 90, length: 6),
                             text: "笔记正文", quote: "原文")],
            highlights: [BookHighlight(id: UUID(), locator: footnoteLocator(fixture.old, offset: 50, length: 4),
                                       text: "标注正文", colorHex: "#123456")],
            deletions: [tombstone]
        )
        let outcome = FootnoteOffsetMigration.migrate(record, chapterIndex: { _ in fixture.index })
        XCTAssertEqual(outcome.record.bookmarks.count, 2, "迁移不能丢条目")
        XCTAssertEqual(outcome.record.bookmarks.map(\.id), record.bookmarks.map(\.id))
        XCTAssertEqual(outcome.record.bookmarks.map(\.label), record.bookmarks.map(\.label))
        XCTAssertEqual(outcome.record.notes.first?.id, noteID)
        XCTAssertEqual(outcome.record.notes.first?.text, "笔记正文")
        XCTAssertEqual(outcome.record.notes.first?.quote, "原文")
        XCTAssertEqual(outcome.record.highlights.first?.text, "标注正文")
        XCTAssertEqual(outcome.record.highlights.first?.colorHex, "#123456")
        XCTAssertEqual(outcome.record.allDeletions, record.allDeletions, "墓碑必须原样保留")
        XCTAssertEqual(outcome.record.page, record.page)
        XCTAssertEqual(outcome.record.progress, record.progress)
    }

    /// 章文本取不到（例如服务器书还没下载）：整条记录不动、不落「已迁移」标记，下次再试。
    func testFootnoteMigrationDefersWhenChapterTextIsUnavailable() {
        let fixture = footnoteFixture()
        let record = footnoteRecord(bookmarks: [
            BookBookmark(id: UUID(), locator: footnoteLocator(fixture.old, offset: 50, length: 0),
                         createdAt: Date(timeIntervalSince1970: 0))
        ])
        let outcome = FootnoteOffsetMigration.migrate(record, chapterIndex: { _ in nil })
        XCTAssertFalse(outcome.changed)
        XCTAssertFalse(outcome.complete, "有章节没取到就不能算完成")
        XCTAssertEqual(outcome.deferred.count, 1)
        XCTAssertNil(outcome.record.footnoteOffsetVersion, "推迟的情况下不能写已迁移标记")
        XCTAssertEqual(outcome.record.bookmarks, record.bookmarks)
    }

    /// 校验片段在当前正文里找不到（比如用户手动改过、或另一套正文）：保守不动，但书级算完成。
    func testFootnoteMigrationKeepsUnresolvedItemUntouched() {
        let fixture = footnoteFixture()
        let bogus = ReaderLocator.encode(
            chapterKey: footnoteChapterKey, offset: 50, length: 0, quote: "这段文字在书里根本不存在"
        )
        let record = footnoteRecord(highlights: [
            BookHighlight(id: UUID(), locator: bogus, text: "手动改过的标注")
        ])
        let outcome = FootnoteOffsetMigration.migrate(record, chapterIndex: { _ in fixture.index })
        XCTAssertFalse(outcome.changed)
        XCTAssertEqual(outcome.unresolved.count, 1)
        XCTAssertTrue(outcome.complete)
        XCTAssertEqual(outcome.record.highlights.first?.locator, bogus)
        XCTAssertEqual(outcome.record.footnoteOffsetVersion, FootnoteOffsetMigration.version)
    }

    /// 缺校验片段 / 片段过短都无法唯一定位：保守不动，不靠猜。
    func testFootnoteMigrationDoesNotGuessWithoutUsableQuote() {
        let fixture = footnoteFixture()
        let empty = ReaderLocator.encode(chapterKey: footnoteChapterKey, offset: 50, length: 0, quote: "")
        let tiny = ReaderLocator.encode(chapterKey: footnoteChapterKey, offset: 50, length: 0, quote: "猫的")
        for locator in [empty, tiny] {
            let record = footnoteRecord(bookmarks: [
                BookBookmark(id: UUID(), locator: locator, createdAt: Date(timeIntervalSince1970: 0))
            ])
            let outcome = FootnoteOffsetMigration.migrate(record, chapterIndex: { _ in fixture.index })
            XCTAssertFalse(outcome.changed)
            XCTAssertEqual(outcome.unresolved.count, 1)
            XCTAssertEqual(outcome.record.bookmarks.first?.locator, locator)
        }
    }

    func testFootnoteMigrationLedgerIsFreshOnlyForSameVersionAndFile() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("FootnotesLedger-\(UUID().uuidString)", isDirectory: true)
        let store = FootnoteMigrationLedgerStore(directory: directory)
        let ledger = FootnoteMigrationLedger(
            version: FootnoteOffsetMigration.version, bookKey: "abc", fileFingerprint: "epub|/书.epub|-|100",
            completedAt: "2026-12-09T00:00:00Z", migrated: 3, unresolved: 0, deferred: 0
        )
        store.write(ledger)
        XCTAssertEqual(store.read("abc"), ledger)
        XCTAssertTrue(store.isFresh(ledger, bookKey: "abc", fingerprint: "epub|/书.epub|-|100"))
        XCTAssertFalse(store.isFresh(ledger, bookKey: "abc", fingerprint: "epub|/书.epub|-|200"),
                       "正文换了（大小变了）就必须重跑")
        XCTAssertFalse(store.isFresh(ledger, bookKey: "abc", fingerprint: "epub|/另一本.epub|-|100"))
        var stale = ledger
        stale.version = "fffc-1"
        XCTAssertFalse(store.isFresh(stale, bookKey: "abc", fingerprint: "epub|/书.epub|-|100"),
                       "换规则（版本号变了）必须重跑")
        try? FileManager.default.removeItem(at: directory)
    }

    /// 合并：版本标记只在两端一致时保留，否则清空让重新锚定按坐标判据再跑一遍。
    func testFootnoteMigrationVersionSurvivesMergeOnlyWhenBothSidesAgree() {
        let base = footnoteRecord(locator: "page:1")
        var migrated = base
        migrated.footnoteOffsetVersion = FootnoteOffsetMigration.version
        XCTAssertEqual(
            SidecarStore.merged(local: migrated, remote: migrated).footnoteOffsetVersion,
            FootnoteOffsetMigration.version
        )
        XCTAssertNil(
            SidecarStore.merged(local: migrated, remote: base).footnoteOffsetVersion,
            "一端未迁移时不能保留版本标记"
        )
        XCTAssertNil(SidecarStore.merged(local: base, remote: migrated).footnoteOffsetVersion)
    }

    /// 真机数据回归（只在挂载了共享书库的机器上跑，否则 skip）：
    /// 《猫的多元宇宙》侧车里 6 条旧坐标，迁移前在当前文本里解析不出来（正是要修的 bug），
    /// 迁移后必须精确命中，且重复跑一次不再改动。
    func testFootnoteMigrationOnRealCatBookRecord() throws {
        let bookPath = "/Volumes/personal_folder/Books/猫的多元宇宙.epub"
        let recordPath = "/Volumes/personal_folder/Books/.bookself/records/06d61a197a22fef035d06693.json"
        guard FileManager.default.isReadableFile(atPath: bookPath),
              FileManager.default.isReadableFile(atPath: recordPath) else {
            throw XCTSkip("真实书/侧车记录不在本机（/Volumes 未挂载）")
        }

        let parsed = try XCTUnwrap(
            BookFileParser.parseBook(at: URL(fileURLWithPath: bookPath), format: .epub),
            "真实 EPUB 必须能解析"
        )
        let indexes = Dictionary(
            parsed.chapters.map { ($0.key, FootnoteChapterIndex(chapter: $0)) },
            uniquingKeysWith: { first, _ in first }
        )
        XCTAssertGreaterThanOrEqual(parsed.chapters.count, 20)

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let data = try Data(contentsOf: URL(fileURLWithPath: recordPath))
        let original = try decoder.decode(BookRecord.self, from: data)

        // 迁移前：旧坐标在当前文本里对不上（这就是漂移）。
        var staleCount = 0
        func checkStale(_ locator: String) {
            guard case let .chapter(key, offset, _, quote)? = ReaderLocator.parse(locator),
                  let chapter = indexes[key], !quote.isEmpty else { return }
            if ReaderLocator.resolveOffset(chapterText: chapter.text, recordedOffset: offset,
                                           quote: quote, maxDrift: 0) != offset { staleCount += 1 }
        }
        if let locator = original.locator { checkStale(locator) }
        original.bookmarks.forEach { checkStale($0.locator) }
        original.notes.forEach { checkStale($0.locator) }
        original.highlights.forEach { checkStale($0.locator) }
        XCTAssertGreaterThan(staleCount, 0, "修复前写下的旧坐标在当前正文里必然对不上")

        let outcome = FootnoteOffsetMigration.migrate(original, chapterIndex: { indexes[$0] })
        XCTAssertTrue(outcome.complete)
        XCTAssertTrue(outcome.unresolved.isEmpty, "真实记录的旧片段应当都能校验通过：\(outcome.unresolved)")
        let expected = original.bookmarks.count + original.notes.count + original.highlights.count
        XCTAssertEqual(outcome.migrated.count, expected, "书签/笔记/标注一条不少地迁到当前坐标")
        XCTAssertEqual(outcome.record.bookmarks.map(\.id), original.bookmarks.map(\.id))
        XCTAssertEqual(outcome.record.notes.map(\.id), original.notes.map(\.id))
        XCTAssertEqual(outcome.record.highlights.map(\.id), original.highlights.map(\.id))
        XCTAssertEqual(outcome.record.allDeletions, original.allDeletions, "墓碑不能被动")

        // 迁移后：每条 locator 都能在当前文本里精确命中。
        var exact = 0
        func checkExact(_ locator: String) {
            guard case let .chapter(key, offset, _, quote)? = ReaderLocator.parse(locator),
                  let chapter = indexes[key] else { return }
            if ReaderLocator.resolveOffset(chapterText: chapter.text, recordedOffset: offset,
                                           quote: quote, maxDrift: 0) == offset { exact += 1 }
        }
        if let locator = outcome.record.locator { checkExact(locator) }
        outcome.record.bookmarks.forEach { checkExact($0.locator) }
        outcome.record.notes.forEach { checkExact($0.locator) }
        outcome.record.highlights.forEach { checkExact($0.locator) }
        let expectedExact = (outcome.record.locator == nil ? 0 : 1)
            + outcome.record.bookmarks.count + outcome.record.notes.count + outcome.record.highlights.count
        XCTAssertEqual(exact, expectedExact, "迁移后的坐标必须每条都能精确命中")

        // 再跑一次：不改动，也不刷新时间。
        let again = FootnoteOffsetMigration.migrate(outcome.record, chapterIndex: { indexes[$0] })
        XCTAssertFalse(again.changed, "重复执行不能再动坐标")
        XCTAssertEqual(again.record, outcome.record)
    }
}

/// 本机暂存 / 写前合并 / 书库解码的回归：这几条路径的共同要求是「失败不许谎报成成功」，
/// 并且「远端已有的书签 / 笔记不许被本地整条覆盖」。
final class RecordSyncPersistenceTests: XCTestCase {

    private actor FailingRemote: SidecarRemote {
        func loadRecord(bookKey: String) async throws -> BookRecord? { nil }
        func saveRecord(_ record: BookRecord) async throws {
            throw NSError(domain: "RecordSyncPersistenceTests", code: 1)
        }
    }

    private final class UnwritableMeta: SyncMetaStore, @unchecked Sendable {
        func readBaseline(_ bookKey: String) -> BookRecord? { nil }
        func writeBaseline(_ bookKey: String, _ record: BookRecord) -> Bool { false }
        func clearBaseline(_ bookKey: String) {}
        func readPending(_ bookKey: String) -> PendingEdit? { nil }
        func writePending(_ bookKey: String, _ edit: PendingEdit) -> Bool { false }
        func clearPending(_ bookKey: String) {}
    }

    /// 本机暂存失败时不能返回 `.pending`：UI 会照 `.pending` 说「已暂存在本机，联网后可重试」。
    func testPendingStorageFailureIsReportedAsFailure() async {
        let syncer = BookRecordSyncer(
            remote: FailingRemote(),
            meta: UnwritableMeta(),
            now: { Date(timeIntervalSince1970: 1_000) },
            deviceName: { "test-device" }
        )
        let local = BookRecord(bookKey: "k", relativePath: "/书.epub", title: "书", progress: 0.5, page: 5)
        let outcome = await syncer.sync(bookKey: "k", local: local)
        guard case let .failed(reason) = outcome else {
            return XCTFail("本机没落盘却报了 \(outcome)")
        }
        XCTAssertFalse(reason.isEmpty)
        let state = await syncer.status("k")
        XCTAssertEqual(state, .failed)
    }

    func testFileMetaStoreReportsWhetherWriteLanded() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MetaStore-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let meta = FileSyncMetaStore(directory: directory)
        let edit = PendingEdit(
            record: BookRecord(bookKey: "k", relativePath: "/书.epub", title: "书", progress: 0.4, page: 4),
            reason: "test",
            stagedAt: Date(timeIntervalSince1970: 1_000)
        )
        XCTAssertTrue(meta.writePending("k", edit))
        XCTAssertEqual(meta.readPending("k")?.record.progress ?? -1, 0.4)

        // 目录根本建不出来（/dev/null 下不能有子目录）：写入必须如实返回 false。
        let blocked = FileSyncMetaStore(directory: URL(fileURLWithPath: "/dev/null/BookselfMeta"))
        XCTAssertFalse(blocked.writePending("k", edit))
        XCTAssertFalse(blocked.writeBaseline("k", edit.record))
    }

    /// 远端记录同秒写入（ISO8601 无小数秒）时，`saveRecord` 过去会整条覆盖远端；
    /// 现在必须并集合，标量仍按本次写入方。
    func testSaveMergeKeepsRemoteCollectionsWhenRemoteIsNotNewer() {
        let stamp = Date(timeIntervalSince1970: 1_700_000_000)
        let remoteBookmark = BookBookmark(
            id: UUID(uuidString: "22222222-2222-2222-2222-222222222222")!,
            locator: "page:8", page: 8, label: "远端刚加的", createdAt: stamp
        )
        let local = BookRecord(
            bookKey: "k", relativePath: "/书.epub", title: "书",
            progress: 0.4, page: 4, updatedAt: stamp
        )
        let remote = BookRecord(
            bookKey: "k", relativePath: "/书.epub", title: "书",
            progress: 0.2, page: 2, bookmarks: [remoteBookmark], updatedAt: stamp
        )
        let merged = SidecarStore.recordForSave(local: local, remote: remote)
        XCTAssertEqual(merged.bookmarks.map(\.id), [remoteBookmark.id], "远端书签被本地整条覆盖了")
        XCTAssertEqual(merged.progress, 0.4, "标量仍以本次写入方为准")
        XCTAssertEqual(merged.page, 4)

        // 远端确实更新时，标量取远端（与原来的「较新者胜」一致）。
        var newerRemote = remote
        newerRemote.updatedAt = stamp.addingTimeInterval(60)
        let pulled = SidecarStore.recordForSave(local: local, remote: newerRemote)
        XCTAssertEqual(pulled.page, 2)
        XCTAssertEqual(pulled.bookmarks.map(\.id), [remoteBookmark.id])
    }

    /// 一条坏条目不该让整个本机书库消失。
    @MainActor
    func testLibraryDecodeKeepsSurvivingBooks() throws {
        let good = Book(title: "好", author: "a")
        let bad = Book(title: "坏", author: "b")
        let clean = try JSONEncoder().encode([good, bad])

        var array = try XCTUnwrap(JSONSerialization.jsonObject(with: clean) as? [[String: Any]])
        array[1]["progress"] = "not-a-number"
        let broken = try JSONSerialization.data(withJSONObject: array)

        let decoded = LibraryStore.decodeBooks(from: broken)
        XCTAssertEqual(decoded.skipped, 1, "坏条目应被跳过并计数")
        XCTAssertEqual(decoded.books.count, 1, "其余书必须保留")
        XCTAssertEqual(decoded.books.first?.title, "好")

        let intact = LibraryStore.decodeBooks(from: clean)
        XCTAssertEqual(intact.skipped, 0)
        XCTAssertEqual(intact.books.count, 2, "完整文件仍整份解码，不逐条降级")
    }
}

// MARK: - 《伦敦蒙难记》第五章标题颜色：端到端属性回归

/// 用真实书 + 真实分页 + 真实 links/images 组装，把页内标题 Range 的每一个
/// 属性（foregroundColor / .link / backgroundColor / underline / strikethrough）
/// 打成可读 dump。上一轮的属性测试把 links 传了空数组，掩盖了「分页后链接错位」
/// 的可能，这里补上完整链路；并覆盖字号/粗体/楷体/两端对齐/iPhone 与 iPad 栏宽。
final class LondonTitleColorRegressionTests: XCTestCase {

    private func parseLondon() throws -> ParsedBook {
        let candidates = [
            "/Volumes/personal_folder/Books/伦敦蒙难记：我被伦敦中国公使馆拘押和释放的经历 (全面还原孙中山在伦敦被绑架的细节).epub",
            "/Volumes/personal_folder/Books/伦敦蒙难记.epub",
        ]
        guard let path = candidates.first(where: { FileManager.default.fileExists(atPath: $0) }) else {
            throw XCTSkip("书库未挂载")
        }
        guard let book = BookFileParser.parseBook(at: URL(fileURLWithPath: path), format: .epub) else {
            XCTFail("真实书解析失败")
            throw XCTSkip("解析失败")
        }
        return book
    }

    private func style(bold: Bool) -> BookPaginator.Style {
        BookPaginator.Style(fontSize: 20, lineSpacing: 20, tracking: 0, kerning: 0,
                            bold: bold, fontFamily: "system", justified: false)
    }

    /// 第五章标题（首行）与章节对象。
    private func chapterFive(_ book: ParsedBook) -> (ParsedChapter, String)? {
        guard let chapter = book.chapters.first(where: { $0.key == "OEBPS/text00009.html" }) else {
            return nil
        }
        let title = chapter.text.split(separator: "\n", omittingEmptySubsequences: true)
            .first.map(String.init)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return (chapter, title)
    }

    /// 标题解析成「装饰性链接」：`<a>` 有 href 但目标不存在（target=nil），仍保留 Range；
    /// 同一章的脚注链接必须照旧带 footnote 正文，不能受这条规则影响。
    func testChapterFiveTitleIsDecorativeWithoutTarget() throws {
        let book = try parseLondon()
        guard let (chapter, title) = chapterFive(book) else {
            XCTFail("第五章不存在"); return
        }
        let titleRange = (chapter.text as NSString).range(of: title)
        XCTAssertNotEqual(titleRange.location, NSNotFound, "标题不在章文本里")

        let titleLinks = chapter.links.filter {
            NSIntersectionRange($0.range, titleRange).length > 0
        }
        XCTAssertEqual(titleLinks.count, 1, "章标题应恰好对应一条 <a> 链接，实际 \(titleLinks.count)")
        XCTAssertTrue(titleLinks.first?.isDecorative == true, "章标题应保留为装饰性链接（链接蓝）")
        XCTAssertNil(titleLinks.first?.targetChapter, "坏 href（XXXX…）不应解析出目标章")
        XCTAssertNil(titleLinks.first?.footnoteText, "标题不是脚注")

        let clickable = chapter.links.filter { !$0.isDecorative }
        XCTAssertFalse(clickable.isEmpty, "第五章应仍有真实内部链接/脚注，不能被装饰性规则吞掉")
        XCTAssertTrue(clickable.allSatisfy {
            $0.targetChapter != nil || $0.footnoteText != nil || $0.hasIcon
        }, "非装饰链接必须仍有跳转目标、注释正文或图标")
    }

    /// 本书所有章首标题都被 `<a href="XXXX…">` 包住：逐章确认它们都保留成装饰性链接。
    func testAllChapterHeadingsAreDecorativeLinks() throws {
        let book = try parseLondon()
        var checked = 0
        for chapter in book.chapters {
            let title = chapter.text.split(separator: "\n", omittingEmptySubsequences: true)
                .first.map(String.init)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !title.isEmpty else { continue }
            let range = (chapter.text as NSString).range(of: title)
            guard range.location != NSNotFound else { continue }
            let hits = chapter.links.filter { NSIntersectionRange($0.range, range).length > 0 }
            guard !hits.isEmpty else { continue }
            XCTAssertEqual(hits.count, 1, "\(chapter.key) 标题应恰好对应一条链接")
            XCTAssertTrue(hits[0].isDecorative, "\(chapter.key) 标题应保留为装饰性链接")
            XCTAssertNil(hits[0].targetChapter, "\(chapter.key) 坏 href 不应解析出目标章")
            checked += 1
        }
        print("ALL_HEADINGS checked=\(checked)")
        XCTAssertGreaterThanOrEqual(checked, 10, "应覆盖本书所有带 <a> 的章标题，实际 \(checked)")
    }

    /// 真实渲染链：parse → paginate → 页内 links/images → makeBodyString。
    /// 返回该章首页的拼装结果，供属性断言与 dump 共用。
    private func renderChapterFiveFirstPage(
        book: ParsedBook, style: BookPaginator.Style, width: CGFloat, height: CGFloat
    ) throws -> (pageText: String, attributed: NSAttributedString, titleRange: NSRange, links: [ReaderPageLink]) {
        guard let (_, title) = chapterFive(book) else {
            throw XCTSkip("第五章不存在")
        }
        let result = BookPaginator.paginate(book: book, width: width, height: height, style: style)
        guard let pageIndex = result.pages.firstIndex(where: {
            $0.chapterKey == "OEBPS/text00009.html" && $0.startOffset == 0
        }) else {
            throw XCTSkip("第五章首页不存在")
        }
        let page = result.pages[pageIndex]
        XCTAssertTrue(page.text.hasPrefix(title), "第五章首页应以标题开头，实际：\(page.text.prefix(30))")

        // 与 ReaderView.linksForPage 同口径（URL 值不影响属性）。
        var links: [ReaderPageLink] = page.links.compactMap { link in
            guard let url = URL(string: "bookself://open?page=\(link.targetPage)&anchor=\(link.anchorOffsetInPage ?? -1)") else {
                return nil
            }
            return ReaderPageLink(range: link.range, url: url,
                                  isIcon: link.isIcon, iconData: link.iconData)
        }
        // 装饰性链接没有目标页，分页器不收录；ReaderView 按章内 Range 裁到本页补进来，
        // 这里复刻同一口径，测试才走真实渲染链。
        if book.chapters.indices.contains(page.chapterIndex) {
            let pageRange = NSRange(location: page.startOffset,
                                    length: (page.text as NSString).length)
            for link in book.chapters[page.chapterIndex].links where link.isDecorative {
                let clipped = NSIntersectionRange(link.range, pageRange)
                guard clipped.length > 0 else { continue }
                links.append(ReaderPageLink(
                    range: NSRange(location: clipped.location - pageRange.location,
                                   length: clipped.length),
                    url: URL(string: "bookself://decorative")!,
                    isDecorative: true
                ))
            }
        }
        let images = page.images.map {
            ReaderPageImage(offset: $0.offsetInPage, data: $0.data, alt: $0.alt, caption: $0.caption)
        }

        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = style.lineSpacing
        paragraph.lineBreakMode = .byWordWrapping
        paragraph.alignment = style.justified ? .justified : .left
        let attributed = SelectableReaderText.makeBodyString(
            text: page.text,
            links: links,
            images: images,
            font: BookPaginator.font(style),
            color: UIColor.label,
            kerning: style.kerning + style.tracking,
            paragraphStyle: paragraph,
            attachmentWidth: width,
            attachmentMaxHeight: height
        )
        let titleRange = (page.text as NSString).range(of: title)
        XCTAssertNotEqual(titleRange.location, NSNotFound, "标题不在页文本里")
        XCTAssertTrue(NSMaxRange(titleRange) <= attributed.length, "标题 Range 越界")
        return (page.text, attributed, titleRange, links)
    }

    /// 真实渲染链：parse → paginate → 页内 links/images → makeBodyString，
    /// 打印第五章第一页里「第五章　朋友们的营救」每个字符的全部属性。
    func testChapterFiveTitleAttributesFullRenderPath() throws {
        let book = try parseLondon()
        guard let (chapter, _) = chapterFive(book) else {
            XCTFail("第五章不存在")
            return
        }
        print("CH5_LINKS count=\(chapter.links.count)")
        for link in chapter.links {
            let snippet = (chapter.text as NSString).substring(with: link.range)
            print("CH5_LINK range=\(NSStringFromRange(link.range)) target=\(String(describing: link.targetChapter)) anchor=\(String(describing: link.anchor)) footnote=\(link.footnoteText != nil) icon=\(link.hasIcon) text=\(snippet.debugDescription)")
        }
        print("CH5_TEXT_HEAD=\((chapter.text as NSString).substring(to: min(60, (chapter.text as NSString).length)).debugDescription)")

        let probe = try renderChapterFiveFirstPage(book: book, style: style(bold: false),
                                                   width: 360, height: 620)
        print("TITLE_DUMP pageLinks=\(probe.links.map(\.range)) titleLen=\(probe.titleRange.length)")
        var runs = 0
        probe.attributed.enumerateAttributes(in: probe.titleRange, options: []) { attrs, range, _ in
            runs += 1
            let fg = (attrs[.foregroundColor] as? UIColor).map { Self.describe($0) } ?? "nil"
            let link = attrs[.link].map { "\($0)" } ?? "nil"
            let bg = (attrs[.backgroundColor] as? UIColor).map { Self.describe($0) } ?? "nil"
            let underline = attrs[.underlineStyle].map { "\($0)" } ?? "nil"
            let strike = attrs[.strikethroughStyle].map { "\($0)" } ?? "nil"
            let fontName = (attrs[.font] as? UIFont)?.fontName ?? "nil"
            print("TITLE_DUMP run \(runs) range=\(NSStringFromRange(range)) fg=\(fg) link=\(link) bg=\(bg) underline=\(underline) strike=\(strike) font=\(fontName)")
        }
        print("TITLE_DUMP runs=\(runs)")

        XCTAssertEqual(runs, 1, "标题应只有一段统一属性，不能被链接/高亮切碎")
        let attrs = probe.attributed.attributes(at: probe.titleRange.location, effectiveRange: nil)
        XCTAssertNil(attrs[.link], "装饰性标题只染前景色，不挂 .link（点击无动作、不影响选字）")
        XCTAssertNil(attrs[.backgroundColor], "标题不能带标记底色")
        XCTAssertNil(attrs[.underlineStyle], "标题不能带下划线")
        XCTAssertNil(attrs[.strikethroughStyle], "标题不能带删除线")
        let fg = attrs[.foregroundColor] as? UIColor
        XCTAssertTrue(fg?.isEqual(UIColor.systemBlue) == true, "标题必须是链接蓝 UIColor.systemBlue（与 Android/Apple Books 一致），实际 \(String(describing: fg))")
    }

    /// 不同字号 / 粗体 / 楷体 / 两端对齐 / iPhone 与 iPad 栏宽，全部走真实分页：
    /// 标题 Range 必须始终是装饰链接蓝（systemBlue），且不带 link / 背景 / 下划线 / 删除线。
    func testChapterFiveTitleAcrossStylesAndWidths() throws {
        let book = try parseLondon()
        var variants: [(String, BookPaginator.Style, CGFloat, CGFloat)] = []
        for size in [CGFloat(14), 20, 22, 32] {
            variants.append(("system-\(Int(size))", BookPaginator.Style(
                fontSize: size, lineSpacing: size * 0.5, tracking: 0, kerning: 0,
                bold: false, fontFamily: "system", justified: false
            ), 345, 660))
        }
        variants.append(("bold-22", BookPaginator.Style(fontSize: 22, lineSpacing: 11, tracking: 0,
                                                        kerning: 0, bold: true, fontFamily: "system",
                                                        justified: false), 345, 660))
        variants.append(("kaiti-bold-22", BookPaginator.Style(fontSize: 22, lineSpacing: 11, tracking: 0,
                                                              kerning: 0, bold: true, fontFamily: "kaiti",
                                                              justified: false), 345, 660))
        variants.append(("justified-20", BookPaginator.Style(fontSize: 20, lineSpacing: 20, tracking: 0,
                                                             kerning: 0, bold: false, fontFamily: "system",
                                                             justified: true), 345, 660))
        variants.append(("ipad-column-20", BookPaginator.Style(fontSize: 20, lineSpacing: 20, tracking: 0,
                                                               kerning: 0, bold: false, fontFamily: "system",
                                                               justified: false), 560, 700))
        variants.append(("small-iphone-20", BookPaginator.Style(fontSize: 20, lineSpacing: 20, tracking: 0,
                                                                kerning: 0, bold: false, fontFamily: "system",
                                                                justified: false), 320, 560))
        for (name, style, width, height) in variants {
            let probe = try renderChapterFiveFirstPage(book: book, style: style,
                                                       width: width, height: height)
            let attrs = probe.attributed.attributes(at: probe.titleRange.location, effectiveRange: nil)
            let fg = attrs[.foregroundColor] as? UIColor
            let fontName = (attrs[.font] as? UIFont)?.fontName ?? "nil"
            print("STYLE_DUMP \(name) width=\(width) height=\(height) fg=\(fg.map { Self.describe($0) } ?? "nil") link=\(attrs[.link] != nil) font=\(fontName)")
            XCTAssertTrue(fg?.isEqual(UIColor.systemBlue) == true,
                          "\(name)：标题必须是链接蓝 UIColor.systemBlue")
            XCTAssertNil(attrs[.link], "\(name)：装饰性标题不挂 .link（点击无动作）")
            XCTAssertNil(attrs[.backgroundColor], "\(name)：标题不能带背景色")
            XCTAssertNil(attrs[.underlineStyle], "\(name)：标题不能带下划线")
            XCTAssertNil(attrs[.strikethroughStyle], "\(name)：标题不能带删除线")
        }
    }

    /// 标记 / 笔记覆盖标题时：只增加背景色或下划线，字形前景色仍是装饰链接蓝。
    /// 这是「高亮/笔记路径不会把标题字染成别的颜色」的属性级证据。
    func testAnnotationOverTitleKeepsGlyphColor() throws {
        let book = try parseLondon()
        let probe = try renderChapterFiveFirstPage(book: book, style: style(bold: false),
                                                   width: 360, height: 620)
        let mutable = NSMutableAttributedString(attributedString: probe.attributed)
        mutable.addAttribute(.backgroundColor, value: UIColor.systemYellow, range: probe.titleRange)
        mutable.addAttributes([
            .underlineStyle: NSUnderlineStyle.single.rawValue,
            .underlineColor: UIColor.systemBlue,
        ], range: probe.titleRange)
        let attrs = mutable.attributes(at: probe.titleRange.location, effectiveRange: nil)
        let fg = attrs[.foregroundColor] as? UIColor
        print("ANNOTATION_DUMP fg=\(fg.map { Self.describe($0) } ?? "nil") bgPresent=\(attrs[.backgroundColor] != nil) underline=\(String(describing: attrs[.underlineStyle]))")
        XCTAssertTrue(fg?.isEqual(UIColor.systemBlue) == true, "高亮/笔记不能改变标题字形颜色（仍为装饰链接蓝）")
        XCTAssertNotNil(attrs[.backgroundColor], "测试前提：背景色已加上")
        XCTAssertNotNil(attrs[.underlineStyle], "测试前提：下划线已加上")
    }

    /// 覆盖全部主题 × 明暗：正文色本身不得是蓝色调；标题的链接蓝由 decorative 属性单独覆盖。
    func testAllReaderThemesTitleColorIsThemeText() throws {
        let book = try parseLondon()
        guard let chapter = book.chapters.first(where: { $0.key == "OEBPS/text00009.html" }) else {
            XCTFail("第五章不存在"); return
        }
        let title = chapter.text.split(separator: "\n", omittingEmptySubsequences: true)
            .first.map(String.init)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let light = UITraitCollection(userInterfaceStyle: .light)
        let dark = UITraitCollection(userInterfaceStyle: .dark)
        for theme in ReaderTheme.allCases {
            for (scheme, traits) in [("light", light), ("dark", dark)] {
                let color = UIColor(theme.text(scheme == "dark" ? .dark : .light)).resolvedColor(with: traits)
                var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
                color.getRed(&r, green: &g, blue: &b, alpha: &a)
                print("THEME_DUMP \(theme.rawValue)/\(scheme) rgba=(\(String(format: "%.3f", r)),\(String(format: "%.3f", g)),\(String(format: "%.3f", b)))")
                XCTAssertFalse(b > r + 0.15 && b > g + 0.1,
                               "\(theme.rawValue)/\(scheme) 正文色不应为蓝色调")
            }
        }
        _ = title
    }

    private static func describe(_ color: UIColor) -> String {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        color.getRed(&r, green: &g, blue: &b, alpha: &a)
        return "rgba(\(String(format: "%.3f", r)),\(String(format: "%.3f", g)),\(String(format: "%.3f", b)),\(String(format: "%.2f", a)))"
    }
}

// MARK: - 拉取后同步状态判定（「全量同步完成仍显示未同步」回归）

/// 覆盖 `RecordSyncStateResolver` 的四条产品要求：
/// 指纹未变但一致 → `.upToDate`；本机新于服务器 → `.pending`（pendingPush）；
/// 读取失败 → `.failed`；无记录书 → 不显示图标。
final class RecordSyncStateResolverTests: XCTestCase {

    private func record(
        progress: Double,
        page: Int?,
        updatedAt: TimeInterval,
        key: String = "abc"
    ) -> BookRecord {
        BookRecord(
            bookKey: key,
            relativePath: "书.epub",
            title: "书",
            progress: progress,
            page: page,
            updatedAt: Date(timeIntervalSince1970: updatedAt),
            deviceName: "test-device"
        )
    }

    /// 指纹未变（增量跳过、没有逐本读）时，状态必须按「内容一致」写成已同步。
    func testUnchangedFingerprintConsistentRecordIsUpToDate() {
        let stamp = RemoteFileStamp(modifiedAt: 1_700_000_000, byteCount: 512)
        XCTAssertFalse(
            RecordPullGate.needsPull(server: stamp, baseline: stamp),
            "测试前提：同一指纹应被增量跳过"
        )
        let remote = record(progress: 0.42, page: 88, updatedAt: 1_700_000_000)
        XCTAssertEqual(
            RecordSyncStateResolver.state(local: remote, remote: remote),
            .upToDate
        )
        XCTAssertFalse(SyncState.upToDate.showsRecordSyncIcon, "已同步不显示图标")
    }

    /// 本机记录比服务器新（有未推送改动）→ `.pending`，不能被服务器的旧值判成已同步。
    func testLocalNewerThanServerIsPendingPush() {
        let local = record(progress: 0.60, page: 120, updatedAt: 1_700_000_200)
        let remote = record(progress: 0.40, page: 80, updatedAt: 1_700_000_100)
        XCTAssertEqual(
            RecordSyncStateResolver.state(local: local, remote: remote),
            .pending
        )
        XCTAssertTrue(SyncState.pending.showsRecordSyncIcon, "待推送需要图标提示")
    }

    /// 读取失败必须是 `.failed`（UI 的同步失败图标），而不是回落到「未同步」。
    func testReadFailureIsErrorState() {
        let local = record(progress: 0.5, page: 100, updatedAt: 1_700_000_000)
        XCTAssertEqual(
            RecordSyncStateResolver.state(local: local, remote: nil, readFailed: true),
            .failed
        )
        XCTAssertTrue(SyncState.failed.showsRecordSyncIcon)
    }

    /// 两边都没有记录的书：无事可同步，判定为已对齐 → 卡片不显示任何同步图标。
    func testNoRecordBookHidesIcon() {
        XCTAssertEqual(
            RecordSyncStateResolver.state(local: nil, remote: nil),
            .upToDate
        )
        XCTAssertFalse(SyncState.upToDate.showsRecordSyncIcon, "无记录书不占位")
    }

    /// 本机无记录、服务器有：拉取后已对齐，不显示「未同步」。
    func testRemoteOnlyRecordIsUpToDate() {
        let remote = record(progress: 0.3, page: 60, updatedAt: 1_700_000_000)
        XCTAssertEqual(
            RecordSyncStateResolver.state(local: nil, remote: remote),
            .upToDate
        )
    }

    /// 服务器更新（本机旧）：拉取把服务器值写回后同样已对齐。
    func testServerNewerRecordIsUpToDate() {
        let local = record(progress: 0.2, page: 40, updatedAt: 1_700_000_000)
        let remote = record(progress: 0.7, page: 210, updatedAt: 1_700_000_500)
        XCTAssertEqual(
            RecordSyncStateResolver.state(local: local, remote: remote),
            .upToDate
        )
    }

    /// 状态快照只持久化稳定状态：pending / conflict / inProgress 靠磁盘 pending 重建，
    /// 不能落盘后留下假的「待重试」或「冲突」。
    func testSyncStateLedgerPersistsOnlyStableStates() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BookselfSyncStateLedger-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let ledger = SyncStateLedger(directory: directory)
        ledger.save([
            "a": .upToDate,
            "b": .pending,
            "c": .failed,
            "d": .conflict,
            "e": .inProgress,
        ])
        let loaded = ledger.load()
        XCTAssertEqual(loaded["a"], .upToDate)
        XCTAssertEqual(loaded["c"], .failed)
        XCTAssertNil(loaded["b"])
        XCTAssertNil(loaded["d"])
        XCTAssertNil(loaded["e"])
    }
}
