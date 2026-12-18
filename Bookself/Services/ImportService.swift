import CryptoKit
import Foundation
import PDFKit

/// 归一化 zip 路径：解百分号、反斜杠转 `/`、去掉 `.` / `..` / 空段。
/// OPF 里的 href 与 zip 条目名都用这个口径比较，避免转义差异导致章节找不到。
private func normalizedEntryPath(_ raw: String) -> String {
    var path = raw.removingPercentEncoding ?? raw
    path = path.replacingOccurrences(of: "\\", with: "/")
    var parts: [String] = []
    for part in path.split(separator: "/", omittingEmptySubsequences: true) {
        if part == ".." {
            if !parts.isEmpty { parts.removeLast() }
        } else if part != "." {
            parts.append(String(part))
        }
    }
    return parts.joined(separator: "/")
}

// MARK: - 本地图书文件定位

/// 一本书的正文文件在哪儿：
/// - local（含历史样书）→ `Documents/Books/<fileName>`；
/// - server → `BookCache` 里的离线副本（没下载就没有）。
enum BookFileLocator {
    static func localFileURL(for book: Book) -> URL? {
        guard let fileName = book.fileName?.trimmingCharacters(in: .whitespacesAndNewlines),
              !fileName.isEmpty else { return nil }
        let url = CoverStore.booksDirectory.appendingPathComponent(fileName, isDirectory: false)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return url
    }

    /// server 书先查缓存；未缓存返回 nil（调用方必须提示下载，不许静默回退示例文本）。
    static func cachedFileURL(for book: Book, touch: Bool = true) async -> URL? {
        guard let remotePath = book.remotePath, !remotePath.isEmpty else { return nil }
        return await BookCache.shared.cachedFile(forKey: remotePath, fileExtension: book.format.rawValue, touch: touch)
    }

    /// 不区分来源的统一入口。
    static func fileURL(for book: Book) async -> URL? {
        switch book.originResolved {
        case .local: return localFileURL(for: book)
        case .server: return await cachedFileURL(for: book)
        }
    }
}

// MARK: - 导入

enum ImportServiceError: LocalizedError {
    case unsupportedFormat(String)
    case accessDenied(String)
    case emptyFile(String)
    case copyFailed(String, String)

    var errorDescription: String? {
        switch self {
        case .unsupportedFormat(let name):
            return "「\(name)」不是 EPUB 或 PDF 文件"
        case .accessDenied(let name):
            return "无法读取「\(name)」，请重新从「文件」选择这个文件"
        case .emptyFile(let name):
            return "「\(name)」是空文件"
        case .copyFailed(let name, let reason):
            return "拷贝「\(name)」失败：\(reason)"
        }
    }
}

/// 从「文件」导入本机图书：复制到 `Documents/Books/<id 前 12 位>-<原名>`、
/// 解析书名/作者、写回 `origin = .local`。
enum ImportService {
    /// 导入一个文件；返回可直接 upsert 进书库的 Book（id 由文件名 + 字节数 + 内容抽样决定）。
    static func importBook(at url: URL) async throws -> Book {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }

        let originalName = url.lastPathComponent
        // 格式判定先看魔数（`%PDF-`）再看扩展名，见 `resolvedFormat`。
        let header = headerBytes(at: url, count: 8)
        guard let format = resolvedFormat(fileName: originalName, header: header) else {
            throw ImportServiceError.unsupportedFormat(originalName)
        }

        let byteCount = fileSize(at: url)
        guard byteCount > 0 else { throw ImportServiceError.emptyFile(originalName) }

        // id 必须带内容维度：只按「同名 + 同字节数」的话，两本不同来源的 `book.epub`
        // 恰好大小相同就会得到同一个 id、同一个 `Documents/Books/<id>-book.epub`，
        // 第二次导入把第一本的文件和元数据一起覆盖掉，用户只剩一本。
        let fingerprint = contentFingerprint(at: url)
        let id = Book.localFileID(
            fileName: originalName, byteCount: byteCount, contentFingerprint: fingerprint
        )
        let storedName = "\(id.uuidString.prefix(12))-\(storableName(fileName(originalName, matching: format)))"
        let destination = CoverStore.booksDirectory.appendingPathComponent(storedName, isDirectory: false)

        try ensureBooksDirectory()
        try copy(from: url, to: destination, displayName: originalName)

        let metadata = await metadata(for: destination, format: format)
        let fallbackTitle = (originalName as NSString).deletingPathExtension
        var book = Book(
            title: metadata.title?.isEmpty == false ? metadata.title! : fallbackTitle,
            author: metadata.author ?? "",
            format: format,
            fileName: storedName,
            origin: .local
        )
        book.id = id
        book.remotePath = nil
        book.remoteSize = nil
        book.pageCount = 0
        book.currentPage = 0
        return book
    }

    // MARK: 文件

    private static func ensureBooksDirectory() throws {
        let directory = CoverStore.booksDirectory
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory),
           isDirectory.boolValue {
            return
        }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            throw ImportServiceError.copyFailed("Documents/Books", error.localizedDescription)
        }
    }

    private static func fileSize(at url: URL) -> Int64 {
        if let values = try? url.resourceValues(forKeys: [.fileSizeKey]),
           let size = values.fileSize, size > 0 {
            return Int64(size)
        }
        if let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
           let number = attributes[.size] as? NSNumber {
            return number.int64Value
        }
        return 0
    }

    // MARK: 文本解码 / 格式探测

    /// `GB18030`（GBK / GB2312 的超集）的 `String.Encoding` 包装。
    ///
    /// 老中文 EPUB 的 XHTML 常常**没有** `encoding=` 声明，或者是 `gb2312` / `gbk`；
    /// 以前只试 UTF-8 再退回 Latin-1，中文整章会解成乱码（Latin-1 永远“成功”，
    /// 所以退路把错误藏起来了）。对不上 GB18030 的字节序列解码会返回 nil，
    /// 因此它排在 Latin-1 前面是安全的。
    private static let gb18030Encoding: String.Encoding? = {
        let raw = CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
        )
        guard raw != kCFStringEncodingInvalidId else { return nil }
        return String.Encoding(rawValue: raw)
    }()

    /// 文本解码：UTF-8 → GB18030 → Latin-1。解不出来返回 nil。
    static func decodeText(_ data: Data) -> String? {
        if data.isEmpty { return "" }
        if let text = String(data: data, encoding: .utf8) { return text }
        if let gb = gb18030Encoding, let text = String(data: data, encoding: gb) { return text }
        return String(data: data, encoding: .isoLatin1)
    }

    /// 文件头若干字节，用来做魔数探测；读不到返回空 `Data`。
    static func headerBytes(at url: URL, count: Int = 8) -> Data {
        guard count > 0, let handle = try? FileHandle(forReadingFrom: url) else { return Data() }
        defer { try? handle.close() }
        return (try? handle.read(upToCount: count)) ?? Data()
    }

    /// 导入格式判定：先看魔数（`%PDF-`），再退回扩展名。
    ///
    /// 只信扩展名会漏掉两类真实文件：没有扩展名的 PDF（AirDrop、部分网盘下载），
    /// 以及被误命名成 `.epub` 的 PDF —— 以前这两种都直接抛 `unsupportedFormat`。
    /// 单独的 ZIP（`PK\x03\x04`）不足以认 EPUB：docx / xlsx 也是 ZIP，且导入路径拿不到
    /// MIME（Android 侧同样把「只有 zip 头」判为不支持），所以只在「完全没有扩展名」
    /// 时才用它兜底。
    static func resolvedFormat(fileName: String, header: Data) -> BookFormat? {
        if header.count >= 5, header.starts(with: Array("%PDF-".utf8)) { return .pdf }
        let ext = (fileName as NSString).pathExtension.lowercased()
        if ext == "pdf" { return .pdf }
        if ext == "epub" { return .epub }
        if ext.isEmpty, header.count >= 4,
           header[header.startIndex] == 0x50, header[header.startIndex + 1] == 0x4B,
           header[header.startIndex + 2] == 0x03, header[header.startIndex + 3] == 0x04 {
            return .epub
        }
        return nil
    }

    /// 让存储名带上判定出来的真实扩展名（`book.epub` 实为 PDF → `book.pdf`）。
    ///
    /// 阅读器按 `book.format` 解析，但 `fileName` 也会出现在「分享 / 导出」里；
    /// 扩展名与内容不符会让系统预览与第三方应用都认错格式。
    static func fileName(_ originalName: String, matching format: BookFormat) -> String {
        let ns = originalName as NSString
        if ns.pathExtension.lowercased() == format.rawValue { return originalName }
        let base = ns.deletingPathExtension
        let stem = base.isEmpty ? originalName : base
        return "\(stem).\(format.rawValue)"
    }

    /// 本机已存储书的身份：字节数 + 内容抽样指纹。
    ///
    /// 用来判断「这次导入的文件是不是书库里已经有一份」（旧 id 公式时期导入的同一份
    /// 文件，升级后重导会算出新 id，见 `LibraryStore.upsertImported`）。读不到文件时
    /// 返回 nil——宁可判成新书，也不要把两本不同的书误并成一本。
    struct LocalBookFileSignature: Equatable {
        let byteCount: Int64
        let fingerprint: String
    }

    /// `Documents/Books/<name>` 的身份；文件不存在 / 读不出指纹 → nil。
    static func signature(ofStoredFile name: String) -> LocalBookFileSignature? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let url = CoverStore.booksDirectory.appendingPathComponent(trimmed, isDirectory: false)
        let size = fileSize(at: url)
        guard size > 0 else { return nil }
        let fingerprint = contentFingerprint(at: url)
        guard !fingerprint.isEmpty else { return nil }
        return LocalBookFileSignature(byteCount: size, fingerprint: fingerprint)
    }

    /// 内容抽样摘要：首 4KB + 尾 4KB 的 SHA-256（hex）。
    ///
    /// 整本哈希对 100MB+ 的 PDF 太贵（导入路径要读两遍全文），抽样已经足够区分
    /// 「同名同字节数的不同书」：真出现同首尾 8KB 又同大小的两份，本来也就是同一本书的
    /// 副本。读不到文件时返回空串，id 退回「文件名 + 字节数」，仍是旧行为而不是新 id。
    static func contentFingerprint(at url: URL) -> String {
        let sampleSize = 4096
        guard let handle = try? FileHandle(forReadingFrom: url) else { return "" }
        defer { try? handle.close() }
        var sample = Data()
        if let head = try? handle.read(upToCount: sampleSize) { sample.append(head) }
        if let size = try? handle.seekToEnd(), size > UInt64(sampleSize) {
            let tailStart = size - UInt64(sampleSize)
            if (try? handle.seek(toOffset: tailStart)) != nil,
               let tail = try? handle.read(upToCount: sampleSize) {
                sample.append(tail)
            }
        }
        guard !sample.isEmpty else { return "" }
        let digest = SHA256.hash(data: sample)
        return digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    /// 拷贝到最终位置：先写同目录临时文件，成功后再替换目标。
    ///
    /// 旧实现「目标已存在就先删掉旧文件再 copy」：iCloud /「文件」提供方在中途失败时，
    /// 书架上原来能读的书已经变成「文件不存在」，而 upsert 还没执行——用户只看到
    /// 「导入失败」，旧书却没了。现在失败时目标文件原样不动。
    static func copy(from source: URL, to destination: URL, displayName: String) throws {
        let fileManager = FileManager.default
        let temp = destination.deletingLastPathComponent()
            .appendingPathComponent(".import-\(UUID().uuidString)")
        defer { try? fileManager.removeItem(at: temp) }

        do {
            try fileManager.copyItem(at: source, to: temp)
        } catch {
            // 某些 iCloud /「文件」提供方要求先读取字节才能落地：退化为读 + 写。
            do {
                let data = try Data(contentsOf: source)
                guard !data.isEmpty else { throw ImportServiceError.emptyFile(displayName) }
                try data.write(to: temp, options: [.atomic])
            } catch let inner as ImportServiceError {
                throw inner
            } catch {
                throw ImportServiceError.copyFailed(displayName, error.localizedDescription)
            }
        }

        // 同 id 说明是同一本书重导：新内容落地后才替换旧文件。
        if fileManager.fileExists(atPath: destination.path) {
            _ = try fileManager.replaceItemAt(destination, withItemAt: temp)
        } else {
            try fileManager.moveItem(at: temp, to: destination)
        }
    }

    /// 文件名里可能带控制字符 / 超长名字；保留原样但截断，避免超出文件系统上限。
    static func storableName(_ name: String) -> String {
        let invalid = CharacterSet(charactersIn: "/\\:")
        var cleaned = name.components(separatedBy: invalid).joined(separator: "-")
        cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.isEmpty { cleaned = "book" }
        let ext = (cleaned as NSString).pathExtension
        let base = (cleaned as NSString).deletingPathExtension
        var trimmedBase = String(base.prefix(80))
        if trimmedBase.isEmpty { trimmedBase = "book" }
        return ext.isEmpty ? trimmedBase : trimmedBase + "." + ext
    }

    // MARK: 元数据

    /// 解析书名/作者（EPUB 的 OPF，PDF 的 PDFDocument attributes）；
    /// 失败返回 nil，由调用方用文件名兜底。解析放在后台，不卡主线程。
    private static func metadata(for url: URL, format: BookFormat) async -> (title: String?, author: String?) {
        await Task.detached(priority: .userInitiated) {
            switch format {
            case .epub:
                return BookFileParser.epubMetadata(at: url)
            case .pdf:
                return BookFileParser.pdfMetadata(at: url)
            }
        }.value
    }
}

