"""Run independent matched foreground/background workloads in a private Debug app."""
import argparse
import hashlib
import json
import math
from pathlib import Path
import shutil
import statistics
import subprocess as sp
import tempfile
import time

from stability_app import ASSETS, isolated, prepare


def media(source, dest):
    dest.mkdir()
    digest = hashlib.sha256()
    counts = []
    for first, count, extensions in [(0, 100, {'.dng', '.nef', '.arw', '.cr2', '.cr3', '.raf', '.orf', '.rw2'}),
                                     (100, 5, {'.mp4', '.mov', '.m4v'})]:
        files = sorted(p for p in source.iterdir() if p.is_file() and p.suffix.lower() in extensions)[:count]
        counts.append(len(files))
        for path in files:
            with path.open('rb') as f:
                for chunk in iter(lambda: f.read(1024 * 1024), b''):
                    digest.update(chunk)
        for i in range(count if files else 0):
            path = files[i % len(files)]
            shutil.copyfile(path, dest / f'{first+i:03d}{path.suffix.lower()}')
    return dict(raw=counts[0], video=counts[1], sha256=digest.hexdigest(),
                coverage='distinct inputs' if counts == [100, 5] else 'SKIP full corpus; repeated or missing inputs')


def stats(values):
    if not values:
        return None
    return dict(median=statistics.median(values), p95=sorted(values)[math.ceil(.95 * len(values)) - 1], max=max(values))


def chart(path, rows):
    high = max([r['rss'] for r in rows] + [r['footprint'] for r in rows] + [1])
    end = max([r['seconds'] for r in rows] + [1])
    with path.open('w') as out:
        print('<svg xmlns="http://www.w3.org/2000/svg" width="900" height="320"><rect width="100%" height="100%" fill="white"/>', file=out)
        for x, key, color in [(20, 'rss', '#215c97'), (160, 'footprint', '#985023')]:
            points = ' '.join(f"{20+r['seconds']/end*860:.1f},{290-r[key]/high*250:.1f}" for r in rows)
            print(f'<text x="{x}" y="20" fill="{color}">{key} (MiB)</text><polyline fill="none" stroke="{color}" points="{points}"/>', file=out)
        print(f'<text x="350" y="20">0–{high:.1f} MiB over {end:.1f} s</text></svg>', file=out)


def summarize(out, case, duration, mode, code):
    samples = out / 'samples.jsonl'
    rows = [json.loads(line) for line in samples.read_text().splitlines()] if samples.exists() else []
    good = [r for r in rows if all((r.get(k) or 0) > 0 for k in ('rss', 'footprint'))]
    ticks = [r for r in good if r['event'] == 'tick']
    issues = []
    if code or not good:
        issues.append('process or sampling failure')
    if mode == 'vision' and len(ticks) < math.floor(duration / 2 * .95):
        issues.append('missing periodic samples')
    if len(good) < .95 * len(rows):
        issues.append('invalid memory samples')
    peak = lambda key: max((r.get(key, 0) or 0 for r in good), default=0)
    if case in 'BDFGH' and (not peak('completed') or (mode == 'vision' and not peak('analyzed'))):
        issues.append('no scan progress')
    if case in 'BDF' and not peak('snapshot'):
        issues.append('no completed snapshot')
    if case in 'ACE' and peak('analyzed'):
        issues.append('unexpected background work')
    if mode == 'vision' and case in 'CDEF' and duration >= 100:
        if not peak('frames') or not peak('gallerySteps') or not any(r['event'] == 'close60' for r in good):
            issues.append('foreground cycle incomplete')
    idle = [r['footprint'] for r in good if r['event'] == 'close60'][2:]
    summary = dict(case=case, status='INCOMPLETE' if issues else 'PASS', issues=issues, exit=code,
                   samples=len(rows), ticks=len(ticks), completed=peak('completed'), analyzed=peak('analyzed'),
                   reused=peak('reused'), frames=peak('frames'), videos=peak('videos'), gallerySteps=peak('gallerySteps'),
                   rss=stats([r['rss'] for r in good]), footprint=stats([r['footprint'] for r in good]),
                   navP95=stats([r['navP95'] for r in ticks if 'navP95' in r]),
                   idleGrowth=statistics.median(idle[-3:])-statistics.median(idle[:3]) if len(idle)>=6 else None)
    (out / 'summary.json').write_text(json.dumps(summary, indent=2))
    chart(out / 'memory.svg', good)
    print(json.dumps(summary), flush=True)
    return good, issues


