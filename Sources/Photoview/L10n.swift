import Foundation

enum AppLanguage {
    private static let preferenceKey = "appLanguage"
    static let available = Bundle.main.localizations.filter { $0 != "Base" }

    static var selection: String? {
        guard let language = UserDefaults.standard.string(forKey: preferenceKey),
              available.contains(language) else { return nil }
        return language
    }

    private static let launchSelection = selection

    static let bundle: Bundle = {
        guard let language = launchSelection,
              let resources = Bundle.main.resourceURL,
              let catalog = Bundle(url: resources.appendingPathComponent("\(language).lproj", isDirectory: true))
        else { return .main }
        return catalog
    }()

    static var identifier: String? {
        launchSelection ?? Bundle.main.preferredLocalizations.first
    }

    static func select(_ language: String?) {
        _ = launchSelection
        if let language, available.contains(language) {
            UserDefaults.standard.set(language, forKey: preferenceKey)
        } else {
            UserDefaults.standard.removeObject(forKey: preferenceKey)
        }
    }
}

/// 轻量本地化：key 是稳定标识，fallback 是简体中文；
/// Resources/<lang>.lproj/Localizable.strings 由 build.sh 拷进 App Bundle
enum L10n {
    static func t(_ key: String, _ fallback: String) -> String {
        AppInfo.branded(AppLanguage.bundle.localizedString(forKey: key, value: fallback, table: nil))
    }

    /// 只有部分语言才有的文字（比如中文界面的微信号）；没翻译时系统会返回 key 本身，这里换成 nil
    static func optional(_ key: String) -> String? {
        let s = AppLanguage.bundle.localizedString(forKey: key, value: nil, table: nil)
        return s.isEmpty || s == key ? nil : s
    }

    static func f(_ key: String, _ fallback: String, _ args: CVarArg...) -> String {
        String(format: t(key, fallback), arguments: args)
    }
}
