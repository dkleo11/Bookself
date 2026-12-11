# iOS PDF 交互修复报告

- 分支：`fix/ios-pdf-interact`（base `a7d1b55`）
- 范围：`Bookself/Features/PDF/`、`Bookself/Models/PDFMark.swift`
- 日期：2026-12-11
- 验证：仅执行 Debug 模拟器构建（按要求未安装 / 未启动模拟器、未跑 test）

## 1. 结论

用户实测反馈的三项都已落到代码：

1. **沉浸阅读**：单击阅读页切换顶栏 + 底栏（0.2s 淡入淡出）；有文本选中时这一下只取消选择；双击缩放优先；自由划线 / 橡皮模式下单击不切面板。
2. **工具语义拆分**：顶栏固定三工具「文字划线（荧光笔）」「自由划线（画笔）」「橡皮」，语义互斥，点同一按钮再次点退出；不再有第二个“高亮”语义重复按钮。
3. **手划可靠性**：补上 PDFKit 的 `isInMarkupMode`（overlay 手势能被 hit-test 到）、在所有布局变化后重新压住 PDFView 内部 pan / 长按 / 滚动、overlay 增加 pan delegate 与实时 `CAShapeLayer`、每笔结束都 `addInkMark → persist`。根因与修法见第 4 节。

构建：`** BUILD SUCCEEDED **`（命令见第 7 节）。

## 2. 改动文件

| 文件 | 改动 |
| --- | --- |
| `Bookself/Models/PDFMark.swift` | `PDFReaderTool` 增加 `.text`（文字划线）；标题 / 图标 / 无障碍提示拆分清楚 |
| `Bookself/Features/PDF/PDFKitStage.swift` | 新增 `BookselfPDFView` 子类：`layoutSubviews` 回调，用于 PDFKit 重建内部视图后重新压手势 |
| `Bookself/Features/PDF/PDFReaderController.swift` | 沉浸状态 / 单击手势 / 内部手势依赖、`isInMarkupMode`、内部 pan/long-press 抑制与恢复、overlay 状态重应用、实时预览层、手划提交与落盘 |
| `Bookself/Features/PDF/PDFReaderView.swift` | 顶栏三工具、沉浸布局（隐藏顶/底栏与浮动工具、去留白、隐藏状态栏）、文字划线提示胶囊 |

未改 EPUB、阅读记录同步、Android、服务器协议。

## 3. 沉浸阅读实现

- **单击切换**：在 `attach` 里给 `PDFView` 增加单击 `UITapGestureRecognizer`，并在 `configure` 里按工具启停。
  - `PDFReaderController.swift:268-274`：单击创建；`singleTap.require(toFail: doubleTap)` 让双击优先。
  - `PDFReaderController.swift:526-540`：`handleReaderTap`；有文本选中时 `clearSelection()` 后直接返回，不切面板。
  - `PDFReaderController.swift:966-976`：`gestureRecognizer(_:shouldReceive:)` 在**触摸按下时**快照“是否已有选区”。PDFKit 自己也可能在 tap 回调前清掉选区，快照保证“有选区的这一下只取消选择”。
  - `PDFReaderController.swift:393-407`：把 PDFView 自身的内置单击（链接）与子视图里的双击（选词）登记为单击的失败依赖；`wireSingleTapDependencies` 在 configure 和每次 layout 后补登记。
- **与双击缩放共存**：双击缩放仍只在 `.read` 执行（`PDFReaderController.swift:505-519`）；`.text` 下双击动作空转但保持启用，只用于给单击做失败依赖。
- **手写模式不切面板**：`.ink` / `.erase` 下 `singleTap.isEnabled = false`（`PDFReaderController.swift:326-330`），拖动只走 overlay 的 pan，不会触发面板切换。
- **视觉 / 布局**：`PDFReaderView.swift:37-66`
  - 顶栏 / 底栏只在 `!isChromeHidden` 时进入 VStack，隐藏时页面高度立即归还；`.transition(.opacity)` + `.animation(.easeInOut(duration: 0.2), value: isChromeHidden)`。
  - 浮动调色板 / 选区条同样在沉浸时隐藏。
  - 隐藏时 `PDFKitStage` 水平 / 垂直留白归零、`ignoresSafeArea`，并用 `.statusBarHidden(isChromeHidden)` 连状态栏一起收起。
