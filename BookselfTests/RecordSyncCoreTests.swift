import XCTest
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
        var overrideOnLoadCall: Int?
        var overrideRecord: BookRecord?

        init(current: BookRecord? = nil) { self.current = current }

        func loadRecord(bookKey: String) async throws -> BookRecord? {
            if let failOnLoad { throw failOnLoad }
            loadCount += 1
            if loadCount == overrideOnLoadCall, let overrideRecord { current = overrideRecord }
            return current
        }

        func saveRecord(_ record: BookRecord) async throws {
            if let failOnSave { throw failOnSave }
            saveCount += 1
            current = record
        }

        func setFailOnSave(_ error: Error?) { failOnSave = error }
        func setFailOnLoad(_ error: Error?) { failOnLoad = error }
        func setOverride(onLoadCall call: Int, record: BookRecord) {
            overrideOnLoadCall = call
            overrideRecord = record
        }
    }

    private final class MemMeta: SyncMetaStore, @unchecked Sendable {
        var bases: [String: BookRecord] = [:]
        var pendings: [String: PendingEdit] = [:]
        func readBaseline(_ bookKey: String) -> BookRecord? { bases[bookKey] }
        func writeBaseline(_ bookKey: String, _ record: BookRecord) { bases[bookKey] = record }
        func clearBaseline(_ bookKey: String) { bases[bookKey] = nil }
        func readPending(_ bookKey: String) -> PendingEdit? { pendings[bookKey] }
        func writePending(_ bookKey: String, _ edit: PendingEdit) { pendings[bookKey] = edit }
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
            onState: recorder.map { rec in
                { _, state in rec.states.append(state) }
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
}
