import Foundation
import XCTest
@testable import Bookself

// MARK: - 串行闸门状态机

/// 回归：后台→前台闪退的根因之一是 `disconnectShare` 与在飞读请求并发。
/// `SMBOperationGate` 是 SMBClient 里唯一允许进入 AMSMB2 manager 的入口：
/// 同一时刻只能有一个读/写/连接/断开，后续调用必须等前一个结束。
///
/// 类名与文件名 `SMBClientConcurrencyTests.swift` 一致，`-only-testing:
/// BookselfTests/SMBClientConcurrencyTests` 才能真的选中测试（旧类名
/// `SMBOperationGateTests` 会让选择器执行 0 个测试却打印 TEST SUCCEEDED）。
final class SMBClientConcurrencyTests: XCTestCase {
    func testGateSerializesConcurrentOperations() async {
        let gate = SMBOperationGate()
        let probe = ConcurrencyProbe()

        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    await gate.acquire()
                    await probe.enter()
                    try? await Task.sleep(nanoseconds: 10_000_000)
                    await probe.leave()
                    gate.release()
                }
            }
        }

        let maxActive = await probe.maxActive
        XCTAssertEqual(maxActive, 1, "同一 SMBClient 上不允许两个 AMSMB2 操作并行")
    }

    func testDisconnectWaitsUntilInFlightReadFinishes() async {
        let gate = SMBOperationGate()
        let order = EventOrder()

        let readTask = Task {
            await gate.acquire()
            await order.record("read-enter")
            try? await Task.sleep(nanoseconds: 150_000_000)
            await order.record("read-exit")
            gate.release()
        }
        await waitUntilBusy(gate)

        let disconnectTask = Task {
            await gate.acquire()
            await order.record("disconnect-enter")
            gate.release()
        }

        // 读还占着闸门时，断开绝不能进入。
        try? await Task.sleep(nanoseconds: 40_000_000)
        let whileReading = await order.snapshot()
        XCTAssertFalse(whileReading.contains("disconnect-enter"), "disconnectShare 必须等在飞读结束")
        XCTAssertEqual(gate.inFlightCount, 1)

        _ = await readTask.value
        _ = await disconnectTask.value

        let final = await order.snapshot()
        XCTAssertEqual(final, ["read-enter", "read-exit", "disconnect-enter"])
        XCTAssertEqual(gate.inFlightCount, 0)
        XCTAssertFalse(gate.isBusy)
    }

    func testQueuedOperationsRunInFIFOOrder() async {
        let gate = SMBOperationGate()
        let order = EventOrder()

        var tasks: [Task<Void, Never>] = []
        for index in 0..<3 {
            tasks.append(Task {
                await gate.acquire()
                await order.record("op-\(index)")
                try? await Task.sleep(nanoseconds: 5_000_000)
                gate.release()
            })
            // 让每个任务先进入闸门等待队列，固定入队顺序。
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
        for task in tasks { _ = await task.value }

        let final = await order.snapshot()
        XCTAssertEqual(final, ["op-0", "op-1", "op-2"])
    }

    func testSecondAcquireDoesNotOverlapFirst() async {
        let gate = SMBOperationGate()
        let order = EventOrder()

        await gate.acquire()
        await order.record("first")

        let second = Task {
            await gate.acquire()
            await order.record("second")
            gate.release()
        }
        try? await Task.sleep(nanoseconds: 30_000_000)
        let before = await order.snapshot()
        XCTAssertEqual(before, ["first"], "第一个持有者未 release 前，第二个操作必须等待")

        gate.release()
        _ = await second.value
        let after = await order.snapshot()
        XCTAssertEqual(after, ["first", "second"])
    }

    private func waitUntilBusy(_ gate: SMBOperationGate) async {
        for _ in 0..<200 {
            if gate.isBusy { return }
            try? await Task.sleep(nanoseconds: TaskSleepQuantum.nanoseconds)
        }
        XCTFail("读操作未在预期时间内取得闸门")
    }
}

