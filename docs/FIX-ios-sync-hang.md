# iOS 同步修复：进度回退与同步转圈（fix/ios-sync-hang）

基线 `b1faa02`，分支 `fix/ios-sync-hang`（worktree `/Users/leo/Desktop/.bookself-wt/ios-sync-hang`）。
本次只修 P0-1、P1-3（进度方向）、fullSync/syncNow 无界等待，以及 P2-2 / P2-6；未改其它审计项。

## 1. P0-1 手动「同步阅读记录」把领先的 `library.progress` 改回旧 baseline

**根因（基线行号）**
- `Bookself/Services/ReaderSyncCoordinator.swift:1787-1792`：`syncNow` 用 `pending ?? baseline` 当底稿；
- `Bookself/Services/SidecarStore.swift:2469-2474`：服务器没变时 planner 判 `localChanged == false && remoteChanged == false → .upToDate(baseline)`；
- `ReaderSyncCoordinator.swift:1834-1846`、`:1999-2003`：outcome 为 `.synchronized(record: baseline, wroteRemote: false)`，`RecordSyncUI.applySynced` 不区分方向，直接 `applyReadingRecord`；
- `Bookself/Models/LibraryStore.swift:788-791`：无条件把 `books[idx].progress` 写成旧 baseline。
- 真实形态：library `0.7149` / baseline `0.6554`（《伦敦蒙难记》）等，点同步卡片百分比当场倒退。

**改法**
- `SidecarStore.swift` 新增 `BookRecordSyncPlanner.manualSyncLocal(pending:baseline:libraryProgress:libraryIsFinished:)` 与 `adoptingLeadingLibraryProgress`：底稿在 `pending → baseline` 之上并入**书库已经领先的未读完进度**（仅 `0 < p < 1`、未取消、未完成时抬升），让 planner 判 `localChanged` 并走 `.push`，服务器真正收到新进度，而不是只丢弃本地值；
- `ReaderSyncCoordinator.swift` `syncNow` 两个底稿分支（本机快照 / 服务器 seed）都走方向合并；
- 取消事实（`cancelled == true`）、已读完状态、书库落后于底稿的情况保持不变。

**变异验证（回退即红）**
- 变异：把四参 `manualSyncLocal` 改回直接 `return snapshot`（忽略书库进度）。
- 命令：`xcodebuild ... -only-testing:BookselfTests/SyncHangFixTests/testManualSyncPushesLeadingLibraryProgressInsteadOfRollingBackToBaseline test`
- 结果：**红 6 条断言 / 1 个用例失败**，真实断言包括：
  - `XCTAssertEqualWithAccuracy failed: ("0.6554") is not equal to ("0.7149") ... - 手动同步底稿必须并入领先的书库进度，不能原样拿旧 baseline 0.6554 当底稿`
  - `failed - 服务器未变时不能判 .upToDate(baseline)，否则后续 applySynced 会把 71% 改回 66%`
  - `XCTAssertTrue failed - 领先的本机进度必须真正推到服务器，不能只是丢弃不推`
  - `XCTAssertEqualWithAccuracy failed: ("0.6554") is not equal to ("0.7149") ... - 手动同步后卡片进度不得被旧 baseline 0.6554 改回去`
- 还原后目标用例全绿。

## 2. P1-3 全量拉取只改书签也把领先进度拉回

**根因**
- `ReaderSyncCoordinator.swift:1578-1582`：`needsPull` 只看服务器文件指纹，任何集合改动都会触发拉取；
- `:1600-1671`：读到 `remote` 后无条件 `RecordSyncUI.apply(record ...)`；
- `LibraryStore.swift:788-791` 写低进度；`SidecarStore.swift:557-560` 自身注释确认「本机领先 baseline 是常态」。

**改法**
- `RecordPullGate.preservesLeadingLocalProgress(remote:baseline:localProgress:isFinished:)`：仅当远端标量相对 baseline 未变（`scalarDiffers == false`）、本机未读完且 `local > remote.progress` 时返回 true；
- `RecordSyncUI.applyPulled` 先做方向保护，保留本机进度并返回 `.preservedLocal`；生产 `pullRecords` 改走该入口，同时仍推进 baseline / 指纹，避免每轮重复拉取；
- 远端进度真的变化、本机落后 baseline、已读完 / 取消等路径照旧应用。

