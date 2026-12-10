# iOS 同步 P1-1 残留修复报告（P1B）

- 日期：2026-12-10
- 范围：`docs/REVIEW-IOS-SYNC-P1.md` 的 P1-1 残留 5 点 + 章节标题装饰链接导致的测试冲突
- 文件边界：只改 `Bookself/Services/SidecarStore.swift`、`ReaderSyncCoordinator.swift`、`SMBClient.swift`、`BookselfTests/ReadingTimeTests.swift`、`BookselfTests/RecordSyncCoreTests.swift`
- 未改 `Features/Reader`、未改 Android、未 `git commit`
- 结论：5 点残留已按代码落地；全量 275 tests / 2 skipped / 0 failures

## 1. P1-1 残留逐条修法

### 1.1 锁最多等 1.5s 后无锁写 → 拿不到锁就放弃并保留 pending

- 原来 `acquireReadingPlanLock` 6 × 250ms 后返回 false，`saveReadingPlan` 继续无锁写；创建锁目录错误也直接无锁写。
- 现在：
  - `ReadingPlanWriteGate`（`SidecarStore.swift:663`）先把同一 `reading-plan.json` 的本进程写入串行化（`SidecarStore` 是 actor，会在 await 处重入；闸门避免两个 `saveReadingPlan` 交错到删锁/建锁窗口）。
  - `acquireReadingPlanLock`（`:1425`）最多等 `ReadingPlanLockPolicy.waitSeconds = 15` 秒（`:692`），0.25s 起、指数退避到 3s；创建锁目录失败、owner 元数据写失败都直接抛错，**不再无锁写**。
  - 超时抛 `ReadingPlanLockTimeoutError`（`:727`）。`saveReadingPlan`（`:1289`）向上传播；`ReaderSyncCoordinator.syncReadingPlanNow` 在网络前已写 pending（`ReaderSyncCoordinator.swift:231`），catch 分支不清 pending（`:283-289`），下次同步重试。

### 1.2 陈旧锁用本机 Date 与 NAS mtime 比 30s → PID + 心跳 + 单调时钟观察

- 原来 `readingPlanLockIsStale` 是 `Date().timeIntervalSince(服务器 mtime) > 30s`，设备时钟比 NAS 快 30s 以上会误删活锁。
- 现在：
  - 锁目录内写 `owner.json`：`ReadingPlanLockOwner`（`SidecarStore.swift:611`）含 `deviceID` / `processID` / 递增 `heartbeat` / `phase`，写锁成功后立即写，写 `.bak`、写主文件、回读前各刷新一次心跳（`:1548`）。
  - 进程内活跃 token 集合 `ReadingPlanLockRegistry`（`:635`）：本进程正在持有的 token 永不判陈旧（actor 重入安全）。
  - 陈旧判定 `ReadingPlanLockPolicy.isStale`（`:690`）：
    - 同设备同 PID 且 token 仍活跃 → 不陈旧；
    - 同设备同 PID 但 token 已放弃 → 立即回收；
    - 同设备其他 PID（上次 App 进程）→ 单调时钟持续观察同一指纹 120s 才回收（`:696`）；必须大于单次 SMB 传输超时 60s，避免「持有者只是卡在一次慢写里」被误删；
    - 其他设备 / 无 owner 元数据 → 300s 才回收（`:698`）。
  - `observedLockSeconds`（`:1538`）用 `ProcessInfo.systemUptime`（单调时钟），**完全不与 NAS mtime / 墙上 Date 比较**。用户改时钟、设备与 NAS 偏差都不会误删活锁。
  - 轮询读 owner 失败（网络/权限抖动）按“持有中”处理，绝不当场删锁（`:1488` 的 `.failed` 分支）。

### 1.3 回读只校验本写入方 intended → 回读后重算 merge + 锁内二次短读

- 新增 `ReadingPlanWrite.converged`（`SidecarStore.swift:555`）：把回读内容作为 server 再与本写入 `merged`，只有 `sameContent(expected, readBack)` 才确认成功。这样 B 在锁外用自己的旧快照覆盖、丢了 A 的当天秒数时，A 重算出的 expected 含 A∪B，与服务器上的 B 不等 → 不确认并重写。
- 写入后先等 120ms 再回读；确认第一次后，**锁内再等 150ms 做第二次回读并重算确认**（`:1357-1383`），缩小“本机回读之后、释放锁之前”被锁外客户端覆盖的窗口。
- 回读只接受主文件来源：`readBackSnapshot.source == .main`（`:1365`）；读到 `.bak` 不算成功，防止“主文件仍是半截、恰好 `.bak` 等于本次内容”误确认。

### 1.4 首写无 `.bak` / `.bak` 写失败 → 坏主文件永久抛 CorruptSidecarError → 自愈

