import CleanupCore
import XCTest

final class CleanupScaleTests: XCTestCase {
    func testReplayAcrossCheckpointsAndChangedMembership() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let index = CleanupIndex(root: root.appendingPathComponent("index"), retention: .forever)
        let count = ProcessInfo.processInfo.environment["EPICZ_CLEANUP_SCALE"] == "1" ? 50_000 : 10_001
        let payload = Data(repeating: 37, count: 2048)
        for pass in 0..<3 {
            let start = Date()
            var scan = CleanupScanSession(), ends = [Int](), hits = 0
            var batch = [CleanupIndex.Entry]()
            var ticket = await index.begin(namespace: "fixture")
            for offset in 0..<count {
                let id = String(pass == 2 && offset == 20 ? count : offset)
                let version = pass == 2 && offset == 100 ? "changed" : "v1"
                if let bytes = try await index.load(id: id, version: version, ticket: ticket) {
                    XCTAssertEqual(bytes, payload)
                    hits += 1
                }
                batch.append(.init(id: id, version: version, data: payload))
                let bucket = offset == count - 1 ? "0" : id
                for pending in scan.append(id: id, candidate: bucket) { scan.verify(id: pending, digest: "verified") }
                if scan.batchComplete || scan.checked == count {
                    ends.append(scan.checked)
                    try await index.commit(batch, scope: "all", checkpoint: scan.checked, ticket: ticket)
                    batch.removeAll(keepingCapacity: true)
                    if scan.checked == 4_000 {
                        await index.end(ticket)
                        ticket = await index.begin(namespace: "fixture")
                        let checkpoint = try await index.checkpoint(scope: "all", ticket: ticket)
                        XCTAssertEqual(checkpoint, scan.checked)
                    }
                }
            }
            await index.end(ticket)
            XCTAssertEqual(hits, [0, count, count - 2][pass])
            XCTAssertEqual(scan.duplicates["verified"], ["0", String(count - 1)])
            XCTAssertEqual(ends, stride(from: 0, to: count, by: 2000).map { min(count, $0 + 2000) })
            let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.fileSizeKey])?.allObjects as? [URL] ?? []
            let bytes = files.reduce(0) { $0 + ((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
            var usage = rusage()
            getrusage(RUSAGE_SELF, &usage)
            print("Cleanup scale pass=\(pass) count=\(count) hits=\(hits) seconds=\(Date().timeIntervalSince(start)) disk=\(bytes) peak=\(usage.ru_maxrss)")
        }
    }
}