- **保护**：`toggleTool` 进入任何工具时强制露出顶栏（`PDFReaderController.swift:644-652`）；选中文字时若处于沉浸，会自动恢复顶栏以显示「高亮」按钮（`PDFReaderController.swift:587-601`）。

## 4. 工具语义表

| 顶栏按钮 | 图标 | 模式 | 进入后行为 | 再次点同一按钮 |
| --- | --- | --- | --- | --- |
| 文字划线 | `highlighter` | `.text` | 保持 `isInMarkupMode = false`，PDFView 原生长按 / 拖动选词可用；选中文字后浮出 4 色 + 「高亮」，点高亮生成 `PDFAnnotation(.highlight)` 并立即 `persist(includeMarks: true)`；无选区时浮出「选中文字后点『高亮』」提示 + 完成 | 退出回 `.read` |
| 自由划线 | `pencil.tip` | `.ink` | `isInMarkupMode = true`，PDFKit 把每页 overlay 纳入 hit-test；overlay 接管单指拖动，PDFView 内部 pan / 长按 / 滚动全部压住（双指捏合仍走独立 pinch）；每笔结束写一条 `PDFMark(type: .ink)` 并立即 `persist` | 退出回 `.read` |
| 橡皮 | `eraser` | `.erase` | 点按命中当前页最新一条划线（`PDFMarkGeometry.hitTest`），弹「删除这处划线？」二次确认；确认后删除并 `persist` | 退出回 `.read` |

- 工具互斥：`PDFReaderView.swift:138-165` 三个按钮分别对应 `.text / .ink / .erase`，`active` 只看当前 `tool`；`selectTool` 进入 `.ink/.erase` 前清选区，进入 `.text` 时保留已有选区（`PDFReaderView.swift:464-478`）。
- 无障碍：label 为「文字划线 / 自由划线 / 橡皮」，hint 说明各自用法（`PDFReaderView.swift:139-164`、`PDFMark.swift:356-365`）。
- 浮动条：选区存在优先显示色板 + 高亮；`.text` 无选区显示提示 + 完成；`.ink` 显示色板 + 线宽；`.erase` 显示「点按划线删除」+ 完成（`PDFReaderView.swift:328-350`）。

## 5. 手划失效：根因与修法

修复前（`a7d1b55`）代码行号：

### 根因 1（最直接）：从未打开 `PDFView.isInMarkupMode`

- 旧代码：`PDFReaderController.swift:220` 设置了 `pageOverlayViewProvider`，`PDFReaderController.swift:313-321` 的 `applyToolState` 只改 `scroll.panGestureRecognizer.isEnabled`，**从未设置 `isInMarkupMode`**。
- PDFKit 公开头文件 `PDFView.h:345-347` 明确写着：
  > If YES, page overlay views will be hit tested and therefore receive gestures. If NO, PDFView will receive gestures, namely those for text selection.
- 也就是说默认（NO）时，触摸优先给 PDFView 做文本选择 / 页面手势，overlay 上的拖动只是“有时”能漏进来。这正是「手划有时画不出来」的主因：不是坐标或落盘问题，是手势根本没到 overlay。
- 修法：`PDFReaderController.swift:352-374` 在 `.ink` 时 `view.isInMarkupMode = true`，其余模式恢复 `false`；橡皮仍走 PDFView 上的点按，不开 markup hit-test。

### 根因 2：只关 pan 手势，不关 `isScrollEnabled`，且只在 SwiftUI 更新时压一次

- 旧代码：`PDFReaderController.swift:319-321` 仅 `panGestureRecognizer.isEnabled = false`；滚动视图 `isScrollEnabled` 仍为 true。压手势的调用只发生在 `configure`（旧 `:282-289`），而 `configure` 只在 SwiftUI 状态变化时执行。
- PDFKit 在**缩放、换页、单页 / 连续模式切换**时会重建内部滚动视图和手势识别器（旧代码注释自己也提到 `:284-286`）。重建后的 pan 恢复 enabled，下一次单指拖动就变回滚动 / 翻页 → 间歇性画不出。
- 修法：
  - `PDFReaderController.swift:425-464`：遍历 PDFView 自身 + 全部子视图，把内部 `UIPanGestureRecognizer` / `UILongPressGestureRecognizer` 全部禁用（排除 overlay 自己的画笔 pan 和捏合手势）；所有 `UIScrollView` 记录原值后 `isScrollEnabled = false`。
  - `PDFReaderController.swift:465-474`：退出标注模式时只恢复“我们改过且原本是开启”的条目，PDFKit 自己禁用过的保持禁用。
  - `PDFKitStage.swift:9-17` + `PDFReaderController.swift:377-380`：`BookselfPDFView.layoutSubviews` 每次布局后重新压一遍，覆盖内部视图重建。
  - `PDFReaderController.swift:1006-1023`：实现 `PDFPageOverlayViewProvider` 的可选 `willDisplayOverlayView`，新页 overlay 显示时再压一次并标记状态。

