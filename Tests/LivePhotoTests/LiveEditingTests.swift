import XCTest
import PhotosUI
@testable import Flipic

private final class Asset: PHAsset, @unchecked Sendable {
    var fixtureHidden = false
    var writable = true
    var adjusted = true
    var revision = Date(timeIntervalSince1970: 42)
    var requests = [Bool]()
    var cancelled = [PHContentEditingInputRequestID]()
    var callback: ((PHContentEditingInput?, [AnyHashable: Any]) -> Void)?
    override var localIdentifier: String { "0" }
    override var pixelWidth: Int { 64 }
    override var pixelHeight: Int { 48 }
    override var mediaType: PHAssetMediaType { .image }
    override var mediaSubtypes: PHAssetMediaSubtype { .photoLive }
    override var playbackStyle: PHAsset.PlaybackStyle { .livePhoto }
    override var modificationDate: Date? { revision }
    override var isHidden: Bool { fixtureHidden }
    override var hasAdjustments: Bool { adjusted }
    override func canPerform(_ editOperation: PHAssetEditOperation) -> Bool { writable && editOperation == .content }
    override func requestContentEditingInput(with options: PHContentEditingInputRequestOptions?,
        completionHandler: @escaping (PHContentEditingInput?, [AnyHashable: Any]) -> Void) -> PHContentEditingInputRequestID {
        requests.append(options?.isNetworkAccessAllowed == true)
        callback = completionHandler
        return PHContentEditingInputRequestID(requests.count)
    }
    override func cancelContentEditingInputRequest(_ requestID: PHContentEditingInputRequestID) { cancelled.append(requestID) }
}

private final class Access: LiveEditingAccess, @unchecked Sendable {
    let asset = Asset()
    var status = PHAuthorizationStatus.limited
    var member = true
    var types: [PHAssetResourceType] = [.photo, .pairedVideo, .fullSizePhoto, .fullSizePairedVideo]
    var reverts = 0
    var beforeTransaction: (() -> Void)?
    var target: LiveEditTarget {
        let item = LibraryImageItem(id: asset.localIdentifier, pixelSize: CGSize(width: 64, height: 48),
                                    modificationDate: asset.revision, isLivePhoto: true, hasAdjustments: asset.adjusted)
        return LiveEditTarget(access: self, item: item, albumID: "fixture-album")
    }
    func fetch(_ id: String) -> PHAsset? { id == asset.localIdentifier ? asset : nil }
    func contains(_ asset: PHAsset, inAlbum id: String) -> Bool { member && id == "fixture-album" }
    func hasPairedVideo(_ asset: PHAsset) -> Bool { types.contains(.pairedVideo) }
    func liveResources(_ asset: PHAsset) -> [PHAssetResourceType] { types }
    func makeOutput(for input: PHContentEditingInput) -> PHContentEditingOutput { fatalError("Unexpected PhotoKit output") }
    func commit(_ output: PHContentEditingOutput, asset: @escaping () throws -> PHAsset) throws { XCTFail("Unexpected PhotoKit commit") }
    func revert(asset: @escaping () throws -> PHAsset) throws {
        beforeTransaction?()
        _ = try asset()
        reverts += 1
    }
}

@MainActor private final class Renderer: LiveRendering {
    var previews = [(Result<Playback, Error>) -> Void]()
    var saves = [(Result<Change, Error>) -> Void]()
    var rendered: LiveExposure?
    var cancelled = 0
    func preview(_ exposure: LiveExposure, size: CGSize, done: @escaping (Result<Playback, Error>) -> Void) { previews.append(done) }
    func render(_ exposure: LiveExposure, done: @escaping (Result<Change, Error>) -> Void) { rendered = exposure; saves.append(done) }
    func cancel() { cancelled += 1 }
}

