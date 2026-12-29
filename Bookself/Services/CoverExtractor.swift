import Compression
import Foundation
import PDFKit
import UIKit

/// 本地图书的真实封面。
///
/// - EPUB：直接读 zip 中央目录，取出 OPF 里声明的封面图片
///   （兼容 epub2 的 `<meta name="cover" content="…">`、epub3 的
///   `properties="cover-image"`，以及最后按文件名兜底）。
/// - PDF：用 PDFKit 渲染第一页。
/// - 结果统一压成 JPEG 存到 `Documents/Covers/<bookID>.jpg`，
///   `Book.coverName` 记住文件名；界面读不到真封面时才退回 `GeneratedCover`。
enum CoverStore {
    // MARK: 路径

    static var documentsDirectory: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    static var booksDirectory: URL {
        documentsDirectory.appendingPathComponent("Books", isDirectory: true)
    }

    static var coversDirectory: URL {
        documentsDirectory.appendingPathComponent("Covers", isDirectory: true)
    }

    static func fileURL(forCoverNamed name: String) -> URL {
        coversDirectory.appendingPathComponent(name, isDirectory: false)
    }

    static func coverFileExists(_ name: String?) -> Bool {
        guard let name, !name.isEmpty else { return false }
        return FileManager.default.fileExists(atPath: fileURL(forCoverNamed: name).path)
    }

    /// 已有可用封面就返回文件名（文件不存在视为没有，便于自愈重提）。
    static func existingCoverName(for book: Book) -> String? {
        guard let name = book.coverName, coverFileExists(name) else { return nil }
        return name
    }

    /// 这本本地图书能不能提封面（远端且没下载的书没有本地文件，跳过）。
    static func canExtract(for book: Book) -> Bool {
        guard let fileName = book.fileName, !fileName.isEmpty else { return false }
        let url = booksDirectory.appendingPathComponent(fileName, isDirectory: false)
        return FileManager.default.fileExists(atPath: url.path)
    }

    // MARK: 提取

    /// 提取并写入封面，返回写入的文件名；失败返回 nil（调用方继续用生成封面）。
    /// EPUB 解压/解码可以离开主线程；PDFKit 的首页渲染切回主线程，避免 PDFKit 的线程问题。
    static func makeCover(for book: Book) async -> String? {
        guard let fileName = book.fileName, !fileName.isEmpty else { return nil }
        let bookURL = booksDirectory.appendingPathComponent(fileName, isDirectory: false)
        guard FileManager.default.fileExists(atPath: bookURL.path) else { return nil }
        return await makeCover(fromFileAt: bookURL, bookID: book.id, format: book.format)
    }

    /// 从任意位置的图书文件（Documents/Books 里的本机书、BookCache 里的服务器书）提封面。
    static func makeCover(fromFileAt bookURL: URL, bookID: UUID, format: BookFormat) async -> String? {
        guard FileManager.default.fileExists(atPath: bookURL.path) else { return nil }

        let image: UIImage?
        switch format {
        case .pdf:
            image = await MainActor.run { firstPageImage(of: bookURL) }
        case .epub:
            if let zip = ZipReader(url: bookURL) {
                let data = await EPUBCoverExtractor.coverData(names: zip.names) { name in
                    zip.data(for: name)
                }
                image = data.flatMap { UIImage(data: $0) }
            } else {
                image = nil
            }
        }
        guard let resolved = image ?? directImage(at: bookURL) else { return nil }
        return saveCover(resolved, bookID: bookID)
    }

    /// 统一压成 JPEG 存盘（本地抽取与 SMB 远端抽取共用）。
    /// 最长边 1400pt 以内、质量 0.86：一张封面几 KB，列表滚动不卡。
    static func saveCover(_ image: UIImage, bookID: UUID) -> String? {
        let normalized = image.normalizedForCover(maxPixel: 1400)
        guard let data = normalized.jpegData(compressionQuality: 0.86) else { return nil }

        let name = bookID.uuidString + ".jpg"
        do {
            try FileManager.default.createDirectory(at: coversDirectory, withIntermediateDirectories: true)
            try data.write(to: fileURL(forCoverNamed: name), options: .atomic)
            // 封面可能覆盖旧文件：让内存缩略图缓存丢掉旧图，下次显示按新文件解码。
            Task { @MainActor in
                CoverImageCache.shared.invalidate(name)
            }
            return name
        } catch {
            NSLog("Bookself: 封面写入失败：\(error.localizedDescription)")
            return nil
        }
    }

