# iOS 同步修复第二轮（fix/ios-sync-hang2）

Worktree：`/Users/leo/Desktop/.bookself-wt/ios-sync-hang2`  
分支：`fix/ios-sync-hang2`（基线 `d3198af`，本轮新增 5 个提交，未 push）  
审查依据：`docs/REVIEW-ios-sync-hang.md`（P1-1 ~ P1-5、P2-1）  
设备：只用 iPhone 17 模拟器 `A4F4CDDF-CD5D-420A-B877-D327746AD8CB`；未触碰 `B1EA2831` / `338E8B41`。

## 提交

- `84a78de` P1-1 无 baseline seed 分支抬 updatedAt 并晋升 page/locator
- `12e1fbc` P1-2 领先进度保护覆盖无 baseline/page-only/远端小幅前进并落盘 baseline
- `6da09a8` P1-3/P1-4 超时孤儿令牌阻断并发、循环取消检查、晚到状态不覆盖 .failed
- `f126dc6` P1-5 全量超时放宽到 300s 且不把被动等待计入同一硬预算
- `65696c5` P2-1 非有限 progress 返回 invalid，apply=false 且不推进 baseline
- 本报告文件

## 1. P1-1 无 pending / 无 baseline 的 seed 分支仍回退

**根因**
- `ReaderSyncCoordinator.swift` `syncNow` seed 分支读服务器记录后调用 `adoptingLeadingLibraryProgress`；旧实现在 `SidecarStore.swift:2499` 起只改 `progress`、不改 `updatedAt` / `page` / `locator`。
- `BookRecordSyncPlanner.plan(base: nil)` 走 `isBodyNewer`（只比 `updatedAt`），同时间判远端新 → `merged` 保留 remote 标量 → `.pull(remote)` → `commitSynced` 回写旧进度 0.6554（71.49%→65.54%）。

**改法**
- `adoptingLeadingLibraryProgress`（`SidecarStore.swift:2499`）抬 `progress` 时同步把 `updatedAt` 抬到 `max(now, record.updatedAt + 0.001)`，确保 `base == nil` 时 `isBodyNewer` 选本机标量；`manualSyncLocal` 与 `syncNow` 传入 `book.currentPage`。
- page/locator 口径：进度被抬到书库当前位置时，旧 page/locator 指向旧位置；调用方给得出 `libraryPage`/`libraryLocator` 就晋升，给不出则清空（`page=nil`、`locator=nil`），让其它设备按 progress 兜底恢复。
- 新增 `testManualSyncSeedWithoutBaselinePushesLeadingLibraryProgressAndPage`（覆盖无 baseline seed、updatedAt、page 晋升、locator 清空、`.push`、服务器实际更新、卡片保持）。

**变异（回退即红）**
- 变异：注释掉 `updated.updatedAt = max(...)` 一行（旧实现只抬 progress）。
- 用例：`testManualSyncSeedWithoutBaselinePushesLeadingLibraryProgressAndPage`
- 结果：**1 用例失败 / 6 条断言红**，例如：
  - `XCTAssertGreaterThan failed: ("1970-01-01 00:16:40 +0000") is not greater than ("1970-01-01 00:16:40 +0000") - 抬 progress 必须同步抬 updatedAt，否则 base==nil 时 isBodyNewer 仍判远端新（P1-1）`
  - `failed - 无 baseline seed 分支不能判 .pull(remote 0.6554)，否则会把 0.7149 回退成 0.6554`
  - `XCTAssertTrue failed - 无 baseline 的领先本机进度必须推到服务器`
  - `XCTAssertEqualWithAccuracy failed: ("0.6554") is not equal to ("0.7149") - 服务器记录必须更新为 0.7149，不能被 seed 分支回退`
- 还原后目标用例全绿。

## 2. P1-2 preservesLeadingLocalProgress 缺口

**根因**
- `SidecarStore.swift:594` 旧实现强依赖 `guard let baseline`，且要求 `!scalarDiffers(remote, baseline)`（含 page/locator）：
  1. baseline 为空（升级后首次全量）直接 `return false`；
  2. 远端只改 page/locator，`scalarDiffers == true` → 正常应用，把 71.49% 写回 65.54%；
  3. 远端从 65.54% 小幅前进到 70%（仍低于本机 71.49%）也返回 false → 回退。

