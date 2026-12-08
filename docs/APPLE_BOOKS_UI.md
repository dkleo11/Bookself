# Apple 图书 UI 规格（依据 Leo 真机截图）

来源截图（只读，别改）：

- iPhone（402×874pt，深色）：
  - `verify/reference-iphone/iPhone圖書/IMG_5297.PNG` 首页
  - `IMG_5298.PNG` 书库网格
  - `IMG_5299.PNG` 藏书/合集面板
  - `IMG_5300.PNG` 书库 + 排序/视图弹出菜单
  - `IMG_5301.PNG` 搜索
  - `IMG_5303.PNG` 阅读页（工具栏可见）
  - `IMG_5305.PNG` 主题与设定
- iPad（1210×834pt，横屏深色）：
  - `verify/reference-ipad/iPad图书/IMG_8924.PNG` 首页
  - `IMG_8925.PNG` 书库（6 列）
  - `IMG_8926.PNG` 书库 + 合集弹出
  - `IMG_8930.PNG` 主题与设定浮层

## 范围

本项目**没有**线上书店、**没有**有声书：
- 不要做「书店」「有声书」标签、推荐位、$9.99 合集、畅销榜。
- 首页 = 继续阅读 + 待读（+ 已读完）；搜索只搜本地书库。
- 标签栏只有：首页 / 书库 / 搜索（iPhone 底部系统玻璃胶囊；iPad 顶部系统胶囊）。

## 全局视觉（实测）

- 大标题：SF（无衬线）**Bold 34pt**，左对齐；文字起点 x≈32pt（iPhone）/ 40pt（iPad）；
  标题基线区 y≈69–100pt（iPhone，含状态栏下方）。
- 区块标题：**Bold 22pt**，左对齐，可带 `chevron.right`（如「待读 ›」）。
- 内容左右边距：iPhone **32pt**，iPad **40pt**；正文/次要文字用 `.secondary`。
- 右上角圆形按钮：直径 **48pt**，填充 `tertiarySystemFill`（深色下为半透明深灰），
  图标白色/主色 17–20pt semibold；两个按钮间距 12pt。
- 深色模式背景纯黑；浅色模式纯白。不要自造渐变背景（详情页封面底色除外）。
- 字体一律 SF；中文用系统 PingFang，英文标题可 `design: .serif`（书名字体可衬线）。
- 图标一律 SF Symbol，不要 emoji。

## 首页（iPhone）

从上到下：
1. 标题行：「首页」+ 右侧阅读目标环（34pt 圆环，内显分钟数，下方 30 小字）。
2. 「继续阅读」section（Bold 22pt，x=32）。
   - 横向滚动卡片；卡片 **249×80pt**，圆角 **14**，卡间距 **16**。
   - 卡背景 = 封面主色的低透明叠加（深色下呈暖灰/棕），不要纯色灰。
   - 内容：左侧封面缩略图 37×56pt（圆角 4），右边文字栈：
     书名 15pt semibold（最多 2 行）、作者 13pt secondary、`图书 · 18%` 12pt secondary。
     卡片右侧一个 `ellipsis` 12pt 按钮。
3. 「待读」section：横向封面（宽 112pt，高按 1.38 比例），封面下书名 13pt、作者 11pt secondary。
4. 没有内容时：居中 `books.vertical` + 文案。

## 书库（iPhone / iPad）

- 标题行：「书库」+ 右侧两个圆钮：
  - 左：`line.3.horizontal`（视图/排序菜单）
  - 右：`ellipsis`（合集面板）
- 网格：iPhone **2 列**，封面宽≈157pt、高≈216pt（高/宽≈1.38），列距 **24pt**；
  iPad **6 列**，封面 167.5×239pt，间距 24pt，左右 40pt。
- 封面下 metadata 行（12pt secondary）：进度文字（`18%` / `已读完` / `未读`），
  右侧 `ellipsis` 小按钮（点击可「标记已读完 / 移出书库」占位，不实现删除）。
- 排序菜单（`Menu`）内容：
  - 显示方式：网格 / 列表（列表 = 52×78 缩略图 + 书名/作者行）
  - 排序方式：最近阅读 / 书名 / 作者 / 添加日期
- 合集面板（右侧 ellipsis → `.sheet`）：
  标题「藏书」+「编辑」+ 关闭 X；分组行：想读 / 已读完 / 图书 / PDF（带数量）；
  分隔线；「我的合集」标题 + 自定义合集（示例「2026 未读」「我的图书」）+「新增藏书…」。
  第一版只做展示，选中即关闭并应用筛选（全部/阅读中/已读完/未读）。

## 搜索

- 标题「搜索」；搜索框 40pt 高、圆角 12、`secondarySystemBackground`，
  左侧放大镜、占位「你的书库」、右侧麦克风图标（可无功能）。
- 无输入时：「最近搜索」Bold 20pt + 右侧「清除」，下面 4 条最近词（UserDefaults 保存，默认空则显示引导文案）。
- 有输入时：结果行：52×78 封面 + 书名 15pt + 作者 13pt secondary + 进度 11pt。

## 书籍详情（截图未覆盖，按 Books 语言推断）

- 背景：封面主色 → 透明的纵向渐变（深色下暗、浅色下淡）。
- 封面 196×294pt，圆角 6，阴影；标题 Bold 26pt 居中，作者 15pt secondary。
- 主按钮：胶囊「阅读 / 继续阅读」，accent 橙底白字，高 50pt。
- 「简介」Bold 20pt + 正文 15pt secondary。
- 「信息」卡片：格式 / 进度 / 加入日期三行（`secondarySystemBackground` 圆角 14）。
- 左上返回圆钮（48pt，`chevron.left`）、右上「标记已读完」圆钮（`checkmark.circle`）。

## 阅读页（父代理负责，子代理不要改）

- iPhone：单页；正文左右边距 48pt，正文 20pt、行距 2.0（行高≈43pt），
- 页眉居中 11pt secondary「本章还有 N 页」；页脚「第 84 页（共 487 页）」11pt secondary。
- 工具栏浮层：左上 X、右上书签、右下 ellipsis（48pt 半透明圆钮）；底部细进度条。
- iPad 横屏：双页跨页，左右各一页，中缝宽 ≈80pt；两页各有页眉（书名 / 章节名）、
  页脚页码，两页码之间一条细进度条。

## 文件归属

- 子代理只改：`Features/Home/HomeView.swift`、`Features/Library/LibraryView.swift`、
  `Features/Search/SearchView.swift`、`Features/Detail/BookDetailView.swift`。
- 只读：`App/`、`DesignSystem/`、`Models/`、`Features/Reader/`、`Resources/`、`project.yml`。
- 不许新增文件、不许 `xcodegen generate`、不许碰模拟器。
- 构建：`xcodebuild -project Bookself.xcodeproj -scheme Bookself -destination 'generic/platform=iOS Simulator' -derivedDataPath DerivedDataChild build`。
