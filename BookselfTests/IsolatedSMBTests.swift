import XCTest
@testable import Bookself

final class IsolatedSMBTests: XCTestCase {
    func testReadingTimeAndProgressOverLoopbackSMB() async throws {
        guard ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"] != nil,
              ProcessInfo.processInfo.environment["BOOKSELF_LOOPBACK_SMB"] == "1" else {
            throw XCTSkip("Set BOOKSELF_LOOPBACK_SMB=1 in the simulator test environment to use the isolated SMB fixture")
        }
        var settings = ServerSettings()
        settings.host = "127.0.0.1"
        settings.port = 14467
        settings.share = "BOOKS"
        settings.username = "bookself-verifier"
        settings.folderPath = "/sandbox"
        let password = "loopback-fixture"
        let env = ProcessInfo.processInfo.environment
        if let host = env["BOOKSELF_TEST_NAS_HOST"] {
            settings.host = host
            settings.port = 445
            settings.share = "personal_folder"
            settings.username = "DKNAS"
            settings.folderPath = try XCTUnwrap(env["BOOKSELF_TEST_NAS_FOLDER"])
            XCTAssertTrue(settings.folderPath.hasPrefix("/Books/Bookself-Sync-Verification-"))
            guard settings.folderPath.hasPrefix("/Books/Bookself-Sync-Verification-") else { return }
        }
        let secret: String
        if settings.port == 445 {
            let secretFile = URL(fileURLWithPath: try XCTUnwrap(env["BOOKSELF_TEST_NAS_SECRET_FILE"]))
            secret = try String(contentsOf: secretFile, encoding: .utf8).trimmingCharacters(in: .newlines)
        } else {
            secret = password
        }
        let client = SMBClient(settings: settings, password: secret)
        let folder = settings.folderPath
        _ = try await client.list(folder)
        let day = "2040-12-01"
        if let interopKey = env["BOOKSELF_TEST_NAS_INTEROP_KEY"] {
            XCTAssertEqual(interopKey.range(of: "^[0-9a-f]{24}$", options: .regularExpression)?.isEmpty, false)
            let sidecar = SidecarStore(client: client, folderPath: folder)
            let record = try await sidecar.loadRecord(bookKey: interopKey)
            XCTAssertEqual(record?.page, 11)
            XCTAssertEqual(record?.locator, ReaderLocator.encode(chapterKey: "Text/Chapter 1.xhtml", offset: 124, length: 0, quote: "双端验证：下一页"))
            let totals = try await ReadingTimeSync.run(settings: settings, password: secret, id: "ios-fixture", days: [day: 60])
            XCTAssertEqual(totals[day], 40)
            return
        }
        let a = UUID().uuidString.lowercased()
        let b = UUID().uuidString.lowercased()
        let peerPath = "\(folder)/.bookself/reading-time-v1/\(a).json"
        let ownPath = "\(folder)/.bookself/reading-time-v1/\(b).json"
        let path = "\(folder)/\(UUID().uuidString).epub"
        let key = SidecarStore.bookKey(forRelativePath: path)
        let sidecar = SidecarStore(client: client, folderPath: folder)
        let received: [String: Double]
        var stage = "first device upload"
        do {
            stage = "lookup fixture directory"
            try await client.createDirectory("\(folder)/.bookself/reading-time-v1")
            stage = "raw SMB write"
            try await client.write(Data("{\"2040-12-01\":60}".utf8), to: peerPath)
            stage = "raw SMB read-back"
            let raw = try await client.data(at: peerPath)
            XCTAssertEqual(try JSONDecoder().decode([String: Int].self, from: raw)[day], 60)
            stage = "first device upload"
            _ = try await ReadingTimeSync.run(settings: settings, password: secret, id: a, days: [day: 60])
            stage = "same device retry"
            _ = try await ReadingTimeSync.run(settings: settings, password: secret, id: a, days: [day: 60])
            stage = "second device upload and peer read"
            received = try await ReadingTimeSync.run(settings: settings, password: secret, id: b, days: [day: 40])
            XCTAssertEqual(received[day], 60)
            stage = "reading record round trip"
            var record = BookRecord(bookKey: key, relativePath: path, title: "Synthetic EPUB")
            record.page = 8
            record.progress = 0.4
            record.locator = "page:8"
            try await sidecar.saveRecord(record)
            let loaded = try await sidecar.loadRecord(bookKey: key)
            XCTAssertEqual(loaded?.page, 8)
            XCTAssertEqual(loaded?.progress, 0.4)
            stage = "conflict round trip"
            let metaDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: metaDir) }
            let meta = FileSyncMetaStore(directory: metaDir)
            let baseline = try XCTUnwrap(loaded)
            meta.writeBaseline(key, baseline)
            let syncer = BookRecordSyncer(remote: sidecar, meta: meta)
            var local = baseline
            local.page = 10
            local.progress = 0.5
            local.locator = ReaderLocator.encode(chapterKey: "Text/Chapter 1.xhtml", offset: 100, length: 0, quote: "双端验证：续读")
            var remote = baseline
            remote.page = 12
            remote.progress = 0.6
            remote.locator = "page:12"
            try await sidecar.saveRecord(remote)
            guard case .conflict = await syncer.sync(bookKey: key, local: local) else {
                return XCTFail("Expected divergent progress to enter conflict")
            }
            let beforeResolution = try await sidecar.loadRecord(bookKey: key)
            XCTAssertEqual(beforeResolution?.page, 12)
            guard case .synchronized = await syncer.resolveConflict(bookKey: key, local: local, choice: .keepLocal) else {
                return XCTFail("Expected keep-local to synchronize")
            }
            let resolved = try await sidecar.loadRecord(bookKey: key)
            XCTAssertEqual(resolved?.page, 10)
        } catch {
            try? await client.removeFile(peerPath)
            try? await client.removeFile(ownPath)
            XCTFail("\(stage): \(error)")
            return
        }
        try? await client.removeFile(peerPath)
        try? await client.removeFile(ownPath)
    }
}

