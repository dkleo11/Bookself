# iOS 玻璃改造遗留修复报告（P1-1 / P1-2 / P2-1 / P2-7）

- 日期：2026-12-10
- 依据：`docs/REVIEW-IOS-OFFICIAL-GLASS.md` 的 P1-1、P1-2、P2-1、P2-7
- 工作区：`/Users/leo/Desktop/Bookself`（iOS main，未 commit；未改同步逻辑，未改 Android，未改工程文件）
- 构建：`xcodebuild -project Bookself.xcodeproj -scheme Bookself -derivedDataPath DerivedDataAgentGlassFix4 -destination 'id=338E8B41-4BDC-413F-AD40-1103763BDC6E' build` → `** BUILD SUCCEEDED **`
- 测试：同 scheme `-only-testing:BookselfTests/ReaderPageLogicTests -only-testing:BookselfTests/ReaderContentsTabTests` → `Executed 62 tests, with 0 failures`，`** TEST SUCCEEDED **`
- 模拟器：仅复用已启动的 iPhone 17 Pro（338E8B41），未 boot / shutdown / kill 其它设备；截图均用 `xcrun simctl io 338E8B41-4BDC-413F-AD40-1103763BDC6E screenshot`。

## 1. P1-2：页脚单钮统一为「后跳事件栈」

### 1.1 问题复述
旧实现有两份互不相让的状态：`jumpBackStack: [Int]`（链跳来路）和 `jumpBackAnchor`（拖动来路）。链跳 10→235 后再拖到 500 时，页脚只显示较旧的链跳按钮；点它回到 10 并清空 anchor，235 这条较新来路永久丢失。

### 1.2 实现
- 删除 `jumpBackStack` / `jumpBackAnchor` 双状态，统一为 `ReaderPageLogic.JumpBackHistory`（`ReaderView.swift:231`）。
- 每次新来路都 `push(JumpBackEntry(pageIndex:locator:source:))`，三类入口共用同一个栈：
  - 目录 / 标注 / 书签 / 内部链接跳页：`jumpToPageIndex`、`openInternalLink`，`source: .link`；
  - 进度条拖动提交：`commitScrub`，`source: .scrub`；
  - 快速翻页批次：`recordUserTurn`，`source: .rapidTurn`（同批次只入栈一次）。
- 页脚左槽只渲染 `jumpBackHistory.mostRecent`（`ReaderView.swift:2356`），按钮永远指向最近一次来路；无障碍读法随 `source` 变为「回到链接跳转前的位置 / 回到拖动进度前的位置 / 回到这一批翻页前的位置」，并用 accessibilityValue 报「还有 N 次来路」。
- `jumpBack()` 循环弹栈、按当前排版解析落页，解析回当前页的条目丢弃并继续向前，只有真的换页才落定；连点可逐条回退，不会在第二下原地不动。
- 栈元素保存跨排版 `locator`：`ReaderPageLogic.resolveJumpBackPage` 优先用 `ReaderLocator`（章节 key + 章内偏移 + 校验片段）在当前 `pageAnchors()` 上重解析；locator 缺失 / 章节对不上才回退旧页号，并把结果夹在当前页数内。改字号、旋转、重排后返回仍落在同一段文字。
- 栈上限 20 条，重复同页来路自动合并。

### 1.3 测试（`BookselfTests/ReaderPageLogicTests.swift`）
- `testLinkJumpThenScrubReturnsToScrubOriginFirst`：链跳 10→235 再拖到 500，栈为 [10, 235]，按钮指向 235；第一次点到 235、第二次点到 10，链跳来路不被清空。
- `testScrubThenLinkJumpAlsoStepsBackTwice`：先拖后链跳，反向顺序同样两步回退。
- `testMixedSourcesStepBackOneAtATime`：link / scrub / rapidTurn 交错入栈，连点三次按相反顺序逐条回退。
- `testDuplicateOriginPageIsIgnored`、`testHistoryKeepsOnlyRecentEntries`、`testHistoryIgnoresNegativePageAndClears`：重复来路、栈上限、越界脏值。
- `testJumpBackLocatorResolvesAfterFontSizeChange`：旧排版每页 600 字时 offset 900 在第 1 页；模拟改字号后每页 400 字，按 locator 解析到第 2 页（若按旧页号会落错文字）；另断言 locator 缺失 / 章节 key 不匹配时回退并夹取页号。
- `testJumpBackSourceAccessibilityLabels`：三种来路各有一句独立读法。

## 2. P1-1：三个改动面 after 截图

| 面 | 截图 | 说明 |
|---|---|---|
| 正文选区菜单 | `docs/screenshots/official-glass-fix-selection-menu-light.png` | iOS 26 官方玻璃菜单（含「重点标示 / 加入笔记 / 翻译 / 复制 / 共享」），来自同一份 `SelectableReaderText` 源码（mtime 18:57，截图 20:20），本轮未再改该文件。 |
| 脚注弹窗 | `docs/screenshots/official-glass-fix-footnote-light.png` | 最终构建（21:31）实拍：`OfficialGlassPanel(cornerRadius: 18)` + 半透明遮罩，标题「注释」、正文、关闭按钮完整渲染。 |
| 自订主题卡片 | `docs/screenshots/official-glass-fix-custom-theme-light.png` | 21:19 实拍：`ReaderCustomThemeView` 玻璃面板、字号/字体/行距/字距控制与「辅助使用与布局选项」卡片；该文件本轮未改，UI 与最终构建一致。 |

