import XCTest
import ImageIO
import UniformTypeIdentifiers
@testable import CleanupCore

final class CleanupVisualTests: XCTestCase {
    struct Generator: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return state ^ (state >> 27)
        }
    }

    func draw(_ w: Int = 480, _ h: Int = 360, _ body: (CGContext) -> Void) -> CGImage {
        let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.setFillColor(gray: 0.84, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: w, height: h))
        body(context)
        return context.makeImage()!
    }

    func scene(_ seed: UInt64) -> CGImage {
        draw { c in
            var rng = Generator(state: seed)
            func random(_ max: CGFloat) -> CGFloat { CGFloat(rng.next() >> 32) / CGFloat(UInt32.max) * max }
            for _ in 0..<240 {
                c.setFillColor(red: random(1), green: random(1), blue: random(1), alpha: 0.9)
                c.fillEllipse(in: CGRect(x: random(540)-60, y: random(420)-60, width: random(90)+6, height: random(85)+6))
            }
        }
    }

    func variant(_ image: CGImage, turns: Int = 0, mirror: Bool = false, scale: Double = 1, tint: Bool = false) -> CGImage {
        let w = Int(Double(image.width) * scale), h = Int(Double(image.height) * scale)
        return draw(turns % 2 == 0 ? w : h, turns % 2 == 0 ? h : w) { c in
            c.translateBy(x: CGFloat(c.width)/2, y: CGFloat(c.height)/2)
            c.rotate(by: CGFloat(turns) * .pi / 2)
            c.scaleBy(x: mirror ? -1 : 1, y: 1)
            let rect = CGRect(x: -Double(w)/2, y: -Double(h)/2, width: Double(w), height: Double(h))
            c.draw(image, in: rect)
            if tint {
                c.setFillColor(red: 1, green: 0.55, blue: 0.2, alpha: 0.22)
                c.fill(rect)
            }
        }
    }

    func jpeg(_ image: CGImage) -> CGImage {
        let data = NSMutableData()
        let writer = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(writer, image, [kCGImageDestinationLossyCompressionQuality: 0.35] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(writer))
        return CGImageSourceCreateImageAtIndex(CGImageSourceCreateWithData(data, nil)!, 0, nil)!
    }

    let crops = [CGRect(x: 33, y: 27, width: 420, height: 330), CGRect(x: 141, y: 57, width: 230, height: 230),
                 CGRect(x: 47, y: 98, width: 310, height: 225)]

    func testCrossBatchRecall() throws {
        let index = CleanupVisualSearch()
        let originals = (1...12).map { scene(UInt64($0)) }
        for (i, image) in originals.enumerated() {
            let data = try JSONEncoder().encode(CleanupVisualSignature(image: image)!)
            _ = index.insert(try JSONDecoder().decode(CleanupVisualSignature.self, from: data), id: String(i))
        }
        // No dates or batch boundaries are inputs to retrieval.
        for (i, image) in originals.enumerated() {
            let variants = [jpeg(variant(image, scale: 0.45)), variant(image, turns: 1), variant(image, mirror: true),
                            variant(image, tint: true)] + crops.map { image.cropping(to: $0)! }
            for (j, sample) in variants.enumerated() {
                let hits = index.insert(CleanupVisualSignature(image: sample)!, id: "v\(i)-\(j)")
                XCTAssertTrue(hits.contains(String(i)), "missed \(i) variant \(j) count \(hits.count)")
            }
        }
    }
}

extension CleanupVisualTests {
    func testIndexCapacity() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["VISUAL_BENCH"] == "1")
        var usage = rusage()
        let index = CleanupVisualSearch()
        var total = 0, peak = 0
        for i in 0..<50_000 {
            autoreleasepool {
                let signature = CleanupVisualSignature(image: scene(UInt64(i+1)))!
                let count = index.insert(signature, id: "photo-\(i)").count
                total += count
                peak = max(peak, count)
            }
        }
        getrusage(RUSAGE_SELF, &usage)
        print("visual 50000 mean=\(Double(total)/50000) peak=\(peak) rss=\(usage.ru_maxrss)")
        XCTAssertLessThanOrEqual(peak, 32)
        let hits = index.insert(CleanupVisualSignature(image: jpeg(scene(1)))!, id: "one-year-later")
        XCTAssertTrue(hits.contains("photo-0"))
    }
}

extension CleanupVisualTests {
    func testFullFrameEvidence() throws {
        let image = scene(19)
        for mirror in [false, true] {
            for turns in 0...3 {
                let sample = variant(image, turns: turns, mirror: mirror)
                let match = try XCTUnwrap(CleanupVisualVerification.verify(image, sample))
                XCTAssertEqual(match.transformed, turns != 0 || mirror)
                XCTAssertNil(match.crop)
                XCTAssertFalse(match.colorShift)
                XCTAssertFalse(match.compressed)
                _ = try JSONDecoder().decode(CleanupVisualEvidence.self, from: JSONEncoder().encode(match))
            }
        }
        let tinted = variant(image, tint: true)
        let tintOnly = try XCTUnwrap(CleanupVisualVerification.verify(image, tinted))
        XCTAssertTrue(tintOnly.colorShift)
        XCTAssertFalse(tintOnly.compressed)
        let editedJPEG = try XCTUnwrap(CleanupVisualVerification.verify(image, jpeg(tinted)))
        XCTAssertTrue(editedJPEG.colorShift && editedJPEG.compressed, "normalized error \(editedJPEG.normalizedError * 255)")
        XCTAssertTrue(try XCTUnwrap(CleanupVisualVerification.verify(image, jpeg(variant(image, scale: 0.47)))).compressed)
        XCTAssertNil(CleanupVisualVerification.verify(image, scene(20)))
        let flat = draw { _ in }
        XCTAssertNil(CleanupVisualVerification.verify(flat, flat))
    }

