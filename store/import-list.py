"""Import the to-do list order into the staff store (list_item). Usage: import-list.py LISTFILE

Reads LISTFILE only, never writes it. Every checkbox line with an id is one item, in file order;
the id is the number on the line (5, 5.2, A1, T3). Section is the '## ' heading above it.
Idempotent: a second run on an unchanged file changes no row. Rows for ids no longer in the file are removed.
Uses the store's own functions (staffdb.run, staffdb.list_import). Run it with python3 -I.
Exit: 0 ok, 1 refused or store failure, 2 usage error.
"""
import os, re, signal, sqlite3, sys

# -I drops the script folder from the path, so the store module is found by hand.
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import staffdb

# The same line shape as todo.py's LINE: indent, checkbox, id, focus mark, text.
LINE = re.compile(r'^( *)- (\[[ x]\] )?(?:([AT]?\d+[a-z]?(?:\.\d+[a-z]?)*) )?(▶ )?(.*)$')


def parse(text):
    items, section = [], ''
    for raw in text.split('\n'):
        line = raw.rstrip('\r')
        if line.startswith('## '):
            section = line[3:].strip()
            continue
        m = LINE.match(line)
        if not m or not m[2] or not m[3]:
            continue
        items.append((m[3], ' '.join(m[5].split()), section, m[2] == '[x] '))
    return items


def main(argv):
    signal.signal(signal.SIGPIPE, signal.SIG_DFL)
    if len(argv) != 1:
        sys.stderr.write('usage: import-list.py LISTFILE\n')
        return 2
    try:
        with open(argv[0], 'rb') as f:
            text = f.read().decode('utf-8')
    except (OSError, UnicodeDecodeError) as e:
        sys.stderr.write('import-list: cannot read %s: %s\n' % (argv[0], e))
        return 1
    items = parse(text)
    if not items:
        sys.stderr.write('import-list: no list items in %s\n' % argv[0])
        return 1
    try:
        out = staffdb.run(staffdb.list_import, items)
    except staffdb.Refuse as e:
        sys.stderr.write('import-list: refused: %s\n' % e)
        return 1
    except (sqlite3.Error, OSError) as e:
        sys.stderr.write('import-list: store error: %s\n' % e)
        return 1
    for line in out:
        print(line)
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