// MARK: - 连接退役策略

/// 回归：AMSMB2 4.0.3 的 `wait_for_reply` 超时/断线时会把 Swift 栈上的
/// `CBData` 指针留在未完成 PDU 上。发生过传输层错误的连接不能再被
/// `disconnectShare`/下一次操作 service，只能整条隔离退役。
final class SMBConnectionRetirePolicyTests: XCTestCase {
    func testTransportErrorsRetireTheWholeConnection() {
        let transportCodes: [POSIXErrorCode] = [
            .ETIMEDOUT, .ENOTCONN, .ECONNRESET, .EPIPE, .EBADF, .ECONNREFUSED,
            .ECONNABORTED, .ENETDOWN, .ENETRESET, .EHOSTUNREACH, .ENETUNREACH, .EIO,
        ]
        for code in transportCodes {
            XCTAssertTrue(
                SMBClient.shouldRetireConnection(after: POSIXError(code)),
                "\(code) 属于传输层错误，必须整条连接退役"
            )
        }
    }

    func testRetryBackoffGrowsAndCaps() {
        XCTAssertEqual(SMBClient.retryDelay(afterFailureCount: 0), 0)
        XCTAssertEqual(SMBClient.retryDelay(afterFailureCount: 1), 2)
        XCTAssertEqual(SMBClient.retryDelay(afterFailureCount: 2), 5)
        XCTAssertEqual(SMBClient.retryDelay(afterFailureCount: 3), 15)
        XCTAssertEqual(SMBClient.retryDelay(afterFailureCount: 4), 30)
        XCTAssertEqual(SMBClient.retryDelay(afterFailureCount: 5), 60)
        XCTAssertEqual(SMBClient.retryDelay(afterFailureCount: 99), 60, "退避上限 60 秒，不会无限增长")
    }

    func testFileLevelErrorsKeepTheConnection() {
        XCTAssertFalse(SMBClient.shouldRetireConnection(after: POSIXError(.ENOENT)))
        XCTAssertFalse(SMBClient.shouldRetireConnection(after: POSIXError(.EEXIST)))
        XCTAssertFalse(SMBClient.shouldRetireConnection(after: SMBClientError.notFound("/missing.json")))
    }

    /// P0-1 的判定层：`disconnectShare` 失败时 AMSMB2 保留 `client`，释放 manager
    /// 会触发 `SMB2Client.deinit` 的二次 disconnect。任何 disconnect 失败都只能退役。
    func testFailedDisconnectAlwaysRetires() {
        XCTAssertEqual(ConnectionDisposal.afterFailedDisconnect(POSIXError(.ETIMEDOUT)), .retire)
        XCTAssertEqual(ConnectionDisposal.afterFailedDisconnect(POSIXError(.ENOTCONN)), .retire)
        XCTAssertEqual(ConnectionDisposal.afterFailedDisconnect(SMBClientError.notFound("/x")), .retire)
        XCTAssertEqual(ConnectionDisposal.afterFailedDisconnect(POSIXError(.ECANCELED)), .retire)
    }

    /// 建连失败才区分：传输层错误退役；服务器已回应的配置类错误可安全释放。
    func testFailedConnectOnlyRetiresTransportErrors() {
        XCTAssertEqual(ConnectionDisposal.afterFailedConnect(POSIXError(.ETIMEDOUT)), .retire)
        XCTAssertEqual(ConnectionDisposal.afterFailedConnect(POSIXError(.ECONNREFUSED)), .retire)
        XCTAssertEqual(ConnectionDisposal.afterFailedConnect(POSIXError(.ENOENT)), .release)
        XCTAssertEqual(ConnectionDisposal.afterFailedConnect(SMBClientError.authenticationFailed("bad")), .release)
        XCTAssertEqual(ConnectionDisposal.forStatelessManager(), .release)
    }

