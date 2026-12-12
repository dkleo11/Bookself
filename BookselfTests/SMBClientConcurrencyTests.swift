import Foundation
import XCTest
@testable import Bookself

// MARK: - 串行闸门状态机

/// 回归：后台→前台闪退的根因之一是 `disconnectShare` 与在飞读请求并发。
/// `SMBOperationGate` 是 SMBClient 里唯一允许进入 AMSMB2 manager 的入口：
/// 同一时刻只能有一个读/写/连接/断开，后续调用必须等前一个结束。
final class SMBOperationGateTests: XCTestCase {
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
}

// MARK: - helpers

private enum TaskSleepQuantum {
    static let nanoseconds: UInt64 = 1_000_000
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
