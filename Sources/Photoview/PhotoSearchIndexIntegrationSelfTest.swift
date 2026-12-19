#if DEBUG
import AppKit
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

@MainActor
enum PhotoSearchIndexIntegrationSelfTest {
    static func checkCleanupRetention(in content: NSView, search: NSPopUpButton) -> Bool {
        func find(_ view: NSView, _ id: String) -> NSView? {
            if view.identifier?.rawValue == id { return view }
            return view.subviews.lazy.compactMap { find($0, id) }.first
        }
        guard let popup = find(content, "cleanup-index-retention") as? NSPopUpButton,
              let label = find(content, "cleanup-index-retention-label") as? NSTextField else { return false }
        popup.scrollToVisible(popup.bounds)
        content.layoutSubtreeIfNeeded()
        popup.menu?.update()
        let center = popup.convert(NSPoint(x: popup.bounds.midX, y: popup.bounds.midY), to: content.superview)
        guard let hit = content.hitTest(center), hit === popup || hit.isDescendant(of: popup),
              popup.selectedTag() == 0, popup.isEnabled, popup.target != nil, popup.action != nil,
              popup.itemArray.map(\.tag) == [0, 7, 30, 365, -1], popup.itemTitles == search.itemTitles,
              popup.itemArray.allSatisfy(\.isEnabled), label.intrinsicContentSize.width <= label.bounds.width + 1,
              popup.visibleRect.contains(popup.bounds.insetBy(dx: 2, dy: 2)) else { return false }
        defer { popup.selectItem(withTag: 0); search.selectItem(withTag: 30) }
        popup.selectItem(withTag: 7)
        guard search.selectedTag() == 30 else { return false }
        search.selectItem(withTag: 365)
        return popup.selectedTag() == 7
    }

    static func run(in directory: URL, check: (Bool, String) -> Void) async throws {
        try await exerciseFolderSearch(in: directory, check: check)
        try await exercisePinnedSource(in: directory, check: check)
        try await exerciseLibrarySearch(in: directory, check: check)
    }

