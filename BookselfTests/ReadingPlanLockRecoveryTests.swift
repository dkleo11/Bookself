import XCTest
@testable import Bookself

/// IOS-P0-03：阅读计划锁的「持续观察」必须跨实例 / 跨重启累计，删锁必须清空目录内
/// **全部**子项（含被 SMB 列举过滤的 dot 残留），删锁失败必须退避而不是紧循环。
///
/// 全部用注入的假实现跑，不接 NAS、不碰宿主 App 容器。
final class ReadingPlanLockRecoveryTests: XCTestCase {

    // MARK: - 假实现

    /// 可注入的锁环境：虚拟时钟 + 计数。`maxCreateCalls` 用来把「零延时紧循环」
    /// 变成可判定的失败，而不是让测试真的挂死。
    final class FakeLockEnvironment: ReadingPlanLockEnvironment, @unchecked Sendable {
        struct BudgetExhausted: Error {}

        private let stale: Bool
        private let removalConfirmed: Bool
        private let maxCreateCalls: Int
        private var acquiredOnCreateCall: Int?

        private(set) var createCallCount = 0
        private(set) var clearObservationCount = 0
        private(set) var sleeps: [TimeInterval] = []
        private var virtualNow: TimeInterval = 0

        init(
            stale: Bool,
            removalConfirmed: Bool,
            maxCreateCalls: Int = 200,
            acquiredOnCreateCall: Int? = nil
        ) {
            self.stale = stale
            self.removalConfirmed = removalConfirmed
            self.maxCreateCalls = maxCreateCalls
            self.acquiredOnCreateCall = acquiredOnCreateCall
        }

        func now() -> TimeInterval { virtualNow }

        func createDirectory() async throws -> Bool {
            createCallCount += 1
            if let acquiredOnCreateCall, createCallCount >= acquiredOnCreateCall {
                return true
            }
            if createCallCount > maxCreateCalls { throw BudgetExhausted() }
            return false
        }

        func isStale() async -> Bool { stale }

        func removeArtifacts() async -> Bool { removalConfirmed }

        func clearObservation() async { clearObservationCount += 1 }

        func sleep(_ seconds: TimeInterval) async {
            sleeps.append(seconds)
            virtualNow += seconds
        }
    }

    /// 内存假文件系统：`removeDirectory` 非递归（目录里还有子项就删不掉），
    /// 且 `visibleChildren` **过滤 dot 文件** —— 与 `SMBClient.list` 的行为一致。
    final class FakeSweeper: ReadingPlanLockFileSweeper, @unchecked Sendable {
        var directories: Set<String>
        var files: Set<String>

        init(directories: Set<String>, files: Set<String>) {
            self.directories = directories
            self.files = files
        }

        func visibleChildren(of path: String) async -> [(name: String, isDirectory: Bool)] {
            let prefix = path.hasSuffix("/") ? path : path + "/"
            var result: [(name: String, isDirectory: Bool)] = []
            for file in files.sorted() where file.hasPrefix(prefix) {
                let name = String(file.dropFirst(prefix.count))
                guard !name.contains("/"), !name.hasPrefix(".") else { continue }
                result.append((name: name, isDirectory: false))
            }
            for directory in directories.sorted() where directory != path && directory.hasPrefix(prefix) {
                let name = String(directory.dropFirst(prefix.count))
                guard !name.contains("/"), !name.hasPrefix(".") else { continue }
                result.append((name: name, isDirectory: true))
            }
            return result
        }

        func removeFile(_ path: String) async { files.remove(path) }

        func removeDirectory(_ path: String) async {
            guard directories.contains(path) else { return }
            let prefix = path.hasSuffix("/") ? path : path + "/"
            // 非递归语义：目录内还有东西就删不掉。
            if files.contains(where: { $0.hasPrefix(prefix) }) { return }
            if directories.contains(where: { $0 != path && $0.hasPrefix(prefix) }) { return }
            directories.remove(path)
        }

        func exists(_ path: String) async -> Bool {
            directories.contains(path) || files.contains(path)
        }
    }

