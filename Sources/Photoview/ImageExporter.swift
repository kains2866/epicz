import CoreGraphics
import CoreImage
import Darwin
import Foundation
import ImageIO

/// 导出选项：「导出为…」（⌘S）和「批量转换格式…」共用，上次的选择记在 UserDefaults 里
struct ExportOptions: Equatable {
    /// 带上拍摄信息（EXIF、GPS）、说明和版权（IPTC）、XMP
    var keepMetadata = true
    /// 去掉 GPS 和 IPTC/XMP 地点字段，其余照留
    var stripGPS = false
    /// 长边不超过多少像素（不放大）；nil = 不限
    var maxLongEdge: Int?
    /// 文件不超过多少字节（只对 JPEG、HEIC）；nil = 不限
    var maxBytes: Int64?
    /// 像素转成 sRGB 并标上 sRGB 描述文件；关着时保持原来的色彩空间并如实标出
    var toSRGB = false
    /// 出图前对像素再处理一遍（LUT 或 Pro 的 ExportEffect）；nil = 不处理。不记在偏好设置里
    var effect: String?
    /// 导出的副本上加水印：整份样式 + 这一次的文字（共用代码，免费功能）。nil = 不加。不记在偏好设置里；
    /// 原文件不会被改，水印只在导出、转换出来的副本里
    var watermark: WatermarkJob?
    /// 导出的副本加边框（照片 › 加边框… 的设置）。nil = 不加；不记在偏好设置里
    var border: BorderSpec?
    /// 去掉相机机身和镜头序列号及机主名（保留其余拍摄参数）
    var stripSerial = false

    private static let d = UserDefaults.standard

    static var saved: ExportOptions {
        get {
            var o = ExportOptions()
            o.keepMetadata = d.object(forKey: "export.keepMeta") as? Bool ?? true
            o.stripGPS = d.bool(forKey: "export.stripGPS")
            o.stripSerial = d.bool(forKey: "export.stripSerial")
            if d.bool(forKey: "export.longEdgeOn") { o.maxLongEdge = max(64, d.integer(forKey: "export.longEdge")) }
            if d.bool(forKey: "export.sizeOn") {
                if let bytes = d.object(forKey: "export.sizeBytes") as? Int64, bytes > 0 {
                    o.maxBytes = bytes
                } else {
                    let legacyBytes = max(0.05, d.double(forKey: "export.sizeMB")) * 1_048_576
                    o.maxBytes = Int64(exactly: legacyBytes.rounded(.towardZero)) ?? Int64.max
                }
            }
            o.toSRGB = d.bool(forKey: "export.srgb")
            return o
        }
        set {
            d.set(newValue.keepMetadata, forKey: "export.keepMeta")
            // 证件水印会自动勾上「去掉位置信息」，这一次的勾选不记到以后的普通导出里
            if newValue.watermark?.style.id != WatermarkBuiltIn.id.fixedID { d.set(newValue.stripGPS, forKey: "export.stripGPS") }
            d.set(newValue.stripSerial, forKey: "export.stripSerial")
            d.set(newValue.maxLongEdge != nil, forKey: "export.longEdgeOn")
            if let e = newValue.maxLongEdge { d.set(e, forKey: "export.longEdge") }
            d.set(newValue.maxBytes != nil, forKey: "export.sizeOn")
            d.set(newValue.maxBytes, forKey: "export.sizeBytes")
            if let b = newValue.maxBytes { d.set(Double(b) / 1_048_576, forKey: "export.sizeMB") }
            d.set(newValue.toSRGB, forKey: "export.srgb")
        }
    }

    /// 勾着但填的数字没记下来时，输入框里显示的初始值
    static var savedLongEdge: Int { d.integer(forKey: "export.longEdge") > 0 ? d.integer(forKey: "export.longEdge") : 2048 }
    static var savedSizeMB: Double { d.double(forKey: "export.sizeMB") > 0 ? d.double(forKey: "export.sizeMB") : 2 }
}

/// 导出前对像素的额外处理：Pro 在启动时装上一个函数，参数是图、导出选项里的 effect 文字、原文件；返回处理后的图（尺寸不变），
/// 失败返回 nil（按没处理）。没装（开源版）就什么都不做
enum ExportEffect {
    static var apply: ((CGImage, String, URL?) -> CGImage?)?
}

enum ImageExporter {
    /// Cancellation and the decision to publish are ordered before the final rename.
    final class Publication: @unchecked Sendable {
        private enum State { case pending, cancelled, publishing }
        private let lock = NSCondition()
        private var state = State.pending
        private var suspended = false
        private var scopeRevision = 0

        var isCancelled: Bool { lock.withLock { state == .cancelled } }

        func cancel() -> Bool {
            lock.withLock {
                guard state != .publishing else { return false }
                state = .cancelled
                lock.broadcast()
                return true
            }
        }

        func setSuspended(_ value: Bool) {
            lock.withLock {
                guard suspended != value else { return }
                suspended = value
                scopeRevision += 1
                if !value { lock.broadcast() }
            }
        }

        fileprivate func begin(validating validate: () throws -> Void) throws {
            while true {
                let revision = try lock.withLock {
                    while suspended && state == .pending { lock.wait() }
                    guard state == .pending else { throw CancellationError() }
                    return scopeRevision
                }
                let validation = Result { try validate() }
                let canPublish = try lock.withLock {
                    guard state == .pending else { throw CancellationError() }
                    guard scopeRevision == revision else { return false }
                    try validation.get()
                    state = .publishing
                    return true
                }
                if canPublish { return }
            }
        }
    }

    enum DestinationError: LocalizedError {
        case originalPhoto
        case directoryChanged
        case destinationHasACL

