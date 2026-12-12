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
    /// `listShares` 的临时 manager 不能再按「错误类型」猜：AMSMB2 的
    /// `connect(shareName:)` 会把 `SMB2Manager.client` 设为非 nil（AMSMB2.swift:1436），
    /// 只有 manager 实测已断开（fd 已关闭）时才允许释放。
    func testFailedConnectOnlyRetiresTransportErrors() {
        XCTAssertEqual(ConnectionDisposal.afterFailedConnect(POSIXError(.ETIMEDOUT)), .retire)
        XCTAssertEqual(ConnectionDisposal.afterFailedConnect(POSIXError(.ECONNREFUSED)), .retire)
        XCTAssertEqual(ConnectionDisposal.afterFailedConnect(POSIXError(.ENOENT)), .release)
        XCTAssertEqual(ConnectionDisposal.afterFailedConnect(SMBClientError.authenticationFailed("bad")), .release)
        XCTAssertEqual(ConnectionDisposal.afterStatelessUse(isConnected: false), .release)
        XCTAssertEqual(ConnectionDisposal.afterStatelessUse(isConnected: true), .retire)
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

    /// P1-1：上限提高 + 触顶后仍有有界的自动恢复预算，不存在「只能重启」。
    func testBinPolicyRaisesLimitAndBoundsRecovery() {
        XCTAssertGreaterThanOrEqual(RetiredConnectionBinPolicy.limit, 32, "上限至少提到 32")
        XCTAssertGreaterThan(RetiredConnectionBinPolicy.autoRecoveryBudget, 0)
        XCTAssertEqual(RetiredConnectionBinPolicy.autoRecoveryDelay(afterAttempt: 1), 30)
        XCTAssertEqual(RetiredConnectionBinPolicy.autoRecoveryDelay(afterAttempt: 2), 60)
        XCTAssertEqual(RetiredConnectionBinPolicy.autoRecoveryDelay(afterAttempt: 99), 300)
    }

    /// P1-3：一次回滚最多强制重连 1 次，后续回到普通退避。
    func testAtomicRestoreForceReconnectBudget() {
        XCTAssertEqual(AtomicRestorePolicy.forceReconnectBudget, 1)
        XCTAssertTrue(AtomicRestorePolicy.shouldForceReconnect(attempt: 0))
        XCTAssertFalse(AtomicRestorePolicy.shouldForceReconnect(attempt: 1))
        XCTAssertFalse(AtomicRestorePolicy.shouldForceReconnect(attempt: 2))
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

        let outcome = await client.dropConnection()

        XCTAssertEqual(outcome, .retiredNow, "disconnectShare 失败必须返回 .retiredNow")
        XCTAssertEqual(recorder.disconnectCount, 1, "dropConnection 必须尝试 graceful disconnect")
        XCTAssertEqual(recorder.disconnectGracefulValues, [true])
        XCTAssertEqual(
            SMBClient.retiredConnectionCount, before + 1,
            "disconnect 超时后 manager 必须进入退役箱保活，不能置 nil 交给 deinit"
        )

        let again = await client.dropConnection()
        XCTAssertEqual(again, .none, "manager 已退役后再次 drop 必须返回 .none，而不是「干净」")
    }

    func testSuccessfulDisconnectDoesNotRetire() async throws {
        let recorder = HookRecorder()
        let client = makeClient(recorder)
        let before = SMBClient.retiredConnectionCount

        try await client.connect(makeSettings(), password: "secret")
        let outcome = await client.dropConnection()

        XCTAssertEqual(recorder.disconnectCount, 1)
        XCTAssertEqual(outcome, .clean, "有 manager 且 disconnectShare 成功必须返回 .clean")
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

    /// P1（第三轮，替代旧用例 `testExplicitDisconnectClearsBackoffForImmediateRetry`）：
    /// 传输失败把 manager 退役为 nil 后，`disconnect()` 是 `.none` —— 没有可断开
    /// 的连接，**绝不能**清零退避。旧语义「显式 disconnect 一律清退避」已废弃：
    /// SidecarStore 的「失败 → disconnect() → 立即重试」必须被退避挡住，否则一次
    /// 断网会立刻再建连接、每次多 1–2 条退役会话（REVIEW3 P1-N2 / P1-R3-1）。
    func testDisconnectAfterManagerRetiredKeepsBackoffForImmediateRetry() async throws {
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

        // 此刻 manager 已退役为 nil，retryNotBefore = now + 2s（同一调用内的
        // fresh retry 失败只记一次传输失败）。
        // 模拟 SidecarStore 的「失败 → disconnect() → 立即重试」。
        let drop = await client.disconnect()
        XCTAssertEqual(drop, SMBClient.DropOutcome.none, "manager 已退役时 disconnect 必须返回 .none")

        do {
            _ = try await client.withManager { _ in "must-not-connect" }
            XCTFail("退役后 disconnect 不得清零退避，立即重试必须被退避挡住")
        } catch {
            XCTAssertTrue(
                error.localizedDescription.contains("请稍后重试"),
                "应返回退避错误，实际：\(error.localizedDescription)"
            )
        }
        XCTAssertEqual(recorder.connectCount, 2, "退避窗口内不得新建连接")
    }

    /// P1-2（第二轮）：disconnectShare 失败不能清零退避。失败意味着 manager
    /// 已被退役（+1），此时若把退避当成「新周期」，SidecarStore 的立即重试
    /// 会马上再建一条连接，把一次断网放大成会话风暴。
    func testFailedDisconnectKeepsBackoffAndCountsRetirement() async throws {
        let recorder = HookRecorder()
        recorder.setDisconnectError(POSIXError(.ETIMEDOUT))
        let client = makeClient(recorder)
        let before = SMBClient.retiredConnectionCount

        try await client.connect(makeSettings(), password: "secret")
        XCTAssertEqual(recorder.connectCount, 1)

        await client.disconnect()

        XCTAssertEqual(
            SMBClient.retiredConnectionCount, before + 1,
            "失败的 disconnect 必须退役并计入退役箱"
        )

        // 退避仍在生效：紧接着的 withManager 必须被 2 秒窗口挡住，且不新建连接。
        do {
            _ = try await client.withManager { _ in "must-not-run" }
            XCTFail("disconnect 失败后立即重连必须被退避挡住")
        } catch {
            XCTAssertTrue(
                error.localizedDescription.contains("请稍后重试"),
                "应返回退避错误，实际：\(error.localizedDescription)"
            )
        }
        XCTAssertEqual(recorder.connectCount, 1, "退避窗口内不得新建连接")
    }

    /// P1-1（第二轮）：退役箱满载后不再「请重启 App」永久锁死：
    /// 1) TCP 不可达 → 快速失败、不构造 SMB manager、不增加退役；
    /// 2) TCP 可达 → 允许一次恢复建连（NAS 恢复后自动恢复）。
    func testSaturatedBinDegradesInsteadOfPermanentLock() async throws {
        SMBClient.resetRetiredConnectionBinForTesting()
        defer { SMBClient.resetRetiredConnectionBinForTesting() }
        SMBClient.fillRetiredConnectionBinForTesting(count: SMBClient.retiredConnectionLimit)
        XCTAssertEqual(SMBClient.retiredConnectionCount, SMBClient.retiredConnectionLimit)

        let recorder = HookRecorder()
        recorder.setProbeResult(false)
        let client = makeClient(recorder)

        do {
            try await client.connect(makeSettings(), password: "secret")
            XCTFail("饱和且服务器 TCP 不可达时必须拒绝新建连接")
        } catch {
            let message = error.localizedDescription
            XCTAssertTrue(message.contains("上限 \(SMBClient.retiredConnectionLimit)"), message)
            XCTAssertTrue(message.contains("无需重启 App"), message)
            XCTAssertFalse(message.contains("请重启 App"), message)
        }
        XCTAssertEqual(recorder.connectCount, 0, "TCP 探测失败时不得构造 SMB manager")
        XCTAssertEqual(recorder.probeCount, 1, "饱和时必须先做一次纯 TCP 探测")
        XCTAssertEqual(
            SMBClient.retiredConnectionCount, SMBClient.retiredConnectionLimit,
            "探测失败不得新增退役会话"
        )

        // NAS 恢复：TCP 可达后立即允许一次建连。
        recorder.setProbeResult(true)
        try await client.connect(makeSettings(), password: "secret")
        XCTAssertEqual(recorder.connectCount, 1, "TCP 可达后必须允许恢复建连")
    }

    /// P1-1（第二轮）：自动路径在饱和后限速；预算与节流不会让用户被锁死。
    func testSaturatedAutomaticPathIsThrottledAfterFailedRecovery() async throws {
        SMBClient.resetRetiredConnectionBinForTesting()
        defer { SMBClient.resetRetiredConnectionBinForTesting() }
        SMBClient.fillRetiredConnectionBinForTesting(count: SMBClient.retiredConnectionLimit)

        let recorder = HookRecorder()
        recorder.setProbeResult(true)
        recorder.setConnectError(POSIXError(.ETIMEDOUT))
        let client = makeClient(recorder)

        do {
            _ = try await client.withManager { _ in "unreachable" }
            XCTFail("恢复尝试传输失败时必须抛出")
        } catch {}

        XCTAssertEqual(recorder.connectCount, 1, "第一次自动恢复尝试建了一条连接")
        XCTAssertEqual(recorder.probeCount, 1)

        // 同一次失败后的自动窗口内：直接返回「稍后重试」，连 TCP 探测都不做。
        do {
            _ = try await client.withManager { _ in "still-unreachable" }
            XCTFail("自动恢复窗口内必须拒绝新建")
        } catch {
            XCTAssertTrue(
                error.localizedDescription.contains("下一次自动重试将在稍后进行"),
                "应返回节流错误，实际：\(error.localizedDescription)"
            )
        }
        XCTAssertEqual(recorder.connectCount, 1, "节流窗口内不得新建连接")
        XCTAssertEqual(recorder.probeCount, 1, "节流窗口内不得重复 TCP 探测")
        XCTAssertGreaterThan(
            SMBClient.retiredConnectionCount, SMBClient.retiredConnectionLimit,
            "失败的恢复尝试本身仍须退役保活"
        )
    }

    /// P0（第二轮）：listShares 的临时 manager 实测连接状态后才允许释放。
    /// `SMB2Manager` 的 customMirror 暴露 isConnected（AMSMB2.swift:62-78），
    /// 取不到状态时必须按「仍连接」处理（宁可退役，绝不误放）。
    func testConnectionStateReflectionIsFailSafe() {
        XCTAssertFalse(
            SMBClient.reflectionIsConnected(FakeConnectionState(isConnected: false)),
            "镜像报告未连接时必须识别为可安全释放"
        )
        XCTAssertTrue(
            SMBClient.reflectionIsConnected(FakeConnectionState(isConnected: true)),
            "镜像报告仍连接时必须按退役处理"
        )
        XCTAssertTrue(
            SMBClient.reflectionIsConnected(NSObject()),
            "读不到 isConnected 时必须按仍连接处理（宁可退役也不误放）"
        )
        XCTAssertEqual(ConnectionDisposal.afterStatelessUse(isConnected: false), .release)
        XCTAssertEqual(ConnectionDisposal.afterStatelessUse(isConnected: true), .retire)
    }

    /// P0（第三轮）：`disposeStatelessManager` 的接线本身：成功的 dispose 必须
    /// 按实测状态真的退役/释放，而不只是纯策略函数返回正确值。用 fake 对象
    /// 直接走 `apply` 的两个出口（生产里输入来自 `SMB2Manager.customMirror`，
    /// 测试 bundle 不链接 AMSMB2，故用 `FakeConnectionState` 注入）。
    func testDisposeStatelessManagerRetiresConnectedAndReleasesDisconnected() {
        SMBClient.resetRetiredConnectionBinForTesting()
        defer { SMBClient.resetRetiredConnectionBinForTesting() }
        let before = SMBClient.retiredConnectionCount

        let connected = FakeConnectionState(isConnected: true)
        let retired = SMBClient.disposeStatelessManager(
            connected,
            isConnected: true,
            error: POSIXError(.ETIMEDOUT),
            context: "test-listShares-success"
        )
        XCTAssertEqual(retired, .retire)
        XCTAssertEqual(
            SMBClient.retiredConnectionCount, before + 1,
            "实测仍连接（fd 有效）时必须进退役箱保活"
        )

        let disconnected = FakeConnectionState(isConnected: false)
        let released = SMBClient.disposeStatelessManager(
            disconnected,
            isConnected: false,
            error: nil,
            context: "test-listShares-success"
        )
        XCTAssertEqual(released, .release)
        XCTAssertEqual(
            SMBClient.retiredConnectionCount, before + 1,
            "实测已断开（fd 已关闭）时必须安全释放、不得进箱"
        )
    }

    /// P1-1（第二轮）：饱和时 listShares 同样走恢复闸，先探测再决定。
    func testSaturatedListSharesFailsFastWithoutRestartHint() async throws {
        SMBClient.resetRetiredConnectionBinForTesting()
        defer { SMBClient.resetRetiredConnectionBinForTesting() }
        SMBClient.fillRetiredConnectionBinForTesting(count: SMBClient.retiredConnectionLimit)

        let recorder = HookRecorder()
        recorder.setProbeResult(false)
        let client = makeClient(recorder)

        do {
            _ = try await client.listShares()
            XCTFail("饱和且 TCP 不可达时 listShares 必须失败")
        } catch {
            let message = error.localizedDescription
            XCTAssertTrue(message.contains("上限 \(SMBClient.retiredConnectionLimit)"), message)
            XCTAssertTrue(message.contains("无需重启 App"), message)
            XCTAssertFalse(message.contains("请重启 App"), message)
        }
        XCTAssertEqual(recorder.probeCount, 1, "listShares 饱和路径必须先做 TCP 探测")
        XCTAssertEqual(
            SMBClient.retiredConnectionCount, SMBClient.retiredConnectionLimit,
            "探测失败不得新增退役会话"
        )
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

/// 模拟 `SMB2Manager.customMirror` 里 `isConnected` 子项的假对象：
/// 单测不直接依赖 AMSMB2 动态库（测试 bundle 未链接它）。
private final class FakeConnectionState: CustomReflectable {
    let isConnected: Bool

    init(isConnected: Bool) {
        self.isConnected = isConnected
    }

    var customMirror: Mirror {
        Mirror(self, children: ["isConnected": isConnected], displayStyle: .class)
    }
}

/// 线程安全的 hook 记录器：connect/disconnect/probe 的调用次数、参数与注入错误。
private final class HookRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storedConnectCount = 0
    private var storedDisconnectCount = 0
    private var storedProbeCount = 0
    private var storedGracefulValues: [Bool] = []
    private var storedConnectError: (any Error)?
    private var storedDisconnectError: (any Error)?
    private var storedProbeResult = false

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

    var probeCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return storedProbeCount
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

    func setProbeResult(_ value: Bool) {
        lock.lock()
        storedProbeResult = value
        lock.unlock()
    }

    var hooks: SMBConnectionHooks {
        SMBConnectionHooks(
            connectShare: { [self] _, _ in
                try recordConnect()
            },
            disconnectShare: { [self] _, gracefully in
                try recordDisconnect(gracefully: gracefully)
            },
            probeReachable: { [self] _, _, _ in recordProbe() }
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

    private func recordProbe() -> Bool {
        lock.lock()
        storedProbeCount += 1
        let result = storedProbeResult
        lock.unlock()
        return result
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
