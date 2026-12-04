/// 相机固件自己填进「说明」的占位文字，不是拍摄者写的。文件夹信息面板和图库详情共用。
enum CaptionBoilerplate {
    /// 只认整段完全相同的（不分大小写）
    private static let exact: Set<String> = [
        "olympus digital camera", "sony dsc", "samsung camera pictures", "exif_jpeg_picture",
        "pentax image", "digital camera", "default",
        // 华为 / 荣耀手机按拍照模式写的缩写
        "cof", "sdr", "dav", "oznor", "oznorwo", "ozedf", "mde", "btf", "bsh", "rhdr", "edf", "nor", "ptr", "fbt", "qrf", "bdr",
    ]

    static func matches(_ text: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if exact.contains(t) { return true }
        // KONICA MINOLTA DIGITAL CAMERA、KODAK Digital Still Camera 这类「品牌 + DIGITAL CAMERA」
        if t.range(of: "^[a-z][a-z .-]{0,24} digital (still )?camera$", options: .regularExpression) != nil { return true }
        // 无人机、运动相机把存储卡路径写进来：DCIM\100MEDIA\DJI_0001.JPG
        if t.range(of: "^dcim[\\\\/][^\\s]*$", options: .regularExpression) != nil { return true }
        return false
    }
}
