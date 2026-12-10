# iOS 1.1.0 发布前最终验收（全量构建 + 全量测试 + 报告一致性审查）

- 日期：2026-12-10 22:30–22:40 CST
- 工作区：`/Users/leo/Desktop/Bookself`（`main`，未 commit，含全部近期改动：Pencil 高亮/P1/P2、官方玻璃改造与返回栈、机械 alt、首页/同步 P2、同步 P1/P1B）
- 环境：macOS 15.7.5 / Xcode 26.3 (17C529) / 模拟器 `iPhone 17 Pro` iOS 26.3（UDID `338E8B41-4BDC-413F-AD40-1103763BDC6E`，复用已 boot 设备，未 boot / shutdown / kill）
- 约束遵守：未改任何源码/测试/工程文件；未 git commit；未动模拟器状态；唯一写入本文件。构建产物写 `/tmp/DDFinalIOS`，不进入仓库。
- 结论（先行）：**代码层面通过**——全量构建成功、全量 306 项测试 0 失败、抽样核对报告宣称的修复点全部在代码里真实落地。**发布层面有条件**——工程版本号仍是 `1.0.2 (3)`，要以 1.1.0 发布必须先 bump（属配置改动，不在本次允许范围内）。

## 1. 构建

```bash
xcodebuild -project Bookself.xcodeproj -scheme Bookself \
  -derivedDataPath /tmp/DDFinalIOS \
  -destination 'id=338E8B41-4BDC-413F-AD40-1103763BDC6E' build
```

| 项 | 结果 |
|---|---|
| 结果 | **`** BUILD SUCCEEDED **`**，退出码 0 |
| 日志 | `/tmp/DDFinalIOS_build.log`（1184 行，0 个 `error:`） |
| 新文件纳入 target | `ApplePencilInput.swift` / `PencilStrokeClassifier.swift` / `PencilTextHitTester.swift` / `PencilPreviewInvalidation.swift` / `IOSHomeP2Tests.swift` / `PencilP1RegressionTests.swift` 均参与编译（测试类实际跑到） |
| 产物版本 | `/tmp/DDFinalIOS/.../Bookself.app` `CFBundleShortVersionString=1.0.2`，`CFBundleVersion=3` ← 见 §5-1 |

第 4 条要求（`ReaderView.swift` / `SelectableReaderText.swift` / `ReaderSyncCoordinator.swift` 无语法/引用断裂）由本次全量构建直接证明：三个文件都是 target 成员且编译通过；`ReaderSyncCoordinator` 里 `PassiveLoopState` / `ReadingPlanGoalGuard` / `FullSyncReport` 等新增符号引用也全部解析成功（此前 `REVIEW-IOS-GLASS-FINAL.md` §5.1 记录的 21:00 构建失败是并发编辑的中间态，现在不存在）。

## 2. 全量测试

```bash
xcodebuild -project Bookself.xcodeproj -scheme Bookself \
  -derivedDataPath /tmp/DDFinalIOS \
  -destination 'id=338E8B41-4BDC-413F-AD40-1103763BDC6E' \
  -parallel-testing-enabled NO test
```

| 项 | 结果 |
|---|---|
| 汇总 | **Executed 306 tests, with 2 tests skipped and 0 failures (0 unexpected)**，`** TEST SUCCEEDED **`，退出码 0 |
| 耗时 | 66.8s（单次连续跑完） |
| 崩溃/重启 | **无**。本轮没有出现 `Test crashed with signal kill` / `Restarting after unexpected exit`，因此**不需要**单独复跑任何重度渲染用例 |
| 跳过 2 条 | `IsolatedSMBTests.testReadingTimeAndProgressOverLoopbackSMB`（需 `BOOKSELF_LOOPBACK_SMB=1` 环境变量）；`RemoteCoverTests.testRemoteZipReaderMatchesLocalExtraction`（需远端样本）。均为环境门控，非失败 |
| 日志 | `/tmp/DDFinalIOS_test.log` |