    func testRetiredConnectionBinHasExplicitLimit() {
        XCTAssertEqual(SMBClient.retiredConnectionLimit, RetiredConnectionBinPolicy.limit)
        XCTAssertGreaterThan(SMBClient.retiredConnectionLimit, 0)
        XCTAssertFalse(RetiredConnectionBinPolicy.isSaturated(count: 0))
        XCTAssertFalse(
            RetiredConnectionBinPolicy.isSaturated(count: RetiredConnectionBinPolicy.limit - 1),
            "上限前一条仍允许新建连接"
        )
        XCTAssertTrue(
            RetiredConnectionBinPolicy.isSaturated(count: RetiredConnectionBinPolicy.limit),
            "达到上限必须停止新建连接"
        )
        XCTAssertTrue(
            RetiredConnectionBinPolicy.isSaturated(count: RetiredConnectionBinPolicy.limit + 1),
            "触顶后已存在的连接失败时仍按饱和处理"
        )
        XCTAssertTrue(
            SMBClient.retiredConnectionDiagnostics.hasPrefix("SMB 隔离连接"),
            "退役计数必须可观测（日志 + 诊断字符串）"
        )
    }
}

// MARK: - 连接生命周期（P0-1 / P1-1 / P1-3）

/// 用注入的 `SMBConnectionHooks` 验证真实的 `SMBClient` 生命周期：
/// - disconnect 超时/失败 → manager 进入退役箱，绝不清空等待 deinit；
/// - 退役后同一调用能用全新连接重试成功（不会因 activeKey 提前清空而变死代码）；
/// - 显式 disconnect 后，SidecarStore 式「立即重试」不被退避窗口拦住。
final class SMBConnectionLifecycleTests: XCTestCase {
    func testFailedDisconnectRetiresManagerInsteadOfReleasingIt() async throws {
        let recorder = HookRecorder()
        recorder.setDisconnectError(POSIXError(.ETIMEDOUT))
        let client = makeClient(recorder)
        let before = SMBClient.retiredConnectionCount

        try await client.connect(makeSettings(), password: "secret")
        XCTAssertEqual(recorder.connectCount, 1)

        await client.dropConnection()

        XCTAssertEqual(recorder.disconnectCount, 1, "dropConnection 必须尝试 graceful disconnect")
        XCTAssertEqual(recorder.disconnectGracefulValues, [true])
        XCTAssertEqual(
            SMBClient.retiredConnectionCount, before + 1,
            "disconnect 超时后 manager 必须进入退役箱保活，不能置 nil 交给 deinit"
        )
    }

    func testSuccessfulDisconnectDoesNotRetire() async throws {
        let recorder = HookRecorder()
        let client = makeClient(recorder)
        let before = SMBClient.retiredConnectionCount

        try await client.connect(makeSettings(), password: "secret")
        await client.dropConnection()

        XCTAssertEqual(recorder.disconnectCount, 1)
        XCTAssertEqual(SMBClient.retiredConnectionCount, before, "成功断开后释放是安全的")
    }

    /// P1-1：第一次操作在已建立连接上抛 ETIMEDOUT → retire → 捕获旧 key →
    /// 新建第二条连接再执行一次。旧实现先清空 activeKey，第二次连接永远不会发生。
    func testOperationRetriesOnFreshConnectionAfterRetirement() async throws {
        let recorder = HookRecorder()
        let client = makeClient(recorder)
        let before = SMBClient.retiredConnectionCount
        var attempts = 0

        let value = try await client.withManager { _ in
            attempts += 1
            if attempts == 1 {
                throw POSIXError(.ETIMEDOUT)
            }
            return "retried"
        }

        XCTAssertEqual(value, "retried")
        XCTAssertEqual(attempts, 2, "第一次传输失败后必须在同一调用内重试一次")
        XCTAssertEqual(recorder.connectCount, 2, "重试必须建立一条全新的 SMB 连接")
        XCTAssertEqual(SMBClient.retiredConnectionCount, before + 1, "旧连接必须被隔离保活")
    }

