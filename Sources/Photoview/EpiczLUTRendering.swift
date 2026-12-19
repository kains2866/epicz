import CoreGraphics
import CoreImage
import CoreImage.CIFilterBuiltins
import Darwin
import Foundation
import ImageIO

enum EpiczLUTRendering {
    enum ExportError: LocalizedError, Equatable {
        case invalidToken
        case assetChanged(UUID)

        var errorDescription: String? {
            switch self {
            case .invalidToken:
                return "The export LUT selection is invalid."
            case .assetChanged(let id):
                return "The imported LUT \(id.uuidString) changed while it was being loaded. Try exporting again."
            }
        }
    }

    static func handlesExportToken(_ token: String) -> Bool {
        EpiczExportLUTToken.isLUTEffect(token)
    }

    static func renderExport(image: CGImage, token: String, store: EpiczLUTStore,
                             preview: Bool = false, cancelled: () -> Bool = { false }) throws -> CGImage {
        guard let selection = EpiczExportLUTToken.decode(token) else { throw ExportError.invalidToken }
        let asset = EpiczLUTAsset(id: selection.id, name: selection.id.uuidString)
        let renderer = preview ? ExportRenderer.preview : ExportRenderer.shared
        return try renderer.render(image, asset: asset, intensity: selection.intensity, store: store, cancelled: cancelled)
    }

    struct ViewerSource: Sendable {
        let url: URL
        let revision: UUID
        let turns: Int
        let degrees: Double
        let crop: Straighten.CropSpec?
        let displayLongEdge: Int
        var displayProfile: CGColorSpace? = nil

        func matches(_ other: Self) -> Bool {
            url == other.url && revision == other.revision && turns == other.turns && degrees == other.degrees
                && crop?.crop == other.crop?.crop && crop?.space == other.crop?.space
                && displayLongEdge == other.displayLongEdge && displayProfile == other.displayProfile
        }
    }

    @MainActor
    final class Preview {
        private var pending: Task<Void, Never>?
        private var generation: UInt64 = 0
        private var rendering = false
        private var waiting: CheckedContinuation<Bool, Never>?
        private var cache: ViewerCache?

        #if DEBUG
        var hasWaitingRequest: Bool { waiting != nil }
        #endif

        deinit {
            pending?.cancel()
            waiting?.resume(returning: false)
            waiting = nil
        }

        @discardableResult
        func request(
            image: CGImage,
            selection: EpiczLUTPanel.Selection?,
            completion: @escaping @MainActor (Result<CGImage, Error>) -> Void
        ) -> Task<Void, Never> {
            request(completion: completion) {
                guard let selection else { return image }
                return try await selection.render(image)
            }
        }

        func request(source: ViewerSource, selection: EpiczLUTPanel.Selection,
                      load: (@Sendable (URL) -> CGImage?)? = nil,
                      completion: @escaping @MainActor (Result<CGImage, Error>) -> Void) -> Task<Void, Never> {
            let current = cache.flatMap { $0.source.matches(source) ? $0 : nil } ?? ViewerCache(source)
            return request(cache: current, completion: completion) {
                try await ViewerRenderJob { job in
                    try renderViewer(source, selection: selection, load: load, cache: current, job: job)
                }.value()
            }
        }

        func request(base: CGImage, geometry: CGImage, recipe: LibraryEditRecipe, resolved: EpiczLUT,
                     completion: @escaping @MainActor (Result<CGImage, Error>) -> Void) {
            _ = request(completion: completion) {
                try await ViewerRenderJob { job in
                    try job.checkCancellation()
                    return try recipe.render(source: base, store: nil, geometry: geometry, resolved: resolved)
                }.value()
            }
        }

        private func release() {
            if let waiting {
                self.waiting = nil
                waiting.resume(returning: true)
            } else { rendering = false }
        }