final class LiveEditingTests: XCTestCase {
    #if DEBUG
    @MainActor func testViewerKeepsDraftOnDisappearanceAndResumesOnlyFirstSourceChange() async throws {
        _ = NSApplication.shared
        let access = Access(), source = FakeLibrary(), renderer = Renderer()
        access.asset.adjusted = false
        source.liveEditingAccess = access
        let viewer = SystemPhotoLibraryViewController(source: source, preferences: UserDefaults(suiteName: UUID().uuidString)!)
        let host = ViewerWindowController()
        let window = try XCTUnwrap(host.window)
        host.contentViewController = viewer
        window.alphaValue = 0
        host.showWindow(nil)
        defer { viewer.stop(); host.close() }
        source.loads.last?.finish([], FakeAssets(count: 1, size: access.target.item.pixelSize, modificationDate: access.asset.revision, liveIDs: ["0"]))
        viewer.beginEdit()
        let sheet = try XCTUnwrap(viewer.liveEditor)
        sheet.draft.attach(renderer)
        sheet.draft.preview(0.7)
        viewer.viewWillDisappear()
        viewer.viewDidAppear()
        XCTAssertTrue(viewer.protectsEditDraft)
        XCTAssertEqual(sheet.draft.exposure.ev, 0.7)
        let review = try XCTUnwrap(AppDelegate.updateBlocker(in: NSApp)?.resolve)
        review { XCTFail("Choosing Stay must not resume the update") }
        XCTAssertFalse(viewer.allowWindowClose())
        let panel = try XCTUnwrap(window.attachedSheet)
        let decision = try XCTUnwrap(panel.attachedSheet)
        panel.endSheet(decision, returnCode: .alertThirdButtonReturn)
        for _ in 0..<100 where panel.attachedSheet != nil { try await Task.sleep(nanoseconds: 20_000_000) }
        await Task.yield()
        XCTAssertTrue(viewer.protectsEditDraft)
        renderer.previews.last?(.success { _ in })
        let next = FakeLibrary()
        host.openSystemLibrary(using: next)
        viewer.requestQuit { XCTFail("a second action cannot supersede the source change") }
        viewer.onClose = { XCTFail("close superseded source change") }
        viewer.closePhotosOrWindow(nil)
        panel.endSheet(try XCTUnwrap(panel.attachedSheet), returnCode: .alertSecondButtonReturn)
        for _ in 0..<150 where next.authorizations == 0 { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(next.authorizations, 1)
        XCTAssertFalse(viewer.protectsEditDraft)
        XCTAssertNil(AppDelegate.updateBlocker(in: NSApp))
        XCTAssertTrue(renderer.saves.isEmpty)
    }
    #endif

    @MainActor func testLeaveDecisionAfterFailedRevertAndRepeatedRequests() async throws {
        _ = NSApplication.shared
        let host = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: .titled, backing: .buffered, defer: true)
        host.isReleasedWhenClosed = false
        host.alphaValue = 0
        host.orderFront(nil)
        defer { host.close() }
        let access = Access(), renderer = Renderer(), sheet = LiveEditSheet(target: access.target, current: { true })
        var finishes = [Bool]()
        sheet.present(in: host) { finishes.append($0) }
        let parent = try XCTUnwrap(host.attachedSheet)
        sheet.draft.attach(renderer)
        renderer.previews.last?(.success { _ in })
        access.beforeTransaction = { [weak access] in access?.member = false }
        sheet.draft.revert()
        let drained = expectation(description: "failed revert")
        SystemPhotoLibraryEditing.writes.notify(queue: .main) { drained.fulfill() }
        await fulfillment(of: [drained], timeout: 2)
        let done = expectation(description: "leave once after detachment")
        sheet.requestQuit { XCTAssertNil(host.attachedSheet); done.fulfill() }
        sheet.requestQuit { XCTFail("overwrote the active leave request") }
        let decision = try XCTUnwrap(parent.attachedSheet)
        parent.endSheet(decision, returnCode: .alertSecondButtonReturn)
        await fulfillment(of: [done], timeout: 3)
        XCTAssertEqual(finishes, [false])
        XCTAssertEqual(access.reverts, 0)
    }

