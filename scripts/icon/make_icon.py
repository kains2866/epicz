#!/usr/bin/env python3
# /// script
# dependencies = ["resvg-py==0.5.0"]
# ///
"""Regenerate the app and documentation icons on macOS with uv run scripts/icon/make_icon.py."""
from pathlib import Path
from subprocess import run
from tempfile import TemporaryDirectory

from resvg_py import svg_to_bytes

ROOT = Path(__file__).resolve().parents[2]
SOURCE = Path(__file__).with_name('epicz.svg')


def main():
    images = {size: svg_to_bytes(svg_path=str(SOURCE), width=size, height=size)
              for size in (16, 32, 64, 128, 256, 512, 1024)}
    with TemporaryDirectory() as temp:
        iconset = Path(temp) / 'epicz.iconset'
        iconset.mkdir()
        for size in (16, 32, 128, 256, 512):
            for scale, suffix in ((1, ''), (2, '@2x')):
                name = f'icon_{size}x{size}{suffix}.png'
                (iconset / name).write_bytes(images[size * scale])
        run(['iconutil', '-c', 'icns', iconset, '-o', ROOT / 'Resources/epicz.icns'], check=True)
    (ROOT / 'docs/icon-256.png').write_bytes(images[256])
    (ROOT / 'docs/favicon.png').write_bytes(images[64])


if __name__ == '__main__':
    main()
