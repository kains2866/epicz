import Foundation

/// 访达的七种颜色标签。rawValue 是访达存的颜色序号：1 灰 2 绿 3 紫 4 蓝 5 黄 6 红 7 橙；
/// allCases 的顺序是菜单和快捷键里的顺序（红橙黄绿蓝紫灰，和访达侧边栏一致）
package enum TagColor: Int, CaseIterable {
    case red = 6, orange = 7, yellow = 5, green = 2, blue = 4, purple = 3, gray = 1

    package var index: Int { rawValue }

    /// 标准 XMP 颜色标签名（xmp:Label），Lightroom Classic、Bridge、Capture One、Photo Mechanic 均认英文标准名
    package var xmpLabel: String {
        switch self {
        case .red: return "Red"
        case .orange: return "Orange"
        case .yellow: return "Yellow"
        case .green: return "Green"
        case .blue: return "Blue"
        case .purple: return "Purple"
        case .gray: return "Gray"
        }
    }

    /// 识别 XMP 的 xmp:Label：标准英文、Lightroom 默认英文标签集（Select/Second/Approved/Review/To Do）及各国语言名
    package static func fromXMP(_ raw: String, localizedColor: (String) -> TagColor?) -> TagColor? {
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return nil }
        switch t.lowercased() {
        case "red", "select": return .red
        case "orange": return .orange
        case "yellow", "second": return .yellow
        case "green", "approved": return .green
        case "blue", "review": return .blue
        case "purple", "violet", "to do", "todo": return .purple
        case "gray", "grey": return .gray
        default: return localizedColor(t)
        }
    }
}
