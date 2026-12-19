# iOS WS-E 修复报告（fix/ios-audit-e）

- 仓库：`/Users/leo/Desktop/.bookself-wt/ios-audit-e`（worktree，分支 `fix/ios-audit-e`，基线 `713f386`）
- 审计报告：`/Users/leo/Desktop/Bookself_Audit_Report.md`
- 模拟器：`iPhone 17 Pro Max` / `B1EA2831-8FE1-43C1-B9D7-EADA4A0B9E77`（仅此一台）
- derivedDataPath：`/Users/leo/.hermes/cache/scratch/dd-ios-ws-e`
- 编译：`xcodebuild ... -destination 'generic/platform=iOS Simulator' ... build-for-testing CODE_SIGNING_ALLOWED=NO`
- 测试：`-only-testing:BookselfTests/<类名>`，逐条核对 `Executed N tests (N>0)`

---

## IOS-P0-04 阅读计划同步元数据与书籍元数据混放（pending/reading-plan.json 被当成书）

**改动**

- `Bookself/Services/LocalRecordStore.swift`
  - `FileSyncMetaStore.planURL(_:)`（约 L797-805）：路径从 `<server>/base/reading-plan.json`、`<server>/pending/reading-plan.json` 改为 `<server>/plan/base.json`、`<server>/plan/pending.json`（新增 `readingPlanDirectoryName = "plan"`）。
  - 新增 `FileSyncMetaStore.migrateLegacyReadingPlanFiles(in:)`（约 L757-792）：旧文件搬到 `plan/` 并删除遗留；新文件已存在则只删旧文件（旧快照不得回灌）；`moveItem` 失败退化为「复制 + 删」；全失败则保留原文件下轮重试。
  - 新增 `migrateLegacyReadingPlanFilesIfNeeded()` + `didMigrateReadingPlanFiles`（L757、L760）：进程内首次读/写计划元数据时自动迁移，老用户升级即生效。
  - `writeReadingPlanBaseline` 改为 `@discardableResult -> Bool`（P1-11 的前置改动，同一处）。
- `Bookself/Services/ReaderSyncCoordinator.swift`
  - `scanPending(identity:)`（约 L669-687）：列举前先 `FileSyncMetaStore.migrateLegacyReadingPlanFiles(in:)`；列举与过滤拆成可测的 `nonisolated static pendingFileNames(in:)` / `bookKeys(fromPendingNames:)`，`nonBookPendingKeys = ["reading-plan"]` 防御性排除计划键。
- `BookselfTests/PlanMetaStoreMigrationTests.swift`（新增，8 个用例，临时目录隔离，绝不碰宿主 App 容器）
- `Bookself.xcodeproj/project.pbxproj`：仅 4 行（`C1F1100300000000000000C1` / `C1F1100200000000000000C1`，PBXBuildFile / PBXFileReference / group children / Sources）

**变异证据（回退即红）**

把 `planURL` 改回 `<kind>/reading-plan.json`、`migrateLegacyReadingPlanFiles` 改成 `if true { return }`、`bookKeys` 去掉 `nonBookPendingKeys` 过滤后：

```
PlanMetaStoreMigrationTests.swift:183: error: ... testPlanPendingDoesNotCountAsBookOrRemainingPending :
  XCTAssertEqual failed: ("1") is not equal to ("0") - 存在计划待重试时 recordsRemainingPending 必须为 0
PlanMetaStoreMigrationTests.swift:184: error: ... XCTAssertFalse failed - 报告不该出现「仍待重试」，
  实际：阅读计划未同步；首页记录未同步；仍待重试 1 本
PlanMetaStoreMigrationTests.swift:166: error: ... testPendingScanIgnoresReadingPlanKey :
  XCTAssertEqual failed: ("["reading-plan", "a1b2c3"]") is not equal to ("["a1b2c3"]")
PlanMetaStoreMigrationTests.swift:109/110: error: ... 遗留 base/reading-plan.json / pending/reading-plan.json 必须删掉
     Executed 8 tests, with 19 failures (0 unexpected) in 0.484 (0.487) seconds
** TEST FAILED **
```

恢复修复后：

```
     Executed 8 tests, with 0 failures (0 unexpected) in 0.020 (0.023) seconds
** TEST SUCCEEDED **
```

**未测项**：真实 SMB 卷上的迁移（跨卷 moveItem 失败分支只在单元层面用不可写路径覆盖，未接 NAS 实测）；`LibraryStore` 侧对 `pending/` 的读取（WS-D 文件，见下）。

**留给主代理的契约项**

