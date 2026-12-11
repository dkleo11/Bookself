import Foundation

/// 从 SMB 服务器上的 EPUB 只读抽取元数据（作者）。
///
/// 复用 `RemoteZipReader`：只 range 读 ZIP 尾部中央目录、`META-INF/container.xml`
/// 与 OPF，一本通常几十 KB，不整本下载。OPF 的 `dc:creator` 解析与本地
/// `ImportService` 的 `EPUBPackage.elementText("dc:creator")` 同口径：取第一个
/// creator，去内嵌标签、解常见实体、去首尾空白，空串视为没有作者。
///
/// PDF 的文档属性要整本下载才能用 PDFKit 读，这里直接返回 nil（不整本下载）。
enum RemoteMetadataExtractor {
    /// 服务器上的书 → 真实作者；读不到 / 没有 dc:creator / PDF 返回 nil。
    static func author(client: SMBClient, book: Book) async -> String? {
        guard book.format == .epub, let remotePath = book.remotePath else { return nil }
        let size: Int64
        if let known = book.remoteSize, known > 0 {
            size = known
        } else {
            size = ((try? await client.fileSize(remotePath)) ?? 0)
        }
        guard size > 22 else { return nil }
        return await author(
            reader: client, path: remotePath, size: size, format: book.format
        )
    }

    /// 可注入任意 `RemoteRangeReader` 的版本：生产环境传 SMBClient，
    /// 测试里用内存 / 本地文件实现，不需要真实服务器凭据。
    static func author(
        reader: any RemoteRangeReader,
        path: String,
        size: Int64,
        format: BookFormat = .epub
    ) async -> String? {
        guard format == .epub, size > 22 else { return nil }
        guard let zip = await RemoteZipReader.open(reader: reader, path: path, size: size) else {
            return nil
        }
        guard let opfPath = await packagePath(in: zip),
              let opfData = await opfData(for: opfPath, in: zip),
              let opfText = String(data: opfData, encoding: .utf8)
                ?? String(data: opfData, encoding: .isoLatin1) else {
            return nil
        }
        return author(inOPFText: opfText)
    }

    /// 纯字符串解析（单测直接喂 OPF 片段）。返回 nil 表示「没有可用作者」。
    static func author(inOPFText text: String) -> String? {
        guard let raw = elementText("dc:creator", in: text) else { return nil }
        let value = strippingTags(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    // MARK: - ZIP / OPF 读取

    /// `META-INF/container.xml` 里第一个 `<rootfile full-path="…">`。
    private static func packagePath(in zip: RemoteZipReader) async -> String? {
        guard let data = await zip.data(for: "META-INF/container.xml"),
              let text = String(data: data, encoding: .utf8) else { return nil }
        return firstAttribute("full-path", inTag: "rootfile", of: text)
    }

    /// OPF 路径按 zip 条目名归一化（解 `%xx`、折叠 `\`、大小写不敏感）后再读。
    private static func opfData(for path: String, in zip: RemoteZipReader) async -> Data? {
        let lookup = EPUBCoverExtractor.EntryLookup(names: zip.names)
        guard let entry = lookup.entry(for: path) else { return nil }
        return await zip.data(for: entry)
    }

    // MARK: - 简易 XML 扫描（与本地 EPUB 解析同一套规则）

    private static func tags(named name: String, in text: String) -> [String] {
        let pattern = "<" + NSRegularExpression.escapedPattern(for: name) + #"\s[^>]*"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return []
        }
        let ns = text as NSString
        return regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
            .map { ns.substring(with: $0.range) }
    }

    private static func attribute(_ name: String, in tag: String) -> String? {
        let escaped = NSRegularExpression.escapedPattern(for: name)
        let pattern = #"(?:^|\s)"# + escaped + #"\s*=\s*("([^"]*)"|'([^']*)')"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let match = regex.firstMatch(in: tag, range: NSRange(location: 0, length: (tag as NSString).length)) else {
            return nil
        }
        let ns = tag as NSString
        let group = match.range(at: 2).location != NSNotFound ? 2 : 3
        guard match.range(at: group).location != NSNotFound else { return nil }
        return decodeAttributeEntities(ns.substring(with: match.range(at: group)))
    }

    private static func firstAttribute(_ name: String, inTag tagName: String, of text: String) -> String? {
        guard let first = tags(named: tagName, in: text).first else { return nil }
        return attribute(name, in: first)
    }

    /// 第一个 `<dc:creator …>…</dc:creator>` 的内部原始 XML（未去标签）。
    private static func elementText(_ element: String, in text: String) -> String? {
        let pattern = "<" + NSRegularExpression.escapedPattern(for: element)
            + #"[^>]*>(.*?)</"# + NSRegularExpression.escapedPattern(for: element) + ">"
        guard let regex = try? NSRegularExpression(
            pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]
        ), let match = regex.firstMatch(in: text, range: NSRange(location: 0, length: (text as NSString).length)),
           match.numberOfRanges > 1 else { return nil }
        let range = match.range(at: 1)
        guard range.location != NSNotFound else { return nil }
        return (text as NSString).substring(with: range)
    }

    private static func strippingTags(_ text: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: "<[^>]*>", options: []) else { return text }
        let plain = regex.stringByReplacingMatches(
            in: text, options: [],
            range: NSRange(location: 0, length: (text as NSString).length),
            withTemplate: ""
        )
        return decodeAttributeEntities(plain)
    }

    private static func decodeAttributeEntities(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&quot;", with: "\"")
    }
}
