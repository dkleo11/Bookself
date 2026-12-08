import Foundation

/// 跨排版定位串：`ep:<章节稳定标识>:<章内 UTF-16 偏移>:<长度>:<可校验片段>`
///
/// 旧记录是「某套排版的页号」：`page:<0 基页号>`（进度/书签）或
/// `page:<0 基页号>:<页内 start>:<length>`（重点标示/笔记）。换字号、换设备后这些页号
/// 会指向别的正文；新格式锚在「章节 + 章内字符偏移」，渲染时再换算成当前排版的页，
/// 片段用于校验/纠正偏移（另一端的解析器可能多/少几个空白）。
///
/// 与 Android `model/ReaderLocator.kt` 是同一套字节级规则：两端的字符串必须逐字一致。
/// 本文件只用 Foundation，便于 `ReaderLogicVerify/run.sh` 直接编译跑 RED/GREEN。
enum ReaderLocator {

    /// 当前排版里的一页在章节中的位置。`pageIndex` 解析只依赖这份表，不依赖 UI。
    struct PageAnchor: Equatable {
        let chapterKey: String
        let startOffset: Int
        let length: Int
    }

    enum Target: Equatable {
        case chapter(key: String, offset: Int, length: Int, quote: String)
        case legacyPage(page: Int, start: Int?, length: Int?)
    }

    // MARK: - 编解码

    static func encode(chapterKey: String, offset: Int, length: Int, quote: String) -> String {
        let key = encodeKey(chapterKey)
        return "ep:\(key):\(max(offset, 0)):\(max(length, 0)):\(quote)"
    }

    static func parse(_ raw: String?) -> Target? {
        guard let raw, !raw.isEmpty else { return nil }
        let parts = raw.split(separator: ":", maxSplits: 4, omittingEmptySubsequences: false)
        switch parts.first {
        case "ep":
            // 至少要有 prefix/key/offset/length；空片段时末段也允许省略。
            guard parts.count >= 4, !parts[1].isEmpty,
                  let offset = Int(parts[2]), offset >= 0,
                  let length = Int(parts[3]), length >= 0,
                  let key = decodeKey(String(parts[1])) else { return nil }
            let quote = parts.count >= 5 ? String(parts[4]) : ""
            return .chapter(key: key, offset: offset, length: length, quote: quote)
        case "page":
            guard parts.count >= 2, let page = Int(parts[1]), page >= 0 else { return nil }
            let start = parts.count >= 3 ? Int(parts[2]) : nil
            let length = parts.count >= 4 ? Int(parts[3]) : nil
            if parts.count >= 3 && start == nil { return nil }
            if parts.count >= 4 && length == nil { return nil }
            return .legacyPage(page: page, start: start, length: length)
        default:
            return nil
        }
    }

    /// key 里只保留 ASCII 字母数字与 `._~-/`，其余（空格、`%`、`:`、中文）按 UTF-8 百分号编码。
    static func encodeKey(_ key: String) -> String {
        var out = ""
        out.reserveCapacity(key.utf8.count)
        for byte in key.utf8 {
            switch byte {
            case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x2E, 0x5F, 0x7E, 0x2D, 0x2F:
                out.append(Character(UnicodeScalar(byte)))
            default:
                out += String(format: "%%%02X", Int(byte))
            }
        }
        return out
    }

    static func decodeKey(_ encoded: String) -> String? {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(encoded.utf8.count)
        let units = Array(encoded.utf8)
        var i = 0
        while i < units.count {
            let byte = units[i]
            if byte == 0x25, i + 2 < units.count,
               let value = hexValue(units[i + 1]), let low = hexValue(units[i + 2]) {
                bytes.append(value << 4 | low)
                i += 3
            } else {
                bytes.append(byte)
                i += 1
            }
        }
        return String(bytes: bytes, encoding: .utf8)
    }

