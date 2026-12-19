import Foundation

struct ExportPreviewFailure: LocalizedError {
    enum Stage { case read, decode, geometry, color, filter, encode }
    let stage: Stage
    let underlying: Error

    init(_ stage: Stage, _ error: Error) {
        self.stage = (error as? EpiczLUTError) == .unsupportedColorSpace ? .color : stage
        underlying = error
    }

    static func during<T>(_ stage: Stage, _ operation: () throws -> T) throws -> T {
        do { return try operation() }
        catch is CancellationError { throw CancellationError() }
        catch let failure as Self { throw failure }
        catch { throw Self(stage, error) }
    }

    static func viewer(_ error: Error) -> Self {
        if let failure = error as? Self { return failure }
        if let cocoa = error as? CocoaError { return Self(cocoa.code == .fileReadCorruptFile ? .decode : .read, error) }
        return Self(.filter, error)
    }

    var errorDescription: String? {
        switch stage {
        case .read: return L10n.t("exp.preview.read", "无法读取照片，请检查文件和访问权限。")
        case .decode: return L10n.t("exp.preview.decode", "无法解码照片，请检查文件是否损坏。")
        case .geometry: return L10n.t("exp.preview.geometry", "无法裁剪或缩放，请检查尺寸。")
        case .color: return L10n.t("exp.preview.color", "不支持这张照片的色彩空间，请使用 RGB 图像。")
        case .filter: return L10n.t("exp.preset.lutUnavailable", "LUT 无法使用")
        case .encode: return L10n.t("exp.preview.encode", "无法编码照片，请尝试其他格式。")
        }
    }
}
