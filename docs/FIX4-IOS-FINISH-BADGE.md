# iOS「已读完徽标」第四轮修复报告（复审3 收尾）

- 分支：`fix/ios-finish-badge`，基于 `912aa7d + 7ba228c + 7c1a5d0`（HEAD `7c1a5d0`），基线 `7432654`
- 依据：`docs/REVIEW3-IOS-FINISH-BADGE.md`（判定「需修后合并」，阻断项 §5.3 / §2.2 / §2.3）
- 测试设备：iPhone 17 Pro Max `B1EA2831-8FE1-43C1-B9D7-EADA4A0B9E77`（专用，已 boot；未 boot / 驱动其它设备）
- `-derivedDataPath /Users/leo/.hermes/cache/scratch/dd-fix4-badge`
- 未 push、未合并、未装机；未改 `Bookself/Services/SMBClient.swift`

## 1. 新回归（P0）：首页分区复用 `keepsLocalResumeState` —— 已修

`HomeShelfSections.from` 的条目分支先按 `normalizedFinished` 归一，再把归一后的
`isFinished` 喂给 `LibraryStore.keepsLocalResumeState`（与 `applyHomeIndex` §2 段完全同一
判据）；本机正在重读时使用本机进度、不归入「已读完」。同时把条目的 `lastOpened` 解析
结果在缺失时回退到 `book.lastOpened`，消除与 `applyHomeIndex` 的第二处口径差。

构造用例（真实数据形态，`FinishedBadgeTests.testHomeShelfSectionsKeepLocalRereadingAgainstHundredEntry`）：

- 本地书：`progress=0.20`、`lastOpened=t`、未读完；
- home 条目：`progress=1.0`、`isFinished=false`、`lastOpened=t`、`updatedAt=t-2h`（与真实
  `社会的麦当劳化…pdf` 同形：书库 20%、home 旧 100%）；
- 断言：`applyHomeIndex` 后书库仍未读完、进度 0.20；`HomeShelfSections.from` 的
  `continueReading` 含这本书、`finished` 为空、卡片文案「20%」。

既有 `HomeShelfSectionsTests.testHomeRecordFinishedStateWinsOverBookField` 同步收紧为
「本机最后一次打开早于条目状态时间」才允许远端 `isFinished` 覆盖本机旧快照；条目更晚
的完成状态仍以记录为准。

## 2. 取消未闭环 A（P0）：取消成为记录的持久事实 —— 已修

- `BookRecord` 新增可选字段 `cancelled: Bool?`（旧侧车缺键 → nil，向后兼容）与
  `isCancelFact`。取消路径（当前服务器 enqueue 与 `persistCanceledRecordDirectly` 直写）
  都写 `cancelled=true` + `finishedChangedAt=取消时刻`，**不依赖 progress 标量**。
- `BookRecordSyncer.isScalarless` 对取消事实返回 false：0 进度取消不再被 syncer / retry
  当「空毒记录」清掉；`retryPending` 会把它照推成服务器记录（progress 0）。
- `BookRecordSyncPlanner.withScalars` / `scalarDiffers` 传递取消标记；`preferCanceledPending`
  接受 0 进度取消事实（pending 自己的 `finishedChangedAt` 优先，不依赖 UserDefaults），
  打开书重写 pending 时标记不丢。
- `SidecarStore.recordForSave`（直写 LWW）对取消事实加保护：服务器旧 1.0 即使 `updatedAt`
  更晚也不能换回取消；只有带更晚真实完成事件时间的记录才走正常 LWW。
- 没有新增第三套写回逻辑。

构造用例：

- `FinishedBadgeTests.testCancelWithZeroProgressPersistsCancelFactAcrossRestartAndRetry`
  真实 186 本形态（`progress=1.0` → home 归已读完、无 `progressBeforeFinish` → 取消回 0）：
  直写失败 → pending 带 `cancelled=true`、`finishedChangedAt`、`isScalarless=false`；
  新建 `LibraryStore` 模拟关机重启 → 仍未读完、进度 0、取消时刻仍在；`BookRecordSyncer
  .retryPending` → 服务器记录变成 progress 0 的取消事实、pending 清、baseline 也是取消
  事实；随后迟到旧 1.0（无事件时间、`updatedAt` 晚于取消）→ 不反弹成已读完。
