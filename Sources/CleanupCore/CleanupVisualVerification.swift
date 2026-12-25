import Accelerate
import CoreGraphics
import Foundation

public struct CleanupVisualEvidence: Codable, Sendable {
    /// Top-left origin in the image with the wider field of view.
    public let crop: CGRect?
    public let cropInFirst: Bool
    public let quarterTurns: Int
    public let mirrored: Bool
    public var transformed: Bool { quarterTurns != 0 || mirrored }
    public let colorShift: Bool
    public let compressed: Bool
    public let coverage: Double
    public let structuralSimilarity: Double
    public let normalizedError: Double
    public let meanColorOffset: Double
}

public enum CleanupVisualVerification {
    private struct Model {
        var x: Double, y: Double, scale: Double
    }

    // Coordinates in the smaller field of view, transformed into the reference orientation.
    private struct View {
        let image: VisualRaster
        let orientation: Int
        var w: Int { orientation % 2 == 0 ? image.w : image.h }
        var h: Int { orientation % 2 == 0 ? image.h : image.w }

        func point(_ x: Double, _ y: Double) -> SIMD2<Double> {
            let u = orientation >= 4 ? Double(image.w)-x : x
            switch orientation%4 {
            case 1: return [Double(image.h)-y, u]
            case 2: return [Double(image.w)-u, Double(image.h)-y]
            case 3: return [y, Double(image.w)-u]
            default: return [u, y]
            }
        }
    }

    /// Fast aspect-ratio gate matching VisualRaster's 224-side quantization so
    /// obviously incompatible pairs can fall back to parallel panes synchronously.
    public static func canOverlaySizes(_ a: CGImage, _ b: CGImage) -> Bool {
        func rasterSize(_ image: CGImage) -> (Int, Int)? {
            let longest = max(image.width, image.height)
            guard longest > 0 else { return nil }
            let ratio = 224.0 / Double(longest)
            let width = Int((Double(image.width) * ratio).rounded())
            let height = Int((Double(image.height) * ratio).rounded())
            return min(width, height) >= 16 ? (width, height) : nil
        }
        guard let left = rasterSize(a), let right = rasterSize(b) else { return false }
        return left == right
    }

    /// A wipe compares upright images as displayed. Never search for a rotation,
    /// reflection or crop that the renderer would not actually apply.
    public static func canOverlay(_ a: CGImage, _ b: CGImage) -> Bool {
        guard canOverlaySizes(a, b), let left = VisualRaster(a), let right = VisualRaster(b),
              left.w == right.w, left.h == right.h, textured(left), textured(right) else { return false }
        return check(left, View(image: right, orientation: 0), Model(x: 0, y: 0, scale: 1), true, false) != nil
    }

    public static func verify(_ a: CGImage, _ b: CGImage) -> CleanupVisualEvidence? {
        guard let left = VisualRaster(a), let right = VisualRaster(b) else { return nil }
        guard textured(left), textured(right) else { return nil }
        let resized = max(a.width,a.height) != max(b.width,b.height)
        for orientation in 0..<8 {
            let view = View(image: right, orientation: orientation)
            if abs(view.w-left.w) <= 2 && abs(view.h-left.h) <= 2,
               let evidence = check(left, view, Model(x: 0,y: 0,scale: 1), true, resized) { return evidence }
        }
        let pointsA = left.points(limit: 256, steps: [2,3,4,6,8])
        let pointsB = right.points(limit: 256, steps: [2,3,4,6,8])
        guard min(pointsA.count, pointsB.count) >= 8 else { return nil }
        for orientation in 0..<8 {
            for forward in [true, false] {
                let reference = forward ? left : right
                let view = View(image: forward ? right : left, orientation: orientation)
                guard let model = fit(forward ? pointsA : pointsB, forward ? pointsB : pointsA, view),
                      valid(model, reference, view) else { continue }
                let aligned = refine(model, reference, view)
                if valid(aligned, reference, view), let evidence = check(reference, view, aligned, forward, false) {
                    return evidence
                }
            }
        }
        return nil
    }

    // Flat backgrounds dominate document screenshots. A few strong glyph
    // edges alone can otherwise produce a perfect correlation.
    private static func textured(_ image: VisualRaster) -> Bool {
        var bins = [Int](repeating: 0, count: 64)
        for luma in image.gray { bins[luma/4] += 1 }
        return bins.sorted().suffix(2).reduce(0,+) * 2 < image.gray.count
    }

    private static func valid(_ m: Model, _ ref: VisualRaster, _ view: View) -> Bool {
        let width = Double(view.w)*m.scale, height = Double(view.h)*m.scale
        return m.scale > 0 && m.x >= -4 && m.y >= -4 && m.x+width <= Double(ref.w)+4
            && m.y+height <= Double(ref.h)+4 && width*height >= Double(ref.w*ref.h)*0.265
    }

    private struct Match {
        let a: SIMD2<Double>, b: SIMD2<Double>
        let distance: Int
    }

