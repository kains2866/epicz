import AppKit
import XCTest
@testable import CleanupCore
@testable import Flipic

final class CleanupComparisonTests: XCTestCase {
    @MainActor func testInheritedAndOrphanedKeepSourcesRespectScopeAndVersion() throws {
        let decisions = try CleanupDecisions(directory: nil)
        let inode = CleanupKey(id: "files:vol:12", version: "v1")
        let link = CleanupKey(id: inode.id + ":link:a", version: "v1")
        let other = CleanupKey(id: "files:vol:35", version: "v1")
        for (original, visible) in [(inode, link), (link, inode)] {
            try decisions.setDecision(.keepBoth, between: original, and: other)
            XCTAssertTrue(decisions.isKept(visible))
            func sources(_ key: CleanupKey, _ full: Bool) -> [CleanupKeptSource] {
                CleanupReviewState.keptSources(for: key, in: [], history: decisions.history, fullScope: full)
            }
            XCTAssertFalse(try XCTUnwrap(sources(visible, false).first).canRemove)
            XCTAssertTrue(sources(.init(id: visible.id, version: "v2"), true).isEmpty)
            let orphan = try XCTUnwrap(sources(visible, true).first)
            XCTAssertTrue(orphan.canRemove)
            XCTAssertNil(orphan.row)
            try decisions.remove(orphan.records)
            XCTAssertFalse(decisions.isKept(visible))
            try decisions.undo()
            XCTAssertTrue(decisions.isKept(visible))
            try decisions.remove(orphan.records)
        }
    }

    @MainActor func testKeepSourcesUseVersionAndBatchWithoutCountingPairsTwice() throws {
        let decisions = try CleanupDecisions(directory: nil)
        let keys = ["A", "B", "C", "D"].map { CleanupKey(id: $0, version: "1") }
        let photos = Dictionary(uniqueKeysWithValues: keys.map { key in
            (key.id, CleanupPhoto(key: key, file: nil, unit: nil, asset: nil, name: "same.jpg", pixels: .zero, date: nil))
        })
        try decisions.setDecision(.keepBoth, among: Array(keys.prefix(3)))
        try decisions.setDecision(.keepBoth, between: keys[1], and: keys[3])
        let batches = Dictionary(grouping: decisions.history) { $0.batchID ?? $0.id }
        let rows = batches.map { CleanupRow(id: $0.key.uuidString, ids: $0.value.flatMap(\.keys).map(\.id), title: "", records: $0.value) }
        let sources = CleanupReviewState.keptSources(for: keys[1], in: rows, history: decisions.history, fullScope: true).compactMap(\.row)
        XCTAssertEqual(sources.count, 2)
        XCTAssertEqual(CleanupReviewState.keptKeys(in: photos, decisions: decisions), Set(keys))
        XCTAssertTrue(CleanupReviewState.keptSources(for: .init(id: "B", version: "0"), in: rows, history: decisions.history, fullScope: true).isEmpty)
        for (i, row) in sources.enumerated() {
            try decisions.remove(row.records)
            XCTAssertEqual(decisions.isKept(keys[1]), i == 0)
        }
        try decisions.undo()
        XCTAssertTrue(decisions.isKept(keys[1]))
    }

    @MainActor func testPartialKeepBatchSeparatesVisiblePairsFromUnmatchedProtection() throws {
        let decisions = try CleanupDecisions(directory: nil)
        let keys = ["A", "B", "C"].map { CleanupKey(id: $0, version: "1") }
        try decisions.setDecision(.keepBoth, among: keys)
        let history = decisions.history
        let visible = try XCTUnwrap(history.first { !$0.keys.contains(keys[2]) })
        let row = CleanupRow(id: try XCTUnwrap(visible.batchID).uuidString, ids: ["A", "B"], title: "", records: [visible])
        func sources(_ full: Bool) -> [CleanupKeptSource] {
            CleanupReviewState.keptSources(for: keys[1], in: [row], history: decisions.history, fullScope: full)
        }
        XCTAssertEqual(sources(false).count, 2)
        XCTAssertFalse(sources(false).contains(where: \.canRemove))
        let missing = try XCTUnwrap(sources(true).first(where: \.canRemove))
        XCTAssertEqual(missing.records.map(\.keys), [[keys[1], keys[2]]])
        try decisions.remove(missing.records)
        XCTAssertTrue(decisions.isKept(keys[1]))
        XCTAssertEqual(sources(true).compactMap(\.row).map(\.id), [row.id])
        XCTAssertEqual(decisions.decision(keys[0], keys[2]), .keepBoth)
        try decisions.undo()
        XCTAssertEqual(Set(decisions.history), Set(history))
    }

