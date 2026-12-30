import Foundation
import ImageIO

public enum IngestFolderLayout: Int, CaseIterable, Sendable {
    case yearAndDate = 0
    case dateYMD = 1
    case dateAndCamera = 2
    case flat = 3
}

public enum IngestRenameMode: Int, CaseIterable, Sendable {
    case keepOriginal = 0
    case dateSequence = 1
    case dateOriginal = 2
    case customSequence = 3
}

public struct IngestOptions: Equatable, Sendable {
    public var folderLayout: IngestFolderLayout
    public var renameMode: IngestRenameMode
    public var customPrefix: String
    public var startSequence: Int
    public var sequenceDigits: Int
    public var skipExisting: Bool

    public init(
        folderLayout: IngestFolderLayout = .yearAndDate,
        renameMode: IngestRenameMode = .keepOriginal,
        customPrefix: String = "Shoot",
        startSequence: Int = 1,
        sequenceDigits: Int = 4,
        skipExisting: Bool = true
    ) {
        self.folderLayout = folderLayout
        self.renameMode = renameMode
        self.customPrefix = customPrefix
        self.startSequence = max(0, startSequence)
        self.sequenceDigits = min(max(sequenceDigits, 1), 8)
        self.skipExisting = skipExisting
    }
}

/// A logical media unit: one primary photo/video plus any paired RAW/JPEG/Live Photo MOV/XMP/LRF/SRT companions.
public struct IngestUnit: Equatable, Sendable {
    public var primaryURL: URL
    public var files: [URL]
    public var captureDate: Date
    public var cameraModel: String?
    public var totalBytes: Int64

    public init(primaryURL: URL, files: [URL], captureDate: Date, cameraModel: String?, totalBytes: Int64) {
        self.primaryURL = primaryURL
        self.files = files
        self.captureDate = captureDate
        self.cameraModel = cameraModel
        self.totalBytes = totalBytes
    }
}

public struct IngestFileMapping: Equatable, Sendable {
    public var source: URL
    public var relativeDestination: String
    public var byteSize: Int64

    public init(source: URL, relativeDestination: String, byteSize: Int64) {
        self.source = source
        self.relativeDestination = relativeDestination
        self.byteSize = byteSize
    }
}

public struct IngestUnitPlan: Equatable, Sendable {
    public var unit: IngestUnit
    public var mappings: [IngestFileMapping]

    public init(unit: IngestUnit, mappings: [IngestFileMapping]) {
        self.unit = unit
        self.mappings = mappings
    }
}

public struct IngestProgress: Sendable {
    public var completedUnits: Int
    public var totalUnits: Int
    public var copiedFiles: Int
    public var skippedFiles: Int
    public var currentFilename: String

    public init(completedUnits: Int, totalUnits: Int, copiedFiles: Int, skippedFiles: Int, currentFilename: String) {
        self.completedUnits = completedUnits
        self.totalUnits = totalUnits
        self.copiedFiles = copiedFiles
        self.skippedFiles = skippedFiles
        self.currentFilename = currentFilename
    }
}

public struct IngestResult: Equatable, Sendable {
    public var totalUnits: Int
    public var copiedFiles: Int
    public var skippedFiles: Int
    public var backupCopiedFiles: Int
    public var failedFiles: Int
    public var cancelled: Bool
    public var sampleDestinationFolder: URL?

    public init(
        totalUnits: Int,
        copiedFiles: Int,
        skippedFiles: Int,
        backupCopiedFiles: Int,
        failedFiles: Int,
        cancelled: Bool,
        sampleDestinationFolder: URL?
    ) {
        self.totalUnits = totalUnits
        self.copiedFiles = copiedFiles
        self.skippedFiles = skippedFiles
        self.backupCopiedFiles = backupCopiedFiles
        self.failedFiles = failedFiles
        self.cancelled = cancelled
        self.sampleDestinationFolder = sampleDestinationFolder
    }
}

public enum IngestPlanner {
    public static let rawExtensions: Set<String> = [
        "cr2", "cr3", "nef", "nrw", "arw", "srf", "sr2", "raf", "dng",
        "orf", "rw2", "pef", "srw", "x3f", "3fr", "fff", "iiq", "rwl"
    ]
    public static let imageExtensions: Set<String> = rawExtensions.union([
        "jpg", "jpeg", "jpe", "heic", "heif", "hif", "png", "tif", "tiff", "webp", "avif"
    ])
    public static let videoExtensions: Set<String> = [
        "mov", "mp4", "m4v", "mts", "m2ts", "avi", "mkv"
    ]
    public static let companionExtensions: Set<String> = [
        "xmp", "lrf", "srt", "thm"
    ]

