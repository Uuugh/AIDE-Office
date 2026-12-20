"""The staff task store: one SQLite file, AIDE_STATE_DIR/staff.db (default ~/.local/state/aide).

Only todo.sh and workflow.sh write it, through this file. Run it with python3 -I.
Each write is one transaction (BEGIN IMMEDIATE, so two writers wait for each other).
The history table is append only: triggers refuse UPDATE and DELETE.
Step kinds: 'todo' (todo.sh: open, waiting, ok, rejected) and 'build' (workflow.sh: done).
Exit: 0 ok, 1 refused or runtime failure, 2 usage error.
"""
import datetime, hashlib, math, os, re, signal, sqlite3, statistics, sys

SCHEMA = """
CREATE TABLE IF NOT EXISTS task (
  id TEXT PRIMARY KEY,
  title TEXT NOT NULL DEFAULT '',
  agent TEXT NOT NULL,
  created TEXT NOT NULL,
  state TEXT NOT NULL DEFAULT 'open' CHECK (state IN ('open', 'filed')),
  flow TEXT NOT NULL DEFAULT '',
  source TEXT NOT NULL DEFAULT '',
  sha TEXT NOT NULL DEFAULT ''
);
CREATE TABLE IF NOT EXISTS step (
  task_id TEXT NOT NULL REFERENCES task(id),
  kind TEXT NOT NULL CHECK (kind IN ('todo', 'build')),
  path TEXT NOT NULL,
  pos INTEGER NOT NULL,
  title TEXT NOT NULL DEFAULT '',
  state TEXT NOT NULL DEFAULT 'open',
  note TEXT NOT NULL DEFAULT '',
  evidence TEXT NOT NULL DEFAULT '',
  gate INTEGER NOT NULL DEFAULT 0,
  approved_by TEXT NOT NULL DEFAULT '',
  updated TEXT NOT NULL DEFAULT '',
  PRIMARY KEY (task_id, kind, path)
);
CREATE TABLE IF NOT EXISTS history (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  task_id TEXT NOT NULL REFERENCES task(id),
  ts TEXT NOT NULL,
  actor TEXT NOT NULL,
  event TEXT NOT NULL,
  text TEXT NOT NULL DEFAULT ''
);
CREATE TRIGGER IF NOT EXISTS history_no_update BEFORE UPDATE ON history
BEGIN SELECT RAISE(ABORT, 'history is append only'); END;
CREATE TRIGGER IF NOT EXISTS history_no_delete BEFORE DELETE ON history
BEGIN SELECT RAISE(ABORT, 'history is append only'); END;
CREATE TABLE IF NOT EXISTS usage_reading (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  at TEXT NOT NULL,
  provider TEXT NOT NULL,
  window TEXT NOT NULL,
  pct_left REAL NOT NULL,
  resets_at TEXT NOT NULL DEFAULT '',
  source TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS usage_run (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  task_id TEXT NOT NULL,
  model TEXT NOT NULL,
  task_type TEXT NOT NULL,
  size TEXT NOT NULL,
  started_at TEXT NOT NULL,
  ended_at TEXT,
  before_id INTEGER NOT NULL REFERENCES usage_reading(id),
  after_id INTEGER REFERENCES usage_reading(id),
  cost_pct REAL
);
CREATE TABLE IF NOT EXISTS list_item (
  id TEXT PRIMARY KEY,
  pos INTEGER NOT NULL,
  text TEXT NOT NULL DEFAULT '',
  section TEXT NOT NULL DEFAULT '',
  done INTEGER NOT NULL DEFAULT 0,
  updated TEXT NOT NULL DEFAULT ''
);
CREATE TABLE IF NOT EXISTS usage_estimate (
  type TEXT NOT NULL,
  size TEXT NOT NULL,
  model TEXT NOT NULL,
  n INTEGER NOT NULL,
  mean_pct REAL,
  low_conf INTEGER NOT NULL,
  updated_at TEXT NOT NULL,
  PRIMARY KEY (type, size, model)
);
"""

