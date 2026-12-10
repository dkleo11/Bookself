# 《伦敦蒙难记》iOS 渲染修复报告

任务：修复 Bookself iOS 阅读器两个渲染问题（图片下方“图片号” + 第五章标题颜色没呈现）。
书：`/Volumes/personal_folder/Books/伦敦蒙难记：我被伦敦中国公使馆拘押和释放的经历 (全面还原孙中山在伦敦被绑架的细节).epub`（服务器书库同一文件，第五章 `OEBPS/text00009.html`）。
环境：iPhone 17 Pro 模拟器 `338E8B41-4BDC-413F-AD40-1103763BDC6E`（iOS 26.3，已 boot，仅复用未重启）。

## 结论

- 问题 A：已复现并修复。根因是 EPUB 的 `alt`（本书为 `img53`…`img61` 机械编号）被当作无 `figcaption` 时的图注兜底；现在机械编号不再生成图注，自然语言 `alt` 仍可兜底，`figcaption` 不受影响。
- 问题 B：在当前构建上**无法复现“只有第五章标题颜色异常”**。第 1/2/3/5 章标题截图逐像素对比完全一致（纯黑、无蓝色像素）；第 4/6 章用 XCTest 属性探针覆盖。代码中不存在按章节改标题颜色的路径；本书 h1 标题外的无效 `href` 链接在 `ImportService` 解析阶段已被整体丢弃，标题没有 `.link` 属性，因此不会触发 `linkTextAttributes = systemBlue`。详见下文“未复现项与建议”。

## 问题 A：图片下方多出的“图片号”

### 复现证据

修复前（服务器书库、第五章第 1 页）截图：

- `docs/screenshots/london-ch5-img53-before.png`（整页）
- `docs/screenshots/london-ch5-img53-caption-before.png`（图片下方局部）

OCR 在该页图片下方读到 `img53`；第五章 9 张插图的 `alt` 依次为 `img53`…`img61`，页面上每张图下方都会多出一行同类编号。

### 根因

`Bookself/Services/ImportService.swift` 旧代码在构造 `ParsedImage` 时，`figcaption` 为空就把 `alt` 直接当 `caption`：

- 旧 `ImportService.swift:518`（正常 spine 路径）
- 旧 `ImportService.swift:551`（spine 坏掉时的全 HTML 回退路径）

这两处对本书的 `img53` 同样生效。渲染端 `BookPaginator.imageAttachment` 会把任何非空 `caption` 合成到图片附件里，于是图片下方出现“图片号”。

### 修复

`ImportService.swift:518 / 551` 改为统一走：

```swift
caption: Self.effectiveCaption(figcaption: raw.caption, alt: raw.alt)
```

新增（`ImportService.swift:864-890`）：

- `effectiveCaption(figcaption:alt:)`：`figcaption` 优先且原样使用；没有图注时只有自然语言 `alt` 才兜底。
- `isMechanicalImageAlt(_:)`：整串匹配 `img53` / `IMG_0001` / `image12` / `Image00052.jpg` / `IMG-9.png` / `图片 7` 等纯图片标识（可带扩展名），带说明文字的 `alt`（如 `img53 孙中山像`）不会被误判。

图注仍只存进 `ParsedImage`，渲染端行为不变；`<figure><figcaption>` 的现有逻辑（`figureCaptions` / `captionedFigcaptionRanges`）未改。

### 回归测试

`BookselfTests/RecordSyncCoreTests.swift`（`CriticalFixRegressionTests`，类起点 485 行）：

- `testMechanicalImageAltIsNotUsedAsCaption`（677 行）：机械编号不成为图注、自然语言 alt 仍兜底、figcaption 优先、混合文字不误判。
- `testLondonBookImagesDoNotGetMechanicalCaptions`（702 行）：真实书 `OEBPS/text00009.html` 全部插图 `caption == ""`，且断言其 alt 确实是机械编号（测试前提）。

## 问题 B：第五章标题颜色没呈现

### 复现过程与证据

服务器书库打开该书，通过目录依次进入第 1/2/3/5 章首屏并截图（第 5 章进入后为 `1/31`）：

- `docs/screenshots/london-ch1-title.png`
- `docs/screenshots/london-ch2-title.png`
- `docs/screenshots/london-ch3-title.png`
- `docs/screenshots/london-ch5-title.png`
- 四章标题区域拼图：`docs/screenshots/london-title-compare.png`

逐章标题区域（设备像素 y≈330–430）颜色统计：

| 章节 | 标题文字 | 最深像素 | 蓝色像素数 | 主色 |
|---|---|---|---|---|
| 第一章 | 第一章　革命事由 | (0,0,0) | 0 | 纯黑 |
| 第二章 | 第二章　被　捕 | (0,0,0) | 0 | 纯黑 |
| 第三章 | 第三章　监　禁 | (0,0,0) | 0 | 纯黑 |
| 第五章 | 第五章　朋友们的营救 | (0,0,0) | 0 | 纯黑 |

四章标题字号/行高/字重（bold 主题）一致，仅文本长度不同；没有任何一章出现 `systemBlue`。也就是说：在“原始/粗体”主题下，标题就是正文主题色（`UIColor.label`，浅色模式为黑），符合当前渲染代码，不存在“第五章单独丢失颜色”。

第 4/6 章受模拟器并发占用影响未能稳定截到 UI（AX 快照在点击前即失效、App 反复回到设置页/首页），改用 XCTest 属性探针覆盖全部第 1–6 章（见下）。

