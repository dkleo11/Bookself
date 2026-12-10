import SwiftUI

/// Design tokens mirroring Apple Books (iOS 26/27, from Leo's device screenshots).
/// Every screen pulls colors / fonts / metrics from here.
enum BooksTheme {
    // MARK: Colors

    /// Apple Books tint (orange, #FF9500 family).
    static let accent = Color(red: 1.0, green: 0.58, blue: 0.0)

    /// Reader paper default (light theme).
    static let paper = Color(red: 0.98, green: 0.97, blue: 0.94)
    static let ink = Color(red: 0.13, green: 0.12, blue: 0.11)

    /// Fill used by the floating circular header buttons.
    static let circleButtonFill = Color(uiColor: .tertiarySystemFill)

    // MARK: Typography

    /// Large screen title: SF Bold 34 (Books uses a sans face, not serif).
    static let largeTitle = Font.system(size: 34, weight: .bold)
    /// Section title: SF Bold 22.
    static let sectionTitle = Font.system(size: 22, weight: .bold)

    /// Legacy alias kept while the first-pass feature views are being replaced.
    static func serif(_ size: CGFloat, weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight)
    }
    /// Small running head / metadata.
    static let caption = Font.system(size: 12)
    static let captionStrong = Font.system(size: 13, weight: .medium)

    // MARK: Metrics

    enum Metric {
        /// Content inset: 32pt on iPhone, 40pt on iPad.
        static func padding(_ sizeClass: UserInterfaceSizeClass?) -> CGFloat {
            sizeClass == .regular ? 40 : 32
        }
        /// Legacy alias (first-pass views).
        static let screenPadding: CGFloat = 32
        static let sectionSpacing: CGFloat = 28
        static let coverCornerRadius: CGFloat = 6
        static let gridSpacing: CGFloat = 24
        /// Cover height / width (measured 216/157 ≈ 1.38).
        static let coverAspect: CGFloat = 1.38
        static let headerCircle: CGFloat = 48
    }

    // MARK: Palette

    /// Deterministic cover-derived palette so cards / detail backgrounds can tint
    /// themselves the way Books derives a card color from the artwork.
    static func palette(for title: String) -> (Color, Color) {
        GeneratedCover.palette(for: title)
    }

    static func cardTint(for book: Book) -> Color {
        palette(for: book.title).0
    }
}

/// 缓存 `Documents/Covers` 里的真实封面缩略图。
///
/// 旧实现每次 `body` 都对每个可见封面做一次 `fileExists`，并在主线程
/// `UIImage(contentsOfFile:)` 读整张 1400px JPEG（一张 10–30ms），且缓存满 64 张
/// 就整体清空，滚动时反复读盘 + 反复解码 —— 首页进入/滚动的最大卡顿来源之一。
///
/// 现在：按「显示所需像素」在后台用 ImageIO 直接解码成缩略图（不在主线程解整张），
/// 命中与否只查内存字典；缓存按 64MB 上限做 LRU 淘汰，不再整批清空。
@MainActor
final class CoverImageCache: ObservableObject {
    static let shared = CoverImageCache()

    private struct Key: Hashable {
        let name: String
        let maxPixel: Int
    }

    private struct Entry {
        let image: UIImage
        let cost: Int
    }

    /// 64MB 上限：384px 货架缩略图约 0.6MB，1400px 详情图约 11MB。
    private let costLimit = 64 * 1024 * 1024
    private var images: [Key: Entry] = [:]
    private var order: [Key] = []
    /// 每个封面名的「代数」：`invalidate` 递增。后台解码回来时代数已变，说明
    /// 文件在解码期间被重写/删除，这份结果必须丢弃——否则旧图会盖掉新封面，
    /// 而 `BookCover.task(id:)` 的 id 没变也不会再解一次，封面会长期停在旧图。
    private var generations: [String: Int] = [:]
    /// 封面文件是否存在（首次 stat 后记住，避免每次 body 都读盘）。
    private var knownExistence: [String: Bool] = [:]
    private var totalCost = 0
    /// 新缩略图落位时自增，`BookCover` 观察它重绘（只影响可见的十来个 tile）。
    @Published private(set) var revision = 0
    /// 只在「封面文件被重写 / 缓存被清空」时自增；`BookCover.task(id:)` 带上它，
    /// 失效后可见 tile 会重新发起一次解码，而不是永远停在占位图。
    @Published private(set) var invalidationRevision = 0