    /// 有些「书」其实是图片文件：直接当封面用。
    private nonisolated static func directImage(at url: URL) -> UIImage? {
        let ext = url.pathExtension.lowercased()
        guard ["jpg", "jpeg", "png", "heic", "webp"].contains(ext) else { return nil }
        return UIImage(contentsOfFile: url.path)
    }

    /// 按 PDF `cropBox` 计算安全缩略图尺寸：拒绝非有限值与退化页框，基准宽 900pt 并限制
    /// 长边不超过 `maxDimension`，防止狭长或异常页框触发超大位图分配导致内存峰值或 CoreGraphics 崩溃。
    nonisolated static func thumbnailSize(forCropBox box: CGRect, maxDimension: CGFloat = 1400) -> CGSize? {
        let width = box.width
        let height = box.height
        guard width.isFinite, height.isFinite, width > 1, height > 1,
              maxDimension.isFinite, maxDimension >= 1 else { return nil }
        let longest = max(width, height)
        let scale = min(900 / width, maxDimension / longest)
        let targetWidth = max(1, (width * scale).rounded())
        let targetHeight = max(1, (height * scale).rounded())
        guard targetWidth.isFinite, targetHeight.isFinite else { return nil }
        return CGSize(width: targetWidth, height: targetHeight)
    }

    private nonisolated static func firstPageImage(of url: URL) -> UIImage? {
        guard let document = PDFDocument(url: url), document.pageCount > 0,
              let page = document.page(at: 0) else { return nil }
        let box = page.bounds(for: .cropBox)
        guard let targetSize = Self.thumbnailSize(forCropBox: box) else { return nil }
        // 竖版封面比例：返回图足够大，之后统一压缩。
        return page.thumbnail(of: targetSize, for: .cropBox)
    }
}

// MARK: - 服务器 PDF 打开/下载策略

/// 详情页「打开服务器 PDF」的自动下载规则，以及下载完成后的封面写回。
/// 抽成纯逻辑便于单测；UI 只负责把当前状态传进来。
enum ServerPDFOpenPolicy {
    /// 只有「PDF + 服务器可用 + 这本书本次没失败过」才自动整本下载。
    /// 失败一次后再次打开只提示（用户可手动点「下载到本机」重试），避免无限重试。
    static func autoDownloadsOnOpen(format: BookFormat,
                                    isConfigured: Bool,
                                    previouslyFailed: Bool) -> Bool {
        format == .pdf && isConfigured && !previouslyFailed
    }

    /// 下载后用本地文件抽到封面才写回 `coverName`；提取失败保持 nil，
    /// 列表继续显示 PDF 占位。与现有封面相同时返回 nil，避免无意义的整库 save。
    static func coverNameToWriteBack(extracted: String?, existing: String?) -> String? {
        guard let extracted = extracted?.trimmingCharacters(in: .whitespacesAndNewlines),
              !extracted.isEmpty,
              extracted != existing else { return nil }
        return extracted
    }
}

// MARK: - EPUB

/// EPUB 封面解析。本地文件与 SMB 远端共用同一套逻辑：
/// 调用方只提供「zip 条目名列表 + 按名读取字节的闭包」。
enum EPUBCoverExtractor {
    /// zip 条目名 → OPF 里写的路径。同一个包在不同工具里生成的条目名写法不一致
    /// （`%20` 与空格、`./`、大小写），正文解析 `EPUBPackage.data(forPath:in:)` 已有
    /// 逐级兜底，封面这里必须同样处理：否则 OPF 能解析、条目却「不存在」，封面静默
    /// 抽不出来（用户只看到生成封面，没有任何报错）。
    struct EntryLookup {
        private let exact: [String: String]
        private let normalized: [String: String]
        private let lowercased: [String: String]

        init(names: [String]) {
            var exact: [String: String] = [:]
            var normalized: [String: String] = [:]
            var lowercased: [String: String] = [:]
            for name in names {
                if exact[name] == nil { exact[name] = name }
                let key = EntryLookup.normalize(name)
                if normalized[key] == nil { normalized[key] = name }
                let folded = key.lowercased()
                if lowercased[folded] == nil { lowercased[folded] = name }
            }
            self.exact = exact
            self.normalized = normalized
            self.lowercased = lowercased
        }

