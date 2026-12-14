import Foundation
import ImageIO

/// 星级评分（0 = 未评分，1–5 星），按 XMP 标准写 xmp:Rating，Lightroom、Bridge、Capture One 都认。
/// JPEG / HEIC / PNG / TIFF / DNG 写进文件本身，只改元数据不重新编码；
/// 索尼、佳能、尼康这些专有 RAW 写在同名 .xmp 旁车文件里（Adobe 的惯例），不碰原始文件
enum Rating {
    private static let embeddable = RawFileSafety.jpegAliases.union(["heic", "heif", "png", "tif", "tiff", "dng"])

    /// 目录里已有 .xmp 旁车文件的无扩展名小写键集合：用于零 I/O 跳过不存在的 .xmp 探测
    static func sidecarStem(for url: URL) -> String {
        RawFileSafety.stem(url)
    }

    /// 测试用：统计因为没有提供 hasSidecar 或 hasSidecar == true 实际尝试读磁盘 .xmp 的次数
    private static let statLock = NSLock()
    private(set) static var debugSidecarReads = 0
    static func debugResetStats() { statLock.lock(); debugSidecarReads = 0; statLock.unlock() }

    static func read(_ url: URL, hasSidecar: Bool? = nil) -> Int {
        let ext = url.pathExtension.lowercased()
        let preferSidecar = !embeddable.contains(ext) || (CleanupUnit.isRaw(url) && ext != "dng")
        if preferSidecar {
            if hasSidecar != false, let r = readSidecarCounted(sidecarURL(for: url)) { return r }
        }
        if let src = metadataSource(for: url),
           let meta = CGImageSourceCopyMetadataAtIndex(src, 0, nil),
           let tag = CGImageMetadataCopyTagWithPath(meta, nil, "xmp:Rating" as CFString),
           let value = CGImageMetadataTagCopyValue(tag) {
            return clamp(Int("\(value)") ?? 0)
        }
        return hasSidecar == false ? 0 : sidecarFallback(url)
    }

    /// 从已经打开的 CGImageSource 直接提取星级（0 额外磁盘打开）
    static func read(from src: CGImageSource, url: URL, hasSidecar: Bool? = nil) -> Int {
        if let meta = CGImageSourceCopyMetadataAtIndex(src, 0, nil),
           let tag = CGImageMetadataCopyTagWithPath(meta, nil, "xmp:Rating" as CFString),
           let value = CGImageMetadataTagCopyValue(tag) {
            return clamp(Int("\(value)") ?? 0)
        }
        return hasSidecar == false ? 0 : sidecarFallback(url)
    }

    /// JPEG 在慢盘上 XMP 恒在文件头前 128 KB 内：一次顺序读出前缀再交给 ImageIO，免去用户态 ExFAT 多次小 pread 往返
    private static func metadataSource(for url: URL) -> CGImageSource? {
        let opts = [kCGImageSourceShouldCache: false] as CFDictionary
        let ext = url.pathExtension.lowercased()
        if (ext == "jpg" || ext == "jpeg" || ext == "jpe"), Volumes.isSlowStorage(url),
           let head = DiskIO.readFileData(url, maxBytes: 128 << 10),
           FormatMismatch.hasJPEGHeader(head),
           let src = CGImageSourceCreateWithData(head as CFData, opts) {
            return src
        }
        return CGImageSourceCreateWithURL(url as CFURL, opts)
    }

    private static func readSidecarCounted(_ side: URL) -> Int? {
        statLock.lock(); debugSidecarReads += 1; statLock.unlock()
        return readSidecar(side)
    }

    /// 嵌入写不进去的格式，之前可能落到了旁车文件
    private static func sidecarFallback(_ url: URL) -> Int {
        readSidecarCounted(sidecarURL(for: url)) ?? 0
    }

