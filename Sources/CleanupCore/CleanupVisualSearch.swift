import CoreGraphics
import Foundation

/// Row-major sRGB samples. Coordinates start at the top left of the decoded image.
struct VisualRaster {
    let w: Int, h: Int
    let pixels: [UInt8]
    let gray: [Int]

    init?(_ image: CGImage, side: Int = 224, square: Bool = false) {
        let ratio = Double(side) / Double(max(image.width, image.height))
        let width = square ? side : Int((Double(image.width) * ratio).rounded())
        let height = square ? side : Int((Double(image.height) * ratio).rounded())
        guard min(width, height) >= 16 else { return nil }
        w = width
        h = height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        guard bytes.withUnsafeMutableBytes({ buffer in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else { return false }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }) else { return nil }
        pixels = bytes
        gray = stride(from: 0, to: bytes.count, by: 4).map { i in
            let sum = 77 * Int(bytes[i]) + 150 * Int(bytes[i+1]) + 29 * Int(bytes[i+2])
            return sum >> 8
        }
    }

    struct Point {
        let x: Double, y: Double
        let code: UInt64
    }

    // Select isolated corners using the weakest of four diameters. A straight
    // edge has at least one diameter with little contrast on both sides.
    func points(limit: Int, steps: [Int] = [4, 6]) -> [Point] {
        var peaks: [(score: Int, index: Int)] = []
        let directions = [3, 3*w, 2*w+2, 2*w-2]
        for y in 9..<max(9, h-9) {
            for x in 9..<max(9, w-9) {
                let i = y*w+x, v = gray[i]
                var score = 510
                for d in directions {
                    score = min(score, abs(gray[i-d]-v) + abs(gray[i+d]-v))
                    if score < 32 { break }
                }
                if score >= 32 { peaks.append((score, i)) }
            }
        }
        peaks.sort { $0.score > $1.score }
        var blocked = [Bool](repeating: false, count: gray.count)
        var result: [Point] = []
        for (_, i) in peaks where !blocked[i] {
            let radius = min(7, i%w, w-1-i%w, i/w, h-1-i/w)
            for row in -radius...radius {
                for col in -radius...radius { blocked[i+row*w+col] = true }
            }
            for step in steps {
                guard i%w >= step*4, i%w+step*4 < w, i/w >= step*4, i/w+step*4 < h else { continue }
                var samples = [Int]()
                for y in -4..<4 {
                    for x in -4..<4 {
                        let j = i + (y*step+step/2)*w + x*step+step/2
                        samples.append(gray[j]+gray[j-1]+gray[j-w]+gray[j-w-1])
                    }
                }
                let mean = samples.reduce(0,+)/64
                var code: UInt64 = 0
                for k in 0..<64 where samples[k] > mean { code |= 1 << k }
                result.append(Point(x: Double(i%w)+0.5, y: Double(i/w)+0.5, code: code))
            }
            if result.count >= limit { break }
        }
        return result
    }
}

// Map an upright grid to each of the eight square symmetries.
func visualIndex(_ i: Int, side: Int, orientation: Int) -> Int {
    var x = i % side, y = i / side
    if orientation >= 4 { x = side-1-x }
    for _ in 0..<(orientation % 4) { (x,y) = (side-1-y,x) }
    return y*side+x
}

public struct CleanupVisualSignature: Codable, Sendable {
    struct Global: Codable, Sendable {
        let perceptual: UInt64, difference: UInt64
    }
    let global: [Global]
    let local: [UInt64]

    /// Native UInt64 words for the local snapshot: counts, interleaved global pairs, then local codes.
    public var packed: Data {
        var words = [UInt64(global.count), UInt64(local.count)]
        words.reserveCapacity(2 + 2 * global.count + local.count)
        for hash in global {
            words.append(hash.perceptual)
            words.append(hash.difference)
        }
        words.append(contentsOf: local)
        return words.withUnsafeBytes { Data($0) }
    }

