#!/usr/bin/env python3
"""The staff.db dashboard: lists the dashboard table, and writes only its cleared flag.

usage: dashboard.py     (AIDE_STATE_DIR, DASH_BIND=127.0.0.1, DASH_PORT=8766)
"""
import html
import os
import sqlite3
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


def db():
    base = os.environ.get('AIDE_STATE_DIR') or os.path.expanduser('~/.local/state/aide')
    c = sqlite3.connect('file:%s?mode=rw' % os.path.join(base, 'staff.db'), uri=True, timeout=10)
    c.row_factory = sqlite3.Row
    return c


def page(show_all):
    c = db()
    try:
        rows = c.execute(
            'SELECT t.id, t.title, t.agent, t.phase, t.difficulty, t.model, d.cleared, s.quality, '
            "  (SELECT COUNT(*) FROM subtask x WHERE x.task_id = t.id AND x.state = 'passed') AS done, "
            '  (SELECT COUNT(*) FROM subtask x WHERE x.task_id = t.id) AS total, '
            "  (SELECT COUNT(*) FROM subtask x WHERE x.task_id = t.id AND x.state = 'waiting') AS waiting "
            'FROM dashboard d JOIN task t ON t.id = d.task_id LEFT JOIN score s ON s.task_id = t.id '
            'WHERE d.cleared = 0 OR ? ORDER BY t.created DESC, t.id', (int(show_all),)).fetchall()
    finally:
        c.close()

    def e(v):
        return html.escape('' if v is None else str(v), quote=True)

    body = ''.join(
        '<tr><td>%s</td><td>%s</td><td>%s</td><td>%s%s</td><td>%s/%s</td><td>%s</td><td>%s</td><td>%s</td>'
        '<td><form method="post" action="/clear"><input type="hidden" name="id" value="%s">'
        '<input type="hidden" name="cleared" value="%d"><button>%s</button></form></td></tr>' % (
            e(r['id']), e(r['title']), e(r['agent']), e(r['phase']), ' (needs you)' if r['waiting'] else '',
            r['done'], r['total'], e(r['difficulty']), e(r['model']), e(r['quality']),
            e(r['id']), 0 if r['cleared'] else 1, 'Restore' if r['cleared'] else 'Clear') for r in rows)
    link = ('/', 'Hide cleared') if show_all else ('/?all=1', 'Show cleared')
    return ('<!doctype html><meta charset="utf-8"><meta name="viewport" content="width=device-width">'
            '<title>AIDE tasks</title><style>body{font-family:sans-serif}td,th{padding:4px 10px;text-align:left}'
            '</style><h1>Tasks</h1><p><a href="%s">%s</a></p>' % link
            + '<table><tr><th>Task<th>Title<th>Agent<th>Phase<th>Done<th>Difficulty<th>Model<th>Quality<th></tr>'
            + body + '</table>')


def set_cleared(task, cleared):
    """True when a row changed. No other table is written."""
    c = db()
    try:
        with c:
            return c.execute('UPDATE dashboard SET cleared = ? WHERE task_id = ?', (int(cleared), task)).rowcount == 1
    finally:
        c.close()


class Handler(BaseHTTPRequestHandler):
    server_version = 'aide-dashboard'
    timeout = 20

    def reply(self, code, text='', location=None):
        data = text.encode('utf-8')
        self.send_response(code)
        self.send_header('Content-Type', 'text/html; charset=utf-8')
        self.send_header('Content-Security-Policy', "default-src 'none'; style-src 'unsafe-inline'; form-action 'self'")
        self.send_header('Content-Length', str(len(data)))
        if location:
            self.send_header('Location', location)
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        url = urllib.parse.urlsplit(self.path)
        if url.path != '/':
            return self.reply(404, 'not found')
        try:
            self.reply(200, page('all=1' in url.query))
        except sqlite3.Error:
            self.reply(503, 'no tasks yet, or staff.db cannot be read')

    def do_POST(self):
        if self.path != '/clear':
            return self.reply(404, 'not found')
        # Another web site must not press the button for the user.
        origin = self.headers.get('Origin')
        if origin and urllib.parse.urlsplit(origin).netloc != self.headers.get('Host'):
            return self.reply(403, 'wrong origin')
        try:
            size = int(self.headers.get('Content-Length') or 0)
        except ValueError:
            size = -1
        if not 0 < size <= 2000:
            return self.reply(400, 'bad request')
        form = urllib.parse.parse_qs(self.rfile.read(size).decode('utf-8', 'replace'))
        task, cleared = form.get('id', [''])[0], form.get('cleared', [''])[0]
        if cleared not in ('0', '1'):
            return self.reply(400, 'bad request')
        try:
            if not set_cleared(task, cleared == '1'):
                return self.reply(404, 'no such task')
        except sqlite3.Error:
            return self.reply(503, 'staff.db cannot be written')
        self.reply(303, location='/')


def server():
    return ThreadingHTTPServer((os.environ.get('DASH_BIND', '127.0.0.1'), int(os.environ.get('DASH_PORT', '8766'))),
                               Handler)


if __name__ == '__main__':
    server().serve_forever()