- WS-D `Models/LibraryStore.swift:1037-1045` 也在直接列举 `pending/*.json`。本线已保证新布局不再往 `pending/` 写计划文件，且升级时会把遗留文件搬走；但若 WS-D 那段有独立过滤逻辑，建议同样排除 `reading-plan`（双保险）。
- 计划元数据路径变更后，旧版本 App 读不到新位置的计划基线（单向兼容：新读旧，旧不读新）。跨设备混跑旧版本时计划基线会重建一次，不影响记录本身。

---

## IOS-P0-03 阅读计划锁：观察时长不持久 / 删锁不清空隐藏残留 / 删锁失败紧循环

**改动文件:行**

- `Bookself/Services/SidecarStore.swift`
  - `:797-832` `ReadingPlanLockPolicy`（未改语义，供测试引用阈值）
  - `:846-937` 新增 `ReadingPlanLockObservationStore`：按 `(serverIdentity, readingPlanLockPath)` + 指纹把**累计**观察时长落到 `UserDefaults`，同开机用 `systemUptime` 单调时钟、跨重启退化成墙上时钟差，回拨不累加，每锁保留 4 条指纹，上限 7 天
  - `:939-948` 新增 `ReadingPlanLockEnvironment` 协议（now / createDirectory / isStale / removeArtifacts / clearObservation / sleep）
  - `:962-982` 新增 `ReadingPlanLockAcquireLoop`：`createDirectory` 成功即返回；判定陈旧且**删除确认成功**→ 先 `clearObservation()` 再立即重建；否则一律走 deadline 检查 + 指数退避 sleep（无 `continue` 直通路径）
  - `:990-1030` 新增 `SMBReadingPlanLockEnvironment`（生产实现）
  - `:1104-1148` 新增 `ReadingPlanLockCleanup.removeAll` + `ReadingPlanLockFileSweeper` 协议：先删 `owner.json` → 列举并删目录内**全部可见子项**（含子目录）→ 补删已知 dot 残留（`.DS_Store` / `._.DS_Store` / `._owner.json` / `.AppleDouble` / `.TemporaryItems` / `.apdisk`）→ 删目录 → `exists` 复核；三者都失败才返回 `false` 并在最后一轮打日志
  - `:1210-1222` `SidecarStore` 新增 `serverIdentity`，`init(client:folderPath:serverIdentity:)`（默认参数，WS-D 现有 `SidecarStore(folderPath:)` 调用不受影响）
  - `:2202-2232` `acquireReadingPlanLock` 改为委托 `ReadingPlanLockAcquireLoop`，拿到锁后写 owner.json、登记 token、清观察记录；写 owner 失败则删锁并抛错
  - `:2294-2320` `isReadingPlanLockStale` / `observedLockSeconds` / `clearLockObservation`（`fileprivate`，供环境与 sweeper 调用）
  - `:2364-2375` `removeReadingPlanLockArtifacts` 返回 **确认性 Bool**，委托 `ReadingPlanLockCleanup.removeAll`
- `Bookself/Services/ReaderSyncCoordinator.swift:801`：`SidecarStore(... serverIdentity: identity)` —— 自动同步与手动「立即同步」两条路径现在共用同一份观察记录
- `Bookself/Services/LocalRecordStore.swift:149-156`：`ServerRecordStore` 的 `SidecarStore` 同样带上 `ReaderSyncCoordinator.identity(for: settings)`，避免换服务器串键
- `BookselfTests/ReadingPlanLockRecoveryTests.swift`（新增，11 用例）：空锁目录无 owner.json、含 `.DS_Store`/`._owner.json` 残留的锁目录、跨实例/跨重启累计、时钟回拨、换服务器不共享、确认删除才清记录、删锁失败退避、活锁超时+删锁永远失败
- `Bookself.xcodeproj/project.pbxproj`：仅 4 行（`C1F1100400000000000000C1` / `C1F1100500000000000000C1`）

**根因**：观察计时原本是 `SidecarStore` 实例字段 `(fingerprint, firstSeen)`。单次拿锁最多等 15 秒，而陈旧阈值是 120/300 秒，且自动同步与手动同步各持一个 `SidecarStore`、App 重启再清零 —— 崩溃留下的锁永远攒不到阈值。删锁只删 `owner.json` 就 `removeDirectory`，NAS 上的 dot 残留让删除永远失败，而失败分支无条件 `continue` 且把 `lockObservation` 清零，形成零延时紧循环 + 永远攒不够的观察时长。

**变异证据（回退即红，真实断言文本）**

四个变异分别对着 `SidecarStore.swift` 打回旧实现，跑同一条 `-only-testing:BookselfTests/ReadingPlanLockRecoveryTests`：

