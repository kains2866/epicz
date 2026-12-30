import XCTest
@testable import EpiczCommandCore

final class CommandMatcherTests: XCTestCase {
    private let sample: [CommandDescriptor] = [
        CommandDescriptor(id: "view.peaking", title: "Focus Peaking", subtitle: "View", shortcut: "K", keywords: ["焦点峰值", "sharpness"]),
        CommandDescriptor(id: "photo.xmp.export", title: "Export Picks & Labels to XMP Sidecars", subtitle: "Photo", keywords: ["导出", "xmp", "sidecar"]),
        CommandDescriptor(id: "file.ingest", title: "Import from Card or Folder…", subtitle: "File", shortcut: "⇧⌘I", keywords: ["存储卡", "导入", "ingest"]),
        CommandDescriptor(id: "window.desk", title: "工作台", subtitle: "窗口", shortcut: "⌥⌘B", keywords: ["project", "desk", "workbench"]),
    ]

    func testEmptyQueryPrioritizesRecentItems() {
        let ranked = CommandMatcher.rank(sample, query: "", recentIDs: ["file.ingest", "window.desk"])
        XCTAssertEqual(ranked.map(\.id), ["file.ingest", "window.desk", "view.peaking", "photo.xmp.export"])
    }

    func testPrefixAndKeywordMatching() {
        let ranked = CommandMatcher.rank(sample, query: "xmp")
        XCTAssertEqual(ranked.first?.id, "photo.xmp.export")

        let cnRanked = CommandMatcher.rank(sample, query: "焦点")
        XCTAssertEqual(cnRanked.first?.id, "view.peaking")
    }

    func testMultiTokenAndSubsequenceMatching() {
        let ranked = CommandMatcher.rank(sample, query: "card import")
        XCTAssertEqual(ranked.map(\.id), ["file.ingest"])

        let sub = CommandMatcher.rank(sample, query: "fp")
        XCTAssertEqual(sub.first?.id, "view.peaking")
    }

    func testRecordRecentDeduplicatesAndCapsLimit() {
        var recents = ["a", "b", "c"]
        recents = CommandMatcher.recordRecent("b", in: recents, limit: 3)
        XCTAssertEqual(recents, ["b", "a", "c"])
        recents = CommandMatcher.recordRecent("d", in: recents, limit: 3)
        XCTAssertEqual(recents, ["d", "b", "a"])
    }
}
