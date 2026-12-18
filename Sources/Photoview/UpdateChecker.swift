import Foundation

/// Only the public epicz release channel can supply links for the viewer and menu.
enum UpdateChecker {
    private static let repository = "kains2866/epicz"
    static let feedURL: URL? = {
        #if DEBUG
        if let fixture = ProcessInfo.processInfo.environment["FLIPIC_UPDATE_FEED"] {
            guard let url = URL(string: fixture), url.isFileURL else { return nil }
            return url
        }
        #endif
        guard let value = Bundle.main.object(forInfoDictionaryKey: "EpiczUpdateFeedURL") as? String,
              value == "https://api.github.com/repos/\(repository)/releases/latest" else { return nil }
        return URL(string: value)
    }()

    struct Release {
        let version: String
        let download: URL
        let notes: URL
    }

    private struct GitHubRelease: Decodable {
        struct Asset: Decodable {
            let name, state, browserDownloadUrl: String
            let size: Int
        }
        let tagName, htmlUrl: String
        let draft, prerelease: Bool
        let assets: [Asset]
    }

    enum Result {
        case newer(Release)
        case upToDate(String)
        case failed(String)
    }

    private static let autoCheckKey = "autoCheckUpdates"
    private static let lastCheckKey = "lastUpdateCheck"

    static func autoCheckEnabled(_ defaults: UserDefaults = .standard) -> Bool {
        (defaults.object(forKey: autoCheckKey) as? Bool) ?? true
    }

    static var autoCheck: Bool {
        get { feedURL != nil && autoCheckEnabled() }
        set { UserDefaults.standard.set(newValue, forKey: autoCheckKey) }
    }

    static var skippedVersion: String? {
        get { UserDefaults.standard.string(forKey: "skippedUpdateVersion") }
        set { UserDefaults.standard.set(newValue, forKey: "skippedUpdateVersion") }
    }

    static var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }

    static func result(for data: Data, currentVersion: String) -> Result {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let prefix = "epicz-v"
        guard let release = try? decoder.decode(GitHubRelease.self, from: data),
              !release.draft, !release.prerelease, release.tagName.hasPrefix(prefix) else { return .failed("") }

        let version = String(release.tagName.dropFirst(prefix.count))
        let parts = version.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, parts.allSatisfy({ part in
            guard let number = Int(part) else { return false }
            return number >= 0 && String(number) == part
        }) else { return .failed("") }

        // Construct both destinations from the validated tag. Never open an arbitrary API link.
        let base = "https://github.com/\(repository)/releases"
        let name = "epicz-\(version).dmg"
        let notes = "\(base)/tag/\(release.tagName)"
        let download = "\(base)/download/\(release.tagName)/\(name)"
        guard release.htmlUrl == notes, release.assets.contains(where: {
            $0.name == name && $0.state == "uploaded" && $0.size > 0 && $0.browserDownloadUrl == download
        }), let notesURL = URL(string: notes), let downloadURL = URL(string: download) else { return .failed("") }
        guard isNewer(version, than: currentVersion) else { return .upToDate(currentVersion) }
        return .newer(Release(version: version, download: downloadURL, notes: notesURL))
    }

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        return URLSession(configuration: config)
    }()

    static func check(_ done: @escaping (Result) -> Void) {
        guard let feedURL else { done(.failed("")); return }
        var request = URLRequest(url: feedURL)
        request.setValue("epicz", forHTTPHeaderField: "User-Agent")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        session.dataTask(with: request) { data, response, error in
            let outcome: Result
            if let error {
                outcome = .failed(error.localizedDescription)
            } else if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                outcome = .failed("HTTP \(http.statusCode)")
            } else if let data, response?.url == feedURL {
                outcome = result(for: data, currentVersion: currentVersion)
            } else {
                outcome = .failed("")
            }
            DispatchQueue.main.async {
                switch outcome {
                case .newer, .upToDate: UserDefaults.standard.set(Date(), forKey: lastCheckKey)
                case .failed: break
                }
                done(outcome)
            }
        }.resume()
    }

    static func isDue(in defaults: UserDefaults = .standard, now: Date = Date()) -> Bool {
        guard autoCheckEnabled(defaults) else { return false }
        guard let last = defaults.object(forKey: lastCheckKey) as? Date else { return true }
        return now.timeIntervalSince(last) >= 24 * 3600
    }

    /// A manual check always works, even after skipping a release or disabling automatic checks.
    static func checkIfDue(_ found: @escaping (Release) -> Void) {
        guard feedURL != nil, isDue() else { return }
        // Bound automatic requests even while offline or when GitHub rate-limits a shared connection.
        UserDefaults.standard.set(Date(), forKey: lastCheckKey)
        check { result in
            if case .newer(let release) = result, autoCheck, release.version != skippedVersion { found(release) }
        }
    }

    static func isNewer(_ a: String, than b: String) -> Bool {
        let pa = a.split(separator: ".").map { Int($0) ?? 0 }
        let pb = b.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(pa.count, pb.count) {
            let x = i < pa.count ? pa[i] : 0, y = i < pb.count ? pb[i] : 0
            if x != y { return x > y }
        }
        return false
    }
}
