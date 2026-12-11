# iOS 玻璃按钮命中区域修复报告

分支：`integration/ios-wave2`（基于 `6e3f8ff`，未 push）
范围：详情页 / 书库 / 阅读器 / 首页里「玻璃胶囊 + 圆形按钮」的点击热区。

## 1. 现象

书籍详情页的「继续阅读」胶囊，只有点中文字本身才有反应；胶囊左右两端和上下留白
全是死区。同类胶囊（「下载到本机」「标记为已读完」）、返回 / 已读圆形按钮、
书库页顶部圆钮、阅读器底部圆钮被怀疑有同样问题。

## 2. 根因

不是手势冲突，也不是按钮被遮挡，而是 **命中区域比可见控件小**：

1. `Button { } label: { … }.buttonStyle(.plain)` 的命中区由 label 自己的内容决定，
   `.frame(maxWidth: .infinity)` / `.frame(height: 50)` **只改布局，不扩命中区**。
2. label 里只有 `Text` 时，SwiftUI 只命中文字的字形框（「继续阅读」四个字那一小块）；
   只有 `Image` 时只命中符号框。这是 SwiftUI 的既定行为，不是 iOS 26 的新问题。
3. iOS 26 的 `.glassEffect(.regular…, in: Capsule())` 是**画在内容下层的 effect 层**，
   官方文档的说法是「captures the content to send to the container to render」——
   玻璃只负责渲染，本身不参与命中测试，也不会把胶囊范围「送」给 Button。
   所以玻璃画得再大，命中区仍然只是那几个字。

`BookDetailView.actionButton`（继续阅读）恰好是唯一一个**完全没写** `contentShape` 的
玻璃按钮：`Text → frame → OfficialGlassTintedCapsule`，于是命中区 = 字形框。
另外两处胶囊（下载 / 标记已读完）写了 `contentShape`，圆形按钮写了 `contentShape(Circle())`，
但它们的位置不统一（有的在玻璃之前、有的之后），语义上没法保证「命中区 = 整块玻璃」。

### 关于 `.allowsHitTesting(false)`

排查结论：**不需要、也不应该**给玻璃修饰器内部加 `allowsHitTesting(false)`。

- `.glassEffect` 的 effect 层本来就不接受命中，它没有「吞掉」点击，只是不贡献热区；
  死区的原因是 label 内容太小。
- 如果在修饰器 `body` 上关掉命中测试，会把内容（文字/图标）一起关掉，按钮直接失效。
- 旧系统回退路径 `.background(.regularMaterial, in: Capsule())` 的 background 是
  可命中的，反而**大于**内容 —— 这正是为什么这个 bug 只在 iOS 26 上被用户看到。

## 3. 修复

### 3.1 新增统一入口 `View.glassHitArea(_:)`

`Bookself/DesignSystem/OfficialGlass.swift`：

```swift
enum GlassHitShape { case capsule, circle }

extension View {
    @ViewBuilder
    func glassHitArea(_ shape: GlassHitShape) -> some View {
        switch shape {
        case .capsule: contentShape(Capsule())
        case .circle:  contentShape(Circle())
        }
    }
}
```

约定：**写在 `.modifier(OfficialGlass…)` 之后**。`contentShape` 描述的是「完成后的控件」，
写在玻璃之后命中区才等于整块玻璃；写在之前描述的是「玻璃之前的内容」，一旦将来有人在
中间插入 padding 就会又缩回去。

同文件里加了 `GlassHitGeometry.contains(_:in:shape:)` —— 与 `glassHitArea` 同一套形状
语义（胶囊/圆的内切形状，四角不算命中）的纯几何实现，供单元测试守住不变量。

### 3.2 改了哪些控件

| 文件 | 控件 | 改动 |
| --- | --- | --- |
| `Features/Detail/BookDetailView.swift` | 继续阅读（主行动胶囊 50pt） | **补** `glassHitArea(.capsule)`（本次 bug 的正主） |
| 同上 | 下载到本机（46pt 胶囊） | `contentShape` → `glassHitArea(.capsule)` |
| 同上 | 标记为已读完（46pt 胶囊） | 同上 |
| 同上 | 返回 / 已读圆钮 | `contentShape(Circle())` → `glassHitArea(.circle)` |
| `Features/Library/LibraryView.swift` | 顶部圆钮（排序 / 藏书 / 导入，`LibraryCircleButton`，同时给 Menu、Picker 当 label） | 同上 |
| 同上 | 藏书 sheet 的 32pt 关闭圆钮 | **补**整圆命中区 |
| 同上 | 空书库「重新载入」胶囊 | **补**整块胶囊命中区 |
| `Features/Reader/ReaderView.swift` | 底部圆钮 `readerCircle` / `readerGlassCircle` | `contentShape` 从玻璃之前移到之后（统一） |
| 同上 | 脚注弹窗 30pt 关闭圆钮 | **补**整圆命中区 |
| 同上 | 未下载提示里的「返回」实心胶囊 | **补**整块胶囊命中区 |
| 同上 | 阅读器菜单 `topButton`（图标 + 文字格子） | **补** `contentShape(Rectangle())`，整个格子可点 |
| 同上 | 设定面板 小 / 大 字号（各占半个胶囊） | **补** `contentShape(Rectangle())` |
| 同上 | 设定面板 翻页方式 Menu、深浅色切换、`iconButton` | **补** `contentShape(Rectangle())` |
| 同上 | 设定面板「自订」胶囊 | **补** `contentShape(Capsule())` |
| `Features/Home/HomeView.swift` | 首页空状态「重新载入」胶囊 | **补** `contentShape(Capsule())` |
| `BookselfTests/GlassHitAreaTests.swift` | 新增 8 个几何回归用例 | 见 §4 |