    @MainActor func testOverlappingPairsNeverExtendTheFirstDecisionToTheThirdPhoto() throws {
        let photos = Dictionary(uniqueKeysWithValues: ["A", "B", "C"].map { id in
            (id, CleanupPhoto(key: .init(id: id, version: "1"), file: nil, unit: nil, asset: nil,
                              name: id, pixels: .zero, date: nil))
        })
        let a = photos["A"]!.key, b = photos["B"]!.key, c = photos["C"]!.key
        let matches = [CleanupMatch(a: "A", b: "B", evidence: nil, keeper: "B"),
                       CleanupMatch(a: "B", b: "C", evidence: nil, keeper: "B")]
        let decisions = try CleanupDecisions(directory: nil)
        func rows() -> [CleanupRow] { CleanupReviewState.matchRows(.similar, matches: matches, photos: photos, decisions: decisions) }
        XCTAssertEqual(rows().map(\.ids), [["A", "B"], ["B", "C"]])
        try decisions.setStaged(true, for: [b])
        XCTAssertTrue(rows().isEmpty)
        XCTAssertFalse(decisions.isStaged(c))
        try decisions.undo()
        try decisions.setStaged(true, for: [a])
        XCTAssertEqual(rows().map(\.ids), [["B", "C"]])
        XCTAssertFalse(decisions.isKept(b))
        try decisions.undo()
        for choice: CleanupPairDecision in [.later, .notSimilar, .keepBoth] {
            try decisions.setDecision(choice, between: a, and: b)
            XCTAssertEqual(rows().map(\.ids), [["B", "C"]])
            XCTAssertEqual(decisions.isKept(b), choice == .keepBoth)
            XCTAssertNil(decisions.decision(b, c))
            XCTAssertFalse(decisions.isKept(c))
            XCTAssertTrue(decisions.staged.isEmpty)
            try decisions.undo()
            XCTAssertEqual(rows().count, 2)
        }
    }