    /// P1-3：两次建连都失败后进入 2s 退避；`disconnect()` 必须把它清零，
    /// 紧接着的重试要能立刻建连（SidecarStore:1653/1665 的语义）。
    func testExplicitDisconnectClearsBackoffForImmediateRetry() async throws {
        let recorder = HookRecorder()
        let client = makeClient(recorder)
        var attempts = 0

        do {
            _ = try await client.withManager { _ in
                attempts += 1
                throw POSIXError(.ETIMEDOUT)
            }
            XCTFail("两次连接都传输失败时必须抛出")
        } catch {
            // 预期失败
        }

        XCTAssertEqual(attempts, 2)
        XCTAssertEqual(recorder.connectCount, 2)

        // 此刻 manager 已退役，retryNotBefore = now + 2s。模拟 SidecarStore 的
        // 「失败 → disconnect() → 立即重试」。
        await client.disconnect()

        let value = try await client.withManager { _ in "recovered" }
        XCTAssertEqual(value, "recovered")
        XCTAssertEqual(recorder.connectCount, 3, "disconnect 后立即重试必须真的新建连接，而不是被退避直接打回")
    }

    private func makeSettings() -> ServerSettings {
        var settings = ServerSettings()
        settings.host = "127.0.0.1"
        settings.port = 445
        settings.share = "bookself-tests"
        settings.username = "tester"
        settings.folderPath = "/"
        return settings
    }

    private func makeClient(_ recorder: HookRecorder) -> SMBClient {
        SMBClient(
            settings: makeSettings(),
            password: "secret",
            connectionHooks: recorder.hooks
        )
    }
}

// MARK: - helpers

private enum TaskSleepQuantum {
    static let nanoseconds: UInt64 = 1_000_000
}

/// 线程安全的 hook 记录器：connect/disconnect 的调用次数、参数与注入错误。
private final class HookRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storedConnectCount = 0
    private var storedDisconnectCount = 0
    private var storedGracefulValues: [Bool] = []
    private var storedConnectError: (any Error)?
    private var storedDisconnectError: (any Error)?

    var connectCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return storedConnectCount
    }

    var disconnectCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return storedDisconnectCount
    }

    var disconnectGracefulValues: [Bool] {
        lock.lock()
        defer { lock.unlock() }
        return storedGracefulValues
    }

    func setConnectError(_ error: (any Error)?) {
        lock.lock()
        storedConnectError = error
        lock.unlock()
    }

    func setDisconnectError(_ error: (any Error)?) {
        lock.lock()
        storedDisconnectError = error
        lock.unlock()
    }

    var hooks: SMBConnectionHooks {
        SMBConnectionHooks(
            connectShare: { [self] _, _ in
                try recordConnect()
            },
            disconnectShare: { [self] _, gracefully in
                try recordDisconnect(gracefully: gracefully)
            }
        )
    }

    private func recordConnect() throws {
        lock.lock()
        storedConnectCount += 1
        let error = storedConnectError
        lock.unlock()
        if let error { throw error }
    }

    private func recordDisconnect(gracefully: Bool) throws {
        lock.lock()
        storedDisconnectCount += 1
        storedGracefulValues.append(gracefully)
        let error = storedDisconnectError
        lock.unlock()
        if let error { throw error }
    }
}

private actor EventOrder {
    private var events: [String] = []

    func record(_ event: String) {
        events.append(event)
    }

    func snapshot() -> [String] {
        events
    }
}

private actor ConcurrencyProbe {
    private var active = 0
    private(set) var maxActive = 0

    func enter() {
        active += 1
        maxActive = max(maxActive, active)
    }

    func leave() {
        active -= 1
    }
}
