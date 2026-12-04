import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// 批量转换格式的引擎（不碰界面，后台线程里同步跑；界面和自测都调这里）
enum BatchConvert {
    struct Settings {
        var uti: String
        var ext: String
        var quality: Double
        var options: ExportOptions
        var outDir: URL
        /// 已经是目标格式、也没有需要改的照片：false = 跳过（批量转换），true = 原样存一份（导出预设：要交的每张都得在文件夹里）
        var alwaysWrite = false
        /// 批量「导出为…」时设为 true：即使已是目标格式也按所选质量与选项重新编码导出，不跳过
        var forceReencode = false
        /// 输出文件名（不含扩展名）：参数是原文件和这是第几个输出（从 1 数）；nil = 用原文件名
        var outputName: ((URL, Int) -> String)?
    }

    struct Summary {
        var converted = 0
        var skipped = 0
        /// 加水印时跳过的视频和动图
        var skippedMotion = 0
        var skippedMultiImageHEIC = 0
        var failed = 0
        /// 设了大小限制却压不进去的文件名（已经按最小的写出了）
        var overLimit: [String] = []
        var failedNames: [String] = []
        var firstLUTError: Error?
        var cancelled = false
        var outputDirectoryChanged = false
        var outputs: [URL] = []
    }

    static let formats: [(name: String, uti: String, ext: String)] = [
        ("JPEG", "public.jpeg", "jpg"), ("PNG", "public.png", "png"), ("HEIC", "public.heic", "heic"),
    ]

    /// 默认输出文件夹：原照片所在文件夹里的 <prefix>-<ext>；那个盘只读或者可移除（存储卡）就改放到 ~/图片 下面，不往卡里写。
    /// redirected = true 表示因为这个原因改了位置，界面上要说一声
    static func defaultOutputFolder(for source: URL, ext: String, prefix: String = "Converted") -> (url: URL, redirected: Bool) {
        let dir = source.hasDirectoryPath ? source : source.deletingLastPathComponent()
        if Volumes.isReadOnlyOrRemovable(dir) {
            let pictures = FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Pictures")
            return (pictures.appendingPathComponent("\(prefix)-\(ext)"), true)
        }
        return (dir.appendingPathComponent("\(prefix)-\(ext)"), false)
    }

    /// 这个文件已经是目标格式了吗
    static func isSameFormat(_ url: URL, ext: String) -> Bool {
        let e = url.pathExtension.lowercased()
        switch ext {
        case "jpg": return e == "jpg" || e == "jpeg"
        case "heic": return e == "heic" || e == "heif"
        default: return e == ext
        }
    }

    private static var sourceOptions: CFDictionary { [kCGImageSourceShouldCache: false] as CFDictionary }

