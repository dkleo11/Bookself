# iOS WS-E 修复报告（fix/ios-audit-e）

- 仓库：`/Users/leo/Desktop/.bookself-wt/ios-audit-e`（worktree，分支 `fix/ios-audit-e`，基线 `713f386`）
- 审计报告：`/Users/leo/Desktop/Bookself_Audit_Report.md`
- 模拟器：`iPhone 17 Pro Max` / `B1EA2831-8FE1-43C1-B9D7-EADA4A0B9E77`（仅此一台）
- derivedDataPath：`/Users/leo/.hermes/cache/scratch/dd-ios-ws-e`
- 编译：`xcodebuild ... -destination 'generic/platform=iOS Simulator' ... build-for-testing CODE_SIGNING_ALLOWED=NO`
- 测试：`-only-testing:BookselfTests/<类名>`，逐条核对 `Executed N tests (N>0)`

---

## IOS-P0-04 阅读计划同步元数据与书籍元数据混放（pending/reading-plan.json 被当成书）

**改动**

- `Bookself/Services/LocalRecordStore.swift`
  - `FileSyncMetaStore.planURL(_:)`（约 L797-805）：路径从 `<server>/base/reading-plan.json`、`<server>/pending/reading-plan.json` 改为 `<server>/plan/base.json`、`<server>/plan/pending.json`（新增 `readingPlanDirectoryName = "plan"`）。
  - 新增 `FileSyncMetaStore.migrateLegacyReadingPlanFiles(in:)`（约 L757-792）：旧文件搬到 `plan/` 并删除遗留；新文件已存在则只删旧文件（旧快照不得回灌）；`moveItem` 失败退化为「复制 + 删」；全失败则保留原文件下轮重试。
  - 新增 `migrateLegacyReadingPlanFilesIfNeeded()` + `didMigrateReadingPlanFiles`（L757、L760）：进程内首次读/写计划元数据时自动迁移，老用户升级即生效。
  - `writeReadingPlanBaseline` 改为 `@discardableResult -> Bool`（P1-11 的前置改动，同一处）。
- `Bookself/Services/ReaderSyncCoordinator.swift`
  - `scanPending(identity:)`（约 L669-687）：列举前先 `FileSyncMetaStore.migrateLegacyReadingPlanFiles(in:)`；列举与过滤拆成可测的 `nonisolated static pendingFileNames(in:)` / `bookKeys(fromPendingNames:)`，`nonBookPendingKeys = ["reading-plan"]` 防御性排除计划键。
- `BookselfTests/PlanMetaStoreMigrationTests.swift`（新增，8 个用例，临时目录隔离，绝不碰宿主 App 容器）
- `Bookself.xcodeproj/project.pbxproj`：仅 4 行（`C1F1100300000000000000C1` / `C1F1100200000000000000C1`，PBXBuildFile / PBXFileReference / group children / Sources）

**变异证据（回退即红）**

把 `planURL` 改回 `<kind>/reading-plan.json`、`migrateLegacyReadingPlanFiles` 改成 `if true { return }`、`bookKeys` 去掉 `nonBookPendingKeys` 过滤后：

```
PlanMetaStoreMigrationTests.swift:183: error: ... testPlanPendingDoesNotCountAsBookOrRemainingPending :
  XCTAssertEqual failed: ("1") is not equal to ("0") - 存在计划待重试时 recordsRemainingPending 必须为 0
PlanMetaStoreMigrationTests.swift:184: error: ... XCTAssertFalse failed - 报告不该出现「仍待重试」，
  实际：阅读计划未同步；首页记录未同步；仍待重试 1 本
PlanMetaStoreMigrationTests.swift:166: error: ... testPendingScanIgnoresReadingPlanKey :
  XCTAssertEqual failed: ("["reading-plan", "a1b2c3"]") is not equal to ("["a1b2c3"]")
PlanMetaStoreMigrationTests.swift:109/110: error: ... 遗留 base/reading-plan.json / pending/reading-plan.json 必须删掉
     Executed 8 tests, with 19 failures (0 unexpected) in 0.484 (0.487) seconds
** TEST FAILED **
```

恢复修复后：

```
     Executed 8 tests, with 0 failures (0 unexpected) in 0.020 (0.023) seconds
** TEST SUCCEEDED **
```

**未测项**：真实 SMB 卷上的迁移（跨卷 moveItem 失败分支只在单元层面用不可写路径覆盖，未接 NAS 实测）；`LibraryStore` 侧对 `pending/` 的读取（WS-D 文件，见下）。

**留给主代理的契约项**

- WS-D `Models/LibraryStore.swift:1037-1045` 也在直接列举 `pending/*.json`。本线已保证新布局不再往 `pending/` 写计划文件，且升级时会把遗留文件搬走；但若 WS-D 那段有独立过滤逻辑，建议同样排除 `reading-plan`（双保险）。
- 计划元数据路径变更后，旧版本 App 读不到新位置的计划基线（单向兼容：新读旧，旧不读新）。跨设备混跑旧版本时计划基线会重建一次，不影响记录本身。

---