STEP_ID = re.compile(r'^([0-9]+(?:\.[0-9]+)+[.)]?|[0-9]+[.)]) +')
USAGE = """usage: staffdb.py COMMAND ARGS (todo.sh and workflow.sh call it; see their --help)
  assign TASK AGENT TARGET | agent TASK | load TASK FILE | report TASK STEP NOTE EVIDENCE
  decide TASK STEP ok|rejected WHY | status [TASK] | stale | file TASK | dump TASK | under N
  wf-new TOPIC | wf-has TOPIC | wf-rows TOPIC | wf-add TOPIC STEP yes|no EVIDENCE | wf-topics
  reading-add PROVIDER WINDOW PCT_LEFT RESETS_AT SOURCE | run-start TASK MODEL TYPE SIZE BEFORE_READING_ID
  run-end RUN_ID AFTER_READING_ID | estimate TYPE SIZE MODEL | ack TASK
  backup DIR"""


class Refuse(Exception):
    pass


def now():
    return datetime.datetime.now(datetime.timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')


def db_path():
    base = os.environ.get('AIDE_STATE_DIR') or os.path.join(os.environ.get('HOME', ''), '.local', 'state', 'aide')
    return os.path.join(base, 'staff.db')


def migrate(c):
    """Add the columns that newer versions need to an existing store. Checks first, locks only to change."""
    def missing(conn):
        return 'acked_at' not in [r['name'] for r in conn.execute('PRAGMA table_info(task)')]
    if not missing(c):
        return
    c.execute('BEGIN IMMEDIATE')
    try:
        if missing(c):
            c.execute('ALTER TABLE task ADD COLUMN acked_at TEXT')
        c.execute('COMMIT')
    except BaseException:
        c.execute('ROLLBACK')
        raise


def connect(path=None):
    path = path or db_path()
    os.makedirs(os.path.dirname(path), exist_ok=True)
    c = sqlite3.connect(path, timeout=30, isolation_level=None)
    c.row_factory = sqlite3.Row
    c.execute('PRAGMA busy_timeout = 30000')
    c.execute('PRAGMA foreign_keys = ON')
    c.execute('PRAGMA journal_mode = WAL')
    c.executescript(SCHEMA)
    migrate(c)
    return c


def run(fn, *args):
    """Call fn(conn, *args) in one write transaction; a Refuse rolls it back."""
    c = connect()
    try:
        c.execute('BEGIN IMMEDIATE')
        try:
            out = fn(c, *args)
            c.execute('COMMIT')
            return out
        except BaseException:
            c.execute('ROLLBACK')
            raise
    finally:
        c.close()


def read(fn, *args):
    c = connect()
    try:
        return fn(c, *args)
    finally:
        c.close()


def log(c, task, actor, event, text=''):
    c.execute('INSERT INTO history (task_id, ts, actor, event, text) VALUES (?, ?, ?, ?, ?)',
              (task, now(), actor, event, text))


def sha_of(path):
    with open(path, 'rb') as f:
        return hashlib.sha256(f.read()).hexdigest()


def task_row(c, task):
    return c.execute('SELECT * FROM task WHERE id = ?', (task,)).fetchone()


def need_task(c, task):
    row = task_row(c, task)
    if row is None:
        raise Refuse('no such task; run assign first')
    return row


def steps_of(c, task, kind='todo'):
    return c.execute('SELECT * FROM step WHERE task_id = ? AND kind = ? ORDER BY pos', (task, kind)).fetchall()


def need_workflow(c, task):
    need_task(c, task)
    if not steps_of(c, task):
        raise Refuse('no workflow loaded; run load first')


def step_of(c, task, step, kind='todo'):
    row = c.execute('SELECT * FROM step WHERE task_id = ? AND kind = ? AND path = ?', (task, kind, step)).fetchone()
    if row is None:
        raise Refuse('no step %s in task %s' % (step, task))
    return row


def set_step(c, task, step, **cols):
    keys = sorted(cols)
    sql = 'UPDATE step SET %s WHERE task_id = ? AND kind = ? AND path = ?' % ', '.join('%s = ?' % k for k in keys)
    c.execute(sql, [cols[k] for k in keys] + [task, 'todo', step])


def stale_row(row):
    """Missing or changed workflow file counts as stale, as in todo.sh before the store."""
    return not os.path.isfile(row['source']) or sha_of(row['source']) != row['sha']


def parse_workflow(text):
    """Steps (id, title) and gate ids of a workflow file, as the awk of todo.sh read them."""
    steps, gates, seen = [], set(), set()
    for raw in text.split('\n'):
        line = raw.rstrip('\r').replace('\t', ' ')
        line = re.sub(r'^\[[ xX]\] ', '', line)
        m = STEP_ID.match(line)
        if not m:
            continue
        sid = m.group(1).rstrip(' ')
        if sid[-1:] in ('.', ')'):
            sid = sid[:-1]
        if sid in seen:
            raise Refuse('step id twice: %s' % sid)
        seen.add(sid)
        title = line[m.end():].rstrip(' ')
        g = re.search(r' +\[gate\]$', title)
        if g:
            title = title[:g.start()]
            gates.add(sid)
        steps.append((sid, title))
    return steps, gates


# ---- todo.sh: tasks with a workflow to report and gate ----

def assign(c, task, agent, target):
    row = task_row(c, task)
    if row is None:
        c.execute('INSERT INTO task (id, title, agent, created) VALUES (?, ?, ?, ?)', (task, target, agent, now()))
        log(c, task, 'todo', 'assign', agent)
        return []
    if row['agent'] != agent:
        raise Refuse('task %s belongs to %s' % (task, row['agent']))
    if row['state'] == 'filed':
        raise Refuse('task %s is filed' % task)
    if not row['title'] and target:
        c.execute('UPDATE task SET title = ? WHERE id = ?', (target, task))
    return []


def load(c, task, src):
    need_task(c, task)
    with open(src, 'rb') as f:
        data = f.read()
    steps, gates = parse_workflow(data.decode('utf-8', 'replace'))
    if not steps:
        raise Refuse('no step lines in %s (see --help)' % src)
    old = {s['path']: s for s in steps_of(c, task)}
    c.execute("DELETE FROM step WHERE task_id = ? AND kind = 'todo'", (task,))
    for pos, (sid, title) in enumerate(steps, 1):
        keep = old.get(sid) if sid in old and old[sid]['title'] == title else None
        c.execute('INSERT INTO step (task_id, kind, path, pos, title, state, note, evidence, gate, updated) '
                  'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
                  (task, 'todo', sid, pos, title,
                   keep['state'] if keep else 'open', keep['note'] if keep else '',
                   keep['evidence'] if keep else '', 1 if sid in gates else 0,
                   keep['updated'] if keep else ''))
    c.execute('UPDATE task SET source = ?, sha = ? WHERE id = ?', (src, sha_of(src), task))
    log(c, task, 'todo', 'load', src)
    return ['%s %s' % (sid, title) for sid, title in steps]


def report(c, task, step, note, evidence):
    need_workflow(c, task)
    step_of(c, task, step)
    nxt = next((s for s in steps_of(c, task) if s['state'] != 'ok'), None)
    if nxt is None:
        raise Refuse('all steps of task %s are approved' % task)
    if step != nxt['path']:
        if nxt['state'] == 'waiting':
            raise Refuse("refused: next step is %s, and it needs the assistant's ok first" % nxt['path'])
        raise Refuse('refused: next step is %s' % nxt['path'])
    cur = step_of(c, task, step)
    if cur['state'] == 'waiting':
        raise Refuse("refused: step %s already waits for the assistant's ok" % step)
    state = 'waiting' if cur['gate'] else 'ok'
    set_step(c, task, step, state=state, evidence=evidence, note=note, updated=now())
    log(c, task, 'todo', 'report', '%s: %s' % (step, note))
    out = ['reported %s %s: stop and wait for ok' % (task, step) if state == 'waiting'
           else 'done %s %s: continue' % (task, step)]
    return out + stale_warning(c, task)


def decide(c, task, step, verdict, why):
    need_workflow(c, task)
    cur = step_of(c, task, step)
    if cur['state'] != 'waiting':
        raise Refuse('refused: step %s is not waiting (%s)' % (step, cur['state']))
    if verdict == 'ok':
        set_step(c, task, step, state='ok', evidence='', note=cur['note'], updated=now())
    else:
        set_step(c, task, step, state='rejected', evidence=why, note='', updated=now())
    log(c, task, 'todo', verdict, '%s %s' % (step, why))
    return ['%s %s %s' % (verdict, task, step)] + stale_warning(c, task)


def stale_warning(c, task):
    row = task_row(c, task)
    if row is not None and stale_row(row):
        sys.stderr.write('todo: STALE: the workflow file changed since load: %s\n' % row['source'])
    return []


def file_task(c, task):
    need_task(c, task)
    c.execute("UPDATE task SET state = 'filed' WHERE id = ?", (task,))
    log(c, task, 'todo', 'filed')
    return []


def status(c, task=None):
    rows = [need_task(c, task)] if task else c.execute("SELECT * FROM task WHERE state = 'open' ORDER BY id").fetchall()
    out = []
    for t in rows:
        steps = steps_of(c, t['id'])
        if not steps:
            out.append('%s %s: no workflow loaded' % (t['id'], t['agent']))
            continue
        out.append('%s %s%s' % (t['id'], t['agent'], ' STALE' if stale_row(t) else ''))
        for s in steps:
            st = s['state']
            if st == 'waiting':
                tail = ' (waiting for ok: %s)' % s['evidence']
            elif st == 'rejected':
                tail = ' (rejected: %s)' % s['evidence']
            elif st == 'ok' and s['note']:
                tail = ' - ' + s['note']
            else:
                tail = ''
            out.append('  [%s] %s %s%s' % ('x' if st == 'ok' else ' ', s['path'], s['title'], tail))
    return out


def dump(c, task):
    row = need_task(c, task)
    out = ['agent: %s' % row['agent'], 'source: %s' % row['source']]
    for s in steps_of(c, task):
        out.append('    [%s] %s %s%s' % ('x' if s['state'] == 'ok' else ' ', s['path'], s['title'],
                                         ' - ' + s['note'] if s['note'] else ''))
    return out


def under(c, n):
    return [r['id'] for r in c.execute("SELECT id FROM task WHERE state = 'open' ORDER BY id")
            if r['id'] == n or r['id'].startswith(n + '.')]


# ---- workflow.sh: the gated build steps of a topic ----

def wf_new(c, topic):
    row = task_row(c, topic)
    if row is not None and row['flow'] == 'build':
        raise Refuse('workflow exists: %s' % topic)
    if row is None:
        c.execute("INSERT INTO task (id, agent, created, flow) VALUES (?, 'aide-manager', ?, 'build')", (topic, now()))
    else:
        c.execute("UPDATE task SET flow = 'build' WHERE id = ?", (topic,))
    log(c, topic, 'workflow', 'new')
    return []


def wf_add(c, topic, step, approved, evidence):
    row = task_row(c, topic)
    if row is None or row['flow'] != 'build':
        raise Refuse('no workflow for %s' % topic)
    if c.execute("SELECT 1 FROM step WHERE task_id = ? AND kind = 'build' AND path = ?", (topic, step)).fetchone():
        raise Refuse('step %s is already done' % step)
    pos = c.execute("SELECT COALESCE(MAX(pos), 0) + 1 FROM step WHERE task_id = ? AND kind = 'build'",
                    (topic,)).fetchone()[0]
    c.execute("INSERT INTO step (task_id, kind, path, pos, state, evidence, approved_by, updated) "
              "VALUES (?, 'build', ?, ?, 'ok', ?, ?, ?)", (topic, step, pos, evidence, approved, now()))
    log(c, topic, 'workflow', 'done', step + (' approved' if approved == 'yes' else ''))
    return []


def wf_rows(c, topic):
    return ['%s\t%s\t%s\t%s' % (s['path'], s['updated'], s['approved_by'], s['evidence'])
            for s in steps_of(c, topic, 'build')]


def wf_topics(c):
    return [r['id'] for r in c.execute("SELECT id FROM task WHERE flow = 'build' ORDER BY id")]


# ---- usage: quota readings, the cost of a run between two readings, and the estimate per type ----

def parse_id(text, name):
    try:
        v = int(text)
    except ValueError:
        raise Refuse('%s must be a whole number: %r' % (name, text))
    if v <= 0:
        raise Refuse('%s must be above 0: %s' % (name, text))
    return v


def parse_pct(text):
    try:
        v = float(text)
    except ValueError:
        raise Refuse('PCT_LEFT must be a number: %r' % text)
    if not math.isfinite(v) or v < 0 or v > 100:
        raise Refuse('PCT_LEFT must be from 0 to 100: %s' % text)
    return v


def reading_row(c, rid):
    row = c.execute('SELECT * FROM usage_reading WHERE id = ?', (rid,)).fetchone()
    if row is None:
        raise Refuse('no usage reading %s' % rid)
    return row


def reading_add(c, provider, window, pct, resets_at, source):
    if not provider or not window or not source:
        raise Refuse('PROVIDER, WINDOW and SOURCE must not be empty')
    cur = c.execute('INSERT INTO usage_reading (at, provider, window, pct_left, resets_at, source) '
                    'VALUES (?, ?, ?, ?, ?, ?)', (now(), provider, window, parse_pct(pct), resets_at, source))
    return [str(cur.lastrowid)]


def run_start(c, task, model, rtype, size, before):
    if not task or not model or not rtype or not size:
        raise Refuse('TASK, MODEL, TYPE and SIZE must not be empty')
    rid = parse_id(before, 'BEFORE_READING_ID')
    reading_row(c, rid)
    cur = c.execute('INSERT INTO usage_run (task_id, model, task_type, size, started_at, before_id) '
                    'VALUES (?, ?, ?, ?, ?, ?)', (task, model, rtype, size, now(), rid))
    return [str(cur.lastrowid)]


def run_end(c, run_id, after):
    rid = parse_id(run_id, 'RUN_ID')
    run_r = c.execute('SELECT * FROM usage_run WHERE id = ?', (rid,)).fetchone()
    if run_r is None:
        raise Refuse('no usage run %s' % rid)
    if run_r['ended_at'] is not None:
        raise Refuse('usage run %s already ended' % rid)
    aid = parse_id(after, 'AFTER_READING_ID')
    if aid <= run_r['before_id']:
        raise Refuse('after reading %s is not after the before reading %s' % (aid, run_r['before_id']))
    before = reading_row(c, run_r['before_id'])
    later = reading_row(c, aid)
    if (later['provider'], later['window']) != (before['provider'], before['window']):
        raise Refuse('after reading is for %s %s, not %s %s' % (later['provider'], later['window'],
                                                             before['provider'], before['window']))
    # A reset (the reading went up) leaves the cost unknown: NULL, not a negative number.
    cost = None if later['pct_left'] > before['pct_left'] else before['pct_left'] - later['pct_left']
    c.execute('UPDATE usage_run SET ended_at = ?, after_id = ?, cost_pct = ? WHERE id = ?',
              (now(), aid, cost, rid))
    cost_txt = 'NULL (reset)' if cost is None else '%.2f' % cost
    return ['run %s cost_pct=%s' % (rid, cost_txt)] + estimate_of(c, run_r['task_type'], run_r['size'], run_r['model'])


def drop_outliers(vals):
    """Drop each value more than one standard deviation from the mean of the others. Needs 3+ values."""
    if len(vals) < 3:
        return list(vals)
    kept = []
    for i, v in enumerate(vals):
        others = vals[:i] + vals[i + 1:]
        if abs(v - statistics.mean(others)) <= statistics.pstdev(others):
            kept.append(v)
    return kept


def trend_of(vals):
    last = vals[-3:]
    if len(last) < 2:
        return 'n/a'
    way = 'up' if last[-1] > last[0] else 'down' if last[-1] < last[0] else 'flat'
    return '%s (%s)' % (' -> '.join('%.2f' % v for v in last), way)


def estimate_of(c, rtype, size, model):
    """Recompute and store the estimate for one type, size and model; return its line."""
    vals = [r['cost_pct'] for r in c.execute(
        'SELECT cost_pct FROM usage_run WHERE task_type = ? AND size = ? AND model = ? '
        'AND cost_pct IS NOT NULL ORDER BY id', (rtype, size, model))]
    kept = drop_outliers(vals)
    n = len(kept)
    mean = statistics.mean(kept) if n else None
    low = 1 if n < 3 else 0
    stamp = now()
    c.execute('INSERT OR REPLACE INTO usage_estimate (type, size, model, n, mean_pct, low_conf, updated_at) '
              'VALUES (?, ?, ?, ?, ?, ?, ?)', (rtype, size, model, n, mean, low, stamp))
    return ['estimate %s %s %s: n=%d mean_pct=%s low_conf=%s trend=%s computed=%s' % (
        rtype, size, model, n, '%.2f' % mean if mean is not None else 'none', 'yes' if low else 'no',
        trend_of(vals), stamp)]


def estimate_cmd(c, rtype, size, model):
    if not rtype or not size or not model:
        raise Refuse('TYPE, SIZE and MODEL must not be empty')
    return estimate_of(c, rtype, size, model)


# ---- dashboard: the state the page shows, and the acknowledgement of a finished task ----

def state(c):
    """Tasks with a todo workflow (with their steps and ack time) and the usage estimates."""
    tasks = []
    for t in c.execute('SELECT * FROM task ORDER BY id').fetchall():
        steps = steps_of(c, t['id'])
        if not steps:
            continue
        tasks.append({
            'id': t['id'],
            'agent': t['agent'],
            'steps': [{'path': s['path'], 'title': s['title'], 'state': s['state'], 'note': s['note']}
                      for s in steps],
            'all_ok': all(s['state'] == 'ok' for s in steps),
            'acked_at': t['acked_at'] or None,
        })
    usage = [{'type': r['type'], 'size': r['size'], 'model': r['model'], 'n': r['n'],
              'mean_pct': r['mean_pct'], 'low_conf': bool(r['low_conf']), 'updated_at': r['updated_at']}
             for r in c.execute('SELECT * FROM usage_estimate ORDER BY type, size, model')]
    return {'generated_at': now(), 'tasks': tasks, 'usage': usage}


def ack(c, task):
    """Acknowledge a finished task once. The row stays in the store; the dashboard hides it."""
    row = need_task(c, task)
    steps = steps_of(c, task)
    if not steps:
        raise Refuse('task %s has no workflow' % task)
    if not all(s['state'] == 'ok' for s in steps):
        raise Refuse('task %s is not complete: every step must be ok' % task)
    if row['acked_at']:
        raise Refuse('task %s is already acknowledged at %s' % (task, row['acked_at']))
    stamp = now()
    c.execute('UPDATE task SET acked_at = ? WHERE id = ?', (stamp, task))
    log(c, task, 'dashboard', 'ack', stamp)
    return [task]


# ---- the to-do list order, imported from the list file by import-list.py ----

def list_import(c, items):
    """Make list_item hold exactly items: (id, text, section, done), in file order.
    Rows whose values did not change keep their stamp, so a second import changes nothing."""
    wanted = {}
    for pos, (iid, text, section, done) in enumerate(items, 1):
        if iid in wanted:
            raise Refuse('list item id twice: %s' % iid)
        wanted[iid] = (pos, text, section, 1 if done else 0)
    have = {r['id']: r for r in c.execute('SELECT * FROM list_item').fetchall()}
    gone = [i for i in have if i not in wanted]
    for i in gone:
        c.execute('DELETE FROM list_item WHERE id = ?', (i,))
    stamp, changed = now(), 0
    for iid, (pos, text, section, done) in wanted.items():
        old = have.get(iid)
        if old is not None and (old['pos'], old['text'], old['section'], old['done']) == (pos, text, section, done):
            continue
        c.execute('INSERT OR REPLACE INTO list_item (id, pos, text, section, done, updated) '
                  'VALUES (?, ?, ?, ?, ?, ?)', (iid, pos, text, section, done, stamp))
        changed += 1
    return ['list: %d items, %d changed, %d removed' % (len(wanted), changed, len(gone))]


# ---- read helpers for todo.py ----

def read_tasks():
    """(task, agent, steps, states, notes) of each open task with a workflow, by id."""
    def fn(c):
        out = []
        for t in c.execute("SELECT * FROM task WHERE state = 'open' ORDER BY id").fetchall():
            steps = steps_of(c, t['id'])
            if steps:
                out.append((t['id'], t['agent'], [(s['path'], s['title']) for s in steps],
                            {s['path']: s['state'] for s in steps}, {s['path']: s['note'] for s in steps}))
        return out
    return read(fn)


def task_exists(task):
    return read(lambda c: task_row(c, task) is not None)


def step_ids(task):
    return read(lambda c: [s['path'] for s in steps_of(c, task)])


def target_of(task):
    row = read(lambda c: task_row(c, task))
    return row['title'] if row is not None else ''


def stale_ids():
    def fn(c):
        return [t['id'] for t in c.execute('SELECT * FROM task ORDER BY id').fetchall()
                if steps_of(c, t['id']) and stale_row(t)]
    return read(fn)


def backup(c, folder):
    """Copy the store with the sqlite3 backup API; keep the last 10 copies in folder."""
    os.makedirs(folder, exist_ok=True)
    name = os.path.join(folder, 'staff-%s.db' % datetime.datetime.now(datetime.timezone.utc).strftime('%Y%m%dT%H%M%S%fZ'))
    dst = sqlite3.connect(name)
    try:
        c.backup(dst)
    finally:
        dst.close()
    kept = sorted(f for f in os.listdir(folder) if re.match(r'staff-\d{8}T\d{6}\d+Z\.db$', f))
    for old in kept[:-10]:
        os.remove(os.path.join(folder, old))
    return [name]


def main(argv):
    signal.signal(signal.SIGPIPE, signal.SIG_DFL)
    if not argv:
        sys.stderr.write(USAGE + '\n')
        return 2
    cmd, a, n = argv[0], argv[1:], len(argv) - 1
    prefix = 'refused: ' if cmd.startswith('wf-') else 'usage: ' if cmd.startswith(('reading-', 'run-', 'estimate')) else 'todo: '
    try:
        if cmd == 'assign' and n == 3:
            out = run(assign, a[0], a[1], a[2])
        elif cmd == 'agent' and n == 1:
            row = read(task_row, a[0])
            if row is None:
                return 1
            out = [row['agent']]
        elif cmd == 'load' and n == 2:
            out = run(load, a[0], a[1])
        elif cmd == 'report' and n == 4:
            out = run(report, a[0], a[1], a[2], a[3])
        elif cmd == 'decide' and n == 4 and a[2] in ('ok', 'rejected'):
            out = run(decide, a[0], a[1], a[2], a[3])
        elif cmd == 'status' and n <= 1:
            out = read(status, a[0] if a else None)
        elif cmd == 'stale' and n == 0:
            out = stale_ids()
        elif cmd == 'file' and n == 1:
            out = run(file_task, a[0])
        elif cmd == 'dump' and n == 1:
            out = read(dump, a[0])
        elif cmd == 'under' and n == 1:
            out = read(under, a[0])
        elif cmd == 'wf-new' and n == 1:
            out = run(wf_new, a[0])
        elif cmd == 'wf-has' and n == 1:
            return 0 if read(lambda c: (task_row(c, a[0]) or {'flow': ''})['flow'] == 'build') else 1
        elif cmd == 'wf-rows' and n == 1:
            out = read(wf_rows, a[0])
        elif cmd == 'wf-add' and n == 4 and a[2] in ('yes', 'no'):
            out = run(wf_add, a[0], a[1], a[2], a[3])
        elif cmd == 'wf-topics' and n == 0:
            out = read(wf_topics)
        elif cmd == 'reading-add' and n == 5:
            out = run(reading_add, a[0], a[1], a[2], a[3], a[4])
        elif cmd == 'run-start' and n == 5:
            out = run(run_start, a[0], a[1], a[2], a[3], a[4])
        elif cmd == 'run-end' and n == 2:
            out = run(run_end, a[0], a[1])
        elif cmd == 'estimate' and n == 3:
            out = run(estimate_cmd, a[0], a[1], a[2])
        elif cmd == 'ack' and n == 1:
            out = run(ack, a[0])
        elif cmd == 'backup' and n == 1:
            out = read(backup, a[0])
        else:
            sys.stderr.write(USAGE + '\n')
            return 2
    except Refuse as e:
        sys.stderr.write(prefix + str(e) + '\n')
        return 1
    except (sqlite3.Error, OSError) as e:
        sys.stderr.write(prefix + 'store error: %s\n' % e)
        return 1
    for line in out:
        print(line)
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
