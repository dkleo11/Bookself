import CryptoKit
import Foundation

enum BookFormat: String, Codable, Hashable {
    case epub, pdf
}

/// 书从哪来。只用于内部区分同名书与记录归属，**绝不渲染到界面**。
/// 老数据没有这个字段（nil），由 `originResolved` 按 remotePath 推断。
enum BookOrigin: String, Codable, Hashable {
    case local, server
}

struct Book: Identifiable, Codable, Hashable {
    var id: UUID = UUID()
    var title: String
    var author: String
    var format: BookFormat = .epub
    /// File name inside Documents/Books (nil until a real file is imported).
    var fileName: String? = nil
    /// SMB path inside the chosen books folder (nil for local sample books).
    var remotePath: String? = nil
    var remoteSize: Int64? = nil
    var remoteShelfIdentity: String? = nil
    /// Optional real cover image, stored in Documents/Covers/<coverName>.
    var coverName: String? = nil
    var progress: Double = 0          // 0…1
    var pageCount: Int = 0
    var currentPage: Int = 0
    var lastOpened: Date? = nil
    var dateAdded: Date = Date()
    var isFinished: Bool = false
    var collection: String? = nil
    var blurb: String = ""
    var language: String = "zh"
    /// 上次标记「已读完」之前的阅读进度。取消已读完时用它恢复，
    /// 而不是把一本读到 40% 的书硬写成 99%（旧行为会丢用户进度）。
    var progressBeforeFinish: Double? = nil
    /// 来源。老数据为 nil（见 `originResolved`）；本机导入写 .local，服务器书写 .server。
    /// 这个字段不允许出现在任何界面文案里。
    var origin: BookOrigin? = nil

    /// 老数据的来源推断：没有 remotePath 的书来自本机（含历史样书），
    /// 有 remotePath 的书来自服务器。新写入的数据一律显式带 origin。
    var originResolved: BookOrigin {
        if let origin { return origin }
        return remotePath == nil ? .local : .server
    }

    /// 本机导入文件的稳定 id：同一文件重复导入得到同一个 id，所以重导 = 更新原条目，
    /// 不会新增。同名同字节数的不同书也必须区分开——只按「文件名 + 字节数」派生的 id
    /// 会把两本不同来源的 `book.epub` 合并成一本（第二次导入覆盖第一本的文件与元数据）。
    /// `contentFingerprint` 是首尾各一段字节的摘要（见 `ImportService.contentFingerprint`），
    /// 加上它以后 id 才带内容维度；同一文件多次读到的抽样字节一致，重导仍然幂等。
    static func localFileID(fileName: String, byteCount: Int64, contentFingerprint: String) -> UUID {
        // 指纹读不出来（文件被 iCloud 收走 / 权限问题）时退回旧公式：这样同一份文件
        // 「当时读不到、之后读得到」也不会多出一条新书，旧安装导入过的书仍能复用。
        guard !contentFingerprint.isEmpty else {
            return localFileID(fileName: fileName, byteCount: byteCount)
        }
        let digest = SHA256.hash(data: Data("local|\(fileName)|\(byteCount)|\(contentFingerprint)".utf8))
        return uuid(fromDigestPrefix: digest)
    }

    /// 旧公式（没有内容维度）。只用于「指纹缺失」兜底与识别旧安装导入过的书，
    /// 新导入一律带指纹，否则同名同字节数的两本不同书会撞成同一本。
    static func localFileID(fileName: String, byteCount: Int64) -> UUID {
        let digest = SHA256.hash(data: Data("local|\(fileName)|\(byteCount)".utf8))
        return uuid(fromDigestPrefix: digest)
    }

    private static func uuid(fromDigestPrefix digest: SHA256Digest) -> UUID {
        let bytes = Array(digest.prefix(16))
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }

    /// 服务器书建书时的旧占位作者。只在识别老数据 / 补全候选时使用，绝不再写入。
    static let legacyServerAuthorPlaceholder = "家庭服务器"

    /// 作者栏文案：作者与来源用「-」相连；作者为空只显示来源；
    /// 两者都没有时才显示「未知作者」。`sourceName` 为 nil 时只显示作者。
    static func displayAuthor(author: String, sourceName: String?) -> String {
        let trimmedAuthor = author.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedSource = sourceName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !trimmedAuthor.isEmpty, !trimmedSource.isEmpty {
            return "\(trimmedAuthor)-\(trimmedSource)"
        }
        if !trimmedAuthor.isEmpty { return trimmedAuthor }
        if !trimmedSource.isEmpty { return trimmedSource }
        return "未知作者"
    }

    var progressText: String {
        if isFinished { return "已读完" }
        // progress 可能是 NaN/±inf（用 0 页数做除法、坏数据导入），
        // 直接 Int(NaN) 会崩，这里先夹到合法区间。
        let clamped = progress.isFinite ? min(max(progress, 0), 1) : 0
        if clamped <= 0 { return "未读" }
        // 有进度但不足 0.5%（0 < progress < 0.005）时显示「<1%」，与 Android
        // `Book.progressText` 的 `<1%` 对齐：四舍五入会得到 0%，真实书库有 9 本
        // 会被误显示成「0%」（复审 P2-1）。0.005 本身四舍五入是 1%，不进这里。
        if clamped < 0.005 { return "<1%" }
        // 只对「接近 100% 但还没进已读完区」特判：0.995–0.999 的四舍五入会让用户
        // 看到「100% 却不算读完」的矛盾，统一显示 99%。其余仍按四舍五入，与
        // Android `Book.progressText` 一致——全局向下取整会让真实书库 40 本与
        // Android 差 1%、14 本显示成「0%」（复审 P2-1）。
        if clamped >= 0.995 { return "99%" }
        let percent = Int((clamped * 100).rounded())
        return "\(percent)%"
    }
}

extension Book {
    /// Xcode 预览专用夹具：运行时绝不把样书播种进用户书库。
    static let samples: [Book] = [
        Book(title: "中国文化的深层结构", author: "孙隆基", progress: 0.42,
             lastOpened: Date().addingTimeInterval(-3600), blurb: "对中国文化结构的一次系统剖析。"),
        Book(title: "现代性的困惑", author: "李子贤", progress: 0.08,
             lastOpened: Date().addingTimeInterval(-86400), blurb: ""),
        Book(title: "The Nightingale", author: "Kristin Hannah", progress: 0.76,
             lastOpened: Date().addingTimeInterval(-7200), blurb: "Two sisters in wartime France.", language: "en"),
        Book(title: "Atomic Habits", author: "James Clear", progress: 0.31, blurb: "", language: "en"),
        Book(title: "人类简史", author: "尤瓦尔·赫拉利", progress: 1.0,
             lastOpened: Date().addingTimeInterval(-86400 * 12), isFinished: true),
        Book(title: "围城", author: "钱钟书", progress: 0.0),
        Book(title: "月亮与六便士", author: "毛姆", progress: 0.0),
        Book(title: "万历十五年", author: "黄仁宇", progress: 0.55),
        Book(title: "Norwegian Wood", author: "Haruki Murakami", progress: 0.0, language: "en"),
        Book(title: "Educated", author: "Tara Westover", progress: 0.93, language: "en"),
        Book(title: "乡土中国", author: "费孝通", progress: 0.0),
        Book(title: "The Design of Everyday Things", author: "Don Norman", progress: 0.0, language: "en"),
    ]
}
