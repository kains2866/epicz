"""Disposable Debug app and private home for storage and scanner tests."""
import datetime
import json
import os
from pathlib import Path
import platform
import plistlib
import subprocess as sp
import uuid

REPO = Path(__file__).resolve().parents[1]
ASSETS = REPO.parent / 'assets'


def capture(*args):
    return sp.check_output(args, cwd=REPO, text=True).strip()


def prepare(work, issue):
    binary = REPO / '.build/debug/Flipic'
    app = work / 'Stability.app'
    sp.run(['bash', 'scripts/assemble_app_bundle.sh', binary, app], cwd=REPO, check=True)
    path = app / 'Contents/Info.plist'
    info = plistlib.loads(path.read_bytes())
    info['CFBundleIdentifier'] = 'io.github.kains2866.epicz.stability.' + str(uuid.uuid4())
    path.write_bytes(plistlib.dumps(info))
    sp.run(['codesign', '--force', '--entitlements', 'Flipic-standalone.entitlements', '--sign', '-', app],
           cwd=REPO, check=True)
    sp.run(['codesign', '--verify', '--strict', app], check=True)
    out = ASSETS / f'issue-{issue}' / datetime.datetime.now().strftime('%Y%m%d-%H%M%S-%f')
    out.mkdir(parents=True)
    meta = dict(commit=capture('git', 'rev-parse', 'HEAD'), dirty=bool(capture('git', 'status', '--porcelain')),
                macOS=platform.mac_ver()[0], arch=platform.machine(), memory=int(capture('sysctl', '-n', 'hw.memsize')),
                build='debug', bundle=info['CFBundleIdentifier'])
    (out / 'build.json').write_text(json.dumps(meta, indent=2))
    print(out, flush=True)
    return app / 'Contents/MacOS/Flipic', out


def isolated(home, **values):
    tmp = home / 'tmp'
    tmp.mkdir(parents=True)
    nonce = str(uuid.uuid4())
    (home / '.stability').write_text(nonce)
    env = {k: v for k, v in os.environ.items() if not k.startswith(('FLIPIC_', 'EPICZ_'))}
    return dict(env, HOME=str(home), CFFIXED_USER_HOME=str(home), TMPDIR=str(tmp),
                FLIPIC_QUIET_TEST='1', EPICZ_SANDBOX=nonce, LLVM_PROFILE_FILE=str(tmp / '%p.profraw'),
                **{'EPICZ_' + k: str(v) for k, v in values.items()})
