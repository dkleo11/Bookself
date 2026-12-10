# 《伦敦蒙难记》iOS 正文章标题颜色诊断报告

任务：诊断并修复 iOS 阅读器正文页里第五章章标题「第五章　朋友们的营救」颜色异常
（用户确认：正文页面里这行字本身不是黑色；期望与其它章一致的正文色）。

书：`/Volumes/personal_folder/Books/伦敦蒙难记：我被伦敦中国公使馆拘押和释放的经历 (全面还原孙中山在伦敦被绑架的细节).epub`
（第五章 `OEBPS/text00009.html`）。

## 结论（先说结果）

- **在可用环境（iPhone 17 Pro 模拟器 / iOS 26.3）上仍无法复现**：把「真实书 → 真实分页 → 页内 links/images → `makeBodyString`」
  整条链路跑完并 dump 属性，第五章标题 Range 的 `foregroundColor` 始终是 `UIColor.label`
  （浅色模式 RGBA (0,0,0,1)），没有 `.link`、没有背景色、没有下划线/删除线；截图像素也全部是纯黑、0 个彩色像素。
- **没有改产品代码**（根因未定位，按任务要求不为凑答案改样式）。本轮只新增属性级回归测试与证据文件。
- **需要用户截图才能继续**（见文末「需要的下一步」）。最可能被指认成“不是黑色”的同类字符串，是阅读页顶部页眉里的
  `第五章　朋友们的营救 · 1/31`：它按设计是 `.secondary` 灰色（像素证据见下），但正文里的 h1 行是纯黑。
  如果用户指的是页眉，那么这不是正文标题染色 bug，而是“页眉章节名用次级色”的设计表现；改它会牵动所有章节的页眉样式，
  不应在没有截图确认前动手。

## 环境 / 限制（如实说明）

- 模拟器运行时只有 **iOS 26.3.1**（`xcrun simctl list runtimes`，见 `docs/agent-title-color/runtimes.txt`），
  没有 iOS 18 运行时；`xcodebuild -downloadPlatform iOS -buildVersion 18.6` 不可用（命令挂起且无下载产物）。
- 用户目标真机 **iPhone 15 / iOS 18.7.7**（`xcrun devicectl list devices` 显示 `喵💤` iPhone 15，状态
  `unavailable`，当前不可连接；另一台 iPad 18.7.8 虽 paired 但设备锁定，开发者磁盘镜像无法挂载，且本工程没有
  `DEVELOPMENT_TEAM`，无法为真机签名安装）。
- 因此**无法在 iOS 18 上验证**；本报告的所有“黑/不是黑”结论均来自 iOS 26.3 模拟器 + 真实书数据 + 属性 dump。

## 证据 1：标题没有被当成链接（ImportService → links 数组）

第五章 EPUB 原文：

```html
<h1 class="chapterTitle">
<a id="chapter9" href="XXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXX">第五章　朋友们的营救</a>
</h1>
```

`ImportService.swift` 的解析结果（XCTest 直接读真实书打印，见 `docs/agent-title-color/attributes-dump.txt`）：

- `chapter.links` 共 **12 条**，第一条 range `{525, 3}`（正文 `[1]` 脚注标记），标题 range 是 `{0, 10}`。
  **没有任何链接覆盖标题**（12 条全部从 525 之后开始）。
- h1 里的 `<a>` 解析出的 `RawLink`：`href = XXXX…` → `resolvedPath = OEBPS/XXXX…`，既不在 `chapterIndexByPath`
  也不在 `spineIndexByPath`，`target == nil`；它不是 noteref（不在 `<sup>` 内、无 noteref class/role）、无图标，
  因此走 `if target == nil, footnoteText == nil, raw.icon == nil { return nil }` **整条丢弃**。
- 分页后第五章第一页 `page.links == []`（标题页没有任何页内链接），`makeBodyString` 不会给标题加 `.link`。
- `UITextView.linkTextAttributes = [.foregroundColor: UIColor.systemBlue, .underlineStyle: 0]`
  （`SelectableReaderText.swift:1197-1200`）只对带 `.link` 的字符生效；标题没有 `.link`，不会被染蓝。