        private func request(cache: ViewerCache? = nil, completion: @escaping @MainActor (Result<CGImage, Error>) -> Void,
                             render: @escaping () async throws -> CGImage) -> Task<Void, Never> {
            cancel()
            self.cache = cache
            let requestGeneration = generation
            let task = Task { [weak self] in
                guard !Task.isCancelled else { return }
                // An async instance method would retain the preview across suspension
                // and prevent deinit from cancelling the queued request.
                let acquired = await withCheckedContinuation { continuation in
                    guard let self else { continuation.resume(returning: false); return }
                    if self.rendering { self.waiting = continuation }
                    else {
                        self.rendering = true
                        continuation.resume(returning: true)
                    }
                }
                guard acquired else { return }
                defer { self?.release() }
                let result: Result<CGImage, Error>
                do {
                    try Task.checkCancellation()
                    result = .success(try await render())
                } catch {
                    result = .failure(error)
                }
                guard let self, self.generation == requestGeneration else { return }
                self.pending = nil
                guard !Task.isCancelled else { return }
                completion(result)
            }
            pending = task
            return task
        }

        func cancel() {
            generation &+= 1
            pending?.cancel()
            pending = nil
            waiting?.resume(returning: false)
            waiting = nil
            cache = nil
        }
    }

    private final class ViewerRenderJob: Operation, @unchecked Sendable {
        private static let queue: OperationQueue = {
            let queue = OperationQueue()
            queue.qualityOfService = .userInitiated
            queue.maxConcurrentOperationCount = 2
            return queue
        }()

        private let render: @Sendable (ViewerRenderJob) throws -> CGImage
        private let lock = NSLock()
        private var stopped = false
        private var continuation: CheckedContinuation<CGImage, Error>?

        init(render: @escaping @Sendable (ViewerRenderJob) throws -> CGImage) {
            self.render = render
        }

