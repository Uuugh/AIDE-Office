#!/usr/bin/env python3 -I
"""Write the staff dashboard as one self-contained HTML file: FOLDER/dashboard.html.

Reads staffdb.state() through staffdb (read only; the store is AIDE_STATE_DIR/staff.db).
The page makes no requests of its own and holds no secrets. The page reloads itself every
20 seconds. Each completed, unacknowledged task has an Acknowledge button that copies the
todo.sh ack-task command to the clipboard; the person runs it in a terminal.
Usage: make-dashboard.py FOLDER
Exit: 0 written, 1 store or write failure, 2 usage error.
"""
import html
import os
import sqlite3
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import staffdb  # noqa: E402

REFRESH_SECONDS = 20
ACK_CMD = ('docker exec aide-office sh /home/aide/staff/.agents/skills/'
           'aide-assistant-skill-todo/scripts/todo.sh ack-task %s')

CSS = """
:root, :root[data-theme="light"] {
  --bg: #f5f5f2; --card: #ffffff; --fg: #1c1c1a; --muted: #62625c; --line: #d8d8d0;
  --ok: #1e7b34; --wait: #8a5a00; --bad: #b42318; --accent: #2f5d8a; --btn-fg: #ffffff;
}
@media (prefers-color-scheme: dark) {
  :root:not([data-theme="light"]) {
    --bg: #161715; --card: #1f201d; --fg: #e8e8e3; --muted: #a3a39b; --line: #3a3b36;
    --ok: #6fcf85; --wait: #e3b04b; --bad: #ff8a80; --accent: #8ab4e8; --btn-fg: #111111;
  }
}
:root[data-theme="dark"] {
  --bg: #161715; --card: #1f201d; --fg: #e8e8e3; --muted: #a3a39b; --line: #3a3b36;
  --ok: #6fcf85; --wait: #e3b04b; --bad: #ff8a80; --accent: #8ab4e8; --btn-fg: #111111;
}
* { box-sizing: border-box; }
body { margin: 0; padding: 16px; font: 15px/1.45 system-ui, sans-serif; background: var(--bg); color: var(--fg); }
header { display: flex; flex-wrap: wrap; align-items: baseline; justify-content: space-between; gap: 8px; margin-bottom: 12px; }
h1 { font-size: 1.3em; margin: 0; }
h2 { font-size: 1.05em; margin: 20px 0 8px; }
.muted { color: var(--muted); font-size: 0.9em; }
button { font: inherit; border: 0; border-radius: 6px; padding: 6px 12px; cursor: pointer; background: var(--accent); color: var(--btn-fg); }
button.secondary { background: transparent; color: var(--fg); border: 1px solid var(--line); }
.hint { color: var(--ok); font-size: 0.9em; margin-left: 8px; }
.card { background: var(--card); border: 1px solid var(--line); border-radius: 8px; padding: 12px; margin-bottom: 10px; }
.card-head { display: flex; flex-wrap: wrap; justify-content: space-between; align-items: center; gap: 8px; margin-bottom: 6px; }
.task-id { font-weight: 600; word-break: break-all; }
ol.steps { list-style: none; margin: 0; padding: 0; }
ol.steps li { padding: 4px 0; border-top: 1px solid var(--line); }
ol.steps li:first-child { border-top: 0; }
.badge { display: inline-block; font-size: 0.8em; font-weight: 600; padding: 1px 7px; border-radius: 10px; border: 1px solid currentColor; margin-right: 6px; }
.s-ok { color: var(--ok); }
.s-waiting { color: var(--wait); }
.s-rejected { color: var(--bad); }
.s-open { color: var(--muted); }
.note { color: var(--muted); font-size: 0.9em; margin-left: 4px; }
.empty { color: var(--muted); font-style: italic; }
.table-wrap { overflow-x: auto; }
table { width: 100%; border-collapse: collapse; background: var(--card); border: 1px solid var(--line); border-radius: 8px; }
th, td { text-align: left; padding: 6px 10px; border-bottom: 1px solid var(--line); font-size: 0.92em; }
th { color: var(--muted); font-weight: 600; }
tr:last-child td { border-bottom: 0; }
"""

THEME_INIT = """
(function () {
  try {
    var t = localStorage.getItem('aide-dashboard-theme');
    if (t === 'light' || t === 'dark') document.documentElement.setAttribute('data-theme', t);
  } catch (e) { /* no storage: the system setting applies */ }
})();
"""

