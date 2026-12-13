import Foundation

package struct WatermarkStyle: Codable, Equatable, Identifiable {
    package enum Kind: String, Codable, CaseIterable { case text, image }
    package enum Layout: String, Codable, CaseIterable { case tiled, single }
    package enum Anchor: String, Codable, CaseIterable {
        case topLeft, top, topRight, left, center, right, bottomLeft, bottom, bottomRight
    }
    package enum Tint: String, Codable, CaseIterable { case white, black, custom }
    package enum Edge: String, Codable, CaseIterable { case none, shadow, outline }

    package var id = UUID()
    /// 空 = 内置样式用跟着界面语言走的默认名字
    package var name = ""
    /// 内置样式的编号（WatermarkBuiltIn.rawValue）；自己建的是 nil
    package var builtIn: String?
    package var kind: Kind = .text
    /// 多行文字；认得 {date}（今天，yyyy-MM-dd）和 {name}（文件名，不含扩展名）。空 + 内置 = 用默认文字
    package var text = ""
    /// 图片水印：Watermarks 文件夹里的文件名（导入时复制进去，原图挪走也不影响）
    package var imageFile: String?
    package var layout: Layout = .tiled
    /// 平铺的倾斜角度（度，逆时针为正，默认 -30）
    package var angle = -30.0
    /// 平铺的疏密：每一块之间的空隙，以字号为单位的倍数
    package var spacing = 1.0
    package var anchor: Anchor = .bottomRight
    /// 单个水印离边的距离，占长边的比例
    package var margin = 0.025
    /// 文字：字号占长边的比例；图片：水印宽度占长边的比例
    package var size = 0.03
    package var opacity = 0.3
    package var tint: Tint = .white
    /// sRGB 的 r g b，0...1（tint == .custom 时用）
    package var customColor: [Double] = [0.5, 0.5, 0.5]
    package var edge: Edge = .none
    package var bold = false

    package static let sizeRange = 0.008...0.4
    package static let spacingRange = 0.0...6.0
    package static let marginRange = 0.0...0.3

    package init() {}

    // 每一项都容错：缺项、类型不对（比如以后的版本改了）就用默认值，数值夹在合理范围里，不丢整个样式
    package init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func v<T: Decodable>(_ k: CodingKeys, _ d: T) -> T { (try? c.decode(T.self, forKey: k)) ?? d }
        func clamp(_ x: Double, _ r: ClosedRange<Double>) -> Double { x.isFinite ? min(max(x, r.lowerBound), r.upperBound) : r.lowerBound }
        id = v(.id, UUID())
        name = v(.name, "")
        builtIn = try? c.decode(String.self, forKey: .builtIn)
        kind = v(.kind, Kind.text)
        text = v(.text, "")
        imageFile = try? c.decode(String.self, forKey: .imageFile)
        layout = v(.layout, Layout.tiled)
        angle = clamp(v(.angle, -30.0), -180...180)
        spacing = clamp(v(.spacing, 1.0), Self.spacingRange)
        anchor = v(.anchor, Anchor.bottomRight)
        margin = clamp(v(.margin, 0.025), Self.marginRange)
        size = clamp(v(.size, 0.03), Self.sizeRange)
        opacity = clamp(v(.opacity, 0.3), 0...1)
        tint = v(.tint, Tint.white)
        let rgb: [Double] = v(.customColor, [0.5, 0.5, 0.5])
        customColor = rgb.count == 3 ? rgb.map { clamp($0, 0...1) } : [0.5, 0.5, 0.5]
        edge = v(.edge, Edge.none)
        bold = v(.bold, false)
    }
}
