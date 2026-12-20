import AppKit

final class OfflineFolderView: NSView {
    override var acceptsFirstResponder: Bool { true }
    override func keyDown(with event: NSEvent) {}
    override func mouseDown(with event: NSEvent) {}
    override func scrollWheel(with event: NSEvent) {}

    override init(frame: NSRect) {
        super.init(frame: frame)
        let notice = NSTextField(wrappingLabelWithString: L10n.t("folder.offline", "存储设备已断开。请重新连接设备或打开其他文件夹。"))
        notice.alignment = .center
        notice.textColor = .white
        notice.drawsBackground = true
        notice.backgroundColor = .black.withAlphaComponent(0.85)
        notice.translatesAutoresizingMaskIntoConstraints = false
        addSubview(notice)
        NSLayoutConstraint.activate([notice.centerXAnchor.constraint(equalTo: centerXAnchor),
            notice.topAnchor.constraint(equalTo: topAnchor, constant: 60),
            notice.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -40)])
    }
    required init?(coder: NSCoder) { fatalError() }
}

/// Notifications are hints. A candidate mount is never trusted by path or label.
struct FolderMount {
    let root: URL
    let directory: RawFileSafety.FileIdentity
    let relative: [String]

    init?(folder: URL, identity: RawFileSafety.FileIdentity?) {
        guard let identity, let volume = Volumes.cachedInfo(for: folder) else { return nil }
        root = volume.root.standardizedFileURL
        let path = folder.standardizedFileURL.pathComponents
        guard path.starts(with: root.pathComponents) else { return nil }
        relative = Array(path.dropFirst(root.pathComponents.count))
        directory = identity
    }

    func resolve(on mount: URL) -> URL? {
        let mountedUUID = RawFileSafety.FileIdentity.volumeID(at: mount)
        guard let uuid = directory.volumeUUID, !uuid.isEmpty, mountedUUID == uuid else {
            return nil
        }
        let target = relative.reduce(mount) { $0.appendingPathComponent($1, isDirectory: true) }
        guard let current = RawFileSafety.FileIdentity(at: target, directory: true),
              directory.isSameFile(as: current) else { return nil }
        return target
    }
}

enum VolumeRecovery {
    static let lost = Notification.Name("epicz.mount.lost")
    static let found = Notification.Name("epicz.mount.found")

    static func install() {
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didUnmountNotification, NSWorkspace.didRenameVolumeNotification, NSWorkspace.didMountNotification] {
            center.addObserver(forName: name, object: nil, queue: .main) { note in
                guard let url = note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL else { return }
                if name == NSWorkspace.didUnmountNotification { disconnect(url); return }
                if let old = note.userInfo?[NSWorkspace.oldVolumeURLUserInfoKey] as? URL { disconnect(old) }
                NotificationCenter.default.post(name: found, object: url)
            }
        }
    }

    static func disconnect(_ url: URL) {
        let prior = Volumes.lastKnown(for: url)
        Volumes.forgetMount(at: url)
        ImageLoader.shared.evictVolume(url)
        NotificationCenter.default.post(name: lost, object: url,
                                        userInfo: ["volumeUUID": prior?.uuid as Any,
                                                   "mountRoot": prior?.root as Any])
    }

    static func verifyFailure(_ error: Error, folder: URL) {
        let cause = error as NSError
        let posix = (cause.userInfo[NSUnderlyingErrorKey] as? NSError) ?? cause
        guard posix.domain == NSPOSIXErrorDomain, [Int(EIO), Int(ENXIO), Int(ENODEV)].contains(posix.code),
              let prior = Volumes.lastKnown(for: folder) else { return }
        DispatchQueue.global(qos: .utility).async {
            let current = Volumes.info(for: prior.root)
            guard current?.root.path != prior.root.path || current?.uuid != prior.uuid else { return }
            DispatchQueue.main.async {
                guard Volumes.current(prior.mountCacheID) else { return }
                disconnect(prior.root)
            }
        }
    }
}
