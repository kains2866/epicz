import XCTest
import CleanupCore

final class CleanupBatchTests: XCTestCase {
    func testPhotosOnlyAndBackfillAcrossBatches() {
        for count in [0, 1, 1999, 2000, 2001, 4000, 4501, 10001] {
            var scan = CleanupScanSession()
            var reads: [String] = [], ends: [Int] = []
            for i in 0..<count {
                if i % 10 == 0 { scan.skipVideo() }
                let id = String(i)
                let key = [0, 2000, count - 1].contains(i) ? "shared" : id
                for pending in scan.append(id: id, candidate: key) {
                    reads.append(pending)
                    scan.verify(id: pending, digest: "same")
                }
                if scan.batchComplete || i == count - 1 { ends.append(scan.checked) }
            }
            XCTAssertEqual(scan.checked, count)
            XCTAssertEqual(scan.skippedVideos, (count + 9) / 10)
            XCTAssertEqual(ends, stride(from: 0, to: count, by: 2000).map { min($0 + 2000, count) })
            if count == 4501 {
                XCTAssertEqual(reads, ["0", "2000", "4500"])
                XCTAssertEqual(scan.duplicates["same"], reads)
            }
        }
    }

    func testFailedBackfillDoesNotCountAsExactAndFullModeReadsSingletons() {
        var scan = CleanupScanSession()
        XCTAssertTrue(scan.append(id: "a", candidate: "x").isEmpty)
        XCTAssertEqual(scan.append(id: "b", candidate: "x"), ["a", "b"])
        scan.verify(id: "a", digest: nil)
        scan.verify(id: "b", digest: "ok")
        XCTAssertTrue(scan.duplicates.isEmpty)
        XCTAssertEqual(scan.verified, 1)
        XCTAssertEqual(scan.unavailable, 1)
        XCTAssertEqual(scan.append(id: "c", candidate: "x"), ["c"])
        XCTAssertTrue(scan.append(id: "c", candidate: "y").isEmpty)
        var full = CleanupScanSession(fullVerification: true)
        XCTAssertEqual(full.append(id: "first", candidate: nil), ["first"])
    }
}
