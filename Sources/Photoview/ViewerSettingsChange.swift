import Foundation

enum ViewerSettingsChange: String {
    case sort, infoDock, mergeRawJPEG, fitFills, rotation, liveText, slideshow, hdr
    case thumbs, backdrop, transparencyGrid, fileName, videos, toolbar, rating
    case gallery = "thumbnailGallery"

    static func read(_ notification: Notification) -> Self? {
        guard let key = notification.userInfo?["what"] as? String else { return nil }
        return Self(rawValue: key)
    }
}
