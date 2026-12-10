# iOS 同步 P1-1 / P1-2 修复审查（只读）

- 日期：2026-12-10
- 审查对象：工作区中 `ReaderSyncCoordinator.swift` / `SidecarStore.swift` / `SMBClient.swift` / `LocalRecordStore.swift` / `BookselfTests/ReadingTimeTests.swift` 的 P1 修复，及 `docs/AGENT-IOS-SYNC-P1-REPORT.md`
- 前置阅读：`docs/REVIEW-IOS-WAVE1-2.md` 的 P1-1、P1-2
- 约束：未修改源码 / 测试 / 报告；未 `git commit`；未 boot/kill 模拟器；只写本文件
- 说明：审查期间工作区有另一代理在并发编辑 `ImportService.swift`（15:21）、`SelectableReaderText.swift`（15:22）、`RecordSyncCoreTests.swift`（15:24）。P1 相关文件最后修改时间为 14:57–15:08。全量测试结果因此只能作为“当时快照”，不能当作稳定证据。

## 0. 结论摘要

- **P0：未发现。** P1 修复没有引入确定性的书籍正文 / 标注丢失或崩溃路径。
- **P1：2 项。**
  1. **P1-1 仍为“部分修复”**：读-合并-写、目录锁、回读确认、重试都已真实落地，但锁是 1.5s 后降级为无锁的协作锁；陈旧锁清理用本地时钟与服务器 mtime 比较；且**首次写入（无 `.bak`）或 `.bak` 写失败时，直写留下半截主文件后没有恢复路径，后续计划同步会一直抛 `CorruptSidecarError`**。
  2. **全量测试“264 passed / 2 skipped / 4 failed”不能复跑**：P1 定向用例数字可复跑；但当前工作区全量跑出现 `CriticalFixRegressionTests` 的 6 个断言失败（标题被链接覆盖），并伴随 test runner 重启，最终汇总不是 264。该失败来自并发编辑的 `ImportService.swift` `.decorative` 改动，不是 P1 同步文件，但说明当前工作区不能按报告数字交付。
- **P1-2：已解决（核心 bug）。** 服务器文件指纹（mtime + 字节数）替代了“服务器 mtime vs 记录内部 updatedAt + 2 秒”；旧的二次跨时钟判断已删除；基线在 `apply` 成功后写；没有发现正常路径下新引入的永久漏拉。残留只有物理精度 / 重复拉取类 P2。
- **P2：10 项**。集中在：同秒同大小指纹碰撞、已删除记录不清理 stamp 导致每轮重拉、直写主文件的半文件窗口仍对 Android / 旧客户端可见、回读网络错误被吞掉后最多重复写 3 次、`writeAtomically(directFallback:)` 是未接线的死参数、锁 / 回读 / 拉取顺序没有真实 SMB 集成测试、180s 轮询的 `passiveLoop` 生命周期问题、全量同步 UI 仍可能把计划失败显示成“完成”。
- **回归风险：总体可控。** 手动同步、退出上传、180s 轮询没有被改坏；SMB 写路径对 Samba rename 失败仍兼容（计划走直写，记录仍走删旧+改名），但记录写新增了重试延迟，且 `directFallback` 未被使用。

## 1. P0（阻断 / 确定性数据丢失）

未发现 P0。

- `saveReadingPlan` 的直写窗口有 `.bak` + 回读确认兜底；失败时 pending 仍在本机，书籍正文、书签、高亮/笔记没有经过这条路径。
- `SMBClient.writeAtomically` 的 `AtomicWritePolicy` 仍坚持“只有确认读过旧内容才允许删目标”，没有出现“读失败后删主文件”的新路径。

## 2. P1（交付前应处理 / 需要如实说明）

### P1-1 阅读计划并发写：锁与回读确认已落地，但仍不是强保证；无 `.bak` 的半文件可让计划同步永久失败

**已做对的部分（真实代码，不是报告口径）：**

