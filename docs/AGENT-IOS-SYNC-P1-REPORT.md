# iOS 同步审查 P1-1 / P1-2 修复报告

- 日期：2026-12-10
- 范围：只修 `docs/REVIEW-IOS-WAVE1-2.md` 的 **P1-1（阅读计划并发直写）** 与 **P1-2（记录增量拉取基线）**
- 未改：`Bookself/Features/Reader/**`、Android、`LibraryStore` UI/存储主逻辑；未 `git commit`
- 编译/测试：`DerivedDataAgentSyncFix`，模拟器 `iPhone 17 Pro (338E8B41-…)`（复用，未 boot/kill）

## P1-1 阅读计划直写覆盖（lost-update / 半文件读取）

### 修法

1. **写前重读 + 合并**：`saveReadingPlan` 每次写入前重新 `loadReadingPlan()` 服务器最新副本，
   用 `ReadingPlanWrite.merged(intended:server:now:deviceName:)` 合并：目标按 `goalUpdatedAt` LWW，
   每天每设备取 `max(秒数)`，再清洗/盖本次 `updatedAt` 与写入设备名。
2. **跨设备写锁**：SMB 没有 CAS，改用「**独占创建目录**」作为互斥原语：
   `.bookself/reading-plan.lock` 由 `SMBClient.createDirectoryIfAbsent` 创建（已存在返回 false，
   不吞掉 `EEXIST`/`fileWriteFileExists`）。拿锁最多等 ~1.5s；拿不到（服务器不允许建目录、
   对端崩溃留下旧锁）就**无锁继续**，由回读确认兜底，绝不因锁失败让计划永远同步不上去。
   陈旧锁（目录 mtime > 30s）才会被清；取不到 mtime 时不碰。
3. **写后回读确认**：写完主文件立即 `loadReadingPlan()` 回读，`ReadingPlanWrite.confirmed`
   校验「本次写入的每台设备当天秒数仍在」且「目标没有被更旧的版本盖回」。
   失败（另一台设备在窗口里插入，或主文件半截导致回读退到旧 `.bak`）→ 保留本次合并结果
   重读重合并，最多 3 次；仍失败抛 `ReadingPlanWriteConflictError`，本机 pending 保留待重试，
   不谎报成功。
4. **半文件读取窗口**：`loadReadingPlan` 解析失败时先等 150ms **重读一次主文件**（覆盖写
   不是原子的，半截 JSON 通常瞬间就完整），仍失败才回退 `.bak`；空文件同样走重读/`.bak`。
   主文件缺失 → `.bak`；两者都没有才返回 nil；坏且无备份才抛 `CorruptSidecarError`。
5. **调用方用确认后的内容**：`syncReadingPlanNow` 之前用「本地合并的那份」写基线，
   若 `saveReadingPlan` 内部又合并了另一台设备的写入，基线会落后服务器。现在
   `saveReadingPlan` 返回**回读确认过的最终记录**，`ReadingPlanLocal.apply` / 基线 /
   pending 清理 / 旧快照回写全部用这份。

字段契约不变：仍是 `version / dailyGoalMinutes / goalUpdatedAt / days / updatedAt / deviceName`
六个键（新增测试锁定），不改 `ReadingPlanRecord` 的 Codable 形状。

### 文件:行

- `Bookself/Services/SidecarStore.swift:468-508`：`RemoteFileStamp`（P1-2 共用）
- `Bookself/Services/SidecarStore.swift:511-556`：`ReadingPlanWrite.merged` / `confirmed`
- `Bookself/Services/SidecarStore.swift:550-556`：`ReadingPlanWriteConflictError`
- `Bookself/Services/SidecarStore.swift:984-1026`：`loadReadingPlan` 半文件重读
- `Bookself/Services/SidecarStore.swift:1036-1160`：锁路径 / `saveReadingPlan` / 回读重试 / 锁获取释放
- `Bookself/Services/SMBClient.swift:696-737`：`createDirectoryIfAbsent` / `removeDirectory`
- `Bookself/Services/SMBClient.swift:873-881`：`isAlreadyExists`（POSIX EEXIST + Cocoa 516）
- `Bookself/Services/ReaderSyncCoordinator.swift:244-281`：`syncReadingPlanNow` 用确认后的 `final`

