import AppKit
import XCTest
@testable import CleanupCore
@testable import Flipic

final class CleanupComparisonTests: XCTestCase {
#if DEBUG
    @MainActor func testFolderGridCancelsQueuedPreviewsAndDetails() throws {
        _ = NSApplication.shared
        let viewer = ViewerViewController()
        _ = viewer.view
        let grid = CompareView()
        viewer.compareView = grid
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        viewer.folder.seedSearchBenchmark((0..<100).map { root.appendingPathComponent("\($0).jpg", isDirectory: false) })
        viewer.decodeQueue.isSuspended = true
        defer { viewer.decodeQueue.cancelAllOperations(); viewer.decodeQueue.isSuspended = false }
        var operations = [Operation]()
        for count in [2, 4, 9] {
            grid.setPaneCount(count)
            for i in 0..<100 {
                let side = i % count
                let pane = grid.panes[side]
                let previous = [pane.previewOperation, pane.detailOperation].compactMap { $0 }
                viewer.debugLoadComparisonPane(side, index: i)
                pane.imageView.onNeedsDetail?()
                operations.append(try XCTUnwrap(pane.previewOperation))
                operations.append(try XCTUnwrap(pane.detailOperation))
                XCTAssertTrue(previous.allSatisfy(\.isCancelled))
            }
            XCTAssertEqual(operations.filter { !$0.isCancelled }.count, 2 * count)
        }
        let retained = grid.panes
        grid.setPaneCount(2)
        XCTAssertTrue(retained.dropFirst(2).allSatisfy { $0.previewOperation == nil && $0.detailOperation == nil })
        grid.removePane(at: 1)
        XCTAssertEqual(operations.filter { !$0.isCancelled }.count, 2)
        viewer.exitCompare()
        let stale = operations.filter { !$0.isCancelled }.count
        print("C4 grids=2,4,9 queued=\(operations.count) staleRunnable=\(stale)")
        XCTAssertEqual(stale, 0)
    }
#endif
    @MainActor func testOverlappingPairRemainsVisibleWhenBothPhotosWereKeptElsewhere() throws {
        let photos = Dictionary(uniqueKeysWithValues: ["A", "B", "C", "D"].map { id in
            (id, CleanupPhoto(key: .init(id: id, version: "1"), file: nil, unit: nil, asset: nil,
                              name: id, pixels: .zero, date: nil))
        })
        let a = photos["A"]!.key, b = photos["B"]!.key, c = photos["C"]!.key, d = photos["D"]!.key
        let matches = [CleanupMatch(a: "A", b: "B", evidence: nil, keeper: "B"),
                       CleanupMatch(a: "B", b: "C", evidence: nil, keeper: "B"),
                       CleanupMatch(a: "C", b: "D", evidence: nil, keeper: "C")]
        let decisions = try CleanupDecisions(directory: nil)
        func rows() -> [CleanupRow] { CleanupReviewState.matchRows(.similar, matches: matches, photos: photos, decisions: decisions) }
        let original = [["A", "B"], ["B", "C"], ["C", "D"]]
        XCTAssertEqual(rows().map(\.ids), original)
        try decisions.setStaged(true, for: [b])
        XCTAssertEqual(rows().map(\.ids), [["C", "D"]])
        XCTAssertFalse(decisions.isStaged(c))
        try decisions.undo()
        try decisions.setStaged(true, for: [a])
        XCTAssertEqual(rows().map(\.ids), [["B", "C"], ["C", "D"]])
        XCTAssertFalse(decisions.isKept(b))
        try decisions.undo()
        for choice: CleanupPairDecision in [.later, .notSimilar, .completed] {
            try decisions.setDecision(choice, between: a, and: b)
            XCTAssertEqual(rows().map(\.ids), original, choice.rawValue)
        }
        try decisions.retain([a, b])
        XCTAssertEqual(rows().map(\.ids), [["B", "C"], ["C", "D"]])
        XCTAssertTrue(decisions.isKept(b))
        XCTAssertFalse(decisions.isKept(c))
        try decisions.retain([c, d])
        XCTAssertTrue(decisions.isKept(c))
        XCTAssertNil(decisions.decision(b, c))
        XCTAssertEqual(rows().map(\.ids), [["B", "C"]])
        try decisions.setDecision(.keepBoth, between: b, and: c)
        XCTAssertTrue(rows().isEmpty)
        try decisions.undo()
        XCTAssertEqual(rows().map(\.ids), [["B", "C"]])
    }

    @MainActor func testRecommendedPhotoIsPlacedInComparisonA() {
        _ = NSApplication.shared
        let view = CleanupComparisonView(frame: CGRect(x: 0, y: 0, width: 640, height: 420))
        var items = group(2)
        items[1].suggested = true

        view.show(items, selected: ["1"]) { _, _ in nil }

        XCTAssertEqual(view.photoID(side: 0), "1")
        XCTAssertEqual(view.photoID(side: 1), "0")
        XCTAssertEqual(view.activeID, "1")
        view.clear()
    }

    @MainActor func testKeptPairReappearsAfterItsKeepIsReplacedAndPhotoIsUnstaged() throws {
        let decisions = try CleanupDecisions(directory: nil)
        let keys = ["A", "B"].map { CleanupKey(id: $0, version: "1") }
        let photos = Dictionary(uniqueKeysWithValues: keys.map { key in
            (key.id, CleanupPhoto(key: key, file: nil, unit: nil, asset: nil, name: key.id, pixels: .zero, date: nil))
        })
        let match = CleanupMatch(a: "A", b: "B", evidence: nil, keeper: "A")
        func rows() -> [CleanupRow] {
            CleanupReviewState.matchRows(.similar, matches: [match], photos: photos, decisions: decisions)
        }
        try decisions.retain(keys)
        XCTAssertTrue(rows().isEmpty)
        let plan = CleanupDeletionPlan(items: keys.map { CleanupDeletionItem(key: $0) }, groups: [Set(keys)],
                                       requested: [keys[1]], decisions: decisions, allowKeepOverride: true)
        try plan.stage(in: decisions, confirmedKeepOverride: true)
        XCTAssertTrue(rows().isEmpty)
        try decisions.setStaged(false, for: [keys[1]])
        XCTAssertEqual(decisions.decision(keys[0], keys[1]), .keepBoth)
        XCTAssertTrue(decisions.isKept(keys[0]))
        XCTAssertFalse(decisions.isProtected(keys[1]))
        XCTAssertEqual(rows().map(\.ids), [["A", "B"]])
    }

    @MainActor func testPairRankingPersistsTheDecidingMetric() async throws {
        let proof = CleanupVisualEvidence(crop: nil, cropInFirst: false, quarterTurns: 0, mirrored: false,
            colorShift: false, compressed: true, coverage: 1, structuralSimilarity: 1, normalizedError: 0, meanColorOffset: 0)
        let metrics = CleanupMetrics(fileSize: 0, modified: 0, captureDate: 0, sharpness: 10, faceCount: 1,
            closedFaces: [], eyeOpenness: [], eyeDarkness: [], printRevision: 1, version: 1)
        let reasons: [CleanupBurst.Reason?] = [.eyesOpen, .sharpness, .exposure, .tie, nil]
        for reason in reasons {
            let engine = CleanupVisualEngine()
            var first = CleanupFeatures(metrics: metrics, exposure: 0.8)
            if reason == .eyesOpen { first.metrics.closedFaces = [CGRect(x: 0, y: 0, width: 1, height: 1)] }
            if reason == .sharpness { first.metrics.sharpness = 5 }
            if reason == .exposure { first.exposure = 0.5 }
            if reason == nil { first.exposure = nil } // A missing metric cannot justify an exposure claim.
            var second = CleanupFeatures(metrics: metrics, exposure: 0.8)
            second.comparisons["A"] = .init(version: "evidence-2:1", evidence: proof)
            for (id, features) in [("A", first), ("B", second)] {
                let photo = CleanupPhoto(key: .init(id: id, version: "1"), file: nil, unit: nil, asset: nil,
                                         name: id, pixels: .zero, date: nil)
                await engine.restore(photo, version: "1", features: features)
            }
            let result = await engine.compare(id: "B", features: second, hits: ["A"], nearby: []) { _, _ in
                XCTFail("Cached evidence must not require another image read")
                return nil
            }
            let pair = try XCTUnwrap(result.matches.first)
            XCTAssertEqual(pair.keeper, reason == .tie ? "A" : "B")
            let data = try PropertyListEncoder().encode(pair)
            let restored = try PropertyListDecoder().decode(CleanupMatch.self, from: data)
            XCTAssertEqual(restored.reason, reason)
        }
    }