    private let lockPath = "/share/Books/.bookself/reading-plan.lock"
    private let ownerPath = "/share/Books/.bookself/reading-plan.lock/owner.json"

    // MARK: - 观察时长：跨实例 / 跨重启必须连续

    func testEmptyLockDirectoryWithoutOwnerIsNotReclaimedTooEarly() {
        let threshold = ReadingPlanLockPolicy.foreignObservationSeconds
        XCTAssertFalse(
            ReadingPlanLockPolicy.isStale(
                owner: nil, localDeviceID: "dev", localProcessID: 1,
                activeTokens: [], observedSeconds: threshold - 1
            ),
            "没有 owner.json 的空锁目录不能只凭一次观察就回收"
        )
        XCTAssertTrue(
            ReadingPlanLockPolicy.isStale(
                owner: nil, localDeviceID: "dev", localProcessID: 1,
                activeTokens: [], observedSeconds: threshold
            ),
            "持续观察到阈值后必须回收，否则空锁目录永久卡死同步"
        )
    }

    func testObservationAccumulatesAcrossInstancesAndRelaunch() {
        // 模拟两次「App 启动」：ObservationStore 不持有实例状态，因此跨
        // SidecarStore 实例（自动同步 / 手动同步 / 重启后）都是接着算。
        let identity = "smb://nas/Books"
        let key = ReadingPlanLockObservationStore.storageKey(identity: identity, lockPath: lockPath)
        let suiteName = "ReadingPlanLockRecoveryTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer {
            defaults.removeObject(forKey: key)
            defaults.removePersistentDomain(forName: suiteName)
        }

        // 第一次进程：开机 1000 秒，观察到 t=1010 / 1020，累计 10 秒。
        _ = ReadingPlanLockObservationStore.observe(
            identity: identity, lockPath: lockPath, fingerprint: "absent",
            now: Date(timeIntervalSince1970: 1_700_000_000), uptime: 1_010, defaults: defaults
        )
        let firstSample = ReadingPlanLockObservationStore.observe(
            identity: identity, lockPath: lockPath, fingerprint: "absent",
            now: Date(timeIntervalSince1970: 1_700_000_010), uptime: 1_020, defaults: defaults
        )
        XCTAssertEqual(firstSample, 10, accuracy: 0.001, "同一次开机内累计时长必须是两次采样的差")

