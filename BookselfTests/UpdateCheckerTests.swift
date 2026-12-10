import XCTest
@testable import Bookself

/// 更新检查的回归测试：版本/构建号比较、渠道匹配、一次性提示、节流与错误路径。
/// 覆盖需求里的「新/旧版、去重、断网、节流、自动关闭」，并证明同一条目不会被另一个渠道误用。
final class UpdateCheckerTests: XCTestCase {

    // MARK: - 版本 / 构建号比较

    func testNewerVersionPrompts() {
        XCTAssertTrue(UpdateLogic.isNewer(remoteVersion: "1.1", remoteBuild: "2",
                                          localVersion: "1.0", localBuild: "1"))
    }

    func testOlderVersionDoesNotPrompt() {
        XCTAssertFalse(UpdateLogic.isNewer(remoteVersion: "0.9", remoteBuild: "9",
                                           localVersion: "1.0", localBuild: "1"))
        XCTAssertFalse(UpdateLogic.isNewer(remoteVersion: "1.0", remoteBuild: "1",
                                           localVersion: "1.0", localBuild: "1"))
        XCTAssertFalse(UpdateLogic.isNewer(remoteVersion: "1.0.0", remoteBuild: "1",
                                           localVersion: "1.0", localBuild: "1"),
                       "1.0 与 1.0.0 补零后相等，不能当新版")
    }

    /// 版本号跨位比较按数值：1.10 > 1.9（字符串比较会判反）。
    func testVersionComparedNumericallyNotLexically() {
        XCTAssertTrue(UpdateLogic.isNewer(remoteVersion: "1.10", remoteBuild: "1",
                                          localVersion: "1.9", localBuild: "99"))
        XCTAssertFalse(UpdateLogic.isNewer(remoteVersion: "1.9", remoteBuild: "100",
                                           localVersion: "1.10", localBuild: "1"),
                       "版本号更低时，更大的构建号不能把它判成新版")
    }

    /// 同一版本重新打包：构建号更大 = 有新版。
    func testBuildBumpOnSameVersionCountsAsNewer() {
        XCTAssertTrue(UpdateLogic.isNewer(remoteVersion: "1.0", remoteBuild: "12",
                                          localVersion: "1.0", localBuild: "11"))
        XCTAssertFalse(UpdateLogic.isNewer(remoteVersion: "1.0", remoteBuild: "11",
                                           localVersion: "1.0", localBuild: "12"))
    }

    /// 构建号解析不出来时只看版本号；都解析不出来一律不判新版（宁可漏提示，不能误报）。
    func testUnparsableBuildFallsBackToVersion() {
        XCTAssertTrue(UpdateLogic.isNewer(remoteVersion: "2.0", remoteBuild: "beta",
                                          localVersion: "1.0", localBuild: "abc"))
        XCTAssertFalse(UpdateLogic.isNewer(remoteVersion: "1.0", remoteBuild: "beta",
                                           localVersion: "1.0", localBuild: "abc"))
        XCTAssertFalse(UpdateLogic.isNewer(remoteVersion: "", remoteBuild: "",
                                           localVersion: "1.0", localBuild: "1"))
    }

    // MARK: - 一次性提示键

    func testPromptKeyIncludesVersionAndBuild() {
        XCTAssertEqual(UpdateLogic.promptKey(version: "1.1", build: "2"), "1.1/2")
        XCTAssertNotEqual(UpdateLogic.promptKey(version: "1.1", build: "2"),
                          UpdateLogic.promptKey(version: "1.1", build: "3"),
                          "同版本换构建号必须算下一个版本，需要再提示一次")
    }

    // MARK: - 节流

    func testThrottleWindow() {
        let now = Date()
        XCTAssertTrue(UpdateLogic.shouldCheck(lastCheckAt: nil, now: now, autoEnabled: true, interval: 7200))
        XCTAssertFalse(UpdateLogic.shouldCheck(lastCheckAt: now.addingTimeInterval(-60), now: now,
                                               autoEnabled: true, interval: 7200))
        XCTAssertTrue(UpdateLogic.shouldCheck(lastCheckAt: now.addingTimeInterval(-7201), now: now,
                                              autoEnabled: true, interval: 7200))
        XCTAssertFalse(UpdateLogic.shouldCheck(lastCheckAt: nil, now: now, autoEnabled: false, interval: 7200),
                       "自动检查关闭后永远不检查")
    }

    // MARK: - 软件源解析（渠道分开）

