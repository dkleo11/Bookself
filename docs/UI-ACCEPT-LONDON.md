# 《伦敦蒙难记》iOS UI 验收（父代理按子代理终报整理）

> 子代理（deleg_5a006836 task 3）完成验收但撞到工具迭代上限，未自行落盘报告；
> 本文件由父代理按其最终回报整理，截图已复制到 `docs/ui-accept/`。

## A. 图片号（第五章图片下方不应出现 img53 类编号）

**结论：PASS（原 PARTIAL；其余 7 页缺口已由 C 节全量逐页补齐）**

- 第五章第 1 页：首图下方无 `img53`（`docs/ui-accept/ch5-p1-no-img53.png`）。
- 第五章第 7 页：图片 + 真实图注「康德黎博士（1851—1926）」正常，无 `img54`（`docs/ui-accept/ch5-p7-caption.png`）。
- OCR 扫描已截页面：0 个 `img` token。
- 解析层：`ImportService.effectiveCaption / isMechanicalImageAlt`；真实书测试 `testLondonBookImagesDoNotGetMechanicalCaptions` 断言第五章 9 张图 caption 全为空。
- 其余 7 张图已于本轮逐页 UI 确认（见 C 节），A 结论升为 PASS。

## B. 章标题蓝色（应与 Android / Apple Books 一致）

**结论：PASS（像素级）**

- 当前构建第五章标题截图 `docs/ui-accept/ch5-title-blue.png`：标题 bbox x148–802 / y350–410，含 **8,014 个蓝色像素**，主色 **RGB(0,145,255)**（深色模式下系统蓝）；深色像素仅为字间黑色背景，不是黑色标题。
- 正文真链接/脚注蓝色本轮已重测并点击验证（ch5 p4 `[1]` 1,036 蓝像素；跳转与返回正常，见 D 节）。

## 备注

- 验证环境：专用模拟器 `UIAccept-17Pro`（UDID 19277245-8457-4CFB-B667-14BA8571219C），同一构建 + 同版本 EPUB 本地副本；未改源码/测试，未 git commit。
- 页数差异（本地 555 vs 服务器 545）来自按设备排版，不影响文本一致性。

## C. 第五章 9 张插图全量逐页验收（2026-12-10 复验）

**结论：PASS（9/9 张插图逐页确认；图片下方与本页任何位置均无 `img53`…`img61` 机械编号；真实图注全部保留）**

- 范围：第五章共 31 页（全书 212/545–242/545）。逐页翻页截图并 OCR（`tesseract chi_sim+eng`，整页 + 图下窄条各跑一遍），31 页合计 **0 个 `img` token**；图下窄条另用 `eng` 单语 OCR 复核，同样 0 个。
- 图像分布：9 张图落在 8 个页面上（p11 一页两图）；每页均用像素统计确认照片区域（大面积灰度块），并用本地 VLM 复核「照片数 / 图注 / img 编号」三项。

| 章内页 | 全书页 | 插图 | 截图（`docs/ui-accept/`） | 图注（OCR/VLM 逐字核对） |
|---|---|---|---|---|
| p1 | 212/545 | `img53` | `ch5-final-p01-img53.png` | 源文件本就无图注（`img53` 后无 `descrip` 段，仅正文）；页面图下无任何编号 |
| p7 | 218/545 | `img54` | `ch5-final-p07-img54-kanteli.png` | 康德黎博士（1851—1926） |
| p8 | 219/545 | `img55` | `ch5-final-p08-img55-manson.png` | 孟生博士（1844—1922） |
| p11 | 222/545 | `img56` + `img57` | `ch5-final-p11-img56-57-cardsA.png` | 孙中山在关押中写给康德黎的密函名片A正面；`img57` 的「…密函名片A背面」承接在下一页页首（流式排版，未丢失） |
| p12 | 223/545 | `img58` | `ch5-final-p12-img58-cardB-front.png` | 孙中山写给康德黎的密函名片B正面（页首另有上一图 `img57` 的「…密函名片A背面」） |
| p13 | 224/545 | `img59` | `ch5-final-p13-img59-cardB-back.png` | 孙中山写给康德黎的密函名片B背面 |
| p14 | 225/545 | `img60` | `ch5-final-p14-img60-scotlandyard.png` | 19世纪的苏格兰场（伦敦警察厅） |
| p22 | 233/545 | `img61` | `ch5-final-p22-img61-zengjize.png` | 1883年清驻英公使曾纪泽摄于英国伦敦 |

- 每页另存图下局部放大图 `ch5-final-pNN-closeup.png`（上表 8 页同名规则），供逐字核对图注、确认图下没有第二行机械编号。
- 说明：`img57` 的图注在 p11 页底被分页推到 p12 页首，属正常文字流（图注文字完整保留，且与图片在阅读顺序上紧邻）；其余 8 张图的图注都在同页图片正下方。
- p1 的 `img53` 是书首人物肖像，原书未给该图任何图注；渲染结果只有图片与紧随其后的正文（「科尔离开孟生家，带回来了两…」），没有把 `alt="img53"` 兜成图注。

## D. 正文脚注 `[1]` 点击与蓝色（2026-12-10 实测）

**结论：PASS（蓝色 + 可点 + 跳转 + 可返回）**

- 第五章 p4（全书 215/545）正文末「…他的名字叫林音仙。[1]」：`[1]` 设备像素 bbox x398–463 / y1128–1189，字母区域 **1,036 个蓝色像素**，平均 **RGB(48,158,255)**（系统蓝），与正文黑色明确区分（`ch5-final-p04-link-blue.png`、`ch5-final-p04-link-closeup.png`）。
- 点击 `[1]`：App 跳到脚注正文页 **235/545**，显示「[1] 此信后来证实为清使馆中另一同情者所写。据吴相湘《海外新见中国现代史史料》…」；阅读器同时出现「回到链接跳转前的位置」按钮（`ch5-final-p04-link-tapped-p235.png`、`ch5-final-p04-note-text.png`）。
- 点「回到链接跳转前的位置」：回到 **215/545** 原页（`ch5-final-p04-link-back.png`），链接跳转往返正常。

## E. 本轮环境与约束

- 构建：当前工作树 `xcodebuild -project Bookself.xcodeproj -scheme Bookself -derivedDataPath /tmp/DDUIAccept3 -destination 'id=338E8B41-4BDC-413F-AD40-1103763BDC6E' build` → `BUILD SUCCEEDED`。
- 设备：`iPhone 17 Pro` / iOS 26.3（UDID `338E8B41-4BDC-413F-AD40-1103763BDC6E`，复用已启动的指定模拟器，未新建/未删除设备）。
- 书源：服务器书库（SMB `192.168.31.153/personal_folder/Books`）同版 EPUB，第五章 `OEBPS/text00009.html`（9 个 `<img>`，`alt` 为 `img53`…`img61`，`figcaption` 为空，图注在 `descrip` 段）。
- 未改源码/测试，未 `git commit`；截图统一在 `docs/ui-accept/`。
