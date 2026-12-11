# iOS 阅读器进度条拖动落点修复报告

分支：`fix/ios-scrub-progress`（worktree `/Users/leo/Desktop/.bookself-wt/ios-scrub`，基线 `6e13ede`）
范围：仅 `ReaderView.swift`、`ReaderPageLogic.swift`、`BookselfTests/ReaderPageLogicTests.swift`（无新增源文件，未跑 xcodegen）。

## 根因

**手势落点用的是整页坐标，分母却只有进度条轨道宽度。**

页脚命中层是独立的一层透明视图，靠 `.position(x:y:)` 放到轨道位置：

```swift
Color.clear
    .frame(width: box.scrubHitRect.width, height: box.scrubHitRect.height)
    .position(x: box.scrubHitRect.midX, y: box.scrubHitRect.midY)
    .gesture(scrubGesture(trackWidth: box.trackRect.width))   // 旧实现
```

SwiftUI 的 `.position` 返回的是一个**铺满父容器**的包装视图，真正被摆在指定点上的是里面的子视图。`.gesture` 又挂在 `.position` 之后，所以 `DragGesture(coordinateSpace: .local)` 的 `location.x` 是**页脚/整页的局部坐标**（0…pageWidth），不是命中小层的 0…trackWidth。旧代码直接：

```swift
scrubFraction = min(max(Double(value.location.x / width), 0), 1)  // width = trackWidth
```

于是分子是页面横坐标、分母是 210pt 的轨道宽：

- iPhone 竖屏（页宽约 390）：`trackWidth = min(210, 390 - 两侧预留)` = 210，`trackRect.minX = (390-210)/2 = 90`。手指按在可见轨道中点上 `location.x ≈ 195`，旧公式已经是 `195 / 210 ≈ 0.93`（0 基第 185 页，即第 186 / 200 页）；只要再向右拖 15pt，`location.x ≥ 210` → 比例 ≥ 1 → `scrubTargetIndex` 夹到最后一页。这正是「按住向右拖直接跳到 100%」。
- 向左拖之所以「基本正常」：起点已经在 0.93 附近，向左移动时比例单调下降，页号确实往回走，只是整体偏移（按在轨道最左端仍会落到约 43% 而不是 0），所以看起来能用。
- iPad 横屏双页：`pageSize.width ≈ 1024`，轨道仍 210 居中，`trackRect.minX ≈ 407`。命中区里任何落点的 `location.x` 都 ≥ 407，旧公式恒 ≥ 1.94 → 夹成 1。也就是说 iPad 上**每一次拖动都会提交到全书最后一页**，比 iPhone 更严重。

`ReaderPageLayout.Box` 里的 `trackRect` / `scrubHitRect` 都是页面坐标（与 `.position` 使用的坐标同源），命中区横向与轨道完全对齐（`x = trackRect.minX`、`width = trackRect.width`），所以正确的换算只需把落点减去 `trackRect.minX` 再除以 `trackRect.width`。

## 改动

1. `Bookself/Features/Reader/ReaderPageLogic.swift`
   - 新增纯函数 `scrubFraction(locationX:trackMinX:trackWidth:)`：`(locationX - trackMinX) / trackWidth`，夹到 `0...1`；非有限值 / 宽度 ≤ 0 返回 0（不产生 NaN）。
   - 新增 `scrubCoordinateSpaceName`（`"readerFooter"`），页脚命名坐标空间与手势共用，避免字符串各写一份。