    /// 已经是目标格式的文件，按现在的选项转一遍会有变化吗：没设任何限制就原样不动（重新压缩只会掉画质）
    static func needsWork(_ url: URL, settings s: Settings) -> Bool {
        needsWork(url, settings: s, source: CGImageSourceCreateWithURL(url as CFURL, sourceOptions),
                  fileSize: (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0)
    }

    private static func needsWork(_ url: URL, settings s: Settings, source: @autoclosure () -> CGImageSource?,
                                  fileSize: @autoclosure () -> Int64) -> Bool {
        if s.forceReencode { return true }
        if s.options.effect != nil || s.options.watermark != nil || s.options.border != nil { return true }
        guard isSameFormat(url, ext: s.ext) else { return true }
        let o = s.options
        if !o.keepMetadata { return true }
        guard let src = source(),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [String: Any] else { return true }
        if o.stripGPS, ImageExporter.containsLocation(in: src, properties: props) { return true }
        if o.stripSerial { return true }
        if let edge = o.maxLongEdge {
            let w = props[kCGImagePropertyPixelWidth as String] as? Int ?? 0, h = props[kCGImagePropertyPixelHeight as String] as? Int ?? 0
            if max(w, h) > edge { return true }
        }
        if let limit = o.maxBytes, ImageExporter.isLossy(s.uti) {
            if fileSize() > limit { return true }
        }
        if o.toSRGB {
            // 没嵌描述文件的照片按惯例就是 sRGB（EXIF 色彩空间标 1 或没标）
            let name = props[kCGImagePropertyProfileName as String] as? String ?? ""
            let tagged = (props[kCGImagePropertyExifDictionary as String] as? [String: Any])?[kCGImagePropertyExifColorSpace as String] as? Int
            if name.isEmpty ? (tagged ?? 1) != 1 : !name.contains("sRGB") { return true }
        }
        return false
    }

    private static func isMultiImageHEIC(_ source: CGImageSource?) -> Bool {
        guard let source,
              CGImageSourceGetCount(source) > 1,
              let identifier = CGImageSourceGetType(source) as String?,
              let type = UTType(identifier) else { return false }
        return type.conforms(to: .heic) || type.conforms(to: .heif)
    }

    private final class OpenSource {
        let descriptor: Int32
        let identity: stat

        init?(_ url: URL) {
            let descriptor = open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
            guard descriptor >= 0 else { return nil }
            var identity = stat()
            guard fstat(descriptor, &identity) == 0, identity.st_mode & S_IFMT == S_IFREG else {
                close(descriptor)
                return nil
            }
            self.descriptor = descriptor
            self.identity = identity
        }

        deinit { close(descriptor) }

        func imageSource() -> CGImageSource? {
            var callbacks = CGDataProviderDirectCallbacks(version: 0, getBytePointer: nil, releaseBytePointer: nil,
                getBytesAtPosition: { context, buffer, position, count in
                    guard let context else { return 0 }
                    let source = Unmanaged<OpenSource>.fromOpaque(context).takeUnretainedValue()
                    var size: Int
                    repeat {
                        size = pread(source.descriptor, buffer, count, position)
                    } while size < 0 && errno == EINTR
                    return max(0, size)
                }, releaseInfo: { context in
                    if let context { Unmanaged<OpenSource>.fromOpaque(context).release() }
                })
            let context = Unmanaged.passRetained(self)
            guard let provider = CGDataProvider(directInfo: context.toOpaque(), size: identity.st_size, callbacks: &callbacks) else {
                context.release()
                return nil
            }
            return CGImageSourceCreateWithDataProvider(provider, sourceOptions)
        }

        func verify(_ url: URL) throws {
            var current = stat()
            guard stat(url.path, &current) == 0, current.st_dev == identity.st_dev, current.st_ino == identity.st_ino,
                  current.st_size == identity.st_size,
                  current.st_mtimespec.tv_sec == identity.st_mtimespec.tv_sec,
                  current.st_mtimespec.tv_nsec == identity.st_mtimespec.tv_nsec,
                  current.st_ctimespec.tv_sec == identity.st_ctimespec.tv_sec,
                  current.st_ctimespec.tv_nsec == identity.st_ctimespec.tv_nsec else {
                throw CocoaError(.fileReadUnknown)
            }
        }
    }

    private struct DirectoryChanged: Error {}

    private static func verifyDirectory(_ dir: URL, identity: stat) throws {
        var current = stat()
        guard stat(dir.path, &current) == 0, current.st_dev == identity.st_dev, current.st_ino == identity.st_ino else {
            throw DirectoryChanged()
        }
    }

    private static func publish(_ data: Data, to dir: URL, directory: Int32, identity: stat, base: String, ext: String,
                                isCancelled: () -> Bool, verifySource: () throws -> Void) throws -> URL {
        guard !base.contains("/"), !ext.contains("/") else { throw CocoaError(.fileWriteInvalidFileName) }
        try verifyDirectory(dir, identity: identity)
        func checkBeforePublish() throws {
            guard !isCancelled() else { throw CancellationError() }
            try verifySource()
            try verifyDirectory(dir, identity: identity)
            guard !isCancelled() else { throw CancellationError() }
        }
        let temporary = ".epicz-batch-\(UUID().uuidString)"
        guard mkdirat(directory, temporary, 0o700) == 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { unlinkat(directory, temporary, AT_REMOVEDIR) }
        let staging = openat(directory, temporary, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard staging >= 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { close(staging) }
        let stagedName = "image"
        let descriptor = openat(staging, stagedName, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, mode_t(0o644))
        guard descriptor >= 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { unlinkat(staging, stagedName, 0) }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? file.close() }
        try file.write(contentsOf: data)

        for number in 1..<10_000 {
            try checkBeforePublish()
            let stem = number == 1 ? base : "\(base) \(number)"
            let name = "\(stem).\(ext)"
            var published = renameatx_np(staging, stagedName, directory, name, UInt32(RENAME_EXCL)) == 0
            if !published && errno == ENOTSUP {
                try checkBeforePublish()
                published = linkat(staging, stagedName, directory, name, 0) == 0
            }
            // The file now exists in the pinned directory. The caller verifies its path
            // before the next input and before returning any URLs to the UI.
            if published { return dir.appendingPathComponent(name) }
            guard errno == EEXIST else { throw CocoaError(.fileWriteUnknown) }
        }
        throw CocoaError(.fileWriteFileExists)
    }

    /// Pin the confirmed folder across asynchronous Photos downloads.
    final class OutputDirectory: @unchecked Sendable {
        fileprivate let descriptor: Int32
        fileprivate let identity: stat

        init(_ url: URL) throws {
            let fd = open(url.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission) }
            var identity = stat()
            guard fstat(fd, &identity) == 0 else { close(fd); throw CocoaError(.fileWriteUnknown) }
            descriptor = fd
            self.identity = identity
        }

        func stillResolves(to url: URL) -> Bool {
            (try? BatchConvert.verifyDirectory(url, identity: identity)) != nil
        }

        deinit { close(descriptor) }
    }

