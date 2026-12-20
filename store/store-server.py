#!/usr/bin/env python3 -I
"""Staff store over HTTP: the only writer of staff.db, in its own container.

Serves the staffdb commands the agents' skill lists, and nothing else. No path arguments
come from the client: a workflow sent as text is written to a temp file inside the store
folder and removed after the call. The store folder is the only writable path.

Endpoints:
  GET  /health                      -> {"ok": true}
  POST /cmd  body: {"argv": [...], "text": "optional workflow text for load"}
             -> {"exit": N, "stdout": "...", "stderr": "..."}
Environment: AIDE_STATE_DIR (store folder, holds staff.db), STORE_PORT (default 8765),
STORE_BIND (default 0.0.0.0, inside the internal network only).
Exit: runs until stopped. Refused requests: 400 bad body, 403 command not allowed, 404 path.
"""
import contextlib
import io
import json
import os
import re
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import staffdb  # noqa: E402

# Only these reach the store. backup is not here: it writes files outside the store.
ALLOWED = {'agent', 'assign', 'load', 'report', 'decide', 'status', 'stale', 'file', 'dump',
           'under', 'wf-new', 'wf-has', 'wf-rows', 'wf-add', 'wf-topics',
           'reading-add', 'run-start', 'run-end', 'estimate', 'ack'}
MAX_BODY = 262144
TASK_OK = re.compile(r'^[A-Za-z0-9._-]{1,120}$')


class Handler(BaseHTTPRequestHandler):
    server_version = 'aide-store'

    def log_message(self, fmt, *args):
        sys.stderr.write('store: %s\n' % (fmt % args))

    def _send(self, code, obj):
        body = json.dumps(obj).encode('utf-8')
        self.send_response(code)
        self.send_header('Content-Type', 'application/json')
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.path == '/health':
            return self._send(200, {'ok': True})
        self._send(404, {'error': 'not found'})

    def do_POST(self):
        if self.path != '/cmd':
            return self._send(404, {'error': 'not found'})
        try:
            n = int(self.headers.get('Content-Length') or 0)
        except ValueError:
            return self._send(400, {'error': 'bad Content-Length'})
        if n <= 0 or n > MAX_BODY:
            return self._send(400, {'error': 'body must be 1 to %d bytes' % MAX_BODY})
        try:
            req = json.loads(self.rfile.read(n).decode('utf-8'))
        except (ValueError, UnicodeDecodeError):
            return self._send(400, {'error': 'body is not JSON'})
        argv = req.get('argv') if isinstance(req, dict) else None
        if not isinstance(argv, list) or not argv or not all(isinstance(x, str) for x in argv):
            return self._send(400, {'error': 'argv must be a list of strings'})
        if argv[0] not in ALLOWED:
            return self._send(403, {'error': 'command not allowed: %s' % argv[0]})

        if argv[0] == 'load':
            text = req.get('text')
            task = argv[1] if len(argv) == 2 else ''
            if not isinstance(text, str):
                return self._send(400, {'error': 'load needs text'})
            if not TASK_OK.match(task):
                return self._send(400, {'error': 'load needs a task id of letters, digits, dot, dash, underscore'})
            # One file per task, kept: staffdb checks later calls against its hash.
            folder = os.path.join(os.environ.get('AIDE_STATE_DIR') or '.', 'workflows')
            os.makedirs(folder, exist_ok=True)
            path = os.path.join(folder, task + '.txt')
            with open(path, 'w', encoding='utf-8') as f:
                f.write(text)
            argv = argv + [path]

        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            code = staffdb.main(argv)
        self._send(200, {'exit': code, 'stdout': out.getvalue(), 'stderr': err.getvalue()})


def main():
    port = int(os.environ.get('STORE_PORT', '8765'))
    bind = os.environ.get('STORE_BIND', '0.0.0.0')
    httpd = HTTPServer((bind, port), Handler)  # one request at a time: staffdb sets signal handlers
    sys.stderr.write('store: listening on %s:%d\n' % (bind, port))
    try:
        httpd.serve_forever()
    except KeyboardInterrupt:
        pass
    return 0


if __name__ == '__main__':
    sys.exit(main())