2. `Bookself/Features/Reader/ReaderView.swift`
   - `footer(spread:box:)` 的页脚 `ZStack` 在 `.frame(pageSize)` 之后加 `.coordinateSpace(name: ReaderPageLogic.scrubCoordinateSpaceName)`：命名空间的原点就是页脚左上角，与 `Box.trackRect` 的坐标系一致（页脚内所有 `.position` 视觉本来就用这套坐标，轨道显示正确即证明两者同源）。
   - `scrubGesture` 改为接收 `trackRect`，`DragGesture(minimumDistance: 8, coordinateSpace: .named(...))`；不再依赖 `.local` 的隐式语义。
   - `handleScrubChanged` 改用 `ReaderPageLogic.scrubFraction(locationX: value.location.x, trackMinX: trackRect.minX, trackWidth: trackRect.width)`；`handleScrubEnded` 去掉不再使用的 `trackWidth` 参数（审查后修复又传入 `trackRect` 做 0 宽 guard，见下）。
   - 竖滑取消（`shouldCancelScrub`）、12pt 起手判定（`shouldBeginScrub`）、拖动中预览页号/章节、松手才 `commitScrub`、VoiceOver adjustable、起手位置绝对定位（按在哪里，拖动预览就从哪里起算；**不是点击定位**）的语义全部保持不变；没有改用 `translation`。
3. `BookselfTests/ReaderPageLogicTests.swift`
   - 新增 4 条单测（见下）。

## 单测

| 测试 | 覆盖 |
| --- | --- |
| `testScrubFractionMapsTrackEndsToZeroAndOne` | 轨道左偏移为 0 时：location 0 / 中点 / 右端 → 0 / 0.5 / 1 |
| `testScrubFractionSubtractsCenteredTrackOriginOnPhone` | iPhone 390pt 页宽、轨道 210 居中（minX 90）：90→0、195→0.5、300→1；中点右拖 12pt 只落到第 112 页（0 基 111），不是最后一页；右端仍能直达最后一页 |
| `testScrubFractionSubtractsSpreadTrackOrigin` | iPad 横屏 1024pt、轨道 minX 407：407→0、512→0.5、617→1 |
| `testScrubFractionClampsOutsideTrackAndDegenerateWidth` | 左右越界夹到 0/1；`trackWidth = 0`、`location = NaN`、`trackMinX = ∞` 都返回 0 |

另外用独立 Swift 脚本（直接编译生产文件 `ReaderLocator.swift` + `ReaderPageLogic.swift`，不启动模拟器）执行同一组用例：17 项全部 PASS（含手机/双页端点、中点、越界、退化值），并确认旧公式在中点已是第 186 页（0 基 185），复现「再往右一点就结尾」。

## 编译验证（真实输出）

命令：

```sh
cd /Users/leo/Desktop/.bookself-wt/ios-scrub && \
xcodebuild -project Bookself.xcodeproj -scheme Bookself -configuration Debug \
  -destination 'generic/platform=iOS Simulator' -derivedDataPath /tmp/dd-ios-scrub \
  build-for-testing CODE_SIGNING_ALLOWED=NO
```

结果：`exit=0`，日志末行 **`** TEST BUILD SUCCEEDED **`**；全量日志中 `error:` 0 条、`warning:` 0 条（app 与 `BookselfTests` 均编译并完成 `build-for-testing`）。未 boot 模拟器、未执行 `xcodebuild test`（按约定由审查阶段跑）。

## 审查后修复（对应 `docs/REVIEW-IOS-SCRUB.md` 的 P2-3）

- `ReaderView.handleScrubChanged` 在最前面加 `guard trackRect.width.isFinite, trackRect.width > 0`：旋转 / 首布局瞬间 0 宽时直接忽略本次拖动，不设置 `scrubFraction` / `scrubPrePage`，也不进入预览；若拖动中途宽度归零，同时清掉预览状态。
- `handleScrubEnded` 改为接收 `trackRect`，提交前同样 `guard trackRect.width > 0`：0 宽时只清理状态、绝不调用 `commitScrub`，避免把纯函数的 0 兜底当成 0% 而误跳首页。
- `ReaderPageLogicTests` 新增 `testDegenerateTrackWidthReturnsZeroButCallerMustNotCommit`：锁住纯函数 0 兜底返回 0 的契约，并在注释中明确真正的「不提交」由 View 层 guard 保证（纯测试无法直接调用 View 私有方法）。

