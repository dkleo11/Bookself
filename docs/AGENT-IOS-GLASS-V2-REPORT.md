# iOS 目录 Liquid Glass v2 报告（父代理按子代理终报整理）

> 子代理（deleg_5a006836 task 1）撞到工具迭代上限：代码已落地并构建成功、深色截图已产出，
> 但报告 Markdown 与浅色截图未完成。本文件由父代理按其终报整理。
>
> 现状备注：用户反馈「四个按钮连起来了」。v2 的实现是**整条轨道单层原生玻璃**
> （GlassEffectContainer + 单个 `.glassEffect` 胶囊 + `.glassEffectID`），四段共享一层玻璃，
> 所以观感上连成一片。最新设计需求已另行排队：玻璃只作轨道，四段按 Metrodo 分段控件样式彼此独立。

## 实现

- iOS 26+：`ReaderContentsGlassTabBar`（ReaderView.swift ~3114–3140）
  - `GlassEffectContainer(spacing: 0)` 包一条 Capsule 轨道
  - `.glassEffect(.regular.interactive(), in: Capsule())`
  - `.glassEffectID("contentsTabTrack", in: glassNamespace)`
  - 选中段：实心 `BooksTheme.accent` 胶囊 + `matchedGeometryEffect` 动画，白字 + 白色数量角标（数字深色）
  - 段间 0.5pt 分隔线，紧邻选中段时隐藏；无自定义高光/渐变层
- iOS 17–18 回退：`ReaderContentsMaterialTabBar`（~3142–3160）
  - `.ultraThinMaterial` 胶囊轨道 + 0.75pt primary 描边
  - 同一套分段行与 accent 选中胶囊

## 验证

- 构建：`xcodebuild -project Bookself.xcodeproj -scheme Bookself -derivedDataPath DerivedDataAgentGlass2 -destination id=338E8B41-… build` → BUILD SUCCEEDED（Xcode 26.3 / iOS 26.3 模拟器），最终代码已安装并跑过。
- 截图：`docs/screenshots/contents-tabs-glass-v2-dark.png`（已验证：单条平滑胶囊轨道、选中段内缩 4pt、无橙色渗色、角标可读）。
- 浅色截图未产出（迭代上限；共享模拟器被并行测试反复切后台）。
- iOS 17/18 回退分支仅编译验证（`simctl runtimes` 只有 iOS 26.3）。
