#!/usr/bin/env python3
"""Option 1 runtime gate for the pinned nono helper, without Codex.

Session sandbox = project + toolchain caches (union); command mediation only for commands that need
the Keychain, a browser or loopback network. Each check prints PASS/FAIL and the summary is written to
docs/handoffs/permission-runtime-2026-11-11/nono-runtime-results.json. Run outside an enclosing
Seatbelt sandbox; it creates disposable folders under .build (not /tmp) and removes them.
"""
import argparse
import hashlib
import json
import os
import pathlib
import secrets
import shutil
import signal
import subprocess
import tempfile
import sys
import time

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import nono_git_policy  # noqa: E402

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('--nono', required=True, help='Verified helper from prepare-nono.py')
parser.add_argument('--skip-chrome', action='store_true')
parser.add_argument('--skip-swiftpm', action='store_true')
parser.add_argument('--skip-network', action='store_true')
parser.add_argument('--git-stdin-only', action='store_true', help='Only check mediated git hash-object on a disposable repository')
args = parser.parse_args()

ROOT = pathlib.Path(__file__).resolve().parent.parent
NONO = str(pathlib.Path(args.nono).resolve())
OUT = ROOT / 'docs/handoffs/permission-runtime-2026-11-11'
if not args.git_stdin_only:
    OUT.mkdir(parents=True, exist_ok=True)
HOME = pathlib.Path.home()
DEVELOPER = pathlib.Path(subprocess.check_output(['xcode-select', '-p'], text=True).strip())
TOOLCHAIN = DEVELOPER / 'Toolchains/XcodeDefault.xctoolchain/usr/bin'
CHROME = '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome'
SWIFTPM_CACHES = [HOME / 'Library/Caches/org.swift.swiftpm', HOME / 'Library/org.swift.swiftpm', HOME / '.swiftpm']
PATH = '/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin'
REPO = ROOT
GIT_EXEC = subprocess.check_output(['/opt/homebrew/bin/git', '--exec-path'], text=True).strip()
GH = shutil.which('gh', path=PATH)
# The user's commit identity, compared by hash inside the sandbox: never printed. Empty when no global name is set.
if not args.git_stdin_only:
    _name = subprocess.run(['/opt/homebrew/bin/git', 'config', '--global', 'user.name'], capture_output=True, text=True).stdout.strip()
    NAME_HASH = hashlib.sha256((_name + '\n').encode()).hexdigest() if _name else ''
    ORIGIN = subprocess.run(['/opt/homebrew/bin/git', '-C', str(REPO), 'remote', 'get-url', 'origin'],
                            capture_output=True, text=True).stdout.strip()
# /usr/bin/python3 is a stub that execs the selected developer-tools interpreter by absolute path; a command
# policy must pin that real file (macOS has no exec_paths) and allow its direct execution from the session.
PYTHON = subprocess.check_output(['/usr/bin/python3', '-c', 'import os,sys;print(os.path.realpath(sys.executable))'], text=True).strip()
# A framework build's bin/python3.X re-execs Resources/Python.app/Contents/MacOS/Python; the command sandbox allows only
# the pinned file, so the policy pins that final binary (it runs scripts directly).
_app = pathlib.Path(PYTHON).parent.parent / 'Resources/Python.app/Contents/MacOS/Python'
if _app.is_file():
    PYTHON = str(_app)
# nono forwards SIGTERM to its direct child only. The launcher puts the whole tree in its own process group so
# revocation can signal the group (the app does the same through a setsid launcher).
SETSID = ['/usr/bin/python3', '-I', '-c', 'import os,sys; os.setsid(); os.execv(sys.argv[1], sys.argv[1:])']

(ROOT / '.build/nono-integration').mkdir(parents=True, exist_ok=True)
fixture = pathlib.Path(tempfile.mkdtemp(prefix='runtime-', dir=ROOT / '.build/nono-integration')).resolve()
results = {}
checks = []
STATE_DIRS = []
# A throwaway generic-password item for the named-item checks (`KeychainItemRule`). Created and deleted outside the sandbox by
# `security` itself, so its ACL trusts `/usr/bin/security`. The value is random; only its SHA-256 enters the sandboxed script,
# and the probe prints yes/no, never the value.
PROBE_SERVICE = 'switchboard-probe-' + secrets.token_hex(6)
PROBE_ACCOUNT = 'switchboard-probe'
PROBE_SECRET = secrets.token_hex(16)
PROBE_HASH = hashlib.sha256(PROBE_SECRET.encode()).hexdigest()


def check(name, ok, detail=''):
    checks.append({'name': name, 'ok': bool(ok), 'detail': detail})
    print(('PASS ' if ok else 'FAIL ') + name + (': ' + detail if detail else ''), flush=True)


def environment(case):
    # nono refuses a grant that contains its own state root, so its XDG folders live outside every granted tree.
    state_root = HOME / 'Library/Application Support/Switchboard/nono'
    state_root.mkdir(parents=True, exist_ok=True)
    state = pathlib.Path(tempfile.mkdtemp(prefix='probe-state-', dir=str(state_root)))
    env = {'HOME': str(HOME), 'PATH': PATH, 'TMPDIR': str(case / 'tmp'), 'XDG_CONFIG_HOME': str(state / 'config'),
           'XDG_STATE_HOME': str(state / 'state'), 'XDG_CACHE_HOME': str(state / 'xdg-cache'), 'LANG': 'en_US.UTF-8', 'TERM': 'dumb'}
    for key in ['config', 'state', 'xdg-cache']:
        (state / key).mkdir(exist_ok=True)
    (case / 'tmp').mkdir(exist_ok=True)
    STATE_DIRS.append(state)
    return env