- `saveReadingPlan` 先拿锁，再在锁内重读、合并、写 `.bak`、写主文件、回读确认、最多重试 3 次（`SidecarStore.swift:1059-1110`）。
- 合并规则复用 `ReadingPlanRecord.merged`：目标按 `goalUpdatedAt` LWW、每天每设备 `max`，并清洗/盖本次 `updatedAt` 与设备名（`SidecarStore.swift:511-526`）。
- 回读确认检查：回读版本不低、本次写入的每台设备当天秒数仍在、目标没有被更旧时间盖回（`SidecarStore.swift:531-545`）。
- `syncReadingPlanNow` 用 `saveReadingPlan` 返回的 `final` 写 `ReadingPlanLocal.apply` / 基线 / pending 清理，不再用调用方旧的 `merged`（`ReaderSyncCoordinator.swift:244-271`）。
- `.bak` 回退仍有效：主文件缺失或解码失败时，`loadReadingPlan` 会重读一次（150ms），再读 `.bak`；两者都没有才 nil / 抛错（`SidecarStore.swift:984-1026`）。

**仍存在的问题：**

1. **锁是协作的、且会在 1.5s 后主动放弃。** `acquireReadingPlanLock` 最多 6 次 × 250ms；任何创建锁目录错误立即返回 false，之后无锁写入（`SidecarStore.swift:1125-1145`）。若 A 的完整写周期（读 + 写 `.bak` + 写主文件 + 回读）超过 B 的等待时间，B 会无锁并发写。
2. **陈旧锁清理是跨时钟比较。** `readingPlanLockIsStale` 用本机 `Date()` 减服务器目录 mtime，阈值 30s（`SidecarStore.swift:1147-1152`）。若本机时钟比 NAS 快 30s 以上，另一台设备刚创建的锁会被当成陈旧锁删除，互斥失效；报告只声明“差几秒不误判”（`SidecarStore.swift:1043-1045`），没有覆盖 30s 级别的时钟偏差。
3. **回读确认只校验本写入方的 intended 内容。** `ReadingPlanWrite.confirmed` 只检查 `intended.days` 与目标（`SidecarStore.swift:531-545`）。A 写入并确认成功后，B 若在锁外用自己的旧 `readBack` 覆盖，A 的秒数/目标被覆盖，A 已经确认成功、B 也确认自己的内容；这一轮两端都不会报冲突。A 的 `ReadingPlanLocal.ownDays()` 仍在本机 UserDefaults，下一次 A 同步会把秒数重新合并回来，因此是“暂时丢失/其它设备看到旧值”，不是永久丢失；但如果 A 此后不再同步或设备被抹掉，就会永久丢失。
4. **首次写入 / `.bak` 写失败时的半文件没有恢复路径（这是实质性的可用性 bug）。** `performReadingPlanWrite` 只在 `latest != nil` 时写 `.bak`（`SidecarStore.swift:1088-1090`）；首次同步服务器没有计划，`latest == nil`，直接写主文件（`SidecarStore.swift:1112-1121`）。若这次直写留下非空但截断的 JSON，且没有 `.bak`：
   - `loadReadingPlan` 两次都解码失败，`sawCorrupt == true`，没有 `.bak`，抛 `CorruptSidecarError`（`SidecarStore.swift:1014-1024`）；
   - `syncReadingPlanNow` 的首次远端读取就在 `loadReadingPlan` 处抛出（`ReaderSyncCoordinator.swift:244`），根本到不了 `saveReadingPlan`；即使绕过这一步，`saveReadingPlan` 写前重读 `latest` 也会直接抛出（`SidecarStore.swift:1077`）；
   - `syncReadingPlanNow` 每次 catch 后返回失败（`ReaderSyncCoordinator.swift:262-268`），pending 留在本机，但**后续每一次计划同步都会在同一处失败**，用户只能手动删除服务器上的坏文件才能恢复。
   - `.bak` 写失败（`try?`，`SidecarStore.swift:1088-1090`）叠加主文件写失败，同样进入这个死胡同。
   - 这不是“丢书/丢标注”，但它是计划同步的永久失败，且 P1 报告没有列出这一条；它比单次 lost update 更接近 P1 应修的范围。
   - 可达性依据：AMSMB2 的 `write(data:toPath:)` 文档明确写 “Data saved in server maybe truncated when completion handler returns error”（本审查读取 `SourcePackages/checkouts/AMSMB2/AMSMB2/AMSMB2.swift` 的 write 注释），因此“直写失败留下非空半文件”不是纯理论。
