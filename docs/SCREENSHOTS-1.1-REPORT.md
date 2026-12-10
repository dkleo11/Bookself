# Bookself 1.1.0 AltStore 截图套图报告

- 任务：重拍 1.1.0 的 AltStore 截图（iPhone 4 张 + iPad 4 张），浅色、状态栏 9:41，落到 `docs/screenshots-1.1/`。
- 构建：当前工作树 Debug 包（未改任何源码）
  `xcodebuild -project Bookself.xcodeproj -scheme Bookself -configuration Debug -destination 'id=338E8B41-…' -derivedDataPath DerivedDataShots build` → `** BUILD SUCCEEDED **`
- 数据：服务器书库（SMB `personal_folder` 的 `/Books`）里的真实书（279 本）+ 本机导入的真实 EPUB（iPhone 10 本 / iPad 16 本）。服务器配置、阅读计划、首页记录都是用户真实数据，未改动服务器文件。
- 主题：`bookself.appearanceMode` / `bookself.reader.appearance` = `light`（写 plist → `simctl spawn <UDID> launchctl kickstart -k user/501/com.apple.cfprefsd.xpc.daemon` → relaunch）。iPhone 原本已是 `light`；iPad 拍完已还原成 `system`。
- 状态栏：每台开拍前 `xcrun simctl status_bar <UDID> override --time 9:41 --batteryState charged --batteryLevel 100 --cellularBars 4 --wifiBars 3 --dataNetwork wifi`，拍完 `status_bar clear`。
- 设备：iPhone 17 Pro（1206×2622）、iPad Pro 13-inch (M5)（2064×2752，竖屏）。全程一次只用一台：拍完 iPhone 立即 shutdown，再 boot iPad，iPad 拍完已 shutdown，当前无 boot 设备。

## 成图清单

| 文件 | 页面 | 设备 | 尺寸 | 内容要点 |
|---|---|---|---|---|
| `iphone-00.png` | 首页 | iPhone 17 Pro | 1206×2622 | 「首页」大标题 + 阅读计划圆环（右上）+「继续阅读」横向卡片（伦敦蒙难记 / 毛主席语录）+ 待读、本机分区，底部悬浮 Tab 栏 |
| `iphone-01.png` | 书库 | iPhone 17 Pro | 1206×2622 | 「书库」标题 + 导入/排序/藏书按钮 + 本机封面货架（真实封面、阅读进度百分比） |
| `iphone-02.png` | 阅读页正文 | iPhone 17 Pro | 1206×2622 | 打开《伦敦蒙难记》第五章「朋友们的营救」章首页：蓝色章标题 + 章首插图 + 正文 + 页脚进度条与 `219 / 560`、右下「…」 |
| `iphone-03.png` | 目录面板 | iPhone 17 Pro | 1206×2622 | 系统分段控件「章节 19 / 高亮 0 / 笔记 0 / 书签 0」，选中「章节」，玻璃轨道面板，章节列表到第八章 |
| `ipad-00.png` | 首页 | iPad Pro 13-inch | 2064×2752 | 顶部胶囊 Tab + 阅读计划圆环 + 继续阅读（4 本，含进度）+ 待读 / 已读完 / 本机三排封面 |
| `ipad-01.png` | 书库 | iPad Pro 13-inch | 2064×2752 | 「书库」+「本机」封面货架，5 列 × 3 行真实封面（含 18%/42%/已读完等进度） |
| `ipad-02.png` | 阅读页正文 | iPad Pro 13-inch | 2064×2752 | 第五章章首页：蓝色章标题 + 章首肖像插图 + 两段正文 + 页脚 `89 / 194` |
| `ipad-03.png` | 目录面板 | iPad Pro 13-inch | 2064×2752 | 悬浮玻璃目录卡：分段控件选中「章节」，第五章行右侧标「当前位置」，背景是第五章正文 |

## 校验（每张都跑）