## 遗留风险

- **视图接线只能靠真机手拖验收**：自动化测试只覆盖 `ReaderPageLogic.scrubFraction` 纯函数，锁不住 `handleScrubChanged` 是否真的传入 `trackRect`、是否保持 `.named(readerFooter)` 坐标空间；合并前仍需在 iPhone 竖屏 + iPad 横屏双页各拖一次（预期：轨道最左 0、最右 1、中点 0.5，右拖 12pt 只到中间页）。若要长期防回归需另加 XCUITest。
- 本阶段只做了编译与纯逻辑执行，**没有在真机/模拟器上做手势回放**；命名坐标空间的最终触感需审查阶段在 iPhone 竖屏 + iPad 横屏双页各拖一次确认（预期：轨道最左 0、最右 1、中点 0.5）。
- 落点仍取 `value.location`（绝对位置），首次 `onChanged` 在移动 8pt 后触发，因此起手 8pt 内的轻微位移不会影响落点；这是「**起手位置绝对定位**」语义，不是「点击轨道定位」——纯点击（位移 < 8pt）在本次修复前后都不会跳页，若产品要求点击跳页需另加 tap 手势。
- **0 宽已 guard**：`trackWidth <= 0` / 非有限值在 View 层 `handleScrubChanged` / `handleScrubEnded` 被忽略，不会开始预览、不会提交；纯函数返回 0 仅作数值安全兜底，不再存在「0 宽松手误跳首页」的路径。
- 若未来页脚被放到与 `Box.pageSize` 不同的容器尺寸里，`coordinateSpace` 仍以页脚自身 frame 为原点，而 `trackRect` 按 `Box.pageSize` 计算；当前调用点两者严格相等（`footer(...).frame(pageSize)` 直接铺在整页 ZStack 上）。若改版式，需要保持这个约束。
- RTL 书写方向下进度条仍按几何左→右映射（与现有视觉/Android 口径一致），本次未改变镜像语义。

## 松手提交预览页修复（第二次，基线 `005ad12`）

### 根因

**预览落点与提交落点各自重算，最后一帧到 `onEnded` 之间的微小位移会跨页。**

- 轨道宽 210pt、书 637 页时，1pt ≈ 3.03 页（637 ÷ 210）。用户实测预览停在第 299 页、松手跳到第 304 页：相差 5 页 ≈ 1.65pt。
- 旧实现 `pageLabelText` / `spreadScrubHint` / `footerPageLabelText` 每次渲染都用 `scrubFraction` 调 `scrubTargetIndex` 重算预览页；`handleScrubEnded` 又拿抬手坐标对应的 `fraction` 重算一次提交页。SwiftUI 最后一帧 `onChanged` 的手势采样与 `onEnded` 的最终坐标之间只要差 1–2pt，提交页就会比页脚显示的页码多 3–6 页，没有任何「所见即所得」保证。

### 改动

1. `Bookself/Features/Reader/ReaderView.swift`
   - 新增 `@State private var scrubPreviewTarget: Int?`：`handleScrubChanged` 每帧只算一次 `ReaderPageLogic.scrubTargetIndex(fraction:pageCount:)`，与 `scrubFraction` 同时写入。
   - `pageLabelText`、`footerPageLabelText(spread:)`、`spreadScrubHint` 全部改为只读 `scrubPreviewTarget`，不再各自重算；页脚显示的页码就是将要提交的页。
   - `handleScrubEnded` 快照 `scrubPreviewTarget` / `scrubPrePage` 后清空全部状态（含 preview target），用 `scrubPreviewTarget` 提交；抬手坐标只作为「预览未建立时」的兜底候选。
   - `commitScrub` 改为 `commitScrub(target:prePage:)`；VoiceOver adjustable 先按 fraction 调 `scrubCommitTarget(previewTarget: nil, ...)` 再传入同一入口。
   - 保留：0 宽 guard（进入/途中/松手三处，并同时清 preview target）、竖滑取消、12pt 起手判定、松手才翻页、回跳栈。
