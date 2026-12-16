"""Run against an isolated, UUID-suffixed RAW self-test app bundle on macOS."""
import contextlib
import json
import os
from pathlib import Path
import plistlib
import signal
import shutil
import subprocess
import sys
import tempfile
import uuid


app = Path(sys.argv[1]).resolve()
with (app / "Contents/Info.plist").open("rb") as plist:
    bundle = plistlib.load(plist)["CFBundleIdentifier"]
assert ".rawpair-test." in bundle and uuid.UUID(bundle.rsplit(".", 1)[1])
binary = app / "Contents/MacOS/Flipic"
work = Path(tempfile.mkdtemp(prefix="flipic-raw-volumes-")).resolve()
names = ["case.jpg", "case.nef", "case.xmp"]
failures = []


def fixture(name):
    home = work / name / "home"
    root = home / "fixtures"
    root.mkdir(parents=True)
    return root


def child(root, phase, source, target, executable=binary):
    if phase in ("recover", "recover-missing"):
        source, target = root / "startup-source", root / "startup-target"
        source.mkdir(exist_ok=True)
        target.mkdir(exist_ok=True)
    env = dict(os.environ, FLIPIC_QUIET_TEST="1", CFFIXED_USER_HOME=str(root.parent),
               LLVM_PROFILE_FILE=str(root.parent / "%p.profraw"))
    return subprocess.run([executable, "--rawpairtest", root, "--rawpair-restore-child",
                           phase, source, target], env=env, capture_output=True, timeout=40)


def ledger(root, filename):
    return root.parent / "Library/Application Support" / bundle / filename


def populate(source, target):
    source.mkdir()
    target.mkdir()
    for name in names:
        (source / name).write_bytes(name.encode())


def complete(folder):
    return all((folder / name).is_file() and (folder / name).read_bytes() == name.encode()
               for name in names)


def image(name, fs):
    path = work / (name + ".dmg")
    subprocess.run(["hdiutil", "create", "-size", "96m", "-fs", fs, "-volname", name,
                    path], check=True, stdout=subprocess.DEVNULL)
    return path


@contextlib.contextmanager
def mount(path, point):
    point.mkdir(exist_ok=True)
    subprocess.run(["hdiutil", "attach", "-nobrowse", "-mountpoint", point, path],
                   check=True, stdout=subprocess.DEVNULL)
    try:
        yield
    finally:
        subprocess.run(["hdiutil", "detach", point], check=True, stdout=subprocess.DEVNULL)


def check(label, result):
    print(f"{'PASS' if result else 'FAIL'} {label}", flush=True)
    if not result:
        failures.append(label)


def remount_test(phase, external_source):
    root = fixture(phase)
    point = root / "volume"
    disk = image(phase, "APFS")
    filler = image(phase + "-filler", "APFS")
    source = (point if external_source else root) / "trash"
    target = (root if external_source else point) / "target"
    with mount(disk, point):
        populate(source, target)
        original_device = point.stat().st_dev
        assert child(root, "stamped-" + phase, source, target).returncode == -signal.SIGKILL
    with mount(filler, point):
        rejected = child(root, "recover", source, target)
        print(f"wrong-volume exit={rejected.returncode} entries={list(point.iterdir())} "
              f"journal={ledger(root, 'raw-restore.json').is_file()} {rejected.stderr.decode().strip()}")
        check(f"{phase} different volume at same mountpoint stays untouched",
              rejected.returncode == 4 and ledger(root, "raw-restore.json").exists()
              and not (point / "trash").exists() and not (point / "target").exists())
    with mount(filler, work / (phase + "-reserve")):
        with mount(disk, point):
            current_device = point.stat().st_dev
            assert original_device != current_device, "test requires a changed st_dev"
            print(f"{phase} st_dev {original_device} -> {current_device}", flush=True)
            result = child(root, "recover", source, target)
            print(f"reattach exit={result.returncode} {result.stderr.decode().strip()}")
            committed = phase == "committed"
            check(f"{phase} same APFS volume after reattach reconciles files and ledger",
                  result.returncode == 0 and complete(target if committed else source)
                  and not any((source if committed else target).iterdir())
                  and not ledger(root, "raw-restore.json").exists()
                  and ledger(root, "last-trash.json").exists() != committed)
            if not committed:
                check("retry from the persisted identity-bearing undo ledger returns every original",
                      child(root, "retry-ledger", source, target).returncode == 0 and complete(target)
                      and not any(source.iterdir()) and not ledger(root, "last-trash.json").exists())