// MARK: - 正文解析

private extension String {
    /// 空串 / 纯空白视为没有内容（注释正文优先于 alt 兜底）。
    var nilIfEmpty: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

/// EPUB（`ZipReader` + OPF spine，每章一篇）与 PDF（每页一篇）的纯文本解析。
/// 解析结果是「页」数组，供 Reader 直接使用；失败返回 nil，由 Reader 回退示例文本。
// MARK: - 带链接的章节模型

/// 一段可点击的内部链接：页内 Range + 目标章节（父章节在书里的序号）+ 锚点 id。
enum ParsedLinkKind: Sendable, Equatable {
    case internalLink
    case footnote
    /// `<a>` 有 href 但目标解析不出来（本书 h1 的 `href="XXXX…"` 就是这种）：
    /// 对齐 Android EpubLink(target=-1) / Apple Books，保留为只染链接蓝的装饰性文本。
    case decorative
}

/// 章节里的一张图片：`offset` 是章文本里占位符 U+FFFC 的位置。
/// 图注（figcaption）跟着图片走，不再被当成普通正文段落漂到别处。
struct ParsedImage: Sendable, Equatable {
    let offset: Int
    let path: String
    let alt: String
    let caption: String
    let data: Data
}

struct ParsedLink: Sendable, Equatable {
    let range: NSRange
    let targetChapter: Int?
    let anchor: String?
    /// `.footnote` 链接不再跳章，而是弹出 `footnoteText`（Readest 的 noteref 弹窗同思路）。
    let kind: ParsedLinkKind
    /// 注释正文（脚注 / 尾注）。目标在 `linear="no"` 的附属文档里时也能抽出来。
    let footnoteText: String?
    /// 图标型 noteref 的图片路径（`<a><img class="epub-footnote"/></a>`）。data URI 图标没有条目路径，为 nil。
    /// 图标只是一个可点标记，不占插图列表，也不单独成页。
    let iconPath: String?
    /// 图标图片字节：渲染层按它画真实位图（解码失败才回退 SF Symbol 箭头）。
    /// 这里一次性从 zip 里取好，渲染时不再碰文件，翻页不会反复解压。
    let iconData: Data?

    init(range: NSRange, targetChapter: Int?, anchor: String?,
         kind: ParsedLinkKind = .internalLink, footnoteText: String? = nil,
         iconPath: String? = nil, iconData: Data? = nil) {
        self.range = range
        self.targetChapter = targetChapter
        self.anchor = anchor
        self.kind = kind
        self.footnoteText = footnoteText
        self.iconPath = iconPath
        self.iconData = iconData
    }

    /// 这个链接有没有可画的图标资源（路径或 inline 字节，任一即可）。
    var hasIcon: Bool { iconPath != nil || iconData != nil }

    /// 装饰性链接：只影响字体颜色，不跳章、不弹注释。
    var isDecorative: Bool { kind == .decorative }
}

struct ParsedChapter: Sendable, Equatable {
    let title: String
    let text: String
    /// 章节稳定标识：EPUB 为 spine 归一化路径（PDF 为 `pdf/<页下标>`）。
    /// 跨端续读/标注的定位串锚在它上面，不能用数组下标（两端跳页规则不同）。
    let key: String
    let links: [ParsedLink]
    /// 锚点 id → 章节文本内的 UTF-16 偏移。
    let anchors: [String: Int]
    /// 章内图片（含图注）。图片在文本里占一个 U+FFFC 占位符，分页与渲染都按它排版。
    let images: [ParsedImage]

    init(title: String, text: String, key: String, links: [ParsedLink],
         anchors: [String: Int], images: [ParsedImage] = []) {
        self.title = title
        self.text = text
        self.key = key
        self.links = links
        self.anchors = anchors
        self.images = images
    }
}

struct ParsedBook: Sendable, Equatable {
    let chapters: [ParsedChapter]
    let format: BookFormat
}

enum BookFileParser {
    /// 解析结果按 book.id 缓存在内存（同一个文件只解析一次）。
    static func pages(at url: URL, format: BookFormat) -> [String]? {
        switch format {
        case .epub: return epubPages(at: url)
        case .pdf: return pdfPages(at: url)
        }
    }

    // MARK: 带链接解析（分页 / 跳转用）

    /// 解析成「章节 + 内部链接 + 锚点」，供分页器和阅读页做跳转。
    /// 纯文本入口 `pages(at:format:)` 保留给回退路径。
    static func parseBook(at url: URL, format: BookFormat) -> ParsedBook? {
        switch format {
        case .epub: return parseEPUBBook(at: url)
        case .pdf: return parsePDFBook(at: url)
        }
    }

    private static func parsePDFBook(at url: URL) -> ParsedBook? {
        guard let pages = pdfPages(at: url) else { return nil }
        let chapters = pages.enumerated().map { index, text in
            ParsedChapter(title: "第 \(index + 1) 页", text: text, key: "pdf/\(index)", links: [], anchors: [:])
        }
        return ParsedBook(chapters: chapters, format: .pdf)
    }