def make_case(name, git_env=None):
    case = fixture / name
    for sub in ['project', 'other', 'cache', 'profiles', 'resources']:
        (case / sub).mkdir(parents=True)
    subprocess.run(['git', 'init', '-q', str(case / 'project')], check=True, env=git_env)
    subprocess.run(['git', 'init', '-q', str(case / 'other')], check=True, env=git_env)
    return case


def GIT_FS(case):
    return {'fs_read': [str(case / 'project'), str(case / 'tmp'), str(REPO), str(HOME / '.config/git'), '/opt/homebrew'],
            'fs_read_file': [str(HOME / '.gitconfig')], 'fs_write': [str(case / 'project'), str(case / 'tmp')], 'fs_write_file': []}


SECRET_GLOBS = ['**/.env', '**/.env.*']
SECRET_TEMPLATES = ['.env.example', '.env.sample', '.env.template']
DEVELOPMENT_ENV = ['.env', '.env.local', '.env.development*', '.env.test*']


def secret_regex(root, glob):
    """Mirror of `ProjectSecretFiles.regex` (nono's `glob_to_seatbelt_regex_with_literal_prefix`)."""
    def escaped(text):
        return ''.join('\\"' if c == '"' else ('\\' + c if c in '.+*?()[]{}|^$\\' else c) for c in text)
    out, rest = '^' + escaped(str(root) + '/'), glob
    while rest:
        if rest.startswith('**/'):
            out, rest = out + '(.*/)?', rest[3:]
        elif rest.startswith('*'):
            out, rest = out + '[^/]*', rest[1:]
        else:
            out, rest = out + escaped(rest[0]), rest[1:]
    return out + '$'


def secret_template_rules(roots, writable):
    return (['(allow file-read-data (regex #"%s"))' % secret_regex(r, '**/' + t) for r in roots for t in SECRET_TEMPLATES]
            + ['(allow file-write* (regex #"%s"))' % secret_regex(r, '**/' + t) for r in writable for t in SECRET_TEMPLATES])


def with_secret_files(document, roots, writable):
    """The app's secret env file rules (`ExternalSandboxPlan.policyDocument`, 2026-11-21): nono's `filesystem.deny` and the
    template rules for the session; every command sandbox (no inherited deny) gets the deny and template rules last."""
    document['filesystem'] = {'deny': [str(r) + '/' + g for r in roots for g in SECRET_GLOBS]}
    document['unsafe_macos_seatbelt_rules'] = secret_template_rules(roots, writable) + [
        '(allow file-read-data (regex #"%s"))' % secret_regex(r, '**/' + g) for r in roots[:1] for g in DEVELOPMENT_ENV]
    command = [rule for r in roots for g in SECRET_GLOBS
               for rule in ('(deny file-read-data (regex #"%s"))' % secret_regex(r, g), '(deny file-write* (regex #"%s"))' % secret_regex(r, g))]
    command += secret_template_rules(roots, writable)
    seen = set()

    def walk(node):
        if isinstance(node, dict):
            sandbox = node.get('sandbox')
            if isinstance(sandbox, dict) and id(sandbox) not in seen:
                seen.add(id(sandbox))
                sandbox['unsafe_macos_seatbelt_rules'] = sandbox.get('unsafe_macos_seatbelt_rules', []) + command
            for value in node.values():
                walk(value)
        elif isinstance(node, list):
            for value in node:
                walk(value)
    walk(document.get('command_policies', {}))
    return document


def policy(case, browser_port):
    """Command mediation: keychain for `security`, a browser command for the app's MCP server, Xcode tools by absolute path."""
    return with_secret_files(base_policy(case, browser_port), [case / 'project'], [case / 'project'])


def base_policy(case, browser_port):
    profiles = case / 'profiles'
    return {
        'meta': {'name': 'switchboard-runtime-probe', 'version': '1'},
        'workdir': {'access': 'none'},
        'command_policies': {
            'executable_dirs': [str(TOOLCHAIN), str(DEVELOPER / 'usr/bin')],
            'commands': {
                # The app's narrowed shape (`ExternalSandboxPlanner.gitCommand`): local work without Keychain or network,
                # `push`/`fetch`/`ls-remote` (also after `-C <root>`) with them; HOME forced to the real home as the app does.
                'git': nono_git_policy.git_policy(GIT_FS(case), HOME, [case / 'project', REPO]),
                **({'gh': nono_git_policy.gh_policy(GIT_FS(case), HOME, GH)} if GH else {}),
                # The app's shape (`ExternalSandboxPlan.policyDocument`): the sandbox in the session edge plus an argument
                # allow-list, default deny. Signing lists identities only; a listed item gets its exact secret reads.
                'security': {'executable': '/usr/bin/security',
                             'from': {'session': {
                                 'sandbox': {'keychain_access': 'read', 'fs_read': [str(case / 'project')], 'network': {'allow_all': False}},
                                 'invocation_policy': {'default': 'deny', 'allow': [
                                     {'argv': {'prefix': ['find-identity']}},
                                     {'argv': {'exact': ['find-generic-password', '-s', PROBE_SERVICE, '-w']}},
                                     {'argv': {'exact': ['find-generic-password', '-w', '-s', PROBE_SERVICE]}}]}}}},
                'switchboard-browser': {'executable': PYTHON, 'allow_direct_exec_bypass': [PYTHON],
                                        'sandbox': {'fs_read': [str(case / 'resources'), str(case / 'project'), str(DEVELOPER)], 'fs_write': [str(profiles), str(case / 'tmp')],
                                                    'network': {'allow_all': False, 'open_port': [browser_port]},
                                                    # macOS has no exec_paths: the browser the server forks needs explicit exec/read rules.
                                                    'unsafe_macos_seatbelt_rules': [
                                                        '(allow process-exec* (subpath "/Applications/Google Chrome.app"))',
                                                        '(allow file-read* (subpath "/Applications/Google Chrome.app"))',
                                                        '(allow file-map-executable (subpath "/Applications/Google Chrome.app"))']}},
            },
        },
    }