2. `Bookself/Features/Reader/ReaderPageLogic.swift`
   - 新增纯函数 `scrubCommitTarget(previewTarget:endFraction:pageCount:)`：预览 target 存在时原样提交（按页数夹紧）；只有预览未建立（VoiceOver）才用 fraction 兜底。
   - 新增 `scrubEndJitterTolerance = 0.005`（0.5% 轨道宽，210pt ≈ 1.05pt）与 `scrubEndDeltaIsJitter`：抬手位移在阈值内视为抖动，连兜底候选都不保留。
3. `BookselfTests/ReaderPageLogicTests.swift`
   - `testScrubCommitTargetKeepsFrozenPreviewAcrossEndJitter`：637 页 / 210pt 轨道，1.5pt 抬手位移会把裸 fraction 从第 299 页推到第 304 页（0 基 298 → 303），固化 target 仍提交 298，页脚标签即 `299 / 637`。
   - `testScrubEndJitterToleranceCoversAboutOnePointOnPhoneTrack`：0.5% = 1.05pt，0.5pt 算抖动、1.5pt 不算，且提交页仍取预览 target。
   - `testScrubCommitTargetFallsBackToFractionWithoutPreview`：VoiceOver 无预览时的 fraction 兜底与夹紧、非法值不提交。

### 编译验证

命令：

```sh
cd /Users/leo/Desktop/.bookself-wt/ios-scrub && \
xcodebuild -project Bookself.xcodeproj -scheme Bookself -configuration Debug \
  -destination 'generic/platform=iOS Simulator' -derivedDataPath /tmp/dd-ios-scrub-fix2 \
  build-for-testing CODE_SIGNING_ALLOWED=NO
```

结果：`exit=0`，末行 **`** TEST BUILD SUCCEEDED **`**；生产代码与 `BookselfTests` 均编译通过。按约定未 boot 模拟器、未执行 `xcodebuild test`（用户正在使用模拟器）。

### 遗留风险

- 仍是视图接线，纯逻辑测试锁不住 `handleScrubChanged` 是否真的每帧写 `scrubPreviewTarget`；需在真机 / 模拟器上拖一次确认页脚页码与松手落页严格一致（预期预览 299 → 提交 299）。
- 预览页与松手页现在强绑定：手指在最后一帧后大幅移动（超过 0.5% 轨道宽）也不会改变提交页。这是「所见即所得」的产品取舍；若未来希望松手位置优先，需要重新引入明确的松手重算路径并单独验收。

## 进度条拖动会话互斥与命中区扩大（第三次，基线 `a89b2b6`）

### 根因

1. **两个手势同时识别，scrub 被翻页状态卡死。** 页脚命中层的 `DragGesture(minimumDistance: 8)`
   与 `pageDeck` 的 `.simultaneousGesture(DragGesture(minimumDistance: 12))` 会同时进入识别：
   横向超过 12pt 后 `handleDragChanged` 调 `beginTurn`，把 `isTurning` / `isSettling` 置位；
   `handleScrubChanged` 开头的 `guard !isTurning, !isSettling` 从此每帧直接 return，
   预览停止、松手提交失败——用户感受就是「拖着拖着自动松开」。
2. **命中层太窄。** 透明层只有 30pt 高、宽度等于 210pt 轨道；手指向上进入正文或左右滑出
   轨道后离开命中层，正文 `UITextView` 的手势链还可能抢走触摸，拖动随即中断。

### 改动

