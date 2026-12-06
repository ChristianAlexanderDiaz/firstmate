#!/usr/bin/env bash
# fm-board-open.sh - open each worker's review board for the captain, once.
#
# Usage:
#   fm-board-open.sh scan
#   fm-board-open.sh run <key> <url>     (internal: one detached opener attempt)
#
# scan finds every open `needs-decision [key=board-review]` decision in this
# home's task status logs (the shared fold, bin/fm-classify-lib.sh), takes the
# first http(s) word of its note as the board address, and hands each board to
# the optional opener command exactly once while that decision stays open.
# It is silent unless a board title is refused; the watcher calls it on every
# poll (bin/fm-watch.sh) and wakes firstmate on any output line.
#
# Opener: config/board-opener holds one absolute path to an executable command.
# The command runs detached as `<command> <url>` with FM_BOARD_TASK and
# FM_BOARD_TITLE in its environment, under a 60s limit.
# Exit 0 means opened or queued, 75 means try again later, and anything else
# is logged and retried with backoff (1, 5, 15 minutes, then given up).
# An absent file, an empty or relative line, or a path that is not executable
# on this machine means there is no opener, and scan does nothing at all.
# docs/configuration.md "Board opener" owns the contract; closing the tab when
# the board's session ends belongs to whatever the opener drives.
#
# Title gate: the board address must name a Lavish session ("session/<hex>")
# found in the Lavish session store (LAVISH_AXI_STATE_DIR, default
# ~/.lavish-axi), and that session's page title must pass
# `fm-plan-board.sh title`, which owns the "TICKET-ID: what it is" rule.
# A failing title is not opened; scan prints one line per refused title,
#   board-title-refused <task> <url> <title>
# and re-checks the page every 30 seconds so a retitled board opens without a
# new decision line. A board whose session or page cannot be read yet is
# re-checked every minute for up to 30 minutes, then given up and logged.
#
# Records live under state/board-open/: ledger (one row per board key while its
# decision is open, dropped when it closes so a later round opens again),
# <key>.result (a finished opener attempt), stamp (last scan), next-due, and
# log. A scan only reads status logs when one changed since the last scan or a
# retry is due, so an idle poll costs a few file tests.
# FM_BOARD_OPEN_NOW (epoch seconds) replaces the clock, for tests.
set -u
export LC_ALL=C

SCRIPT_DIR="$(d=${BASH_SOURCE[0]%/*}; [ "$d" != "${BASH_SOURCE[0]}" ] || d=.; cd "${d:-/}" && pwd)"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
DIR="$STATE/board-open"

usage() {
  sed -n '2,/^set -u/p' "$0" | sed '$d;s/^# \{0,1\}//'
}

