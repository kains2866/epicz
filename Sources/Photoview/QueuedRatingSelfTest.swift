#if DEBUG
import Foundation

@MainActor
enum QueuedRatingSelfTest {
    static func run(_ viewer: ViewerViewController, in dir: URL, check: (Bool, String) -> Void) throws {
        viewer.open(url: dir.appendingPathComponent("photos"))
        guard viewer.folder.items.count > 8 else { check(false, "missing rating fixtures"); return }
        let x = viewer.folder.items[7].url
        let replacement = try Data(contentsOf: viewer.folder.items[8].url)
        let side = Rating.sidecarURL(for: x)
        let packet = Data("<x:xmpmeta xmlns:x=\"adobe:ns:meta/\"><rdf:RDF xmlns:rdf=\"http://www.w3.org/1999/02/22-rdf-syntax-ns#\"><rdf:Description xmlns:xmp=\"http://ns.adobe.com/xap/1.0/\" xmp:Rating=\"0\"/></rdf:RDF></x:xmpmeta>".utf8)
        try packet.write(to: side)
        func gated(_ action: () throws -> Void) rethrows {
            viewer.ratingQueue.suspend()
            defer { viewer.ratingQueue.resume(); viewer.ratingQueue.sync {} }
            try action()
        }
        try gated {
            viewer.setRating(5, for: [x])
            try replacement.write(to: x, options: .atomic)
            check(Rating.read(x) == 0, "replacement starts unrated")
        }
        check(Rating.read(x) == 0, "replacement must stay unrated")
        check(try Data(contentsOf: x) == replacement, "replacement bytes must survive")
        check(try Data(contentsOf: side) == packet, "replacement XMP must survive")

        func drainCompletions() {
            var done = false
            DispatchQueue.main.async { done = true }
            while !done { RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.01)) }
        }
        drainCompletions()
        check(viewer.ratingCache[x] == 0, "failed request reloads the replacement's rating")

        gated {
            viewer.setRating(1, for: [x])
            viewer.setRating(5, for: [x])
        }
        check(Rating.read(x) == 5, "a queued change from one to five stars follows the first publication")
        let other = ViewerViewController()
        _ = other.view
        other.open(url: x)
        gated {
            viewer.setRating(2, for: [x])
            other.setRating(4, for: [x])
        }
        other.ratingQueue.sync {}
        check(Rating.read(x) == 4, "a second window can follow a confirmed publication")

        let raw = x.deletingLastPathComponent().appendingPathComponent("a2.dng")
        let jpeg = raw.deletingPathExtension().appendingPathExtension("jpg")
        let jpegBefore = try Data(contentsOf: jpeg)
        let rawReplacement = Data("replacement raw".utf8)
        Rating.beforeRatingPublication = { url in
            if url == jpeg { try? rawReplacement.write(to: raw, options: .atomic) }
        }
        defer { Rating.beforeRatingPublication = nil }
        gated { viewer.setRating(5, for: [jpeg]) }
        Rating.beforeRatingPublication = nil
        check(try Data(contentsOf: raw) == rawReplacement, "RAW partner was replaced before JPEG publication")
        check(try Data(contentsOf: jpeg) == jpegBefore, "a changed RAW partner blocks JPEG publication")
        check(!RawFileSafety.pathExists(Rating.sidecarURL(for: raw)), "an invalid pair never creates XMP")

        let sideBefore = try Data(contentsOf: side)
        Rating.beforeRatingPublication = { url in
            if url == x { try? replacement.write(to: x, options: .atomic) }
        }
        gated { viewer.setRating(3, for: [x]) }
        Rating.beforeRatingPublication = nil
        check(try Data(contentsOf: x) == replacement, "a replacement survives staged JPEG publication")
        check(try Data(contentsOf: side) == sideBefore, "stale embedded write never falls back to XMP")
        // The failed request's UI completion is still pending when this intent is submitted.
        gated { viewer.setRating(1, for: [x]) }
        drainCompletions()
        check(viewer.ratingCache[x] == 1 && Rating.read(x) == 1, "an older failure cannot roll back a newer rating")

        let standalone = dir.appendingPathComponent("solo.nef")
        try Data([1]).write(to: standalone)
        let rawSide = Rating.sidecarURL(for: standalone)
        Rating.beforeRatingPublication = { url in
            if url == rawSide { try? rawReplacement.write(to: standalone, options: .atomic) }
        }
        check(!Rating.write(5, to: standalone), "XMP publication rejects a replaced RAW")
        check(try Data(contentsOf: standalone) == rawReplacement && !RawFileSafety.pathExists(rawSide),
              "replaced standalone RAW keeps its bytes and has no XMP")
        Rating.beforeRatingPublication = nil

        let locked = dir.appendingPathComponent("read-only", isDirectory: true)
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: false)
        let lockedPhoto = locked.appendingPathComponent("photo.jpg")
        try replacement.write(to: lockedPhoto)
        viewer.open(url: lockedPhoto)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: locked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path) }
        gated { viewer.setRating(5, for: [lockedPhoto]) }
        drainCompletions()
        check(try Data(contentsOf: lockedPhoto) == replacement && viewer.ratingCache[lockedPhoto] == 0,
              "unwritable directory preserves the file and restores the on-disk rating")
        gated { viewer.setRating(5, for: [lockedPhoto]) }
        viewer.open(url: x)
        drainCompletions()
        viewer.open(url: lockedPhoto)
        viewer.loadRating(for: lockedPhoto)
        viewer.ratingQueue.sync {}
        drainCompletions()
        check(viewer.currentRating == 0, "a failed write cannot survive a round trip to another folder")
    }
}
#endif