## 证据 2：真实渲染链路的属性 dump（覆盖字号 / 字体 / 粗体 / 对齐 / iPhone / iPad 栏宽）

测试：`BookselfTests/RecordSyncCoreTests.swift` 新增
`LondonTitleColorRegressionTests`（类起点约 1477 行），用真实书：

1. `BookFileParser.parseBook` 解析 EPUB；
2. `BookPaginator.paginate` 按真实字体/行距/字距/两端对齐分页；
3. 取第五章第一页（`chapterKey == OEBPS/text00009.html && startOffset == 0`），把 `page.links`、`page.images`
   按 `ReaderView.linksForPage/imagesForPage` 同口径组装；
4. 调渲染端同一个 `SelectableReaderText.makeBodyString`；
5. 对标题 Range 逐字符 `enumerateAttributes`，打印 `foregroundColor / link / backgroundColor / underlineStyle /
   strikethroughStyle / font`。

结果（`docs/agent-title-color/attributes-dump.txt`）：

| 变体 | 标题前景色 | `.link` | 背景/下划线/删除线 | 实际字体 |
|---|---|---|---|---|
| system 14pt | rgba(0,0,0,1) | 无 | 无 | .SFUI-Regular |
| system 20pt | rgba(0,0,0,1) | 无 | 无 | .SFUI-Regular |
| system 22pt | rgba(0,0,0,1) | 无 | 无 | .SFUI-Regular |
| system 32pt | rgba(0,0,0,1) | 无 | 无 | .SFUI-Regular |
| 粗体 22pt | rgba(0,0,0,1) | 无 | 无 | .SFUI-Bold |
| 楷体（随包 LXGW WenKai）22pt 粗体 | rgba(0,0,0,1) | 无 | 无 | LXGWWenKai-Regular |
| 两端对齐 20pt | rgba(0,0,0,1) | 无 | 无 | .SFUI-Regular |
| iPad 双页栏宽 560×700 / 20pt | rgba(0,0,0,1) | 无 | 无 | .SFUI-Regular |
| 小屏 iPhone 320×560 / 20pt | rgba(0,0,0,1) | 无 | 无 | .SFUI-Regular |

标题 Range 只有 **1 个属性 run**（`{0, 10}`），没有被链接/标注切碎。

## 证据 3：所有主题 × 明暗的正文色（ReaderTheme.text）

`testAllReaderThemesTitleColorIsThemeText`：逐一 `UIColor(theme.text(scheme)).resolvedColor(with:)`：

| 主题 | 浅色 RGB | 深色 RGB |
|---|---|---|
| original / quiet / paper / bold | (0,0,0) | (1,1,1) |
| calm | (0.20,0.20,0.17) | (0.87,0.86,0.79) |
| focus | (0.18,0.16,0.14) | (0.91,0.88,0.83) |

所有主题的正文色都不是蓝色。`calm/focus` 是暖灰（不是纯黑），但它是**整页正文统一色**，不会只让某一章标题变色。

## 证据 4：高亮 / 笔记不会改字形颜色

`testAnnotationOverTitleKeepsGlyphColor`：给标题 Range 人为加 `.backgroundColor`（黄）+ `.underlineStyle`（蓝），
标题 `foregroundColor` 仍为 rgba(0,0,0,1)。即高亮只叠背景、笔记只加下划线，都不可能把“字本身”染成别的颜色。

另外实查了用户服务器上的真实阅读记录（`/Volumes/personal_folder/Books/.bookself/records/*.json`）：
《伦敦蒙难记》两个设备记录共 **2 条高亮、0 条笔记、1 条书签**，高亮都在第一章
（`ep:OEBPS/text00005.html:42:60` / `4347:102` 与另一设备的 `49:60` / `4616:102`），第五章没有任何标注。
因此“标注把标题染色”在真实数据上也不成立。

## 证据 5：截图像素

