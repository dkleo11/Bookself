# Bookself iOS 三分支合并预演报告

生成时间：2026-12-11（CST）
基线：`main` @ `6e13ede`（工作区干净，无未提交改动）
预演方式：临时目录 clone（`/Users/leo/.hermes/cache/scratch/bookself-merge-preview`）+ `git merge-tree --write-tree` + clone 内真实 merge。
主工作区未执行 checkout / merge / reset，未创建或删除任何分支。

## 1. 结论

- **文本合并：全部干净**。六个两两组合与三种顺序的三步合并均无冲突，最终 tree 完全一致：
  `c78bfb7550458460cf4fbbc502d82346486777f0`。
- 三个分支互不改同一文件，**无同文件 hunk 重叠**；合并后的插入/删除量与三份 diff 之和完全相等（+800 / −153）。
- **编译：通过**。合并树执行 `build-for-testing` 得到 `** TEST BUILD SUCCEEDED **`，0 error、36 warning。
- **单测：93 条执行，4 条失败**，全部集中在字体分支新增的
  `ReaderFontLibraryTests.testSongtiAndYuantiRemainSelectableBuiltIns`，原因是 iOS 模拟器字体集没有 Songti SC / Yuanti SC，
  与本合并无因果关系（详见第 7 节）。
- 唯一白名单外提交：`fix/ios-server-progress` 附带新增
  `docs/AGENT-IOS-SERVER-PROGRESS-REPORT.md`（146 行）。无 `xcodeproj` / `Package.resolved` / `Info.plist` 变更。

## 2. 分支与改动范围

三个分支均只有 1 个提交，父提交都是 `6e13ede`（即当前 main），merge base 无歧义。

| 分支 | 提交 | 文件 | hunks | 原文件坐标范围（`git diff -U0` 的 `-旧起点,旧长度`） |
| --- | --- | --- | --- | --- |
| `fix/ios-scrub-progress` | `e89322a` | `Bookself/Features/Reader/ReaderPageLogic.swift` | 2 | `-304,0`, `-316,0` |
| | | `Bookself/Features/Reader/ReaderView.swift` | 6 | `-2318,1`, `-2361,0`, `-2465,4`, `-2566,1`, `-2583,2`, `-2587,1` |
| | | `BookselfTests/ReaderPageLogicTests.swift` | 1 | `-405,0` |
| `fix/ios-fonts` | `bd7ff90` | `Bookself/Features/Reader/ReaderCustomThemeView.swift` | 6 | `-76,1`, `-80,1`, `-181,0`, `-211,0`, `-462,1`, `-466,1` |
| | | `Bookself/Features/Settings/SettingsView.swift` | 3 | `-943,1`, `-1211,2`, `-1214,3` |
| | | `Bookself/Services/ReaderFontCatalog.swift` | 13 | `-6,2`, `-9,3`, `-20,2`, `-38,0`, `-63,2`, `-66,2`, `-72,3`, `-78,0`, `-91,0`, `-146,11`, `-188,0`, `-193,1`, `-198,2` |
| | | `Bookself/Services/ReaderFontFace.swift` | 3 | `-6,1`, `-32,1`, `-116,2` |
| | | `Bookself/Services/ReaderFontLibrary.swift` | 10 | `-167,1`, `-175,1`, `-180,2`, `-184,1`, `-204,0`, `-208,1`, `-233,1`, `-288,1`, `-412,0`, `-598,1` |
| | | `BookselfTests/ReaderFontLibraryTests.swift` | 16 | `-6,1`, `-9,3`, `-26,1`, `-47,1`, `-66,1`, `-68,12`, `-80,0`, `-83,5`, `-88,0`, `-93,7`, `-101,5`, `-110,1`, `-112,1`, `-118,1`, `-120,1`, `-232,1` |
| `fix/ios-server-progress` | `d0a2d8a` | `Bookself/Services/ReaderSyncCoordinator.swift` | 14 | `-605,1`, `-608,1`, `-616,1`, `-623,1`, `-629,26`, `-664,0`, `-670,0`, `-676,1`, `-745,5`, `-751,1`, `-752,0`, `-827,1`, `-1300,0`, `-1302,13` |
| | | `Bookself/Services/SidecarStore.swift` | 2 | `-1007,0`, `-1842,0` |
| | | `BookselfTests/RecordSyncCoreTests.swift` | 1 | `-480,0` |
| | | `docs/AGENT-IOS-SERVER-PROGRESS-REPORT.md`（新增） | 1 | `-0,0` |