    /// 写入评分；成功返回 true。同名 RAW + JPG 由调用方各写一次
    @discardableResult
    static func write(_ rating: Int, to url: URL, sidecar: URL? = nil,
                      updateExistingSidecar: Bool = true, allowsSidecar: Bool = true,
                      inventory: RawFileSafety.Directory? = nil) -> Bool {
        guard let expected = RawFileSafety.FileIdentity(at: url) else { return false }
        return writeVerified(rating, to: url, expected: expected, sidecar: sidecar,
                             updateExistingSidecar: updateExistingSidecar, allowsSidecar: allowsSidecar,
                             inventory: inventory) != nil
    }

    /// Return the exact published photo version that a later queued write may inherit.
    static func writeVerified(_ rating: Int, to url: URL, expected: RawFileSafety.FileIdentity,
                              sidecar: URL? = nil, updateExistingSidecar: Bool = true, allowsSidecar: Bool = true,
                              inventory: RawFileSafety.Directory? = nil, companionsMatch: () -> Bool = { true })
        -> RawFileSafety.FileIdentity? {
        var version = expected
        func matches() -> Bool { companionsMatch() && version.stillMatches(url) }
        guard matches() else { return nil }
        let r = clamp(rating)
        let ext = url.pathExtension.lowercased()
        let resolvedSide = {
            guard allowsSidecar else { return nil as URL? }
            let files = inventory ?? RawFileSafety.Directory(at: url.deletingLastPathComponent())
            let resolved = files?.sidecar(for: url)
            if let sidecar, let resolved, sidecar.lastPathComponent != resolved.lastPathComponent { return nil }
            return resolved
        }
        do {
            if embeddable.contains(ext), let published = try writeEmbedded(r, to: url, expected: expected, matches: matches) {
                version = published
                FolderWatcher.noteOwnWrite(url)
                if updateExistingSidecar, let side = resolvedSide(), FileManager.default.fileExists(atPath: side.path),
                   readSidecar(side) != nil, !writeSidecar(r, to: side, matches: matches) { return nil }
                return matches() ? version : nil
            }
        } catch { return nil }
        guard matches(), let side = resolvedSide(), writeSidecar(r, to: side, matches: matches), matches() else { return nil }
        return version
    }

    /// 一次读出星级和 XMP 颜色标签（同一次打开文件/旁车，不额外多读盘；hasSidecar == false 时彻底跳过不存在 .xmp 的目录探测）
    static func readBoth(_ url: URL, hasSidecar: Bool? = nil, sidecar: URL? = nil) -> (rating: Int, label: TagColor?) {
        let ext = url.pathExtension.lowercased()
        let preferSidecar = !embeddable.contains(ext) || (CleanupUnit.isRaw(url) && ext != "dng")
        let side = sidecar ?? sidecarURL(for: url)
        var r: Int?
        var lbl: TagColor?
        var sideRead = hasSidecar == false
        func loadSidecar() {
            guard !sideRead else { return }
            sideRead = true
            statLock.lock(); debugSidecarReads += 1; statLock.unlock()
            if let packet = readSidecarPacket(side) {
                if r == nil { r = packet.value(for: "Rating").flatMap(Int.init).map(clamp) }
                if lbl == nil { lbl = packet.value(for: "Label").flatMap(TagColor.fromXMP) }
            }
        }
        if preferSidecar { loadSidecar() }
        if r == nil || lbl == nil,
           let src = metadataSource(for: url),
           let meta = CGImageSourceCopyMetadataAtIndex(src, 0, nil) {
            if r == nil, let tag = CGImageMetadataCopyTagWithPath(meta, nil, "xmp:Rating" as CFString),
               let value = CGImageMetadataTagCopyValue(tag) {
                r = clamp(Int("\(value)") ?? 0)
            }
            if lbl == nil, let tag = CGImageMetadataCopyTagWithPath(meta, nil, "xmp:Label" as CFString),
               let value = CGImageMetadataTagCopyValue(tag) {
                lbl = TagColor.fromXMP("\(value)")
            }
        }
        if !preferSidecar && (r == nil || lbl == nil) { loadSidecar() }
        return (r ?? 0, lbl)
    }

