import Foundation
#if canImport(CleanupCore)
import CleanupCore
#endif

enum CleanupStorage {
    static let backgroundScanDidChange = Notification.Name("FlipicCleanupBackgroundScanDidChange")
    static let didChangeIndex = Notification.Name("FlipicCleanupIndexDidChange")
    @MainActor static var indexRevision = UUID()
    private static let backgroundScanKey = "cleanupBackgroundScanEnabled"
    private static let key = "cleanupIndexRetention"

    @MainActor static var backgroundScanEnabled: Bool {
        !QuietTest.on && UserDefaults.standard.bool(forKey: backgroundScanKey)
    }

    @MainActor static func setBackgroundScanEnabled(_ enabled: Bool) {
        guard !QuietTest.on, enabled != backgroundScanEnabled else { return }
        UserDefaults.standard.set(enabled, forKey: backgroundScanKey)
        NotificationCenter.default.post(name: backgroundScanDidChange, object: nil)
    }

    @MainActor static func notifyIndexChanged() {
        indexRevision = UUID()
        NotificationCenter.default.post(name: didChangeIndex, object: nil)
    }

    static var retention: CleanupIndexRetention {
        guard !QuietTest.on else { return .disabled }
        return CleanupIndexRetention(rawValue: UserDefaults.standard.integer(forKey: key)) ?? .disabled
    }

    static let index: CleanupIndex = {
        removeLegacyCacheIfNeeded()
        let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent(Bundle.main.bundleIdentifier ?? "io.github.kains2866.epicz", isDirectory: true)
            .appendingPathComponent("CleanupIndex", isDirectory: true)
        return CleanupIndex(root: QuietTest.on ? nil : root, retention: retention, current: { retention }, changed: { value in
            if !QuietTest.on {
                UserDefaults.standard.set(value.rawValue, forKey: key)
                UserDefaults.standard.synchronize()
            }
        })
    }()

    @MainActor static var resetDecisions: (() throws -> Void)?

    static func removeLegacyCacheIfNeeded() { _ = legacyCleanup }

    private static let legacyCleanup: Void = {
        guard !QuietTest.on else { return }
        DispatchQueue.global(qos: .utility).async {
            let fm = FileManager.default
            guard let dir = fm.urls(for: .cachesDirectory, in: .userDomainMask).first?
                .appendingPathComponent(AppInfo.dataFolderName).appendingPathComponent("Cleanup"),
                  (try? dir.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false,
                  let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isRegularFileKey]) else { return }
            for file in files where file.lastPathComponent.range(of: #"^[0-9a-f]{24}\.plist$"#, options: .regularExpression) != nil {
                autoreleasepool {
                    guard (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
                          let bytes = try? Data(contentsOf: file, options: .mappedIfSafe),
                          let metrics = try? PropertyListDecoder().decode([String: CleanupMetrics].self, from: bytes),
                          !metrics.isEmpty else { return }
                    try? fm.removeItem(at: file)
                }
            }
        }
    }()
}