- `RecordSyncCoreTests.testOpeningRecordForPendingPrefersZeroProgressCancelFact`
  （0 进度取消 pending 压过服务器旧 1.0，且不依赖 UserDefaults 取消时间）；
  `testRetryPendingKeepsZeroProgressCancelFact`（retry 不清 pending，推成服务器事实）；
  `testDirectSaveLWWKeepsCancelFactAgainstOlderHundred`（直写 LWW 不被时钟领先的旧 1.0 换回）。

## 3. 取消未闭环 B（P1）：旧记录 / PDF 迟到 1.0 —— 已修

- `LibraryStore.applyReadingRecord`：1.0 记录 + 本机未读完 + 本机有完成/取消状态时间时，
  只认记录自己的 `recordFinishedAt`（`finishedChangedAt`）。缺失事件时间一律按陈旧丢弃：
  取消晚于记录写入（记录写在取消前）必陈旧；写入时间晚于取消（延迟推送 / 队列改写）也
  不能当新完成（复审 §8.3 的「要求明确事件时间或视为 stale」取舍）。
- `ReaderOpenRestore.plan` 的 1.0 陈旧判定同样只认 `finishedChangedAt`；`<1` 的普通记录
  仍可回退 `updatedAt` 比较「记录早于取消」。
- PDF 侧车在到达 100% 时补写 `finishedChangedAt`（`PDFReaderController.stampPDFFinishEvent`），
  保证取消之后真实的重新读完仍能被同步层按事件时间采纳；PDF 旧 1.0（无事件）同样被挡。
- 已知取舍：不带事件时间的「旧客户端更晚完成」要等一条带 `finishedChangedAt` 的记录才生效
  （复审 §8.3 明确接受）。

构造用例：

- `FinishedBadgeTests.testLegacyHundredRecordWithoutFinishEventCannotRefinishAfterCancel`：
  (1) 记录写在取消前、迟到送达（`updatedAt` 早于取消）→ 丢弃 1.0；
  (2) 队列/同步写入时间晚于取消、仍无事件时间（复审 §2.3 的迟到 1.0）→ 丢弃；
  (3) PDF 记录同形（`locator="pdf:100"`、无事件、`updatedAt` 晚于取消）→ 不反杀；
  (4) 带明确更晚 `finishedChangedAt` 的真实完成 → 采纳。
- `FinishedBadgeTests.testRestorePlanTreatsLegacyHundredWithoutEventAsStale`：旧 1.0（无事件、
  `updatedAt` 晚于取消）走 opening plan → stale、用本机取消后进度恢复、页码/locator 丢弃；
  带更晚事件时间的记录正常按记录落页。
- 既有 `testNewerHundredPercentRecordUsesRecordTimestamp` 改为「真实完成事件」必须带
  `recordFinishedAt`（与上面的取舍一致）。

## 4. P2：`0%` → `<1%` —— 已修

`Book.progressText`：`0 < progress < 0.005` 返回「<1%」，`0.005` 仍四舍五入「1%」，
与 Android `Book.kt` 的 `<1%` 对齐。

用 09:38 的真实 280 本快照（`/Users/leo/.hermes/cache/scratch/badge-review-backup/library.json.before`）
逐本计算新公式：显示「0%」**0 本**；显示「<1%」**9 本**，正好是复审列出的 9 本
（1Q84、巴别塔之后…、博尔赫斯全集…、格尔尼卡…、古代汉语…、活着、牛津通识读本…、
皮皮鲁和鲁西西…、上帝之城…）。

用例：`FinishedBadgeTests.testProgressTextRoundsExceptNearHundred` 增加
`0.004 / 0.001 / 0.0049 → <1%`、`0.005 → 1%`、`0 → 未读` 边界。

## 5. `ReaderSyncCoordinator` 接线说明

本提交对 `ReaderSyncCoordinator.swift` **0 行改动**，理由：

