#!/bin/zsh
# Prints a fresh Direct Tailscale pairing code. Run it on the Mac Studio, for example over SSH from the MacBook.
# Usage: zsh scripts/direct-pair-code.sh [--socket PATH]
set -euo pipefail
exec /usr/bin/python3 -B - "$@" <<'PY'
import argparse
import json
import os
import re
import socket
import sys

data_root = os.environ.get('SWITCHBOARD_DATA_ROOT') or os.path.expanduser('~/Library/Application Support/Switchboard')
parser = argparse.ArgumentParser(prog='direct-pair-code.sh', description='Print a fresh Direct Tailscale pairing code from the running Switchboard.')
# The name is `DirectRemoteProtocol.adminSocketName`.
parser.add_argument('--socket', default=os.path.join(data_root, 'direct-admin.sock'), metavar='PATH',
                    help='the admin socket (default: direct-admin.sock in the Switchboard data folder)')
path = parser.parse_args().socket

reply = b''
try:
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as client:
        client.settimeout(10)
        client.connect(path)
        client.sendall(b'{"action":"mint_pair_code"}\n')
        while b'\n' not in reply and len(reply) < 65536:
            chunk = client.recv(4096)
            if not chunk:
                break
            reply += chunk
except (FileNotFoundError, ConnectionRefusedError):
    sys.exit('error: Switchboard Direct Remote is not running on this Mac. Open Switchboard and turn on Direct Tailscale.')
except OSError as error:
    sys.exit(f'error: cannot ask Switchboard for a pairing code: {error}')

try:
    answer = json.loads(reply.split(b'\n', 1)[0])
except ValueError:
    answer = None
if not isinstance(answer, dict):
    sys.exit('error: Switchboard sent an answer this script cannot read.')
code = answer.get('pairCode')
if answer.get('ok') is True and isinstance(code, str) and re.fullmatch(r'[0-9A-Z-]{1,32}', code):
    print(code)
else:
    reason = answer.get('error')
    sys.exit('error: Switchboard did not issue a pairing code' + (f': {reason[:200]!a}' if isinstance(reason, str) else '.'))
PY