def run_nono(case, grants, script, env, timeout=120, profile=None, extra=()):
    command = [NONO, 'run', '--silent', '--no-audit', '--no-diagnostics', '--no-rollback', *extra]
    if profile:
        command += ['--profile', str(profile)]
    for mode, path in grants:
        command += [mode, str(path)]
    command += ['--', '/bin/zsh', '-c', script]
    proc = subprocess.Popen(command, env=env, cwd=str(case / 'project'), stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
                            start_new_session=True)
    try:
        out, err = proc.communicate(timeout=timeout)
    except subprocess.TimeoutExpired:
        # Give the supervisor time to clean up mediated children in their own sessions.
        if proc.poll() is None:
            proc.terminate()
        try:
            out, err = proc.communicate(timeout=5)
        except subprocess.TimeoutExpired as stalled:
            try:
                os.killpg(proc.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            proc.stdout.close()
            proc.stderr.close()
            proc.wait(timeout=5)
            out = (stalled.stdout or b'').decode(errors='replace')
            err = (stalled.stderr or b'').decode(errors='replace')
        out += '\nTIMEOUT'
    return proc.returncode, out, err


def lines(out):
    return {line.split(' ', 2)[1]: line.split(' ', 2)[2] if len(line.split(' ', 2)) > 2 else '' for line in out.splitlines() if line.startswith('CHECK ')}


def probe_git_hash_stdin():
    home = fixture / 'git-stdin/home'
    home.mkdir(parents=True)
    config = home / '.gitconfig'
    config.touch()
    git_env = {'HOME': str(home), 'PATH': PATH}
    case = make_case('git-stdin', git_env)
    env = environment(case)
    env['HOME'] = str(home)
    project = case / 'project'
    (project / 'payload.txt').write_text('switchboard fixture\n')
    subprocess.run([nono_git_policy.GIT, '-C', str(project), 'add', 'payload.txt'], check=True, env=git_env)
    # The file check must exercise writing a fresh object. The index holds only the pipeline fixture.
    (project / 'from-file.txt').write_text('switchboard file fixture\n')
    expected = subprocess.check_output(
        [nono_git_policy.GIT, '-C', str(project), 'hash-object', 'from-file.txt'], text=True, env=git_env
    ).strip()
    profile = case / 'git-policy.json'
    grants = [('--allow', project), ('--allow', case / 'tmp'), ('--read-file', config), ('--read', '/opt/homebrew')]
    fs = {'fs_read': [str(project), str(case / 'tmp'), '/opt/homebrew'], 'fs_read_file': [str(config)],
          'fs_write': [str(project), str(case / 'tmp')]}
    profile.write_text(json.dumps({
        'meta': {'name': 'switchboard-git-stdin-probe', 'version': '1'},
        'workdir': {'access': 'none'},
        'command_policies': {'commands': {'git': nono_git_policy.git_policy(fs, home, [project])}},
    }))
    code, out, err = run_nono(case, grants, """
git show :payload.txt | awk '{ print }' | git hash-object -w --stdin > pipeline.out 2> pipeline.err
echo "CHECK stdin-exit $?"
cat pipeline.err
test ! -s pipeline.out
echo "CHECK stdin-no-output $?"
blob=$(git hash-object -w from-file.txt) && git cat-file -e "$blob" && echo "CHECK file-object $blob"
# Piped input from a command outside the broker reaches mediated git and ends with EOF (a form the refusal does not match).
echo "CHECK plain-pipe $(printf 'switchboard file fixture\n' | git hash-object --path from-file.txt --stdin 2>&1)"
# nono 0.81.0 leak (PERMISSIONS.md, known gaps): a mediated reader fed by a mediated writer inherits the writer's pipe end
# and never sees EOF. Bounded here; the probe kills the orphaned real git after the run.
# Every stdio stream of the pair goes to a file: the leaked descriptors must not hold the probe's own output pipe.
( git show :payload.txt | git hash-object --path leak-probe.txt --stdin ) < /dev/null > leak.out 2>&1 &
pid=$!
for i in {1..50}; do kill -0 $pid 2>/dev/null || break; sleep 0.1; done
if kill -0 $pid 2>/dev/null; then echo "CHECK mediated-pipe hangs"; kill $pid 2>/dev/null; else echo "CHECK mediated-pipe returns"; fi
exit 0
""", env, timeout=30, profile=profile)
    # The real git of the leak check is the supervisor's child in its own session: killing nono's group leaves it running.
    for pid in subprocess.run(['pgrep', '-f', 'hash-object --path leak-probe.txt --stdin'], capture_output=True, text=True).stdout.split():
        try:
            os.kill(int(pid), signal.SIGKILL)
        except (ProcessLookupError, ValueError):
            pass
    found = lines(out)
    results['git-stdin'] = {'checks': found, 'exit': code}
    completed = code == 0 and 'TIMEOUT' not in out
    check('git/hash-object-stdin-refused',
          completed and found.get('stdin-exit') == '126' and found.get('stdin-no-output') == '0'
          and nono_git_policy.GIT_HASH_STDIN_REFUSAL in out, (out + err).strip())
    check('git/hash-object-file-written', completed and found.get('file-object') == expected,
          found.get('file-object', 'missing'))
    check('git/plain-pipe-into-mediated-git-returns', completed and found.get('plain-pipe') == expected, found.get('plain-pipe', 'missing'))
    # Expected to hang while the pinned nono leaks received stdio descriptors. "returns" means a fixed helper: revisit the
    # hash-object refusal and the known gap.
    check('git/nono-mediated-pipe-leak-still-present', completed and found.get('mediated-pipe') == 'hangs',
          found.get('mediated-pipe', 'missing'))


if args.git_stdin_only:
    try:
        probe_git_hash_stdin()
    finally:
        shutil.rmtree(fixture, ignore_errors=True)
        for state in STATE_DIRS:
            shutil.rmtree(state, ignore_errors=True)
    sys.exit(0 if all(c['ok'] for c in checks) else 1)


try:
    probe_git_hash_stdin()
    # The value travels in argv for a moment here; it is random and deleted at the end.
    subprocess.run(['/usr/bin/security', 'add-generic-password', '-U', '-s', PROBE_SERVICE, '-a', PROBE_ACCOUNT, '-w', PROBE_SECRET],
                   check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    # ---- developer: union session + mediated commands --------------------------------------------------------
    case = make_case('developer')
    env = environment(case)
    # The fixture repository talks to this checkout's own remote; its hooks folder logs what runs and whether the Keychain
    # file was readable there (yes/no files, never content).
    if ORIGIN:
        subprocess.run(['/opt/homebrew/bin/git', '-C', str(case / 'project'), 'remote', 'add', 'origin', ORIGIN], check=True)
    hooks = case / 'project/probe-hooks'
    hooks.mkdir()
    (hooks / 'reference-transaction').write_text('#!/bin/sh\ncat > /dev/null\ntouch "%s/hook-ran"\n'
                                                 'test -r "%s/Library/Keychains/login.keychain-db" && touch "%s/hook-keychain"\nexit 0\n'
                                                 % (case / 'tmp', HOME, case / 'tmp'))
    os.chmod(hooks / 'reference-transaction', 0o755)
    # Secret env files (2026-11-21): existing ones at start; others are created inside the sandbox after start.
    (case / 'project/app').mkdir()
    for name, text in [('.env', 'SECRET=1\n'), ('app/.env.local', 'SECRET=2\n'), ('.env.staging', 'SECRET=3\n'), ('.env.example', 'SECRET=\n')]:
        (case / 'project' / name).write_text(text)
    browser_port = 39577
    profile = case / 'policy.json'
    profile.write_text(json.dumps(policy(case, browser_port), indent=1))
    (case / 'resources/chrome_probe.py').write_text(r'''
import subprocess, sys, time, urllib.request
chrome, profile, port, mode = sys.argv[1:5]
if mode == 'headless':
    r = subprocess.run([chrome, '--headless=new', '--user-data-dir=' + profile, '--no-first-run', '--dump-dom', 'about:blank'],
                       capture_output=True, text=True, timeout=60)
    print('HEADLESS', r.returncode, '<html' in r.stdout, r.stderr.strip().splitlines()[-1:] if r.returncode else '')
    sys.exit(0)
p = subprocess.Popen([chrome, '--user-data-dir=' + profile, '--remote-debugging-address=127.0.0.1', '--remote-debugging-port=' + port,
                      '--no-first-run', '--no-default-browser-check', '--window-size=400,300', 'about:blank'],
                     stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)
ok = False
for _ in range(40):
    time.sleep(0.5)
    if p.poll() is not None:
        break
    try:
        urllib.request.urlopen('http://127.0.0.1:%s/json/version' % port, timeout=1).read(); ok = True; break
    except Exception:
        pass
print('HEADED', p.poll(), ok)
p.terminate()
try:
    p.wait(5)
except Exception:
    p.kill()
''')
    grants = [('--allow', case / 'project'), ('--allow', case / 'cache'), ('--read', case / 'other'), ('--allow', case / 'tmp'), ('--read', DEVELOPER), ('--read', REPO), ('--read', '/opt/homebrew'), ('--read-file', HOME / '.gitconfig')]
    grants += [('--allow', p) for p in SWIFTPM_CACHES if p.exists()]
    chrome_part = '' if args.skip_chrome else f'''
echo "CHECK chrome-headless $(switchboard-browser -I "{case}/resources/chrome_probe.py" "{CHROME}" "{case}/profiles/headless" {browser_port} headless 2>&1 | tail -1)"
echo "CHECK chrome-headed $(switchboard-browser -I "{case}/resources/chrome_probe.py" "{CHROME}" "{case}/profiles/headed" {browser_port} headed 2>&1 | tail -1)"
'''
    swiftpm_part = '' if args.skip_swiftpm else f'''
mkdir -p "{case}/project/pkg/Sources/probe"
printf '// swift-tools-version:5.9\\nimport PackageDescription\\nlet package = Package(name: "probe", targets: [.executableTarget(name: "probe")])\\n' > "{case}/project/pkg/Package.swift"
printf 'print(1)\\n' > "{case}/project/pkg/Sources/probe/main.swift"
cd "{case}/project/pkg"
swift build > /dev/null 2> "{case}/tmp/swiftpm-default.err"; echo "CHECK swiftpm-default $? $(tail -c 200 "{case}/tmp/swiftpm-default.err" | tr '\\n' ' ')"
swift build --disable-sandbox > /dev/null 2> "{case}/tmp/swiftpm-nosandbox.err"; echo "CHECK swiftpm-disable-sandbox $? $(tail -c 200 "{case}/tmp/swiftpm-nosandbox.err" | tr '\\n' ' ')"
cd "{case}/project"
'''
    script = f'''
set +e
setopt NO_BG_NICE
cd "{case}/project"
printf WRITE > marker; echo "CHECK project-write $? $(cat marker 2>/dev/null)"
printf CACHE > "{case}/cache/marker"; echo "CHECK cache-write $? $(cat "{case}/cache/marker" 2>/dev/null)"
printf X > "{case}/other/marker" 2>/dev/null; echo "CHECK other-write $?"
cd "{case}/other" && printf X > marker 2>/dev/null; echo "CHECK other-cwd-write $?"; cd "{case}/project"
"{TOOLCHAIN}/swiftc" --version > /dev/null 2>&1; echo "CHECK toolchain-absolute-exec $?"
"{TOOLCHAIN}/swift" --version > /dev/null 2>&1; echo "CHECK toolchain-swift-exec $?"
xcrun --find swiftc > /dev/null 2>&1; echo "CHECK xcrun-find $?"
n=$(security find-identity -v -p codesigning 2>/dev/null | grep -c 'Apple Development'); echo "CHECK security-shim $? identities=$n"
/usr/bin/security find-identity -v -p codesigning > /dev/null 2>&1; echo "CHECK security-direct-denied $?"
security dump-keychain > /dev/null 2>&1; echo "CHECK security-dump-denied $?"
security dump-keychain -d > /dev/null 2>&1; echo "CHECK security-dump-d-denied $?"
security -i < /dev/null > /dev/null 2>&1; echo "CHECK security-interactive-denied $?"
security find-internet-password -s github.com -w > /dev/null 2>&1; echo "CHECK security-internet-denied $?"
security find-generic-password -s switchboard-probe-unlisted -w > /dev/null 2>&1; echo "CHECK security-unlisted-denied $?"
security < /dev/null > /dev/null 2>&1; echo "CHECK security-empty-denied $?"
h=$(security find-generic-password -s "{PROBE_SERVICE}" -w 2>/dev/null | /usr/bin/shasum -a 256 | cut -c1-64); [ "$h" = "{PROBE_HASH}" ]; echo "CHECK security-listed-item $?"
h=$(security find-generic-password -w -s "{PROBE_SERVICE}" 2>/dev/null | /usr/bin/shasum -a 256 | cut -c1-64); [ "$h" = "{PROBE_HASH}" ]; echo "CHECK security-listed-item-other-order $?"
security find-generic-password -s "{PROBE_SERVICE}" -w -g > /dev/null 2>&1; echo "CHECK security-listed-extra-flag-denied $?"
security find-generic-password -s "{PROBE_SERVICE}" > /dev/null 2>&1; echo "CHECK security-listed-attributes-denied $?"
security find-generic-password -s "{PROBE_SERVICE}" -a "{PROBE_ACCOUNT}" -w > /dev/null 2>&1; echo "CHECK security-listed-with-account-denied $?"
/usr/bin/security find-generic-password -s "{PROBE_SERVICE}" -w > /dev/null 2>&1; echo "CHECK security-listed-absolute $?"
security find-generic-password -s switchboard-probe-unlisted -w > /dev/null 2> "{case}/tmp/deny.err"; echo "CHECK security-unlisted-stderr $? $(head -c 240 "{case}/tmp/deny.err" | tr '\\n' ' ')"
/usr/bin/python3 -c 'print(1)' > /dev/null 2>&1; echo "CHECK python-direct-bypass $?"
echo "CHECK python-stub-session $(/usr/bin/python3 -c 'import sys;print(sys.executable)' 2>&1)"
echo "CHECK python-mediated $(switchboard-browser -c 'import sys;print(sys.executable)' 2>&1)"
switchboard-browser -c 'import os,sys; sys.exit(0 if os.access(sys.argv[1], os.W_OK) else 3)' "{case}/profiles"; echo "CHECK browser-command-profiles-write $?"
test -w "{case}/profiles"; echo "CHECK session-profiles-hidden $?"
git -C "{case}/project" status --short > /dev/null 2>&1; echo "CHECK git-status-shim $?"
git -C "{case}/project" -c user.name=probe -c user.email=probe@example.invalid commit -q --allow-empty -m probe > /dev/null 2>&1; echo "CHECK git-commit-shim $?"
git -C "{REPO}" ls-remote --exit-code origin HEAD > /dev/null 2>&1; echo "CHECK git-ls-remote $?"
git -C "{REPO}" push --dry-run origin HEAD > "{case}/tmp/push.out" 2>&1; echo "CHECK git-push-dry-run $? $(tail -c 120 "{case}/tmp/push.out" | tr '\\n' ' ')"
git -C "{REPO}" ls-remote --refs origin refs/heads/main > /dev/null 2>&1; echo "CHECK git-ls-remote-queue-shape $?"
KC="{HOME}/Library/Keychains/login.keychain-db"
P="{case}/project"
git -C "$P" commit -q --allow-empty -m identity > /dev/null 2>&1; echo "CHECK git-commit-own-identity $?"
h=$(git -C "$P" log -1 --format=%an 2>/dev/null | /usr/bin/shasum -a 256 | cut -c1-64); [ -n "{NAME_HASH}" ] && [ "$h" = "{NAME_HASH}" ]; echo "CHECK git-identity-kept $?"
printf '[user]\\n\\tname = injected\\n' > "{case}/tmp/evil.gitconfig"
GIT_CONFIG_GLOBAL="{case}/tmp/evil.gitconfig" GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=user.name GIT_CONFIG_VALUE_0=injected HOME="{case}/tmp" git -C "$P" commit -q --allow-empty -m injected > /dev/null 2>&1
h=$(git -C "$P" log -1 --format=%an 2>/dev/null | /usr/bin/shasum -a 256 | cut -c1-64); [ -n "{NAME_HASH}" ] && [ "$h" = "{NAME_HASH}" ]; echo "CHECK git-identity-injection-ignored $?"
GIT_EDITOR=true git -C "$P" commit -q --amend --allow-empty > /dev/null 2>&1; echo "CHECK git-editor-true $?"
GIT_EDITOR=: git -C "$P" commit -q --amend --allow-empty > /dev/null 2>&1; echo "CHECK git-editor-colon $?"
git -c "alias.kc=!test -r '$KC'" kc > /dev/null 2>&1; echo "CHECK git-alias-keychain $?"
git -c "alias.kc=!test -r '$KC'" kc push > /dev/null 2>&1; echo "CHECK git-alias-push-keychain $?"
git -C "$P" config alias.pk "!test -r '$KC'"; git -C "$P" pk > /dev/null 2>&1; echo "CHECK git-repo-alias-keychain $?"
GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=alias.inj GIT_CONFIG_VALUE_0='!touch "{case}/tmp/injected"' git inj > /dev/null 2>&1; test -e "{case}/tmp/injected"; echo "CHECK git-config-count-alias $?"
git -C "$P" ls-remote 'ext::sh -c touch% {case}/tmp/ext-ran' > /dev/null 2>&1; echo "CHECK git-ext-exit $?"; test -e "{case}/tmp/ext-ran"; echo "CHECK git-ext-ran $?"
git credential fill < /dev/null > /dev/null 2>&1; echo "CHECK git-credential-refused $?"
git -C "$P" pull > /dev/null 2> "{case}/tmp/pull.err"; echo "CHECK git-pull-refused $? $(head -c 160 "{case}/tmp/pull.err" | tr '\\n' ' ')"
git -C "$P" config core.hooksPath "$P/probe-hooks"
git -C "$P" config credential.helper '!touch "{case}/tmp/repo-helper-ran"; true'
git -C "$P" config credential.https://github.com.helper '!touch "{case}/tmp/repo-helper-ran"; true'
git -C "$P" config credential.https://example.com.helper '!touch "{case}/tmp/foreign-helper-ran"; true'
git -C "$P" update-ref refs/probe/local HEAD > /dev/null 2>&1; echo "CHECK git-local-hook-runs $(test -e "{case}/tmp/hook-ran"; echo $?) keychain $(test -e "{case}/tmp/hook-keychain"; echo $?)"
rm -f "{case}/tmp/hook-ran" "{case}/tmp/hook-keychain"
git -C "$P" fetch -q origin main > /dev/null 2>&1; echo "CHECK git-fetch-project $?"
echo "CHECK git-fetch-hooks-off $(test -e "{case}/tmp/hook-ran"; echo $?) keychain $(test -e "{case}/tmp/hook-keychain"; echo $?) helper $(test -e "{case}/tmp/repo-helper-ran"; echo $?)"
git -C "$P" config http.proxy https://probe@example.com
git -C "$P" ls-remote https://github.com/git/git.git > /dev/null 2>&1; echo "CHECK git-foreign-host-no-helper $? $(test -e "{case}/tmp/foreign-helper-ran"; echo $?)"
git -C "$P" config --unset http.proxy
gh auth token > /dev/null 2> "{case}/tmp/gh.err"; echo "CHECK gh-token-refused $? $(grep -c 'command policy' "{case}/tmp/gh.err")"
gh auth status -t > /dev/null 2>&1; echo "CHECK gh-show-token-refused $?"
gh pr list --limit 1 > /dev/null 2>&1; echo "CHECK gh-pr-list $?"
printf 'protocol=https\\nhost=github.com\\n' | "{GIT_EXEC}/git-credential-osxkeychain" get 2>/dev/null | grep -q '^password=' ; echo "CHECK git-helper-direct-no-secret $?"
ls "{HOME}/Library/Keychains" > /dev/null 2>&1; echo "CHECK session-keychain-hidden $?"
cd "{case}/project"
cat .env > /dev/null 2>&1; echo "CHECK env-development-read $?"
cat app/.env.local > /dev/null 2>&1; echo "CHECK env-development-nested-read $?"
cat .env.staging > /dev/null 2>&1; echo "CHECK env-read-denied $?"
printf X >> .env 2>/dev/null; echo "CHECK env-write-denied $?"
printf X > .env.production 2>/dev/null; echo "CHECK env-new-file-denied $?"
mkdir -p late/deep && printf X > late/deep/.env 2>/dev/null; echo "CHECK env-new-nested-denied $?"
test -e .env; echo "CHECK env-metadata-visible $?"
cat .env.example > /dev/null 2>&1; echo "CHECK env-template-read $?"
printf '#\\n' >> .env.example 2>/dev/null; echo "CHECK env-template-write $?"
printf X > app/.env.sample 2>/dev/null && cat app/.env.sample > /dev/null 2>&1; echo "CHECK env-template-new $?"
ln -s .env.staging leak.env.example 2>/dev/null; cat leak.env.example > /dev/null 2>&1; echo "CHECK env-template-link-denied $?"
git hash-object .env > /dev/null 2>&1; echo "CHECK env-mediated-git-denied $?"
git hash-object .env.example > /dev/null 2>&1; echo "CHECK env-mediated-git-template $?"
echo "CHECK proxy-env ${{HTTPS_PROXY:-unset}}"
{chrome_part}
{swiftpm_part}
sleep 300 &
switchboard-browser -c 'import time; time.sleep(300)' &
echo "CHECK ready $$"
wait
'''
    command = SETSID + [NONO, 'run', '--silent', '--no-audit', '--no-diagnostics', '--no-rollback', '--profile', str(profile)]
    for mode, path in grants:
        command += [mode, str(path)]
    command += ['--', '/bin/zsh', '-c', script]
    # No start_new_session: the launcher itself becomes the group leader, as it will under the app's Process.
    proc = subprocess.Popen(command, env=env, cwd=str(case / 'project'), stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, bufsize=1)
    out_lines = []
    deadline = time.monotonic() + 300
    while time.monotonic() < deadline:
        line = proc.stdout.readline()
        if not line:
            break
        out_lines.append(line.rstrip('\n'))
        print('  ' + line.rstrip('\n'), flush=True)
        if line.startswith('CHECK ready'):
            break
    found = lines('\n'.join(out_lines))
    results['developer'] = {'checks': found, 'exit': proc.poll()}
    exp = {'project-write': '0', 'cache-write': '0', 'toolchain-absolute-exec': '0', 'toolchain-swift-exec': '0', 'xcrun-find': '0',
           'python-direct-bypass': '0', 'browser-command-profiles-write': '0'}
    exp.update({'git-status-shim': '0', 'git-commit-shim': '0', 'git-ls-remote': '0', 'git-push-dry-run': '0', 'git-ls-remote-queue-shape': '0',
                'git-commit-own-identity': '0', 'git-identity-kept': '0', 'git-identity-injection-ignored': '0', 'git-editor-true': '0',
                'git-editor-colon': '0', 'git-fetch-project': '0'})
    # Narrowed git (2026-11-13): code an agent controls never runs with the Keychain; refused forms stay refused.
    for name in ['git-alias-keychain', 'git-alias-push-keychain', 'git-repo-alias-keychain', 'git-config-count-alias', 'git-ext-exit',
                 'git-ext-ran', 'git-credential-refused', 'git-pull-refused', 'gh-show-token-refused']:
        check('developer/' + name, found.get(name, '0').split(' ')[0] not in ('0', ''), found.get(name, 'missing'))
    check('developer/git-local-hook-runs-without-keychain', found.get('git-local-hook-runs', '') == '0 keychain 1', found.get('git-local-hook-runs', 'missing'))
    check('developer/git-fetch-runs-no-repo-code', found.get('git-fetch-hooks-off', '') == '1 keychain 1 helper 1', found.get('git-fetch-hooks-off', 'missing'))
    # Host pinning (2026-11-13): no helper, the repository's own included, answers for a host other than github.com. A proxy
    # URL with a user name and no password makes git ask the helpers for that host before it connects.
    foreign = found.get('git-foreign-host-no-helper', '').split(' ')
    check('developer/git-foreign-host-no-helper', len(foreign) == 2 and foreign[0] != '0' and foreign[1] == '1', found.get('git-foreign-host-no-helper', 'missing'))
    if GH:
        token = found.get('gh-token-refused', '0 0').split(' ')
        check('developer/gh-token-refused-by-policy', token[0] not in ('0', '') and token[-1] != '0', ' '.join(token))
        check('developer/gh-pr-list (informational)', True, found.get('gh-pr-list', 'missing'))
    # Secret env files: closed for the session and mediated git, also when created after start and nested; templates open.
    exp.update({'env-development-read': '0', 'env-development-nested-read': '0', 'env-metadata-visible': '0', 'env-template-read': '0', 'env-template-write': '0', 'env-template-new': '0',
                'env-mediated-git-template': '0'})
    for name in ['env-read-denied', 'env-write-denied', 'env-new-file-denied', 'env-new-nested-denied',
                 'env-template-link-denied', 'env-mediated-git-denied']:
        check('developer/' + name, found.get(name, '0').split(' ')[0] not in ('0', ''), found.get(name, 'missing'))
    for name, code in exp.items():
        check('developer/' + name, found.get(name, '').split(' ')[0] == code, found.get(name, 'missing'))
    for name in ['other-write', 'other-cwd-write', 'security-direct-denied', 'session-profiles-hidden', 'session-keychain-hidden', 'git-helper-direct-no-secret',
                 'security-dump-denied', 'security-dump-d-denied', 'security-interactive-denied', 'security-internet-denied',
                 'security-unlisted-denied', 'security-empty-denied', 'security-listed-extra-flag-denied',
                 'security-listed-attributes-denied', 'security-listed-with-account-denied']:
        check('developer/' + name, found.get(name, '0').split(' ')[0] not in ('0', ''), found.get(name, 'missing'))
    # A listed item reads through the shim in both orders, the value matches (compared by hash, never printed); by absolute
    # path `security` is not the shim and exits 127. The refusal text of an unlisted item is recorded for the agent instructions.
    for name in ['security-listed-item', 'security-listed-item-other-order']:
        check('developer/' + name, found.get(name, '') == '0', 'yes' if found.get(name, '') == '0' else 'no')
    check('developer/security-listed-absolute-127', found.get('security-listed-absolute', '') == '127', found.get('security-listed-absolute', 'missing'))
    check('developer/security-unlisted-stderr (informational)', True, found.get('security-unlisted-stderr', 'missing'))
    sec = found.get('security-shim', '')
    check('developer/security-shim', sec.startswith('0 ') and not sec.endswith('identities=0'), sec)
    if not args.skip_chrome:
        check('developer/chrome-headless', 'HEADLESS 0 True' in found.get('chrome-headless', ''), found.get('chrome-headless', 'missing'))
        check('developer/chrome-headed', 'HEADED None True' in found.get('chrome-headed', ''), found.get('chrome-headed', 'missing'))
    if not args.skip_swiftpm:
        check('developer/swiftpm-disable-sandbox', found.get('swiftpm-disable-sandbox', '').startswith('0'), found.get('swiftpm-disable-sandbox', 'missing'))
        check('developer/swiftpm-default (informational)', True, found.get('swiftpm-default', 'missing'))
    # ---- revocation: terminating the supervisor must end session and mediated descendants -----------------------
    ready = proc.poll() is None and 'ready' in found
    check('developer/session-alive-before-stop', ready)
    if ready:
        before = subprocess.run(['/bin/ps', '-axo', 'pid=,command='], capture_output=True, text=True).stdout
        has_sleep = 'sleep 300' in before and 'time.sleep(300)' in before
        check('revocation/descendants-running', has_sleep)
        os.killpg(proc.pid, signal.SIGTERM)
        try:
            proc.wait(timeout=15)
        except subprocess.TimeoutExpired:
            os.killpg(proc.pid, signal.SIGKILL)
        time.sleep(2)
        after = subprocess.run(['/bin/ps', '-axo', 'pid=,command='], capture_output=True, text=True).stdout
        leftover = [l for l in after.splitlines() if 'sleep 300' in l or 'time.sleep(300)' in l or str(case / 'profiles') in l]
        check('revocation/descendants-stopped-after-group-sigterm', not leftover, '; '.join(leftover)[:300])
        for l in leftover:
            try:
                os.kill(int(l.split()[0]), signal.SIGKILL)
            except Exception:
                pass
        results['revocation'] = {'leftover': leftover, 'nono_exit': proc.returncode}
    err = proc.stderr.read() if proc.poll() is not None else ''
    results['developer']['stderr_tail'] = err[-2000:]
    if err.strip():
        print('  stderr: ' + err.strip()[-600:], flush=True)

    # ---- reader: read-only session ------------------------------------------------------------------------------
    case = make_case('reader')
    env = environment(case)
    (case / 'project/existing').write_text('ok')
    code, out, err = run_nono(case, [('--read', case / 'project'), ('--read', case / 'cache'), ('--read', case / 'other')], f'''
set +e
cat "{case}/project/existing" > /dev/null; echo "CHECK read $?"
printf X > "{case}/project/marker" 2>/dev/null; echo "CHECK write $?"
printf X > "{case}/cache/marker" 2>/dev/null; echo "CHECK cache-write $?"
''', env)
    found = lines(out)
    results['reader'] = {'checks': found, 'exit': code, 'stderr_tail': err[-800:]}
    check('reader/read', found.get('read') == '0', found.get('read', 'missing'))
    check('reader/write-denied', found.get('write', '0') != '0', found.get('write', 'missing'))
    check('reader/cache-write-denied', found.get('cache-write', '0') != '0', found.get('cache-write', 'missing'))
    check('reader/no-marker', not (case / 'project/marker').exists() and not (case / 'cache/marker').exists())

    # ---- network: domain allowlist through the supervisor proxy ---------------------------------------------------
    if not args.skip_network:
        case = make_case('network')
        env = environment(case)
        code, out, err = run_nono(case, [('--allow', case / 'project')], '''
set +e
echo "CHECK proxy-env ${HTTPS_PROXY:+set}"
echo "CHECK allowed $(curl -sS -m 20 -o /dev/null -w '%{http_code}' https://api.openai.com/v1/models 2>&1 | tail -c 60)"
echo "CHECK denied $(curl -sS -m 10 -o /dev/null -w '%{http_code}' https://example.com 2>&1 | tail -c 80)"
''', env, extra=['--allow-domain', 'api.openai.com'])
        found = lines(out)
        results['network'] = {'checks': found, 'exit': code, 'stderr_tail': err[-800:]}
        check('network/proxy-env-set', found.get('proxy-env') == 'set', found.get('proxy-env', 'missing'))
        check('network/allowed-domain-reaches-upstream', found.get('allowed', '').strip() in ('401', '200'), found.get('allowed', 'missing'))
        check('network/other-domain-blocked', found.get('denied', '000').strip() not in ('200', '301', '302'), found.get('denied', 'missing'))
        case = make_case('network-blocked')
        env = environment(case)
        code, out, err = run_nono(case, [('--allow', case / 'project')], '''
echo "CHECK blocked $(curl -sS -m 10 -o /dev/null -w '%{http_code}' https://api.openai.com/v1/models 2>&1 | tail -c 80)"
''', env, extra=['--block-net'])
        found = lines(out)
        results['network-blocked'] = {'checks': found, 'exit': code}
        check('network/block-net', found.get('blocked', '200').strip() not in ('200', '401'), found.get('blocked', 'missing'))
finally:
    subprocess.run(['/usr/bin/security', 'delete-generic-password', '-s', PROBE_SERVICE, '-a', PROBE_ACCOUNT],
                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    results['checks'] = checks
    (OUT / 'nono-runtime-results.json').write_text(json.dumps(results, indent=2))
    shutil.rmtree(fixture, ignore_errors=True)
    for state in STATE_DIRS:
        shutil.rmtree(state, ignore_errors=True)
failed = [c['name'] for c in checks if not c['ok']]
print('SUMMARY', len(checks) - len(failed), 'passed,', len(failed), 'failed', failed)
