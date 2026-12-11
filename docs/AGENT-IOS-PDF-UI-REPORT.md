# iOS PDF 阅读界面（预览质感重构）报告

日期：2026-12-11
分支：`fix/ios-pdf-ui`（base commit `29aee4a`）
范围：仅 iOS `Bookself` 工程的 PDF 阅读界面；未改 EPUB 阅读器、未改 `LibraryStore` / `ReaderView`（另一代理在改）、未 push。

## 结论速览

| # | 需求 | 状态 |
|---|---|---|
| 1 | 系统分组背景 + 白页居中 + 轻阴影 + 四周留白 | 已实现。背景 `systemGroupedBackground`（浅色灰、深色黑）；单页模式页面四周留白 + SwiftUI 轻阴影；连续模式用 `pageShadowsEnabled` + `pageBreakMargins` 做页影与页间距，不自建渐变。 |
| 2 | 玻璃顶栏：返回 / 书名+页码 / 标注·画笔·橡皮·更多 | 已实现。左返回、中间书名 + `12 / 561` 小字、右侧四个 `OfficialGlassCircle` 圆钮（`glassHitArea(.circle)`）；更多菜单含模式切换、跳页、目录。 |
| 3 | 底部页码 + 可拖动进度条 | 已实现。`12 / 561`（12pt、monospacedDigit）在左，右侧进度条只用轨道局部坐标 clamp 0…1，拖动中实时预览页码，松手跳页。 |
| 4 | 单页水平翻页 / 连续竖向滚动 / 标注模式禁翻页 | 已实现。单页走 `usePageViewController` 横向翻页；连续走 `singlePageContinuous` 竖向滚动；手划 / 橡皮模式下关闭 PDFView 内部滚动视图的 pan，退出恢复。 |
| 5 | 捏合缩放、双击放大 / 还原、默认适合宽度 | 已实现。捏合沿用 PDFKit 原生手势；新增双击手势在「适合宽度 ↔ 约 2.4×」切换，放大以双击点为中心；`autoScales = true` 默认适合宽度。 |
| 6 | 选中文字高亮（可选色）/ 手划（笔色、线宽）/ 橡皮二次确认 | 已实现。选区浮出玻璃调色板（4 色 + 高亮按钮）；手划浮出 4 色 + 细/标准/粗三档线宽；橡皮点按命中后仍走原有删除确认 alert。所有标注仍写 `PDFMark`，保存链路未改。 |
| 7 | 无第三方依赖、不改 EPUB | 满足。仅用 SwiftUI / PDFKit / UIKit。 |
| 8 | 指定命令 build | `** BUILD SUCCEEDED **`（见「验证」）。 |
| 9 | 提交 + 中文报告 | 提交到 `fix/ios-pdf-ui`（不 push）；本文件即报告。 |

## 对照「预览」的布局说明

| 区域 | 「预览」的观感 | 本次实现 |
|---|---|---|
| 整体背景 | 浅色为分组灰、深色为黑，文档像一张白纸浮在上面 | `Color(uiColor: .systemGroupedBackground)` 全屏；无渐变、无自绘纹理 |
| 页面 | 白页居中，四周留灰底，页缘轻阴影 | 单页：PDFView 透明底 + 10pt 水平 / 6pt 垂直留白 + 8pt 半径轻阴影；连续：PDFKit `pageShadowsEnabled` + `pageBreakMargins(top/bottom 12, left/right 8)` |
| 顶部左侧 | 圆形玻璃返回 / 关闭 | 40pt `OfficialGlassCircle` + `chevron.left`，整圆命中（`glassHitArea(.circle)`） |
| 顶部中间 | 文件名小字标题 | 14pt semibold 书名（中间截断）+ 11pt `当前页 / 总页` 次要色小字；垂直两行、占满左右工具组之间的空间 |
| 顶部右侧 | 玻璃工具图标 | 荧光笔（选中文字时高亮 / 点亮）、画笔、橡皮、`ellipsis` 更多；工具选中态用 `BooksTheme.accent` 图标 + 16% 强调色底，玻璃形状仍是 `OfficialGlassCircle` |
| 更多菜单 | 模式、跳页等 | `Picker` 切换「单页翻页 / 竖向连续」；「跳转到页面…」数字键盘 alert；PDF 有 `outlineRoot` 时显示「目录」sheet（可展开层级、点条目跳页） |
| 底部 | 页码 + 细进度条 | 左 `12 / 561`（12pt、等宽数字、次要色），右 4pt 细轨道 + 13pt 白底强调色描边圆点；左右 20pt 留白，上下 6/8pt |
| 标注浮层 | 选中文字后浮出高亮工具条 | 选区存在时浮出玻璃胶囊：4 个颜色圆点 + 「高亮」；手划模式浮出 4 色 + 三档线宽；橡皮模式提示「点按划线删除」+ 完成 |
| 浮层位置 | 贴近底部工具条上方、不遮正文中心 | 距安全区底 54pt 悬浮，不参与 VStack 布局，出现 / 消失不挤压页面高度 |

