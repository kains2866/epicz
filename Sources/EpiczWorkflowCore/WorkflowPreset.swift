import Foundation

public enum WorkflowScope: Codable, Equatable, Sendable {
    case selected
    case marked
    case favorites
    case minStars(Int)
    case all

    private enum CodingKeys: String, CodingKey { case kind, stars }
    private enum Kind: String, Codable { case selected, marked, favorites, minStars, all }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(Kind.self, forKey: .kind) {
        case .selected: self = .selected
        case .marked: self = .marked
        case .favorites: self = .favorites
        case .minStars:
            let s = try c.decode(Int.self, forKey: .stars)
            self = .minStars(min(max(s, 1), 5))
        case .all: self = .all
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .selected: try c.encode(Kind.selected, forKey: .kind)
        case .marked: try c.encode(Kind.marked, forKey: .kind)
        case .favorites: try c.encode(Kind.favorites, forKey: .kind)
        case .minStars(let s):
            try c.encode(Kind.minStars, forKey: .kind)
            try c.encode(min(max(s, 1), 5), forKey: .stars)
        case .all: try c.encode(Kind.all, forKey: .kind)
        }
    }
}

public enum WorkflowExportMode: Codable, Equatable, Sendable {
    case copyOriginals
    case exportJPEG(maxLongEdge: Int?, quality: Double)
    case exportPreset(name: String)

    private enum CodingKeys: String, CodingKey { case kind, maxLongEdge, quality, presetName }
    private enum Kind: String, Codable { case copyOriginals, exportJPEG, exportPreset }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(Kind.self, forKey: .kind) {
        case .copyOriginals:
            self = .copyOriginals
        case .exportJPEG:
            let edge = try c.decodeIfPresent(Int.self, forKey: .maxLongEdge)
            let q = try c.decodeIfPresent(Double.self, forKey: .quality) ?? 0.9
            self = .exportJPEG(maxLongEdge: edge, quality: min(max(q, 0.1), 1.0))
        case .exportPreset:
            let name = try c.decode(String.self, forKey: .presetName)
            self = .exportPreset(name: name)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .copyOriginals:
            try c.encode(Kind.copyOriginals, forKey: .kind)
        case .exportJPEG(let edge, let quality):
            try c.encode(Kind.exportJPEG, forKey: .kind)
            try c.encodeIfPresent(edge, forKey: .maxLongEdge)
            try c.encode(min(max(quality, 0.1), 1.0), forKey: .quality)
        case .exportPreset(let name):
            try c.encode(Kind.exportPreset, forKey: .kind)
            try c.encode(name, forKey: .presetName)
        }
    }
}

public enum WorkflowDestination: Codable, Equatable, Sendable {
    case projectSubfolder(String)
    case customFolder(String)

    private enum CodingKeys: String, CodingKey { case kind, value }
    private enum Kind: String, Codable { case projectSubfolder, customFolder }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let val = try c.decode(String.self, forKey: .value)
        switch try c.decode(Kind.self, forKey: .kind) {
        case .projectSubfolder: self = .projectSubfolder(val)
        case .customFolder: self = .customFolder(val)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .projectSubfolder(let name):
            try c.encode(Kind.projectSubfolder, forKey: .kind)
            try c.encode(name, forKey: .value)
        case .customFolder(let path):
            try c.encode(Kind.customFolder, forKey: .kind)
            try c.encode(path, forKey: .value)
        }
    }
}

public struct WorkflowPreset: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var name: String
    public var scope: WorkflowScope
    public var syncXMP: Bool
    public var exportMode: WorkflowExportMode
    public var lutIdentifier: String?
    public var destination: WorkflowDestination
    public var markDelivered: Bool

    public init(
        id: UUID = UUID(),
        name: String,
        scope: WorkflowScope = .marked,
        syncXMP: Bool = true,
        exportMode: WorkflowExportMode = .exportJPEG(maxLongEdge: 2048, quality: 0.9),
        lutIdentifier: String? = nil,
        destination: WorkflowDestination = .projectSubfolder("Exports"),
        markDelivered: Bool = false
    ) {
        self.id = id
        self.name = name
        self.scope = scope
        self.syncXMP = syncXMP
        self.exportMode = exportMode
        self.lutIdentifier = lutIdentifier
        self.destination = destination
        self.markDelivered = markDelivered
    }

    public static func sanitizedSubfolderName(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let invalid = CharacterSet(charactersIn: "/:\\?%*|\"<>")
        let cleaned = trimmed.components(separatedBy: invalid).joined(separator: "-")
        if cleaned.isEmpty || cleaned == "." || cleaned == ".." {
            return "Exports"
        }
        return cleaned
    }
}