### 2.1 分套件实跑数字（供与各代理报告对表）

| 套件 | 执行 | 失败 | 耗时 |
|---|---|---|---|
| CriticalFixRegressionTests（含机械 alt、伦敦标题装饰链接） | 37 | 0 | 28.5s |
| LondonTitleColorRegressionTests | 6 | 0 | 27.1s |
| FootnoteIconRenderTests | 12 | 0 | 9.2s |
| CoverExtractorTests | 21 | 0 | 0.25s |
| IOSHomeP2Tests | 15 | 0 | 0.81s |
| PencilP1RegressionTests | 12 | 0 | 0.07s |
| ReaderPageLogicTests（含 8 条返回栈/locator 用例） | 51 | 0 | 0.12s |
| ReadingTimeTests（含同步 P1/P1B 7+3 条） | 28 | 0 | 0.05s |
| ReaderContentsTabTests | 11 | 0 | 0.01s |
| RecordSyncCoreTests | 17 | 0 | 0.07s |
| HomeIndexSyncTests / HomeShelfSectionsTests / MergeConvergenceTests | 11 / 14 / 9 | 0 | — |
| AtomicWritePolicyTests / FolderRouteTests / RecordSyncPersistenceTests / RemoteCoverTests / ShelfCollectionTests / ReaderFontLibraryTests / UpdateCheckerTests | 6 / 7 / 4 / 2(1 skip) / 8 / 12 / 22 | 0 | — |

### 2.2 纯逻辑回归（不需要模拟器）

`sh ReaderLogicVerify/run_pencil.sh` → **`Pencil checks: 49, failures: 0`**（产物只写 `/tmp/bookself-pencil-logic-runner`，不落仓库）。与 `AGENT-PENCIL-P2-REPORT.md` 声明的 49 条一致。

## 3. 报告宣称 → 当前代码逐条核对

抽样规则：每条都必须在当前源码里找到对应实现（不是只读报告），能取行号就记行号。