# The opener command named by config/board-opener, or nothing.
board_opener() {
  local file="$CONFIG/board-opener" command=''
  [ -f "$file" ] && [ ! -L "$file" ] || return 1
  IFS= read -r command < "$file" || [ -n "$command" ] || return 1
  case "$command" in /*) ;; *) return 1 ;; esac
  case "$command" in *[[:space:]]*) return 1 ;; esac
  [ -f "$command" ] && [ -x "$command" ] || return 1
  printf '%s\n' "$command"
}

scan_due() {
  local now due=''
  [ -f "$DIR/stamp" ] || return 0
  [ -z "$(find "$STATE" -maxdepth 1 -name '*.status' -newer "$DIR/stamp" -print 2>/dev/null | head -n 1)" ] || return 0
  [ -z "$(find "$DIR" -maxdepth 1 -name '*.result' -print 2>/dev/null | head -n 1)" ] || return 0
  [ -r "$DIR/next-due" ] || return 1
  IFS= read -r due < "$DIR/next-due" || [ -n "$due" ] || return 1
  case "$due" in '') return 1 ;; *[!0-9]*) return 0 ;; esac
  now=${FM_BOARD_OPEN_NOW:-$(date +%s)}
  [ "$now" -ge "$due" ]
}

cmd_scan() {
  local opener stamp_new rows rc=0
  opener=$(board_opener) || return 0
  mkdir -p "$DIR" 2>/dev/null && [ -d "$DIR" ] && [ ! -L "$DIR" ] || {
    printf 'fm-board-open: cannot use %s\n' "$DIR" >&2
    return 1
  }
  scan_due || return 0
  # One scan at a time; a busy lock means another scan is doing this work.
  mkdir "$DIR/.lock" 2>/dev/null || {
    if [ -n "$(find "$DIR/.lock" -maxdepth 0 -mmin +5 2>/dev/null)" ]; then
      rmdir "$DIR/.lock" 2>/dev/null || true
    fi
    return 0
  }
  # Stamp before reading, so an append that lands during this scan is newer
  # than the stamp and triggers the next one.
  stamp_new="$DIR/.stamp.$$"
  : > "$stamp_new" || { rmdir "$DIR/.lock" 2>/dev/null; return 1; }
  # shellcheck source=bin/fm-classify-lib.sh
  . "$SCRIPT_DIR/fm-classify-lib.sh"
  rows=$(scan_open_decisions_incremental "$STATE" | status_board_review_url 1) || rc=1
  if [ "$rc" = 0 ]; then
    export FM_STATE_OVERRIDE="$STATE"
    python3 -I - "$DIR" "$SCRIPT_DIR" "$opener" "$rows" <<'PY' || rc=1
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import time

directory, script_dir, opener, board_rows = Path(sys.argv[1]), Path(sys.argv[2]), sys.argv[3], sys.argv[4]
ledger_path = directory / 'ledger'
now = int(os.environ.get('FM_BOARD_OPEN_NOW') or time.time())
OPENER_LIMIT = 60
RETRY = (60, 300, 900)
UNREADABLE_RETRY, UNREADABLE_LIMIT = 60, 30
REFUSED_RECHECK = 30
FIELDS = ('key', 'task', 'url', 'state', 'attempts', 'due', 'title')


def log(message):
    with (directory / 'log').open('a') as stream:
        stream.write('%d %s\n' % (now, message))


def board_key(url):
    match = re.search(r'session/([0-9a-f]{8,64})', url)
    if match:
        return match.group(1), match.group(1)
    return 'u' + hashlib.sha256(url.encode()).hexdigest()[:16], None


def read_ledger():
    rows = {}
    try:
        text = ledger_path.read_text()
    except FileNotFoundError:
        return rows
    for line in text.splitlines():
        values = line.split('\t')
        if len(values) == len(FIELDS):
            row = dict(zip(FIELDS, values))
            rows[row['key']] = row
    return rows


def write_ledger(rows):
    temporary = directory / ('.ledger.%d' % os.getpid())
    with temporary.open('w') as stream:
        for row in rows.values():
            stream.write('\t'.join(str(row[name]).replace('\t', ' ').replace('\n', ' ') for name in FIELDS) + '\n')
    os.replace(temporary, ledger_path)


def page_title(session):
    """(state, title): ok, refused, or unreadable."""
    if session is None:
        return 'unreadable', ''
    store = Path(os.environ.get('LAVISH_AXI_STATE_DIR', str(Path.home() / '.lavish-axi'))) / 'state.json'
    try:
        sessions = json.loads(store.read_text()).get('sessions') or {}
        entry = sessions.get(session) or next((value for value in sessions.values()
                                               if isinstance(value, dict) and value.get('key') == session), None)
        artifact = entry['file']
    except (OSError, ValueError, AttributeError, TypeError, KeyError):
        return 'unreadable', ''
    if not isinstance(artifact, str) or not os.path.isfile(artifact):
        return 'unreadable', ''
    result = subprocess.run([str(script_dir / 'fm-plan-board.sh'), 'title', artifact],
                            capture_output=True, text=True, timeout=30, check=False)
    title = ' '.join(result.stdout.split())
    if result.returncode == 0:
        return 'ok', title
    if result.returncode == 3:
        return 'refused', title
    return 'unreadable', ''


def launch(row):
    with (directory / 'log').open('a') as stream:
        subprocess.Popen([str(script_dir / 'fm-board-open.sh'), 'run', row['key'], row['url']],
                         stdin=subprocess.DEVNULL, stdout=stream, stderr=stream, start_new_session=True,
                         env=dict(os.environ, FM_BOARD_TASK=row['task'], FM_BOARD_TITLE=row['title'],
                                  FM_BOARD_OPENER=opener))
    row.update(state='opening', due=now + OPENER_LIMIT + 30)


def gate(row, session):
    """Check the page title and open, refuse, or wait."""
    verdict, title = page_title(session)
    if verdict == 'ok':
        row['title'] = title
        launch(row)
    elif verdict == 'refused':
        if row['state'] != 'refused' or row['title'] != title:
            print('board-title-refused %s %s %s' % (row['task'], row['url'], title or '(no title)'))
            log('refused %s %s title=%s' % (row['task'], row['url'], title))
        row.update(state='refused', title=title, due=now + REFUSED_RECHECK)
    else:
        attempts = int(row['attempts']) + 1
        if attempts >= UNREADABLE_LIMIT:
            log('gave up %s %s: board session or page unreadable' % (row['task'], row['url']))
            row.update(state='given-up', attempts=attempts, due=0)
        else:
            row.update(state='unreadable', attempts=attempts, due=now + UNREADABLE_RETRY)


def finish(row, result):
    try:
        code = int(result.read_text().split()[0])
    except (OSError, ValueError, IndexError):
        code = 1
    result.unlink(missing_ok=True)
    if code == 0:
        row.update(state='opened', due=0)
        return
    if code == 75:
        row.update(state='retry', due=now + RETRY[0])
        return
    attempts = int(row['attempts']) + 1
    log('opener exited %d for %s %s' % (code, row['task'], row['url']))
    if attempts > len(RETRY):
        log('gave up opening %s %s' % (row['task'], row['url']))
        row.update(state='given-up', attempts=attempts, due=0)
    else:
        row.update(state='retry', attempts=attempts, due=now + RETRY[attempts - 1])


ledger = read_ledger()
open_boards = {}
for line in board_rows.splitlines():
    task, _, url = line.partition('\t')
    if task and url:
        key, session = board_key(url)
        open_boards.setdefault(key, (task, url, session))

# A closed decision drops its row, so a later round that raises the same board opens it again.
for key in list(ledger):
    if key not in open_boards:
        del ledger[key]
        (directory / (key + '.result')).unlink(missing_ok=True)

for key, (task, url, session) in open_boards.items():
    row = ledger.get(key)
    if row is None or row['url'] != url or row['task'] != task:
        row = dict(key=key, task=task, url=url, state='new', attempts=0, due=0, title='')
        ledger[key] = row
        (directory / (key + '.result')).unlink(missing_ok=True)
    result = directory / (key + '.result')
    if row['state'] == 'opening':
        if result.exists():
            finish(row, result)
            continue
        if int(row['due']) > now:
            continue
        log('opener did not finish for %s %s' % (task, url))
    elif row['state'] in ('opened', 'given-up') or int(row['due']) > now:
        continue
    gate(row, session)

# A result is only read while its board is opening; any other one would keep every poll scanning.
for stray in directory.glob('*.result'):
    row = ledger.get(stray.name[:-len('.result')])
    if row is None or row['state'] != 'opening':
        stray.unlink(missing_ok=True)

write_ledger(ledger)
dues = [int(row['due']) for row in ledger.values() if int(row['due']) > 0]
(directory / 'next-due').write_text('%d\n' % min(dues) if dues else '\n')
PY
  fi
  if [ "$rc" = 0 ]; then
    mv -f "$stamp_new" "$DIR/stamp" 2>/dev/null || rc=1
  else
    rm -f "$stamp_new" 2>/dev/null || true
  fi
  rmdir "$DIR/.lock" 2>/dev/null || true
  return "$rc"
}

cmd_run() {
  local key=${1-} url=${2-} rc=0 tmp
  case "$key" in ''|*[!A-Za-z0-9]*) printf 'fm-board-open: invalid key\n' >&2; return 2 ;; esac
  [ -n "$url" ] && [ -n "${FM_BOARD_OPENER:-}" ] || { printf 'fm-board-open: run needs a url and FM_BOARD_OPENER\n' >&2; return 2; }
  # shellcheck source=bin/fm-timeout-lib.sh
  . "$SCRIPT_DIR/fm-timeout-lib.sh"
  fm_run_timed 60 "$FM_BOARD_OPENER" "$url" </dev/null || rc=$?
  tmp="$DIR/.result.$$"
  printf '%s %s\n' "$rc" "$(date +%s)" > "$tmp" && mv -f "$tmp" "$DIR/$key.result"
}

case "${1:-}" in
  scan) cmd_scan ;;
  run) shift; cmd_run "$@" ;;
  -h|--help) usage ;;
  *) usage >&2; exit 2 ;;
esac
