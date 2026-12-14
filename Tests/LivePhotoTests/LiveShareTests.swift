import XCTest
import AppKit
import Photos
@testable import Flipic

final class LiveShareTests: XCTestCase {
    func testReadOnlyObjectCannotBeSentAsNativeLivePhoto() {
        XCTAssertNil(LivePair.nativePayload(NSObject()))
    }

    func testChooseCompleteCurrentPairOnly() throws {
        XCTAssertEqual(try LivePair.indices([.pairedVideo, .photo, .audio]), [1, 0])
        XCTAssertEqual(try LivePair.indices([.photo, .pairedVideo, .fullSizePairedVideo, .fullSizePhoto]), [3, 2])
        XCTAssertThrowsError(try LivePair.indices([.photo, .pairedVideo, .fullSizePhoto]))
        XCTAssertThrowsError(try LivePair.indices([.photo, .pairedVideo, .pairedVideo]))
        XCTAssertThrowsError(try LivePair.indices([.photo, .adjustmentBasePairedVideo]))
    }

    func testStagingLifetimeAndInvalidPair() async throws {
        var owner: LiveShareDirectory? = try LiveShareDirectory()
        let root = try XCTUnwrap(owner?.directory)
        let urls = ["Photo.jpg", "Photo.mov"].map { root.appendingPathComponent($0) }
        for url in urls { try Data([1, 2, 3]).write(to: url) }
        var files: LibraryShareFiles? = LibraryShareFiles(urls: urls, owner: try XCTUnwrap(owner))
        owner = nil
        XCTAssertTrue(try XCTUnwrap(files).urls.allSatisfy { FileManager.default.isReadableFile(atPath: $0.path) })
        do { try await LivePair.verify(urls[0], urls[1]); XCTFail("Accepted unrelated files") } catch {}
        files = nil
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
    }

    #if DEBUG
    @MainActor func testCancellationIsTerminal() async throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: .titled, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let source = FakeLibrary()
        var count = 0
        let session = LiveShare(anchor: try XCTUnwrap(window.contentView), current: { true }, finish: { count += 1 })
        session.start(item: FakeAssets(count: 1, liveIDs: ["0"]).item(at: 0), provider: source, source: source)
        let request = try XCTUnwrap(source.liveRequests.first)
        XCTAssertFalse(request.network)
        session.cancel()
        request.finish(.cloud)
        await Task.yield()
        session.cancel()
        XCTAssertTrue(source.cancelled.contains(request.token))
        XCTAssertEqual(source.liveRequests.count, 1)
        XCTAssertEqual(count, 1)
    }
    #endif
}
