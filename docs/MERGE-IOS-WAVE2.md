# iOS Wave2 集成报告（integration/ios-wave2）

- 日期：2026-12-11
- 基线：`4bbafcb`（merge: ios library glass）
- 集成分支：`integration/ios-wave2`
- 结论：三个分支全部合并完成，构建 **BUILD SUCCEEDED**，全量单测 **387 个用例执行 / 0 失败 / 15 个环境依赖跳过**。未 push；`integration/ios-latest` 保持 `4bbafcb` 未动。

## 1. 合并顺序与提交

| 顺序 | 来源分支 | 分支 tip | 合并 commit | 冲突 |
|---|---|---|---|---|
| 1 | `feat/ios-collections` | `7caa24c` | `9bf27a9` | 无（3 文件自动合并） |
| 2 | `feat/ios-tombstone` | `db31611` | `3e63c3f` | 无（8 文件自动合并） |
| 3 | `fix/ios-syncstate` | `0a27107` | `020f546` | 1 处：`Bookself/Services/ReaderSyncCoordinator.swift` |

每个分支都等上一个合并 commit 完成后再开始下一个；三个合并均为 `--no-ff`。

## 2. 冲突解法

唯一冲突块在 `ReaderSyncCoordinator.pullRecords()` 的
`guard let remote = try await target.store.loadRecord(bookKey: key) else` 分支：

- **墓碑侧（HEAD，feat/ios-tombstone）**：服务器上没有记录时，先清拉取指纹
  `meta.clearServerStamp(key)`；当服务器文件戳是「字节数 0」的墓碑
  （`RecordPullGate.isTombstone(serverStamp)`）时，同时清掉本机 baseline，
  避免删除前的旧快照在下一轮同步里被当底稿、把已删除记录推回服务器。
- **syncstate 侧（fix/ios-syncstate）**：为 `PullResult` 新增 `pendingAppeared`
  字段（排队等串行链期间阅读器写入了新 pending → 本轮没拉但不是失败），
  并把该结构所有构造点改成四参数。

**解法**：保留墓碑侧整套清理逻辑，返回值采用 syncstate 的新签名：

```swift
meta.clearServerStamp(key)
if RecordPullGate.isTombstone(serverStamp) {
    meta.clearBaseline(key)
}
return PullResult(record: nil, applied: false, failed: false, pendingAppeared: false)
```

即：墓碑仍按「缺记录 + 0 字节戳」一次性压制本机旧副本；同时该结果继续参与
本轮 `scanStates` 对账（由 `RecordSyncStateResolver` 判定最终图标状态）。

其余同名文件（`LocalRecordStore.swift`、`SidecarStore.swift`、
`RecordSyncCoreTests.swift`）由 git 自动合并，人工复核了两方语义均保留：

- `openRecordWhenRemoteMissing` 三态（`.absent` / `.alive` / `.tombstone` +
  ±2s 重建窗口）；
- `deleteRecord`：墓碑写成功才清 pending / baseline / 拉取指纹 / 本机暂存副本；
- `pullRecords`：指纹增量跳过也写 `.upToDate`、`pendingAppeared` → `.pending`、
  扫描状态一次性并入 `states` 并落盘 `SyncStateLedger`；
- `LibraryStore` 墓碑相关改动（本次未冲突）。

全仓库已确认无残留冲突标记，`git diff --check` 通过。

## 3. 构建

```bash
xcodebuild -project Bookself.xcodeproj -scheme Bookself -configuration Debug \
  -destination 'platform=iOS Simulator,id=338E8B41-4BDC-413F-AD40-1103763BDC6E' \
  -derivedDataPath /Users/leo/.hermes/cache/scratch/dd-ios-wave2 build
```

结果：`** BUILD SUCCEEDED **`。

## 4. 全量测试

```bash
xcodebuild test -project Bookself.xcodeproj -scheme Bookself \
  -destination 'platform=iOS Simulator,id=338E8B41-4BDC-413F-AD40-1103763BDC6E' \
  -derivedDataPath /Users/leo/.hermes/cache/scratch/dd-ios-wave2
```

结果：`** TEST SUCCEEDED **`