    public init?(packed: Data) {
        let stride = MemoryLayout<UInt64>.stride
        let count = packed.count / stride
        // Eight orientations and two scales. A final two-step corner can take
        // each scale one past the point limit. Data slices may be unaligned.
        let header = 2 + 2 * 8
        let maxWords = header + 2 * (Self.pointLimit + 1)
        guard packed.count % stride == 0, (header...maxWords).contains(count) else { return nil }
        var words = [UInt64](repeating: 0, count: count)
        _ = words.withUnsafeMutableBytes { packed.copyBytes(to: $0) }
        guard words[0] == 8, words[1] == UInt64(count - header) else { return nil }
        global = (0..<8).map { Global(perceptual: words[2 + 2 * $0], difference: words[3 + 2 * $0]) }
        local = Array(words.dropFirst(header))
    }

    /// A coarse preview key only narrows the original-resource reads. It cannot
    /// establish identity, even when both component hashes are identical.
    public var previewKey: String? {
        global.first.map { String($0.perceptual >> 48, radix: 16) + "-" + String($0.difference >> 48, radix: 16) }
    }

    private static let pointLimit = 72
    private static let basis = (0..<8).map { frequency in
        (0..<16).map { cos(.pi * (Double($0)+0.5) * Double(frequency) / 16) }
    }

    /// Pass an EXIF-normalized image. CGImage carries no EXIF orientation.
    public init?(image: CGImage) {
        guard let raster = VisualRaster(image), let small = VisualRaster(image, side: 16, square: true) else { return nil }
        // Distribute adjacent bits across sub-tables to avoid uniform scanline buckets.
        let coarse = VisualRaster(image, side: 112)?.points(limit: Self.pointLimit) ?? []
        local = (raster.points(limit: Self.pointLimit) + coarse).map { point in
            var result: UInt64 = 0
            for i in 0..<64 where point.code & (1 << i) != 0 { result |= 1 << ((i*23)%64) }
            return result
        }
        global = (0..<8).map { orientation in
            let grid = (0..<256).map { Double(small.gray[visualIndex($0, side: 16, orientation: orientation)]) }
            var rows = [Double](repeating: 0, count: 128)
            for y in 0..<16 {
                for u in 0..<8 {
                    for x in 0..<16 { rows[y*8+u] += grid[y*16+x] * Self.basis[u][x] }
                }
            }
            var dct = [Double](repeating: 0, count: 64)
            var diff: UInt64 = 0
            for k in 0..<64 {
                for y in 0..<16 { dct[k] += rows[y*8+k%8] * Self.basis[k/8][y] }
                let j = (k/8)*32 + (k%8)*2
                if grid[j]+grid[j+16] > grid[j+1]+grid[j+17] { diff |= 1 << k }
            }
            let median = dct.sorted()[32]
            var hash: UInt64 = 0
            for k in 0..<64 where dct[k] >= median { hash |= 1 << k }
            return Global(perceptual: hash, difference: diff)
        }
    }

    fileprivate func forEachSourceCode(_ visit: (UInt64, Int) -> Void) {
        guard let first = global.first else { return }
        visit(first.perceptual, 0)
        visit(first.difference, 1)
        for code in local.prefix(60) { visit(code, 2) }
        for code in local.dropFirst(Self.pointLimit).prefix(24) { visit(code, 2) }
    }

    fileprivate func forEachQueryCode(_ visit: (UInt64, Int) -> Void) {
        for hash in global {
            visit(hash.perceptual, 0)
            visit(hash.difference, 1)
        }
        for code in local { visit(code, 2) }
    }
}

/// One serially owned index per scan. No images or Vision observations retained.
public final class CleanupVisualSearch {
    private static let bucketCount = 12 * 65536
    private static let postingLimit = 48
    private var codes: [UInt64] = []
    private var rows: [Int32] = []
    private var ids: [String] = []
    private var tables = [[Int32]](repeating: [], count: bucketCount)
    public init() {}

