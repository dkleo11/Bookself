# iOS PDF 阅读器（AGENT-IOS-PDF-READER）报告

日期：2026-12-11
分支：`feat/ios-pdf-reader`（base commit `4bbafcb`）
范围：仅 iOS `Bookself` 工程；未改 Android、未改 EPUB 阅读器的分页 / 重排逻辑、未 push。

## 结论速览

| # | 需求 | 状态 |
|---|---|---|
| 1 | 用 PDFKit 做真正的 PDF 阅读器，不再走 EPUB 文本流重排 | 已实现。新增 `Features/PDF/`，`PDFDocument` 加载本机缓存，`PDFView` 渲染；EPUB 仍走 `ReaderView`。 |
| 2 | 单页翻页 + 竖向连续两种模式，可切换并记忆 | 已实现。`displayMode = .singlePage` + `usePageViewController(true)` 横向翻页，或 `.singlePageContinuous` 竖向连续；模式存 UserDefaults（全局，见取舍）。 |
| 3 | 顶部返回 / 标题 / 页码，底部可拖动页码进度条 | 已实现。进度条只用轨道局部坐标 clamp 0…1，不经过 EPUB 的页面 / 版心坐标换算。 |
| 4a | 文本层 PDF：选中文本 → 高亮 | 已实现。`PDFView.currentSelection` / `selectionsByLine()` → `PDFAnnotation(.highlight)`，默认黄色 `#FFD54F`。 |
| 4b | 扫描件无文本层：手指自由划线 | 已实现。`PDFPageOverlayViewProvider` 每页挂透明 overlay，`UIPanGestureRecognizer` 采集折线。 |
| 4c | 打开时叠层恢复已有标注，可删除 | 已实现。高亮投影为 PDFAnnotation，手划由 overlay 绘制；新增「橡皮」工具，点按命中标注后二次确认删除。 |
| 5 | `BookRecord.pdfMarks` schema 与双端一致 | 已实现。Optional 字段，元素字段与约定一致；坐标归一化 0…1、`page` 0-based。 |
| 6 | 进度复用 ReaderSyncCoordinator，标注变更也同步 | 已实现。当前服务器书的保存走 `enqueueReaderSave`（内部 `performReaderSave`），标注变更立即保存；打开沿用服务器记录优先。 |
| 7 | 详情页 PDF 分流到新阅读器 | 已实现。`BookDetailView` 的「继续阅读 / 阅读 / 重新阅读」按 `book.format == .pdf` 分流；EPUB 不变、详情页样式未改。 |

## 实现范围与关键设计

### 新增文件

- `Bookself/Models/PDFMark.swift`
  - `PDFMark` / `PDFMarkKind` / `PDFMarkRect` / `PDFMarkPoint`，自定义 Codable：`createdAt` 固定写 ISO-8601 秒级字符串（与 BookRecord 日期口径一致，Android 可 `Instant.parse`）。
  - `PDFMarkGeometry`：归一化坐标 ↔ PDF 页面坐标互逆换算、y 翻转、clamp、点到折线距离、命中测试。
  - `PDFReaderProgress`：`record.page (1-based)` ↔ `pageIndex (0-based)`、`progress = (pageIndex + 1) / pageCount`、进度条 fraction ↔ 页索引（局部坐标 clamp）。
  - `PDFReadingMode` / `PDFReadingModeStore` / `PDFReaderTool` / `PDFMarkPalette`。
- `Bookself/Features/PDF/PDFReaderController.swift`
  - 文档加载（后台 `PDFDocument(url:)`）、记录读取 / 恢复、页码跟踪、模式与工具状态、划线增删、保存接线。
  - `PDFInkOverlayProvider`（`PDFPageOverlayViewProvider`）与 `PDFInkOverlayView`：按页叠层，手指画折线；归一化点经「页面坐标 → PDFView → overlay」三级换算，缩放 / 滚动 / 旋转时笔画跟随页面。
- `Bookself/Features/PDF/PDFKitStage.swift`
  - `UIViewRepresentable` 容器，只负责把 `PDFView` 挂进层级；所有配置在 controller。
- `Bookself/Features/PDF/PDFReaderView.swift`
  - 顶部：返回、书名、当前页 / 总页数、模式切换按钮。
  - 底部：工具切换（阅读 / 手划 / 橡皮）、颜色 swatch、页码进度条（可拖 / 可点跳页）。
  - 选中文本后出现「高亮选中文字」按钮；删除确认 alert；加载 / 失败状态；阅读时长计入 `ReadingPlan`。
- `BookselfTests/PDFMarkTests.swift`
  - schema 编解码、旧数据无 `pdfMarks` 可解码、坐标互逆、clamp、页码 / 进度换算、整组标注合并收敛、删除后空数组、命中测试。**已编译，未执行**（见验证方式）。

### 修改文件

