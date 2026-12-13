import Foundation
import LibraryPicksCore
import XCTest

final class LibraryPicksCoreTests: XCTestCase {
    private func temporaryDefaults() throws -> UserDefaults {
        let name = "library-picks-test-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        return defaults
    }

    private func store(_ library: String, defaults: UserDefaults) -> LibraryPicksStore {
        LibraryPicksStore(libraryIdentifier: library, defaults: defaults) { label in
            TagColor.fromXMP(label) { $0 == "蓝色" ? .blue : nil }
        }
    }

    func testLibraryScopingAndPersistence() throws {
        let defaults = try temporaryDefaults()
        let first = store("library-one", defaults: defaults)
        let second = store("library-two", defaults: defaults)
        first.setPicked(true, ids: ["a"])
        first.setColor(.red, ids: ["a"])
        first.setLocalRating(4, ids: ["a"])
        XCTAssertFalse(second.isPicked("a"))
        XCTAssertNil(second.color(of: "a"))
        XCTAssertNil(second.localRating(of: "a"))

        let reopened = store("library-one", defaults: defaults)
        XCTAssertTrue(reopened.isPicked("a"))
        XCTAssertEqual(reopened.color(of: "a"), .red)
        XCTAssertEqual(reopened.localRating(of: "a"), 4)

        first.setColor(nil, ids: ["a"])
        first.setPicked(false, ids: ["a"])
        first.setLocalRating(nil, ids: ["a"])
        let cleared = store("library-one", defaults: defaults)
        XCTAssertFalse(cleared.isPicked("a"))
        XCTAssertNil(cleared.color(of: "a"))
        XCTAssertNil(cleared.localRating(of: "a"))
    }

    func testReadsLegacyDataAndWritesCanonicalLabels() throws {
        let defaults = try temporaryDefaults()
        defaults.set(["a", "a"], forKey: "library.picks.legacy.picked")
        defaults.set([" blue \na", "蓝色\nb", "Select\nc", "unknown\nd", "invalid"],
                     forKey: "library.picks.legacy.colors")
        defaults.set(["0\na", "9\nb", "-3\nc", "invalid\nd"], forKey: "library.picks.legacy.ratings")
        let legacy = store("legacy", defaults: defaults)
        let saved = legacy.state()
        XCTAssertTrue(saved.isPicked("a"))
        XCTAssertEqual(saved.color(of: "a"), .blue)
        XCTAssertEqual(saved.color(of: "b"), .blue)
        XCTAssertEqual(saved.color(of: "c"), .red)
        XCTAssertNil(saved.color(of: "d"))
        XCTAssertEqual(saved.rating(of: "a"), 0)
        XCTAssertEqual(saved.rating(of: "b"), 5)
        XCTAssertEqual(saved.rating(of: "c"), 0)
        XCTAssertNil(saved.rating(of: "d"))

        legacy.setColor(.yellow, ids: ["a"])
        XCTAssertTrue(defaults.stringArray(forKey: "library.picks.legacy.colors")?.contains("Yellow\na") == true)
        legacy.setLocalRating(9, ids: ["a"])
        XCTAssertTrue(defaults.stringArray(forKey: "library.picks.legacy.ratings")?.contains("5\na") == true)
    }

    func testRatingPrefersLocalIncludingZeroAndClampsValues() {
        XCTAssertEqual(LibraryRatingResolver.effective(local: 2, native: nil), 2)
        XCTAssertEqual(LibraryRatingResolver.effective(local: nil, native: 5), 5)
        XCTAssertNil(LibraryRatingResolver.effective(local: nil, native: nil))
        XCTAssertEqual(LibraryRatingResolver.effective(local: 0, native: 5), 0)
        XCTAssertEqual(LibraryRatingResolver.effective(local: -1, native: 5), 0)
        XCTAssertEqual(LibraryRatingResolver.effective(local: nil, native: 7), 5)
    }

    func testFilterCombinesPicksColorsAndEffectiveRatings() throws {
        let defaults = try temporaryDefaults()
        let picks = store("filter", defaults: defaults)
        picks.setPicked(true, ids: ["one", "two"])
        picks.setColor(.red, ids: ["one", "two", "three"])
        picks.setLocalRating(0, ids: ["two"])
        let state = picks.state()
        var filter = LibraryFilter()
        XCTAssertFalse(filter.isActive)
        XCTAssertTrue(filter.matches(id: "missing", state: state, nativeRating: nil))
        filter.picksOnly = true
        filter.color = .red
        filter.minRating = 3
        XCTAssertTrue(filter.isActive)
        XCTAssertTrue(filter.matches(id: "one", state: state, nativeRating: 3))
        XCTAssertFalse(filter.matches(id: "one", state: state, nativeRating: nil))
        XCTAssertFalse(filter.matches(id: "two", state: state, nativeRating: 5))
        XCTAssertFalse(filter.matches(id: "three", state: state, nativeRating: 5))
        filter.color = .blue
        XCTAssertFalse(filter.matches(id: "one", state: state, nativeRating: 5))
    }

    func testTagColorMapsStandardAndLocalizedLabels() {
        let decode: (String) -> TagColor? = { $0 == "蓝色" ? .blue : nil }
        XCTAssertEqual(TagColor.fromXMP(" Red ", localizedColor: decode), .red)
        XCTAssertEqual(TagColor.fromXMP("select", localizedColor: decode), .red)
        XCTAssertEqual(TagColor.fromXMP("second", localizedColor: decode), .yellow)
        XCTAssertEqual(TagColor.fromXMP("approved", localizedColor: decode), .green)
        XCTAssertEqual(TagColor.fromXMP("review", localizedColor: decode), .blue)
        XCTAssertEqual(TagColor.fromXMP("To Do", localizedColor: decode), .purple)
        XCTAssertEqual(TagColor.fromXMP("GREY", localizedColor: decode), .gray)
        XCTAssertEqual(TagColor.fromXMP("蓝色", localizedColor: decode), .blue)
        XCTAssertNil(TagColor.fromXMP("蓝色", localizedColor: { _ in nil }))
        XCTAssertNil(TagColor.fromXMP("  ", localizedColor: decode))
        XCTAssertEqual(TagColor.allCases.map(\.xmpLabel),
                       ["Red", "Orange", "Yellow", "Green", "Blue", "Purple", "Gray"])
    }

    func testChangedPickNotifiesWithReadableStateAndNoOpDoesNotNotify() throws {
        let defaults = try temporaryDefaults()
        let picks = store("observer", defaults: defaults)
        let changed = expectation(description: "one notification for the stored pick")
        changed.assertForOverFulfill = true
        let observer = NotificationCenter.default.addObserver(forName: LibraryPicksStore.didChangeNotification,
                                                              object: nil, queue: nil) { notification in
            guard let updated = notification.object as? LibraryPicksStore, updated === picks else { return }
            XCTAssertTrue(updated.isPicked("a"))
            changed.fulfill()
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        picks.setPicked(true, ids: ["a"])
        picks.setPicked(true, ids: ["a"])
        wait(for: [changed], timeout: 1)
    }
}