        var errorDescription: String? {
            switch self {
            case .originalPhoto:
                L10n.t("exp.destinationIsOriginal", "导出位置指向原图。请选择其他文件名或文件夹。")
            case .directoryChanged:
                CocoaError(.fileNoSuchFile).localizedDescription
            case .destinationHasACL:
                L10n.t("exp.destinationHasACL", "替换时无法保留目标文件的访问权限。请选择其他文件名或文件夹。")
            }
        }
    }

    struct ConfirmedDestination {
        fileprivate let directory: stat
        fileprivate let entry: stat?
        let url: URL

        fileprivate func matches(_ url: URL, directory: stat, entry: stat?) -> Bool {
            guard self.url.lastPathComponent == url.lastPathComponent, sameFile(self.directory, directory) else { return false }
            switch (self.entry, entry) {
            case (nil, nil): return true
            case let (old?, new?):
                return sameFile(old, new) && old.st_ctimespec.tv_sec == new.st_ctimespec.tv_sec &&
                    old.st_ctimespec.tv_nsec == new.st_ctimespec.tv_nsec
            default: return false
            }
        }
    }

    static func confirmDestination(_ destination: URL, source: URL, allowReplacement: Bool = true) throws -> ConfirmedDestination {
        try checkPhotosPackage(destination)
        if source.resolvingSymlinksInPath().standardizedFileURL.path == destination.resolvingSymlinksInPath().standardizedFileURL.path {
            throw DestinationError.originalPhoto
        }
        var sourceInfo = stat()
        guard stat(source.path, &sourceInfo) == 0 else { throw posixError(at: source) }
        return try withDestinationDirectory(destination) { directory, identity in
            let entry = try destinationEntry(destination, directory: directory, source: sourceInfo)
            if !allowReplacement && entry != nil { throw posixError(at: destination, code: EEXIST) }
            return ConfirmedDestination(directory: identity, entry: entry, url: destination)
        }
    }

    private static func checkPhotosPackage(_ destination: URL) throws {
        guard !ViewerWindowController.isPhotosPackage(destination),
              !ViewerWindowController.isPhotosPackage(destination.deletingLastPathComponent())
        else { throw CocoaError(.fileWriteNoPermission, userInfo: [NSURLErrorKey: destination]) }
    }

    private static func posixError(at url: URL, code: Int32 = errno) -> Error {
        if code == EEXIST {
            return CocoaError(.fileWriteFileExists, userInfo: [NSURLErrorKey: url])
        }
        return NSError(domain: NSPOSIXErrorDomain, code: Int(code), userInfo: [NSFilePathErrorKey: url.path])
    }

    private static func sameFile(_ lhs: stat, _ rhs: stat) -> Bool {
        lhs.st_dev == rhs.st_dev && lhs.st_ino == rhs.st_ino
    }