5. **Android / 旧客户端仍可能读到半文件。** 主文件仍是 `client.write` 直写（`SidecarStore.swift:1112-1121`），`.bak` 也是直写。iOS 用 150ms 重读 + `.bak` 兜底，但 Android / 旧版 iOS 不认这个 `.bak`，窗口没有被服务端原子写消除。报告在“已知限制”中承认直写，但只描述了 iOS 读侧兜底。
6. **单测只锁纯逻辑，没有锁真实写路径。** 新增 4 条 P1-1 用例全部直接调用 `ReadingPlanWrite.merged` / `confirmed`（`BookselfTests/ReadingTimeTests.swift:379-484`），没有 fake SMB、没有真正执行 `saveReadingPlan` 的锁、`.bak`、回读重试、失败清 pending 路径。测试确实有断言，但不能证明 SMB 路径按报告工作。

**判定：部分修复。** 对“单机 Samba rename 失败 + 同一设备重复写 + 另一台设备在窗口内插入”的风险有实质降低，且回读确认真实存在；但多端并发没有强保证，首个写入/无 `.bak` 的损坏还有永久失败路径，报告应把这两点写成限制或先修掉第 4 点。

### P1-2 全量测试数字无法复跑，且当前工作区有非 P1 的红色回归

这部分不是 P1-1/P1-2 代码本身的缺陷，但直接影响“报告数字能否作为交付证据”：

- 报告的 P1 定向数字可以复跑：
  - `xcodebuild test ... -only-testing:BookselfTests/ReadingTimeTests` → **Executed 25 tests, 0 failures**；
  - 四个类合并 → **Executed 62 tests, 0 failures**。
- 报告的全量数字（264 passed / 2 skipped / 4 failed）**不能复跑**。本次全量（`/tmp/DDReviewSyncFix`，同一 `338E8B41`）在 15:24 的代码快照上运行：
  - `CriticalFixRegressionTests.testLondonChapterTitlesAreNotLinks` **6 个断言失败**，错误在 `BookselfTests/RecordSyncCoreTests.swift:749`：第一至第六章标题都被 1 个链接覆盖；
  - 测试 runner 出现 `Restarting after unexpected exit, crash, or test timeout`，最终汇总为 **161 tests / 1 skipped / 1 failure**（跨重启），不是报告的 264/2/4；
  - 日志在 `/tmp/DDReviewSyncFix/fulltest.log`。
- 证据表明这是**并发编辑导致的工作区状态**，不是 P1 同步改动：
  - `Bookself/Services/ImportService.swift:499-509` 现在把无法解析的 `href` 保留为 `.decorative` 链接（注释明确说“按链接蓝渲染”）；
  - `BookselfTests/RecordSyncCoreTests.swift:749` 仍断言标题不能被任何链接覆盖；
  - `ImportService.swift` mtime 15:21、`SelectableReaderText.swift` 15:22、`RecordSyncCoreTests.swift` 15:24，均晚于 P1 文件（SidecarStore 15:08 / ReaderSyncCoordinator 14:59 / SMBClient 14:57 / ReadingTimeTests 15:00）。
- 结论：P1 定向用例可复跑；全量测试必须等并发代理收工后重跑，不能把“264/2/4”当作当前工作区的稳定事实。若按当前状态交付，工作区是全量红的。

## 3. P2（不阻断，但应记录 / 排期）

