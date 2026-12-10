# iOS 图片 alt 机械判定细化报告（P2-10）

- 任务：细化 EPUB 机械 alt 判定，见 `docs/REVIEW-IOS-WAVE1-2.md` P2-10 / 交付建议第 4 条。
- 范围：`Bookself/Services/ImportService.swift`、`BookselfTests/RecordSyncCoreTests.swift`。未改动 `Features/Reader`、Android、未 commit。

## 1. 起点（前序代理中断状态）

工作区已有未提交改动：`BookFileParser.effectiveCaption(figcaption:alt:)` 与 `isMechanicalImageAlt(_:)` 已存在，`figcaption` 优先、图标 `noteref` 路径未触碰；旧正则只覆盖拉丁编号（`img53` / `IMG_0001` / `image12`），且 `figure/fig` 被当作机械词。

审查指出的缺口：

- `图1` / `插图3` 这类中文编号仍会显示成图注；
- 裸 `image` / `图片` 仍会显示；
- `Figure 1` 单独成串被删（应删），但规则需要明确“后面还有自然语言就保留”；
- 末尾标点（`Figure 1.` / `图1：`）会让纯编号漏判。

## 2. 修改

### `BookFileParser.isMechanicalImageAlt`

新口径：**整串只有一个图片标签/编号才算机械**，正则 `$` 锚定整串。

命中（→ caption 置空）：

- 拉丁：`img53`、`IMG_0001`、`image12`、`Image00052.jpg`、`IMG-9.png`、`pic_3`、`photo2`、`dsc0123`、`scan_7`；
- `figure`/`fig`：`Figure 1`、`Fig. 1`、`figure1.jpg`；
- 中文：`图1`、`图 1`、`插图3`、`插图 3`、`图1-2`、`图1a`、`图片 7`、`图一`；
- 裸标签：`image`、`图片`；
- 末尾标点：`Figure 1.`、`图1：`、`插图3、`（先剥末尾标点再判定；只有标点后的编号仍算机械）。

不命中（→ 保留作图注候选）：

- 多词/句子 alt：`img53 孙中山像`、`A portrait of Sun Yat-sen`；
- 编号后有自然语言：`Figure 1 文本`、`Figure 1. A portrait…`、`Fig. 2 shows…`、`图1：孙中山在伦敦的寓所`、`图 1 孙中山像`、`插图3 显示…`、`图1（孙中山像）`、`图1. 孙中山像`。

保持不变：

- `figcaption` 永远优先，机械 alt 不影响真实图注；
- 脚注图标 `noteref` / icon-alt 路径不经过该判定；
- 图片占位符 U+FFFC 与偏移逻辑未改。

## 3. 测试

`BookselfTests/RecordSyncCoreTests.swift`（`CriticalFixRegressionTests`）：

- 扩展 `testMechanicalImageAltIsNotUsedAsCaption`：新增中文/裸标签/`Figure 1`/子编号共 11 例；
- 新增 `testNumberedAltWithTrailingDescriptionStaysAsCaption`：9 条“编号 + 自然语言”必须整串保留，含 `Figure 1 文本`；
- 新增 `testMechanicalAltWithTrailingPunctuation`：仅末尾标点的编号仍判机械，`图1. 孙中山像` 保留；
- 既有 `testLondonBookImagesDoNotGetMechanicalCaptions`（真实书第五章 9 图，`img53`…`img61`，caption 必须为空）继续覆盖真实书场景。

## 4. 验证

命令：

```
xcodebuild test -project Bookself.xcodeproj -scheme Bookself \
  -derivedDataPath /tmp/DDAlt2 \
  -destination 'id=338E8B41-4BDC-413F-AD40-1103763BDC6E'
```

- 定向 3 条新/改测试：`Executed 3 tests, with 0 failures`，`** TEST SUCCEEDED **`。
- 全量：`Executed 291 tests, with 2 tests skipped and 0 failures (0 unexpected)`，`** TEST SUCCEEDED **`。
- 真实书 `testLondonBookImagesDoNotGetMechanicalCaptions` 实跑通过（4.644s，未 skip）：第五章 9 张 `img53`…`img61` 插图 caption 全为空。

## 5. 残留/边界

- 全角数字（`图１`）、`第1图`、纯 hash 文件名（`a1b2c3.jpg`）未纳入机械判定；前者极罕见，后者无法与真实说明区分，保持“宁可保留”。
- 判定只影响“无 figcaption 时是否把 alt 当图注”，不改图片 alt 本身，也不影响无障碍朗读值。