| # | 报告宣称 | 核对结果 | 证据 |
|---|---|---|---|
| 1 | 全仓库无自建/仿玻璃，material 只出现在 4 个官方封装内 | **成立** | `grep -rnE "glassEffect\|\.regularMaterial\|\.ultraThinMaterial" Bookself` 仅 ReaderView.swift:3068/3070/3081/3083/3097/3099/3116/3120（`OfficialGlassCircle` / `OfficialGlassCapsule` / `OfficialGlassPanel` / `ReaderMenuGlass`）+ 2 处注释；`.blur(` / `UIBlurEffect` / `UIVisualEffectView` 全仓库 **0 命中** |
| 2 | 自建白色描边 + 仿玻璃阴影已从玻璃面删除 | **成立** | ReaderView.swift 只剩 1 处 `.shadow(`（:2034，翻页卡片，非玻璃）；`strokeBorder` 3 处均为内容选择边框（:2050 卡片抬升边、:3405 主题 swatch、SelectableReaderText:621 颜色点）；`menuCard`(:577)、`footnotePopupView`(:1152)、`ReaderCustomThemeView`(:179)、toast/胶囊 均只挂 `OfficialGlassPanel` / `OfficialGlassCapsule` 单层 modifier |
| 3 | 目录四分段 = 系统 `Picker(.segmented)`，数量含 0，无障碍文案已挂回控件 | **成立** | ReaderView.swift:787-795 `Picker` + `.pickerStyle(.segmented)`；`segmentTitle(count:)` = `"\(title) \(max(count,0))"`(:96-98)；`.accessibilityLabel(tab.accessibilityLabel(count:))` 已挂到每个 `Text`(:792)——即 `REVIEW-IOS-OFFICIAL-GLASS` 的 P2-1「死代码」已修复 |
| 4 | 返回钮只在页脚左下，顶部 chrome 无返回钮 | **成立** | 全文件 `arrow.uturn.backward` **仅 1 处**：ReaderView.swift:2369（`footerButtons` 左槽） |
| 5 | 返回栈存跨排版 locator，最近来路优先，三来源共用一栈 | **成立** | `JumpBackEntry{pageIndex, locator, source}`(ReaderPageLogic.swift:232)；`push` 由 4 处调用全部传 `pageLocator(...)`：link 两处(:1090,:1628)、rapidTurn(:2542)、scrub(:2603)；`mostRecent = entries.last`(:261)，页脚只渲染它(:2368)；`jumpBack()` 循环弹栈、解析回当前页的条目丢弃(:1646-1666) |
| 6 | 混合态来路遮蔽（旧 P1-2）已消除 | **成立** | `jumpBackStack` / `jumpBackAnchor` 两个符号在全文件 **0 命中**；只有 `jumpBackHistory`(:231)。`resolveJumpBackPage` 优先 locator、失败才回退旧页号并夹取(:284-310) |
| 7 | Pencil 不向正文插入任何字符 | **成立** | `handlePencilHighlight`(:730-753) 只做 `highlights.append(BookHighlight(...))` + `saveHighlights()`；`SelectableReaderText` 全文 `replaceCharacters` 只有 2 处（:179 图片占位、:194 图标占位，均在构建 attributed string 阶段，与 Pencil 无关）；预览走 `pencilPreviewRects` + `draw(_:)`，改文字层为 0 |
| 8 | Pencil 预览脏区按行 diff，不再整页 `setNeedsDisplay` | **成立** | `updatePencilPreview`(:1062-1075) 调 `PencilPreviewInvalidation.dirtyRects(from:to:)`，逐 rect 失效并 `insetBy(-2,-2)`；`draw(_:)` 只画与 dirty rect 相交的预览矩形(:1091-1095)。`run_pencil.sh` 的 section 15 用例覆盖「3→4 行只脏第 4 行」 |
| 9 | 排版变化先取消在途笔迹 | **成立** | `coordinator.cancelStroke(pageChanged ? .pageChanged : .layoutChanged)` 在赋值 `attributedText` **之前**(:1225)；另有 `.contentsOpened`(:1258)、`.viewTornDown`(:1725) |
| 10 | 只接收 Pencil 触控，不抢手指手势 | **成立** | `allowedTouchTypes = [.pencil]`(ApplePencilInput.swift:63)；delegate `shouldReceive: touch.type == .pencil`(:426-427)；`touchesBegan/…` 内再校验 `$0.type == .pencil`(:114,:125,:211) |
| 11 | 分类阈值与报告表格一致（8/12/8/240pt、圈/勾几何） | **成立** | `PencilStrokeClassifier.Configuration`(:149-184)：`confirmPathLength 8`、`minPathLength 12`、`minHorizontalTravel 8`、`maxPointJump 240`、`scribbleMinPathLineHeights 2.4`、`scribbleMinVerticalSpanLineHeights 1.15`、`scribbleMaxClosureRatio 0.35`、`scribbleMinCircularity 0.72`、loop `0.9/0.75`、check `1.25/2.6/0.38` |
| 12 | 跨行 gap 按行判断，短行不被吞 | **成立** | `hitTest` 合并段携带 `lastLine`，`sameLine` 与非同行分岔（PencilTextHitTester.swift:225-240 起）；跨行只认空白/换行 |
| 13 | 软连字符 U+00AD 白名单、可见 `-` 仍拒绝 | **成立** | `isBridgeWhitespace`(:108-116) 含 `0xAD`，不含 `-`(0x2D)/U+2010 |
| 14 | 平均行高跳过图片行（P2-9） | **成立** | `averageLineHeight`(:57-65) 先过滤含 `isPlaceholder` 的行，再取 `lineHeight>1` 平均，空则 24 |
| 15 | TextKit 桥只叠加 `textContainerInset`（修掉重复加 padding） | **成立** | `PencilTextHitTester` :430-434 `origin = CGPoint(x: inset.left, y: inset.top)`，注释说明 `boundingRect`/`usedRect` 已是 container 坐标 |
| 16 | 机械 alt：整串只有一个标签/编号才判机械，编号后有自然语言保留 | **成立** | `isMechanicalImageAlt`(:900-917)：先剥末尾中英文标点，正则 `^label(?:[\s_\-.]*number)?(?:.ext)?$` 整串锚定；`label` 覆盖 img/image/picture/pic/photo/photograph/illustration/figure/fig/dsc/scan/图片/插图/图；`number` 支持 `1-2`/`1.2`/`1a`/中文数字 |
| 17 | 机械 alt 不误杀 `图1：孙中山像` / `Figure 1. A portrait…` / `img53 孙中山像` | **成立（反例手验）** | 上述三串在 `$` 锚定下均有多余尾串 → 不命中；`图1：` / `Figure 1.` / `图片 7` / `Image00052.jpg` / `IMG-9.png` 命中。真实书用例 `testLondonBookImagesDoNotGetMechanicalCaptions`（CriticalFixRegressionTests，本轮 37/37 通过，未 skip）覆盖 `img53`…`img61` |
| 18 | 同步 P1：记录拉取只比服务器文件指纹，不再跨时钟 | **成立** | `RecordPullGate.needsPull`(SidecarStore.swift:497-503) 只比 `RemoteFileStamp.differs`；`pullRecords`(ReaderSyncCoordinator.swift:1133-1215) 已无 `addingTimeInterval`、无 `remote.updatedAt < baseline` 判断（只剩注释说明为何删除） |
| 19 | 同步 P1：**不回推**——拉取只读服务器、只写本地 | **成立** | `pullRecords` 全函数只有 `recordStamps()` / `loadRecord()` 两个服务器调用；写操作全是 `library.beginBatchUpdate` / `RecordSyncUI.apply` / `meta.writeBaseline` / `meta.writeServerStamp`（全本地）。无 `saveRecord` / `upload` / `push` 调用 |
| 20 | 同步 P1：基线在 apply 成功后才推进 | **成立** | `guard RecordSyncUI.apply(...) else { continue }` → 收集 `AppliedPull` → 循环结束先 `library.endBatchUpdate()` 落盘 → 再逐本 `writeBaseline` + `writeServerStamp`(:1187-1205)，顺序注释亦写明「落盘前被杀会因指纹相同跳过」 |
| 21 | 同步 P1B：锁拿不到就抛错保留 pending，绝不无锁写 | **成立** | `ReadingPlanLockPolicy.waitSeconds = 15`(:692)；`acquireReadingPlanLock` 超时 `throw ReadingPlanLockTimeoutError`(:1468)，注释明写「绝不无锁写」(:1284-1286)；`saveReadingPlanSerialized` → `performReadingPlanWrite` 全链传递 |
| 22 | 同步 P1B：陈旧锁用单调时钟观察，不与 NAS mtime 比 | **成立** | `isStale(owner:localDeviceID:localProcessID:activeTokens:observedSeconds:)`(:705-726)：同 PID 活跃 token 永不陈旧、同设备其他 PID 120s、其他设备/无元数据 300s；`observedLockSeconds` 用 `ProcessInfo.systemUptime`(:1538) |
| 23 | 同步 P1B：坏主文件自愈（不再永久 `CorruptSidecarError`） | **成立** | `archiveCorruptReadingPlan`(:1248) 归档坏字节并返回 `.missing`(:1217)；`ReadingPlanBackupPolicy.decide`(:587) 决定 `.bak` 内容；`.bak` 与主文件都走 `client.writeReplacing`(:1404,:1408,:1416,:1420) |
| 24 | SMB temp+rename 优先，rename 被拒才直接覆盖（不先删目标） | **成立** | `writeReplacing`(SMBClient.swift:504-527)：写 `.tmp-<uuid>` → `moveWithRetry` → catch 才 `write(target)` |
| 25 | 全量同步「完成」文案只在全成功时出现 | **成立** | `FullSyncReport.succeeded`(ReaderSyncCoordinator.swift:75-79) 含 `recordsRemainingPending==0 && recordConflicts==0`；`isBusy`(:82)；`failureSummary`(:88-102) 逐条列；SettingsView.swift:480-491 三态分支（正在同步 / 完成 / 未完成+标红） |
| 26 | 首页 P2-3 发布乱序守卫 / P2-5 批量落盘 / P2-7 被动循环状态机 | **成立** | `PublishSequenceGuard`(LibraryStore.swift:218)、`beginBatchUpdate/endBatchUpdate`(:506)、`PassiveLoopState`(ReaderSyncCoordinator.swift:177) + `ReadingPlanGoalGuard`(:133) 均存在且被生产路径引用（:263,:388,:1152） |
| 27 | 封面降载：网格 384 / 列表行 192，详情页不降 | **成立** | LibraryView.swift:724 `maxPixel: 384`、:813 `192`、SearchView.swift:254 `192` |