        /// 精确 → 归一化（解 `%xx`、折叠 `\`、去 `./` 与重复 `/`）→ 大小写不敏感。
        func entry(for path: String) -> String? {
            if let hit = exact[path] { return hit }
            let key = EntryLookup.normalize(path)
            if let hit = normalized[key] { return hit }
            return lowercased[key.lowercased()]
        }

        nonisolated static func normalize(_ raw: String) -> String {
            var path = raw.replacingOccurrences(of: "\\", with: "/")
            // 有的工具直接把 zip 条目名写成百分号编码的样子，两边都解码再比。
            path = path.removingPercentEncoding ?? path
            var parts: [String] = []
            for part in path.split(separator: "/") {
                if part == "." { continue }
                if part == ".." { if !parts.isEmpty { parts.removeLast() }; continue }
                parts.append(String(part))
            }
            return parts.joined(separator: "/")
        }
    }

    /// 返回封面图片的原始字节。
    nonisolated static func coverData(names: [String],
                                      read: (String) async -> Data?) async -> Data? {
        let lookup = EntryLookup(names: names)

        guard let opfPath = await packagePath(names: names, read: read),
              let opfData = await entryData(opfPath, lookup: lookup, read: read),
              let opfText = String(data: opfData, encoding: .utf8) else {
            return await fallbackCoverData(names: names, read: read)
        }

        let manifest = ManifestItems(opfText)
        let baseDir = (opfPath as NSString).deletingLastPathComponent

        // 1) epub2：<meta name="cover" content="item-id">
        if let coverID = manifest.metaCoverID, let item = manifest.items.first(where: { $0.id == coverID }),
           let data = await entryData(resolve(item.href, base: baseDir), lookup: lookup, read: read) {
            return data
        }
        // 2) epub3：properties 里声明了 cover-image
        if let item = manifest.items.first(where: { $0.properties.contains("cover-image") }),
           let data = await entryData(resolve(item.href, base: baseDir), lookup: lookup, read: read) {
            return data
        }
        // 3) id / href 里带 cover 的图片
        for item in manifest.items where item.mediaType.hasPrefix("image/") {
            let key = (item.id + " " + item.href).lowercased()
            guard key.contains("cover") else { continue }
            if let data = await entryData(resolve(item.href, base: baseDir), lookup: lookup, read: read) {
                return data
            }
        }
        // 4) 清单里第一张图片
        if let item = manifest.items.first(where: { $0.mediaType.hasPrefix("image/") }),
           let data = await entryData(resolve(item.href, base: baseDir), lookup: lookup, read: read) {
            return data
        }
        return await fallbackCoverData(names: names, read: read)
    }

    /// 用归一化索引把「OPF 里写的路径」映射成 zip 里真实的条目名，再读字节。
    private nonisolated static func entryData(_ path: String,
                                              lookup: EntryLookup,
                                              read: (String) async -> Data?) async -> Data? {
        guard let entry = lookup.entry(for: path) else { return nil }
        return await read(entry)
    }

    /// OPF 解析全失败时：直接在 zip 里找名字带 cover 的图片。
    private nonisolated static func fallbackCoverData(names: [String],
                                                      read: (String) async -> Data?) async -> Data? {
        for name in names where name.lowercased().contains("cover") {
            let ext = (name as NSString).pathExtension.lowercased()
            guard ["jpg", "jpeg", "png", "gif", "webp"].contains(ext) else { continue }
            if let data = await read(name) { return data }
        }
        return nil
    }

    /// META-INF/container.xml 里的 <rootfile full-path="…">。
    private nonisolated static func packagePath(names: [String],
                                                read: (String) async -> Data?) async -> String? {
        guard let data = await read("META-INF/container.xml"),
              let text = String(data: data, encoding: .utf8) else { return nil }
        return attribute("full-path", inFirstTag: "rootfile", of: text)
    }

    private nonisolated static func resolve(_ href: String, base: String) -> String {
        var path = href.removingPercentEncoding ?? href
        if !base.isEmpty { path = base + "/" + path }
        var parts: [String] = []
        for part in path.replacingOccurrences(of: "\\", with: "/").split(separator: "/") {
            if part == ".." { if !parts.isEmpty { parts.removeLast() } }
            else if part != "." { parts.append(String(part)) }
        }
        return parts.joined(separator: "/")
    }