### 代码层排查（为什么不会有“只有该章异常”）

1. 本书所有章标题确实被无效链接包着（以第五章为例）：

   ```html
   <h1 class="chapterTitle">
   <a id="chapter9" href="XXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXX">第五章　朋友们的营救</a>
   </h1>
   ```

2. `ImportService.swift:448-508` 把 `<a>` 解析成 `RawLink` 后，按 href 解析目标章节；`XXXX…` 不指向任何 spine 文档，`target == nil`，且不是脚注、没有图标，最终 `return nil`，链接被整体丢弃。不会留下可渲染的 `.link`。
3. `SelectableReaderText.makeBodyString`（`SelectableReaderText.swift:200-204`）只对传入的 `links` 数组逐条 `addAttribute(.link, ...)`；`ReaderView.linksForPage` 也只返回 `importedBook.chapters[...].links` / 分页后的 `PageLink`。标题 Range 不在任何链接里，就不会有 `.link`。
4. `UITextView.linkTextAttributes = systemBlue`（`SelectableReaderText.swift:1197-1200`）只对带 `.link` 的字符生效，因此标题保持 `theme.text(colorScheme)`（`ReaderView.swift:2186`）。
5. 全书没有任何按 `chapterIndex` / `chapterKey` 改文字颜色的代码；`BookPaginator` 只切页、图片附件、链接映射，不设标题颜色。

### 属性级验证（覆盖第 1–6 章）

`BookselfTests/RecordSyncCoreTests.swift`：

- `testLondonChapterTitlesAreNotLinks`（726 行）：真实书 `OEBPS/text00005.html` … `text00010.html`（第 1–6 章）章首标题 Range 与 `chapter.links` 的交集必须为空（0 个链接覆盖标题）。
- `testLondonChapterTitlesUseBodyColorWithoutLinkAttribute`（760 行）：用渲染端同一个 `SelectableReaderText.makeBodyString` 组装属性串，逐章取标题首字符属性，断言无 `.link`，且 `.foregroundColor == UIColor.label`（正文主题色）。
- `testLondonContentsPageChapterLinks`（807 行）：目录页 `text00002.html` 的“第五章”链接必须仍指向 `text00009.html`，确认修复没有把正文/目录链接一并误杀。

以上测试均通过（详见“验证”）。

### 未复现项与建议

- “只有第五章标题颜色异常”在当前构建 + 当前服务器书 + 当前主题（`bold`，浅色）下**未复现**。四章截图一致，六章属性一致；无效 href 没有给标题染色。
- 如果用户看到的是“标题应为某个强调色但实际是正文色”，那不是第五章专属问题，而是当前设计没有 h1 标题样式：解析器把 HTML 标签全部剥离成纯文本，渲染端统一用正文颜色。要呈现标题颜色，需要新增“保留 h1 Range → 渲染时给 heading 属性”的能力，属于新功能/样式改造，不应在本 bugfix 里用全局链接色或全局文字色 hack 实现。
- 如果用户确实截到过“第五章标题蓝色”的现场，建议保留当时的 `BookRecord` / UserDefaults 中的 highlight/note locator 与构建版本；那更可能是某次分页/链接目标解析把标题 Range 误当成链接。当前代码与真实书数据下没有该路径。

## 验证

构建（任务指定命令）：

```bash
xcodebuild -project Bookself.xcodeproj -scheme Bookself \
  -derivedDataPath /Users/leo/Desktop/Bookself/DerivedDataAgentBook \
  -destination 'id=338E8B41-4BDC-413F-AD40-1103763BDC6E' build
```

结果：`** BUILD SUCCEEDED **`。

相关 XCTest：

```bash
xcodebuild test -project Bookself.xcodeproj -scheme Bookself \
  -derivedDataPath /Users/leo/Desktop/Bookself/DerivedDataAgentBook \
  -destination 'id=338E8B41-4BDC-413F-AD40-1103763BDC6E' \
  -only-testing:BookselfTests/CriticalFixRegressionTests
```

结果：`Executed 35 tests, with 0 failures`（`** TEST SUCCEEDED **`）。其中本次新增/相关的 5 条：

- `testMechanicalImageAltIsNotUsedAsCaption` — passed
- `testLondonBookImagesDoNotGetMechanicalCaptions` — passed（3.4s，解析真实书）
- `testLondonChapterTitlesAreNotLinks` — passed（3.4s）
- `testLondonChapterTitlesUseBodyColorWithoutLinkAttribute` — passed（3.4s）
- `testLondonContentsPageChapterLinks` — passed（3.3s）

## 文件与行段

修改：

- `Bookself/Services/ImportService.swift`
  - 518 / 551：`caption` 统一走 `effectiveCaption`
  - 864-890：新增 `effectiveCaption` / `isMechanicalImageAlt`
- `BookselfTests/RecordSyncCoreTests.swift`
  - 677 / 702：问题 A 回归
  - 726 / 760 / 807：问题 B 属性与目录链接回归

新增证据文件：

- `docs/screenshots/london-ch5-img53-before.png`
- `docs/screenshots/london-ch5-img53-caption-before.png`
- `docs/screenshots/london-ch1-title.png`
- `docs/screenshots/london-ch2-title.png`
- `docs/screenshots/london-ch3-title.png`
- `docs/screenshots/london-ch5-title.png`
- `docs/screenshots/london-title-compare.png`

未改：Home / Settings / Services 同步层 / Android 仓库；未 `git commit`；未新增 app 源文件（无需 xcodegen）。