    public static func scan(sourceRoot: URL, isCancelled: () -> Bool = { false }) -> [IngestUnit] {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.isDirectoryKey, .isRegularFileKey, .fileSizeKey, .contentModificationDateKey, .creationDateKey]
        guard let enumerator = fm.enumerator(
            at: sourceRoot,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else { return [] }

        struct FileEntry {
            let url: URL
            let ext: String
            let size: Int64
            let fallbackDate: Date
        }

        var byDirectoryAndStem: [URL: [String: [FileEntry]]] = [:]

        for case let url as URL in enumerator {
            if isCancelled() { return [] }
            let name = url.lastPathComponent
            if name.hasPrefix("._") || name == ".DS_Store" { continue }
            guard let values = try? url.resourceValues(forKeys: Set(keys)),
                  values.isRegularFile == true else { continue }
            let ext = url.pathExtension.lowercased()
            guard imageExtensions.contains(ext) || videoExtensions.contains(ext) || companionExtensions.contains(ext) else {
                continue
            }
            let dir = url.deletingLastPathComponent()
            let stem = url.deletingPathExtension().lastPathComponent.lowercased()
            let size = Int64(values.fileSize ?? 0)
            let date = values.creationDate ?? values.contentModificationDate ?? Date()
            byDirectoryAndStem[dir, default: [:]][stem, default: []].append(
                FileEntry(url: url, ext: ext, size: size, fallbackDate: date)
            )
        }

        var units: [IngestUnit] = []
        for (_, stems) in byDirectoryAndStem {
            if isCancelled() { return [] }
            for (_, entries) in stems {
                let media = entries.filter { imageExtensions.contains($0.ext) || videoExtensions.contains($0.ext) }
                guard !media.isEmpty else { continue }
                let primary = pickPrimary(from: media)
                let sortedFiles = entries.map(\.url).sorted { $0.lastPathComponent < $1.lastPathComponent }
                let meta = extractMetadata(for: primary.url, fallbackDate: primary.fallbackDate)
                let totalBytes = entries.reduce(0) { $0 + $1.size }
                units.append(IngestUnit(
                    primaryURL: primary.url,
                    files: sortedFiles,
                    captureDate: meta.date,
                    cameraModel: meta.cameraModel,
                    totalBytes: totalBytes
                ))
            }
        }

        return units.sorted {
            if $0.captureDate != $1.captureDate { return $0.captureDate < $1.captureDate }
            return $0.primaryURL.lastPathComponent < $1.primaryURL.lastPathComponent
        }
    }

