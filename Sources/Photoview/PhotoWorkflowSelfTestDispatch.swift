#if DEBUG
import AppKit

@MainActor
extension AppDelegate {
    private func photoWorkflowFixtures(for flag: String) -> URL? {
        let arguments = CommandLine.arguments
        guard let index = arguments.firstIndex(of: flag) else { return nil }
        guard arguments.indices.contains(index + 1),
              let fixtures = RawPairSelfTest.isolatedFixtures(at: arguments[index + 1]) else {
            fputs("This self-test requires quiet mode, an isolated test bundle, and temporary fixtures.\n", stderr)
            exit(2)
        }
        return fixtures
    }

    func dispatchPhotoWorkflowSelfTest(buildMenu: () -> Void) -> Bool {
        if CommandLine.arguments.contains("--system-photo-library-scope-benchmark") {
            Timer.scheduledTimer(withTimeInterval: 0.05, repeats: false) { _ in
                exit(MainActor.assumeIsolated { LibraryScopeBenchmarkSelfTest.run() })
            }
            return true
        }
        if CommandLine.arguments.contains("--system-photo-library-scope-load-test") {
            Timer.scheduledTimer(withTimeInterval: 0.05, repeats: false) { _ in
                Task { @MainActor in exit(await SystemPhotoLibraryScopeLoadSelfTest.run()) }
            }
            return true
        }
        if CommandLine.arguments.contains("--cleanup-comparison-queue-test") {
            Timer.scheduledTimer(withTimeInterval: 0.05, repeats: false) { _ in
                Task { @MainActor in exit(await CleanupComparisonQueueSelfTest.run()) }
            }
            return true
        }
        if CommandLine.arguments.contains("--cleanup-comparison-panel-test") {
            Timer.scheduledTimer(withTimeInterval: 0.05, repeats: false) { _ in
                Task { @MainActor in exit(await CleanupComparisonPanelSelfTest.run()) }
            }
            return true
        }
        if let fixtures = photoWorkflowFixtures(for: "--thumbnail-gallery-test") {
            Theme.apply()
            buildMenu()
            Task { @MainActor in exit(await ThumbnailGallerySelfTest.run(in: fixtures)) }
            return true
        }
        if let fixtures = photoWorkflowFixtures(for: "--cleanup-window-test") {
            Theme.apply()
            buildMenu()
            Task { @MainActor in exit(await CleanupWindowSelfTest.run(in: fixtures)) }
            return true
        }
        if let fixtures = photoWorkflowFixtures(for: "--cleanup-mutation-test") {
            Task { @MainActor in exit(await CleanupMutationSelfTest.run(in: fixtures)) }
            return true
        }
        if photoWorkflowFixtures(for: "--epicz-search-index-settings-test") != nil {
            let passed = SettingsWindowController.shared.checkSearchIndexRetentionControl()
            NSLog("SEARCHINDEXSETTINGS summary failures=%d", passed ? 0 : 1)
            exit(passed ? 0 : 1)
        }
        if photoWorkflowFixtures(for: "--epicz-search-chrome-test") != nil {
            Theme.apply()
            buildMenu()
            Timer.scheduledTimer(withTimeInterval: 0.05, repeats: false) { _ in
                exit(MainActor.assumeIsolated { SystemPhotoLibraryHostSelfTest.run(searchChromeOnly: true) })
            }
            return true
        }
        if let fixtures = photoWorkflowFixtures(for: "--filmstrip-center-test") {
            Timer.scheduledTimer(withTimeInterval: 0.05, repeats: false) { _ in
                exit(MainActor.assumeIsolated { FilmstripCenterSelfTest.run(in: fixtures) })
            }
            return true
        }
        if let fixtures = photoWorkflowFixtures(for: "--system-photo-library-share-test") {
            exit(SystemPhotoLibraryToolsSelfTest.runShareTest(in: fixtures))
        }
        if let fixtures = photoWorkflowFixtures(for: "--system-photo-library-handoff-test") {
            Timer.scheduledTimer(withTimeInterval: 0.05, repeats: false) { _ in
                exit(MainActor.assumeIsolated { LibraryPhotoHandoffSelfTest.run(in: fixtures) })
            }
            return true
        }
        if let fixtures = photoWorkflowFixtures(for: "--system-photo-library-handoff-readback") {
            exit(LibraryPhotoHandoffSelfTest.readback(in: fixtures))
        }
        if photoWorkflowFixtures(for: "--system-photo-library-compare-test") != nil {
            Theme.apply()
            buildMenu()
            Timer.scheduledTimer(withTimeInterval: 0.05, repeats: false) { _ in
                exit(MainActor.assumeIsolated { SystemPhotoLibraryCompareSelfTest.run() })
            }
            return true
        }
        if photoWorkflowFixtures(for: "--system-photo-library-preview-test") != nil {
            Theme.apply()
            buildMenu()
            Timer.scheduledTimer(withTimeInterval: 0.05, repeats: false) { _ in
                exit(MainActor.assumeIsolated { SystemPhotoLibraryPreviewSelfTest.run() })
            }
            return true
        }
        if let fixtures = photoWorkflowFixtures(for: "--system-photo-library-live-test") {
            Theme.apply()
            buildMenu()
            Timer.scheduledTimer(withTimeInterval: 0.05, repeats: false) { _ in
                exit(MainActor.assumeIsolated { SystemPhotoLibraryLiveSelfTest.run(in: fixtures) })
            }
            return true
        }
        if let fixtures = photoWorkflowFixtures(for: "--system-photo-library-video-test") {
            Theme.apply()
            buildMenu()
            Timer.scheduledTimer(withTimeInterval: 0.05, repeats: false) { _ in
                exit(MainActor.assumeIsolated { SystemPhotoLibraryVideoSelfTest.run(in: fixtures) })
            }
            return true
        }
        if CommandLine.arguments.contains("--system-photo-library-picks-test") {
            // Issue #39 self-test: quiet mode plus an isolated app home; the test
            // itself only uses fakes and an isolated defaults suite.
            let arguments = CommandLine.arguments
            guard QuietTest.on, ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"]?.hasPrefix("/") == true,
                  let index = arguments.firstIndex(of: "--system-photo-library-picks-test"),
                  arguments.indices.contains(index + 1) else {
                fputs("The picks self-test requires quiet mode, an isolated app home, and a fixture directory.\n", stderr)
                exit(2)
            }
            buildMenu()
            Timer.scheduledTimer(withTimeInterval: 0.05, repeats: false) { _ in
                exit(MainActor.assumeIsolated { SystemPhotoLibraryPicksSelfTest.run() })
            }
            return true
        }
        if let fixtures = photoWorkflowFixtures(for: "--system-photo-library-edit-test") {
            Theme.apply()
            buildMenu()
            Timer.scheduledTimer(withTimeInterval: 0.05, repeats: false) { _ in
                Task { @MainActor in
                    do { try await LibraryEditingProviderSelfTest.run() }
                    catch { NSLog("LIBRARYEDITTEST provider failure %@", String(describing: error)); exit(1) }
                    Timer.scheduledTimer(withTimeInterval: 0.01, repeats: false) { _ in
                        exit(MainActor.assumeIsolated { SystemPhotoLibraryEditSelfTest.run(captures: fixtures) })
                    }
                }
            }
            return true
        }
        let lutLayoutOnly = CommandLine.arguments.contains("--system-photo-library-lut-layout-test")
        if photoWorkflowFixtures(for: lutLayoutOnly ? "--system-photo-library-lut-layout-test" : "--system-photo-library-lut-test") != nil {
            Theme.apply()
            buildMenu()
            Timer.scheduledTimer(withTimeInterval: 0.05, repeats: false) { _ in
                exit(MainActor.assumeIsolated { SystemPhotoLibraryLUTSelfTest.run(layoutOnly: lutLayoutOnly) })
            }
            return true
        }
        if let fixtures = photoWorkflowFixtures(for: "--system-photo-library-viewer-test") {
            Theme.apply()
            buildMenu()
            Timer.scheduledTimer(withTimeInterval: 0.05, repeats: false) { _ in
                MainActor.assumeIsolated {
                    let failures = max(SystemPhotoLibrarySelfTest.run(in: fixtures), SystemPhotoLibraryRotationSelfTest.run(in: fixtures))
                    exit(failures == 0 ? 0 : 1)
                }
            }
            return true
        }
        if photoWorkflowFixtures(for: "--system-photo-library-membership-test") != nil {
            Theme.apply()
            buildMenu()
            Timer.scheduledTimer(withTimeInterval: 0.05, repeats: false) { _ in
                exit(MainActor.assumeIsolated { SystemPhotoLibraryMembershipSelfTest.run() })
            }
            return true
        }
        if photoWorkflowFixtures(for: "--system-photo-library-deletion-test") != nil {
            Theme.apply()
            buildMenu()
            Timer.scheduledTimer(withTimeInterval: 0.05, repeats: false) { _ in
                exit(MainActor.assumeIsolated { SystemPhotoLibraryDeletionSelfTest.run() })
            }
            return true
        }
        if let fixtures = photoWorkflowFixtures(for: "--system-photo-library-test") {
            Theme.apply()
            buildMenu()
            Timer.scheduledTimer(withTimeInterval: 0.05, repeats: false) { _ in
                let (host, viewer, rotation) = MainActor.assumeIsolated {
                    (SystemPhotoLibraryHostSelfTest.run(), SystemPhotoLibrarySelfTest.run(in: fixtures),
                     SystemPhotoLibraryRotationSelfTest.run(in: fixtures))
                }
                Task { @MainActor in
                    let translation = await SystemPhotoLibraryToolsSelfTest.runHostedTranslationCancellation()
                    let search = await SystemPhotoLibrarySearchSelfTest.run()
                    exit(max(host, viewer, rotation, search, translation) == 0 ? 0 : 1)
                }
            }
            return true
        }
        if let fixtures = photoWorkflowFixtures(for: "--epicz-export-preset-test") {
            Timer.scheduledTimer(withTimeInterval: 0.1, repeats: false) { _ in
                let model = EpiczExportPresetsSelfTest.run(in: fixtures)
                let ui = EpiczExportPresetUISelfTest.run(in: fixtures)
                exit(model == 0 && ui == 0 ? 0 : 1)
            }
            return true
        }
        if let fixtures = photoWorkflowFixtures(for: "--epicz-export-preset-native-test") {
            Theme.apply()
            buildMenu()
            let window = newViewerWindow()
            guard let viewer = window.contentViewController as? ViewerViewController else { exit(1) }
            viewer.runNativePresetConfirmationTest(outDir: fixtures.path)
            return true
        }
        if let directory = photoWorkflowFixtures(for: "--epicz-lut-keyboard-test") {
            Theme.apply()
            buildMenu()
            Task { @MainActor in exit(await ViewerLUTKeyboardSelfTest.run(in: directory)) }
            return true
        }
        if let directory = photoWorkflowFixtures(for: "--epicz-lut-viewer-test") {
            Theme.apply()
            buildMenu()
            let controller = newViewerWindow()
            guard let viewer = controller.contentViewController as? ViewerViewController else { exit(1) }
            Task { @MainActor in
                let viewerResult = await EpiczLUTRenderingSelfTest.runViewer(viewer, in: directory)
                let renderingResult = await EpiczLUTRenderingSelfTest.run(in: directory)
                exit(max(viewerResult, renderingResult))
            }
            return true
        }
        return false
    }

    func dispatchPhotoSearchSelfTest(buildMenu: () -> Void) -> Bool {
        if CommandLine.arguments.contains("--epicz-photo-search-test") {
            guard QuietTest.on else { exit(2) }
            Task { @MainActor in exit(await EpiczPhotoSearchSelfTest.run(includeVision: true)) }
            return true
        }
        if photoWorkflowFixtures(for: "--epicz-library-search-test") != nil {
            buildMenu()
            Task { @MainActor in exit(await SystemPhotoLibrarySearchSelfTest.run() == 0 ? 0 : 1) }
            return true
        }
        return false
    }
}
#endif
