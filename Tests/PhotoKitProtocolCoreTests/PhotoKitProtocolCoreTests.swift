import CryptoKit
import Foundation
import PhotoKitProtocolCore
import XCTest

final class PhotoKitProtocolCoreTests: XCTestCase {
    func testEmptyResourceGroupHasNoIdentity() {
        XCTAssertNil(LibraryResourceIdentity([]))
    }

    func testResourceOrderDoesNotChangeIdentityOrDictionaryLookup() throws {
        let resources = [fingerprint(1, "public.jpeg", "still"), fingerprint(9, "com.apple.quicktime-movie", "motion")]
        let original = try XCTUnwrap(LibraryResourceIdentity(resources))
        let reversed = try XCTUnwrap(LibraryResourceIdentity(resources.reversed()))

        XCTAssertEqual(original, reversed)
        XCTAssertEqual([original: "asset"][reversed], "asset")
    }

    func testIdentityCountsRepeatedResources() {
        let photo = fingerprint(1, "public.jpeg", "still")
        XCTAssertNotEqual(LibraryResourceIdentity([photo]), LibraryResourceIdentity([photo, photo]))
    }

    func testTypeFormatAndBytesEachAffectIdentity() throws {
        let photo = fingerprint(1, "public.jpeg", "still")
        let motion = fingerprint(9, "com.apple.quicktime-movie", "motion")
        let original = try XCTUnwrap(LibraryResourceIdentity([photo, motion]))

        XCTAssertNotEqual(original, LibraryResourceIdentity([photo]))
        XCTAssertNotEqual(original, LibraryResourceIdentity([photo, fingerprint(2, "com.apple.quicktime-movie", "motion")]))
        XCTAssertNotEqual(original, LibraryResourceIdentity([photo, fingerprint(9, "public.mpeg-4", "motion")]))
        XCTAssertNotEqual(original, LibraryResourceIdentity([photo, fingerprint(9, "com.apple.quicktime-movie", "other motion")]))
    }

    func testReadHashesAllChunksInOrder() async {
        let digest = await LibraryResourceDigest().read { receive, finish in
            receive(Data("first".utf8))
            receive(Data())
            receive(Data("second".utf8))
            finish(nil)
            return { XCTFail("A completed read should not cancel its request") }
        }
        XCTAssertEqual(digest, SHA256.hash(data: Data("firstsecond".utf8)))
    }

    func testReadRejectsAStreamWithNoBytes() async {
        let digest = await LibraryResourceDigest().read { receive, finish in
            receive(Data())
            finish(nil)
            return {}
        }
        XCTAssertNil(digest)
    }

    func testReadDiscardsBytesWhenTheStreamFails() async {
        let digest = await LibraryResourceDigest().read { receive, finish in
            receive(Data("partial".utf8))
            finish(CocoaError(.fileReadUnknown))
            return {}
        }
        XCTAssertNil(digest)
    }

    func testCancellationSettlesAnUnfinishedRead() async {
        let started = expectation(description: "request starts")
        let cancelled = expectation(description: "request is cancelled")
        let finished = expectation(description: "read returns no digest")
        let task = Task {
            let digest = await LibraryResourceDigest().read { receive, _ in
                receive(Data("partial".utf8))
                started.fulfill()
                return { cancelled.fulfill() }
            }
            XCTAssertNil(digest)
            finished.fulfill()
        }

        await fulfillment(of: [started], timeout: 5)
        task.cancel()
        await fulfillment(of: [cancelled, finished], timeout: 5)
    }

    func testAlreadyCancelledTaskDoesNotStartARead() async {
        let digest = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await LibraryResourceDigest().read { _, finish in
                XCTFail("A cancelled task should not start a resource request")
                finish(nil)
                return {}
            }
        }.value
        XCTAssertNil(digest)
    }

    private func fingerprint(_ type: Int, _ format: String, _ contents: String) -> LibraryResourceFingerprint {
        LibraryResourceFingerprint(type: type, format: format, digest: SHA256.hash(data: Data(contents.utf8)))
    }
}
