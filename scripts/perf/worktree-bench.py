#!/usr/bin/env python3
"""Benchmark `git worktree add` with checkout.workers=1 vs min(cores, 6) on an isolated local repo copy."""
import argparse
import json
import os
from pathlib import Path
import shutil
import statistics
import subprocess
import tempfile
import time

ROOT = Path(__file__).resolve().parent.parent.parent


def stats(samples):
    s = sorted(samples)
    med = statistics.median(s)
    mad = statistics.median([abs(x - med) for x in s])
    return {
        'n': len(s),
        'median_ms': med,
        'min_ms': s[0],
        'max_ms': s[-1],
        'rel_mad': (mad / med) if med > 0 else 0.0,
        'samples_ms': samples,
    }


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument('output', type=Path)
    ap.add_argument('--runs', type=int, default=5)
    args = ap.parse_args()

    output = args.output.resolve()
    output.parent.mkdir(parents=True, exist_ok=True)
    cores = os.cpu_count() or 4
    parallel_workers = min(cores, 6)

    with tempfile.TemporaryDirectory(prefix='sb-worktree-bench-') as tmp:
        tmp_path = Path(tmp)
        bare = tmp_path / 'repo.git'
        subprocess.run(['git', 'clone', '--bare', '--quiet', str(ROOT), str(bare)], check=True)
        head = subprocess.check_output(['git', '--git-dir', str(bare), 'rev-parse', 'HEAD'], text=True).strip()

        results = {}
        for label, workers in [('workers_1', 1), (f'workers_{parallel_workers}', parallel_workers)]:
            samples = []
            for i in range(args.runs):
                wt = tmp_path / f'wt-{label}-{i}'
                t0 = time.perf_counter()
                subprocess.run(
                    ['git', '--git-dir', str(bare), '-c', f'checkout.workers={workers}',
                     'worktree', 'add', '--detach', '--quiet', str(wt), head],
                    check=True,
                )
                elapsed_ms = (time.perf_counter() - t0) * 1000.0
                samples.append(elapsed_ms)
                subprocess.run(['git', '--git-dir', str(bare), 'worktree', 'remove', '--force', str(wt)], check=True)
            results[label] = stats(samples)

    base = results['workers_1']['median_ms']
    par = results[f'workers_{parallel_workers}']['median_ms']
    speedup_pct = ((base - par) / base * 100.0) if base > 0 else 0.0
    report = {
        'cores': cores,
        'parallel_workers': parallel_workers,
        'runs': args.runs,
        'revision': subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=ROOT, text=True).strip(),
        'results': results,
        'speedup_pct': speedup_pct,
    }
    output.write_text(json.dumps(report, indent=2, sort_keys=True) + '\n')
    print(f"worktree add: workers=1 median={base:.1f} ms, workers={parallel_workers} median={par:.1f} ms (delta {speedup_pct:+.1f}%)")
    print(output)


if __name__ == '__main__':
    main()