视觉零改动：只加了命中形状，没有改 frame、padding、颜色、材质，Liquid Glass 仍是
官方 `.glassEffect`。

### 3.3 有意没改的地方

- **Settings / 大部分列表行**：走系统 `List` + `Button`，命中区由 UIKit 负责（整行可点），
  再叠 `contentShape` 反而会和 swipeActions 打架。
- **书库网格 / 列表卡片、搜索历史行、收藏夹行**：原本就写了 `contentShape(Rectangle())`，
  位置也正确。
- **纯图标小按钮**（书库筛选胶囊里的 ×、搜索框清除 ×、菜单里的「…」）：它们本来就是
  「点图标本身」的语义，热区 ≈ 20pt；要放大到 44pt 需要改布局（会撑宽胶囊），
  属于视觉调整，不在本次「胶囊整块可点」的范围内，留作后续。

## 4. 验证

1. **构建**（要求的那条命令）：

   ```
   xcodebuild -project Bookself.xcodeproj -scheme Bookself -configuration Debug \
     -destination 'platform=iOS Simulator,id=338E8B41-4BDC-413F-AD40-1103763BDC6E' \
     -derivedDataPath /Users/leo/.hermes/cache/scratch/dd-ios-wave2 build
   → ** BUILD SUCCEEDED **（无新增 warning）
   ```

2. **测试目标可编译**（只编译不跑，未启动模拟器）：

   ```
   xcodebuild … build-for-testing
   → SwiftCompile … GlassHitAreaTests.swift (in target 'BookselfTests')
   → ** TEST BUILD SUCCEEDED **
   ```

   新测试文件通过 `xcodegen generate` 写入工程（`project.pbxproj` 只多 4 行引用）。

3. **几何回归（不需要模拟器）**：把 `OfficialGlass.swift` 里的 `GlassHitShape` +
   `GlassHitGeometry` 原样抽出来，用 `swift` 直接跑同一批断言（胶囊中线两端、上下边缘
   命中；四角不命中；竖长胶囊；44pt / 32pt 圆；零尺寸与越界点），输出
   `ALL GEOMETRY CHECKS PASSED`。

   为什么 UI 层不可单测：`contentShape` 走 SwiftUI 内部 hit-test 管线，没有可断言的
   公开 API，XCUITest 也只能验证「点到了」而无法在无模拟器环境运行。所以测试守住的是
   「命中形状覆盖整块可见玻璃」这条几何契约（`GlassHitAreaTests` 里还钉了一条
   「文字框命中区会漏掉胶囊左端」的用例，把这次 bug 的语义固化下来）。

## 5. 仍需实机确认

1. **iOS 26 真机/模拟器手点**：详情页「继续阅读」左端、右端、上下边缘各点一次；
   下载 / 标记已读完 / 返回圆钮 / 已读圆钮同样点边缘。
2. **iOS 17–18 回退路径**（`.regularMaterial`）：背景本身可命中，改后应仍可点；
   需要在旧系统上确认没有因为 `contentShape` 反而缩小（理论上形状 = 整块胶囊）。
3. **交互玻璃的按压反馈**：`.interactive()` 的形变是否仍只在玻璃范围内触发，
   有无因为命中区变大而出现「胶囊外也弹一下」。
4. **阅读器**：底部圆钮、设定面板 小/大 半胶囊、翻页方式 Menu、脚注弹窗关闭；
   注意阅读器有 `allowsHitTesting(false)` 的浮层（toast / 页码提示），确认没有互相抢点击。
5. **VoiceOver / 动态字体**：命中区变大不影响语义，但确认「继续阅读」按钮的
   accessibility frame 现在覆盖整块胶囊（VoiceOver 焦点框应随之变大）。
6. **iPad 双页 / 横屏**：详情页 `.frame(maxWidth: 560)` 下胶囊宽度变化时命中区跟随。

## 6. 回滚

单 commit，`git revert` 即可；没有改数据模型、没有改持久化。