**变异验证**
- 变异：把 `preservesLeadingLocalProgress` 的返回值改为恒 `false`（旧无条件应用）。
- 命令：`-only-testing:BookselfTests/SyncHangFixTests/testPullWithCollectionOnlyChangePreservesLeadingLocalProgress`
- 结果：**红 3 条断言 / 1 个用例失败**：
  - `XCTAssertTrue failed - 远端只加书签、标量仍等于 baseline 且本机 71% 领先 → 必须保留本机进度`
  - `XCTAssertEqual failed: ("changed") is not equal to ("preservedLocal") - 纯集合更新不得把领先的 71% 写回旧 baseline 66%（P1-3）`
  - `XCTAssertEqualWithAccuracy failed: ("0.6554") is not equal to ("0.7149") ... - 全量拉取后书库进度必须保持 0.7149`
- 还原后全绿。

## 3. 转圈：fullSync / syncNow 无界等待

**根因**
- `ReaderSyncCoordinator.swift:1400-1401`：`fullSync` 只有 `defer { isFullSyncRunning = false }`，但整条链路直接 `await` 多个 SMB 步骤（书库刷新 60s 传输超时、被动等待 30s、home / plan / records / collections 各自再有超时），任一步挂住即长期转圈；设置页按钮只看 `isFullSyncRunning`（`SettingsView.swift:230-240, 278-289`）。
- `ReaderSyncCoordinator.swift:1774-1775`：`syncNow` 先置 `states[key] = .inProgress` 再 `await serialized(key)`；`SerialTaskChain` 链尾若挂死则永久等待，且无超时错误，状态可能永远停在 `.inProgress`。
- 复现日志 `repro-ui-t04.log`：65s 黑洞 SMB 下 spinner 持续约 60–76s。

**改法**
- 新增 `MainActorTimeout.race(seconds:operation:)`：非结构化任务赛跑，超时立即返回 `.timedOut` 并取消孤儿任务，不等待底层调用收尾；
- `fullSync` 总超时 `defaultFullSyncTimeout = 45s`，拆出 `runFullSyncWithDeadline(timeout:operation:)`：`guard !isFullSyncRunning`、`isFullSyncRunning = true`、`defer { false }`，超时构造 `libraryError = "同步超时：超过 N 秒仍未完成，已停止等待。请检查网络后重试。"`，统一 `finish(report)` / 发变更通知，设置页显示「全量同步未完成：书库：同步超时…」；
- 全量主体 `performFullSync` 在每个 await 后检查 `Task.isCancelled`，孤儿任务不再改 UI 状态；
- `syncNow` 拆出 `awaitManualSyncWait(key:timeout:operation:)`：`defaultManualSyncTimeout = 30s`，超时复位 `states[key] = .failed` 并弹可见 `SyncAlert("同步超时", ...)`；返回 nil 的退出路径复位 `.notSynced`；成功/冲突/失败继续走既有 `handle` 复位；
- `fullSync` / `ReaderSyncCoordinator` 构造器支持注入 `fullSyncTimeout` / `manualSyncTimeout` 供单测。

**变异验证**
- 变异：把 `MainActorTimeout.race` 改回直接 `await operation()`（旧无界等待）。
- 命令：`-only-testing:BookselfTests/SyncHangFixTests/testFullSyncDeadlineShowsErrorAndResetsRunningState -only-testing:BookselfTests/SyncHangFixTests/testManualSyncWaitTimeoutResetsStateAndShowsAlert`
- 结果：**红 10 条断言 / 2 个用例失败**，真实断言包括：
  - `XCTAssertLessThan failed: ("5.110886096954346") is not less than ("2.0") - 挂死的 fullSync 操作必须在超时后立刻返回，不能一直转圈`
  - `XCTAssertTrue failed - 超时必须有可见错误，不能只藏 spinner：nil`
  - `XCTAssertTrue failed - 上次同步摘要必须如实显示未完成：完成：记录推送 0 · 拉取 0 · 阅读计划已同步`
  - `XCTAssertEqual failed: ("Optional(Bookself.SyncState.inProgress)") is not equal to ("Optional(Bookself.SyncState.failed)") - 超时后 states[key] 必须复位为 .failed，不能留在 .inProgress`
  - `XCTAssertEqual failed: ("nil") is not equal to ("Optional("同步超时")") - 超时必须给出用户可见错误，不能只藏 spinner`
- 还原后全绿（超时用例耗时约 0.15–0.38s）。

