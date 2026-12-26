#!/usr/bin/env python3
"""Measure Overview project page & Archive scrolling in a standalone process hosting Switchboard's real views.

Builds modules with testable imports into a separate scratch directory (never .build or the app bundle),
links scripts/perf/OverviewArchiveScrollProbe.swift against them, and runs it. Never touches the running
Switchboard or user data (SWITCHBOARD_DATA_ROOT is a temp dir).

  python3 scripts/perf/profile-overview-archive-scroll.py /tmp/oa-scroll.json
  python3 scripts/perf/profile-overview-archive-scroll.py out.json --only overview-project --trace /tmp/oa.trace
"""
import argparse
import collections
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import xml.etree.ElementTree as ET

ROOT = Path(__file__).resolve().parent.parent.parent
SCRATCH = Path(os.environ.get('OA_PROBE_SCRATCH') or (Path(tempfile.gettempdir()) / 'sb-oa-probe/build'))
MODULES = ['AppUI', 'AgentContract', 'AppCore', 'AppTranscript', 'ClaudeAdapter', 'CodexAdapter',
           'ACPAdapter', 'FringeProtocol', 'TOMLDecoder']


def run(command, **kwargs):
    subprocess.run(list(map(str, command)), cwd=ROOT, check=True, **kwargs)


def sdk_path():
    info = ROOT / '.build/local-build/build-info.json'
    if info.is_file():
        return json.loads(info.read_text())['sdk']
    return subprocess.check_output(['xcrun', '--show-sdk-path'], text=True).strip()


def seed_offline_checkouts(scratch: Path):
    """Seed SwiftPM checkouts/repositories from repo .build so offline sandbox builds never fetch GitHub."""
    repo_build = ROOT / '.build'
    if not (repo_build / 'checkouts').is_dir():
        return
    scratch.mkdir(parents=True, exist_ok=True)
    for name in ('checkouts', 'repositories'):
        src, dst = repo_build / name, scratch / name
        if src.is_dir() and not dst.exists():
            shutil.copytree(src, dst, symlinks=True)
    ws_src, ws_dst = repo_build / 'workspace-state.json', scratch / 'workspace-state.json'
    if ws_src.is_file() and not ws_dst.exists():
        text = ws_src.read_text().replace(str(repo_build), str(scratch))
        ws_dst.write_text(text)


def build(sdk, config='release'):
    scratch = SCRATCH / config
    seed_offline_checkouts(scratch)
    sandbox = ['--disable-sandbox', '-Xswiftc', '-Xfrontend', '-Xswiftc', '-disable-sandbox'] if os.environ.get('SWITCHBOARD_EXTERNAL_SANDBOX') == '1' else []
    run(['xcrun', 'swift', 'build', '--sdk', sdk, '-c', config, *sandbox, '--scratch-path', scratch,
         '--disable-automatic-resolution', '--build-tests', '-Xswiftc', '-enable-testing'])
    out = scratch / config
    cap = config.capitalize()
    if (out / 'AppUI.o').is_file():
        objects = [out / (name + '.o') for name in MODULES if (out / (name + '.o')).is_file()]
        include = out
    else:
        intermediate = scratch / f'out/Intermediates.noindex/WorkspaceApp.build/{cap}'
        testable = sorted(intermediate.glob('AppUI--*-testable-t.build/Objects-normal/*/*.o'))
        if testable:
            objects = testable + [out / (name + '.o') for name in MODULES if name != 'AppUI' and (out / (name + '.o')).is_file()]
            include = out
        else:
            objects = [p for name in MODULES for p in sorted((out / (name + '.build')).glob('*.o'))]
            include = out / 'Modules'
    if not objects or not all(p.is_file() for p in objects):
        raise RuntimeError(f'{cap} object layout unavailable under ' + str(scratch))
    executable = scratch / 'OverviewArchiveScrollProbe'
    opt = ['-O'] if config == 'release' else ['-Onone']
    swiftc_sandbox = ['-Xfrontend', '-disable-sandbox'] if os.environ.get('SWITCHBOARD_EXTERNAL_SANDBOX') == '1' else []
    run(['xcrun', 'swiftc', '-sdk', sdk, *opt, *swiftc_sandbox, '-parse-as-library', '-I', include,
         '-Xcc', '-fmodule-map-file=' + str(ROOT / 'Sources/CSQLite/module.modulemap'),
         ROOT / 'scripts/perf/OverviewArchiveScrollProbe.swift', *objects, '-lsqlite3', '-o', executable])
    return executable