**抽样结论：27/27 条宣称在代码里成立，未发现「报告说改了、代码没改」的条目。**

## 4. 报告与实际不一致处

### 4.1 P1 级（影响发布判断 / 结论口径）

1. **版本号未升级（任何报告都没提）**——`project.yml:15-16` 与 `Bookself.xcodeproj/project.pbxproj:679/781` 仍是 `MARKETING_VERSION = 1.0.2` / `CURRENT_PROJECT_VERSION = 3`；本轮构建产物 `Info.plist` 实测 `1.0.2 (3)`。当前工作区做出来的包**不是 1.1.0**。这是唯一的发布阻断项，且属工程配置（不在本次"不改源码"的允许写入范围内）。
2. **`AGENT-IOS-SYNC-P1-REPORT.md` 的 P1-1 描述已被 P1B 推翻，两份报告互相矛盾**：
   - P1 报告 §"已知限制"：「拿不到锁 ~1.5s 后**无锁继续**」→ 当前代码 `waitSeconds=15` 且超时抛错（SidecarStore.swift:692,:1468）。
   - P1 报告：「陈旧锁 `Date()` vs NAS mtime **30s**」→ 当前为单调时钟 120s/300s（:696-698,:1538）。
   只读 P1 报告会得出「仍在无锁写 + 跨时钟误删」的错误结论。如实口径：以 P1B / 当前代码为准。
