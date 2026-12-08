import Foundation

/// Lists books in the chosen server folder and downloads them into BookCache.
actor RemoteLibrary {
    let client: SMBClient
    let folderPath: String

    init(client: SMBClient = .shared, folderPath: String) {
        self.client = client
        self.folderPath = folderPath
    }

    /// EPUB/PDF files in the folder, one level deep. Extensions are matched
    /// case-insensitively, so `.EPUB` and `.PDF` are included.
    func listBooks() async throws -> [RemoteEntry] {
        let entries = try await client.list(folderPath)
        return entries
            .filter { !$0.isDirectory && $0.isBookFile }
            .sorted { lhs, rhs in
                let result = lhs.name.localizedStandardCompare(rhs.name)
                if result == .orderedSame { return lhs.path < rhs.path }
                return result == .orderedAscending
            }
    }

    /// Reads the file over SMB and stores it in the on-device cache, returning
    /// the local file URL to open.
    func download(_ entry: RemoteEntry) async throws -> URL {
        guard entry.isBookFile else {
            throw SMBClientError.ioFailed("「\(entry.name)」不是 EPUB 或 PDF 文件")
        }

        let data = try await client.data(at: entry.path)
        guard !data.isEmpty else {
            throw SMBClientError.ioFailed("服务器上的「\(entry.name)」是空文件")
        }

        do {
            return try await BookCache.shared.store(
                data, key: entry.path, fileExtension: entry.fileExtension
            )
        } catch let error as SMBClientError {
            throw error
        } catch {
            throw SMBClientError.ioFailed("写入设备缓存失败：\(error.localizedDescription)")
        }
    }
}
