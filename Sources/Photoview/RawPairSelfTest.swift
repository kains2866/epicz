#if DEBUG
import AppKit
import Darwin

enum RawPairSelfTest {
    static let bundlePrefix = "io.github.kains2866.epicz.rawpair-test."
    static let requestedFixtures: URL? = {
        let args = CommandLine.arguments
        guard let index = args.firstIndex(where: { $0 == "--rawpairtest" || $0 == "--cleanup-mutation-test" }) else { return nil }
        guard args.indices.contains(index + 1), let fixtures = isolatedFixtures(at: args[index + 1]) else {
            fputs("RAWPAIR refused: requires quiet mode, a unique test bundle ID, and fixtures inside an isolated temporary app home.\n", stderr)
            exit(2)
        }
        return fixtures
    }()

    static func isolatedFixtures(at path: String) -> URL? {
        guard QuietTest.on, let identifier = Bundle.main.bundleIdentifier, identifier.hasPrefix(bundlePrefix),
              UUID(uuidString: String(identifier.dropFirst(bundlePrefix.count))) != nil,
              let configuredHome = ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"], configuredHome.hasPrefix("/"),
              path.hasPrefix("/") else { return nil }
        let home = canonical(configuredHome)
        guard home == canonical(NSHomeDirectory()), let temporary = userTemporaryDirectory(),
              contains(home, in: temporary) || contains(home, in: canonical("/private/tmp")),
              let account = getpwuid(getuid()), home != canonical(String(cString: account.pointee.pw_dir)),
              isolatedWritePath(TrashLedger.fileURL, in: home),
              isolatedWritePath(RawRestoreJournal.fileURL, in: home),
              isolatedWritePath(RawRestoreJournal.lockURL, in: home),
              isolatedWritePath(home.appendingPathComponent("Library/Preferences/\(identifier).plist"), in: home)
        else { return nil }
        let fixtures = canonical(path)
        guard contains(fixtures, in: home),
              (try? fixtures.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        else { return nil }
        return fixtures
    }

    static func contains(_ child: URL, in parent: URL) -> Bool {
        child.pathComponents.count > parent.pathComponents.count
            && child.pathComponents.starts(with: parent.pathComponents)
    }

    static func trashFixture(_ file: URL, within fixtures: URL) -> URL? {
        let fm = FileManager.default
        let destination = fixtures.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let original = file.resolvingSymlinksInPath().standardizedFileURL
        guard contains(original, in: fixtures),
              (try? fm.createDirectory(at: destination, withIntermediateDirectories: false)) != nil
        else { return nil }
        let moved = destination.appendingPathComponent(file.lastPathComponent)
        return (try? fm.moveItem(at: original, to: moved)) != nil ? moved : nil
    }

    static func canonical(_ path: String) -> URL {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL
    }

    private static func isolatedWritePath(_ url: URL, in home: URL) -> Bool {
        let standardized = url.standardizedFileURL
        guard contains(standardized.resolvingSymlinksInPath(), in: home) else { return false }
        var relative = standardized.pathComponents.dropFirst(home.pathComponents.count)
        if !standardized.pathComponents.starts(with: home.pathComponents) {
            relative = standardized.resolvingSymlinksInPath().pathComponents.dropFirst(home.pathComponents.count)
        }
        var path = home
        for component in relative {
            path.appendPathComponent(component)
            if (try? path.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true { return false }
        }
        return true
    }

    private static func userTemporaryDirectory() -> URL? {
        let length = confstr(_CS_DARWIN_USER_TEMP_DIR, nil, 0)
        guard length > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: length)
        guard confstr(_CS_DARWIN_USER_TEMP_DIR, &buffer, length) == length else { return nil }
        return canonical(String(cString: buffer))
    }
}

extension ViewerViewController {
    @MainActor
    func runRawPairTest(in root: URL, app: AppDelegate) async -> Int32 {
        let defaults = UserDefaults.standard
        let mergeKey = "mergeRawJPEG"
        let keys = [mergeKey, "showRecents", "customShortcuts", "exportFolderMoves", "openInSameWindow"]
        let saved = keys.map { ($0, defaults.object(forKey: $0)) }
        defer { for (key, value) in saved { defaults.set(value, forKey: key) } }
        defaults.removeObject(forKey: mergeKey)
        defaults.removeObject(forKey: "customShortcuts")
        defaults.set(false, forKey: "showRecents")
        defaults.set(true, forKey: "openInSameWindow")

        var checks = 0, failures = 0
        func check(_ condition: Bool, _ message: String) {
            checks += 1
            if !condition { failures += 1 }
            print("RAWPAIR \(condition ? "ok  " : "FAIL") \(message)")
        }
        func finish() -> Int32 {
            print("RAWPAIR summary checks=\(checks) failures=\(failures)")
            return failures == 0 ? 0 : 1
        }
        func replaceBeforeQueuedOperation(_ file: URL, replacement: Data, in viewer: ViewerViewController,
                                          start: () -> Void) throws {
            let pause = DispatchSemaphore(value: 0)
            viewer.ratingQueue.async { pause.wait() }
            defer { pause.signal() }
            start()
            try fm.moveItem(at: file, to: file.appendingPathExtension("original"))
            try replacement.write(to: file)
        }
        func waitFor(attempts: Int = 120, _ condition: () -> Bool) async -> Bool {
            for _ in 0..<attempts {
                if condition() { return true }
                try? await Task.sleep(nanoseconds: 25_000_000)
            }
            return false
        }
        let dir = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let fm = FileManager.default
        func url(_ name: String) -> URL { dir.appendingPathComponent(name).standardizedFileURL }
        let fixtureNames = ["pair.JPEG", "pair.ARW", "pair.png", "multi.cr2", "multi.nef", "multi.jpg",
                            "twice.dng", "twice.jpg", "twice.jpeg", "alt.nef", "alt.jpg", "alt.jpe", "solo.jpg"]
        let jpeg = NSImage(size: NSSize(width: 3600, height: 2400), flipped: false) { rect in
            NSColor.systemBlue.setFill()
            rect.fill()
            return true
        }
        guard let tiff = jpeg.tiffRepresentation, let bitmap = NSBitmapImageRep(data: tiff),
              let data = bitmap.representation(using: .jpeg, properties: [:]) else {
            check(false, "create synthetic JPEG payload")
            return finish()
        }
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            for name in fixtureNames { try data.write(to: url(name)) }
        } catch {
            check(false, "create synthetic fixtures: \(error)")
            return finish()
        }
        let jpg = url("pair.JPEG"), raw = url("pair.ARW")
        func visible() -> Set<String> { Set(folder.items.map(\.url.lastPathComponent)) }

        open(url: dir)
        check(visible() == Set(fixtureNames), "fresh preference shows all \(fixtureNames.count) files")
        check(ShortcutAction.switchPair.isAvailable && ShortcutAction.switchPair.defaultCombo?.chars == "v",
              "the standard build exposes the V shortcut")
        toggleRawJPEGMerge(nil)
        check(defaults.bool(forKey: mergeKey), "View menu action persists the preference")
        let reopened = FolderModel()
        reopened.open(url: dir)
        check(reopened.count == fixtureNames.count - 1, "a second folder model reads the saved preference")
        check(visible() == Set(fixtureNames).subtracting(["pair.ARW"]), "only the unique pair is merged, with JPEG first")
        check(reopened.pairPartner(of: url("alt.jpg")) == nil, "an existing .jpe makes the same-stem JPG and RAW ambiguous")