1. **同秒同大小重写会漏拉。** `RemoteFileStamp.differs` 只比 mtime（>0.5ms）与字节数（`SidecarStore.swift:486-489`）；服务器 mtime 只有 1 秒精度且重写后大小恰好不变时，指纹相同，`RecordPullGate.needsPull` 返回 false（`SidecarStore.swift:497-502`）。报告已承认（`docs/AGENT-IOS-SYNC-P1-REPORT.md:115-117`），修复需要内容 hash（每本多一次读），本轮未做。
2. **记录文件被删除 / 空墓碑时不清理 stamp，导致每轮重复拉。** `pullRecords` 对 `loadRecord == nil` 直接 `continue`（`ReaderSyncCoordinator.swift:1001-1003`），在 `apply` 失败前不会执行 `clearServerStamp`；`recordStamps` 又没有该 key，于是 `needsPull(server: nil)` 每轮都为 true，白读一次（`ReaderSyncCoordinator.swift:1018-1031`，`SidecarStore.swift:635-649`）。
3. **直写主文件的半文件窗口对非 iOS 客户端仍开放。** `saveReadingPlan` 用 `client.write` 覆盖 `reading-plan.json`（`SidecarStore.swift:1112-1121`），`.bak` 也是直写（`:1089`）；iOS 读侧有 150ms 重读 + `.bak`，Android / 旧客户端没有同等兜底。报告的“主文件损坏时 loadReadingPlan 会重读/回退 .bak”只覆盖 iOS。
4. **回读网络错误被吞，可能重复写 3 次并误报冲突。** `let readBack = (try? await loadReadingPlan()) ?? nil`（`SidecarStore.swift:1095`）把网络/IO 错误当成“未确认”，每次重试都会再写一遍主文件；3 次后抛 `ReadingPlanWriteConflictError`，即使服务器上其实已经写成功。不会丢数据，但会制造 false failure / 额外写。
5. **`.bak` 与 intended 相同时，回读确认可能把 `.bak` 当成主文件确认。** `loadReadingPlan` 在主文件损坏时会回退 `.bak`（`SidecarStore.swift:1014-1024`），`confirmed` 只比较内容；若本次 intended 恰好等于写前 `.bak`（例如无新秒数、目标也未变，或对端已写入同样内容），确认可以通过，但主文件仍是半截。该场景由 `syncReadingPlanNow` 的 `sameContent` 快路径（`ReaderSyncCoordinator.swift:251-255`）降低了概率，但 `saveReadingPlan` 本身没有标记“读的是 `.bak` 而不是主文件”。
6. **`writeAtomically(directFallback:)` 是未接线的参数。** `SMBClient.swift:510-515` 新增参数，`568-574` / `589-595` 使用；`rg directFallback` 只在这三处出现，没有任何调用方传 `true`。记录 / home / 收藏仍走“删旧 + 改名”；若某台 Samba 对改名持续拒绝，`directFallback` 不会生效。
7. **`moveWithRetry` 对所有错误重试 3 次（每次 200ms），与注释“只有目标已存在才 fallback”不一致。** `SMBClient.swift:607-625` 的 catch 不区分错误；`writeAtomically` 的 `AtomicWritePolicy.fallback` 只看 prior（`SMBClient.swift:547-558`），所以权限 / 磁盘错误也会先删目标再重试。功能上仍保留 `restoreFile` 回滚（`:630-645`），但在这台 Samba 上每次记录写失败会多约 0.4–0.55s；全量 push 的延迟风险没有被测试覆盖。
8. **P1-1 / P1-2 的“真实路径”没有被自动化测试锁住。** 没有 `saveReadingPlan` 的 fake SMB 测试（`rg "saveReadingPlan" BookselfTests` 无结果）；`pullRecords` 的“apply 成功后才写 baseline/stamp”只存在于 `ReaderSyncCoordinator.swift:1021-1030` 的代码顺序，没有断言。`ReadingTimeTests.swift:313-330` 的“旧口径会永久跳过”只是用算式模拟旧条件（`XCTAssertTrue(serverModified <= baselineRecord.updatedAt + 2)`），没有调用旧实现或 `pullRecords`。
9. **180s 轮询的 `passiveLoop` 生命周期问题仍在上轮 P2-7 的状态。** `startPassiveLoop` 以 `passiveLoop == nil` 防重入，但 loop 因 `attachedLibrary == nil` 自然返回后不会把 `passiveLoop` 置 nil（`ReaderSyncCoordinator.swift:771-793`），后续 `attach` / `configurationChanged` 不会重启；本轮 P1 没有改这块，不能把 180s 轮询当作已验收。
10. **全量同步 UI 仍可能把计划失败显示成“完成”。** `SettingsView.swift:480-486` 只在 `report.libraryError != nil` 时显示失败；`planSynced == false`、`recordFailures > 0`、`collectionsError` 仍显示“全量同步完成”。本轮 P1 引入的回读冲突会走 `planSynced=false`，所以更容易触发；这是上轮 P2-4，未修。