    static func readLabel(_ url: URL) -> TagColor? { readBoth(url).label }

    /// 写入 XMP 颜色标签（xmp:Label）；nil = 清除。
    /// 与星级共用无损写入和 .xmp 旁车逻辑，不重压像素，不破坏已有 xmp:Rating 和访达扩展属性
    @discardableResult
    static func writeLabel(_ color: TagColor?, to url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        let side = RawFileSafety.Directory(at: url.deletingLastPathComponent())?.sidecar(for: url)
        if embeddable.contains(ext), writeEmbeddedLabel(color, to: url) {
            FolderWatcher.noteOwnWrite(url)
            if let side, FileManager.default.fileExists(atPath: side.path) {
                return writeSidecarLabel(color, to: side)
            }
            return true
        }
        guard let side else { return false }
        return writeSidecarLabel(color, to: side)
    }

    private static func clamp(_ v: Int) -> Int { min(max(v, 0), 5) }

    /// ★★★☆☆ 这样的显示文字
    static func stars(_ n: Int) -> String {
        String(repeating: "★", count: clamp(n)) + String(repeating: "☆", count: 5 - clamp(n))
    }

    // MARK: - 写进文件

    #if DEBUG
    static var beforeRatingPublication: ((URL) -> Void)?
    #endif

    private static func writeEmbedded(_ rating: Int, to url: URL, expected: RawFileSafety.FileIdentity,
                                      matches: () -> Bool) throws -> RawFileSafety.FileIdentity? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let type = CGImageSourceGetType(src) else { return nil }
        let meta = CGImageMetadataCreateMutable()
        guard CGImageMetadataRegisterNamespaceForPrefix(meta, "http://ns.adobe.com/xap/1.0/" as CFString, "xmp" as CFString, nil),
              CGImageMetadataSetValueWithPath(meta, nil, "xmp:Rating" as CFString, "\(rating)" as CFString) else { return nil }
        let tmp = url.deletingLastPathComponent().appendingPathComponent(".flipic-rating-\(UUID().uuidString).\(url.pathExtension)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        guard let dest = CGImageDestinationCreateWithURL(tmp as CFURL, type, CGImageSourceGetCount(src), nil) else { return nil }
        let options: [CFString: Any] = [kCGImageDestinationMetadata: meta, kCGImageDestinationMergeMetadata: true]
        var error: Unmanaged<CFError>?
        // CopyImageSource 只换元数据，像素数据原样拷贝，不会重新压缩
        guard CGImageDestinationCopyImageSource(dest, src, options as CFDictionary, &error),
              let check = CGImageSourceCreateWithURL(tmp as CFURL, nil),
              let m = CGImageSourceCopyMetadataAtIndex(check, 0, nil),
              let tag = CGImageMetadataCopyTagWithPath(m, nil, "xmp:Rating" as CFString),
              let v = CGImageMetadataTagCopyValue(tag), Int("\(v)") == rating,
              let staged = FileImageSource(tmp) else { return nil }
        #if DEBUG
        beforeRatingPublication?(url)
        #endif
        guard matches() else { throw CocoaError(.fileWriteUnknown) }
        do { _ = try FileManager.default.replaceItemAt(url, withItemAt: tmp) }
        catch { return nil }
        // Foundation may preserve the old birth date. Follow the staged inode across publication.
        guard let info = staged.currentIdentity() else { throw CocoaError(.fileWriteUnknown) }
        let published = RawFileSafety.FileIdentity(info, volumeUUID: expected.volumeUUID)
        guard published.stillMatches(url) else { throw CocoaError(.fileWriteUnknown) }
        return published
    }

