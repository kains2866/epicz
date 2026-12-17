import CryptoKit
import Darwin
import Foundation

/// Single-link files keep their identity across renames. Multiple names for one
/// inode need distinct review IDs, but still share the same content version.
package struct CleanupResourceIdentity: Sendable {
    package let url: URL
    package let id: String
    package let bytes: Int64
    package let hardLink: Bool
    private let descriptor: String
    private let stamp: Stamp

    private struct Stamp: Equatable, Sendable {
        let device: dev_t
        let inode: ino_t
        let changeSeconds: Int
        let changeNanos: Int
        let links: nlink_t
        let size: Int64

        init?(_ info: stat) {
            guard info.st_mode & S_IFMT == S_IFREG, info.st_size > 0,
                  info.st_flags & UInt32(SF_DATALESS) == 0 else { return nil }
            device = info.st_dev
            inode = info.st_ino
            changeSeconds = info.st_ctimespec.tv_sec
            changeNanos = info.st_ctimespec.tv_nsec
            links = info.st_nlink
            size = info.st_size
        }
    }

    package let version: String
    package var candidate: String { "\(descriptor):\(bytes)" }

    package init?(url: URL, role: String, format: String) {
        var info = stat()
        guard url.isFileURL, lstat(url.path, &info) == 0, let stamp = Stamp(info) else { return nil }
        self.url = url
        self.stamp = stamp
        bytes = info.st_size
        hardLink = info.st_nlink > 1
        let volume = try? URL(fileURLWithPath: url.path).resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
        let birth = info.st_birthtimespec, modified = info.st_mtimespec
        let inodeID = "\(volume ?? String(info.st_dev)):\(info.st_ino):\(birth.tv_sec):\(birth.tv_nsec)"
        if hardLink {
            // Do not persist the folder or filename in the index or review history.
            let path = url.resolvingSymlinksInPath().standardizedFileURL.path
            id = inodeID + Self.linkMarker + Self.hex(SHA256.hash(data: Data(path.utf8)))
        } else {
            id = inodeID
        }
        descriptor = "\(role.utf8.count):\(role)\(format.utf8.count):\(format)"
        version = "\(descriptor):\(inodeID):\(bytes):\(modified.tv_sec):\(modified.tv_nsec)"
    }

    private static let linkMarker = ":link:"

    /// Older folder decisions identified the inode alone. PhotoKit IDs are opaque.
    static func inodeID(forLink id: String) -> String? {
        guard id.hasPrefix("files:"), let marker = id.range(of: linkMarker) else { return nil }
        return String(id[..<marker.lowerBound])
    }

    package var isCurrent: Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && Stamp(info) == stamp
    }

    package static func groupKey(_ keys: [String]) -> String {
        var hash = SHA256()
        for key in keys.sorted() { hash.update(data: Data("\(key.utf8.count):\(key)".utf8)) }
        return hex(hash.finalize())
    }

    package static func digest(_ resources: [Self]) -> String? {
        guard !resources.isEmpty else { return nil }
        var keys: [String] = []
        for resource in resources {
            guard !Task.isCancelled, let hash = resource.read() else { return nil }
            keys.append(resource.descriptor + hex(hash))
        }
        guard !Task.isCancelled, resources.allSatisfy(\.isCurrent) else { return nil }
        return groupKey(keys)
    }

    private static func hex(_ hash: SHA256.Digest) -> String {
        hash.map { String(format: "%02x", $0) }.joined()
    }

    private func read() -> SHA256.Digest? {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, Stamp(info) == stamp else { return nil }
        var hash = SHA256(), total: Int64 = 0
        var buffer = [UInt8](repeating: 0, count: min(Int(bytes), 1 << 20))
        while total < bytes {
            guard !Task.isCancelled else { return nil }
            let count = Darwin.read(fd, &buffer, buffer.count)
            guard count > 0 else { return nil }
            buffer.withUnsafeBytes { hash.update(bufferPointer: UnsafeRawBufferPointer(rebasing: $0.prefix(count))) }
            total += Int64(count)
        }
        guard total == bytes, fstat(fd, &info) == 0, Stamp(info) == stamp else { return nil }
        return hash.finalize()
    }
}