## 4. 两条 P1 的判定

| 条目 | 判定 | 依据 | 残留 |
|---|---|---|---|
| P1-1 阅读计划直写并发 / 半文件 | **部分** | 锁 + 写前重读 + `.bak` + 回读确认 + 3 次重试均真实存在（`SidecarStore.swift:1059-1110`）；调用方使用确认后的 `final`（`ReaderSyncCoordinator.swift:244-271`） | 锁 1.5s 后无锁降级、陈旧锁跨时钟误删、首写/`.bak` 失败时坏主文件无自愈路径、Android 仍见直写窗口 |
| P1-2 记录增量拉取基线 | **已解决** | `RemoteFileStamp`（mtime+size）与 `RecordPullGate`；生产代码不再有 `addingTimeInterval(2)`，`remote.updatedAt < baseline.updatedAt` 只剩注释；`apply` 成功后才 `writeBaseline` + `writeServerStamp`（`ReaderSyncCoordinator.swift:971-1031`） | 同秒同大小指纹漏一次（报告已承认）；已删记录 / 无 stamp 时重复拉；从备份恢复旧文件会按服务器旧内容回退（报告承认的语义代价） |

## 5. 回归检查

- **手动同步 / “立即同步”**：`fullSync` 仍走 `refreshRemoteLibrary → pushPending → syncReadingPlanNow(force: true) → syncHomeIndexNow → pullRecords → collections`（`ReaderSyncCoordinator.swift:825-913`）；计划确认失败现在会让 `planSynced=false`，但不会阻断后续 home/记录，也不会假报 `planSynced=true`。设置页的“完成”文案仍可能掩盖计划失败（P2-10）。
- **退出 / 进后台上传**：`ReadingPlan.recordReading` 仍由 `syncReadingPlan(force: true)` 触发（`HomeView.swift:408-413`），pending 写入在 Task 内、网络前；与旧行为一致。锁等待 / 3 次重试让计划写在后台更快到达之前完成，但 pending 仍兜底；没有看到新丢数据的路径。
- **180s 前台轮询**：`runPassivePull` 仍按 push → plan → home → pull 顺序（`ReaderSyncCoordinator.swift:799-816`）；`syncReadingPlanNow(force:true)` 现在可能多等锁 / 重试，但仍在同一 async 链内。`passiveLoop` 生命周期仍是上轮 P2-7，未修。
- **SMB 兼容 Samba rename 失败**：计划走 `client.write` 直写，不再依赖 rename（`SidecarStore.swift:1112-1121`），对 Samba 的 `STATUS_OBJECT_NAME_COLLISION` 是兼容的；记录 / home 仍走 `writeAtomically` 的“删旧 + 改名”，`moveWithRetry` 与 `restoreFile` 保证失败后尽量回写旧内容。风险是延迟增加、`directFallback` 未接线，而不是功能不兼容。
- **单机重复写 / 重试**：`ReadingPlanRecord.merged` 的每天每设备 `max` 不累加，`ReadingPlanWrite.merged` 也再次 sanitize；重复同步不会翻倍。目标 LWW 与同秒确定性裁决有单测（`ReadingTimeTests.swift:50-84`）。
- **`.bak` 回退**：`loadReadingPlan` 在 main notFound / 解码失败时仍尝试 `.bak`；`.bak` 存在且可解时返回上一份完整计划。限制是首写无 `.bak`、`.bak` 写失败、以及 `.bak` 自身被直写半截。

