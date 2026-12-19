#if DEBUG
import AppKit
import ImageIO
import UniformTypeIdentifiers

/// `Flipic --exportopttest <工作文件夹> [RAW 文件]`：导出选项（元数据、长边、大小限制、sRGB、批量转换）的自测。
/// 调的就是界面用的 ImageExporter / BatchConvert，再用 ImageIO 和 exiftool 各读回一遍核对。最后一行 EXPORTTEST summary 是汇总
enum ExportSelfTest {
    static var checks = 0
    static var failures = 0
    static func check(_ ok: Bool, _ what: String) {
        checks += 1
        if !ok { failures += 1 }
        print("EXPORTTEST \(ok ? "ok  " : "FAIL") \(what)")
    }
    static func info(_ s: String) { print("EXPORTTEST info \(s)") }

    // MARK: - 读回

    static let exiftoolPath = ["/opt/homebrew/bin/exiftool", "/usr/local/bin/exiftool"].first { FileManager.default.isExecutableFile(atPath: $0) }

    static func run(_ exe: String, _ args: [String]) -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        let out = Pipe()
        p.standardOutput = out
        p.standardError = Pipe()
        do { try p.run() } catch { return "" }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(data: data, encoding: .utf8) ?? ""
    }

    /// exiftool 把全部标签按「分组:名字」读成字典（-n：数值不换文字）
    static func exif(_ url: URL) -> [String: Any] {
        guard let t = exiftoolPath,
              let d = run(t, ["-j", "-G1", "-a", "-n", "-api", "largefilesupport=1", url.path]).data(using: .utf8),
              let arr = (try? JSONSerialization.jsonObject(with: d)) as? [[String: Any]], let first = arr.first else { return [:] }
        return first
    }
    static func has(_ e: [String: Any], _ suffix: String) -> Bool { e.keys.contains { $0.hasSuffix(":" + suffix) } }
    static func val(_ e: [String: Any], _ suffix: String) -> String? {
        guard let k = e.keys.sorted().first(where: { $0.hasSuffix(":" + suffix) }) else { return nil }
        return "\(e[k]!)"
    }
    static func anyKey(_ e: [String: Any], prefix: String) -> Bool { e.keys.contains { $0.hasPrefix(prefix) } }

    static func props(_ url: URL) -> [String: Any] {
        guard let s = CGImageSourceCreateWithURL(url as CFURL, nil) else { return [:] }
        return (CGImageSourceCopyPropertiesAtIndex(s, 0, nil) as? [String: Any]) ?? [:]
    }
    static func sub(_ p: [String: Any], _ k: CFString) -> [String: Any] { (p[k as String] as? [String: Any]) ?? [:] }

    static func size(_ url: URL) -> (Int, Int) {
        let p = props(url)
        return (p["PixelWidth"] as? Int ?? 0, p["PixelHeight"] as? Int ?? 0)
    }
    static func bytes(_ url: URL) -> Int64 { ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int64) ?? -1 }

    static func xmpString(_ url: URL, _ path: String) -> String? {
        guard let s = CGImageSourceCreateWithURL(url as CFURL, nil), let m = CGImageSourceCopyMetadataAtIndex(s, 0, nil),
              let t = CGImageMetadataCopyTagWithPath(m, nil, path as CFString), let v = CGImageMetadataTagCopyValue(t) else { return nil }
        return "\(v)"
    }

    /// 四个角的颜色（sRGB 8 位）。transform 为 true 时按文件里的方向标记转正；false 是文件里存着的样子
    static func corners(_ url: URL, transform: Bool) -> [[Int]] {
        guard let s = CGImageSourceCreateWithURL(url as CFURL, nil) else { return [] }
        let img: CGImage?
        if transform {
            img = CGImageSourceCreateThumbnailAtIndex(s, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                                                            kCGImageSourceThumbnailMaxPixelSize: 100_000] as CFDictionary)
        } else { img = CGImageSourceCreateImageAtIndex(s, 0, nil) }
        guard let img else { return [] }
        let w = img.width, h = img.height
        var buf = [UInt8](repeating: 0, count: w * h * 4)
        guard let ctx = CGContext(data: &buf, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return [] }
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        func px(_ fx: Double, _ fy: Double) -> [Int] {
            let x = Int(Double(w) * fx), y = Int(Double(h) * fy)
            let o = (y * w + x) * 4
            return [Int(buf[o]), Int(buf[o + 1]), Int(buf[o + 2])]
        }
        return [px(0.04, 0.04), px(0.96, 0.04), px(0.96, 0.96), px(0.04, 0.96)]   // 左上 右上 右下 左下
    }

    static func close(_ a: [[Int]], _ b: [[Int]], tol: Int = 10) -> Bool {
        guard a.count == 4, a.count == b.count else { return false }
        for i in 0..<4 { for c in 0..<3 where abs(a[i][c] - b[i][c]) > tol { return false } }
        return true
    }

    // MARK: - 造测试图

    /// 1800×1200 的 Display P3 图，四个角是 P3 里才有的鲜艳色（存着的样子：左上红、右上绿、右下蓝、左下黄），
    /// 方向标记 6（顺时针转 90° 显示）：显示出来应该是 1200×1800，左上黄、右上红、右下绿、左下蓝 —— 不对，见 expectedDisplay
    static func makeSource(_ url: URL, p3: Bool = true, metadata: Bool = true,
                           locationMetadata: CGMutableImageMetadata? = nil) {
        let w = 1800, h = 1200
        let space = CGColorSpace(name: p3 ? CGColorSpace.displayP3 : CGColorSpace.sRGB)!
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        var seed: UInt64 = 42
        let base = ctx.data!.assumingMemoryBound(to: UInt8.self)
        let bpr = ctx.bytesPerRow
        for y in 0..<h {
            for x in 0..<w {
                seed = seed &* 6364136223846793005 &+ 1442695040888963407
                let n = Int((seed >> 40) & 31)
                let o = y * bpr + x * 4
                base[o] = UInt8(min(255, 60 + x * 100 / w + n))
                base[o + 1] = UInt8(min(255, 80 + y * 100 / h + n))
                base[o + 2] = UInt8(min(255, 90 + n * 2))
                base[o + 3] = 255
            }
        }
        // CGContext 坐标 y 朝上：下面的块写的是「图上的」左上、右上、右下、左下
        let blocks: [(CGRect, [CGFloat])] = [
            (CGRect(x: 0, y: h - 240, width: 240, height: 240), [0.95, 0.15, 0.10]),     // 存着的左上：红
            (CGRect(x: w - 240, y: h - 240, width: 240, height: 240), [0.0, 0.85, 0.25]),   // 右上：绿
            (CGRect(x: w - 240, y: 0, width: 240, height: 240), [0.10, 0.20, 0.95]),       // 右下：蓝
            (CGRect(x: 0, y: 0, width: 240, height: 240), [0.98, 0.85, 0.10]),             // 左下：黄
        ]
        for (r, c) in blocks { ctx.setFillColor(CGColor(colorSpace: space, components: c + [1])!); ctx.fill(r) }
        let img = ctx.makeImage()!
        var p: [String: Any] = [kCGImageDestinationLossyCompressionQuality as String: 0.9]
        if metadata {
            p[kCGImagePropertyOrientation as String] = 6
            p[kCGImagePropertyTIFFDictionary as String] = [kCGImagePropertyTIFFMake as String: "TESTCAM", kCGImagePropertyTIFFModel as String: "T-One",
                                                          kCGImagePropertyTIFFOrientation as String: 6]
            p[kCGImagePropertyExifDictionary as String] = [kCGImagePropertyExifExposureTime as String: 0.004, kCGImagePropertyExifFNumber as String: 2.8,
                                                          kCGImagePropertyExifISOSpeedRatings as String: [400],
                                                          kCGImagePropertyExifDateTimeOriginal as String: "2024:05:01 10:20:30",
                                                          kCGImagePropertyExifPixelXDimension as String: w, kCGImagePropertyExifPixelYDimension as String: h]
            p[kCGImagePropertyGPSDictionary as String] = [kCGImagePropertyGPSLatitude as String: 31.2304, kCGImagePropertyGPSLatitudeRef as String: "N",
                                                         kCGImagePropertyGPSLongitude as String: 121.4737, kCGImagePropertyGPSLongitudeRef as String: "E"]
            var iptc: [String: Any] = [kCGImagePropertyIPTCCaptionAbstract as String: "Crowd at the harbour gate",
                                                          kCGImagePropertyIPTCByline as String: ["Zhang San"],
                                                          kCGImagePropertyIPTCCopyrightNotice as String: "(c) 2024 Zhang San",
                                                          kCGImagePropertyIPTCKeywords as String: ["harbour", "crowd"],
                                                          kCGImagePropertyIPTCHeadline as String: "Harbour gate", kCGImagePropertyIPTCCredit as String: "Daily News"]
            if locationMetadata != nil {
                iptc[kCGImagePropertyIPTCCity as String] = "FixtureCity"
                iptc[kCGImagePropertyIPTCProvinceState as String] = "FixtureState"
                iptc[kCGImagePropertyIPTCCountryPrimaryLocationName as String] = "FixtureCountry"
                iptc[kCGImagePropertyIPTCCountryPrimaryLocationCode as String] = "ZZZ"
                iptc[kCGImagePropertyIPTCSubLocation as String] = "FixtureSublocation"
                iptc[kCGImagePropertyIPTCContentLocationCode as String] = ["ZZZ"]
                iptc[kCGImagePropertyIPTCContentLocationName as String] = ["FixtureContentLocation"]
            }
            p[kCGImagePropertyIPTCDictionary as String] = iptc
        }
        let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, img, p as CFDictionary)
        CGImageDestinationFinalize(dest)
        guard metadata else { return }
        // 自定义 XMP 属性（图库软件常写的那种）：不重新编码，只合并元数据
        let m = locationMetadata ?? CGImageMetadataCreateMutable()
        CGImageMetadataRegisterNamespaceForPrefix(m, "http://flipic.test/ns/1.0/" as CFString, "ftest" as CFString, nil)
        CGImageMetadataSetValueWithPath(m, nil, "ftest:Custom" as CFString, "kept-through-export" as CFString)
        if locationMetadata != nil {
            CGImageMetadataSetValueWithPath(m, nil, "ftest:City" as CFString, "UnrelatedCustomValue" as CFString)
            CGImageMetadataSetValueWithPath(m, nil, "ftest:GPSWorkflow" as CFString, "reviewed" as CFString)
        }
        let tmp = url.deletingLastPathComponent().appendingPathComponent("src-tmp.jpg")
        let s = CGImageSourceCreateWithURL(url as CFURL, nil)!
        let d2 = CGImageDestinationCreateWithURL(tmp as CFURL, UTType.jpeg.identifier as CFString, 1, nil)!
        CGImageDestinationCopyImageSource(d2, s, [kCGImageDestinationMetadata: m, kCGImageDestinationMergeMetadata: true] as CFDictionary, nil)
        try? FileManager.default.removeItem(at: url)
        try? FileManager.default.moveItem(at: tmp, to: url)
    }

    /// 界面「导出为…」走的路：解全图 → 按视图转（这里没转）→ 导出
    static func uiExport(_ src: URL, _ dest: URL, uti: String = "public.jpeg", _ o: ExportOptions,
                         quality: Double = 85, onWriteError: ((Error) -> Void)? = nil) -> ImageExporter.Outcome? {
        ImageExporter.exportCopy(from: src, to: dest, uti: uti, quality: quality, options: o, onWriteError: onWriteError) {
            Straighten.applied(to: $0, turns: 0, degrees: 0, crop: nil)
        }
    }

    static func profile(_ e: [String: Any]) -> String { val(e, "ProfileDescription") ?? "-" }

    static func runLocationTests(work: URL) throws {
        let fixtures = work.appendingPathComponent("locations-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: fixtures, withIntermediateDirectories: true)
        let packet = """
        <x:xmpmeta xmlns:x="adobe:ns:meta/">
        <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
          <rdf:Description rdf:about=""
              xmlns:Iptc4xmpExt="http://iptc.org/std/Iptc4xmpExt/2008-02-29/"
              xmlns:Iptc4xmpCore="http://iptc.org/std/Iptc4xmpCore/1.0/xmlns/"
              xmlns:drone-dji="http://www.dji.com/drone-dji/1.0/">
            <drone-dji:GpsLatitude>31.2304</drone-dji:GpsLatitude>
            <drone-dji:GpsLongitude>121.4737</drone-dji:GpsLongitude>
            <drone-dji:GpsLongtitude>121.4737</drone-dji:GpsLongtitude>
            <drone-dji:GimbalYawDegree>30.0</drone-dji:GimbalYawDegree>
            <Iptc4xmpExt:LocationCreated><rdf:Bag><rdf:li rdf:parseType="Resource">
              <Iptc4xmpExt:City>FixtureCreatedCity</Iptc4xmpExt:City>
            </rdf:li></rdf:Bag></Iptc4xmpExt:LocationCreated>
            <Iptc4xmpExt:LocationShown><rdf:Bag><rdf:li rdf:parseType="Resource">
              <Iptc4xmpExt:City>FixtureShownCity</Iptc4xmpExt:City>
            </rdf:li></rdf:Bag></Iptc4xmpExt:LocationShown>
            <Iptc4xmpCore:CreatorContactInfo rdf:parseType="Resource">
              <Iptc4xmpCore:CiAdrCity>FixtureContactCity</Iptc4xmpCore:CiAdrCity>
            </Iptc4xmpCore:CreatorContactInfo>
          </rdf:Description>
        </rdf:RDF>
        </x:xmpmeta>
        """
        guard let parsed = CGImageMetadataCreateFromXMPData(Data(packet.utf8) as CFData),
              let metadata = CGImageMetadataCreateMutableCopy(parsed) else { throw CocoaError(.fileReadCorruptFile) }
        let source = fixtures.appendingPathComponent("location.jpg")
        makeSource(source, locationMetadata: metadata)
        let original = try Data(contentsOf: source)
        let iptcKeys = [kCGImagePropertyIPTCCity, kCGImagePropertyIPTCProvinceState,
                        kCGImagePropertyIPTCCountryPrimaryLocationName, kCGImagePropertyIPTCCountryPrimaryLocationCode,
                        kCGImagePropertyIPTCSubLocation, kCGImagePropertyIPTCContentLocationCode,
                        kCGImagePropertyIPTCContentLocationName]
        let legacyPaths = ["photoshop:City", "photoshop:State", "photoshop:Country",
                           "Iptc4xmpCore:CountryCode", "Iptc4xmpCore:Location", "Iptc4xmpCore:IIM2-026", "Iptc4xmpCore:IIM2-027"]
        let extensionPaths = ["Iptc4xmpExt:LocationCreated", "Iptc4xmpExt:LocationShown"]
        let sourceIPTC = sub(props(source), kCGImagePropertyIPTCDictionary)
        check(iptcKeys.allSatisfy { sourceIPTC[$0 as String] != nil }, "location fixture contains IPTC IIM location fields")
        check(extensionPaths.allSatisfy { xmpString(source, $0) != nil }, "location fixture contains both XMP location structures")
        let kept = fixtures.appendingPathComponent("kept.jpg")
        let stripped = fixtures.appendingPathComponent("stripped.jpg")
        check(uiExport(source, kept, ExportOptions(maxLongEdge: 64)) != nil, "location control export writes")
        check(uiExport(source, stripped, ExportOptions(stripGPS: true, maxLongEdge: 64)) != nil, "location-stripped export writes")
        let keptIPTC = sub(props(kept), kCGImagePropertyIPTCDictionary)
        let strippedProps = props(stripped)
        let strippedIPTC = sub(strippedProps, kCGImagePropertyIPTCDictionary)
        check(iptcKeys.allSatisfy { keptIPTC[$0 as String] != nil && strippedIPTC[$0 as String] == nil },
              "Remove location strips IPTC city, state, country, sublocation and content location")
        check(legacyPaths.allSatisfy { xmpString(kept, $0) != nil && xmpString(stripped, $0) == nil },
              "Remove location strips legacy XMP location fields")
        check(extensionPaths.allSatisfy { xmpString(kept, $0) != nil && xmpString(stripped, $0) == nil },
              "Remove location strips both XMP location structures")
        let contact = "Iptc4xmpCore:CreatorContactInfo.Iptc4xmpCore:CiAdrCity"
        check(sub(strippedProps, kCGImagePropertyGPSDictionary).isEmpty
              && !sub(props(kept), kCGImagePropertyGPSDictionary).isEmpty
              && xmpString(stripped, "exif:GPSLatitude") == nil, "Remove location still strips GPS")
        let workflow = "ftest:GPSWorkflow"
        check(xmpString(source, workflow) == "reviewed" && xmpString(kept, workflow) == "reviewed",
              "location fixture and control contain the custom GPSWorkflow field")
        check(xmpString(stripped, workflow) == "reviewed",
              "Remove location preserves the custom GPSWorkflow field")
        let djiGPSPaths = ["drone-dji:GpsLatitude", "drone-dji:GpsLongitude", "drone-dji:GpsLongtitude"]
        check(djiGPSPaths.allSatisfy { xmpString(source, $0) != nil && xmpString(kept, $0) != nil },
              "location fixture and control contain DJI GPS coordinates")
        check(djiGPSPaths.allSatisfy { xmpString(stripped, $0) == nil },
              "Remove location strips DJI GPS coordinates")
        check(xmpString(stripped, "drone-dji:GimbalYawDegree") == "30.0",
              "Remove location preserves DJI gimbal orientation")
        check(sub(strippedProps, kCGImagePropertyTIFFDictionary)["Make"] as? String == "TESTCAM"
              && sub(strippedProps, kCGImagePropertyExifDictionary)["DateTimeOriginal"] as? String == "2024:05:01 10:20:30"
              && strippedIPTC[kCGImagePropertyIPTCCaptionAbstract as String] as? String == "Crowd at the harbour gate"
              && strippedIPTC[kCGImagePropertyIPTCCopyrightNotice as String] as? String == "(c) 2024 Zhang San"
              && xmpString(stripped, "ftest:Custom") == "kept-through-export"
              && xmpString(stripped, "ftest:City") == "UnrelatedCustomValue"
              && xmpString(stripped, contact) == "FixtureContactCity"
              && (try? Data(contentsOf: source)) == original, "Remove location preserves unrelated metadata and the source")
        try runRegionLocationTests(work: fixtures, sample: kept)
    }

    private static func runRegionLocationTests(work: URL, sample: URL) throws {
        let packet = """
        <x:xmpmeta xmlns:x="adobe:ns:meta/">
        <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
          <rdf:Description rdf:about="" xmlns:Iptc4xmpExt="http://iptc.org/std/Iptc4xmpExt/2008-02-29/"
              xmlns:ftest="http://flipic.test/ns/1.0/">
            <Iptc4xmpExt:ImageRegion><rdf:Bag><rdf:li rdf:parseType="Resource">
              <Iptc4xmpExt:RegionBoundary rdf:parseType="Resource">
                <Iptc4xmpExt:rbShape>rectangle</Iptc4xmpExt:rbShape>
                <Iptc4xmpExt:rbUnit>relative</Iptc4xmpExt:rbUnit>
                <Iptc4xmpExt:rbX>0.1</Iptc4xmpExt:rbX>
                <Iptc4xmpExt:rbY>0.2</Iptc4xmpExt:rbY>
                <Iptc4xmpExt:rbW>0.3</Iptc4xmpExt:rbW>
                <Iptc4xmpExt:rbH>0.4</Iptc4xmpExt:rbH>
              </Iptc4xmpExt:RegionBoundary>
              <Iptc4xmpExt:rId>subject</Iptc4xmpExt:rId>
              <ftest:City>Unrelated label</ftest:City>
              <Iptc4xmpExt:LocationShown><rdf:Bag><rdf:li rdf:parseType="Resource">
                <Iptc4xmpExt:City>FixtureRegionCity</Iptc4xmpExt:City>
              </rdf:li></rdf:Bag></Iptc4xmpExt:LocationShown>
            </rdf:li></rdf:Bag></Iptc4xmpExt:ImageRegion>
            <ftest:Custom>Unrelated metadata</ftest:Custom>
          </rdf:Description>
        </rdf:RDF>
        </x:xmpmeta>
        """
        let source = work.appendingPathComponent("region.jpg")
        guard let image = ImageLoader.decodedFull(url: sample),
              let metadata = CGImageMetadataCreateFromXMPData(Data(packet.utf8) as CFData),
              let writer = CGImageDestinationCreateWithURL(source as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        CGImageDestinationAddImageAndMetadata(writer, image, metadata, nil)
        guard CGImageDestinationFinalize(writer) else { throw CocoaError(.fileWriteUnknown) }
        let original = try Data(contentsOf: source)
        let region = "Iptc4xmpExt:ImageRegion[0]"
        let location = "\(region).Iptc4xmpExt:LocationShown"
        let city = "\(location)[0].Iptc4xmpExt:City"
        let boundary = "\(region).Iptc4xmpExt:RegionBoundary"
        let preserved = [
            ("\(boundary).Iptc4xmpExt:rbShape", "rectangle"), ("\(boundary).Iptc4xmpExt:rbUnit", "relative"),
            ("\(boundary).Iptc4xmpExt:rbX", "0.1"), ("\(boundary).Iptc4xmpExt:rbY", "0.2"),
            ("\(boundary).Iptc4xmpExt:rbW", "0.3"), ("\(boundary).Iptc4xmpExt:rbH", "0.4"),
            ("\(region).Iptc4xmpExt:rId", "subject"), ("\(region).ftest:City", "Unrelated label"),
            ("ftest:Custom", "Unrelated metadata"),
        ]
        func retainsRegion(_ url: URL) -> Bool {
            preserved.allSatisfy { xmpString(url, $0.0) == $0.1 }
        }
        let sourceProps = props(source)
        let iptc = sub(sourceProps, kCGImagePropertyIPTCDictionary)
        check(sourceProps[kCGImagePropertyGPSDictionary as String] == nil
              && iptc[kCGImagePropertyIPTCCity as String] == nil && iptc[kCGImagePropertyIPTCExtLocationShown as String] == nil
              && xmpString(source, "Iptc4xmpExt:LocationShown") == nil && xmpString(source, city) == "FixtureRegionCity"
              && retainsRegion(source), "region fixture contains only nested location and retains its full boundary")

        let options = ExportOptions(stripGPS: true)
        let exported = work.appendingPathComponent("region-stripped.jpg")
        check(uiExport(source, exported, options) != nil && xmpString(exported, location) == nil
              && xmpString(exported, city) == nil && retainsRegion(exported),
              "single export strips nested region location and preserves its boundary and unrelated metadata")

        for alwaysWrite in [false, true] {
            let folder = work.appendingPathComponent("region-batch-\(alwaysWrite)", isDirectory: true)
            let settings = BatchConvert.Settings(uti: "public.jpeg", ext: "jpg", quality: 85, options: options,
                                                 outDir: folder, alwaysWrite: alwaysWrite)
            let result = BatchConvert.run([source], settings: settings)
            let output = folder.appendingPathComponent(source.lastPathComponent)
            check(result.converted == 1 && result.skipped == 0 && result.failed == 0 && result.outputs == [output]
                  && xmpString(output, location) == nil && xmpString(output, city) == nil && retainsRegion(output)
                  && (try? Data(contentsOf: source)) == original,
                  "same-format batch (alwaysWrite=\(alwaysWrite)) strips nested region location and preserves remaining metadata")
        }
    }

    static func runDestinationTests(work: URL) -> URL? {
        let fm = FileManager.default
        let fixtures = work.appendingPathComponent("destinations-\(UUID().uuidString)", isDirectory: true)
        let options = ExportOptions(keepMetadata: false, maxLongEdge: 64)
        do {
            try fm.createDirectory(at: fixtures, withIntermediateDirectories: true)
            let source = fixtures.appendingPathComponent("original.jpg")
            makeSource(source, metadata: false)
            let bytes = try Data(contentsOf: source)
            let message = L10n.t("exp.destinationIsOriginal", "导出位置指向原图。请选择其他文件名或文件夹。")
            let accessory = ExportAccessory(formats: ["JPEG"], formatIndex: 0, quality: 85) {}
            accessory.setPhoto(url: source, turns: 0, degrees: 0, crop: nil)
            for kind in ["same path", "file symlink", "directory symlink", "hard link"] {
                let destination: URL
                switch kind {
                case "file symlink":
                    destination = fixtures.appendingPathComponent("alias.jpg")
                    try fm.createSymbolicLink(at: destination, withDestinationURL: source)
                case "directory symlink":
                    let alias = fixtures.appendingPathComponent("directory-alias")
                    try fm.createSymbolicLink(at: alias, withDestinationURL: fixtures)
                    destination = alias.appendingPathComponent(source.lastPathComponent)
                case "hard link":
                    destination = fixtures.appendingPathComponent("hardlink.jpg")
                    try fm.linkItem(at: source, to: destination)
                default:
                    destination = source
                }
                do {
                    try accessory.panel(NSObject(), validate: destination)
                    check(false, "Save panel rejects \(kind)")
                } catch {
                    check(error.localizedDescription == message, "Save panel explains \(kind) conflict")
                }
                var error: Error?
                check(uiExport(source, destination, options, onWriteError: { error = $0 }) == nil
                      && error?.localizedDescription == message, "export rejects and explains \(kind)")
                check((try? Data(contentsOf: source)) == bytes && (try? Data(contentsOf: destination)) == bytes,
                      "export leaves \(kind) bytes intact")
            }
            let copy = fixtures.appendingPathComponent("existing.jpg")
            let occupant = Data("previous export".utf8)
            try occupant.write(to: copy)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: copy.path)
            check((try? accessory.panel(NSObject(), validate: copy)) != nil,
                  "Save panel validation accepts replacement of a distinct file")
            let result = uiExport(source, copy, options)
            check(result != nil && max(size(copy).0, size(copy).1) == 64 && (try? Data(contentsOf: source)) == bytes,
                  "confirmed export replaces a distinct file")
            let mode = try fm.attributesOfItem(atPath: copy.path)[.posixPermissions] as? NSNumber
            check(result != nil && mode?.intValue == 0o600, "confirmed replacement retains target mode 0600")

            let aclTarget = fixtures.appendingPathComponent("acl-target.jpg")
            try occupant.write(to: aclTarget)
            let chmod = Process()
            chmod.executableURL = URL(fileURLWithPath: "/bin/chmod")
            chmod.arguments = ["+a", "everyone deny readextattr", aclTarget.path]
            try chmod.run()
            chmod.waitUntilExit()
            guard chmod.terminationStatus == 0 else { throw CocoaError(.fileWriteUnknown) }
            func aclText(_ url: URL) -> String? {
                guard let acl = acl_get_file(url.path, ACL_TYPE_EXTENDED) else { return nil }
                defer { acl_free(UnsafeMutableRawPointer(acl)) }
                guard let text = acl_to_text(acl, nil) else { return nil }
                defer { acl_free(text) }
                return String(cString: text)
            }
            guard let originalACL = aclText(aclTarget) else { throw CocoaError(.fileReadUnknown) }
            var aclError: Error?
            let aclResult = uiExport(source, aclTarget, options, onWriteError: { aclError = $0 })
            let aclAfter = aclText(aclTarget)
            let aclMessage = L10n.optional("exp.destinationHasACL")
            check(aclMessage != nil, "ACL rejection message is available in the localization bundle")
            check(aclAfter == originalACL
                  && (aclResult != nil || (aclMessage != nil && aclError?.localizedDescription == aclMessage
                      && (try? Data(contentsOf: aclTarget)) == occupant)),
                  "replacement preserves target ACL or rejects without changing its contents")

            let inheritedFolder = fixtures.appendingPathComponent("inherited-acl", isDirectory: true)
            try fm.createDirectory(at: inheritedFolder, withIntermediateDirectories: false)
            let privateTarget = inheritedFolder.appendingPathComponent("private.jpg")
            try occupant.write(to: privateTarget)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: privateTarget.path)
            let inherit = Process()
            inherit.executableURL = chmod.executableURL
            inherit.arguments = ["+a", "everyone allow read,file_inherit,directory_inherit", inheritedFolder.path]
            try inherit.run()
            inherit.waitUntilExit()
            guard inherit.terminationStatus == 0 else { throw CocoaError(.fileWriteUnknown) }
            let inheritedProbe = inheritedFolder.appendingPathComponent("probe.jpg")
            try occupant.write(to: inheritedProbe)
            check(aclText(privateTarget) == nil && aclText(inheritedProbe)?.contains(":read") == true,
                  "ACL fixture has a private target and confirms grants are inherited on creation")
            let privateResult = uiExport(source, privateTarget, options)
            let privateMode = try fm.attributesOfItem(atPath: privateTarget.path)[.posixPermissions] as? NSNumber
            check(privateResult != nil && max(size(privateTarget).0, size(privateTarget).1) == 64
                  && privateMode?.intValue == 0o600 && aclText(privateTarget) == nil,
                  "replacing a private target does not inherit the folder's ACL grants")

            let rawSource = fixtures.appendingPathComponent("sidecar-source.nef")
            try fm.copyItem(at: source, to: rawSource)
            let sidecar = Rating.sidecarURL(for: rawSource)
            guard Rating.write(4, to: rawSource), Rating.writeLabel(.blue, to: rawSource) else {
                throw CocoaError(.fileWriteUnknown)
            }
            let sidecarBytes = try Data(contentsOf: sidecar)
            let rawOutput = fixtures.appendingPathComponent("sidecar-export.jpg")
            check(uiExport(rawSource, rawOutput, ExportOptions(maxLongEdge: 64)) != nil
                  && xmpString(rawOutput, "xmp:Rating") == "4" && xmpString(rawOutput, "xmp:Label") == "Blue"
                  && (try? Data(contentsOf: sidecar)) == sidecarBytes && (try? Data(contentsOf: rawSource)) == bytes,
                  "protected RAW export retains XMP sidecar rating and colour label without changing source files")
            let strippedOutput = fixtures.appendingPathComponent("sidecar-stripped.jpg")
            check(uiExport(rawSource, strippedOutput, options) != nil
                  && xmpString(strippedOutput, "xmp:Rating") == nil && xmpString(strippedOutput, "xmp:Label") == nil,
                  "protected RAW export still omits rating and colour label when metadata is disabled")

            func afterDecode(_ input: URL, _ output: URL, _ change: () throws -> Void) -> ImageExporter.Outcome? {
                ImageExporter.exportCopy(from: input, to: output, uti: "public.jpeg", quality: 85, options: options) { image in
                    do { try change(); return image } catch { return nil }
                }
            }
            let lateAlias = fixtures.appendingPathComponent("late-alias.jpg")
            let late = afterDecode(source, lateAlias) { try fm.linkItem(at: source, to: lateAlias) }
            check(late == nil && (try? Data(contentsOf: lateAlias)) == bytes, "export rejects a late hard link to the decoded source")
            let moving = fixtures.appendingPathComponent("moving.jpg")
            let moved = fixtures.appendingPathComponent("moved-original.jpg")
            try fm.copyItem(at: source, to: moving)
            let replacement = Data("replacement".utf8)
            let movedResult = afterDecode(moving, moved) {
                try fm.moveItem(at: moving, to: moved)
                try replacement.write(to: moving, options: .withoutOverwriting)
            }
            check(movedResult == nil && (try? Data(contentsOf: moved)) == bytes
                  && (try? Data(contentsOf: moving)) == replacement, "export protects a moved decoded source after source replacement")
            let changed = fixtures.appendingPathComponent("changed.jpg")
            let displaced = fixtures.appendingPathComponent("displaced.jpg")
            try occupant.write(to: changed)
            let changedResult = afterDecode(source, changed) {
                try fm.moveItem(at: changed, to: displaced)
                try replacement.write(to: changed, options: .withoutOverwriting)
            }
            check(changedResult == nil && (try? Data(contentsOf: changed)) == replacement
                  && (try? Data(contentsOf: displaced)) == occupant, "export preserves an occupant changed during encoding")
            let initial = fixtures.appendingPathComponent("initial")
            let redirected = fixtures.appendingPathComponent("redirected")
            let alias = fixtures.appendingPathComponent("parent")
            try fm.createDirectory(at: initial, withIntermediateDirectories: false)
            try fm.createDirectory(at: redirected, withIntermediateDirectories: false)
            try fm.createSymbolicLink(at: alias, withDestinationURL: initial)
            let redirectedResult = afterDecode(source, alias.appendingPathComponent("output.jpg")) {
                try fm.removeItem(at: alias)
                try fm.createSymbolicLink(at: alias, withDestinationURL: redirected)
            }
            check(redirectedResult == nil && !fm.fileExists(atPath: initial.appendingPathComponent("output.jpg").path)
                  && !fm.fileExists(atPath: redirected.appendingPathComponent("output.jpg").path),
                  "export refuses a parent symlink redirected during encoding")
            var cancelled = false
            var cancellationError: Error?
            let cancelledCopy = ImageExporter.exportCopy(from: source, to: copy, uti: "public.jpeg", quality: 85, options: options,
                                                         onWriteError: { cancellationError = $0 }, cancelled: { cancelled }) { image in
                cancelled = true
                return image
            }
            let exportedBytes = try Data(contentsOf: copy)
            check(cancelledCopy == nil && cancellationError == nil && result?.data == exportedBytes,
                  "cancelled protected export leaves the existing target intact without reporting a write error")
            var rendered = false
            let cancelledEarly = ImageExporter.exportCopy(from: source, to: copy, uti: "public.jpeg", quality: 85,
                                                          options: options, cancelled: { true }) { image in
                rendered = true
                return image
            }
            check(cancelledEarly == nil && !rendered && (try? Data(contentsOf: copy)) == exportedBytes,
                  "protected export honours cancellation before decoding")
            let edited = fixtures.appendingPathComponent("edited.jpg")
            try fm.copyItem(at: source, to: edited)
            let saved = Straighten.save(url: edited, quarterTurns: 0, degrees: 3, overwrite: true)
            check(saved.result != .failed && saved.url == edited && (try? Data(contentsOf: edited)) != bytes,
                  "Save Changes retains intentional overwrite")
            return source
        } catch {
            check(false, "export destination fixtures: \(error)")
            return nil
        }
    }

    // MARK: - 主流程

    static func runFiles(work: URL, raw: URL?) {
        let fm = FileManager.default
        try? fm.removeItem(at: work)
        try? fm.createDirectory(at: work, withIntermediateDirectories: true)
        do { try runLocationTests(work: work) }
        catch { check(false, "location fixtures: \(error)") }
        guard exiftoolPath != nil else { check(false, "exiftool missing"); return }
        let src = work.appendingPathComponent("p3.jpg")
        makeSource(src)
        let o0 = ExportOptions()
        func out(_ n: String) -> URL { work.appendingPathComponent(n) }

        // ---- 0. 测试图本身
        let se = exif(src)
        let sp = props(src)
        check(sub(sp, kCGImagePropertyTIFFDictionary)["Make"] as? String == "TESTCAM" && (sp["Orientation"] as? Int) == 6, "source: make + orientation 6")
        check(has(se, "Caption-Abstract") && has(se, "CopyrightNotice") && has(se, "By-line") && has(se, "Keywords") && has(se, "GPSLatitude"), "source: IPTC + GPS present (exiftool)")
        check(val(se, "Custom") == "kept-through-export", "source: custom XMP present (exiftool)")
        check(profile(se).contains("P3"), "source: profile \(profile(se))")
        // 显示出来：1200×1800，转正后左上=存着的左下(黄)，右上=左上(红)，右下=右上(绿)，左下=右下(蓝)
        let srcShown = corners(src, transform: true)
        check(srcShown.count == 4 && srcShown[0][0] > 200 && srcShown[0][1] > 180 && srcShown[1][0] > 200 && srcShown[1][1] < 120, "source: displayed corners \(srcShown)")

        // ---- 1. 默认选项（保留元数据，不动颜色）
        let r1 = uiExport(src, out("default.jpg"), o0)
        let u1 = out("default.jpg"), e1 = exif(u1), p1 = props(u1)
        check(r1 != nil && bytes(u1) > 0, "default: written")
        check(size(u1) == (1200, 1800), "default: pixels \(size(u1)) = 1200x1800")
        check(sub(p1, kCGImagePropertyTIFFDictionary)["Make"] as? String == "TESTCAM" && sub(p1, kCGImagePropertyExifDictionary)["DateTimeOriginal"] as? String == "2024:05:01 10:20:30"
              && (sub(p1, kCGImagePropertyExifDictionary)["ExposureTime"] as? Double) == 0.004, "default: make / exposure / date (ImageIO)")
        check(val(e1, "Make") == "TESTCAM" && val(e1, "ExposureTime") == "0.004" && val(e1, "DateTimeOriginal") == "2024:05:01 10:20:30", "default: make / exposure / date (exiftool)")
        check(sub(p1, kCGImagePropertyGPSDictionary)["Latitude"] as? Double != nil && has(e1, "GPSLatitude") && has(e1, "GPSLongitude"), "default: GPS kept")
        check(val(e1, "Caption-Abstract") == "Crowd at the harbour gate" && val(e1, "CopyrightNotice") == "(c) 2024 Zhang San" && has(e1, "By-line") && val(e1, "Headline") == "Harbour gate" && val(e1, "Credit") == "Daily News",
              "default: IPTC caption / copyright / byline / headline / credit (exiftool IIM): cap=\(val(e1, "Caption-Abstract") ?? "-") by=\(val(e1, "By-line") ?? "-")")
        check("\(e1.filter { $0.key.hasSuffix("Keywords") })".contains("harbour"), "default: keywords \(e1.filter { $0.key.hasSuffix("Keywords") })")
        check(val(e1, "Custom") == "kept-through-export" && xmpString(u1, "ftest:Custom") == "kept-through-export", "default: custom XMP kept")
        let ori = (p1["Orientation"] as? Int) ?? 1
        check(ori == 1 && (val(e1, "Orientation") ?? "1") == "1", "default: orientation 1 (\(ori)) — no double rotation")
        check(val(e1, "ExifImageWidth") == "1200" && val(e1, "ExifImageHeight") == "1800", "default: Exif pixel dims \(val(e1, "ExifImageWidth") ?? "-")x\(val(e1, "ExifImageHeight") ?? "-")")
        let c1 = corners(u1, transform: true), c1raw = corners(u1, transform: false)
        check(close(c1, srcShown) && close(c1raw, srcShown), "default: corner colours match the displayed original; stored pixels already upright \(c1raw)")
        check(profile(e1).contains("P3"), "default: ICC \(profile(e1)) (source Display P3)")
        let thumbKey = e1.keys.first { $0.hasSuffix("ThumbnailImage") || $0.hasSuffix("ThumbnailLength") }
        info("default: embedded thumbnail tag = \(thumbKey ?? "none"), IFD1 width=\(val(e1, "ThumbnailWidth") ?? "-")")
        check(thumbKey == nil || val(e1, "ThumbnailWidth") == nil, "default: no stale embedded thumbnail")

        // ---- 2. 不保留元数据
        let u2 = out("nometa.jpg")
        check(uiExport(src, u2, ExportOptions(keepMetadata: false)) != nil, "nometa: written")
        let e2 = exif(u2)
        check(!has(e2, "Make") && !has(e2, "GPSLatitude") && !has(e2, "Caption-Abstract") && !has(e2, "CopyrightNotice") && !has(e2, "Custom") && !has(e2, "DateTimeOriginal"), "nometa: no EXIF / GPS / IPTC / XMP")
        check(close(corners(u2, transform: true), srcShown) && profile(e2).contains("P3"), "nometa: pixels upright and P3 profile kept")

        // ---- 3. 只去 GPS
        let u3 = out("nogps.jpg")
        check(uiExport(src, u3, ExportOptions(stripGPS: true)) != nil, "nogps: written")
        let e3 = exif(u3)
        check(!anyKey(e3, prefix: "GPS") && !has(e3, "GPSLatitude") && !has(e3, "GPSLongitude") && !anyKey(e3, prefix: "XMP-exif:GPS"), "nogps: GPS gone \(e3.keys.filter { $0.contains("GPS") })")
        check(val(e3, "Make") == "TESTCAM" && val(e3, "CopyrightNotice") == "(c) 2024 Zhang San" && val(e3, "Custom") == "kept-through-export" && has(e3, "DateTimeOriginal"), "nogps: everything else kept")

        // ---- 4. 长边
        let u4 = out("long800.jpg")
        check(uiExport(src, u4, ExportOptions(maxLongEdge: 800)) != nil, "long: written")
        let e4 = exif(u4)
        check(size(u4) == (533, 800), "long 800: pixels \(size(u4)) = 533x800")
        check(val(e4, "ExifImageWidth") == "533" && val(e4, "ExifImageHeight") == "800", "long 800: Exif dims follow \(val(e4, "ExifImageWidth") ?? "-")x\(val(e4, "ExifImageHeight") ?? "-")")
        check(close(corners(u4, transform: true), srcShown) && val(e4, "Make") == "TESTCAM", "long 800: corners + metadata")
        let u4b = out("long5000.jpg")
        _ = uiExport(src, u4b, ExportOptions(maxLongEdge: 5000))
        check(size(u4b) == (1200, 1800), "long 5000: never upscales \(size(u4b))")
        // 缩小的质量：细节没糊成色块（用对角线上的邻点反差粗略判断缩放不是最近邻，只看不崩）
        check(bytes(u4) < bytes(u1), "long 800: smaller file than full size (\(bytes(u4)) < \(bytes(u1)))")

        // ---- 5. 大小限制
        let limit: Int64 = 150_000
        let u5 = out("size150k.jpg")
        let r5 = uiExport(src, u5, ExportOptions(maxBytes: limit))
        check(r5 != nil && bytes(u5) <= limit && r5!.limitMet, "size 150KB: file \(bytes(u5)) <= \(limit), q=\(r5?.quality ?? -1) px=\(r5?.width ?? 0)x\(r5?.height ?? 0)")
        check(exif(u5)["IFD0:Make"] as? String == "TESTCAM", "size 150KB: metadata still there")
        let u5b = out("size5mb.jpg")
        let r5b = uiExport(src, u5b, ExportOptions(maxBytes: 50_000_000), quality: 85)
        check(r5b?.quality == 85 && size(u5b) == (1200, 1800), "size generous: quality untouched (\(r5b?.quality ?? -1)) and no resize")
        let u5c = out("size-impossible.jpg")
        let r5c = uiExport(src, u5c, ExportOptions(maxBytes: 3_000))
        check(r5c != nil && r5c!.limitMet == false && bytes(u5c) > 3_000, "size 3KB impossible: reported not met, wrote smallest (\(bytes(u5c)) bytes, \(size(u5c)))")
        let u5d = out("size150k.heic")
        let r5d = uiExport(src, u5d, uti: "public.heic", ExportOptions(maxBytes: limit))
        check(r5d != nil && bytes(u5d) <= limit && r5d!.limitMet, "size 150KB heic: \(bytes(u5d)) bytes q=\(r5d?.quality ?? -1) \(size(u5d))")
        let u5e = out("size-png.png")
        let r5e = uiExport(src, u5e, uti: "public.png", ExportOptions(maxBytes: 10_000))
        check(r5e != nil && r5e!.limitMet && size(u5e) == (1200, 1800), "size on PNG ignored (lossless): \(bytes(u5e)) bytes")
        // 质量到底还不够，要缩小：用一张更紧的限制
        let u5f = out("size60k.jpg")
        let r5f = uiExport(src, u5f, ExportOptions(maxBytes: 60_000))
        check(r5f != nil && bytes(u5f) <= 60_000 && (r5f!.width < 1200 || r5f!.quality > 40), "size 60KB: \(bytes(u5f)) bytes q=\(r5f?.quality ?? -1) px=\(r5f?.width ?? 0)x\(r5f?.height ?? 0)")

        // ---- 6. sRGB
        let u6 = out("srgb.jpg")
        check(uiExport(src, u6, ExportOptions(toSRGB: true)) != nil, "srgb: written")
        let e6 = exif(u6)
        check(profile(e6).contains("sRGB"), "srgb on: ICC \(profile(e6))")
        check(close(corners(u6, transform: true), srcShown, tol: 8), "srgb on: pixels converted, colours still match when viewed colour-managed \(corners(u6, transform: true))")
        check(profile(e1).contains("P3") && close(c1, srcShown, tol: 8), "srgb off: still tagged P3 and colours match")
        let rawP3 = corners(u1, transform: false), rawSRGB = corners(u6, transform: false)
        check(!close(rawP3, rawSRGB, tol: 0), "srgb on vs off: stored pixel values differ (\(rawSRGB) vs \(rawP3))")
        // 今天（改之前）的写法：只写像素
        if let full = ImageLoader.decodedFull(url: src) {
            let old = out("old-write.jpg")
            _ = ImageExporter.write(full, to: old, uti: "public.jpeg", quality: 0.85)
            let o85 = out("old-q85.jpg"), o085 = out("old-q0.85.jpg")
            _ = ImageExporter.write(full, to: o85, uti: "public.jpeg", quality: 85)
            _ = ImageExporter.write(full, to: o085, uti: "public.jpeg", quality: 0.85)
            info("today (old write): slider value 85 passed straight to a 0-1 API gives \(bytes(o85)) bytes vs \(bytes(o085)) bytes for 0.85 (the old quality slider and size estimate were not doing what they said)")
            info("today (old write): decodedFull colourspace=\(full.colorSpace?.name as String? ?? "unnamed") → file profile=\(profile(exif(old))), corners match=\(close(corners(old, transform: true), srcShown, tol: 8))")
        }

        // 旋转 90° 走 ImageLoader.rotated（画进 sRGB）：P3 照片转过之后颜色也要对
        if let full = ImageLoader.decodedFull(url: src), let rot = Straighten.applied(to: full, turns: 1, degrees: 0, crop: nil),
           let outRot = ImageExporter.export(rot, source: src, to: out("rot90.jpg"), uti: "public.jpeg", quality: 85, options: o0) {
            let er = exif(out("rot90.jpg"))
            // 转之前显示是 左上黄 右上红 右下绿 左下蓝；顺时针转 90° 后：左上蓝 右上黄 右下红 左下绿
            let want = [srcShown[3], srcShown[0], srcShown[1], srcShown[2]]
            check(size(out("rot90.jpg")) == (1800, 1200) && close(corners(out("rot90.jpg"), transform: true), want, tol: 12), "rotate 90 (viewer path): size \(size(out("rot90.jpg"))), colours right, profile \(profile(er)) (\(outRot.width)x\(outRot.height))")
        }

        // 裁剪、拉直另存（Straighten.save）也改走了共用的元数据函数：带着拍摄信息、IPTC、自定义 XMP，方向和尺寸是新的
        do {
            let sdir = work.appendingPathComponent("straighten")
            try? fm.createDirectory(at: sdir, withIntermediateDirectories: true)
            let sfile = sdir.appendingPathComponent("s.jpg")
            makeSource(sfile)
            let r = Straighten.save(url: sfile, quarterTurns: 0, degrees: 3, overwrite: false)
            let es = r.url.map { exif($0) } ?? [:]
            let ps = r.url.map { props($0) } ?? [:]
            check(r.result != .failed && r.url != nil && val(es, "Make") == "TESTCAM" && val(es, "CopyrightNotice") == "(c) 2024 Zhang San" && val(es, "Custom") == "kept-through-export"
                  && has(es, "GPSLatitude") && (ps["Orientation"] as? Int ?? 1) == 1, "straighten save (shared metadata code): metadata kept, orientation 1 (\(r.url?.lastPathComponent ?? "-"))")
            if let u = r.url { check(val(es, "ExifImageWidth") == "\(size(u).0)" && val(es, "ExifImageHeight") == "\(size(u).1)", "straighten save: Exif dims match pixels \(size(u))") }
        }

        // ---- 7. HEIC / PNG 输出带元数据
        let u7 = out("meta.heic")
        check(uiExport(src, u7, uti: "public.heic", ExportOptions()) != nil, "heic: written")
        let e7 = exif(u7), p7 = props(u7)
        check(size(u7) == (1200, 1800) && val(e7, "Make") == "TESTCAM" && has(e7, "GPSLatitude") && close(corners(u7, transform: true), srcShown, tol: 12),
              "heic: size \(size(u7)), make, GPS, corners; profile \(profile(e7)); orientation \(p7["Orientation"] ?? "nil")")
        check(val(e7, "CopyrightNotice") != nil || val(e7, "Rights") != nil || val(e7, "Description") != nil, "heic: caption/copyright present (\(e7.keys.filter { $0.contains("IPTC") || $0.contains("dc") }.sorted().joined(separator: ",")))")
        let u7b = out("meta.png")
        check(uiExport(src, u7b, uti: "public.png", ExportOptions()) != nil, "png: written")
        let e7b = exif(u7b)
        check(size(u7b) == (1200, 1800) && close(corners(u7b, transform: true), srcShown, tol: 8), "png: size + corners; profile \(profile(e7b))")
        info("png metadata: make=\(val(e7b, "Make") ?? "-") gps=\(has(e7b, "GPSLatitude")) caption=\(val(e7b, "Description") ?? val(e7b, "Caption-Abstract") ?? "-") copyright=\(val(e7b, "Rights") ?? val(e7b, "CopyrightNotice") ?? "-")")
        check(profile(e7b).contains("P3"), "png: P3 profile tagged \(profile(e7b))")

        for (uti, ext) in [("public.png", "png"), ("public.heic", "heic")] {
            let u = out("srgb.\(ext)")
            _ = uiExport(src, u, uti: uti, ExportOptions(toSRGB: true))
            let e = exif(u)
            let tagged = ext == "heic" || profile(e).contains("sRGB") || val(e, "SRGBRendering") != nil || val(e, "ColorSpace") == "1" || profile(e) != "-" && !profile(e).contains("P3")
            if ext == "heic" { info("heic sRGB: ImageIO writes an nclx colour box with unspecified primaries (no ICC) for sRGB; pixels are sRGB, readers assume sRGB") }
            check(tagged && !profile(e).contains("P3") && close(corners(u, transform: true), srcShown, tol: 12), "srgb on \(ext): not P3, tagged sRGB (profile \(profile(e)), SRGBRendering=\(val(e, "SRGBRendering") ?? "-"), ColorSpace=\(val(e, "ColorSpace") ?? "-"))")
        }

        // ---- 8. 批量：命名、不覆盖、同格式跳过、取消
        let srcDir = work.appendingPathComponent("batch-src")
        let outDir = work.appendingPathComponent("batch-out")
        try? fm.createDirectory(at: srcDir, withIntermediateDirectories: true)
        try? fm.copyItem(at: src, to: srcDir.appendingPathComponent("a.jpg"))
        let srgbSrc = srcDir.appendingPathComponent("b.jpg")
        makeSource(srgbSrc, p3: false)
        let urls = [srcDir.appendingPathComponent("a.jpg"), srgbSrc]
        func s(_ o: ExportOptions, _ ext: String = "jpg", _ uti: String = "public.jpeg") -> BatchConvert.Settings {
            BatchConvert.Settings(uti: uti, ext: ext, quality: 85, options: o, outDir: outDir)
        }
        let b0 = BatchConvert.run(urls, settings: s(ExportOptions()))
        check(b0.converted == 0 && b0.skipped == 2 && b0.failed == 0 && !fm.fileExists(atPath: outDir.appendingPathComponent("a.jpg").path), "batch jpg->jpg, no limits: both skipped, nothing written \(b0.converted)/\(b0.skipped)/\(b0.failed)")
        let b1 = BatchConvert.run(urls, settings: s(ExportOptions(maxLongEdge: 800)))
        check(b1.converted == 2 && b1.skipped == 0 && size(outDir.appendingPathComponent("a.jpg")) == (533, 800), "batch jpg->jpg with long edge: processed \(b1.converted), a.jpg \(size(outDir.appendingPathComponent("a.jpg")))")
        let a1sum = fm.contents(atPath: outDir.appendingPathComponent("a.jpg").path)?.count ?? -1
        let b2 = BatchConvert.run(urls, settings: s(ExportOptions(maxLongEdge: 800)))
        check(b2.converted == 2 && fm.fileExists(atPath: outDir.appendingPathComponent("a 2.jpg").path) && fm.fileExists(atPath: outDir.appendingPathComponent("b 2.jpg").path)
              && fm.contents(atPath: outDir.appendingPathComponent("a.jpg").path)?.count == a1sum, "batch: second run -> 'a 2.jpg', original output untouched")
        _ = BatchConvert.run(urls, settings: s(ExportOptions(maxLongEdge: 800)))
        check(fm.fileExists(atPath: outDir.appendingPathComponent("a 3.jpg").path), "batch: third run -> 'a 3.jpg'")
        let out4 = work.appendingPathComponent("batch-out2")
        var s4 = s(ExportOptions(toSRGB: true)); s4.outDir = out4
        let b4 = BatchConvert.run(urls, settings: s4)
        check(b4.converted == 1 && b4.skipped == 1 && fm.fileExists(atPath: out4.appendingPathComponent("a.jpg").path) && !fm.fileExists(atPath: out4.appendingPathComponent("b.jpg").path)
              && profile(exif(out4.appendingPathComponent("a.jpg"))).contains("sRGB"), "batch sRGB-only: P3 file converted, already-sRGB file skipped")
        var s5 = s(ExportOptions(maxBytes: 100_000)); s5.outDir = work.appendingPathComponent("batch-out3")
        let b5 = BatchConvert.run(urls, settings: s5)
        check(b5.converted == 2 && b5.overLimit.isEmpty && bytes(s5.outDir.appendingPathComponent("a.jpg")) <= 100_000, "batch size limit: both under 100KB (\(bytes(s5.outDir.appendingPathComponent("a.jpg"))))")
        var s6 = s(ExportOptions(maxBytes: 2_000)); s6.outDir = work.appendingPathComponent("batch-out4")
        let b6 = BatchConvert.run(urls, settings: s6)
        check(b6.converted == 2 && b6.overLimit.count == 2 && BatchConvert.message(b6, limit: 2_000).contains("2"), "batch impossible limit: reported \(b6.overLimit.count) over limit")
        var s7 = s(ExportOptions()); s7.outDir = work.appendingPathComponent("batch-out5"); s7.ext = "png"; s7.uti = "public.png"
        let b7 = BatchConvert.run(urls, settings: s7)
        check(b7.converted == 2 && b7.skipped == 0 && fm.fileExists(atPath: s7.outDir.appendingPathComponent("a.png").path), "batch jpg->png: converted")
        var s8 = s(ExportOptions(maxLongEdge: 800)); s8.outDir = work.appendingPathComponent("batch-out6")
        var seen = 0
        let b8 = BatchConvert.run(urls + urls + urls, settings: s8, isCancelled: { seen >= 2 }, progress: { seen = $0 })
        check(b8.cancelled && b8.converted == 2 && (try? fm.contentsOfDirectory(atPath: s8.outDir.path).count) == 2, "batch cancel: stopped after 2 of 6 (converted \(b8.converted))")
        let dflt = BatchConvert.defaultOutputFolder(for: urls[0], ext: "jpg")
        check(dflt.url.path == srcDir.appendingPathComponent("Converted-jpg").path && !dflt.redirected, "batch default folder beside the source on a normal disk")

        // ---- 9. RAW
        if let raw {
            let rdir = work.appendingPathComponent("raw")
            try? fm.createDirectory(at: rdir, withIntermediateDirectories: true)
            let rcopy = rdir.appendingPathComponent("DSCF0001.RAF")
            try? fm.copyItem(at: raw, to: rcopy)
            _ = Rating.write(4, to: rcopy)
            let srcE = exif(rcopy)
            let ur = out("raw.jpg")
            let rr = uiExport(rcopy, ur, ExportOptions())
            let er = exif(ur), pr = props(ur)
            let shown = ImageLoader.decodedFull(url: rcopy)
            check(rr != nil && size(ur).0 == shown?.width && size(ur).1 == shown?.height && size(ur).0 > 100, "raw: exported \(size(ur)) = decoded \(shown?.width ?? 0)x\(shown?.height ?? 0)")
            check(val(er, "Make") == val(srcE, "Make") && val(srcE, "Make") != nil, "raw: Make \(val(er, "Make") ?? "-") (source \(val(srcE, "Make") ?? "-"))")
            let carried = ["Model", "ExposureTime", "FNumber", "ISO", "DateTimeOriginal", "FocalLength", "LensModel"].filter { val(srcE, $0) != nil }
            let lost = carried.filter { val(er, $0) != val(srcE, $0) }
            info("raw: carried \(carried.count - lost.count)/\(carried.count) of \(carried), lost: \(lost); orientation out=\(pr["Orientation"] ?? "nil") rating=\(xmpString(ur, "xmp:Rating") ?? "nil")")
            check(lost.isEmpty, "raw: exposure/lens tags carried")
            check(xmpString(ur, "xmp:Rating") == "4", "raw: sidecar rating carried into xmp:Rating")
            check(exif(ur)["IFD0:Orientation"] as? Int ?? 1 == 1 && profile(er) != "-", "raw: orientation 1, profile \(profile(er))")
            let ur2 = out("raw-srgb.jpg")
            let originalEdge = max(shown?.width ?? 0, shown?.height ?? 0)
            let result = uiExport(rcopy, ur2, ExportOptions(maxLongEdge: 1600, toSRGB: true))
            check(result != nil && max(size(ur2).0, size(ur2).1) == min(1600, originalEdge) && profile(exif(ur2)).contains("sRGB"),
                  "raw: long edge capped at 1600 without upscaling + sRGB \(size(ur2)) \(profile(exif(ur2)))")
            if originalEdge <= 1600 {
                let smaller = out("raw-smaller.jpg"), limit = max(64, originalEdge / 2)
                let scaled = uiExport(rcopy, smaller, ExportOptions(maxLongEdge: limit, toSRGB: true))
                check(scaled != nil && max(size(smaller).0, size(smaller).1) == limit && profile(exif(smaller)).contains("sRGB"),
                      "raw: downsize a small fixture to \(limit) + sRGB \(size(smaller))")
            }
        } else { info("raw: no RAW file given") }
    }
}