1. `ReaderView.swift`
   - 新增 `@State private var scrubSessionActive`：`handleScrubChanged` 在 `shouldBeginScrub`
     通过、写 `scrubFraction` 的同一帧置 true；`handleScrubEnded` 入口立即置 false；
     0 宽轨道防御分支也清零。
   - `handleDragChanged` / `handleDragEnded` 开头走
     `ReaderPageLogic.pageDeckDragAllowed(scrubSessionActive:scrubFraction:)`，会话或预览存在时
     翻页手势完全不动作，不 `beginTurn`、不置 `isTurning` / `isSettling`。
   - 另加「起点在进度条命中带内」guard，覆盖 scrub 尚未到 12pt、pageDeck 已到 12pt 的同一帧竞态。
   - 页脚命中层改用 `scrubHitLayerRect`（整页宽）与 `scrubHitRects` 分段形状；落点仍由
     `scrubFraction(locationX:trackMinX:trackWidth:)` 换算并 clamp `0...1`。
   - `handleTap` 增加页脚带 guard：整页宽命中带内的轻点不再触发 1/6 翻页或切工具栏，
     避免点进度条 / 页脚空白误翻页；回跳与更多按钮仍由上层按钮处理。
2. `ReaderPageLogic.swift`
   - `scrubHitHeight` 30 → 48（高于 44pt 触控基线）。
   - `scrubHitRect` 保留为与轨道同宽的核心矩形，继续受 `textRect.maxY + 8` 与
     `bottomAnchor - 4` 约束，供 `violations` 与独立校验脚本直接断言。
   - 新增 `scrubHitLayerRect`（x=0、width=`pageSize.width`）与 `scrubHitRects`
     （整页宽扣掉左右两个 44pt 按钮竖条的三段），实际命中层用分段形状，
     不盖住回跳 / 更多按钮。
   - 新增纯函数 `pageDeckDragAllowed(scrubSessionActive:scrubFraction:)`。
3. `SelectableReaderText.swift`
   - 新增 `interactionEnabled: Bool = true`；`makeUIView` / `updateUIView` 设置
     `textView.isUserInteractionEnabled = interactionEnabled`。
   - `ReaderView.pageText` 传入 `scrubFraction == nil && !scrubSessionActive`：只在拖动期间
     关闭正文触摸，松手立即恢复；非拖动时长按选字 / 标注 / 链接路径不变。

### 测试与编译验证

- `ReaderPageLogicTests` 新增：
  - `testScrubHitAreaSpansPageAndAvoidsTextAndButtons`：iPhone 竖屏、iPhone SE、iPad 双页、
    铺满安全区四种版式，断言命中层整页宽 / 48pt、不侵入正文、不越出内容底边、
    分段不压左右按钮、`violations` 为空。
  - `testPageDeckDragIsBlockedWhileScrubSessionIsActive`：纯逻辑锁定会话 / 预览存在时
    翻页手势一律拒绝，普通翻页不受影响。
- `./ReaderLogicVerify/run.sh`：`ALL PASS (149 checks)`。
- 编译：
  `xcodebuild … -destination 'generic/platform=iOS Simulator' -derivedDataPath /tmp/dd-ios-scrub-fix3 build-for-testing CODE_SIGNING_ALLOWED=NO`
  → `** TEST BUILD SUCCEEDED **`（App 与 `BookselfTests` 均编译通过）。
- 按约定未执行 `xcodebuild test`（模拟器正被用户占用），新增 XCTest 只完成编译；
  iPhone 竖屏 / iPad 横屏双页的手拖验收仍需用户空闲时补做。

### 已知边界

- 48pt 命中带受 `textRect.maxY + 8` 约束，常见版式里主要向轨道下方扩展；手指继续向上进入
  正文时的连续性由「拖动期间关闭正文交互 + 翻页手势互斥」保证，命中带本身不压正文。
- 整页宽命中层在按钮处留空：按钮点击优先级与视觉位置不变。
- 真机手势识别顺序仍建议手拖确认：轨道任意位置起手可拖、向上移入正文不断、松手只跳一次预览页。