**改法**
- 统一口径（`SidecarStore.swift:594`）：本机未读完、`0 < local < 1`、远端 progress 有限、**远端非取消（`cancelled != true`）且未到 100%**、`local > remote.progress + 1e-9` 就保留本机进度；不再要求 baseline 非空或远端标量等于 baseline。远端取消 / 远端 100% / 本机落后仍返回 false 正常应用。
- baseline 落盘抽为 `ReaderSyncCoordinator.persistPulledBaselines`（`ReaderSyncCoordinator.swift:1924`），`.preservedLocal` 与 `.changed/.unchanged` 一样推进 baseline + stamp（`pullRecords` 使用 `confirmsPulledRecord` 守卫，非确认结果不推进）。
- 新增 4 个用例：
  - `testPullPreservesLeadingProgressWithoutBaselineAndForPageOnlyOrSmallAdvance`（三种缺口）
  - `testPullAppliesRemoteCancelInsteadOfPreservingLeadingProgress`
  - `testPullAppliesRemoteHundredPercentInsteadOfPreservingLeadingProgress`
  - `testPreservedLocalPullPersistsBaselineAndServerStamp`（临时 `FileSyncMetaStore` 验证 baseline 与 stamp 落盘）

**变异（回退即红）**
- 变异：把 `preservesLeadingLocalProgress` 恢复为旧实现（要求 baseline 非空 + `!scalarDiffers(remote, baseline)`）。
- 用例：`testPullPreservesLeadingProgressWithoutBaselineAndForPageOnlyOrSmallAdvance`
- 结果：**1 用例失败 / 9 条断言红**，三组各 3 条，例如：
  - `XCTAssertTrue failed - baseline 为空时本机 71% 仍领先远端 66%，必须保留本机进度`
  - `XCTAssertEqual failed: ("changed") is not equal to ("preservedLocal") - 首次全量拉取（无 baseline）不得把 0.7149 回退成 0.6554`
  - `XCTAssertEqualWithAccuracy failed: ("0.6554") is not equal to ("0.7149") - 远端只改页码/locator 不得把领先进度写回旧 baseline`
  - `XCTAssertEqual failed: ("changed") is not equal to ("preservedLocal") - 远端小幅前进但仍低于本机时必须保留本机进度`
  - `XCTAssertEqualWithAccuracy failed: ("0.7") is not equal to ("0.7149")`
- 还原后全绿；`testPullStillCorrectsWhenLocalIsBehindBaseline` 等旧用例保持绿。

## 3. P1-3 / P1-4 超时孤儿与并发

**根因**
- `MainActorTimeout.race` 超时只 `cancel()` 非结构化任务；SMB 调用与 `serialized` 内闭包不感知取消，孤儿继续写 library/baseline/states/服务器；超时后 `isFullSyncRunning` 立即 false，新 fullSync / `runPassivePull` 可与孤儿并发写 `home.json`。
- `syncNow` 失败分支在超时后仍直接写 `states[key] = .notSynced` 并覆盖 alert；超时文案声称「没有改动服务器上的记录」不成立。

**改法**
- 全量：`runFullSyncWithDeadline`（`ReaderSyncCoordinator.swift:1515` 附近）引入 `activeFullSyncToken` / `fullSyncOrphanActive`；超时后保留令牌并置孤儿标记，`guard !isFullSyncRunning, !fullSyncOrphanActive` 阻止新的 fullSync，`runPassivePull` 也加 `!fullSyncOrphanActive`（`:1444`）；孤儿 `performFullSync` 真正返回时 `fullSyncOperationDidReturn`（`:1578`）清令牌。
- 循环取消：`pushPending`（`:1689`）与 `pullRecords`（`:1740`）每轮前后检查 `Task.isCancelled`；取消后 `pullRecords` 不再推进 baseline / 发布 states。
- 手动：`SyncAttemptToken` + `awaitManualSyncWait` 重载（`:2122` / `:2132`）；超时标记 `abandon()` 并置 `.failed`；`applyManualSyncFailure`（`:2167`）只允许仍 live 的尝试写 states/alert；`syncNow` 晚到分支与写服务器前均检查 live。
- 文案：全量超时改为「已停止等待；后台任务可能仍在收尾…」；手动超时改为「已停止等待；后台可能仍在完成当前写入，请稍后核对服务器记录后重试。」不再声称无服务器改动。
- 顺带：`MainActorTimeout.race` 正常完成时取消 timer（避免保留到超时），并对非有限 seconds 做安全钳制。
- 测试：`testFullSyncDeadlineShowsErrorAndResetsRunningState` 改为不可取消 continuation 模拟孤儿，断言孤儿期第二条 fullSync 被拒（`libraryError` 含「收尾」、`libraryCount == nil`）、孤儿返回后恢复；新增 `testLateManualSyncFailureAfterTimeoutDoesNotOverwriteFailedState`；超时用例断言文案含「后台」且不含「没有改动服务器」。