def first_restore_test():
    root = fixture("first-restore")
    point = root / "volume"
    original = point / "photos"
    alternate = root / "alternate"
    alternate.mkdir()
    disk, filler = image("first-original", "APFS"), image("first-replacement", "APFS")
    photo = names[0]
    data = b"original photo"
    record = ledger(root, "last-trash.json")
    with mount(disk, point):
        original.mkdir()
        (original / photo).write_bytes(data)
        result = child(root, "trash-ledger", original, alternate)
        assert result.returncode == 0, result.stderr
        saved = record.read_bytes()
        trashed = Path(json.loads(saved)["pairs"][0][1])
        assert not (original / photo).exists() and trashed.read_bytes() == data
    with mount(filler, point):
        original.mkdir()
        result = child(root, "retry-original", original, alternate)
        print(f"first restore on replacement: exit={result.returncode} restored={(original / photo).exists()}")
        check("first restore rejects a different APFS volume at the same original path",
              result.returncode == 4 and not any(original.iterdir()) and trashed.is_file()
              and trashed.read_bytes() == data and record.is_file() and record.read_bytes() == saved
              and not ledger(root, "raw-restore.json").exists())
    with mount(filler, work / "first-reserve"), mount(disk, point):
        result = child(root, "retry-original", original, alternate)
        check("first restore succeeds when the original APFS volume returns",
              result.returncode == 0 and (original / photo).is_file() and (original / photo).read_bytes() == data
              and not trashed.exists() and not record.exists())


print(f"fixtures={work}", flush=True)
first_restore_test()
if sys.argv[2:] == ["--first-restore-only"]:
    print(f"VOLUMES failures={len(failures)}", flush=True)
    sys.exit(bool(failures))

root = fixture("same")
source, target = root / "trash", root / "target"
populate(source, target)
assert child(root, "same-first", source, target).returncode == -signal.SIGKILL
assert (target / names[0]).is_file()
replacement = source / names[0]
replacement.write_bytes(b"external replacement")
blocked = child(root, "recover", source, target)
check("same-volume recovery preserves unrelated occupant and interrupted member",
      blocked.returncode == 4 and replacement.read_bytes() == b"external replacement"
      and (target / names[0]).read_bytes() == names[0].encode())
replacement.rename(root / "saved-replacement")
result = child(root, "recover", source, target)
check("same-volume first rename interrupted, complete group and undo record restored",
      result.returncode == 0 and complete(source) and not any(target.iterdir())
      and len(json.loads(ledger(root, "last-trash.json").read_text())["pairs"]) == len(names))
if complete(source):
    interrupted = child(root, "same-committed", source, target)
    check("same-volume committed group survives restart and clears only its undo entry",
          interrupted.returncode == -signal.SIGKILL and child(root, "recover", source, target).returncode == 0
          and complete(target) and not any(source.iterdir()) and not ledger(root, "last-trash.json").exists())

for phase in ["same-first", "stamped-same-first"]:
    root = fixture(phase + "-receipt-retry")
    source, target = root / "trash", root / "target"
    populate(source, target)
    assert child(root, phase, source, target).returncode == -signal.SIGKILL
    receipt = ledger(root, "last-trash.json")
    saved = receipt.read_bytes()
    receipt.write_bytes(b"unreadable receipt")
    blocked = child(root, "recover", source, target)
    check(phase + " ledger failure preserves journal after rollback", blocked.returncode == 4
          and complete(source) and ledger(root, "raw-restore.json").exists())
    receipt.write_bytes(saved)
    assert child(root, "recover", source, target).returncode == 0
    if phase == "same-first":
        original = source / names[0]
        original.rename(root / "held")
        original.write_bytes(b"replacement")
        check("legacy rollback retains the verified receipt across a failed ledger write",
              child(root, "retry-original", source, target).returncode == 4 and not any(target.iterdir()))
    else:
        check("stamped rollback remains retryable after ledger write failure",
              child(root, "retry-original", source, target).returncode == 0 and complete(target))

root = fixture("interrupted-rollback")
source, target = root / "trash", root / "target"
populate(source, target)
nested = source / "nested"
nested.mkdir()
(source / names[1]).rename(nested / names[1])
assert child(root, "stamped-same-second", source, target).returncode == -signal.SIGKILL
nested.rmdir()
check("failed second rollback keeps the first member with the group and the journal",
      child(root, "recover", source, target).returncode == 4 and ledger(root, "raw-restore.json").exists()
      and all((target / name).read_bytes() == name.encode() for name in names[:2]))
nested.mkdir()
check("recovery and undo retry after the second Trash directory returns",
      child(root, "recover", source, target).returncode == 0 and not ledger(root, "raw-restore.json").exists()
      and child(root, "retry-original", source, target).returncode == 0 and complete(target))

root = fixture("edited-interrupted-target")
source, target = root / "trash", root / "target"
populate(source, target)
assert child(root, "stamped-same-first", source, target).returncode == -signal.SIGKILL
edited = target / names[0]
edited.write_bytes(b"in-place edit")
check("interrupted restore cannot certify an edited destination",
      child(root, "recover", source, target).returncode == 4 and edited.read_bytes() == b"in-place edit"
      and ledger(root, "raw-restore.json").exists())