## 改动文件

- `Bookself/Features/PDF/PDFReaderView.swift`（重写界面）
  - 顶部玻璃工具组 + 中间书名 / 页码；底部页码 + 进度条；选区高亮条 / 手划调色板 / 橡皮提示的浮动胶囊；跳页 alert；目录 sheet；加载 / 失败状态；删除确认 alert 与阅读时长记录保持原逻辑。
  - 保留 `pdfMarks` 相关的调用路径：只调用 `controller.highlightSelection()` / `confirmDeletion()` / `pendingDeletion`，保存仍由 controller 负责。
- `Bookself/Features/PDF/PDFReaderController.swift`
  - 新增 `inkLineWidth`（三档线宽，默认仍为 0.004）、`outline`（`PDFOutlineItem` 树，加载时由 `PDFDocument.outlineRoot` 展开）、双击缩放手势、`setMode` / `toggleTool` / `clearSelection`。
  - 标注模式（手划 **和** 橡皮）统一关闭内部滚动视图 pan；退出恢复；标注模式下每次更新重新压实，避免 PDFKit 重建容器后 pan 复活。
  - 手划落盘改用 `inkLineWidth`；overlay 绘制预览同步使用当前线宽。
- `Bookself/Features/PDF/PDFKitStage.swift`
  - PDFView 背景改透明、`isOpaque = false`、`pageShadowsEnabled = true`，露出系统分组背景并启用 PDFKit 页影。
- `Bookself/Models/PDFMark.swift`
  - `PDFMarkPalette.inkLineWidths = [0.0025, 0.004, 0.008]`（细 / 标准 / 粗；中间档与历史默认值一致，旧标注可正常渲染）。

## 实现细节与取舍

- **单页 / 连续**：单页 `displayMode = .singlePage` + `usePageViewController(true)`（水平滑动、页间 16pt 间隙）；连续 `usePageViewController(false)` + `.singlePageContinuous` + 竖向。模式仍全局记忆（`PDFReadingModeStore`）。
- **标注模式禁翻页**：不只手划，橡皮也关 pan——橡皮点按删除时单指滑动不会误翻页；双指捏合是独立手势，仍可缩放。退出标注模式（再点同一工具或「完成」）立即恢复。
- **双击缩放**：仅阅读模式启用；已放大（> 适合宽度 1.35×）则回到 `autoScales`，否则放大到适合宽度约 2.4×，并用 `PDFDestination(page:at:)` 以双击点为中心。标注模式下禁用以避免和画线冲突。
- **高亮颜色**：选区浮层点颜色只改当前色，点「高亮」才落笔（避免误触直接写入）；顶部荧光笔按钮用当前色直接高亮选区，无选区时提示先选中文字。
- **线宽**：新增三档，落盘在既有 `PDFMark.lineWidth` 字段（归一化到页面宽度），schema 不变，Android 端无需改动即可读。
- **目录**：仅在 `outlineRoot` 存在时出现在更多菜单；sheet 内用 `DisclosureGroup` 展开层级，点有条目页号的节点跳页；无落点的分组标题置灰。
- **保存**：未改任何同步代码；高亮 / 手划 / 删除仍立即 `persist(includeMarks: true)`，翻页 / 退出逻辑不变。