    private static func exercisePinnedSource(in directory: URL, check: (Bool, String) -> Void) async throws {
        func image(_ value: UInt8, at url: URL) throws {
            let pixel = Data([value, value, value, 255])
            let provider = try require(CGDataProvider(data: pixel as CFData))
            let cgImage = try require(CGImage(width: 1, height: 1, bitsPerComponent: 8, bitsPerPixel: 32,
                                              bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                                              provider: provider, decode: nil, shouldInterpolate: false,
                                              intent: .defaultIntent))
            let output = try require(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
            CGImageDestinationAddImage(output, cgImage, nil)
            guard CGImageDestinationFinalize(output) else { throw CocoaError(.fileWriteUnknown) }
        }
        func firstComponent(_ image: CGImage?) -> UInt8? {
            guard let image, let context = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8,
                                                     bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                                                     bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
            context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            return context.data?.load(as: UInt8.self)
        }

        let dark = directory.appendingPathComponent("dark.png")
        let light = directory.appendingPathComponent("light.png")
        let link = directory.appendingPathComponent("linked.png")
        try image(0, at: dark)
        try image(255, at: light)
        let fileManager = FileManager.default
        try fileManager.createSymbolicLink(at: link, withDestinationURL: dark)
        let pinned = try require(FileImageSource(link))
        try fileManager.removeItem(at: link)
        try fileManager.createSymbolicLink(at: link, withDestinationURL: light)
        let decoded = PhotoSearchVision.thumbnail(from: pinned)
        let unrelated = PhotoSearchVision.thumbnail(from: try require(FileImageSource(link)))
        try fileManager.removeItem(at: link)
        try fileManager.createSymbolicLink(at: link, withDestinationURL: dark)
        check(firstComponent(decoded) == 0 && firstComponent(unrelated) == 255,
              "production thumbnail decoding remains bound to the target opened before a symlink ABA")
    }

    private static func exerciseFolderSearch(in directory: URL, check: (Bool, String) -> Void) async throws {
        let root = directory.appendingPathComponent("folder-index", isDirectory: true)
        let input = directory.appendingPathComponent("inputs", isDirectory: true)
        let other = directory.appendingPathComponent("other-inputs", isDirectory: true)
        for folder in [input, other] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        }
        let photo = input.appendingPathComponent("photo.jpg")
        let limitedPhoto = input.appendingPathComponent("limited.jpg").standardizedFileURL
        let otherPhoto = other.appendingPathComponent(photo.lastPathComponent)
        try Data([1]).write(to: photo)
        try Data([1]).write(to: limitedPhoto)
        try FileManager.default.linkItem(at: photo, to: otherPhoto)

        func seed() async {
            let model = FolderModel(photoSearchIndex: PhotoSearchIndex(root: root))
            model.open(url: photo)
            let engine = EpiczPhotoSearch(labelsURL: nil) { url, _ in
                url == limitedPhoto ? .init(categories: nil, text: "Temporary text", isTextLimited: true)
                    : .init(text: "Synthetic OCR Text")
            }
            let results = await EpiczPhotoSearchSelfTest.collect(engine, query: "synthetic", mode: .text,
                                                                urls: model.photoSearchCandidates,
                                                                indexSource: model.photoSearchIndexSource)
            check(results == [photo.standardizedFileURL], "folder search writes successful local recognition")
            let limited = await EpiczPhotoSearchSelfTest.collect(engine, query: "temporary", mode: .text,
                                                                urls: model.photoSearchCandidates,
                                                                indexSource: model.photoSearchIndexSource)
            check(limited == [limitedPhoto], "folder search finds limited OCR in memory")
            model.clear()
        }
        await seed()

        let model = FolderModel(photoSearchIndex: PhotoSearchIndex(root: root))
        model.open(url: input)
        let engine = EpiczPhotoSearch(labelsURL: nil) { _, _ in .init() }
        let results = await EpiczPhotoSearchSelfTest.collect(engine, query: "synthetic", mode: .text,
                                                            urls: model.photoSearchCandidates,
                                                            indexSource: model.photoSearchIndexSource)
        check(results == [photo.standardizedFileURL], "folder search restores OCR with a new engine and store")
        let limited = await EpiczPhotoSearchSelfTest.collect(engine, query: "temporary", mode: .text,
                                                            urls: model.photoSearchCandidates,
                                                            indexSource: model.photoSearchIndexSource)
        check(limited.isEmpty, "folder search does not store limited OCR")
        model.open(url: other)
        let isolated = await EpiczPhotoSearchSelfTest.collect(engine, query: "synthetic", mode: .text,
                                                             urls: model.photoSearchCandidates,
                                                             indexSource: model.photoSearchIndexSource)
        check(isolated.isEmpty, "folder search isolates hard links with the same asset name and stamp")
        try Data([2]).write(to: photo, options: .atomic)
        model.open(url: input)
        let invalidated = await EpiczPhotoSearchSelfTest.collect(engine, query: "synthetic", mode: .text,
                                                                 urls: model.photoSearchCandidates,
                                                                 indexSource: model.photoSearchIndexSource)
        check(invalidated.isEmpty, "folder search rejects persisted data after an atomic file replacement")
        model.clear()
    }