    @MainActor func testOnlyFullyProtectedComparisonsCanBePassedOver() throws {
        let decisions = try CleanupDecisions(directory: nil)
        let a = CleanupKey(id: "A", version: "1")
        let b = CleanupKey(id: "B", version: "1")
        let c = CleanupKey(id: "C", version: "1")
        let photos = Dictionary(uniqueKeysWithValues: [a, b, c].map { key in
            (key.id, CleanupPhoto(key: key, file: nil, unit: nil, asset: nil, name: key.id, pixels: .zero, date: nil))
        })
        let row = CleanupRow(id: "BC", ids: ["B", "C"], title: "")
        try decisions.setDecision(.keepBoth, between: a, and: b)
        XCTAssertFalse(row.fullyProtected(photos, missing: [], decisions: decisions))
        try decisions.setLocked(true, for: c)
        XCTAssertTrue(row.fullyProtected(photos, missing: [], decisions: decisions))
        XCTAssertFalse(row.fullyProtected(photos, missing: ["C"], decisions: decisions))
        XCTAssertNil(decisions.decision(b, c))
        try decisions.undo()
        XCTAssertFalse(row.fullyProtected(photos, missing: [], decisions: decisions))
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
        try decisions.setLocked(true, for: XCTUnwrap(photos["C"]?.key))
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
        try decisions.setLocked(true, for: photos["B"]!.key)
        func rows() -> [CleanupRow] {
            CleanupReviewState.matchRows(.visual, matches: matches, photos: photos, decisions: decisions)
        }
        XCTAssertEqual(rows().count, 2)
        XCTAssertEqual(rows().first { Set($0.ids) == ["A", "B", "C"] }?.keeper, "B")
        XCTAssertNil(rows().first { Set($0.ids) == ["A", "B", "C"] }?.keeperVotes, "The lock takes precedence over pair comparisons")
        XCTAssertEqual(rows().first { $0.ids == ["D", "C"] }?.keeperVotes, 1, "Only count comparisons in the displayed group")
        XCTAssertEqual(rows().first { $0.ids == ["D", "C"] }?.crop, crop)
        try decisions.setDecision(.later, between: photos["A"]!.key, and: photos["C"]!.key)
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
        let modes = try XCTUnwrap(view.subviews.compactMap { $0 as? NSSegmentedControl }.first { $0.label(forSegment: 0) == "A" })
        for segment in [0, 2, 1] {
            modes.selectedSegment = segment
            modes.sendAction(modes.action, to: modes.target)
            XCTAssertEqual(panels.map(\.isHidden), [segment == 2, segment == 0])
        }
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
        view.updateActions(["0": ["keep", "stage", "seen", "lock"], "3": ["keep", "stage", "seen", "lock"]])
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            view.appearance = NSAppearance(named: appearance)
            view.layoutSubtreeIfNeeded()
            for pane in panes {
                XCTAssertEqual(pane.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]), .darkAqua)
                XCTAssertFalse(pane.subviews.contains { $0 is NSVisualEffectView && !$0.isHidden })
                XCTAssertGreaterThan(pane.bounds.height, 100)
            }
            for side in 0...1 {
                let buttons = try ["keep", "stage", "seen", "lock"].map { try button($0, side) }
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
        try button("stage", 1).performClick(nil)
        try button("lock", 1).performClick(nil)
        XCTAssertEqual(actions, ["keep-0", "stage-3", "lock-3"])
        panes[1].imageView.zoomIn()
        view.togglePreview()
        let zoom = panes[1].imageView.viewState.zoom
        items[3] = .init(id: "3", title: "updated.jpg", detail: "4096 × 3072 · 5 MB", crop: nil, locked: true)
        view.refreshItems(items)
        view.updateActions(["3": ["unlock"]])
        view.layoutSubtreeIfNeeded()
        try button("unlock", 1).performClick(nil)
        XCTAssertEqual(actions.last, "unlock-3")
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
        view.show(group(2), selected: []) { _, _ in nil }
        let titles = ["keep": "Keep only this photo", "stage": "Add to pending deletion", "seen": "Mark as seen"]
        view.updateActions(["0": ["keep", "stage", "seen", "lock"]])
        let buttons = view.subviews.flatMap(\.subviews).compactMap { $0 as? NSButton }
        for (key, title) in titles {
            let button = try XCTUnwrap(buttons.first { $0.identifier?.rawValue == "cleanup.\(key).0" })
            button.title = title // XCTest runs without the application's localization bundle.
        }
        for width in [1408, 608] {
            view.setFrameSize(NSSize(width: width, height: 270))
            view.layoutSubtreeIfNeeded()
            for button in buttons where titles.values.contains(button.title) && !button.isHidden {
                if width == 1408 || button.title == titles["keep"] { XCTAssertNotEqual(button.imagePosition, .imageOnly) }
                if button.imagePosition != .imageOnly {
                    XCTAssertGreaterThan(button.frame.width, button.attributedTitle.size().width + 26, button.title)
                }
            }
        }
    }

    @MainActor func testPairTitlesAndCandidateImpactSurviveResizeAndNavigation() throws {
        _ = NSApplication.shared
        let view = CleanupComparisonView(frame: NSRect(x: 0, y: 0, width: 608, height: 300))
        let items = group(4)
        view.show(Array(items.prefix(2)), selected: ["0", "1"]) { _, _ in nil }
        view.layoutSubtreeIfNeeded()
        let children = view.subviews.flatMap(\.subviews)
        let buttons = children.compactMap { $0 as? NSButton }
        let checks = buttons.filter { $0.action == NSSelectorFromString("selectPhoto:") }
        XCTAssertEqual(checks.count, 2)
        XCTAssertTrue(checks.allSatisfy(\.isHidden))
        XCTAssertEqual(children.compactMap { $0 as? NSTextField }.filter { !$0.isHidden && $0.stringValue == items[0].title }.count, 2)
        view.show(items, selected: []) { _, _ in nil }
        view.keepImpact = { $0 == "2" ? 1 : 3 }
        view.updateActions(Dictionary(uniqueKeysWithValues: items.map { ($0.id, ["keep", "stage", "lock"]) }))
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
        XCTAssertTrue(keep.title.contains("1"), "The other two photos are protected, so this is not an exclusive keep")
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
        let staged = try XCTUnwrap(grid.item(at: IndexPath(item: 2, section: 0)))
        XCTAssertTrue(staged.view.accessibilityLabel()?.contains(cleanupText("pending")) == true)
        let click = try XCTUnwrap(grid.onClick)
        click(2, [])
        XCTAssertEqual(view.photoID(side: 1), "2")
        XCTAssertTrue(selections.isEmpty)
        click(2, .command)
        click(4, .shift)
        click(0, .command)
        XCTAssertEqual(selections, [["1", "2"], ["2", "3", "4"], ["0", "2", "3", "4"]])
        XCTAssertEqual(view.activeID, "0")
        XCTAssertEqual(view.photoID(side: 1), "4")
        XCTAssertTrue(staged.view.isAccessibilitySelected())
        view.moveCandidate(by: 1500)
        XCTAssertEqual(view.activeID, "1504")
        XCTAssertTrue(grid.visibleRect.intersects(try XCTUnwrap(grid.layoutAttributesForItem(at: IndexPath(item: 1504, section: 0))).frame))
        view.show(group(1), selected: []) { _, _ in nil }
        view.updateActions(["0": ["unstage", "seen"]])
        XCTAssertTrue(strip.isHidden)
        XCTAssertNil(view.photoID(side: 1))
        XCTAssertEqual(view.activeID, "0")
        let buttons = view.subviews.flatMap(\.subviews).compactMap { $0 as? NSButton }.filter { !$0.isHiddenOrHasHiddenAncestor }
        XCTAssertTrue(buttons.contains { $0.identifier?.rawValue == "cleanup.unstage.0" })
        XCTAssertTrue(buttons.contains { $0.identifier?.rawValue == "cleanup.seen.0" })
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
        items[2].locked = true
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

    @MainActor func testCardTargetsStayPutWhenLockOrScanChangesAvailability() throws {
        _ = NSApplication.shared
        let view = CleanupComparisonView(frame: NSRect(x: 0, y: 0, width: 608, height: 255))
        let items = group(3)
        var count = 2
        view.keepImpact = { _ in count }
        view.show(items, selected: []) { _, _ in nil }
        let actions = ["keep", "stage", "lock"]
        let panel = try XCTUnwrap(view.subviews.first { $0.subviews.contains { $0 is ComparePane } })
        let pane = try XCTUnwrap(panel.subviews.first { $0 is ComparePane })
        func frame(_ key: String) throws -> NSRect {
            try XCTUnwrap(panel.subviews.first { $0.identifier?.rawValue == "cleanup.\(key).0" && !$0.isHidden }).frame
        }
        for height in [255, 256] { // 195 and 196 pt panels straddle the detail-row breakpoint.
            view.setFrameSize(NSSize(width: 608, height: height))
            count = 2
            view.updateActions(["0": actions, "1": actions])
            view.layoutSubtreeIfNeeded()
            let keep = try frame("keep"), stage = try frame("stage"), lock = try frame("lock"), canvas = pane.frame
            count = 1
            view.updateActions(["0": ["keep", "stage", "lock"], "1": ["keep", "unlock"]])
            view.layoutSubtreeIfNeeded()
            XCTAssertEqual(try frame("keep"), keep)
            XCTAssertEqual(try frame("stage"), stage)
            view.updateActions(["0": ["keep", "unlock"], "1": actions])
            view.layoutSubtreeIfNeeded()
            XCTAssertEqual(try frame("unlock"), lock)
            XCTAssertEqual(try frame("keep"), keep)
            view.updateActions([:])
            view.layoutSubtreeIfNeeded()
            XCTAssertEqual(pane.frame, canvas)
        }
    }

    @MainActor func testUnavailableActionsStayVisibleWithoutRetargetingOrLeakingIntoHistory() throws {
        _ = NSApplication.shared
        let view = CleanupComparisonView(frame: NSRect(x: 0, y: 0, width: 608, height: 300))
        let items = group(3)
        view.show(items, selected: []) { _, _ in nil }
        let buttons = view.subviews.flatMap(\.subviews).compactMap { $0 as? NSButton }
        func button(_ key: String, _ side: Int) throws -> NSButton {
            try XCTUnwrap(buttons.first { $0.identifier?.rawValue == "cleanup.\(key).\(side)" })
        }
        var clicks = [String]()
        view.onAction = { clicks.append("\($0)-\($1)") }
        let actions = ["0": ["stage", "lock"], "1": ["keep", "unlock"], "2": ["keep", "lock"]]
        view.updateActions(actions)
        view.layoutSubtreeIfNeeded()
        let keep = try button("keep", 0), stage = try button("stage", 1)
        XCTAssertFalse(keep.isHidden || stage.isHidden)
        XCTAssertFalse(keep.isEnabled || stage.isEnabled)
        XCTAssertTrue(try button("stage", 0).isEnabled && button("keep", 1).isEnabled)
        let frames = [keep.frame, stage.frame]
        view.moveCandidate(by: 1)
        view.updateActions([:]) // A sync temporarily suspends all review commands.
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
        view.updateActions(["0": ["keep", "stage", "lock"], "2": ["keep", "stage", "lock"]])
        view.layoutSubtreeIfNeeded()
        XCTAssertEqual([keep.frame, stage.frame], frames)
        stage.performClick(nil)
        XCTAssertEqual(clicks, ["stage-2"])
        view.show(Array(items.prefix(2)), selected: []) { _, _ in nil }
        view.updateActions([:]) // History has no per-photo decisions.
        XCTAssertTrue(keep.isHidden && stage.isHidden)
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
}
