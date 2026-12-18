#if DEBUG
import AppKit

@MainActor enum LanguageSelfTest {
    static func run(_ arguments: [String]) -> Never {
        let expectedSelection = arguments.first == "system" ? nil : arguments.first
        let expectedLanguage = expectedSelection ?? Bundle.main.preferredLocalizations.first
        guard let expectedLanguage,
              let resourceURL = Bundle.main.resourceURL,
              let expectedBundle = Bundle(url: resourceURL.appendingPathComponent("\(expectedLanguage).lproj", isDirectory: true))
        else { exit(2) }

        var checks = 0
        var failures = 0
        func check(_ result: Bool, _ message: String) {
            checks += 1
            if !result {
                failures += 1
                print("LANGUAGE FAIL: \(message)")
            }
        }
        func expected(_ key: String) -> String {
            AppInfo.branded(expectedBundle.localizedString(forKey: key, value: nil, table: nil))
        }
        func find(_ identifier: String, in view: NSView) -> NSView? {
            if view.identifier?.rawValue == identifier { return view }
            return view.subviews.lazy.compactMap { find(identifier, in: $0) }.first
        }

        check(AppLanguage.selection == expectedSelection, "persisted selection")
        check(AppLanguage.identifier == expectedLanguage, "language applied on launch")
        check(CaptionTranslation.targetLanguage == expectedLanguage, "caption translation language matches the UI")
        check(L10n.t("language-test.missing", "Fallback") == "Fallback", "missing key uses its fallback")
        check(L10n.optional("language-test.missing") == nil, "missing optional key remains absent")
        check(NSApp.mainMenu?.items.first?.submenu?.items.first?.title == expected("menu.about"), "translated app menu")

        let settings = SettingsWindowController.shared
        settings.show(.general)
        let root = settings.window?.contentView
        root?.layoutSubtreeIfNeeded()
        let popup = root.flatMap { find("app-language", in: $0) } as? NSPopUpButton
        let note = root.flatMap { find("app-language-restart", in: $0) } as? NSTextField
        let options = popup?.itemArray ?? []
        check(options.first?.title == expected("set.language.system"), "translated system default choice")
        check(popup?.accessibilityLabel() == expected("set.language"), "translated language control label")
        check(note?.stringValue == expected("set.language.restart"), "translated restart notice")
        check(Set(options.compactMap { $0.representedObject as? String }) == Set(AppLanguage.available),
              "language menu covers all bundled choices")
        check(options.count == AppLanguage.available.count + 1, "one entry per language and system default")
        check(options.dropFirst().allSatisfy {
            guard let language = $0.representedObject as? String else { return false }
            return $0.title == (Locale(identifier: language).localizedString(forIdentifier: language) ?? language)
        }, "language menu uses native names")
        popup?.menu?.update()
        check(!options.isEmpty && options.allSatisfy(\.isEnabled), "all language choices are enabled after menu validation")
        check(!options.isEmpty && options.allSatisfy { $0.action != nil },
              "all language choices have a menu action")
        let expectedItem = options.first { $0.representedObject as? String == expectedSelection }
        check(expectedItem != nil && popup?.selectedItem === expectedItem,
              "language menu loads the saved preference")

        let viewer = ViewerViewController()
        viewer.showAbout(nil)
        check(NSApp.windows.contains { $0.isVisible && $0.title == expected("menu.about") }, "translated viewer dialog")
        let about = AboutWindowController.shared.window
        let text = (about?.contentView as? NSScrollView)?.documentView as? NSTextView
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        check(!version.isEmpty && text?.string.hasPrefix("\(AppInfo.name) \(version)\n") == true &&
              text?.string.contains(expected("about.body")) == true, "About version and localized content")
        func openAbout() -> Bool {
            NSApp.mainMenu?.items.first?.submenu?.performActionForItem(at: 0)
            let visible = NSApp.windows.filter { $0.isVisible && $0.title == expected("menu.about") }
            return visible.count == 1 && visible.first === about
        }
        settings.window?.makeKeyAndOrderFront(nil)
        check(openAbout(), "menu reuses the visible About window")
        about?.performClose(nil)
        check(about?.isVisible == false && openAbout(), "menu reopens the closed About window")

        if arguments.count > 1 {
            let next = arguments[1] == "system" ? nil : arguments[1]
            if let popup, let menu = popup.menu,
               let index = options.firstIndex(where: { $0.representedObject as? String == next }) {
                menu.performActionForItem(at: index)
                check(popup.indexOfSelectedItem == index, "activating a menu item selects that language")
                check(AppLanguage.selection == next, "selection updates app preferences")
                check(AppLanguage.identifier == expectedLanguage && L10n.t("menu.about", "") == expected("menu.about"),
                      "existing UI language remains active until restart")
            } else {
                check(false, "requested language option exists")
            }
        }
        print("LANGUAGE \(expectedLanguage) checks=\(checks) failures=\(failures)")
        exit(failures == 0 ? 0 : 1)
    }
}
#endif
