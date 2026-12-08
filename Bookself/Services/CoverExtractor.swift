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

    private nonisolated static func firstPageImage(of url: URL) -> UIImage? {
        guard let document = PDFDocument(url: url), document.pageCount > 0,
              let page = document.page(at: 0) else { return nil }
        let box = page.bounds(for: .cropBox)
        guard box.width > 1, box.height > 1 else { return nil }
        // 竖版封面比例：返回图足够大，之后统一压缩。
        return page.thumbnail(of: CGSize(width: 900, height: 900 * box.height / box.width), for: .cropBox)
    }
}

// MARK: - EPUB

/// EPUB 封面解析。本地文件与 SMB 远端共用同一套逻辑：
/// 调用方只提供「zip 条目名列表 + 按名读取字节的闭包」。
enum EPUBCoverExtractor {
    /// 返回封面图片的原始字节。
    nonisolated static func coverData(names: [String],
                                      read: (String) async -> Data?) async -> Data? {
        guard let opfPath = await packagePath(names: names, read: read),
              let opfData = await read(opfPath),
              let opfText = String(data: opfData, encoding: .utf8) else {
            return await fallbackCoverData(names: names, read: read)
        }

        let manifest = ManifestItems(opfText)
        let baseDir = (opfPath as NSString).deletingLastPathComponent

        // 1) epub2：<meta name="cover" content="item-id">
        if let coverID = manifest.metaCoverID, let item = manifest.items.first(where: { $0.id == coverID }),
           let data = await read(resolve(item.href, base: baseDir)) {
            return data
        }
        // 2) epub3：properties 里声明了 cover-image
        if let item = manifest.items.first(where: { $0.properties.contains("cover-image") }),
           let data = await read(resolve(item.href, base: baseDir)) {
            return data
        }
        // 3) id / href 里带 cover 的图片
        for item in manifest.items where item.mediaType.hasPrefix("image/") {
            let key = (item.id + " " + item.href).lowercased()
            guard key.contains("cover") else { continue }
            if let data = await read(resolve(item.href, base: baseDir)) { return data }
        }
        // 4) 清单里第一张图片
        if let item = manifest.items.first(where: { $0.mediaType.hasPrefix("image/") }),
           let data = await read(resolve(item.href, base: baseDir)) {
            return data
        }
        return await fallbackCoverData(names: names, read: read)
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

    /// 供远端 ZIP（RemoteZipReader）复用同一套解压实现。
    static func inflate(_ data: Data, expected: Int) -> Data? {
        guard expected > 0, data.count > 0 else { return nil }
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
