"""Inspect a signed macOS app without launching it or requesting Photos access."""
import argparse
import plistlib
import re
import subprocess
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1] / "Resources"
LOCALES = "ar de en es fr it ja ko pt-BR ru tr vi zh-Hans zh-Hant".split()
HOST_KEYS = ("about.body", "alert.close", "library.open", "library.openHint", "library.denied", "library.restricted", "library.settings",
             "library.packageSelection", "library.packageHint", "library.busy")
VIEWER_KEYS = tuple("photoLibrary." + key for key in (
    "allPhotos", "albums", "position", "showSaved", "loading", "empty", "cloud",
    "download", "downloading", "failure", "retry", "sortOrder", "reverseOrder",
    "playVideo", "videoLoading", "videoCloud", "videoFailure", "detailsFailure",
    "edit.permission", "edit.changed", "edit.notEditable", "edit.livePhotoUnsupported",
    "edit.invalidInput", "edit.encoding", "edit.save", "edit.exportDraft",
    "copyFolder", "revealCopy", "editCopy", "wallpaperCopy",
    "batch.all", "batch.copyNames", "batch.collision", "batch.result", "batch.overLimit",
    "originals.export", "originals.folder", "originals.companions", "originals.progress",
    "compare.noEdits",
    "delete.menu", "delete.confirm", "delete.one", "delete.many", "delete.effect",
    "delete.button", "delete.recovery", "delete.error", "delete.permission", "delete.changed",
    "delete.unsupported", "delete.failed",
))
# Library search and the read-only quality review share the viewer's tables.
REVIEW_KEYS = ("update.restart", "update.ready", "set.updateInApp", "update.availableInfoAuto",
               "update.verifying", "update.errSignature",
               "menu.reviewQuality", "photoSearch.library", "photoSearch.libraryIndex",
               "menu.zoomEye", "msg.noFace",
               "delivery.add", "delivery.remove", "delivery.confirm", "delivery.note", "delivery.unavailable",
               "nameSelect.apply", "nameSelect.hint", "nameSelect.duplicates", "nameSelect.ambiguous", "nameSelect.changed",
               "photoSearch.nextBatch", "photoSearch.batchRange") + tuple(
    "photoLibrary.review." + key for key in (
        "scope", "progress", "limit", "category", "results", "searchScope", "cancelled", "readOnly",
        "close", "similar", "noSimilar",
    ))
USAGE = "NSPhotoLibraryUsageDescription"
PHOTOS = "com.apple.security.personal-information.photos-library"


def read_strings(path):
    xml = subprocess.check_output(["plutil", "-convert", "xml1", "-o", "-", path])
    return plistlib.loads(xml)


@unittest.skipUnless(__name__ == "__main__", "run with a signing profile and a signed app")
class PackagingTests(unittest.TestCase):
    def test_sparkle_license(self):
        if (app / "Contents/Frameworks/Sparkle.framework").is_dir():
            notice = app / "Contents/Resources/Sparkle-LICENSE"
            self.assertEqual(notice.read_text().split(), (ROOT / "Sparkle-LICENSE").read_text().split())

    def test_usage_description(self):
        with (app / "Contents/Info.plist").open("rb") as stream:
            description = plistlib.load(stream).get(USAGE, "")
        english = read_strings(ROOT / "en.lproj" / "InfoPlist.strings")[USAGE]
        self.assertEqual(description, english)
        self.assertIn("save", english.lower())
        self.assertIn("edit", english.lower())

    def test_localizations(self):
        for table, keys in [("InfoPlist", [USAGE]), ("Localizable", VIEWER_KEYS + HOST_KEYS + REVIEW_KEYS)]:
            english = read_strings(ROOT / "en.lproj" / f"{table}.strings")
            for locale in LOCALES:
                with self.subTest(locale=locale, table=table):
                    relative = Path(f"{locale}.lproj") / f"{table}.strings"
                    packaged = app / "Contents/Resources" / relative
                    self.assertTrue(packaged.is_file(), str(packaged))
                    actual = read_strings(packaged)
                    source = read_strings(ROOT / relative)
                    missing = [key for key in keys if not actual.get(key, "").strip()]
                    self.assertEqual(missing, [], f"Missing {missing}")
                    for key in keys:
                        self.assertEqual(actual[key], source[key], key)
                        shared_word = locale == "fr" and key == "photoLibrary.albums"
                        if locale != "en" and key != "photoLibrary.position" and not shared_word:
                            self.assertNotEqual(actual[key], english[key], key)
                        if key in REVIEW_KEYS:
                            placeholders = r"%(?:[1-9]\d*\$)?[@d]"
                            self.assertCountEqual(re.findall(placeholders, actual[key]),
                                                  re.findall(placeholders, english[key]), key)
                    if table == "Localizable":
                        self.assertIn(actual["menu.file"], actual["library.packageHint"])
                        self.assertIn(actual["library.open"], actual["library.packageHint"])
                        self.assertEqual(actual["photoLibrary.position"].count("%d"), 2)
                        self.assertIn("%d%%", actual["photoLibrary.downloading"])
                        self.assertEqual(actual["photoLibrary.delete.many"].count("%lld"), 1)

    def test_host_copy(self):
        resources = app / "Contents/Resources"
        english = read_strings(resources / "en.lproj/Localizable.strings")
        chinese = read_strings(resources / "zh-Hans.lproj/Localizable.strings")
        self.assertEqual(english["library.open"], "Open System Photo Library")
        self.assertEqual(english["library.openHint"],
                         "Choose an image, a folder, or a photo library.")
        self.assertEqual(english["library.packageSelection"],
                         "Only this Mac’s current System Photo Library can be opened. "
                         "Other photo libraries are not yet supported.")
        self.assertEqual(chinese["library.open"], "打开系统照片图库")
        self.assertEqual(chinese["library.openHint"], "选择图片、文件夹或照片图库。")
        self.assertEqual(chinese["library.packageSelection"],
                         "只打开此 Mac 当前指定的系统照片图库，其他图库暂不支持。")
        self.assertEqual(chinese["library.packageHint"],
                         "使用「文件→打开系统照片图库」浏览此 Mac 的系统图库。")
        self.assertEqual(chinese["library.busy"],
                         "请先完成当前文件操作或编辑，再打开系统照片图库。")

    def test_signature(self):
        subprocess.run(["codesign", "--verify", "--strict", app], check=True)
        xml = subprocess.check_output(["codesign", "-d", "--entitlements", "-", "--xml", app])
        entitlements = plistlib.loads(xml) if xml else {}
        self.assertIs(entitlements.get(PHOTOS), True, PHOTOS)
        sandbox = "com.apple.security.app-sandbox"
        if profile == "xcode":
            self.assertIs(entitlements.get(sandbox), True, sandbox)
            self.assertIs(entitlements.get("com.apple.security.files.user-selected.read-write"), True)
        else:
            self.assertFalse(entitlements.get(sandbox))
            flags = subprocess.check_output(["codesign", "-dv", app], stderr=subprocess.STDOUT)
            self.assertRegex(flags, rb"flags=0x[0-9a-f]+\([^)]*\bruntime\b")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("profile", choices=["xcode", "manual"])
    parser.add_argument("app", type=Path)
    args = parser.parse_args()
    profile, app = args.profile, args.app
    unittest.main(argv=[__file__])