- `loadReadingPlanSnapshot`（`SidecarStore.swift:1180`）现在返回 `record + source(.main/.backup/.missing) + mainCorrupt`：
  - 主文件坏且 `.bak` 可解：返回 `.backup`，来源标记让写路径强制重建主文件；
  - 主文件坏且 `.bak` 也不可解：把坏字节归档到 `Documents/CorruptSidecars/reading-plan-<sha256前缀>.json`（`:1247`），返回 `.missing`，**不再抛 `CorruptSidecarError`**；
  - `.bak` 读失败是 IO 错误时抛出，不把“读不到”误当“没有备份”覆盖唯一副本（`:1227`）。
- `.bak` 写入决策 `ReadingPlanBackupPolicy`（`:587`）：
  - 首写 / 主文件有效 / 主文件坏且无有效备份 → 写 `latest ?? output`，保证碰主文件前 `.bak` 一定是可解码的一份；
  - 已经读到有效 `.bak`（主文件待修）→ 保留这份唯一可恢复副本，本次不回写备份；
  - `.bak` 写失败会抛出，主文件原样保留（`:1343-1352`）。
- `ReaderSyncCoordinator` 在 `source != .main`（读自 `.bak` / 主文件损坏）时**不再走 sameContent 快路径**，强制 `saveReadingPlan` 修主文件（`ReaderSyncCoordinator.swift:244-262`）。这修掉了“主文件缺失但 `.bak` 内容相同 → 永远跳过写、主文件一直缺失”的路径。

### 1.5 Android / 旧客户端可能读到直写半文件 → temp+rename 优先，失败才直接覆盖

- 新增 `SMBClient.writeReplacing`（`SMBClient.swift:504`）：
  1. 先写同目录临时文件；
  2. `moveWithRetry` 尝试 rename 覆盖（服务端原子替换，其他客户端不会读到半文件）；
  3. 只有 rename 被服务器拒绝（这台 Samba 的 `STATUS_OBJECT_NAME_COLLISION`）才保留目标、直接覆盖写；**不再先删目标**，避免主文件消失窗口。
- `saveReadingPlan` 的 `.bak` 也走 `writeReplacing`（`:1400`），主文件走 `writeReplacing`（`:1413`）；调用方已保证 `.bak` 完整。
- 失败仍以 `.bak` + 回读确认兜底；下一次同步 `loadReadingPlanSnapshot` 读到坏主文件 + 有效 `.bak` 会强制重建主文件。

## 2. 标题装饰链接导致的测试冲突

- 冲突：`ImportService.swift:502-509` 把无法解析的 `<a href="XXXX…">` 保留为 `.decorative` 链接；`SelectableReaderText.makeBodyString` 对装饰链接只加 `UIColor.systemBlue` 前景色，不挂 `.link`。旧测试 `RecordSyncCoreTests.swift:749` 断言章节标题“不能被任何链接覆盖”，6 章各失败 1 条。
- 修改：
  - `testLondonChapterTitlesAreNotLinks` → `testLondonChapterTitlesAreDecorativeNotNavigableLinks`（`RecordSyncCoreTests.swift:727`）：每章标题必须恰好被 1 条链接覆盖，且该链接 `isDecorative == true`、`targetChapter == nil`、`anchor == nil`、`footnoteText == nil`、`hasIcon == false`、覆盖完整标题；同章非装饰链接仍必须有目标章/注释/图标。
  - `testLondonChapterTitlesUseBodyColorWithoutLinkAttribute` → `testLondonChapterTitlesUseLinkBlueWithoutLinkAttribute`（`:783`）：用真实 `makeBodyString` 组装修饰链接，逐属性段断言标题是 `UIColor.systemBlue` 且无 `.link`（不可跳转/不影响选字）；标题之后的正文仍是正文色；同章真实内部链接仍带 `.link`。
  - `LondonTitleColorRegressionTests` 的旧注释“标题必须始终是正文色”改为“装饰链接蓝”（`:1748` 附近），断言未改。
- 没有弱化其它断言：真实目录页链接测试、页内脚注/图标测试、第五章插图图注测试均保留。

## 3. 测试与构建证据

命令与结果（模拟器 `338E8B41-4BDC-413F-AD40-1103763BDC6E`，只复用，未 boot/kill）：

