# iOS 目录面板分段按钮 Liquid Glass 化报告

- 日期：2026-12-10
- 范围：只改 `Bookself/Features/Reader/ReaderView.swift`；未改 Android、未改其它 Swift 文件、未 git commit。
- 目标：iOS 17 部署目标没有系统 `.glassEffect`（iOS 26 API），用现有 SwiftUI 能力近似 Liquid Glass，深浅色均可读，保持轻量。

## 一、实现方式

### 1. 外层玻璃胶囊（`ReaderContentsGlassBar`）

四段共用一个胶囊底，按层叠加（全部是矢量层，无额外离屏模糊，只有一层 `ultraThinMaterial`）：

1. `Capsule().fill(.ultraThinMaterial)`：唯一的模糊底，透出后面的列表/表头底色。
2. 冷调玻璃体渐层：顶部乳白高光 → 中段透明 → 下部冷灰（浅色 6%–12%、深色 4%–6% 蓝灰），在纯白/纯黑面板上也做出“玻璃厚度”，不是一块死灰。
3. 内侧反光描边：1pt `strokeBorder`，上缘白 0.95（深色 0.42）、侧边渐隐、下缘留 0.42（深色 0.16）反射光，模拟玻璃折射边。
4. 外侧发丝沿：0.75pt，浅色用 16%→9% 黑沿勾边保证白底上边界清楚；深色改用 34%→22% 白沿提亮。
5. 两层极轻投影：半径 10 / y5 的主体悬浮影 + 半径 2 / y1 的接触影；深色下加深，避免胶囊“浮不起来”。

### 2. 选中态 accent 玻璃胶囊（`ReaderContentsSelectedGlass`）

- 半透明深橙渐变（顶部 `#FF8C08` 95% → 底部 `#D15C00` 92%），保留一点底色透光，同时把白字对比度压到可读范围。
- 顶部一道 30%→4% 白色高光，白色内描边 0.55→0.10，模拟玻璃表面的镜面反射。
- accent 外发光 + 1pt 黑色接触影，让选中胶囊从底槽里“浮”出来。
- 文字仍为白色；选中标题 semibold，叠加半径 0.5 的极轻暗影增加边缘清晰度。

### 3. 数量角标与交互

- 角标保留并包成小胶囊：选中时白字 + 20% 白底；未选中时 `primary` 62% 字 + 7.5% 底，深浅色下都比原来的纯文本更清楚。
- 计数常显（含 0）；空分类仍可点，`isSelectable` 逻辑未动。
- 切换动画沿用原 `withAnimation(.easeInOut(duration: 0.18))`，`reduceMotion` 时直接切换；选中胶囊插入/移除带 opacity + scale(0.92) 过渡。
- 无障碍标签 / 提示 / `.isSelected` trait 原样保留。

## 二、文件与行段

`Bookself/Features/Reader/ReaderView.swift`

- **766–823**：`contentsTabBar` 重写——分段按钮、数量角标胶囊、选中态玻璃胶囊、切换动画与无障碍保持。
- **3033–3095**：`ReaderContentsGlassBar`——外层玻璃胶囊（材质 + 玻璃体渐层 + 内侧反光沿 + 外侧发丝沿 + 双层投影）。
- **3097–3141**：`ReaderContentsSelectedGlass`——选中态半透明 accent 玻璃胶囊（渐变 + 顶部高光 + 白色内描边 + 发光/接触影）。
- 其余代码未动；新增的两个类型均为 `private struct`，无新文件、无 API 暴露。

## 三、验证

### 构建

```bash
xcodebuild -project Bookself.xcodeproj -scheme Bookself \
  -derivedDataPath /Users/leo/Desktop/Bookself/DerivedDataAgentGlass \
  -destination 'id=338E8B41-4BDC-413F-AD40-1103763BDC6E' build
```

结果：**`** BUILD SUCCEEDED **`**（Xcode 26.3，iPhone 17 Pro 模拟器 iOS 26.3.1，Debug）。

### 模拟器实机检查

- 安装最终构建到已 boot 的 iPhone 17 Pro（`338E8B41-4BDC-413F-AD40-1103763BDC6E`），未 boot / kill 模拟器。
- 阅读器 → 更多 → 目录，分别用 App 内浅色与深色外观截图；四段为「章节 / 高亮 / 笔记 / 书签」，数量角标与选中态均正常显示。
- 目视 + 像素抽查：
  - 浅色：胶囊体约 `#E8E9E9`，面板背景 `#FFFFFF`，上缘有亮白高光、下缘有柔和投影；accent 选中胶囊与白字清楚。
  - 深色：胶囊体约 `#2D2F2D`，面板背景约 `#111611`，上缘高光/下缘阴影可见；橙色选中胶囊与灰白未选中文字均可读。
- 截图（模拟器原始分辨率 1206×2622，3x）：
  - `docs/screenshots/contents-tabs-glass-light.png`（浅色，章节 19 / 高亮 2 / 笔记 0 / 书签 1）
  - `docs/screenshots/contents-tabs-glass-dark.png`（深色，章节 1 / 高亮 0 / 笔记 0 / 书签 0）

```text
docs/screenshots/contents-tabs-glass-light.png
docs/screenshots/contents-tabs-glass-dark.png
```

## 四、已知限制

1. **是近似，不是系统原生 Liquid Glass**：没有 iOS 26 的动态透镜折射、随背景内容变化的镜面高光、手势跟随形变；面板底色是纯色时，玻璃只能表现为磨砂胶囊 + 高光/描边/投影。
2. 为保持 iOS 17/26 渲染一致，**没有**在 iOS 26 上调用原生 `.glassEffect`；如果以后整体升级到 iOS 26-only，可直接用原生玻璃替换这两个 private struct。
3. 选中态切换是淡入 + 0.92 缩放，不是跨按钮滑动的 matched geometry；轻量优先。
4. 未专门适配“增强对比度”辅助功能；文字/角标颜色为固定透明度，极端墙纸或高对比设置下可能需要再调。
5. 截图来自 iOS 26.3.1 模拟器，真机（尤其低亮度 OLED）观感需真机复核。
6. 四段标题在超长本地化文本下仍靠 `minimumScaleFactor(0.8)` 压缩；当前中文标题无截断。