public struct WorkflowPhotoCandidate: Equatable, Sendable {
    public var id: String
    public var marked: Bool
    public var favorite: Bool
    public var stars: Int
    public var isSelected: Bool

    public init(id: String, marked: Bool, favorite: Bool, stars: Int, isSelected: Bool) {
        self.id = id
        self.marked = marked
        self.favorite = favorite
        self.stars = stars
        self.isSelected = isSelected
    }
}

public enum WorkflowFilter {
    public static func matching(_ candidates: [WorkflowPhotoCandidate], scope: WorkflowScope) -> [WorkflowPhotoCandidate] {
        switch scope {
        case .selected:
            return candidates.filter(\.isSelected)
        case .marked:
            return candidates.filter(\.marked)
        case .favorites:
            return candidates.filter(\.favorite)
        case .minStars(let minStars):
            return candidates.filter { $0.stars >= minStars }
        case .all:
            return candidates
        }
    }
}

public final class WorkflowPresetStore {
    private struct Document: Codable {
        var version = 1
        var presets: [WorkflowPreset]
    }

    public let fileURL: URL

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    public static var builtInDefaults: [WorkflowPreset] {
        [
            WorkflowPreset(
                id: UUID(uuidString: "E1000000-0000-4000-8000-000000000001")!,
                name: "选片精修交付（已标记 → JPEG 2048px + XMP）",
                scope: .marked,
                syncXMP: true,
                exportMode: .exportJPEG(maxLongEdge: 2048, quality: 0.9),
                lutIdentifier: nil,
                destination: .projectSubfolder("Exports-Web"),
                markDelivered: true
            ),
            WorkflowPreset(
                id: UUID(uuidString: "E1000000-0000-4000-8000-000000000002")!,
                name: "高星原片归档（≥3★ → 复制原件 + XMP）",
                scope: .minStars(3),
                syncXMP: true,
                exportMode: .copyOriginals,
                lutIdentifier: nil,
                destination: .projectSubfolder("Selects-Originals"),
                markDelivered: false
            ),
            WorkflowPreset(
                id: UUID(uuidString: "E1000000-0000-4000-8000-000000000003")!,
                name: "收藏快速分享（收藏 → JPEG 1600px）",
                scope: .favorites,
                syncXMP: false,
                exportMode: .exportJPEG(maxLongEdge: 1600, quality: 0.88),
                lutIdentifier: nil,
                destination: .projectSubfolder("Favorites-Share"),
                markDelivered: false
            ),
        ]
    }

    public func list() throws -> [WorkflowPreset] {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return Self.builtInDefaults
        }
        let data = try Data(contentsOf: fileURL)
        let doc = try JSONDecoder().decode(Document.self, from: data)
        guard doc.version == 1 else { throw CocoaError(.fileReadUnknown) }
        return doc.presets
    }

    public func preset(id: UUID) throws -> WorkflowPreset? {
        try list().first(where: { $0.id == id })
    }

    public func save(_ preset: WorkflowPreset) throws {
        var current = (try? list()) ?? Self.builtInDefaults
        if let idx = current.firstIndex(where: { $0.id == preset.id }) {
            current[idx] = preset
        } else {
            current.append(preset)
        }
        try write(current)
    }

    public func delete(id: UUID) throws {
        var current = try list()
        current.removeAll { $0.id == id }
        try write(current)
    }

    private func write(_ presets: [WorkflowPreset]) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try enc.encode(Document(presets: presets))
        try data.write(to: fileURL, options: .atomic)
    }
}
