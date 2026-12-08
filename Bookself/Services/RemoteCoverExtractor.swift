import Foundation
import UIKit

/// 抽象出「按字节范围读文件」的能力：生产环境是 SMBClient（AMSMB2 range 读），
/// 测试里可以换成任意本地实现，从而在没有服务器凭据的情况下验证 ZIP 解析逻辑。
protocol RemoteRangeReader {
    func readRange(_ path: String, offset: Int64, length: Int) async throws -> Data
}

extension SMBClient: RemoteRangeReader {}

/// 从 SMB 服务器上的 EPUB 直接抽封面：只 range 读 ZIP 的尾部中央目录、OPF 与封面条目，
/// 一本通常几十 KB，不必把整本下载到本机。
///
/// PDF 需要整本解析（PDFKit），这种交给 BookCache 命中后的
/// `CoverStore.makeCover(fromFileAt:)`，这里直接返回 nil。
enum RemoteCoverExtractor {
    /// 抽取并写入 `Documents/Covers/<bookID>.jpg`，返回文件名；失败返回 nil。
    static func makeCover(client: SMBClient, book: Book) async -> String? {
        guard book.format == .epub, let remotePath = book.remotePath else { return nil }
        let size: Int64
        if let known = book.remoteSize, known > 0 {
            size = known
        } else {
            size = ((try? await client.fileSize(remotePath)) ?? 0)
        }
        guard size > 0 else { return nil }
        guard let zip = await RemoteZipReader.open(reader: client, path: remotePath, size: size) else { return nil }
        let data = await EPUBCoverExtractor.coverData(names: zip.names) { name in
            await zip.data(for: name)
        }
        guard let data, let image = UIImage(data: data) else { return nil }
        return CoverStore.saveCover(image, bookID: book.id)
    }
}

/// 远端 EPUB 的最小只读 ZIP 读取器（与本地 `ZipReader` 的解析规则一致）。
/// 每个条目按需读「局部头 + 压缩数据」，不整体下载。
final class RemoteZipReader {
    private struct Entry {
        let method: UInt16
        let compressedSize: Int
        let uncompressedSize: Int
        let localHeaderOffset: Int
    }

    private let reader: any RemoteRangeReader
    private let path: String
    private let size: Int64
    private(set) var names: [String] = []
    private var entries: [String: Entry] = [:]

    private init(reader: any RemoteRangeReader, path: String, size: Int64) {
        self.reader = reader
        self.path = path
        self.size = size
    }

    /// 只读尾部 EOCD + 中央目录（一次往返，通常 < 64KB）。
    static func open(reader: any RemoteRangeReader, path: String, size: Int64) async -> RemoteZipReader? {
        guard size > 22 else { return nil }
        let zip = RemoteZipReader(reader: reader, path: path, size: size)
        return await zip.loadCentralDirectory() ? zip : nil
    }

    private func loadCentralDirectory() async -> Bool {
        let tailLength = Int(min(size, 66_000))
        let tailOffset = size - Int64(tailLength)
        guard let tailData = try? await reader.readRange(path, offset: tailOffset, length: tailLength) else {
            return false
        }
        let tail = [UInt8](tailData)
        guard tail.count >= 22 else { return false }

        var eocd = -1
        var index = tail.count - 22
        while index >= 0 {
            if tail.u32(index) == 0x0605_4b50 { eocd = index; break }
            index -= 1
        }
        guard eocd >= 0 else { return false }

        let cdSize = Int(tail.u32(eocd + 12))
        let cdOffset = Int64(tail.u32(eocd + 16))
        guard cdSize > 0, cdOffset >= 0, cdOffset + Int64(cdSize) <= size,
              let cdData = try? await reader.readRange(path, offset: cdOffset, length: cdSize) else {
            return false
        }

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
            // 加密条目与 ZIP64 尺寸（0xFFFFFFFF）跳过，和本地 ZipReader 一致。
            if flags & 1 == 0, compressed > 0 || uncompressed == 0,
               compressed != 0xFFFF_FFFF, uncompressed != 0xFFFF_FFFF {
                entries[name] = Entry(
                    method: method, compressedSize: compressed,
                    uncompressedSize: uncompressed, localHeaderOffset: localOffset
                )
            }
            p += 46 + nameLength + extraLength + commentLength
        }
        guard !entries.isEmpty else { return false }

        self.entries = entries
        self.names = Array(entries.keys)
        return true
    }

    func data(for name: String) async -> Data? {
        guard let entry = entries[name], entry.compressedSize > 0 else { return nil }
        guard let headerData = try? await reader.readRange(
            path, offset: Int64(entry.localHeaderOffset), length: 30
        ), headerData.count == 30 else { return nil }
        let header = [UInt8](headerData)
        guard header.u32(0) == 0x0403_4b50 else { return nil }

        let nameLength = Int(header.u16(26))
        let extraLength = Int(header.u16(28))
        let start = Int64(entry.localHeaderOffset + 30 + nameLength + extraLength)
        guard let raw = try? await reader.readRange(path, offset: start, length: entry.compressedSize) else {
            return nil
        }
        switch entry.method {
        case 0:
            return raw
        case 8:
            return ZipReader.inflate(raw, expected: entry.uncompressedSize)
        default:
            return nil
        }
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
