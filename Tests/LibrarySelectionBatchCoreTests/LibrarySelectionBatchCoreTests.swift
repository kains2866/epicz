import Foundation
import LibrarySelectionBatchCore
import XCTest

final class LibrarySelectionBatchCoreTests: XCTestCase {
    @MainActor
    func testSynchronousReplyDoesNotInstallCancellationHandler() async throws {
        let requests = LibraryBatchRequests(isCancelled: { false })
        let name: String = try await requests.request { reply in
            reply(.success("Camera.jpg"))
            return { XCTFail("A completed request must not be cancelled") }
        }
        requests.cancelPending()
        XCTAssertEqual(name, "Camera.jpg")
    }

    @MainActor
    func testProviderFailureIsPropagated() async {
        let requests = LibraryBatchRequests(isCancelled: { false })
        do {
            let _: String = try await requests.request { reply in
                reply(.failure(CocoaError(.fileReadUnknown)))
                return {}
            }
            XCTFail("Expected the provider's error")
        } catch let error as CocoaError {
            XCTAssertEqual(error.code, .fileReadUnknown)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    @MainActor
    func testCancelledBatchDoesNotStartProvider() async {
        let requests = LibraryBatchRequests(isCancelled: { true })
        do {
            let _: String = try await requests.request { reply in
                XCTFail("A cancelled batch must not start a new request")
                reply(.success("Camera.jpg"))
                return {}
            }
            XCTFail("Expected cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
    }

    @MainActor
    func testCancellationResumesWithoutReplyAndCleansLateStage() async throws {
        let directory = try fixtureDirectory()
        let late = try stage("late", in: directory)
        let started = expectation(description: "Provider started")
        let finished = expectation(description: "Request finished without a reply")
        let requests = LibraryBatchRequests(isCancelled: { false })
        var reply: ((Result<URL, Error>) -> Void)?
        var cancellations = 0
        Task { @MainActor in
            defer { finished.fulfill() }
            do {
                let _: URL = try await requests.request({ completion in
                    reply = completion
                    started.fulfill()
                    return { cancellations += 1 }
                }, discard: LibraryBatchHandoff.discardStagedFile)
                XCTFail("Expected cancellation")
            } catch {
                XCTAssertTrue(error is CancellationError)
            }
        }
        await fulfillment(of: [started], timeout: 2)
        requests.cancelPending()
        requests.cancelPending()
        await fulfillment(of: [finished], timeout: 2)
        XCTAssertEqual(cancellations, 1)
        let complete = try XCTUnwrap(reply)
        complete(.failure(CocoaError(.fileReadUnknown)))
        complete(.success(late))
        XCTAssertFalse(FileManager.default.fileExists(atPath: late.deletingLastPathComponent().path))
    }

    @MainActor
    func testAdditionalSuccessCleansSeparateStageAndPreservesAcceptedFile() async throws {
        let directory = try fixtureDirectory()
        let accepted = try stage("first", in: directory)
        let duplicate = try stage("second", in: directory)
        let started = expectation(description: "Provider started")
        let finished = expectation(description: "Request accepted a reply")
        let requests = LibraryBatchRequests(isCancelled: { false })
        var reply: ((Result<URL, Error>) -> Void)?
        Task { @MainActor in
            defer { finished.fulfill() }
            do {
                let file = try await requests.request({ completion in
                    reply = completion
                    started.fulfill()
                    return { XCTFail("A completed request must not be cancelled") }
                }, discard: LibraryBatchHandoff.discardStagedFile)
                XCTAssertEqual(file, accepted)
            } catch {
                XCTFail("Unexpected error: \(error)")
            }
        }
        await fulfillment(of: [started], timeout: 2)
        let complete = try XCTUnwrap(reply)
        complete(.success(accepted))
        complete(.success(accepted))
        complete(.success(duplicate))
        await fulfillment(of: [finished], timeout: 2)
        requests.cancelPending()
        XCTAssertTrue(FileManager.default.fileExists(atPath: accepted.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: duplicate.deletingLastPathComponent().path))
    }

    func testHandoffKeepsValidNamesAndFilesInOrderAndRemovesRejectedFiles() throws {
        let directory = try fixtureDirectory()
        let first = try stage("first", in: directory)
        let stale = try stage("stale", in: directory)
        let last = try stage("last", in: directory)
        let result = LibraryBatchHandoff.revalidate(
            files: [(3, first), (2, stale), (1, last)],
            names: [(4, "four.jpg"), (2, "two.jpg"), (0, "zero.jpg")],
            isCancelled: { false }
        ) { item in
            if item == 2 { throw CocoaError(.fileNoSuchFile) }
        }
        XCTAssertEqual(result.files.map(\.1), [first, last])
        XCTAssertEqual(result.names.map(\.1), ["four.jpg", "zero.jpg"])
        XCTAssertEqual(result.removed, 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stale.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: last.path))
    }

    func testHandoffCancellationSkipsLaterValidationsAndCleansRemainingFiles() throws {
        let directory = try fixtureDirectory()
        let first = try stage("first", in: directory)
        let remaining = try stage("remaining", in: directory)
        var validated = [Int]()
        let result = LibraryBatchHandoff.revalidate(
            files: [(1, first), (2, remaining)], names: [(3, "three.jpg")],
            isCancelled: { !validated.isEmpty }
        ) { validated.append($0) }
        XCTAssertEqual(validated, [1])
        XCTAssertEqual(result.files.map(\.1), [first])
        XCTAssertTrue(result.names.isEmpty)
        XCTAssertEqual(result.removed, 2)
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: remaining.path))
    }

    private func fixtureDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("epicz-selection-batch-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        return directory
    }

    private func stage(_ name: String, in root: URL) throws -> URL {
        let directory = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let file = directory.appendingPathComponent("Camera.jpg")
        try Data(name.utf8).write(to: file)
        return file
    }
}