**总计：387 个用例执行，372 通过，15 跳过，0 失败（0 unexpected）。**

关键套件：

| 套件 | 结果 |
|---|---|
| `ShelfCollectionTests`（收藏夹删除/重命名） | 16/16 通过 |
| `RecordSyncCoreTests`（含墓碑 12 个新用例 + syncstate 7 个新用例） | 45/45 通过 |
| `RecordSyncStateResolverTests`（syncstate 状态判定） | 7/7 通过 |
| `RecordSyncPersistenceTests` | 4/4 通过 |
| `MergeConvergenceTests` | 通过 |

**失败列表：无。**

新增的 19 个用例逐一在测试日志中确认通过：

- 墓碑（12）：`testTombstoneSuppressesOlderPending`、
  `testTombstoneAllowsNewerPendingToRebuild`、
  `testTombstoneGracePeriodSuppressesClockSkewedContent`、
  `testTombstoneWindowBoundaryIsStillSuppressed`、
  `testMissingRecordFileIsNotTreatedAsTombstone`、
  `testTombstoneProbeFailureIsSuppressed`、
  `testOpenTombstonedBookDoesNotReturnOldPending`、
  `testOpenTombstonedBookAllowsRebuildOnlyAfterWindow`、
  `testOpenRecordWhenRemoteStateIsNotAConfirmedTombstone`、
  `testDeleteRecordWritesTombstoneAndClearsLocalCopies`、
  `testDeleteRecordFailureKeepsLocalCopies`、
  `testPullGateOnlyTreatsZeroByteStampAsTombstone`。
- syncstate（7）：`testUnchangedFingerprintConsistentRecordIsUpToDate`、
  `testLocalNewerThanServerIsPendingPush`、`testReadFailureIsErrorState`、
  `testNoRecordBookHidesIcon`、`testRemoteOnlyRecordIsUpToDate`、
  `testServerNewerRecordIsUpToDate`、
  `testSyncStateLedgerPersistsOnlyStableStates`。

**15 个跳过均为环境依赖的既有用例**（未删除、未新增跳过）：

- `CriticalFixRegressionTests` 7 个：需要 `/Volumes` 真实书库挂载；
- `LondonTitleColorRegressionTests` 6 个：需要真实书库；
- `IsolatedSMBTests` 1 个：需要 `BOOKSELF_LOOPBACK_SMB=1` 的 loopback SMB fixture；
- `RemoteCoverTests` 1 个：需要远程 zip 资源。

## 5. 残留风险

1. **墓碑后的一轮状态可能短暂显示「待重试」**：`pullRecords` 在进入串行链前
   快照 `baseline`；墓碑分支在链内清掉磁盘 baseline，但本轮对账仍用链外快照，
   因此「本机曾有 baseline、服务器记录被删除」的书可能显示一轮 `.pending` 图标，
   下一轮（≤30s 被动拉取或下次全量）读到 baseline 为空后恢复为隐藏。
   只是图标延迟，无复活删除记录的风险。
2. **墓碑识别依赖「服务器文件字节数为 0」的约定**：若未来删除实现改为非 0 字节
   标记，`RecordPullGate.isTombstone` 需同步更新；否则只会清指纹、不清 baseline
   （仍不会复活，但会保守显示 pending）。
3. **测试文件叠加**：三个分支的新用例都集中在 `BookselfTests/RecordSyncCoreTests.swift`，
   行号型断言与辅助函数由 git 自动合并；建议真机回归：A 设备删除记录 → B 设备
   打开/同步、收藏夹删除与重命名、全量同步后卡片图标。
4. **环境依赖用例未在本机执行**：15 个跳过用例需在挂载 `/Volumes` 书库和
   `BOOKSELF_LOOPBACK_SMB=1` 的环境补跑，发布前不可省略。
5. 未 push；`integration/ios-latest` 未做任何改动（仍在 `4bbafcb`）。

测试日志：`/Users/leo/.hermes/cache/scratch/xcodebuild-test-wave2.log`
xcresult：`/Users/leo/.hermes/cache/scratch/dd-ios-wave2/Logs/Test/Test-Bookself-2026.12.11_12-54-56-+0800.xcresult`