    @MainActor func testSheetUsesMockInputAndDismissesOnCancel() async throws {
        _ = NSApplication.shared
        let host = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: .titled, backing: .buffered, defer: true)
        host.isReleasedWhenClosed = false
        host.alphaValue = 0
        host.orderFront(nil)
        defer { host.close() }
        let access = Access(), sheet = LiveEditSheet(target: access.target, current: { true })
        let dismissed = expectation(description: "sheet detached")
        var saved: Bool?
        sheet.present(in: host) { saved = $0; dismissed.fulfill() }
        let panel = try XCTUnwrap(host.attachedSheet)
        let stack = try XCTUnwrap(panel.contentView?.subviews.compactMap { $0 as? NSStackView }.first)
        let player = try XCTUnwrap(stack.arrangedSubviews.first as? PHLivePhotoView)
        XCTAssertGreaterThan(player.bounds.height, 150)
        XCTAssertGreaterThan(player.bounds.width, 400)
        XCTAssertEqual(access.asset.requests, [false])
        sheet.draft.cancel()
        XCTAssertEqual(access.asset.cancelled, [1])
        await fulfillment(of: [dismissed], timeout: 3)
        XCTAssertEqual(saved, false)
    }

    @MainActor func testQuitDuringRenderResumesOnlyAfterSuccessfulPublication() async {
        _ = NSApplication.shared
        let host = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: .titled, backing: .buffered, defer: true)
        host.isReleasedWhenClosed = false
        host.alphaValue = 0
        host.orderFront(nil)
        defer { host.close() }
        let sheet = LiveEditSheet(target: Access().target, current: { true }), renderer = Renderer()
        let finished = expectation(description: "quit after publication")
        var saved = false
        sheet.present(in: host) { saved = $0 }
        sheet.draft.attach(renderer)
        sheet.draft.preview(0.5)
        renderer.previews.last?(.success { _ in })
        sheet.draft.save()
        sheet.requestQuit { XCTFail("Failed render must cancel quit") }
        renderer.saves.last?(.failure(LibraryEditingError.encoding))
        XCTAssertEqual(sheet.draft.phase, .failed)
        sheet.draft.preview(0.2)
        renderer.previews.last?(.success { _ in })
        sheet.draft.save()
        host.attachedSheet?.performClose(nil)
        sheet.requestQuit { XCTAssertTrue(saved); finished.fulfill() }
        sheet.requestQuit { XCTFail("second request replaced the first") }
        renderer.saves.last?(.success {})
        await fulfillment(of: [finished], timeout: 2)
        XCTAssertEqual(sheet.draft.phase, .closed)
    }

    @MainActor func testFailedRevertAtZeroExposureBlocksQuitAfterWritesDrain() async {
        _ = NSApplication.shared
        let access = Access(), renderer = Renderer()
        let sheet = LiveEditSheet(target: access.target, current: { true })
        sheet.draft.attach(renderer)
        renderer.previews.last?(.success { _ in })
        XCTAssertEqual(sheet.draft.exposure.ev, 0)
        access.beforeTransaction = { [weak access] in access?.member = false }
        sheet.draft.revert()
        XCTAssertEqual(sheet.draft.phase, .committing)
        sheet.requestQuit { XCTFail("A failed revert must cancel pending quit") }
        let drained = expectation(description: "Revert result delivered")
        SystemPhotoLibraryEditing.writes.notify(queue: .main) { drained.fulfill() }
        await fulfillment(of: [drained], timeout: 2)
        XCTAssertEqual(sheet.draft.phase, .failed)
        sheet.requestQuit { XCTFail("Quit must preserve the failed revert") }
        XCTAssertEqual(sheet.draft.phase, .failed)
        XCTAssertTrue(sheet.draft.canRetryRevert)
        access.beforeTransaction = nil
        access.member = true
        sheet.draft.revert()
        let retried = expectation(description: "explicit retry published once")
        SystemPhotoLibraryEditing.writes.notify(queue: .main) { retried.fulfill() }
        await fulfillment(of: [retried], timeout: 2)
        XCTAssertEqual(access.reverts, 1)
        XCTAssertEqual(sheet.draft.phase, .closed)
    }

    func testScopeAndOriginalPairCheckedInsideRevert() throws {
        let access = Access(), target = access.target
        XCTAssertNoThrow(try target.validate())
        access.asset.fixtureHidden = true
        XCTAssertThrowsError(try target.validate())
        access.asset.fixtureHidden = false
        access.asset.writable = false
        XCTAssertThrowsError(try target.validate())
        access.asset.writable = true
        access.types.removeFirst()
        XCTAssertThrowsError(try target.revert())
        access.types.append(.photo)
        access.beforeTransaction = { [weak access] in access?.member = false }
        XCTAssertThrowsError(try target.revert())
        XCTAssertEqual(access.reverts, 0)
        access.member = true
        access.asset.revision.addTimeInterval(1)
        XCTAssertThrowsError(try target.validate())
    }

    func testExposureOnSyntheticFramesPreservesExtentAndDirection() throws {
        let context = CIContext(options: [.useSoftwareRenderer: true, .workingColorSpace: NSNull()])
        let exposure = LiveExposure(ev: 1)
        for scale in [1, 2] {
            let extent = CGRect(x: 4, y: 8, width: 16 * scale, height: 12 * scale)
            let red = CIImage(color: CIColor(red: 0.2, green: 0, blue: 0)).cropped(to: extent)
            let right = extent.divided(atDistance: extent.width / 2, from: .maxXEdge).slice
            let green = CIImage(color: CIColor(red: 0, green: 0.2, blue: 0)).cropped(to: right)
            let frame = green.composited(over: red)
            let result = exposure.process(frame)
            XCTAssertEqual(result.extent, extent)
            func sample(_ image: CIImage, x: CGFloat) -> [UInt8] {
                var pixel = [UInt8](repeating: 0, count: 4)
                context.render(image, toBitmap: &pixel, rowBytes: 4, bounds: CGRect(x: x, y: 9, width: 1, height: 1), format: .RGBA8, colorSpace: nil)
                return pixel
            }
            XCTAssertGreaterThan(sample(result, x: 5)[0], sample(frame, x: 5)[0])
            XCTAssertEqual(sample(result, x: 5)[1], 0)
            XCTAssertGreaterThan(sample(result, x: extent.maxX - 1)[1], 0)
        }
        XCTAssertTrue(LiveExposure.validTiming(duration: CMTime(value: 90, timescale: 30), photoTime: CMTime(value: 45, timescale: 30)))
        XCTAssertFalse(LiveExposure.validTiming(duration: .invalid, photoTime: .zero))
        XCTAssertFalse(LiveExposure.validTiming(duration: .zero, photoTime: .zero))
        XCTAssertFalse(LiveExposure.validTiming(duration: CMTime(value: 1, timescale: 2), photoTime: CMTime(value: 1, timescale: 1)))
    }

    @MainActor func testRetryKeepsExplicitDownloadPermission() async {
        _ = NSApplication.shared
        let access = Access()
        let sheet = LiveEditSheet(target: access.target, current: { true })
        let cloud = expectation(description: "Cloud opt-in")
        let failure = expectation(description: "Download failed")
        sheet.draft.didChange = { phase, _ in
            if phase == .cloud { cloud.fulfill() }
            if phase == .failed { failure.fulfill() }
        }
        sheet.draft.prepare()
        access.asset.callback?(nil, [PHContentEditingInputResultIsInCloudKey: true])
        await fulfillment(of: [cloud], timeout: 2)
        sheet.prepare()
        access.asset.callback?(nil, [PHContentEditingInputErrorKey: URLError(.timedOut)])
        await fulfillment(of: [failure], timeout: 2)
        sheet.prepare()
        XCTAssertEqual(access.asset.requests, [false, true, true])
        sheet.draft.cancel()
    }

    @MainActor func testLocalFirstAndCancelledDownload() async {
        let access = Access(), draft = LiveDraft(target: access.target, current: { true })
        let cloud = expectation(description: "Cloud opt-in")
        draft.didChange = { phase, _ in if phase == .cloud { cloud.fulfill() } }
        draft.prepare()
        access.asset.callback?(nil, [PHContentEditingInputResultIsInCloudKey: true])
        await fulfillment(of: [cloud], timeout: 2)
        XCTAssertEqual(access.asset.requests, [false])
        draft.prepare(network: true)
        draft.cancel()
        access.asset.callback?(nil, [:])
        await Task.yield()
        XCTAssertEqual(access.asset.requests, [false, true])
        XCTAssertEqual(access.asset.cancelled, [2])
        XCTAssertEqual(draft.phase, .closed)
    }

    @MainActor func testCoalescedExposureAndOutOfOrderPlayback() async {
        let draft = LiveDraft(target: Access().target, current: { true }), renderer = Renderer()
        var played = [Double]()
        draft.play = { [weak draft] _ in if let draft { played.append(draft.exposure.ev) } }
        draft.attach(renderer)
        renderer.previews[0](.success { _ in })
        draft.preview(0.2)
        draft.preview(0.8)
        draft.preview(-0.24, coalescing: true)
        draft.preview(-0.29, coalescing: true)
        draft.preview(-0.3, coalescing: true)
        draft.save()
        XCTAssertEqual(renderer.previews.count, 3)
        XCTAssertTrue(renderer.saves.isEmpty)
        XCTAssertEqual(draft.exposure.ev, -0.3)
        draft.flushPreview()
        draft.flushPreview()
        XCTAssertEqual(renderer.previews.count, 4)
        for callback in renderer.previews.dropFirst().reversed() { callback(.success { _ in }) }
        XCTAssertEqual(played, [0, -0.3])
        draft.save()
        XCTAssertEqual(renderer.rendered?.ev, -0.3)
        draft.cancel()
    }

    @MainActor func testFailedPreviewRetainsPriorExposureOnlyWhileAuthorized() async {
        let access = Access(), renderer = Renderer(), draft = LiveDraft(target: access.target, current: { true })
        draft.attach(renderer)
        draft.preview(0.8)
        renderer.previews.last?(.success { _ in })
        draft.preview(-0.3, coalescing: true)
        XCTAssertEqual(draft.displayedExposure?.ev, 0.8)
        XCTAssertFalse(draft.canSave)
        draft.flushPreview()
        renderer.previews.last?(.failure(LibraryEditingError.encoding))
        XCTAssertEqual(draft.displayedExposure?.ev, 0.8)
        XCTAssertFalse(draft.canSave)
        access.status = .denied
        XCTAssertFalse(draft.revalidate())
        XCTAssertNil(draft.displayedExposure)
        draft.cancel()
    }

    @MainActor func testSupersededPreviewAndCancelledRenderCannotPublish() async {
        let draft = LiveDraft(target: Access().target, current: { true }), renderer = Renderer()
        draft.attach(renderer)
        draft.preview(1.2)
        renderer.previews[0](.success { _ in })
        draft.save()
        XCTAssertTrue(renderer.saves.isEmpty)
        renderer.previews[1](.success { _ in })
        draft.save()
        XCTAssertEqual(renderer.rendered?.ev, 1.2)
        let count = renderer.cancelled
        draft.cancel()
        renderer.saves[0](.success { XCTFail("Cancelled render was published") })
        XCTAssertEqual(renderer.cancelled, count + 1)
        XCTAssertEqual(draft.phase, .closed)
    }

    @MainActor func testRevocationDuringSave() async {
        let access = Access(), renderer = Renderer(), draft = LiveDraft(target: access.target, current: { true })
        draft.attach(renderer)
        draft.preview(-0.5)
        renderer.previews.last?(.success { _ in })
        draft.save()
        access.status = .denied
        renderer.saves.first?(.success { XCTFail("Published after permission loss") })
        XCTAssertEqual(draft.phase, .failed)
    }

    @MainActor func testFailedPreviewAndRenderNeverSubmitAnOutput() async {
        let renderer = Renderer(), draft = LiveDraft(target: Access().target, current: { true })
        draft.attach(renderer)
        draft.preview(1)
        renderer.previews.last?(.failure(LibraryEditingError.encoding))
        XCTAssertEqual(draft.phase, .failed)
        draft.save()
        XCTAssertTrue(renderer.saves.isEmpty)
        draft.preview(0.2)
        renderer.previews.last?(.success { _ in })
        draft.save()
        renderer.saves.first?(.failure(LibraryEditingError.encoding))
        XCTAssertEqual(draft.phase, .failed)
        XCTAssertFalse(draft.canSave)
        XCTAssertFalse(SystemPhotoLibraryEditing.hasActiveSave)
    }

    @MainActor func testSaveAndRevertCommitOnlyOnce() async {
        for revert in [false, true] {
            let access = Access(), renderer = Renderer(), draft = LiveDraft(target: access.target, current: { true })
            let complete = expectation(description: "Saved")
            draft.finish = { saved in XCTAssertTrue(saved); complete.fulfill() }
            draft.attach(renderer)
            draft.preview(0.5)
            renderer.previews.last?(.success { _ in })
            if revert { draft.revert() }
            else {
                draft.save()
                renderer.saves.first?(.success {})
                renderer.saves.first?(.success { XCTFail("Repeated output") })
            }
            XCTAssertEqual(draft.phase, .committing)
            draft.cancel()
            await fulfillment(of: [complete], timeout: 2)
            XCTAssertEqual(draft.phase, .closed)
            XCTAssertEqual(access.reverts, revert ? 1 : 0)
        }
    }
}
