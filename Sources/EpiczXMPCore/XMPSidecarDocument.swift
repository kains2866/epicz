import Foundation

/// Normalized Camera Raw crop settings (`crs:Crop*` + `crs:CropAngle` + `crs:HasCrop`).
public struct XMPCrop: Equatable, Sendable {
    public var top: Double
    public var left: Double
    public var bottom: Double
    public var right: Double
    public var angle: Double

    public init(top: Double, left: Double, bottom: Double, right: Double, angle: Double = 0) {
        self.top = top
        self.left = left
        self.bottom = bottom
        self.right = right
        self.angle = angle
    }

    public var isValid: Bool {
        top >= 0 && left >= 0 && bottom <= 1 && right <= 1 && bottom > top && right > left
    }
}

/// Standard XMP sidecar metadata fields interoperable with Lightroom, Camera Raw, Bridge, Capture One, and Photo Mechanic.
public struct XMPSidecarState: Equatable, Sendable {
    public var rating: Int?
    public var label: String?
    public var picked: Bool?
    public var orientation: Int?
    public var crop: XMPCrop?

    public init(rating: Int? = nil, label: String? = nil, picked: Bool? = nil, orientation: Int? = nil, crop: XMPCrop? = nil) {
        self.rating = rating
        self.label = label
        self.picked = picked
        self.orientation = orientation
        self.crop = crop
    }
}

/// Lossless, structure-preserving reader and writer for `.xmp` sidecar packets.
/// Preserves all unrelated Adobe/Lightroom/Capture One namespaces, comments, and elements.
public struct XMPSidecarDocument {
    public enum Namespace: String, CaseIterable, Sendable {
        case xmp = "http://ns.adobe.com/xap/1.0/"
        case xmpDM = "http://ns.adobe.com/xmp/1.0/DynamicMedia/"
        case crs = "http://ns.adobe.com/camera-raw-settings/1.0/"
        case tiff = "http://ns.adobe.com/tiff/1.0/"

        public var defaultPrefix: String {
            switch self {
            case .xmp: return "xmp"
            case .xmpDM: return "xmpDM"
            case .crs: return "crs"
            case .tiff: return "tiff"
            }
        }
    }

    private static let rdfURI = "http://www.w3.org/1999/02/22-rdf-syntax-ns#"
    private static let markup = try! NSRegularExpression(
        pattern: #"<!--.*?-->|<!\[CDATA\[.*?\]\]>|<\?.*?\?>|<(?<name>[^\s!?/>][^\s/>]*)(?:"[^"]*"|'[^']*'|[^"'<>])*>|</[^\s>]+\s*>"#,
        options: [.dotMatchesLineSeparators]
    )
    private static let attributes = try! NSRegularExpression(
        pattern: #"([^\s=/>]+)\s*=\s*(?:"([^"]*)"|'([^']*)')"#
    )

    public let text: String
    private let document: XMLDocument
    private let elements: [XMLElement]
    private let descriptions: [XMLElement]