`docs/screenshots/london-ch1/2/3/5-title.png`（1206×2622 @3x，iPhone 17 Pro、浅色、粗体主题）。
用 PIL 重新统计标题正文区域 y≈330–430：

| 章节 | 纯黑(0,0,0)像素 | 饱和度>10 的像素 | 最低亮度像素 |
|---|---|---|---|
| 第一章 | 4467 | **0** | (0,0,0) |
| 第二章 | 3429 | **0** | (0,0,0) |
| 第三章 | 3397 | **0** | (0,0,0) |
| 第五章 | 6227 | **0** | (0,0,0) |

同一张第五章截图里，**顶部页眉带** y≈220–320 的灰色 (128,128,128) 像素有 2619 个，
对应 chrome 中央的 `第五章　朋友们的营救 · 1/31`（`ReaderView.swift` 的 `chromeCenterLabel`，
`Text(...).font(.system(size: 13)).foregroundStyle(.secondary)`）。这是阅读页上**唯一**一处
“同名字符串但不是黑色”的实例；正文 h1 行是纯黑。

## 可能原因 — 排除证据清单

| 可能原因 | 排除证据 |
|---|---|
| h1 外包的 `<a href="XXXX…">` 被当链接，`.link` → `linkTextAttributes = systemBlue` | 真实书解析：该 `<a>` 的 target 为 nil、非 noteref、无图标 → ImportService 整条丢弃；`chapter.links` 12 条全部从 offset 525 之后开始，标题 `{0,10}` 不被覆盖；分页后第一页 `page.links == []` |
| 分页边界/双页右栏把链接 range 算错，覆盖标题 | 9 组分页（14/20/22/32pt、粗体、楷体、两端对齐、iPhone 320/345、iPad 栏宽 560）标题 Range 均无 `.link`；`BookPaginator` 只做 `NSIntersectionRange(link.range, pageRange)` 并按页起点平移，标题页无链接可裁 |
| 搜索命中 `match.foregroundColor = BooksTheme.accent` | 该着色只发生在搜索面板的 `AttributedString` 预览行（`SelectableReaderText.swift:1946`），正文 `UITextView` 不接收搜索高亮；正文渲染没有搜索态属性 |
| 高亮 / 笔记绘制 | 高亮只 `addAttribute(.backgroundColor)`；笔记只加 `.underlineStyle/.underlineColor`；模拟覆盖标题后前景色仍为 label；用户服务器记录第五章 0 高亮 0 笔记 |
| 选中态 / 页面恢复残留选区 | 换页时 `selectedRange` 被置 `{0,0}`；恢复只在同一页更新时保留选区，且零长度不绘制选中背景 |
| 主题 `theme.text(colorScheme)` | 6 个主题 × 明暗共 12 组颜色逐一 dump，全部非蓝色；calm/focus 的暖灰是整页正文统一色 |
| 自定义字体 / 粗体 / 行距 / 字距 / 两端对齐 | 属性 dump 覆盖 system/粗体/楷体/两端对齐/14–32pt，标题前景色均为 label |
| iPad 双页 / iPhone 小屏 | 栏宽 560（iPad 双页栏宽量级）与 320（小屏）都验证为 label；双页与单页共用同一个 `SelectableReaderText` 和 `theme.text` |
| 深/浅色模式 | `original/quiet/paper/bold` 浅色 (0,0,0)、深色 (1,1,1)，均为系统 `label`；标题无独立颜色来源 |
| 顶部页眉 / 页脚 / 拖动提示 | 页眉章节名确实是 `.secondary` 灰色（像素 128），但它是 chrome 文案，不是正文 h1；若用户指的是它，属于设计样式而非正文染色 |
| iOS 18 特有问题 | 无法验证：没有 iOS 18 运行时，iPhone 15（18.7.7）不可连接，iPad 18.7.8 锁定且无法签名安装。**这是本报告唯一未排除的变量** |

## 修复

**没有改产品代码。** 因为根因未定位，任何“把标题强制设成黑色/去掉链接色/改页眉颜色”的改动都是无证据的样式 hack，
会改变所有章节的既有视觉，违反任务约束。