## 4. P2-2 / P2-6

**P2-2（全量同步用 home 同步前的旧书快照做漂移判定）**
- `ReaderSyncCoordinator.swift:1431` 取 `books`，`:1445` home 同步后 `:1449` 仍传旧数组；
- 改法：home 步骤后重新取 `let pullBooks = library.accessibleBooks`；同时在 `pullRecords` 循环内用 `ReaderSyncCoordinator.liveBookForPull(book, library:)` 读取书库当前进度 / 完成状态用于漂移与领先判定。
- 测试：`testLiveBookForPullUsesCurrentLibraryProgress`（旧快照 0.2、书库被 home 抬到 0.6，取 live 必须为 0.6）。

**P2-6（pulled 计数偏大）**
- `RecordSyncCoordinator.swift:1592-1596, 1665-1671, 2009-2022`：`RecordSyncUI.apply` 忽略 `applyReadingRecord` 返回值；
- 改法：新增 `RecordApplyResult` 与 `RecordSyncUI.applyReporting`（`.missingBook / .changed / .unchanged`），保留 `apply` 的 Bool 兼容语义；`pullRecords` 只在 `.changed` 计入 `pulled`，未变 / 被守卫拒绝 / 保留领先本机计入 `recordsSkipped`；`FullSyncReport` 新增 `recordsSkipped` 并在摘要中显示「跳过 N」。
- 测试：`testApplyReportingDistinguishesChangedGuardedAndMissingBook`。

## 5. 测试

- 新文件：`BookselfTests/SyncHangFixTests.swift`（10 个用例；`Bookself.xcodeproj/project.pbxproj` 仅新增该测试文件的 4 处条目，UUID `C1F1100200000000000000B1` / `C1F1100300000000000000B1`）。
- 全量命令（iPhone 17 模拟器 `A4F4CDDF-CD5D-420A-B877-D327746AD8CB`）：
  `xcodebuild -project Bookself.xcodeproj -scheme Bookself -configuration Debug -destination 'platform=iOS Simulator,id=A4F4CDDF-CD5D-420A-B877-D327746AD8CB' -derivedDataPath /Users/leo/.hermes/cache/scratch/dd-ios-sync-hang2 test`
- 结果：**`Executed 564 tests, with 17 tests skipped and 0 failures` / `** TEST SUCCEEDED **`**（其中 `SyncHangFixTests` 10 个用例 0 失败；本次工作树全量比任务给定 526 基线多 38，其中新增 10 个，其余为当前 b1faa02 树既有用例/variant 统计；未删除任何既有测试）。
- 新增用例：
  1. `testManualSyncPushesLeadingLibraryProgressInsteadOfRollingBackToBaseline`
  2. `testManualSyncDoesNotOverrideCancelPendingOrFinishedWithLibraryProgress`
  3. `testPullWithCollectionOnlyChangePreservesLeadingLocalProgress`
  4. `testPullStillCorrectsWhenLocalIsBehindBaseline`
  5. `testApplyReportingDistinguishesChangedGuardedAndMissingBook`
  6. `testLiveBookForPullUsesCurrentLibraryProgress`
  7. `testFullSyncDeadlineShowsErrorAndResetsRunningState`
  8. `testManualSyncWaitTimeoutResetsStateAndShowsAlert`
  9. `testManualSyncWaitClearsInProgressWhenOperationReturnsNil`
  10. `testMainActorTimeoutReturnsTimedOutAndFinished`

## 6. 未测 / 取舍

- 真实 NAS / SMB 端到端未跑（NAS 不可用）；超时与方向逻辑用纯逻辑 + 注入挂死操作验证；UI 自动化未跑（按任务限制 ≤10 分钟，且现有 UI 需真服务器）。
- `fullSync` 超时设为 45s、手动同步 30s 为本次产品取舍，常量集中在 `ReaderSyncCoordinator.defaultFullSyncTimeout` / `defaultManualSyncTimeout`。
- 超时后孤儿任务仍可能在后台完成底层 SMB 调用（Swift 无法中断系统调用），但结果被丢弃、不再改 UI 状态；`performFullSync` 在步骤间检查取消。串行链中挂死任务之后的队列项仍会等待，但每次用户可见等待都有独立上界与可见错误。
- 未处理审计中 P1-1 / P1-2 / P1-4 / P2-1 / P2-3 / P2-4 / P2-5 / P2-7 等其它项。