/// P1-1：`writeAtomically` 失败分支的决策表（纯逻辑，不需要 SMB fixture）。
///
/// 不变量：只有确认读到旧内容才允许删目标；读超时禁止继续写；删旧/二次改名失败必须写回。
final class AtomicWritePolicyTests: XCTestCase {
    private let previous = Data("{\"reading\":1}".utf8)

    // previous nil：服务器明确 notFound（首次写），rename 失败不得删目标。
    func testMissingPreviousIsNotTreatedAsRestorable() {
        XCTAssertFalse(AtomicWritePolicy.shouldAbortBeforeWrite(.missing))
        XCTAssertEqual(AtomicWritePolicy.fallback(for: .missing, moveFailed: false), .complete)
        XCTAssertEqual(AtomicWritePolicy.fallback(for: .missing, moveFailed: true), .abortKeepingTarget)
        XCTAssertEqual(AtomicWritePolicy.recovery(after: .deleteTarget, prior: .missing), .keepTarget)
        XCTAssertEqual(AtomicWritePolicy.recovery(after: .retryMove, prior: .missing), .keepTarget)
    }

    // 读超时：无法确认旧内容 → 写之前就中止，且任何分支都不删目标。
    func testReadTimeoutAbortsAndNeverDeletesTarget() {
        XCTAssertTrue(AtomicWritePolicy.shouldAbortBeforeWrite(.failed))
        XCTAssertEqual(AtomicWritePolicy.fallback(for: .failed, moveFailed: true), .abortKeepingTarget)
        XCTAssertEqual(AtomicWritePolicy.recovery(after: .deleteTarget, prior: .failed), .keepTarget)
        XCTAssertEqual(AtomicWritePolicy.recovery(after: .retryMove, prior: .failed), .keepTarget)
    }

    // move 成功：没有回滚动作。
    func testSuccessfulMoveNeedsNoFallback() {
        XCTAssertFalse(AtomicWritePolicy.shouldAbortBeforeWrite(.content(previous)))
        XCTAssertEqual(AtomicWritePolicy.fallback(for: .content(previous), moveFailed: false), .complete)
    }

    // move 失败：确认过旧内容才允许「删旧再改名」。
    func testFailedMoveWithConfirmedPreviousAllowsDeleteThenRetry() {
        XCTAssertEqual(AtomicWritePolicy.fallback(for: .content(previous), moveFailed: true), .deleteTargetThenRetry)
    }

    // 删旧失败：必须能写回旧内容（服务器可能已删掉目标）。
    func testDeleteTargetFailureRestoresPreviousContent() {
        XCTAssertEqual(
            AtomicWritePolicy.recovery(after: .deleteTarget, prior: .content(previous)),
            .restore(previous)
        )
    }

    // 删旧成功但二次 rename 失败：必须写回旧内容，否则主记录消失。
    func testRetryMoveFailureRestoresPreviousContent() {
        XCTAssertEqual(
            AtomicWritePolicy.recovery(after: .retryMove, prior: .content(previous)),
            .restore(previous)
        )
    }
}
