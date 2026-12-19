"""Exercise the production driver and installer with a local feed and disposable identity."""
from functools import partial
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import tempfile
from threading import Thread
import time
from uuid import uuid4


def run(*args, **kwargs):
    return subprocess.run(args, check=True, **kwargs)


class UpdateHandler(SimpleHTTPRequestHandler):
    def do_GET(self):
        self.server.requests.append(self.path)
        super().do_GET()

    def copyfile(self, source, output):
        if self.path == '/interrupt/epicz-2.0.0.zip':
            try:
                while chunk := source.read(65536):
                    output.write(chunk)
                    time.sleep(0.05)
            except (BrokenPipeError, ConnectionResetError):
                pass  # The client cancelled after receiving the first few chunks.
        else:
            super().copyfile(source, output)


def exercise_updates(root, server):
    run('swift', 'package', 'resolve', env=dict(os.environ, EPICZ_SPARKLE='1'))
    artifact, = Path('.build/artifacts').glob('*/Sparkle/Sparkle.xcframework/macos-arm64_x86_64')
    tools = artifact.parent.parent / 'bin'
    seed, public = subprocess.check_output(['swift', '-e', '''import CryptoKit
let key = Curve25519.Signing.PrivateKey()
print(key.rawRepresentation.base64EncodedString(), key.publicKey.rawRepresentation.base64EncodedString())''']).split()
    info = plistlib.loads(Path('Resources/Info.plist').read_bytes())
    for name in ['CFBundleDocumentTypes', 'CFBundleURLTypes', 'CFBundleIconFile']:
        info.pop(name, None)
    info.update(CFBundleName='UpdateFixture', CFBundleDisplayName='UpdateFixture', SUPublicEDKey=public.decode(),
                CFBundleIdentifier='org.epicz.UpdateFixture.' + uuid4().hex,
                NSAppTransportSecurity={'NSAllowsLocalNetworking': True})
    app = root / 'UpdateFixture.app'
    contents = app / 'Contents'
    (contents / 'MacOS').mkdir(parents=True)
    (contents / 'Resources').mkdir()
    for catalog in Path('Resources').glob('*.lproj'):
        shutil.copytree(catalog, contents / 'Resources' / catalog.name)
    binary = contents / 'MacOS/Flipic'
    sources = ['AppInfo', 'L10n', 'UpdateChecker', 'UpdateProgressWindow', 'SparkleUpdate']
    run('swiftc', '-swift-version', '5', '-DEPICZ_SPARKLE', '-DEPICZ_UPDATE_FIXTURE', '-F', artifact, '-Xlinker', '-rpath', '-Xlinker',
        '@executable_path/../Frameworks', *[f'Sources/Photoview/{name}.swift' for name in sources],
        'scripts/test_sparkle_update.swift', '-o', binary)
    run('bash', 'scripts/sign_sparkle.sh', app)
    for number in [2, 1]:
        info.update(CFBundleVersion=str(number), CFBundleShortVersionString=f'{number}.0.0')
        (contents / 'Info.plist').write_bytes(plistlib.dumps(info))
        run('codesign', '--force', '--options', 'runtime', '--sign', os.environ['EPICZ_SIGN_IDENTITY'], app)
        run('codesign', '--verify', '--deep', '--strict', app)
        if number == 2:
            run('ditto', '-c', '-k', '--keepParent', app, root / 'new.zip')
    old = binary.read_bytes()
    (root / 'sample.xmp').write_text('fixture metadata')
    for mode in ['verify-quit', 'blocked', 'wrong-feed', 'downgrade', 'wrong-app', 'tamper', 'broken-app', 'interrupt', 'cancel', 'retry']:
        folder = root / 'http' / mode
        folder.mkdir()
        address = f'http://127.0.0.1:{server.server_port}/{mode}/'
        archive = folder / 'epicz-2.0.0.zip'
        shutil.copyfile(root / 'new.zip', archive)
        run(tools / 'generate_appcast', '--ed-key-file', '-', '--maximum-deltas', '0',
            '--download-url-prefix', address, folder, input=seed + b'\n')
        if mode in ['wrong-feed', 'downgrade', 'wrong-app', 'broken-app']:
            feed = folder / 'appcast.xml'
            original = feed.read_bytes()
            if mode == 'broken-app':
                # A correctly signed archive can still contain a damaged app. The
                # installer must reject its invalid code signature and keep v1.
                staging = root / 'damaged'
                run('ditto', '-x', '-k', archive, staging)
                damaged = staging / app.name
                (damaged / 'Contents/Resources/Sparkle-LICENSE').write_text('damaged')
                archive.unlink()
                run('ditto', '-c', '-k', '--keepParent', damaged, archive)
                signature = subprocess.check_output([tools / 'sign_update', '--ed-key-file', '-', '-p', archive],
                                                    input=seed + b'\n').strip()
                modified = re.sub(rb'sparkle:edSignature="[^"]+"', b'sparkle:edSignature="' + signature + b'"', original)
                modified = re.sub(rb'length="[0-9]+"', f'length="{archive.stat().st_size}"'.encode(), modified)
            elif mode == 'wrong-app':
                modified = original.replace(info['CFBundleIdentifier'].encode(), b'org.epicz.Unrelated')
            else:
                build = b'0' if mode == 'downgrade' else b'3'
                modified = original.replace(b'<sparkle:version>2<', b'<sparkle:version>' + build + b'<')
            assert modified != original
            feed.write_bytes(modified)
            if mode != 'wrong-feed':
                run(tools / 'sign_update', '--ed-key-file', '-', feed, input=seed + b'\n')
        if mode == 'tamper':
            data = bytearray(archive.read_bytes())
            data[len(data) // 2] ^= 1
            archive.write_bytes(data)
        run(binary, mode, address, str(archive.stat().st_size), timeout=60)
        assert f'/{mode}/appcast.xml' in server.requests
        downloaded = f'/{mode}/{archive.name}' in server.requests
        assert downloaded == (mode in ['tamper', 'broken-app', 'interrupt', 'cancel', 'blocked', 'verify-quit', 'retry']), server.requests
        if mode == 'retry':
            deadline = time.monotonic() + 30
            while not (root / 'reopened').exists() and time.monotonic() < deadline:
                time.sleep(0.1)
            assert (root / 'reopened').read_text() == 'reopened'
            assert plistlib.loads((contents / 'Info.plist').read_bytes())['CFBundleVersion'] == '2'
        else:
            assert not (root / 'reopened').exists() and binary.read_bytes() == old
            assert plistlib.loads((contents / 'Info.plist').read_bytes())['CFBundleVersion'] == '1'
        run('codesign', '--verify', '--deep', '--strict', app)
        assert (root / 'sample.xmp').read_text() == 'fixture metadata'
        print('PASS', mode, flush=True)


if __name__ == '__main__':
    os.chdir(Path(__file__).resolve().parents[1])
    with tempfile.TemporaryDirectory(prefix='epicz-update-') as directory:
        root = Path(directory).resolve()
        (root / 'http').mkdir()
        handler = partial(UpdateHandler, directory=root / 'http')
        with ThreadingHTTPServer(('127.0.0.1', 0), handler) as server:
            server.requests = []
            Thread(target=server.serve_forever, daemon=True).start()
            try:
                exercise_updates(root, server)
            finally:
                server.shutdown()