    func testCropEvidence() throws {
        for seed in 1...4 {
            let image = scene(UInt64(seed))
            for rect in crops {
                let crop = image.cropping(to: rect)!
                let sample = variant(crop, scale: 480 / Double(crop.width))
                for reverse in [false, true] {
                    let match = reverse ? CleanupVisualVerification.verify(sample, image) : CleanupVisualVerification.verify(image, sample)
                    guard let box = match?.crop else { XCTFail("missing crop \(seed) \(rect) \(reverse)"); continue }
                    XCTAssertEqual(box.minX, rect.minX/480, accuracy: 0.02)
                    XCTAssertEqual(box.minY, rect.minY/360, accuracy: 0.02)
                    XCTAssertEqual(box.width, rect.width/480, accuracy: 0.02)
                    XCTAssertEqual(box.height, rect.height/360, accuracy: 0.02)
                }
            }
        }
    }
}

extension CleanupVisualTests {
    func testDirectEvidence() {
        let edges = [("b","c"), ("a","b"), ("b","a"), ("a","a")]
        XCTAssertEqual(CleanupVisualGroups.groups(edges), [["a","b"], ["b","c"]])
        XCTAssertEqual(CleanupVisualGroups.groups(edges + [("c","a")]), [["a","b","c"]])
        XCTAssertEqual(CleanupVisualGroups.groups(edges.reversed()), CleanupVisualGroups.groups(edges))
    }

    func testClassificationMatrix() {
        let original = scene(8)
        let bounds = CGRect(x: 0, y: 0, width: 480, height: 360)
        func edit(_ rect: CGRect, gray: CGFloat) -> CGImage {
            draw { c in
                c.draw(original, in: bounds)
                c.setFillColor(gray: gray, alpha: 1)
                c.fillEllipse(in: rect)
            }
        }
        func bordered(_ image: CGImage) -> CGImage {
            draw { $0.draw(image, in: bounds.insetBy(dx: 65, dy: 65)) }
        }
        let text = draw { c in
            c.setFillColor(gray: 0, alpha: 1)
            for y in stride(from: 30, to: 320, by: 22) {
                for x in stride(from: 28, to: 440, by: 10) {
                    c.fill(CGRect(x: x, y: y, width: 3, height: 12))
                    c.fill(CGRect(x: x, y: y+10, width: 7, height: 2))
                }
            }
        }
        let flat = draw { _ in }
        let mouth = CGRect(x: 210, y: 145, width: 48, height: 10)
        let negatives = [(original, scene(9)), (original, edit(CGRect(x: 120,y: 100,width: 65,height: 40), gray: 0.1)),
                         (edit(mouth, gray: 0.05), edit(mouth, gray: 0.95)), (bordered(original), bordered(scene(12))),
                         (flat, flat), (text, text), (original, original.cropping(to: CGRect(x: 64,y: 84,width: 95,height: 90))!)]
        let positives = [jpeg(original), variant(original, scale: 0.6), variant(original, tint: true),
                         variant(original, turns: 3, mirror: true), original.cropping(to: crops[1])!]
        let tp = positives.filter { CleanupVisualVerification.verify(original,$0) != nil }.count
        let fp = negatives.enumerated().filter { i, pair in
            let accepted = CleanupVisualVerification.verify(pair.0,pair.1) != nil
            XCTAssertFalse(accepted, "negative \(i)")
            return accepted
        }.count
        print("visual TP=\(tp) FP=\(fp) TN=\(negatives.count-fp) FN=\(positives.count-tp)")
        XCTAssertEqual(tp, positives.count)
    }
}

extension CleanupVisualTests {
    func testExhaustiveCandidateRecall() {
        let index = CleanupVisualSearch()
        let images = [scene(30),scene(31),scene(32)]
        for (i,image) in images.enumerated() { _ = index.insert(CleanupVisualSignature(image: image)!, id: String(i)) }
        var verified = 0, recovered = 0
        for (i,image) in images.enumerated() {
            for (j,query) in [jpeg(image), image.cropping(to: crops[1])!].enumerated() {
                let hits = index.insert(CleanupVisualSignature(image: query)!, id: "query-\(i)-\(j)")
                for (k,source) in images.enumerated() where CleanupVisualVerification.verify(source,query) != nil {
                    verified += 1
                    if hits.contains(String(k)) { recovered += 1 }
                }
            }
        }
        print("visual exhaustive recovered \(recovered)/\(verified)")
        XCTAssertEqual(verified,6)
        XCTAssertEqual(recovered,verified)
    }
}