private final class NSSavePanelValidationTest {
    enum Phase {
        case open, checkOtherSheet, openPresets, selectPreset, waitForLookup, pressPendingSave, dismissWarning, pressValidatedSave, readOutput
        case openCancel, checkOrdinaryFocus, cancel, verifyCancel, checkWatermark, openBatch, cancelBatch, verifyBatchCancel
    }

    var phase = Phase.open
    var batchFocusDeadline: Date?
    var cleanup: (() -> Void)?
    let buttonDriver: URL
    private var pressingButton = false
    private(set) var lastButtonStatus: Int32?

    init(buttonDriver: URL) {
        self.buttonDriver = buttonDriver
    }

    func press(_ title: String, alertMessage: String? = nil, then completion: @escaping () -> Void) {
        guard !pressingButton else { return }
        pressingButton = true
        let pid = getpid()
        let executable = buttonDriver
        DispatchQueue.global(qos: .userInitiated).async {
            let helper = Process()
            helper.executableURL = executable
            helper.arguments = [String(pid), title] + (alertMessage.map { [$0] } ?? [])
            let result: Int32
            do {
                try helper.run()
                helper.waitUntilExit()
                result = helper.terminationStatus
            } catch {
                result = 2
            }
            DispatchQueue.main.async {
                self.pressingButton = false
                self.lastButtonStatus = result
                if result == 0 { completion() }
            }
        }
    }

