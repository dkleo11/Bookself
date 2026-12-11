# iOS 打开书「服务器进度优先」修复报告

分支：`fix/ios-server-progress`（基于 `6e13ede`）
范围：`ReaderSyncCoordinator.swift`、`SidecarStore.swift`、`BookselfTests/RecordSyncCoreTests.swift`
未改动 `ReaderView.swift`。

## 1. 结论

服务器可达且该书记录存在时，打开书现在**一律**采用服务器的 `page` / `progress` / `locator`；
本机 pending 只参与书签、笔记、重点标注与删除墓碑的并集合并。
同时修复了手动「同步阅读记录」链路里会让旧进度复活的三个片段（见第 4 节）。

## 2. 旧行为 → 新行为

### 旧行为

`ReaderSyncCoordinator.loadReadingRecord(for:)` 读到服务器记录后，把本机 pending 与服务器
按 `updatedAt` 做 LWW（最后写入者胜）二选一：

```swift
record = pending.record.updatedAt > existing.updatedAt
    ? SidecarStore.merged(local: existing, remote: pending.record)
    : SidecarStore.merged(local: pending.record, remote: existing)
```

只要本机 pending 的 `updatedAt` 比服务器更大，本机旧页号就会压过服务器（典型：另一台设备
已读到第五章，这台还停在三章；pending 只是上次没同步出去的旧位置，时间却是本次阅读时间）。

### 新行为

服务器记录非 nil 时调用新的纯函数 `SidecarStore.openingRecord(local:remote:)`：

- 集合：`merged(local:remote:)` 并集 + 删除墓碑压制（本机标注一条不丢，删除也不会复活）；
- 标量：`BookRecordSyncPlanner.withScalars(union, scalarFrom: remote)`，`page` / `progress` /
  `locator` / `updatedAt` / `deviceName` 全部钉回服务器。

打开时还会做两件本机元数据整理，避免「打开之后」把旧进度反向写回服务器：

1. 有 pending：把 pending 的标量改写成刚读到的服务器值（标注集合保留），下次退出 / 加标注时
   `performReaderSave` 以它为底稿，不会拿本机旧页号推远端。
2. 无 pending：把刚读到的服务器记录写成 baseline（「上次成功同步」的快照），之后标注保存的
   底稿标量也是服务器值。

## 3. 边界行为

| 场景 | 行为 |
| --- | --- |
| 服务器可达、该书记录存在 | **服务器 page/progress 优先**；pending 标注并集合并。本机旧页码不再显示，也不会被后续退出保存推回服务器。 |
| 服务器可达、该书没有记录 | 维持现状：有 pending 就用 pending；没有 pending 返回 nil，由阅读器走原有 legacy 兜底。 |
| 服务器不可达（offline） | 维持现状：`loadRecord` 抛错 → 直接返回本机 pending（经脚注迁移）；没有 pending 才抛错。未引入任何离线回归。 |
| 两端都改（冲突） | 手动同步仍由 `BookRecordSyncPlanner.plan` 三方合并；双方都改标量且不同 → `.conflict`，弹出原有冲突面板，`resolve(... keepLocal)` 入口未改。打开书本身只读服务器、不覆盖服务器。 |
| 打开书时的旧标注坐标迁移 | `migratedOnLoad` 仍会排队写回，但新增 `base: record`，标量来自刚读到的权威记录（在线=服务器，离线=pending），迁移只改标注坐标。 |

## 4. 手动「同步阅读记录」链路核查（旧进度为什么复活）

入口：书库卡片菜单 → `ReaderSyncCoordinator.syncNow(book:)`。核查发现三个相互叠加的片段：

### 片段 A：手动同步先拿服务器记录当 `local`（主因）

旧 `syncNow` 第一件事是：

```swift
local = try await target.store.loadRecord(bookKey: key) ?? BookRecord(...)
```

然后把 `local` 交给 `BookRecordSyncer`。`runSync` 里 `mergePendingIntoLocal` 只用
`pending.updatedAt > local.updatedAt` 判断是否吸收 pending：

- 服务器 sidecar 的 `updatedAt` 是在**写入时刻**由 `saveRecord` / `execute` 重新盖的
  （`record.updatedAt = Date()`），不是「内容阅读时间」；