## 6. 测试复跑记录

| 命令 | 结果 |
|---|---|
| `xcodebuild test -scheme Bookself -destination 'id=338E8B41-4BDC-413F-AD40-1103763BDC6E' -derivedDataPath /tmp/DDReviewSyncFix -only-testing:BookselfTests/ReadingTimeTests` | `Executed 25 tests, 0 failures`（2026-12-10 15:20，含新增 7 条） |
| `... -only-testing:BookselfTests/RecordSyncCoreTests -only-testing:BookselfTests/MergeConvergenceTests -only-testing:BookselfTests/HomeIndexSyncTests -only-testing:BookselfTests/ReadingTimeTests` | `Executed 62 tests, 0 failures`（与报告一致） |
| `xcodebuild test`（全量，同一 target） | **不复跑报告的 264/2/4**：`CriticalFixRegressionTests` 6 个断言失败（`RecordSyncCoreTests.swift:749`），runner 重启，最终汇总 161 tests / 1 skipped / 1 failure；日志 `/tmp/DDReviewSyncFix/fulltest.log`。失败内容与 P1 文件无关，来自并发编辑中的 `ImportService.swift:499-509` `.decorative` 与测试期望冲突；全量数字待工作区收工后重跑。 |
| 真实 SMB / NAS 集成 | 未执行（无 fixture，且报告所述 NAS 数据无法由本审查重放）；`saveReadingPlan` 锁、`.bak`、回读、`pullRecords` 指纹门均无真实 SMB 自动化测试。 |

## 7. 建议（按优先级）

1. **修 P1-1 的无 `.bak` 损坏死锁**：首次写或 `.bak` 写失败时，也写一份新内容的 `.bak`，或在 `loadReadingPlan` 区分“读半文件”和“没有备份”并允许 `saveReadingPlan` 用本机 pending 覆盖重建；否则一次后台中断就可能让计划同步永久失败。
2. **把锁的等待/陈旧判定改成服务器时钟基准**：不要用本机 `Date()` 与 NAS mtime 直接比 30s；用锁目录的创建元数据或服务器返回的当前时间，或把 stale 阈值放大到分钟级并保留回读确认。锁拿不到时至少延长等待到覆盖一次完整写周期。
3. **回读确认要区分主文件与 `.bak`**：`loadReadingPlan` 返回值应带“来自主文件 / 来自 `.bak` / 重读过”的来源标记；确认只接受主文件（或明确标记 `.bak` 并让调用方重写主文件）。
4. **记录拉取清理 stamp**：`loadRecord == nil` / notFound 时也应 `clearServerStamp`（并把 baseline 按墓碑语义处理），避免每轮重复读；`recordStamps` 无 `modified` 的条目可以继续保守拉，但要记录原因。
5. **补真实 SMB 的可测路径**：至少用 fake SMB / 协议注入覆盖 `saveReadingPlan` 的锁获取失败、回读未确认、重试耗尽、pending 保留；`pullRecords` 覆盖“apply 失败不推进基线”的断言。当前 7 条新用例只锁纯逻辑，不能替代。
6. **SMB 写路径**：把 `directFallback` 接线到记录 / home 写，或删除该死参数；`moveWithRetry` 只在 `isExisting` / collision 时重试，其他错误直接走 abort，避免无谓删目标与 0.4s+ 延迟。
7. **文档**：P1 报告的 `SidecarStore.swift:468-508` / `511-556` / `1036-1160` 行号与当前文件有偏移（`.bak` 写、锁、重试实际在 `1088-1160`）；“单测”应明确标注纯逻辑、无 SMB 路径；已知限制应补上“首写无 `.bak` 的损坏无法自愈”。

---

审查人：子代理（只读）。本文件是唯一写入产物；未修改源码 / 测试 / 报告，未 commit。