        let solo = url("solo.jpg")
        app.application(NSApp, open: [solo, raw])
        check(Set(app.activeViewer?.stripPicked ?? []) == [solo, raw],
              "Finder multi-open keeps an explicitly selected RAW when it is not the first file")
        app.application(NSApp, open: [solo, raw, jpg])
        check(app.activeViewer?.stripPicked.count == 2, "Finder multi-open selects both formats in one slot")
        app.application(NSApp, open: [raw])
        guard let opened = app.activeViewer else {
            check(false, "Finder open produced a viewer")
            return finish()
        }
        check(opened.folder.current?.url == raw && opened.folder.count == fixtureNames.count - 1,
              "explicit RAW opens the RAW in the merged slot")
        let slot = opened.folder.index
        let rawLoaded = await waitFor { opened.folder.current?.pixelSize != nil }
        check(rawLoaded, "RAW fixture loads through the viewer")
        opened.imageView.applyViewState(.init(fit: false, zoom: 3.0, center: CGPoint(x: 0.57, y: 0.42)))
        let before = opened.imageView.viewState
        func pressV() {
            if let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                            windowNumber: opened.view.window?.windowNumber ?? 0,
                                            context: nil, characters: "v", charactersIgnoringModifiers: "v",
                                            isARepeat: false, keyCode: 9) {
                opened.imageView.keyDown(with: event)
            }
        }
        pressV()
        check(opened.folder.current?.url == jpg && opened.folder.index == slot, "V switches to JPEG without changing the slot")
        let preservedZoom = await waitFor {
            let after = opened.imageView.viewState
            return opened.folder.current?.pixelSize != nil && !after.fit && abs(after.zoom - before.zoom) < 0.01
                && abs(after.center.x - before.center.x) < 0.01 && abs(after.center.y - before.center.y) < 0.01
        }
        check(!before.fit && preservedZoom, "V preserves relative zoom and normalized pan through decode")
        pressV()
        check(opened.folder.current?.url == raw && opened.folder.index == slot, "V switches back to RAW in the same slot")
        opened.toggleRawJPEGMerge(nil)
        check(!defaults.bool(forKey: mergeKey) && opened.folder.count == fixtureNames.count
              && opened.folder.current?.url == raw, "turning merge off restores separate rows and keeps the active RAW")
        opened.toggleRawJPEGMerge(nil)
        check(opened.folder.current?.url == raw && opened.folder.count == fixtureNames.count - 1,
              "turning merge on preserves the current RAW")
        let cleanupUnits = opened.folder.cleanupUnits()
        check(cleanupUnits.count == fixtureNames.count - 1 && cleanupUnits.first { $0.primary == jpg }?.companions == [raw]
              && cleanupUnits.first { $0.primary == url("multi.jpg") }?.companions == [],
              "cleanup uses the same unique pair and keeps ambiguous RAW files separate")