    private static func exerciseLibrarySearch(in directory: URL, check: (Bool, String) -> Void) async throws {
        let root = directory.appendingPathComponent("library-index", isDirectory: true)
        let source = PhotoSearchIndex.Source.photos("system fixture")
        let date = Date(timeIntervalSince1970: 1)
        let dimensions = CGSize(width: 100, height: 100)
        let asset = LibraryImageItem(id: "asset", pixelSize: dimensions, modificationDate: date)
        let cloud = LibraryImageItem(id: "cloud", pixelSize: dimensions, modificationDate: date)
        let undated = LibraryImageItem(id: "undated", pixelSize: dimensions, modificationDate: nil)
        let limited = LibraryImageItem(id: "limited", pixelSize: dimensions, modificationDate: date)

        func seed() async {
            let lease = PhotoSearchIndex(root: root).open(source)
            let engine = LibrarySearchEngine(indexSource: { lease }, analyzer: { item, _ in
                if item == cloud { return .init(filename: "cloud-only.jpg") }
                if item == limited { return .init(text: "Temporary text", isTextLimited: true) }
                return .init(text: "Recovered OCR", filename: "old filename.jpg")
            })
            let matches = await libraryMatches(engine, items: [asset, cloud, undated], query: "recovered")
            check(matches == [asset.id, undated.id], "Photos searches fresh local recognition")
            let limitedMatches = await libraryMatches(engine, items: [asset, limited], query: "temporary")
            check(limitedMatches == [limited.id], "Photos search finds limited OCR in memory")
            lease.close()
        }
        await seed()

        let lease = PhotoSearchIndex(root: root).open(source)
        let reopened = LibrarySearchEngine(indexSource: { lease }, readIndexMetadata: { _ in .init(filename: "new filename.jpg") })
        let matches = await libraryMatches(reopened, items: [asset, cloud, undated], query: "recovered")
        check(matches == [asset.id], "Photos reopens recognition for local versioned assets only")
        let limitedMatches = await libraryMatches(reopened, items: [asset, limited], query: "temporary")
        check(limitedMatches.isEmpty, "Photos search does not store limited OCR")
        let oldName = await libraryMatches(reopened, items: [asset, cloud], query: "old filename")
        let newName = await libraryMatches(reopened, items: [asset, cloud], query: "new filename")
        check(oldName.isEmpty && newName == [asset.id], "Photos reads the current filename separately from persisted recognition")
        let changed = LibraryImageItem(id: asset.id, pixelSize: dimensions, modificationDate: date.addingTimeInterval(1))
        let changedMatches = await libraryMatches(reopened, items: [changed], query: "recovered")
        check(changedMatches.isEmpty, "Photos invalidates recognition after an asset version changes")
        let revoked = LibrarySearchEngine(indexSource: { lease }, readIndexMetadata: { _ in nil })
        let inaccessible = await libraryMatches(revoked, items: [asset], query: "recovered")
        check(inaccessible.isEmpty, "Photos rejects a persisted hit when current access cannot be verified")
        var currentLibrary = lease
        let differentAlbum = LibrarySearchEngine(indexSource: { currentLibrary }, readIndexMetadata: { _ in .init(filename: nil) })
        let albumMatches = await libraryMatches(differentAlbum, items: [asset], query: "recovered")
        let outOfScope = await libraryMatches(differentAlbum, items: [cloud], query: "recovered")
        check(albumMatches == [asset.id] && outOfScope.isEmpty, "Photos shares valid local recognition across album scopes")
        currentLibrary = PhotoSearchIndex(root: root).open(.photos("a different All Photos collection"))
        let otherMatches = await libraryMatches(differentAlbum, items: [asset], query: "recovered")
        check(otherMatches.isEmpty, "switching Photos libraries isolates memory and disk even with identical local asset IDs and versions")
        let added = LibraryImageItem(id: "added", pixelSize: dimensions, modificationDate: date)
        let updated = LibrarySearchEngine(indexSource: { lease }, analyzer: { _, _ in .init(text: "latest") })
        let updates = await libraryMatches(updated, items: [changed, added], query: "latest")
        let afterUpdates = LibrarySearchEngine(indexSource: { lease }, readIndexMetadata: { _ in .init(filename: nil) })
        let updatedMatches = await libraryMatches(afterUpdates, items: [changed, added], query: "latest")
        let obsoleteMatches = await libraryMatches(afterUpdates, items: [asset], query: "recovered")
        check(updates == [changed.id, added.id] && updatedMatches == updates && obsoleteMatches.isEmpty,
              "edited and newly added assets persist their own recognition without serving the obsolete revision")
        currentLibrary.close()
        lease.close()
    }

    private static func libraryMatches(_ engine: LibrarySearchEngine, items: [LibraryImageItem], query: String) async -> Set<String> {
        await withCheckedContinuation { continuation in
            var matches: Set<String> = []
            engine.search(query: query, mode: .text, items: items) { _, event in
                switch event {
                case .progress(let item, let isMatch, _, _, _):
                    if isMatch { matches.insert(item.id) }
                case .finished, .failed:
                    continuation.resume(returning: matches)
                }
            }
        }
    }

    private static func require<T>(_ value: T?) throws -> T {
        guard let value else { throw CocoaError(.fileReadUnknown) }
        return value
    }
}
#endif
