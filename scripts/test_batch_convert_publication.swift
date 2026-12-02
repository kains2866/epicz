import CoreGraphics
import Foundation
import ImageIO

@main
struct BatchConvertPublicationTests {
    static func main() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("epicz-publication-test-\(UUID().uuidString)")
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: root) }
        let source = root.appendingPathComponent("source.jpg")
        let image = try makeImage()
        guard ImageExporter.write(image, to: source, uti: "public.jpeg", quality: 1) != nil else {
            throw CocoaError(.fileWriteUnknown)
        }
        let original = try Data(contentsOf: source)
        let otherFile = Data("Competing file".utf8)
        var failures = 0
        var checks = 0
        func check(_ passed: Bool, _ message: String) {
            checks += 1
            if !passed { failures += 1 }
            print("BATCHPUB \(passed ? "ok" : "FAIL") \(message)")
        }
        func settings(_ output: URL, options: ExportOptions = ExportOptions(maxLongEdge: 32)) -> BatchConvert.Settings {
            BatchConvert.Settings(uti: "public.jpeg", ext: "jpg", quality: 70, options: options, outDir: output)
        }

        for moveDirectory in [false, true] {
            for cancel in [false, true] {
                let output = root.appendingPathComponent("move-\(moveDirectory)-cancel-\(cancel)")
                let moved = root.appendingPathComponent("old-\(output.lastPathComponent)")
                let replacement = output.appendingPathComponent(source.lastPathComponent)
                var changed = false
                var changeError: Error?
                let result = BatchConvert.run([source], settings: settings(output), isCancelled: {
                    if !changed, changeError == nil,
                       let entries = try? files.contentsOfDirectory(atPath: output.path), !entries.isEmpty {
                        do {
                            if moveDirectory {
                                try files.moveItem(at: output, to: moved)
                                try files.createDirectory(at: output, withIntermediateDirectories: false)
                            }
                            try otherFile.write(to: replacement, options: .atomic)
                            changed = true
                        } catch {
                            changeError = error
                        }
                    }
                    return changed && cancel
                })
                let expected = !cancel && !moveDirectory ? ["source 2.jpg"] : []
                let outputEntries = try files.contentsOfDirectory(atPath: output.path)
                check(changed && changeError == nil && (try? Data(contentsOf: replacement)) == otherFile
                      && (!moveDirectory || (try? files.contentsOfDirectory(atPath: moved.path)) == [])
                      && Set(outputEntries) == Set([source.lastPathComponent] + expected)
                      && result.outputs.map(\.lastPathComponent) == expected && result.converted == expected.count
                      && result.failed == (moveDirectory && !cancel ? 1 : 0) && result.cancelled == cancel,
                      "competing file survives with correct accounting (move=\(moveDirectory), cancel=\(cancel))")
            }
        }

        let second = root.appendingPathComponent("second.jpg")
        try files.copyItem(at: source, to: second)
        let batchOutput = root.appendingPathComponent("batch-output")
        let movedBatchOutput = root.appendingPathComponent("batch-output-moved")
        let replacementTarget = batchOutput.appendingPathComponent(second.lastPathComponent)
        var batchSwapError: Error?
        let movedBatch = BatchConvert.run([source, second], settings: settings(batchOutput), progress: { completed in
            guard completed == 1 else { return }
            do {
                try files.moveItem(at: batchOutput, to: movedBatchOutput)
                try files.createDirectory(at: batchOutput, withIntermediateDirectories: false)
                try otherFile.write(to: replacementTarget)
            } catch {
                batchSwapError = error
            }
        })
        check(batchSwapError == nil && movedBatch.converted == 1 && movedBatch.failed == 1
              && movedBatch.outputs.isEmpty && movedBatch.failedNames == [second.lastPathComponent]
              && (try? files.contentsOfDirectory(atPath: movedBatchOutput.path)) == [source.lastPathComponent]
              && (try? files.contentsOfDirectory(atPath: batchOutput.path)) == [second.lastPathComponent]
              && (try? Data(contentsOf: replacementTarget)) == otherFile,
              "directory replacement between items fails remaining work and suppresses stale result paths")

        let finalOutput = root.appendingPathComponent("final-output")
        let movedFinalOutput = root.appendingPathComponent("final-output-moved")
        let finalTarget = finalOutput.appendingPathComponent(source.lastPathComponent)
        var published: Data?
        var finalSwapError: Error?
        let finalResult = BatchConvert.run([source], settings: settings(finalOutput), progress: { completed in
            guard completed == 1 else { return }
            do {
                published = try Data(contentsOf: finalTarget)
                try files.moveItem(at: finalOutput, to: movedFinalOutput)
                try files.createDirectory(at: finalOutput, withIntermediateDirectories: false)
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
            var publicationChecks = 0
            let result = BatchConvert.run([source], settings: settings(output), isCancelled: {
                if let entries = try? files.contentsOfDirectory(atPath: output.path), !entries.isEmpty {
                    publicationChecks += 1
                }
                return publicationChecks == 2
            })
            let entries = try files.contentsOfDirectory(atPath: output.path)
            check(result.cancelled && result.failed == 0 && result.outputs.isEmpty && entries.isEmpty,
                  "cancellation before hard-link fallback leaves no output")
        }

        let copyDirectory = root.appendingPathComponent("copy")
        try files.createDirectory(at: copyDirectory, withIntermediateDirectories: false)
        let existing = copyDirectory.appendingPathComponent(source.lastPathComponent)
        try otherFile.write(to: existing)
        var copying = settings(copyDirectory, options: ExportOptions())
        copying.alwaysWrite = true
        let copy = BatchConvert.run([source], settings: copying)
        check(copy.converted == 1 && copy.outputs.first?.lastPathComponent == "source 2.jpg"
              && copy.outputs.first.flatMap { try? Data(contentsOf: $0) } == original
              && (try? Data(contentsOf: existing)) == otherFile && (try? Data(contentsOf: source)) == original,
              "unchanged input copies byte-for-byte with safe name numbering")

        let heic = root.appendingPathComponent("two-images.heic")
        guard let writer = CGImageDestinationCreateWithURL(heic as CFURL, "public.heic" as CFString, 2, nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        CGImageDestinationAddImage(writer, image, nil)
        CGImageDestinationAddImage(writer, try makeImage(red: 0.8), nil)
        guard CGImageDestinationFinalize(writer),
              let input = CGImageSourceCreateWithURL(heic as CFURL, nil),
              CGImageSourceGetType(input) as String? == "public.heic", CGImageSourceGetCount(input) == 2 else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let heicBytes = try Data(contentsOf: heic)
        var heicSettings = BatchConvert.Settings(uti: "public.heic", ext: "heic", quality: 70,
                                                 options: ExportOptions(), outDir: root.appendingPathComponent("heic"))
        let ordinary = BatchConvert.run([heic], settings: heicSettings)
        check(ordinary.skipped == 1 && ordinary.outputs.isEmpty, "unchanged multi-image HEIC still takes the ordinary skip path")
        for (name, options) in [("long-edge", ExportOptions(maxLongEdge: 32)), ("byte-limit", ExportOptions(maxBytes: 1))] {
            heicSettings.options = options
            heicSettings.outDir = root.appendingPathComponent(name)
            let result = BatchConvert.run([heic], settings: heicSettings)
            let entries = try files.contentsOfDirectory(atPath: heicSettings.outDir.path)
            check(result.converted == 0 && result.failed == 0 && result.skippedMultiImageHEIC == 1
                  && result.outputs.isEmpty && entries.isEmpty && (try? Data(contentsOf: heic)) == heicBytes,
                  "multi-image HEIC remains intact with \(name)")
        }
        let jpegSettings = settings(root.appendingPathComponent("heic-to-jpeg"), options: ExportOptions())
        let jpeg = BatchConvert.run([heic], settings: jpegSettings)
        check(jpeg.skippedMultiImageHEIC == 1 && jpeg.outputs.isEmpty, "HEIC-to-JPEG does not flatten multiple images")

        let single = root.appendingPathComponent("one-image.heic")
        guard ImageExporter.write(image, to: single, uti: "public.heic", quality: 1) != nil else {
            throw CocoaError(.fileWriteUnknown)
        }
        heicSettings.options = ExportOptions(maxLongEdge: 32)
        let converted = BatchConvert.run([single], settings: heicSettings)
        check(converted.converted == 1 && converted.failed == 0 && converted.outputs.count == 1,
              "single-image HEIC still re-encodes")

        let singleBytes = try Data(contentsOf: single)
        let movedSingle = root.appendingPathComponent("moved-single.heic")
        heicSettings.outDir = root.appendingPathComponent("replaced-source-output")
        var sourceSwapError: Error?
        heicSettings.outputName = { url, _ in
            do {
                try files.moveItem(at: url, to: movedSingle)
                try heicBytes.write(to: url, options: .atomic)
            } catch {
                sourceSwapError = error
            }
            return url.deletingPathExtension().lastPathComponent
        }
        let replacedSource = BatchConvert.run([single], settings: heicSettings)
        check(sourceSwapError == nil && replacedSource.converted == 0 && replacedSource.failed == 1
              && replacedSource.outputs.isEmpty && replacedSource.failedNames == [single.lastPathComponent]
              && (try? files.contentsOfDirectory(atPath: heicSettings.outDir.path)) == []
              && (try? Data(contentsOf: movedSingle)) == singleBytes
              && (try? Data(contentsOf: single)) == heicBytes,
              "source replacement after HEIC inspection fails without writing a flattened output")
        print("BATCHPUB summary checks=\(checks) failures=\(failures)")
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