    private static func withDestinationDirectory<T>(_ url: URL, _ body: (Int32, stat) throws -> T) throws -> T {
        let parent = url.deletingLastPathComponent()
        let directory = open(parent.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard directory >= 0 else { throw posixError(at: parent) }
        defer { close(directory) }
        var identity = stat()
        guard fstat(directory, &identity) == 0 else { throw posixError(at: parent) }
        return try body(directory, identity)
    }

    private static func destinationEntry(_ url: URL, directory: Int32, source: stat) throws -> stat? {
        let name = url.lastPathComponent
        var entry = stat()
        if fstatat(directory, name, &entry, AT_SYMLINK_NOFOLLOW) != 0 {
            guard errno == ENOENT else { throw posixError(at: url) }
            return nil
        }
        var target = stat()
        if sameFile(entry, source)
            || (entry.st_mode & S_IFMT == S_IFLNK && fstatat(directory, name, &target, 0) == 0 && sameFile(target, source)) {
            throw DestinationError.originalPhoto
        }
        return entry
    }

    private static func checkDestinationACL(_ url: URL, directory: Int32, expected: stat) throws {
        let flags = O_RDONLY | O_CLOEXEC | O_NONBLOCK | (expected.st_mode & S_IFMT == S_IFLNK ? O_SYMLINK : O_NOFOLLOW)
        let fd = openat(directory, url.lastPathComponent, flags)
        guard fd >= 0 else { throw posixError(at: url) }
        defer { close(fd) }
        var actual = stat()
        guard fstat(fd, &actual) == 0 else { throw posixError(at: url) }
        guard sameFile(expected, actual),
              expected.st_ctimespec.tv_sec == actual.st_ctimespec.tv_sec,
              expected.st_ctimespec.tv_nsec == actual.st_ctimespec.tv_nsec else {
            throw posixError(at: url, code: EEXIST)
        }
        errno = 0
        if let acl = acl_get_fd_np(fd, ACL_TYPE_EXTENDED) {
            acl_free(UnsafeMutableRawPointer(acl))
            throw DestinationError.destinationHasACL
        }
        guard errno == ENOENT else { throw posixError(at: url) }
    }

    private static func clearInheritedACL(_ fd: Int32, at url: URL) throws {
        guard let inherited = acl_get_fd_np(fd, ACL_TYPE_EXTENDED) else {
            guard errno == ENOENT else { throw posixError(at: url) }
            return
        }
        acl_free(UnsafeMutableRawPointer(inherited))
        guard let empty = acl_init(0) else { throw posixError(at: url) }
        defer { acl_free(UnsafeMutableRawPointer(empty)) }
        guard acl_set_fd_np(fd, empty, ACL_TYPE_EXTENDED) == 0 else { throw posixError(at: url) }
    }

    private static func publish(_ data: Data, tags: [String], to url: URL, directory: Int32,
                                directoryIdentity: stat, source: stat, expectedEntry: stat?,
                                validateBeforePublishing: () throws -> Void, publication: Publication?,
                                cancelled: () -> Bool) throws {
        let temporary = ".epicz-export-\(UUID().uuidString)"
        guard mkdirat(directory, temporary, 0o700) == 0 else { throw posixError(at: url) }
        defer { unlinkat(directory, temporary, AT_REMOVEDIR) }
        let staging = openat(directory, temporary, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard staging >= 0 else { throw posixError(at: url) }
        defer { close(staging) }
        if expectedEntry != nil { try clearInheritedACL(staging, at: url) }
        let stagedName = "image"
        let fd = openat(staging, stagedName, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, mode_t(0o666))
        guard fd >= 0 else { throw posixError(at: url) }
        defer { unlinkat(staging, stagedName, 0) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        try file.write(contentsOf: data)
        if !tags.isEmpty { _ = Marks.writeTags(tags, descriptor: fd) }
        if let expectedEntry, expectedEntry.st_mode & S_IFMT == S_IFREG {
            guard fchmod(fd, expectedEntry.st_mode & mode_t(0o777)) == 0 else { throw posixError(at: url) }
        }
        try file.synchronize()
        func validatePublication() throws {
            try validateBeforePublishing()
            try checkPhotosPackage(url)
            var currentDirectory = stat()
            guard stat(url.deletingLastPathComponent().path, &currentDirectory) == 0,
                  sameFile(directoryIdentity, currentDirectory) else { throw DestinationError.directoryChanged }
            let current = try destinationEntry(url, directory: directory, source: source)
            if let expectedEntry {
                guard let current else { throw CocoaError(.fileNoSuchFile, userInfo: [NSURLErrorKey: url]) }
                guard sameFile(expectedEntry, current),
                      expectedEntry.st_ctimespec.tv_sec == current.st_ctimespec.tv_sec,
                      expectedEntry.st_ctimespec.tv_nsec == current.st_ctimespec.tv_nsec else {
                    throw posixError(at: url, code: EEXIST)
                }
                try checkDestinationACL(url, directory: directory, expected: expectedEntry)
            } else if current != nil {
                throw posixError(at: url, code: EEXIST)
            }
            guard !cancelled() else { throw CancellationError() }
        }
        if let publication { try publication.begin(validating: validatePublication) }
        else { try validatePublication() }
        if expectedEntry != nil {
            guard renameat(staging, stagedName, directory, url.lastPathComponent) == 0 else { throw posixError(at: url) }
            return
        }
        guard renameatx_np(staging, stagedName, directory, url.lastPathComponent, UInt32(RENAME_EXCL)) == 0 else {
            let code = errno
            if code == EEXIST { _ = try destinationEntry(url, directory: directory, source: source) }
            throw posixError(at: url, code: code)
        }
    }

    /// Publish an already rendered file without allowing replacement or re-encoding its pixels.
    static func publishNewCopy(from source: URL, to url: URL, cancelled: () -> Bool = { false }, validate: () throws -> Void) throws {
        try checkPhotosPackage(url)
        var identity = stat()
        guard stat(source.path, &identity) == 0 else { throw posixError(at: source) }
        try withDestinationDirectory(url) { directory, directoryIdentity in
            guard try destinationEntry(url, directory: directory, source: identity) == nil else {
                throw posixError(at: url, code: EEXIST)
            }
            let data: Data
            do {
                let input = try FileHandle(forReadingFrom: source)
                defer { try? input.close() }
                var bytes = Data()
                while true {
                    let chunk = try input.read(upToCount: 1 << 20) ?? Data()
                    if chunk.isEmpty { break }
                    bytes.append(chunk)
                }
                data = bytes
            } catch { throw error }
            try publish(data, tags: [], to: url, directory: directory, directoryIdentity: directoryIdentity,
                        source: identity, expectedEntry: nil, validateBeforePublishing: validate, publication: nil, cancelled: cancelled)
        }
    }

    /// A sandboxed promise may have a grant only for the receiver's exact URL.
    /// NSFilePromiseReceiver coordinates reads until the delegate reports completion.
    static func writePromisedCopy(from source: URL, to url: URL, validate: () throws -> Void) throws {
        try checkPhotosPackage(url)
        try validate()
        let input = open(source.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard input >= 0 else { throw posixError(at: source) }
        defer { close(input) }
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".epicz-promise-\(UUID().uuidString)")
        let output = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        guard output >= 0 else { throw posixError(at: url) }
        defer { close(output) }
        do {
            guard fcopyfile(input, output, nil, copyfile_flags_t(COPYFILE_DATA)) == 0, fsync(output) == 0 else { throw posixError(at: url) }
            try validate()
            let directoryURL = url.deletingLastPathComponent()
            let directory = open(directoryURL.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            guard directory >= 0 else { throw posixError(at: directoryURL) }
            defer { close(directory) }
            guard renameatx_np(directory, temporary.lastPathComponent, directory, url.lastPathComponent,
                               UInt32(RENAME_EXCL)) == 0 else { throw posixError(at: url) }
        } catch {
            var written = stat(), entry = stat()
            if fstat(output, &written) == 0, lstat(temporary.path, &entry) == 0, sameFile(written, entry) { unlink(temporary.path) }
            throw error
        }
    }

    private static func snapshotFile(_ fd: Int32, to url: URL, directory: Int32) throws {
        let name = url.lastPathComponent
        if fclonefileat(fd, directory, name, 0) == 0 { return }
        let output = openat(directory, name, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, mode_t(0o600))
        guard output >= 0 else { throw posixError(at: url) }
        defer { close(output) }
        guard fcopyfile(fd, output, nil, copyfile_flags_t(COPYFILE_DATA)) == 0 else { throw posixError(at: url) }
    }

    private static func snapshotSidecar(from source: URL, to snapshot: URL, directory: Int32) throws {
        let sidecar = Rating.sidecarURL(for: source)
        let fd = open(sidecar.path, O_RDONLY | O_CLOEXEC | O_NONBLOCK)
        if fd < 0 {
            guard errno == ENOENT else { throw posixError(at: sidecar) }
            return
        }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw posixError(at: sidecar) }
        guard info.st_mode & S_IFMT == S_IFREG else { throw posixError(at: sidecar, code: EINVAL) }
        try snapshotFile(fd, to: Rating.sidecarURL(for: snapshot), directory: directory)
    }

    static func exportCopy(from source: URL, to url: URL, uti: String, quality: Double, options: ExportOptions,
                           tags: [String] = [], onLUTError: ((Error) -> Void)? = nil,
                           onWriteError: ((Error) -> Void)? = nil, cancelled: () -> Bool = { false },
                           confirmed: ConfirmedDestination? = nil, validateBeforePublishing: () throws -> Void = {},
                           publication: Publication? = nil, render: (CGImage) -> CGImage?) -> Outcome? {
        do {
            guard !cancelled() else { return nil }
            try checkPhotosPackage(url)
            let fd = open(source.path, O_RDONLY | O_CLOEXEC | O_NONBLOCK)
            guard fd >= 0 else { throw posixError(at: source) }
            defer { close(fd) }
            var sourceIdentity = stat()
            guard fstat(fd, &sourceIdentity) == 0 else { throw posixError(at: source) }
            guard sourceIdentity.st_mode & S_IFMT == S_IFREG else { throw posixError(at: source, code: EINVAL) }
            return try withDestinationDirectory(url) { directory, directoryIdentity in
                let expectedEntry = try destinationEntry(url, directory: directory, source: sourceIdentity)
                if let confirmed, !confirmed.matches(url, directory: directoryIdentity, entry: expectedEntry) {
                    throw posixError(at: url, code: EEXIST)
                }
                let fm = FileManager.default
                let scratch = fm.temporaryDirectory.appendingPathComponent("epicz-export-\(UUID().uuidString)", isDirectory: true)
                try fm.createDirectory(at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                defer { try? fm.removeItem(at: scratch) }
                let scratchFD = open(scratch.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard scratchFD >= 0 else { throw posixError(at: scratch) }
                defer { close(scratchFD) }
                let snapshot = scratch.appendingPathComponent(source.lastPathComponent)
                try snapshotFile(fd, to: snapshot, directory: scratchFD)
                if options.keepMetadata, CleanupUnit.isRaw(source) {
                    try snapshotSidecar(from: source, to: snapshot, directory: scratchFD)
                }
                guard !cancelled(), let decoded = ImageLoader.decodedFull(url: snapshot), let image = render(decoded),
                      !cancelled(), let out = encode(image, source: snapshot, uti: uti, quality: quality,
                                                    options: options, onLUTError: onLUTError, cancelled: cancelled),
                      !cancelled() else { return nil }
                try publish(out.data, tags: tags, to: url, directory: directory, directoryIdentity: directoryIdentity,
                            source: sourceIdentity, expectedEntry: expectedEntry, validateBeforePublishing: validateBeforePublishing,
                            publication: publication, cancelled: cancelled)
                return out
            }
        } catch is CancellationError {
            return nil
        } catch {
            onWriteError?(error)
            return nil
        }
    }

    /// 只带像素的老写法（没有元数据、不限制）；保留给不需要选项的调用
    static func write(_ image: CGImage, to url: URL, uti: String, quality: Double) -> Int64? {
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, uti as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(dest, image,
                                   [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int64)
    }

    // MARK: - 结果

    struct Outcome {
        var data: Data
        /// 最后用的质量（PNG 无意义）
        var quality: Int
        var width: Int
        var height: Int
        /// 设了大小限制时，是不是压到了限制以内；没设限制恒为 true
        var limitMet: Bool
    }

    static func isLossy(_ uti: String) -> Bool { uti == "public.jpeg" || uti == "public.heic" }

    /// 导出一张已经按视图渲染好（转过、裁过）的图：先转 sRGB / 缩小，再按选项编码；设了大小限制就自动降质量、必要时缩小。
    /// source 是原文件，用来带元数据；batchIndex 给批量导出的 {index} 水印占位符；cancelled 在耗时的编码之间检查
    static func encode(_ image: CGImage, source: URL?, uti: String, quality: Double, options: ExportOptions,
                       batchIndex: Int? = nil, lutStore: EpiczLUTStore? = nil,
                       onLUTError: ((Error) -> Void)? = nil, onPreparationError: ((ExportPreviewFailure) -> Void)? = nil, preview: Bool = false,
                       cancelled: () -> Bool = { false }) -> Outcome? {
        guard !cancelled() else { return nil }
        let plain: CGImage
        let remaining: ExportOptions
        do {
            (plain, remaining) = try prepareForStages(image, options: options, source: source, lutStore: lutStore,
                                                      preview: preview, cancelled: cancelled)
        } catch is CancellationError { return nil }
        catch let failure as ExportPreviewFailure { onPreparationError?(failure); return nil }
        catch { onLUTError?(error); return nil }
        let fileName = source?.deletingPathExtension().lastPathComponent
        func styled(_ img: CGImage) -> CGImage? {
            guard remaining.effect != nil || remaining.watermark != nil else { return img }
            do {
                let rendered = try applyStages(img, options: remaining, source: source, fileName: fileName,
                                               batchIndex: batchIndex, lutStore: lutStore, preview: preview, cancelled: cancelled)
                return rendered.watermarkFailed ? nil : rendered.image
            } catch is CancellationError {
                return nil
            } catch {
                onLUTError?(error)
                return nil
            }
        }
        guard let base = styled(plain), !cancelled() else { return nil }
        func metadata(for img: CGImage) throws -> CGImageMetadata? {
            guard options.keepMetadata, let source else { return nil }
            return try carriedMetadata(for: source, width: img.width, height: img.height, options: options)
        }
        let meta: CGImageMetadata?
        do { meta = try metadata(for: base) } catch { return nil }
        // 元数据在缩小后要重写像素尺寸，所以每个尺寸各取一次
        func data(_ img: CGImage, _ q: Int) -> Data? {
            guard !cancelled() else { return nil }
            let m: CGImageMetadata?
            do {
                m = (img.width == base.width && img.height == base.height) ? meta : try metadata(for: img)
            } catch { return nil }
            guard !cancelled() else { return nil }
            let encoded = encodeData(img, metadata: m, source: options.keepMetadata ? source : nil, uti: uti, quality: q, options: options)
            return cancelled() ? nil : encoded
        }
        let q0 = Int(quality.rounded())
        guard let limit = options.maxBytes, isLossy(uti) else {
            guard let d = data(base, q0) else { return nil }
            return Outcome(data: d, quality: q0, width: base.width, height: base.height, limitMet: true)
        }
        let floorQ = 40
        var current = base
        var smallest: Outcome?
        var factor = 1.0
        let baseLong = Double(max(base.width, base.height))
        while true {
            if cancelled() { return nil }
            guard let d = data(current, q0) else { return nil }
            if Int64(d.count) <= limit {
                return Outcome(data: d, quality: q0, width: current.width, height: current.height, limitMet: true)
            }
            if q0 > floorQ {
                guard let dFloor = data(current, floorQ) else { return nil }
                if Int64(dFloor.count) <= limit {
                    // 质量二分：lo 一定装得下，hi 一定装不下
                    var lo = floorQ, hi = q0, best = dFloor
                    while hi - lo > 1 {
                        if cancelled() { return nil }
                        let mid = (lo + hi) / 2
                        guard let d = data(current, mid) else { return nil }
                        if Int64(d.count) <= limit { lo = mid; best = d } else { hi = mid }
                    }
                    guard !cancelled() else { return nil }
                    return Outcome(data: best, quality: lo, width: current.width, height: current.height, limitMet: true)
                }
                if smallest == nil || dFloor.count < smallest!.data.count {
                    smallest = Outcome(data: dFloor, quality: floorQ, width: current.width, height: current.height, limitMet: false)
                }
                // 质量到底了还是大：按大小和像素数大致成正比估一个缩小比例，再留 5% 余量
                let ratio = min(0.92, max(0.5, (Double(limit) / Double(dFloor.count)).squareRoot() * 0.95))
                factor *= ratio
            } else {
                if smallest == nil || d.count < smallest!.data.count {
                    smallest = Outcome(data: d, quality: q0, width: current.width, height: current.height, limitMet: false)
                }
                factor *= min(0.92, max(0.5, (Double(limit) / Double(d.count)).squareRoot() * 0.95))
            }
            let edge = Int((baseLong * factor).rounded())
            if edge < 200 { break }
            guard !cancelled() else { return nil }
            guard let s = scaled(plain, longEdge: edge) else {
                onPreparationError?(.init(.geometry, CocoaError(.fileWriteUnknown)))
                return nil
            }
            guard let resized = styled(s) else { return nil }
            current = resized
        }
        return cancelled() ? nil : smallest
    }

    // A border is a separate graphic. Grade only the photo, even when a byte limit requires several encodes.
    static func prepareForStages(_ image: CGImage, options: ExportOptions, source: URL?, lutStore: EpiczLUTStore?,
                                 preview: Bool, cancelled: () -> Bool) throws -> (CGImage, ExportOptions) {
        var photo = image, remaining = options
        if options.border != nil, let token = options.effect, EpiczLUTRendering.handlesExportToken(token) {
            photo = try EpiczLUTRendering.renderExport(image: image, token: token, store: lutStore ?? EpiczLUTStore.applicationSupport(),
                                                       preview: preview, cancelled: cancelled)
            remaining.effect = nil
        }
        guard !cancelled() else { throw CancellationError() }
        guard let prepared = prepareImage(photo, options: remaining, source: source) else {
            throw ExportPreviewFailure(.geometry, CocoaError(.fileWriteUnknown))
        }
        return (prepared, remaining)
    }

    static func prepareImage(_ image: CGImage, options: ExportOptions, source: URL?) -> CGImage? {
        let hasStage = options.effect != nil || options.watermark != nil
        let base = !hasStage && options.toSRGB ? converted(image) ?? image : image
        if let border = options.border {
            let exif = border.showExif ? source.map(BorderExif.read) : nil
            return border.render(base, choice: options.maxLongEdge.map { .preset($0) } ?? .original, exif: exif)
        }
        guard let edge = options.maxLongEdge else { return base }
        return scaled(base, longEdge: edge)
    }

    /// 缩小之后、编码之前的那几步：LUT 或胶片 → 水印 → 转 sRGB。LUT 加载或渲染失败时抛出错误。
    /// 水印画不出来时 watermarkFailed 为 true（导出要整张失败；预览只是显示没有水印的图）
    static func applyStages(_ img: CGImage, options: ExportOptions, source: URL?, fileName: String?,
                            batchIndex: Int? = nil, lutStore: EpiczLUTStore? = nil,
                            preview: Bool = false, cancelled: () -> Bool = { false }) throws -> (image: CGImage, watermarkFailed: Bool) {
        guard !cancelled() else { throw CancellationError() }
        var out = img
        var failed = false
        if let token = options.effect {
            if EpiczLUTRendering.handlesExportToken(token) {
                let store = try lutStore ?? EpiczLUTStore.applicationSupport()
                out = try EpiczLUTRendering.renderExport(image: out, token: token, store: store,
                                                         preview: preview, cancelled: cancelled)
            } else {
                out = ExportEffect.apply?(out, token, source) ?? out
            }
        }
        guard !cancelled() else { throw CancellationError() }
        if let wm = options.watermark {
            // 水印画不出来（文字是空的、logo 找不到）就整张导出失败，不能悄悄出一份没水印的副本
            if let marked = WatermarkRenderer.render(out, job: wm, fileName: fileName, index: batchIndex) { out = marked } else { failed = true }
        }
        guard !cancelled() else { throw CancellationError() }
        if options.toSRGB, let s = converted(out) { out = s }
        return (out, failed)
    }

    /// 编码并写到 url（先写临时文件再换过去，不会留下写了一半的文件）。成功返回结果
    static func export(_ image: CGImage, source: URL?, to url: URL, uti: String, quality: Double, options: ExportOptions,
                       lutStore: EpiczLUTStore? = nil, onLUTError: ((Error) -> Void)? = nil,
                       cancelled: () -> Bool = { false }) -> Outcome? {
        guard let out = encode(image, source: source, uti: uti, quality: quality, options: options,
                               lutStore: lutStore, onLUTError: onLUTError, cancelled: cancelled) else { return nil }
        guard !cancelled() else { return nil }
        do { try out.data.write(to: url, options: .atomic) } catch { return nil }
        return out
    }

    private static func encodeData(_ image: CGImage, metadata: CGImageMetadata?, source: URL?, uti: String, quality: Int,
                                   options: ExportOptions) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, uti as CFString, 1, nil) else { return nil }
        var opts: [String: Any] = [kCGImageDestinationLossyCompressionQuality as String: Double(quality) / 100]
        if let metadata {
            opts[kCGImagePropertyOrientation as String] = 1
            if options.stripGPS { opts[kCGImageMetadataShouldExcludeGPS as String] = true }
            CGImageDestinationAddImageAndMetadata(dest, image, metadata, opts as CFDictionary)
        } else {
            // 读不出完整元数据的格式：退回只带属性字典（EXIF、TIFF、GPS、IPTC 各一份）
            if let source, let props = carriedProperties(for: source, width: image.width, height: image.height, options: options) {
                opts.merge(props) { $1 }
            }
            CGImageDestinationAddImage(dest, image, opts as CFDictionary)
        }
        guard CGImageDestinationFinalize(dest) else { return nil }
        // 转 sRGB 的 JPEG：ImageIO 对 sRGB 只在 EXIF 里标色彩空间、不嵌描述文件；图片编辑部的软件要的是真有一份，这里补进去
        if options.toSRGB, uti == "public.jpeg", let icc = srgbProfileData { return withICCProfile(data as Data, icc) }
        return data as Data
    }

    private static let srgbProfileData = try? Data(contentsOf: URL(fileURLWithPath: "/System/Library/ColorSync/Profiles/sRGB Profile.icc"))

    /// 在 JPEG 的开头那串 APPn 段后面插入一段 ICC_PROFILE（APP2）；已经有就不动
    static func withICCProfile(_ jpeg: Data, _ icc: Data) -> Data {
        let tag = Array("ICC_PROFILE".utf8) + [0]
        guard jpeg.count > 4, jpeg[0] == 0xFF, jpeg[1] == 0xD8, icc.count < 65_000 else { return jpeg }
        var pos = 2
        while pos + 4 < jpeg.count, jpeg[pos] == 0xFF, (0xE0...0xEF).contains(jpeg[pos + 1]) {
            let len = Int(jpeg[pos + 2]) << 8 | Int(jpeg[pos + 3])
            if jpeg[pos + 1] == 0xE2, jpeg.count > pos + 4 + tag.count, Array(jpeg[(pos + 4)..<(pos + 4 + tag.count)]) == tag { return jpeg }
            pos += 2 + len
        }
        let segLen = 2 + tag.count + 2 + icc.count
        var seg = Data([0xFF, 0xE2, UInt8(segLen >> 8), UInt8(segLen & 0xFF)])
        seg.append(contentsOf: tag)
        seg.append(contentsOf: [1, 1])
        seg.append(icc)
        var out = jpeg
        out.insert(contentsOf: seg, at: pos)
        return out
    }

    // MARK: - 元数据

    /// 原文件的元数据（EXIF、TIFF、GPS、IPTC、XMP 都在里面），改成适合 width × height 这张已经转正的图：
    /// 方向恢复正常（像素已经转过了，不能再转一次）、像素尺寸写新的、原来的 XMP 日期写法规整。
    /// RAW 的星级在旁车 .xmp 里，顺手写进去。读不出元数据返回 nil
    static func carriedMetadata(for url: URL, width: Int, height: Int, options: ExportOptions) throws -> CGImageMetadata? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let fixed = fixedMetadata(from: src, width: width, height: height) else { return nil }
        if CleanupUnit.isRaw(url) {
            let (stars, label) = Rating.readBoth(url)
            if stars > 0, CGImageMetadataCopyTagWithPath(fixed, nil, "xmp:Rating" as CFString) == nil,
               CGImageMetadataRegisterNamespaceForPrefix(fixed, "http://ns.adobe.com/xap/1.0/" as CFString, "xmp" as CFString, nil) {
                CGImageMetadataSetValueWithPath(fixed, nil, "xmp:Rating" as CFString, "\(stars)" as CFString)
            }
            if let label, CGImageMetadataCopyTagWithPath(fixed, nil, "xmp:Label" as CFString) == nil,
               CGImageMetadataRegisterNamespaceForPrefix(fixed, "http://ns.adobe.com/xap/1.0/" as CFString, "xmp" as CFString, nil) {
                CGImageMetadataSetValueWithPath(fixed, nil, "xmp:Label" as CFString, label.xmpLabel as CFString)
            }
        }
        if options.stripGPS { try removeLocation(from: fixed) }
        if options.stripSerial { removeSerial(from: fixed) }
        return fixed
    }

    private static let serialTagNames: Set<String> = [
        "BodySerialNumber", "LensSerialNumber", "CameraOwnerName", "SerialNumber", "InternalSerialNumber", "OwnerName",
    ]

    private static let iptcLocationKeys = [
        kCGImagePropertyIPTCCity, kCGImagePropertyIPTCSubLocation, kCGImagePropertyIPTCProvinceState,
        kCGImagePropertyIPTCCountryPrimaryLocationCode, kCGImagePropertyIPTCCountryPrimaryLocationName,
        kCGImagePropertyIPTCContentLocationCode, kCGImagePropertyIPTCContentLocationName,
        kCGImagePropertyIPTCExtLocationCreated, kCGImagePropertyIPTCExtLocationShown,
    ]

    private static let xmpLocationFields: [String: Set<String>] = [
        kCGImageMetadataNamespacePhotoshop as String: ["City", "State", "Country"],
        kCGImageMetadataNamespaceIPTCCore as String: ["Location", "CountryCode", "IIM2-026", "IIM2-027"],
        kCGImageMetadataNamespaceIPTCExtension as String: ["LocationCreated", "LocationShown"],
        "http://www.dji.com/drone-dji/1.0/": ["GpsLatitude", "GpsLongitude", "GpsLongtitude"],
    ]

    static func containsLocation(in source: CGImageSource, properties: [String: Any]) -> Bool {
        if properties[kCGImagePropertyGPSDictionary as String] != nil { return true }
        if let iptc = properties[kCGImagePropertyIPTCDictionary as String] as? [String: Any],
           iptcLocationKeys.contains(where: { iptc[$0 as String] != nil }) { return true }
        guard let metadata = CGImageSourceCopyMetadataAtIndex(source, CGImageSourceGetPrimaryImageIndex(source), nil) else { return false }
        return containsLocationTags(in: metadata)
    }

    private static func carriedProperties(for url: URL, width: Int, height: Int, options: ExportOptions) -> [String: Any]? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              var props = CGImageSourceCopyPropertiesAtIndex(src, CGImageSourceGetPrimaryImageIndex(src), nil) as? [String: Any] else { return nil }
        props[kCGImagePropertyOrientation as String] = 1
        if var tiff = props[kCGImagePropertyTIFFDictionary as String] as? [String: Any] {
            tiff[kCGImagePropertyTIFFOrientation as String] = 1
            props[kCGImagePropertyTIFFDictionary as String] = tiff
        }
        if var exif = props[kCGImagePropertyExifDictionary as String] as? [String: Any] {
            exif[kCGImagePropertyExifPixelXDimension as String] = width
            exif[kCGImagePropertyExifPixelYDimension as String] = height
            if options.stripSerial {
                for k in [kCGImagePropertyExifBodySerialNumber, kCGImagePropertyExifLensSerialNumber, kCGImagePropertyExifCameraOwnerName] {
                    exif.removeValue(forKey: k as String)
                }
            }
            props[kCGImagePropertyExifDictionary as String] = exif
        }
        if options.stripSerial, var aux = props[kCGImagePropertyExifAuxDictionary as String] as? [String: Any] {
            for k in [kCGImagePropertyExifAuxSerialNumber, kCGImagePropertyExifAuxOwnerName] { aux.removeValue(forKey: k as String) }
            props[kCGImagePropertyExifAuxDictionary as String] = aux
        }
        for k in [kCGImagePropertyPixelWidth, kCGImagePropertyPixelHeight, kCGImagePropertyDepth, kCGImagePropertyHasAlpha,
                  kCGImagePropertyColorModel, kCGImagePropertyProfileName, kCGImagePropertyJFIFDictionary,
                  kCGImagePropertyFileContentsDictionary] {
            props.removeValue(forKey: k as String)
        }
        if options.stripGPS {
            props.removeValue(forKey: kCGImagePropertyGPSDictionary as String)
            let iptcKey = kCGImagePropertyIPTCDictionary as String
            if var iptc = props[iptcKey] as? [String: Any] {
                for key in iptcLocationKeys { iptc.removeValue(forKey: key as String) }
                props[iptcKey] = iptc
            }
        }
        return props
    }

    /// 裁剪、拉直（Straighten.swift）和导出共用：把原文件的元数据整份拿来，只改方向、像素尺寸和老式 IPTC 日期
    static func fixedMetadata(from src: CGImageSource, width: Int, height: Int) -> CGMutableImageMetadata? {
        guard let meta = CGImageSourceCopyMetadataAtIndex(src, CGImageSourceGetPrimaryImageIndex(src), nil), let fixed = CGImageMetadataCreateMutableCopy(meta) else { return nil }
        CGImageMetadataSetValueMatchingImageProperty(fixed, kCGImagePropertyTIFFDictionary, kCGImagePropertyTIFFOrientation, 1 as CFNumber)
        CGImageMetadataSetValueMatchingImageProperty(fixed, kCGImagePropertyExifDictionary, kCGImagePropertyExifPixelXDimension, width as CFNumber)
        CGImageMetadataSetValueMatchingImageProperty(fixed, kCGImagePropertyExifDictionary, kCGImagePropertyExifPixelYDimension, height as CFNumber)
        // 老式 IPTC 的创建日期：系统写文件时是从 XMP 的 photoshop:DateCreated 换算出来的，那里写得不标准（28 Jan 2016）
        // 就换算不了，整项丢掉。认得出来的先改成标准写法，日期就能留下
        let datePath = "photoshop:DateCreated" as CFString
        if let raw = CGImageMetadataCopyStringValueWithPath(fixed, nil, datePath) as String?, let iso = ExifReader.normalizedXMPDate(raw) {
            CGImageMetadataSetValueWithPath(fixed, nil, datePath, iso as CFString)
        }
        return fixed
    }

    private static func isLocationTag(_ tag: CGImageMetadataTag) -> Bool {
        guard let name = CGImageMetadataTagCopyName(tag) as String?,
              let namespace = CGImageMetadataTagCopyNamespace(tag) as String? else { return false }
        let isExifGPS = name.hasPrefix("GPS") && (namespace == kCGImageMetadataNamespaceExif as String
            || namespace == kCGImageMetadataNamespaceExifEX as String)
        return isExifGPS || xmpLocationFields[namespace]?.contains(name) == true
    }

    private static func containsLocationTags(in meta: CGImageMetadata) -> Bool {
        var found = false
        let options = [kCGImageMetadataEnumerateRecursively: true] as CFDictionary
        CGImageMetadataEnumerateTagsUsingBlock(meta, nil, options) { _, tag in
            found = found || isLocationTag(tag)
            return !found
        }
        return found
    }

    private static func tagWithoutLocation(_ tag: CGImageMetadataTag) throws -> CGImageMetadataTag? {
        if isLocationTag(tag) { return nil }
        let type = CGImageMetadataTagGetType(tag)
        let filtered: CFTypeRef
        switch type {
        case .structure:
            guard let fields = CGImageMetadataTagCopyValue(tag) as? [String: CGImageMetadataTag] else { return tag }
            let kept = try fields.compactMapValues(tagWithoutLocation)
            guard kept.count != fields.count || kept.contains(where: { fields[$0.key] !== $0.value }) else { return tag }
            filtered = kept as CFDictionary
        case .arrayUnordered, .arrayOrdered, .alternateArray:
            guard let elements = CGImageMetadataTagCopyValue(tag) as? [CGImageMetadataTag] else { return tag }
            let kept = try elements.compactMap(tagWithoutLocation)
            guard kept.count != elements.count || zip(kept, elements).contains(where: { $0.0 !== $0.1 }) else { return tag }
            filtered = kept as CFArray
        default:
            return tag
        }
        guard let namespace = CGImageMetadataTagCopyNamespace(tag), let name = CGImageMetadataTagCopyName(tag),
              let rebuilt = CGImageMetadataTagCreate(namespace, CGImageMetadataTagCopyPrefix(tag), name, type, filtered) else {
            throw CocoaError(.fileWriteUnknown)
        }
        return rebuilt
    }

    private static func removeLocation(from meta: CGMutableImageMetadata) throws {
        var roots: [(CFString, CGImageMetadataTag)] = []
        CGImageMetadataEnumerateTagsUsingBlock(meta, nil, nil) { path, tag in
            roots.append((path, tag))
            return true
        }
        for (path, tag) in roots {
            let cleaned = try tagWithoutLocation(tag)
            guard cleaned !== tag else { continue }
            let updated = if let cleaned {
                CGImageMetadataSetTagWithPath(meta, nil, path, cleaned)
            } else {
                CGImageMetadataRemoveTagWithPath(meta, nil, path)
            }
            guard updated else { throw CocoaError(.fileWriteUnknown) }
        }
        guard !containsLocationTags(in: meta) else { throw CocoaError(.fileWriteUnknown) }
    }

    /// 去掉机身、镜头序列号和机主名（BodySerialNumber / LensSerialNumber / aux:SerialNumber / CameraOwnerName 等）
    private static func removeSerial(from meta: CGMutableImageMetadata) {
        var paths: [String] = []
        CGImageMetadataEnumerateTagsUsingBlock(meta, nil, nil) { path, tag in
            if let name = CGImageMetadataTagCopyName(tag) as String?, serialTagNames.contains(name) {
                paths.append(path as String)
            }
            return true
        }
        for p in paths { CGImageMetadataRemoveTagWithPath(meta, nil, p as CFString) }
    }

    // MARK: - 色彩与缩放

    static let ciContext = CIContext(options: [.cacheIntermediates: false])

    /// 已经是 sRGB 吗：命名的 sRGB，或描述文件里写着 sRGB（相机和软件嵌入的 sRGB IEC61966-2.1）
    static func isSRGB(_ cs: CGColorSpace?) -> Bool {
        guard let cs else { return false }
        if cs.name as String? == CGColorSpace.sRGB as String { return true }
        guard cs.model == .rgb, let icc = cs.copyICCData() as Data? else { return false }
        return icc.prefix(512).range(of: Data("sRGB".utf8)) != nil
    }

    /// 系统自带的 sRGB 描述文件做成的色彩空间：带着 ICC 数据，写出去的文件里才真有一份 sRGB 描述文件
    /// （用命名的 sRGB 色彩空间，ImageIO 会省掉 ICC，只在 EXIF 里标一下）
    static let embeddedSRGB: CGColorSpace? = {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: "/System/Library/ColorSync/Profiles/sRGB Profile.icc")),
              let cs = CGColorSpace(iccData: data as CFData) else { return nil }
        return cs
    }()

