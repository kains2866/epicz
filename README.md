<p align="center">
  <img src="docs/icon-256.png" width="128" height="128" alt="epicz icon">
</p>

# epicz

English · [简体中文](README.zh-CN.md)

epicz is a native macOS photo viewer for browsing, culling, and exporting photos from Finder folders and your Mac’s System Photo Library.

[Download epicz 1.0.73](https://github.com/kains2866/epicz/releases/download/epicz-v1.0.73/epicz-1.0.73-universal-development.dmg) · [Release notes](https://github.com/kains2866/epicz/releases/tag/epicz-v1.0.73) · [Report an issue](https://github.com/kains2866/epicz/issues)

## Install

The universal DMG supports Apple silicon and Intel Macs running macOS 13 or later. Open the DMG and drag **epicz** into Applications.

Version 1.0.73 is signed with an Apple Development certificate and has no Apple notarization ticket. If macOS blocks the first launch because it cannot verify the developer, attempt to open epicz once, then confirm **Open Anyway** in **System Settings → Privacy & Security**. [Apple's installation guidance](https://support.apple.com/en-us/102445)

To browse, drag a photo or folder onto the window or use **File → Open**. Settings can also make epicz your default viewer for common image formats. Choose **Open System Photo Library** on the start screen or in the **File** menu to browse Photos albums.

## Edit a still image in Photos

Press `⇧F` to preview a LUT across photos. Browsing and saving a filter preset leave Photos untouched. Apply the filter to the current photo or start rotating or cropping to carry the look and its strength into the editor. Straighten inside Crop. Canceling a crop keeps your earlier changes.

| Action | Result |
| --- | --- |
| Save | Updates the current photo. Reopen to adjust the settings when epicz can verify the base image and LUT. |
| Save as New Photo | Keeps the source intact. After confirmation, the rendered look becomes the new original. Earlier adjustments cannot be undone individually. Writable regular albums also receive the copy. |
| Export to File… | Writes the current result to disk and keeps the draft open without changing Photos. |
| Discard Changes | Returns to the last saved version. |
| Revert to Original | After confirmation, removes all saved edits, including those made by other apps. |

If a LUT is missing, relink a `.cube` file with identical contents. For older edits, other apps’ adjustments or an unmatched base, you can start from the saved rendition. Saving may make the earlier settings unavailable. Share and Copy use the saved version. Live Photos have their own editor.

## Review photos in Cleanup Mode

Press `⇧⌘K` in a folder, Photos album or search results. In Photos, you can expand the scope to **Entire library**. Scanning continues automatically every 2,000 photos, including Live Photos. Standalone videos are counted separately. Cleanup uses local resources only. Download missing originals in Photos and rescan. Exact matches require identical resource groups. **Verify all resources** also reads originals without a candidate match.

Double-click a group or press Return to compare. Use Space to inspect, arrow keys to move between groups and Escape to return. **Visual duplicates** includes crops, color adjustments and re-encoded copies. **Photo quality** flags blur and closed eyes. Lock a photo to protect it across scans. **Not similar** dismisses only that pair of versions. Revisit decisions in **Later**, **Kept**, **Ignored** or **Reviewed**. Optional storage in **Settings → General → Cleanup Index** is off by default. Clearing it preserves review decisions.

**Add to pending deletion** only queues photos. Preview the list before confirming. If photos have changed, rescan first. In Finder folders, deleted files go to Trash. In Photos, **Remove from this album only** keeps the photos in your library. **Delete from entire library** also deletes them from synced devices. To recover them, open **Recently Deleted** in Photos.

Press `⌘Z` in the cleanup window to undo a folder Trash operation. In Photos, Command-click multiple stills and use **Copy Selected Images** below **Copy Image** to put the selection on the clipboard in display order.

## Photo workflows

Search for features, menu items and keys in **Settings → User Guide** or open the guide from the start screen. Hover over **?** in the upper right for current shortcuts, or click it for the guide and shortcut settings. With controls hidden, use **Help → Available actions**. Press `⌘/` to review and customize shortcuts.

| Feature | How to use it |
| --- | --- |
| Review bursts | In Cleanup Mode, review similar photos together. Photos uses capture times and visual similarity to suggest a frame, with closed-eye and blur indicators. Missing dates fall back to nearby matches. |
| Copy by rating | **Photo → Sort into Folders by Rating…** previews the visible photos by star count. Unique RAW/JPEG pairs use the higher rating. Unrated groups stay in place. For favorite-folder copies, select `.dop` or `.pp3` in the confirmation sheet to include verified sidecars. |
| Review before Trash | Under **Tools**, choose unmarked, unrated or outside the filmstrip selection. Review the filenames and ratings. The command protects selected, hidden, paired and uncertain items on supported local volumes. Use `⌘Z` to restore the latest batch. |
| Manage folder projects | Open Workbench from the start screen, the top-right toolbar or **Window → Workbench** (default `⌥⌘B`). Add folders with +. Double-click a project or use the pencil to change its group, color and status. Select photos and click Open to rate or mark them in the viewer. Click ↻ in Workbench to refresh progress. Each rated or marked photo counts once. |
| Share a Live Photo | Select one Live Photo and choose **File → Share Complete Live Photo…**. When native sharing is unavailable, confirm whether to share two files. Those files can include location and audio. |
| Adjust Live Photo exposure | In the System Photo Library, use **View → Edit Live Photo…** to preview exposure from −2 to +2 EV before saving. Revert removes all edits and restores the original pair. |
| Compare a delivered edit | Choose **File → Favorite folders → Before & After** and a destination. The current photo stays on the original side. A unique file with the same stem or an edited suffix opens automatically. Otherwise choose the edited image. |
| Edit a selection | Press `⌘E` to send the selection to an editor. A unique RAW partner takes priority over JPEG. Ambiguous matches keep the selected file. Confirm before opening more than 20 distinct files. |
| Apply a saved preset | In the export panel, press `⌥⌘1` through `⌥⌘9` in menu order. The shortcut applies settings while keeping destination confirmation separate. |
| Copy originals to a favorite folder | In a Finder folder, choose **File → Favorite folders → Add Favorite Folder…**. Choose a saved destination to confirm a copy of the current item or filmstrip selection. Merged pairs and recognized sidecars travel together. Name collisions get a number. Removing a favorite only removes the shortcut. If the drive is offline, reconnect it. If the folder moved, add it again. |
| Check eye focus | In a folder or the System Photo Library, press `E` on a still photo to center the eyes of the largest face with both eyes detected. Press `E` again to restore the previous view. Detection runs on your Mac using the displayed image. If you already assigned `E`, use **Photo → Zoom to Eyes** or customize the shortcut. |
| Select photos from a list | In a folder, choose **Photo → Match by File Name List…**. Paste names or complete number suffixes such as `IMG_0021.JPG, 0042`. Keep leading zeros. Only visible photos are considered. Review the preview and select the unique matches. Ambiguous entries are skipped, and a grouped RAW/JPEG pair counts once. You can then export the selection. |
| Browse and zoom | Scroll the mouse wheel over the main image to change photos, or hold `⌘` while scrolling to zoom. Set **Mouse wheel** to **Zoom** in **Settings → Mouse & Trackpad** to swap those actions. Trackpad gestures keep their existing settings. Arrow keys also change photos. |
| Search by content or text | Press `⌘F` and choose **All**, **Content**, or **Text** to search the current folder's filtered photo list. When RAW/JPEG grouping is on, only the displayed member is searched. Content search recognizes common categories and text search uses on-device OCR. Clear the query to restore the previous view. |
| Compare 2–9 photos | In a folder or Photos, select photos in the filmstrip and press `⌥C` to compare up to nine in order. Choose **Photo → Compare 2–9** or press `⌃⌘2` through `⌃⌘9` for a specific count. `C` and `⇧C` default to two and four. `Tab` switches panes, `⇧L` toggles synchronized zoom and pan, and `Esc` exits. |
| Compare original and edited photos | Press `B` to compare using a divider or opacity. epicz looks for a unique same-folder match with an `-edited`, `_edited`, `-编辑`, or `_编辑` suffix. If no unique match is found, choose both files manually. |
| Group RAW and JPEG | Turn on **Photo → Merge JPG and RAW** to group uniquely matched filenames in the same folder. JPEG is shown by default when browsing. `V` switches between the two files. |
| Import a LUT and save a look | Press `⇧F` to import a `.cube` 3D LUT, adjust its strength, and save a named filter preset. Supported cube dimensions are 17, 33, 64, and 65. |
| Save and reuse export settings | Choose **File → Export Presets…** for one photo or a selection. Presets can include format, quality, dimensions, color space, metadata options, a border, a watermark, and a LUT. Confirm the destination before exporting. |

- **Cull and review.** Rate photos, apply color tags, mark picks with `P`, or use Cleanup Mode (`⇧⌘K`) to review duplicates, similar shots, closed eyes, and blur. Press `I` for photo information.
- **Customize controls.** Edit bindings in **Settings → Shortcuts**. RAW/JPEG grouping and Export Presets can each be assigned a shortcut. Photo actions are also available from the main image and filmstrip context menus.
- **Change language.** Choose System Default or one of 14 interface languages in **Settings → General**. Quit and reopen epicz to apply the choice.

## Data and privacy

Photo search uses Apple Vision for classification and OCR on your Mac. epicz keeps recognized text and content classifications in a local index for folders and the system photo library. In **Settings → General → Search Index**, choose how long to keep the index after you last opened its source. The default is 30 days. **Do Not Store** moves the saved index to Trash. Search queries, search history, and photo pixels are excluded from the index. epicz does not upload photos for recognition.

The optional RAW/JPEG grouping changes how files are displayed. The existing `Flipic` Finder tag continues to identify picks.

The app uses its own bundle identifier, `io.github.kains2866.epicz`, for app data and preferences. The release ships without configured servers for update checks, feedback, or crash reports.

## Build from source

Build with a Swift toolchain that includes the macOS 26 SDK or later, such as Xcode 26 or later. The Swift and AppKit viewer targets macOS 13 or later.

```bash
git clone https://github.com/kains2866/epicz.git
cd epicz
bash build.sh
open build/epicz.app
bash scripts/test_app_identity.sh build/epicz.app
```

With XcodeGen installed, `xcodegen generate` generates the Xcode project from `project.yml`. `swift build` builds the development executable. `scripts/build_devid.sh` is the packaging path for distributors with a Developer ID certificate and Apple notarization credentials. See [`scripts/devid.env.example`](scripts/devid.env.example). Run `bash scripts/release_preflight.sh` on its own to build the universal Release app and run the bundle checks without signing credentials.

### Run the Photos regression suite

Run `bash scripts/run_photos_regression.sh` on macOS with the Swift toolchain and Python 3. The script runs the SwiftPM tests, the viewer self-tests in an isolated Debug app, and packaging checks in sequence. It prints the temporary directory that holds logs and fixtures. The native export panel test requires Accessibility access for the test runner.

The media tests use `independent-video.mp4`, `LIVE_0001.jpg`, `LIVE_0001.mov`, and `pair.dng` from the sibling `assets/photos-library-acceptance` directory. Linked Git worktrees also look next to the main checkout. Use `--fixtures /path/to/fixtures` to specify another directory of standalone media samples. Paths that resolve inside a Photos library bundle are rejected. Use `--list` to see the suite names, or pass specific names to run a subset. If a suite fails, the runner continues, lists failures at the end, and exits with status 1.

Run `swift test --filter EpiczLUTCoreTests` for the LUT parser, renderer, and preset storage tests. The regression runner includes these tests as `lut-core`. Use `epicz-lut-viewer-test` to check rendering through the AppKit viewer and export paths.

Run `swift test --filter PhotoSearchIndexCoreTests` for search index persistence, retention, and Photos deletion synchronization. The runner includes these tests as `photo-search-index`. `epicz-photo-search-test` covers integration with folder and Photos search, plus OCR.

Run `swift test --filter LibraryPicksCoreTests` for local picks, color labels, ratings, and filter rules. The runner includes these tests as `library-picks-core`.

Use `library-batch-core` to check batch cancellation and handoff validation, `photokit-protocol-core` to check resource identity and digesting, and `export-preset-core` to check the export preset store. `epicz-export-preset-test` covers the preset panels and batch export in the isolated app.

The `packaging` suite runs `scripts/release_preflight.sh` to build and inspect the universal Release app. It then launches the packaged viewer in an isolated home and checks for a visible window and a full-quality preview of a test image. This requires a macOS graphical session. The macOS CI workflow runs the SwiftPM suites and this packaging check, and keeps the logs and XCTest reports as an artifact.

## Acknowledgments

Thanks to **xmasdong**, the original author of [Flipic Lens](https://github.com/xmasdong/flipic), for the viewer and its open-source foundation. The inherited icon was developed from a CC0 Yangshuo skyline reference photo from Wikimedia Commons.

epicz is distributed under the [MIT License](LICENSE). The original copyright notice and license are included in the repository and the built application.
