<p align="center">
  <img src="docs/icon-256.png" width="128" height="128" alt="Flipic Lens icon">
</p>

<h1 align="center">epicz</h1>

<p align="center"><b>English</b> · <a href="README.zh-CN.md">简体中文</a></p>

<p align="center">
  A Mac photo viewer based on <a href="https://github.com/xmasdong/flipic">Flipic Lens by xmasdong</a>.
  <a href="#building-from-source">Build epicz from source</a>.
</p>

<p align="center">
  <a href="https://github.com/xmasdong/flipic/releases/latest/download/Flipic.dmg"><b>Upstream Flipic Lens download</b></a>
  ·
  <a href="https://flipic.app/en/">Upstream website</a>
  ·
  <a href="https://github.com/xmasdong/flipic/releases">Upstream release notes</a>
</p>

<p align="center">
  <a href="https://github.com/xmasdong/flipic/releases/latest"><img src="https://img.shields.io/github/v/release/xmasdong/flipic?label=release&color=444" alt="Latest release"></a>
  <img src="https://img.shields.io/badge/macOS-13%2B-444" alt="macOS 13 or later">
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-444" alt="MIT"></a>
</p>

<p align="center">
  <a href="docs/media/flipic-lens-demo.mp4"><img src="docs/media/demo.webp" width="960" alt="Flipic Lens 38-second overview: RAW arrow-key paging, 100% focus zoom, XMP ratings, H/J/K/A overlays, AI blink cleanup, Pro Workbench, film LUTs and EXIF frames"></a>
</p>

<p align="center"><sub>38-second product film: RAW paging, 0-key 100% focus, XMP stars, free H/J/K/A overlays, on-device blink cleanup, Pro Workbench, film/LUTs &amp; EXIF frames. <a href="docs/media/flipic-lens-demo.mp4">Full-quality 1600×900 video (with sound)</a></sub></p>

After a shoot I wanted to go through the photos first, but Preview isn't built for flipping through hundreds of shots and Lightroom wants an import first. So I made Flipic Lens: double-click any photo in the folder, arrow through, star the ones you like, and the stars are still there in Lightroom. Most of the people using it now are photographers, and a lot of the features came from them. The download is about 9.3 MB, there is no account, and photos are processed only on your Mac.


## Culling a shoot

1. Copy the card to your Mac and double-click any photo. There is no import and no library; Flipic Lens reads the folder as it is.
2. Page with ← →. To check focus, point at the eyes and hold 0 to see that spot at 100%; let go and it fits again. Not sure which frame of a burst to keep? Press C to put two side by side.
3. Rate with 1–5 (press the same number again to clear), mark keepers with P.
4. For an event with hundreds of shots, press ⇧⌘K and let Cleanup Mode group similar bursts, closed eyes and blurry frames first; you decide what to delete.
5. When you're done, ⇧P shows only marked photos (or show only a minimum rating) and ⇧⌘E copies them out. To edit a few, click the first one in the thumbnail strip and Shift-click the last (Command-click adds or removes one), then ⌘E opens them all in Lightroom or Capture One, where your ratings are already waiting; ⌘C copies the files.

## Why it works this way

**No import.** Flipic Lens doesn't copy your photos or build a library of its own, so closing it leaves nothing behind. The photos stay in their folders and you keep organizing them however you already do. The only thing written elsewhere is Cleanup Mode's analysis, in `~/Library/Caches/Flipic`, which is safe to delete.

**Ratings as XMP.** Stars are saved as standard XMP, which Lightroom, Bridge and Capture One read, so you never rate twice. JPEG and HEIC only get their metadata changed and are not recompressed; camera RAW ratings go into a .xmp file with the same name, and the RAW itself is never touched.

**Marks as Finder tags.** P adds a Finder tag called Flipic instead of changing the photo. Click the tag in the Finder sidebar and every marked photo is there, with or without Flipic Lens.

**Fast paging.** Photos are decoded at the size your screen needs, and the original is read only when you zoom in far enough to see a difference. The next few photos are prepared one at a time in the background so they don't compete with the one you're looking at, and the cache is capped by how much memory your Mac has, so an 8 GB machine isn't swamped. That's why 48-megapixel images keep up when you hold an arrow key.