    #if DEBUG
    /// 测试用：让后台解码延迟返回，才能稳定复现「解码期间 invalidate / 取消」。
    nonisolated(unsafe) static var testDecodeDelay: TimeInterval = 0
    #endif

    private var memoryWarningObserver: NSObjectProtocol?

    private init() {
        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.removeAllImages()
            }
        }
    }

    deinit {
        if let memoryWarningObserver {
            NotificationCenter.default.removeObserver(memoryWarningObserver)
        }
    }

    /// 同步查询（只查内存）：命中返回缩略图，未命中返回 nil，由 `prefetch` 后台加载。
    func thumbnail(for coverName: String?, maxPixel: Int) -> UIImage? {
        guard let key = key(for: coverName, maxPixel: maxPixel),
              let entry = images[key] else { return nil }
        touch(key)
        return entry.image
    }

    /// 封面文件是否存在。首次 stat 后缓存结果；封面被删/重建时由 `invalidate` 清掉。
    func hasCoverFile(_ coverName: String?) -> Bool {
        guard let name = normalizedName(coverName) else { return false }
        if let known = knownExistence[name] { return known }
        let exists = CoverStore.coverFileExists(name)
        knownExistence[name] = exists
        return exists
    }

    /// 与 `CoverStore.existingCoverName(for:)` 等价，但不重复读盘。
    func existingCoverName(_ coverName: String?) -> String? {
        guard let name = normalizedName(coverName), hasCoverFile(name) else { return nil }
        return name
    }

    /// 后台解码并放入缓存。由 `BookCover.task(id:)` 在 tile 出现时调用。
    ///
    /// 可取消：`.task` 在 tile 滚出视口 / id 变化时会被 SwiftUI 取消，取消会转给
    /// 后台解码任务；已取消或「解码期间封面被重写」的结果都不进缓存。
    func prefetch(coverName: String?, maxPixel: Int) async {
        guard let key = key(for: coverName, maxPixel: maxPixel) else { return }
        guard images[key] == nil, hasCoverFile(key.name) else { return }

        let generation = generationFor(key.name)
        let url = CoverStore.fileURL(forCoverNamed: key.name)
        let pixels = key.maxPixel
        let decode = Task.detached(priority: .userInitiated) {
            Self.downsample(at: url, maxPixel: pixels)
        }
        let image = await withTaskCancellationHandler {
            await decode.value
        } onCancel: {
            decode.cancel()
        }

        // 取消：tile 已经不在屏幕上，解码结果没有人要，不进缓存（也不改存在性判断）。
        guard !Task.isCancelled else { return }
        // 解码期间 `invalidate` 过了（封面文件被重写/删除）：这份是旧图，丢弃。
        guard generationFor(key.name) == generation else { return }

        guard let image else {
            // 文件在但解码失败：当作没有封面，避免每次 body 反复尝试。
            knownExistence[key.name] = false
            return
        }
        store(image, for: key)
    }

    /// 封面文件被重写 / 删除后调用：清掉内存图与存在性判断，并推进代数与
    /// `invalidationRevision`——在途解码据此丢弃结果，可见 tile 重新解码。
    func invalidate(_ coverName: String) {
        guard let name = normalizedName(coverName) else { return }
        knownExistence[name] = nil
        generations[name, default: 0] += 1
        let keys = images.keys.filter { $0.name == name }
        for key in keys { removeEntry(key) }
        invalidationRevision &+= 1
        revision &+= 1
    }

    private func generationFor(_ name: String) -> Int {
        generations[name] ?? 0
    }

    private func key(for coverName: String?, maxPixel: Int) -> Key? {
        guard let name = normalizedName(coverName) else { return nil }
        return Key(name: name, maxPixel: max(maxPixel, 32))
    }

    private func normalizedName(_ coverName: String?) -> String? {
        guard let coverName else { return nil }
        let trimmed = coverName.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private func store(_ image: UIImage, for key: Key) {
        let cost = Int(image.size.width * image.size.height * image.scale * image.scale * 4)
        if images[key] == nil { order.append(key) }
        totalCost -= images[key]?.cost ?? 0
        images[key] = Entry(image: image, cost: cost)
        totalCost += cost
        trim()
        revision &+= 1
    }

    private func touch(_ key: Key) {
        guard let index = order.firstIndex(of: key) else { return }
        order.remove(at: index)
        order.append(key)
    }

    private func removeEntry(_ key: Key) {
        guard let entry = images.removeValue(forKey: key) else { return }
        totalCost -= entry.cost
        order.removeAll { $0 == key }
    }

    private func trim() {
        while totalCost > costLimit, order.count > 1 {
            removeEntry(order[0])
        }
    }

    private func removeAllImages() {
        images.removeAll()
        order.removeAll()
        totalCost = 0
        revision &+= 1
        // 缓存被整批清空（内存警告）：可见 tile 必须重新解码，否则会一直停在占位图。
        invalidationRevision &+= 1
    }

    /// 用 ImageIO 直接生成缩略图：解码发生在调用线程（后台），主线程不碰整张图。
    private nonisolated static func downsample(at url: URL, maxPixel: Int) -> UIImage? {
        #if DEBUG
        // 测试钩子：模拟一张需要较长时间解码的大图。
        if Self.testDecodeDelay > 0 {
            Thread.sleep(forTimeInterval: Self.testDecodeDelay)
            if Task.isCancelled { return nil }
        }
        #endif
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        return UIImage(cgImage: cgImage)
    }
}

