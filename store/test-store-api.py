#!/usr/bin/env python3 -I
"""Test the staff store API: starts store-server.py on a free port with a temp store folder.

Usage: test-store-api.py [WORKDIR]   (run from any folder; it finds store-server.py next to itself)
Prints one line per check: ok or FAIL. Last line: summary. Exit: 0 all ok, 1 a check failed.
"""
import json
import os
import socket
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
SERVER = os.path.join(HERE, 'store-server.py')
results = []


def check(name, cond, detail=''):
    results.append(bool(cond))
    print('%s %s%s' % ('ok  ' if cond else 'FAIL', name, (' (%s)' % detail) if detail else ''))


def free_port():
    s = socket.socket()
    s.bind(('127.0.0.1', 0))
    port = s.getsockname()[1]
    s.close()
    return port


def call(base, path, body=None):
    data = None if body is None else (body if isinstance(body, bytes) else json.dumps(body).encode())
    req = urllib.request.Request(base + path, data=data, method='POST' if data is not None else 'GET')
    req.add_header('Content-Type', 'application/json')
    try:
        with urllib.request.urlopen(req, timeout=10) as r:
            return r.status, json.loads(r.read().decode())
    except urllib.error.HTTPError as e:
        return e.code, json.loads(e.read().decode() or '{}')


def main(argv):
    work = argv[1] if len(argv) > 1 else tempfile.mkdtemp(prefix='store-api-')
    state = os.path.join(work, 'store')
    os.makedirs(state, exist_ok=True)
    port = free_port()
    env = dict(os.environ, AIDE_STATE_DIR=state, STORE_PORT=str(port), STORE_BIND='127.0.0.1')
    proc = subprocess.Popen([sys.executable, '-I', SERVER], env=env,
                            stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
    base = 'http://127.0.0.1:%d' % port
    try:
        for _ in range(50):
            try:
                if call(base, '/health')[0] == 200:
                    break
            except OSError:
                time.sleep(0.1)
        status, body = call(base, '/health')
        check('health answers', status == 200 and body.get('ok') is True)
        check('unknown path is 404', call(base, '/nope')[0] == 404)
        check('body that is not JSON is 400', call(base, '/cmd', b'{not json')[0] == 400)
        check('argv missing is 400', call(base, '/cmd', {'x': 1})[0] == 400)
        check('argv with non-string is 400', call(base, '/cmd', {'argv': ['status', 3]})[0] == 400)

        s, b = call(base, '/cmd', {'argv': ['backup', '/tmp/x']})
        check('backup is refused (403)', s == 403)
        s, b = call(base, '/cmd', {'argv': ['rm', '-rf', state]})
        check('shell-like command is refused (403)', s == 403)

        s, b = call(base, '/cmd', {'argv': ['assign', 'T1', 'aide-manager', 'target-x']})
        check('assign runs', s == 200 and b.get('exit') == 0, b.get('stderr', ''))

        wf = '1.1 First step\n1.2 Second step [gate]\n'
        s, b = call(base, '/cmd', {'argv': ['load', 'T1'], 'text': wf})
        check('load with text runs', s == 200 and b.get('exit') == 0, b.get('stderr', '').strip())
        leftover = [f for f in os.listdir(state) if f.startswith('load-')]
        check('load removes its temp file', not leftover, str(leftover))

        s, b = call(base, '/cmd', {'argv': ['load', 'T1', '/etc/passwd'], 'text': wf})
        check('load refuses an extra path argument (400)', s == 400)

        s, b = call(base, '/cmd', {'argv': ['load', '../escape'], 'text': wf})
        check('load refuses a task id with a slash (400)', s == 400)

        s, b = call(base, '/cmd', {'argv': ['load', 'T1']})
        check('load without text is 400', s == 400)

        s, b = call(base, '/cmd', {'argv': ['report', 'T1', '1.2', 'x', '']})
        check('out-of-order report is refused', s == 200 and b.get('exit') != 0,
              b.get('stderr', '').strip())

        s, b = call(base, '/cmd', {'argv': ['report', 'T1', '1.1', 'done', '']})
        check('in-order report runs', s == 200 and b.get('exit') == 0, b.get('stderr', '').strip())

        s, b = call(base, '/cmd', {'argv': ['status', 'T1']})
        check('status shows the workflow', s == 200 and 'T1' in b.get('stdout', ''))

        check('store file is in the store folder', os.path.isfile(os.path.join(state, 'staff.db')))
    finally:
        proc.terminate()
        proc.wait(timeout=10)

    ok = all(results)
    print('summary: %d of %d ok' % (sum(results), len(results)))
    return 0 if ok else 1


if __name__ == '__main__':
    sys.exit(main(sys.argv))
