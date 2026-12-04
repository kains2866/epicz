import CoreGraphics
import Darwin
import Foundation
import ImageIO

/// Keeps ImageIO reads bound to the regular file that was opened and stamped.
final class FileImageSource: Sendable {
    let descriptor: Int32
    let identity: stat

    init?(_ url: URL) {
        guard url.isFileURL else { return nil }
        let descriptor = url.withUnsafeFileSystemRepresentation { path in
            path.map { open($0, O_RDONLY | O_NONBLOCK | O_CLOEXEC) } ?? -1
        }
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

    func currentIdentity() -> stat? {
        var current = stat()
        return fstat(descriptor, &current) == 0 ? current : nil
    }

    func imageSource(options: CFDictionary?) -> CGImageSource? {
        var callbacks = CGDataProviderDirectCallbacks(version: 0, getBytePointer: nil, releaseBytePointer: nil,
            getBytesAtPosition: { context, buffer, position, count in
                guard let context else { return 0 }
                let source = Unmanaged<FileImageSource>.fromOpaque(context).takeUnretainedValue()
                var size: Int
                repeat { size = pread(source.descriptor, buffer, count, position) } while size < 0 && errno == EINTR
                return max(0, size)
            }, releaseInfo: { context in
                if let context { Unmanaged<FileImageSource>.fromOpaque(context).release() }
            })
        let context = Unmanaged.passRetained(self)
        guard let provider = CGDataProvider(directInfo: context.toOpaque(), size: identity.st_size, callbacks: &callbacks) else {
            context.release()
            return nil
        }
        return CGImageSourceCreateWithDataProvider(provider, options)
    }
}