/// 书封：有真封面（EPUB 内嵌 / PDF 首页）就用真封面，否则退回按书名生成的渐变封面。
/// 没下载/没提取封面的 PDF 在渐变封面上叠「PDF」占位标识，一眼能看出这是 PDF 且未下载。
struct BookCover: View {
    let book: Book
    /// 需要的最大像素边长：首页货架 384（112pt@3x = 336，仍有余量），详情页默认 1400
    /// 与封面文件体积一致，不降低大图清晰度。
    var maxPixel: Int = 1400
    @ObservedObject private var cache = CoverImageCache.shared

    var body: some View {
        Group {
            if let image = cache.thumbnail(for: book.coverName, maxPixel: maxPixel) {
                Color.clear
                    .overlay(
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFill()
                    )
                    .clipped()
                    .clipShape(RoundedRectangle(cornerRadius: BooksTheme.Metric.coverCornerRadius, style: .continuous))
                    .shadow(color: .black.opacity(0.18), radius: 8, x: 0, y: 4)
            } else {
                // coverName 还在但封面文件被清掉时等同于没有封面：PDF 也应显示占位。
                GeneratedCover(
                    title: book.title,
                    author: book.author,
                    format: book.format,
                    coverName: cache.existingCoverName(book.coverName)
                )
            }
        }
        .task(id: CoverTaskID(name: book.coverName, maxPixel: maxPixel, invalidation: cache.invalidationRevision)) {
            await cache.prefetch(coverName: book.coverName, maxPixel: maxPixel)
        }
    }
}

private struct CoverTaskID: Hashable {
    let name: String?
    let maxPixel: Int
    /// 封面文件被重写 / 缓存被清空后自增：让 `.task` 重新发起一次解码。
    let invalidation: Int
}

// MARK: - Cover placeholder

/// A drawn cover used until real cover images are extracted from EPUBs / PDFs.
/// Deterministic gradient per title so a book always looks the same.
/// 未下载（或封面提取失败）的 PDF 额外叠一个 PDF 图标与「PDF」角标。
struct GeneratedCover: View {
    let title: String
    let author: String
    /// 书籍格式与当前封面名（由 `BookCover` 传入）。旧的预览调用不传时仍是纯渐变。
    var format: BookFormat = .epub
    var coverName: String? = nil

    /// 未下载的服务器 PDF 占位判定（单元测试锁定这一条）：
    /// 必须同时满足「格式是 PDF」且「没有可用封面名」；EPUB 永不显示。
    static func showsPDFBadge(format: BookFormat, coverName: String?) -> Bool {
        guard format == .pdf else { return false }
        let trimmed = coverName?.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed?.isEmpty != false
    }

    private var showsPDFBadge: Bool {
        Self.showsPDFBadge(format: format, coverName: coverName)
    }