补充：`docs/screenshots/official-glass-fix-contents-zero-light.png`（21:32，最终构建）用于 P2-1 的 0 数量证据：分段行读作「章节 19 高亮 2 笔记 0 书签 1」。

### 2.1 关于脚注弹窗的截图方式
模拟器上长按选字/点 noteref 的自动化不可靠（长按会被页面轻点手势吞掉、坐标点击会误触翻页/回主屏）。为拿到「最终构建」的 after 图，在 `ReaderView.onAppear` 加了 **仅 DEBUG** 的截图钩子：`BOOKSELF_UI_DEMO=footnote` 时直接构造 `ReaderFootnotePopup` 展示同一套 `footnotePopupView`。该钩子不进入 Release、不影响正常交互，截图后已用普通启动验证正常阅读流程。报告中明确记录，避免把「代码已换 modifier」当成视觉验收。

## 3. P2-1：0 数量与无障碍

- `ReaderContentsTab.segmentTitle(count:)` 改为「标题 + 空格 + max(count, 0)」，`高亮 0` / `笔记 0` 常显，不再静默隐藏；系统 segmented 控件仍可点空分类。
- `ReaderContentsTab.accessibilityLabel(count:)` 恢复挂到每个分段：count > 0 读「标题，N 项」，count == 0 读「标题，暂无内容」；不再是无 UI 引用的死代码。
- `ReaderContentsTabTests` 11 项全通过（含空分类可选、数量文案、无障碍读法）。
- 截图：`official-glass-fix-contents-zero-light.png`，OCR 实测「章节 19 高亮 2 笔记 0 书签 1」。

## 4. P2-7：截图与构建口径

- 最终构建产物：`DerivedDataAgentGlassFix4/Build/Products/Debug-iphonesimulator/Bookself.app`（21:28 安装；21:33 的 XCTest 复用同一 derivedData 重链接，源码未变）。
- 本轮新拍截图（脚注 21:31、目录 0 数量 21:32）均在该构建安装后拍摄，`simctl io` 直接来自该设备。
- 自订主题（21:19）与选区菜单（20:20）对应的 `ReaderCustomThemeView.swift` / `SelectableReaderText.swift` 在本轮没有字节改动；最终构建与它们只差 `ReaderView` 的返回栈/DEBUG 钩子，玻璃 surface 的 modifier 未变。报告中保留这两个时间点，不把旧截图冒充成本轮构建。
- 选区菜单图保留原文件，未覆盖、未改名。

## 5. 变更文件

- `Bookself/Features/Reader/ReaderView.swift`
  - `jumpBackHistory` 替代双状态；`jumpToPageIndex` / `openInternalLink` / `commitScrub` / `recordUserTurn` 统一入栈；
  - `jumpBack()` 逐条弹栈 + locator 解析；
  - 页脚单钮按 `mostRecent` 显示，无障碍文案按来源；
  - `resolveAnchorPage` 收敛到 `ReaderPageLogic.resolveJumpBackPage`；
  - DEBUG-only `BOOKSELF_UI_DEMO=footnote` 截图钩子。
- `Bookself/Features/Reader/ReaderPageLogic.swift`
  - `JumpBackSource` / `JumpBackEntry` / `JumpBackHistory` / `resolveJumpBackPage`。
- `BookselfTests/ReaderPageLogicTests.swift`
  - 7 个返回栈/来源文案测试 + 1 个改字号后 locator 回跳测试。
- 新增文档与截图见上。

未改：`SelectableReaderText.swift`、`ReaderCustomThemeView.swift`（其玻璃改造已在上一轮完成）、同步相关代码、Android、工程文件；未 `git commit`。

## 6. 验证命令与结果

```bash
xcodebuild -project Bookself.xcodeproj -scheme Bookself \
  -derivedDataPath DerivedDataAgentGlassFix4 \
  -destination 'id=338E8B41-4BDC-413F-AD40-1103763BDC6E' build
# ** BUILD SUCCEEDED **

xcodebuild -project Bookself.xcodeproj -scheme Bookself \
  -derivedDataPath DerivedDataAgentGlassFix4 \
  -destination 'id=338E8B41-4BDC-413F-AD40-1103763BDC6E' test \
  -only-testing:BookselfTests/ReaderPageLogicTests \
  -only-testing:BookselfTests/ReaderContentsTabTests
# Executed 62 tests, with 0 failures
# ** TEST SUCCEEDED **
```

## 7. 未做 / 风险

- 未在 iOS 17–18 runtime 运行（本机只有 iOS 26.3）；`#available` 回退分支仍仅编译验证。
- 未重拍 iPad 双页、toast/胶囊、deep-link 之外的交互；本轮只覆盖审查点名的 P1-1 / P1-2 / P2-1。
- 选区菜单 after 图沿用同源码版本的既有截图，未在新构建上重拍（长按选字自动化不可靠）；脚注图通过 DEBUG 钩子取得，已在 §2.1 说明。
- `JumpBackHistory.push` 以「同页」去重；重排后同一段文字若页码变化，可能重复入栈，但只会多一次可回退项，不会丢来路。