root = fixture("legacy-missing-receipt")
source, target = root / "trash", root / "target"
populate(source, target)
assert child(root, "same-first", source, target).returncode == -signal.SIGKILL
receipt = ledger(root, "last-trash.json")
receipt.rename(root / "saved-receipt")
assert child(root, "recover", source, target).returncode == 0
rebuilt = json.loads(receipt.read_bytes())
check("rebuilding a legacy ledger records only verified rollback identities",
      len(rebuilt["pairs"]) == 3 and "identities" not in rebuilt and len(rebuilt.get("rollbackIdentities", {})) == 1)

root = fixture("exfat")
source, target = root / "trash", root / "volume/target"
with mount(image("rawexfat", "ExFAT"), target.parent):
    populate(source, target)
    result = child(root, "normal", source, target)
    check("ExFAT retains originals and ledger, reports unsupported restore without active journal",
          result.returncode == 0 and result.stderr and complete(source) and not any(target.iterdir())
          and ledger(root, "last-trash.json").exists() and not ledger(root, "raw-restore.json").exists())
    if len(sys.argv) > 2:
        legacy = Path(sys.argv[2]).resolve()
        with (legacy / "Contents/Info.plist").open("rb") as plist:
            legacy_id = plistlib.load(plist)["CFBundleIdentifier"]
        assert ".rawpair-test." in legacy_id and uuid.UUID(legacy_id.rsplit(".", 1)[1])
        assert legacy_id != bundle
        result = child(root, "normal", source, target, legacy / "Contents/MacOS/Flipic")
        support = ledger(root, "raw-restore.json").parent
        for name in ("last-trash.json", "raw-restore.json"):
            shutil.copyfile(support.parent / legacy_id / name, support / name)
        before = {file.relative_to(target): file.read_bytes() for file in target.rglob("*") if file.is_file()}
        assert before and complete(source)
        retry = child(root, "recover-missing", source, target)
        archived = list(support.glob("raw-restore-preserved-*.json"))
        check("legacy ExFAT journal is taken out of service with source group, staging and audit record intact",
              retry.returncode in (0, 4) and not ledger(root, "raw-restore.json").exists()
              and len(archived) == 1 and complete(source)
              and len(json.loads(ledger(root, "last-trash.json").read_text())["pairs"]) == len(names)
              and all((target / path).read_bytes() == data for path, data in before.items()))
        alt = root / "alternate"
        alt.mkdir()
        result = child(root, "retry-ledger", source, alt)
        check("a safe APFS restore can proceed after retiring the legacy ExFAT journal",
              result.returncode == 0 and complete(alt) and not any(source.iterdir()))

remount_test("partial-holding", True)
remount_test("committed", False)
if len(sys.argv) > 2:
    root = fixture("legacy-remount")
    point = root / "disk"
    disk = image("rawLegacy", "APFS")
    filler = image("rawSpare", "APFS")
    source, target = point / "trash", root / "target"
    with mount(disk, point):
        populate(source, target)
        old_device = point.stat().st_dev
        assert child(root, "partial-holding", source, target, legacy / "Contents/MacOS/Flipic").returncode == -signal.SIGKILL
        support = ledger(root, "raw-restore.json").parent
        support.mkdir()
        for name in ("raw-restore.json", "last-trash.json"):
            shutil.copyfile(support.parent / legacy_id / name, support / name)
        log = (support / "raw-restore.json").read_bytes()
        assert b"volumeUUID" not in log
        files = {file.name: file.read_bytes() for file in source.iterdir()}
    with mount(filler, work / "legacy-reserve"), mount(disk, point):
        assert point.stat().st_dev != old_device
        assert child(root, "recover", source, target).returncode == 4
        retry = child(root, "recover-missing", source, target)
        archived = list((support / "raw-restore-review").glob("*.json"))
        check("ambiguous legacy remount preserves the complete journal and every held byte for review",
              retry.returncode == 4 and not (support / "raw-restore.json").exists()
              and len(archived) == 1 and archived[0].read_bytes() == log
              and {file.name: file.read_bytes() for file in source.iterdir()} == files)
        clean_source, clean_target = root / "unrelated-source", root / "unrelated-target"
        populate(clean_source, clean_target)
        check("legacy journal reserves the original target against a different group",
              child(root, "try-selection", clean_source, target).returncode == 4
              and complete(clean_source) and not any(target.iterdir()))
        check("an unrelated group can finish while the ambiguous legacy group awaits review",
              child(root, "try-selection", clean_source, clean_target).returncode == 0
              and complete(clean_target) and not any(clean_source.iterdir()))
print(f"VOLUMES failures={len(failures)}", flush=True)
sys.exit(bool(failures))
