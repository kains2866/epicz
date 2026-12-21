import AppKit
import AVFoundation
import Photos
import UniformTypeIdentifiers

/// Never combine an original with an adjusted companion or guess between variants.
enum LivePair {
    static func nativePayload(_ object: Any) -> Any? {
        if let writer = object as? NSItemProviderWriting {
            let provider = NSItemProvider(object: writer)
            if provider.hasItemConformingToTypeIdentifier(UTType.livePhoto.identifier) { return provider }
        }
        if let writer = object as? NSPasteboardWriting,
           writer.writableTypes(for: .general).contains(where: { $0.rawValue == UTType.livePhoto.identifier }) { return writer }
        return nil
    }

    static func indices(_ types: [PHAssetResourceType]) throws -> [Int] {
        let adjusted = types.contains(.fullSizePhoto) || types.contains(.fullSizePairedVideo)
        let expected: [PHAssetResourceType] = adjusted ? [.fullSizePhoto, .fullSizePairedVideo] : [.photo, .pairedVideo]
        return try expected.map { type in
            let matches = types.indices.filter { types[$0] == type }
            guard matches.count == 1 else { throw LibraryEditingError.invalidInput }
            return matches[0]
        }
    }

    static func verify(_ still: URL, _ movie: URL) async throws {
        guard let source = CGImageSourceCreateWithURL(still as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
              let maker = properties[kCGImagePropertyMakerAppleDictionary as String] as? [String: Any],
              let id = maker["17"] as? String, !id.isEmpty else { throw LibraryEditingError.invalidInput }
        let asset = AVURLAsset(url: movie)
        let identifiers = try await asset.load(.metadata).filter { $0.identifier == .quickTimeMetadataContentIdentifier }
        guard identifiers.count == 1, try await identifiers[0].load(.stringValue) == id,
              try await !asset.loadTracks(withMediaType: .video).isEmpty else { throw LibraryEditingError.invalidInput }
    }
}

final class LiveShareDirectory: Sendable {
    let directory: URL
    init() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
    }
    deinit { try? FileManager.default.removeItem(at: directory) }

    func stage(still: URL, movie: URL) async throws -> LibraryShareFiles {
        var urls = [URL]()
        for source in [still, movie] {
            try Task.checkCancellation()
            let values = try source.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values.isRegularFile == true, values.isSymbolicLink == false, !LibraryPhotoPackage.contains(source)
            else { throw LibraryEditingError.invalidInput }
            let copy = directory.appendingPathComponent("Live Photo").appendingPathExtension(source.pathExtension)
            try FileManager.default.copyItem(at: source, to: copy)
            urls.append(copy)
        }
        try await LivePair.verify(urls[0], urls[1])
        return LibraryShareFiles(urls: urls, owner: self)
    }

    func stage(_ photo: PHLivePhoto) async throws -> LibraryShareFiles {
        let resources = PHAssetResource.assetResources(for: photo)
        let pair = try LivePair.indices(resources.map(\.type)).map { resources[$0] }
        var urls = [URL]()
        for resource in pair {
            try Task.checkCancellation()
            guard let type = resource.libraryContentType, type.conforms(to: urls.isEmpty ? .image : .movie),
                  let ext = type.preferredFilenameExtension, !ext.isEmpty, ext.allSatisfy({ $0.isLetter || $0.isNumber })
            else { throw LibraryEditingError.invalidInput }
            let url = directory.appendingPathComponent("Live Photo").appendingPathExtension(ext)
            guard FileManager.default.createFile(atPath: url.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
            let file = try FileHandle(forWritingTo: url)
            defer { try? file.close() }
            try await ResourceTransfer(SystemDetailsAccess()).copy(resource, into: file, network: false)
            urls.append(url)
        }
        try await LivePair.verify(urls[0], urls[1])
        return LibraryShareFiles(urls: urls, owner: self)
    }
}

@MainActor
final class LiveShare: NSObject, NSSharingServiceDelegate, @preconcurrency NSSharingServicePickerDelegate {
    nonisolated static var title: String { L10n.t("live.share", "Share Complete Live Photo…") }
    private weak var anchor: NSView?
    private let current: () -> Bool
    private var finish: (() -> Void)?
    private var stop: (() -> Void)?
    private var sheet: NSAlert?
    private var menu: NSMenu?
    private var photo: PHLivePhoto?
    private var payload: Any?
    private var finderFiles: LibraryShareFiles?
    private var service: NSSharingService?
    private var retained: LiveShare?
    private var picker: NSSharingServicePicker?

    init(anchor: NSView, current: @escaping () -> Bool, finish: @escaping () -> Void) {
        self.anchor = anchor
        self.current = current
        self.finish = finish
    }

    func cancel() {
        guard service == nil, let done = finish else { return }
        finish = nil
        closeSheet()
        menu?.cancelTracking()
        picker?.close()
        picker = nil
        let cancelRequest = stop
        stop = nil
        cancelRequest?()
        photo = nil
        payload = nil
        finderFiles = nil
        done()
    }

    private func valid() -> Bool {
        guard finish != nil, anchor?.window != nil, current() else { cancel(); return false }
        return true
    }

    private func closeSheet() {
        guard let alert = sheet else { return }
        sheet = nil
        alert.window.sheetParent?.endSheet(alert.window)
    }