    private func feedData(iosVersion: String = "9.9", iosBuild: Int = 99,
                          androidVersion: String = "7.7", androidBuild: Int = 77) -> Data {
        let json = """
        {
          "name": "Bookself",
          "apps": [
            {
              "name": "Bookself",
              "bundleIdentifier": "com.leo.bookself",
              "versions": [
                { "version": "\(iosVersion)", "buildVersion": \(iosBuild), "localizedDescription": "iOS 9.9 说明" },
                { "version": "1.0", "buildVersion": 1, "localizedDescription": "旧版" }
              ]
            },
            {
              "name": "Bookself Android",
              "platform": "android",
              "androidPackageName": "com.leo.bookself",
              "versions": [
                { "version": "\(androidVersion)", "buildVersion": \(androidBuild), "localizedDescription": "Android 7.7 说明" }
              ]
            }
          ]
        }
        """
        return Data(json.utf8)
    }

    func testFeedPicksiOSEntryNotAndroidEntry() throws {
        let latest = try UpdateFeed.latest(in: feedData(), channel: .ios, bundleID: "com.leo.bookself")
        XCTAssertEqual(latest.version, "9.9")
        XCTAssertEqual(latest.build, "99")
        XCTAssertEqual(latest.notes, "iOS 9.9 说明")
    }

    func testFeedPicksAndroidEntryForAndroidChannel() throws {
        let latest = try UpdateFeed.latest(in: feedData(), channel: .android, bundleID: "com.leo.bookself")
        XCTAssertEqual(latest.version, "7.7", "同一个包名共存时 Android 必须拿到自己那条")
        XCTAssertEqual(latest.build, "77")
    }

    /// buildVersion 写成数字、version 写成数字都要能读（AltStore 源两种写法都有）。
    func testFeedAcceptsNumericScalars() throws {
        let json = """
        { "apps": [ { "bundleIdentifier": "com.leo.bookself", "versions": [ { "version": 2, "buildVersion": "20" } ] } ] }
        """
        let latest = try UpdateFeed.latest(in: Data(json.utf8), channel: .ios, bundleID: "com.leo.bookself")
        XCTAssertEqual(latest.version, "2")
        XCTAssertEqual(latest.build, "20")
    }

    func testFeedMissingChannelThrows() {
        let json = #"{"apps":[{"bundleIdentifier":"com.other.app","versions":[{"version":"1.0","buildVersion":1}]}]}"#
        XCTAssertThrowsError(try UpdateFeed.latest(in: Data(json.utf8), channel: .ios, bundleID: "com.leo.bookself"))
    }

    func testFeedGarbageThrows() {
        XCTAssertThrowsError(try UpdateFeed.latest(in: Data("<html>nope".utf8),
                                                   channel: .ios, bundleID: "com.leo.bookself"))
    }

    // MARK: - 软件源里的版本顺序

    /// `versions[]` 顺序不可信时取真正最新的那条：旧版排在前面不能被当成新版
    /// （否则会提示用户「升级」到更旧的版本，或漏掉真正的新版）。
    func testFeedPicksNewestByVersionNotByOrder() throws {
        let json = """
        { "apps": [ { "bundleIdentifier": "com.leo.bookself", "versions": [
            { "version": "1.0.9", "buildVersion": 9, "localizedDescription": "旧" },
            { "version": "1.0.10", "buildVersion": 10, "localizedDescription": "新" }
        ] } ] }
        """
        let latest = try UpdateFeed.latest(in: Data(json.utf8), channel: .ios, bundleID: "com.leo.bookself")
        XCTAssertEqual(latest.version, "1.0.10", "1.0.10 比 1.0.9 新，与其在数组里的位置无关")
        XCTAssertEqual(latest.build, "10")
        XCTAssertEqual(latest.notes, "新", "说明文字必须跟着被选中的那条版本走")
    }

    /// 同版本号重新打包时按构建号挑。
    func testFeedPicksNewestBuildOnSameVersion() throws {
        let json = """
        { "apps": [ { "bundleIdentifier": "com.leo.bookself", "versions": [
            { "version": "1.2", "buildVersion": 7 },
            { "version": "1.2", "buildVersion": 21 }
        ] } ] }
        """
        let latest = try UpdateFeed.latest(in: Data(json.utf8), channel: .ios, bundleID: "com.leo.bookself")
        XCTAssertEqual(latest.build, "21")
    }

    func testFeedNewestKeepsFirstWhenAllUnparseable() throws {
        let json = """
        { "apps": [ { "bundleIdentifier": "com.leo.bookself", "versions": [
            { "version": "beta", "buildVersion": "?" },
            { "version": "nightly", "buildVersion": "?" }
        ] } ] }
        """
        let latest = try UpdateFeed.latest(in: Data(json.utf8), channel: .ios, bundleID: "com.leo.bookself")
        XCTAssertEqual(latest.version, "beta", "都解析不了时保持确定：取第一条")
    }

    // MARK: - 检查器（注入网络，不碰真实 UserDefaults）

    @MainActor
    private func makeChecker(feed: Data?, autoCheck: Bool = true) -> (UpdateChecker, UserDefaults) {
        let suite = "UpdateCheckerTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.set(autoCheck, forKey: UpdateDefaults.autoCheck)
        let checker = UpdateChecker(defaults: defaults, fetch: { _ in
            guard let feed else { throw UpdateChecker.CheckFailure.offline }
            return feed
        })
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return (checker, defaults)
    }