**同文件重叠：无。** 13 个文件均为单一分支修改；三个测试文件虽同属 `BookselfTests` target，但追加的测试方法都在各自既有 `XCTestCase` 类内，无顶层符号/helper 重名。

## 3. 预演命令与结果（临时 clone 内）

### 3.1 两两 merge-tree（只读查询，不产生工作区变更）

```bash
git merge-tree --write-tree main origin/fix/ios-scrub-progress
git merge-tree --write-tree main origin/fix/ios-fonts
git merge-tree --write-tree main origin/fix/ios-server-progress
git merge-tree --write-tree origin/fix/ios-scrub-progress origin/fix/ios-fonts
git merge-tree --write-tree origin/fix/ios-scrub-progress origin/fix/ios-server-progress
git merge-tree --write-tree origin/fix/ios-fonts origin/fix/ios-server-progress
```

| 组合 | 结果 | 结果 tree |
| --- | --- | --- |
| main + scrub | CLEAN（rc=0，无冲突输出） | `bb3eb0a3679deecd96952be468d280d8e7048166` |
| main + fonts | CLEAN | `8cdfc97dcaeb3c8935b4476ad79a1af6ad3bb552` |
| main + server | CLEAN | `c241fb6f970859a047e79b485e953ed4d893c1fe` |
| scrub + fonts | CLEAN | `e27e5d88109a5bffe26b45f1cba2de4a3dc0dfac` |
| scrub + server | CLEAN | `936e9306420788d2c393a146a260e94aada8b9e7` |
| fonts + server | CLEAN | `50ffe389b91dc40d0d01b726b013e50f86b1f500` |

### 3.2 顺序真实 merge（在 clone 内 `--no-ff` 提交，不碰主仓库）

```bash
git checkout -B rehearsal-A main
git merge --no-ff -m "merge-preview: fix/ios-fonts"          fix/ios-fonts
git merge --no-ff -m "merge-preview: fix/ios-scrub-progress" fix/ios-scrub-progress
git merge --no-ff -m "merge-preview: fix/ios-server-progress" fix/ios-server-progress
# B / C 用相同方式更换顺序
```

| 顺序 | 第 1 步 | 第 2 步 | 第 3 步 | 最终 tree |
| --- | --- | --- | --- | --- |
| A：fonts → scrub → server | CLEAN | CLEAN | CLEAN | `c78bfb7…` |
| B：scrub → fonts → server | CLEAN | CLEAN | CLEAN | `c78bfb7…` |
| C：server → fonts → scrub | CLEAN | CLEAN | CLEAN | `c78bfb7…` |

三种顺序最终 tree 哈希完全相同，说明本组分支可交换、合并顺序不影响代码结果；顺序只影响回滚粒度与验收定位。

## 4. 冲突清单

**无冲突。** 没有冲突文件，也没有需要手工解决的冲突段落。

原因：三个分支都基于同一 main 提交，且改动文件集合两两不相交（`git diff 6e13ede..<branch> --name-only` 交集为空）。合并后 diff 与三份分支 diff 的增删行数精确相加（800 / 153），无覆盖或丢失。

## 5. 语义与交叉风险点（需人工确认）

按合并后真实调用关系列出，均**不是**文本冲突，编译已通过：

1. **ReaderView 的字体回退提示门控（fonts ↔ scrub）**
   `ReaderView.swift:625-630` 用 `ReaderFontCatalog.option(id:)?.supportsImport == true || ReaderFontCatalog.isImportedFontId(customFontRaw)` 决定是否调用 `ReaderFontLibrary.resolve` 并弹回退提示。fonts 分支下线 `tsangerJinKai04` 后，旧存值 `tsangerJinKai04` 既不命中目录也不再是 `imported:` 前缀，该门控为 false —— 渲染仍由 `BookPaginator` 的 `resolve`（走 `retiredTokens` 迁移）兜底，但阅读页的“字体不可用”提示不会再弹。scrub 对 ReaderView 的 hunk 在 2315–2601，与 625 行不重叠，但仍需确认该 UX 是否可接受；否则门控应把 `retiredTokens(for:) != nil` 纳入。