    /// 无损把 xmp:Label 写进支持内嵌 XMP 的文件；nil = 去掉 xmp:Label（文件本来就没有就不碰盘）
    private static func writeEmbeddedLabel(_ color: TagColor?, to url: URL) -> Bool {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let type = CGImageSourceGetType(src) else { return false }
        let existing = CGImageSourceCopyMetadataAtIndex(src, 0, nil)
        if color == nil {
            guard let existing, CGImageMetadataCopyTagWithPath(existing, nil, "xmp:Label" as CFString) != nil else { return true }
        }
        let meta: CGMutableImageMetadata
        let merge: Bool
        if let color {
            meta = CGImageMetadataCreateMutable()
            guard CGImageMetadataRegisterNamespaceForPrefix(meta, "http://ns.adobe.com/xap/1.0/" as CFString, "xmp" as CFString, nil),
                  CGImageMetadataSetValueWithPath(meta, nil, "xmp:Label" as CFString, color.xmpLabel as CFString) else { return false }
            merge = true
        } else {
            guard let existing, let copy = CGImageMetadataCreateMutableCopy(existing) else { return false }
            CGImageMetadataRemoveTagWithPath(copy, nil, "xmp:Label" as CFString)
            meta = copy
            merge = false
        }
        let savedTags = Marks.readTags(url)
        let tmp = url.deletingLastPathComponent().appendingPathComponent(".flipic-label-\(UUID().uuidString).\(url.pathExtension)")
        guard let dest = CGImageDestinationCreateWithURL(tmp as CFURL, type, CGImageSourceGetCount(src), nil) else { return false }
        let options: [CFString: Any] = [kCGImageDestinationMetadata: meta, kCGImageDestinationMergeMetadata: merge]
        var error: Unmanaged<CFError>?
        guard CGImageDestinationCopyImageSource(dest, src, options as CFDictionary, &error) else {
            try? FileManager.default.removeItem(at: tmp)
            return false
        }
        guard let check = CGImageSourceCreateWithURL(tmp as CFURL, nil),
              let m = CGImageSourceCopyMetadataAtIndex(check, 0, nil) else {
            try? FileManager.default.removeItem(at: tmp)
            return false
        }
        let tag = CGImageMetadataCopyTagWithPath(m, nil, "xmp:Label" as CFString)
        let readBack = tag.flatMap { CGImageMetadataTagCopyValue($0) }.flatMap { TagColor.fromXMP("\($0)") }
        guard readBack == color else {
            try? FileManager.default.removeItem(at: tmp)
            return false
        }
        do {
            _ = try FileManager.default.replaceItemAt(url, withItemAt: tmp)
            if !savedTags.isEmpty, Marks.readTags(url) != savedTags { _ = Marks.writeTags(savedTags, to: url) }
            return true
        } catch {
            try? FileManager.default.removeItem(at: tmp)
            return false
        }
    }

    // MARK: - 旁车 .xmp

    static func sidecarURL(for url: URL) -> URL {
        url.deletingPathExtension().appendingPathExtension("xmp")
    }

    private static func readSidecar(_ side: URL) -> Int? {
        readSidecarPacket(side)?.value(for: "Rating").flatMap(Int.init).map(clamp)
    }