    @MainActor
    func testCheckerPromptsOncePerVersion() async {
        let (checker, defaults) = makeChecker(feed: feedData())
        let first = await checker.checkNow()
        XCTAssertEqual(first, .prompted("9.9"))
        XCTAssertEqual(checker.prompt?.version, "9.9")
        XCTAssertEqual(defaults.string(forKey: UpdateDefaults.prompted), "9.9/99")

        // 同一次运行内再检查（保留已提示记录）：不再弹窗
        checker.prompt = nil
        let second = await checker.checkNow()
        XCTAssertEqual(second, .alreadyNotified("9.9"))
        XCTAssertNil(checker.prompt)
    }

    /// 发行新版本（版本/构建号都变）后必须重新提示一次。
    @MainActor
    func testCheckerPromptsAgainForNextVersion() async {
        let suite = "UpdateCheckerTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }

        let first = UpdateChecker(defaults: defaults, fetch: { _ in self.feedData() })
        _ = await first.checkNow()
        XCTAssertEqual(defaults.string(forKey: UpdateDefaults.prompted), "9.9/99")

        // 软件源换成 9.10/100：组合不同 → 必须再提示一次
        let next = UpdateChecker(defaults: defaults, fetch: { _ in
            self.feedData(iosVersion: "9.10", iosBuild: 100)
        })
        next.prompt = nil
        let result = await next.checkNow()
        XCTAssertEqual(result, .prompted("9.10"))
        XCTAssertEqual(defaults.string(forKey: UpdateDefaults.prompted), "9.10/100")
    }

    @MainActor
    func testCheckerUpToDate() async {
        let (checker, _) = makeChecker(feed: feedData(iosVersion: "0.9", iosBuild: 9))
        let result = await checker.checkNow()
        guard case .upToDate(let text) = result else { return XCTFail("旧版本必须报已是最新，得到 \(result)") }
        XCTAssertEqual(text, "\(BookselfVersion.short) (\(BookselfVersion.build))")
        XCTAssertNil(checker.prompt)
    }

    /// 断网：自动检查静默失败（不弹窗），手动检查给出可读错误。
    @MainActor
    func testOfflineFailsWithoutPrompt() async {
        let (checker, _) = makeChecker(feed: nil)
        let result = await checker.checkNow()
        guard case .failed(let message) = result else { return XCTFail("断网必须返回 failed，得到 \(result)") }
        XCTAssertFalse(message.isEmpty)
        XCTAssertNil(checker.prompt)

        await checker.checkIfDue()
        XCTAssertNil(checker.prompt)
    }

    /// 软件源与发布页硬编码为官方地址，设置里不可更改；任何 defaults 状态下都生效。
    @MainActor
    func testOfficialFeedAndReleasePageAreHardcoded() async {
        let suite = "UpdateCheckerTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let checker = UpdateChecker(defaults: defaults, fetch: { _ in self.feedData() })
        XCTAssertEqual(checker.feedURL.absoluteString, "https://dkleo11.github.io/Bookself/source.json")
        XCTAssertEqual(checker.releasePageURL.absoluteString,
                       "https://github.com/dkleo11/Bookself/releases/latest")
        // 硬编码源意味着手动检查总能发起请求（fetch 注入，不碰真实网络）
        let result = await checker.checkNow()
        XCTAssertEqual(result, .prompted("9.9"))
    }

    /// 节流：刚检查过 → 启动时的自动检查不再请求（用 fetch 次数证明，不看时长）。
    @MainActor
    func testAutoCheckThrottledWithinWindow() async {
        let suite = "UpdateCheckerTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        defaults.set(Date(), forKey: UpdateDefaults.lastCheckAt)
        var fetches = 0
        let checker = UpdateChecker(defaults: defaults, fetch: { _ in
            fetches += 1
            return Data()
        })
        await checker.checkIfDue()
        XCTAssertEqual(fetches, 0, "节流窗口内不能再次请求")
        // 手动检查不受节流限制
        _ = await checker.checkNow()
        XCTAssertEqual(fetches, 1)
    }

    /// 自动检查关闭：启动与回前台都不请求；手动检查仍然可用。
    @MainActor
    func testAutoCheckDisabledSkipsRequest() async {
        let suite = "UpdateCheckerTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        defaults.set(false, forKey: UpdateDefaults.autoCheck)
        var fetches = 0
        let checker = UpdateChecker(defaults: defaults, fetch: { _ in
            fetches += 1
            return self.feedData()
        })
        await checker.checkIfDue()
        XCTAssertEqual(fetches, 0, "自动检查关闭后启动 / 回前台都不能发请求")
        XCTAssertNil(checker.prompt)

        let manual = await checker.checkNow()
        XCTAssertEqual(manual, .prompted("9.9"), "手动检查不受开关限制")
    }
}