    @MainActor func testKeeperExplanationUsesOnlyWinningPairsAndSupportsOldSnapshots() throws {
        let decisions = try CleanupDecisions(directory: nil)
        let photos = Dictionary(uniqueKeysWithValues: ["A", "B", "C"].map { id in
            (id, CleanupPhoto(key: .init(id: id, version: "1"), file: nil, unit: nil, asset: nil,
                              name: "\(id).jpg", pixels: .zero, date: nil))
        })
        let proof = CleanupVisualEvidence(crop: nil, cropInFirst: false, quarterTurns: 0, mirrored: false,
            colorShift: false, compressed: true, coverage: 1, structuralSimilarity: 1, normalizedError: 0, meanColorOffset: 0)
        let pairs = [CleanupMatch(a: "A", b: "B", evidence: proof, keeper: "B", reason: .sharpness),
                     CleanupMatch(a: "B", b: "C", evidence: proof, keeper: "B", reason: .exposure),
                     CleanupMatch(a: "A", b: "C", evidence: proof, keeper: "A", reason: .rating)]
        func group() throws -> CleanupRow {
            try XCTUnwrap(CleanupReviewState.matchRows(.visual, matches: pairs, photos: photos, decisions: decisions).first)
        }
        let row = try group()
        XCTAssertEqual(row.keeper, "B")
        XCTAssertEqual(row.keeperVotes, 2)
        XCTAssertEqual(row.keeperReasons, ["A": .sharpness, "C": .exposure])
        let text = try XCTUnwrap(row.keeperExplanation(photos: photos))
        XCTAssertTrue(text.contains("A.jpg") && text.contains("C.jpg"))
        XCTAssertFalse(text.contains("B.jpg"))
        try decisions.retain([XCTUnwrap(photos["C"]?.key)])
        XCTAssertTrue(try group().keeperReasons.isEmpty)
        XCTAssertNil(try group().keeperExplanation(photos: photos))

        let old = try JSONDecoder().decode(CleanupMatch.self, from: Data(#"{"a":"A","b":"B","keeper":"B"}"#.utf8))
        let burst = try XCTUnwrap(CleanupReviewState.matchRows(.similar, matches: [old], photos: photos, decisions: decisions).first)
        XCTAssertEqual(burst.keeperVotes, 1)
        XCTAssertTrue(burst.keeperReasons.isEmpty)
        XCTAssertNotNil(burst.keeperExplanation(photos: photos))
    }

    @MainActor func testReviewGroupsOnlyDirectlyVerifiedPairsAndPreservesCropDirection() throws {
        let decisions = try CleanupDecisions(directory: nil)
        let photos = Dictionary(uniqueKeysWithValues: ["A", "B", "C", "D"].map { id in
            (id, CleanupPhoto(key: .init(id: id, version: "1"), file: nil, unit: nil, asset: nil,
                              name: id, pixels: .zero, date: nil))
        })
        func match(_ a: String, _ b: String, crop: CGRect? = nil) -> CleanupMatch {
            let evidence = CleanupVisualEvidence(crop: crop, cropInFirst: false, quarterTurns: 0, mirrored: false,
                colorShift: false, compressed: true, coverage: 1, structuralSimilarity: 1, normalizedError: 0, meanColorOffset: 0)
            return CleanupMatch(a: a, b: b, evidence: evidence, keeper: a)
        }
        let crop = CGRect(x: 0.1, y: 0.2, width: 0.6, height: 0.5)
        let matches = [match("A", "B"), match("B", "C"), match("C", "A"), match("C", "D", crop: crop)]
        try decisions.retain([XCTUnwrap(photos["B"]?.key)])
        func rows() -> [CleanupRow] {
            CleanupReviewState.matchRows(.visual, matches: matches, photos: photos, decisions: decisions)
        }
        XCTAssertEqual(rows().count, 2)
        XCTAssertEqual(rows().first { Set($0.ids) == ["A", "B", "C"] }?.keeper, "B")
        XCTAssertNil(rows().first { Set($0.ids) == ["A", "B", "C"] }?.keeperVotes, "Keeping a photo takes precedence over pair comparisons")
        XCTAssertEqual(rows().first { $0.ids == ["D", "C"] }?.keeperVotes, 1, "Only count comparisons in the displayed group")
        XCTAssertEqual(rows().first { $0.ids == ["D", "C"] }?.crop, crop)
        try decisions.setDecision(.keepBoth, between: photos["A"]!.key, and: photos["C"]!.key)
        XCTAssertEqual(rows().count, 3)
        XCTAssertFalse(rows().contains { $0.ids.contains("A") && $0.ids.contains("C") })
    }

    @MainActor private func photo(_ width: Int = 800) throws -> CGImage {
        try XCTUnwrap(CGContext(data: nil, width: width, height: 600, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?.makeImage())
    }

    @MainActor private func group(_ count: Int) -> [CleanupComparisonItem] {
        (0..<count).map {
            CleanupComparisonItem(id: String($0), title: "Bildschirmaufnahme eines Sonnenuntergangs.jpg",
                                  detail: "800 × 600 · RAW + MOV + XMP · 3 MB\nمصدر الصورة\n2025-11-23 · 09:20",
                                  crop: $0 == 1 ? CGRect(x: 0.25, y: 0.1, width: 0.5, height: 0.6) : nil)
        }
    }

    @MainActor private func waitUntil(_ ready: () -> Bool) async throws {
        for _ in 0..<100 where !ready() { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertTrue(ready())
    }

    @MainActor func testGridSpaceOnlyLoadsVisibleDetailAndReturnsWithZoom() async throws {
        _ = NSApplication.shared
        for (count, target) in [(3, "0"), (3, "2"), (1, "0")] {
            let view = CleanupComparisonView(frame: CGRect(x: 0, y: 0, width: 640, height: 420))
            let image = try photo(960)
            let items = group(count)
            var detail = [String](), prefetch = [String]()
            view.previewKey = { CleanupKey(id: $0, version: "1") }
            view.onSelection = { _ in XCTFail("Space cannot change the checked photos") }
            view.show(items, selected: [target], single: true) { id, pixels in
                if pixels >= 2048 { detail.append(id) }
                if pixels == 1536 { prefetch.append(id) }
                return image
            }
            let panes = view.subviews.flatMap(\.subviews).compactMap { $0 as? ComparePane }
            let active = target == "0" ? 0 : 1
            try await waitUntil { panes[active].imageView.currentImage != nil }
            view.refreshItems(items)
            await Task.yield()
            XCTAssertEqual(detail, [target])
            XCTAssertEqual(prefetch, count == 3 && active == 0 ? ["2"] : [])
            XCTAssertTrue(panes[1 - active].superview?.isHidden == true)
            XCTAssertEqual(view.activeID, target)
            panes[active].imageView.zoom(toFitMultiple: 2)
            let state = panes[active].imageView.viewState
            view.togglePreview()
            if count == 3 {
                try await waitUntil { panes[1 - active].imageView.currentImage != nil }
                XCTAssertEqual(panes[1 - active].imageView.viewState.zoom, state.zoom, accuracy: 0.001)
                view.togglePreview()
                view.togglePreview()
            }
            await Task.yield()
            XCTAssertEqual(view.activeID, target)
            XCTAssertEqual(detail, count == 1 ? [target] : [target, active == 0 ? "1" : "0"])
            view.clear()
        }
    }

    @MainActor func testZoomCropPreviewAndLargeGroupSelection() async throws {
        _ = NSApplication.shared
        let view = CleanupComparisonView(frame: CGRect(x: 0, y: 0, width: 640, height: 420))
        let photo = try photo()
        var requests: [String] = []
        var selections: [Set<String>] = []
        view.onSelection = { selections.append($0) }
        view.show(group(200), selected: ["1"]) { id, pixels in
            if pixels <= 160 { return photo }
            XCTAssertGreaterThanOrEqual(pixels, 2048)
            requests.append(id)
            return photo
        }
        let panels = view.subviews.filter { $0.subviews.contains { $0 is ComparePane } }
        let images = panels.flatMap(\.subviews).compactMap { ($0 as? ComparePane)?.imageView }
        let checks = panels.flatMap(\.subviews).compactMap { $0 as? NSButton }.filter { $0.action == NSSelectorFromString("selectPhoto:") }
        XCTAssertEqual(images.count, 2)
        XCTAssertEqual(checks.count, 2)
        try await waitUntil { images.allSatisfy { $0.currentImage != nil } }
        XCTAssertEqual(requests.sorted(), ["0", "1"])
        for (width, height, appearance) in [(640, 420, NSAppearance.Name.aqua), (1280, 860, .darkAqua), (390, 340, .aqua)] {
            view.appearance = NSAppearance(named: appearance)
            view.setFrameSize(NSSize(width: width, height: height))
            view.layoutSubtreeIfNeeded()
            XCTAssertFalse(panels[0].frame.intersects(panels[1].frame))
            XCTAssertTrue(view.subviews.allSatisfy { view.bounds.contains($0.frame) })
            XCTAssertTrue(images.allSatisfy { $0.bounds.height > 100 && $0.accessibilityLabel()?.isEmpty == false })
            images[1].zoomIn()
            XCTAssertGreaterThan(images[0].viewState.zoom, 1)
            XCTAssertEqual(images[0].viewState.zoom, images[1].viewState.zoom, accuracy: 0.001)
            let box = try XCTUnwrap(images[0].debugOverlayLayer?.sublayers?.first)
            XCTAssertEqual(box.frame.minY, images[0].imageFrame.height * 0.1, accuracy: 0.01)
            XCTAssertEqual(box.frame.width, images[0].imageFrame.width * 0.5, accuracy: 0.01)
            XCTAssertNil(images[1].debugOverlayLayer)
            view.togglePreview()
            XCTAssertTrue(panels[0].isHidden)
            XCTAssertEqual(panels[1].frame.width, view.bounds.width)
            view.togglePreview()
            XCTAssertFalse(panels[0].isHidden)
        }
        XCTAssertFalse(view.subviews.contains { $0 is NSPopUpButton })
        let strip = try XCTUnwrap(view.subviews.compactMap { $0 as? FilmstripView }.first)
        XCTAssertEqual(strip.collectionView.numberOfItems(inSection: 0), 200)
        view.moveCandidate(by: 198)
        try await waitUntil { requests.count == 3 }
        XCTAssertEqual(requests.last, "199")
        XCTAssertEqual(view.activeID, "199")
        XCTAssertEqual(view.photoID(side: 0), "0")
        XCTAssertNil(view.photoID(side: 2))
        XCTAssertEqual(images[0].viewState.zoom, images[1].viewState.zoom, accuracy: 0.001)
        XCTAssertNil(images[0].debugOverlayLayer)
        XCTAssertEqual(checks[1].state, .off)
        checks[1].performClick(nil)
        XCTAssertEqual(selections, [["1", "199"]])
        view.updateSelection(["0"])
        XCTAssertEqual(checks[0].state, .on)
        XCTAssertEqual(checks[1].state, .off)
        XCTAssertEqual(selections.count, 1)
        let modes = try XCTUnwrap(view.subviews.compactMap { $0 as? GalleryModeSwitch }.first)
        let buttons = modes.subviews.flatMap(\.subviews).compactMap { $0 as? ToolbarButton }.sorted { $0.tag < $1.tag }
        XCTAssertEqual(buttons.map(\.tag), [0, 1, 2])
        XCTAssertFalse(buttons[1].isEnabled, "A blank image cannot establish alignment")
        let shared = try XCTUnwrap(view.subviews.compactMap { $0 as? EpiczBeforeAfterView }.first)
        buttons[2].performClick(nil)
        XCTAssertEqual(shared.visibleSide, 1)
        view.togglePreview()
        XCTAssertEqual(shared.visibleSide, 0)
        XCTAssertEqual(view.activeID, "0")
        buttons[0].performClick(nil)
        XCTAssertTrue(shared.isHidden)
        XCTAssertTrue(panels.allSatisfy { !$0.isHidden })
    }

    @MainActor func testOnlyARevealedComparisonCanFocusItsActiveImage() async throws {
        _ = NSApplication.shared
        let view = CleanupComparisonView(frame: CGRect(x: 0, y: 0, width: 640, height: 420))
        let window = NSWindow(contentRect: view.bounds, styleMask: [.titled], backing: .buffered, defer: false)
        window.alphaValue = 0
        window.contentView = view
        defer { view.clear(); window.orderOut(nil); window.contentView = nil }
        let image = try photo()
        let panes = view.subviews.flatMap(\.subviews).compactMap { $0 as? ComparePane }
        XCTAssertEqual(panes.count, 2)
        view.show(group(2), selected: ["1"]) { _, _ in image }
        view.focusActiveImage()
        XCTAssertFalse(window.firstResponder === panes[1].imageView)
        view.isHidden = true
        window.orderBack(nil)
        view.focusActiveImage()
        XCTAssertFalse(window.firstResponder === panes[1].imageView)
        view.isHidden = false
        view.layoutSubtreeIfNeeded()
        view.focusActiveImage()
        XCTAssertTrue(window.firstResponder === panes[1].imageView)
        try await waitUntil { panes[1].imageView.currentImage != nil }
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "=", charactersIgnoringModifiers: "=", isARepeat: false, keyCode: 24))
        window.sendEvent(event)
        XCTAssertFalse(panes[1].imageView.viewState.fit)
        view.show(group(2), selected: ["0"]) { _, _ in image }
        view.focusActiveImage()
        XCTAssertTrue(window.firstResponder === panes[0].imageView)
    }

    @MainActor func testCardFocusActionsAndRefreshPreserveImagesAndZoom() async throws {
        _ = NSApplication.shared
        let view = CleanupComparisonView(frame: NSRect(x: 0, y: 0, width: 608, height: 270))
        let window = NSWindow(contentRect: view.bounds, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = view
        defer { window.contentView = nil }
        var items = group(4)
        items[0].suggested = true
        let photo = try photo()
        var reads = 0
        var actions: [String] = []
        view.onAction = { actions.append("\($0)-\($1)") }
        view.onSelection = { _ in XCTFail("Card actions must not change the checked set") }
        view.show(items, selected: ["3"]) { _, _ in reads += 1; return photo }
        let panels = view.subviews.filter { $0.subviews.contains { $0 is ComparePane } }
        let panes = panels.flatMap(\.subviews).compactMap { $0 as? ComparePane }
        try await waitUntil { panes.count == 2 && panes.allSatisfy { $0.imageView.currentImage != nil } && reads == 6 }
        XCTAssertEqual(view.activeID, "3")
        XCTAssertEqual(panes.map(\.isActive), [false, true])
        func button(_ key: String, _ side: Int) throws -> NSButton {
            try XCTUnwrap(panels[side].subviews.compactMap { $0 as? NSButton }.first {
                $0.identifier?.rawValue == "cleanup.\(key).\(side)" && !$0.isHidden && $0.isEnabled
            })
        }
        view.updateActions(["0": ["keep", "stage"], "3": ["keep", "stage"]])
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            view.appearance = NSAppearance(named: appearance)
            view.layoutSubtreeIfNeeded()
            for pane in panes {
                XCTAssertEqual(pane.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]), .darkAqua)
                XCTAssertFalse(pane.subviews.contains { $0 is NSVisualEffectView && !$0.isHidden })
                XCTAssertGreaterThan(pane.bounds.height, 100)
            }
            for side in 0...1 {
                let buttons = try ["keep", "stage"].map { try button($0, side) }
                XCTAssertEqual(panels[side].subviews.compactMap { $0 as? CleanupActionButton }.count, 3)
                XCTAssertTrue(buttons.allSatisfy { panels[side].bounds.contains($0.frame) && $0.frame.width >= 24 })
                XCTAssertTrue(buttons.allSatisfy { $0.frame.minY == buttons[0].frame.minY && $0.frame.maxY == buttons[0].frame.maxY })
                XCTAssertNotEqual(buttons[0].imagePosition, .imageOnly)
                for (a, b) in zip(buttons, buttons.dropFirst()) { XCTAssertFalse(a.frame.intersects(b.frame)) }
            }
        }
        panes[0].imageView.onMouseDown?()
        XCTAssertEqual(view.activeID, "0")
        XCTAssertTrue(window.firstResponder === panes[0].imageView)
        XCTAssertEqual(panes.map(\.isActive), [true, false])
        XCTAssertTrue(window.makeFirstResponder(panes[1].imageView))
        XCTAssertEqual(view.activeID, "3")
        XCTAssertEqual(panes.map(\.isActive), [false, true])
        try button("keep", 0).performClick(nil)
        XCTAssertEqual(actions, ["keep-0"])
        XCTAssertTrue(window.makeFirstResponder(panes[1].imageView))
        panes[1].imageView.zoomIn()
        view.togglePreview()
        let zoom = panes[1].imageView.viewState.zoom
        items[3] = .init(id: "3", title: "updated.jpg", detail: "4096 × 3072 · 5 MB", crop: nil, kept: true)
        view.refreshItems(items)
        view.updateActions(["3": ["keep", "stage"]])
        view.layoutSubtreeIfNeeded()
        let badges = try XCTUnwrap(panels[1].subviews.compactMap { $0 as? CleanupComparisonBadges }.first)
        XCTAssertFalse(badges.isHidden)
        XCTAssertEqual(badges.toolTip, cleanupText("kept"))
        XCTAssertEqual(badges.accessibilityRole(), .staticText)
        let stage = try button("stage", 1)
        XCTAssertEqual(stage.toolTip, cleanupToolTip(stage.title, shortcut: "⌫"))
        stage.performClick(nil)
        XCTAssertEqual(actions, ["keep-0", "stage-3"])
        XCTAssertEqual(view.activeID, "3")
        XCTAssertTrue(panels[0].isHidden)
        XCTAssertTrue(panels[1].subviews.compactMap { $0 as? NSButton }.contains { $0.title.contains("updated.jpg") && $0.state == .on })
        XCTAssertEqual(panes[1].imageView.viewState.zoom, zoom, accuracy: 0.001)
        XCTAssertEqual(reads, 6)
        view.togglePreview()
        XCTAssertEqual(panes[0].bounds.height, panes[1].bounds.height)
        let location = panes[0].imageView.convert(NSPoint(x: 20, y: 20), to: nil)
        let event = try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown, location: location, modifierFlags: [], timestamp: 0,
                                                    windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        var contextID: String?
        view.contextMenu = { contextID = $0; return nil }
        let hit = try XCTUnwrap(view.hitTest(location))
        XCTAssertTrue(hit === panes[0].imageView)
        hit.rightMouseDown(with: event)
        XCTAssertEqual(contextID, "0")
        view.contextMenu = { NSMenu(title: $0) }
        XCTAssertEqual(panels[0].menu(for: event)?.title, "0")
        XCTAssertEqual(view.activeID, "0")
        view.clear()
        XCTAssertNil(view.activeID)
    }