    private static func parseEPUBBook(at url: URL) -> ParsedBook? {
        guard let package = EPUBPackage(url: url) else { return nil }

        // 先按 spine 顺序解析，并记住每章在 spine 里的位置。
        // 关键：只有真正产出正文的章节才进 chapters；跳转目标必须用
        // 「chapters 坐标系」的下标，不能直接用 spine 下标 —— spine 里被跳过的封面页 / 空页
        // 会让所有内链整体偏移，最终 `indices.contains` 把链接静默丢掉。
        var spineIndexByPath: [String: Int] = [:]
        for (index, path) in package.spine.enumerated() where spineIndexByPath[path] == nil {
            spineIndexByPath[path] = index
        }

        struct Draft {
            let path: String
            let spineIndex: Int
            let title: String
            let text: String
            let html: String
            let anchors: [String: Int]
            let rawLinks: [RawLink]
            let rawImages: [RawImage]
        }

        var drafts: [Draft] = []
        for (spineIndex, path) in package.spine.enumerated() {
            guard let data = package.data(forPath: path),
                  let html = ImportService.decodeText(data) else {
                continue
            }
            let parsed = linkedChapter(fromHTML: html)
            guard !parsed.text.isEmpty else { continue }
            drafts.append(Draft(
                path: path,
                spineIndex: spineIndex,
                title: chapterTitle(fromHTML: html, index: drafts.count),
                text: parsed.text,
                html: html,
                anchors: parsed.anchors,
                rawLinks: parsed.links,
                rawImages: parsed.images
            ))
        }

        // `linear="no"` 的 spine 文档通常是脚注 / 尾注页：不进正文顺序，但注释链接
        // 必须能从里面抽到正文，否则点脚注号毫无反应。
        var auxiliaryByPath: [String: (text: String, html: String, anchors: [String: Int])] = [:]
        for path in package.nonlinearSpine {
            let key = normalizedEntryPath(path)
            guard auxiliaryByPath[key] == nil,
                  let data = package.data(forPath: path),
                  let html = ImportService.decodeText(data) else {
                continue
            }
            let parsed = linkedChapter(fromHTML: html)
            if !parsed.text.isEmpty {
                auxiliaryByPath[key] = (parsed.text, html, parsed.anchors)
            }
        }

        // path（归一化后）→ 章下标；spine 下标 → 章下标；path → 章文本 / 原始 HTML（注释抽取用）。
        var chapterIndexByPath: [String: Int] = [:]
        var chapterIndexBySpine: [Int: Int] = [:]
        var textByPath: [String: (text: String, html: String, anchors: [String: Int])] = [:]
        for (chapterIndex, draft) in drafts.enumerated() {
            chapterIndexBySpine[draft.spineIndex] = chapterIndex
            let key = normalizedEntryPath(draft.path)
            if chapterIndexByPath[key] == nil { chapterIndexByPath[key] = chapterIndex }
            if textByPath[key] == nil { textByPath[key] = (draft.text, draft.html, draft.anchors) }
        }

        var chapters: [ParsedChapter] = []
        chapters.reserveCapacity(drafts.count)
        for draft in drafts {
            let base = (draft.path as NSString).deletingLastPathComponent
            let ownPath = normalizedEntryPath(draft.path)
            let links: [ParsedLink] = draft.rawLinks.compactMap { raw -> ParsedLink? in
                guard let href = raw.href?.trimmingCharacters(in: .whitespacesAndNewlines), !href.isEmpty else {
                    return nil
                }
                let pieces = href.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
                let pathPart = String(pieces.first ?? "").trimmingCharacters(in: .whitespaces)
                let anchor = pieces.count > 1 ? String(pieces[1]).trimmingCharacters(in: .whitespaces) : nil
                let resolvedPath: String
                if pathPart.isEmpty || pathPart == "." {
                    resolvedPath = ownPath
                } else {
                    resolvedPath = normalizedEntryPath(base.isEmpty ? pathPart : base + "/" + pathPart)
                }

                var target: Int?
                if pathPart.isEmpty || pathPart == "." {
                    target = chapterIndexBySpine[draft.spineIndex]
                } else {
                    target = chapterIndexByPath[resolvedPath]
                        ?? spineIndexByPath[resolvedPath].flatMap { chapterIndexBySpine[$0] }
                }

                // 注释（脚注 / 尾注）的两种行为（对齐 Android / Apple Books）：
                //  · 弹出型：同文件锚点、aside[epub:type=footnote|endnote]、图标型标记、
                //    或目标根本不在正文页序里 → 点击直接弹面板（不跳页、不询问）。
                //  · 跳转型：跨文档尾注（如 K-Pop 的 bm01.xhtml）→ 直接跳过去。
                var note: NoteTarget?
                if raw.isFootnote, let anchor, !anchor.isEmpty {
                    let docHTML: String?
                    if resolvedPath == ownPath {
                        docHTML = draft.html
                    } else {
                        docHTML = textByPath[resolvedPath]?.html ?? auxiliaryByPath[resolvedPath]?.html
                    }
                    if let docHTML {
                        note = Self.noteTarget(fromHTML: docHTML, anchorID: anchor)
                    }
                }
                let popsUp = raw.isFootnote && anchor?.isEmpty == false && (
                    raw.sameDoc || raw.icon != nil || note?.noteBlock == true ||
                        (target == nil && note != nil)
                )
                // 图标型标记取不到 aside 正文时，用 <img alt> 兜底（多数书的 alt 就是注释全文）。
                let footnoteText: String? = popsUp
                    ? (note?.text.trimmingCharacters(in: .whitespacesAndNewlines)
                        .nilIfEmpty ?? raw.iconAlt?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty)
                    : nil

                if target == nil, footnoteText == nil, raw.icon == nil {
                    // 与 Android EpubParser.resolveChapters 对齐：无法解析的 href 不丢文本，
                    // 保留成 EpubLink(target=-1) 式的装饰性链接。本书每章 h1 都被
                    // `<a id="chapterN" href="XXXX…">` 包住，丢弃就会让标题保持正文色；
                    // Apple Books / 安卓都把它按链接蓝渲染。这里只记 Range，不写 link 点击。
                    guard raw.range.length > 0 else { return nil }
                    return ParsedLink(range: raw.range, targetChapter: nil, anchor: nil,
                                      kind: .decorative)
                }
                let isFootnote = footnoteText?.isEmpty == false
                let icon = raw.icon.flatMap { Self.iconAsset($0, base: base, package: package) }
                return ParsedLink(
                    range: raw.range,
                    targetChapter: target,
                    anchor: (anchor?.isEmpty == false) ? anchor : nil,
                    kind: isFootnote ? .footnote : .internalLink,
                    footnoteText: isFootnote ? footnoteText : nil,
                    iconPath: icon?.path,
                    iconData: icon?.data
                )
            }

            let images: [ParsedImage] = draft.rawImages.compactMap { raw in
                guard let src = raw.src, !src.isEmpty else { return nil }
                let path = Self.resolveEntry(src, base: base)
                guard let data = package.data(forPath: path) else { return nil }
                return ParsedImage(
                    offset: raw.offset,
                    path: normalizedEntryPath(path),
                    alt: raw.alt,
                    caption: Self.effectiveCaption(figcaption: raw.caption, alt: raw.alt),
                    data: data
                )
            }

            chapters.append(ParsedChapter(
                title: package.tocTitles[ownPath] ?? draft.title,
                text: draft.text,
                key: ownPath,
                links: links,
                anchors: draft.anchors,
                images: images
            ))
        }

        // spine 坏掉时退化为「manifest 里所有 HTML，按文件名顺序」（此时链接全部禁用）。
        if chapters.isEmpty {
            for path in package.htmlItems.sorted() {
                guard let data = package.data(forPath: path),
                      let html = ImportService.decodeText(data) else {
                    continue
                }
                let parsed = linkedChapter(fromHTML: html)
                guard !parsed.text.isEmpty else { continue }
                let base = (path as NSString).deletingLastPathComponent
                let images: [ParsedImage] = parsed.images.compactMap { raw in
                    guard let src = raw.src, !src.isEmpty else { return nil }
                    let resolved = Self.resolveEntry(src, base: base)
                    guard let data = package.data(forPath: resolved) else { return nil }
                    return ParsedImage(
                        offset: raw.offset,
                        path: normalizedEntryPath(resolved),
                        alt: raw.alt,
                        caption: Self.effectiveCaption(figcaption: raw.caption, alt: raw.alt),
                        data: data
                    )
                }
                chapters.append(ParsedChapter(
                    title: chapterTitle(fromHTML: html, index: chapters.count),
                    text: parsed.text,
                    key: normalizedEntryPath(path),
                    links: [],
                    anchors: parsed.anchors,
                    images: images
                ))
            }
        }

        guard !chapters.isEmpty else { return nil }
        return ParsedBook(chapters: chapters, format: .epub)
    }

    private struct RawLink {
        let range: NSRange
        let href: String?
        let isFootnote: Bool
        /// href 只有 `#anchor`：目标与被引用文字在同一文档里。
        let sameDoc: Bool
        /// 链接里包的图（图标型 noteref 标记）原始 src / alt。
        let icon: String?
        let iconAlt: String?
    }

    private struct RawImage {
        let offset: Int
        let src: String?
        let alt: String
        let caption: String
    }

    #if DEBUG
    /// 测试探针：验证 figcaption 被消费且不会重复出现在正文里。
    /// 只暴露纯解析结果，不改变生产路径。
    static func chapterProbe(fromHTML html: String) -> (text: String, images: [(offset: Int, caption: String)]) {
        let parsed = linkedChapter(fromHTML: html)
        return (parsed.text, parsed.images.map { ($0.offset, $0.caption) })
    }
    #endif

    /// 一次遍历 HTML：同时产出纯文本、链接 Range（UTF-16）、锚点、图片与图注。
    /// 偏移必须落在**解码 + 折叠空白后的文本**上，所以这里不做会改变整体偏移的全局替换。
    private static func linkedChapter(fromHTML html: String) -> (text: String, links: [RawLink], anchors: [String: Int], images: [RawImage]) {
        var cleaned = Self.strippingNonContentBlocks(html)
        let figureCaptions = Self.figureCaptions(in: cleaned)
        // 图注已经跟着图片存了，原 `<figcaption>` 段落不能再当普通正文拼进去，
        // 否则同一段文字在图片下方出现两次（图注 + 正文）。
        let figcaptionSkipRanges = Self.captionedFigcaptionRanges(in: cleaned, captions: figureCaptions)
        let ns = cleaned as NSString
        guard let regex = try? NSRegularExpression(pattern: "<[^>]*>", options: []) else {
            return (Self.plainText(fromHTML: html), [], [:], [])
        }

        var output = ""
        var length = 0
        var links: [RawLink] = []
        var anchors: [String: Int] = [:]
        var images: [RawImage] = []
        var openLink: (start: Int, href: String?, isFootnote: Bool,
                       icon: String?, iconAlt: String?, iconMarked: Bool)?
        var openLinkHadSuperscript = false
        var superscriptDepth = 0
        var cursor = 0
        // 就地注释块（`aside[epub:type=footnote]` 等）不进正文：它的文字只应该出现在
        // 点开的注释面板里。块内的 id 仍然记成锚点，「跳到注释」和 noteref 的目标解析照常。
        var skipTag: String?
        var skipDepth = 0

        func closeOpenLink() {
            guard let open = openLink else { return }
            // 图标型 noteref（`<a> <img/></a>`）：链接里只有空白（或压根没字）时，把那段
            // 空白换成 **恰好 1 个** U+FFFC——与 Android 同一口径，图标在两端都占 1 个
            // 可点字符。以前这里要求「链接长度 == 起点」，而 `<a> <img/></a>` 里的空白
            // 会被保留下来，于是同一本书 iOS 不补占位符、Android 补，双端章内偏移分叉。
            if open.icon != nil {
                if length > open.start {
                    let tail = String(decoding: output.utf16.dropFirst(open.start), as: UTF16.self)
                    if tail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        let cut = String.Index(utf16Offset: open.start, in: output)
                        output = String(output[..<cut])
                        length = open.start
                    }
                }
                if length == open.start {
                    output += "\u{FFFC}"
                    length += 1
                }
            }
            if length > open.start {
                links.append(RawLink(
                    range: NSRange(location: open.start, length: length - open.start),
                    href: open.href,
                    isFootnote: open.isFootnote || openLinkHadSuperscript || open.iconMarked,
                    sameDoc: open.href?.trimmingCharacters(in: .whitespacesAndNewlines)
                        .hasPrefix("#") == true,
                    icon: open.icon,
                    iconAlt: open.iconAlt
                ))
            }
            openLink = nil
            openLinkHadSuperscript = false
        }