- `Bookself/Services/SidecarStore.swift`
  - `BookRecord` 新增 `var pdfMarks: [PDFMark]? = nil`（Optional，旧侧车可解码、旧客户端忽略未知键）。
  - `merged(local:remote:)` 新增 PDF 划线合并：**整组按 `updatedAt` LWW**，同秒按内容签名确定性裁决。理由与代价见风险 2。
  - `collectionsEqual` 纳入 `pdfMarks`，保证「只加了一条划线」也会被同步 planner 视为 body 变化；`hasNoCollections` / `isEmptyBody` 纳入 `pdfMarks`，只有划线的记录不会被当成空记录。
- `Bookself/Services/ReaderSyncCoordinator.swift`
  - 冲突面板摘要增加「N 处 PDF 划线」。
- `Bookself/Features/Detail/BookDetailView.swift`
  - `fullScreenCover` 按 `current.format == .pdf` 选 `PDFReaderView`，否则 `ReaderView`；详情页其余样式 / 下载逻辑未动。
- `Bookself.xcodeproj/project.pbxproj`
  - 新增 `Models/PDFMark.swift`、`Features/PDF/` 分组与 3 个文件、测试 target 的 `PDFMarkTests.swift`。

### 交互与模式取舍

- 阅读模式默认「竖向连续」（PDF 最常见阅读姿势），用户切换后**全局记忆**（`bookself.pdf.readingMode`）。按书存会让换书时被强行改回默认，与「字号」这类显示偏好不一致。
- 手划模式为了拿到单指拖动，会暂时关闭 PDFView 内部滚动视图的 `panGestureRecognizer`：单指画线、双指捏合缩放仍可用；要翻页 / 滚动请切回「阅读」工具（或拖底部进度条）。这是刻意的模式隔离，避免「想画线却翻页」。
- 删除用单独的「橡皮」工具点按命中（高亮矩形 / 手划折线容差命中）后弹确认框。没有做「阅读模式下长按删除」：PDFKit 的长按同时承担文本选择，二者抢手势会让正常选中文字误删标注。

### 数据 schema（与 Android 约定一致）

`BookRecord` 新增（Optional，旧 JSON 缺键 → nil，编码 nil 时省略键）：

```json
"pdfMarks": [
  {
    "id": "uuid",
    "page": 0,
    "type": "highlight",
    "color": "#FFD54F",
    "text": "可选选中文字",
    "rects": [{"x": 0.1, "y": 0.2, "w": 0.3, "h": 0.05}],
    "points": [],
    "lineWidth": 0.004,
    "createdAt": "2026-12-11T04:05:06Z"
  }
]
```

- `page`：0-based PDF 页索引。
- 坐标：x/y/w/h、points 全部归一化到页面宽高 `0…1`；**约定原点为页面左上角、y 向下**（iOS PDFKit 原生 y 向上，入库前统一翻转，详见 `PDFMarkGeometry`）。
- `highlight` 用 `rects`（按文本行拆成多个矩形）；`ink` 用 `points` 折线；`lineWidth` 归一化到页面宽度（默认 0.004）。
- 删除全部划线后写 `[]`（而非 nil），让「清空」也能随记录 LWW 同步；旧客户端仍按未知键忽略。
- 高亮**不写进 PDF 文件本身**，只在内存 `PDFPage` 上投影；持久事实是侧车 `pdfMarks`（因此其他 App 打开原 PDF 看不到划线，属预期）。

### 同步接线

- 打开书：`ReaderSyncCoordinator.loadReadingRecord(for:)`（沿用既有「服务器记录优先 / pending 合并集合」逻辑），恢复 `page` / `progress` / `pdfMarks`。
- 保存进度：`record.page = pageIndex + 1`，`record.progress = (pageIndex + 1) / pageCount`，`locator = "pdf:<page>"`。
  - 当前服务器书：`ReaderSyncCoordinator.enqueueReaderSave(book:mutate:)` → 内部 `performReaderSave` 先落本机 pending、再读远端合并、失败留待重试。
  - 本机书 / 服务器未配置回退 / 归属其它 profile 的服务器书：直接走该书自己的 `RecordRoute.backend` 串行写入（与 ReaderView 的 fallback 口径一致）。
- 翻页：本机书 600ms 防抖直写；服务器书只在退出 / 进后台 / 标注变更时写，避免每翻一页一次 SMB 往返（与 EPUB 阅读器一致）。
- 标注：新增 / 删除 / 高亮后立即保存（`includeMarks: true`），并更新书库卡片进度。
- 打开即退出、没有任何翻页或标注时不写记录，避免用打开时的旧标注盖掉另一台设备的新标注。

## 验证方式（实际执行）

1. App 构建（用户指定命令）：

```bash
cd /Users/leo/Desktop/.bookself-wt/ios-pdf-reader
xcodebuild -project Bookself.xcodeproj -scheme Bookself -configuration Debug \
  -destination 'platform=iOS Simulator,id=338E8B41-4BDC-413F-AD40-1103763BDC6E' \
  -derivedDataPath /Users/leo/.hermes/cache/scratch/dd-ios-pdf build
```

结果：`** BUILD SUCCEEDED **`。新增 PDF 文件无 warning（仅既有工程里的 deprecation warning）。

2. 测试 target 仅编译（不启动模拟器、不执行测试）：

