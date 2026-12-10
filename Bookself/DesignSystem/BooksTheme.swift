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

/// 缓存 `Documents/Covers` 里的真实封面。命中文件才进内存，最多留 64 张。
@MainActor
final class CoverImageCache {
    static let shared = CoverImageCache()

    private var images: [String: UIImage] = [:]

    func image(for coverName: String?) -> UIImage? {
        guard let coverName, !coverName.isEmpty, CoverStore.coverFileExists(coverName) else { return nil }
        if let cached = images[coverName] { return cached }
        guard let image = UIImage(contentsOfFile: CoverStore.fileURL(forCoverNamed: coverName).path) else { return nil }
        if images.count >= 64 { images.removeAll() }
        images[coverName] = image
        return image
    }

    func invalidate(_ coverName: String) {
        images[coverName] = nil
    }
}

/// 书封：有真封面（EPUB 内嵌 / PDF 首页）就用真封面，否则退回按书名生成的渐变封面。
/// 没下载/没提取封面的 PDF 在渐变封面上叠「PDF」占位标识，一眼能看出这是 PDF 且未下载。
struct BookCover: View {
    let book: Book

    var body: some View {
        if let image = CoverImageCache.shared.image(for: book.coverName) {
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
                coverName: CoverStore.existingCoverName(for: book)
            )
        }
    }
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
