import CoreGraphics
import Foundation
import XCTest
@testable import Bookself

/// P0（批量导入 6 本以上图书后点击书库排序闪退）与本次 P1 缺陷修复的回归测试。
@MainActor
final class LibrarySortAndBugfixTests: XCTestCase {

    private var tempDir: URL!
    private var defaultsSuiteName: String!
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BookselfSortTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defaultsSuiteName = "com.bookself.tests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: defaultsSuiteName)
    }

    override func tearDownWithError() throws {
        if let defaultsSuiteName {
            UserDefaults.standard.removePersistentDomain(forName: defaultsSuiteName)
        }
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        defaults = nil
        defaultsSuiteName = nil
        tempDir = nil
        try super.tearDownWithError()
    }

    private func makeIsolatedStore() -> LibraryStore {
        LibraryStore(
            isolatedFileURL: tempDir.appendingPathComponent("library.json"),
            defaults: defaults
        )
    }

    // MARK: - P0：批量导入 6 本以上图书 + 切换全部 4 种排序

    func testBatchImportSixPlusBooksAndSwitchAllSortOrders() {
        let store = makeIsolatedStore()
        let baseDate = Date(timeIntervalSince1970: 1_760_000_000)

        let idA = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        let idB = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
        let idC = UUID(uuidString: "00000000-0000-0000-0000-000000000003")!
        let idD = UUID(uuidString: "00000000-0000-0000-0000-000000000004")!
        let idE = UUID(uuidString: "00000000-0000-0000-0000-000000000005")!
        let idF = UUID(uuidString: "00000000-0000-0000-0000-000000000006")!
        let idG = UUID(uuidString: "00000000-0000-0000-0000-000000000007")!

        // 覆盖：空作者、nil lastOpened、相同 dateAdded、相同书名、中英文/数字/Emoji 书名、重复导入同一 ID
        let batch: [Book] = [
            Book(id: idA, title: "三体", author: "刘慈欣", format: .epub,
                 lastOpened: nil, dateAdded: baseDate.addingTimeInterval(10)),
            Book(id: idB, title: "1984", author: "", format: .pdf,
                 lastOpened: baseDate.addingTimeInterval(200), dateAdded: baseDate.addingTimeInterval(20)),
            Book(id: idC, title: "围城", author: "钱钟书", format: .epub,
                 lastOpened: nil, dateAdded: baseDate.addingTimeInterval(20)),
            Book(id: idD, title: "围城", author: "", format: .pdf,
                 lastOpened: baseDate.addingTimeInterval(100), dateAdded: baseDate.addingTimeInterval(30)),
            Book(id: idE, title: "📚 Swift 指南 10", author: "Apple", format: .epub,
                 lastOpened: nil, dateAdded: baseDate.addingTimeInterval(40)),
            Book(id: idF, title: "📚 Swift 指南 2", author: "Apple", format: .pdf,
                 lastOpened: baseDate.addingTimeInterval(300), dateAdded: baseDate.addingTimeInterval(50)),
            Book(id: idG, title: "", author: "", format: .epub,
                 lastOpened: nil, dateAdded: baseDate.addingTimeInterval(60)),
        ]

        for book in batch {
            store.upsertImported(book)
        }
        // 再次导入已存在的同一 ID：不得产生重复条目
        store.upsertImported(batch[0])

        XCTAssertEqual(store.localBooks.count, 7)
        XCTAssertEqual(Set(store.localBooks.map(\.id)).count, 7)

        for order in LibraryStore.SortOrder.allCases {
            store.sortOrder = order
            let first = store.sorted(store.localBooks)
            let second = store.sorted(store.localBooks)
            XCTAssertEqual(first.count, 7, "排序 \(order.rawValue) 不得丢书或增书")
            XCTAssertEqual(Set(first.map(\.id)).count, 7, "排序 \(order.rawValue) 不得包含重复 ID")
            XCTAssertEqual(first.map(\.id), second.map(\.id), "排序 \(order.rawValue) 必须确定性一致")
        }

        // 验证「最近阅读」把有 lastOpened 的书按倒序排在最前面
        store.sortOrder = .recentlyRead
        let recentIDs = store.sorted(store.localBooks).map(\.id)
        XCTAssertEqual(Array(recentIDs.prefix(3)), [idF, idB, idD])

        // 验证「添加日期」倒序，相同 dateAdded 按 id 确定性兜底
        store.sortOrder = .dateAdded
        let addedIDs = store.sorted(store.localBooks).map(\.id)
        XCTAssertEqual(addedIDs.first, idG)
        XCTAssertEqual(addedIDs.last, idA)
    }

    // MARK: - P0：重复 ID 去重与非有限 Date（NaN / Inf）严格弱序保护

    func testSortedDeduplicatesDuplicateBookIDs() {
        let store = makeIsolatedStore()
        let sharedID = UUID()
        let otherID = UUID()
        let first = Book(id: sharedID, title: "第一本", author: "甲")
        let duplicate = Book(id: sharedID, title: "重复 ID", author: "乙")
        let other = Book(id: otherID, title: "第二本", author: "丙")

        for order in LibraryStore.SortOrder.allCases {
            store.sortOrder = order
            let result = store.sorted([first, duplicate, other])
            XCTAssertEqual(result.count, 2)
            XCTAssertEqual(Set(result.map(\.id)), [sharedID, otherID])
            // 保留首次出现的条目
            XCTAssertEqual(result.first(where: { $0.id == sharedID })?.title, "第一本")
        }
    }

    func testSortedAndHomeSectionsHandleNonFiniteDatesWithoutViolatingStrictWeakOrdering() {
        let store = makeIsolatedStore()
        let nanDate = Date(timeIntervalSinceReferenceDate: .nan)
        let infDate = Date(timeIntervalSinceReferenceDate: .infinity)
        let negInfDate = Date(timeIntervalSinceReferenceDate: -.infinity)
        let normalDate = Date(timeIntervalSince1970: 1_760_000_000)

        let books: [Book] = [
            Book(id: UUID(), title: "NaN", author: "A", progress: 0.4, lastOpened: nanDate, dateAdded: nanDate),
            Book(id: UUID(), title: "Inf", author: "B", progress: 0.5, lastOpened: infDate, dateAdded: infDate),
            Book(id: UUID(), title: "NegInf", author: "C", progress: 0.6, lastOpened: negInfDate, dateAdded: negInfDate),
            Book(id: UUID(), title: "Normal", author: "D", progress: 0.7, lastOpened: normalDate, dateAdded: normalDate),
            Book(id: UUID(), title: "NilOpened", author: "E", progress: 0.8, lastOpened: nil, dateAdded: .distantPast),
            Book(id: UUID(), title: "Future", author: "F", progress: 1.0, lastOpened: nanDate, dateAdded: .distantFuture, isFinished: true),
        ]

        XCTAssertEqual(LibraryStore.finiteTimestamp(nil), -Double.greatestFiniteMagnitude)
        XCTAssertEqual(LibraryStore.finiteTimestamp(nanDate), -Double.greatestFiniteMagnitude)
        XCTAssertEqual(LibraryStore.finiteTimestamp(infDate), -Double.greatestFiniteMagnitude)
        XCTAssertEqual(LibraryStore.finiteTimestamp(negInfDate), -Double.greatestFiniteMagnitude)
        XCTAssertTrue(LibraryStore.finiteTimestamp(normalDate).isFinite)

        for order in LibraryStore.SortOrder.allCases {
            store.sortOrder = order
            let sorted = store.sorted(books)
            XCTAssertEqual(sorted.count, books.count)
            XCTAssertEqual(Set(sorted.map(\.id)).count, books.count)
        }

        let sections = HomeShelfSections.from(
            serverBooks: books,
            homeIndex: nil,
            localBooks: [],
            finishedStateAt: { _ in nanDate }
        )
        XCTAssertEqual(sections.continueReading.count, 5)
        XCTAssertEqual(sections.finished.count, 1)
    }

    // MARK: - P0：排序偏好持久化与 LibraryView 排序菜单结构契约

    func testLibrarySortPreferenceRoundTripsAndIgnoresInvalidValues() {
        XCTAssertNil(LibrarySortPreference.stored(from: defaults))
        for order in LibraryStore.SortOrder.allCases {
            LibrarySortPreference.save(order, to: defaults)
            XCTAssertEqual(LibrarySortPreference.stored(from: defaults), order)
        }
        defaults.set("corrupted_order", forKey: LibrarySortPreference.storageKey)
        XCTAssertNil(LibrarySortPreference.stored(from: defaults))
    }

    func testLibraryViewSortMenuAvoidsPickerAndAppStorageDoubleWrite() throws {
        let projectRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let libraryViewURL = projectRoot
            .appendingPathComponent("Bookself/Features/Library/LibraryView.swift")
        let source = try String(contentsOf: libraryViewURL, encoding: .utf8)

        XCTAssertFalse(
            source.contains("Picker(\"排序方式\""),
            "排序菜单不得在 Menu 内嵌 Picker(\"排序方式\")，应改用 Section + Button"
        )
        XCTAssertFalse(
            source.contains("Picker(\"显示方式\""),
            "显示方式菜单不得在 Menu 内嵌 Picker(\"显示方式\")，应改用 Section + Button"
        )
        XCTAssertFalse(
            source.contains("@AppStorage(LibrarySortPreference.storageKey)"),
            "LibraryView 不得同时监听 @AppStorage(sortOrder) 与 @Published sortOrder 触发双重视图失效"
        )
        XCTAssertTrue(source.contains("Section(\"显示方式\")"))
        XCTAssertTrue(source.contains("Section(\"排序方式\")"))
    }

    // MARK: - P1-1：PDF 首页缩略图尺寸保护

    func testPDFThumbnailSizeClampsExtremeAspectRatiosAndRejectsInvalidBoxes() {
        // 正常竖版 A4 比例（基准宽 900，高 1274 ≤ 1400）
        let portrait = CoverStore.thumbnailSize(forCropBox: CGRect(x: 0, y: 0, width: 595, height: 842))
        XCTAssertNotNil(portrait)
        XCTAssertEqual(portrait?.width, 900)
        XCTAssertEqual(portrait?.height, 1274)

        // 极端狭长页框：旧实现 `900 * height / width` 会算出 900 x 4,500,000 导致 OOM
        let extremeTall = CoverStore.thumbnailSize(forCropBox: CGRect(x: 0, y: 0, width: 2, height: 10_000))
        XCTAssertNotNil(extremeTall)
        XCTAssertEqual(extremeTall?.height, 1400)
        XCTAssertEqual(extremeTall?.width, 1)

        // 极端宽页框（不超出基准宽 900 与长边上限 1400）
        let extremeWide = CoverStore.thumbnailSize(forCropBox: CGRect(x: 0, y: 0, width: 10_000, height: 2))
        XCTAssertNotNil(extremeWide)
        XCTAssertEqual(extremeWide?.width, 900)
        XCTAssertEqual(extremeWide?.height, 1)

        // 非法或退化页框
        XCTAssertNil(CoverStore.thumbnailSize(forCropBox: .zero))
        XCTAssertNil(CoverStore.thumbnailSize(forCropBox: CGRect(x: 0, y: 0, width: 1, height: 500)))
        XCTAssertNil(CoverStore.thumbnailSize(forCropBox: CGRect(x: 0, y: 0, width: CGFloat.nan, height: 800)))
        XCTAssertNil(CoverStore.thumbnailSize(forCropBox: CGRect(x: 0, y: 0, width: CGFloat.infinity, height: 800)))
    }

    // MARK: - P1-2：ReadingPlan 冷启动旧键回退与新键优先

    func testReadingPlanColdStartFallsBackToLegacyPeersKey() throws {
        var settings = ServerSettings()
        settings.host = "NAS.Local"
        settings.port = 445
        settings.share = "Books"
        settings.username = "reader"
        settings.folderPath = "/Shelf/"
        let encoded = try JSONEncoder().encode(settings)
        defaults.set(encoded, forKey: "bookself.serverSettings")

        let today = ReadingPlan.dayKey()
        let legacyKey = ReadingPlan.legacyPeersKey(for: settings)
        let primaryKey = ReadingPlan.peersKey(for: settings)
        XCTAssertNotEqual(legacyKey, primaryKey)

        // 仅写入旧键：冷启动 init() 里的 totalToday() 必须能命中旧键回退
        defaults.set([today: 900.0], forKey: legacyKey)
        let plan = ReadingPlan(defaults: defaults)
        XCTAssertEqual(plan.todaySeconds, 900, accuracy: 0.01)

        // 写入新键后，刷新应优先读取新键而非旧键
        defaults.set([today: 1500.0], forKey: primaryKey)
        plan.refreshForToday()
        XCTAssertEqual(plan.todaySeconds, 1500, accuracy: 0.01)
    }
}