    @MainActor func testDetailReservesTextFieldPaddingAtTheSingleLineBoundary() throws {
        _ = NSApplication.shared
        let detail = String(repeating: "1234 × 5678 · ", count: 4) + "RAW"
        let font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        let textWidth = ceil((detail as NSString).size(withAttributes: [.font: font]).width)
        let view = CleanupComparisonView(frame: NSRect(x: 0, y: 0, width: 2 * (textWidth + 9) + 8, height: 320))
        let items = ["a", "b"].map { CleanupComparisonItem(id: $0, title: $0, detail: detail, crop: nil) }
        view.show(items, selected: []) { _, _ in nil }
        view.layoutSubtreeIfNeeded()
        let field = try XCTUnwrap(view.subviews.flatMap(\.subviews).compactMap { $0 as? NSTextField }.first { $0.stringValue == detail })
        let narrow = field.frame.height
        XCTAssertEqual(field.frame.width, textWidth + 1)
        view.setFrameSize(NSSize(width: view.bounds.width + 20, height: 320))
        view.layoutSubtreeIfNeeded()
        XCTAssertEqual(narrow, 2 * field.frame.height)
    }

    @MainActor func testEnglishActionTitlesFitCompactAndWideCards() throws {
        _ = NSApplication.shared
        let view = CleanupComparisonView(frame: NSRect(x: 0, y: 0, width: 608, height: 270))
        let buttons = view.subviews.flatMap(\.subviews).compactMap { $0 as? CleanupActionButton }
        for (key, title, count) in [("stage", "Add to pending deletion", 3), ("unstage", "Remove from pending deletion", 1)] {
            view.show(group(count), selected: []) { _, _ in nil }
            view.updateActions(["0": count == 3 ? ["keep", key] : [key]])
            let button = try XCTUnwrap(buttons.first { $0.identifier?.rawValue == "cleanup.\(key).0" })
            let card = try XCTUnwrap(button.superview)
            button.title = title // XCTest runs without the application's localization bundle.
            for width in [1408, 608] {
                view.setFrameSize(NSSize(width: width, height: 270))
                view.layoutSubtreeIfNeeded()
                XCTAssertFalse(button.isHidden)
                XCTAssertTrue(card.bounds.contains(button.frame))
                if width == 1408 || count == 1 { XCTAssertNotEqual(button.imagePosition, .imageOnly) }
                if button.imagePosition != .imageOnly {
                    XCTAssertGreaterThan(button.frame.width, button.attributedTitle.size().width + 26, title)
                }
            }
        }
    }

