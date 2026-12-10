# iOS《伦敦蒙难记》正文章标题链接蓝修复报告

任务：iOS Bookself 阅读器正文页的章标题显示为正文黑色；安卓端与 Apple Books 对同一本书
（`伦敦蒙难记：我被伦敦中国公使馆拘押和释放的经历`）显示为链接蓝。要求 iOS 与两端一致。

## 根因

本书每一章的 h1 都被一个**目标无效**的 `<a>` 包住：

```html
<h1 class="chapterTitle">
  <a id="chapter9" href="XXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXX">第五章　朋友们的营救</a>
</h1>
```

- `ImportService` 解析时 `target == nil`（href 的 `XXXX…` 在 manifest/spine 里都不存在），
  且不是脚注、没有 icon，于是走进旧分支：

  ```swift
  if target == nil, footnoteText == nil, raw.icon == nil { return nil }
  ```

  整条链接被丢弃，标题 Range 没有任何属性。
- 渲染层 `SelectableReaderText.makeBodyString` 只对带 `.link` 的 Range 应用
  `linkTextAttributes`（`UIColor.systemBlue`、无下划线）。标题没有 `.link`，保持正文色，
  因此 iOS 是黑色，而 Android 的 `EpubParser.resolveChapters` 会保留 `EpubLink(target=-1)`、
  `ReaderLinkSpan` 仍按 linkColor 渲染成蓝色。

## 修法

对齐 Android / Apple Books：**把「`<a>` 有 href 但目标不可解析」的文本保留为装饰性链接**。
它只改变字形前景色为 `UIColor.systemBlue`，不挂 `.link`，所以：

- 点击无动作（不跳章、不弹注释、不会误跳页）；
- 不写入任何字符，字符数与 chapter offset / 跨端 locator 完全不变；
- 无下划线、无背景色，正文选择与标注路径不受影响；
- 真正的脚注 / 图标 noteref / 跨章内部链接仍走原来的 `.link` 路径，行为不变。

### 实现点（文件:行）

- `Bookself/Services/ImportService.swift:271-321`
  - `ParsedLinkKind` 新增 `.decorative`；
  - `ParsedLink.isDecorative` 计算属性。
- `Bookself/Services/ImportService.swift:502-511`
  - 旧 `return nil` 改为：Range 非空时返回 `ParsedLink(targetChapter: nil, kind: .decorative)`。
    这是对齐 Android `EpubLink(target=-1)` 的唯一入口；真脚注、icon 分支在其之前已拦截。
- `Bookself/Features/Reader/ReaderView.swift:1466-1510`
  - `linksForPage` 保持原有真实链接映射不动；
  - 分页器不收录无目标页的链接，故把章的 decorative Range 按
    `page.startOffset + page.text` 裁到本页、换算成页内坐标后追加；
  - 未分页（页 = 章）分支同样保留 decorative Range；
  - 新增 `decorativeURL`（`bookself://decorative`）仅用于满足 `ReaderPageLink` 的构造。
- `Bookself/Features/Reader/SelectableReaderText.swift:19-29`
  - `ReaderPageLink` 新增 `isDecorative`（默认 `false`，既有调用不变）。
- `Bookself/Features/Reader/SelectableReaderText.swift:203-214`
  - `makeBodyString` 对 `isDecorative` 只加 `.foregroundColor = UIColor.systemBlue`；
    其它链接仍加 `.link`。

只改了 `ReaderView.linksForPage` / `decorativeURL` 两处，未触碰 `contentsTabBar` 及其相邻代码。

### 测试更新

`BookselfTests/RecordSyncCoreTests.swift`：

- `LondonTitleColorRegressionTests.testChapterFiveTitleIsDecorativeWithoutTarget`（:1517）
  断言第五章标题解析为 `target == nil` 的 decorative 链接，且同章真实链接仍保留目标/注释/图标。
- `testAllChapterHeadingsAreDecorativeLinks`（:1541）
  逐章检查本书全部 15 个带 `<a>` 的章标题均为 decorative。