    private static func readSidecarPacket(_ side: URL) -> XMPSidecarPacket? {
        guard let data = try? Data(contentsOf: side) else { return nil }
        let utf16 = data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF])
        guard let text = String(data: data, encoding: utf16 ? .utf16 : .utf8) else { return nil }
        return XMPSidecarPacket(data: data, text: text)
    }

    /// 已有旁车文件（Lightroom 等写的）只改评分这一项，其余内容原样保留
    private static func writeSidecar(_ rating: Int, to side: URL, matches: () -> Bool) -> Bool {
        updateSidecar(side, field: "Rating", value: String(rating), create: rating != 0, matches: matches)
    }

    /// 已有旁车文件只改 xmp:Label 这一项，xmp:Rating 和 Lightroom 的其他字段原样保留
    private static func writeSidecarLabel(_ color: TagColor?, to side: URL) -> Bool {
        updateSidecar(side, field: "Label", value: color?.xmpLabel, create: color != nil)
    }

    private static let sidecarWriteLock = NSLock()

    private static func updateSidecar(_ side: URL, field: String, value: String?, create: Bool,
                                      matches: () -> Bool = { true }) -> Bool {
        sidecarWriteLock.lock()
        defer { sidecarWriteLock.unlock() }
        guard matches() else { return false }
        let identity = RawFileSafety.FileIdentity(at: side)
        func publish(_ data: Data) -> Bool {
            let tmp = side.deletingLastPathComponent().appendingPathComponent(".flipic-xmp-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: tmp) }
            do {
                try data.write(to: tmp, options: .withoutOverwriting)
                #if DEBUG
                if field == "Rating" { beforeRatingPublication?(side) }
                #endif
                guard matches() else { return false }
                if let identity {
                    guard identity.stillMatches(side) else { return false }
                    _ = try FileManager.default.replaceItemAt(side, withItemAt: tmp)
                } else {
                    try RawFileSafety.renameExclusively(tmp, to: side)
                }
                return true
            } catch { return false }
        }
        let original: Data
        do {
            original = try Data(contentsOf: side)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            guard !RawFileSafety.pathExists(side) else { return false }
            guard create, let value else { return true }
            let attribute = "xmp:\(field)=\"\(value)\""
            return publish(Data(minimalXMP(attribute).utf8))
        } catch {
            return false
        }
        guard let identity, let text = String(data: original, encoding: .utf8), Data(text.utf8) == original,
              let packet = XMPSidecarPacket(data: original, text: text),
              let updated = packet.editing(field, to: value) else { return false }
        let data = Data(updated.utf8)
        guard data != original else { return true }
        guard let verified = XMPSidecarPacket(data: data, text: updated), verified.value(for: field) == value,
              (try? Data(contentsOf: side)) == original, RawFileSafety.FileIdentity(at: side) == identity
        else { return false }
        return publish(data)
    }

    private static func minimalXMP(_ attr: String) -> String {
        """
        <x:xmpmeta xmlns:x="adobe:ns:meta/" x:xmptk="Flipic">
         <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
          <rdf:Description rdf:about="" xmlns:xmp="http://ns.adobe.com/xap/1.0/" \(attr)/>
         </rdf:RDF>
        </x:xmpmeta>

        """
    }
}

