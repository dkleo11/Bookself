import XCTest
@testable import Bookself

/// 侧车合并的「收敛性」契约。
///
/// 记录存在服务器上、两台设备各自 merge 后回写。只要同一个输入用不同的参数顺序
/// 能得到不同结果，两台设备就会各自认为自己是对的，于是**永远互相覆盖**：
/// 在 A 上改高亮颜色、在 B 上标同一条笔记，看到的结果全凭谁后同步。
/// 这些用例锁住「合并结果与参数顺序无关」和「重复合并不再变化」。
final class MergeConvergenceTests: XCTestCase {

    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    private func record(
        highlightNote: String? = nil,
        color: String = "#FFD54A",
        notes: [BookNote] = [],
        bookmarks: [BookBookmark] = [],
        progress: Double = 0.3
    ) -> BookRecord {
        let highlightID = UUID(uuidString: "11111111-1111-1111-1111-111111111111")!
        return BookRecord(
            bookKey: "abc",
            relativePath: "/书.epub",
            title: "书",
            progress: progress,
            locator: nil,
            page: nil,
            bookmarks: bookmarks,
            notes: notes,
            highlights: [
                BookHighlight(
                    id: highlightID,
                    locator: "ep:chap1:10:12:片段",
                    text: "片段",
                    colorHex: color,
                    note: highlightNote,
                    createdAt: t0
                )
            ],
            updatedAt: t0,
            deviceName: "device"
        )
    }

    // MARK: - 同一条高亮，两端改不同字段，时间戳相同（真实场景：颜色 vs 笔记）

    func testHighlightEditsConvergeRegardlessOfOrder() {
        let a = record(highlightNote: nil, color: "#FFD54A")
        let b = record(highlightNote: "这里是关键", color: "#FFD54A")

        let ab = SidecarStore.merged(local: a, remote: b)
        let ba = SidecarStore.merged(local: b, remote: a)

        XCTAssertEqual(ab.highlights, ba.highlights,
                       "同一条高亮的两份编辑必须合并成同一结果，否则两台设备会无限互相覆盖")
    }

    func testHighlightColorEditsConverge() {
        let a = record(highlightNote: "甲", color: "#FFD54A")
        let b = record(highlightNote: "甲", color: "#4FC3F7")

        let ab = SidecarStore.merged(local: a, remote: b)
        let ba = SidecarStore.merged(local: b, remote: a)
        XCTAssertEqual(ab.highlights, ba.highlights, "只改颜色的同一条高亮也必须收敛")
    }

    // MARK: - 笔记文本在 updatedAt 相同时（同一秒内两端各写一次）

    func testNoteEditsWithEqualTimestampConverge() {
        let id = UUID(uuidString: "22222222-2222-2222-2222-222222222222")!
        let a = record(notes: [BookNote(id: id, locator: "ep:c:1:2:x", text: "A 端写的", updatedAt: t0)])
        let b = record(notes: [BookNote(id: id, locator: "ep:c:1:2:x", text: "B 端写的", updatedAt: t0)])

        let ab = SidecarStore.merged(local: a, remote: b)
        let ba = SidecarStore.merged(local: b, remote: a)
        XCTAssertEqual(ab.notes, ba.notes, "updatedAt 相同的两份笔记必须收敛，不能各留各的")
    }

    func testBookmarkLabelEditsConverge() {
        let id = UUID(uuidString: "33333333-3333-3333-3333-333333333333")!
        let a = record(bookmarks: [BookBookmark(id: id, locator: "page:3", page: 3, label: "甲", createdAt: t0)])
        let b = record(bookmarks: [BookBookmark(id: id, locator: "page:3", page: 3, label: "乙", createdAt: t0)])

        let ab = SidecarStore.merged(local: a, remote: b)
        let ba = SidecarStore.merged(local: b, remote: a)
        XCTAssertEqual(ab.bookmarks, ba.bookmarks)
    }

    // MARK: - 幂等 / 结合性

    func testMergeIsIdempotent() {
        let a = record(highlightNote: "甲", color: "#4FC3F7")
        XCTAssertEqual(SidecarStore.merged(local: a, remote: a).highlights, a.highlights)
        XCTAssertEqual(SidecarStore.merged(local: a, remote: a).notes, a.notes)
    }

    func testMergeIsAssociativeAcrossThreeDevices() {
        let id = UUID(uuidString: "44444444-4444-4444-4444-444444444444")!
        let a = record(highlightNote: "甲", color: "#FFD54A",
                       notes: [BookNote(id: id, locator: "ep:c:1:2:x", text: "A", updatedAt: t0)])
        let b = record(highlightNote: nil, color: "#4FC3F7",
                       notes: [BookNote(id: id, locator: "ep:c:1:2:x", text: "B", updatedAt: t0)])
        let c = record(highlightNote: "丙", color: "#FFD54A",
                       notes: [BookNote(id: id, locator: "ep:c:1:2:x", text: "C", updatedAt: t0)])

        let ab = SidecarStore.merged(local: a, remote: b)
        let abThenC = SidecarStore.merged(local: ab, remote: c)

        let bc = SidecarStore.merged(local: b, remote: c)
        let bcThenA = SidecarStore.merged(local: a, remote: bc)

        XCTAssertEqual(abThenC.highlights, bcThenA.highlights,
                       "三台设备应按同一顺序收敛到同一高亮")
        XCTAssertEqual(abThenC.notes, bcThenA.notes,
                       "三台设备应按同一顺序收敛到同一笔记")
    }

    // MARK: - 墓碑与并集

    func testTombstoneWinsAmongConcurrentDeletes() {
        let a = record()
        var b = record()
        var tomb = b.allDeletions
        tomb.append(RecordDeletion(id: a.highlights[0].id, kind: .highlight, deletedAt: t0.addingTimeInterval(10)))
        b.deletions = tomb

        XCTAssertTrue(SidecarStore.merged(local: a, remote: b).highlights.isEmpty)
        XCTAssertTrue(SidecarStore.merged(local: b, remote: a).highlights.isEmpty)
    }

    func testOlderTombstoneDoesNotDeleteNewerRecreation() {
        var a = record()
        let recreated = BookHighlight(
            id: a.highlights[0].id,
            locator: "ep:chap1:10:12:片段",
            text: "片段",
            colorHex: "",
            createdAt: t0.addingTimeInterval(60)
        )
        a.highlights = [recreated]
        var b = record(highlightNote: nil)
        b.highlights = []
        b.deletions = [RecordDeletion(id: recreated.id, kind: .highlight, deletedAt: t0.addingTimeInterval(10))]

        let merged = SidecarStore.merged(local: a, remote: b)
        XCTAssertEqual(merged.highlights.count, 1, "晚于墓碑重建的同 id 条目不能被旧墓碑删掉")
        XCTAssertEqual(merged.highlights[0].createdAt, recreated.createdAt)
    }

    // MARK: - bookKey 路径归一（同一本书不能出现两套记录）

    func testBookKeyIgnoresLeadingSlashAndBackslash() {
        let canonical = SidecarStore.bookKey(forRelativePath: "/Books/小说/书.epub")
        XCTAssertEqual(canonical, SidecarStore.bookKey(forRelativePath: "Books/小说/书.epub"))
        XCTAssertEqual(canonical, SidecarStore.bookKey(forRelativePath: "\\Books\\小说\\书.epub"))
        XCTAssertEqual(canonical, SidecarStore.bookKey(forRelativePath: "/Books//小说/./书.epub"))
        XCTAssertEqual(canonical, SidecarStore.bookKey(forRelativePath: "  /Books/小说/书.epub  "))
    }
}
