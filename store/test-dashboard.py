#!/usr/bin/env python3
"""Run: AIDE_TASK_PY=path/to/aide-core-skill-task/scripts/task.py python3 test-dashboard.py"""
import importlib.util
import os
import sqlite3
import subprocess
import sys
import tempfile
import threading
import urllib.error
import urllib.parse
import urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
tmp = tempfile.mkdtemp()
os.environ.update(AIDE_STATE_DIR=tmp, DASH_PORT='0')
os.environ.pop('OPENCODE_SESSION_ID', None)
spec = importlib.util.spec_from_file_location('dashboard', os.path.join(HERE, 'dashboard.py'))
dash = importlib.util.module_from_spec(spec)
spec.loader.exec_module(dash)
srv = dash.server()
dash.Handler.log_message = lambda *a: None
threading.Thread(target=srv.serve_forever, daemon=True).start()
url = 'http://127.0.0.1:%d' % srv.server_address[1]
failed = []


def call(name, want, path='/', data=None, headers=None, has='', lacks=None):
    req = urllib.request.Request(url + path, urllib.parse.urlencode(data).encode() if data else None, headers or {})
    try:
        with urllib.request.urlopen(req, timeout=10) as r:
            code, text = r.status, r.read().decode()
    except urllib.error.HTTPError as e:
        code, text = e.code, e.read().decode()
    if code != want or has not in text or (lacks and lacks in text):
        failed.append('%s: %d %s' % (name, code, text[:200]))


call('no database yet', 503)
steps = os.path.join(tmp, 's')
with open(steps, 'w') as f:
    f.write('one\n')
subprocess.run([sys.executable, '-I', os.environ['AIDE_TASK_PY'], 'dispatch', 'd1', '--agent', 'a', '--type', 'code',
                '--difficulty', '1', '--title', '<script>x</script>', '--steps', steps], check=True,
               capture_output=True)
call('lists, escaped', 200, has='&lt;script&gt;', lacks='<script>')
call('other origin refused', 403, '/clear', {'id': 'd1', 'cleared': '1'}, {'Origin': 'http://evil.example'})
call('bad flag', 400, '/clear', {'id': 'd1', 'cleared': '2'})
call('unknown task', 404, '/clear', {'id': "x' OR 1=1 --", 'cleared': '1'})
call('huge body', 400, '/clear', {'id': 'x' * 5000, 'cleared': '1'})
call('unknown path', 404, '/cmd', {'id': 'd1'})
call('clear', 200, '/clear', {'id': 'd1', 'cleared': '1'}, lacks='>d1<')
call('hidden', 200, lacks='>d1<')
call('shown with all', 200, '/?all=1', has='>d1<')
c = sqlite3.connect(os.path.join(tmp, 'staff.db'))
if c.execute('SELECT phase, state FROM task').fetchall() != [('open', 'open')]:
    failed.append('clearing changed the task')
c.close()
call('restore', 200, '/clear', {'id': 'd1', 'cleared': '0'}, has='>d1<')
srv.shutdown()
print('fail=%d' % len(failed))
print('\n'.join(failed))
sys.exit(1 if failed else 0)