        func trimTrailingSpaces() {
            while output.hasSuffix(" ") {
                output.removeLast()
                length -= 1
            }
        }

        func appendText(_ raw: String) {
            guard !raw.isEmpty else { return }
            let decoded = Self.decodeEntities(in: raw)
            var collapsed = Self.replacing(#"[ \t\r\n\u00A0]+"#, in: decoded, with: " ")
            guard !collapsed.isEmpty else { return }
            // 与 Android 同一口径：紧跟在空格/换行后的前导空格没有任何排版意义，丢掉。
            // 否则块之间的源码缩进会在正文里留成「\n 」这种隐形字符，两端偏移对不上。
            if output.hasSuffix(" ") || output.hasSuffix("\n") {
                while collapsed.hasPrefix(" ") { collapsed.removeFirst() }
            }
            guard !collapsed.isEmpty else { return }
            output += collapsed
            length += collapsed.utf16.count
        }

        func appendMarker(_ marker: String) {
            trimTrailingSpaces()
            if output.isEmpty { return }
            // 与 Android `appendNewline()` 同一条规则：尾部换行封顶 2 个，任何块级/换行
            // 标记最多补到 2。以前 iOS 对 "\n" 只判 `hasSuffix("\n\n")`，连续块会堆到
            // 3 个以上换行，同一章比 Android 多几十个字符，章内偏移就分叉了。
            var trailingNewlines = 0
            for character in output.reversed() {
                guard character == "\n" else { break }
                trailingNewlines += 1
            }
            guard trailingNewlines < 2 else { return }
            output += "\n"
            length += 1
        }

        for match in regex.matches(in: cleaned, range: NSRange(location: 0, length: ns.length)) {
            let matchStart = match.range.location
            let tag = ns.substring(with: match.range)
            let lower = tag.lowercased()
            let closing = lower.hasPrefix("</")
            let name = Self.tagName(in: tag)
            let selfClosing = tag.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("/>")
            // 正在跳过注释块：块内文字、链接、图片一律不进正文，只记 id 锚点。
            if skipDepth > 0 {
                if !closing, name == skipTag, !selfClosing {
                    skipDepth += 1
                } else if closing, name == skipTag {
                    skipDepth -= 1
                    if skipDepth == 0 { skipTag = nil }
                }
                if !closing, let id = Self.attributeValue("id", in: tag), anchors[id] == nil {
                    anchors[id] = length
                }
                cursor = match.range.location + match.range.length
                continue
            }
            // 落在要跳过的 figcaption 块里：连标签带里面的文字一起忽略。
            if figcaptionSkipRanges.contains(where: {
                matchStart >= $0.location && matchStart < NSMaxRange($0)
            }) {
                cursor = match.range.location + match.range.length
                continue
            }
            if match.range.location > cursor {
                let gap = NSRange(location: cursor, length: match.range.location - cursor)
                let insideSkippedCaption = figcaptionSkipRanges.contains(where: {
                    gap.location >= $0.location && NSMaxRange(gap) <= NSMaxRange($0)
                })
                if !insideSkippedCaption {
                    appendText(ns.substring(with: gap))
                }
            }
            // 就地注释块开标签：从这里开始整块不进正文（见 skipTag 说明）。
            if !closing, !selfClosing, Self.isNoteBlockTag(tag) {
                closeOpenLink()
                skipTag = name
                skipDepth = 1
                if let id = Self.attributeValue("id", in: tag), anchors[id] == nil {
                    anchors[id] = length
                }
                cursor = match.range.location + match.range.length
                continue
            }

            if name == "a" {
                if closing {
                    // 收链接只有一处实现：图标型 noteref 的占位符口径也在里面。
                    closeOpenLink()
                } else {
                    let isFootnote = superscriptDepth > 0 || Self.isFootnoteAnchor(tag: tag)
                    if let id = Self.attributeValue("id", in: tag), anchors[id] == nil {
                        anchors[id] = length
                    }
                    // 只有「带 href 且非自闭合」的 <a> 才是链接。`<a id="page2"/>` 与
                    // `<a id="fn1">` 只是跳转落点；旧实现一律开链接，会把后面第一个真正的
                    // </a> 当成它的结束，夹在中间的 noteref 整条消失（K-Pop 实测）。
                    let href = Self.attributeValue("href", in: tag)
                    let selfClosing = tag.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("/>")
                    if openLink == nil, let href, !selfClosing {
                        openLink = (length, href, isFootnote, nil, nil, false)
                        openLinkHadSuperscript = false
                    }
                }
            } else if name == "sup" {
                if closing {
                    superscriptDepth = max(0, superscriptDepth - 1)
                } else {
                    superscriptDepth += 1
                    if openLink != nil { openLinkHadSuperscript = true }
                    if let id = Self.attributeValue("id", in: tag), anchors[id] == nil {
                        anchors[id] = length
                    }
                }
            } else if name == "img", !closing {
                // 链接里的图是图标型 noteref 标记，不是正文插图：记成链接的 icon，绝不单独成页。
                if var open = openLink {
                    let src = Self.attributeValue("src", in: tag)
                    if open.icon == nil, let src, !src.isEmpty {
                        open.icon = src
                        open.iconAlt = Self.attributeValue("alt", in: tag)?
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                    if Self.isFootnoteMarker(tag: tag) { open.iconMarked = true }
                    openLink = open
                } else {
                    // 不在链接里的脚注图标（class 含 footnote）也不进插图列表。
                    let src = Self.attributeValue("src", in: tag)
                    let alt = Self.attributeValue("alt", in: tag)?
                        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    if let src, !src.isEmpty, !src.lowercased().hasPrefix("data:"),
                       !Self.isFootnoteMarker(tag: tag) {
                        appendMarker("\n")
                        let offset = length
                        output += "\u{FFFC}"
                        length += 1
                        appendMarker("\n")
                        let caption = figureCaptions[src]?
                            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                        // 图注只存进 ParsedImage，由渲染端并进图片 attachment；
                        // 不再作为正文段落出现，也不会被重复渲染。
                        images.append(RawImage(offset: offset, src: src, alt: alt, caption: caption))
                    }
                }
            } else if name == "br", !closing {
                appendMarker("\n")
            } else if (name == "td" || name == "th") && closing {
                if output.isEmpty { output += " " } else if !output.hasSuffix(" ") { output += " "; length += 1 }
            } else if closing, Self.isBlockEndTag(lower) {
                appendMarker("\n\n")
            } else if !closing, let id = Self.attributeValue("id", in: tag), anchors[id] == nil {
                anchors[id] = length
            }

            cursor = match.range.location + match.range.length
        }
        if cursor < ns.length {
            appendText(ns.substring(from: cursor))
        }

        // 统一裁掉首尾空白，并把 Range / 锚点 / 图片占位符跟着平移。
        let rawText = output
        let nsText = rawText as NSString
        var start = 0
        var end = nsText.length
        while start < end, let scalar = UnicodeScalar(nsText.character(at: start)),
              CharacterSet.whitespacesAndNewlines.contains(scalar) {
            start += 1
        }
        while end > start, let scalar = UnicodeScalar(nsText.character(at: end - 1)),
              CharacterSet.whitespacesAndNewlines.contains(scalar) {
            end -= 1
        }
        let kept = NSRange(location: start, length: max(0, end - start))
        let text = nsText.substring(with: kept)

        let adjustedLinks: [RawLink] = links.compactMap { link in
            let clipped = NSIntersectionRange(link.range, kept)
            guard clipped.length > 0 else { return nil }
            return RawLink(
                range: NSRange(location: clipped.location - start, length: clipped.length),
                href: link.href,
                isFootnote: link.isFootnote,
                sameDoc: link.sameDoc,
                icon: link.icon,
                iconAlt: link.iconAlt
            )
        }
        var adjustedAnchors: [String: Int] = [:]
        for (id, offset) in anchors {
            // 章首锚点可能落在被裁掉的前导空白里：夹到 0，别把「页首」丢掉。
            let shifted = offset <= start ? 0 : offset - start
            if shifted >= 0, shifted <= text.utf16.count { adjustedAnchors[id] = shifted }
        }
        let adjustedImages: [RawImage] = images.compactMap { image in
            let shifted = image.offset - start
            guard shifted >= 0, shifted < text.utf16.count else { return nil }
            return RawImage(offset: shifted, src: image.src, alt: image.alt, caption: image.caption)
        }
        return (text, adjustedLinks, adjustedAnchors, adjustedImages)
    }

    /// 图片说明的唯一口径：`<figcaption>` 优先；没有图注时，只有**自然语言** alt 才能兜底。
    ///
    /// EPUB 导出器常把图片文件名/序号塞进 `alt`（本书 9 张插图全是 `img53`…`img61`）。
    /// 这类机械编号不是图注，直接当说明渲染就会在每张图下方多出一行“图片号”。
    /// `figcaption` 不受影响，仍原样使用。
    static func effectiveCaption(figcaption: String, alt: String) -> String {
        let caption = figcaption.trimmingCharacters(in: .whitespacesAndNewlines)
        if !caption.isEmpty { return caption }
        let fallback = alt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !fallback.isEmpty, !isMechanicalImageAlt(fallback) else { return "" }
        return fallback
    }

    /// 机械图片 alt 的判定：**整串只有一个图片标签/编号**才算机械。
    ///
    /// 命中：`img53` / `IMG_0001` / `image12` / `Image00052.jpg` / `图1` / `插图3` /
    /// `图 1-2` / `Figure 1` / `Fig. 1` / 裸 `image`（可带扩展名）。
    /// 不命中（保留作图注）：
    ///  - 多词/句子 alt：`img53 孙中山像`、`A portrait of Sun Yat-sen`；
    ///  - `Figure`/`图` 后还有自然语言：`Figure 1 文本`、`图1：孙中山在伦敦的寓所`。
    ///
    /// 关键点是 `$` 锚定整串：只要编号后面还有任何文字，就视为可读说明。
    static func isMechanicalImageAlt(_ alt: String) -> Bool {
        var trimmed = alt.trimmingCharacters(in: .whitespacesAndNewlines)
        // 末尾标点不构成说明：`Figure 1.` / `图1：` / `插图3、` 仍是编号。
        while let last = trimmed.last, "，。、；：！？,.;:!?".contains(last) {
            trimmed.removeLast()
        }
        guard !trimmed.isEmpty else { return false }
        let label = #"(?:img|image|picture|pic|photo|photograph|illustration|figure|fig|dsc|scan|图片|插图|图)"#
        // 阿拉伯数字（可带 `1-2` / `1.2` 子编号和 `1a` 后缀）或中文数字。
        let number = #"(?:\d+(?:[.\-_]\d+)*[a-z]?|[一二三四五六七八九十百]+)"#
        let fileExtension = #"(?:\.(?:jpg|jpeg|png|gif|webp|bmp|tif|tiff))"#
        let pattern = "^" + label + #"(?:[\s_\-.]*"# + number + ")?" + fileExtension + "?$"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return false
        }
        let range = NSRange(location: 0, length: (trimmed as NSString).length)
        return regex.firstMatch(in: trimmed, range: range) != nil
    }