**Files that belong together move together.** RAW + JPG pairs and RAW .xmp files are deleted, moved and exported together, so you never end up with half a pair.

**Cleanup runs on your Mac.** It uses macOS's own Vision framework to measure sharpness, find faces and closed eyes, and compare similarity on your machine; nothing is uploaded. It only groups and suggests; you decide what goes.

## Install upstream Flipic Lens

1. Download [Flipic.dmg](https://github.com/xmasdong/flipic/releases/latest/download/Flipic.dmg)
2. Open the disk image and drag Flipic Lens into Applications
3. The first time you launch it, macOS reminds you the app came from the internet; click Open

Or with [Homebrew](https://brew.sh):

```sh
brew install xmasdong/flipic/flipic-lens
```

Requires macOS 13 Ventura or later, on Apple silicon or Intel. The app is signed with a Developer ID and notarized by Apple. Release notes are on the [Releases](https://github.com/xmasdong/flipic/releases) page.

To make Flipic Lens your default viewer, open Settings (⌘,) and click Make Default Viewer under General; common image formats and camera RAW are set in one go. You can also Control-click an image in Finder, hold ⌥ and choose Always Open With › Flipic Lens.

Then use it like Quick Look: select a photo in Finder, press ⌘↓ to open it, page with the arrow keys, and press Esc to close (turn on Esc Closes Window in Settings first). The Space key in Finder belongs to the system's Quick Look and can't be taken over by another app.

## Features

**Viewing**

- Culling: press P to mark the photos you want (a same-name RAW is marked too) and ⇧P to show only marked ones. Marks are a Finder tag named Flipic, so the photo files are not changed and the tag in the Finder sidebar lists them all, ready to select and drag.
- Filter by rating: View › Show by Rating shows N stars and up, and File › Export to Folder… (⇧⌘E) copies or moves the photos shown in one go, numbering name clashes and taking RAW rating sidecars along.
- Inspection overlays (all free): press H for a live RGB & luma histogram with shadow/highlight clipping %, J for red/blue highlight and shadow clipping zebras, K for cyan focus peaking, and A to show the camera AF point (EXIF SubjectArea, XMP MWG-RS, Sony and Fujifilm MakerNotes). Overlays stay aligned after 90° rotation.
- Quick sort (`⇅`) & filmstrip wheel paging: click `⇅` at the top right of the viewer (or right-click › Sort By) to switch between Same as Finder, Name, Capture Date, Date Modified, Date Created, Date Added, Size, Kind or Rating without opening Settings. Hover over the bottom filmstrip and roll the mouse wheel vertically (or click mouse side buttons 3/4) to flip photos while two-finger horizontal swipe scrolls the strip.
- Deep ExFAT & external drive acceleration: screen-sized previews and thumbnails for external hard drives, ExFAT SD cards and network shares cache automatically to your Mac's internal SSD (500 MB LRU cap; toggle or clear in Settings › Viewing), paired with POSIX sequential large-chunk reads, 4 MB prefix RAW embedded-preview scanning, single-lane per-volume I/O and zero Finder-tag/AppleDouble seeks on slow storage.
- Side-by-side compare: C for two photos, Shift-C for four, with zoom and position synced so you can check focus and expressions across a burst. Hold ⌥ to nudge one pane on its own, and Shift-L turns syncing off.

![Inspection suite: live histogram, highlight zebras, focus peaking and camera AF point](docs/shots/inspect-suite-en.webp)
- The bottom toolbar can be turned off in Settings if you prefer shortcuts and menus.
- Open several windows at once: opening another photo from Finder while one is showing starts a new window (Settings can switch back to replacing it), and File › New Window is ⌘N.
- Holding an arrow key keeps up: every key press changes the photo, a slightly soft version first and sharp as soon as you stop, even on Macs short on memory.
- Paging stops at the last photo with a small bounce instead of jumping back to the first one; turn looping on in Settings › Viewing.
- Text in photos is selectable: pause on a photo and you can select and copy its text, or right-click to look it up or translate, as in Preview. To grab everything, use Photo › Copy All Text in Image (⌥⌘C). Recognition runs on your Mac and never during fast paging; automatic recognition can be turned off in Settings › Viewing.
- Live Photos: when a HEIC or JPG has a same-named MOV carrying Apple's Live Photo marker, a LIVE label appears at the top left; hover over it to play the clip over the photo, or press Option-L. Deleting, moving, copying and renaming take the MOV along, so a pair is never split.
- While the photo fits the window, drag anywhere on it to move the window; once zoomed in, dragging pans the photo.
- Move the pointer and the file name shows at the top left, with photo info, pin and share at the top right; they fade together with the toolbar.
- Page through every image in the folder with ← →, sorted by name, date taken, date modified, date created or file size. Your sort order is remembered.
- Press Space for a Quick Look style preview: the window wraps itself to the photo's aspect ratio. Press Space again to go back. Turn on wrapping when opening a photo in Settings and photos opened from Finder start this way, with every photo you page to wrapped as well.
- Rest the pointer on any detail and hold 0 to see it at 100% right there; release 0 to go back. Swipe left or right with two fingers on the trackpad to change photos (left for the next one). Pinch to zoom on the trackpad; double-click also toggles between fit-to-window and 100%. Photos are decoded at screen size first, and the full-resolution original loads only when you zoom in far enough to need it, which keeps memory use low.
- Photos switch instantly when you page; if you like a crossfade, turn on Fade Between Photos in Settings.
- The scroll wheel zooms around the pointer by default. If you would rather flip photos with it, change it in Settings; ⌘ + scroll then zooms. If you reversed your wheel with a tool like Mos, you can reverse the zoom direction too, and paging can be reversed so a downward swipe goes back, like on a phone.
- Panning a zoomed photo stops at its edges, so no empty space slides in. Thumbnails come in small, medium, large and extra large.
- HDR photos (iPhone HEIC, JPEGs with a gain map and more) can be shown in HDR, with highlights brighter than regular white, as in Preview. Turn it on in Settings; it is off by default and needs macOS 14 and an HDR-capable display.
- Nothing but the photo by default. Press I for camera, lens, shutter speed, aperture, ISO, date taken, size, color depth, color profile and, when the photo has GPS data, the location, which opens in Maps; Esc closes it.

**Star ratings**

Press 1 to 5 to give a photo one to five stars; press the same number again to clear it (No Rating is also in the right-click menu). Rated photos show their stars at the bottom center of the window. Ratings are written as standard XMP: into the file itself for JPEG, HEIC and TIFF (metadata only, no recompression), and into a same-name .xmp sidecar for proprietary RAW formats such as Sony, Canon and Nikon, so the RAW file is never touched. Lightroom, Bridge and Capture One read them. A RAW and the JPEG with the same name are rated together.

**Cleanup Mode**

After an event or a conference shoot with hundreds of frames, press ⇧⌘K. Flipic Lens checks the whole folder on your Mac and sorts the results into four groups: similar bursts, exact duplicates, closed eyes, and blurry or out-of-focus shots. In every burst it suggests the sharpest frame where nobody is blinking as the keeper and checks the rest; for closed eyes, it outlines the face it flagged.

Nothing is deleted until you press Move to Trash, and ⌘Z puts the files back. A RAW file and the JPEG with the same name are treated as one photo. Detection can be wrong, so give the selection a quick look before you delete.

![Cleanup Mode](docs/shots/cleanup-en.webp)

**Batch tools and more**

- Fix mismatched image extensions (free): detects PNG/WebP/HEIC/GIF/AVIF files mistakenly saved as `.jpg` (which break Mac Finder thumbnails and Photoshop) via a viewer banner, Photo Info (`I`) card, right-click menu, or `Tools › Fix Mismatched Extensions…` with lossless rename or real-JPEG conversion
- Convert a whole folder to JPEG, PNG or HEIC; converted files go into a subfolder and the originals stay untouched
- EXIF template batch rename (`{date}`, `{time}`, `{camera}`, `{focal}`, `{name}`, `{seq}`) with presets, live preview and companion `.xmp`/`.MOV` sync
- EXIF photo frame (`⇧B`): typesets camera, lens, focal length, aperture, shutter speed, ISO and date along white, black, blurred or custom borders with automatic contrast; works in single save, Export, Batch Convert and Pro presets
- Film looks (`⇧F`) & export watermarks (free): two built-in film looks (Warm Portrait and Classic B&W) with Strength, Grain and Halation sliders, plus text/logo watermarks with `{index}` sequence numbers in Export and Batch Convert
- XMP color labels (`6–9`, synced with both Finder tags and standard `xmp:Label`), export camera/lens serial stripping, and size/long-edge limits

![EXIF photo frame](docs/shots/exif-frame-en.webp)
- Rotate and save back to the file without quality loss: JPEG, HEIC and camera RAW (ARW, NEF, CR2, CR3, RAF, ORF, RW2, PEF, DNG and more) only get their orientation tags rewritten, the image data is untouched
- Slideshow with 1, 2, 3, 5 or 10 seconds per photo and a 0.5 to 3 second crossfade, set separately from paging; click the photo to pause and click again to resume, with paging and rating available while paused; the thumbnail strip and toolbar hide while you leave the mouse alone
- Export compressed copies, set as desktop picture, move to Trash

**Hand off to your editor**

Pick Photoshop, Lightroom, Capture One or any other app in Settings, then press ⌘E to open the current photo in it. If a RAW file with the same name sits next to the JPEG, the RAW is what gets opened. File › Open With and the right-click menu let you pick a different app on the fly.

To jump between your editor and Flipic Lens, record a global shortcut in Settings › Shortcuts: press it in any app to bring Flipic Lens to the front, and again to hide it.

**Settings and shortcuts**

Every setting lives in one window (⌘,), split into General, Viewing, Mouse & Trackpad and Shortcuts. Every shortcut can be changed there, including to a single key (for example Delete or D for Move to Trash), and combinations with ⌘ show up in the menus.

**Formats and languages**

JPEG, PNG, HEIC, WebP, animated GIF, TIFF, AVIF, JPEG XL (macOS 14 or later), PSD, TGA, OpenEXR and common camera RAW formats (ARW, CR2, CR3, NEF, RAF, DNG and more). Any other image format macOS can decode opens too. The interface is available in 14 languages and follows your system setting.

## Keyboard shortcuts

| Key | Action |
|---|---|
| ← → | Previous / next photo |
| ↑ ↓, scroll wheel | Zoom in / out (the wheel can be switched to paging) |
| Space | Preview fitted to the photo; press again to exit |
| 0 (hold) | 100% at the pointer while held; release to fit |
| Double-click | Fit to window / 100% |
| 1–5 | Rate one to five stars; same number again clears |
| 6–9 | Red, yellow, green, blue color labels (Finder + standard `xmp:Label`) |
| P / ⇧P | Mark keeper / filter to marked photos |
| H / J / K / A | Live histogram / clipping zebras / focus peaking / camera AF point |
| C / ⇧C | Side-by-side compare (2 or 4 photos) |
| I | Photo info panel (Esc also closes it) |
| ⇧I | Switch photo info between Essentials and All; captions stored in the file (IPTC Description) are shown at the top and can be translated on-device (macOS 15+) |
| Esc | Back to fit; with Esc Closes Window on in Settings, closes the window when fitted |
| T | Thumbnail strip (scroll vertically over the strip to flip photos) |
| R / L | Rotate right / left (lossless for JPEG, HEIC and RAW) |
| ⇧R / ⇧B | Crop & Straighten / EXIF photo frame |
| ⇧F | Film Looks & custom `.cube` 3D LUT panel |
| S | Slideshow |
| Return | Rename |
| ⌘S | Export a compressed copy (with optional watermark, film look, EXIF frame, serial strip) |
| ⌥⌘C | Copy All Text in Image |
| ⌘⌫ | Move to Trash (can be changed to a single key) |
| ⌘Z | Put back the last deleted photo |
| ⌘E | Edit in your photo editor |
| ⌥⌘B | Workbench (Pro) |
| ⇧⌘K | Cleanup Mode |
| ⇧⌘C / ⇧⌘B | Batch convert / EXIF template batch rename |
| ⌘, | Settings (change any shortcut here) |

## Pro

Viewing, rating, color labels, marking, inspection overlays (`H/J/K/A`), EXIF photo frames (`⇧B`), filtering, export, watermarks, side-by-side comparison and Cleanup Mode stay free, and all of that code is in this repository (MIT).

Flipic Lens Pro is for photographers who cull and deliver hundreds or thousands of shots at a time. It is a one-time purchase ($12.99), and every download includes a 7-day trial:

- **Workbench** (`⌥⌘B`): manage each shoot as a project in a collapsible sidebar (`⌃⌘S`) with five views—Grid, Grid + Preview, Filmstrip (`T`, with mouse-wheel photo flipping), Single, and **2–9 photo multi-pane Compare** (adaptive full-bleed grids like 3+2 with synced zoom/pan/eye-zoom). Live per-star split-pill counts (`★1`–`★5`), quick sort (`⇅`), Blink/Blur/Burst filters, and a docked one-screen **Photo Info card** on the right (`ⓘ` / `I` / `⇧I`, auto-floating on narrow windows) synced to the active selection or compare pane.
- **Find by content & text** (`⌘F`): type "dog", "beach", "night", or words printed inside a photo ("invoice", "WiFi password") to filter locally; optional ~141 MB model enables natural-language phrase search completely offline.
- **Match from a client's filename list**: paste a client's messy list of filenames or trailing numbers from chat or email to match across extensions (`.JPG` → `.ARW`/RAW) and RAW+JPG pairs, then filter, mark or export originals.
- **All 10 Film Looks + custom `.cube` 3D LUTs** (`⇧F`): eight additional film looks plus importing your own 17/33/64/65-point `.cube` 3D LUTs from Sony, Fujifilm, DaVinci Resolve or Adobe, with live swatches, Strength slider, Export and Export Presets (`⌥⌘1–⌥⌘9`).

![Workbench Filmstrip and Photo Info card](docs/shots/pro-workbench-en.webp)

![Workbench 5-photo multi-compare synced with Photo Info card](docs/shots/pro-compare-en.webp)

Other Pro features: press `E` to zoom straight to the subject's eyes (paging keeps the spot), burst-aware per-person closed-eye checks in Cleanup Mode, before/after comparison (hold `\` to switch, split line, opacity), merged JPG + RAW pairs (`V` to toggle), sort into subfolders by rating, favorite folders on `⌥1–⌥9`, delete unpicked shots, batch send to your editor, and custom linked sidecar files. Pro code is not in the public repository, so building from source gives you the free edition. See [flipic.app/en/pro](https://flipic.app/en/pro/).

## Privacy

epicz stores caches under `io.github.kains2866.epicz`. Update checks, feedback submissions, and crash reports have no server configured by default. The existing `Flipic` Finder tag still identifies picked photos. The following describes upstream Flipic Lens.

Flipic Lens has no account and only reads the images you open. By default it checks for updates automatically once a day (you can turn this off in Settings), and you can also choose Check for Updates… yourself. Each check fetches a version file (version.json) from the website; the request carries the app’s version number, how long ago the app was installed as one of three ranges (under 7 days, 7–29 days, 30 days or more) and whether Pro is activated, plus a flag when you started the check yourself. It carries no identifier and no exact install date or day count. The server only adds to counters by date, country, app version, install-age range and Pro flag; it keeps no IP addresses and there is no account or device identifier (Pro also reads the list of keys revoked after refunds from that file); only Update Now downloads the new version from GitHub Releases, checks its signature and Apple notarization, and replaces the app. Cleanup Mode keeps its analysis in `~/Library/Caches/Flipic` and never writes anything into your photo folders. Only when you rate a photo does Flipic Lens write the rating into its metadata or a same-name .xmp file. Five other things connect, and only when you trigger them: clicking Show Map in the info panel (or turning on showing it automatically in Settings) requests the map of the area where the photo was taken from Apple Maps, the same as looking up a place in the Maps app; sending feedback from About Flipic Lens sends only what you wrote, your email and the app and macOS versions; after an unexpected quit the app asks on the next launch whether to send a crash report, and sends it only if you click Send (it says where the app crashed, the app and macOS versions and the Mac model, with user names, file names and paths removed; you can read it first and turn the question off in Settings); activating Pro registers once with pay.flipic.app (only hashes of the key's order number and of this Mac's device ID, no email or computer name, and activation still works if it fails); downloading the more accurate recognition model in Settings fetches it from GitHub Releases. Recognition and search run on your Mac and photos are never uploaded. All the code is in this repository, so you can check for yourself.

## Building from source

Flipic Lens is written in Swift and AppKit with no third-party dependencies. You need macOS 13 or later and Xcode 15 or the Swift 5.9 command line tools.

```bash
git clone https://github.com/kains2866/flipic.git
cd flipic
./build.sh
open build/epicz.app
```

To work in Xcode, install [XcodeGen](https://github.com/yonaskolb/XcodeGen) and run `xcodegen generate` to create the project.

epicz uses `io.github.kains2866.epicz` for its app identity. Automatic updates require an epicz feed configured with `EpiczUpdateFeedURL` in the bundle metadata.

Signed and notarized release builds come from `scripts/build_devid.sh`. Put your signing credentials in `scripts/devid.env`, following `scripts/devid.env.example`; that file is ignored by git.

### Code layout

```
Sources/Photoview/
  AppDelegate.swift            Menu bar and launch arguments
  ViewerViewController.swift   Main viewer: paging, prefetch, HUD, toolbar, export and batch tools
  ZoomableImageView.swift      Zoom, pan, gestures, keyboard and scroll wheel
  AppInfo.swift                App name (from Info.plist); UI text is renamed through it
  LiveText.swift               Text in photos: Live Text overlay, copy all text
  LivePhoto.swift              Live Photos: find the same-named MOV, check the marker, play it
  ImageLoader.swift            ImageIO downsampled decoding and memory-aware caches
  FolderModel.swift            File list and sorting
  Filmstrip.swift              Thumbnail strip
  ExifReader.swift             Photo info
  CleanupScanner.swift         Per-photo analysis for Cleanup Mode: sharpness, faces and eyes, feature prints, hashes
  CleanupResult.swift          Grouping, suggested keepers and default selection
  CleanupController.swift      Cleanup Mode interface
  SettingsWindowController.swift  Settings window
  Shortcuts.swift              Customizable shortcuts
  HotKey.swift                 Global shortcut to show / hide Flipic Lens
  Rating.swift                 Star ratings (XMP)
  UpdateChecker.swift          Update check (off by default; fetches version.json from the website)
  Updater.swift                Update Now: download, verify signature and notarization, replace and relaunch
Resources/                     Info.plist, icon, strings for 14 languages
docs/                          Website (GitHub Pages)
scripts/                       Release packaging and test image generators
scripts/icon/                  Icon draft generator, the source photo for its skyline and the final icon
```

A few launch arguments help with debugging without touching the UI:

```bash
Flipic=build/Flipic.app/Contents/MacOS/Flipic
$Flipic Lens --bench <folder>            # paging latency, memory, main-thread stalls
$Flipic Lens --cleanup-report <folder>   # per-photo Cleanup Mode metrics and groups
```

## Contributing

Report epicz issues in [this repository](https://github.com/kains2866/flipic/issues).

## License

epicz is based on Flipic Lens by xmasdong. The original [MIT license and copyright notice](LICENSE) are included in the repository and in the built app.

---

The icon started as a draft from `scripts/icon/make_icon.py`, which traces the real skyline of a photo taken in Yangshuo, Guilin (Wikimedia Commons, CC0); the final artwork was illustrated over that draft.

Photos in the screenshots are from Wikimedia Commons, all CC0: Santorini by Aidan Meyer and Anthony Delanoix, Lake Bled by Aleš Krivec, Hallstatt by Fineas Anton and Martin Horák, Iceland by Alexandre Godreau, Yosemite by John Salzarulo, Yangshuo by Manon Boyer. The desktop is a built-in macOS wallpaper.
