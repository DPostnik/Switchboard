#!/usr/bin/env python3
"""100 KB JSONL decode benchmark (1 long line + many small lines) in Debug or Release."""
import argparse
import json
import os
from pathlib import Path
import shutil
import subprocess

ROOT = Path(__file__).resolve().parent.parent.parent
CACHE = Path(os.environ.get('SWITCHBOARD_PERF_CACHE', str(ROOT / '.build/perf-cache'))) / 'jsonl-bench'
PROBE_TARGET = '''
package.targets.append(.executableTarget(name: "JSONLProbe", dependencies: ["ContextCore"], path: "Probe"))
'''


def sdk_path():
    info = ROOT / '.build/local-build/build-info.json'
    if info.is_file():
        return json.loads(info.read_text())['sdk']
    return subprocess.check_output(['xcrun', '--show-sdk-path'], text=True).strip()


def run(cmd, **kwargs):
    print('$', ' '.join(map(str, cmd)), flush=True)
    subprocess.run(list(map(str, cmd)), check=True, **kwargs)


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument('output', type=Path)
    ap.add_argument('--config', choices=['debug', 'release'], default='release')
    ap.add_argument('--iterations', type=int, default=15)
    ap.add_argument('--worktree', action='store_true')
    args = ap.parse_args()

    output = args.output.resolve()
    output.parent.mkdir(parents=True, exist_ok=True)
    CACHE.mkdir(parents=True, exist_ok=True)
    source = CACHE / 'src'
    shutil.rmtree(source, ignore_errors=True)
    source.mkdir()
    if args.worktree:
        files = subprocess.check_output(['git', 'ls-files', '-z'], cwd=ROOT).split(b'\0')
        for name in filter(None, files):
            path = ROOT / name.decode()
            if path.is_file():
                target = source / name.decode()
                target.parent.mkdir(parents=True, exist_ok=True)
                shutil.copy2(path, target)
    else:
        archive = subprocess.run(['git', 'archive', 'HEAD'], cwd=ROOT, check=True, capture_output=True).stdout
        subprocess.run(['tar', '-x', '-C', source], input=archive, check=True)
    (source / 'Probe').mkdir()
    shutil.copyfile(ROOT / 'scripts/perf/JSONLProbe.swift', source / 'Probe/JSONLProbe.swift')
    with open(source / 'Package.swift', 'a') as package:
        package.write(PROBE_TARGET)

    scratch = CACHE / f'scratch-{args.config}'
    sandbox = ['--disable-sandbox', '-Xswiftc', '-Xfrontend', '-Xswiftc', '-disable-sandbox'] if os.environ.get('SWITCHBOARD_EXTERNAL_SANDBOX') == '1' else []
    run(['xcrun', 'swift', 'build', '--package-path', source, '--scratch-path', scratch, '--sdk', sdk_path(),
         '-c', args.config, *sandbox, '--product', 'JSONLProbe'])
    binary = scratch / args.config / 'JSONLProbe'
    env = {**os.environ, 'JSONL_PROBE_REPORT': str(output), 'JSONL_PROBE_ITERATIONS': str(args.iterations)}
    run([binary], env=env)
    report = json.loads(output.read_text())
    report['config'] = args.config
    report['revision'] = subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=ROOT, text=True).strip()
    output.write_text(json.dumps(report, indent=2, sort_keys=True) + '\n')
    for c in report['cases']:
        print(f"{c['name']} ({c['bytes']} B, {c['lines']} lines): JSONDecoder={c['json_decoder']['median_ms']:.2f} ms, "
              f"JSONSerialization={c['json_serialization']['median_ms']:.2f} ms ({c['speedup_x']:.1f}x)")


if __name__ == '__main__':
    main()