        let sidecar = url("pair.XMP")
        let sidecarText = """
            <x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
            <rdf:Description xmlns:xmp="http://ns.adobe.com/xap/1.0/" xmlns:dc="http://purl.org/dc/elements/1.1/" xmp:Rating="2">
            <dc:description>Preserve this metadata</dc:description></rdf:Description></rdf:RDF></x:xmpmeta>
            """
        let extraJPEG = url("pair.jpg")
        do {
            let metadataDir = dir.appendingPathComponent("metadata", isDirectory: true)
            try fm.createDirectory(at: metadataDir, withIntermediateDirectories: true)
            let metadataRAW = metadataDir.appendingPathComponent("capture.ARW")
            let metadataXMP = metadataDir.appendingPathComponent("capture.xmp")
            try data.write(to: metadataRAW)
            let xml = "<?xml version=\"1.0\" encoding=\"UTF-16\"?>\n" + sidecarText
            guard let utf16 = xml.data(using: .utf16) else { return 1 }
            try utf16.write(to: metadataXMP)
            let utf16Rated = Rating.write(5, to: metadataRAW)
            let afterRating = try Data(contentsOf: metadataXMP)
            check(!utf16Rated && afterRating == utf16
                  || utf16Rated && (String(data: afterRating, encoding: .utf16)?.contains("Preserve this metadata") == true)
                      && Rating.read(metadataRAW) == 5,
                  "UTF-16 rating preserves existing metadata and encoding, or refuses without changing bytes")
            try utf16.write(to: metadataXMP)
            let utf16Labeled = Rating.writeLabel(.red, to: metadataRAW)
            let afterLabel = try Data(contentsOf: metadataXMP)
            check(!utf16Labeled && afterLabel == utf16
                  || utf16Labeled && (String(data: afterLabel, encoding: .utf16)?.contains("Preserve this metadata") == true)
                      && Rating.readLabel(metadataRAW) == .red,
                  "UTF-16 label preserves existing metadata and encoding, or refuses without changing bytes")
            let opaque = Data([0xFF, 0x80, 0x00])
            try opaque.write(to: metadataXMP)
            let rejected = !Rating.write(2, to: metadataRAW) && !Rating.writeLabel(.red, to: metadataRAW)
            check(rejected && (try? Data(contentsOf: metadataXMP)) == opaque, "unreadable XMP stays byte-identical")
            let invalid = Data("<rdf:Description xmp:Rating=\"1\">".utf8)
            try invalid.write(to: metadataXMP)
            let invalidRejected = !Rating.write(2, to: metadataRAW) && !Rating.writeLabel(.red, to: metadataRAW)
            check(invalidRejected && (try? Data(contentsOf: metadataXMP)) == invalid, "malformed XMP stays byte-identical")

            let caption = #"<dc:description><![CDATA[xmp:Rating="1" xmp:Label="Red" <xmp:Rating>1</xmp:Rating>]]></dc:description>"#
            let cdata = sidecarText
                .replacingOccurrences(of: #" xmp:Rating="2""#, with: "")
                .replacingOccurrences(of: "<dc:description>Preserve this metadata</dc:description>",
                                      with: caption + "<xmp:Rating>2</xmp:Rating><xmp:Label>Red</xmp:Label>")
            try Data(cdata.utf8).write(to: metadataXMP)
            let captionRated = Rating.write(5, to: metadataRAW)
            let afterCaptionRating = try Data(contentsOf: metadataXMP)
            check(captionRated && afterCaptionRating == Data(cdata.replacingOccurrences(
                of: "</dc:description><xmp:Rating>2", with: "</dc:description><xmp:Rating>5").utf8)
                && Rating.read(metadataRAW) == 5
                || !captionRated && afterCaptionRating == Data(cdata.utf8),
                  "rating changes only the RDF property and preserves caption CDATA, or refuses byte-identically")
            try Data(cdata.utf8).write(to: metadataXMP)
            let captionCleared = Rating.writeLabel(nil, to: metadataRAW)
            let afterCaptionLabel = try Data(contentsOf: metadataXMP)
            check(captionCleared && afterCaptionLabel == Data(cdata.replacingOccurrences(
                of: "<xmp:Label>Red</xmp:Label>", with: "").utf8)
                || !captionCleared && afterCaptionLabel == Data(cdata.utf8),
                  "label removal preserves caption CDATA byte-for-byte")
            let aliased = sidecarText.replacingOccurrences(of: "xmp:", with: "meta:")
                .replacingOccurrences(of: "xmlns:xmp", with: "xmlns:meta")
                .replacingOccurrences(of: #"meta:Rating="2""#, with: "meta:Rating='2'")
                .replacingOccurrences(of: "<dc:description>", with: #"<!-- <rdf:Description xmp:Rating="1"/> --><dc:description>"#)
            try Data(aliased.utf8).write(to: metadataXMP)
            check(Rating.write(4, to: metadataRAW)
                  && (try? Data(contentsOf: metadataXMP)) == Data(aliased.replacingOccurrences(
                    of: "meta:Rating='2'", with: "meta:Rating='4'").utf8),
                  "rating recognizes alternate namespace prefixes and preserves comment bytes and quote style")
            let duplicate = aliased.replacingOccurrences(of: "</rdf:Description>", with: "<meta:Rating>3</meta:Rating></rdf:Description>")
            try Data(duplicate.utf8).write(to: metadataXMP)
            check(!Rating.write(4, to: metadataRAW) && (try? Data(contentsOf: metadataXMP)) == Data(duplicate.utf8),
                  "duplicate RDF ratings are rejected without modifying the sidecar")

            let repairs = dir.appendingPathComponent("repair", isDirectory: true)
            try fm.createDirectory(at: repairs, withIntermediateDirectories: false)
            let bad = repairs.appendingPathComponent("linked.jpg")
            let repairRAW = repairs.appendingPathComponent("linked.nef")
            let repairXMP = repairs.appendingPathComponent("linked.xmp")
            let good = repairs.appendingPathComponent("unrelated.jpg")
            guard let pngData = bitmap.representation(using: .png, properties: [:]) else { return 1 }
            for file in [bad, good] { try pngData.write(to: file) }
            try data.write(to: repairRAW)
            try Data(sidecarText.utf8).write(to: repairXMP)
            guard let badInfo = FormatMismatch.detect(bad), let goodInfo = FormatMismatch.detect(good) else { return 1 }
            let repair = FormatMismatch.executeBatch([badInfo, goodInfo], mode: .renameExtension)
            check(repair.fixed == 1 && repair.failed == 1 && repair.firstError != nil
                  && repair.urlMap[goodInfo.url] != nil && (try? Data(contentsOf: bad)) == pngData
                  && (try? Data(contentsOf: repairXMP)) == Data(sidecarText.utf8),
                  "extension repair skips a linked photo and repairs an independent photo")
            try pngData.write(to: bad)
            let conversion = FormatMismatch.executeBatch([badInfo], mode: .convertToJPEG)
            check(conversion.fixed == 0 && conversion.failed == 1 && (try? Data(contentsOf: bad)) == pngData,
                  "in-place format conversion preserves an unsafe linked original")

            let cleanupDir = dir.appendingPathComponent("cleanup-safety", isDirectory: true)
            try fm.createDirectory(at: cleanupDir, withIntermediateDirectories: false)
            // A sharp duplicate leaves no blurry singleton when only the copy moves.
            let pattern = NSImage(size: NSSize(width: 512, height: 512), flipped: false) { rect in
                NSColor.white.setFill()
                rect.fill()
                NSColor.black.setFill()
                for x in stride(from: 0, to: 512, by: 16) {
                    NSRect(x: CGFloat(x), y: 0, width: 8, height: 512).fill()
                    NSRect(x: 0, y: CGFloat(x), width: 512, height: 8).fill()
                }
                return true
            }
            guard let pixels = pattern.tiffRepresentation,
                  let sharp = NSBitmapImageRep(data: pixels)?.representation(using: .jpeg, properties: [:]) else { return 1 }
            let replaced = cleanupDir.appendingPathComponent("original.jpg")
            let safe = cleanupDir.appendingPathComponent("original-copy.jpg")
            for file in [replaced, safe] { try sharp.write(to: file) }
            let cleanupPhotos = CleanupUnit.make(from: [replaced, safe].map { ImageItem(url: $0, fileSize: sharp.count) })
            var overlapping = CleanupResult()
            overlapping.groups[.duplicate] = [CleanupGroup(units: cleanupPhotos)]
            overlapping.groups[.blurry] = [CleanupGroup(units: [cleanupPhotos[1]])]
            let counts = CleanupController.categoryCounts(overlapping, checked: [safe, replaced])
            check(counts == [.duplicate: 2, .blurry: 1, .similar: 0, .closedEyes: 0],
                  "cleanup counts every checked category while retaining two unique photos")
            let cleanup = CleanupController(folderURL: cleanupDir, units: cleanupPhotos,
                                            knownPhotoFiles: [replaced, safe]) { _ in }
            let cleanupWindow = NSWindow(contentViewController: cleanup)
            cleanupWindow.setContentSize(NSSize(width: 960, height: 600))
            cleanupWindow.orderFront(nil)
            defer { cleanupWindow.orderOut(nil) }
            guard await waitFor(attempts: 600, { cleanup.isScanFinished }),
                  cleanup.debugSummary.contains("checked=1"), cleanup.debugSummary.contains("duplicate=2") else {
                check(false, "cleanup duplicate scan finished=\(cleanup.isScanFinished) \(cleanup.debugSummary)")
                cleanup.finish(nil)
                return finish()
            }
            let backup = cleanupDir.appendingPathComponent("backup.jpg")
            try fm.moveItem(at: replaced, to: backup)
            try data.write(to: replaced)
            cleanup.debugSelect(.duplicate)
            cleanup.debugCheck(replaced)
            check(cleanup.debugSummary.contains("checked=2"), "cleanup adds the manually checked keeper to the suggested copy")
            cleanup.trashCurrent(nil)
            if let sheet = cleanupWindow.attachedSheet {
                cleanupWindow.endSheet(sheet, returnCode: .alertFirstButtonReturn)
                _ = await waitFor { cleanupWindow.attachedSheet == nil }
            } else { check(false, "cleanup presents a confirmation sheet") }
            check(fm.fileExists(atPath: safe.path) && !cleanup.canUndo, "cancelling cleanup keeps files and undo history intact")
            func confirmationButton(_ view: NSView?) -> NSButton? {
                guard let view else { return nil }
                if view.identifier?.rawValue == "cleanup.confirmTrash" { return view as? NSButton }
                for child in view.subviews {
                    if let button = confirmationButton(child) { return button }
                }
                return nil
            }
            cleanup.trashCurrent(nil)
            let ready = await waitFor { confirmationButton(cleanupWindow.attachedSheet?.contentView)?.isEnabled == true }
            check(ready && fm.fileExists(atPath: safe.path), "cleanup waits for review before moving files")
            confirmationButton(cleanupWindow.attachedSheet?.contentView)?.performClick(nil)
            let cleanupDone = await waitFor { !fm.fileExists(atPath: safe.path) && cleanup.canUndo }
            check(cleanupDone && (try? Data(contentsOf: replaced)) == data,
                  "cleanup retains a same-path replacement and trashes a verified selection")
            check(cleanup.debugSummary.contains("units=1 checked=0") && CleanupCategory.allCases.allSatisfy {
                cleanup.debugSummary.contains("\($0)=0")
            },
                  "partial failure drops the checked survivor when its duplicate group disappears")
            cleanup.trashCurrent(nil)
            check(cleanupWindow.attachedSheet == nil, "cleanup cannot review a hidden survivor for another trash operation")
            if let sheet = cleanupWindow.attachedSheet {
                cleanupWindow.endSheet(sheet, returnCode: .alertFirstButtonReturn)
                _ = await waitFor { cleanupWindow.attachedSheet == nil }
            }
            if let undo = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command, .capsLock],
                                           timestamp: 0, windowNumber: cleanupWindow.windowNumber, context: nil,
                                           characters: "Z", charactersIgnoringModifiers: "Z", isARepeat: false, keyCode: 6) {
                _ = cleanup.grid.performKeyEquivalent(with: undo)
            }
            check(!cleanup.canUndo && (try? Data(contentsOf: safe)) == sharp, "Command-Z with Caps Lock restores the verified photo")
            check(cleanup.debugSummary.contains("units=2 checked=1") && cleanup.debugSummary.contains("duplicate=2"),
                  "undo restores the duplicate group without resurrecting the manual keeper selection")
            cleanup.finish(nil)

            try sidecarText.write(to: sidecar, atomically: true, encoding: .utf8)
            opened.folderDidChange(removing: true)
            opened.setRating(4)
            await withCheckedContinuation { continuation in
                opened.ratingQueue.async { continuation.resume() }
            }
            let storedXMP = try String(contentsOf: sidecar, encoding: .utf8)
            check(Rating.read(jpg) == 4 && storedXMP.contains("xmp:Rating=\"4\"")
                  && storedXMP.contains("Preserve this metadata"),
                  "rating writes JPEG and updates the existing sidecar without disturbing unrelated metadata")
            let rawUnchanged = try Data(contentsOf: raw) == data
            let pngUnchanged = try Data(contentsOf: url("pair.png")) == data
            check(rawUnchanged && pngUnchanged,
                  "rating leaves the RAW payload and same-stem PNG byte-identical")
            check(opened.folder.setFilter(.minRating(4)) && opened.folder.count == 1,
                  "rating filter treats the pair as one row")
            check(opened.folder.withHiddenPartners([raw, jpg, raw]) == [raw, jpg],
                  "explicit selection of both pair members expands each file once")
            let copy = dir.appendingPathComponent("export", isDirectory: true)
            try fm.createDirectory(at: copy, withIntermediateDirectories: true)
            try Data("existing".utf8).write(to: copy.appendingPathComponent("pair.JPEG"))
            opened.debugExportTarget = copy
            Self.exportFolderMoves = false
            opened.exportToFolder(nil)
            let exported = await waitFor { !opened.isProcessing }
            let copied = try Set(fm.contentsOfDirectory(atPath: copy.path))
            check(exported && copied == ["pair.JPEG", "pair 2.JPEG", "pair 2.ARW", "pair 2.XMP"],
                  "filtered export copies both originals and one sidecar with a common collision suffix")
            check((try Data(contentsOf: copy.appendingPathComponent("pair.JPEG"))) == Data("existing".utf8),
                  "export preserves the preexisting destination")
            let pngOnly = dir.appendingPathComponent("png-only", isDirectory: true)
            let png = url("pair.png")
            let pngResult = Self.transfer([png], to: pngOnly, move: false)
            check(pngResult.files == [png], "export of a same-stem PNG leaves the pair's XMP alone")
            let copySource = pngOnly.appendingPathComponent("snapshot.nef")
            let copySide = pngOnly.appendingPathComponent("snapshot.xmp")
            try data.write(to: copySource)
            try Data(sidecarText.utf8).write(to: copySide)
            let copyReceipt = Self.deliverySnapshot([copySource])!
            try Data("new sidecar".utf8).write(to: copySide, options: .atomic)
            check(Self.transfer([copySource], to: copy, move: false, expected: copyReceipt).files.isEmpty,
                  "default copy rejects a replaced XMP before writing any group member")
            try fm.removeItem(at: copySide)
            check(Self.transfer([copySource], to: copy, move: false, expected: copyReceipt).files.isEmpty,
                  "default copy rejects a missing reviewed XMP")
            let originalOnly = Self.deliverySnapshot([copySource])!
            try data.write(to: copySource, options: .atomic)
            let replacedCopy = Self.transfer([copySource], to: copy, move: false, expected: originalOnly)
            check(replacedCopy.files.isEmpty && replacedCopy.failed == 1 && replacedCopy.blockedReason != nil,
                  "default copy rejects a replaced original even without a sidecar")

            let move = dir.appendingPathComponent("move", isDirectory: true)
            opened.debugExportTarget = move
            Self.exportFolderMoves = true
            opened.exportToFolder(nil)
            let moved = await waitFor { !opened.isProcessing }
            let movedNames = (try? fm.contentsOfDirectory(atPath: move.path)) ?? []
            check(moved && movedNames.isEmpty && [raw, jpg, sidecar].allSatisfy { fm.fileExists(atPath: $0.path) },
                  "destructive export rejects a linked group before moving any member")
            for file in [raw, jpg, sidecar] {
                let movedFile = move.appendingPathComponent(file.lastPathComponent)
                if fm.fileExists(atPath: movedFile.path) { try fm.moveItem(at: movedFile, to: file) }
            }
            opened.debugExportTarget = nil

            let pending = dir.appendingPathComponent("pending", isDirectory: true)
            try fm.createDirectory(at: pending, withIntermediateDirectories: false)
            let victim = pending.appendingPathComponent("victim.jpg"), survivor = pending.appendingPathComponent("survivor.jpg")
            for file in [victim, survivor] { try data.write(to: file) }
            opened.open(url: victim)
            opened.debugStopFolderWatcher()
            opened.toggleThumbnailGallery(nil)
            guard let gallery = opened.gallery.panel, let other = opened.folder.index(of: survivor) else {
                check(false, "gallery available for paused scan"); return finish()
            }
            gallery.click(other, flags: .command, double: false)
            try data.write(to: victim, options: .atomic)
            let replacement = RawFileSafety.FileIdentity(at: victim)
            let scanned = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
            opened.debugAfterFolderScan = { scanned.signal(); _ = release.wait(timeout: .now() + 15) }
            opened.requestFolderScan()
            let waiting = await waitFor { scanned.wait(timeout: .now()) == .success }
            opened.debugAfterFolderScan = nil
            gallery.openFocused()
            check(waiting && opened.debugScanningFolder && opened.actionURLs.count == 2, "scan paused before gallery selection is published")
            let deliveryReview = opened.transferReview(opened.actionURLs)().identities
            check(deliveryReview[victim] == nil && deliveryReview[survivor]?.stillMatches(survivor) == true &&
                  Self.deliverySnapshot(opened.actionURLs) != deliveryReview,
                  "favorite-folder copy cannot adopt a replacement before scan publication")
            opened.trashCurrent(nil)
            let completed = await waitFor { !opened.isProcessing }
            check(completed && opened.debugScanningFolder && replacement?.stillMatches(victim) == true
                  && Self.lastTrash?.moved[victim] == nil, "Trash cannot adopt a replacement before scan publication")
            release.signal()
            _ = await waitFor { !opened.debugScanningFolder }
            if Self.lastTrash != nil { opened.undo(nil) }
            opened.open(url: survivor)
            opened.debugStopFolderWatcher()
            opened.folder.setMarked(true, url: survivor)
            let filteredTarget = pending.appendingPathComponent("export", isDirectory: true)
            opened.debugExportTarget = filteredTarget
            opened.exportToFolder(nil)
            opened.toggleMarkedOnly(nil)
            let scopeChecked = await waitFor { !opened.isProcessing }
            check(scopeChecked && opened.folder.count == 1 && [survivor, victim].allSatisfy(RawFileSafety.pathExists)
                  && !RawFileSafety.pathExists(filteredTarget), "changing the visible scope cancels pending move export")
            opened.debugExportTarget = nil
            opened.open(url: raw)
            await withCheckedContinuation { continuation in
                opened.applyRatingFilter(4) { continuation.resume() }
            }
            check(opened.folder.filter == .minRating(4) && opened.folder.count == 1,
                  "rating filter finds the pair after reopening the folder")
            opened.open(url: raw)

            let staging = dir.appendingPathComponent("staging", isDirectory: true)
            let partial = dir.appendingPathComponent("partial", isDirectory: true)
            try fm.createDirectory(at: staging, withIntermediateDirectories: true)
            let stagedJPEG = staging.appendingPathComponent("missing.jpg")
            let stagedRAW = staging.appendingPathComponent("missing.arw")
            let stagedXMP = staging.appendingPathComponent("missing.xmp")
            try data.write(to: stagedJPEG)
            try sidecarText.write(to: stagedXMP, atomically: true, encoding: .utf8)
            let failedMove = Self.transfer([stagedJPEG, stagedRAW], to: partial, move: true)
            check(failedMove.done.isEmpty && failedMove.failed > 0 && fm.fileExists(atPath: stagedJPEG.path)
                  && fm.fileExists(atPath: stagedXMP.path)
                  && !fm.fileExists(atPath: partial.appendingPathComponent("missing.xmp").path),
                  "a missing RAW prevents moving the JPEG or its XMP")

            opened.open(url: jpg)
            opened.renameCurrent(to: "renamed")
            check(fm.fileExists(atPath: jpg.path) && fm.fileExists(atPath: raw.path) && fm.fileExists(atPath: sidecar.path),
                  "single rename cannot split the pair or detach an existing XMP")
            for file in [jpg, sidecar] {
                let renamed = url("renamed.\(file.pathExtension)")
                let alias = url("renamed.\(file.pathExtension.lowercased())")
                if fm.fileExists(atPath: renamed.path) { try fm.moveItem(at: renamed, to: file) }
                else if fm.fileExists(atPath: alias.path) { try fm.moveItem(at: alias, to: file) }
            }
            let batch = BatchRenameEngine.execute(items: [ImageItem(url: jpg)], template: "batch", startSeq: 1)
            check(batch.renamed == 0 && fm.fileExists(atPath: jpg.path) && fm.fileExists(atPath: sidecar.path),
                  "batch rename rejects the linked selection before changing files")
            for file in [jpg, sidecar] {
                let renamed = url("batch-001.\(file.pathExtension)")
                let alias = url("batch-001.\(file.pathExtension.lowercased())")
                if fm.fileExists(atPath: renamed.path) { try fm.moveItem(at: renamed, to: file) }
                else if fm.fileExists(atPath: alias.path) { try fm.moveItem(at: alias, to: file) }
            }
            let batchSafe = url("safe-batch.jpg")
            try data.write(to: batchSafe)
            let mixedRename = BatchRenameEngine.execute(items: [jpg, batchSafe].map { ImageItem(url: $0) },
                                                       template: "safe-renamed", startSeq: 1)
            check(mixedRename.renamed == 1 && mixedRename.newNameMap[batchSafe] != nil
                  && mixedRename.blockedReason != nil && fm.fileExists(atPath: jpg.path),
                  "mixed batch rename skips the linked photo and renames the independent photo")
            try fm.removeItem(at: mixedRename.newNameMap[batchSafe].map(url) ?? batchSafe)
            let moveSafe = url("safe-move.jpg")
            try data.write(to: moveSafe)
            let mixedMove = Self.transfer([jpg, raw, moveSafe], to: move, move: true)
            check(mixedMove.done == [moveSafe] && mixedMove.failed == 2 && mixedMove.blockedReason != nil
                  && fm.fileExists(atPath: jpg.path) && fm.fileExists(atPath: raw.path),
                  "mixed export move skips the full linked group and moves the independent photo")
            if fm.fileExists(atPath: moveSafe.path) { try fm.removeItem(at: moveSafe) }
            let independentPNG = Self.transfer([jpg, raw, png], to: move, move: true)
            check(independentPNG.done == [png] && independentPNG.failed == 2
                  && (try? Data(contentsOf: sidecar)) == Data(storedXMP.utf8),
                  "a same-stem PNG can move independently without taking the RAW group's sidecar")
            if independentPNG.done.contains(png) { try fm.moveItem(at: move.appendingPathComponent(png.lastPathComponent), to: png) }

            opened.toggleRawJPEGMerge(nil)
            opened.open(url: url("multi.jpg"))
            check(opened.ratingTargets(for: url("multi.jpg")) == [url("multi.jpg")]
                  && opened.folder.cleanupUnits().first { $0.primary == url("multi.jpg") }?.companions == [],
                  "ambiguous same-stem RAWs remain separate for rating and cleanup with merge off")
            let caseXMP = url("MULTI.XMP")
            try sidecarText.write(to: caseXMP, atomically: true, encoding: .utf8)
            opened.folderDidChange(removing: true)
            check(!opened.folder.allowsSidecar(for: url("multi.jpg")),
                  "case aliases cannot select another photo's XMP even with merge off")
            let blockedAliases = !Rating.write(3, to: url("multi.nef")) && !Rating.writeLabel(.red, to: url("multi.cr2"))
            check(blockedAliases && (try? String(contentsOf: caseXMP, encoding: .utf8)) == sidecarText,
                  "multiple RAW owners cannot write a shared case-aliased XMP")
            opened.toggleRawJPEGMerge(nil)
            opened.open(url: raw)

            let isolatedLedger = RawPairSelfTest.contains(TrashLedger.fileURL.resolvingSymlinksInPath(),
                                                          in: URL(fileURLWithPath: NSHomeDirectory()).resolvingSymlinksInPath())
            check(isolatedLedger,
                  "trash undo ledger is inside the isolated test root")
            if isolatedLedger {
                let movie = url("pair.MOV")
                try Data("synthetic companion".utf8).write(to: movie)
                opened.trashCurrent(nil)
                let didFinish = await waitFor { !opened.isProcessing }
                check(didFinish && Self.lastTrash == nil && [raw, jpg, sidecar, movie].allSatisfy { fm.fileExists(atPath: $0.path) },
                      "trash refuses the linked group and leaves every original and companion in place")
                if Self.lastTrash != nil { opened.undo(nil) }
                if fm.fileExists(atPath: movie.path) { try fm.removeItem(at: movie) }

                let stash = dir.appendingPathComponent("simulated-trash", isDirectory: true)
                try fm.createDirectory(at: stash, withIntermediateDirectories: true)
                let trashedRAW = stash.appendingPathComponent(raw.lastPathComponent)
                let trashedJPEG = stash.appendingPathComponent(jpg.lastPathComponent)
                try data.write(to: trashedRAW)
                try data.write(to: trashedJPEG)
                Self.lastTrash = TrashRecord(moved: [raw: trashedRAW, jpg: trashedJPEG], photo: raw)
                try fm.removeItem(at: jpg)
                let originalRAW = try Data(contentsOf: raw)
                opened.undo(nil)
                check((try? Data(contentsOf: raw)) == originalRAW && !fm.fileExists(atPath: jpg.path)
                      && Self.lastTrash?.moved.count == 2 && fm.fileExists(atPath: trashedJPEG.path),
                      "a conflicting Undo leaves the whole linked group and its recovery record untouched")
                if !fm.fileExists(atPath: jpg.path) { try data.write(to: jpg) }
                Self.lastTrash = nil

                let independent = url("independent.jpg")
                let independentStash = stash.appendingPathComponent(independent.lastPathComponent)
                try data.write(to: independentStash)
                Self.lastTrash = TrashRecord(moved: [independent: independentStash], photo: independent)
                opened.undo(nil)
                check((try? Data(contentsOf: independent)) == data && Self.lastTrash == nil,
                      "Undo still restores a single unrelated file and clears the record")
                try fm.removeItem(at: independent)

                let legacyJPEG = url("legacy.jpg")
                let legacyRAW = url("LEGACY.NEF")
                let legacyIndependent = url("legacy-independent.jpg")
                let legacyStash = stash.appendingPathComponent("legacy.jpg")
                let legacyIndependentStash = stash.appendingPathComponent("legacy-independent.jpg")
                try data.write(to: legacyRAW)
                for file in [legacyStash, legacyIndependentStash] { try data.write(to: file) }
                Self.lastTrash = TrashRecord(moved: [legacyJPEG: legacyStash, legacyIndependent: legacyIndependentStash],
                                             photo: nil)
                opened.undo(nil)
                check(!fm.fileExists(atPath: legacyJPEG.path) && fm.fileExists(atPath: legacyStash.path)
                      && fm.fileExists(atPath: legacyIndependent.path) && Self.lastTrash?.moved == [legacyJPEG: legacyStash],
                      "Undo skips a legacy JPEG with a case-folded RAW owner and restores an independent file")
                for file in [legacyJPEG, legacyRAW, legacyIndependent] where fm.fileExists(atPath: file.path) {
                    try fm.removeItem(at: file)
                }
                Self.lastTrash = nil

                let incomplete = url("incomplete.jpg")
                let missingSidecar = url("incomplete.xmp")
                let incompleteStash = stash.appendingPathComponent("incomplete.jpg")
                try data.write(to: incompleteStash)
                Self.lastTrash = TrashRecord(moved: [incomplete: incompleteStash,
                                                     missingSidecar: stash.appendingPathComponent("missing.xmp")], photo: nil)
                Self.lastTrash = TrashLedger.load()
                let browserEntry = TrashBrowserWindowController.Found(url: incompleteStash, date: Date(), place: "test", original: incomplete)
                let browserRestored = TrashBrowserWindowController.moveBackToOriginals([browserEntry])
                check(browserRestored == 0 && fm.fileExists(atPath: incompleteStash.path),
                      "Trash Browser cannot restore one member of a blocked legacy photo/XMP group")
                let browserMoved = TrashBrowserWindowController.moveBack([browserEntry], to: move)
                check(browserMoved == 0 && fm.fileExists(atPath: incompleteStash.path),
                      "Trash Browser cannot move a blocked legacy member to another folder")
                opened.undo(nil)
                check(!fm.fileExists(atPath: incomplete.path) && fm.fileExists(atPath: incompleteStash.path)
                      && Self.lastTrash?.moved.count == 2,
                      "Undo retains a legacy photo/XMP group even when the sidecar is missing from Trash")
                if fm.fileExists(atPath: incomplete.path) { try fm.removeItem(at: incomplete) }
                Self.lastTrash = nil

                let cleanupRoot = dir.appendingPathComponent("cleanup-review", isDirectory: true)
                try fm.createDirectory(at: cleanupRoot, withIntermediateDirectories: false)
                let standalone = [cleanupRoot.appendingPathComponent("one.jpg"), cleanupRoot.appendingPathComponent("two.jpg")]
                for file in standalone { try data.write(to: file) }
                let cleaned = await withCheckedContinuation { continuation in
                    Trash.trash(standalone, expected: RawFileSafety.FileIdentity.snapshot(standalone), standaloneOnly: true) {
                        continuation.resume(returning: $0)
                    }
                }
                Self.reloadTrashRecord()
                check(cleaned.moved.count == 2 && Self.lastTrash?.moved == cleaned.moved, "standalone cleanup records every move before completion")
                opened.undo(nil)
                let restoredCleanup = await waitFor { standalone.allSatisfy { (try? Data(contentsOf: $0)) == data } }
                check(restoredCleanup && Self.lastTrash == nil, "cleanup undo restores both originals after reloading the ledger")
                let trashSafe = url("safe-trash.jpg")
                try data.write(to: trashSafe)
                let mixedTrash = await withCheckedContinuation { continuation in
                    Trash.trash([jpg, raw, trashSafe]) { continuation.resume(returning: $0) }
                }
                check(Set(mixedTrash.moved.keys) == [trashSafe] && Set(mixedTrash.failed) == [jpg, raw]
                      && mixedTrash.blockedReason != nil && fm.fileExists(atPath: jpg.path),
                      "mixed Trash skips a linked group and trashes an independent file")
                if fm.fileExists(atPath: trashSafe.path) { try fm.removeItem(at: trashSafe) }
                if let trashed = mixedTrash.moved[trashSafe] {
                    Self.lastTrash = TrashRecord(moved: mixedTrash.moved, photo: trashSafe,
                                                 trashedIdentities: mixedTrash.trashedIdentities)
                    let holder = stash.appendingPathComponent("original-trash-payload.jpg")
                    try fm.moveItem(at: trashed, to: holder)
                    try data.write(to: trashed)
                    Self.lastTrash = TrashLedger.load()
                    opened.undo(nil)
                    check(!fm.fileExists(atPath: trashSafe.path) && fm.fileExists(atPath: holder.path)
                          && fm.fileExists(atPath: trashed.path) && Self.lastTrash?.moved[trashSafe] != nil,
                          "Undo leaves a same-path Trash replacement and original record untouched after ledger reload")
                    Self.lastTrash = nil
                }

                let newRAW = url("solo.NEF")
                opened.open(url: solo)
                try data.write(to: newRAW)
                opened.trashCurrent(nil)
                let didRecheck = await waitFor { !opened.isProcessing }
                check(didRecheck && fm.fileExists(atPath: solo.path) && fm.fileExists(atPath: newRAW.path)
                      && Self.lastTrash == nil, "trash re-checks a new RAW sibling before using a stale JPEG selection")
                if Self.lastTrash != nil { opened.undo(nil) }
                try fm.removeItem(at: newRAW)
                opened.open(url: raw)
            }

            try data.write(to: extraJPEG)
            opened.folderDidChange(removing: true)
            check(opened.folder.count == fixtureNames.count + 1 && opened.folder.current?.url == raw,
                  "refresh splits a newly ambiguous pair and keeps the current RAW")
            try fm.removeItem(at: extraJPEG)
            opened.folderDidChange(removing: true)
            check(opened.folder.count == fixtureNames.count - 1 && opened.folder.current?.url == raw,
                  "refresh re-merges and keeps the current RAW")
            try fm.removeItem(at: raw)
            opened.folderDidChange(removing: true)
            check(opened.folder.count == fixtureNames.count - 1 && opened.folder.current?.url == jpg,
                  "refresh reveals and selects the surviving JPEG")

            let review = dir.appendingPathComponent("final-review", isDirectory: true)
            let destination = review.appendingPathComponent("destination", isDirectory: true)
            try fm.createDirectory(at: destination, withIntermediateDirectories: true)
            let queued = review.appendingPathComponent("queued.jpg")
            try data.write(to: queued)
            opened.open(url: queued)
            try replaceBeforeQueuedOperation(queued, replacement: data, in: opened) { opened.trashCurrent(nil) }
            let trashFinished = await waitFor { !opened.isProcessing }
            check(trashFinished && (try? Data(contentsOf: queued)) == data && Self.lastTrash == nil,
                  "viewer Trash rejects a file replaced after the command was queued")
            if !fm.fileExists(atPath: queued.path) { try data.write(to: queued) }
            try fm.removeItem(at: queued.appendingPathExtension("original"))
            Self.lastTrash = nil
            opened.open(url: queued)
            opened.debugExportTarget = destination
            Self.exportFolderMoves = true
            try replaceBeforeQueuedOperation(queued, replacement: data, in: opened) { opened.exportToFolder(nil) }
            let exportFinished = await waitFor { !opened.isProcessing }
            check(exportFinished && (try? Data(contentsOf: queued)) == data
                  && !fm.fileExists(atPath: destination.appendingPathComponent("queued.jpg").path),
                  "move export rejects a file replaced while its operation is queued")
            opened.debugExportTarget = nil

            let rejectedMovie = queued.deletingPathExtension().appendingPathExtension("mov")
            try data.write(to: rejectedMovie)
            opened.open(url: queued)
            opened.debugStopFolderWatcher()
            let single = opened.batchRenameItems, reviewed = BatchRenameEngine.review(single)
            try Data([1, 2, 3]).write(to: rejectedMovie, options: .atomic)
            opened.runBatchRename(in: review.standardizedFileURL) {
                BatchRenameEngine.execute(items: single, template: "blocked", startSeq: 1, reviewed: reviewed)
            }
            let failedRename = await waitFor { !opened.isProcessing }
            opened.trashCurrent(nil)
            let refused = await waitFor { !opened.isProcessing }
            check(failedRename && refused && opened.actionURLs.isEmpty && RawFileSafety.pathExists(queued)
                  && (try? Data(contentsOf: rejectedMovie)) == Data([1, 2, 3]) && Self.lastTrash == nil,
                  "all rejected rename groups require reselection before Trash")
            opened.syncFilmstripSelection()
            check(opened.exportableTargets().isEmpty && !opened.canCopyToFavorite &&
                  opened.filmstrip.collectionView.selectionIndexPaths.isEmpty,
                  "refresh cannot restore an invalid selection for export or delivery")
            if Self.lastTrash != nil { opened.undo(nil) }
            opened.filmstripClicked(0, [])
            check(opened.actionURLs == [queued], "explicit reselection enables the current photo")

            let unrelated = review.appendingPathComponent("unrelated.jpg")
            try data.write(to: unrelated)
            opened.folderDidChange()
            for reselect in [false, true] {
                opened.open(url: queued)
                opened.debugStopFolderWatcher()
                let targets = opened.batchRenameItems, frozen = BatchRenameEngine.review(targets)
                try Data([4, 5, 6]).write(to: rejectedMovie, options: .atomic)
                var interrupted = false
                opened.debugBeforeRenameScanApply = {
                    let revision = opened.folder.membershipRevision
                    NotificationCenter.default.post(name: .init("FlipicPhotosOverwritten"), object: [unrelated])
                    interrupted = opened.folder.membershipRevision != revision
                    if reselect, let index = opened.folder.index(of: unrelated) { opened.filmstripClicked(index, []) }
                }
                opened.runBatchRename(in: review.standardizedFileURL) {
                    BatchRenameEngine.execute(items: targets, template: "blocked", startSeq: 1, reviewed: frozen)
                }
                let finished = await waitFor { !opened.isProcessing && !opened.debugScanningFolder }
                opened.debugBeforeRenameScanApply = nil
                if reselect {
                    check(finished && interrupted && opened.actionURLs == [unrelated], "stale rename scan respects a later selection")
                } else {
                    opened.trashCurrent(nil)
                    let settled = await waitFor { !opened.isProcessing }
                    check(finished && interrupted && settled && opened.actionURLs.isEmpty && RawFileSafety.pathExists(queued)
                          && (try? Data(contentsOf: rejectedMovie)) == Data([4, 5, 6]) && Self.lastTrash == nil,
                          "a superseded scan cannot reselect a rejected rename group for Trash")
                    if Self.lastTrash != nil { opened.undo(nil) }
                }
            }

            let renameDir = review.appendingPathComponent("rename", isDirectory: true)
            try fm.createDirectory(at: renameDir, withIntermediateDirectories: false)
            let lockedPhoto = renameDir.appendingPathComponent("locked.jpg")
            let lockedSidecar = renameDir.appendingPathComponent("locked.xmp")
            try data.write(to: lockedPhoto)
            try Data(sidecarText.utf8).write(to: lockedSidecar)
            guard chflags(lockedSidecar.path, UInt32(UF_IMMUTABLE)) == 0 else {
                check(false, "lock synthetic XMP fixture")
                return finish()
            }
            defer { _ = chflags(lockedSidecar.path, 0) }
            opened.open(url: lockedPhoto)
            opened.renameCurrent(to: "renamed")
            let renamedPhoto = renameDir.appendingPathComponent("renamed.jpg")
            check(fm.fileExists(atPath: lockedPhoto.path) && !fm.fileExists(atPath: renamedPhoto.path),
                  "single rename keeps the photo and its locked XMP together")
            if fm.fileExists(atPath: renamedPhoto.path) { try fm.moveItem(at: renamedPhoto, to: lockedPhoto) }
            let lockedBatch = BatchRenameEngine.execute(items: [ImageItem(url: lockedPhoto)], template: "retry", startSeq: 1)
            check(lockedBatch.renamed == 0 && lockedBatch.failed == 1 && fm.fileExists(atPath: lockedPhoto.path)
                  && (try? Data(contentsOf: lockedSidecar)) == Data(sidecarText.utf8),
                  "batch rename reports the locked XMP failure and preserves both originals")

            let legacyDir = review.appendingPathComponent("legacy", isDirectory: true)
            let legacyTrash = review.appendingPathComponent("trash", isDirectory: true)
            for folder in [legacyDir, legacyTrash] { try fm.createDirectory(at: folder, withIntermediateDirectories: false) }
            let legacyNames = ["complete.jpg", "complete.nef", "complete.xmp"]
            let legacy = Dictionary(uniqueKeysWithValues: legacyNames.map {
                (legacyDir.appendingPathComponent($0), legacyTrash.appendingPathComponent($0))
            })
            for source in legacy.values { try Data(source.pathExtension.utf8).write(to: source) }
            Self.lastTrash = TrashRecord(moved: legacy, photo: nil)
            let legacySidecar = legacyTrash.appendingPathComponent("complete.xmp")
            guard chflags(legacySidecar.path, UInt32(UF_IMMUTABLE)) == 0 else {
                check(false, "lock legacy XMP fixture")
                return finish()
            }
            opened.undo(nil)
            _ = chflags(legacySidecar.path, 0)
            check(Self.lastTrash?.moved == legacy && legacy.allSatisfy { original, source in
                !fm.fileExists(atPath: original.path) && (try? Data(contentsOf: source)) == Data(source.pathExtension.utf8)
            }, "late failure in grouped Undo rolls earlier renames back and retains the full retry record")
            opened.undo(nil)
            check(Self.lastTrash == nil && legacy.allSatisfy { original, source in
                (try? Data(contentsOf: original)) == Data(original.pathExtension.utf8) && !fm.fileExists(atPath: source.path)
            }, "Undo restores a complete, unambiguous legacy RAW/JPEG/XMP group together")
            for (original, source) in legacy where fm.fileExists(atPath: original.path) { try fm.moveItem(at: original, to: source) }
            Self.lastTrash = TrashRecord(moved: legacy, photo: nil)
            let browserItems = legacy.filter { !RawFileSafety.isSidecar($0.key) }.map {
                TrashBrowserWindowController.Found(url: $0.value, date: Date(), place: "test", original: $0.key)
            }
            check(TrashBrowserWindowController.moveBack(browserItems, to: destination) == 2
                  && Self.lastTrash == nil && legacyNames.allSatisfy {
                    fm.fileExists(atPath: destination.appendingPathComponent($0).path)
                  }, "Trash Browser restores both legacy originals and their XMP to a chosen folder")
            Self.lastTrash = nil

            let aliasNames = ["IMG.jpg", "img.nef", "IMG.xmp"]
            let aliasRecord = Dictionary(uniqueKeysWithValues: aliasNames.map {
                (legacyDir.appendingPathComponent($0), legacyTrash.appendingPathComponent($0))
            })
            for source in aliasRecord.values { try Data(source.lastPathComponent.utf8).write(to: source) }
            Self.lastTrash = TrashRecord(moved: aliasRecord, photo: nil)
            let aliasItems = aliasRecord.filter { !RawFileSafety.isSidecar($0.key) }.map {
                TrashBrowserWindowController.Found(url: $0.value, date: Date(), place: "test", original: $0.key)
            }
            let beforeAliasRestore = Set(try fm.contentsOfDirectory(atPath: destination.path))
            let aliasDone = TrashBrowserWindowController.moveBack(aliasItems, to: destination)
            let afterAliasRestore = Set(try fm.contentsOfDirectory(atPath: destination.path))
            check(aliasDone == 0 && Self.lastTrash?.moved == aliasRecord && afterAliasRestore == beforeAliasRestore
                  && aliasRecord.values.allSatisfy {
                    (try? Data(contentsOf: $0)) == Data($0.lastPathComponent.utf8)
                  }, "alternate-folder Undo rejects legacy case aliases before assigning destination names")
            Self.lastTrash = nil

            try RawPairSelfTest.testInterruptedDirectRestore(in: root, check: check)
            let mounted = root.appendingPathComponent("second-volume", isDirectory: true).resolvingSymlinksInPath()
            if fm.fileExists(atPath: mounted.path) {
                var localStat = stat()
                var mountedStat = stat()
                guard RawPairSelfTest.contains(mounted, in: root),
                      stat(review.path, &localStat) == 0, stat(mounted.path, &mountedStat) == 0,
                      localStat.st_dev != mountedStat.st_dev else {
                    check(false, "second-volume must be a different filesystem inside fixtures")
                    return finish()
                }
                print("RAWPAIR cross-volume devices source=\(localStat.st_dev) destination=\(mountedStat.st_dev)")
                try RawPairSelfTest.testInterruptedRestore(in: root, volume: mounted, check: check)
                let crossDir = mounted.appendingPathComponent(UUID().uuidString, isDirectory: true)
                let crossSource = review.appendingPathComponent("cross-trash", isDirectory: true)
                for folder in [crossDir, crossSource] { try fm.createDirectory(at: folder, withIntermediateDirectories: false) }
                if try crossDir.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames == true {
                    let caseDir = mounted.appendingPathComponent(UUID().uuidString, isDirectory: true)
                    let caseSource = review.appendingPathComponent(UUID().uuidString, isDirectory: true)
                    try fm.createDirectory(at: caseDir, withIntermediateDirectories: false)
                    try fm.createDirectory(at: caseSource, withIntermediateDirectories: false)
                    let still = caseDir.appendingPathComponent("LIVE.heic")
                    let other = caseDir.appendingPathComponent("LIVE.jpg")
                    try data.write(to: still)
                    try data.write(to: other)
                    let pair = Dictionary(uniqueKeysWithValues: ["live.jpg", "live.mov"].map {
                        (caseDir.appendingPathComponent($0), caseSource.appendingPathComponent($0))
                    })
                    for file in pair.values { try data.write(to: file) }
                    let restored = Trash.restore(pair, identities: pair.compactMapValues { RawFileSafety.FileIdentity(at: $0) })
                    check(restored.restored == Set(pair.keys) && [still, other].allSatisfy {
                        LivePhoto.movie(for: $0) == nil && (try? Data(contentsOf: $0)) == data
                    }, "case-sensitive restore preserves differently cased stills including the same extension")
                }
                let crossRecord = Dictionary(uniqueKeysWithValues: legacyNames.map {
                    (crossDir.appendingPathComponent($0), crossSource.appendingPathComponent($0))
                })
                let crossPayload: (URL) -> Data = { file in
                    file.pathExtension == "xmp" ? Data(sidecarText.utf8)
                        : Data(repeating: file.pathExtension == "nef" ? 0x52 : 0x4A, count: 1_500_000)
                }
                for source in crossRecord.values { try crossPayload(source).write(to: source) }
                let firstSource = crossSource.appendingPathComponent("complete.jpg")
                let beforeRollback = RawFileSafety.FileIdentity(at: firstSource)
                let crossSidecar = crossSource.appendingPathComponent("complete.xmp")
                guard chflags(crossSidecar.path, UInt32(UF_IMMUTABLE)) == 0 else {
                    check(false, "lock cross-volume XMP fixture")
                    return finish()
                }
                defer { _ = chflags(crossSidecar.path, 0) }
                Self.lastTrash = TrashRecord(moved: crossRecord, photo: nil)
                opened.undo(nil)
                let crossRollbackFiles = Set(try fm.contentsOfDirectory(atPath: crossSource.path))
                let crossRollbackDestination = try fm.contentsOfDirectory(atPath: crossDir.path)
                check(Self.lastTrash?.moved == crossRecord && crossRollbackFiles == Set(legacyNames) && crossRollbackDestination.isEmpty
                      && beforeRollback != RawFileSafety.FileIdentity(at: firstSource)
                      && crossRecord.values.allSatisfy { (try? Data(contentsOf: $0)) == crossPayload($0) },
                      "cross-volume Undo rolls back earlier members when the last source is locked and retains the legacy record")
                _ = chflags(crossSidecar.path, 0)
                opened.undo(nil)
                let crossRetryFiles = try fm.contentsOfDirectory(atPath: crossSource.path)
                check(Self.lastTrash == nil && crossRetryFiles.isEmpty && crossRecord.keys.allSatisfy {
                    (try? Data(contentsOf: $0)) == crossPayload($0)
                }, "cross-volume Undo retries the full legacy group, verifies bytes and removes Trash originals")
                for source in crossRecord.values { try crossPayload(source).write(to: source) }
                Self.lastTrash = TrashRecord(moved: crossRecord, photo: nil)
                let crossItems = crossRecord.filter { !RawFileSafety.isSidecar($0.key) }.map {
                    TrashBrowserWindowController.Found(url: $0.value, date: Date(), place: "test", original: $0.key)
                }
                let crossMoved = TrashBrowserWindowController.moveBack(crossItems, to: crossDir)
                let crossMoveFiles = try fm.contentsOfDirectory(atPath: crossSource.path)
                check(crossMoved == 2 && Self.lastTrash == nil && crossMoveFiles.isEmpty && crossRecord.keys.allSatisfy { file in
                    let renamed = crossDir.appendingPathComponent("complete 2.\(file.pathExtension)")
                    return (try? Data(contentsOf: renamed)) == crossPayload(file)
                        && (try? Data(contentsOf: file)) == crossPayload(file)
                }, "alternate-folder restore copies the cross-volume legacy group under one collision suffix")
                Self.lastTrash = nil

                var space = statfs()
                if statfs(mounted.path, &space) == 0 {
                    let available = Int(space.f_bavail) * Int(space.f_bsize)
                    if (16_000_000...200_000_000).contains(available) {
                        let fullDir = crossDir.appendingPathComponent("limited-space", isDirectory: true)
                        try fm.createDirectory(at: fullDir, withIntermediateDirectories: false)
                        let filler = crossDir.appendingPathComponent("temporary-filler.bin")
                        try Data(repeating: 0xC5, count: available / 2).write(to: filler)
                        defer { try? fm.removeItem(at: filler) }
                        let large = Data(repeating: 0xAC, count: available / 3)
                        let small = Data(sidecarText.utf8)
                        let largeRecord = Dictionary(uniqueKeysWithValues: legacyNames.map {
                            (fullDir.appendingPathComponent($0), crossSource.appendingPathComponent($0))
                        })
                        for source in largeRecord.values {
                            try (RawFileSafety.isSidecar(source) ? small : large).write(to: source)
                        }
                        let expected = largeRecord.compactMapValues { RawFileSafety.FileIdentity(at: $0) }
                        let failedCopy = Trash.restore(largeRecord, identities: expected)
                        let afterFailedCopy = try fm.contentsOfDirectory(atPath: fullDir.path)
                        print("RAWPAIR cross-volume limited-space failure: \(failedCopy.blockedReason ?? "none")")
                        check(failedCopy.restored.isEmpty && failedCopy.blockedReason != nil && afterFailedCopy.isEmpty
                              && largeRecord.allSatisfy { original, source in
                                  failedCopy.identities?[original]?.stillMatches(source) == true
                                      && expected[original] != failedCopy.identities?[original]
                                      && (try? Data(contentsOf: source)) == (RawFileSafety.isSidecar(source) ? small : large)
                              }, "cross-volume copy exhaustion rolls back every source and removes destination staging")
                        try fm.removeItem(at: filler)
                        let retriedCopy = Trash.restore(largeRecord, identities: failedCopy.identities)
                        check(retriedCopy.restored == Set(largeRecord.keys) && retriedCopy.blockedReason == nil
                              && largeRecord.allSatisfy { original, source in
                                  !fm.fileExists(atPath: source.path)
                                      && (try? Data(contentsOf: original)) == (RawFileSafety.isSidecar(original) ? small : large)
                              }, "cross-volume restore retries with the rolled-back identities after freeing space")
                    }
                }
            } else {
                print("RAWPAIR cross-volume SKIP no second-volume mounted inside fixtures")
            }

            let longName = String(repeating: "a", count: 251) + ".jpg"
            let longSource = review.appendingPathComponent(longName)
            let longDestination = destination.appendingPathComponent(longName)
            try data.write(to: longSource)
            try Data("existing".utf8).write(to: longDestination)
            fflush(stdout)
            fputs("RAWPAIR checking maximum-length export collision\n", stderr)
            let longExport = Self.transfer([longSource], to: destination, move: false)
            check((longExport.done == [longSource] || longExport.failed == 1)
                  && (try? Data(contentsOf: longSource)) == data
                  && (try? Data(contentsOf: longDestination)) == Data("existing".utf8),
                  "export terminates at the maximum filename length and preserves both originals")
        } catch {
            check(false, "change synthetic fixtures: \(error)")
        }
        return finish()
    }
}
#else
import Foundation

// Shared trash and journal paths never redirect files or inject crashes in Release.
enum RawPairSelfTest {
    static var requestedFixtures: URL? { nil }
    static func contains(_ child: URL, in parent: URL) -> Bool { false }
    static func trashFixture(_ file: URL, within fixtures: URL) -> URL? { nil }
    static func restoreCheckpoint(_ phase: String, sourceDirectory: URL? = nil, destination: URL? = nil) {}
}
#endif