    private struct ManifestItem {
        let id: String
        let href: String
        let mediaType: String
        let properties: String
    }

    private struct ManifestItems {
        let items: [ManifestItem]
        let metaCoverID: String?

        init(_ text: String) {
            var items: [ManifestItem] = []
            for tag in tags(named: "item", in: text) {
                guard let href = attribute("href", in: tag) else { continue }
                items.append(ManifestItem(
                    id: attribute("id", in: tag) ?? "",
                    href: href,
                    mediaType: attribute("media-type", in: tag) ?? "",
                    properties: attribute("properties", in: tag) ?? ""
                ))
            }
            self.items = items
            var coverID: String?
            for tag in tags(named: "meta", in: text) where attribute("name", in: tag) == "cover" {
                coverID = attribute("content", in: tag)
            }
            self.metaCoverID = coverID
        }
    }

    // MARK: 简易 XML 属性扫描（OPF/container 都是扁平小文件，不需要完整解析器）

    private nonisolated static func tags(named name: String, in text: String) -> [String] {
        var result: [String] = []
        let ns = text as NSString
        let pattern = "<" + name + "\\s[^>]*"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return result }
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        for match in matches {
            result.append(ns.substring(with: match.range))
        }
        return result
    }

    private nonisolated static func attribute(_ name: String, inFirstTag tag: String, of text: String) -> String? {
        guard let first = tags(named: tag, in: text).first else { return nil }
        return attribute(name, in: first)
    }

    private nonisolated static func attribute(_ name: String, in tag: String) -> String? {
        let ns = tag as NSString
        let pattern = name + "\\s*=\\s*\"([^\"]*)\""
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let match = regex.firstMatch(in: tag, range: NSRange(location: 0, length: ns.length)),
              match.numberOfRanges > 1 else { return nil }
        let value = ns.substring(with: match.range(at: 1))
        return value.replacingOccurrences(of: "&amp;", with: "&")
    }
}

// MARK: - 最小 ZIP 读取（只读、只支持 stored/deflate，够 EPUB 用）

/// Read-only ZIP reader for EPUB. Internal so other import/parse code can reuse it.
final class ZipReader {
    private struct Entry {
        let method: UInt16
        let compressedSize: Int
        let uncompressedSize: Int
        let localHeaderOffset: Int
    }

    private let handle: FileHandle
    private let entries: [String: Entry]
    let names: [String]

    init?(url: URL) {
        guard let handle = try? FileHandle(forReadingFrom: url),
              let size = try? handle.seekToEnd(), size > 0 else { return nil }
        self.handle = handle

        let tailLength = Int(min(size, 66_000))
        guard let _ = try? handle.seek(toOffset: size - UInt64(tailLength)),
              let tailData = try? handle.read(upToCount: tailLength), tailData.count >= 22 else {
            return nil
        }
        let tail = [UInt8](tailData)

        // 从尾部向前找 EOCD（0x06054b50）。
        var eocd = -1
        var index = tail.count - 22
        while index >= 0 {
            if tail.u32(index) == 0x0605_4b50 { eocd = index; break }
            index -= 1
        }
        guard eocd >= 0 else { return nil }

        let cdSize = Int(tail.u32(eocd + 12))
        let cdOffset = Int(tail.u32(eocd + 16))
        guard cdSize > 0, cdOffset >= 0, UInt64(cdOffset + cdSize) <= size,
              let _ = try? handle.seek(toOffset: UInt64(cdOffset)),
              let cdData = try? handle.read(upToCount: cdSize) else { return nil }

        let cd = [UInt8](cdData)
        var entries: [String: Entry] = [:]
        var p = 0
        while p + 46 <= cd.count, cd.u32(p) == 0x0201_4b50 {
            let flags = cd.u16(p + 8)
            let method = cd.u16(p + 10)
            let compressed = Int(cd.u32(p + 20))
            let uncompressed = Int(cd.u32(p + 24))
            let nameLength = Int(cd.u16(p + 28))
            let extraLength = Int(cd.u16(p + 30))
            let commentLength = Int(cd.u16(p + 32))
            let localOffset = Int(cd.u32(p + 42))
            guard p + 46 + nameLength <= cd.count else { break }

            let nameBytes = Array(cd[(p + 46)..<(p + 46 + nameLength)])
            let name = String(decoding: nameBytes, as: UTF8.self)
            // 加密条目跳过；ZIP64 的巨大尺寸（0xFFFFFFFF）也不处理。
            if flags & 1 == 0, compressed > 0 || uncompressed == 0,
               compressed != 0xFFFF_FFFF, uncompressed != 0xFFFF_FFFF {
                entries[name] = Entry(
                    method: method, compressedSize: compressed,
                    uncompressedSize: uncompressed, localHeaderOffset: localOffset
                )
            }
            p += 46 + nameLength + extraLength + commentLength
        }
        guard !entries.isEmpty else { return nil }

        self.entries = entries
        self.names = Array(entries.keys)
    }