- 只要服务器记录的写入时刻晚于这次阅读的 pending 时间（例如另一台设备更晚一次同步、
  时钟偏差、上一次推送同页记录等），pending 就会被判「不更新」而丢弃；
- 此时 `local == remote == baseline`，planner 返回 `.upToDate`，`commitSynced` 无条件
  `meta.clearPending(bookKey)`。**用户看到「同步完成」，服务器仍是旧进度，本机第五章 pending
  也被删掉**，重开书自然回到旧页。

修复：新增 `BookRecordSyncPlanner.manualSyncLocal(pending:baseline:)`（审查后删掉了永远传 nil 的
`remote` 参数，P2-3），`syncNow` 的底稿改为 **pending → baseline**；两者都没有时才读服务器，
且读到 nil / 空记录时直接提示、不再构造空记录（P2-6）。这样 planner 能按 baseline 做三方判断：
只有本机改 → push 第五章；只有服务器改 → pull；两边都改 → 冲突面板（保留手动选择入口）。

### 片段 B：退出保存与手动同步的串行链登记存在竞态

`enqueueReaderSave` 旧实现把 `serialized(key)` 包在外层 `Task { @MainActor in ... }` 里。
链尾要等这个 Task 真正开跑才写进 `chains[key]`；如果用户退出阅读页后立刻点「同步阅读记录」，
手动同步的 Task 可能先跑，读不到这条尚未登记的退出保存，于是拿旧服务器记录报成功。
修复：抽出 `enqueueSerialized`，在 `enqueueReaderSave` 返回前**同步**登记链尾；手动同步的
`serialized` 一定会 await 这次退出保存跑完。

### 片段 C：打开时 pending 的 LWW 掩盖了服务器真值（第 2 节）

即使服务器已经是第五章，只要本机 pending 的时间戳更大，旧 `loadReadingRecord` 仍显示本机。
这就是「同步后重开仍看到旧进度」的直接观感来源之一。已由服务器权威合并修复。

### 附：标注保存也可能反向覆盖

`performReaderSave` 以 `pending ?? baseline` 为底稿并保留本地标量（对「用户翻页」是正确的）。
如果打开后 baseline 仍是旧页号，用户只加一条标注也会把旧页号推回服务器。第 2 节的
pending 标量改写 / baseline 播种就是为这条路径兜底。

## 5. 单元测试

`BookselfTests/RecordSyncCoreTests.swift` 新增 6 条：

1. `testOpeningRecordPrefersServerProgressEvenWhenPendingIsNewer`
   local=第三章 / pending 时间更新，remote=第五章 → 返回第五章；本机书签与服务器笔记都在。
2. `testOpeningRecordWithoutLocalReturnsServerRecord`
   没有本机副本时原样返回服务器记录。
3. `testOpeningRecordKeepsDeletionTombstones`
   服务器权威只作用于标量；本机删除墓碑仍压制服务器旧标注。
4. `testManualSyncSnapshotPrefersPendingThenBaselineThenServer`
   手动同步底稿优先级：pending → baseline → 服务器。
5. `testReaderSaveWithServerBaseKeepsServerProgress`
   打开时以服务器记录为 base 的迁移 / 标注写回：只加标注，不把旧本机页号推回服务器。
6. `testManualSyncPushesPendingChapterFiveWhenServerTimestampIsNewer`
   模拟 local=旧进度、remote=第五章、服务器 `updatedAt` 更晚：手动同步仍 push 第五章，
   成功后服务器 `page == 25`，且只有推送成功后才清 pending。

离线兜底由既有用例继续覆盖：
`testReaderSaveKeepsMutationWhenRemoteReadFails`、`testReaderSaveStagesPendingBeforeReadingRemote`。

## 6. 编译输出摘要

```bash
xcodebuild -project Bookself.xcodeproj -scheme Bookself -configuration Debug \
  -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath /tmp/dd-ios-progress build-for-testing CODE_SIGNING_ALLOWED=NO
```

结果：`exit=0`，`** TEST BUILD SUCCEEDED **`（app + BookselfTests 均编译通过）。
仅有原有 warning（`ImportService.swift`、`SelectableReaderText.swift`、`pullRecords` 里的
`writeBaseline` 未使用等），本次新增代码无 error。
按任务要求未 boot 模拟器，因此单测只完成编译，未在模拟器上执行。