    private static func hexValue(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 0x30...0x39: return byte - 0x30
        case 0x41...0x46: return byte - 0x41 + 10
        case 0x61...0x66: return byte - 0x61 + 10
        default: return nil
        }
    }

    // MARK: - 片段

    /// 空白统一折叠成单个 ASCII 空格；两端必须用同一套判定（UTF-16 单元级）。
    static func normalizeSnippet(_ text: String) -> String {
        var out: [UInt16] = []
        out.reserveCapacity(text.utf16.count)
        for unit in text.utf16 {
            if isWhitespace(unit) {
                if let last = out.last, last != 0x20 { out.append(0x20) }
            } else {
                out.append(unit)
            }
        }
        while out.last == 0x20 { out.removeLast() }
        trimDanglingSurrogate(&out)
        return String(decoding: out, as: UTF16.self)
    }

    /// 页首可校验片段：从 offset 起跳空白、折空白，截到 limit 个 UTF-16 单元。
    static func snippet(of text: String, at offset: Int, limit: Int = 48) -> String {
        let units = Array(text.utf16)
        var out: [UInt16] = []
        out.reserveCapacity(limit)
        var i = min(max(offset, 0), units.count)
        while i < units.count && out.count < limit {
            let unit = units[i]
            if isWhitespace(unit) {
                if let last = out.last, last != 0x20 { out.append(0x20) }
            } else {
                out.append(unit)
            }
            i += 1
        }
        while out.last == 0x20 { out.removeLast() }
        trimDanglingSurrogate(&out)
        return String(decoding: out, as: UTF16.self)
    }

    /// 校验片段并把偏移纠正到当前这份章节文本上；找不到就 nil（调用方回退页码/进度）。
    static func resolveOffset(chapterText: String, recordedOffset: Int, quote: String, maxDrift: Int = 2048) -> Int? {
        let units = Array(chapterText.utf16)
        let clamped = min(max(recordedOffset, 0), units.count)
        let needle = Array(normalizeSnippet(quote).utf16)
        if needle.isEmpty { return clamped }

        // 归一化文本 + 「归一化下标 → 原文 UTF-16 下标」映射。
        var norm: [UInt16] = []
        var origin: [Int] = []
        var pendingSpace: Int? = nil
        for (index, unit) in units.enumerated() {
            if isWhitespace(unit) {
                if pendingSpace == nil { pendingSpace = index }
            } else {
                if let space = pendingSpace {
                    norm.append(0x20)
                    origin.append(space)
                    pendingSpace = nil
                }
                norm.append(unit)
                origin.append(index)
            }
        }

        var best: (origin: Int, distance: Int)? = nil
        if needle.count <= norm.count {
            var start = 0
            while start <= norm.count - needle.count {
                var matched = true
                for k in 0..<needle.count where norm[start + k] != needle[k] {
                    matched = false
                    break
                }
                if matched {
                    let position = origin[start]
                    let distance = abs(position - clamped)
                    if best == nil || distance < best!.distance {
                        best = (position, distance)
                    }
                }
                start += 1
            }
        }
        guard let found = best, found.distance <= maxDrift else { return nil }
        return found.origin
    }

    private static func trimDanglingSurrogate(_ units: inout [UInt16]) {
        if let last = units.last, last >= 0xD800, last <= 0xDBFF { units.removeLast() }
    }

    /// 与 Android 完全一致的空白集合（UTF-16 单元）：TAB/LF/VT/FF/CR、空格、NEL、
    /// 不换行空格、Ogham、EN/EM 系列、行/段分隔、窄不换行空格、中黑、表意空格。
    static func isWhitespace(_ unit: UInt16) -> Bool {
        switch unit {
        case 0x09, 0x0A, 0x0B, 0x0C, 0x0D, 0x20, 0x85, 0xA0, 0x1680,
             0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000:
            return true
        default:
            return false
        }
    }

    // MARK: - 章节偏移 → 当前排版的页

    /// 找到当前排版中包含该章内偏移的页；偏移落在章末之后归本章最后一页。
    static func pageIndex(chapterKey: String, offset: Int, anchors: [PageAnchor]) -> Int? {
        var first: Int? = nil
        var last: Int? = nil
        for (index, anchor) in anchors.enumerated() where anchor.chapterKey == chapterKey {
            if first == nil { first = index }
            last = index
            if offset >= anchor.startOffset && offset < anchor.startOffset + anchor.length {
                return index
            }
        }
        guard let first, let last else { return nil }
        return offset < anchors[first].startOffset ? first : last
    }

    // MARK: - 标注：定位串 → 当前页的页内 Range

    /// 新/旧 locator 统一换算成「这一页文本里的 NSRange」。跨页标注只取本页交集，
    /// 存量 `page:` 标注仍按原页号渲染（不丢旧标注）。
    static func localRange(locator: String?, pageIndex: Int, chapterKey: String,
                           chapterStartOffset: Int, pageLength: Int) -> NSRange? {
        guard let target = parse(locator), pageLength > 0 else { return nil }
        switch target {
        case .legacyPage(let page, let start, let length):
            guard page == pageIndex, let start, let length, start >= 0, length > 0,
                  start < pageLength else { return nil }
            let count = min(length, pageLength - start)
            return count > 0 ? NSRange(location: start, length: count) : nil
        case .chapter(let key, let offset, let length, _):
            guard key == chapterKey, length > 0, offset >= 0 else { return nil }
            let pageStart = max(chapterStartOffset, 0)
            let start = max(offset, pageStart)
            let end = min(offset + length, pageStart + pageLength)
            guard start < end else { return nil }
            return NSRange(location: start - pageStart, length: end - start)
        }
    }
}