    deinit {
        try? handle.close()
    }

    func data(for name: String) -> Data? {
        guard let entry = entries[name] else { return nil }
        guard let _ = try? handle.seek(toOffset: UInt64(entry.localHeaderOffset)),
              let headerData = try? handle.read(upToCount: 30),
              headerData.count == 30 else { return nil }
        let header = [UInt8](headerData)
        guard header.u32(0) == 0x0403_4b50 else { return nil }
        let nameLength = Int(header.u16(26))
        let extraLength = Int(header.u16(28))
        let start = entry.localHeaderOffset + 30 + nameLength + extraLength
        guard let _ = try? handle.seek(toOffset: UInt64(start)),
              let raw = try? handle.read(upToCount: max(entry.compressedSize, 0)) else { return nil }

        switch entry.method {
        case 0:
            return raw
        case 8:
            return Self.inflate(raw, expected: entry.uncompressedSize)
        default:
            return nil
        }
    }

    /// 单个 ZIP 条目的解压上限。章节文本通常 < 2MB、图片单张 < 20MB，64MB 足够；
    /// 中央目录里的 `uncompressedSize` 最大可声明到近 4GB，直接 `Data(count:)`
    /// 会被系统因内存压力杀掉（导入/开书闪退，下次打开继续闪退）。
    /// 远端 `RemoteZipReader` 复用同一个常量，保证「本地能开、远端封面也能抽」。
    static let maxInflatedEntryBytes = 64 << 20

    /// 供远端 ZIP（RemoteZipReader）复用同一套解压实现。
    static func inflate(
        _ data: Data, expected: Int, maxEntryBytes: Int = ZipReader.maxInflatedEntryBytes
    ) -> Data? {
        guard expected > 0, expected <= maxEntryBytes, data.count > 0 else { return nil }
        // zip bomb：1KB 压缩后声明 1GB 的条目直接拒绝；留 4096:1 的宽容度，
        // 不会误伤正常的高压缩 HTML。
        let ratioCap = max(data.count * 4096, 1 << 20)
        guard expected <= ratioCap else { return nil }
        var destination = Data(count: expected)
        let written = destination.withUnsafeMutableBytes { dstBuffer -> Int in
            data.withUnsafeBytes { srcBuffer -> Int in
                guard let dst = dstBuffer.bindMemory(to: UInt8.self).baseAddress,
                      let src = srcBuffer.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_decode_buffer(
                    dst, expected, src, data.count, nil, COMPRESSION_ZLIB
                )
            }
        }
        guard written == expected else { return nil }
        return destination
    }
}

private extension Array where Element == UInt8 {
    func u16(_ offset: Int) -> UInt16 {
        guard offset >= 0, offset + 2 <= count else { return 0 }
        return UInt16(self[offset]) | (UInt16(self[offset + 1]) << 8)
    }

    func u32(_ offset: Int) -> UInt32 {
        guard offset >= 0, offset + 4 <= count else { return 0 }
        return UInt32(self[offset])
            | (UInt32(self[offset + 1]) << 8)
            | (UInt32(self[offset + 2]) << 16)
            | (UInt32(self[offset + 3]) << 24)
    }
}

// MARK: - UIImage 处理

private extension UIImage {
    /// 等比缩到最长边不超过 maxPixel，过小的图保持原样。
    func normalizedForCover(maxPixel: CGFloat) -> UIImage {
        let longest = max(size.width, size.height)
        guard longest > maxPixel, longest > 0 else { return self }
        let scale = maxPixel / longest
        let target = CGSize(width: size.width * scale, height: size.height * scale)
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        return UIGraphicsImageRenderer(size: target, format: format).image { _ in
            draw(in: CGRect(origin: .zero, size: target))
        }
    }
}