## 7. 遗留风险

- **本机未同步的阅读位置会被服务器覆盖**：这是需求明确要求的行为；若用户想保留本机进度，
  只能在**打开书之前**由手动同步产生的冲突面板里选「保留本机」。注意打开书会把 pending 的
  标量改写成服务器值，打开之后这个候选不再存在——取舍与恢复路径见 8.7（P2-1）。pending 里的
  标注不受影响。
- **pending 的 `updatedAt` 仍是内容时间，服务器记录仍是写入时间**：自动重试
  （`retryPending`）和全量同步的 `pushPending` 仍走原有 LWW 语义；一本很久没打开、
  带着旧版本 pending 的书，联网自动重试时仍可能按旧时间戳推送。本次只保证「打开书」与
  「手动同步」两条用户可见路径。
- **baseline 播种是本地写**：打开书且无 pending 时会把服务器记录写成 baseline。若磁盘不可写，
  `writeBaseline` 返回值被忽略（结果与现状一致，不影响本次返回的记录），但后续标注保存仍可能
  以旧 baseline 为底稿，属于低概率 IO 失败场景。
- **其他 profile 的服务器书 / 本机书**不走 `loadReadingRecord` 的当前服务器分支，行为不变。
- 多设备时钟偏差仍然存在；服务器 `updatedAt` 作为写入时刻的语义没有改动（改动会破坏跨端契约）。

## 8. 审查后修复（P1/P2）

依据 `docs/REVIEW-IOS-SERVER-PROGRESS.md` 的第 7 节问题清单，在同一分支补做了以下修复。

### 8.1 P1-1：打开书读记录纳入 per-key 串行链

`loadReadingRecord` 的「读服务器 → `openingRecord` 合并 → 写 pending / baseline」整体移入
`SerialTaskChain.enqueueThrowing(key:)`，与 `enqueueReaderSave` / `syncNow` / `retryPending`
共用同一条 per-key 链。并发顺序变为：同步（含 `commitSynced` 的 baseline / pending 写）先跑完，
打开书才读服务器并写 meta；或打开书的 meta 写先完成，同步再基于新 meta 决策——不会再出现
「同步成功后，打开流程用旧服务器记录把 baseline/pending 写回旧页」的交错。

链内只直接调 `target.store.loadRecord`，**不调用** `syncNow` / `serialized(key)`，不会自己等
自己死锁。串行链实现从协调器里的字典抽成 `SidecarStore.swift` 的 `SerialTaskChain`
（`enqueue` / `enqueueThrowing` / `reset`）；协调器原有「返回前同步登记链尾」语义不变，
新增单测可以直接跑这条生产链。

### 8.2 P1-2：空 / 毒服务器记录不再当权威

`SidecarStore.openingRecord` 检测 `BookRecordSyncer.isScalarless(remote)`（`progress == 0 &&
page == nil && locator == nil`）：服务器记录为空且本机 pending 有有效标量时，**标量回退本机**
（`updatedAt` / `deviceName` 也取本机），集合仍并集 + 墓碑。`loadReadingRecord` 在「服务器是
空记录且本机无 pending」时也不把它写进 baseline：有有效 baseline 就用 baseline 并与服务器集合
并集，否则返回 nil。`syncNow` 无本机快照时用 `manualSyncRemoteSeed` 过滤 nil / 空记录（P2-6）。

### 8.3 P2-2：iOS 补齐 `saveRecordPreferScalars`

`SidecarRemote` 新增 `saveRecordPreferScalars`，默认实现回落 `saveRecord`（内存 fake 无需重写，
与 Android 同构）。`SidecarStore` 的实现是「标量取入参、只并集合 / 墓碑」，纯合并抽成
`SidecarStore.recordPreferringScalars(local:remote:)`；`BookRecordSyncer.guardedSave` 的 push
路径改走它。效果：即使服务器那份 `updatedAt` 比本机 `now()` 更晚（另一台设备时钟领先），
手动同步 / 显式推送的第五章也不会被 `saveRecord` 的 LWW 二次裁决换回旧页。

### 8.4 P2-5：本机写失败不再静默