    /// `<figure>` 里的 `<img>` → `<figcaption>` 文字。图注跟图片一起存，渲染时贴在图片下方，
    /// 不再作为普通段落被拼到上一段末尾。
    private static func figureCaptions(in html: String) -> [String: String] {
        var result: [String: String] = [:]
        guard let figure = try? NSRegularExpression(pattern: #"(?is)<figure[^>]*>(.*?)</figure>"#, options: []) else {
            return result
        }
        let ns = html as NSString
        for match in figure.matches(in: html, range: NSRange(location: 0, length: ns.length)) {
            let block = ns.substring(with: match.range)
            guard let imgTag = Self.firstTag("img", in: block),
                  let src = Self.attributeValue("src", in: imgTag) else { continue }
            var caption = ""
            if let capRegex = try? NSRegularExpression(pattern: #"(?is)<figcaption[^>]*>(.*?)</figcaption>"#, options: []),
               let capMatch = capRegex.firstMatch(in: block, range: NSRange(location: 0, length: (block as NSString).length)) {
                let inner = (block as NSString).substring(with: capMatch.range(at: 1))
                caption = Self.strippingCaption(inner)
            }
            if !caption.isEmpty, result[src] == nil {
                result[src] = caption
            }
        }
        return result
    }

    /// 已经捕获图注的 `<figcaption>` 在 HTML 里的整段 Range：解析正文时整段跳过，
    /// 避免图注文字既作为图片说明、又作为普通段落出现两次。
    private static func captionedFigcaptionRanges(in html: String, captions: [String: String]) -> [NSRange] {
        var ranges: [NSRange] = []
        guard let figure = try? NSRegularExpression(pattern: #"(?is)<figure[^>]*>(.*?)</figure>"#, options: []),
              let capRegex = try? NSRegularExpression(pattern: #"(?is)<figcaption[^>]*>.*?</figcaption>"#, options: []) else {
            return ranges
        }
        let ns = html as NSString
        for match in figure.matches(in: html, range: NSRange(location: 0, length: ns.length)) {
            let block = ns.substring(with: match.range)
            guard let imgTag = Self.firstTag("img", in: block),
                  let src = Self.attributeValue("src", in: imgTag),
                  let caption = captions[src], !caption.isEmpty,
                  let capMatch = capRegex.firstMatch(in: block, range: NSRange(location: 0, length: (block as NSString).length)) else { continue }
            let global = NSRange(
                location: match.range.location + capMatch.range.location,
                length: capMatch.range.length
            )
            ranges.append(global)
        }
        return ranges
    }

    private static func firstTag(_ name: String, in text: String) -> String? {
        let pattern = "<" + name + #"\s[^>]*"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
        guard let match = regex.firstMatch(in: text, range: NSRange(location: 0, length: (text as NSString).length)) else {
            return nil
        }
        return (text as NSString).substring(with: match.range)
    }

    private static func strippingCaption(_ text: String) -> String {
        let stripped = Self.replacing(#"<[^>]*>"#, in: text, with: " ")
        let decoded = Self.decodeEntities(in: stripped)
        return Self.replacing(#"[ \t\r\n\u00A0]+"#, in: decoded, with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 注释目标：正文 + 是否 `aside[epub:type=footnote|endnote]` 这类就地注释块。
    struct NoteTarget {
        let text: String
        let noteBlock: Bool
    }

    /// 块级元素：注释正文的边界、以及多段拼接的分隔。
    private static let noteBlockTags: Set<String> = [
        "p", "div", "li", "ul", "ol", "dl", "dd", "dt", "td", "th", "tr", "blockquote",
        "aside", "section", "article", "figure", "figcaption", "pre",
        "h1", "h2", "h3", "h4", "h5", "h6",
    ]

    /// 段落级块：读注释正文时到 `</p>` / `</li>` 就停，不越过它去拿下一段正文。
    private static let noteParagraphTags: Set<String> = [
        "p", "li", "dd", "dt", "td", "th", "blockquote", "figcaption", "pre",
        "h1", "h2", "h3", "h4", "h5", "h6",
    ]

    /// 只由这些字形组成的链接是「返回正文」的回跳箭头。
    private static let backlinkGlyphs = "↩↑↵⇧⏎↖←」』"

    /// 注释弹窗正文上限：href 指向整节尾注时也只取开头一段。
    private static let maxNoteChars = 1000

    private final class NoteNode {
        let tag: String
        let attributes: [String: String]
        var text: String?
        var children: [NoteNode] = []
        weak var parent: NoteNode?

        init(tag: String, attributes: [String: String] = [:], text: String? = nil) {
            self.tag = tag
            self.attributes = attributes
            self.text = text
        }

        var id: String? {
            attributes["id"] ?? attributes["xml:id"]
        }

        var textContent: String {
            if let text { return text }
            return children.map(\.textContent).joined()
        }

        func descendants(tag name: String) -> [NoteNode] {
            var result: [NoteNode] = []
            for child in children {
                if child.tag == name { result.append(child) }
                result.append(contentsOf: child.descendants(tag: name))
            }
            return result
        }
    }

    /// 从 HTML 建一棵宽松的标签树。真实 EPUB 常带 `&nbsp;` 等 XML 未定义实体，
    /// Foundation 的 XMLParser 会直接失败；这里按标签流建树，只求注释抽取够稳。
    private static func noteTree(from html: String) -> NoteNode {
        let cleaned = Self.strippingNonContentBlocks(html)
        let root = NoteNode(tag: "#root")
        var stack: [NoteNode] = [root]
        guard let regex = try? NSRegularExpression(pattern: "<[^>]*>", options: []) else { return root }
        let ns = cleaned as NSString
        var cursor = 0

        func appendText(_ raw: String) {
            guard !raw.isEmpty else { return }
            let node = NoteNode(tag: "#text", text: Self.decodeEntities(in: raw))
            node.parent = stack.last
            stack.last?.children.append(node)
        }

        for match in regex.matches(in: cleaned, range: NSRange(location: 0, length: ns.length)) {
            if match.range.location > cursor {
                appendText(ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor)))
            }
            let tag = ns.substring(with: match.range)
            let lower = tag.lowercased()
            guard let name = Self.tagName(in: tag) else {
                cursor = match.range.location + match.range.length
                continue
            }
            if lower.hasPrefix("</") {
                if let index = stack.lastIndex(where: { $0.tag == name }), index > 0 {
                    stack.removeSubrange(index..<stack.count)
                }
            } else {
                let node = NoteNode(tag: name, attributes: Self.tagAttributes(in: tag))
                node.parent = stack.last
                stack.last?.children.append(node)
                let selfClosing = tag.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("/>")
                let voidTags: Set<String> = ["br", "img", "hr", "meta", "link", "input",
                                             "area", "base", "embed", "source", "track", "wbr", "col"]
                if !selfClosing, !voidTags.contains(name) { stack.append(node) }
            }
            cursor = match.range.location + match.range.length
        }
        if cursor < ns.length { appendText(ns.substring(from: cursor)) }
        return root
    }

    private static func tagAttributes(in tag: String) -> [String: String] {
        var result: [String: String] = [:]
        guard let regex = try? NSRegularExpression(
            pattern: #"([A-Za-z_:][A-Za-z0-9_:.\-]*)\s*=\s*(\"([^\"]*)\"|'([^']*)')"#,
            options: []
        ) else { return result }
        let ns = tag as NSString
        for match in regex.matches(in: tag, range: NSRange(location: 0, length: ns.length)) {
            let name = ns.substring(with: match.range(at: 1)).lowercased()
            var value = match.range(at: 3).location != NSNotFound
                ? ns.substring(with: match.range(at: 3))
                : ns.substring(with: match.range(at: 4))
            value = Self.decodeEntities(in: value)
            if result[name] == nil { result[name] = value }
        }
        return result
    }

    private static func findNoteNode(_ root: NoteNode, id: String) -> NoteNode? {
        var loose: NoteNode?
        func walk(_ node: NoteNode) {
            if node.id == id { loose = loose ?? node }
            for child in node.children { walk(child) }
        }
        walk(root)
        if let loose { return loose }
        func walkLoose(_ node: NoteNode) {
            if let nodeID = node.id, nodeID.caseInsensitiveCompare(id) == .orderedSame {
                loose = loose ?? node
            }
            for child in node.children { walkLoose(child) }
        }
        walkLoose(root)
        return loose
    }

    /// 取「锚点所指的注释正文」。取不到时返回 nil：调用方保持普通内链，绝不弹空面板。
    static func extractNoteText(fromHTML html: String, anchorID: String) -> String? {
        guard let target = noteTarget(fromHTML: html, anchorID: anchorID) else { return nil }
        let trimmed = target.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return trimmed.count <= maxNoteChars
            ? trimmed
            : String(trimmed.prefix(maxNoteChars)).trimmingCharacters(in: .whitespacesAndNewlines) + "…"
    }

    private static func noteTarget(fromHTML html: String, anchorID: String) -> NoteTarget? {
        let id = anchorID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else { return nil }
        let root = noteTree(from: html)
        guard let element = findNoteNode(root, id: id) else { return nil }
        let fullText = domNoteText(element).trimmingCharacters(in: .whitespacesAndNewlines)
        let text = fullText.count <= maxNoteChars
            ? fullText
            : String(fullText.prefix(maxNoteChars)).trimmingCharacters(in: .whitespacesAndNewlines) + "…"
        return NoteTarget(text: text, noteBlock: isNoteBlockElement(element))
    }

    /// 目标元素是不是 `aside/section[epub:type=footnote|endnote]` 这类「就地注释块」。
    private static func isNoteBlockElement(_ element: NoteNode) -> Bool {
        guard noteBlockTags.contains(element.tag) else { return false }
        let type = (element.attributes["epub:type"] ?? element.attributes["type"] ?? "").lowercased()
        let role = (element.attributes["role"] ?? "").lowercased()
        return type.contains("footnote") || type.contains("endnote") ||
            role == "doc-footnote" || role == "doc-endnote"
    }

    /// 开标签是不是就地注释块（与 `isNoteBlockElement` 同一判据，只是工作在原始标签上）。
    /// 判据必须两端逐字一致：注释块一旦进正文，同一章在两端的字符偏移就不同，
    /// 跨设备写下的 `ep:` locator 会互相错位。
    private static func isNoteBlockTag(_ tag: String) -> Bool {
        let name = Self.tagName(in: tag)
        guard ["aside", "section", "div", "article", "p", "li", "ol", "ul", "blockquote", "td"]
            .contains(name) else { return false }
        let type = (Self.attributeValue("epub:type", in: tag)
                    ?? Self.attributeValue("type", in: tag) ?? "").lowercased()
        let role = (Self.attributeValue("role", in: tag) ?? "").lowercased()
        return type.contains("footnote") || type.contains("endnote") ||
            role == "doc-footnote" || role == "doc-endnote"
    }

    /// 注释正文的两种真实形态：
    ///  1. 锚点自己是块（`<div id="fn1"><p>…</p><p>…</p></div>`、`<aside …>`）→ 取整块，多段拼接；
    ///  2. 锚点是正文里的内联标记（K-Pop 的 `<p><a id="fn1">1</a>. James Boswell…</p>`）
    ///     → 注释正文是它的兄弟文本，取所在段落块并剥掉开头序号。
    private static func domNoteText(_ element: NoteNode) -> String {
        if noteBlockTags.contains(element.tag) {
            let paragraphs = element.descendants(tag: "p")
            if !paragraphs.isEmpty {
                let joined = paragraphs
                    .map { blockText($0) }
                    .filter { !$0.isEmpty }
                    .joined(separator: "\n\n")
                if !joined.isEmpty { return joined }
            }
            let own = stripLeadingNoteMarker(blockText(element))
            if !own.isEmpty { return own }
        }

        guard let block = nearestNoteBlock(element) else {
            return element.textContent.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        // 容器块（div/section）里可能并排堆着好几条注释：遇到下一个带 id 的块就收手。
        let stopAtBlockId = !noteParagraphTags.contains(block.tag)
        let marker = element.textContent.trimmingCharacters(in: .whitespacesAndNewlines)
        let tail = textAfter(element, block: block, stopAtBlockId: stopAtBlockId)
        let body = stripLeadingNoteMarker(tail, marker: marker)
        if !body.isEmpty { return body }
        // 锚点挂在段末（`<p>注释正文<a id="fn1"/></p>`）：正文在锚点之前，退回整段。
        return stripLeadingNoteMarker(blockText(block), marker: marker)
    }

    private static func nearestNoteBlock(_ element: NoteNode) -> NoteNode? {
        var node = element.parent
        var container: NoteNode?
        while let candidate = node, candidate.tag != "#root" {
            if noteParagraphTags.contains(candidate.tag) { return candidate }
            if container == nil, noteBlockTags.contains(candidate.tag) { container = candidate }
            node = candidate.parent
        }
        return container
    }

    private static func textAfter(_ element: NoteNode, block: NoteNode,
                                  stopAtBlockId: Bool) -> String {
        var result = ""
        var node = element
        while true {
            guard let parent = node.parent,
                  let index = parent.children.firstIndex(where: { $0 === node }) else { break }
            for sibling in parent.children[(index + 1)...] {
                if appendNodeText(sibling, into: &result, stopAtBlockId: stopAtBlockId) {
                    return result
                }
            }
            if parent === block { break }
            node = parent
        }
        return result
    }

    /// 整个块（跳过回跳链接），块内多段之间留空行。
    private static func blockText(_ element: NoteNode) -> String {
        var result = ""
        _ = appendNodeText(element, into: &result, stopAtBlockId: false)
        return normalizeNoteText(result)
    }

    /// 返回 true 表示「撞到下一条注释的块」，调用方应停止收集。
    private static func appendNodeText(_ node: NoteNode, into result: inout String,
                                       stopAtBlockId: Bool) -> Bool {
        if node.tag == "#text" {
            result += node.text ?? ""
            return false
        }
        if isBacklink(node) { return false }
        if node.tag == "br" {
            result += "\n"
            return false
        }
        if stopAtBlockId, noteBlockTags.contains(node.tag), node.id?.isEmpty == false {
            return true
        }
        let blockLevel = noteBlockTags.contains(node.tag)
        if blockLevel, !result.isEmpty, !result.hasSuffix("\n\n") { result += "\n\n" }
        for child in node.children {
            if appendNodeText(child, into: &result, stopAtBlockId: stopAtBlockId) { return true }
        }
        if blockLevel, !result.isEmpty, !result.hasSuffix("\n\n") { result += "\n\n" }
        return false
    }

    private static func isBacklink(_ element: NoteNode) -> Bool {
        guard element.tag == "a" else { return false }
        let type = (element.attributes["epub:type"] ?? element.attributes["type"] ?? "").lowercased()
        let role = (element.attributes["role"] ?? "").lowercased()
        let classes = (element.attributes["class"] ?? "").lowercased()
        if type.contains("backlink") || role.contains("doc-backlink") || classes.contains("backlink") {
            return true
        }
        let text = element.textContent.trimmingCharacters(in: .whitespacesAndNewlines)
        return !text.isEmpty && text.allSatisfy { backlinkGlyphs.contains($0) }
    }

    /// 去掉注释开头的「回跳标记 / 序号」：`1. James Boswell…` → `James Boswell…`。
    /// 只在确实是「标记 + 分隔符」时动手，避免把「1990 年代…」这类正文年份吃掉。
    private static func stripLeadingNoteMarker(_ text: String, marker: String = "") -> String {
        var body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = marker.trimmingCharacters(in: .whitespacesAndNewlines)
        if !prefix.isEmpty, body.hasPrefix(prefix) {
            let after = body.index(body.startIndex, offsetBy: prefix.count)
            if after == body.endIndex || (!body[after].isLetter && !body[after].isNumber) {
                body = String(body[after...])
            }
        }
        // 序号 + 分隔符（`1.` / `[2]、` / `(3):`）。
        body = Self.replacing(#"^\s*(?:[\[(（]\d{1,3}[\])）]|\d{1,3})\s*[.、．:：)）]\s*"#,
                              in: body, with: "")
        // 序号后残留的纯标点（去掉锚点后剩下的那个「.」）。
        let punctuation = Set(".．,，、;；:：)）]】}»-—–")
        while let first = body.first, first.isWhitespace || punctuation.contains(first) {
            body.removeFirst()
        }
        return body
    }

    private static func normalizeNoteText(_ text: String) -> String {
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\u{00A0}", with: " ")
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map { line -> String in
            let collapsed = Self.replacing(#"[ \t\u{000B}\f]+"#, in: String(line), with: " ")
            return collapsed.trimmingCharacters(in: .whitespaces)
        }
        return Self.replacing(#"\n{3,}"#, in: lines.joined(separator: "\n"), with: "\n\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// `epub:type="noteref"` / `role="doc-noteref"` / `class="noteref"`，且排除回跳链接。
    private static func isFootnoteAnchor(tag: String) -> Bool {
        let type = (Self.attributeValue("epub:type", in: tag)
            ?? Self.attributeValue("type", in: tag) ?? "").lowercased()
        let role = (Self.attributeValue("role", in: tag) ?? "").lowercased()
        let classes = (Self.attributeValue("class", in: tag) ?? "").lowercased()
        if type.contains("backlink") || role.contains("doc-backlink") || classes.contains("backlink") {
            return false
        }
        let tokens = (type + " " + role + " " + classes)
            .split(whereSeparator: { $0 == " " || $0 == "\t" })
        return tokens.contains { $0 == "noteref" || $0 == "doc-noteref" || $0 == "footnoteref" }
    }

    /// 脚注引用图（72×72 的小箭头）不是正文插图：class 里标了 footnote 的一律跳过。
    private static func isFootnoteMarker(tag: String) -> Bool {
        (Self.attributeValue("class", in: tag) ?? "").lowercased().contains("footnote")
    }

    private static func tagName(in tag: String) -> String? {
        var body = tag.trimmingCharacters(in: .whitespacesAndNewlines)
        if body.hasPrefix("</") { body = String(body.dropFirst(2)) }
        else if body.hasPrefix("<") { body = String(body.dropFirst()) }
        let name = body.prefix { character in
            character.isLetter || character.isNumber || character == ":" || character == "_"
        }
        return name.isEmpty ? nil : String(name).lowercased()
    }

    /// 从章内锚点位置向后取一条注释正文：读到下一个空行（段落分隔）或 1200 字为止。
    static func footnoteBody(in text: String, at offset: Int) -> String? {
        let ns = text as NSString
        guard offset >= 0, offset <= ns.length else { return nil }
        let tailRange = NSRange(location: offset, length: ns.length - offset)
        let tail = ns.substring(with: tailRange) as NSString
        var cut = tail.length
        let blank = tail.range(of: "\n\n").location
        if blank != NSNotFound { cut = blank }
        var body = tail.substring(to: min(cut, 1200))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // 去掉开头重复的注释序号（「1.」「[1]」「①」），只留正文。
        body = body.replacingOccurrences(
            of: #"^[\[\(（【〔]\s*(?:\d+|[①-⑳])\s*[\]\)）】〕]?[.、．:：]?\s*"#,
            with: "",
            options: .regularExpression
        )
        body = body.replacingOccurrences(
            of: #"^(?:\d+|[①-⑳])\s*[.、．:：]\s*"#,
            with: "",
            options: .regularExpression
        )
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// 把 OPF / 章节里的相对 href 解析成 zip 根下的条目路径（去 `..`、反斜杠）。
    private static func resolveEntry(_ href: String, base: String) -> String {
        var path = href.removingPercentEncoding ?? href
        if !base.isEmpty { path = base + "/" + path }
        var parts: [String] = []
        for part in path.replacingOccurrences(of: "\\", with: "/").split(separator: "/") {
            if part == ".." {
                if !parts.isEmpty { parts.removeLast() }
            } else if part != "." {
                parts.append(String(part))
            }
        }
        return parts.joined(separator: "/")
    }

    /// 图标型 noteref 的真实图片资源：EPUB 内部相对路径（zip 条目）或 data URI。
    /// 路径存在但 zip 里没有这张图时 `data` 为 nil —— 渲染层据此回退箭头，点击不受影响。
    private struct IconAsset {
        let path: String?
        let data: Data?
    }

    private static func iconAsset(_ src: String, base: String, package: EPUBPackage) -> IconAsset? {
        if src.lowercased().hasPrefix("data:") {
            guard let data = inlineDataURI(src) else { return nil }
            return IconAsset(path: nil, data: data)
        }
        let path = normalizedEntryPath(resolveEntry(src, base: base))
        guard !path.isEmpty else { return nil }
        return IconAsset(path: path, data: package.data(forPath: path))
    }

    /// `data:image/png;base64,…` → 字节。非 base64 的 data URI 解不出来，交给渲染层回退箭头。
    private static func inlineDataURI(_ src: String) -> Data? {
        guard let comma = src.firstIndex(of: ","),
              src[..<comma].lowercased().contains("base64") else { return nil }
        let payload = String(src[src.index(after: comma)...])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return Data(base64Encoded: payload, options: [.ignoreUnknownCharacters])
    }

    private static func attributeValue(_ name: String, in tag: String) -> String? {
        // 属性名要有左边界（避免 `data-id="…"` 被当成 `id`），值支持单/双引号。
        let escaped = NSRegularExpression.escapedPattern(for: name)
        let pattern = #"(?:^|\s)"# + escaped + #"\s*=\s*("([^"]*)"|'([^']*)')"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let match = regex.firstMatch(in: tag, range: NSRange(location: 0, length: (tag as NSString).length))
        else { return nil }
        let group = match.range(at: 2).location != NSNotFound ? 2 : 3
        guard match.range(at: group).location != NSNotFound else { return nil }
        return Self.decodeEntities(in: (tag as NSString).substring(with: match.range(at: group)))
    }

    private static func isBlockEndTag(_ lowerTag: String) -> Bool {
        let names = ["p", "div", "h1", "h2", "h3", "h4", "h5", "h6", "li", "tr",
                     "blockquote", "section", "article", "pre", "figure", "figcaption"]
        return names.contains { lowerTag.hasPrefix("</" + $0) }
    }

    private static func chapterTitle(fromHTML html: String, index: Int) -> String {
        if let title = firstElementText("title", in: html)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !title.isEmpty, title.count <= 40 {
            return title
        }
        let plain = Self.plainText(fromHTML: html)
        if let firstLine = plain.split(separator: "\n").first.map(String.init)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !firstLine.isEmpty, firstLine.count <= 24 {
            return firstLine
        }
        return "第 \(index + 1) 章"
    }

    private static func firstElementText(_ element: String, in text: String) -> String? {
        let pattern = "<" + element + #"[^>]*>(.*?)</"# + element + ">"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]),
              let match = regex.firstMatch(in: text, range: NSRange(location: 0, length: (text as NSString).length)),
              match.numberOfRanges > 1 else { return nil }
        let raw = (text as NSString).substring(with: match.range(at: 1))
        return Self.replacing(#"<[^>]*>"#, in: Self.decodeEntities(in: raw), with: "")
    }

    // MARK: EPUB

    static func epubMetadata(at url: URL) -> (title: String?, author: String?) {
        guard let package = EPUBPackage(url: url) else { return (nil, nil) }
        return (package.title, package.author)
    }

    static func epubPages(at url: URL) -> [String]? {
        guard let package = EPUBPackage(url: url) else { return nil }

        var chapters: [String] = []
        for href in package.spine {
            guard let data = package.data(forPath: href),
                  let html = ImportService.decodeText(data) else {
                continue
            }
            let text = Self.plainText(fromHTML: html)
            if !text.isEmpty { chapters.append(text) }
        }

        // spine 坏掉时退化为「manifest 里所有 HTML，按文件名顺序」。
        if chapters.isEmpty {
            for href in package.htmlItems.sorted() {
                guard let data = package.data(forPath: href),
                      let html = ImportService.decodeText(data) else {
                    continue
                }
                let text = Self.plainText(fromHTML: html)
                if !text.isEmpty { chapters.append(text) }
            }
        }

        guard !chapters.isEmpty else { return nil }
        return chapters
    }

    // MARK: PDF

    static func pdfMetadata(at url: URL) -> (title: String?, author: String?) {
        guard let document = PDFDocument(url: url) else { return (nil, nil) }
        let attributes = document.documentAttributes
        let title = (attributes?[PDFDocumentAttribute.titleAttribute] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let author = (attributes?[PDFDocumentAttribute.authorAttribute] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (title?.isEmpty == false ? title : nil, author?.isEmpty == false ? author : nil)
    }

    static func pdfPages(at url: URL) -> [String]? {
        guard let document = PDFDocument(url: url), document.pageCount > 0 else { return nil }
        var pages: [String] = []
        pages.reserveCapacity(document.pageCount)
        for index in 0..<document.pageCount {
            let text = document.page(at: index)?.string ?? ""
            pages.append(text.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        guard pages.contains(where: { !$0.isEmpty }) else { return nil }
        return pages
    }

    // MARK: XHTML → 纯文本

    /// 去标签转纯文本：`<br>` 变换行、`</p>`/`</h1>`/`</li>` 等变段距，
    /// script/style/head 整块丢弃，实体解码，空白折叠。
    static func plainText(fromHTML html: String) -> String {
        var text = html

        text = Self.strippingNonContentBlocks(text)
        text = Self.replacing(#"(?i)<br\s*/>"#, in: text, with: "\u{2028}")
        text = Self.replacing(#"(?i)<br\s*>"#, in: text, with: "\u{2028}")
        text = Self.replacing(
            #"(?i)</(p|div|h[1-6]|li|tr|blockquote|section|article|pre)>"#,
            in: text,
            with: "\u{2029}"
        )
        text = Self.replacing(#"(?i)</(td|th)>"#, in: text, with: " ")
        text = Self.replacing(#"<[^>]*>"#, in: text, with: "")
        text = Self.decodeEntities(in: text)

        // 源文件里的排版换行/缩进统一压成单个空格，只保留我们自己插入的标记。
        text = Self.replacing(#"[ \t\r\n\u00A0]+"#, in: text, with: " ")
        text = text.replacingOccurrences(of: " \u{2028} ", with: "\u{2028}")
        text = text.replacingOccurrences(of: "\u{2028}", with: "\n")
        text = text.replacingOccurrences(of: " \u{2029} ", with: "\u{2029}")
        text = text.replacingOccurrences(of: "\u{2029}", with: "\n\n")
        text = Self.replacing(#"\n{3,}"#, in: text, with: "\n\n")
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 剔除 `<script>` / `<style>` / `<head>` 三种非正文块。
    ///
    /// 不能写成一条 `<(script|style|head)[^>]*>.*?</(script|style|head)>`：结尾那个
    /// `(script|style|head)` 是独立分组而不是反向引用，匹配可以在任意一个结束标签处收尾。
    /// `<head>` 里含 `<style>` 时非贪婪匹配会停在 `</style>`，`<head>` 剩下的
    /// `<title>` / `<meta name="description">` 文本就整段漏进正文（章节开头冒出书名、
    /// 作者名与描述）。三段独立替换与 Android 侧 `stripNonContentBlocks` 一致。
    static func strippingNonContentBlocks(_ html: String) -> String {
        var text = html
        for tag in ["script", "style", "head"] {
            text = replacing(#"(?is)<\#(tag)\b[^>]*>.*?</\#(tag)\s*>"#, in: text, with: " ")
        }
        return text
    }

    private static func replacing(_ pattern: String, in text: String, with replacement: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else { return text }
        let range = NSRange(location: 0, length: (text as NSString).length)
        return regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: replacement)
    }

    private static func decodeEntities(in text: String) -> String {
        var result = text
        let named: [String: String] = [
            "&amp;": "&", "&lt;": "<", "&gt;": ">", "&quot;": "\"", "&apos;": "'",
            "&#39;": "'", "&nbsp;": "\u{00A0}", "&mdash;": "—", "&ndash;": "–",
            "&hellip;": "…", "&ldquo;": "“", "&rdquo;": "”", "&lsquo;": "‘", "&rsquo;": "’",
        ]
        for (entity, replacement) in named {
            result = result.replacingOccurrences(of: entity, with: replacement)
        }
        // 数字实体：&#123; / &#x1F600;
        guard let regex = try? NSRegularExpression(pattern: "&#(x?[0-9A-Fa-f]+);", options: []) else {
            return result
        }
        let text = result
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: (text as NSString).length))
        var output = ""
        var cursor = 0
        let ns = text as NSString
        for match in matches {
            output += ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            let raw = ns.substring(with: match.range(at: 1))
            let scalarValue: UInt32?
            if raw.hasPrefix("x") || raw.hasPrefix("X") {
                scalarValue = UInt32(String(raw.dropFirst()), radix: 16)
            } else {
                scalarValue = UInt32(raw, radix: 10)
            }
            if let scalarValue, let scalar = UnicodeScalar(scalarValue) {
                output.append(Character(scalar))
            } else {
                output += ns.substring(with: match.range)
            }
            cursor = match.range.location + match.range.length
        }
        output += ns.substring(from: cursor)
        return output
    }
}

// MARK: - EPUB 包（container.xml → OPF → manifest/spine）

private struct EPUBPackage {
    let zip: ZipReader
    let opfPath: String
    let baseDirectory: String
    let title: String?
    let author: String?
    /// spine 顺序里的文件路径（已相对 zip 根解析好）。
    let spine: [String]
    /// `linear="no"` 的 spine 文档（脚注 / 尾注）：不进正文顺序，但注释要从里面抽。
    let nonlinearSpine: [String]
    /// manifest 里所有 HTML/XHTML 文件路径（spine 坏掉时的兜底）。
    let htmlItems: [String]
    /// 归一化条目路径 → 目录标题（EPUB3 nav / EPUB2 NCX 的跳转文字）。
    let tocTitles: [String: String]

    /// 按 OPF / container 里的路径取条目数据。
    ///
    /// OPF 的 href 我们已经做过一次百分号解码，而 zip 条目名可能是原样带转义的
    /// （`Chap%201.xhtml`）：精确查找会全部落空，章节被静默跳过（Android 已按同样口径兜底）。
    func data(forPath path: String) -> Data? {
        Self.data(forPath: path, in: zip)
    }

    static func data(forPath path: String, in zip: ZipReader) -> Data? {
        if let data = zip.data(for: path) { return data }
        if let decoded = path.removingPercentEncoding, decoded != path,
           let data = zip.data(for: decoded) {
            return data
        }
        let wanted = normalizedEntryPath(path)
        if let hit = zip.names.first(where: { normalizedEntryPath($0) == wanted }),
           let data = zip.data(for: hit) {
            return data
        }
        if let hit = zip.names.first(where: {
            normalizedEntryPath($0).caseInsensitiveCompare(wanted) == .orderedSame
        }), let data = zip.data(for: hit) {
            return data
        }
        return nil
    }

    init?(url: URL) {
        guard let zip = ZipReader(url: url) else { return nil }
        self.zip = zip

        guard let containerData = EPUBPackage.data(forPath: "META-INF/container.xml", in: zip),
              let containerText = String(data: containerData, encoding: .utf8),
              let opfPath = Self.firstAttribute("full-path", inTag: "rootfile", of: containerText) else {
            return nil
        }
        self.opfPath = opfPath
        self.baseDirectory = (opfPath as NSString).deletingLastPathComponent

        guard let opfData = EPUBPackage.data(forPath: opfPath, in: zip),
              let opfText = String(data: opfData, encoding: .utf8) else {
            return nil
        }

        title = Self.elementText("dc:title", in: opfText) ?? Self.elementText("title", in: opfText)
        author = Self.elementText("dc:creator", in: opfText)

        // manifest: id → href / media-type
        var manifest: [String: (href: String, mediaType: String)] = [:]
        for tag in Self.tags(named: "item", in: opfText) {
            guard let id = Self.attribute("id", in: tag),
                  let href = Self.attribute("href", in: tag) else { continue }
            manifest[id] = (href, Self.attribute("media-type", in: tag) ?? "")
        }

        let resolvedBase = baseDirectory
        var spine: [String] = []
        var nonlinearSpine: [String] = []
        for tag in Self.tags(named: "itemref", in: opfText) {
            guard let idref = Self.attribute("idref", in: tag), let item = manifest[idref] else { continue }
            let path = Self.resolve(item.href, base: resolvedBase)
            // linear="no" 是脚注/尾注/封面跳转目标，不属于正文顺序；但脚注正文要从这里读。
            if let linear = Self.attribute("linear", in: tag)?.lowercased(), linear == "no" {
                nonlinearSpine.append(path)
            } else {
                spine.append(path)
            }
        }
        self.spine = spine
        self.nonlinearSpine = nonlinearSpine

        var html: [String] = []
        var ncxPath: String? = nil
        for (_, item) in manifest {
            let media = item.mediaType.lowercased()
            let ext = (item.href as NSString).pathExtension.lowercased()
            if media.contains("html") || ["xhtml", "html", "htm"].contains(ext) {
                html.append(Self.resolve(item.href, base: resolvedBase))
            } else if media.contains("dtbncx") || ext == "ncx" {
                ncxPath = Self.resolve(item.href, base: resolvedBase)
            }
        }
        self.htmlItems = html
        self.tocTitles = Self.loadTOCTitles(htmlItems: html, ncxPath: ncxPath, in: zip)
    }

    // MARK: 目录标题（EPUB3 nav / EPUB2 NCX）

    /// 目录要显示书里真实章节名，而不是 HTML `<title>`（常常是「Untitled」）。
    /// EPUB3 从 `nav[epub:type=toc]` 的 `<a href>` 取文字，EPUB2 从 NCX 的
    /// `<navPoint>`/`<text>`/`<src href>` 取；键是归一化的目标文档路径。
    private static func loadTOCTitles(htmlItems: [String], ncxPath: String?, in zip: ZipReader) -> [String: String] {
        var result: [String: String] = [:]

        let anchorPattern = try? NSRegularExpression(pattern: #"(?is)<a\s*([^>]*)>(.*?)</a>"#, options: [])
        for path in htmlItems {
            guard let fileData = data(forPath: path, in: zip),
                  let text = ImportService.decodeText(fileData) else { continue }
            let lower = text.lowercased()
            guard lower.contains("epub:type=\"toc\"") || lower.contains("epub:type='toc'")
                || (lower.contains("<nav") && lower.contains("toc")) else { continue }
            let base = (path as NSString).deletingLastPathComponent
            let ns = text as NSString
            for match in anchorPattern?.matches(in: text, range: NSRange(location: 0, length: ns.length)) ?? [] {
                let attrs = ns.substring(with: match.range(at: 1))
                guard let href = attribute("href", in: attrs), !href.isEmpty else { continue }
                let label = strippingTags(ns.substring(with: match.range(at: 2)))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !label.isEmpty else { continue }
                let pathPart = href.split(separator: "#", maxSplits: 1).first.map(String.init) ?? href
                guard !pathPart.isEmpty else { continue }
                let resolved = resolve(pathPart, base: base)
                let key = normalizedEntryPath(resolved)
                if result[key] == nil { result[key] = label }
            }
        }

        if let ncxPath,
           let ncxData = data(forPath: ncxPath, in: zip),
           let text = ImportService.decodeText(ncxData) {
            let base = (ncxPath as NSString).deletingLastPathComponent
            let ns = text as NSString
            if let pointRegex = try? NSRegularExpression(pattern: #"(?is)<navPoint[^>]*>(.*?)</navPoint>"#, options: []) {
                for match in pointRegex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                    let block = ns.substring(with: match.range)
                    guard let textRegex = try? NSRegularExpression(pattern: #"(?is)<text[^>]*>(.*?)</text>"#, options: []),
                          let textMatch = textRegex.firstMatch(in: block, range: NSRange(location: 0, length: (block as NSString).length)),
                          let srcTag = tags(named: "src", in: block).first,
                          let href = attribute("href", in: srcTag) else { continue }
                    let label = strippingTags((block as NSString).substring(with: textMatch.range(at: 1)))
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !label.isEmpty else { continue }
                    let pathPart = href.split(separator: "#", maxSplits: 1).first.map(String.init) ?? href
                    let key = normalizedEntryPath(resolve(pathPart, base: base))
                    if result[key] == nil { result[key] = label }
                }
            }
        }
        return result
    }

    // MARK: 简易 XML 扫描

    private static func tags(named name: String, in text: String) -> [String] {
        var result: [String] = []
        let pattern = "<" + name + #"\s[^>]*"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return result }
        let ns = text as NSString
        for match in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            result.append(ns.substring(with: match.range))
        }
        return result
    }

    private static func attribute(_ name: String, in tag: String) -> String? {
        let pattern = name + #"\s*=\s*"([^"]*)""#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let match = regex.firstMatch(in: tag, range: NSRange(location: 0, length: (tag as NSString).length)),
              match.numberOfRanges > 1 else { return nil }
        let value = (tag as NSString).substring(with: match.range(at: 1))
        return value
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&quot;", with: "\"")
    }

    private static func firstAttribute(_ name: String, inTag tagName: String, of text: String) -> String? {
        guard let first = tags(named: tagName, in: text).first else { return nil }
        return attribute(name, in: first)
    }

    private static func elementText(_ element: String, in text: String) -> String? {
        let pattern = "<" + element + #"[^>]*>(.*?)</"# + element + ">"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]),
              let match = regex.firstMatch(in: text, range: NSRange(location: 0, length: (text as NSString).length)),
              match.numberOfRanges > 1 else { return nil }
        let raw = (text as NSString).substring(with: match.range(at: 1))
        let stripped = Self.strippingTags(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        return stripped.isEmpty ? nil : stripped
    }

    private static func strippingTags(_ text: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: "<[^>]*>", options: []) else { return text }
        let plain = regex.stringByReplacingMatches(
            in: text, options: [], range: NSRange(location: 0, length: (text as NSString).length), withTemplate: ""
        )
        return plain
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&quot;", with: "\"")
    }

    private static func resolve(_ href: String, base: String) -> String {
        var path = href.removingPercentEncoding ?? href
        if !base.isEmpty { path = base + "/" + path }
        var parts: [String] = []
        for part in path.replacingOccurrences(of: "\\", with: "/").split(separator: "/") {
            if part == ".." {
                if !parts.isEmpty { parts.removeLast() }
            } else if part != "." {
                parts.append(String(part))
            }
        }
        return parts.joined(separator: "/")
    }
}

// MARK: - 正文内存缓存

/// 解析结果按 book.id 缓存在内存：同一本书只解析一次；只留最近 3 本，避免整本书
/// 的纯文本长期占内存。
actor ReaderPageCache {
    static let shared = ReaderPageCache()

    private var storage: [UUID: [String]] = [:]
    private var parsedStorage: [UUID: ParsedBook] = [:]
    private var order: [UUID] = []
    private let limit = 3

    func pages(for bookID: UUID) -> [String]? {
        storage[bookID]
    }

    func parsedBook(for bookID: UUID) -> ParsedBook? {
        parsedStorage[bookID]
    }

    func store(_ pages: [String], for bookID: UUID) {
        guard !pages.isEmpty else { return }
        storage[bookID] = pages
        touch(bookID)
    }

    func store(_ parsed: ParsedBook, for bookID: UUID) {
        guard !parsed.chapters.isEmpty else { return }
        parsedStorage[bookID] = parsed
        storage[bookID] = parsed.chapters.map(\.text)
        touch(bookID)
    }

    private func touch(_ bookID: UUID) {
        order.removeAll { $0 == bookID }
        order.append(bookID)
        while order.count > limit, let oldest = order.first {
            order.removeFirst()
            storage[oldest] = nil
            parsedStorage[oldest] = nil
        }
    }

    func removeAll() {
        storage.removeAll()
        parsedStorage.removeAll()
        order.removeAll()
    }
}
