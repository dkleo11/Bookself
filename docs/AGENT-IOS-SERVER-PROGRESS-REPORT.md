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

修复：新增 `BookRecordSyncPlanner.manualSyncLocal(pending:baseline:remote:)`，
`syncNow` 的底稿改为 **pending → baseline → 服务器**。这样 planner 能按 baseline 做三方判断：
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
  只能在手动同步产生的冲突面板里选「保留本机」。pending 里的标注不受影响。
- **pending 的 `updatedAt` 仍是内容时间，服务器记录仍是写入时间**：自动重试
  （`retryPending`）和全量同步的 `pushPending` 仍走原有 LWW 语义；一本很久没打开、
  带着旧版本 pending 的书，联网自动重试时仍可能按旧时间戳推送。本次只保证「打开书」与
  「手动同步」两条用户可见路径。
- **baseline 播种是本地写**：打开书且无 pending 时会把服务器记录写成 baseline。若磁盘不可写，
  `writeBaseline` 返回值被忽略（结果与现状一致，不影响本次返回的记录），但后续标注保存仍可能
  以旧 baseline 为底稿，属于低概率 IO 失败场景。
- **其他 profile 的服务器书 / 本机书**不走 `loadReadingRecord` 的当前服务器分支，行为不变。
- 多设备时钟偏差仍然存在；服务器 `updatedAt` 作为写入时刻的语义没有改动（改动会破坏跨端契约）。