3. **`REVIEW-IOS-SYNC-P1.md` §P1-1 第 4 点（首写无 `.bak` → `CorruptSidecarError` 永久失败）已不再是现状**——`ReadingPlanBackupPolicy`(:587) + `archiveCorruptReadingPlan`(:1248) 已修，审查文档未更新，仍写作「实质可用性 bug」。
4. **全量测试总数在各报告里各不相同**：264（SYNC-P1）→ 270（PENCIL-P1）→ 275（SYNC-P1B）→ 291（PENCIL-P2 / ALT）→ 306（IOS-P2）。这些都是并发编辑期间的快照。**当前唯一可复跑的权威数字是 306 / 2 skipped / 0 failures**（本轮实测）。

### 4.2 P2 级（不阻断，但报告口径需修正）

5. `AGENT-PENCIL-REPORT.md` §验证 的 33 checks 与「ReaderPageLogicTests 43 tests」已过时；现为 **49 checks**（run_pencil.sh 实测）与 **51 tests**（本轮实测，因新增返回栈 8 条）。
6. **行号漂移**（内容无误，引用需校正）：`updatePencilPreview` 报告称 SelectableReaderText.swift:1060-1071，实际 **1062-1075**；`contentsTabBar` 报告称 766-783，实际 **787-795**；`footnotePopupView` 报告称 1130-1138，实际 **1106-1152**；`readerCircle` 2447-2458 → **2485-2497**。
7. `AGENT-IOS-OFFICIAL-GLASS-REPORT.md` §1 把 `contentsTabBar` 标注为「本次复核为已达成状态，未再改」——但同一时刻 0 数量被隐藏、`accessibilityLabel(count:)` 是死代码（`REVIEW-IOS-OFFICIAL-GLASS` P2-1 正确指出，`AGENT-IOS-GLASS-FIX-REPORT` 才修）。该行的「已达成」当时不完整。
8. `REVIEW-IOS-OFFICIAL-GLASS.md` 的 **P1-2（混合态 anchor 遮蔽）** 与 **P2-5（栈存原始页号而非 locator）** 已由 `jumpBackHistory` 全栈 + locator 关闭；该审查文档仍把它们列为未闭合 P1/P2，需以当前代码为准。
9. `AGENT-IOS-GLASS-FIX-REPORT.md` §2.1 自述为截图加了 DEBUG-only `BOOKSELF_UI_DEMO=footnote` 钩子——**仍在代码里**（ReaderView.swift:613-614）。同类遗留调试钩子：`BOOKSELF_PERF_PROBE`（HomeView.swift:577-584）、`CoverImageCache.testDecodeDelay`（BooksTheme.swift:104,:251）。全部 `#if DEBUG`（Release 不含），不阻断，但发布前应确认剥离。
10. `AGENT-IOS-ALT-REPORT.md` §5 把「裸标签」命中范围写成 `image` / `图片`——实际正则会命中**任意裸 label**（含 `figure` / `fig` / `pic` / `photo` / `scan` 等）。范围比报告描述更宽；已手验不会误杀带自然语言的串。
11. 真实书相关用例（CriticalFixRegressionTests 37 条 28.5s、LondonTitleColorRegressionTests 6 条 27.1s）依赖 NAS/真实 EPUB 样本，本轮通过；换网络环境或 NAS 不可达时结果不稳定，不能作为离线 CI 门禁。