private struct XMPSidecarPacket {
    private static let rdf = "http://www.w3.org/1999/02/22-rdf-syntax-ns#"
    private static let xmp = "http://ns.adobe.com/xap/1.0/"
    private static let markup = try! NSRegularExpression(
        pattern: #"<!--.*?-->|<!\[CDATA\[.*?\]\]>|<\?.*?\?>|<(?<name>[^\s!?/>][^\s/>]*)(?:"[^"]*"|'[^']*'|[^"'<>])*>|</[^\s>]+\s*>"#,
        options: [.dotMatchesLineSeparators])
    private static let attributes = try! NSRegularExpression(pattern: #"([^\s=/>]+)\s*=\s*(?:"([^"]*)"|'([^']*)')"#)

    private let text: String
    private let document: XMLDocument
    private let elements: [XMLElement]
    private let descriptions: [XMLElement]

    init?(data: Data, text: String) {
        guard !text.utf8.contains(0), !text.contains("<!DOCTYPE"),
              let document = try? XMLDocument(data: data, options: [.nodeLoadExternalEntitiesNever]),
              let root = document.rootElement(),
              let elements = try? document.nodes(forXPath: "//*").compactMap({ $0 as? XMLElement })
        else { return nil }
        let rdfRoots = root.uri == Self.rdf && root.localName == "RDF" ? [root]
            : (root.uri == "adobe:ns:meta/" && root.localName == "xmpmeta"
               ? (root.children ?? []).compactMap { $0 as? XMLElement }.filter { $0.uri == Self.rdf && $0.localName == "RDF" }
               : [])
        guard rdfRoots.count == 1, let rdf = rdfRoots.first else { return nil }
        self.text = text
        self.document = document
        self.elements = elements
        self.descriptions = (rdf.children ?? []).compactMap { $0 as? XMLElement }
            .filter { $0.uri == Self.rdf && $0.localName == "Description" }
    }

    private func properties(_ field: String) -> [XMLNode] {
        elements.flatMap { [($0 as XMLNode)] + ($0.attributes ?? []) }
            .filter { $0.localName == field && $0.uri == Self.xmp }
    }

    private func isSimple(_ property: XMLNode) -> Bool {
        guard descriptions.contains(where: { $0 === property.parent }) else { return false }
        if let element = property as? XMLElement {
            return (element.attributes ?? []).isEmpty && (element.children ?? []).allSatisfy { $0.kind == .text }
        }
        return property.kind == .attribute
    }

    func value(for field: String) -> String? {
        let matches = properties(field)
        guard matches.count == 1, let property = matches.first, isSimple(property) else { return nil }
        return property.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func editing(_ field: String, to value: String?) -> String? {
        let properties = properties(field)
        guard properties.count <= 1 else { return nil }
        if properties.isEmpty && value == nil { return text }
        let tokens = Self.markup.matches(in: text, range: NSRange(text.startIndex..., in: text))
        let openings = tokens.indices.filter { tokens[$0].range(withName: "name").location != NSNotFound }
        guard openings.count == elements.count,
              zip(openings, elements).allSatisfy({ index, element in
                  Range(tokens[index].range(withName: "name"), in: text).map { String(text[$0]) } == element.name
              }) else { return nil }
        let property = properties.first
        guard property.map(isSimple) ?? (descriptions.count == 1),
              let element = (property as? XMLElement) ?? (property?.parent as? XMLElement) ?? descriptions.first,
              let elementIndex = elements.firstIndex(where: { $0 === element })
        else { return nil }
        let tokenIndex = openings[elementIndex]
        let opening = tokens[tokenIndex]
        let name = opening.range(withName: "name")
        var result = text
        if let property, property.kind == .attribute {
            let attributes = NSRange(location: NSMaxRange(name), length: NSMaxRange(opening.range) - NSMaxRange(name))
            guard let token = Self.attributes.matches(in: text, range: attributes).first(where: {
                Range($0.range(at: 1), in: text).map { String(text[$0]) } == property.name
            }) else { return nil }
            let valueRange = token.range(at: 2).location == NSNotFound ? token.range(at: 3) : token.range(at: 2)
            guard let edit = Range(value == nil ? token.range : valueRange, in: text) else { return nil }
            result.replaceSubrange(edit, with: value ?? "")
        } else if let property {
            guard let openingRange = Range(opening.range, in: text), !text[openingRange].hasSuffix("/>"),
                  tokens.indices.contains(tokenIndex + 1),
                  let closing = Range(tokens[tokenIndex + 1].range, in: text),
                  let propertyName = property.name,
                  text[closing].hasPrefix("</\(propertyName)"),
                  text[openingRange.upperBound..<closing.lowerBound].firstIndex(of: "<") == nil
            else { return nil }
            let edit = value == nil ? openingRange.lowerBound..<closing.upperBound : openingRange.upperBound..<closing.lowerBound
            result.replaceSubrange(edit, with: value ?? "")
        } else if let value, let tagName = Range(name, in: text) {
            let namespace = element.resolveNamespace(forName: "xmp:\(field)")?.stringValue
            guard namespace == nil || namespace == Self.xmp else { return nil }
            let declaration = namespace == nil ? " xmlns:xmp=\"\(Self.xmp)\"" : ""
            result.insert(contentsOf: "\(declaration) xmp:\(field)=\"\(value)\"", at: tagName.upperBound)
        } else {
            return nil
        }
        return result
    }
}