    func popup(in view: NSView) -> NSPopUpButton? {
        if let popup = view as? NSPopUpButton,
           popup.accessibilityLabel() == L10n.t("exp.preset.menu", "导出预设") { return popup }
        return view.subviews.lazy.compactMap { self.popup(in: $0) }.first
    }

    func cancelButton(in view: NSView) -> NSButton? {
        if let button = view as? NSButton, button.title == L10n.t("alert.cancel", "取消") { return button }
        return view.subviews.lazy.compactMap { self.cancelButton(in: $0) }.first
    }

    func hasRedOutput(_ image: CGImage) -> Bool {
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else { return false }
        var pixel = [UInt8](repeating: 0, count: 4)
        return pixel.withUnsafeMutableBytes { bytes in
            guard let context = CGContext(data: bytes.baseAddress, width: 1, height: 1, bitsPerComponent: 8,
                                          bytesPerRow: 4, space: colorSpace,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            return bytes[0] > 245 && bytes[1] < 5 && bytes[2] < 5
        }
    }
}

extension ViewerViewController {
    func runNativePresetConfirmationTest(outDir: String) {
        typealias T = ExportSelfTest
        let work = URL(fileURLWithPath: outDir, isDirectory: true)
            .appendingPathComponent("native-\(UUID().uuidString)", isDirectory: true)
        let source = work.appendingPathComponent("input.jpg")
        let destination = work.appendingPathComponent("input-compressed.png")
        let jpegDestination = work.appendingPathComponent("input-compressed.jpg")
        let cancelFolder = work.appendingPathComponent("cancel", isDirectory: true)
        let cancelSource = cancelFolder.appendingPathComponent("input.jpg")
        let batchSource = cancelFolder.appendingPathComponent("another.jpg")
        let cube = work.appendingPathComponent("Confirmation.cube")
        let defaults = UserDefaults.standard
        let keys = ["export.format", "export.quality", "export.keepMeta", "export.stripGPS", "export.stripSerial",
                    "export.sizeOn", "export.sizeMB", "export.sizeBytes", "export.longEdgeOn", "export.longEdge",
                    "export.srgb", WatermarkMemory.exportKey]
        let originalDefaults = keys.map { ($0, defaults.object(forKey: $0)) }
        let name = "Confirmation \(UUID().uuidString)"
        let release = DispatchSemaphore(value: 0)
        let started = DispatchSemaphore(value: 0)
        guard let helper = Bundle.main.url(forAuxiliaryExecutable: "NativeSavePanelAX") else {
            T.check(false, "native Save test bundle is missing NativeSavePanelAX")
            exit(2)
        }
        let inspector = NSSavePanelValidationTest(buttonDriver: helper)
        let exportAction = #selector(exportAs(_:))
        let exportButton = view.subviews.compactMap { $0 as? ViewerActionBar }
            .flatMap(\.browseButtons).first { $0.action == exportAction }
        let exportItem = NSMenuItem(title: "", action: exportAction, keyEquivalent: "")
        T.check(exportButton?.isEnabled == false && !validateMenuItem(exportItem),
                "an empty folder disables Export Copy in the toolbar and menu")
        let originalLUTStore = EpiczExportPresetUI.debugLUTStore
        do {
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
            T.makeSource(source, metadata: false)
            let original = try Data(contentsOf: source)
            try FileManager.default.createDirectory(at: cancelFolder, withIntermediateDirectories: false)
            try original.write(to: cancelSource)
            try ("LUT_3D_SIZE 17\n" + String(repeating: "1 0 0\n", count: 17 * 17 * 17))
                .write(to: cube, atomically: true, encoding: .utf8)
            let store = try EpiczLUTStore.applicationSupport()
            let asset = try store.importCube(from: cube).asset
            let managed = store.rootDirectory.appendingPathComponent("Cubes/\(asset.id.uuidString).cube")
            let lut = EpiczExportPreset.LUT(assetID: asset.id, assetName: asset.name, intensity: 1)
            do {
                try EpiczExportPresetStore.shared.save(
                    EpiczExportPreset(name: name, format: .png, quality: 80,
                                      options: ExportOptions(keepMetadata: false, maxLongEdge: 64), lut: lut)
                )
            } catch {
                try? FileManager.default.removeItem(at: managed)
                throw error
            }
            inspector.cleanup = {
                release.signal()
                EpiczExportPresetUI.debugLUTStore = originalLUTStore
                try? EpiczExportPresetStore.shared.delete(named: name)
                try? FileManager.default.removeItem(at: managed)
                for (key, value) in originalDefaults { defaults.set(value, forKey: key) }
            }
            EpiczExportPresetUI.debugLUTStore = {
                started.signal()
                _ = release.wait(timeout: .now() + 25)
                return store
            }
            defaults.set(0, forKey: "export.format")
            open(url: source)
            let deadline = Date().addingTimeInterval(20)
            let driver = Timer(timeInterval: 0.15, repeats: true) { [weak self] timer in
                guard let self else { return }
                func finish(_ success: Bool, _ reason: String) {
                    timer.invalidate()
                    inspector.cleanup?()
                    T.check(success, reason)
                    exit(T.failures == 0 ? 0 : 1)
                }
                if Date() >= deadline {
                    finish(false, "native Save timed out at \(inspector.phase) (button driver status \(inspector.lastButtonStatus ?? 0))")
                    return
                }
                if inspector.lastButtonStatus == 2 {
                    finish(false, "native Save button driver unavailable or lacks Accessibility access")
                    return
                }
                switch inspector.phase {
                case .open:
                    guard !self.exportableTargets().isEmpty else { return }
                    T.check(self.validateMenuItem(exportItem) && exportButton?.isEnabled == true &&
                            exportButton?.accessibilityLabel() == exportItem.title,
                            "toolbar and menu describe the same single-photo export")
                    self.isProcessing = true
                    self.perform(.exportAs)
                    T.check(!self.validateMenuItem(exportItem) && exportButton?.isEnabled == false && self.exportSavePanel == nil,
                            "an in-flight operation blocks Export Copy from the menu, toolbar and shortcut")
                    self.isProcessing = false
                    T.check(exportButton?.isEnabled == true, "Export Copy becomes available after processing")
                    guard let window = self.view.window else { finish(false, "missing viewer window"); return }
                    let sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled],
                                         backing: .buffered, defer: false)
                    inspector.phase = .checkOtherSheet
                    window.beginSheet(sheet)
                case .checkOtherSheet:
                    guard let window = self.view.window, let sheet = window.attachedSheet else { return }
                    self.perform(.exportAs)
                    T.check(!self.validateMenuItem(exportItem) && exportButton?.isEnabled == false && self.exportSavePanel == nil,
                            "a separate sheet blocks the export menu, toolbar and shortcut")
                    inspector.phase = .openPresets
                    window.endSheet(sheet)
                case .openPresets:
                    guard self.view.window?.attachedSheet == nil else { return }
                    T.check(self.validateMenuItem(exportItem) && exportButton?.isEnabled == true,
                            "ending a separate sheet restores the export menu and toolbar")
                    let action = NSSelectorFromString("showExportPresets:")
                    guard self.responds(to: action), NSApp.sendAction(action, to: self, from: nil) else {
                        finish(false, "explicit Export Presets action is missing"); return
                    }
                    inspector.phase = .selectPreset
                case .selectPreset:
                    guard let panel = self.exportSavePanel, panel.sheetParent != nil,
                          let accessory = self.exportAccessory,
                          let presetButton = inspector.popup(in: accessory.view),
                          let menu = presetButton.menu else { return }
                    T.check(panel.title == SinglePhotoExportPanel.copyTitle && panel.prompt == L10n.t("preset.confirm.export", "导出"),
                            "native single-photo export identifies the copy and the export action")
                    T.check(presetButton.isEnabled && presetButton.window?.firstResponder === presetButton,
                            "explicit single export focuses the named presets menu")
                    menu.delegate?.menuNeedsUpdate?(menu)
                    guard let actions = menu.item(withTitle: name)?.submenu else {
                        finish(false, "preset missing from the native Save panel"); return
                    }
                    actions.performActionForItem(at: 0)
                    inspector.phase = .waitForLookup
                case .waitForLookup:
                    guard started.wait(timeout: .now()) == .success else { return }
                    inspector.phase = .pressPendingSave
                case .pressPendingSave:
                    inspector.press(L10n.t("preset.confirm.export", "导出")) { inspector.phase = .dismissWarning }
                case .dismissWarning:
                    guard self.exportSavePanel != nil else {
                        finish(false, "Save dismissed while the LUT was pending"); return
                    }
                    inspector.press("OK", alertMessage: ExportConfirmationError.pendingLUT.localizedDescription) {
                        T.check([destination, jpegDestination].allSatisfy { !FileManager.default.fileExists(atPath: $0.path) },
                                "native Save rejected a pending LUT and displayed its validation warning")
                        inspector.phase = .pressValidatedSave
                        release.signal()
                    }
                case .pressValidatedSave:
                    guard self.exportSavePanel != nil, self.exportAccessory?.options.selectedLUT == lut else { return }
                    inspector.press(L10n.t("preset.confirm.export", "导出")) { inspector.phase = .readOutput }
                case .readOutput:
                    guard let source = CGImageSourceCreateWithURL(destination as CFURL, nil),
                          let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return }
                    T.check(CGImageSourceGetType(source) as String? == UTType.png.identifier
                            && max(image.width, image.height) == 64 && inspector.hasRedOutput(image),
                            "native Save exported the validated PNG preset at 64 pixels with its LUT")
                    inspector.phase = .openCancel
                case .openCancel:
                    guard self.exportSavePanel == nil, !self.isProcessing else { return }
                    self.open(url: cancelSource)
                    inspector.phase = .checkOrdinaryFocus
                    self.exportAs(nil)
                case .checkOrdinaryFocus:
                    guard let panel = self.exportSavePanel, panel.sheetParent != nil, let accessory = self.exportAccessory,
                          let presetButton = inspector.popup(in: accessory.view) else { return }
                    T.check(presetButton.window?.firstResponder !== presetButton,
                            "ordinary export leaves the presets menu unfocused")
                    let nextFormat = BatchExportUI.exportFormats[0].uti == panel.allowedContentTypes.first ? 1 : 0
                    panel.nameFieldStringValue = ""
                    accessory.popup.selectItem(at: nextFormat)
                    accessory.popup.sendAction(accessory.popup.action, to: accessory.popup.target)
                    T.check(panel.nameFieldStringValue.isEmpty && panel.allowedContentTypes == [BatchExportUI.exportFormats[nextFormat].uti],
                            "changing format leaves an empty export filename empty")
                    inspector.phase = .cancel
                case .cancel:
                    inspector.press("Cancel") { inspector.phase = .verifyCancel }
                case .verifyCancel:
                    guard self.exportSavePanel == nil, !self.isProcessing else { return }
                    let remaining = try? FileManager.default.contentsOfDirectory(atPath: cancelFolder.path)
                    T.check(remaining == [cancelSource.lastPathComponent] && (try? Data(contentsOf: source)) == original
                            && (try? Data(contentsOf: cancelSource)) == original,
                            "native Cancel closed the sheet without writing a file or changing the original")
                    inspector.phase = .checkWatermark
                    self.exportWithWatermark(nil)
                case .checkWatermark:
                    guard let panel = self.exportSavePanel, panel.sheetParent != nil, let accessory = self.exportAccessory else { return }
                    T.check(accessory.options.options.watermark != nil, "the watermark command preselects a watermark in the native export panel")
                    inspector.phase = .openBatch
                    panel.cancel(nil)
                case .openBatch:
                    guard self.exportSavePanel == nil, self.view.window?.attachedSheet == nil else { return }
                    do { try original.write(to: batchSource) }
                    catch { finish(false, "cannot create batch fixture: \(error)"); return }
                    self.open(urls: [cancelSource, batchSource])
                    guard self.exportableTargets().count == 2 else { finish(false, "batch fixtures were not selected"); return }
                    T.check(self.validateMenuItem(exportItem) && exportButton?.accessibilityLabel() == exportItem.title,
                            "opening multiple files updates the toolbar to the batch export title")
                    inspector.phase = .cancelBatch
                    DispatchQueue.main.async {
                        NSApp.sendAction(NSSelectorFromString("showExportPresets:"), to: self, from: nil)
                    }
                case .cancelBatch:
                    guard let window = self.view.window?.attachedSheet, let content = window.contentView,
                          let presetButton = inspector.popup(in: content), let cancel = inspector.cancelButton(in: content) else { return }
                    let focusDeadline = inspector.batchFocusDeadline ?? Date().addingTimeInterval(1)
                    inspector.batchFocusDeadline = focusDeadline
                    guard window.firstResponder === presetButton || Date() >= focusDeadline else { return }
                    let menu = presetButton.menu
                    if let menu { menu.delegate?.menuNeedsUpdate?(menu) }
                    T.check(presetButton.isEnabled && window.firstResponder === presetButton,
                            "explicit batch export focuses the named presets menu")
                    T.check(menu?.item(withTitle: name)?.submenu?.item(at: 0)?.isEnabled == true,
                            "the focused batch menu offers the named preset")
                    T.check(!self.validateMenuItem(exportItem) && exportButton?.isEnabled == false,
                            "batch confirmation disables another export from the same viewer")
                    inspector.phase = .verifyBatchCancel
                    cancel.performClick(nil)
                case .verifyBatchCancel:
                    guard self.view.window?.attachedSheet == nil, !self.isProcessing, self.validateMenuItem(exportItem) else { return }
                    let remaining = try? FileManager.default.contentsOfDirectory(atPath: cancelFolder.path)
                    T.check(remaining.map(Set.init) == Set([cancelSource.lastPathComponent, batchSource.lastPathComponent]),
                            "batch Cancel closes the existing export panel without writing output")
                    WatermarkMemory.remember(nil, key: WatermarkMemory.exportKey)
                    let savedHandler = BatchExportUI.debugBatchHandler
                    defer { BatchExportUI.debugBatchHandler = savedHandler }
                    var watermarks: [Bool] = []
                    BatchExportUI.debugBatchHandler = { _, _, accessory in
                        watermarks.append(accessory.options.options.watermark != nil)
                        return nil
                    }
                    self.exportWithWatermark(nil)
                    self.exportAs(nil)
                    finish(watermarks == [true, false] && !self.isProcessing && self.validateMenuItem(exportItem),
                           "cancelling batch watermark export leaves the next ordinary batch without a watermark")
                }
            }
            RunLoop.main.add(driver, forMode: .common)
            RunLoop.main.add(driver, forMode: .modalPanel)
        } catch {
            inspector.cleanup?()
            T.check(false, "native Save fixtures: \(error)")
            exit(1)
        }
    }

    /// 文件部分 + 看图界面部分（真的弹出 ⌘S 面板，改选项看预计大小变；把两个面板渲染成图）
    func runExportOptionsTest(outDir: String, raw: String?) {
        typealias T = ExportSelfTest
        let work = URL(fileURLWithPath: outDir)
        let lang = Bundle.main.preferredLocalizations.first ?? "?"
        if CommandLine.arguments.contains("--location-only") {
            do { try T.runLocationTests(work: work) }
            catch { T.check(false, "location fixtures: \(error)") }
            finishExportTest()
            return
        }
        if CommandLine.arguments.contains("--destination-only") {
            guard let source = T.runDestinationTests(work: work) else { finishExportTest(); return }
            let tag = "Export Test"
            let options = ExportOptions(keepMetadata: false, maxLongEdge: 64)
            runExport(sourceURL: source, turns: 0, destURL: source, uti: "public.jpeg", quality: 85,
                      options: options, currentBytes: 0, tags: [tag]) { message in
                let conflict = L10n.t("exp.destinationIsOriginal", "导出位置指向原图。请选择其他文件名或文件夹。")
                T.check(message.contains(conflict) && !Marks.readTags(source).contains(tag),
                        "background export explains the conflict and leaves original tags untouched")
                let copy = source.deletingLastPathComponent().appendingPathComponent("tagged-copy.jpg")
                try? Data("previous export".utf8).write(to: copy)
                self.runExport(sourceURL: source, turns: 0, destURL: copy, uti: "public.jpeg", quality: 85,
                               options: options, currentBytes: 0, tags: [tag]) { _ in
                    T.check(Marks.readTags(copy).contains(tag), "confirmed replacement applies tags to the exported copy")
                    self.finishExportTest()
                }
            }
            return
        }
        T.runFiles(work: work.appendingPathComponent("files"), raw: raw.map { URL(fileURLWithPath: $0) })

        // 看图界面：照片放进自己的文件夹
        let fm = FileManager.default
        let dir = work.appendingPathComponent("viewer")
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        T.makeSource(dir.appendingPathComponent("p3.jpg"))
        T.makeSource(dir.appendingPathComponent("q.jpg"), p3: false)
        open(url: dir.appendingPathComponent("p3.jpg"))
        let shots = work.appendingPathComponent("shots")
        try? fm.createDirectory(at: shots, withIntermediateDirectories: true)
        let defaults = UserDefaults.standard
        // 自测会改这些记住的选项：先存下原来的值，结束时还原，不留下痕迹
        let keys = ["export.keepMeta", "export.stripGPS", "export.longEdgeOn", "export.longEdge",
                    "export.sizeOn", "export.sizeMB", "export.sizeBytes", "export.srgb",
                    "export.format", "export.quality", "batch.format", "batch.quality"]
        Self.savedExportDefaults = keys.map { ($0, defaults.object(forKey: $0)) }
        for k in keys { defaults.removeObject(forKey: k) }
        /// 抓一个窗口（保存面板 sheet 或对话框）本身的样子；系统允许应用抓自己的窗口
        func render(_ w: NSWindow?, _ name: String) {
            // 对话框直接按窗口号抓；保存面板是 sheet，按窗口号抓只有空壳，改画附件窗口自己的内容（本进程里画，不碰屏幕）
            let sheet = w?.sheetParent != nil
            if sheet {
                let ok = WatermarkSelfTest.shootView(self.exportAccessory?.view.window?.contentView ?? self.exportAccessory?.view, shots.appendingPathComponent("\(name)-\(lang).png"))
                if !ok { T.check(false, "screenshot \(name) failed") }
                return
            }
            guard let w, let img = CGWindowListCreateImage(.null, .optionIncludingWindow, CGWindowID(w.windowNumber), [.boundsIgnoreFraming, .bestResolution]) else {
                T.check(false, "screenshot \(name) failed"); return
            }
            let rep = NSBitmapImageRep(cgImage: img)
            try? rep.representation(using: .png, properties: [:])?.write(to: shots.appendingPathComponent("\(name)-\(lang).png"))
        }
        var estDefault = "", estLimits = ""
        func wait(_ s: Double, _ f: @escaping () -> Void) { DispatchQueue.main.asyncAfter(deadline: .now() + s, execute: f) }
        wait(1.0) {
            self.exportAs(nil)
            wait(2.0) {
                guard let acc = self.exportAccessory else { T.check(false, "ui: ⌘S accessory did not appear"); self.finishExportTest(); return }
                let plain = self.exportEstimateLabel?.stringValue ?? ""
                estDefault = plain
                T.check(plain.contains("MB") || plain.contains("KB"), "ui estimate (defaults): \(plain)")
                T.check(acc.options.options == ExportOptions(), "ui: first-run defaults = keep metadata on, GPS strip off, no limits, sRGB off")
                // 打开「长边」和「文件不超过」，看预计大小跟着变
                let before = plain
                self.setExportUI(acc, long: 800, megabytes: 0.15, srgb: true, strip: true)
                wait(2.5) {
                    let after = self.exportEstimateLabel?.stringValue ?? ""
                    estLimits = after
                    T.check(after != before && after.contains("KB"), "ui estimate follows options: '\(before)' -> '\(after)'")
                    // 切到 PNG：「文件不超过」禁用
                    acc.popup.selectItem(at: 1)
                    acc.popup.sendAction(acc.popup.action, to: acc.popup.target)
                    wait(1.5) {
                        T.check(acc.options.options.maxBytes == nil, "ui: PNG disables the size limit")
                        acc.popup.selectItem(at: 0)
                        acc.popup.sendAction(acc.popup.action, to: acc.popup.target)
                        // 保存：真的点「导出」，写到工作文件夹，记住选项
                        let dest = dir.appendingPathComponent("p3-compressed.jpg")
                        if let p = self.exportSavePanel { p.sheetParent?.endSheet(p, returnCode: .OK) }
                        wait(3.0) {
                            let saved = ExportOptions.saved
                            T.check(saved.maxLongEdge == 800 && saved.toSRGB && saved.stripGPS && saved.maxBytes != nil, "ui: options remembered \(saved)")
                            let e = T.exif(dest)
                            T.check(FileManager.default.fileExists(atPath: dest.path) && T.bytes(dest) <= 157_287 && max(T.size(dest).0, T.size(dest).1) <= 800 && !T.has(e, "GPSLatitude") && T.val(e, "Make") == "TESTCAM"
                                    && T.profile(e).contains("sRGB"), "ui: exported file via the real panel: \(T.bytes(dest)) bytes \(T.size(dest)) \(T.profile(e)) gps=\(T.has(e, "GPSLatitude"))")
                            // 批量对话框
                            let (alert, bacc) = self.debugBatchAlert()
                            alert.layout()
                            T.check(alert.informativeText.contains("\(self.folder.count)") && self.folder.count >= 2, "ui: batch dialog states the count: '\(alert.informativeText)'")
                            T.check((try? bacc.settings.options) == saved, "ui: batch dialog starts from remembered options")
                            // ⌘S 面板的附件：三种状态各截一张（放进一个普通窗口里抓；保存面板本身是 sheet，抓不到）
                            func shootAccessory(_ o: ExportOptions, _ format: Int, _ estimate: String, _ name: String, _ next: @escaping () -> Void) {
                                ExportOptions.saved = o
                                let a = ExportAccessory(formats: ["JPEG", "PNG", "HEIC"], formatIndex: format, quality: 85) {}
                                a.options.isPNG = format == 1
                                a.slider.isEnabled = format != 1
                                a.estimateLabel.stringValue = estimate
                                let pad: CGFloat = 20
                                let box = NSView(frame: NSRect(x: 0, y: 0, width: a.view.frame.width + 2 * pad, height: a.view.frame.height + 2 * pad))
                                a.view.frame.origin = NSPoint(x: pad, y: pad)
                                box.addSubview(a.view)
                                let win = NSWindow(contentRect: box.frame, styleMask: [.titled], backing: .buffered, defer: false)
                                win.contentView = box
                                win.center()
                                win.makeKeyAndOrderFront(nil)
                                wait(0.8) { render(win, name); win.orderOut(nil); next() }
                            }
                            let defaults0 = ExportOptions()
                            let limits = ExportOptions(keepMetadata: true, stripGPS: true, maxLongEdge: 2048, maxBytes: 2 * 1_048_576, toSRGB: true)
                            shootAccessory(defaults0, 0, estDefault, "export-panel-default") {
                                shootAccessory(limits, 0, estLimits, "export-panel-limits") {
                                    shootAccessory(limits, 1, estLimits, "export-panel-png") {
                                        ExportOptions.saved = saved
                                        self.shootBatch(alert, bacc, "batch-dialog", render, wait)
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private func shootBatch(_ alert: NSAlert, _ bacc: BatchAccessory, _ name: String, _ render: @escaping (NSWindow?, String) -> Void,
                            _ wait: @escaping (Double, @escaping () -> Void) -> Void) {
        alert.window.center()
        alert.window.makeKeyAndOrderFront(nil)
        wait(1.0) {
            render(alert.window, name)
            alert.window.orderOut(nil)
            self.finishExportTest()
        }
    }

    private func setExportUI(_ acc: ExportAccessory, long: Int, megabytes: Double, srgb: Bool, strip: Bool) {
        acc.options.debugSet(long: long, megabytes: megabytes, srgb: srgb, strip: strip)
        acc.options.onChange?()
    }

    private static var savedExportDefaults: [(String, Any?)] = []

    private func finishExportTest() {
        typealias T = ExportSelfTest
        for (k, v) in Self.savedExportDefaults { if let v { UserDefaults.standard.set(v, forKey: k) } else { UserDefaults.standard.removeObject(forKey: k) } }
        UserDefaults.standard.synchronize()
        print("EXPORTTEST summary checks=\(T.checks) failures=\(T.failures) lang=\(Bundle.main.preferredLocalizations.first ?? "?")")
        fflush(stdout)
        exit(T.failures == 0 ? 0 : 1)
    }
}
#endif
