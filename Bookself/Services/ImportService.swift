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
    /// 导入一个文件；返回可直接 upsert 进书库的 Book（id 由文件名 + 字节数决定）。
    static func importBook(at url: URL) async throws -> Book {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }

        let originalName = url.lastPathComponent
        let ext = (originalName as NSString).pathExtension.lowercased()
        guard ext == "epub" || ext == "pdf" else {
            throw ImportServiceError.unsupportedFormat(originalName)
        }
        let format: BookFormat = ext == "pdf" ? .pdf : .epub

        let byteCount = fileSize(at: url)
        guard byteCount > 0 else { throw ImportServiceError.emptyFile(originalName) }

        // 同一文件（同名 + 同字节数）永远同一个 id：重导 = 更新原条目。
        let id = Book.localFileID(fileName: originalName, byteCount: byteCount)
        let storedName = "\(id.uuidString.prefix(12))-\(storableName(originalName))"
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

    private static func copy(from source: URL, to destination: URL, displayName: String) throws {
        let fileManager = FileManager.default
        if fileManager.fileExists(atPath: destination.path) {
            // 同名 + 同 id 说明是同一本书重导：替换文件内容，条目由 upsert 更新。
            try? fileManager.removeItem(at: destination)
        }
        do {
            try fileManager.copyItem(at: source, to: destination)
        } catch {
            // 某些 iCloud /「文件」提供方要求先读取字节才能落地：退化为读 + 写。
            do {
                let data = try Data(contentsOf: source)
                guard !data.isEmpty else { throw ImportServiceError.emptyFile(displayName) }
                try data.write(to: destination, options: [.atomic])
            } catch let inner as ImportServiceError {
                throw inner
            } catch {
                throw ImportServiceError.copyFailed(displayName, error.localizedDescription)
            }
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

/// EPUB（`ZipReader` + OPF spine，每章一篇）与 PDF（每页一篇）的纯文本解析。
/// 解析结果是「页」数组，供 Reader 直接使用；失败返回 nil，由 Reader 回退示例文本。
// MARK: - 带链接的章节模型

/// 一段可点击的内部链接：页内 Range + 目标章节（父章节在书里的序号）+ 锚点 id。
struct ParsedLink: Sendable, Equatable {
    let range: NSRange
    let targetChapter: Int?
    let anchor: String?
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
            let anchors: [String: Int]
            let rawLinks: [RawLink]
        }

        var drafts: [Draft] = []
        for (spineIndex, path) in package.spine.enumerated() {
            guard let data = package.data(forPath: path),
                  let html = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
                continue
            }
            let parsed = linkedChapter(fromHTML: html)
            guard !parsed.text.isEmpty else { continue }
            drafts.append(Draft(
                path: path,
                spineIndex: spineIndex,
                title: chapterTitle(fromHTML: html, index: drafts.count),
                text: parsed.text,
                anchors: parsed.anchors,
                rawLinks: parsed.links
            ))
        }

        // path（归一化后）→ 章下标；spine 下标 → 章下标。
        var chapterIndexByPath: [String: Int] = [:]
        var chapterIndexBySpine: [Int: Int] = [:]
        for (chapterIndex, draft) in drafts.enumerated() {
            chapterIndexBySpine[draft.spineIndex] = chapterIndex
            let key = normalizedEntryPath(draft.path)
            if chapterIndexByPath[key] == nil { chapterIndexByPath[key] = chapterIndex }
        }

        var chapters: [ParsedChapter] = []
        chapters.reserveCapacity(drafts.count)
        for draft in drafts {
            let base = (draft.path as NSString).deletingLastPathComponent
            let links: [ParsedLink] = draft.rawLinks.compactMap { raw in
                guard let href = raw.href?.trimmingCharacters(in: .whitespacesAndNewlines), !href.isEmpty else {
                    return nil
                }
                let pieces = href.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
                let pathPart = String(pieces.first ?? "").trimmingCharacters(in: .whitespaces)
                let anchor = pieces.count > 1 ? String(pieces[1]).trimmingCharacters(in: .whitespaces) : nil
                var target: Int?
                if pathPart.isEmpty || pathPart == "." {
                    target = chapterIndexBySpine[draft.spineIndex]
                } else {
                    let resolved = normalizedEntryPath(base.isEmpty ? pathPart : base + "/" + pathPart)
                    target = chapterIndexByPath[resolved]
                        ?? spineIndexByPath[resolved].flatMap { chapterIndexBySpine[$0] }
                }
                guard let targetChapter = target else { return nil }
                return ParsedLink(
                    range: raw.range,
                    targetChapter: targetChapter,
                    anchor: (anchor?.isEmpty == false) ? anchor : nil
                )
            }
            chapters.append(ParsedChapter(
                title: draft.title,
                text: draft.text,
                key: normalizedEntryPath(draft.path),
                links: links,
                anchors: draft.anchors
            ))
        }

        // spine 坏掉时退化为「manifest 里所有 HTML，按文件名顺序」（此时链接全部禁用）。
        if chapters.isEmpty {
            for path in package.htmlItems.sorted() {
                guard let data = package.data(forPath: path),
                      let html = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
                    continue
                }
                let parsed = linkedChapter(fromHTML: html)
                guard !parsed.text.isEmpty else { continue }
                chapters.append(ParsedChapter(
                    title: chapterTitle(fromHTML: html, index: chapters.count),
                    text: parsed.text,
                    key: normalizedEntryPath(path),
                    links: [],
                    anchors: parsed.anchors
                ))
            }
        }

        guard !chapters.isEmpty else { return nil }
        return ParsedBook(chapters: chapters, format: .epub)
    }

    private struct RawLink {
        let range: NSRange
        let href: String?
    }

    /// 一次遍历 HTML：同时产出纯文本、链接 Range（UTF-16）与锚点偏移。
    /// 偏移必须落在**解码 + 折叠空白后的文本**上，所以这里不做会改变整体偏移的全局替换。
    private static func linkedChapter(fromHTML html: String) -> (text: String, links: [RawLink], anchors: [String: Int]) {
        var cleaned = Self.replacing(#"(?is)<(script|style|head)[^>]*>.*?</(script|style|head)>"#, in: html, with: " ")
        let ns = cleaned as NSString
        guard let regex = try? NSRegularExpression(pattern: "<[^>]*>", options: []) else {
            return (Self.plainText(fromHTML: html), [], [:])
        }

        var output = ""
        var length = 0
        var links: [RawLink] = []
        var anchors: [String: Int] = [:]
        var openLink: (start: Int, href: String?)?
        var cursor = 0

        func trimTrailingSpaces() {
            while output.hasSuffix(" ") {
                output.removeLast()
                length -= 1
            }
        }

        func appendText(_ raw: String) {
            guard !raw.isEmpty else { return }
            let decoded = Self.decodeEntities(in: raw)
            let collapsed = Self.replacing(#"[ \t\r\n\u{00A0}]+"#, in: decoded, with: " ")
            guard !collapsed.isEmpty else { return }
            output += collapsed
            length += collapsed.utf16.count
        }

        func appendMarker(_ marker: String) {
            trimTrailingSpaces()
            if output.isEmpty { return }
            if marker == "\n\n", output.hasSuffix("\n\n") { return }
            if marker == "\n", output.hasSuffix("\n\n") { return }
            output += marker
            length += marker.utf16.count
        }

        for match in regex.matches(in: cleaned, range: NSRange(location: 0, length: ns.length)) {
            if match.range.location > cursor {
                appendText(ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor)))
            }
            let tag = ns.substring(with: match.range)
            let lower = tag.lowercased()

            if lower.hasPrefix("</a") {
                if let open = openLink {
                    if length > open.start {
                        links.append(RawLink(
                            range: NSRange(location: open.start, length: length - open.start),
                            href: open.href
                        ))
                    }
                    openLink = nil
                }
            } else if lower.hasPrefix("<a") {
                if let id = Self.attributeValue("id", in: tag), anchors[id] == nil {
                    anchors[id] = length
                }
                if openLink == nil {
                    openLink = (length, Self.attributeValue("href", in: tag))
                }
            } else if lower.hasPrefix("<br") {
                appendMarker("\n")
            } else if lower.hasPrefix("</td") || lower.hasPrefix("</th") {
                if output.isEmpty { output += " " } else if !output.hasSuffix(" ") { output += " "; length += 1 }
            } else if lower.hasPrefix("</") , Self.isBlockEndTag(lower) {
                appendMarker("\n\n")
            } else if let id = Self.attributeValue("id", in: tag), anchors[id] == nil {
                anchors[id] = length
            }

            cursor = match.range.location + match.range.length
        }
        if cursor < ns.length {
            appendText(ns.substring(from: cursor))
        }

        // 统一裁掉首尾空白，并把 Range / 锚点跟着平移。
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
                href: link.href
            )
        }
        var adjustedAnchors: [String: Int] = [:]
        for (id, offset) in anchors {
            let shifted = offset - start
            if shifted >= 0, shifted <= text.utf16.count { adjustedAnchors[id] = shifted }
        }
        return (text, adjustedLinks, adjustedAnchors)
    }

    private static func attributeValue(_ name: String, in tag: String) -> String? {
        let pattern = name + #"\s*=\s*"([^"]*)""#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let match = regex.firstMatch(in: tag, range: NSRange(location: 0, length: (tag as NSString).length)),
              match.numberOfRanges > 1 else { return nil }
        return (tag as NSString).substring(with: match.range(at: 1))
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
    }

    private static func isBlockEndTag(_ lowerTag: String) -> Bool {
        let names = ["p", "div", "h1", "h2", "h3", "h4", "h5", "h6", "li", "tr",
                     "blockquote", "section", "article", "pre"]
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
                  let html = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
                continue
            }
            let text = Self.plainText(fromHTML: html)
            if !text.isEmpty { chapters.append(text) }
        }

        // spine 坏掉时退化为「manifest 里所有 HTML，按文件名顺序」。
        if chapters.isEmpty {
            for href in package.htmlItems.sorted() {
                guard let data = package.data(forPath: href),
                      let html = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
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

        text = Self.replacing(#"(?is)<(script|style|head)[^>]*>.*?</(script|style|head)>"#, in: text, with: " ")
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
        text = Self.replacing(#"[ \t\r\n\u{00A0}]+"#, in: text, with: " ")
        text = text.replacingOccurrences(of: " \u{2028} ", with: "\u{2028}")
        text = text.replacingOccurrences(of: "\u{2028}", with: "\n")
        text = text.replacingOccurrences(of: " \u{2029} ", with: "\u{2029}")
        text = text.replacingOccurrences(of: "\u{2029}", with: "\n\n")
        text = Self.replacing(#"\n{3,}"#, in: text, with: "\n\n")
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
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
    /// manifest 里所有 HTML/XHTML 文件路径（spine 坏掉时的兜底）。
    let htmlItems: [String]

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
        for tag in Self.tags(named: "itemref", in: opfText) {
            // linear="no" 是脚注/封面跳转目标，不属于正文顺序。
            if let linear = Self.attribute("linear", in: tag)?.lowercased(), linear == "no" {
                continue
            }
            guard let idref = Self.attribute("idref", in: tag), let item = manifest[idref] else { continue }
            spine.append(Self.resolve(item.href, base: resolvedBase))
        }
        self.spine = spine

        var html: [String] = []
        for (_, item) in manifest {
            let media = item.mediaType.lowercased()
            let ext = (item.href as NSString).pathExtension.lowercased()
            if media.contains("html") || ["xhtml", "html", "htm"].contains(ext) {
                html.append(Self.resolve(item.href, base: resolvedBase))
            }
        }
        self.htmlItems = html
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
