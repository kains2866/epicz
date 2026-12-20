"""Drive the Debug volume barriers using only images created by this process."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess as sp
import tempfile
import time

from stability_app import isolated, prepare


def plist(*args):
    return plistlib.loads(sp.check_output(args, timeout=15))


def images(path):
    return [i for i in plist('hdiutil', 'info', '-plist')['images']
            if Path(i.get('image-path', '')).resolve() == path]


def whole_disk(records):
    if len(records) != 1:
        raise RuntimeError('ambiguous image attachment')
    device = records[0]['system-entities'][0]['dev-entry']
    if not re.fullmatch(r'/dev/disk[0-9]+', device):
        raise RuntimeError('expected top-level image disk')
    return device


class Image:
    def __init__(self, root, label):
        self.path = root / (label + '.dmg')
        self.mount = self.uuid = self.dev = None
        sp.run(['hdiutil', 'create', '-size', '512m', '-fs', 'APFS', '-volname', 'EPICZ217', self.path],
               check=True, timeout=30, stdout=sp.DEVNULL)

    def attach(self, point):
        if images(self.path) or point.is_symlink() or point.parent != self.path.parent:
            raise RuntimeError('unsafe mount point')
        result = plist('hdiutil', 'attach', '-nobrowse', '-mountpoint', point, '-plist', self.path)
        entity, = [e for e in result['system-entities'] if e.get('mount-point') == str(point)]
        info = plist('diskutil', 'info', '-plist', entity['dev-entry'])
        if not info.get('VolumeUUID') or (self.uuid and info['VolumeUUID'] != self.uuid):
            raise RuntimeError('unexpected identity')
        self.dev = whole_disk(images(self.path))
        self.uuid, self.mount = info['VolumeUUID'], point

    def detach(self, force=False):
        if not self.mount:
            return
        record = images(self.path)
        if whole_disk(record) != self.dev:
            raise RuntimeError('device changed')
        entry, = [e for e in record[0]['system-entities'] if e.get('mount-point') == str(self.mount)]
        info = plist('diskutil', 'info', '-plist', entry['dev-entry'])
        if info.get('VolumeUUID') != self.uuid or info.get('MountPoint') != str(self.mount):
            raise RuntimeError('refusing to detach an unverified volume')
        sp.run(['hdiutil', 'detach', self.dev] + (['-force'] if force else []), timeout=15, check=True)
        # The mount point directory can remain a plain directory after a forced
        # detach. hdiutil's image inventory is the authoritative check.
        if images(self.path):
            raise RuntimeError('image still mounted')
        self.mount = None


def inventory(point):
    return {p.name: [p.stat().st_ino, hashlib.sha256(p.read_bytes()).hexdigest()]
            for p in (point / 'photos').iterdir() if p.is_file()}


def exercise(binary, root, out, disks, args):
    a, b = disks
    slot, other = root / 'slot', root / 'other'
    initial = []
    for i, disk in enumerate(disks):
        disk.attach(slot)
        folder = slot / 'photos'
        folder.mkdir()
        for n in range(5):
            # Binary PPM converted locally to a decodable JPEG, with no user files.
            src = root / 'input.ppm'
            src.write_bytes(b'P6\n320 240\n255\n' + bytes([40+i*130, 30*n, 100]) * 76800)
            sp.run(['sips', '-s', 'format', 'jpeg', src, '--out', folder / f'{n}.jpg'], check=True, stdout=sp.DEVNULL)
        (folder / '0.xmp').write_bytes(bytes([i]))
        initial.append(dict(uuid=disk.uuid, files=inventory(slot)))
        disk.detach()
    if a.uuid == b.uuid:
        raise RuntimeError('expected distinct volumes')
    (out / 'initial.json').write_text(json.dumps(initial, indent=2))
    a.attach(slot)
    env = isolated(root / 'home', OUTPUT=out, SLOT=slot, OTHER=other, SUITE=args.suite, CYCLES=args.cycles)
    with (out / 'app.log').open('w') as log:
        proc = sp.Popen([binary, '--volumerecoverytest'], env=env, stdout=log, stderr=log)
        try:
            step = 0
            while proc.poll() is None:
                request = out / f'{step}.request'
                deadline = time.monotonic() + 15
                while not request.exists() and proc.poll() is None:
                    if time.monotonic() >= deadline:
                        sp.run(['sample', str(proc.pid), '1', '-file', out / 'timeout.txt'], timeout=6)
                        raise TimeoutError(f'waiting for barrier {step}')
                    time.sleep(.02)
                if not request.exists():
                    break
                command = request.read_text()
                print(step, command, flush=True)
                if command == 'unplug':
                    a.detach(force=True)
                elif command == 'wrong':
                    b.attach(slot)
                elif command in ('slot', 'other'):
                    if b.mount:
                        if inventory(b.mount) != initial[1]['files']:
                            raise RuntimeError('substitute volume modified')
                        b.detach()
                    a.attach(slot if command == 'slot' else other)
                else:
                    raise ValueError(command)
                (out / f'{step}.ack').touch()
                step += 1
            if proc.wait() or not step:
                raise RuntimeError(f'volume test failed, see {out}/app.log')
            after = inventory(a.mount)
            if any(after.get(k) != v for k, v in initial[0]['files'].items()):
                raise RuntimeError('source or companion changed')
            (out / 'final.json').write_text(json.dumps(after, indent=2))
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.wait()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--suite', choices=['browse', 'export', 'combined'], required=True)
    parser.add_argument('--cycles', type=int, default=1)
    args = parser.parse_args()
    if args.cycles < 1:
        parser.error('cycles must be positive')
    root = Path(tempfile.mkdtemp(prefix='epicz-recovery-')).resolve()
    disks = []
    try:
        binary, out = prepare(root, 217)
        for label in 'AB':
            disks.append(Image(root, label))
        exercise(binary, root, out, disks, args)
    finally:
        try:
            for disk in disks:
                disk.detach(force=True)
            if any(images(d.path) for d in disks):
                raise RuntimeError('unresolved mount')
        except Exception:
            print('Retained for inspection:', root)
            raise
        shutil.rmtree(root)
    print('PASS', args.suite, args.cycles, 'cycles, no attached images')


if __name__ == '__main__':
    main()