    // Deterministic two-point consensus (RANSAC over the strongest independent
    // matches). Quarter-turn and reflection are fixed before fitting uniform scale.
    private static func fit(_ a: [VisualRaster.Point], _ b: [VisualRaster.Point], _ view: View) -> Model? {
        var matches = [Match]()
        let permutation = (0..<64).map { visualIndex($0, side: 8, orientation: view.orientation) }
        for p in b {
            var code: UInt64 = 0
            for i in 0..<64 where p.code & (1 << i) != 0 { code |= 1 << permutation[i] }
            var best = 12, index = 0
            for i in a.indices {
                let distance = (a[i].code ^ code).nonzeroBitCount
                if distance < best { best = distance; index = i }
            }
            if best < 12 {
                matches.append(Match(a: [a[index].x,a[index].y], b: view.point(p.x,p.y), distance: best))
            }
        }
        matches.sort { $0.distance < $1.distance }
        var seen = Set<SIMD2<Double>>()
        let pairs = matches.filter { seen.insert($0.b).inserted }.prefix(40)
        var winner: Model?, support = 3
        for (i,p) in pairs.enumerated() {
            for q in pairs.dropFirst(i+1) {
                let db = q.b-p.b, da = q.a-p.a
                let length = (db*db).sum()
                guard length > 625 else { continue }
                let scale = (da*db).sum()/length
                let residual = db*scale-da
                guard scale > 0.35, scale <= 1.02, (residual*residual).sum() < 9 else { continue }
                let offset = (p.a+q.a-(p.b+q.b)*scale)*0.5
                var count = 0
                for match in pairs {
                    let d = match.b*scale+offset-match.a
                    if (d*d).sum() < 9 { count += 1 }
                }
                if count > support {
                    support = count
                    winner = Model(x: offset.x,y: offset.y,scale: scale)
                }
            }
        }
        return winner
    }

    private static func refine(_ model: Model, _ ref: VisualRaster, _ view: View) -> Model {
        var best = model
        for step in [1.5, 0.7, 0.3] {
            var cost = Int.max
            let base = best
            for dz in -1...1 {
                let delta = Double(dz)*step/112
                for dx in -1...1 {
                    for dy in -1...1 {
                        let x = base.x + Double(dx)*step - delta*Double(view.w)/2
                        let y = base.y + Double(dy)*step - delta*Double(view.h)/2
                        let scale = base.scale+delta
                        var error = 0
                        for i in stride(from: 0, to: view.image.gray.count, by: 83) {
                            let p = view.point(Double(i%view.image.w)+0.5, Double(i/view.image.w)+0.5)*scale
                            let u = Int(p.x+x), v = Int(p.y+y)
                            if u >= 0 && u < ref.w && v >= 0 && v < ref.h {
                                error += abs(ref.gray[v*ref.w+u]-view.image.gray[i])
                            } else { error += 255 }
                        }
                        if error < cost { cost = error; best = Model(x: x,y: y,scale: scale) }
                    }
                }
            }
        }
        return best
    }

    private static func check(_ ref: VisualRaster, _ view: View, _ m: Model,
                              _ forward: Bool, _ resized: Bool) -> CleanupVisualEvidence? {
        let other = view.image
        var a = [Float](), b = [Float]()
        var color = SIMD3<Double>.zero
        for y in stride(from: 1, to: other.h-1, by: 2) {
            for x in stride(from: 1, to: other.w-1, by: 2) {
                let p = view.point(Double(x)+0.5,Double(y)+0.5)*m.scale
                let u = Int(floor(p.x+m.x)), v = Int(floor(p.y+m.y))
                guard u >= 0, v >= 0, u < ref.w, v < ref.h else { continue }
                let i = v*ref.w+u, j = y*other.w+x
                a.append(Float(ref.gray[i]))
                b.append(Float(other.gray[j]))
                for k in 0..<3 { color[k] += Double(ref.pixels[i*4+k])-Double(other.pixels[j*4+k]) }
            }
        }
        guard a.count > 256 else { return nil }
        let n = Float(a.count)
        let ac = vDSP.add(-vDSP.mean(a),a), bc = vDSP.add(-vDSP.mean(b),b)
        let sa = vDSP.rootMeanSquare(ac), sb = vDSP.rootMeanSquare(bc)
        guard min(sa,sb) > 10 else { return nil }
        let similarity = vDSP.dot(ac,bc)/(sa*sb*n)
        let error = vDSP.rootMeanSquare(vDSP.subtract(vDSP.multiply(sb/sa,ac),bc))
        let box = CGRect(x: m.x/Double(ref.w), y: m.y/Double(ref.h), width: Double(view.w)*m.scale/Double(ref.w),
                         height: Double(view.h)*m.scale/Double(ref.h)).intersection(CGRect(x: 0,y: 0,width: 1,height: 1))
        let coverage = box.width*box.height
        let cropped = coverage < 0.975
        guard similarity >= (cropped ? 0.94 : 0.98), error < (cropped ? 18 : 10) else { return nil }
        // Localized changes (eyes, expressions, small moving objects) can be
        // nearly invisible in the global RMS. Reject concentrated residuals.
        if !cropped {
            let columns = (other.w-1)/2
            var tiles = [Int](repeating: 0, count: 16*16)
            for i in ac.indices where abs(ac[i]*sb/sa-bc[i]) > 48 {
                let tile = (i/columns/8)*16 + (i%columns)/8
                tiles[tile] += 1
                if tiles[tile] >= 12 { return nil }
            }
        }
        let offset = sqrt((color*color).sum()/3)/Double(n)
        return CleanupVisualEvidence(crop: cropped ? box : nil, cropInFirst: forward,
            quarterTurns: view.orientation%4, mirrored: view.orientation >= 4,
            // The residual already accounts for gain and mean shift. A tint
            // and a lossy re-encode can both be present in the same rendition.
            colorShift: offset > 10 || abs(sa/sb-1) > 0.15, compressed: resized || (!cropped && error > 2),
            coverage: coverage, structuralSimilarity: Double(similarity), normalizedError: Double(error)/255,
            meanColorOffset: offset)
    }
}