`loadReadingRecord`：`writePending` 失败时 NSLog 并返回本机 pending（界面与磁盘一致，不把只
存在内存里的服务器标量当已落盘）；`writeBaseline` 失败 NSLog。`BookRecordSyncer.commitSynced`
与被动拉取的 baseline 写也补了失败告警。

### 8.5 P2-6：无记录不推空记录

`syncNow` 在 pending / baseline 都为空、服务器也没有有效记录（nil 或 `isScalarless`）时返回
nil，并提示「没有可同步的阅读记录」，不再构造 `BookRecord(...)` 空记录 push 到服务器。

### 8.6 P2-3 / P2-4：测试补强

- `manualSyncLocal` 删除永远传 nil 的 `remote` 参数，签名改为 `(pending:baseline:)`；
  「两者都空 → nil」现在可区分（旧的第三条用例依赖服务器记录、断言值相同，已删除）。
- 新增用例：
  - 空服务器记录 + 本机第五章 → `openingRecord` 仍返回第五章，服务器集合照样并集；
  - `recordPreferringScalars` 在服务器 `updatedAt` 更晚时保留入参标量；
  - syncer push 走 `saveRecordPreferScalars`：fake 复刻 `saveRecord` 的 LWW，若回退旧实现，
    服务器会停在第二页（当前断言服务器最终第五章）；
  - `SidecarRemote` 默认实现回落到 `saveRecord`；
  - `manualSyncRemoteSeed` 拒绝 nil / 空记录；
  - `SerialTaskChain` 同 key 任务串行不重叠、按登记顺序执行，不同 key 不互相等待。
- `testManualSyncPushesPendingChapterFiveWhenServerTimestampIsNewer` 仍直接驱动 syncer
  （不经过 `syncNow`）。`syncNow` 的底稿顺序由纯函数 + `manualSyncRemoteSeed` 用例覆盖；
  协调器依赖全局 `ServerSettingsStore` 与真实 SMB，单测不启动真实服务器。

**仍未做**：coordinator 级 `loadReadingRecord` 三态 / 真正并发的「打开 + 同步」集成测试
（需要可注入的 fake target 与服务器配置，超出本次白名单）。串行与空记录语义由纯函数和
`SerialTaskChain` 覆盖。

### 8.7 P2-1：打开时覆盖 pending 本机标量的取舍（只改报告）

打开书且 pending 存在时，pending 的 `page` / `progress` / `locator` / `updatedAt` 会被改写成
服务器值——这是「打开默认服务器优先」的实现方式。副作用是：如果 pending 是用户离线读到第
五章的进度，或冲突面板里等待选择的「保留本机」候选，**打开之后这份本机标量就不可恢复**；
`resolve(... keepLocal)` 只能用于「还没打开书时手动同步产生的冲突面板」。

**恢复路径唯一**：在打开书**之前**，用书库卡片的「同步阅读记录」触发冲突面板并选「保留本机」
（此时 pending 仍是原值）；一旦已经打开过书，pending 标量已钉成服务器值，只能靠用户重新阅读
产生新进度。这是需求「打开书一律采用服务器进度」下接受的取舍，不是遗漏。

### 8.8 验证

```bash
xcodebuild -project Bookself.xcodeproj -scheme Bookself -configuration Debug \
  -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath /tmp/dd-ios-progress-fix2 build-for-testing CODE_SIGNING_ALLOWED=NO
```

结果：`exit=0`，`** TEST BUILD SUCCEEDED **`（app + BookselfTests 均编译通过）。
按任务约束**未执行** `xcodebuild test`（另一个代理正在使用模拟器），新增单测只完成编译，
未在模拟器上运行。

## 9. 复检后修复（P2 回归，`docs/RECHECK-IOS-SYNC-FIX.md` 清单）

依据复检报告的 remaining 清单，在同一分支补修以下用户可感知回归；只改白名单文件。

### 9.1 P2-新：服务器记录无进度但有书签 / 标注时不再丢界面集合

`loadReadingRecord` 原来在「服务器记录 `isScalarless` + 本机无 pending + baseline 为空 /
也是空记录」时直接 `return nil`，`ReaderView` 因此不调 `applyRecord`、改走旧的
`loadBookmarks()`：重开书书签列表为空、标注不恢复，直到下一次写页号才出现。

修复：新增纯函数 `SidecarStore.openingRecordForScalarlessServer(_:baseline:)`，该分支改为：