2. **字体迁移时机（fonts ↔ ReaderView）**
   `normalizeSelection` 只在 `SettingsView` / `ReaderCustomThemeView` 的 `onAppear` 执行；`ReaderView` 直接读原始 `@AppStorage` 值。老用户升级后若先打开书、后进设置，阅读页靠 `ReaderFontLibrary.resolve` 的 retired-slot 分支正确取字，但菜单选中态要等设置页出现才归一。属于可接受的延迟迁移，建议真机升级路径手测：旧值 `tsangerJinKai04` + 本机已有导入文件 → 打开书 → 进设置看选中项。

3. **进度条拖动保存链路（scrub ↔ server）**
   scrub 的 `handleScrubEnded` 最终走 `ReaderView.swift:1733` 的 `enqueueReaderSave(book:mutate:)`；server 分支给该函数新增默认参数 `base: BookRecord? = nil`，旧调用点编译与行为保持。server 还重写了内部 `enqueueSerialized`（同步登记链尾），修复退出保存与手动同步的竞态；两条改动在语义上互补，但建议手测“拖动进度条 → 立即退出 → 马上点手动同步”，确认新页号被推上服务器。

4. **打开书服务器进度权威（server ↔ scrub 的观看结果）**
   `ReaderView.swift:1192` 调 `loadReadingRecord`，server 分支把“服务器有记录”时的 page/progress/locator 改为服务器权威。合并后，用户拖到新页但尚未同步成功就杀掉 App，重开书会回服务器旧页（这是该分支的明确产品行为）。需产品确认：拖动的本机进度是否应在此场景保留；若不应，现有实现即可。

5. **`performReaderSave` 签名扩展的调用点**
   `RecordSyncCoreTests.swift:349/378/409` 仍用旧签名调用（不传 `base`）；server 分支给 `base` 设了默认值，`build-for-testing` 已验证无歧义、无编译错误。`migratedOnLoad` 改为 `enqueueReaderSave(book:base:record)` 是本分支内闭环，无跨分支调用者。

6. **新增符号命名交叉检查**
   - scrub：`ReaderPageLogic.scrubCoordinateSpaceName`、`scrubFraction(locationX:trackMinX:trackWidth:)`
   - fonts：`ReaderFontCatalog.retiredTokens(for:)`、`ReaderFontLibrary.normalizeSelection(_:)`、`importedOption(...,index:total:)`（默认参数，旧调用兼容）
   - server：`SidecarStore.openingRecord(local:remote:)`、`BookRecordSyncPlanner.manualSyncLocal(pending:baseline:remote:)`、`ReaderSyncCoordinator.enqueueSerialized`
   
   三组符号分属不同类型/文件，无重名；`SidecarStore.withScalars` 是 main 已有函数，server 只是复用。`ReaderFontCatalog.cangerJinkai04Id` 常量被保留（迁移用），相关旧引用不会编译失败。

7. **测试 target 与工程文件**
   三分支均未新增源文件到 target，所有新增测试都在既有文件内；`Bookself.xcodeproj/project.pbxproj`、`Package.resolved`、`Info.plist` 均未改动。合并后 `build-for-testing` 成功，说明 target membership 无需人工调整。

## 6. 白名单与意外提交审计

| 分支 | 声明白名单 | 实际改动 | 结论 |
| --- | --- | --- | --- |
| `fix/ios-scrub-progress` | ReaderView.swift、ReaderPageLogic.swift、ReaderPageLogicTests.swift | 完全一致（3 文件） | 通过 |
| `fix/ios-fonts` | ReaderFontCatalog.swift、ReaderFontLibrary.swift、ReaderFontFace.swift、SettingsView.swift、ReaderCustomThemeView.swift、ReaderFontLibraryTests.swift | 完全一致（6 文件） | 通过 |
| `fix/ios-server-progress` | ReaderSyncCoordinator.swift、SidecarStore.swift、RecordSyncCoreTests.swift | 上述 3 文件 + `docs/AGENT-IOS-SERVER-PROGRESS-REPORT.md`（新增 146 行） | **多出 docs 报告**，需决定保留或剔除 |