### 根因 3：overlay 的 pan 没有 delegate / 与文本选择长按竞争

- 旧代码：`PDFReaderController.swift:813-819` 只设置了 `maximumNumberOfTouches = 1`，没有 `minimumNumberOfTouches`、没有 `cancelsTouchesInView`、没有 delegate，也没有和 PDFKit 内部手势的失败关系。PDFKit 的文本选择长按 / 拖动仍然生效，慢速笔画会被选区手势抢走。
- 修法：`PDFReaderController.swift:1084-1090` 设置 `minimumNumberOfTouches = 1`、`maximumNumberOfTouches = 1`、`cancelsTouchesInView = true`、`delegate = self`；`PDFReaderController.swift:1253-1268` 的 delegate 只允许与点按 / 捏合共存，任何平移手势都不并行。

### 根因 4（覆盖 / 状态）：overlay 只在创建时应用一次工具状态

- 旧代码：`PDFReaderController.swift:751-760` 只在 `overlayViewFor` 返回时 `setDrawingEnabled(drawingEnabled)`；没有实现 `willDisplayOverlayView`。PDFKit 换页 / 缩放 / 模式切换后新出现的页 overlay、以及新出现的内部 scrollView，都不会重新应用“可画 / 禁 pan”的状态。
- 修法：实现 `willDisplayOverlayView`（`PDFReaderController.swift:1006-1023`），给 overlay 设置 `autoresizingMask`、重新 `setDrawingEnabled`，并回调 `overlayDidDisplay`（`:417-423`）补手势抑制。overlay 的实际整页尺寸由 PDFKit 的约束保证。

### 根因 5（实时预览 / 落盘）：活动笔画直接画在 `draw`，状态切换会丢笔

- 旧代码：`PDFReaderController.swift:841-856` 在 `draw(_:)` 里把 `activePoints` 和已落盘笔画混在一起画；`setDrawingEnabled(false)` 在 `:826-832` 直接清空 `activePoints`。任何工具状态重应用 / overlay 重建都可能让正在画的一笔闪空；pan 若被取消，用户也看不到预览。
- 修法：
  - `PDFReaderController.swift:1066-1081` 增加独立的 `CAShapeLayer` 实时预览层；`refreshLiveLayer`（`:1166-1185`）用归一化点重建 path，缩放 / 滚动后自动跟随。
  - `PDFReaderController.swift:1205-1249` 在 `.ended / .cancelled / .failed` 都取活动点；≥2 个点且总长度 > 0.004（页面宽度 0.4%，约 2pt）才落一笔，避免单击误触。
  - 落盘后不立刻清 live path，等本轮 `draw(_:)` 画出持久笔画后再清（`PDFReaderController.swift:1138-1141`），避免一帧空白。
  - `addInkMark` 原有 `persist(includeMarks: true)` 链路不动，每笔都会立即保存。

### 坐标与覆盖范围

- 坐标换算沿用原有正确实现：`handlePan` 用 `gesture.location(in: pdfView)`（旧 `:906`），`normalizedPoint` 用 `pdfView.convert(_, to: page)` + `PDFMarkGeometry.normalizedPoint`（旧 `:894-900`）；存盘仍是 0…1 归一化坐标，缩放 / 连续滚动 / 旋转都通过 `PDFView.convert` 反算，没有改 schema。
- overlay 的整页覆盖由 `PDFPageOverlayViewProvider` 的约束保证；新增 `autoresizingMask` 和 `willDisplay` 兜底。`overlayPoint` 只在 `bounds.width > 0` 时换算（`PDFReaderController.swift:1187-1193`），布局完成后 `layoutSubviews → refreshLiveLayer → setNeedsDisplay`（`:1117-1122`）保证首帧不丢。

## 6. 保留项

- `pdfMarks` 读写 / 合并 / 跨端同步链路未改：仍是 `PDFMark` 数组 + `persist(includeMarks: true)` + `ReaderSyncCoordinator` / `PDFRecordWriteQueue`。
- 单页横向翻页、连续竖向滚动、进度条、页码、目录、双击 / 捏合缩放、删除确认、预览式玻璃布局全部保留。
- EPUB / Android / 服务器协议未触碰。

