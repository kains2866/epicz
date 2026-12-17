import Darwin
import Foundation
import SQLite3

/// Check the entire path before SQLite can recover a journal or create sidecars.
/// Use the same error as the calling store so an unsafe path never triggers a rebuild.
struct CleanupStorageFiles {
    static let index = Self(name: "index.sqlite", unavailable: CleanupIndex.Failure.unavailable)
    static let decisions = Self(name: "decisions.sqlite", unavailable: CleanupReviewError.unavailable)
    private let name: String
    private let unavailable: Error

    // macOS supplies these system aliases in temporary URLs. Do not resolve links
    // in the caller's directory or any of its other ancestors.
    private func path(_ url: URL) throws -> String {
        let path = url.path
        guard url.isFileURL, path.hasPrefix("/"), path != "/", !path.utf8.contains(0),
              !url.pathComponents.contains(".."), !url.pathComponents.contains(".") else { throw unavailable }
        if path == "/var" || path.hasPrefix("/var/") || path == "/tmp" || path.hasPrefix("/tmp/") {
            return "/private" + path
        }
        return path
    }

    private func directory(_ path: String, create: Bool, secure: Bool = true) throws -> Int32? {
        let flags = O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY
        var fd = open(path, flags)
        if fd < 0 && errno == ENOENT {
            guard create else { return nil }
            let parent = (path as NSString).deletingLastPathComponent
            guard let parentFD = try directory(parent, create: true, secure: false) else { throw unavailable }
            defer { close(parentFD) }
            let name = (path as NSString).lastPathComponent
            guard mkdirat(parentFD, name, 0o700) == 0 || errno == EEXIST else { throw unavailable }
            fd = open(path, flags)
        }
        guard fd >= 0 else { throw unavailable }
        if secure { try protect(fd, directory: true) }
        return fd
    }

    private func protect(_ fd: Int32, directory: Bool) throws {
        var info = stat()
        let mode: mode_t = directory ? 0o700 : 0o600
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(),
              directory || (info.st_mode & S_IFMT == S_IFREG && info.st_nlink == 1),
              info.st_mode & 0o7777 == mode || fchmod(fd, mode) == 0 else {
            close(fd)
            throw unavailable
        }
    }

    private func file(_ name: String, in directory: Int32, create: Bool) throws -> Int32? {
        let flags = O_RDWR | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK | (create ? O_CREAT : 0)
        let fd = openat(directory, name, flags, 0o600)
        if fd < 0 && !create && errno == ENOENT { return nil }
        guard fd >= 0 else { throw unavailable }
        try protect(fd, directory: false)
        return fd
    }

    func lock(in root: URL, name: String, privateDirectory: Bool) throws -> Int32 {
        guard !name.contains("/"), !name.utf8.contains(0) else { throw unavailable }
        guard let dir = try directory(path(root), create: true, secure: privateDirectory) else { throw unavailable }
        defer { close(dir) }
        guard let fd = try file(name, in: dir, create: true) else { throw unavailable }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            throw unavailable
        }
        return fd
    }

    /// Only while holding the process lock and with SQLite closed. Closing an
    /// independent descriptor on a live database would release its POSIX locks.
    func prepare(_ root: URL, create: Bool) throws -> [URL]? {
        guard let dir = try directory(path(root), create: create) else { return nil }
        defer { close(dir) }
        var files = [URL]()
        for suffix in ["-journal", "-wal", "-shm", ""] {
            if let fd = try file(name + suffix, in: dir, create: create && suffix.isEmpty) {
                close(fd)
                files.append(root.appendingPathComponent(name + suffix, isDirectory: false))
            }
        }
        return files
    }

    func openDatabase(in root: URL?) throws -> OpaquePointer {
        var filename = ":memory:"
        if let root {
            // Pre-create with 0600. SQLite derives new journal, WAL and SHM modes from the main file.
            _ = try prepare(root, create: true)
            filename = try path(root) + "/" + name
        }
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOFOLLOW | (root == nil ? SQLITE_OPEN_CREATE : 0)
        guard sqlite3_open_v2(filename, &handle, flags, nil) == SQLITE_OK, let handle,
              sqlite3_busy_timeout(handle, 2000) == SQLITE_OK else {
            sqlite3_close(handle)
            throw unavailable
        }
        return handle
    }
}