    /// 像素换算到 sRGB 并标上 sRGB；已经是就不动（返回 nil）
    static func converted(_ image: CGImage) -> CGImage? {
        guard !isSRGB(image.colorSpace), let srgb = embeddedSRGB ?? CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let ci = CIImage(cgImage: image)
        return ciContext.createCGImage(ci, from: ci.extent, format: image.bitsPerComponent > 8 ? .RGBAh : .RGBA8, colorSpace: srgb)
    }

    /// 高质量缩小（Core Image 的 Lanczos），长边缩到 longEdge；只缩小不放大，色彩空间保持
    static func scaled(_ image: CGImage, longEdge: Int) -> CGImage? {
        let long = max(image.width, image.height)
        guard longEdge > 0, longEdge < long else { return image }
        let s = Double(longEdge) / Double(long)
        let nw = image.width >= image.height ? longEdge : max(1, Int((Double(image.width) * s).rounded()))
        let nh = image.width >= image.height ? max(1, Int((Double(image.height) * s).rounded())) : longEdge
        let ci = CIImage(cgImage: image)
        guard let f = CIFilter(name: "CILanczosScaleTransform") else { return nil }
        f.setValue(ci, forKey: kCIInputImageKey)
        f.setValue(s, forKey: kCIInputScaleKey)
        f.setValue(1.0, forKey: kCIInputAspectRatioKey)
        guard let out = f.outputImage else { return nil }
        // 滤镜输出的边缘会有一圈半透明，先把边缘延伸出去再裁成目标尺寸
        let rect = CGRect(x: 0, y: 0, width: nw, height: nh)
        let cropped = out.clampedToExtent().cropped(to: rect)
        let space = image.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpace(name: CGColorSpace.sRGB)!
        return ciContext.createCGImage(cropped, from: rect, format: image.bitsPerComponent > 8 ? .RGBAh : .RGBA8, colorSpace: space)
    }
}