- 本机 baseline 还有内容（有标量，或有书签 / 笔记 / 标注 / 墓碑）→
  `openingRecord(local: baseline, remote: existing)`，标量回退 baseline、集合并集；
- 否则服务器记录只要还有集合 → 返回 `openingRecord(local: nil, remote: existing)`（即 `existing`）；
- 只有 `isScalarless && hasNoCollections` 的「真空白记录」才返回 `nil`，仍按「服务器没有记录」处理。

服务器记录依然不写进 baseline（避免 `performReaderSave` 拿空标量当底稿）。数据本来就没丢
（push 时写前并集会保住服务器集合），本次修的是界面看不到的问题。

### 9.2 P2-2'：本机无快照 + 服务器有记录时手动同步建 baseline，不再误报

`manualSyncRemoteSeed` 原来对所有 `isScalarless` 的服务器记录返回 nil，于是一条「无进度但
有书签 / 标注」的有效记录会让 `syncNow` 弹「没有可同步的阅读记录」并把状态写成 `.notSynced`。

修复：`manualSyncRemoteSeed` 只在「nil 或 `isScalarless && hasNoCollections`」时返回 nil；
无进度但有集合的记录照常返回。`syncNow` 的该分支仍以服务器记录当 `local`，planner 判
`.upToDate` / `.pull` → `commitSynced(wroteRemote: false)`，顺带把 baseline 建起来（与旧实现
一致），不写服务器。只有两端都真的空时才提示。

### 9.3 P2-1'：本机空毒记录不再被 push

`SyncPlan` 新增 `notSyncable(reason:)`；`BookRecordSyncPlanner.plan` 在 `remote == nil` 且
`local` 是 `isScalarless && hasNoCollections` 的空毒记录（老版本遗留的空 baseline / 空 pending）
时返回 `.notSyncable`，`execute` 映射为 `.notSyncable` 状态，不调用保存。
无标量但有书签 / 标注的记录不属于空记录，仍按正常首推写服务器。

### 9.4 P2-5'：`writePending` 失败不再谎报「已暂存在本机」

`performReaderSave` 两处 `meta.writePending`（一阶段 / 合并后二阶段）改为捕获 `Bool`：
仅写成功时调用 `onPendingStaged()`；失败时 NSLog（含书名），不回调。二阶段失败不会撤销
一阶段已成功落盘的 pending，但也不会为这次失败再报一次「暂存成功」。

### 9.5 新增单测

`BookselfTests/RecordSyncCoreTests.swift` 新增 5 条：

1. `testOpeningScalarlessServerRecordStillShowsItsCollections`
   服务器无进度但有书签 / 笔记 / 标注 + 本机无 pending、无 baseline → 返回记录包含全部集合；
   本机 baseline 也是「无标量但有集合」时两边并集；真空白记录仍返回 nil。
2. `testManualSyncRemoteSeedAcceptsRecordWithoutProgressButWithCollections`
   无进度但有书签的服务器记录不再被 `manualSyncRemoteSeed` 拒绝。
3. `testManualSyncAdoptsServerRecordAsBaselineWithoutLocalSnapshot`
   以服务器记录当底稿 → `.synchronized(wroteRemote: false)`、baseline 写入、服务器 saveCount == 0。
4. `testEmptyPoisonRecordIsNotPushedWhenServerHasNoRecord`
   `plan(empty, remote: nil, base: nil)` → `.notSyncable`，syncer 不保存；只有书签的记录仍能首推。
5. `testReaderSaveDoesNotClaimPendingStagedWhenDiskWriteFails`
   `MemMeta.failWrites = true` 时 `onPendingStaged` 调用 0 次、无 pending 落盘；可写时调用 1 次。

### 9.6 验证

```bash
xcodebuild -project Bookself.xcodeproj -scheme Bookself -configuration Debug \
  -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath /tmp/dd-ios-progress-fix3 build-for-testing CODE_SIGNING_ALLOWED=NO
```

结果：`exit=0`，`** TEST BUILD SUCCEEDED **`（app + BookselfTests 均编译通过）。
按任务约束**只跑 build-for-testing，未执行** `xcodebuild test`（模拟器留给其它任务），
新增单测完成编译、未在模拟器上运行。