```
# 变异 A：observe 只返回本次差值（旧实例字段语义，不累计）
ReadingPlanLockRecoveryTests.swift:157: error: -[BookselfTests.ReadingPlanLockRecoveryTests testObservationAccumulatesAcrossInstancesAndRelaunch] :
  XCTAssertEqualWithAccuracy failed: ("300.0") is not equal to ("310.0") +/- ("0.001") - 跨重启后的观察时长必须接着累计，不能清零
     Executed 11 tests, with 1 failure (0 unexpected)
** TEST FAILED **

# 变异 B：删锁失败也清空观察记录（旧行为）
ReadingPlanLockRecoveryTests.swift:263: error: ... testConfirmedRemovalClearsObservationThenAcquires :
  XCTAssertEqual failed: ("2") is not equal to ("1") - 确认删锁后要清一次观察记录
ReadingPlanLockRecoveryTests.swift:242: error: ... testLockDeletionFailureKeepsObservationAndBacksOff :
  XCTAssertNil failed: "BudgetExhausted()" - 删锁失败后必须走 deadline 检查与退避 sleep，严禁无条件 continue 造成紧循环（本次 createDirectory 被调用了 201 次）
ReadingPlanLockRecoveryTests.swift:247: error: ... XCTAssertEqual failed: ("nil") is not equal to ("Optional(Bookself.ReadingPlanLockAcquireOutcome.timedOut)") - 删不掉脏锁时应当在 deadline 后超时失败，而不是无限等待
     Executed 11 tests, with 3 failures (0 unexpected)
** TEST FAILED **

# 变异 C：清理只删 owner.json（旧实现）
ReadingPlanLockRecoveryTests.swift:293: error: ... testCleanupRemovesHiddenLeftoversBeforeDeletingDirectory :
  XCTAssertTrue failed - 锁目录内含 .DS_Store / ._owner.json 时也必须能删掉（旧实现只删 owner.json）
ReadingPlanLockRecoveryTests.swift:295: error: ... XCTAssertFalse failed - 锁目录必须真的不存在了
     Executed 11 tests, with 2 failures (0 unexpected)
** TEST FAILED **

# 变异 D：失败分支无条件 continue（旧实现，无 deadline / 无退避）
ReadingPlanLockRecoveryTests.swift:271: error: ... testLiveLockTimesOutWithoutTouchingObservationOrArtifacts :
  XCTAssertEqual failed: ("nil") is not equal to ("Optional(...timedOut)") - 活锁必须等到 deadline 后超时失败，绝不去删别人的锁
ReadingPlanLockRecoveryTests.swift:242: error: ... XCTAssertNil failed: "BudgetExhausted()" ... （本次 createDirectory 被调用了 201 次）
ReadingPlanLockRecoveryTests.swift:252: error: ... XCTAssertGreaterThanOrEqual failed: ("0") is less than ("2") - 每一轮失败都必须退避 sleep
     Executed 11 tests, with 5 failures (0 unexpected)
** TEST FAILED **
```

恢复（`git checkout -- Bookself/Services/SidecarStore.swift`）后：

```
Test Case '-[BookselfTests.ReadingPlanLockRecoveryTests testCleanupRemovesHiddenLeftoversBeforeDeletingDirectory]' passed (0.038 seconds).
...（11 条全部 passed）
     Executed 11 tests, with 0 failures (0 unexpected) in 0.097 (0.169) seconds
** TEST SUCCEEDED **
```

**未测项**

- 真实 SMB 卷上的删目录失败/迟到成功（`exists` 复核分支）：`SMBClient` 不可注入到单测，只在 `FakeSweeper` 上覆盖语义；真实 NAS 行为待合并后手测。
- 15 秒真实超时下的行为（测试用 0.6 秒虚拟 deadline）：只验证了「有 deadline + 有退避」，未验证真实耗时。
- 观察记录跨 App 版本升级的迁移：旧版本没有该 key，等同首次运行（从 0 开始），未做数据迁移。

**留给主代理的契约项**

- `SidecarStore.init` 新增 `serverIdentity` 默认参数，WS-D/其它调用点不传也可编译，但**不传就退化成按锁路径分区**，换服务器会串观察时长；`Models/LibraryStore.swift` 里的 `SidecarStore(folderPath:)` 建议后续补 `serverIdentity:`（该文件属 WS-D，本线未改）。
- `SMBClient` 未新增/改任何方法签名：`list` / `removeFile` / `removeDirectory` / `exists` / `createDirectoryIfAbsent` 全部沿用既有签名，与 WS-D 的流式下载 extension 无歧义。

---