    static func run(_ urls: [URL], settings s: Settings, destination: OutputDirectory? = nil, indexOffset: Int = 0,
                    validateSource: () throws -> Void = {}, isCancelled: () -> Bool = { false },
                    progress: ((Int) -> Void)? = nil) -> Summary {
        var sum = Summary()
        let folder: OutputDirectory
        do {
            if let destination { folder = destination } else {
                try FileManager.default.createDirectory(at: s.outDir, withIntermediateDirectories: true)
                folder = try OutputDirectory(s.outDir)
            }
        } catch {
            sum.failed = urls.count
            sum.failedNames = urls.map(\.lastPathComponent)
            return sum
        }
        defer { withExtendedLifetime(folder) {} }
        let directory = folder.descriptor, directoryIdentity = folder.identity
        for (i, url) in urls.enumerated() {
            if isCancelled() { sum.cancelled = true; break }
            if sum.outputDirectoryChanged || (try? verifyDirectory(s.outDir, identity: directoryIdentity)) == nil {
                sum.outputDirectoryChanged = true
                sum.failed += urls.count - i
                sum.failedNames.append(contentsOf: urls[i...].map(\.lastPathComponent))
                break
            }
            autoreleasepool {
                guard let input = OpenSource(url) else {
                    sum.failed += 1
                    sum.failedNames.append(url.lastPathComponent)
                    return
                }
                let source = input.imageSource()
                let work = needsWork(url, settings: s, source: source, fileSize: input.identity.st_size)
                if work || (s.alwaysWrite && s.options.stripGPS), isMultiImageHEIC(source) {
                    sum.skippedMultiImageHEIC += 1
                    return
                }
                // 加水印时视频和动图跳过：它们加不了水印，也不能悄悄出一份没水印的副本
                if s.options.watermark != nil || s.options.border != nil, !WatermarkEligibility.isStill(url) { sum.skippedMotion += 1; return }
                guard work || s.alwaysWrite else { sum.skipped += 1; return }
                let base = s.outputName?(url, indexOffset + sum.converted + 1) ?? url.deletingPathExtension().lastPathComponent
                guard (try? input.verify(url)) != nil else {
                    sum.failed += 1
                    sum.failedNames.append(url.lastPathComponent)
                    return
                }
                let data: Data
                let overLimit: Bool
                if work {
                    var lutError: Error?
                    guard let img = ImageLoader.decodedFull(url: url, openingSource: { source }),
                          let out = ImageExporter.encode(img, source: url, uti: s.uti, quality: s.quality,
                                                         options: s.options, batchIndex: indexOffset + sum.converted + 1,
                                                         onLUTError: { lutError = $0 }, cancelled: isCancelled) else {
                        if isCancelled() {
                            sum.cancelled = true
                        } else {
                            sum.failed += 1
                            sum.failedNames.append(url.lastPathComponent)
                            sum.firstLUTError = sum.firstLUTError ?? lutError
                        }
                        return
                    }
                    data = out.data
                    overLimit = !out.limitMet
                } else {
                    let file = FileHandle(fileDescriptor: input.descriptor, closeOnDealloc: false)
                    guard let original = try? file.readToEnd(), original.count == input.identity.st_size else {
                        sum.failed += 1
                        sum.failedNames.append(url.lastPathComponent)
                        return
                    }
                    data = original
                    overLimit = false
                }
                guard !isCancelled() else { sum.cancelled = true; return }
                do {
                    let dest = try publish(data, to: s.outDir, directory: directory, identity: directoryIdentity,
                                           base: base, ext: s.ext, isCancelled: isCancelled,
                                           verifySource: { try input.verify(url); try validateSource() })
                    sum.converted += 1
                    sum.outputs.append(dest)
                    if overLimit { sum.overLimit.append(dest.lastPathComponent) }
                } catch is CancellationError {
                    sum.cancelled = true
                } catch {
                    if error is DirectoryChanged { sum.outputDirectoryChanged = true }
                    sum.failed += 1; sum.failedNames.append(url.lastPathComponent)
                }
            }
            if sum.cancelled { break }
            progress?(i + 1)
        }
        if !sum.outputDirectoryChanged, (try? verifyDirectory(s.outDir, identity: directoryIdentity)) == nil {
            sum.outputDirectoryChanged = true
        }
        if sum.outputDirectoryChanged { sum.outputs.removeAll() }
        return sum
    }

