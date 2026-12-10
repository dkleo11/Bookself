# Bookself iOS 首页 / 同步 P2 修复报告

- 日期：2026-12-10
- 依据：`docs/REVIEW-IOS-WAVE1-2.md` §3 P2-1 ~ P2-7
- 约束遵守：未改 `Bookself/Features/Reader/**`（另一代理在改）；未改 Android；未 `git commit`。

## 结论

P2-1 ~ P2-7 全部修复，并补了可复跑的回归用例。全量测试
`306 tests / 2 skipped / 0 failures`（含新增 `IOSHomeP2Tests` 15 条），
`xcodebuild test` 输出 `** TEST SUCCEEDED **`。

## 逐项改动

### P2-1 封面缓存 invalidate 不清在途解码 / 不 bump revision

`Bookself/DesignSystem/BooksTheme.swift`

- `CoverImageCache` 新增 `generations: [String: Int]`：`invalidate(name)` 递增该封面的代数。
  `prefetch` 在解码**开始前**取代数，解码返回后先校验代数是否仍是同一个；变了就丢弃这份结果，
  绝不把旧图写回缓存（`CoverStore.saveCover` 覆盖同名文件时会调用 `invalidate`）。
- `invalidate` 现在同时 `revision &+= 1` 与 `invalidationRevision &+= 1`；`removeAllImages()`
  （内存警告清空）也 bump `invalidationRevision`。
- `BookCover.task(id:)` 的 id 加上 `cache.invalidationRevision`：封面文件被重写 / 缓存被清空后，
  可见 tile 会重新发起一次解码，不会长期停在旧图或占位图。
- 顺带把条目按 `revision` 刷新、按 `invalidationRevision` 重跑 `.task` 拆成两个计数器，
  避免「任一封面加载成功」就把所有可见 tile 的 decode task 重启一遍。

### P2-2 1400px 解码残留 + `Task.detached` 不可取消

- `prefetch` 改为 `Task.detached` + `withTaskCancellationHandler`：`.task` 被 SwiftUI 取消时
  `decode.cancel()`，解码返回后 `Task.isCancelled` 直接 return，不进缓存、不改存在性判断。
  取消了去重集合 `inFlight`（旧实现取消后集合残留会把后续重试永久挡住）。
- 统一降载（不改视觉分辨率，只改「按显示尺寸解码」）：
  - `LibraryView` 网格：`BookCover(book:, maxPixel: 384)`（3 列 ≈110pt@3x）；
  - `LibraryView` 列表行 / `SearchView` 结果行（52×78pt）：`maxPixel: 192`；
  - 详情页 `BookDetailView` 仍用默认 1400，不降低大图清晰度。
- DEBUG 下加 `CoverImageCache.testDecodeDelay` 测试钩子（只在 Debug 编译），用来稳定复现
  「解码期间 invalidate / 取消」。

### P2-3 首页异步发布乱序覆盖

`Bookself/Models/LibraryStore.swift`

- 新增 `PublishSequenceGuard`（`issue()` / `accept(_:)`）：任务在**异步工作开始前**领号，
  发布时只有「号比已发布更新」才落地。慢任务（850ms 后台合并 / SMB 往返）不会再拿旧
  snapshot 覆盖后发起、先完成的新结果。
- 接入所有发布路径：`publishLocalHomeIndexChange`、`syncHomeIndex`（本地阶段 / 服务器合并阶段
  各领一个号）、`reloadHomeIndexAsync`、`reloadHomeIndex`。`publishHomeIndex` 现在要求 `sequence`。

### P2-4 全量同步「完成」文案与真实结果不一致

`Bookself/Services/ReaderSyncCoordinator.swift`、`Bookself/Features/Settings/SettingsView.swift`

- `FullSyncReport`：`succeeded` 增加 `recordsRemainingPending == 0 && recordConflicts == 0`；
  新增 `isBusy`（「正在同步，请稍候」是忙不是失败）与 `failureSummary`（书库 / 阅读计划 /
  首页记录 / 记录失败 / 收藏夹 / 待重试 / 冲突逐条列出）。
- 设置页 `runFullSync`：`isBusy` → 「正在同步，请稍候」；`succeeded` → 「全量同步完成：…」；
  否则 → 「全量同步未完成：<failureSummary>」并标红。
- `finish()` 持久化的「上次同步」摘要也改成 `完成：…` / `未完成：…`，与设置页那一行一致。

### P2-5 全量同步逐本 apply→save()（主线程整库 encode）

- `LibraryStore` 新增 `beginBatchUpdate()` / `endBatchUpdate()`：批量期间 `save()` 只记
  `batchSavePending`，出批后一次 encode 落盘；内存 `books` 仍逐本即时发布，卡片进度照旧秒变。
- `pullRecords` 改为：循环内只 apply + 收集 `AppliedPull`，循环结束**先** `endBatchUpdate()`
  一次落盘，**再**逐本写 `SyncMeta` 基线 / 服务器指纹。顺序反了的话，落盘前被杀会因指纹相同
  跳过这本书，书架新进度永久丢失。
- `defer` 兜底出批（异常路径不会把批量标记留在开着的状态）。

### P2-6 阅读计划 apply 回退同步期间的目标修改