    static func palette(for title: String) -> (Color, Color) {
        let seed = title.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0x7fff_ffff }
        let palettes: [(Color, Color)] = [
            (Color(red: 0.18, green: 0.26, blue: 0.37), Color(red: 0.36, green: 0.47, blue: 0.58)),
            (Color(red: 0.55, green: 0.16, blue: 0.16), Color(red: 0.78, green: 0.36, blue: 0.25)),
            (Color(red: 0.14, green: 0.34, blue: 0.30), Color(red: 0.42, green: 0.60, blue: 0.48)),
            (Color(red: 0.82, green: 0.72, blue: 0.55), Color(red: 0.94, green: 0.87, blue: 0.74)),
            (Color(red: 0.24, green: 0.20, blue: 0.33), Color(red: 0.48, green: 0.40, blue: 0.58)),
            (Color(red: 0.72, green: 0.42, blue: 0.18), Color(red: 0.90, green: 0.66, blue: 0.38)),
        ]
        return palettes[seed % palettes.count]
    }

    private var colors: (Color, Color) { Self.palette(for: title) }

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            ZStack {
                LinearGradient(colors: [colors.0, colors.1],
                               startPoint: .topLeading, endPoint: .bottomTrailing)

                if showsPDFBadge {
                    pdfPlaceholder(width: w, height: geo.size.height)
                } else {
                    normalContent(width: w)
                }

                HStack {
                    LinearGradient(colors: [.black.opacity(0.22), .clear],
                                   startPoint: .leading, endPoint: .trailing)
                        .frame(width: w * 0.06)
                    Spacer()
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: BooksTheme.Metric.coverCornerRadius, style: .continuous))
        .shadow(color: .black.opacity(0.18), radius: 8, x: 0, y: 4)
    }

    // MARK: Normal (EPUB / 有封面的旧样式)

    private func normalContent(width w: CGFloat) -> some View {
        VStack(spacing: w * 0.06) {
            Spacer(minLength: w * 0.14)
            Text(title)
                .font(.system(size: max(11, w * 0.115), weight: .semibold, design: .serif))
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
                .lineLimit(5)
                .minimumScaleFactor(0.6)
                .padding(.horizontal, w * 0.10)
            Rectangle()
                .fill(.white.opacity(0.35))
                .frame(width: w * 0.28, height: 1)
            Text(author)
                .font(.system(size: max(8, w * 0.072), weight: .regular))
                .foregroundStyle(.white.opacity(0.85))
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .padding(.horizontal, w * 0.08)
            Spacer(minLength: w * 0.12)
        }
    }

    // MARK: PDF 未下载 / 未提取封面占位

    /// 渐变上叠中央 PDF 图标 + 书名/作者 + 右上角「PDF」角标。
    /// 小缩略图（列表行约 52×78pt）只显示图标与角标，避免文字溢出。
    /// 白字配半透明黑色衬底，浅色与深色封面都不会糊；不写任何真实封面文件。
    private func pdfPlaceholder(width w: CGFloat, height h: CGFloat) -> some View {
        let compact = h < 110
        return ZStack(alignment: .topTrailing) {
            if compact {
                Image(systemName: "doc.text.fill")
                    .font(.system(size: max(16, min(w, h) * 0.34), weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(max(4, w * 0.06))
                    .background(.black.opacity(0.22),
                                in: RoundedRectangle(cornerRadius: w * 0.08, style: .continuous))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(spacing: w * 0.055) {
                    Spacer(minLength: w * 0.10)
                    Image(systemName: "doc.text.fill")
                        .font(.system(size: max(22, w * 0.24), weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(w * 0.075)
                        .background(.black.opacity(0.22),
                                    in: RoundedRectangle(cornerRadius: w * 0.06, style: .continuous))
                    Text(title)
                        .font(.system(size: max(11, w * 0.115), weight: .semibold, design: .serif))
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                        .lineLimit(4)
                        .minimumScaleFactor(0.6)
                        .padding(.horizontal, w * 0.10)
                    Rectangle()
                        .fill(.white.opacity(0.35))
                        .frame(width: w * 0.28, height: 1)
                    Text(author)
                        .font(.system(size: max(8, w * 0.072), weight: .regular))
                        .foregroundStyle(.white.opacity(0.85))
                        .lineLimit(2)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, w * 0.08)
                    Spacer(minLength: w * 0.12)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            Text("PDF")
                .font(.system(size: max(9, w * 0.075), weight: .bold))
                .tracking(0.6)
                .foregroundStyle(.white)
                .padding(.horizontal, w * 0.07)
                .padding(.vertical, w * 0.028)
                .background(.black.opacity(0.35), in: Capsule())
                .padding(w * 0.05)
        }
    }
}