    /// 结果小结，一行一项（没有的项不写）
    static func message(_ sum: Summary, limit: Int64?, exported: Bool = false) -> String {
        var lines: [String] = []
        if sum.outputDirectoryChanged {
            lines.append(L10n.t("bc.sum.outputDirectoryChanged", "输出文件夹在批量处理期间发生变化，无法核实输出位置。"))
        }
        lines.append(exported
            ? L10n.f("exp.batch.sum.exported", "已导出 %d 张", sum.converted)
            : L10n.f("bc.sum.converted", "已转换 %d 张", sum.converted))
        if sum.skipped > 0 { lines.append(L10n.f("bc.sum.skipped", "跳过 %d 张（已经是这个格式，没有需要改的）", sum.skipped)) }
        if sum.skippedMotion > 0 { lines.append(L10n.f("bc.sum.skippedMotion2", "跳过 %d 个视频或动图（加不了水印和边框）", sum.skippedMotion)) }
        if sum.skippedMultiImageHEIC > 0 {
            lines.append(L10n.f("bc.sum.skippedMultiImageHEIC", "跳过 %d 个多图 HEIC 文件（重新编码会丢失其他画面）", sum.skippedMultiImageHEIC))
        }
        if sum.failed > 0 {
            lines.append(L10n.f("bc.sum.failed", "失败 %d 张：%@", sum.failed, sum.failedNames.prefix(5).joined(separator: "、") + (sum.failedNames.count > 5 ? "…" : "")))
        }
        if let error = sum.firstLUTError {
            lines.append(L10n.t("exp.preset.lutUnavailable", "LUT 无法使用") + " · " + error.localizedDescription)
        }
        if !sum.overLimit.isEmpty {
            let lim = limit.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? ""
            lines.append(L10n.f("bc.sum.over", "%1$d 张没能压到 %2$@ 以内（已按最小的存下）：%3$@", sum.overLimit.count, lim,
                                sum.overLimit.prefix(5).joined(separator: "、") + (sum.overLimit.count > 5 ? "…" : "")))
        }
        if sum.cancelled { lines.append(L10n.t("bc.sum.cancelled", "已取消，后面的没有处理")) }
        return lines.joined(separator: "\n")
    }
}

/// 主线程设、后台线程读的取消标志
final class AtomicFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() { lock.lock(); value = true; lock.unlock() }
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
}
