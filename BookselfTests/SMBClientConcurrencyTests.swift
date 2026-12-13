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
                    // P1-3：`acquire()` 现在可抛（排队超时 / 任务取消）。这里没取消也没
                    // 超时，抛错就说明闸门状态机坏了——直接不进入临界区，让 maxActive 断言暴露。
                    do { try await gate.acquire() } catch { return }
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
            do { try await gate.acquire() } catch { return }
            await order.record("read-enter")
            try? await Task.sleep(nanoseconds: 150_000_000)
            await order.record("read-exit")
            gate.release()
        }
        await waitUntilBusy(gate)

        let disconnectTask = Task {
            do { try await gate.acquire() } catch { return }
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
                do { try await gate.acquire() } catch { return }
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

    func testSecondAcquireDoesNotOverlapFirst() async throws {
        let gate = SMBOperationGate()
        let order = EventOrder()

        try await gate.acquire()
        await order.record("first")

        let second = Task {
            do { try await gate.acquire() } catch { return }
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

    // MARK: - P1-3 排队可放弃（超时 / 取消）

    /// P1-3：NAS 半死时一个 60s 操作占着闸门，后面的「打开书 / 读记录」不能永久挂起。
    /// 旧实现是裸 `withCheckedContinuation`（无 deadline、无上限），只能等到前一个操作
    /// 自己返回——用户看到的是一张永远空白的阅读页。
    func testGateAdmissionTimeoutFailsInsteadOfHanging() async throws {
        let gate = SMBOperationGate()
        // 先占住闸门，模拟「一次卡住的 60s 操作」。
        try await gate.acquire()

        let started = Date()
        do {
            try await gate.acquire(timeout: 0.15)
            gate.release()
            XCTFail("闸门被占住时排队必须超时，实际拿到了闸门")
        } catch let error as SMBOperationGateError {
            XCTAssertEqual(error, .timedOut(waited: 0.15), "必须是确定性超时错误，而不是永久挂起")
            XCTAssertTrue(error.localizedDescription.contains("超时"), error.localizedDescription)
        }
        let elapsed = Date().timeIntervalSince(started)
        XCTAssertLessThan(elapsed, 3, "必须在 deadline 附近返回（实际 \(elapsed)s）")
        XCTAssertEqual(gate.pendingWaiterCount, 0, "超时的 waiter 必须从队列里摘掉，不能留幽灵占位")

        // 超时的那次没有取得所有权：闸门仍由本任务持有，release 后回到空闲。
        XCTAssertEqual(gate.inFlightCount, 1)
        gate.release()
        try await waitUntilIdle(gate)
        XCTAssertFalse(gate.isBusy)
    }

    /// P1-3：SwiftUI `.task` 被取消（用户退出阅读页）时，waiter 必须立刻离队。
    /// 旧实现取消后仍留在队列里，闸门放行后仍在视图销毁后执行 SMB 读并写 pending。
    func testGateCancelledWaiterLeavesTheQueueAndNeverRuns() async throws {
        let gate = SMBOperationGate()
        let probe = ConcurrencyProbe()
        try await gate.acquire()

        let waiter = Task {
            do { try await gate.acquire() } catch { return }
            await probe.enter()
            gate.release()
        }
        try await waitForWaiters(gate, count: 1)
        waiter.cancel()
        _ = await waiter.value

        XCTAssertEqual(
            gate.pendingWaiterCount, 0,
            "被取消的调用必须真的从队列移除（旧实现留下永不恢复的占位）"
        )

        gate.release()
        try await waitUntilIdle(gate)
        let maxActive = await probe.maxActive
        XCTAssertEqual(maxActive, 0, "取消后不得在视图销毁后仍进入临界区执行 SMB 操作")
    }

    /// P1-3：取闸门那一刻任务已取消 → 立刻把所有权交还，不占用、不执行。
    func testGateAcquireOnAlreadyCancelledTaskDoesNotTakeTheSlot() async throws {
        let gate = SMBOperationGate()

        let outcome = await Task { () -> String in
            withUnsafeCurrentTask { $0?.cancel() }
            do {
                try await gate.acquire()
                gate.release()
                return "acquired"
            } catch is CancellationError {
                return "cancelled"
            } catch {
                return "other"
            }
        }.value

        XCTAssertEqual(outcome, "cancelled")
        XCTAssertFalse(gate.isBusy, "取消不得把闸门带走（否则后续所有 SMB 操作永久排队）")
        XCTAssertEqual(gate.pendingWaiterCount, 0)
    }

    /// P1-3：超时的 waiter 不能在被放行时「诈尸」抢走所有权；队列里剩下的那个才拿到。
    func testGateTimedOutWaiterDoesNotStealTheSlotFromTheNextWaiter() async throws {
        let gate = SMBOperationGate()
        let order = EventOrder()
        try await gate.acquire()

        let timedOut = Task { () -> Bool in
            do {
                try await gate.acquire(timeout: 0.1)
                gate.release()
                return false
            } catch {
                return true
            }
        }
        try await waitForWaiters(gate, count: 1)

        let survivor = Task {
            do {
                try await gate.acquire(timeout: 5)
            } catch {
                await order.record("survivor-failed")
                return
            }
            await order.record("survivor")
            gate.release()
        }
        try await waitForWaiters(gate, count: 2)

        let didTimeOut = await timedOut.value
        XCTAssertTrue(didTimeOut, "排队的 waiter 必须超时")
        XCTAssertEqual(gate.pendingWaiterCount, 1, "队列里只剩还没到 deadline 的那个")

        gate.release()
        _ = await survivor.value
        try await waitUntilIdle(gate)
        let events = await order.snapshot()
        XCTAssertEqual(events, ["survivor"], "所有权必须交给仍在队列里的 waiter")
        XCTAssertFalse(gate.isBusy)
    }

    private func waitForWaiters(_ gate: SMBOperationGate, count: Int) async throws {
        for _ in 0..<400 {
            if gate.pendingWaiterCount == count { return }
            try await Task.sleep(nanoseconds: TaskSleepQuantum.nanoseconds)
        }
        XCTFail("闸门等待队列未达到预期长度 \(count)（实际 \(gate.pendingWaiterCount)）")
    }

    private func waitUntilIdle(_ gate: SMBOperationGate) async throws {
        for _ in 0..<400 {
            if !gate.isBusy { return }
            try await Task.sleep(nanoseconds: TaskSleepQuantum.nanoseconds)
        }
        XCTFail("闸门未在预期时间内回到空闲")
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

    /// P1-2：饱和闸门的文案必须区分「用户显式操作」与「自动路径」。
    /// 用户下拉刷新书库 / 立即同步 / 保存设置被拒时，不能收到「下一次自动重试
    /// 将在稍后进行」这种与他此刻操作无关的提示。
    func testSaturationMessageDistinguishesUserInitiatedFromAutomatic() {
        let automaticDelayed = SMBClient.saturationMessage(
            .delayed, userInitiated: false, binCount: 32
        )
        XCTAssertTrue(automaticDelayed.contains("自动同步已暂停"), automaticDelayed)
        XCTAssertTrue(automaticDelayed.contains("下一次自动重试将在稍后进行"), automaticDelayed)
        XCTAssertFalse(automaticDelayed.contains("你手动发起"), automaticDelayed)

        let userUnreachable = SMBClient.saturationMessage(
            .unreachable, userInitiated: true, binCount: 32
        )
        XCTAssertTrue(userUnreachable.contains("你手动发起"), userUnreachable)
        XCTAssertFalse(userUnreachable.contains("已暂停自动新建连接"), userUnreachable)

        let automaticUnreachable = SMBClient.saturationMessage(
            .unreachable, userInitiated: false, binCount: 32
        )
        XCTAssertTrue(automaticUnreachable.contains("已暂停自动新建连接"), automaticUnreachable)

        for message in [
            automaticDelayed, userUnreachable, automaticUnreachable,
            SMBClient.saturationMessage(.budgetExhausted, userInitiated: false, binCount: 32),
        ] {
            XCTAssertTrue(message.contains("已隔离 32 条"), message)
            XCTAssertTrue(message.contains("上限 \(SMBClient.retiredConnectionLimit)"), message)
            XCTAssertTrue(message.contains("无需重启 App"), message)
            XCTAssertFalse(message.contains("请重启 App"), message)
        }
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

    // MARK: - P0-1 退避自锁

    /// P0-1：连续 5 次真实建连失败后，被动轮询（30s）**不能**把退避窗口继续推后；
    /// 窗口一过必须能真实重试成功（connectCount 增加）。
    ///
    /// 旧实现把「被退避挡住的重试」也当一次传输失败计数：30s 轮询 < 60s 上限，
    /// 每一轮都把 `retryNotBefore` 再推后 60s → 自动同步永久卡死到重启。
    /// 时间用同形的缩放表（生产 [2,5,15,30,60] → 这里 [0.05,0.1,0.2,0.4,0.8]），
    /// 轮询间隔 100ms 同样小于上限。
    func testSuppressedPollsDoNotExtendBackoffAndRecoveryHappens() async throws {
        SMBClient.resetRetiredConnectionBinForTesting()
        defer { SMBClient.resetRetiredConnectionBinForTesting() }

        let scaled: [TimeInterval] = [0.05, 0.1, 0.2, 0.4, 0.8]
        let recorder = HookRecorder()
        recorder.setConnectError(POSIXError(.ETIMEDOUT))
        let client = SMBClient(
            settings: makeSettings(), password: "secret",
            retryBackoff: scaled, connectionHooks: recorder.hooks
        )

        // 1) 连续 5 次真实失败（每次都在当前窗口之外发起）。
        for attempt in 0..<5 {
            if attempt > 0 {
                let window = scaled[attempt - 1]
                try await Task.sleep(nanoseconds: UInt64(window * 1_000_000_000) + 40_000_000)
            }
            do {
                _ = try await client.withManager { _ in "unexpected" }
                XCTFail("建连仍失败时必须抛出")
                return
            } catch let error as SMBClientError {
                switch error {
                case .timeout, .connectionFailed:
                    break
                default:
                    XCTFail("真实建连失败应是 .timeout/.connectionFailed，实际：\(error)")
                    return
                }
            }
        }
        XCTAssertEqual(recorder.connectCount, 5, "5 次真实失败各发起一次真实建连")
        XCTAssertEqual(
            SMBClient.retryDelay(afterFailureCount: 5, schedule: scaled), 0.8,
            "第 5 次失败后退避到上限"
        )

        // 2) NAS 恢复（后面的建连都能成功），但必须等窗口过去。
        recorder.setConnectError(nil)
        let pollInterval: UInt64 = 100_000_000
        let started = Date()
        var suppressedPolls = 0
        var recovered = false
        for _ in 0..<50 {
            do {
                let value = try await client.withManager { _ in "recovered" }
                XCTAssertEqual(value, "recovered")
                recovered = true
                break
            } catch let error as SMBClientError {
                guard case .attemptSuppressed = error else {
                    XCTFail("退避窗口内必须是 .attemptSuppressed（合成错误），实际：\(error)")
                    return
                }
                XCTAssertTrue(
                    error.localizedDescription.contains("本次没有发起新的连接尝试"),
                    error.localizedDescription
                )
                suppressedPolls += 1
                XCTAssertEqual(recorder.connectCount, 5, "被退避拦截的轮询不得新建连接")
                try await Task.sleep(nanoseconds: pollInterval)
            }
        }

        let elapsed = Date().timeIntervalSince(started)
        XCTAssertTrue(
            recovered,
            "退避上限过后必须能真实重试成功（旧实现每轮把窗口再推后，这里会永久卡住）"
        )
        XCTAssertGreaterThanOrEqual(suppressedPolls, 3, "窗口内应有若干次被拦截的轮询")
        XCTAssertEqual(recorder.connectCount, 6, "恢复时必须真的新建一条连接")
        XCTAssertLessThan(
            elapsed, 2.5,
            "恢复时间应≈退避上限，不能被每轮轮询无限推后（实际 \(elapsed)s）"
        )
    }

    // MARK: - P1-1 候选连接泄漏

    /// P1-1：自定义端口首候选超时（SYN 黑洞）、次候选 445 成功时退役箱**不能增长**。
    /// 旧实现先建 manager → connectShare 等到超时 → 退役 +1，445 再成功：连接完全
    /// 正常的用户每 30 秒多占 1 条额度，约 16 分钟耗尽 32 条。
    func testCustomPortCandidateTimeoutDoesNotGrowRetiredBin() async throws {
        SMBClient.resetRetiredConnectionBinForTesting()
        SMBClient.resetCandidatePortVetoForTesting()
        defer {
            SMBClient.resetRetiredConnectionBinForTesting()
            SMBClient.resetCandidatePortVetoForTesting()
        }

        var settings = makeSettings()
        settings.port = 1445
        let recorder = HookRecorder()
        recorder.setProbeResult(false)  // 1445 被防火墙丢包：TCP 探测无响应
        // 真实世界里这个端口会一直等到超时才失败（旧实现因此退役 +1）。
        recorder.setConnectError(POSIXError(.ETIMEDOUT), forPort: 1445)
        let before = SMBClient.retiredConnectionCount

        // 三次「每 30 秒一轮的首页同步」：生产里每轮都新建 client。
        for _ in 0..<3 {
            let client = SMBClient(
                settings: settings, password: "secret", connectionHooks: recorder.hooks
            )
            _ = try await client.withManager { _ in "ok" }
        }

        XCTAssertEqual(
            SMBClient.retiredConnectionCount, before,
            "首候选超时不得往退役箱里加一条（旧实现每轮 +1）"
        )
        XCTAssertEqual(recorder.connectCount, 3, "每轮只应建一条连接")
        XCTAssertEqual(recorder.connectCountByPort[445], 3, "实际建连必须落在默认端口 445")
        XCTAssertNil(recorder.connectCountByPort[1445], "黑洞端口不应构造 manager 去白等一次超时")
        XCTAssertEqual(recorder.probeCount, 1, "被否决的端口在 TTL 内不再重复探测")
    }

    /// P1-1：端口 TCP 可达但 SMB 握手超时 → 该候选退役 1 次后回落 445 成功；
    /// 之后同一端口在 TTL 内不再尝试，退役箱**不再每轮增长**。
    func testCustomPortHandshakeTimeoutIsVetoedAfterFirstRetirement() async throws {
        SMBClient.resetRetiredConnectionBinForTesting()
        SMBClient.resetCandidatePortVetoForTesting()
        defer {
            SMBClient.resetRetiredConnectionBinForTesting()
            SMBClient.resetCandidatePortVetoForTesting()
        }

        var settings = makeSettings()
        settings.port = 1445
        let recorder = HookRecorder()
        recorder.setProbeResult(true)
        recorder.setConnectError(POSIXError(.ETIMEDOUT), forPort: 1445)
        let before = SMBClient.retiredConnectionCount

        let first = SMBClient(
            settings: settings, password: "secret", connectionHooks: recorder.hooks
        )
        _ = try await first.withManager { _ in "ok" }
        XCTAssertEqual(
            SMBClient.retiredConnectionCount, before + 1,
            "这次超时确实退役了一条半死会话（不可回收）"
        )
        XCTAssertEqual(recorder.connectCountByPort[1445], 1)
        XCTAssertEqual(recorder.connectCountByPort[445], 1, "必须回落到默认端口 445 并成功")

        for _ in 0..<3 {
            let client = SMBClient(
                settings: settings, password: "secret", connectionHooks: recorder.hooks
            )
            _ = try await client.withManager { _ in "ok" }
        }
        XCTAssertEqual(
            SMBClient.retiredConnectionCount, before + 1,
            "被否决的自定义端口不得每轮再泄漏一条"
        )
        XCTAssertEqual(recorder.connectCountByPort[1445], 1, "TTL 内不得再次尝试已否决的端口")
        XCTAssertEqual(recorder.connectCountByPort[445], 4)
    }

    // MARK: - P1-1 用户显式操作的旁路 + 真实文案

    /// 被否决的自定义端口必须能被**用户显式操作**重新尝试（P1-1 必修）：
    /// `connect()`（设置页「测试连接」）硬编码 userInitiated，不能因为 10 分钟前的
    /// 否决缓存就永远只试 445。旧实现里 `openConnection` 拿不到 userInitiated，
    /// 这条用例会看到 1445 一次都没被尝试、probeCount 为 0。
    func testUserInitiatedConnectBypassesCandidatePortVeto() async throws {
        SMBClient.resetRetiredConnectionBinForTesting()
        SMBClient.resetCandidatePortVetoForTesting()
        defer {
            SMBClient.resetRetiredConnectionBinForTesting()
            SMBClient.resetCandidatePortVetoForTesting()
        }

        var settings = makeSettings()
        settings.port = 1445
        // 模拟「此前这个端口被黑洞过，TTL 内处于否决期」。
        SMBClient.vetoCandidatePortForTesting(host: settings.host, port: 1445)
        XCTAssertTrue(
            SMBClient.isCandidatePortVetoedForTesting(host: settings.host, port: 1445)
        )

        let recorder = HookRecorder()
        recorder.setProbeResult(true)
        let before = SMBClient.retiredConnectionCount
        let client = SMBClient(
            settings: settings, password: "secret", connectionHooks: recorder.hooks
        )

        try await client.connect(settings, password: "secret")

        XCTAssertTrue(recorder.observedPorts.contains(1445), "用户显式操作必须重新尝试被否决的端口")
        XCTAssertEqual(recorder.connectCountByPort[1445], 1, "1445 应真的发起一次建连")
        XCTAssertEqual(recorder.connectCount, 1, "1445 成功后不再回落到 445")
        XCTAssertEqual(
            SMBClient.retiredConnectionCount, before,
            "旁路只是重新探测，不得因此多退役一条会话"
        )
        XCTAssertFalse(
            SMBClient.isCandidatePortVetoedForTesting(host: settings.host, port: 1445),
            "端口真的连上之后，否决缓存必须被清掉（否则下一次自动同步还会跳过它）"
        )
    }

    /// 旁路只属于用户：自动路径仍在否决期内跳过该端口（不泄漏、不白等）。
    func testAutomaticPathStillHonoursCandidatePortVeto() async throws {
        SMBClient.resetRetiredConnectionBinForTesting()
        SMBClient.resetCandidatePortVetoForTesting()
        defer {
            SMBClient.resetRetiredConnectionBinForTesting()
            SMBClient.resetCandidatePortVetoForTesting()
        }

        var settings = makeSettings()
        settings.port = 1445
        SMBClient.vetoCandidatePortForTesting(host: settings.host, port: 1445)

        let recorder = HookRecorder()
        recorder.setProbeResult(true)
        let client = SMBClient(
            settings: settings, password: "secret", connectionHooks: recorder.hooks
        )
        _ = try await client.withManager { _ in "ok" }

        XCTAssertNil(recorder.connectCountByPort[1445], "自动路径不得越过否决缓存")
        XCTAssertEqual(recorder.connectCountByPort[445], 1)
        XCTAssertEqual(recorder.probeCount, 0, "否决期内连 TCP 预检都不该做")
        XCTAssertTrue(
            SMBClient.isCandidatePortVetoedForTesting(host: settings.host, port: 1445),
            "自动路径不能把否决记录清掉"
        )
    }

    /// 文案必须与事实一致：自定义端口**没被尝试**（否决期 / TCP 预检无响应）时，
    /// 不能报「已尝试端口 1445」。旧实现无条件追加这句话，是假的诊断信息。
    func testVetoedCandidateFailureMessageDoesNotClaimAnAttempt() async throws {
        SMBClient.resetRetiredConnectionBinForTesting()
        SMBClient.resetCandidatePortVetoForTesting()
        defer {
            SMBClient.resetRetiredConnectionBinForTesting()
            SMBClient.resetCandidatePortVetoForTesting()
        }

        var settings = makeSettings()
        settings.port = 1445
        SMBClient.vetoCandidatePortForTesting(host: settings.host, port: 1445)

        let recorder = HookRecorder()
        recorder.setProbeResult(true)
        recorder.setConnectError(SMBClientError.connectionFailed("服务器拒绝连接"))
        let client = SMBClient(
            settings: settings, password: "secret", connectionHooks: recorder.hooks
        )

        do {
            _ = try await client.withManager { _ in "unexpected" }
            XCTFail("两个候选都失败时必须抛出")
        } catch {
            let message = error.localizedDescription
            XCTAssertFalse(
                message.contains("已尝试端口 1445"),
                "1445 处于否决期、本次根本没试过，不能谎称试过：\(message)"
            )
            XCTAssertTrue(message.contains("自定义端口 1445"), message)
            XCTAssertTrue(message.contains("未尝试"), message)
            XCTAssertNil(recorder.connectCountByPort[1445])
        }
    }

    /// 反方向：自定义端口**真的试过**并且失败（这次不处于否决期）时，文案仍要说
    /// 「已尝试端口 X」，不能把这条有用的诊断一起删掉。
    func testAttemptedCustomPortFailureMessageKeepsTheAttemptHint() async throws {
        SMBClient.resetRetiredConnectionBinForTesting()
        SMBClient.resetCandidatePortVetoForTesting()
        defer {
            SMBClient.resetRetiredConnectionBinForTesting()
            SMBClient.resetCandidatePortVetoForTesting()
        }

        var settings = makeSettings()
        settings.port = 1445
        let recorder = HookRecorder()
        recorder.setProbeResult(true)
        recorder.setConnectError(SMBClientError.connectionFailed("服务器拒绝连接"), forPort: 1445)
        recorder.setConnectError(SMBClientError.connectionFailed("服务器拒绝连接"), forPort: 445)
        let client = SMBClient(
            settings: settings, password: "secret", connectionHooks: recorder.hooks
        )

        do {
            _ = try await client.withManager { _ in "unexpected" }
            XCTFail("两个候选都失败时必须抛出")
        } catch {
            let message = error.localizedDescription
            XCTAssertTrue(message.contains("已尝试端口 1445"), message)
            XCTAssertFalse(message.contains("未尝试"), message)
            XCTAssertEqual(recorder.connectCountByPort[1445], 1, "这次确实对 1445 发起过建连")
        }
    }

    // MARK: - P1-2 用户整条链路的准入路径

    /// 饱和 + 自动恢复窗口内，用户显式路径必须仍被放行（这就是「立即同步」第 2–5 步
    /// 依赖的语义）：自动路径收到节流拒绝，用户路径照常建连。
    func testSaturatedUserPathIsAdmittedWhileAutomaticPathIsThrottled() async throws {
        SMBClient.resetRetiredConnectionBinForTesting()
        defer { SMBClient.resetRetiredConnectionBinForTesting() }
        SMBClient.fillRetiredConnectionBinForTesting(count: SMBClient.retiredConnectionLimit)

        let recorder = HookRecorder()
        recorder.setProbeResult(true)
        recorder.setConnectError(POSIXError(.ETIMEDOUT))
        let automatic = makeClient(recorder)

        // 第一次自动恢复尝试：真的建连失败 → 计入预算并开 30s 窗口。
        do {
            _ = try await automatic.withManager { _ in "unreachable" }
            XCTFail("恢复尝试传输失败时必须抛出")
        } catch {}
        XCTAssertEqual(recorder.connectCount, 1)

        // 同一窗口内自动路径被节流。
        do {
            _ = try await automatic.withManager { _ in "throttled" }
            XCTFail("自动恢复窗口内必须拒绝")
        } catch {
            XCTAssertTrue(
                error.localizedDescription.contains("下一次自动重试将在稍后进行"),
                error.localizedDescription
            )
        }

        // 用户显式路径（`userInitiatedByDefault`，与 fullSync 的 target 同构）不被节流。
        recorder.setConnectError(nil)
        let userClient = SMBClient(
            settings: makeSettings(), password: "secret",
            userInitiatedByDefault: true,
            connectionHooks: recorder.hooks
        )
        do {
            _ = try await userClient.withManager { _ in "user" }
        } catch {
            XCTFail("饱和时用户显式操作必须被放行，实际：\(error.localizedDescription)")
        }
        XCTAssertEqual(recorder.connectCount, 2, "用户路径真的建了一条连接")
    }

    /// 用户显式路径不得偷扣自动恢复预算，也不得留下自动节流窗口（P1-2 反方向）。
    /// 旧实现里 fullSync 用的是默认 false 的 client，这一步会被闸门挡住；现在它必须
    /// 整个走 `allowedUser`，且不影响自动路径下一次被准入。
    func testUserInitiatedRecoveryDoesNotConsumeTheAutomaticBudget() async throws {
        SMBClient.resetRetiredConnectionBinForTesting()
        defer { SMBClient.resetRetiredConnectionBinForTesting() }
        SMBClient.fillRetiredConnectionBinForTesting(count: SMBClient.retiredConnectionLimit)

        let recorder = HookRecorder()
        recorder.setProbeResult(true)
        recorder.setConnectError(POSIXError(.ETIMEDOUT))
        let userClient = SMBClient(
            settings: makeSettings(), password: "secret",
            userInitiatedByDefault: true,
            connectionHooks: recorder.hooks
        )

        do {
            _ = try await userClient.withManager { _ in "unreachable" }
            XCTFail("用户路径的传输失败同样应抛出真实错误")
        } catch {}

        XCTAssertEqual(
            SMBClient.autoRecoveryAttemptsForTesting, 0,
            "用户显式操作不得扣自动恢复预算"
        )

        // 自动路径仍然被准入（说明用户那次既没扣预算、也没把节流窗口推后）。
        recorder.setConnectError(nil)
        let automatic = makeClient(recorder)
        _ = try await automatic.withManager { _ in "auto" }
        XCTAssertEqual(recorder.connectCountByPort[445], 2, "自动路径与用户路径各建一条连接")
    }

    // MARK: - P2-B 启动刷新不得冒充用户操作

    /// `BookselfApp` 启动时的后台刷新是自动行为，不是用户点击：它必须走
    /// `.automatic`（自动预算 + 自动文案），否则饱和时会绕开预算并给用户显示
    /// 「这是你手动发起的操作」。刷新入口改用 `RefreshIntent` 后，这条口径可断言。
    func testLaunchLibraryRefreshStaysOnTheAutomaticAdmissionPath() {
        XCTAssertFalse(
            LibraryStore.RefreshIntent.automatic.userInitiated,
            "启动自动刷新不是用户点击，不能拿到 allowedUser"
        )
        XCTAssertTrue(LibraryStore.RefreshIntent.userAction.userInitiated)

        let binCount = SMBClient.retiredConnectionLimit
        let launchMessage = SMBClient.saturationMessage(
            .unreachable,
            userInitiated: LibraryStore.RefreshIntent.automatic.userInitiated,
            binCount: binCount
        )
        XCTAssertFalse(
            launchMessage.contains("这是你手动发起的操作"),
            "启动刷新不得给用户看「这是你手动发起的操作」：\(launchMessage)"
        )
        XCTAssertTrue(launchMessage.contains("已暂停自动新建连接"), launchMessage)

        let userMessage = SMBClient.saturationMessage(
            .unreachable,
            userInitiated: LibraryStore.RefreshIntent.userAction.userInitiated,
            binCount: binCount
        )
        XCTAssertTrue(userMessage.contains("这是你手动发起的操作"), userMessage)
    }

    // MARK: - P2-1 listShares 取消即退役

    /// P2-1：任务被取消时，`listShares` 的等待不能「0ms 判定仍连接」而把健康会话退役。
    /// 旧写法 `try? await Task.sleep` 吞掉 CancellationError：取消后立刻实测
    /// isConnected=true → 每条被取消的浏览白送一条永久退役会话。
    func testCancelledStatelessWaitFillsTheRemainingWindow() async {
        let flag = MutableConnectionFlag(true)
        let recorder = WaitRecorder()

        let disconnected = await SMBClient.waitUntilDisconnected(
            isConnected: { flag.isConnected },
            sleep: { _ in throw CancellationError() },
            sleepUncancellable: { nanoseconds in
                recorder.recordUncancellable(nanoseconds)
                // 补满窗口期间 AMSMB2 的 defer disconnect 完成。
                flag.set(false)
            }
        )

        XCTAssertTrue(disconnected, "补满窗口后实测已断开，应允许安全释放")
        XCTAssertEqual(recorder.uncancellableCount, 1)
        XCTAssertGreaterThanOrEqual(
            recorder.uncancellableTotal, 240_000_000,
            "取消时必须真实等满剩余窗口（旧实现是 0ms），实际 \(recorder.uncancellableTotal)ns"
        )
    }

    /// P2-1：未取消时条件轮询：一旦实测断开立即结束，不必固定等满 250ms。
    func testStatelessWaitReturnsAsSoonAsManagerDisconnects() async {
        let flag = MutableConnectionFlag(true)
        let recorder = WaitRecorder()

        let disconnected = await SMBClient.waitUntilDisconnected(
            isConnected: { flag.isConnected },
            sleep: { nanoseconds in
                recorder.recordSlice(nanoseconds)
                if recorder.sliceCount >= 2 { flag.set(false) }
            },
            sleepUncancellable: { _ in XCTFail("未取消时不应走不可取消等待") }
        )

        XCTAssertTrue(disconnected)
        XCTAssertGreaterThanOrEqual(recorder.sliceCount, 2)
        XCTAssertLessThan(
            recorder.sliceTotal,
            UInt64(SMBClient.StatelessManagerWait.window * 1_000_000_000),
            "已断开后必须立即结束，不能等满窗口"
        )
    }

    /// P2-1：一直没断开时按「宁可退役」收尾，等待也不超过窗口上限。
    func testStatelessWaitGivesUpAtTheWindowLimit() async {
        let flag = MutableConnectionFlag(true)
        let recorder = WaitRecorder()

        let disconnected = await SMBClient.waitUntilDisconnected(
            isConnected: { flag.isConnected },
            sleep: { recorder.recordSlice($0) },
            sleepUncancellable: { _ in XCTFail("未取消时不应走不可取消等待") }
        )

        XCTAssertFalse(disconnected, "实测仍连接时按「可能残留 PDU」保守退役")
        let window = UInt64(SMBClient.StatelessManagerWait.window * 1_000_000_000)
        XCTAssertGreaterThanOrEqual(recorder.sliceTotal, window)
        XCTAssertLessThanOrEqual(recorder.sliceTotal, window + 1)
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
/// 支持按**端口**分别注入错误（自定义端口候选回退的用例需要 1445 失败、445 成功）。
private final class HookRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storedConnectCount = 0
    private var storedDisconnectCount = 0
    private var storedProbeCount = 0
    private var storedGracefulValues: [Bool] = []
    private var storedConnectError: (any Error)?
    private var storedConnectErrorByPort: [Int: any Error] = [:]
    private var storedConnectCountByPort: [Int: Int] = [:]
    private var pendingPort: Int?
    private var storedObservedPorts: [Int] = []
    private var storedDisconnectError: (any Error)?
    private var storedProbeResult = false

    var connectCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return storedConnectCount
    }

    /// 按候选 URL 的实际端口统计建连次数（`smb://host` 没有显式端口，记为 445）。
    var connectCountByPort: [Int: Int] {
        lock.lock()
        defer { lock.unlock() }
        return storedConnectCountByPort
    }

    /// 真正尝试过的候选端口序列（含被预检否决前的端口；用于断言候选顺序）。
    var observedPorts: [Int] {
        lock.lock()
        defer { lock.unlock() }
        return storedObservedPorts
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

    /// 只让某个端口候选失败（模拟「自定义端口超时但 445 可用」）。
    func setConnectError(_ error: (any Error)?, forPort port: Int) {
        lock.lock()
        if let error {
            storedConnectErrorByPort[port] = error
        } else {
            storedConnectErrorByPort.removeValue(forKey: port)
        }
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
            probeReachable: { [self] _, _, _ in recordProbe() },
            observeCandidate: { [self] url in
                // `smb://host`（无显式端口）就是 445。
                observe(port: url.port ?? 445)
            }
        )
    }

    /// `observeCandidate` 记下的当前候选端口（建连紧随其后，不会被别的任务插队）。
    private func observe(port: Int) {
        lock.lock()
        pendingPort = port
        storedObservedPorts.append(port)
        lock.unlock()
    }

    private func recordConnect() throws {
        lock.lock()
        let port = pendingPort ?? 445
        storedConnectCount += 1
        storedConnectCountByPort[port, default: 0] += 1
        let error = storedConnectErrorByPort[port] ?? storedConnectError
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

/// 可变的「manager 实测连接状态」：模拟 defer disconnect 前后的观测变化。
private final class MutableConnectionFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Bool

    init(_ value: Bool) {
        self.value = value
    }

    var isConnected: Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set(_ newValue: Bool) {
        lock.lock()
        value = newValue
        lock.unlock()
    }
}

/// 记录 `waitUntilDisconnected` 的等待切片：区分可取消切片与补满窗口的不可取消等待。
private final class WaitRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var slices: [UInt64] = []
    private var uncancellable: [UInt64] = []

    var sliceCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return slices.count
    }

    var sliceTotal: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return slices.reduce(0, +)
    }

    var uncancellableCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return uncancellable.count
    }

    var uncancellableTotal: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return uncancellable.reduce(0, +)
    }

    func recordSlice(_ nanoseconds: UInt64) {
        lock.lock()
        slices.append(nanoseconds)
        lock.unlock()
    }

    func recordUncancellable(_ nanoseconds: UInt64) {
        lock.lock()
        uncancellable.append(nanoseconds)
        lock.unlock()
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
