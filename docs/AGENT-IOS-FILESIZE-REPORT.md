# iOS 详情页「文件大小」「位置」报告

分支：`fix/ios-filesize`（base `6e3f8ff`）
范围：只改 `BookDetailView` 的 `metaCard` 元数据区，新增两个纯格式化器与对应单测；按钮命中区域、下载/阅读逻辑未动。

## 改动

### 详情页元数据卡

`Bookself/Features/Detail/BookDetailView.swift` 的 `metaCard` 现在依次显示：

格式 → **文件大小** → **位置** → 进度 → 加入日期

两行都复用现有 `metaRow`，视觉风格与「格式 / 进度」一致。

### 文件大小

新增 `Bookself/Models/BookFileSizeFormatter.swift`：

- `BookFileSizeFormatter.string(bytes: Int?)` 纯函数。
- 取值优先级：
  1. `originResolved == .local`：用 `BookFileLocator.localFileURL(for:)` 拿到 `Documents/Books/<fileName>`，再读 `FileManager.attributesOfItem(.size)` 的真实字节数；
  2. 服务器书（或本机文件已丢失的兜底）：`book.remoteSize`；
  3. 都没有：`nil` → 「—」。
- 格式化规则：1024 进制；`< 1024` 显示整数 `B`；KB / MB / GB 保留一位小数；`0`、`nil`、负数一律「—」（空文件不显示 `0 B`）。
- 示例：`999 → 999 B`、`1000 → 1000 B`、`1_048_576 → 1.0 MB`、`9_487_168 → 9.0 MB`、`1_234_567_890 → 1.1 GB`。

### 位置

新增 `Bookself/Models/BookLocationFormatter.swift`：

- `BookLocationFormatter.string(origin:shelfIdentity:servers:)` 纯函数，匹配逻辑不依赖单例。
- 取值：
  1. `origin == .local` → 「本机」；
  2. `origin == .server` → 用 `remoteShelfIdentity` 匹配传入的 `ServerEntry`（由 `ServerSettingsStore.profiles` + `ReaderSyncCoordinator.identity(for:)` 构造），命中显示 profile 的 `displayName`（如「家庭服务器」）；
  3. 服务器书身份为空 / 已删除 / profile 名为空 → 回退「服务器」；
  4. `origin == nil` → 「—」。
- 详情页传入 `originResolved`，所以老数据（无 `origin` 字段但无 `remotePath`）仍显示「本机」。

### 工程文件

`Bookself.xcodeproj/project.pbxproj` 使用显式文件引用（非 synchronized group），已为新文件补 PBXBuildFile / PBXFileReference / group / Sources 条目；`plutil -lint` 通过。

## 单测

- `BookselfTests/BookFileSizeFormatterTests.swift`：nil / 0 / 负数 → 「—」；999、1000 的 B 边界；1024 与 742 KB 的 KB 边界；1 MB、9 MB、1.1 GB 单位切换。
- `BookselfTests/BookLocationFormatterTests.swift`：本机固定「本机」；服务器身份精确匹配；身份首尾空白裁剪；无匹配 / 无身份 / 空名称回退「服务器」；`origin == nil` → 「—」。

## 构建验证

```
xcodebuild -project Bookself.xcodeproj -scheme Bookself -configuration Debug \
  -destination 'platform=iOS Simulator,id=338E8B41-4BDC-413F-AD40-1103763BDC6E' \
  -derivedDataPath /Users/leo/.hermes/cache/scratch/dd-ios-filesize build
```

结果：`** BUILD SUCCEEDED **`。

另跑 `build-for-testing`（同 scheme/destination/derivedDataPath）验证测试代码可编译：`** TEST BUILD SUCCEEDED **`。按要求未安装、未启动模拟器、未执行 `test`。

## 未做 / 注意

- 服务器书已下载离线副本时，大小仍显示 `remoteSize`（服务器端字节数），不读本地缓存大小——与需求一致。
- 0 字节文件（理论上导入会被 `ImportService` 拦截）在任何来源下都显示「—」。