1. **像素/尺寸**：`sips` 与 PIL 读实际宽高，与上表一致；灰度均值 202–240、标准差 44–63（既非空白也非深色）。
2. **OCR 文本断言**：`tesseract <png> stdout -l chi_sim+eng --psm 6`
   - 首页：`首页`、`继续阅读`、`待读`；书库：`书库`、`本机` + 进度百分比；阅读页：`第五章 朋友们的营救`、`219 / 560`（iPad `89 / 194`）；目录：`目录`、`章节 19`、`高亮 0`、`笔记 0`、`书签 0`。
3. **隐私扫描（用户明确要求）**：对 8 张图逐个 OCR，命中任一即视为不合格——`\d{1,3}\.\d{1,3}\.\d{1,3}\.\d{1,3}`、`smb://`、`.local`、`personal_folder`、`DKNAS`、`192.168`、`/Books`。**8/8 全部 0 命中**。
   - 为此刻意避开了设置页与「管理服务器」页（那里必然显示 IP / 共享名）；
   - 书库页显式切到「本机」来源（服务器来源时标题会显示 `家庭服务器 · /Books`，属于路径泄露，不能拍）；
   - 首页只保留用户给服务器起的显示名「家庭服务器」（既非主机名、也非共享名）；全程未展开书库来源下拉、无同步日志/错误弹窗。

## 失败与重试说明

- **iPad 没有钥匙串密码**：iPad 模拟器首次装包后 SMB 连接报 `连接失败：Error code 1:`（首页只有「本机」、圆环 22/45）。用 `set_value` 写入密码字段（SwiftUI 绑定生效，掩码显示为点），点「保存」→ 系统弹「保存密码？」（说明已写进钥匙串）→ terminate/relaunch 后服务器书库正常，圆环变 959/45（真实同步值）。**此过程未截任何设置页**。
- **iPad 书库一度只有 10 本书、下半屏大片空白**：向容器 `Documents/Books` 追加 10 本真实 EPUB 并合并进 `library.json`（日期用 Cocoa 参考日期数值，`JSONDecoder` 默认策略），重启后 16 本、3 行封面。
- **iPad 首页第一次拍没有「继续阅读」**：原因是密码未生效导致服务器列库失败；密码修好后重拍（`ipad-00.png` 为修好后的版本）。
- **`simctl uninstall` 后 iPhone 数据容器被重建**：容器里遗留的是上一轮测试数据（291 条、其中 279 条服务器书 + 一堆 `UpdateCheckerTests.*.plist`），重新播种后才拍；iPhone 本机库为 10 本真实书。
- **模拟器窗口一度从 cua-driver 的窗口列表消失**（Simulator 进程还在，`simctl` 截图正常，但 UI 驱动报 `window_never_read`）。按 `kill` Simulator 进程 + `open -a Simulator --args -CurrentDeviceUDID <UDID>` 重开窗口后恢复，未影响模拟器内 App 状态。
- **未使用 vision 兜底之外的伪造手段**：所有图都是 `xcrun simctl io screenshot` 原始输出，未裁剪、未拼接、未改像素。

## 已知、需要知道的实情（不是 bug，但会影响观感）

- **阅读计划圆环显示 880/45（iPhone）、959/45（iPad）**：这是服务器 `reading-plan.json` 里当天真实累计（含另一台设备一条 49330 秒的记录）。为了让「继续阅读」出现必须连服务器，一练服务器就把当天总量带进来了。没有改服务器数据去凑好看的数字。若要更「正常」的圆环，只能改用户服务器上的 `reading-plan.json`（我未做）。
- **iPhone 02 的章首页是「章标题 + 章首肖像 + 一行正文」**：这本书第五章 h1 之后紧跟一张整页肖像，22pt 字号下这张图占了大部分版心。iPad 同页因为版心更宽，能同时显示两段正文（见 `ipad-02.png`）。两端的蓝色章标题与页脚都在。
- **首页/书库卡片上的「家庭服务器」是配置显示名**，不是主机名或共享名；8 张图 OCR 均未出现 IP、`smb://`、`.local`、`personal_folder`、`/Books`。

## 收尾状态

- `status_bar clear` 两端都已执行；iPad `appearanceMode` 还原为 `system`；两台模拟器均已 shutdown。
- 未修改源码、未 git commit；只新增 `docs/screenshots-1.1/` 与本文档。