    public static func plan(units: [IngestUnit], options: IngestOptions, timeZone: TimeZone = .current) -> [IngestUnitPlan] {
        let yearFmt = DateFormatter()
        yearFmt.locale = Locale(identifier: "en_US_POSIX")
        yearFmt.timeZone = timeZone
        yearFmt.dateFormat = "yyyy"

        let dateFmt = DateFormatter()
        dateFmt.locale = Locale(identifier: "en_US_POSIX")
        dateFmt.timeZone = timeZone
        dateFmt.dateFormat = "yyyy-MM-dd"

        let compactDateFmt = DateFormatter()
        compactDateFmt.locale = Locale(identifier: "en_US_POSIX")
        compactDateFmt.timeZone = timeZone
        compactDateFmt.dateFormat = "yyyyMMdd"

        var usedRelativeStems = Set<String>()
        var plans: [IngestUnitPlan] = []
        plans.reserveCapacity(units.count)

        for (index, unit) in units.enumerated() {
            let year = yearFmt.string(from: unit.captureDate)
            let day = dateFmt.string(from: unit.captureDate)
            let compactDay = compactDateFmt.string(from: unit.captureDate)
            let camera = sanitizedFolderComponent(unit.cameraModel ?? "Unknown Camera")

            let subdir: String
            switch options.folderLayout {
            case .yearAndDate:
                subdir = "\(year)/\(day)"
            case .dateYMD:
                subdir = day
            case .dateAndCamera:
                subdir = "\(day)/\(camera)"
            case .flat:
                subdir = ""
            }

            let origStem = unit.primaryURL.deletingPathExtension().lastPathComponent
            let seq = options.startSequence + index
            let seqStr = String(format: "%0\(options.sequenceDigits)d", seq)
            let baseStem: String
            switch options.renameMode {
            case .keepOriginal:
                baseStem = origStem
            case .dateSequence:
                baseStem = "\(compactDay)_\(seqStr)"
            case .dateOriginal:
                baseStem = "\(compactDay)_\(origStem)"
            case .customSequence:
                let prefix = sanitizedFileComponent(options.customPrefix.trimmingCharacters(in: .whitespacesAndNewlines))
                let effective = prefix.isEmpty ? "IMG" : prefix
                baseStem = "\(effective)_\(seqStr)"
            }

            var candidateStem = baseStem
            var suffix = 2
            while usedRelativeStems.contains(stemKey(subdir: subdir, stem: candidateStem)) {
                candidateStem = "\(baseStem)_\(suffix)"
                suffix += 1
            }
            usedRelativeStems.insert(stemKey(subdir: subdir, stem: candidateStem))

            let mappings: [IngestFileMapping] = unit.files.map { file in
                let ext = file.pathExtension
                let filename = ext.isEmpty ? candidateStem : "\(candidateStem).\(ext)"
                let rel = subdir.isEmpty ? filename : "\(subdir)/\(filename)"
                let size = (try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize.map(Int64.init) ?? 0
                return IngestFileMapping(source: file, relativeDestination: rel, byteSize: size)
            }
            plans.append(IngestUnitPlan(unit: unit, mappings: mappings))
        }

        return plans
    }

    public static func execute(
        plans: [IngestUnitPlan],
        primaryDestination: URL,
        secondaryDestination: URL? = nil,
        skipExisting: Bool = true,
        isCancelled: () -> Bool = { false },
        onProgress: (IngestProgress) -> Void = { _ in }
    ) -> IngestResult {
        var copied = 0
        var skipped = 0
        var backupCopied = 0
        var failed = 0
        var sampleFolder: URL?

        for (idx, plan) in plans.enumerated() {
            if isCancelled() {
                return IngestResult(
                    totalUnits: plans.count,
                    copiedFiles: copied,
                    skippedFiles: skipped,
                    backupCopiedFiles: backupCopied,
                    failedFiles: failed,
                    cancelled: true,
                    sampleDestinationFolder: sampleFolder
                )
            }
            onProgress(IngestProgress(
                completedUnits: idx,
                totalUnits: plans.count,
                copiedFiles: copied,
                skippedFiles: skipped,
                currentFilename: plan.unit.primaryURL.lastPathComponent
            ))

            for mapping in plan.mappings {
                let primaryTarget = primaryDestination.appendingPathComponent(mapping.relativeDestination)
                if sampleFolder == nil {
                    sampleFolder = primaryTarget.deletingLastPathComponent()
                }
                switch copyFile(from: mapping.source, to: primaryTarget, expectedSize: mapping.byteSize, skipExisting: skipExisting) {
                case .copied: copied += 1
                case .skipped: skipped += 1
                case .failed: failed += 1
                }

                if let secondaryDestination {
                    let secondaryTarget = secondaryDestination.appendingPathComponent(mapping.relativeDestination)
                    switch copyFile(from: mapping.source, to: secondaryTarget, expectedSize: mapping.byteSize, skipExisting: skipExisting) {
                    case .copied: backupCopied += 1
                    case .skipped: break
                    case .failed: failed += 1
                    }
                }
            }
        }

        onProgress(IngestProgress(
            completedUnits: plans.count,
            totalUnits: plans.count,
            copiedFiles: copied,
            skippedFiles: skipped,
            currentFilename: ""
        ))

        return IngestResult(
            totalUnits: plans.count,
            copiedFiles: copied,
            skippedFiles: skipped,
            backupCopiedFiles: backupCopied,
            failedFiles: failed,
            cancelled: false,
            sampleDestinationFolder: sampleFolder
        )
    }

    private enum CopyOutcome { case copied, skipped, failed }

    private static func copyFile(from source: URL, to destination: URL, expectedSize: Int64, skipExisting: Bool) -> CopyOutcome {
        let fm = FileManager.default
        if fm.fileExists(atPath: destination.path) {
            if skipExisting,
               let attrs = try? fm.attributesOfItem(atPath: destination.path),
               let destSize = (attrs[.size] as? NSNumber)?.int64Value,
               destSize == expectedSize {
                return .skipped
            }
            // Avoid overwriting a different file: pick a unique name
            let uniqueDest = uniqueURL(for: destination)
            return atomicCopy(from: source, to: uniqueDest, expectedSize: expectedSize) ? .copied : .failed
        }
        return atomicCopy(from: source, to: destination, expectedSize: expectedSize) ? .copied : .failed
    }

    private static func atomicCopy(from source: URL, to destination: URL, expectedSize: Int64) -> Bool {
        let fm = FileManager.default
        let parent = destination.deletingLastPathComponent()
        do {
            try fm.createDirectory(at: parent, withIntermediateDirectories: true)
            let tmp = parent.appendingPathComponent(".epicz-ingest-\(UUID().uuidString)")
            defer { try? fm.removeItem(at: tmp) }
            try fm.copyItem(at: source, to: tmp)
            if expectedSize > 0,
               let attrs = try? fm.attributesOfItem(atPath: tmp.path),
               let copiedSize = (attrs[.size] as? NSNumber)?.int64Value,
               copiedSize != expectedSize {
                return false
            }
            try fm.moveItem(at: tmp, to: destination)
            return true
        } catch {
            return false
        }
    }

    private static func uniqueURL(for url: URL) -> URL {
        let fm = FileManager.default
        let dir = url.deletingLastPathComponent()
        let stem = url.deletingPathExtension().lastPathComponent
        let ext = url.pathExtension
        var n = 2
        while true {
            let candidateName = ext.isEmpty ? "\(stem)_\(n)" : "\(stem)_\(n).\(ext)"
            let candidate = dir.appendingPathComponent(candidateName)
            if !fm.fileExists(atPath: candidate.path) { return candidate }
            n += 1
        }
    }

    private static func stemKey(subdir: String, stem: String) -> String {
        "\(subdir.lowercased())/\(stem.lowercased())"
    }

    private static func pickPrimary<T>(from media: [T]) -> T where T: Any {
        media[0]
    }

    private static func pickPrimary(from media: [(url: URL, ext: String, size: Int64, fallbackDate: Date)]) -> (url: URL, ext: String, size: Int64, fallbackDate: Date) {
        if let raw = media.first(where: { rawExtensions.contains($0.ext) }) { return raw }
        if let img = media.first(where: { imageExtensions.contains($0.ext) }) { return img }
        return media[0]
    }

    private static func extractMetadata(for url: URL, fallbackDate: Date) -> (date: Date, cameraModel: String?) {
        let opts = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let src = CGImageSourceCreateWithURL(url as CFURL, opts),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [String: Any] else {
            return (fallbackDate, nil)
        }
        let exif = props[kCGImagePropertyExifDictionary as String] as? [String: Any]
        let tiff = props[kCGImagePropertyTIFFDictionary as String] as? [String: Any]
        let rawDate = (exif?[kCGImagePropertyExifDateTimeOriginal as String] as? String)
            ?? (exif?[kCGImagePropertyExifDateTimeDigitized as String] as? String)
            ?? (tiff?[kCGImagePropertyTIFFDateTime as String] as? String)
        let date = rawDate.flatMap(parseEXIFDate) ?? fallbackDate
        let model = (tiff?[kCGImagePropertyTIFFModel as String] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (date, model?.isEmpty == false ? model : nil)
    }

    private static func parseEXIFDate(_ raw: String) -> Date? {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "yyyy:MM:dd HH:mm:ss"
        return fmt.date(from: raw.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private static func sanitizedFolderComponent(_ raw: String) -> String {
        let invalid = CharacterSet(charactersIn: "/:\\?%*|\"<>")
        let cleaned = raw.components(separatedBy: invalid).joined(separator: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "Unknown" : cleaned
    }

    private static func sanitizedFileComponent(_ raw: String) -> String {
        let invalid = CharacterSet(charactersIn: "/:\\?%*|\"<>")
        return raw.components(separatedBy: invalid).joined(separator: "_")
    }
}