其他检查：
- 每分支仅 1 个提交，无 merge commit、无空提交。
- 无 `xcodeproj` / `Package.resolved` / `Info.plist` / 资源文件 / 截图 / 构建产物提交。
- 唯一额外文件是上述 docs 报告；它不影响编译，但若合并策略要求“只合代码”，应在合并前从该分支剔除或合并后单独处理。

## 7. 最终验收命令与实测结果

### 7.1 构建（已在临时 clone 的合并树上执行）

```bash
xcodebuild -project Bookself.xcodeproj -scheme Bookself -configuration Debug \
  -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath /tmp/dd-ios-merge build-for-testing CODE_SIGNING_ALLOWED=NO
```

实测：`** TEST BUILD SUCCEEDED **`，exit=0，0 error，36 warning（未逐条归因，构建日志在临时 clone 的 `build-merged.log`）。

### 7.2 单测（已在合并树上执行）

```bash
xcodebuild -project Bookself.xcodeproj -scheme Bookself -configuration Debug \
  -destination 'platform=iOS Simulator,id=<可用模拟器 UDID>' \
  -derivedDataPath /tmp/dd-ios-merge test-without-building CODE_SIGNING_ALLOWED=NO \
  -only-testing:BookselfTests/ReaderPageLogicTests \
  -only-testing:BookselfTests/ReaderFontLibraryTests \
  -only-testing:BookselfTests/RecordSyncCoreTests
```

实测（iPhone 17 Pro 模拟器，UDID `338E8B41-4BDC-413F-AD40-1103763BDC6E`）：

- `ReaderPageLogicTests`：55 条，0 失败。
- `RecordSyncCoreTests`：23 条，0 失败。
- `ReaderFontLibraryTests`：15 条，4 失败，全部来自同一条用例
  `testSongtiAndYuantiRemainSelectableBuiltIns`：
  - `XCTAssertFalse failed - 本机应有 Songti SC … source: systemDefault`
  - `XCTAssertEqual failed: ("systemDefault") is not equal to ("systemFamily")`
  - `XCTAssertFalse failed - 本机应有 Yuanti SC … source: systemDefault`
  - 同上的 `systemDefault != systemFamily`
- 总计 93 条，4 失败。

**归因**：该用例是 fonts 分支新增，断言模拟器上存在 Songti SC / Yuanti SC；当前 iOS 模拟器字体集不含这两款中文字体，解析按设计回退 `.systemDefault`。与三支合并无因果关系（合并前 fonts 分支单独跑同样会失败）。验收建议二选一：
1. 在带中文字体的真机跑该用例；或
2. 将用例改为按字体可用性 `XCTSkip`，模拟器 CI 只跑 `ReaderPageLogicTests` + `RecordSyncCoreTests`（本次均 0 失败）。

## 8. 推荐合并顺序

**推荐：scrub → fonts → server**（按风险/体量递增，且让行为改动最大的同步分支最后接受整体验收）。

```bash
# 建议在正式合并时执行（本次预演未执行）
cd /Users/leo/Desktop/Bookself
git switch main
git merge --no-ff --no-edit fix/ios-scrub-progress
git merge --no-ff --no-edit fix/ios-fonts
git merge --no-ff --no-edit fix/ios-server-progress
```

理由：
- scrub 最小（3 文件、+92/−9），只动阅读器页脚手势与测试，先落便于定位回归。
- fonts 居中（6 文件、+283/−93），服务层 API + 两个设置界面同分支闭环，第二步落。
- server 最大且改同步语义（+425/−51 含 docs），最后落，使最终 build/test 覆盖它与前两者的交互；若出问题，回滚只影响最后一个 merge commit。
- 由于三种顺序最终 tree 完全相同，若团队更习惯“服务层先、UI 后”，fonts → scrub → server 也可，结果一致。

## 9. 备注

- 本报告写在主工作区 `docs/MERGE-PREVIEW-IOS.md`，为**未跟踪新文件，未 commit**；未修改任何 tracked 文件。
- 预演 clone 与日志：`/Users/leo/.hermes/cache/scratch/bookself-merge-preview/`
  （`build-merged.log`、`test-merged.log`、三份 `diff-*.patch`、`rehearsal-A/B/C` 分支）。
