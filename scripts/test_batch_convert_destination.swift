import CoreGraphics
import Foundation
import ImageIO

@main
struct BatchConvertDestinationTests {
    static func main() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("epicz-batch-test-\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let source = root.appendingPathComponent("source.jpg")
        let image = try makeImage()
        guard ImageExporter.write(image, to: source, uti: "public.jpeg", quality: 1) != nil else {
            throw CocoaError(.fileWriteUnknown)
        }
        let original = try Data(contentsOf: source)
        let otherFile = Data("File created by another writer".utf8)
        var failures = 0
        var checks = 0
        func check(_ passed: Bool, _ message: String) {
            checks += 1
            if !passed { failures += 1 }
            print("BATCHDEST \(passed ? "ok" : "FAIL") \(message)")
        }

        for cancelAtPublish in [false, true] {
            let output = root.appendingPathComponent(cancelAtPublish ? "cancelled" : "continued")
            let target = output.appendingPathComponent(source.lastPathComponent)
            let settings = BatchConvert.Settings(uti: "public.jpeg", ext: "jpg", quality: 70,
                                                 options: ExportOptions(), outDir: output, forceReencode: true)
            var injected = false
            var injectionError: Error?
            let result = BatchConvert.run([source], settings: settings, isCancelled: {
                if !injected, injectionError == nil,
                   let entries = try? fm.contentsOfDirectory(atPath: output.path), !entries.isEmpty {
                    do {
                        try otherFile.write(to: target, options: .atomic)
                        injected = true
                    } catch {
                        injectionError = error
                    }
                }
                return injected && cancelAtPublish
            })
            let entries = try fm.contentsOfDirectory(atPath: output.path)
            let expected = cancelAtPublish ? ["source.jpg"] : ["source.jpg", "source 2.jpg"]
            let preserved = (try? Data(contentsOf: target)) == otherFile
            check(injected && injectionError == nil && preserved && Set(entries) == Set(expected),
                  cancelAtPublish ? "cancellation preserves the competing file and cleans up private staging"
                  : "publication preserves the competing file and chooses the next name")
            check(result.failed == 0 && result.cancelled == cancelAtPublish
                  && result.outputs.map(\.lastPathComponent) == (cancelAtPublish ? [] : ["source 2.jpg"]),
                  cancelAtPublish ? "cancelled publication reports no output" : "successful publication reports the numbered output")
        }

        for cancelAfterMove in [false, true] {
            let output = root.appendingPathComponent("move-\(cancelAfterMove)")
            let moved = root.appendingPathComponent("moved-\(cancelAfterMove)")
            let replacement = output.appendingPathComponent(source.lastPathComponent)
            let settings = BatchConvert.Settings(uti: "public.jpeg", ext: "jpg", quality: 70,
                                                 options: ExportOptions(), outDir: output, forceReencode: true)
            var swapped = false
            var swapError: Error?
            let result = BatchConvert.run([source], settings: settings, isCancelled: {
                if !swapped, swapError == nil,
                   let entries = try? fm.contentsOfDirectory(atPath: output.path), !entries.isEmpty {
                    do {
                        try fm.moveItem(at: output, to: moved)
                        try fm.createDirectory(at: output, withIntermediateDirectories: false)
                        try otherFile.write(to: replacement)
                        swapped = true
                    } catch {
                        swapError = error
                    }
                }
                return swapped && cancelAfterMove
            })
            let movedEntries = try? fm.contentsOfDirectory(atPath: moved.path)
            check(swapped && swapError == nil && movedEntries == [] && (try? Data(contentsOf: replacement)) == otherFile
                  && result.outputs.isEmpty && result.converted == 0 && result.failed == (cancelAfterMove ? 0 : 1)
                  && result.cancelled == cancelAfterMove,
                  "directory moved after opening, cancelled=\(cancelAfterMove): preserves replacement and clears staging (converted=\(result.converted), failed=\(result.failed), moved entries=\(movedEntries ?? []))")
        }

        let second = root.appendingPathComponent("second.jpg")
        try fm.copyItem(at: source, to: second)
        let batchOutput = root.appendingPathComponent("batch-output")
        let movedBatchOutput = root.appendingPathComponent("batch-output-moved")
        let replacementTarget = batchOutput.appendingPathComponent(second.lastPathComponent)
        let batchSettings = BatchConvert.Settings(uti: "public.jpeg", ext: "jpg", quality: 70,
                                                  options: ExportOptions(maxLongEdge: 32), outDir: batchOutput)
        var batchSwapError: Error?
        let movedBatch = BatchConvert.run([source, second], settings: batchSettings, progress: { completed in
            guard completed == 1 else { return }
            do {
                try fm.moveItem(at: batchOutput, to: movedBatchOutput)
                try fm.createDirectory(at: batchOutput, withIntermediateDirectories: false)
                try otherFile.write(to: replacementTarget)
            } catch {
                batchSwapError = error
            }
        })
        let oldBatchEntries = try? fm.contentsOfDirectory(atPath: movedBatchOutput.path)
        let newBatchEntries = try? fm.contentsOfDirectory(atPath: batchOutput.path)
        check(batchSwapError == nil && movedBatch.converted == 1 && movedBatch.failed == 1
              && movedBatch.outputs.isEmpty
              && movedBatch.failedNames == [second.lastPathComponent] && oldBatchEntries == [source.lastPathComponent]
              && newBatchEntries == [second.lastPathComponent] && (try? Data(contentsOf: replacementTarget)) == otherFile,
              "directory replacement between items fails the second item (converted=\(movedBatch.converted), failed=\(movedBatch.failed))")

        let finalOutput = root.appendingPathComponent("final-output")
        let movedFinalOutput = root.appendingPathComponent("final-output-moved")
        let finalTarget = finalOutput.appendingPathComponent(source.lastPathComponent)
        var finalSettings = batchSettings
        finalSettings.outDir = finalOutput
        var published: Data?
        var finalSwapError: Error?
        let finalResult = BatchConvert.run([source], settings: finalSettings, progress: { completed in
            guard completed == 1 else { return }
            do {
                published = try Data(contentsOf: finalTarget)
                try fm.moveItem(at: finalOutput, to: movedFinalOutput)
                try fm.createDirectory(at: finalOutput, withIntermediateDirectories: false)
                try otherFile.write(to: finalTarget)
            } catch {
                finalSwapError = error
            }
        })
        let retained = movedFinalOutput.appendingPathComponent(source.lastPathComponent)
        let warning = L10n.t("bc.sum.outputDirectoryChanged", "输出文件夹在批量处理期间发生变化，无法核实输出位置。")
        check(finalSwapError == nil && published?.isEmpty == false && (try? Data(contentsOf: retained)) == published
              && (try? Data(contentsOf: finalTarget)) == otherFile && finalResult.converted == 1
              && finalResult.failed == 0 && finalResult.outputDirectoryChanged && finalResult.outputs.isEmpty
              && BatchConvert.message(finalResult, limit: nil).contains(warning)
              && BatchConvert.message(finalResult, limit: nil, exported: true).contains(warning),
              "directory move after the last publication warns and preserves both files")

        if ProcessInfo.processInfo.environment["EPICZ_TEST_FORCE_LINK_FALLBACK"] == "1" {
            let output = root.appendingPathComponent("cancel-fallback")
            let settings = BatchConvert.Settings(uti: "public.jpeg", ext: "jpg", quality: 70,
                                                 options: ExportOptions(), outDir: output, forceReencode: true)
            var publicationChecks = 0
            let result = BatchConvert.run([source], settings: settings, isCancelled: {
                if let entries = try? fm.contentsOfDirectory(atPath: output.path), !entries.isEmpty {
                    publicationChecks += 1
                }
                return publicationChecks == 2
            })
            let entries = try fm.contentsOfDirectory(atPath: output.path)
            check(result.cancelled && result.failed == 0 && result.outputs.isEmpty && entries.isEmpty,
                  "cancellation between exclusive rename and hard-link fallback leaves no output")
        }

        let existing = root.appendingPathComponent("copy")
        try fm.createDirectory(at: existing, withIntermediateDirectories: false)
        let existingTarget = existing.appendingPathComponent("source.jpg")
        try otherFile.write(to: existingTarget)
        let copySettings = BatchConvert.Settings(uti: "public.jpeg", ext: "jpg", quality: 70,
                                                 options: ExportOptions(), outDir: existing, alwaysWrite: true)
        let copy = BatchConvert.run([source], settings: copySettings)
        check(copy.converted == 1 && copy.outputs.first?.lastPathComponent == "source 2.jpg"
              && copy.outputs.first.flatMap { try? Data(contentsOf: $0) } == original
              && (try? Data(contentsOf: existingTarget)) == otherFile, "byte-for-byte copy retains normal collision numbering")
        check((try? Data(contentsOf: source)) == original, "original bytes are unchanged")

        let place = "Fixture City"
        let copyright = "Fixture Copyright"
        let cityKey = kCGImagePropertyIPTCCity as String
        let copyrightKey = kCGImagePropertyIPTCCopyrightNotice as String
        let locations = ["iptc-location", "xmp-location"]
        for fixture in locations {
            let inputURL = root.appendingPathComponent("\(fixture).jpg")
            guard let writer = CGImageDestinationCreateWithURL(inputURL as CFURL, "public.jpeg" as CFString, 1, nil) else {
                throw CocoaError(.fileWriteUnknown)
            }
            var iptc = [copyrightKey: copyright]
            let locationPath = "Iptc4xmpExt:LocationShown"
            if fixture == "iptc-location" {
                iptc[cityKey] = place
                CGImageDestinationAddImage(writer, image, [kCGImagePropertyIPTCDictionary: iptc] as CFDictionary)
            } else {
                let packet = """
                <x:xmpmeta xmlns:x="adobe:ns:meta/">
                <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
                  <rdf:Description rdf:about="" xmlns:Iptc4xmpExt="http://iptc.org/std/Iptc4xmpExt/2008-02-29/"
                      xmlns:dc="http://purl.org/dc/elements/1.1/">
                    <Iptc4xmpExt:LocationShown><rdf:Bag><rdf:li rdf:parseType="Resource">
                      <Iptc4xmpExt:City>\(place)</Iptc4xmpExt:City>
                    </rdf:li></rdf:Bag></Iptc4xmpExt:LocationShown>
                    <dc:rights><rdf:Alt><rdf:li xml:lang="x-default">\(copyright)</rdf:li></rdf:Alt></dc:rights>
                  </rdf:Description>
                </rdf:RDF>
                </x:xmpmeta>
                """
                guard let metadata = CGImageMetadataCreateFromXMPData(Data(packet.utf8) as CFData) else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                CGImageDestinationAddImageAndMetadata(writer, image, metadata,
                                                      [kCGImagePropertyIPTCDictionary: iptc] as CFDictionary)
            }
            guard CGImageDestinationFinalize(writer),
                  let input = CGImageSourceCreateWithURL(inputURL as CFURL, nil),
                  let inputProps = CGImageSourceCopyPropertiesAtIndex(input, 0, nil) as? [String: Any]
            else { throw CocoaError(.fileReadCorruptFile) }
            let inputIPTC = inputProps[kCGImagePropertyIPTCDictionary as String] as? [String: Any]
            let hasXMP = CGImageSourceCopyMetadataAtIndex(input, 0, nil).flatMap {
                CGImageMetadataCopyTagWithPath($0, nil, locationPath as CFString)
            } != nil
            check(inputProps[kCGImagePropertyGPSDictionary as String] == nil && inputIPTC?[copyrightKey] as? String == copyright
                  && (fixture == "iptc-location" ? inputIPTC?[cityKey] as? String == place : hasXMP && inputIPTC?[cityKey] == nil),
                  "\(fixture) fixture contains a textual location without GPS and a copyright")
            let inputBytes = try Data(contentsOf: inputURL)
            for alwaysWrite in [false, true] {
                let output = root.appendingPathComponent("\(fixture)-always-write-\(alwaysWrite)")
                let settings = BatchConvert.Settings(uti: "public.jpeg", ext: "jpg", quality: 70,
                                                     options: ExportOptions(stripGPS: true), outDir: output,
                                                     alwaysWrite: alwaysWrite)
                let result = BatchConvert.run([inputURL], settings: settings)
                let exported = result.outputs.first.flatMap { CGImageSourceCreateWithURL($0 as CFURL, nil) }
                let props = exported.flatMap { CGImageSourceCopyPropertiesAtIndex($0, 0, nil) } as? [String: Any]
                let outputIPTC = props?[kCGImagePropertyIPTCDictionary as String] as? [String: Any]
                let outputMeta = exported.flatMap { CGImageSourceCopyMetadataAtIndex($0, 0, nil) }
                let retainsXMP = outputMeta.flatMap {
                    CGImageMetadataCopyTagWithPath($0, nil, locationPath as CFString)
                } != nil
                let outputBytes = result.outputs.first.flatMap { try? Data(contentsOf: $0) }
                check(result.converted == 1 && result.skipped == 0 && result.failed == 0 && outputBytes != inputBytes
                      && outputIPTC?[cityKey] == nil && !retainsXMP
                      && outputIPTC?[copyrightKey] as? String == copyright
                      && (try? Data(contentsOf: inputURL)) == inputBytes,
                      "\(fixture), alwaysWrite=\(alwaysWrite): writes a clean copy and preserves copyright and original (converted=\(result.converted), skipped=\(result.skipped), copied=\(outputBytes == inputBytes))")
            }
        }

        let cleanOutput = root.appendingPathComponent("clean-location")
        var cleanSettings = BatchConvert.Settings(uti: "public.jpeg", ext: "jpg", quality: 70,
                                                  options: ExportOptions(stripGPS: true), outDir: cleanOutput)
        let cleanSkip = BatchConvert.run([source], settings: cleanSettings)
        check(cleanSkip.skipped == 1 && cleanSkip.outputs.isEmpty, "same-format clean JPEG still skips with Remove location")
        cleanSettings.alwaysWrite = true
        let cleanCopy = BatchConvert.run([source], settings: cleanSettings)
        check(cleanCopy.converted == 1 && cleanCopy.outputs.first.flatMap { try? Data(contentsOf: $0) } == original,
              "alwaysWrite still copies clean JPEG bytes with Remove location")

        let heic = root.appendingPathComponent("two-images.heic")
        guard let encoder = CGImageDestinationCreateWithURL(heic as CFURL, "public.heic" as CFString, 2, nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        CGImageDestinationAddImage(encoder, image, nil)
        CGImageDestinationAddImage(encoder, try makeImage(red: 0.8), nil)
        guard CGImageDestinationFinalize(encoder),
              let input = CGImageSourceCreateWithURL(heic as CFURL, nil),
              CGImageSourceGetType(input) as String? == "public.heic", CGImageSourceGetCount(input) == 2 else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let heicBytes = try Data(contentsOf: heic)
        let heicOutput = root.appendingPathComponent("heic-output")
        var heicSettings = BatchConvert.Settings(uti: "public.heic", ext: "heic", quality: 44,
                                                 options: ExportOptions(), outDir: heicOutput)
        let ordinaryHEIC = BatchConvert.run([heic], settings: heicSettings)
        check(ordinaryHEIC.skipped == 1 && ordinaryHEIC.outputs.isEmpty, "ordinary same-format conversion still skips HEIC")
        for (label, options) in [("long edge", ExportOptions(maxLongEdge: 32)), ("byte limit", ExportOptions(maxBytes: 1))] {
            var limited = heicSettings
            limited.options = options
            limited.outDir = root.appendingPathComponent("heic-\(label)")
            let result = BatchConvert.run([heic], settings: limited)
            let imageCount = result.outputs.first.flatMap { CGImageSourceCreateWithURL($0 as CFURL, nil) }.map(CGImageSourceGetCount)
            let entries = try fm.contentsOfDirectory(atPath: limited.outDir.path)
            check(result.converted == 0 && result.failed == 0 && result.skippedMultiImageHEIC == 1 && result.outputs.isEmpty
                  && entries.isEmpty && (try? Data(contentsOf: heic)) == heicBytes,
                  "multi-image HEIC with \(label) leaves source and output intact (written image count=\(imageCount ?? 0))")
        }
        heicSettings.forceReencode = true
        let presetHEIC = BatchConvert.run([heic], settings: heicSettings)
        if let unexpected = presetHEIC.outputs.first,
           let exported = CGImageSourceCreateWithURL(unexpected as CFURL, nil) {
            print("BATCHDEST multi-image HEIC output image count=\(CGImageSourceGetCount(exported))")
        }
        let heicOutputEntries = try fm.contentsOfDirectory(atPath: heicOutput.path)
        check(presetHEIC.converted == 0 && presetHEIC.failed == 0 && presetHEIC.skippedMultiImageHEIC == 1 && presetHEIC.outputs.isEmpty
              && heicOutputEntries.isEmpty
              && (try? Data(contentsOf: heic)) == heicBytes, "quality-only recompression leaves the two-image HEIC intact without a flattened output")

        let singleHEIC = root.appendingPathComponent("single-image.heic")
        guard ImageExporter.write(image, to: singleHEIC, uti: "public.heic", quality: 1) != nil else {
            throw CocoaError(.fileWriteUnknown)
        }
        let single = BatchConvert.run([singleHEIC], settings: heicSettings)
        check(single.converted == 1 && single.failed == 0
              && single.outputs.first?.lastPathComponent == singleHEIC.lastPathComponent,
              "quality-only recompression still writes single-image HEIC")

        let singleBytes = try Data(contentsOf: singleHEIC)
        let oldSingle = root.appendingPathComponent("moved-single.heic")
        var sourceSwap = heicSettings
        sourceSwap.forceReencode = false
        sourceSwap.options = ExportOptions(maxLongEdge: 32)
        sourceSwap.outDir = root.appendingPathComponent("replaced-source-output")
        var sourceSwapError: Error?
        sourceSwap.outputName = { url, _ in
            do {
                try fm.moveItem(at: url, to: oldSingle)
                try heicBytes.write(to: url, options: .atomic)
            } catch {
                sourceSwapError = error
            }
            return url.deletingPathExtension().lastPathComponent
        }
        let replacedSource = BatchConvert.run([singleHEIC], settings: sourceSwap)
        let replacedOutputEntries = try fm.contentsOfDirectory(atPath: sourceSwap.outDir.path)
        let replacedImageCount = replacedSource.outputs.first
            .flatMap { CGImageSourceCreateWithURL($0 as CFURL, nil) }.map(CGImageSourceGetCount)
        check(sourceSwapError == nil && replacedSource.converted == 0 && replacedSource.failed == 1
              && replacedSource.failedNames == [singleHEIC.lastPathComponent] && replacedSource.outputs.isEmpty
              && replacedOutputEntries.isEmpty && (try? Data(contentsOf: oldSingle)) == singleBytes
              && (try? Data(contentsOf: singleHEIC)) == heicBytes,
              "source replaced after HEIC check fails without dropping frames (written image count=\(replacedImageCount ?? 0))")
        print("BATCHDEST summary checks=\(checks) failures=\(failures)")
        if failures != 0 { exit(1) }
    }

    private static func makeImage(red: CGFloat = 0.2) throws -> CGImage {
        guard let context = CGContext(data: nil, width: 64, height: 64, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
            throw CocoaError(.fileWriteUnknown)
        }
        context.setFillColor(red: red, green: 0.4, blue: 0.6, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
        guard let image = context.makeImage() else { throw CocoaError(.fileWriteUnknown) }
        return image
    }
}