**变异（回退即红）**
- P1-3 晚到状态变异：删掉 `applyManualSyncFailure` 的 `guard manualSyncAttemptIsLive...`。
  - 用例：`testLateManualSyncFailureAfterTimeoutDoesNotOverwriteFailedState`
  - 结果：**1 用例失败 / 2 条断言红**：
    - `XCTAssertEqual failed: ("Optional(Bookself.SyncState.notSynced)") is not equal to ("Optional(Bookself.SyncState.failed)") - 超时后晚到的 .notSynced 不得覆盖 .failed（P1-3）`
    - `XCTAssertEqual failed: ("Optional("无法读取服务器上的阅读记录")") is not equal to ("Optional("同步超时")") - 超时后晚到的 alert 不得覆盖超时提示（P1-3）`
- P1-3 文案变异：把超时文案改回「没有改动服务器上的记录」。
  - 用例：`testManualSyncWaitTimeoutResetsStateAndShowsAlert`
  - 结果：**1 用例失败 / 2 条断言红**（`XCTAssertFalse failed - 超时只是放弃等待，不能声称没有改动服务器上的记录`、`XCTAssertTrue failed - 超时文案必须说明后台写入可能继续`）。
- P1-4 变异：`runFullSyncWithDeadline` 守卫去掉 `!fullSyncOrphanActive`（旧实现只看 `isFullSyncRunning`）。
  - 用例：`testFullSyncDeadlineShowsErrorAndResetsRunningState`
  - 结果：**1 用例失败 / 2 条断言红**：
    - `XCTAssertTrue failed - 孤儿未结束时新的全量同步必须被拒绝：nil`
    - `XCTAssertNil failed: "999" - 被拒绝的第二条全量同步不能真正执行`
- 全部还原后目标用例全绿。

## 4. P1-5 45s 总超时误杀正常 280 本

**根因**
- `defaultFullSyncTimeout = 45`（旧 `ReaderSyncCoordinator.swift:321`）；真实首轮 274 本逐本读 2–3 分钟（`docs/AGENT-IOS-SYNC-P1-REPORT.md:118` 等），增量约 18s；`waitForPassivePull` 最多 30s 又算在同一预算内，正常大库同步稳定被判超时。

**改法**
- `defaultFullSyncTimeout = 300`（`ReaderSyncCoordinator.swift:344`），依据写入注释：覆盖真实首轮 2–3 分钟并留余量。
- `waitForPassivePull` 从 `performFullSync`（计时内）移到 `runFullSyncWithDeadline(waitForPassive:)` 计时开始之前（`fullSync` 传 `waitForPassive: true`），不计入同一硬预算；`waitForPassivePull` 增加取消检查。
- 新增 `testFullSyncDefaultTimeoutCoversLargeFirstRound`：断言默认超时 ≥240s 且 > `passivePullInterval + 60`。

**变异（回退即红）**
- 变异：`defaultFullSyncTimeout` 改回 `45`。
- 用例：`testFullSyncDefaultTimeoutCoversLargeFirstRound`
- 结果：**1 用例失败 / 2 条断言红**：
  - `XCTAssertGreaterThanOrEqual failed: ("45.0") is less than ("240.0") - 首轮 274 本实测 2–3 分钟；45s 会把正常首轮稳定判成超时失败（P1-5）`
  - `XCTAssertGreaterThan failed: ("45.0") is not greater than ("90.0") - 全量预算必须明显大于增量路径加被动等待，不能把 waitForPassivePull 算进同一硬预算`
- 还原后全绿。

## 5. P2-1 非有限 progress 的 apply 语义回归

