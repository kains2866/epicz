import AppKit
import CoreServices

/// 盯着正在看的文件夹：Photoshop 之类的软件存了里面的照片，回调一次（0.3 秒内连续写入合成一次）
final class FolderWatcher {
    private var stream: FSEventStreamRef?
    private var watching: URL?
    private let onChange: ([String]?) -> Void

    init(onChange: @escaping ([String]?) -> Void) { self.onChange = onChange }

    func watch(_ folder: URL?) {
        guard folder?.standardizedFileURL != watching else { return }
        stop()
        guard let folder else { return }
        var ctx = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                                       retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { source, info, count, eventPaths, flags, _ in
            guard let info else { return }
            let watcher = Unmanaged<FolderWatcher>.fromOpaque(info).takeUnretainedValue()
            guard watcher.stream == source else { return }
            let lost = UInt32(kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagKernelDropped | kFSEventStreamEventFlagUserDropped)
            let requiresScan = UnsafeBufferPointer(start: flags, count: count).contains { $0 & lost != 0 }
            watcher.onChange(requiresScan ? nil : unsafeBitCast(eventPaths, to: NSArray.self) as? [String])
        }
        guard let s = FSEventStreamCreate(nil, callback, &ctx, [folder.path] as CFArray,
                                          FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.3,
                                          FSEventStreamCreateFlags(kFSEventStreamCreateFlagNoDefer | kFSEventStreamCreateFlagUseCFTypes
                                                                   | kFSEventStreamCreateFlagFileEvents)) else { return }
        FSEventStreamSetDispatchQueue(s, .main)
        FSEventStreamStart(s)
        stream = s
        watching = folder.standardizedFileURL
    }

    func stop() {
        watching = nil
        guard let s = stream else { return }
        FSEventStreamStop(s)
        FSEventStreamInvalidate(s)
        FSEventStreamRelease(s)
        stream = nil
    }

    deinit { stop() }

    // MARK: - Flipic 自己写的文件

    /// 打星写进 JPEG/HEIC、旋转写回原图都会改文件：记下写完时的修改时间和大小，
    /// 文件夹有变化时据此认出是自己写的，不当成别的软件改过重新解码
    private static var ownWrites: [URL: Stamp] = [:]
    private static var writeRevisions: [URL: Int] = [:]
    private static let lock = NSLock()

    static func ownWriteRevision(in folder: URL) -> Int {
        lock.lock(); defer { lock.unlock() }
        return writeRevisions[folder, default: 0]
    }

    struct Stamp: Equatable {
        let modified: Date
        let size: Int
        let fileID: UInt64?
        // 只用于进程内版本校验，识别保留修改时间的原地写入。
        let changed: Date?

        static let resourceKeys: [URLResourceKey] = {
            var keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey, .attributeModificationDateKey]
            if #available(macOS 13.3, *) { keys.append(.fileIdentifierKey) }
            return keys
        }()

        init?(modified: Date?, size: Int, fileID: UInt64?, changed: Date? = nil) {
            guard let modified else { return nil }
            self.changed = changed
            self.modified = modified
            self.size = size
            self.fileID = fileID
        }

        static func fileID(in values: URLResourceValues?, at url: URL) -> UInt64? {
            if #available(macOS 13.3, *) { return values?.fileIdentifier }
            var info = stat()
            return stat(url.path, &info) == 0 ? info.st_ino : nil
        }

        init?(values: URLResourceValues, at url: URL) {
            guard let size = values.fileSize else { return nil }
            self.init(modified: values.contentModificationDate, size: size, fileID: Self.fileID(in: values, at: url),
                      changed: values.attributeModificationDate)
        }
    }

    /// 读磁盘上的修改时间和大小；新建 URL 读，免得拿到 URL 自己缓存的旧值
    static func stamp(of url: URL) -> Stamp? {
        guard let values = try? URL(fileURLWithPath: url.path).resourceValues(forKeys: Set(Stamp.resourceKeys)) else { return nil }
        return Stamp(values: values, at: url)
    }

    static func noteOwnWrite(_ url: URL) {
        guard let s = stamp(of: url) else { return }
        let file = url.standardizedFileURL, folder = file.deletingLastPathComponent()
        lock.lock()
        ownWrites[file] = s
        writeRevisions[folder, default: 0] &+= 1
        lock.unlock()
    }

    /// 保存裁剪、拉直时先写的临时文件（Straighten.tempURL）
    static let tempPrefix = ".flipic-rotate-"

    /// 这批文件事件都是自己造成的（临时文件，或者已经记下的自己写的文件，修改时间和大小对得上）时，
    /// 返回其中真正的照片文件；有别的变化就返回 nil
    static func ownWriteStamps(_ paths: [String]) -> [URL: Stamp]? {
        guard !paths.isEmpty else { return nil }
        var files: [URL: Stamp] = [:]
        for p in paths {
            // replaceItemAt 还会再造一个叫 ".<临时文件名>-xxxx" 的中转文件，所以是「包含」不是「开头」
            if (p as NSString).lastPathComponent.contains(tempPrefix) { continue }
            let url = URL(fileURLWithPath: p)
            guard let s = stamp(of: url), isOwnWrite(url, s) else { return nil }
            files[url.standardizedFileURL] = s
        }
        return files
    }

    static func isOwnWrite(_ url: URL, _ s: Stamp) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return ownWrites[url.standardizedFileURL] == s
    }
}

/// 最近打开过的文件夹：记在系统的「最近使用的项目」里（访达、Dock 菜单也认），开始页和「文件 › 最近打开」都从这里读
enum Recents {
    static let didChange = Notification.Name("FlipicRecentsDidChange")

    /// 设置 › 通用 › 最近打开。关掉后开始页和「文件 › 最近打开」都不列，也不再往里记（开会投屏时不露出别的客户的文件夹）。
    /// 关掉不删已有记录，再打开时还在；要删用「文件 › 最近打开 › 清除菜单」
    static var enabled: Bool {
        get { UserDefaults.standard.object(forKey: "showRecents") as? Bool ?? true }
        set {
            UserDefaults.standard.set(newValue, forKey: "showRecents")
            NotificationCenter.default.post(name: didChange, object: nil)
        }
    }

    static func note(_ folder: URL) {
        guard enabled else { return }
        NSDocumentController.shared.noteNewRecentDocumentURL(folder)
        NotificationCenter.default.post(name: didChange, object: nil)
    }

    /// 还在的文件夹，最近的在前，最多 10 个
    static var folders: [URL] {
        guard enabled else { return [] }
        var seen = Set<String>()
        return NSDocumentController.shared.recentDocumentURLs.filter { u in
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: u.path, isDirectory: &isDir), isDir.boolValue,
                  seen.insert(u.standardizedFileURL.path).inserted else { return false }
            return true
        }.prefix(10).map { $0 }
    }
}
