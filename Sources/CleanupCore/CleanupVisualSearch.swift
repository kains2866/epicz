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

    /// A coarse preview key only narrows the original-resource reads. It cannot
    /// establish identity, even when both component hashes are identical.
    public var previewKey: String? {
        global.first.map { String($0.perceptual >> 48, radix: 16) + "-" + String($0.difference >> 48, radix: 16) }
    }

    private static let basis = (0..<8).map { frequency in
        (0..<16).map { cos(.pi * (Double($0)+0.5) * Double(frequency) / 16) }
    }

    /// Pass an EXIF-normalized image. CGImage carries no EXIF orientation.
    public init?(image: CGImage) {
        guard let raster = VisualRaster(image), let small = VisualRaster(image, side: 16, square: true) else { return nil }
        // Distribute adjacent bits across sub-tables to avoid uniform scanline buckets.
        let coarse = VisualRaster(image, side: 112)?.points(limit: 72) ?? []
        local = (raster.points(limit: 72) + coarse).map { point in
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
}

/// One serially owned index per scan. No images or Vision observations retained.
public final class CleanupVisualSearch {
    private var codes: [UInt64] = []
    private var rows: [Int32] = []
    private var ids: [String] = []
    private var tables = [[Int32]](repeating: [], count: 12 * 65536)
    public init() {}

    public func insert(_ signature: CleanupVisualSignature, id: String) -> [String] {
        guard let first = signature.global.first else { return [] }
        var scores = [Int32: Int]()
        func visit(_ code: UInt64, _ table: Int, store: Bool) {
            if store {
                codes.append(code)
                rows.append(Int32(ids.count))
            }
            for part in 0..<4 {
                let key = (table*4+part)*65536 + Int((code >> (16*part)) & 65535)
                if store {
                    if tables[key].count < 48 { tables[key].append(Int32(codes.count-1)) }
                } else {
                    for posting in tables[key] {
                        let distance = (codes[Int(posting)] ^ code).nonzeroBitCount
                        let row = rows[Int(posting)]
                        if table == 2 {
                            if distance <= 5 { scores[row, default: 0] += 6-distance }
                        } else if distance <= 15 {
                            scores[row, default: 0] += (16-distance)*8
                        }
                    }
                }
            }
        }
        for hash in signature.global {
            visit(hash.perceptual, 0, store: false)
            visit(hash.difference, 1, store: false)
        }
        for code in signature.local { visit(code, 2, store: false) }
        visit(first.perceptual, 0, store: true)
        visit(first.difference, 1, store: true)
        for code in signature.local.prefix(60) + signature.local.dropFirst(72).prefix(24) { visit(code, 2, store: true) }
        ids.append(id)
        return scores.filter { $0.value >= 4 && ids[Int($0.key)] != id }.sorted {
            $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value
        }.prefix(32).map { ids[Int($0.key)] }
    }
}
