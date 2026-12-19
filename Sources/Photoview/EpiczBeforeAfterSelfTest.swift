#if DEBUG
import Foundation

enum EpiczBeforeAfterSelfTest {
    static func run() -> Int32 {
        let folder = URL(fileURLWithPath: "/before-after-fixtures", isDirectory: true)
        func file(_ name: String) -> URL { folder.appendingPathComponent(name) }

        var checks = 0
        var failures = 0
        func check(_ condition: Bool, _ message: String) {
            checks += 1
            if !condition { failures += 1 }
            print("BEFOREAFTER \(condition ? "ok" : "FAIL") \(message)")
        }

        let before = file("Mountain.RAW")
        let delivered = file("out/Mountain.jpg")
        let edited = file("Mountain-edited.jpg")
        check(EpiczBeforeAfterPair.delivery(current: edited, candidates: [delivered]) == .init(before: delivered, after: edited),
              "an edited source is the After image")
        check(EpiczBeforeAfterPair.delivery(current: edited, candidates: [file("out/Mountain_edited.png")]) == nil,
              "two edited images cannot form an automatic pair")
        check(EpiczBeforeAfterPair.delivery(current: before, candidates: [delivered, delivered])?.after == delivered,
              "duplicate delivery paths are not ambiguous")
        let local = [before, edited, file("Lake.png"), file("Lake-edited.png"), file("Sky.png"), file("Sky-edited.png")]
        let visible = [local[3], before, edited, before]
        let sequence = EpiczBeforeAfterPair.sequence(visible: visible, candidates: local, current: before, delivery: false)
        check(sequence.map(\.folderURL) == [local[3], before], "filtered order keeps visible anchors and skips duplicate pairs")
        let reverse = EpiczBeforeAfterPair.sequence(visible: local, candidates: local, current: edited, delivery: false)
        check(reverse.map(\.folderURL) == [edited, local[3], local[5]], "navigation from an edit returns to edits")
        for suffix in ["-eDiTeD", "_EDITED", "-编辑", "_编辑"] {
            let after = file("mountain\(suffix).jpg")
            let candidates = [before, after]
            let forward = EpiczBeforeAfterPair.resolve(current: before, candidates: candidates)
            let backward = EpiczBeforeAfterPair.resolve(current: after, candidates: candidates)
            check(forward?.before == before && forward?.after == after, "original finds \(suffix)")
            check(backward?.before == before && backward?.after == after, "edit finds original for \(suffix)")
        }

        let after = file("mountain-edited.jpg")
        let alternateEdit = file("Mountain_编辑.png")
        let alternateOriginal = file("mountain.jpg")
        check(EpiczBeforeAfterPair.resolve(current: before, candidates: [after, alternateEdit]) == nil,
              "multiple edited choices are ambiguous")
        check(EpiczBeforeAfterPair.resolve(current: after, candidates: [before, alternateOriginal]) == nil,
              "multiple original choices are ambiguous")
        check(EpiczBeforeAfterPair.resolve(current: before, candidates: [after, file("Mountain-Edited.jpg")]) == nil,
              "distinct case-only paths are ambiguous")
        let duplicates = [before, after, after, file("subfolder/../mountain-edited.jpg")]
        check(EpiczBeforeAfterPair.resolve(current: before, candidates: duplicates)?.after == after,
              "duplicate URLs refer to one choice")
        check(EpiczBeforeAfterPair.resolve(current: after, candidates: [after, alternateEdit]) == nil,
              "other edits do not substitute for a missing original")
        check(EpiczBeforeAfterPair.resolve(current: before, candidates: [before]) == nil, "missing edit")
        check(EpiczBeforeAfterPair.resolve(current: before, candidates: [file("subfolder/mountain-edited.jpg")]) == nil,
              "different folder")
        check(EpiczBeforeAfterPair.resolve(current: before, candidates: [file("mountain-edited-final.jpg")]) == nil,
              "marker must be at the end of the stem")
        check(EpiczBeforeAfterPair.resolve(current: before, candidates: [file("mountain-edited.jpg/")]) == nil,
              "directory URL is not a candidate")
        let networkURL = URL(string: "https://example.invalid/before-after-fixtures/mountain-edited.jpg")!
        check(EpiczBeforeAfterPair.resolve(current: before, candidates: [networkURL]) == nil,
              "non-file URL is not a candidate")
        check(EpiczBeforeAfterPair.resolve(current: networkURL, candidates: [before]) == nil,
              "non-file URL is not a valid current image")
        let dottedBefore = file("Trip.001.heic")
        let dottedAfter = file("trip.001_edited.tiff")
        check(EpiczBeforeAfterPair.resolve(current: dottedBefore, candidates: [dottedAfter])?.after == dottedAfter,
              "only the final extension is removed")
        check(EpiczBeforeAfterPair.resolve(current: after, candidates: [before, alternateEdit])?.before == before,
              "the selected edited image identifies which edit to compare")

        print("BEFOREAFTER summary checks=\(checks) failures=\(failures)")
        return failures == 0 ? 0 : 1
    }
}
#endif