### 测试

`BookselfTests/ReadingTimeTests.swift` 新增 4 条纯逻辑用例：

- `testPlanWriteMergeBeforeOverwriteKeepsConcurrentDeviceSeconds`（`:379`）：
  两台设备都从旧 server 合并写入，B 的覆盖会丢 A 的秒数 → `confirmed` 必须发现；
  重读重合并后 A/B/旧设备秒数与更新目标全部保留（lost-update 回归）。
- `testPlanWriteConfirmationAcceptsAnotherDeviceNewerGoal`（`:413`）：对端更晚的目标是合法收敛。
- `testPlanWriteConfirmationRejectsLostSecondsAndGoalRollback`（`:427`）：丢秒 / 旧目标回盖 / 秒数回退都判未确认。
- `testPlanWriteKeepsFieldContractAfterMerge`（`:455`）：合并后 JSON 仍是六个契约键。

### 已知限制

- 锁是**协作锁**：只有本版本 iOS 客户端会创建/遵守；Android / 旧客户端仍可能直接写。
  它们与 iOS 的交错只能由回读确认兜底（可能多写一两次），不能完全串行化。
- 拿不到锁 1.5s 后无锁写入；极端「对端写完并已回读确认，本端随后才写」的交错仍可能丢一次更新
  （SMB 无 CAS 的物理上限）。缩窗手段已全部用上：锁、写前重读、回读确认、最多 3 次重合并。
- `.bak` 仍是直接写（该 Samba 上 rename 覆盖会 `STATUS_OBJECT_NAME_COLLISION`）；它只是兜底副本，
  主文件损坏时最多丢「本次正在写的那一份」，不会丢上一份完整计划。
- 服务器不报目录 mtime 时旧锁不会被自动清理：之后每次计划同步会多等 ~1.25s 再降级为无锁写，
  不影响正确性（回读确认仍在），只是少一层互斥。

## P1-2 记录增量拉取基线（mtime vs 本地 updatedAt 跨时钟永久漏拉）

### 修法

1. **同源指纹替代跨时钟比较**：`SidecarStore.recordStamps()` 在**同一次目录枚举**里取
   `records/*.json` 的 `mtime + 字节数`，封装成 `RemoteFileStamp`（`TimeInterval` 保留小数秒，
   `size` 补足「同一秒内两次写」的区分）。
2. **纯逻辑门**：`RecordPullGate.needsPull(server:baseline:)`：
   - 没枚举到服务器指纹（目录列表失败）→ **拉**（保守逐本读，保持原「列表失败退回逐本读」语义）；
   - 没有基线指纹（首次 / 从旧版本升级）→ **拉**，成功后补写指纹；
   - 否则只比同一来源的指纹（mtime 差 >0.5ms 或大小变化 → 拉）。
   **彻底删除** `modified <= baseline.updatedAt + 2s` 这条「NAS mtime vs 设备记录时钟」比较。
3. **删除二次跨时钟判断**：不再用 `remote.updatedAt < baseline.updatedAt` 挡拉取——文件指纹
   已证明服务器这份在「上次接受的那份」之后被改过；再比内部时间会把**时钟略慢设备**刚写的
   记录永久挡掉（这正是原 bug 的另一半）。
4. **基线写序**：`RecordSyncUI.apply` 改为返回 `Bool`（书是否仍在当前书库）；`pullRecords`
   在 **apply 成功之后**才 `writeBaseline` + `writeServerStamp`。书不在书库（列表刷新窗口）
   就不推进基线，下一轮同一份内容还会再拉，不会永久漏。
5. **指纹取本次枚举值**：写基线时用 gate 用的那个 `serverStamp`（不是读完再 stat），
   避免「枚举之后对端又写」被记成已看过。没有枚举指纹时清掉旧指纹，下一轮继续保守拉。

契约不变：`BookRecord` / 侧车 JSON 没有新增字段；指纹单独存
`Documents/Records/SyncMeta/<server>/stamp/<bookKey>.json`（与基线/pending 同层，按服务器身份分区）。

### 文件:行