## 验证（实际执行）

```bash
cd /Users/leo/Desktop/.bookself-wt/ios-pdf-ui
xcodebuild -project Bookself.xcodeproj -scheme Bookself -configuration Debug \
  -destination 'platform=iOS Simulator,id=338E8B41-4BDC-413F-AD40-1103763BDC6E' \
  -derivedDataPath /Users/leo/.hermes/cache/scratch/dd-ios-pdf-ui build
```

结果：`** BUILD SUCCEEDED **`。新增 / 修改的 PDF 文件无编译 warning；仅既有 `SelectableReaderText.swift` 的 `UITextItemInteraction` deprecation warning（与本次无关）。

未安装 / 未启动模拟器、未执行 `xcodebuild test`（按约束）。

## 未完成项 / 已知限制

1. **目录仅展示 PDF 自带 outline**：没有生成缩略图目录；PDF 无 outline 时菜单不显示「目录」（按需求「如果有」）。
2. **高亮不写回 PDF 文件**：仍是内存 `PDFAnnotation` 投影，持久事实是 `BookRecord.pdfMarks`（沿用原设计，不改用户原始文件）。
3. **标注模式下不翻页是刻意的**：连续模式下手划 / 橡皮时页面不能滚动，需要退出标注模式或拖底部进度条换页。
4. **进度条拖动只预览页码**：拖动过程中不实时滚动 PDF，松手才跳页（与原实现一致）。
5. **双页 / 横屏 spread**：未新增双页模式；PDFKit 的 `displayMode` 仍按单页 / 连续两档。
6. **线宽档位是固定三档**：没有连续滑杆；如需要可后续扩展。

## 需实机确认的点

1. **PDFView 透明背景的实际表现**：`backgroundColor = .clear` 在单页 pageViewController 模式下是否完全露出分组背景（个别 iOS 版本 pageVC 容器可能自带底色）；若单页模式出现非预期灰块，需要改为只对页面加白色底板。
2. **单页页影**：SwiftUI `.shadow` 作用于 UIViewRepresentable，翻页动画帧率与阴影跟随页缘的效果需要在真机确认（若不理想，可改为关闭单页页影、仅保留留白）。
3. **标注模式禁 pan 的覆盖度**：`usePageViewController` 内部滚动容器在不同 iOS 版本层级可能不同；代码在工具切换 / 模式切换 / 标注模式每次更新时都会重新禁用，但仍需在真机分别验证单页、连续模式下「手划不翻页、橡皮不翻页」。
4. **双击缩放**：在连续模式放大后 `PDFDestination` 定位是否与双击点精确对齐；以及 pageViewController 逐页缩放（PDFKit 已知行为）下的还原手感。
5. **玻璃工具组在 iOS 26 的 Liquid Glass 与 iOS 17–18 material 回退**两种外观下的对比度 / 命中区。
6. **目录 sheet**：层级较深的 PDF outline（> 12 层被截断）、中文书名截断、条目页号与跳转落点是否一致。

## 手动验收建议

1. 打开有文本层 PDF：长按选中一句话 → 底部浮出调色板 → 换颜色点「高亮」→ 顶部荧光笔点亮；退出重开高亮仍在。
2. 打开扫描件：点画笔 → 单指画线、双指缩放；切粗细 / 颜色再画；点橡皮 → 点划线 → 确认删除；全程不应翻页。
3. 单页模式左右滑动翻页、双击放大 / 还原；连续模式上下滚动、双击放大 / 还原。
4. 拖底部进度条到中间：顶部 / 底部页码实时变化，松手跳到对应页；更多 → 跳转到页面输入页码。
5. 更多 → 目录（若 PDF 有）→ 点条目跳页；更多 → 切换阅读模式保持当前页。
