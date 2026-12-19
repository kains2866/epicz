import XCTest
@testable import Flipic

final class LibraryMembershipReceiptTests: XCTestCase {
    func testPartialMembershipAndReverseUseActualCountAndTarget() throws {
        let album = LibraryAlbum(id: "A", title: "Fixture", ordinal: 3)
        let items = ["a", "b", "c"].map { LibraryImageItem(id: $0, pixelSize: .init(width: 20, height: 30), modificationDate: nil) }
        let intent = LibraryMembershipIntent(action: .add, target: album, sourceAlbumID: nil, selection: items)
        let state = LibraryMembershipState(targetPath: album.title, capabilities: [.add], assets: items,
                                           targetMembers: ["a"], sourceContainsSelection: true)
        let add = try LibraryMembershipPlan(intent: intent, state: state)
        let removeState = LibraryMembershipState(targetPath: album.title, capabilities: [.remove], assets: add.delta,
                                                 targetMembers: ["a", "b", "c"], sourceContainsSelection: true)
        let remove = try LibraryMembershipPlan(intent: add.reversal, state: removeState)
        let messages = [add, remove].map(LibraryMembershipText.receipt(for:))
        XCTAssertTrue(messages.allSatisfy { $0.contains(album.displayTitle) && $0.contains("2") })
        XCTAssertNotEqual(messages.first, messages.last)
    }
}