### 4.3 不是不一致、但报告已自认的能力边界（复述，供发布说明）

- 真机 Apple Pencil 未验收（模拟器不产生 `.pencil` UITouch）——算法由合成轨迹 + 真实 TextKit 探针证明。
- iOS 17–18 分支只有编译验证（本机仅 iOS 26.3 runtime），浅色白底圆钮对比度未实测。
- iPad 双页布局未截图；玻璃/返回钮位置靠 `ReaderFooterLayout` 常量保证。
- 计划写锁是协作锁：Android / 旧客户端不拿锁，SMB 无 CAS，极端交错仍可能丢一次更新（靠回读确认兜住）。

## 5. 能否发布 1.1.0

**结论：代码可发布，流程未就绪（conditional-go）。**

可放行的部分：
- 全量构建 `BUILD SUCCEEDED`（0 error），`ReaderView` / `SelectableReaderText` / `ReaderSyncCoordinator` 三个关键文件无断裂。
- 全量 **306 项测试 / 2 skipped / 0 failures**，单次跑完无崩溃、无需复跑；Pencil 纯逻辑 49/49。
- 27 条报告宣称逐条在当前代码落实：无自建玻璃、系统分段控件、单钮返回栈 + locator + 最近来路优先、Pencil 不插字符、机械 alt 不误杀、同步 P1 不回推、P1B 锁/自愈到位。
- 两个 1.1.0 候选阻断（混合态来路遮蔽、栈存原始页号）已关闭并有测试锁住。

必须先做（不属本次可改范围，需人工/父代理处理）：
1. **版本号 bump 到 1.1.0**（`project.yml` + `xcodegen generate`，或直接改 pbxproj 的 `MARKETING_VERSION`；当前 `1.0.2 (3)`）。否则打出来的包是 1.0.2，更新检查与 AltStore 源都会判断错。
2. 建议（不阻断）：真机 Apple Pencil 一趟验收（快速划动漏字 / 与系统选字竞争 / 页面边缘）；一台 iOS 17 或 18 设备看玻璃圆钮在纯白页的对比度。

不阻断但应记录：§4.2 的 11 条报告口径修正（尤其 #5 数字与 #6 行号，避免后续 reviewer 被过时数字误导）、§4.3 的能力边界。