## 7. 构建验证

```
cd /Users/leo/Desktop/.bookself-wt/ios-pdf-interact
xcodebuild -project Bookself.xcodeproj -scheme Bookself -configuration Debug \
  -destination 'platform=iOS Simulator,id=338E8B41-4BDC-413F-AD40-1103763BDC6E' \
  -derivedDataPath /Users/leo/.hermes/cache/scratch/dd-ios-pdf-interact build
```

结果：`** BUILD SUCCEEDED **`。未安装 / 未启动模拟器，未执行 test。

## 8. 实机测试清单

### 沉浸阅读

- [ ] 阅读模式单击页面：顶栏 + 底栏 0.2s 淡出；页面铺满（无上下留白 / 状态栏收起）；再单击恢复。
- [ ] 双击页面：只缩放，不切面板；连续双击放大 / 还原正常。
- [ ] 长按选中文字后单击：只取消选区，面板状态不变；再单击才切面板。
- [ ] 文字划线模式下单击空白：正常切面板；单击选区外：先取消选区。
- [ ] 自由划线 / 橡皮模式：任意拖动都不切面板；顶栏始终可见可退出。
- [ ] 单击链接 annotation：链接优先，不误切面板（通过失败依赖）。

### 工具语义

- [ ] 顶栏只有「文字划线 / 自由划线 / 橡皮」三个标注按钮，图标和 label 能区分。
- [ ] 文字划线：长按选词 → 浮出色板 + 高亮；点高亮颜色正确、退出模式后仍在；高亮可被橡皮删除。
- [ ] 自由划线：扫描件（无文本层）和文本层 PDF 都能任意画；同页画多笔、不同页画、换页回来仍在。
- [ ] 自由划线时单指只画线，不滚动 / 不翻页；双指捏合仍能缩放。
- [ ] 橡皮：点中划线弹确认；取消不删；确认后消失且重开 PDF 仍在。
- [ ] 同一按钮二次点退出；工具间直接互切；无重复“高亮”按钮。

### 手划可靠性（重点）

- [ ] 单页模式下画线正常；连续模式下画线正常。
- [ ] 先捏合放大 / 双击放大，再画线：不变成滚动，笔画位置不偏。
- [ ] 换页（单页左右翻 / 连续滚动到下一页）后立刻画：能画。
- [ ] 切换单页 ↔ 连续模式后画：能画。
- [ ] 画线中途手指稍稍停顿再继续（慢速笔画）：不被文本选择抢走。
- [ ] 页面边缘、页与页间隙附近起笔：能画且不越界错位。
- [ ] 每笔画完立即退出阅读器 / 杀进程重开：笔画仍在（本机）；服务器书在另一台设备同步后仍在。
- [ ] 连续画 20 笔，无丢笔、无实时预览残影。

### 回归

- [ ] 进度条拖动跳页、页码显示、目录跳转。
- [ ] 文本高亮跨行 / 跨页仍按行拆分，颜色可选。
- [ ] 退出 / 进后台保存进度与标注；服务器书记录同步不报错。
- [ ] 浅色 / 深色模式、横竖屏旋转、不同字号下顶栏不挤压。

## 9. 已知风险 / 未验证项

- 本次只做编译验证，**手势行为必须在真机 / 模拟器上按第 8 节逐项确认**。
- `isInMarkupMode` 的 hit-test 行为依赖 PDFKit 版本；代码已在 `willDisplayOverlayView` 与 `layoutSubviews` 两处兜底。若某些 iOS 版本 overlay 仍收不到触摸，下一步可在 `willDisplay` 中把 overlay 的父 `PDFPageView` 的 `isUserInteractionEnabled` 打开（SO 上的兼容做法），但本次未启用，避免影响文本选择。
- 自由划线时 `isScrollEnabled = false`：按 UIScrollView 语义滚动关闭不影响 pinch 缩放，但仍需实机确认双指缩放可用；若某个系统版本受影响，可改为只禁用 `panGestureRecognizer`。
- 沉浸切换会导致 PDFView 尺寸变化，单页模式的 `autoScales` 可能轻微重排缩放；实机确认阅读位置不跳页（页码不变）。
- 单击为等待双击 / 内置手势失败，会有约 0.2–0.3s 的判定延迟，属 `require(toFail:)` 的正常代价。