| 命令 | 结果 | 日志 |
|---|---|---|
| `xcodebuild build-for-testing -project Bookself.xcodeproj -scheme Bookself -derivedDataPath /tmp/DDSyncP1b -destination 'id=338E8B41-4BDC-413F-AD40-1103763BDC6E'` | `** TEST BUILD SUCCEEDED **` | 构建输出 |
| `xcodebuild test ... -only-testing:BookselfTests/ReadingTimeTests` | **Executed 28 tests, 0 failures** | `/tmp/p1b-readingtime-final3.log` |
| 计划锁/回读 6 条定向 | **Executed 6 tests, 0 failures** | `/tmp/p1b-planfocus-final.log` |
| `-only-testing:BookselfTests/CriticalFixRegressionTests/testLondonChapterTitlesAreDecorativeNotNavigableLinks` | **1 test, 0 failures** | `/tmp/p1b-title1.log` |
| `-only-testing:...testLondonChapterTitlesUseLinkBlueWithoutLinkAttribute` + `LondonTitleColorRegressionTests/testChapterFiveTitleAttributesFullRenderPath` | **2 tests, 0 failures** | `/tmp/p1b-title2.log` |
| `xcodebuild test -project Bookself.xcodeproj -scheme Bookself -derivedDataPath /tmp/DDSyncP1b -destination 'id=338E8B41-4BDC-413F-AD40-1103763BDC6E'`（全量） | **Executed 275 tests, with 2 tests skipped and 0 failures (0 unexpected)** | `/tmp/p1b-fulltest-final.log` |

说明：一次用 `-only-testing` 过滤跑两个类时遇到模拟器 `Early unexpected exit / Test crashed with signal kill before establishing connection`（runner 连接前被 kill）；拆成单用例后通过，随后全量 275/2/0 一次通过，无 runner restart。该瞬态未在最终全量复现。

## 4. 限制 / 未覆盖

1. **没有 fake SMB / 真实 NAS 集成测试**：`saveReadingPlan` 的锁获取、owner 心跳、`.bak`、temp+rename、回读重试仍没有自动化覆盖真实 SMB 路径；本轮新增/复跑的是纯逻辑（锁策略、强回读、备份策略）与真实书解析/渲染链。
2. **rename 被拒的服务器上仍有直写窗口**：`writeReplacing` 先 temp+rename，但这台 Samba 拒绝 rename 覆盖时退化为直接覆盖写；断线瞬间 Android / 旧客户端仍可能读到半文件。iOS 侧有“有效 `.bak` 先写 + 回读 + 重建主文件”，但不能为不认 `.bak` 的客户端消除该窗口。
3. **锁回收需要观察时间**：上次 App 进程崩溃留下的锁需同设备 120s、其他设备/无元数据 300s 单调时钟观察才会回收；崩溃后第一次同步可能等待 15s 后失败并保留 pending，下一次同步才接管。没有服务器时间 API，这是不用墙上时钟的代价。
4. **锁外写入无法完全消除**：Android / 旧客户端不拿锁，仍可在本机回读之后写服务器；锁内二次回读只能缩小窗口，最终仍需下一次同步把本机 ownDays 合并回来。SMB 没有 CAS，无法强保证。两台设备同时判定同一把 300s 无心跳陈旧锁并回收时仍有极小竞态（已用「删除报错后确认目录是否还在」降低误删新锁概率）；正常写路径不会出现该状态。
5. **坏文件恢复是“重建”不是“还原”**：主文件与 `.bak` 都不可解时，只能把坏字节归档本机，用本机 pending 重建；坏文件里其他设备的秒数无法自动找回。
6. 全量 275 条包含工作区其他代理新增的测试；本任务新增 3 条（`testPlanReadBack...`、`testPlanLockStale...`、`testPlanBackupPolicy...`），`ReadingTimeTests` 从 25 → 28。

## 5. 文件改动

- `Bookself/Services/SidecarStore.swift`
  - `ReadingPlanWrite.converged`、`ReadingPlanReadSource` / `ReadingPlanSnapshot` / `ReadingPlanBackupPolicy`
  - `ReadingPlanLockOwner` / `ReadingPlanLockRegistry` / `ReadingPlanWriteGate` / `ReadingPlanLockPolicy` / `ReadingPlanLockTimeoutError`
  - `loadReadingPlanSnapshot` / `archiveCorruptReadingPlan`
  - `saveReadingPlan` / `saveReadingPlanSerialized` / `performReadingPlanWrite` / `writeReadingPlanBackup` / `writeReadingPlanAtomically`
  - `acquireReadingPlanLock` / `readingPlanLockIsStale` / `observedLockSeconds` / `writeReadingPlanLockOwner` / `releaseReadingPlanLock`
- `Bookself/Services/ReaderSyncCoordinator.swift`
  - `syncReadingPlanNow` 改用 `loadReadingPlanSnapshot`，`source != .main` 强制重建
- `Bookself/Services/SMBClient.swift`
  - 新增 `writeReplacing`（temp+rename 优先，rename 被拒才直接覆盖）
- `BookselfTests/ReadingTimeTests.swift`
  - 新增强回读、锁陈旧策略、备份策略 3 条
- `BookselfTests/RecordSyncCoreTests.swift`
  - 两条伦敦章节标题测试改为装饰链接 / 链接蓝 / 不可跳转口径
