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

        def sc(*argv):
            return call(base, '/cmd', {'argv': list(argv)})

        def new_reading(pct):
            s, b = sc('reading-add', 'claude', '5h', pct, '2026-12-20T18:00Z', 'test')
            return b.get('stdout', '').strip()

        s, b = sc('reading-add', 'claude', '5h', '150', '', 'test')
        check('reading-add refuses pct above 100', s == 200 and b.get('exit') == 1)
        r1 = new_reading('100')
        check('reading-add adds one reading', r1.isdigit(), r1)

        s, b = sc('run-start', 'T-A', 'm1', 'build', 'small', r1)
        ra = b.get('stdout', '').strip()
        check('run-start returns a run id', b.get('exit') == 0 and ra.isdigit(), b.get('stderr', '').strip())
        r2 = new_reading('90')
        s, b = sc('run-end', ra, r2)
        check('run-end gives cost 10.00', b.get('exit') == 0 and 'cost_pct=10.00' in b.get('stdout', ''),
              b.get('stdout', '').strip())
        s, b = sc('run-end', ra, r2)
        check('run-end refuses a run that already ended', b.get('exit') == 1)

        r3 = new_reading('100')  # a reset: the reading went up
        s, b = sc('run-start', 'T-B', 'm1', 'build', 'small', r2)
        rb = b.get('stdout', '').strip()
        s, b = sc('run-end', rb, r3)
        check('run-end after a reset gives NULL cost', b.get('exit') == 0 and 'NULL' in b.get('stdout', ''),
              b.get('stdout', '').strip())

        s, b = sc('estimate', 'build', 'small', 'm1')
        check('estimate with 1 run is low_conf yes',
              b.get('exit') == 0 and 'n=1' in b.get('stdout', '') and 'low_conf=yes' in b.get('stdout', ''),
              b.get('stdout', '').strip())

        # Five runs with costs 10, 10, 10, 10, 50: the 50 is an outlier and is dropped.
        before = r3
        for pct in ('90', '80', '70', '60', '10'):
            s, b = sc('run-start', 'T-C', 'm1', 'build', 'large', before)
            rid = b.get('stdout', '').strip()
            after = new_reading(pct)
            sc('run-end', rid, after)
            before = after
        s, b = sc('estimate', 'build', 'large', 'm1')
        out = b.get('stdout', '')
        check('estimate drops the outlier of 5 runs (n=4, mean 10.00)',
              b.get('exit') == 0 and 'n=4' in out and 'mean_pct=10.00' in out and 'low_conf=no' in out, out.strip())

        # ack: only a finished task, once. T1 has an open step, so it is refused.
        s, b = sc('ack', 'T1')
        check('ack of an open task is refused', b.get('exit') == 1 and 'not complete' in b.get('stderr', ''),
              b.get('stderr', '').strip())
        sc('assign', 'T-ACK', 'aide-manager', 'ack check')
        s, b = call(base, '/cmd', {'argv': ['load', 'T-ACK'], 'text': '1.1 Only step [gate]\n'})
        check('load a 1-step workflow for T-ACK', b.get('exit') == 0, b.get('stderr', '').strip())
        s, b = sc('report', 'T-ACK', '1.1', 'done', 'proof')
        check('report of the gated step waits for ok', b.get('exit') == 0, b.get('stdout', '').strip())
        s, b = sc('decide', 'T-ACK', '1.1', 'ok', 'checked')
        check('decide ok on the step', b.get('exit') == 0, b.get('stderr', '').strip())
        s, b = sc('ack', 'T-ACK')
        check('ack after the steps are ok succeeds', b.get('exit') == 0 and 'T-ACK' in b.get('stdout', ''),
              b.get('stderr', '').strip())
        s, b = sc('ack', 'T-ACK')
        check('second ack is refused', b.get('exit') == 1 and 'already acknowledged' in b.get('stderr', ''),
              b.get('stderr', '').strip())
        s, b = sc('ack', 'NO-SUCH')
        check('ack of an unknown task is refused', b.get('exit') == 1)
        s, b = sc('ack', 'T-ACK', 'extra')
        check('ack with an extra argument is a usage error (exit 2)', b.get('exit') == 2)
    finally:
        proc.terminate()
        proc.wait(timeout=10)

    ok = all(results)
    print('summary: %d of %d ok' % (sum(results), len(results)))
    return 0 if ok else 1


if __name__ == '__main__':
    sys.exit(main(sys.argv))