        func value() async throws -> CGImage {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    self.continuation = continuation
                    Self.queue.addOperation(self)
                }
            } onCancel: {
                // A synchronous decode may still be running. Release the preview slot only
                // after main() finishes, so a burst cannot occupy both viewer workers.
                self.lock.withLock { self.stopped = true }
            }
        }

        override func main() {
            finish(Result {
                try checkCancellation()
                return try autoreleasepool { try render(self) }
            })
        }

        func checkCancellation() throws {
            if lock.withLock({ stopped }) { throw CancellationError() }
        }

        private func finish(_ result: Result<CGImage, Error>) {
            let waiting = lock.withLock {
                let waiting = continuation
                continuation = nil
                return waiting
            }
            waiting?.resume(with: result)
        }
    }

    // Only the single running job of its owning Preview accesses the decoded pixels.
    private final class ViewerCache: @unchecked Sendable {
        let source: ViewerSource
        private typealias Pixels = (CGImage, CGImagePropertyOrientation, CGColorSpace, ViewerRaster)
        private var entry: (FileIdentity, Pixels)?

        init(_ source: ViewerSource) { self.source = source }

        private func version() -> FileIdentity? {
            var metadata = stat()
            return stat(source.url.path, &metadata) == 0 ? FileIdentity(metadata: metadata) : nil
        }

        func pixels(load: (@Sendable (URL) -> CGImage?)?) throws -> (CGImage, CGImagePropertyOrientation, CGColorSpace, ViewerRaster) {
            let stamp = version()
            if let entry, entry.0 == stamp { return entry.1 }
            entry = nil
            let (image, orientation) = load.map { ($0(source.url), CGImagePropertyOrientation.up) } ?? openViewerImage(source.url)
            guard let image else { throw CocoaError(.fileReadCorruptFile, userInfo: [NSURLErrorKey: source.url]) }
            guard let profile = image.colorSpace else { throw EpiczLUTError.unsupportedColorSpace }
            let base = profile.model == .indexed ? profile.baseColorSpace ?? profile : profile
            guard base.model == .rgb || base.model == .monochrome else { throw EpiczLUTError.unsupportedColorSpace }
            let raster = try ViewerRaster(image, profile: base)
            let pixels = (image, orientation, base, raster)
            if let stamp, stamp == version(), raster.storage.byteCount <= 128 * 1024 * 1024,
               image.bytesPerRow <= (128 * 1024 * 1024 - raster.storage.byteCount) / image.height {
                entry = (stamp, pixels)
            }
            return pixels
        }
    }

    private static func renderViewer(_ source: ViewerSource, selection: EpiczLUTPanel.Selection,
                                     load: (@Sendable (URL) -> CGImage?)?, cache: ViewerCache, job: ViewerRenderJob) throws -> CGImage {
        let (original, orientation, base, raster) = try cache.pixels(load: load)
        try job.checkCancellation()
        let originalImage = CIImage(cgImage: original)
        let oriented = originalImage.oriented(orientation)
        let turns = ((source.turns % 4) + 4) % 4
        let turnedWidth = turns % 2 == 0 ? oriented.extent.width : oriented.extent.height
        let crop = Straighten.scaledCrop(source.crop, turnedWidth: turnedWidth)
        let usesBitmapQuarterTurn = turns != 0 && source.degrees == 0 && crop == nil
            && !ImageLoader.usesCoreImageForQuarterTurn(original)
        let hasGeometry = turns != 0 || source.degrees != 0 || crop != nil
        let deep = original.bitsPerComponent > 8
        let colorSpace = hasGeometry && (base.model != .rgb || usesBitmapQuarterTurn) ? EpiczLUT.sRGB : raster.profile
        let gradeFormat: CIFormat = !deep ? .RGBA8 :
            (original.bitmapInfo.contains(.floatComponents) || hasGeometry ? .RGBAf : .RGBA16)
        func prepare(_ image: CIImage) -> CIImage {
            Straighten.preparedImage(image.oriented(orientation), quarterTurns: turns,
                                     degrees: source.degrees, crop: crop)
        }
        let geometry = prepare(originalImage)
        let origin = geometry.extent.origin
        let prepared = geometry.transformed(by: CGAffineTransform(translationX: -origin.x, y: -origin.y))
        let edge = max(prepared.extent.width, prepared.extent.height)
        let scale = source.displayLongEdge > 0 && CGFloat(source.displayLongEdge) < edge
            ? CGFloat(source.displayLongEdge) / edge : 1
        let bounds = CGRect(x: 0, y: 0, width: max(1, (prepared.extent.width * scale).rounded()),
                            height: max(1, (prepared.extent.height * scale).rounded()))
        func resize(_ image: CIImage) throws -> CIImage {
            if scale == 1 { return image }
            let lanczos = CIFilter.lanczosScaleTransform()
            lanczos.scale = Float(scale)
            lanczos.inputImage = image
            guard let scaled = lanczos.outputImage else { throw EpiczLUTError.renderingFailed }
            return scaled.clampedToExtent().cropped(to: bounds)
        }
        let resizeGraph = try resize(prepared)
        let gradeContext = EpiczLUT.makeContext()
        let outputContext = CIContext(options: [.cacheIntermediates: false])
        defer {
            gradeContext.clearCaches()
            outputContext.clearCaches()
        }
        let format = scale < 1 && deep ? .RGBAh : gradeFormat
        let sourceTileEdge = 1536
        let tileEdge = max(1, Int(CGFloat(sourceTileEdge) * scale))
        return try renderViewerTiles(bounds: bounds, tileEdge: tileEdge, format: format, colorSpace: colorSpace,
                                     context: outputContext, job: job) { tile in
            let gradeRect = resizeGraph.regionOfInterest(for: prepared, in: tile).integral.intersection(prepared.extent)
            let originalRect = prepared.regionOfInterest(for: originalImage, in: gradeRect).integral
                .intersection(originalImage.extent)
            let imageRect = CGRect(x: originalRect.minX, y: originalImage.extent.maxY - originalRect.maxY,
                                   width: originalRect.width, height: originalRect.height)
            let cropped = try raster.image(in: imageRect)
            let region = CIImage(cgImage: cropped)
                .transformed(by: CGAffineTransform(translationX: originalRect.minX, y: originalRect.minY))
                .clampedToExtent().cropped(to: originalImage.extent)
            var tileInput = prepare(region)
            if hasGeometry {
                let preparedProfile = usesBitmapQuarterTurn && base.model == .rgb ? base : colorSpace
                let geometryRect = gradeRect.offsetBy(dx: origin.x, dy: origin.y)
                guard var geometry = outputContext.createCGImage(tileInput, from: geometryRect,
                                                                 format: deep ? .RGBAh : .RGBA8,
                                                                 colorSpace: preparedProfile) else {
                    throw EpiczLUTError.renderingFailed
                }
                if usesBitmapQuarterTurn && preparedProfile != colorSpace {
                    guard let bitmap = CGContext(data: nil, width: geometry.width, height: geometry.height,
                                                 bitsPerComponent: 8, bytesPerRow: 0, space: colorSpace,
                                                 bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
                        throw EpiczLUTError.renderingFailed
                    }
                    bitmap.draw(geometry, in: CGRect(origin: .zero, size: gradeRect.size))
                    guard let converted = bitmap.makeImage() else { throw EpiczLUTError.renderingFailed }
                    geometry = converted
                }
                tileInput = CIImage(cgImage: geometry)
                    .transformed(by: CGAffineTransform(translationX: gradeRect.minX, y: gradeRect.minY))
            }
            let graded = try selection.lut.gradedImage(tileInput, intensity: selection.intensity)
            guard let pixels = gradeContext.createCGImage(graded, from: gradeRect, format: gradeFormat,
                                                           colorSpace: colorSpace) else {
                throw EpiczLUTError.renderingFailed
            }
            try job.checkCancellation()
            let gradedRegion = CIImage(cgImage: pixels)
                .transformed(by: CGAffineTransform(translationX: gradeRect.minX, y: gradeRect.minY))
                .clampedToExtent().cropped(to: prepared.extent)
            return try resize(gradedRegion)
        }
    }

    private static func openViewerImage(_ url: URL) -> (CGImage?, CGImagePropertyOrientation) {
        if !CleanupUnit.isRaw(url), !Video.isVideo(url),
           let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
           let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCache: false] as CFDictionary),
           let space = image.colorSpace, [.rgb, .monochrome, .indexed].contains(space.model) {
            let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
            let value = props?[kCGImagePropertyOrientation] as? UInt32 ?? 1
            return (image, CGImagePropertyOrientation(rawValue: value) ?? .up)
        }
        return (ImageLoader.decodedFull(url: url), .up)
    }

    private final class PixelStorage {
        let address: UnsafeMutableRawPointer
        let byteCount: Int

        init(rowBytes: Int, height: Int) throws {
            let (byteCount, overflow) = rowBytes.multipliedReportingOverflow(by: height)
            guard !overflow, byteCount > 0,
                  let address = mmap(nil, byteCount, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0),
                  address != MAP_FAILED else { throw EpiczLUTError.renderingFailed }
            self.address = address
            self.byteCount = byteCount
        }

        deinit {
            munmap(address, byteCount)
        }

        func provider() -> CGDataProvider? {
            let owner = Unmanaged.passRetained(self)
            let provider = CGDataProvider(dataInfo: owner.toOpaque(), data: address, size: byteCount) { info, _, _ in
                if let info { Unmanaged<PixelStorage>.fromOpaque(info).release() }
            }
            if provider == nil { owner.release() }
            return provider
        }
    }

    private struct PixelLayout {
        let componentBytes: Int
        let bitmapInfo: CGBitmapInfo

        init(_ format: CIFormat) {
            var info = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
            switch format {
            case .RGBAh:
                componentBytes = 2
                info.formUnion([.floatComponents, .byteOrder16Little])
            case .RGBAf:
                componentBytes = 4
                info.formUnion([.floatComponents, .byteOrder32Little])
            case .RGBA16:
                componentBytes = 2
                info.insert(.byteOrder16Little)
            default:
                componentBytes = 1
            }
            bitmapInfo = info
        }

        func rowBytes(width: Int) -> Int {
            (width * componentBytes * 4 + 63) & ~63
        }

        func image(width: Int, height: Int, rowBytes: Int, colorSpace: CGColorSpace,
                   provider: CGDataProvider) -> CGImage? {
            CGImage(width: width, height: height, bitsPerComponent: componentBytes * 8,
                    bitsPerPixel: componentBytes * 32, bytesPerRow: rowBytes, space: colorSpace,
                    bitmapInfo: bitmapInfo, provider: provider, decode: nil, shouldInterpolate: true,
                    intent: .defaultIntent)
        }
    }

    private struct ViewerRaster {
        let profile: CGColorSpace
        let storage: PixelStorage
        let layout: PixelLayout
        let rowBytes: Int

        init(_ source: CGImage, profile: CGColorSpace) throws {
            let displayProfile = profile.model == .rgb ? profile : EpiczLUT.outputProfile(for: profile)
            let float = source.bitmapInfo.contains(.floatComponents)
            let format: CIFormat = source.bitsPerComponent <= 8 ? .RGBA8 :
                (float ? (source.bitsPerComponent <= 16 ? .RGBAh : .RGBAf) : .RGBA16)
            let layout = PixelLayout(format)
            let rowBytes = layout.rowBytes(width: source.width)
            let storage = try PixelStorage(rowBytes: rowBytes, height: source.height)
            try autoreleasepool {
                guard let bitmap = CGContext(data: storage.address, width: source.width, height: source.height,
                                             bitsPerComponent: layout.componentBytes * 8, bytesPerRow: rowBytes,
                                             space: displayProfile, bitmapInfo: layout.bitmapInfo.rawValue) else {
                    throw EpiczLUTError.renderingFailed
                }
                bitmap.setBlendMode(.copy)
                bitmap.draw(source, in: CGRect(x: 0, y: 0, width: source.width, height: source.height))
            }
            self.profile = displayProfile
            self.storage = storage
            self.layout = layout
            self.rowBytes = rowBytes
        }

        func image(in rect: CGRect) throws -> CGImage {
            guard !rect.isEmpty else { throw EpiczLUTError.renderingFailed }
            let width = Int(rect.width)
            let height = Int(rect.height)
            let pixelBytes = layout.componentBytes * 4
            let tileRowBytes = layout.rowBytes(width: width)
            let start = Int(rect.minY) * rowBytes + Int(rect.minX) * pixelBytes
            let tile = try PixelStorage(rowBytes: tileRowBytes, height: height)
            for row in 0..<height {
                tile.address.advanced(by: row * tileRowBytes).copyMemory(
                    from: storage.address.advanced(by: start + row * rowBytes), byteCount: width * pixelBytes
                )
            }
            guard let provider = tile.provider(),
                  let image = layout.image(width: width, height: height, rowBytes: tileRowBytes,
                                           colorSpace: profile, provider: provider) else {
                throw EpiczLUTError.renderingFailed
            }
            return image
        }
    }

    private static func renderViewerTiles(bounds: CGRect, tileEdge: Int, format: CIFormat, colorSpace: CGColorSpace,
                                          context: CIContext, job: ViewerRenderJob,
                                          makeTile: (CGRect) throws -> CIImage) throws -> CGImage {
        let width = Int(bounds.width)
        let height = Int(bounds.height)
        let layout = PixelLayout(format)
        let rowBytes = layout.rowBytes(width: width)
        let storage = try PixelStorage(rowBytes: rowBytes, height: height)
        let destination = CIRenderDestination(bitmapData: storage.address, width: width, height: height,
                                              bytesPerRow: rowBytes, format: format)
        destination.colorSpace = colorSpace
        destination.alphaMode = .premultiplied
        destination.isFlipped = true
        for row in stride(from: 0, to: height, by: tileEdge) {
            for column in stride(from: 0, to: width, by: tileEdge) {
                try job.checkCancellation()
                let rect = CGRect(x: column, y: row, width: min(tileEdge, width - column),
                                  height: min(tileEdge, height - row))
                try autoreleasepool {
                    let tile = try makeTile(rect)
                    let task = try context.startTask(toRender: tile, from: rect, to: destination, at: rect.origin)
                    _ = try task.waitUntilCompleted()
                }
            }
        }
        try job.checkCancellation()
        guard let provider = storage.provider(),
              let output = layout.image(width: width, height: height, rowBytes: rowBytes,
                                        colorSpace: colorSpace, provider: provider) else {
            throw EpiczLUTError.renderingFailed
        }
        return output
    }

    private final class ExportRenderer: @unchecked Sendable {
        static let shared = ExportRenderer()
        static let preview = ExportRenderer()

        private let lock = NSLock()
        private let context = EpiczLUT.makeContext()
        private var cache: [(identity: FileIdentity, lut: EpiczLUT)] = []
        private let cacheCapacity = 8

        func render(_ image: CGImage, asset: EpiczLUTAsset, intensity: Double, store: EpiczLUTStore,
                    cancelled: () -> Bool) throws -> CGImage {
            try lock.withLock {
                guard !cancelled() else { throw CancellationError() }
                let identity = try FileIdentity.read(asset: asset, store: store)
                let lut: EpiczLUT
                if let index = cache.firstIndex(where: { $0.identity == identity }) {
                    lut = cache.remove(at: index).lut
                } else {
                    lut = try store.load(asset)
                    guard try FileIdentity.read(asset: asset, store: store) == identity else {
                        throw ExportError.assetChanged(asset.id)
                    }
                    if cache.count == cacheCapacity { cache.removeFirst() }
                }
                cache.append((identity, lut))
                guard !cancelled() else { throw CancellationError() }
                return try lut.render(image, intensity: intensity, context: context)
            }
        }
    }

    private struct FileIdentity: Equatable {
        let metadata: stat

        static func == (left: Self, right: Self) -> Bool {
            let lhs = left.metadata
            let rhs = right.metadata
            return lhs.st_dev == rhs.st_dev && lhs.st_ino == rhs.st_ino && lhs.st_size == rhs.st_size
                && lhs.st_mtimespec.tv_sec == rhs.st_mtimespec.tv_sec
                && lhs.st_mtimespec.tv_nsec == rhs.st_mtimespec.tv_nsec
                && lhs.st_ctimespec.tv_sec == rhs.st_ctimespec.tv_sec
                && lhs.st_ctimespec.tv_nsec == rhs.st_ctimespec.tv_nsec
        }

        static func read(asset: EpiczLUTAsset, store: EpiczLUTStore) throws -> Self {
            let root = store.rootDirectory
            guard root.isFileURL, !root.lastPathComponent.isEmpty else { throw EpiczLUTError.invalidFile(root) }
            let parent = root.deletingLastPathComponent()
            let cubes = root.appendingPathComponent("Cubes", isDirectory: true)
            let file = cubes.appendingPathComponent("\(asset.id.uuidString).cube")
            let directoryFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
            do {
                let parentFD = try openFile(parent, at: AT_FDCWD, flags: directoryFlags)
                defer { close(parentFD) }
                let rootFD = try openFile(root, at: parentFD, flags: directoryFlags)
                defer { close(rootFD) }
                let cubesFD = try openFile(cubes, at: rootFD, flags: directoryFlags)
                defer { close(cubesFD) }
                let fileFD = try openFile(file, at: cubesFD, flags: O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
                defer { close(fileFD) }
                var metadata = stat()
                guard fstat(fileFD, &metadata) == 0 else { throw EpiczLUTError.fileAccess(file, errno) }
                guard metadata.st_mode & S_IFMT == S_IFREG else { throw EpiczLUTError.invalidFile(file) }
                return Self(metadata: metadata)
            } catch EpiczLUTError.fileAccess(_, ENOENT) {
                throw EpiczLUTError.missingLUT(asset.id)
            }
        }

        private static func openFile(_ url: URL, at directory: Int32, flags: Int32) throws -> Int32 {
            let path = directory == AT_FDCWD ? url.path : url.lastPathComponent
            let descriptor = openat(directory, path, flags)
            guard descriptor >= 0 else { throw EpiczLUTError.fileAccess(url, errno) }
            return descriptor
        }
    }
}
