#!/usr/bin/env python3
# /// script
# dependencies = ["pillow==13.0.0"]
# ///
"""Regenerate the app and documentation icons on macOS with uv run scripts/icon/make_icon.py."""
from pathlib import Path
from subprocess import run
from tempfile import TemporaryDirectory

from PIL import Image

ROOT = Path(__file__).resolve().parents[2]
SOURCE = Path(__file__).with_name('epicz-obsidian.png')


def main():
    with Image.open(SOURCE) as master:
        images = {size: master.resize((size, size), Image.Resampling.LANCZOS)
                  for size in (16, 32, 64, 128, 256, 512, 1024)}
    with TemporaryDirectory() as temp:
        iconset = Path(temp) / 'epicz.iconset'
        iconset.mkdir()
        for size in (16, 32, 128, 256, 512):
            for scale, suffix in ((1, ''), (2, '@2x')):
                name = f'icon_{size}x{size}{suffix}.png'
                images[size * scale].save(iconset / name)
        run(['iconutil', '-c', 'icns', iconset, '-o', ROOT / 'Resources/epicz.icns'], check=True)
    images[256].save(ROOT / 'docs/icon-256.png')
    images[64].save(ROOT / 'docs/favicon.png')


if __name__ == '__main__':
    main()