`Bookself/Services/ReaderSyncCoordinator.swift`、`Bookself/Services/SidecarStore.swift`

- 新增 `ReadingPlanGoalGuard`（`goalAtStart` / `goalNow` → `goalEditedDuringSync` / `goalOverride`）。
- `syncReadingPlanNow` 在发起（进入串行链之前）记下本机目标快照；`ReadingPlanLocal.apply`
  之前再读一次当前值，改过就传 `goalOverride`（用户当前值），**不写回合并结果里的旧目标**。
- `ReadingPlanLocal.apply` 新增 `goalOverride: Int? = nil` 参数：只改目标来源，peers 快照
  与 `refreshForToday()` 行为不变。
- 返回值 message 追加「同步期间改的目标 N 分钟已保留，稍后上传」；基线仍写服务器最终内容，
  下一轮（0.8s 防抖 / 前台被动）用新目标重新 LWW 上传。

### P2-7 被动循环自然退出不置 nil / configurationChanged 不重启

`Bookself/Services/ReaderSyncCoordinator.swift`

- 新增 `PassiveLoopState` 状态机（纯逻辑）：`requestStart(immediate:canRun:)` 返回
  `startImmediate` / `startDelayed` / `reuse` / `none`；`loopExited(generation:)` 校验代际；
  `stop()` 让在途循环的退出回调失效；`consumeWakeRequest()` 供循环消费「立刻补一次」。
- `startPassiveLoop` 改用状态机：
  - 循环在 `defer` 里调用 `passiveLoopDidExit(generation:)`，自然退出（`attachedLibrary == nil`）
    或被取消后一定归还「正在跑」，下一次 `attach` / 回前台 / 换服务器能正常重启；
  - 已有循环时 `configurationChanged(immediate: true)` 记 `wakeRequested`，由循环在等待检查点
    消费，不再干等满 180s，也不会另起一条并行循环；
  - 等待改为 0.5s 分段（取消 + 唤醒都能及时响应）。
- `stopPassiveLoop` 先 `passiveState.stop()` 再 cancel，旧循环的退出回调不会清新循环的句柄。

## 测试

新增 `BookselfTests/IOSHomeP2Tests.swift`（15 条，已加入 `BookselfTests` target）：

| 用例 | 覆盖 |
|---|---|
| `testPublishSequenceRejectsStaleResults` / `...AcceptsNewerTicketAfterOlderLanded` | P2-3 慢结果不能覆盖新 snapshot，序号单调 |
| `testPassiveLoopStartsAndDeduplicatesAttach` | P2-7 重复 attach 不新建循环 |
| `testPassiveLoopRestartsAfterNaturalExit` | P2-7 自然退出后可重启（旧缺陷） |
| `testPassiveStopInvalidatesOldGeneration` | 旧循环退出回调不能清新循环 |
| `testPassiveLoopDoesNotStartWhenCannotRun` | 后台 / 未配置 / 无书库不启动 |
| `testPassiveConfigurationChangeKeepsImmediateIntent` | 换服务器 immediate 不丢 |
| `testFullSyncReportSucceedsOnlyWhenEveryStepSucceeded` | P2-4 全成功才「完成」 |
| `testFullSyncReportFailureSummaryCoversNonLibrarySteps` | P2-4 计划 / 首页 / 记录 / 待重试 / 冲突都进文案 |
| `testFullSyncReportBusyIsNotFailure` | 「正在同步」不是失败 |
| `testPlanGoalGuardKeepsUserEditDuringSync` | P2-6 同步期间改目标保留 |
| `testBatchUpdatePersistsOnlyOnceAtEnd` | P2-5 批量期间不落盘、出批后一次写入全部改动 |
| `testInvalidateBumpsRevisionAndRefetchesNewCover` | P2-1 失效 bump revision、重写后拿到新图 |
| `testDecodeDuringInvalidateIsDiscarded` | P2-1 解码期间失效 → 旧结果丢弃 |
| `testCancelledPrefetchDoesNotCache` | P2-2 取消不进缓存，之后仍能重新加载 |

## 验证（本报告实际执行）

| 命令 | 结果 |
|---|---|
| `xcodebuild build-for-testing ... -derivedDataPath /tmp/DDiOSP2c -destination 'id=338E8B41-…'` | `TEST BUILD SUCCEEDED` |
| `xcodebuild test ... -only-testing:BookselfTests/IOSHomeP2Tests` | `Executed 15 tests, with 0 failures` |
| `xcodebuild test ...`（全量，同上 derivedData/destination） | `Executed 306 tests, with 2 tests skipped and 0 failures`；`** TEST SUCCEEDED **` |

首次全量跑出现过一次 `TEST FAILED`（只执行了 176 条，模拟器侧中断）；用同一命令重跑得到上面
306 条全绿结果，未改代码、未改测试。

## 未做 / 已知边界

- 没有真机 / 真 NAS 多设备并发实测：P1-1（计划跨进程写锁）、P1-2（记录基线）不在本任务范围。
- 首页「即时发布」被更新的序号顶掉时（极少数：用户改动 + 全量同步同刻），由 `scheduleHomeSync`
  的 3s 防抖路径补齐；这不是新行为，序号守卫只保证不回退。
- 封面降载只改「解码像素」，未改任何布局尺寸与视觉分辨率。