        // 第二次进程（同一台设备，但崩溃重启后进程 / 实例都不一样）：
        // 开机 5 秒时再看，跨重启只能退化成墙上时钟差，但**必须接着累计**。
        let afterRelaunch = ReadingPlanLockObservationStore.observe(
            identity: identity, lockPath: lockPath, fingerprint: "absent",
            now: Date(timeIntervalSince1970: 1_700_000_310), uptime: 5, defaults: defaults
        )
        XCTAssertEqual(afterRelaunch, 310, accuracy: 0.001, "跨重启后的观察时长必须接着累计，不能清零")
        XCTAssertTrue(
            ReadingPlanLockPolicy.isStale(
                owner: nil, localDeviceID: "dev", localProcessID: 2,
                activeTokens: [], observedSeconds: afterRelaunch
            ),
            "累计到阈值后重启也必须能回收陈旧锁"
        )
    }

    func testClockGoingBackwardsDoesNotAccumulate() {
        let identity = "smb://nas/Books"
        let key = ReadingPlanLockObservationStore.storageKey(identity: identity, lockPath: lockPath)
        let suiteName = "ReadingPlanLockRecoveryTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer {
            defaults.removeObject(forKey: key)
            defaults.removePersistentDomain(forName: suiteName)
        }

        _ = ReadingPlanLockObservationStore.observe(
            identity: identity, lockPath: lockPath, fingerprint: "absent",
            now: Date(timeIntervalSince1970: 1_700_000_000), uptime: 1_000, defaults: defaults
        )
        // 用户把时钟往回拨：跨重启分支算出来是负数，绝不能变成负累计。
        let afterClockRollback = ReadingPlanLockObservationStore.observe(
            identity: identity, lockPath: lockPath, fingerprint: "absent",
            now: Date(timeIntervalSince1970: 1_600_000_000), uptime: 3, defaults: defaults
        )
        XCTAssertEqual(afterClockRollback, 0, accuracy: 0.001, "时钟回拨不得产生负累计")
    }

    func testDifferentServerIdentityDoesNotShareObservation() {
        let suiteName = "ReadingPlanLockRecoveryTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        _ = ReadingPlanLockObservationStore.observe(
            identity: "smb://nas-a/Books", lockPath: lockPath, fingerprint: "absent",
            now: Date(timeIntervalSince1970: 1_700_000_000), uptime: 1_000, defaults: defaults
        )
        let otherServer = ReadingPlanLockObservationStore.observe(
            identity: "smb://nas-b/Books", lockPath: lockPath, fingerprint: "absent",
            now: Date(timeIntervalSince1970: 1_700_000_000), uptime: 1_000, defaults: defaults
        )
        XCTAssertEqual(otherServer, 0, accuracy: 0.001, "换服务器不得继承另一台服务器的观察时长")
    }

    func testClearRemovesEveryFingerprintOfTheLock() {
        let identity = "smb://nas/Books"
        let key = ReadingPlanLockObservationStore.storageKey(identity: identity, lockPath: lockPath)
        let suiteName = "ReadingPlanLockRecoveryTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        _ = ReadingPlanLockObservationStore.observe(
            identity: identity, lockPath: lockPath, fingerprint: "absent",
            now: Date(), uptime: 1, defaults: defaults
        )
        _ = ReadingPlanLockObservationStore.observe(
            identity: identity, lockPath: lockPath, fingerprint: "tokenA",
            now: Date(), uptime: 2, defaults: defaults
        )
        XCTAssertEqual(
            ReadingPlanLockObservationStore.load(identity: identity, lockPath: lockPath, defaults: defaults).count, 2
        )
        ReadingPlanLockObservationStore.clear(identity: identity, lockPath: lockPath, defaults: defaults)
        XCTAssertTrue(
            ReadingPlanLockObservationStore.load(identity: identity, lockPath: lockPath, defaults: defaults).isEmpty,
            "确认删锁后必须把所有指纹的观察记录一起清掉"
        )
        XCTAssertNil(defaults.object(forKey: key))
    }

    // MARK: - 拿锁循环：删锁失败不许紧循环

    func testLockDeletionFailureKeepsObservationAndBacksOff() async {
        let environment = FakeLockEnvironment(stale: true, removalConfirmed: false)
        var outcome: ReadingPlanLockAcquireOutcome?
        var thrown: Error?
        do {
            outcome = try await ReadingPlanLockAcquireLoop.run(environment, waitSeconds: 0.6)
        } catch {
            thrown = error
        }
        XCTAssertNil(
            thrown,
            "删锁失败后必须走 deadline 检查与退避 sleep，严禁无条件 continue 造成紧循环"
                + "（本次 createDirectory 被调用了 \(environment.createCallCount) 次）"
        )
        XCTAssertEqual(outcome, .timedOut, "删不掉脏锁时应当在 deadline 后超时失败，而不是无限等待")
        XCTAssertEqual(
            environment.clearObservationCount, 0,
            "没确认锁目录已不存在前，禁止清空观察记录（清空就等于让陈旧锁永远攒不够阈值）"
        )
        XCTAssertGreaterThanOrEqual(environment.sleeps.count, 2, "每一轮失败都必须退避 sleep")
        XCTAssertTrue(environment.sleeps.allSatisfy { $0 > 0 }, "sleep 时长必须大于 0，不能退化成空转")
    }

    func testConfirmedRemovalClearsObservationThenAcquires() async throws {
        // 第一次建目录失败（锁在），判定陈旧 + 删除确认成功 → 立刻重建拿到锁。
        let environment = FakeLockEnvironment(
            stale: true, removalConfirmed: true, acquiredOnCreateCall: 2
        )
        let outcome = try await ReadingPlanLockAcquireLoop.run(environment, waitSeconds: 0.6)
        XCTAssertEqual(outcome, .acquired)
        XCTAssertEqual(environment.clearObservationCount, 1, "确认删锁后要清一次观察记录")
        XCTAssertEqual(environment.createCallCount, 2, "删锁确认成功应立刻重试建目录，不 sleep")
        XCTAssertTrue(environment.sleeps.isEmpty)
    }

    func testLiveLockTimesOutWithoutTouchingObservationOrArtifacts() async {
        let environment = FakeLockEnvironment(stale: false, removalConfirmed: false)
        let outcome = try? await ReadingPlanLockAcquireLoop.run(environment, waitSeconds: 0.6)
        XCTAssertEqual(outcome, .timedOut, "活锁必须等到 deadline 后超时失败，绝不去删别人的锁")
        XCTAssertEqual(environment.clearObservationCount, 0)
        XCTAssertGreaterThanOrEqual(environment.sleeps.count, 2)
    }

    // MARK: - 删锁：必须清空目录内全部子项（含隐藏残留）

    func testCleanupRemovesHiddenLeftoversBeforeDeletingDirectory() async {
        let sweeper = FakeSweeper(
            directories: [lockPath, "/share/Books/.bookself/reading-plan.lock/nested"],
            files: [
                ownerPath,
                "/share/Books/.bookself/reading-plan.lock/.DS_Store",
                "/share/Books/.bookself/reading-plan.lock/._owner.json",
                "/share/Books/.bookself/reading-plan.lock/stale.tmp",
            ]
        )
        sweeper.directories.remove("/share/Books/.bookself/reading-plan.lock/nested") // 只留一个空子目录

        let removed = await ReadingPlanLockCleanup.removeAll(
            lockPath: lockPath, ownerPath: ownerPath, using: sweeper, retryDelaySeconds: 0
        )
        XCTAssertTrue(removed, "锁目录内含 .DS_Store / ._owner.json 时也必须能删掉（旧实现只删 owner.json）")
        let stillThere = await sweeper.exists(lockPath)
        XCTAssertFalse(stillThere, "锁目录必须真的不存在了")
    }

    func testCleanupDeletesEmptyLockDirectoryWithoutOwner() async {
        // 建目录后瞬间崩溃：目录里连 owner.json 都没有。
        let sweeper = FakeSweeper(directories: [lockPath], files: [])
        let removed = await ReadingPlanLockCleanup.removeAll(
            lockPath: lockPath, ownerPath: ownerPath, using: sweeper, retryDelaySeconds: 0
        )
        XCTAssertTrue(removed, "无 owner.json 的空锁目录必须能直接删掉")
        let stillThere = await sweeper.exists(lockPath)
        XCTAssertFalse(stillThere)
    }

    func testCleanupReportsFailureWhenDirectoryCannotBeRemoved() async {
        // Samba 一直拒绝删目录（这里用「目录里有个删不掉的子项」模拟）。
        let sweeper = AlwaysFailingSweeper(lockPath: lockPath)
        let removed = await ReadingPlanLockCleanup.removeAll(
            lockPath: lockPath, ownerPath: ownerPath, using: sweeper, retryDelaySeconds: 0
        )
        XCTAssertFalse(removed, "删不掉必须返回 false —— 调用方要据此保留观察记录并退避重试")
        XCTAssertEqual(sweeper.removeDirectoryAttempts, ReadingPlanLockCleanup.maxAttempts)
    }

    /// 目录永远删不掉：`removeDirectory` 无效、`exists` 恒真。
    final class AlwaysFailingSweeper: ReadingPlanLockFileSweeper, @unchecked Sendable {
        let lockPath: String
        private(set) var removeDirectoryAttempts = 0

        init(lockPath: String) { self.lockPath = lockPath }

        func visibleChildren(of path: String) async -> [(name: String, isDirectory: Bool)] { [] }
        func removeFile(_ path: String) async {}
        func removeDirectory(_ path: String) async {
            if path == lockPath { removeDirectoryAttempts += 1 }
        }
        func exists(_ path: String) async -> Bool { path == lockPath }
    }
}