    @MainActor func testPairTitlesAndCandidateImpactSurviveResizeAndNavigation() throws {
        _ = NSApplication.shared
        let view = CleanupComparisonView(frame: NSRect(x: 0, y: 0, width: 608, height: 300))
        let items = group(4)
        view.show(Array(items.prefix(2)), selected: ["0", "1"]) { _, _ in nil }
        view.updateActions(["0": ["keep", "stage"], "1": ["keep", "stage"]], pair: true)
        view.layoutSubtreeIfNeeded()
        let children = view.subviews.flatMap(\.subviews)
        let buttons = children.compactMap { $0 as? NSButton }
        let checks = buttons.filter { $0.action == NSSelectorFromString("selectPhoto:") }
        XCTAssertEqual(checks.count, 2)
        XCTAssertTrue(checks.allSatisfy(\.isHidden))
        let names = children.compactMap { $0 as? NSTextField }.filter { !$0.isHidden && $0.toolTip == items[0].title }
        XCTAssertEqual(names.map(\.stringValue), ["A   " + items[0].title, "B   " + items[1].title])
        let pairActions = buttons.compactMap { $0 as? CleanupActionButton }.filter { !$0.isHidden }
        XCTAssertEqual(pairActions.compactMap { $0.identifier?.rawValue }.sorted(), ["cleanup.keep.0", "cleanup.keep.1"])
        for button in pairActions {
            let title = cleanupPairChoice(side: button.tag, compact: false)
            XCTAssertEqual(button.toolTip, cleanupToolTip(title, shortcut: String(button.tag + 1)))
        }
        view.show(items, selected: []) { _, _ in nil }
        view.keepImpact = { $0 == "2" ? 1 : 3 }
        view.updateActions(Dictionary(uniqueKeysWithValues: items.map { ($0.id, ["keep", "stage"]) }))
        let keep = try XCTUnwrap(buttons.first { $0.identifier?.rawValue == "cleanup.keep.1" })
        XCTAssertTrue(checks.allSatisfy { !$0.isHidden })
        for width in [608, 1408, 608] {
            view.setFrameSize(NSSize(width: width, height: 300))
            view.layoutSubtreeIfNeeded()
            XCTAssertTrue(keep.title.contains("3"))
            XCTAssertNotEqual(keep.imagePosition, .imageOnly)
            XCTAssertTrue(keep.toolTip?.contains("3") == true && keep.toolTip?.hasSuffix("(2)") == true)
            XCTAssertTrue(keep.accessibilityLabel()?.contains("3") == true)
            XCTAssertGreaterThan(keep.frame.width, keep.attributedTitle.size().width)
        }
        view.moveCandidate(by: 1)
        XCTAssertTrue(keep.title.contains("1"), "The title shows how many photos the action queues")
        XCTAssertTrue(keep.toolTip?.contains("1") == true)
        XCTAssertFalse(keep.toolTip?.contains("3") == true)
    }

    @MainActor func testFeedbackPausesWhileHoveredAndCancelsPreviousTimeout() async throws {
        _ = NSApplication.shared
        let bar = CleanupFeedbackBar()
        let event = try XCTUnwrap(NSEvent.enterExitEvent(with: .mouseEntered, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, eventNumber: 1, trackingNumber: 1, userData: nil))
        bar.show(for: .milliseconds(60))
        bar.mouseEntered(with: event)
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertFalse(bar.isHidden)
        bar.mouseExited(with: event)
        try await waitUntil { bar.isHidden }
        bar.show(for: .milliseconds(50))
        bar.show()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(bar.isHidden)
        bar.dismiss()
    }