    private func prompt(_ text: String, accept: String? = nil, action: @escaping () -> Void = {}) {
        guard valid(), let window = anchor?.window else { return }
        let alert = NSAlert()
        sheet = alert
        alert.messageText = Self.title
        alert.informativeText = text
        if let accept { alert.addButton(withTitle: accept) }
        alert.addButton(withTitle: L10n.t("alert.cancel", "Cancel")).keyEquivalent = "\u{1b}"
        alert.beginSheetModal(for: window) { [weak self, weak alert] result in
            guard let self, let alert, self.sheet === alert else { return }
            self.sheet = nil
            if accept != nil && result == .alertFirstButtonReturn && self.valid() { action() }
            else { self.cancel() }
        }
    }

    func start(photo url: URL, movie: URL) {
        guard valid(), !LibraryPhotoPackage.contains(url), !LibraryPhotoPackage.contains(movie) else { cancel(); return }
        prompt(L10n.t("photoLibrary.liveLoading", "Preparing Live Photo…"))
        let task = Task { [weak self] in
            do {
                let files = try await LiveShareDirectory().stage(still: url, movie: movie)
                guard !Task.isCancelled, let self, self.valid() else { return }
                self.finderFiles = files
                let request = LivePhoto.load(photo: files.urls[0], movie: files.urls[1], targetSize: .zero) { [weak self, files] live in
                    withExtendedLifetime(files) { self?.offer(live) }
                }
                self.stop = { PHLivePhoto.cancelRequest(withRequestID: request) }
            } catch { self?.offer(nil) }
        }
        stop = { task.cancel() }
    }

    func start(item: LibraryImageItem, provider: LibraryLivePhotoProviding, source: SystemLibraryProviding, network: Bool = false) {
        guard valid() else { return }
        prompt(L10n.t("photoLibrary.liveLoading", "Preparing Live Photo…"))
        let token = provider.requestLivePhoto(item, size: PHImageManagerMaximumSize, network: network, progress: { _ in }) { [weak self] result in
            DispatchQueue.main.async {
                guard let self, self.valid() else { return }
                self.stop = nil
                switch result {
                case .photo(let photo): self.offer(photo)
                case .cloud where !network:
                    self.closeSheet()
                    self.prompt(LibraryEditingError.cloud.localizedDescription, accept: L10n.t("update.download", "Download")) { [weak self] in
                        self?.start(item: item, provider: provider, source: source, network: true)
                    }
                default: self.offer(nil)
                }
            }
        }
        stop = { source.cancel(token) }
    }

    private func offer(_ live: PHLivePhoto?) {
        guard valid(), let anchor else { return }
        stop = nil
        closeSheet()
        guard let live, finderFiles != nil || (try? LivePair.indices(PHAssetResource.assetResources(for: live).map(\.type))) != nil
        else { prompt(L10n.t("live.invalid", "A complete Live Photo is unavailable.")); return }
        photo = live
        // AppKit rejects a read-only PHLivePhoto. Never advertise its still as a Live Photo.
        guard let payload = LivePair.nativePayload(live) else { offerFiles(); return }
        self.payload = payload
        let choices = NSMenu()
        menu = choices
        choices.addItem(withTitle: L10n.t("live.native", "Share Live Photo…"), action: #selector(showPicker), keyEquivalent: "").target = self
        choices.addItem(.separator())
        choices.addItem(withTitle: L10n.t("live.files", "Share Two Files…"), action: #selector(offerFiles), keyEquivalent: "").target = self
        choices.popUp(positioning: nil, at: NSPoint(x: anchor.bounds.midX, y: anchor.bounds.midY), in: anchor)
        menu = nil
        if sheet == nil && service == nil && picker == nil { cancel() }
    }

    @objc private func showPicker() {
        guard valid(), let anchor, let payload else { return }
        let picker = NSSharingServicePicker(items: [payload])
        self.picker = picker
        picker.delegate = self
        picker.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .minY)
    }

    @objc private func choose(_ item: NSMenuItem) {
        guard valid(), let payload, let chosen = item.representedObject as? NSSharingService,
              chosen.canPerform(withItems: [payload]) else { return }
        service = chosen
        retained = self
        chosen.delegate = self
        chosen.perform(withItems: [payload])
    }

    @objc private func offerFiles() {
        prompt(L10n.t("live.disclosure", "The photo and video include metadata and sound. The recipient may see two separate files."),
               accept: L10n.t("live.files", "Share Two Files…")) { [weak self] in
            guard let self, let photo = self.photo else { return }
            self.prompt(L10n.t("photoLibrary.liveLoading", "Preparing Live Photo…"))
            let task = Task { [weak self] in
                do {
                    let files: LibraryShareFiles
                    if let staged = self?.finderFiles { files = staged }
                    else { files = try await LiveShareDirectory().stage(photo) }
                    guard !Task.isCancelled, let self, self.valid(), let anchor = self.anchor else { return }
                    self.closeSheet()
                    self.stop = LibrarySharePresentation.present(files, from: anchor) { [weak self] in self?.cancel() }
                } catch { self?.offer(nil) }
            }
            self.stop = { task.cancel() }
        }
    }

    func sharingService(_ sharingService: NSSharingService, didShareItems items: [Any]) {
        service?.delegate = nil
        service = nil
        retained = nil
        cancel()
    }

    func sharingService(_ sharingService: NSSharingService, didFailToShareItems items: [Any], error: Error) {
        self.sharingService(sharingService, didShareItems: items)
    }

    func sharingServicePicker(_ picker: NSSharingServicePicker, didChoose service: NSSharingService?) {
        guard let service else { cancel(); return }
        self.service = service
        retained = self
    }

    func sharingServicePicker(_ picker: NSSharingServicePicker, delegateFor service: NSSharingService) -> NSSharingServiceDelegate? {
        self.service = service
        retained = self
        return self
    }
}