def summarize_trace(trace, windows, top=35):
    xml = subprocess.check_output(['xcrun', 'xctrace', 'export', '--input', str(trace), '--xpath',
                                   '/trace-toc/run[@number="1"]/data/table[@schema="time-profile"]'])
    root = ET.fromstring(xml)
    ids = {}

    def resolve(node):
        ref = node.get('ref')
        if ref is not None:
            return ids[ref]
        if node.get('id') is not None:
            ids[node.get('id')] = node
        for child in node:
            resolve(child)
        return node

    selfs, inclusive, total = collections.Counter(), collections.Counter(), 0
    libraries, launch = collections.Counter(), None
    for row in root.iter('row'):
        resolve(row)
        stamp = row.find('sample-time')
        stamp = int(resolve(stamp).text) / 1e9 if stamp is not None else 0
        launch = stamp if launch is None else launch
        if windows and not any(start <= stamp - launch <= end for start, end in windows):
            continue
        thread = row.find('thread')
        if thread is None:
            continue
        thread = resolve(thread)
        name = thread.get('fmt', '')
        weight = row.find('weight')
        weight = resolve(weight) if weight is not None else None
        value = int(weight.text) if weight is not None and weight.text else 1
        if 'Main Thread' not in name and 'com.apple.main-thread' not in name:
            continue
        backtrace = row.find('tagged-backtrace')
        if backtrace is None:
            backtrace = row.find('backtrace')
        if backtrace is None:
            continue
        backtrace = resolve(backtrace)
        frames, binaries = [], []
        for frame in backtrace.findall('frame'):
            frame = resolve(frame)
            frames.append(frame.get('name') or frame.get('addr') or '?')
            binary = frame.find('binary')
            binaries.append(resolve(binary).get('name') if binary is not None else '?')
        if not frames:
            continue
        total += value
        selfs[frames[0]] += value
        libraries[binaries[0]] += value
        for symbol in set(frames):
            inclusive[symbol] += value
    return {'main_thread_ms': total / 1e6,
            'self_by_library': [(s, round(100 * v / total, 2)) for s, v in libraries.most_common(15)] if total else [],
            'self': [(s, round(100 * v / total, 2)) for s, v in selfs.most_common(top)] if total else [],
            'inclusive': [(s, round(100 * v / total, 2)) for s, v in inclusive.most_common(top * 4)] if total else []}


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('output', type=Path)
    parser.add_argument('--only', help='comma-separated scenario name prefixes')
    parser.add_argument('--no-build', action='store_true', help='reuse the last linked probe')
    parser.add_argument('--trace', type=Path, help='record a Time Profiler trace to this .trace path')
    parser.add_argument('--summarize', type=Path, help='only summarize an existing trace against the report in output')
    parser.add_argument('--config', choices=['debug', 'release'], default='debug')
    args = parser.parse_args()
    if args.summarize:
        report = json.loads(args.output.read_text())
        windows = [tuple(row['since_launch_s']) for row in report['scenarios'] if 'since_launch_s' in row]
        report['time_profile'] = summarize_trace(args.summarize, windows)
        args.output.write_text(json.dumps(report, indent=2) + '\n')
        return
    sdk = sdk_path()
    executable = (SCRATCH / args.config / 'OverviewArchiveScrollProbe') if args.no_build else build(sdk, args.config)
    output = args.output.resolve()
    with tempfile.TemporaryDirectory(prefix='oa-probe-data-') as data:
        env = {**os.environ, 'OA_PROBE_REPORT': str(output), 'SWITCHBOARD_DATA_ROOT': data}
        if args.only:
            env['OA_PROBE_ONLY'] = args.only
        if args.trace:
            command = ['xcrun', 'xctrace', 'record', '--template', 'Time Profiler', '--output', str(args.trace), '--no-prompt']
            for key in ['OA_PROBE_REPORT', 'SWITCHBOARD_DATA_ROOT', 'OA_PROBE_ONLY', 'OA_PROBE_FRAMES',
                        'OA_PROBE_SPEEDS', 'OA_PROBE_MODES']:
                if key in env:
                    command += ['--env', f'{key}={env[key]}']
            command += ['--launch', '--', str(executable)]
            run(command)
            report = json.loads(output.read_text())
            windows = [tuple(row['since_launch_s']) for row in report['scenarios'] if 'since_launch_s' in row]
            report['time_profile'] = summarize_trace(args.trace, windows)
            output.write_text(json.dumps(report, indent=2) + '\n')
        else:
            run([executable], env=env)


if __name__ == '__main__':
    main()
