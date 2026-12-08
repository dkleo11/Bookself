import XCTest
@testable import Bookself

final class ShelfCollectionTests: XCTestCase {
    func testRemoteMembershipSurvivesMovingLibraryFolder() {
        XCTAssertEqual(ShelfCollection.bookKey(bookID: "unused", remotePath: "/Old/Novel.epub", folder: "/Old"), ShelfCollection.bookKey(bookID: "unused", remotePath: "/New/Novel.epub", folder: "/New"))
        XCTAssertNil(ShelfCollection.bookKey(bookID: "unused", remotePath: "/Old-B/Novel.epub", folder: "/Old"))
        XCTAssertEqual(ShelfCollection.bookKey(bookID: "book-1", remotePath: nil, folder: nil), "book-1")
    }
}