**根因**
- `RecordSyncUI.applyReporting` 对非有限 progress 返回 `.unchanged`（旧 `ReaderSyncCoordinator.swift:2202-2203`），而 `apply` 定义为 `!= .missingBook` → 从旧实现 false 变成 true；`pullRecords` 的 `.unchanged` 分支还会加入 `applied` 并推进 baseline/stamp。

**改法**
- `RecordApplyResult` 新增 `.invalid` 与 `confirmsPulledRecord`（`changed/unchanged/preservedLocal` 为 true，`missingBook/invalid` 为 false）；`applyReporting` 非有限 progress 返回 `.invalid`（`:2367`）；`apply` 返回 `confirmsPulledRecord`（`:2358`，NaN 为 false）。
- `pullRecords` 用 `guard pullResult.confirmsPulledRecord else { continue }`（`:1877`），非有限记录不 append `applied`，不推进 baseline / 指纹。
- 新增 `testNonFinitePullRecordDoesNotConfirmOrAdvanceBaseline`（apply=false、reporting=.invalid、confirms=false、applyPulled=.invalid、书库进度不变）。

**变异（回退即红）**
- 变异：`guard record.progress.isFinite else { return .unchanged }`。
- 用例：`testNonFinitePullRecordDoesNotConfirmOrAdvanceBaseline`
- 结果：**1 用例失败 / 4 条断言红**：
  - `XCTAssertFalse failed - NaN progress 的 apply 必须保持旧语义返回 false（不能因为重构变成 true）`
  - `XCTAssertEqual failed: ("unchanged") is not equal to ("invalid") - 非有限 progress 必须与 .unchanged 区分，不能伪装成已确认`
  - `XCTAssertFalse failed - 非有限记录不得推进 baseline / 文件指纹`
  - `XCTAssertEqual failed: ("unchanged") is not equal to ("invalid") - 拉取入口对非有限记录也必须返回不可确认`
- 还原后全绿。

## 6. 全量测试与测试计数

全量命令（只用了 iPhone 17 模拟器 `A4F4CDDF-CD5D-420A-B877-D327746AD8CB`）：

```bash
cd /Users/leo/Desktop/.bookself-wt/ios-sync-hang2
xcodebuild -project Bookself.xcodeproj -scheme Bookself -configuration Debug \
  -destination 'platform=iOS Simulator,id=A4F4CDDF-CD5D-420A-B877-D327746AD8CB' \
  -derivedDataPath /Users/leo/.hermes/cache/scratch/dd-ios-sync-hang3 test
```

结果：**`Executed 572 tests, with 17 tests skipped and 0 failures (0 unexpected) in 6.223 (6.441) seconds` / `** TEST SUCCEEDED **`**（exit 0）。
- 基线（d3198af）564 tests / 17 skipped；本轮新增 8 个测试（`SyncHangFixTests` 10 → 18），564 + 8 = 572，既有测试无删除。
- 测试文件只改 `BookselfTests/SyncHangFixTests.swift`；未跑 `xcodegen generate`，`project.pbxproj` 未变。

## 7. 未测 / 取舍 / 残余

- **真实 NAS / SMB 端到端未跑**（NAS 不可用，按要求不依赖）；超时、孤儿令牌、取消、NaN 用注入操作与纯逻辑单测验证。
- **`pullRecords` / `pushPending` 循环内取消检查未做私有集成单测**：方法依赖真实 `RecordSyncTarget`（具体 `SidecarStore`/SMBClient），本轮只做代码级检查并通过编译；孤儿并发主路径由 `runFullSyncWithDeadline` 令牌测试覆盖。
- **`waitForPassivePull` 不计入预算**：由结构（等待移出计时前）+ 常量测试锁定，没有真实被动循环 30s + 全量的耗时集成测试。
- **P1-4 的被动拉取入口**：`runPassivePull` 加了 `!fullSyncOrphanActive`，但没有单独测试 `runPassivePull`（依赖真实 target）；主断言用 fullSync 第二入口验证。
- **`syncNow` 仍使用调用方传入的 `book` 快照**（审查 P2 提到），本轮未改调用链（不在 6 条范围内）。
- `adoptingLeadingLibraryProgress` 无 locator 来源时清空旧 `locator`/`page`（避免 71% + 旧第 154 页的坏形态），属于明确口径；若后续能从阅读器拿到精确 locator，应改为晋升而不是清空。
- 轮次外的 P2（timer 保留、非有限 seconds）已顺带加防护；其它审查 P2-3~P2-7 未处理。
