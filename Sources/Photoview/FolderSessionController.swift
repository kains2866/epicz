import Foundation

@MainActor final class FolderSessionController {
    private(set) var folder = FolderModel(photoSearchIndex: .shared)

    func install(_ replacement: FolderModel) {
        folder.closePhotoSearchIndexSource()
        folder = replacement
    }
    private var scanNumber = 0
    private var scanning = false
    private var rescan = false
    var removalCandidates = Set<URL>()
    var awaitingRemovalConfirmation = Set<URL>()
    var pendingScanRetry: DispatchWorkItem?
    var pendingRemovalCheck: DispatchWorkItem?

    func resetScans() {
        awaitingRemovalConfirmation.removeAll()
        pendingRemovalCheck?.cancel()
        pendingScanRetry?.cancel()
        removalCandidates.removeAll()
        scanning = false
        rescan = false
        invalidateScan()
    }

    func invalidateScan() { scanNumber &+= 1 }

    func scanImmediately(in url: URL) -> FolderModel.DiskChanges {
        invalidateScan()
        removalCandidates.removeAll()
        let changes = FolderModel.scan(folderURL: url, knownItems: folder.allItems)
        rescan = scanning && changes.listingFailed
        return changes
    }

    func beginScan() -> (number: Int, confirmed: Set<URL>)? {
        guard !scanning else { rescan = true; return nil }
        scanning = true
        invalidateScan()
        defer { removalCandidates.removeAll() }
        return (scanNumber, removalCandidates)
    }

    // The caller has already checked the folder generation. A burst of watcher
    // events invalidates this listing and coalesces into one more enumeration.
    enum ScanResult { case apply, retry, discard }
    func finishScan(_ number: Int, confirmed: Set<URL>, current: Bool) -> ScanResult {
        scanning = false
        defer { rescan = false }
        guard scanNumber == number else { return rescan ? .retry : .discard }
        guard current && !rescan else {
            removalCandidates.formUnion(confirmed)
            return .retry
        }
        return .apply
    }
    /// 当前图解码：最多 2 路并行（新图预览 + 旧图全分辨率不互相堵）；翻页即取消过期任务
    let decodeQueue = FolderSessionController.makeQueue("decode", width: 2, qos: .userInitiated)
    /// 预取串行：后台一次只解一张，不与前台抢 CPU 和内存带宽
    let prefetchQueue = FolderSessionController.makeQueue("prefetch", width: 1, qos: .utility)
    /// 草图：三路并行（JPEG 按 1/4 解码大多走硬件解码器，占 CPU 不多），不和清晰图、预取抢
    let draftQueue = FolderSessionController.makeQueue("draft", width: 3, qos: .userInitiated)
    let thumbQueue = FolderSessionController.makeQueue("thumb", width: 2, qos: .utility)

    private static func makeQueue(_ name: String, width: Int, qos: QualityOfService) -> OperationQueue {
        let q = OperationQueue()
        q.name = "flipic.\(name)"
        q.maxConcurrentOperationCount = width
        q.qualityOfService = qos
        return q
    }

    func configure(slow: Bool) {
        decodeQueue.maxConcurrentOperationCount = slow ? 1 : 2
        draftQueue.maxConcurrentOperationCount = slow ? 1 : 3
        thumbQueue.maxConcurrentOperationCount = slow ? 1 : 2
    }

    func cancelRendering() {
        [decodeQueue, prefetchQueue, draftQueue, thumbQueue].forEach { $0.cancelAllOperations() }
    }
}