    public func insert(_ signature: CleanupVisualSignature, id: String) -> [String] {
        let result = hits(signature, id: id)
        store(signature, id: id)
        return result
    }

    private static func key(_ code: UInt64, _ table: Int, _ part: Int) -> Int {
        (table*4+part)*65536 + Int((code >> (16*part)) & 65535)
    }

    private static func score(_ code: UInt64, _ source: UInt64, _ table: Int) -> Int {
        let distance = (source ^ code).nonzeroBitCount
        return table == 2 ? max(0, 6-distance) : max(0, 16-distance)*8
    }

    private func store(_ signature: CleanupVisualSignature, id: String, needed: [Bool]? = nil) {
        guard !signature.global.isEmpty else { return }
        signature.forEachSourceCode { code, table in
            let posting = codes.count
            for part in 0..<4 {
                let key = Self.key(code, table, part)
                if let needed, !needed[key] { continue }
                guard tables[key].count < Self.postingLimit else { continue }
                if codes.count == posting {
                    codes.append(code)
                    rows.append(Int32(ids.count))
                }
                tables[key].append(Int32(posting))
            }
        }
        ids.append(id)
    }

    private func hits(_ signature: CleanupVisualSignature, id: String) -> [String] {
        guard !signature.global.isEmpty else { return [] }
        var scores = [Int32: Int]()
        signature.forEachQueryCode { code, table in
            for part in 0..<4 {
                for posting in tables[Self.key(code, table, part)] {
                    let points = Self.score(code, codes[Int(posting)], table)
                    if points > 0 { scores[rows[Int(posting)], default: 0] += points }
                }
            }
        }
        return scores.filter { $0.value >= 4 && ids[Int($0.key)] != id }.sorted {
            $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value
        }.prefix(32).map { ids[Int($0.key)] }
    }

    /// `changed` includes all added, removed, moved or modified representatives.
    /// Other representatives have identical signatures and retain their relative order.
    /// Only queries present in `after` are returned, including those with no hits.
    public static func affectedHits(before: [(String, CleanupVisualSignature)],
                                    after: [(String, CleanupVisualSignature)],
                                    changed: Set<String>, required: Set<String>) -> [String: [String]] {
        guard !after.isEmpty else { return [:] }
        let (queries, fullReplay) = affectedRows(before: before, after: after, changed: changed, required: required)
        guard !queries.isEmpty else { return [:] }

        // Replay only the buckets these queries read. Even non-scoring postings
        // must consume their slots, and all peers compete for the same top 32.
        var needed = [Bool](repeating: false, count: bucketCount)
        for row in queries {
            after[row].1.forEachQueryCode { code, table in
                for part in 0..<4 { needed[key(code, table, part)] = true }
            }
        }
        // In large libraries, inserting recent photos at the front can touch many
        // buckets and trigger <4-point noise collisions on thousands of older rows
        // whose top-32 hit list does not change. Compare against `before` on the
        // same needed buckets so unchanged rows never trigger SQLite feature loads
        // or visual verification.
        var beforeHits = [String: [String]]()
        if !fullReplay, !before.isEmpty {
            let candidates = Set(queries.compactMap { row -> String? in
                let id = after[row].0
                return !changed.contains(id) && !required.contains(id) ? id : nil
            })
            if !candidates.isEmpty {
                var beforeQueries = [Int]()
                beforeQueries.reserveCapacity(candidates.count)
                for (i, (id, _)) in before.enumerated() where candidates.contains(id) {
                    beforeQueries.append(i)
                }
                let oldIndex = CleanupVisualSearch()
                beforeHits.reserveCapacity(beforeQueries.count)
                var start = 0
                for row in beforeQueries {
                    for i in start..<row { oldIndex.store(before[i].1, id: before[i].0, needed: needed) }
                    let (id, signature) = before[row]
                    beforeHits[id] = oldIndex.hits(signature, id: id)
                    start = row
                }
            }
        }
        let index = CleanupVisualSearch()
        var result = [String: [String]](minimumCapacity: queries.count)
        var start = 0
        for row in queries {
            for i in start..<row { index.store(after[i].1, id: after[i].0, needed: needed) }
            let (id, signature) = after[row]
            let current = index.hits(signature, id: id)
            if !fullReplay, !changed.contains(id), !required.contains(id),
               let previous = beforeHits[id], current == previous,
               current.allSatisfy({ !changed.contains($0) }) {
                start = row
                continue
            }
            result[id] = current
            start = row
        }
        return result
    }