    @MainActor func testFilmstripSelectionAndBoundedReadsAcrossGroupChanges() async throws {
        _ = NSApplication.shared
        let view = CleanupComparisonView(frame: NSRect(x: 0, y: 0, width: 1008, height: 510))
        let window = NSWindow(contentRect: view.bounds, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = view
        defer { window.contentView = nil }
        var pending: [CheckedContinuation<Void, Never>] = []
        var cancelled = 0
        var selections: [Set<String>] = []
        view.onSelection = { selections.append($0) }
        var items = group(2000)
        items[1].kept = true
        items[1].suggested = true
        items[2].staged = true
        view.show(items, selected: ["1"]) { _, size in
            guard size < 2048 else { return nil }
            XCTAssertLessThanOrEqual(size, 160)
            await withCheckedContinuation { pending.append($0) }
            if Task.isCancelled { cancelled += 1 }
            return nil
        }
        let strip = try XCTUnwrap(view.subviews.compactMap { $0 as? FilmstripView }.first)
        let grid = strip.collectionView
        try await waitUntil { pending.count >= 3 }
        XCTAssertLessThanOrEqual(pending.count, 4)
        XCTAssertLessThan(grid.visibleItems().count, 30)
        let kept = try XCTUnwrap(grid.item(at: IndexPath(item: 0, section: 0))).view
        let keptLabel = "\(items[1].title), \(cleanupText("kept"))"
        XCTAssertEqual(kept.accessibilityLabel(), keptLabel)
        XCTAssertEqual(kept.toolTip, keptLabel)
        let staged = try XCTUnwrap(grid.item(at: IndexPath(item: 2, section: 0)))
        XCTAssertTrue(staged.view.accessibilityLabel()?.contains(cleanupText("pending")) == true)
        let click = try XCTUnwrap(grid.onClick)
        click(2, [])
        XCTAssertEqual(view.photoID(side: 1), "2")
        XCTAssertTrue(selections.isEmpty)
        click(2, .command)
        click(4, .shift)
        click(0, .command)
        XCTAssertEqual(selections, [["1", "2"], ["2", "3", "4"], ["1", "2", "3", "4"]])
        XCTAssertEqual(view.activeID, "1")
        XCTAssertEqual(view.photoID(side: 1), "4")
        XCTAssertTrue(staged.view.isAccessibilitySelected())
        view.moveCandidate(by: 1500)
        XCTAssertEqual(view.activeID, "1504")
        XCTAssertTrue(grid.visibleRect.intersects(try XCTUnwrap(grid.layoutAttributesForItem(at: IndexPath(item: 1504, section: 0))).frame))
        view.show(group(1), selected: []) { _, _ in nil }
        view.updateActions(["0": ["unstage"]])
        XCTAssertTrue(strip.isHidden)
        XCTAssertNil(view.photoID(side: 1))
        XCTAssertEqual(view.activeID, "0")
        let buttons = view.subviews.flatMap(\.subviews).compactMap { $0 as? CleanupActionButton }
            .filter { !$0.isHiddenOrHasHiddenAncestor }
        XCTAssertEqual(buttons.compactMap { $0.identifier?.rawValue }, ["cleanup.unstage.0"])
        let unstage = try XCTUnwrap(buttons.first)
        XCTAssertEqual(unstage.toolTip, cleanupToolTip(unstage.title, shortcut: "⌫"))
        var unstaged = [String]()
        view.onAction = { action, id in
            XCTAssertEqual(action, "unstage")
            unstaged.append(id)
        }
        unstage.performClick(nil)
        XCTAssertEqual(unstaged, ["0"])
        pending.forEach { $0.resume() }
        try await waitUntil { cancelled == pending.count }
        XCTAssertLessThanOrEqual(pending.count, 4)
    }

    @MainActor func testDelayedCandidateUsesLatestPanFromItsFirstFrameAndRejectsLateResult() async throws {
        _ = NSApplication.shared
        let view = CleanupComparisonView(frame: NSRect(x: 0, y: 0, width: 1008, height: 510))
        var items = group(3)
        let reference = try photo(), obsolete = try photo(790), current = try photo()
        var pending = [String: CheckedContinuation<CGImage?, Never>]()
        var reads = [String]()
        var returned = [String]()
        view.show(items, selected: []) { id, size in
            guard size >= 2048 else { return nil }
            reads.append(id)
            if id == "0" { return reference }
            defer { returned.append(id) }
            return await withCheckedContinuation { pending[id] = $0 }
        }
        let images = view.subviews.flatMap(\.subviews).compactMap { ($0 as? ComparePane)?.imageView }
        try await waitUntil { images.first?.currentImage != nil && pending["1"] != nil }
        images[0].zoom(toFitMultiple: 3)
        view.moveCandidate(by: 1)
        try await waitUntil { pending["2"] != nil }
        images[0].debugPan(dx: 64, dy: -38)
        let viewport = images[0].viewState
        XCTAssertFalse(viewport.fit)
        XCTAssertNotEqual(viewport.center, CGPoint(x: 0.5, y: 0.5))
        var frames = [ZoomableImageView.ViewState]()
        images[1].onImageFrameChange = { [weak candidate = images[1]] in
            if let candidate, candidate.currentImage != nil { frames.append(candidate.viewState) }
        }
        items[2].kept = true
        view.refreshItems(items.reversed())
        pending.removeValue(forKey: "2")?.resume(returning: current)
        try await waitUntil { images[1].currentImage === current }
        pending.removeValue(forKey: "1")?.resume(returning: obsolete)
        try await waitUntil { returned.count == 2 }
        XCTAssertEqual(reads.sorted(), ["0", "1", "2"])
        XCTAssertEqual(view.photoID(side: 1), "2")
        XCTAssertTrue(images[0].currentImage === reference && images[1].currentImage === current)
        XCTAssertFalse(frames.isEmpty)
        for frame in frames + images.map(\.viewState) {
            XCTAssertFalse(frame.fit)
            XCTAssertEqual(frame.zoom, viewport.zoom, accuracy: 0.0001)
            XCTAssertEqual(frame.center.x, viewport.center.x, accuracy: 0.0001)
            XCTAssertEqual(frame.center.y, viewport.center.y, accuracy: 0.0001)
        }
        view.show(group(2), selected: []) { _, _ in obsolete }
        try await waitUntil { images.allSatisfy { $0.currentImage === obsolete } }
        XCTAssertTrue(images.allSatisfy { $0.viewState.fit })
    }

    @MainActor func testCardTargetsStayPutWhenQueueCountOrAvailabilityChanges() throws {
        _ = NSApplication.shared
        let view = CleanupComparisonView(frame: NSRect(x: 0, y: 0, width: 608, height: 255))
        let items = group(3)
        var count = 2
        view.keepImpact = { _ in count }
        view.show(items, selected: []) { _, _ in nil }
        let panel = try XCTUnwrap(view.subviews.first { $0.subviews.contains { $0 is ComparePane } })
        let pane = try XCTUnwrap(panel.subviews.first { $0 is ComparePane })
        let buttons = panel.subviews.compactMap { $0 as? CleanupActionButton }
        let keep = try XCTUnwrap(buttons.first { $0.identifier?.rawValue == "cleanup.keep.0" })
        let stage = try XCTUnwrap(buttons.first { $0.identifier?.rawValue == "cleanup.stage.0" })
        for height in [255, 256] { // 195 and 196 pt panels straddle the detail-row breakpoint.
            view.setFrameSize(NSSize(width: 608, height: height))
            count = 2
            view.updateActions(["0": ["keep", "stage"], "1": ["keep", "stage"]])
            view.layoutSubtreeIfNeeded()
            let frames = [keep.frame, stage.frame, pane.frame]
            count = 1
            view.updateActions(["0": ["keep"], "1": ["keep", "stage"]])
            view.layoutSubtreeIfNeeded()
            XCTAssertTrue(keep.isEnabled)
            XCTAssertFalse(stage.isHidden || stage.isEnabled)
            XCTAssertTrue(keep.toolTip?.contains("1") == true)
            XCTAssertEqual([keep.frame, stage.frame, pane.frame], frames)
            view.updateActions([:])
            view.layoutSubtreeIfNeeded()
            XCTAssertEqual([keep.frame, stage.frame, pane.frame], frames)
        }
    }

    @MainActor func testUnavailableActionsStayVisibleAndResumeOnTheCurrentCandidate() throws {
        _ = NSApplication.shared
        let view = CleanupComparisonView(frame: NSRect(x: 0, y: 0, width: 608, height: 300))
        let items = group(3)
        view.show(items, selected: []) { _, _ in nil }
        let buttons = view.subviews.flatMap(\.subviews).compactMap { $0 as? CleanupActionButton }
        func button(_ key: String, _ side: Int) throws -> NSButton {
            try XCTUnwrap(buttons.first { $0.identifier?.rawValue == "cleanup.\(key).\(side)" })
        }
        var clicks = [String]()
        view.onAction = { clicks.append("\($0)-\($1)") }
        view.restriction = { key, id in "\(key) unavailable for photo \(id)" }
        view.updateActions(["0": ["stage"], "1": ["keep"], "2": ["keep"]])
        view.layoutSubtreeIfNeeded()
        let keep = try button("keep", 0), stage = try button("stage", 1)
        XCTAssertFalse(keep.isHidden || stage.isHidden)
        XCTAssertFalse(keep.isEnabled || stage.isEnabled)
        XCTAssertTrue(try button("stage", 0).isEnabled && button("keep", 1).isEnabled)
        XCTAssertEqual(stage.accessibilityHelp(), "stage unavailable for photo 1")
        let frames = [keep.frame, stage.frame]
        view.moveCandidate(by: 1)
        view.updateActions([:], reserving: ["keep", "stage"]) // A sync temporarily suspends all review commands.
        view.layoutSubtreeIfNeeded()
        for side in 0...1 {
            for key in ["keep", "stage"] {
                let control = try button(key, side)
                XCTAssertFalse(control.isHiddenOrHasHiddenAncestor)
                XCTAssertFalse(control.isEnabled)
                control.performClick(nil)
            }
        }
        XCTAssertTrue(clicks.isEmpty)
        XCTAssertEqual(stage.accessibilityHelp(), "stage unavailable for photo 2")
        XCTAssertTrue(stage.toolTip?.hasSuffix("stage unavailable for photo 2") == true)
        view.updateActions(["0": ["keep", "stage"], "2": ["keep", "stage"]])
        view.layoutSubtreeIfNeeded()
        XCTAssertEqual([keep.frame, stage.frame], frames)
        XCTAssertNotEqual(stage.accessibilityHelp(), "stage unavailable for photo 2")
        XCTAssertEqual(stage.toolTip, cleanupToolTip(stage.title, shortcut: "⌫"))
        stage.performClick(nil)
        XCTAssertEqual(clicks, ["stage-2"])
        view.show([items[0]], selected: []) { _, _ in nil }
        view.updateActions(["0": ["unstage"]])
        XCTAssertTrue(try button("stage", 0).isHidden && keep.isHidden)
        XCTAssertFalse(try button("unstage", 0).isHidden)
    }

    @MainActor func testBackgroundReadsShareWorkAndRejectCancelledVersions() async throws {
        let buffer = CleanupPreviewBuffer(byteLimit: 2 * 800 * 600 * 4)
        let keys = (0...4).map { CleanupKey(id: String($0), version: "1") }
        let changed = CleanupKey(id: "0", version: "2")
        let draft = try photo()
        var reads = [CleanupKey]()
        var pending = [CleanupKey: CheckedContinuation<CGImage?, Never>]()
        let load: CleanupPreviewBuffer.Loader = { key, _ in
            reads.append(key)
            return await withCheckedContinuation { pending[key] = $0 }
        }
        buffer.prepare([keys[0]] + keys, visible: [], load: load)
        try await waitUntil { pending.count == 2 }
        XCTAssertEqual(Set(reads), Set(keys.prefix(2)))
        let promoted = try XCTUnwrap(buffer.pending(keys[1]))
        buffer.prepare([changed, keys[2], keys[3]], visible: [keys[1]], load: load)
        await Task.yield()
        XCTAssertEqual(reads.count, 2, "non-cooperative work holds its slot")
        pending.removeValue(forKey: keys[0])?.resume(returning: draft)
        pending.removeValue(forKey: keys[1])?.resume(returning: draft)
        let shared = await promoted.value
        XCTAssertTrue(shared === draft)
        try await waitUntil { pending.count == 2 }
        XCTAssertNil(buffer.cached(keys[0]))
        XCTAssertEqual(Set(pending.keys), [changed, keys[2]])
        pending.removeValue(forKey: changed)?.resume(returning: draft)
        try await waitUntil { pending[keys[3]] != nil }
        pending.removeValue(forKey: keys[2])?.resume(returning: draft)
        try await waitUntil { buffer.cached(keys[2]) != nil }
        XCTAssertNil(buffer.cached(keys[1]), "evict old previews by decoded bytes")
        XCTAssertTrue(buffer.cached(changed) === draft)
        let late = try XCTUnwrap(buffer.pending(keys[3]))
        buffer.clear()
        pending.removeValue(forKey: keys[3])?.resume(returning: draft)
        let cancelled = await late.value
        XCTAssertNil(cancelled)
        XCTAssertNil(buffer.cached(keys[3]))
        XCTAssertNil(buffer.cached(changed))
    }

    @MainActor func testNextGroupCanJoinAnOversizedPreviewBeforeDetailArrives() async throws {
        _ = NSApplication.shared
        let view = CleanupComparisonView(frame: CGRect(x: 0, y: 0, width: 640, height: 420))
        let small = try photo(), large = try photo(4096)
        var preview: CheckedContinuation<CGImage?, Never>?
        var detail: CheckedContinuation<CGImage?, Never>?
        var items = group(2)
        items[1].sourceLongEdge = CGFloat(large.width)
        view.previewKey = { CleanupKey(id: $0, version: "1") }
        view.upcoming = { ["1"] }
        view.show([items[0]], selected: []) { id, pixels in
            if id == "0" { return small }
            XCTAssertEqual(pixels, 1536)
            return await withCheckedContinuation { preview = $0 }
        }
        try await waitUntil { preview != nil }
        view.show([items[1]], selected: []) { _, pixels in
            XCTAssertGreaterThanOrEqual(pixels, 2048)
            return await withCheckedContinuation { detail = $0 }
        }
        let pane = try XCTUnwrap(view.subviews.flatMap(\.subviews).compactMap { ($0 as? ComparePane)?.imageView }.first)
        preview?.resume(returning: large)
        try await waitUntil { detail != nil }
        XCTAssertEqual(pane.currentImage?.width, 1536)
        XCTAssertTrue(pane.isShowingDraft)
        detail?.resume(returning: large)
        try await waitUntil { pane.currentImage === large }
        XCTAssertFalse(pane.isShowingDraft)
        view.clear()
    }

    @MainActor func testPreparedGroupReusesNativePixelsButNeverAnotherVersion() async throws {
        _ = NSApplication.shared
        let view = CleanupComparisonView(frame: CGRect(x: 0, y: 0, width: 640, height: 420))
        let photo = try photo()
        var changed = false
        view.previewKey = { CleanupKey(id: $0, version: changed && $0 == "3" ? "2" : "1") }
        view.upcoming = { ["2", "3"] }
        var reads = [String]()
        var items = group(4)
        items[2].sourceLongEdge = CGFloat(photo.width)
        items[3].sourceLongEdge = CGFloat(photo.width)
        view.show(Array(items.prefix(2)), selected: []) { id, _ in reads.append(id); return photo }
        try await waitUntil { reads.count == 4 }
        changed = true
        var requested = [String]()
        view.show(Array(items.suffix(2)), selected: []) { id, _ in requested.append(id); return photo }
        let images = view.subviews.flatMap(\.subviews).compactMap { ($0 as? ComparePane)?.imageView }
        XCTAssertTrue(images[0].currentImage === photo)
        XCTAssertFalse(images[0].isShowingDraft)
        XCTAssertNil(images[1].currentImage)
        try await waitUntil { images[1].currentImage != nil }
        XCTAssertEqual(requested, ["3"])
        view.clear()
    }

    @MainActor func testRefreshReplacesOnlyChangedVersionWhileDetailIsPending() async throws {
        _ = NSApplication.shared
        let view = CleanupComparisonView(frame: CGRect(x: 0, y: 0, width: 640, height: 420))
        let draft = try photo(720), old = try photo(1080), fresh = try photo(1440)
        var changed = false
        view.previewKey = { CleanupKey(id: $0, version: changed && $0 == "2" ? "2" : "1") }
        var detail: CheckedContinuation<CGImage?, Never>?
        var reads = [String]()
        let items = group(3)
        view.show(items, selected: []) { id, pixels in
            guard pixels > 160 else { return draft }
            reads.append(id)
            if pixels < 2048 { return draft }
            if id != "2" { return old }
            if changed { return fresh }
            return await withCheckedContinuation { detail = $0 }
        }
        let images = view.subviews.flatMap(\.subviews).compactMap { ($0 as? ComparePane)?.imageView }
        try await waitUntil { reads.contains("2") }
        view.moveCandidate(by: 1)
        try await waitUntil { detail != nil }
        XCTAssertTrue(images[1].currentImage === draft)
        changed = true
        view.refreshItems(items)
        XCTAssertNil(images[1].currentImage)
        detail?.resume(returning: old)
        try await waitUntil { images[1].currentImage === fresh }
        XCTAssertEqual(reads.filter { $0 == "0" }.count, 1)
        XCTAssertTrue(images[0].currentImage === old)
        view.clear()
    }

    @MainActor func testReplacedDraftCannotShowPixelsOrAnErrorAndOnlyVisibleDetailRetries() async throws {
        _ = NSApplication.shared
        let view = CleanupComparisonView(frame: CGRect(x: 0, y: 0, width: 640, height: 420))
        let old = try photo(600), draft = try photo(720), detail = try photo(1440)
        var drafts = [String: CheckedContinuation<CGImage?, Never>]()
        var details = [String]()
        var retrying = false
        view.previewKey = { CleanupKey(id: $0, version: "1") }
        view.show(group(4), selected: []) { id, pixels in
            if pixels <= 160 { return nil }
            if pixels == 1536 { return await withCheckedContinuation { drafts[id] = $0 } }
            details.append(id)
            return id == "3" && !retrying ? nil : detail
        }
        defer { drafts.values.forEach { $0.resume(returning: nil) }; view.clear() }
        let images = view.subviews.flatMap(\.subviews).compactMap { ($0 as? ComparePane)?.imageView }
        let retry = try XCTUnwrap(view.subviews.flatMap(\.subviews).compactMap { $0 as? NSButton }.first {
            $0.identifier?.rawValue == "cleanup.retryDetail.1"
        })
        try await waitUntil { drafts.count == 2 && images[0].currentImage != nil }
        images[0].zoom(toFitMultiple: 2)
        view.moveCandidate(by: 1)
        await Task.yield()
        view.moveCandidate(by: 1)
        drafts.removeValue(forKey: "2")?.resume(returning: old)
        await Task.yield()
        XCTAssertNil(images[1].currentImage)
        XCTAssertTrue(retry.isHidden)
        drafts.removeValue(forKey: "3")?.resume(returning: draft)
        try await waitUntil { !retry.isHidden }
        XCTAssertTrue(images[1].currentImage === draft && images[1].isShowingDraft)
        XCTAssertEqual(retry.title, L10n.t("cleanup.compare.detailRetry", "仅预览，高清载入失败 · 重试"))
        XCTAssertEqual(details.sorted(), ["0", "1", "3"])
        let zoom = images[1].viewState.zoom
        retrying = true
        retry.performClick(nil)
        retry.performClick(nil)
        XCTAssertTrue(images[1].currentImage === draft)
        try await waitUntil { images[1].currentImage === detail }
        XCTAssertTrue(retry.isHidden)
        XCTAssertEqual(images[1].viewState.zoom, zoom, accuracy: 0.001)
        XCTAssertEqual(details.sorted(), ["0", "1", "3", "3"])
    }


    @MainActor func testPreparedCandidateSurvivesFailedDetailAndPreservesZoom() async throws {
        _ = NSApplication.shared
        let view = CleanupComparisonView(frame: CGRect(x: 0, y: 0, width: 640, height: 420))
        let draft = try photo(720), detail = try photo(1440)
        var requests = [String]()
        view.previewKey = { CleanupKey(id: $0, version: "1") }
        view.show(group(5), selected: []) { id, pixels in
            guard pixels > 160 else { return draft }
            requests.append(id)
            if pixels < 2048 { return draft }
            return id == "2" ? nil : detail
        }
        let images = view.subviews.flatMap(\.subviews).compactMap { ($0 as? ComparePane)?.imageView }
        try await waitUntil { requests.contains("2") && requests.contains("3") }
        XCTAssertEqual(Set(requests.prefix(2)), ["0", "1"])
        XCTAssertFalse(requests.contains("4"))
        images[0].zoomIn()
        view.moveCandidate(by: 1)
        XCTAssertEqual(images[1].currentImage?.width, 720)
        try await waitUntil { requests.filter { $0 == "2" }.count == 2 }
        XCTAssertEqual(images[1].currentImage?.width, 720)
        view.moveCandidate(by: 1)
        XCTAssertEqual(images[1].currentImage?.width, 720)
        try await waitUntil { images[1].currentImage?.width == 1440 }
        XCTAssertGreaterThan(images[0].viewState.zoom, 1)
        XCTAssertEqual(images[0].viewState.zoom, images[1].viewState.zoom, accuracy: 0.001)
        view.clear()
    }

    @MainActor func testClearCancelsAndRejectsLateImages() async throws {
        _ = NSApplication.shared
        let view = CleanupComparisonView(frame: CGRect(x: 0, y: 0, width: 640, height: 420))
        let old = try photo(900), new = try photo(720)
        var pending: [CheckedContinuation<Void, Never>] = []
        var cancelled = 0
        view.show(group(2), selected: []) { _, _ in
            await withCheckedContinuation { pending.append($0) }
            if Task.isCancelled { cancelled += 1 }
            return old
        }
        try await waitUntil { pending.count == 2 }
        view.show(self.group(1), selected: []) { _, _ in new }
        let images = view.subviews.flatMap(\.subviews).compactMap { ($0 as? ComparePane)?.imageView }
        try await waitUntil { images.first?.currentImage?.width == 720 }
        pending.forEach { $0.resume() }
        try await waitUntil { cancelled == 2 }
        XCTAssertEqual(images.compactMap { $0.currentImage?.width }, [720])
        view.clear()
        view.togglePreview()
        XCTAssertTrue(images.allSatisfy { $0.currentImage == nil })
        XCTAssertTrue(view.subviews.allSatisfy(\.isHidden))
    }

    @MainActor func testTopNavigationCapsulesMatchRegularControlHeight() {
        _ = NSApplication.shared
        let track = CleanupSectionTrack()
        for (index, category) in CleanupSection.allCases.enumerated() where category.toReview {
            let segment = CleanupSectionButton(section: category, symbol: "photo", index: index, style: .segment)
            segment.update(current: index == 0, count: 12)
            XCTAssertEqual(segment.intrinsicContentSize.height, 20)
            track.stack.addArrangedSubview(segment)
        }
        let trailing = CleanupSectionButton(section: .pending, symbol: "trash", index: 5, style: .trailing)
        trailing.update(current: true, count: 22)
        trailing.frame = NSRect(origin: .zero, size: trailing.intrinsicContentSize)
        trailing.layoutSubtreeIfNeeded()
        for label in trailing.subviews.compactMap({ $0 as? NSTextField }) {
            XCTAssertGreaterThanOrEqual(label.frame.width, ceil(label.intrinsicContentSize.width) + 2)
        }
        let regularButton = NSButton(title: "Pause", target: nil, action: nil)
        regularButton.bezelStyle = .rounded
        regularButton.controlSize = .regular
        let regularHeight = regularButton.alignmentRect(forFrame: NSRect(origin: .zero, size: regularButton.fittingSize)).height
        XCTAssertEqual(track.fittingSize.height, 24)
        XCTAssertEqual(trailing.intrinsicContentSize.height, 24)
        XCTAssertEqual(track.fittingSize.height, trailing.intrinsicContentSize.height)
        XCTAssertEqual(track.fittingSize.height, regularHeight, accuracy: 2)
    }

    @MainActor func testSplitModeAvoidsParallelFlashDuringLoadAndDraftUpgrade() async throws {
        _ = NSApplication.shared
        let savedFade = ZoomableImageView.fadeTransition
        ZoomableImageView.fadeTransition = true
        defer { ZoomableImageView.fadeTransition = savedFade }

        func texturedImage(width: Int, height: Int) throws -> CGImage {
            let ctx = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                              bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            for stripe in 0..<64 {
                let x = CGFloat(stripe) * CGFloat(width) / 64
                let w = CGFloat(width) / 64
                ctx.setFillColor(red: CGFloat((stripe * 37) % 256) / 255,
                                 green: CGFloat((stripe * 89) % 256) / 255,
                                 blue: CGFloat((stripe * 151) % 256) / 255, alpha: 1)
                ctx.fill(CGRect(x: x, y: 0, width: w, height: CGFloat(height)))
            }
            return try XCTUnwrap(ctx.makeImage())
        }

        let draft = try texturedImage(width: 1536, height: 1152)
        let full = try texturedImage(width: 2048, height: 1536)
        let view = CleanupComparisonView(frame: NSRect(x: 0, y: 0, width: 960, height: 640))
        let panes = view.subviews.flatMap(\.subviews).compactMap { $0 as? ComparePane }
        let shared = try XCTUnwrap(view.subviews.compactMap { $0 as? EpiczBeforeAfterView }.first)
        let modes = try XCTUnwrap(view.subviews.compactMap { $0 as? GalleryModeSwitch }.first)
        let modeButtons = modes.subviews.flatMap(\.subviews).compactMap { $0 as? ToolbarButton }.sorted { $0.tag < $1.tag }

        var detailGates = [String: CheckedContinuation<CGImage?, Never>]()
        var seededDrafts = Set<String>()
        var items = [
            CleanupComparisonItem(id: "a", title: "a.jpg", detail: "2048 × 1536", crop: nil, sourceLongEdge: 2048),
            CleanupComparisonItem(id: "b", title: "b.jpg", detail: "2048 × 1536", crop: nil, sourceLongEdge: 2048),
        ]
        view.previewKey = { CleanupKey(id: $0, version: "1") }
        // Seed the preview buffer first so drafts arrive immediately while full-res waits on continuations.
        view.upcoming = { ["a", "b"] }
        let seed = CleanupComparisonItem(id: "seed", title: "seed.jpg", detail: "2048 × 1536", crop: nil, sourceLongEdge: 2048)
        view.show([seed], selected: []) { id, pixels in
            if pixels == 1536 {
                seededDrafts.insert(id)
                return draft
            }
            return full
        }
        try await waitUntil { seededDrafts == ["a", "b"] && panes[0].imageView.currentImage === full }
        await Task.yield()

        items[0].suggested = true
        view.show(items, selected: []) { id, pixels in
            if pixels == 1536 { return draft }
            return await withCheckedContinuation { detailGates[id] = $0 }
        }
        defer { detailGates.values.forEach { $0.resume(returning: nil) }; view.clear() }

        // While loading and verifying split alignment, parallel panes must stay hidden so they never flash.
        XCTAssertTrue(panes.allSatisfy(\.isHidden))
        XCTAssertEqual(modeButtons[1].accessibilityValue() as? Int, 1)

        try await waitUntil { !shared.isHidden }
        XCTAssertTrue(panes.allSatisfy(\.isHidden))
        XCTAssertFalse(shared.beforeView.debugContentsAnimating || shared.afterView.debugContentsAnimating)
        XCTAssertFalse(shared.frame.isEmpty)

        shared.beforeView.zoom(toFitMultiple: 2)
        let zoomed = shared.viewState
        XCTAssertFalse(zoomed.fit)
        XCTAssertFalse(panes[0].imageView.viewState.fit)

        // Upgrading from draft to full-res must keep the split view mounted without flashing parallel panes or fading.
        try await waitUntil { detailGates.count == 2 }
        detailGates.removeValue(forKey: "a")?.resume(returning: full)
        detailGates.removeValue(forKey: "b")?.resume(returning: full)
        try await waitUntil { shared.beforeView.currentImage === full && shared.afterView.currentImage === full }
        XCTAssertFalse(shared.isHidden)
        XCTAssertTrue(panes.allSatisfy(\.isHidden))
        XCTAssertEqual(shared.viewState.zoom, zoomed.zoom, accuracy: 0.01)
        XCTAssertFalse(shared.beforeView.debugContentsAnimating || shared.afterView.debugContentsAnimating)

        // Switching parallel -> split must not trigger a fade transition or leave shared with an empty frame.
        modeButtons[0].performClick(nil)
        XCTAssertTrue(shared.isHidden)
        XCTAssertTrue(panes.allSatisfy { !$0.isHidden })
        modeButtons[1].performClick(nil)
        XCTAssertFalse(shared.isHidden)
        XCTAssertFalse(shared.frame.isEmpty)
        XCTAssertFalse(shared.beforeView.debugContentsAnimating || shared.afterView.debugContentsAnimating)
    }

    @MainActor func testUnalignedDraftToFullResUpgradeNeverFlashesSplitBackdrop() async throws {
        _ = NSApplication.shared
        func striped(width: Int, height: Int, seed: Int) throws -> CGImage {
            let ctx = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                              bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            for stripe in 0..<64 {
                let x = CGFloat(stripe) * CGFloat(width) / 64
                let w = CGFloat(width) / 64
                let s = stripe + seed
                ctx.setFillColor(red: CGFloat((s * 37) % 256) / 255,
                                 green: CGFloat((s * 89) % 256) / 255,
                                 blue: CGFloat((s * 151) % 256) / 255, alpha: 1)
                ctx.fill(CGRect(x: x, y: 0, width: w, height: CGFloat(height)))
            }
            return try XCTUnwrap(ctx.makeImage())
        }

        let draftA = try striped(width: 1536, height: 1152, seed: 1)
        let draftB = try striped(width: 1536, height: 1152, seed: 29)
        let fullA = try striped(width: 2048, height: 1536, seed: 1)
        let fullB = try striped(width: 2048, height: 1536, seed: 29)
        let view = CleanupComparisonView(frame: NSRect(x: 0, y: 0, width: 960, height: 640))
        let panes = view.subviews.flatMap(\.subviews).compactMap { $0 as? ComparePane }
        let shared = try XCTUnwrap(view.subviews.compactMap { $0 as? EpiczBeforeAfterView }.first)

        var detailGates = [String: CheckedContinuation<CGImage?, Never>]()
        var seededDrafts = Set<String>()
        var items = [
            CleanupComparisonItem(id: "a", title: "a.jpg", detail: "2048 × 1536", crop: nil, sourceLongEdge: 2048),
            CleanupComparisonItem(id: "b", title: "b.jpg", detail: "2048 × 1536", crop: nil, sourceLongEdge: 2048),
        ]
        view.previewKey = { CleanupKey(id: $0, version: "1") }
        view.upcoming = { ["a", "b"] }
        let seed = CleanupComparisonItem(id: "seed", title: "seed.jpg", detail: "2048 × 1536", crop: nil, sourceLongEdge: 2048)
        view.show([seed], selected: []) { id, pixels in
            if pixels == 1536 {
                seededDrafts.insert(id)
                return id == "a" ? draftA : draftB
            }
            return fullA
        }
        try await waitUntil { seededDrafts == ["a", "b"] && panes[0].imageView.currentImage === fullA }
        await Task.yield()

        // 1. Even with preferSplit == true, once drafts resolve as unaligned, upgrading
        //    full-res A and full-res B must never hide parallel panes (no double black flash).
        items[0].suggested = true
        view.show(items, selected: [], preferSplit: true) { id, pixels in
            if pixels == 1536 { return id == "a" ? draftA : draftB }
            return await withCheckedContinuation { detailGates[id] = $0 }
        }
        defer { detailGates.values.forEach { $0.resume(returning: nil) }; view.clear() }

        try await waitUntil { panes.allSatisfy { !$0.isHidden } && detailGates.count == 2 }
        XCTAssertTrue(shared.isHidden)

        detailGates.removeValue(forKey: "a")?.resume(returning: fullA)
        try await waitUntil { panes[0].imageView.currentImage === fullA }
        XCTAssertTrue(panes.allSatisfy { !$0.isHidden }, "full-res A arrival must not hide parallel panes")
        XCTAssertTrue(shared.isHidden)

        detailGates.removeValue(forKey: "b")?.resume(returning: fullB)
        try await waitUntil { panes[1].imageView.currentImage === fullB }
        XCTAssertTrue(panes.allSatisfy { !$0.isHidden }, "full-res B arrival must not hide parallel panes")
        XCTAssertTrue(shared.isHidden)

        // 2. With preferSplit == false (similar bursts), parallel panes appear immediately on show().
        view.show(items, selected: [], preferSplit: false) { id, pixels in
            if pixels == 1536 { return id == "a" ? draftA : draftB }
            return await withCheckedContinuation { detailGates[id] = $0 }
        }
        XCTAssertTrue(panes.allSatisfy { !$0.isHidden }, "similar bursts must open directly in parallel panes without split backdrop")
        XCTAssertTrue(shared.isHidden)
    }
}
