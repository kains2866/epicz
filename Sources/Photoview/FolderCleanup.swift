import Foundation
import ImageIO

struct FolderCleanup: Equatable {
    enum Rule: Int, CaseIterable {
        case unmarked, unrated, outside

        func accepts(marked: Bool, rating: Int) -> Bool {
            switch self {
            case .unmarked: return !marked
            case .unrated: return rating == 0
            case .outside: return true
            }
        }
    }

    struct Scope: Equatable {
        let directory: URL
        let generation: Int
        let visible: [URL]
        let known: [URL]
        let picked: Set<URL>
    }

    struct Candidate: Equatable {
        let url: URL
        let marked: Bool
        let rating: Int
        let identity: RawFileSafety.FileIdentity
    }

    let scope: Scope
    let rule: Rule
    let candidates: [Candidate]
    private let directoryIdentity: RawFileSafety.FileIdentity
    var photos: [URL] { candidates.map(\.url) }
    var expected: [URL: RawFileSafety.FileIdentity] {
        Dictionary(uniqueKeysWithValues: candidates.map { ($0.url, $0.identity) })
    }

    static func scan(_ scope: Scope, _ rule: Rule) -> Self? {
        let directory = scope.directory.standardizedFileURL
        guard rule != .outside || scope.picked.count >= 2,
              Set(scope.visible).count == scope.visible.count, scope.picked.isSubset(of: Set(scope.visible)),
              !directory.resolvingSymlinksInPath().pathComponents.contains(where: { $0.lowercased().hasSuffix(".photoslibrary") }),
              let volume = Volumes.info(for: directory), volume.local, ["apfs", "hfs"].contains(volume.fsType.lowercased()),
              !Volumes.keepsMarksOffVolume(volume),
              let stamp = RawFileSafety.FileIdentity(at: directory, directory: true),
              let inventory = RawFileSafety.Directory(at: directory) else { return nil }
        let known = Dictionary(grouping: scope.known, by: RawFileSafety.stem)
        var candidates: [Candidate] = []
        for url in scope.visible where !scope.picked.contains(url) {
            guard url.deletingLastPathComponent().standardizedFileURL == directory,
                  !url.lastPathComponent.hasPrefix("."), !Video.isVideo(url),
                  ImageLoader.isSupportedExtension(url.lastPathComponent),
                  known[RawFileSafety.stem(url)] == [url],
                  inventory.isStandalonePhoto(url),
                  let item = autoreleasepool(invoking: { inspect(url) }),
                  rule.accepts(marked: item.marked, rating: item.rating) else { continue }
            candidates.append(item)
        }
        guard RawFileSafety.FileIdentity(at: directory, directory: true) == stamp else { return nil }
        return Self(scope: scope, rule: rule, candidates: candidates, directoryIdentity: stamp)
    }

    // Rating.read deliberately defaults to zero on I/O errors. Here a missing tag
    // means zero only after a successful metadata read from a standalone image.
    private static func inspect(_ url: URL) -> Candidate? {
        let fresh = URL(fileURLWithPath: url.path)
        guard let identity = RawFileSafety.FileIdentity(at: fresh),
              (try? fresh.resourceValues(forKeys: [.isHiddenKey]))?.isHidden == false,
              let tags = Marks.verifiedTags(fresh),
              let source = CGImageSourceCreateWithURL(fresh as CFURL, nil),
              CGImageSourceGetStatus(source) == .statusComplete, CGImageSourceGetCount(source) == 1,
              let metadata = CGImageSourceCopyMetadataAtIndex(source, 0, nil) else { return nil }
        var rating = 0
        if let tag = CGImageMetadataCopyTagWithPath(metadata, nil, "xmp:Rating" as CFString) {
            guard let value = CGImageMetadataTagCopyValue(tag), let stars = Int("\(value)"),
                  (0...5).contains(stars) else { return nil }
            rating = stars
        }
        guard identity.stillMatches(fresh) else { return nil }
        let names = tags.map { String($0.prefix { $0 != "\n" }) }
        return Candidate(url: url, marked: Marks.isMarked(tagNames: names), rating: rating, identity: identity)
    }

    func handoff(confirmed: Bool, current: Scope?) -> Self? {
        guard confirmed, !candidates.isEmpty, current == scope, Self.scan(scope, rule) == self else { return nil }
        return self
    }
}