- 取消事实经 `LibraryStore.persistCanceledProgressToRecord` 进入既有
  `enqueueReaderSave` / `performReaderSave` 的 pending 两阶段流程，`withScalars` 已负责
  在 merge / 重写 pending 时保留 `cancelled` 与 `finishedChangedAt`，协调器不需要另写
  一套取消逻辑；
- 打开书的「pending vs 服务器旧 1.0」裁决已经集中在 `SidecarStore.preferCanceledPending`
  （`loadReadingRecord` 只是调用它），本轮扩展放在 SidecarStore 内即可，避免在协调器里
  复制第二套判据。

未改 `SMBClient.swift`；共享记录层只动了 `SidecarStore.swift` 的 `BookRecord` / planner /
`recordForSave`。

## 6. 真实测试输出（未编造）

设备 `B1EA2831-8FE1-43C1-B9D7-EADA4A0B9E77`，`dd-fix4-badge`。

六套件（`six-suites.log`，2026-12-12 13:13:05 结束，exit 0）：

```text
FinishedBadgeTests      28 tests, 0 failures
FinishedRereadTests      9 tests, 0 failures
HomeIndexSyncTests      11 tests, 0 failures
HomeShelfSectionsTests 14 tests, 0 failures
IOSHomeP2Tests         22 tests, 0 failures
RecordSyncCoreTests    52 tests, 0 failures
BookselfTests.xctest  136 tests, 0 failures
** TEST SUCCEEDED **
```

xcresult：`Logs/Test/Test-Bookself-2026.12.12_13-12-51-+0800.xcresult`。

全量（`full.log`，2026-12-12 13:13:39 结束，exit 0）：

```text
Test Suite 'BookselfTests.xctest' ... Executed 482 tests, with 15 tests skipped and 0 failures
Test Suite 'All tests' ...             Executed 482 tests, with 15 tests skipped and 0 failures
** TEST SUCCEEDED **
```

15 条 skipped 是既有外部夹具缺失（与复审 §6.2 同一批，不是本轮改动导致）。
xcresult：`Logs/Test/Test-Bookself-2026.12.12_13-13-19-+0800.xcresult`。

## 7. 宿主 `library.json` 核对

| 时点 | 结果 |
|---|---|
| 跑前（13:04 前） | 12 本；raw sha256 `f45ca7eb8f248c05edb2d7c5735b3cae17a7246c1490a3714179f31150957604`；已拷贝到 `dd-fix4-badge-badgecheck/library.json.before` |
| 六套件 + 全量跑后 | 仍 12 本、同一 raw sha；逐字节一致 |

说明：`xcodebuild test` 重装 App 会让数据容器 UUID 轮换（`F35F8A01 → 7C0E784D → 233ECE7E →
43787423`），但 `Documents/library.json` 内容不变；`Documents/Records/Home` 仍会被
`HomeShelfSectionsTests` 创建为空目录（复审 §5.4 已记录的既有测试习惯）。

## 8. 改动规模（不含本报告）

```text
Bookself/Features/PDF/PDFReaderController.swift |  22 +-
Bookself/Features/Reader/ReaderView.swift       |  16 +-
Bookself/Models/Book.swift                      |   4 +
Bookself/Models/LibraryStore.swift              |  62 +++--
Bookself/Services/SidecarStore.swift            |  68 ++++--
BookselfTests/FinishedBadgeTests.swift          | 266 ++++++++++++++++++++++-
BookselfTests/HomeShelfSectionsTests.swift      |   6 +-
BookselfTests/RecordSyncCoreTests.swift         |  85 ++++++++
8 files changed, 491 insertions(+), 38 deletions(-)
```

## 9. 未做 / 既有残留

- 未 push、未合并、未装机；未改 SMBClient.swift；未 boot / 驱动其它模拟器。
- 同秒 ISO8601 无小数秒截断、Android 混合版本（R1-P1-2 / P1-3）、取消无快照回 0 的语义
  均维持上轮结论（仅报告 / 产品确认），不在本轮四项范围内。
- 旧客户端不带 `finishedChangedAt` 的更晚真实完成，按复审 §8.3 的取舍会等待新记录才生效。
