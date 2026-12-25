#!/usr/bin/env python3
"""Measure contextdesk-sessions/*.json size distribution and peak phys_footprint (Data(contentsOf:) vs .mappedIfSafe)."""
import argparse
import json
import os
from pathlib import Path
import shutil
import statistics
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parent.parent.parent
APP_DATA = Path.home() / 'Library/Application Support/Switchboard'
# Legacy folder name (`AppIdentity.claudeSessionsDir`). Step 3: change it together with the migration that moves the records.
SESSIONS_DIR = APP_DATA / 'contextdesk-sessions'


def sdk_path():
    info = ROOT / '.build/local-build/build-info.json'
    if info.is_file():
        return json.loads(info.read_text())['sdk']
    return subprocess.check_output(['xcrun', '--show-sdk-path'], text=True).strip()


def pct(sorted_vals, p):
    if not sorted_vals:
        return 0
    return sorted_vals[min(len(sorted_vals) - 1, int(round((len(sorted_vals) - 1) * p)))]


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument('output', type=Path)
    ap.add_argument('--config', choices=['debug', 'release'], default='release')
    ap.add_argument('--runs', type=int, default=5)
    ap.add_argument('--dir', type=Path, default=SESSIONS_DIR)
    args = ap.parse_args()

    output = args.output.resolve()
    output.parent.mkdir(parents=True, exist_ok=True)
    files = sorted(args.dir.glob('*.json')) if args.dir.is_dir() else []
    sizes = sorted([f.stat().st_size for f in files])
    largest = max(files, key=lambda f: f.stat().st_size) if files else None

    dist = {
        'count': len(sizes),
        'total_mb': sum(sizes) / 1_048_576,
        'min_kb': (sizes[0] / 1024) if sizes else 0,
        'p50_kb': (pct(sizes, 0.50) / 1024) if sizes else 0,
        'p95_kb': (pct(sizes, 0.95) / 1024) if sizes else 0,
        'max_mb': (sizes[-1] / 1_048_576) if sizes else 0,
    }

    with tempfile.TemporaryDirectory(prefix='sb-session-probe-') as tmp:
        tmp_path = Path(tmp)
        os.chmod(tmp_path, 0o700)
        binary = tmp_path / 'SessionDecodeProbe'
        opt = ['-O'] if args.config == 'release' else ['-Onone']
        subprocess.run(['xcrun', 'swiftc', '-sdk', sdk_path(), *opt, '-parse-as-library',
                        str(ROOT / 'scripts/perf/SessionDecodeProbe.swift'), '-o', str(binary)], check=True)

        target = tmp_path / 'largest.json'
        synthetic = False
        if largest is not None:
            shutil.copyfile(largest, target)
            os.chmod(target, 0o600)
        else:
            synthetic = True
            target.write_text(json.dumps([{'id': i, 'text': 'x' * 512} for i in range(2000)]))

        modes = {}
        for mode in ['default', 'mapped']:
            runs = []
            for i in range(args.runs):
                out_i = tmp_path / f'{mode}-{i}.json'
                env = {**os.environ, 'SESSION_PROBE_FILE': str(target), 'SESSION_PROBE_MODE': mode,
                       'SESSION_PROBE_REPORT': str(out_i)}
                subprocess.run([str(binary)], env=env, check=True)
                runs.append(json.loads(out_i.read_text()))
            totals = [r['total_ms'] for r in runs]
            peaks = [r['footprint_peak_mb'] for r in runs]
            med = statistics.median(totals)
            mad = statistics.median([abs(x - med) for x in totals])
            modes[mode] = {
                'n': len(runs),
                'median_ms': med,
                'min_ms': min(totals),
                'max_ms': max(totals),
                'rel_mad': (mad / med) if med > 0 else 0.0,
                'peak_footprint_median_mb': statistics.median(peaks),
                'peak_footprint_max_mb': max(peaks),
                'file_bytes': runs[0]['file_bytes'],
            }

    report = {
        'config': args.config,
        'synthetic_fallback': synthetic,
        'distribution': dist,
        'modes': modes,
        'revision': subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=ROOT, text=True).strip(),
    }
    output.write_text(json.dumps(report, indent=2, sort_keys=True) + '\n')
    print(f"sessions: count={dist['count']} max={dist['max_mb']:.2f} MB total={dist['total_mb']:.2f} MB")
    for m, v in modes.items():
        print(f"  {m}: median={v['median_ms']:.2f} ms, peak_phys_footprint={v['peak_footprint_median_mb']:.2f} MB")
    print(output)


if __name__ == '__main__':
    main()