    private struct BucketCounts {
        var old: UInt8 = 0
        var new: UInt8 = 0
        var dirty = false
    }

    private static func affectedRows(before: [(String, CleanupVisualSignature)],
                                     after: [(String, CleanupVisualSignature)],
                                     changed: Set<String>, required: Set<String>) -> (rows: [Int], fullReplay: Bool) {
        if changed.isEmpty {
            guard before.elementsEqual(after, by: { $0.0 == $1.0 }) else { return (Array(after.indices), true) }
            return (after.indices.filter { required.contains(after[$0].0) }, false)
        }
        if before.isEmpty || (changed.count >= after.count && after.allSatisfy({ changed.contains($0.0) })) {
            return (Array(after.indices), true)
        }
        // Only buckets addressed by changed sources can gain or lose postings.
        var touched = [Bool](repeating: false, count: bucketCount)
        for rows in [before, after] {
            for (id, signature) in rows where changed.contains(id) {
                signature.forEachSourceCode { code, table in
                    for part in 0..<4 { touched[key(code, table, part)] = true }
                }
            }
        }
        var counts = [BucketCounts](repeating: BucketCounts(), count: bucketCount)
        var dirtyCodes = [Int: [UInt64]]()
        func record(_ signature: CleanupVisualSignature, old: Bool, new: Bool) {
            signature.forEachSourceCode { code, table in
                for part in 0..<4 {
                    let bucket = key(code, table, part)
                    guard touched[bucket] else { continue }
                    let inOld = old && counts[bucket].old < postingLimit
                    let inNew = new && counts[bucket].new < postingLimit
                    if inOld { counts[bucket].old += 1 }
                    if inNew { counts[bucket].new += 1 }
                    // This also catches an unchanged code crossing the 48-posting cutoff.
                    if inOld != inNew {
                        counts[bucket].dirty = true
                        dirtyCodes[bucket, default: []].append(code)
                    }
                }
            }
        }

        // Align the two streams at each unchanged query. Only preceding sources
        // can score, and ties among unchanged sources retain their original order.
        var oldRow = 0
        var queries = [Int]()
        for (row, (id, signature)) in after.enumerated() {
            if changed.contains(id) {
                queries.append(row)
                record(signature, old: false, new: true)
                continue
            }
            while oldRow < before.count && changed.contains(before[oldRow].0) {
                record(before[oldRow].1, old: true, new: false)
                oldRow += 1
            }
            // An unreported move invalidates both the posting order and cached hits.
            guard oldRow < before.count, before[oldRow].0 == id else { return (Array(after.indices), true) }
            oldRow += 1
            var affected = required.contains(id)
            if !affected && !dirtyCodes.isEmpty {
                signature.forEachQueryCode { code, table in
                    guard !affected else { return }
                    for part in 0..<4 {
                        let bucket = key(code, table, part)
                        guard counts[bucket].dirty else { continue }
                        if dirtyCodes[bucket]?.contains(where: { score(code, $0, table) > 0 }) == true {
                            affected = true
                            return
                        }
                    }
                }
            }
            if affected { queries.append(row) }
            record(signature, old: true, new: true)
        }
        return (queries, false)
    }
}
