import Foundation

package enum ExportSizeLimits {
    package static let minimumLongEdge = 64
}

/// Canvas settings shared by export presets and the border renderer.
package struct BorderSpec: Codable, Equatable {
    package enum Fill: Int, Codable { case white, black, blur, custom }
    /// 画布的宽:高；0:0 = 原比例。pixels = 宽高是画布的像素尺寸（自定义里填了大于 100 的数）
    package var w = 0, h = 0
    package var pixels = false
    package var fill = Fill.white
    /// 自选的颜色，0xRRGGBB（sRGB）
    package var rgb = 0xFFFFFF
    /// 照片离画布最近的边至少留多少（画布短边的百分比，0–20）。原比例和固定比例各记一份：原比例默认 5%，固定比例默认 0%（照片贴满一个方向）
    package var equalPercent = 5.0, fitPercent = 0.0
    /// 看图里另存的长边，0 = 原尺寸（照片保持全部像素）
    package var edge = 0, customEdge = false
    /// 底部印上拍摄参数（相机、镜头、焦距、光圈、快门、ISO、日期）
    package var showExif = false

    package init(w: Int = 0, h: Int = 0, pixels: Bool = false, fill: Fill = .white, rgb: Int = 0xFFFFFF,
                 equalPercent: Double = 5.0, fitPercent: Double = 0.0, edge: Int = 0, customEdge: Bool = false,
                 showExif: Bool = false) {
        self.w = w
        self.h = h
        self.pixels = pixels
        self.fill = fill
        self.rgb = rgb
        self.equalPercent = equalPercent
        self.fitPercent = fitPercent
        self.edge = edge
        self.customEdge = customEdge
        self.showExif = showExif
    }

    package init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        w = (try? c.decode(Int.self, forKey: .w)) ?? 0
        h = (try? c.decode(Int.self, forKey: .h)) ?? 0
        pixels = (try? c.decode(Bool.self, forKey: .pixels)) ?? false
        fill = (try? c.decode(Fill.self, forKey: .fill)) ?? .white
        rgb = (try? c.decode(Int.self, forKey: .rgb)) ?? 0xFFFFFF
        equalPercent = (try? c.decode(Double.self, forKey: .equalPercent)) ?? 5.0
        fitPercent = (try? c.decode(Double.self, forKey: .fitPercent)) ?? 0.0
        edge = (try? c.decode(Int.self, forKey: .edge)) ?? 0
        customEdge = (try? c.decode(Bool.self, forKey: .customEdge)) ?? false
        showExif = (try? c.decode(Bool.self, forKey: .showExif)) ?? false
    }

    /// 自定义画布：宽高 1–20000 的整数。都不超过 100 是比例，否则是像素尺寸（两边都至少 64）
    package static func parseCustom(_ a: String, _ b: String) -> (w: Int, h: Int)? {
        let t = { (s: String) in Int(s.trimmingCharacters(in: .whitespaces)) }
        guard let w = t(a), let h = t(b), (1...20000).contains(w), (1...20000).contains(h),
              max(w, h) <= 100 || min(w, h) >= ExportSizeLimits.minimumLongEdge else { return nil }
        return (w, h)
    }
}