def compare(left, right):
    def aligned(rows):
        return {(round(r['seconds']/2), r.get('phase', 'idle')): r for r in rows if r['event'] == 'tick'}
    a, b = aligned(left), aligned(right)
    pairs = sorted(a.keys() & b.keys())
    result = {'paired': len(pairs), 'unmatched': len(a.keys() ^ b.keys())}
    for field in ('rss', 'footprint'):
        delta = [b[k][field] - a[k][field] for k in pairs]
        result[field] = stats(delta)
    result['perThousand'] = {b[k]['completed']//1000: b[k]['footprint']-a[k]['footprint'] for k in pairs}
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--mode', choices=['vision', 'scale'], default='vision')
    parser.add_argument('--minutes', type=float, default=5)
    parser.add_argument('--items', default='auto')
    parser.add_argument('--cases', default='A,B,C,D,E,F,G,H')
    parser.add_argument('--pairs', type=int, default=1)
    parser.add_argument('--media-dir', type=Path, default=ASSETS / 'photos-library-acceptance')
    parser.add_argument('--hour', action='store_true', help='Run the bounded release matrix including both scale workloads')
    parser.add_argument('--rate', type=float, help='Measured single-worker analyzed items/second')
    args = parser.parse_args()
    cases = args.cases.split(',')
    if any(len(c) != 1 or c not in 'ABCDEFGH' for c in cases) or args.minutes <= 0 or args.pairs < 1:
        parser.error('invalid case, duration or repetition count')
    if args.hour:
        jobs = [('vision', 300, '4501', 'BA'), ('vision', 720, 'auto', 'CD'),
                ('vision', 150, 'auto', 'FEGH')] + [('scale', 100, str(n), 'ABEF') for n in (10000,50000,100000)]
    else:
        jobs = [(args.mode, int(args.minutes*60), n, ''.join(cases[::1 if i%2==0 else -1]))
                for n in args.items.split(',') for i in range(args.pairs)]
    rate = args.rate
    failures = []
    with tempfile.TemporaryDirectory(prefix='epicz-soak-') as temp:
        root = Path(temp).resolve()
        binary, report = prepare(root, 216)
        media_dir = root / 'media'
        fixture = media(args.media_dir, media_dir)
        (report / 'media.json').write_text(json.dumps(fixture, indent=2))
        for i, (mode, seconds, size, group) in enumerate(jobs):
            if size == 'auto' and not rate:
                parser.error('auto needs --rate from a calibration run or --hour')
            count = max(100, int(rate * max(1, seconds-70) * .65)) if size == 'auto' else int(size)
            results = {}
            for case in group:
                label = f'{i}-{mode}-{count}-{case}'
                out = report / label
                out.mkdir()
                env = isolated(root / label, CASE=case, MODE=mode, ITEMS=count, SECONDS=seconds, OUTPUT=out, MEDIA=media_dir)
                print('Starting', label, seconds, flush=True)
                with (out / 'process.log').open('w') as log:
                    try:
                        code = sp.run([binary, '--memorysoaktest'], env=env, stdout=log, stderr=log, timeout=seconds+45).returncode
                    except sp.TimeoutExpired:
                        code = 124
                rows, issues = summarize(out, case, seconds, mode, code)
                results[case] = rows
                failures.extend((label, reason) for reason in issues)
                if case == 'B' and mode == 'vision':
                    progressing = [r for r in rows if r.get('analyzed') and r['seconds'] > 0]
                    if progressing:
                        best = max(progressing, key=lambda r: r['analyzed'])
                        rate = best['analyzed'] / best['seconds']
                        print('Calibration items/s', rate, flush=True)
            for a, b in ('AB','CD','EF'):
                if a in results and b in results:
                    comparison = compare(results[a], results[b])
                    (report / f'{i}-{b}-{a}.json').write_text(json.dumps(comparison, indent=2))
                    if mode == 'vision' and not comparison['paired']:
                        failures.append((i, 'unmatched groups'))
    print('INCOMPLETE' if failures else 'PASS', failures)
    return int(bool(failures))


if __name__ == '__main__':
    raise SystemExit(main())