    public init?(data: Data) {
        let utf16 = data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF])
        guard let text = String(data: data, encoding: utf16 ? .utf16 : .utf8) else { return nil }
        self.init(data: data, text: text)
    }

    public init?(data: Data, text: String) {
        guard !text.utf8.contains(0), !text.contains("<!DOCTYPE"),
              let document = try? XMLDocument(data: data, options: [.nodeLoadExternalEntitiesNever]),
              let root = document.rootElement(),
              let elements = try? document.nodes(forXPath: "//*").compactMap({ $0 as? XMLElement })
        else { return nil }

        let rdfRoots = root.uri == Self.rdfURI && root.localName == "RDF"
            ? [root]
            : (root.uri == "adobe:ns:meta/" && root.localName == "xmpmeta"
               ? (root.children ?? []).compactMap { $0 as? XMLElement }.filter { $0.uri == Self.rdfURI && $0.localName == "RDF" }
               : [])
        guard rdfRoots.count == 1, let rdf = rdfRoots.first else { return nil }

        self.text = text
        self.document = document
        self.elements = elements
        self.descriptions = (rdf.children ?? []).compactMap { $0 as? XMLElement }
            .filter { $0.uri == Self.rdfURI && $0.localName == "Description" }
    }

    public static func minimal(state: XMPSidecarState) -> String {
        var nsDecls: [String] = []
        var attrs: [String] = []

        if state.rating != nil || state.label != nil {
            nsDecls.append("xmlns:xmp=\"\(Namespace.xmp.rawValue)\"")
        }
        if let rating = state.rating {
            let clamped = min(max(rating, -1), 5)
            attrs.append("xmp:Rating=\"\(clamped)\"")
        }
        if let label = state.label, !label.isEmpty {
            attrs.append("xmp:Label=\"\(xmlEscaped(label))\"")
        }
        if let picked = state.picked {
            nsDecls.append("xmlns:xmpDM=\"\(Namespace.xmpDM.rawValue)\"")
            attrs.append("xmpDM:good=\"\(picked ? "true" : "false")\"")
        }
        if let orientation = state.orientation, (1...8).contains(orientation) {
            nsDecls.append("xmlns:tiff=\"\(Namespace.tiff.rawValue)\"")
            attrs.append("tiff:Orientation=\"\(orientation)\"")
        }
        if let crop = state.crop, crop.isValid {
            nsDecls.append("xmlns:crs=\"\(Namespace.crs.rawValue)\"")
            attrs.append("crs:HasCrop=\"True\"")
            attrs.append(String(format: "crs:CropTop=\"%.6f\"", crop.top))
            attrs.append(String(format: "crs:CropLeft=\"%.6f\"", crop.left))
            attrs.append(String(format: "crs:CropBottom=\"%.6f\"", crop.bottom))
            attrs.append(String(format: "crs:CropRight=\"%.6f\"", crop.right))
            attrs.append(String(format: "crs:CropAngle=\"%.6f\"", crop.angle))
        }

        let joined = (nsDecls + attrs).joined(separator: " ")
        let space = joined.isEmpty ? "" : " "
        return """
        <x:xmpmeta xmlns:x="adobe:ns:meta/" x:xmptk="epicz">
         <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
          <rdf:Description rdf:about=""\(space)\(joined)/>
         </rdf:RDF>
        </x:xmpmeta>

        """
    }

    public func readState() -> XMPSidecarState {
        let rating = value(for: "Rating", in: .xmp).flatMap(Int.init).map { min(max($0, -1), 5) }
        let label = value(for: "Label", in: .xmp)
        let picked = value(for: "good", in: .xmpDM).flatMap { raw -> Bool? in
            switch raw.lowercased() {
            case "true": return true
            case "false": return false
            default: return nil
            }
        }
        let orientation = value(for: "Orientation", in: .tiff).flatMap(Int.init).flatMap { (1...8).contains($0) ? $0 : nil }

        let crop: XMPCrop?
        let hasCropRaw = value(for: "HasCrop", in: .crs)?.lowercased()
        if hasCropRaw != "false",
           let top = value(for: "CropTop", in: .crs).flatMap(Double.init),
           let left = value(for: "CropLeft", in: .crs).flatMap(Double.init),
           let bottom = value(for: "CropBottom", in: .crs).flatMap(Double.init),
           let right = value(for: "CropRight", in: .crs).flatMap(Double.init) {
            let angle = value(for: "CropAngle", in: .crs).flatMap(Double.init) ?? 0
            let candidate = XMPCrop(top: top, left: left, bottom: bottom, right: right, angle: angle)
            crop = candidate.isValid ? candidate : nil
        } else {
            crop = nil
        }

        return XMPSidecarState(rating: rating, label: label, picked: picked, orientation: orientation, crop: crop)
    }

    public func value(for field: String, in namespace: Namespace) -> String? {
        let matches = properties(field, namespace: namespace)
        guard matches.count == 1, let property = matches.first, isSimple(property) else { return nil }
        return property.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public func editing(_ field: String, in namespace: Namespace, to value: String?) -> String? {
        let matches = properties(field, namespace: namespace)
        guard matches.count <= 1 else { return nil }
        if matches.isEmpty && value == nil { return text }

        let tokens = Self.markup.matches(in: text, range: NSRange(text.startIndex..., in: text))
        let openings = tokens.indices.filter { tokens[$0].range(withName: "name").location != NSNotFound }
        guard openings.count == elements.count,
              zip(openings, elements).allSatisfy({ index, element in
                  Range(tokens[index].range(withName: "name"), in: text).map { String(text[$0]) } == element.name
              }) else { return nil }

        let property = matches.first
        guard property.map(isSimple) ?? (descriptions.count == 1),
              let element = (property as? XMLElement) ?? (property?.parent as? XMLElement) ?? descriptions.first,
              let elementIndex = elements.firstIndex(where: { $0 === element })
        else { return nil }

        let tokenIndex = openings[elementIndex]
        let opening = tokens[tokenIndex]
        let name = opening.range(withName: "name")
        var result = text

        if let property, property.kind == .attribute {
            let attrsRange = NSRange(location: NSMaxRange(name), length: NSMaxRange(opening.range) - NSMaxRange(name))
            guard let token = Self.attributes.matches(in: text, range: attrsRange).first(where: {
                Range($0.range(at: 1), in: text).map { String(text[$0]) } == property.name
            }) else { return nil }
            let valueRange = token.range(at: 2).location == NSNotFound ? token.range(at: 3) : token.range(at: 2)
            guard let edit = Range(value == nil ? token.range : valueRange, in: text) else { return nil }
            result.replaceSubrange(edit, with: value.map(Self.xmlEscaped) ?? "")
        } else if let property {
            guard let openingRange = Range(opening.range, in: text), !text[openingRange].hasSuffix("/>"),
                  tokens.indices.contains(tokenIndex + 1),
                  let closing = Range(tokens[tokenIndex + 1].range, in: text),
                  let propertyName = property.name,
                  text[closing].hasPrefix("</\(propertyName)"),
                  text[openingRange.upperBound..<closing.lowerBound].firstIndex(of: "<") == nil
            else { return nil }
            let edit = value == nil ? openingRange.lowerBound..<closing.upperBound : openingRange.upperBound..<closing.lowerBound
            result.replaceSubrange(edit, with: value.map(Self.xmlEscaped) ?? "")
        } else if let value, let tagName = Range(name, in: text) {
            let prefix = namespace.defaultPrefix
            let existingNS = element.resolveNamespace(forName: "\(prefix):\(field)")?.stringValue
            guard existingNS == nil || existingNS == namespace.rawValue else { return nil }
            let decl = existingNS == nil ? " xmlns:\(prefix)=\"\(namespace.rawValue)\"" : ""
            result.insert(contentsOf: "\(decl) \(prefix):\(field)=\"\(Self.xmlEscaped(value))\"", at: tagName.upperBound)
        } else {
            return nil
        }

        return result
    }

    public static func applying(_ edits: [(Namespace, String, String?)], to data: Data?) -> Data? {
        if let data {
            guard let doc = XMPSidecarDocument(data: data) else { return nil }
            var currentText = doc.text
            for (ns, field, value) in edits {
                guard let currentData = currentText.data(using: .utf8),
                      let currentDoc = XMPSidecarDocument(data: currentData, text: currentText),
                      let updated = currentDoc.editing(field, in: ns, to: value) else { return nil }
                currentText = updated
            }
            return currentText.data(using: .utf8)
        } else {
            var state = XMPSidecarState()
            for (ns, field, value) in edits {
                switch (ns, field) {
                case (.xmp, "Rating"): state.rating = value.flatMap(Int.init)
                case (.xmp, "Label"): state.label = value
                case (.xmpDM, "good"): state.picked = value.map { $0.lowercased() == "true" }
                case (.tiff, "Orientation"): state.orientation = value.flatMap(Int.init)
                default: break
                }
            }
            let minText = minimal(state: state)
            guard let minData = minText.data(using: .utf8) else { return nil }
            // Apply any remaining fields (e.g. crs:Crop*) through the standard editor
            var currentText = minText
            for (ns, field, value) in edits where ns == .crs {
                guard let currentData = currentText.data(using: .utf8),
                      let currentDoc = XMPSidecarDocument(data: currentData, text: currentText),
                      let updated = currentDoc.editing(field, in: ns, to: value) else { return nil }
                currentText = updated
            }
            return currentText.data(using: .utf8) ?? minData
        }
    }

    private func properties(_ field: String, namespace: Namespace) -> [XMLNode] {
        elements.flatMap { [($0 as XMLNode)] + ($0.attributes ?? []) }
            .filter { $0.localName == field && $0.uri == namespace.rawValue }
    }

    private func isSimple(_ property: XMLNode) -> Bool {
        guard descriptions.contains(where: { $0 === property.parent }) else { return false }
        if let element = property as? XMLElement {
            return (element.attributes ?? []).isEmpty && (element.children ?? []).allSatisfy { $0.kind == .text }
        }
        return property.kind == .attribute
    }

    private static func xmlEscaped(_ value: String) -> String {
        value
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }
}
