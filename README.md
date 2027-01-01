<p align="center">
  <img src="docs/icon-256.png" width="128" height="128" alt="epicz · Obsidian Aperture">
</p>

# epicz

English · [简体中文](README.zh-CN.md)

**epicz is a Mac photo viewer for choosing which frames to keep.** Open a folder on an external drive to start reviewing a shoot, or browse albums in your System Photo Library.

When two portraits look equally sharp at first glance, put them side by side and zoom in on the same detail. Once the edits come back, slide a divider across the original and the finished image to see what changed.

[Download 1.0.88 for Mac](https://github.com/kains2866/epicz/releases/download/epicz-v1.0.88/epicz-1.0.88.dmg) · [Release notes and checksum](https://github.com/kains2866/epicz/releases/tag/epicz-v1.0.88) · [Report an issue](https://github.com/kains2866/epicz/issues)

## Open your first folder or album

The same disk image runs on Apple silicon and Intel Macs with macOS 13 or later. Open the DMG and drag **epicz** into Applications.

Version 1.0.88 carries an Apple Development signature and has not been notarized by Apple. If macOS blocks the first launch, verify where you downloaded the app before choosing **Open Anyway** in **System Settings → Privacy & Security**. [Apple’s guide to opening downloaded apps](https://support.apple.com/en-us/102445)

Drop a photo or folder onto the window. Use `←` and `→` or the mouse wheel to move through the photos. Hold `⌘` while scrolling to zoom. To work with albums, choose **Open System Photo Library** on the start screen.

In a folder or album, press `Tab` until the filmstrip has focus. Use `←` and `→` to move one thumbnail at a time. Hold `Shift` to extend or shrink the selection.

## Narrow down a shoot

Click a folder thumbnail while typing a search to view it without losing the cursor or text selection.

Gallery, Compare and Cleanup use the folder results visible when you enter. Returning ends the search and keeps other filters, such as ratings and picks.

In a folder, finish or cancel cropping or adding a border before changing photos or modes. Resolve any unsaved rotation when prompted. Cancelling keeps the current photo and selection.

Press `Return` to apply a crop. If you changed the crop or angle, `Esc` and **Cancel** ask before discarding the changes. Earlier rotations are kept.

In the gallery, an arrow key selects one thumbnail. Hold `Shift` to extend the selection. `Return` keeps the selection shown on screen.

The `+` and `−` buttons and zoom shortcuts stop at the grid limits. To open a photo with the slider, drag past the largest grid size and release.

Choose **View → Thumbnail Gallery** (`⇧⌘T` by default) in a folder or album. **Fit** shows the whole photo. **Fill** crops thumbnail edges to fill each cell. Command-click individual photos or Shift-click a range. Press `Return` or release the gallery slider at the far end to open the focused photo and keep your selection. Press `Esc` to return with your previous selection. Under **Settings → Viewing**, the gallery size slider stops at the largest grid size.

When you select multiple items, the gallery shows how many are selected out of the current results. A clock indicates a pending preview, a cloud indicates an iCloud item, and a warning triangle indicates that the preview failed. Click **Retry** or press `Space` on the focused thumbnail to check again locally. Open the item in single view to request a download.

1. **Make a first pass.** Press `P` on frames worth another look. Use stars or color labels to sort your picks and `I` to check camera settings. If the shoot spans several folders, open Workbench with `⌥⌘B` to track progress in each one.
2. **Compare the close calls.** Select 2–9 frames in the filmstrip and press `⌥C`. Press `⇧L` to pan and zoom the panes together. Return to a single portrait with `Esc`, then press `E` to inspect the eyes. Press `E` again to restore your view.
3. **Check the files behind each frame.** If you shot both formats, turn on **Photo → Merge JPG and RAW**. A unique pair in the same folder occupies one spot in the filmstrip. Press `V` to switch between the two files. Both stay on disk.

## Review duplicates and bursts in Cleanup Mode

**A scan batch contains up to 2,000 photos. A comparison group contains matching photos.** In Visual duplicates, `9 / 23` means you’re viewing the ninth of 23 groups. If B matches both A and C but A and C don’t match each other, B can appear in two groups, A–B and B–C.

1. **Choose what to scan.** Press `⇧⌘K` in a folder, album or search results. In the System Photo Library, you can also choose **Entire library**. epicz scans up to 2,000 photos at a time, continues automatically and compares photos across batches. It includes Live Photos and counts standalone videos separately. Download any iCloud-only originals in Photos before rescanning.
2. **Compare each group.** Double-click a photo or press Return to compare. The active photo gets keyboard focus so you can press `=` or `-` to zoom. In the grid, press Space to load just the selected photo in detail. Press Space again to compare at the same zoom with your selection intact. `←` opens the previous group and `→` opens the next. With three or more photos, `↑` and `↓` change photo B. `Esc` returns to the grid, where `Esc` closes Cleanup.
3. **Choose which photos to keep.** Press `1` for A or `2` for B. Each card’s keep button queues the other eligible photos in the whole group, including photos outside the current view. In groups of three or more, the button shows how many photos it will queue. To keep several, check at least two photos and use **Keep selected** in the bottom bar. If a card’s keep button would queue other photos in your multiple selection, epicz asks you to confirm. Press `⌘Z` to step back through your decisions, even after the final group. Hover over **Undo** to pause its six-second timer.
4. **Keep the current pair or skip it.** In **To review**, press `B` for **Keep** to keep photos A and B in the current comparison. In groups of three or more, you can still review the remaining matches. In **Photo quality**, **Keep** applies to the current photo. Under **Processed**, **Kept** shows those photos and any previously locked photos. Kept photos can still be part of another comparison. Before adding any of them to **Pending deletion**, epicz asks you to confirm that the new decision replaces the previous keep decision. In any of the four **To review** categories, press `S` for **Later** to skip the current comparison or quality photo and move to the next item. Skipped items stay in **To review** for another pass.
5. **Check where deletion applies.** The red **Delete all** button lists every eligible photo in the current group, including unchecked photos. Click the queue button to confirm. Press `Esc` to cancel or `⌘Z` afterward to undo the whole batch. Confirm deletion in **Pending deletion** under **Processed** to act on the originals. Rescan if files have changed. Folder files go to the Trash. Press `⌘Z` in the cleanup window to undo that move. In Photos, **Remove from this album only** keeps the originals in your library. **Delete from entire library** also removes them from synced devices. Recover them in **Recently Deleted** in Photos.

For pairs, use **Actions** to queue A or B individually, right-click the photo, or press `⌫` to queue the active photo. Pending size estimates for folders include verified companion files. Files in the Trash still use disk space. Open Help to see the shortcuts available in the active window.

Restoring files from the Trash refreshes open viewers of the destination folder. Rescan that folder in Cleanup before continuing. If only some files were restored, you can retry the remaining files. Use **Scan Again** to refresh the Trash list or **Show Details** to read and copy long errors.

Exact duplicates must match across all resources. Choose **Visual duplicates** to find crops, color edits and re-encoded copies. Check **Photo quality** for blur and closed eyes. Hover over a star to see why a photo is suggested. In visual duplicates and bursts, new comparisons can show what decided each choice, such as no detected closed eyes, higher sharpness or fewer clipped highlights and shadows. Older results may show only the count.

If **Delete all** is disabled, hover over it or use VoiceOver help to see what prevents photos from being queued and how many photos each reason applies to.

If a comparison shows **Preview only**, click **Retry** on that photo to reload its details locally at the same zoom. For an iCloud-only original, download it in Photos first.

Choose **Verify all resources** to check every original, including those without a potential match. If you often rescan the same photos, enable **Settings → General → Cleanup Index**. The index is off by default. Clearing it preserves your review decisions.

With the index enabled, you can resume a valid scan within five minutes of closing Cleanup. With full Photos access, epicz also saves the last completed **All Photos** scan on your Mac, including filenames, photo metadata and groups. A normal scan of unfiltered **All Photos** can sync changes automatically in the same library and sort order, including after a confirmed deletion. If the snapshot or change history is missing, epicz walks the library again and reuses matching analyses. Progress distinguishes resumed work, snapshot restores, cached analyses and new analyses. A paused scan waits for **Resume**.

Under **Settings → General → Cleanup Index**, you can also allow Cleanup to scan the photo library in the background while the app is running. This option is off by default and requires cleanup index storage and full access to Photos. It keeps the unfiltered **All Photos** snapshot current with the window open, minimized or closed. Reopening Cleanup can reuse the scan or its saved results.

If Photos keeps changing while **All Photos** is open in Cleanup, the window waits one minute after three quick retries and tries again automatically. Choose **Rescan** to retry sooner. With background scanning off, rescan manually if prompted once syncing settles.

With background scanning on, epicz checks for missed changes when your Mac wakes or the app becomes active. If a preview or original is unavailable locally, or the index cannot be saved, epicz retries after one minute and doubles the delay up to 32 minutes. Cleanup uses local resources only. It waits for Photos to download missing items and defers these retries during deletion checks.

Album, search and folder scans take priority. After they finish, background scanning resumes for **All Photos** without changing the scope you’re reviewing. Turning off background scanning preserves the index. **Clear Cleanup Index** also switches background scanning off and keeps your review decisions.

With full access to **All Photos**, epicz checks the saved pending list separately. Once the entire list is verified, you can confirm deletion while the scan continues. If grouping is incomplete, check that you have a copy you want to keep. Click **Unavailable** to see every pending photo whose preview or original couldn’t be read. Download the originals in Photos, then click **Retry** to check the pending list again. The main scan can stay paused.

In **Pending deletion**, press `⌫` to take only the selected photos off the list. If you select two of five photos, **Review all 5…** still opens the full list. Check the destination, both counts and all five names before confirming deletion or album removal. Click a filename in the confirmation to leave it and preview that photo. Press `Esc` to return to its position in the grid. You’ll need to confirm the list again. Matching numbers distinguish photos with the same name. If a photo has changed or disappeared, use **Actions → Remove unmatched deletion marks** to clear the obsolete marks.

## Find, edit and deliver photos

In Peek, resizing follows the photo’s proportions. The longer side stays at least 360 points when the screen allows. Leaving Peek restores the previous window size and position.

During a slideshow, press `Space` or `Return` to pause or resume. The pause indicator stays visible until you resume or stop.

The histogram moves above visible controls. It hides during Peek or when space runs out and returns automatically.

When selecting text in Info, use the arrow keys to move through the text. Press `Esc` to return to the active comparison pane before paging.

Gallery, Compare and Cleanup close the floating filter panel. The selected LUT preview resumes when you return to a still photo. Closing the folder clears the filter and eye zoom. Inspection tools use fresh results for the next folder.

When a photo has the wrong extension, choose **Fix Folder…** on its warning to review the affected files. Wait for repairs to finish before closing the window, changing folders or quitting. Your search stays open and matching photos stay selected, including renamed files.

| When you want to… | Try this |
| --- | --- |
| Find a shop sign you remember | Press `⌘F`, choose **Text** and enter the words on the sign. Choose **Content** to search by subject instead. |
| Stop a folder search | Stop keeps the matches already shown. If none have appeared, the original list stays in place. Choose **Clear Filter** or leave search to restore your selection. |
| Turn a client’s list into a selection | In a folder, choose **Photo → Match by File Name List…** and paste entries such as `IMG_0021.JPG, 0042`. Keep leading zeros. The preview lists video-only matches in the current view separately from missing names. Only photos can be selected. |
| Open the selection in an editor | Press `⌘E`. If a selected JPEG has exactly one RAW partner, epicz sends the RAW file to the editor. |
| Copy several library photos at once | Command-click still photos, then right-click and choose **Copy Selected Images** to copy them to the clipboard in display order. |
| Check a retouch against the original | Press `B` on a still photo. Files such as `IMG_0021.jpg` and `IMG_0021-edited.jpg` in the same folder can match automatically. Use `←` and `→` to review matched pairs, `↑` and `↓` to zoom, and `Esc` or `B` to return to the displayed pair’s folder photo. If the match is ambiguous, choose the other photo manually. |
| Deliver the same sizes every week | Save dimensions, format, color space, watermark and filter settings under **File → Export Presets…**. In the export panel, use `⌥⌘1` through `⌥⌘9` to recall a preset, then confirm the destination. |
| Limit the long edge or rename a batch | Enter a whole number of at least 64 pixels. Smaller legacy presets work until edited. Batch Rename accepts a starting number from 0 to 2147483647 and previews numbering and name conflicts. |
| Check a watermark before exporting | Choose **Watermark → Edit Watermarks…** in the export panel. The preview uses this export’s crop and filter, or a sample image if the photo is unavailable. |
| Save a watermark style | Use `⌘Z` to undo changes. **Apply** saves all edits together. **Cancel** discards them. Existing export presets keep their own copy of the style and logo. |
| Troubleshoot a missing export preview | Check the message above the preview and hover for details. If the photo’s color space is unsupported, use an RGB copy. |
| Keep a look when converting or framing | Batch Convert inherits the active LUT. Choose another LUT or None to override it. Border copies apply the look after cropping and rotation, before adding the frame. |
| Work in another window during export | Other windows stay available while you choose a folder, edit a watermark or manage presets. Finish or cancel the open dialog before exporting. Closing the batch window stops remaining work and keeps completed copies. |
| Copy originals with their companion files | Add a destination under **File → Favorite folders**. Choose it to review the copy, including recognized pairs and eligible sidecars. |
| Check a favorite folder | Wait for the access check. Read-only folders allow comparison. You can remove an unavailable folder from Favorites or reconnect its drive. |
| Copy photos by rating | Choose **Photo → Sort into Folders by Rating**. Cancel stops after the current group and keeps completed copies. Click **Reveal in Finder** in the summary to see folders that received copies. |

These are the default keys. Press `⌘/` to review or change them, or search **Settings → User Guide** by feature name. The interface is available in 14 languages.

Photo commands follow the focused viewer. Return to it after using a tool window. When copying files from Photos, paste within 30 minutes, before the temporary copies expire.

While you record a shortcut, the global shortcut for showing or hiding epicz pauses. Press `Esc` to stop recording without changing the binding.

Settings, Feedback, the watermark editor, Trash and Cleanup remember where you left them. Trash and Cleanup also remember their size. Additional Cleanup windows open offset from one another.

## Edit a photo in the System Photo Library

**Search Next Batch** keeps the current selection visible until a match arrives or the batch finishes empty. Stop before the first match to retry the same batch.

Library windows follow the shared name, capture date and modification date settings until you choose a sort in that window. **Follow Finder** uses library order. Size, creation date and date added apply to folders only. The library uses a monochrome backdrop for Glass. On macOS 14 or later, HDR requires both a compatible display and a compatible rendition from Photos. Changing HDR only checks locally.

Use **File → Export Original Resources…** to copy the original and optional companion files into a new folder. Longer transfers show a Cancel button in the window that started the export.

After you add photos to an album, remove them or undo the change, the window that started the operation shows the album and the number of photos affected. Removing a photo from an album keeps it in the library.

On a still image, press `⇧F` to load a `.cube` LUT and adjust its strength. Flip through several shots to see how the look holds up. Previews leave the library untouched. Choose **Apply to Current Photo** to start an edit, then rotate, crop or straighten as needed.

Importing identical `.cube` files selects the existing filter, even if the filename changed. Different contents with the same name remain separate.

Use **Manage LUTs** to remove or restore a filter in all windows. First switch it off in other views and update any presets that use it. Removing a filter hides it from the list. The imported copy stays on disk for saved Photos edits, and the original file stays untouched. **Delete Preset** only removes the preset.

At 0% strength the filter stays selected. New exports from folders or Photos start without it. Saved presets keep their settings.

While naming a preset, `Esc` cancels text input first. Press it again after editing ends to close the panel and keep the filter selected.

| What you want to keep | Choose | What happens |
| --- | --- | --- |
| An updated version of the current photo | Save | Photos records the edit. You can refine the settings later if epicz can verify the source image and LUT. |
| The existing photo and a finished copy | Save as New Photo | Photos gets a separate JPEG. The adjustments are baked into the copy and cannot be undone individually. |
| A file to send to someone | Export to File… | The current result goes to disk. Your draft stays open and the library version stays as it was. |

With the default bindings, `⌘S` saves a still-photo edit and `⌥⌘S` exports a copy. While browsing, `⌘S` opens export. Use `⌘Z` and `⇧⌘Z` to undo and redo completed adjustments. If Photos changes the source while you work, export the draft to a file while the photo is still accessible.

**Discard Changes** drops the current draft. **Revert to Original** removes every saved edit to that photo, including work done in other apps. Sharing and copying from the library use the saved version.

In the still editor, `Esc` closes the LUT panel first. Undo and redo keep it open. Info returns when you leave the editor or switch back from a RAW or JPEG original.

In both folders and Photos, Info shows shutter times such as `0.8 s` in decimal seconds and standard fractions such as `1/125 s` as reciprocals.

Drag the Live Photo exposure slider to preview in 0.1 EV steps. The previous frame stays visible while the new preview loads. Save becomes available when the latest adjustment is ready.

The Live Photo exposure editor asks you to save, discard or keep editing before closing, changing sources or quitting. After a failed revert, you can retry, close or stay. Choose **File → Share Complete Live Photo…** to send the pair. If the system cannot share it as one item, you can confirm sending the still and video separately. These files can include location data or audio.

## What stays on your Mac

Choose the default Info level and automatic caption translation in **Settings → Viewing**. Switching between **Essentials** and **All** applies to the current window. Translating or hiding a caption applies to that photo in this window. Caption translation requires macOS 15 or later.

**Show Map** lets Apple Maps load the area around photos in this window’s current folder until you close or reopen the source. In the System Photo Library it applies to one photo. **Always show** enables automatic loading in every window. Turning it off in **Settings → Viewing** also ends temporary automatic loading.

If a map fails to load, choose **Retry Map** to try again for this photo. Automatic loading stays as you set it.

Apple Vision identifies subjects and reads text on your Mac. Photos stay on the device during recognition. The local search index keeps recognized words and categories. It excludes image pixels, queries and search history.

By default, an index expires 30 days after you last opened its folder or library. Choose **Do Not Store** under **Settings → General → Search Index** to move saved indexes to the Trash. Feedback and crash reporting have no server configured.

In builds with feedback enabled, shorten messages to 5,000 characters or fewer and correct or clear an invalid email address to enable Send. Failed deliveries keep the draft.

## Check for updates

If you’re using 1.0.75 or earlier, install 1.0.76 or later manually from [GitHub Releases](https://github.com/kains2866/epicz/releases/latest). After that, epicz checks GitHub for a new stable release at launch, at most once a day by default. Turn off automatic checks in **Settings → General**. The request includes no photos, file paths, installation age or activation status.

Choose **epicz → Check for Updates…** to check at any time, view release notes or revisit a version you skipped by closing its banner.

- **Download** opens the DMG in your browser. Quit epicz, open the DMG and drag the new app into Applications. Versions through 1.0.77 need this manual step to get the first build with in-app updates. The same option remains available when the release only provides a DMG.
- **Update Now** downloads the update in epicz and shows its progress. After verification, choose **Quit and Update**. If a photo is still being saved, wait and choose **Check Again**. Use **Review Changes** to handle unfinished edits, then confirm again. Cancelling here keeps the current version and leaves your edits alone. Once installation is scheduled, quitting installs the update even if you hide the progress window.

During verification, **Cancel After Verification** keeps epicz open. **Cancel and Quit** waits for verification to finish, cancels the update and then checks for unsaved work. Choose **Stay in App** while waiting to withdraw the quit request.

`Return` confirms **Quit and Update** only when the update is ready and its window is in front. `Esc` cancels the download or the pending installation. During verification it requests cancellation after verification. If you have already requested a quit, `Esc` keeps epicz open. Once the update is scheduled, **Hide** leaves it scheduled.

In-app updates use [Sparkle](https://sparkle-project.org/) to verify the signed feed and ZIP against a public key embedded in epicz. Apple notarization is separate. The first installation may still require approval in System Settings.

## Build and test

epicz uses Swift and AppKit. The app runs on macOS 13 or later. Building it requires a toolchain with the macOS 26 SDK or newer, such as Xcode 26.

```bash
git clone https://github.com/kains2866/epicz.git
cd epicz
bash build.sh
bash scripts/test_app_identity.sh build/epicz.app
open build/epicz.app
```

<details>
<summary>Development builds, regression tests and packaging</summary>

Run `swift build` for a debug executable. To work in Xcode, install XcodeGen and run `xcodegen generate` with the checked-in [project.yml](project.yml).

```bash
swift test
bash scripts/run_photos_regression.sh --list
bash scripts/run_photos_regression.sh lut-core photo-search-index library-picks-core
bash scripts/run_photos_regression.sh --fixtures /path/to/fixtures
```

The regression runner needs Python 3. Supply suite names to run a subset. With no names, it runs the core tests, app self-tests in an isolated environment and packaging checks. The terminal output includes the log directory. The native export panel test needs Accessibility permission for the runner.

Media tests expect `independent-video.mp4`, `LIVE_0001.jpg`, `LIVE_0001.mov` and `pair.dng` in `../assets/photos-library-acceptance` by default. Linked worktrees also check beside the main checkout. Use standalone copies for fixtures. The runner rejects paths inside a Photos library package.

Run `bash scripts/release_preflight.sh` to build and inspect a universal Release bundle. In a graphical macOS session, `bash scripts/run_photos_regression.sh packaging` also launches the bundle and checks that the viewer displays a test image. For Developer ID signing and notarization, see [build_devid.sh](scripts/build_devid.sh) and its [example configuration](scripts/devid.env.example).

The default ad-hoc build uses browser downloads. For a universal Apple Development build with in-app updates, use the following commands on a signing Mac. Specify the full identity when more than one matches. The test uses a disposable key, a separate bundle identifier and a loopback server. The distribution script requires the matching EdDSA key in the login Keychain under the bundle identifier. It verifies both signatures and writes to a new directory under `build/` without publishing.

```bash
EPICZ_SIGN_IDENTITY="Apple Development" python3 scripts/test_sparkle_update.py
EPICZ_SIGN_IDENTITY="Apple Development" bash scripts/build_updates.sh
```

Increase both `CFBundleShortVersionString` and the integer `CFBundleVersion` for every release. Use the stable tag `epicz-vX.Y.Z` matching the short version. Attach `epicz-X.Y.Z.dmg`, `epicz-X.Y.Z.zip` and `appcast.xml` together before making it the latest GitHub release. Keep the generated files unchanged. The client checks GitHub’s latest release API and pins the feed and archive to the selected tag. Keep an encrypted backup of the signing key outside the repository. Replacing the public key without a signed migration breaks updates for existing installations.

To regenerate the app and documentation icons from the [1024 × 1024 Obsidian Aperture artwork](scripts/icon/epicz-obsidian.png) (vector source: [epicz-obsidian.svg](scripts/icon/epicz-obsidian.svg)), install uv and run `uv run scripts/icon/make_icon.py` on macOS.

</details>

## Origins and license

epicz is independently developed and maintained. It grew from **[Flipic Lens](https://github.com/xmasdong/flipic)**, an open-source photo viewer by **[xmasdong](https://github.com/xmasdong)**. We thank the original author for sharing that work.

Original work © 2026 xmasdong. epicz continues under the [MIT License](LICENSE). The source distribution and app bundle include the original copyright notice and full license text.