```bash
xcodebuild -project Bookself.xcodeproj -scheme Bookself -configuration Debug \
  -destination 'platform=iOS Simulator,id=338E8B41-4BDC-413F-AD40-1103763BDC6E' \
  -derivedDataPath /Users/leo/.hermes/cache/scratch/dd-ios-pdf build-for-testing
```

结果：`** TEST BUILD SUCCEEDED **`（含 `BookselfTests/PDFMarkTests.swift`）。
按约束**未执行** `xcodebuild test`、未启动 / 安装模拟器；`PDFMarkTests` 的正确性尚未在模拟器上跑过。

3. `plutil -lint Bookself.xcodeproj/project.pbxproj`：`OK`。

## 未完成项 / 已知限制

1. **没有真机 / 模拟器 UI 实跑**（约束：模拟器由主控统一使用）。以下只能靠代码审查 + 编译保证，未获得运行时证据：
   - 单页 pageViewController 与连续模式切换后的实际手势 / 缩放行为；
   - 手划 overlay 与 PDFView 内部手势共存（尤其是铅笔 / 双指缩放）；
   - 高亮 PDFAnnotation 视觉透明度、橡皮命中容差的手感。
2. 测试已写到 `BookselfTests/PDFMarkTests.swift`，但未执行（约束禁止 `xcodebuild test`）。
3. 没有标注列表 / 单条标注跳转 / 导出、没有划线备注；删除只支持橡皮工具点按（未做长按删除，原因见上）。
4. 没有自动检测「是否有文本层」来隐藏手划工具：两种工具始终可用；无文本层时选中文字自然不可用，提示用户改手划。
5. 未实现「翻页时实时上传服务器」（沿用 EPUB 的退出 / 后台批量写），极端情况下 App 被系统强杀可能丢失最后一段未落盘进度；本机书有 600ms 防抖直写，风险更低。
6. iOS 侧 schema 已就绪，但 Android 尚未实现 `PDFMark`；跨端同步当前只在 iOS 设备之间完整（见风险 1）。

## 风险

1. **旧 Android 客户端会丢 `pdfMarks`**：Android `BookRecord` 目前没有该字段，`ignoreUnknownKeys` 能读入但不保留；一旦 Android 为了写进度而重写整条记录，`pdfMarks` 会被丢弃。需要 Android 端加同名字段并纳入合并（字段已按约定命名，iOS 无需再改）。在此之前，PDF 划线跨端只在 iOS 之间同步。
2. **整组 LWW 而非逐条并集**：`PDFMark` schema 没有删除墓碑，逐条并集会让删除立刻复活；因此选「整组按记录 `updatedAt` 取较新的一份」。代价是两台设备**同时**给同一本书划线时，以最后一次保存为准，可能丢并发新增的标注；删除则能正确传播。若后续要改成逐条并集，需要给双端加删除墓碑（例如在 schema 里新增可忽略的 tombstone 集合），本次未擅自扩展 schema。
3. **坐标原点约定是新契约**：本次首次落地「页面左上角、y 向下」的归一化约定；Android 实现必须采用同一约定，否则高亮 / 手划会上下翻转。`PDFMarkGeometry` 的测试锁定了 iOS 侧互逆与翻转。
4. **cropBox ≠ mediaBox 的 PDF**：高亮使用 `PDFPage.bounds(for: .mediaBox)` 归一化；绝大多数 PDF 两者一致，但裁剪过页面的文件可能有细微偏移。手划 overlay 走 PDFView 坐标转换，缩放 / 旋转鲁棒，但跨端原点仍是同一约定。需要在真实裁剪 PDF 上抽查。
5. **PDFKit pageViewController 的缩放是逐页的**：Apple 文档说明 pageViewController 布局下 `scaleFactor` 只影响当前页、后续页忽略；当前实现默认 `autoScales`（适合宽度），没有额外补偿。捏合缩放可用，但跨页缩放状态不连续，属 PDFKit 行为。
6. **高亮只存在于内存投影**：换设备靠侧车记录恢复；如果把同一 PDF 文件拷给其他阅读器，看不到划线（未写回文件，避免改动用户原始文件）。
7. **手划模式禁用单指滚动**：这是为了可靠画线做的取舍；用户需要切回「阅读」工具才能滚动翻页，或在手划模式下用底部进度条跳页。

## 手动验收建议（给主控）

1. 打开一本**有文本层**的 PDF：单页 / 连续各读几页 → 切模式应保持当前页；长按选中一句话 → 点「高亮选中文字」→ 黄色高亮出现；退出重开应恢复。
2. 打开一本**扫描件** PDF：切到「手划」→ 单指画折线 → 松手后线条保留；橡皮点按线条 → 确认删除。
3. 服务器书：改几页 / 加一条划线后退出 → 服务器 `.bookself/records/<bookKey>.json` 应出现 `page`、`progress` 与 `pdfMarks`；另一台 iOS 设备重开应看到同一页与同一条划线。
4. 拖动底部进度条到中间 → 松手跳到对应页；顶部页码与底部「第 x 页 · 共 y 页」一致。
5. 打开书后立即返回（不翻页、不划线）→ 记录 `updatedAt` 不应被刷新（避免覆盖另一端标注）。