- `Bookself/Services/SidecarStore.swift:468-508`：`RemoteFileStamp.differs` / `RecordPullGate`
- `Bookself/Services/SidecarStore.swift:635-649`：`recordStamps()`（mtime + size）
- `Bookself/Services/LocalRecordStore.swift:787-805`：`read/write/clearServerStamp`
- `Bookself/Services/ReaderSyncCoordinator.swift:966-1032`：`pullRecords` 指纹门 / 删除二次时钟判断 /
  apply 后再写基线
- `Bookself/Services/ReaderSyncCoordinator.swift:1306-1316`：`RecordSyncUI.apply` 返回是否已应用

### 测试

`BookselfTests/ReadingTimeTests.swift` 新增 3 条：

- `testRecordPullGateDoesNotCompareServerMtimeWithRecordLocalClock`（`:313`）：先证明旧口径
  （mtime 9_500 ≤ 本机记录 10_000 + 2s）会永久跳过，再断言新门口必须拉（bug 复现 + 修复）。
- `testRecordPullGateSkipsUnchangedAndPullsEverythingElse`（`:332`）：同指纹跳过；mtime 变新 /
  同秒变大小 / 服务器时钟回拨 / 无服务器指纹 / 无基线指纹都拉。
- `testServerStampRoundTripsThroughSyncMeta`（`:364`）：`FileSyncMetaStore` 往返保留小数秒，
  清指纹后为 nil。

### 已知限制

- 服务器 mtime 只有 1 秒精度且「同一秒内重写后文件大小恰好不变」时，指纹相同会漏一次；
  绝大多数 NAS（ext4/btrfs）报亚秒 mtime，且 `size` 已覆盖常见重写。真要做到绝对，需要内容 hash
  （每本多一次读，抵消本次优化目的），本轮未采用。
- 从旧版本升级后第一轮：所有书都没有指纹 → 每本多读一次（274 本约 2–3 分钟，与原逐本读一致），
  之后恢复增量；这是有意的保守迁移。
- 本机 push 成功后不写指纹（`BookRecordSyncer` 不暴露服务器 mtime）：下一轮会回读自己刚推的
  那一份一次，内容相同、不丢数据，只是多一次读；回读后指纹补齐。
- 拉取现在信任「服务器文件比上次接受的新」：若服务器被恢复成更旧内容的备份，会按服务器内容
  更新卡片（不再用内部 `updatedAt` 挡），这是去掉跨时钟判断的语义代价。

## 验证（实际执行）

| 命令 | 结果 |
|---|---|
| `xcodebuild ... -derivedDataPath DerivedDataAgentSyncFix -destination 'id=338E8B41-…' build` | `** BUILD SUCCEEDED **` |
| `... test -only-testing:BookselfTests/ReadingTimeTests` | `Executed 25 tests, 0 failures`（含新增 7 条） |
| `... test -only-testing:BookselfTests/RecordSyncCoreTests -only-testing:BookselfTests/MergeConvergenceTests -only-testing:BookselfTests/HomeIndexSyncTests -only-testing:BookselfTests/ReadingTimeTests` | `Executed 62 tests, 0 failures` |
| `... test`（全量） | `264 passed / 2 skipped / 4 failed`；4 条均为 `Test crashed with signal kill` 的内存型渲染用例（`CriticalFixRegressionTests` / `LondonTitleColorRegressionTests` / `FootnoteIconRenderTests`），**单跑这 4 条全部通过**（`Executed 4 tests, 0 failures`），与本改动无关（模拟器内存压力/并发占用） |
| 重试 | 期间出现过 2 次 `Test crashed with signal kill before establishing connection`（启动即被杀），按 30–60s 间隔重试后通过；未 boot/kill 模拟器 |

## 改动文件

- `Bookself/Services/SidecarStore.swift`
- `Bookself/Services/ReaderSyncCoordinator.swift`
- `Bookself/Services/SMBClient.swift`
- `Bookself/Services/LocalRecordStore.swift`（`FileSyncMetaStore` 的同步元数据：新增 stamp 目录读写；
  与 baseline/pending 同属同步元数据，不改 `SyncMetaStore` 协议、不影响既有 fake）
- `BookselfTests/ReadingTimeTests.swift`
- `docs/AGENT-IOS-SYNC-P1-REPORT.md`（本文件）

未改 `Features/Reader/**`（另一代理使用）、Android、`LibraryStore` 主存储/UI；未 commit。
