import XCTest
@testable import CleanupCore

final class CleanupBurstTests: XCTestCase {
    func testBoundedReplayPreservesVisualHitsAndBurstTieOrder() {
        let full = CleanupBurst(), bounded = CleanupBurst()
        let hits = ["8", "1", "3", "0", "19", "2", "6", "98"]
        for i in 0..<160 {
            let date = i.isMultiple(of: 19) ? nil : Date(timeIntervalSince1970: Double((i * 17) % 45))
            let baseline = full.insert(id: String(i), capturedAt: date, visualCandidates: hits, isSimilar: { _ in true })
            let actual = bounded.insert(id: String(i), capturedAt: date, visualCandidates: hits, nearbyLimit: 32, isSimilar: { _ in true })
            let eligible = Set(baseline.suffix(32)).union(hits)
            XCTAssertEqual(actual.filter(eligible.contains), baseline.filter(eligible.contains))
            XCTAssertEqual(Array(actual.suffix(32)), Array(baseline.suffix(32)))
            XCTAssertLessThanOrEqual(actual.count, 32 + hits.count)
        }
    }

    func testBoundedReplaySkipsDuplicatesBeforeFillingTheWindow() {
        let full = CleanupBurst(), bounded = CleanupBurst()
        let date = Date(timeIntervalSince1970: 100)
        for i in 0..<40 {
            _ = full.insert(id: String(i), capturedAt: date, isSimilar: { _ in true })
            _ = bounded.insert(id: String(i), capturedAt: date, nearbyLimit: 32,
                               isDuplicate: { $0 == "39" }, isSimilar: { _ in true })
        }
        let actual = bounded.insert(id: "new", capturedAt: date, nearbyLimit: 32,
                                    isDuplicate: { $0 == "39" }, isSimilar: { _ in true })
        XCTAssertEqual(actual, (7..<39).map(String.init))
        XCTAssertEqual(actual.count, 32)
        XCTAssertFalse(actual.contains("39"))
        XCTAssertEqual(actual.first, "7")
    }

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
