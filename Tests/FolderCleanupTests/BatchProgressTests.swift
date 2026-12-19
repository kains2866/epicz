import AppKit
import XCTest
@testable import Flipic

@MainActor
final class BatchProgressTests: XCTestCase {
    private func runBatch(unrelated: NSWindow? = nil, _ action: (NSWindow) -> Void) throws -> BatchConvert.Summary {
        _ = NSApplication.shared
        let work = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: work) }
        let photo = work.appendingPathComponent("image.png")
        WatermarkSelfTest.writePNG(WatermarkSelfTest.solid(160, 100), photo)
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 640, height: 420), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.orderFront(nil)
        let skip = BatchExportUI.debugSkipDoneAlert
        let previous = BatchExportUI.debugLastSummary
        BatchExportUI.debugSkipDoneAlert = true
        defer {
            BatchExportUI.debugSkipDoneAlert = skip
            BatchExportUI.debugLastSummary = previous
            window.orderOut(nil)
        }
        let gate = DispatchSemaphore(value: 0)
        var settings = BatchConvert.Settings(uti: "public.jpeg", ext: "jpg", quality: 75, options: .init(), outDir: work.appendingPathComponent("out"))
        settings.outputName = { _, _ in
            _ = gate.wait(timeout: .now() + 5)
            return "copy"
        }
        var transitions: [Bool] = []
        var summaries: [BatchConvert.Summary] = []
        BatchExportUI.runBatch(urls: [photo], settings: settings, in: window,
                               setProcessing: { transitions.append($0) }, onComplete: { summaries.append($0) })
        action(window)
        XCTAssertEqual(transitions, [true])
        XCTAssertTrue(summaries.isEmpty)
        gate.signal()
        WatermarkSelfTest.spin(5) { !summaries.isEmpty }
        WatermarkSelfTest.spin(0.3)
        XCTAssertEqual(transitions, [true, false])
        XCTAssertEqual(summaries.count, 1)
        if let unrelated {
            XCTAssertTrue(window.attachedSheet === unrelated)
            window.endSheet(unrelated)
        } else { XCTAssertTrue(window.sheets.isEmpty) }
        return try XCTUnwrap(summaries.first)
    }

    func testCloseBeforeProgressDelayCancelsBatch() throws {
        let result = try runBatch { $0.close() }
        XCTAssertTrue(result.cancelled)
        XCTAssertTrue(result.outputs.isEmpty)
    }

    func testCloseWhileProgressAttachesCancelsBatch() throws {
        let result = try runBatch { window in
            WatermarkSelfTest.spin(3) { window.attachedSheet != nil }
            XCTAssertNotNil(window.attachedSheet)
            window.close()
        }
        XCTAssertTrue(result.cancelled)
        XCTAssertTrue(result.outputs.isEmpty)
    }

    func testCompletionDuringProgressAnimationLeavesNoSheet() throws {
        let result = try runBatch { window in
            WatermarkSelfTest.spin(3) { window.attachedSheet != nil }
            XCTAssertNotNil(window.attachedSheet)
        }
        XCTAssertFalse(result.cancelled)
        XCTAssertEqual(result.converted, 1)
    }

    func testDelayedProgressNeverEndsAnotherSheet() throws {
        let unrelated = NSAlert().window
        let result = try runBatch(unrelated: unrelated) { window in
            window.beginSheet(unrelated)
            WatermarkSelfTest.spin(0.3)
            XCTAssertEqual(window.sheets.count, 1)
        }
        XCTAssertEqual(result.converted, 1)
    }

    func testCancelledProgressCannotDismissNextSheetWhenWorkerReturns() throws {
        let unrelated = NSAlert().window
        let result = try runBatch(unrelated: unrelated) { window in
            WatermarkSelfTest.spin(3) { window.attachedSheet != nil }
            guard let progress = window.attachedSheet else { XCTFail("no progress sheet"); return }
            window.endSheet(progress, returnCode: .cancel)
            WatermarkSelfTest.spin(2) { window.sheets.isEmpty }
            window.beginSheet(unrelated)
        }
        XCTAssertTrue(result.cancelled)
        XCTAssertTrue(result.outputs.isEmpty)
    }

    func testCancelStopsPublicationWhileWorkerIsBusy() throws {
        let result = try runBatch { window in
            WatermarkSelfTest.spin(3) { window.attachedSheet != nil }
            @MainActor func button(in view: NSView) -> NSButton? {
                if let button = view as? NSButton, button.title == L10n.t("alert.cancel", "取消") { return button }
                return view.subviews.compactMap { button(in: $0) }.first
            }
            let cancel = window.attachedSheet?.contentView.flatMap { button(in: $0) }
            XCTAssertNotNil(cancel)
            cancel?.performClick(nil)
        }
        XCTAssertTrue(result.cancelled)
        XCTAssertTrue(result.outputs.isEmpty)
    }
}
