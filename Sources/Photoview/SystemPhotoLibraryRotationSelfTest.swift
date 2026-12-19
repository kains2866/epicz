#if DEBUG
import AppKit
import UniformTypeIdentifiers

@MainActor
enum SystemPhotoLibraryRotationSelfTest {
    private struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ message: String) { description = message }
    }

    static func run(in fixtures: URL) -> Int32 {
        let originalTarget = Straighten.saveTarget
        let originalReminder = Straighten.remindUnsaved
        defer {
            Straighten.saveTarget = originalTarget
            Straighten.remindUnsaved = originalReminder
        }
        var failures: Int32 = 0
        var cases: [(String, () throws -> Void)] = [
            ("save", { try staleReply(.alertFirstButtonReturn) }),
            ("discard", { try staleReply(.alertSecondButtonReturn) })
        ]
        for stage in Replacement.allCases {
            cases.append((stage.rawValue, { try samePath(stage) }))
        }
        for stage in PairChange.allCases {
            cases.append((stage.rawValue, { try pairedRotation(stage) }))
        }
        for edit in CopyEdit.allCases {
            for late in [false, true] {
                cases.append(("\(edit) \(late ? "during" : "before")", { try copyCollision(edit, late: late, fixtures: fixtures) }))
            }
        }
        for (name, test) in cases {
            do {
                try test()
                NSLog("LIBRARYROTATIONTEST ok %@", name)
            } catch {
                failures += 1
                NSLog("LIBRARYROTATIONTEST FAIL %@: %@", name, String(describing: error))
            }
        }
        NSLog("LIBRARYROTATIONTEST summary %d checks, %d failures", cases.count, failures)
        return failures
    }

    private enum CopyEdit: CaseIterable { case jpeg, png, heic, dng, crop, straighten, border, rawJPEG, rawFallback, staleSource }

    private static func copyCollision(_ edit: CopyEdit, late: Bool, fixtures: URL) throws {
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: directory) }
        let ext = edit == .dng ? "dng" : edit == .png ? "png" : edit == .heic ? "heic" : "jpg"
        let rawInput = [CopyEdit.dng, .rawJPEG, .rawFallback].contains(edit)
        let input = directory.appendingPathComponent("sample").appendingPathExtension(rawInput ? "dng" : ext)
        func raster(_ width: Int) throws -> Data {
            let type: UTType = edit == .heic ? .heic : edit == .png ? .png : .jpeg
            let data = NSMutableData()
            guard let context = CGContext(data: nil, width: width, height: 120, bitsPerComponent: 8, bytesPerRow: 0,
                                          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
                  let image = context.makeImage(),
                  let dest = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil) else { throw Failure("fixture") }
            CGImageDestinationAddImage(dest, image, nil)
            guard CGImageDestinationFinalize(dest) else { throw Failure("encode") }
            return data as Data
        }
        let original: Data, other: Data
        if rawInput {
            let raw = fixtures.appendingPathComponent("pair.dng").resolvingSymlinksInPath()
            guard RawPairSelfTest.contains(raw, in: fixtures) else { throw Failure("unsafe fixture") }
            original = try Data(contentsOf: raw)
            if edit == .dng {
                let rotated = directory.appendingPathComponent("other.dng")
                guard RawOrientation.write(url: raw, clockwiseTurns: 2, to: rotated) else { throw Failure("second DNG") }
                other = try Data(contentsOf: rotated)
                try fm.removeItem(at: rotated)
            } else { other = try raster(240) }
        } else {
            original = try raster(180)
            other = try raster(240)
        }
        try original.write(to: input)
        let candidate = Straighten.copyURL(for: input, ext: ext, cropped: edit == .crop, border: edit == .border)
        let previous = Straighten.profile
        defer { Straighten.profile = previous }
        var inserted = false
        var forcedFallback = false
        func insert() { inserted = (try? other.write(to: candidate, options: .withoutOverwriting)) != nil }
        if !late { insert() }
        Straighten.profile = { label, _ in
            guard label == "rotation.willPublish" else { return }
            if edit == .rawFallback && !forcedFallback {
                // Lose the RAW staging file so save has to publish a fallback JPEG.
                if let file = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
                    .first(where: { $0.lastPathComponent.hasPrefix(".flipic-rotate-") }) {
                    forcedFallback = (try? fm.removeItem(at: file)) != nil
                }
                return
            }
            if !inserted { insert() }
            if edit == .staleSource { try? other.write(to: input, options: .atomic) }
        }
        let size = CGSize(width: 180, height: 120)
        let crop = Straighten.CropSpec(crop: .init(center: .zero, size: CGSize(width: 90, height: 60)), space: size)
        let turns = [CopyEdit.crop, .straighten, .border].contains(edit) ? 0 : 1
        let result = Straighten.save(url: input, quarterTurns: turns, degrees: edit == .straighten ? 2.5 : 0,
                                     crop: edit == .crop ? crop : nil, overwrite: false, maxLongEdge: edit == .rawJPEG ? 256 : nil,
                                     border: edit == .border ? BorderSpec() : nil, source: edit == .border ? nil : Straighten.SaveSource(input))
        if edit == .staleSource {
            guard inserted, result.result == .failed, result.url == nil, result.error == RawFileSafety.unverifiedMessage,
                  try Data(contentsOf: input) == other, try Data(contentsOf: candidate) == other,
                  Set(try fm.contentsOfDirectory(atPath: directory.path)) == [input.lastPathComponent, candidate.lastPathComponent]
            else { throw Failure("failed save changed files or leaked staging") }
            return
        }
        guard inserted, try Data(contentsOf: input) == original, try Data(contentsOf: candidate) == other else {
            throw Failure("input or competing file changed")
        }
        guard result.result != .failed, let saved = result.url, saved != candidate, saved.pathExtension == ext,
              let output = ImageLoader.decodedFull(url: saved),
              Set(try fm.contentsOfDirectory(atPath: directory.path)) == [input.lastPathComponent, candidate.lastPathComponent, saved.lastPathComponent]
        else { throw Failure("missing output or leftover temporary file") }
        let edited: Bool
        switch edit {
        case .crop: edited = output.width == 90 && output.height == 60
        case .straighten: edited = CGSize(width: output.width, height: output.height) == Straighten.outputSize(turned: size, degrees: 2.5, crop: nil)
        case .border: edited = output.width > 180 && output.height > 120
        case .dng: edited = RawOrientation.fileOrientation(saved) == 3 && result.result == .lossless
        case .rawJPEG: edited = max(output.width, output.height) == 256 && result.result == .reencoded
        case .rawFallback: edited = forcedFallback && output.width == 768 && output.height == 512 && result.result == .reencoded
        default: edited = output.width == 120 && output.height == 180
        }
        guard edited else { throw Failure("unexpected edit \(output.width) × \(output.height)") }
    }

    private static func wait(_ message: String, until ready: () -> Bool) throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        while !ready() {
            guard ProcessInfo.processInfo.systemUptime < deadline else { throw Failure(message) }
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
        }
    }

    private static func fixture(in directory: URL, name: String, width: Int, type: NSBitmapImageRep.FileType = .png) throws -> URL {
        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: 16,
                                            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                            isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0,
                                            bitsPerPixel: 0),
              let bytes = bitmap.representation(using: type, properties: [:]) else { throw Failure("encode fixture") }
        let file = directory.appendingPathComponent(name)
        try bytes.write(to: file)
        return file
    }

    private static func suppressionButton(in view: NSView) -> NSButton? {
        if let button = view as? NSButton, button.title == L10n.t("rot.unsaved.dontAsk", "以后不再提醒") {
            return button
        }
        for child in view.subviews {
            if let button = suppressionButton(in: child) { return button }
        }
        return nil
    }

    private enum Replacement: String, CaseIterable {
        case firstPrompt, overwritePrompt, retargetedLink, afterEncoding, unchanged, unchangedLink
    }

    // Minimal TIFF IFD with one orientation field for lossless RAW rotation.
    private static let rawBytes = Data([0x49, 0x49, 42, 0, 8, 0, 0, 0, 1, 0,
                                        0x12, 1, 3, 0, 1, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0])

    private enum PairChange: String, CaseIterable {
        case firstSheetPartner, overwriteSheetPartner, publishingPartner, publishingJPEGPartner, unchangedPair, legacyWithoutSource
    }

    private static func pairedRotation(_ stage: PairChange) throws {
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: directory) }
        let jpg = try fixture(in: directory, name: "pair.jpg", width: 24, type: .jpeg)
        let raw = jpg.deletingPathExtension().appendingPathExtension("dng")
        try rawBytes.write(to: raw)
        if stage == .publishingJPEGPartner {
            guard let source = Straighten.SaveSource(raw, pairedPartners: [jpg]) else { throw Failure("missing RAW snapshot") }
            let other = try fixture(in: directory, name: "other.jpg", width: 40, type: .jpeg)
            let replacement = try Data(contentsOf: other)
            let oldProfile = Straighten.profile
            defer { Straighten.profile = oldProfile }
            var replaced = false
            Straighten.profile = { label, _ in
                if label == "rotation.willPublish", RawOrientation.fileOrientation(raw) == 6 {
                    replaced = (try? replacement.write(to: jpg, options: .atomic)) != nil
                }
            }
            let result = Straighten.save(url: raw, quarterTurns: 1, degrees: 0, overwrite: true, source: source)
            guard replaced, result.result == .lossless, result.syncedPartners.isEmpty,
                  try Data(contentsOf: jpg) == replacement else { throw Failure("late JPEG replacement was not preserved") }
            return
        }
        if stage == .legacyWithoutSource {
            // The path-based API is also used without a user confirmation snapshot.
            let result = Straighten.save(url: raw, quarterTurns: 1, degrees: 0, overwrite: true, pairedPartners: [jpg])
            guard result.syncedPartners == [jpg], RawOrientation.fileOrientation(raw) == 6,
                  ImageLoader.decodedFull(url: jpg)?.width == 16 else { throw Failure("legacy RAW/JPG save changed") }
            return
        }

        let replacement = rawBytes + Data([0x42]) // Still rotatable, distinguishable from the approved RAW.
        Straighten.saveTarget = .ask
        Straighten.remindUnsaved = true
        let host = ViewerWindowController()
        defer { host.close() }
        host.showWindow(nil)
        guard let window = host.window, let viewer = host.contentViewController as? ViewerViewController else {
            throw Failure("missing folder viewer")
        }
        host.open(jpg)
        try wait("JPEG did not load") { viewer.imageView.debugImage?.width == 24 }
        viewer.rotateCW(nil)
        var proceeded = false
        viewer.prepareToLeaveForLibrary { proceeded = true }
        guard let first = window.attachedSheet else { throw Failure("missing first confirmation") }
        if stage == .firstSheetPartner { try replacement.write(to: raw, options: .atomic) }
        window.endSheet(first, returnCode: .alertFirstButtonReturn)
        try wait("missing overwrite confirmation") { window.attachedSheet != nil && window.attachedSheet !== first }
        guard let second = window.attachedSheet else { throw Failure("missing overwrite sheet") }
        if stage == .overwriteSheetPartner { try replacement.write(to: raw, options: .atomic) }

        let oldProfile = Straighten.profile
        defer { Straighten.profile = oldProfile }
        let replaced = DispatchSemaphore(value: 0)
        if stage == .publishingPartner {
            Straighten.profile = { label, _ in
                // Only the companion reaches publication with the new primary already on disk.
                if label == "rotation.willPublish", ImageLoader.decodedFull(url: jpg)?.width == 16,
                   (try? replacement.write(to: raw, options: .atomic)) != nil { replaced.signal() }
            }
        }
        window.endSheet(second, returnCode: .alertFirstButtonReturn)
        try wait("primary save did not complete") { proceeded && !viewer.isProcessing }
        guard ImageLoader.decodedFull(url: jpg)?.width == 16 else { throw Failure("primary JPEG was not rotated") }
        if stage == .publishingPartner, replaced.wait(timeout: .now()) != .success {
            throw Failure("fixture missed companion publication")
        }
        if stage == .unchangedPair {
            guard RawOrientation.fileOrientation(raw) == 6 else { throw Failure("unchanged companion did not rotate") }
        } else {
            guard try Data(contentsOf: raw) == replacement else { throw Failure("replacement companion was overwritten") }
        }
    }

    private static func samePath(_ stage: Replacement) throws {
        let files = FileManager.default
        let directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: directory) }
        let a = try fixture(in: directory, name: "A.png", width: 24)
        let b = try fixture(in: directory, name: "B.png", width: 40)
        let original = try Data(contentsOf: a)
        let replacement = try Data(contentsOf: b)
        let selected: URL
        if stage == .retargetedLink || stage == .unchangedLink {
            selected = directory.appendingPathComponent("link.png")
            try files.createSymbolicLink(at: selected, withDestinationURL: a)
        } else {
            selected = a
        }
        let raw = selected.deletingPathExtension().appendingPathExtension("dng")
        if stage == .unchanged {
            try rawBytes.write(to: raw)
        }
        let sidecar = selected.deletingPathExtension().appendingPathExtension("xmp")
        let sidecarBytes = Data("fixture sidecar".utf8)
        try sidecarBytes.write(to: sidecar)

        Straighten.saveTarget = .ask
        Straighten.remindUnsaved = true
        let host = ViewerWindowController()
        defer { host.close() }
        host.showWindow(nil)
        guard let viewer = host.contentViewController as? ViewerViewController, let window = host.window else {
            throw Failure("missing folder viewer")
        }
        host.open(selected)
        try wait("A did not load") { viewer.imageView.debugImage?.width == 24 }
        viewer.rotateCW(nil)
        if stage == .afterEncoding {
            viewer.imageView.beginCrop()
            viewer.imageView.setStraighten(degrees: 3)
            viewer.imageView.endCrop(apply: true)
            guard viewer.imageView.fineDegrees == 3 else { throw Failure("fixture did not enter the re-encode path") }
        }
        var proceeded = false
        viewer.prepareToLeaveForLibrary { proceeded = true }
        guard let first = window.attachedSheet else { throw Failure("missing first prompt") }

        if stage == .firstPrompt {
            try replacement.write(to: selected, options: .atomic)
            Straighten.saveTarget = .overwrite
        }
        let replacedAfterEncode = DispatchSemaphore(value: 0)
        let oldProfile = Straighten.profile
        defer { Straighten.profile = oldProfile }
        if stage == .afterEncoding {
            Straighten.profile = { label, _ in
                if label == "4b.encode", (try? replacement.write(to: selected, options: .atomic)) != nil {
                    replacedAfterEncode.signal()
                }
            }
        }
        window.endSheet(first, returnCode: .alertFirstButtonReturn)
        if stage != .firstPrompt {
            try wait("missing overwrite prompt") { window.attachedSheet != nil && window.attachedSheet !== first }
            guard let second = window.attachedSheet else { throw Failure("missing second sheet") }
            if stage == .overwritePrompt { try replacement.write(to: selected, options: .atomic) }
            if stage == .retargetedLink {
                let next = directory.appendingPathComponent("next-link")
                try files.createSymbolicLink(at: next, withDestinationURL: b)
                guard rename(next.path, selected.path) == 0 else { throw Failure("could not replace test symlink") }
            }
            window.endSheet(second, returnCode: .alertFirstButtonReturn)
        }
        try wait("save did not settle") { window.attachedSheet == nil && !viewer.isProcessing }
        var drained = false
        DispatchQueue.main.async { drained = true }
        try wait("confirmation did not drain") { drained && !viewer.isProcessing }
        if stage == .afterEncoding, replacedAfterEncode.wait(timeout: .now()) != .success {
            throw Failure("fixture did not replace the source after encoding")
        }
        let final = try Data(contentsOf: selected)
        if stage == .unchanged || stage == .unchangedLink {
            guard proceeded, final != original, let rotated = ImageLoader.decodedFull(url: selected),
                  rotated.width == 16, rotated.height == 24 else { throw Failure("ordinary overwrite did not rotate A") }
        } else {
            guard !proceeded, final == replacement else { throw Failure("stale save proceeded or changed the replacement") }
        }
        if stage == .retargetedLink {
            guard try files.destinationOfSymbolicLink(atPath: selected.path) == b.path,
                  try Data(contentsOf: a) == original else { throw Failure("link or original target changed") }
        }
        if stage == .unchanged, RawOrientation.fileOrientation(raw) != 6 {
            throw Failure("matching RAW companion did not rotate with A")
        }
        guard try Data(contentsOf: sidecar) == sidecarBytes else { throw Failure("sidecar changed") }
    }

    private static func staleReply(_ response: NSApplication.ModalResponse) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let a = try fixture(in: directory, name: "A.png", width: 24)
        let b = try fixture(in: directory, name: "B.png", width: 40)
        let originalA = try Data(contentsOf: a)
        let originalB = try Data(contentsOf: b)

        Straighten.saveTarget = .ask
        Straighten.remindUnsaved = true
        let host = ViewerWindowController()
        defer { host.close() }
        host.showWindow(nil)
        guard let window = host.window, let viewer = host.contentViewController as? ViewerViewController else {
            throw Failure("missing folder viewer")
        }
        host.open(a)
        try wait("A did not load") { viewer.imageView.debugImage?.width == 24 }
        viewer.rotateCW(nil)
        var proceeded = false
        viewer.prepareToLeaveForLibrary { proceeded = true }
        guard !proceeded, let sheet = window.attachedSheet,
              let checkbox = sheet.contentView.flatMap(suppressionButton) else { throw Failure("missing A prompt") }
        checkbox.state = .on

        let generation = viewer.folderGeneration
        host.open(b) // Finder can open a file in this same controller while A's sheet is pending.
        try wait("B did not load behind A's sheet") {
            viewer.folderGeneration != generation && viewer.imageView.debugImage?.width == 40
        }
        viewer.rotateCCW(nil)
        guard !viewer.imageView.hasPendingRotation, window.attachedSheet === sheet else {
            throw Failure("viewer rotation must not operate behind A's prompt")
        }
        // Inject the new source's edit directly so the stale reply still has a real edit to protect.
        viewer.imageView.rotate(clockwise: -1)
        let turns = viewer.imageView.rotationTurns
        guard viewer.imageView.hasPendingRotation, window.attachedSheet === sheet else {
            throw Failure("B must have an unsaved edit when answering A")
        }
        // Select overwrite only after rotating B. A stale Save now has a concrete write target.
        Straighten.saveTarget = .overwrite
        window.endSheet(sheet, returnCode: response)
        try wait("old prompt or save still in progress") { window.attachedSheet == nil && !viewer.isProcessing }
        var drained = false
        DispatchQueue.main.async { drained = true }
        try wait("sheet callback did not drain") { drained && !viewer.isProcessing }

        let unchangedA = try Data(contentsOf: a) == originalA
        let unchangedB = try Data(contentsOf: b) == originalB
        let stillSelected = host.currentPhotoURL?.resolvingSymlinksInPath() == b.resolvingSymlinksInPath()
        let keptEdit = viewer.imageView.hasPendingRotation && viewer.imageView.rotationTurns == turns
        guard unchangedA, unchangedB, stillSelected, keptEdit, !proceeded, Straighten.remindUnsaved else {
            throw Failure("A unchanged=\(unchangedA), B unchanged=\(unchangedB), selected B=\(stillSelected), " +
                          "kept B edit=\(keptEdit), proceeded=\(proceeded), remind=\(Straighten.remindUnsaved)")
        }

        // The stale reply must also release the prompt lock: B can still discard its own edit.
        Straighten.saveTarget = .ask
        var discardedB = false
        viewer.prepareToLeaveForLibrary { discardedB = true }
        guard let fresh = window.attachedSheet, fresh !== sheet else { throw Failure("missing B prompt") }
        window.endSheet(fresh, returnCode: .alertSecondButtonReturn)
        try wait("B's own discard did not complete") { discardedB && !viewer.imageView.hasPendingRotation }
    }
}
#endif