本轮新增的回归测试会锁住当前正确口径：第五章标题永远 `UIColor.label`、无 `.link`、无背景/下划线/删除线，
后续若有人把无效 href 保留成链接、或给标题加逐字属性，测试会立即变红。

## 验证

- 构建/测试命令：

  ```bash
  xcodebuild test -project Bookself.xcodeproj -scheme Bookself \
    -derivedDataPath /Users/leo/Desktop/Bookself/DerivedDataAgentBook \
    -destination 'id=338E8B41-4BDC-413F-AD40-1103763BDC6E'
  ```

- 结果：`Executed 255 tests, with 2 tests skipped and 0 failures` — **TEST SUCCEEDED**。
  其中新增 `LondonTitleColorRegressionTests` 4 条全部通过：
  - `testChapterFiveTitleAttributesFullRenderPath`
  - `testChapterFiveTitleAcrossStylesAndWidths`
  - `testAnnotationOverTitleKeepsGlyphColor`
  - `testAllReaderThemesTitleColorIsThemeText`
- 既有相关回归（上一轮新增）也全绿：`testLondonChapterTitlesAreNotLinks`、
  `testLondonChapterTitlesUseBodyColorWithoutLinkAttribute`、`testLondonContentsPageChapterLinks`。
- 主模拟器 UDID `338E8B41-…` 只复用，未 boot/kill；临时设备未创建（无 iOS 18 runtime）。
- 未改 Android、未 git commit、未改 `ReaderView.swift` 的 `contentsTabBar` 区域（本任务对 ReaderView 零改动）。

## 文件与行段

修改：

- `BookselfTests/RecordSyncCoreTests.swift`
  - 1483–1696 行：新增 `LondonTitleColorRegressionTests`（真实书全链路属性 dump、多字号/字体/栏宽、
    标注覆盖、全主题颜色）。
- `docs/AGENT-IOS-TITLE-COLOR-REPORT.md`（本文件）
- `docs/agent-title-color/attributes-dump.txt`（XCTest 属性 dump 原文）
- `docs/agent-title-color/pixel-analysis.txt`（截图像素统计）
- `docs/agent-title-color/runtimes.txt`（可用模拟器运行时）

未改（本任务零改动；工作区里的 `M` 是其它并行代理的未提交改动）：

- 产品源码 `ImportService.swift`、`SelectableReaderText.swift`、`BooksTheme.swift`、`ReaderView.swift`
  均不是本任务改的。
- `ReaderView.swift` 的 `contentsTabBar` 区域（另一代理正在改 Liquid Glass）。

## 需要的下一步（请用户提供）

1. **一张用户设备上的现场截图**（iPhone 15 / iOS 18.7.7，正文页第五章首屏），并标明指的是哪一行：
   - 如果截图里那行**带 `· 1/31` 尾巴**、位于顶部页眉 → 那是 `.secondary` 灰色页眉，不是正文 h1；
   - 如果截图里那行**没有尾巴、在正文最上方**且确实是蓝色/灰色 → 请同时告知当时的主题（原始/低调/纸张/粗体/平静/专注）、
     浅色/深色、字体、字号、是否开粗体；保留当时的 App 构建版本（1.0.2 / 1.0.1 / 1.0.0）。
2. 如果方便，用户在 iPhone 15 上**长按标题行 → 全选/复制**，把复制出的文字与截图一起发来；或提供该书的
   `BookRecord`（服务器 `.bookself/records/*.json`）与 App 内高亮/笔记列表截图。
3. 若确认是正文 h1 行在 iOS 18 上变蓝，则最可能仍是“某条链接 range 覆盖了标题”的设备侧数据差异；
   需要该设备的实际 `links` 数组（可在 App 内加一次性 DEBUG 日志，或提供安装包版本以便在本机复现）。

在没有用户截图/ iOS 18 现场前，本报告不把“页眉灰色”当作根因，也不做任何样式改动。