- 原有属性级用例改为新预期：
  - `testChapterFiveTitleAttributesFullRenderPath`：标题前景色 `UIColor.systemBlue`，
    `.link == nil`，无 background/underline/strikethrough，属性 run 仍为 1 段。
  - `testChapterFiveTitleAcrossStylesAndWidths`：14/20/22/32pt、粗体、楷体、两端对齐、
    iPad 560 栏宽、小屏 320 均断言 systemBlue。
  - `testAnnotationOverTitleKeepsGlyphColor`：叠加高亮底色/下划线后字形仍为 systemBlue。

## 验证

### 构建

```bash
xcodebuild -project Bookself.xcodeproj -scheme Bookself \
  -derivedDataPath /Users/leo/Desktop/Bookself/DerivedDataAgentTitleBlue \
  -destination 'id=338E8B41-4BDC-413F-AD40-1103763BDC6E' build
```

结果：**BUILD SUCCEEDED**。

### XCTest

```bash
xcodebuild ... test -only-testing:BookselfTests/LondonTitleColorRegressionTests
```

结果：**6 tests, 0 failures**。关键输出：

- `CH5_LINK range={0, 10} target=nil ... text="第五章　朋友们的营救"`
- `TITLE_DUMP run 1 range={0, 10} fg=rgba(0.000,0.533,1.000,1.00) link=nil bg=nil underline=nil strike=nil`
- `ALL_HEADINGS checked=15`

相关渲染回归（脚注图标 + 阅读页逻辑）：

```bash
xcodebuild ... test -only-testing:BookselfTests/FootnoteIconRenderTests \
                    -only-testing:BookselfTests/ReaderPageLogicTests
```

结果：**55 tests, 0 failures**（13 + 43 中实际合并执行 55）。

### 模拟器像素验证（iPhone 17 Pro / iOS 26.3，复用已启动设备）

安装 `DerivedDataAgentTitleBlue` 产物，打开本书第五章第一页：

- 截图：`docs/screenshots/london-ch5-title-blue.png`
- OCR：页面顶部/正文均识别出「第五章　朋友们的营救」。
- 正文标题 bbox：`x 148…802, y 350…410`（1206×2622 截图）。
- 蓝色像素：**10,004**（bbox 内 39,955 px），**0 个深色像素**。
- 主色：`RGB(0,136,255)`（6,227 px）。这是 iOS 26 的 `UIColor.systemBlue` 解析值
  （`rgba(0,0.533,1)`，即 #0088FF）；iOS 18 上同一语义色解析为 #007AFF。代码用的是
  `UIColor.systemBlue`，与 Apple Books/系统链接色同源。
- 只有一条文本行蓝色带（y 350–410），无下划线色带。

真实链接仍正常：

- 第五章第 4 页截图：`docs/screenshots/london-ch5-page4-links.png`
- OCR 该页正文末尾为「…他的名字叫林音仙。[1]」；`[1]` 蓝色 bbox
  `x 398…462, y 1128…1188`，**996 个蓝色像素**，说明真实脚注/内部链接仍按 `.link` 着蓝
  （没有受 decorative 规则影响）。
- `docs/screenshots/london-ch5-next-page-links.png`、`london-ch5-page3-links.png` 为相邻页
  对照（该两页本身无链接，0 蓝色像素）。

## 已知限制

1. **装饰性标题不可点**：按「点击无动作」要求，decorative 只用前景色、不挂 `.link`。
   因此 VoiceOver 也不会把它读成链接。安卓 `ReaderLinkSpan` 可能仍有点击态（target=-1
   无实际跳转），视觉一致，交互上 iOS 更保守。
2. **系统蓝随 iOS 版本解析**：iOS 26 模拟器实测 `UIColor.systemBlue` = #0088FF，不是
   旧版 #007AFF。若验收按 #007AFF 的精确 hex 比对，需改成固定 `UIColor(red:0,green:0.478,blue:1)`；
   但那会与同机真实链接（linkTextAttributes 也是 systemBlue）产生色差，故本修复保持语义
   systemBlue。
3. 验证只在 iOS 26.3 模拟器完成；未在 iOS 18 真机/运行时重跑（本机无 iOS 18 runtime）。
   代码只使用 UIColor.systemBlue 与既有渲染链，版本差异仅是 systemBlue 的具体 RGB。
4. 未 `git commit`（按要求）。未改同步 / Home / Settings / Android。