SCRIPT = """
(function () {
  var root = document.documentElement;
  var themeBtn = document.getElementById('theme');
  function effective() {
    var set = root.getAttribute('data-theme');
    if (set === 'light' || set === 'dark') return set;
    return window.matchMedia('(prefers-color-scheme: dark)').matches ? 'dark' : 'light';
  }
  function paint() { themeBtn.textContent = effective() === 'dark' ? 'Light' : 'Dark'; }
  themeBtn.addEventListener('click', function () {
    var next = effective() === 'dark' ? 'light' : 'dark';
    root.setAttribute('data-theme', next);
    try { localStorage.setItem('aide-dashboard-theme', next); } catch (e) { /* not kept */ }
    paint();
  });
  paint();
  function fallbackCopy(text) {
    var ta = document.createElement('textarea');
    ta.value = text;
    document.body.appendChild(ta);
    ta.select();
    var ok = false;
    try { ok = document.execCommand('copy'); } catch (e) { ok = false; }
    document.body.removeChild(ta);
    return ok;
  }
  document.querySelectorAll('button[data-cmd]').forEach(function (btn) {
    btn.addEventListener('click', function () {
      var text = btn.getAttribute('data-cmd');
      var hint = btn.parentNode.querySelector('.hint');
      function done(ok) {
        if (hint) hint.textContent = ok ? 'Copied. Run it in a terminal.' : 'Copy failed: select the command from the page source.';
      }
      if (navigator.clipboard && navigator.clipboard.writeText) {
        navigator.clipboard.writeText(text).then(function () { done(true); }, function () { done(fallbackCopy(text)); });
      } else {
        done(fallbackCopy(text));
      }
    });
  });
})();
"""


def esc(v):
    return html.escape(str(v), quote=True)


def step_html(s):
    cls = s['state'] if s['state'] in ('ok', 'waiting', 'rejected') else 'open'
    note = '<span class="note">— %s</span>' % esc(s['note']) if s['note'] else ''
    return ('<li><span class="badge s-%s">%s</span>%s %s%s</li>'
            % (cls, esc(s['state']), esc(s['path']), esc(s['title']), note))


def task_html(t, ack_button):
    btn = ''
    if ack_button:
        btn = ('<span><button type="button" data-cmd="%s">Acknowledge</button><span class="hint"></span></span>'
               % esc(ACK_CMD % t['id']))
    return ('<div class="card"><div class="card-head"><span class="task-id">%s</span>'
            '<span class="muted">%s</span>%s</div><ol class="steps">%s</ol></div>'
            % (esc(t['id']), esc(t['agent']), btn, ''.join(step_html(s) for s in t['steps'])))


def section(tasks, empty, ack_button):
    if not tasks:
        return '<p class="empty">%s</p>' % esc(empty)
    return ''.join(task_html(t, ack_button) for t in tasks)


def usage_html(rows):
    if not rows:
        return '<tr><td colspan="7" class="empty">No usage estimates yet.</td></tr>'
    out = []
    for r in rows:
        mean = '—' if r['mean_pct'] is None else '%.2f' % r['mean_pct']
        cells = [r['type'], r['size'], r['model'], r['n'], mean, 'yes' if r['low_conf'] else 'no', r['updated_at']]
        out.append('<tr>%s</tr>' % ''.join('<td>%s</td>' % esc(c) for c in cells))
    return ''.join(out)


def page(st):
    open_tasks = [t for t in st['tasks'] if not t['acked_at'] and not t['all_ok']]
    done_tasks = [t for t in st['tasks'] if not t['acked_at'] and t['all_ok']]
    return ''.join([
        '<!doctype html>\n<html lang="en">\n<head>\n<meta charset="utf-8">\n',
        '<meta name="viewport" content="width=device-width, initial-scale=1">\n',
        '<meta http-equiv="refresh" content="%d">\n' % REFRESH_SECONDS,
        '<title>AIDE staff dashboard</title>\n<style>', CSS, '</style>\n',
        '<script>', THEME_INIT, '</script>\n</head>\n<body>\n',
        '<header><div><h1>AIDE staff dashboard</h1>',
        '<div class="muted">Generated %s (UTC). Reloads every %d seconds.</div></div>' % (esc(st['generated_at']), REFRESH_SECONDS),
        '<button class="secondary" id="theme" type="button">Dark</button></header>\n',
        '<h2>Open tasks</h2>\n', section(open_tasks, 'No open tasks.', False), '\n',
        '<h2>Completed, not acknowledged</h2>\n',
        section(done_tasks, 'Nothing waiting for acknowledgement.', True), '\n',
        '<h2>Usage estimates</h2>\n<div class="table-wrap"><table><thead><tr>',
        '<th>Type</th><th>Size</th><th>Model</th><th>Runs</th><th>Mean cost (%)</th>',
        '<th>Low confidence</th><th>Updated</th></tr></thead><tbody>', usage_html(st['usage']),
        '</tbody></table></div>\n',
        '<script>', SCRIPT, '</script>\n</body>\n</html>\n',
    ])


def write_atomic(folder, text):
    os.makedirs(folder, exist_ok=True)
    fd, tmp = tempfile.mkstemp(prefix='.dashboard-', suffix='.tmp', dir=folder)
    try:
        with os.fdopen(fd, 'w', encoding='utf-8') as f:
            f.write(text)
        os.replace(tmp, os.path.join(folder, 'dashboard.html'))
    except BaseException:
        if os.path.exists(tmp):
            os.remove(tmp)
        raise
    return os.path.join(folder, 'dashboard.html')


def main(argv):
    if len(argv) != 1:
        sys.stderr.write('usage: make-dashboard.py FOLDER\n')
        return 2
    try:
        st = staffdb.read(staffdb.state)
        out = write_atomic(argv[0], page(st))
    except (sqlite3.Error, OSError) as e:
        sys.stderr.write('dashboard: %s\n' % e)
        return 1
    print(out)
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
