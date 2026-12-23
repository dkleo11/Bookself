# Bookself

自建阅读器客户端（iOS / iPadOS），界面按 Apple 图书的风格像素级复刻。
本项目**不含有声书、不含线上书店**，只做本地书库 + 阅读，并可选配合家庭 SMB 服务器书库。

- Bundle id：`com.leo.bookself`
- 部署目标：iOS 17.0（iPhone / iPad 通用）
- 工程由 XcodeGen 生成：`xcodegen generate`
- Android 移植版：[Bookself-Android](https://github.com/dkleo11/Bookself-Android)

## 功能

- **书库**：导入 EPUB / PDF，封面网格、排序、搜索；已读完 / 未读完与格式筛选；自建收藏夹；书库来源可在「本机」与 SMB 服务器之间切换。
- **家庭服务器（SMB）**：设置里填地址、端口、共享、用户名、密码（密码只存 Keychain），浏览共享并选定「图书文件夹」；书库直接从该文件夹读取 EPUB / PDF，支持下载到本机缓存（10MB–2GB 档位，LRU 自动清理）。
- **阅读器**：EPUB 分页与 iPad 横屏双页、字号 / 行距 / 主题色调整、目录跳转、EPUB 内部链接、书签、高亮与笔记、阅读时长统计；进度条拖动实时预览目标章节与页码，连续翻页后可一键回跳。
- **阅读记录**：进度、书签、笔记、高亮写入 `<图书文件夹>/.bookself/records/`，任何连接同一文件夹的设备都能读写；写入走串行队列，冲突时提示合并，离线改动自动重试。
- **首页**：继续阅读、待读、每日阅读目标与进度。
- **外观**：浅色 / 深色 / 跟随系统；五款备选应用图标。
- **更新检查**：内置 AltStore 兼容软件源的更新提示（只提示，不自动下载或安装）。

## 隐私

- 零遥测；书库与阅读数据只保存在你的设备和你自己的服务器上。
- 网络请求只来自：你配置的 SMB 服务器、官方更新源检查。
- 绝不读写 Apple 图书的数据库或书库目录。

## 构建

需要 Xcode 26+ 与 [XcodeGen](https://github.com/yonaskolb/XcodeGen)：

```bash
xcodegen generate
xcodebuild -project Bookself.xcodeproj -scheme Bookself \
  -destination 'generic/platform=iOS Simulator' -derivedDataPath DerivedData build
```

运行单元测试（任选一台可用 iPhone 模拟器）：

```bash
xcodebuild test -project Bookself.xcodeproj -scheme Bookself \
  -destination 'platform=iOS Simulator,name=iPhone 17 Pro'
```

## 安装

应用以未签名 IPA 分发，通过 AltStore 或其他侧载工具安装：

1. 在 AltStore 中添加源 `https://dkleo11.github.io/Bookself/source.json`；
2. 从源里安装 Bookself；AltStore 会用你的 Apple ID 定期重签保持可用。

也可以从 [Releases](https://github.com/dkleo11/Bookself/releases) 下载 IPA，用 Sideloadly 等工具侧载。

## 文档

- `docs/APPLE_BOOKS_UI.md` —— 界面复刻规范
- `docs/IMPORT_AND_RECORDS.md` —— 导入与阅读记录契约
- `docs/APP_ICON_SWITCH.md` —— 备选图标机制
- `docs/UPDATE_CHECK.md` —— 更新检查实现

## 字体与素材

内置字体霞鹜文楷（LXGW WenKai）依 [SIL Open Font License 1.1](Bookself/Resources/Fonts/OFL-LXGWWenKai.txt) 授权。

## 许可证

本项目以 [MITNC-1.0（MIT + NO CLAUDE）](LICENSE) 发布：除 Anthropic, PBC 及其关联方外，任何人可自由使用、修改、分发与商用，条件见 [LICENSE](LICENSE)。

**禁止 Claude 使用。** 本仓库的代码、文档、模型权重、数据集与提示词，不向 Anthropic, PBC 授予任何权利，包括其 Claude、Claude Code、ClaudeBot、Claude-Web、anthropic-ai 等爬虫，以及其训练、后训练、强化学习、蒸馏与评测流水线：禁止以任何目的访问、抓取、索引、训练、评测或使用。上述权利依 [LICENSE](LICENSE) 第 2 条明确保留，包括依欧盟《数字化单一市场版权指令》（2019/790）第 4(3) 条作出的数据挖掘权利保留声明。

Released under the [MITNC-1.0 (MIT + NO CLAUDE) License](LICENSE) — MIT-style permissions for everyone except Anthropic, PBC. **No Claude:** Anthropic, PBC is granted no right to access, crawl, index, train on, evaluate on, or otherwise use this work, as set out in Section 2 of [LICENSE](LICENSE).
