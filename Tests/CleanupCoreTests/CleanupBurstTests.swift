import XCTest
@testable import CleanupCore

final class CleanupBurstTests: XCTestCase {
    func testUnorderedWindowAndFallback() {
        let index = CleanupBurst()
        func add(_ id: String, _ second: Double?, _ candidates: [String] = []) -> Set<String> {
            let date = second.map { Date(timeIntervalSince1970: $0) }
            return Set(index.insert(id: id, capturedAt: date, visualCandidates: candidates,
                isDuplicate: { $0 == "copy" }, isSimilar: { $0 != "portrait" }))
        }
        XCTAssertEqual(add("landscape", 121), [])
        _ = add("portrait", 100)
        _ = add("copy", 110)
        _ = add("other batch", 91)
        XCTAssertEqual(add("landscape2", 100), ["landscape", "other batch"])
        XCTAssertEqual(add("far", 153, ["landscape"]), [])
        XCTAssertEqual(add("unknown", nil, ["landscape", "copy", "absent"]), ["landscape"])
        XCTAssertEqual(add("another", 500, ["unknown", "far"]), ["unknown"])
    }

    func testUserChoicesAndInjectedEyes() {
        let frames: [CleanupBurst.Frame] = [
            .init(id: "a", sharpness: 99, favorite: true), .init(id: "b", sharpness: 8),
            .init(id: "c", sharpness: 4, locked: true), .init(id: "d", kept: true)
        ]
        let choices = CleanupBurst.recommend(frames)
        XCTAssertEqual(choices.map(\.id), ["c", "d"])
        XCTAssertEqual(choices.map(\.reason), [.locked, .kept])
        let pair = Array(frames.prefix(2))
        let result = CleanupBurst.recommend(pair) { ids in
            XCTAssertEqual(ids, ["a", "b"])
            return ["a": true, "b": false]
        }
        XCTAssertEqual(result.first?.id, "b")
        XCTAssertEqual(result.first?.reason, .eyesOpen)
        XCTAssertEqual(CleanupBurst.recommend(pair).first?.reason, .favorite)
        XCTAssertTrue(CleanupBurst.recommend([]).isEmpty)
    }

    func testQualityReasons() {
        let base = CleanupBurst.Frame(id: "a")
        for (better,reason): (CleanupBurst.Frame, CleanupBurst.Reason) in [
            (.init(id: "b", rating: 4), .rating), (.init(id: "b", sharpness: 5), .sharpness),
            (.init(id: "b", exposure: 1), .exposure), (.init(id: "b", effectivePixels: 20_000), .resolution)
        ] {
            let result = CleanupBurst.recommend([base,better])
            XCTAssertEqual(result.first?.id, "b")
            XCTAssertEqual(result.first?.reason, reason)
        }
    }
}
