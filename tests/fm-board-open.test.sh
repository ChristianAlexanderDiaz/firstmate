#!/usr/bin/env bash
# tests/fm-board-open.test.sh - bin/fm-board-open.sh hands each raised review
# board to config/board-opener once, refuses a board whose page title does not
# read "TICKET-ID: what it is", retries a busy opener, and does nothing at all
# without a usable opener. Driven through the public scan command with a fake
# opener, a fake Lavish session store, and the test clock FM_BOARD_OPEN_NOW.
set -u
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=/dev/null
. "$ROOT/bin/fm-classify-lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-board-open)
SCAN="$ROOT/bin/fm-board-open.sh"
SESSION_A=aaaaaaaaaaaaaaaa
SESSION_B=bbbbbbbbbbbbbbbb
NOW=1800000000

# make_home <name>: a home with a fake opener, a Lavish store and two board pages.
make_home() {
  local home="$TMP_ROOT/$1"
  mkdir -p "$home/state" "$home/config" "$home/lavish" "$home/pages" "$home/bin"
  cat > "$home/bin/opener" <<'SH'
#!/usr/bin/env bash
printf '%s|%s|%s\n' "$1" "${FM_BOARD_TASK:-}" "${FM_BOARD_TITLE:-}" >> "${0%/bin/opener}/opened.log"
code=$(cat "${0%/bin/opener}/opener-exit" 2>/dev/null || echo 0)
exit "$code"
SH
  chmod +x "$home/bin/opener"
  printf '%s\n' "$home/bin/opener" > "$home/config/board-opener"
  page "$home" a 'TOOL-7: pick a color'
  page "$home" b 'Plan review'
  python3 - "$home" "$SESSION_A" "$SESSION_B" <<'PY'
import json, sys
home, a, b = sys.argv[1:]
sessions = {key: {'key': key, 'file': f'{home}/pages/{name}.html', 'status': 'open',
                  'url': f'http://mac:4387/session/{key}'} for key, name in ((a, 'a'), (b, 'b'))}
open(f'{home}/lavish/state.json', 'w').write(json.dumps({'sessions': sessions}))
PY
  printf '%s\n' "$home"
}

page() {  # <home> <name> <title>
  printf '<!DOCTYPE html><html><head><title>%s</title></head><body><h1>%s</h1></body></html>\n' "$3" "$3" > "$1/pages/$2.html"
}

scan() {  # <home> [extra seconds past NOW]
  FM_HOME="$1" LAVISH_AXI_STATE_DIR="$1/lavish" FM_BOARD_OPEN_NOW=$((NOW + ${2:-0})) "$SCAN" scan
}

raise() {  # <home> <task> <session>
  printf 'needs-decision [key=board-review] [at=%s]: board ready, two picks: http://mac:4387/session/%s\n' "$NOW" "$3" >> "$1/state/$2.status"
}

resolve() {  # <home> <task>
  printf 'resolved [key=board-review] [at=%s]: answered\n' "$NOW" >> "$1/state/$2.status"
}

opened_count() {  # <home>
  if [ -f "$1/opened.log" ]; then wc -l < "$1/opened.log" | tr -d ' '; else echo 0; fi
}

# wait_finished <home> <count>: the detached opener ran <count> times and wrote its result.
wait_finished() {
  local i=0
  while [ "$i" -lt 100 ]; do
    if [ "$(opened_count "$1")" -ge "$2" ] && [ -n "$(find "$1/state/board-open" -maxdepth 1 -name '*.result' -print 2>/dev/null | head -n 1)" ]; then
      return 0
    fi
    sleep 0.1
    i=$((i + 1))
  done
  fail "opener did not finish $2 time(s) in $1"
}

test_address_parser() {
  local rows
  rows=$(printf 'task-a\tboard-review\tneeds-decision\tready: http://h/session/1 and https://x\ntask-b\tother\tneeds-decision\thttp://nope\ntask-c\tboard-review\tblocked\thttp://nope\n' \
    | status_board_review_url 1)
  assert_equals $'task-a\thttp://h/session/1' "$rows" "board address parser keeps leading columns and the first address"
  rows=$(printf 'board-review\tneeds-decision\tsee https://h/session/2\n' | status_board_review_url)
  assert_equals 'https://h/session/2' "$rows" "board address parser reads plain decision rows"
  pass "one parser reads the board address of an open board-review decision"
}

test_title_rule() {
  local home out code=0
  home=$(make_home title)
  out=$("$ROOT/bin/fm-plan-board.sh" title "$home/pages/a.html") || code=$?
  expect_code 0 "$code" "ticket title accepted"
  assert_equals 'TOOL-7: pick a color' "$out" "title printed"
  code=0
  "$ROOT/bin/fm-plan-board.sh" title "$home/pages/b.html" >/dev/null 2>&1 || code=$?
  expect_code 3 "$code" "ticketless title refused"
  pass "fm-plan-board.sh title accepts TICKET-ID: titles and refuses others"
}

test_no_opener_is_inert() {
  local home value
  home=$(make_home inert)
  raise "$home" tool-7 "$SESSION_A"
  for value in '' 'relative/opener' "$home/bin/missing" "$home/pages/a.html"; do
    if [ -n "$value" ]; then printf '%s\n' "$value" > "$home/config/board-opener"; else rm -f "$home/config/board-opener"; fi
    assert_equals '' "$(scan "$home")" "no output without a usable opener ($value)"
    assert_absent "$home/state/board-open" "no records without a usable opener ($value)"
  done
  assert_equals 0 "$(opened_count "$home")" "nothing opened without a usable opener"
  pass "an absent, relative, missing or non-executable opener does nothing"
}

test_opens_once_and_again_after_a_new_round() {
  local home
  home=$(make_home once)
  raise "$home" tool-7 "$SESSION_A"
  assert_equals '' "$(scan "$home")" "a ticket-titled board opens silently"
  wait_finished "$home" 1
  assert_grep "http://mac:4387/session/$SESSION_A|tool-7|TOOL-7: pick a color" "$home/opened.log" "opener got the address, task and title"
  scan "$home" 1 >/dev/null
  scan "$home" 3600 >/dev/null
  rm -f "$home/state/board-open/stamp"
  scan "$home" 7200 >/dev/null
  sleep 0.3
  assert_equals 1 "$(opened_count "$home")" "repeat scans, a later clock and a lost scan stamp never reopen"
  resolve "$home" tool-7
  scan "$home" 7300 >/dev/null
  raise "$home" tool-7 "$SESSION_A"
  scan "$home" 7400 >/dev/null
  wait_finished "$home" 2
  pass "a board opens once per open decision, and again when a later round raises it"
}

test_refuses_ticketless_title_until_retitled() {
  local home out
  home=$(make_home refuse)
  raise "$home" plan-x "$SESSION_B"
  out=$(scan "$home")
  assert_equals "board-title-refused plan-x http://mac:4387/session/$SESSION_B Plan review" "$out" "refusal reported"
  assert_equals '' "$(scan "$home" 60)" "the same refused title is reported once"
  assert_equals 0 "$(opened_count "$home")" "a ticketless board is never opened"
  page "$home" b 'TOOL-9: what one task costs'
  assert_equals '' "$(scan "$home" 120)" "a retitled board is accepted"
  wait_finished "$home" 1
  assert_grep "|plan-x|TOOL-9: what one task costs" "$home/opened.log" "the retitled board opened"
  pass "a ticketless board title is refused once and opens after a retitle"
}

test_busy_opener_retries() {
  local home
  home=$(make_home busy)
  echo 75 > "$home/opener-exit"
  raise "$home" tool-7 "$SESSION_A"
  scan "$home" >/dev/null
  wait_finished "$home" 1
  scan "$home" 1 >/dev/null
  scan "$home" 30 >/dev/null
  sleep 0.3
  assert_equals 1 "$(opened_count "$home")" "a busy opener waits before the next try"
  echo 0 > "$home/opener-exit"
  scan "$home" 90 >/dev/null
  wait_finished "$home" 2
  scan "$home" 91 >/dev/null
  scan "$home" 4000 >/dev/null
  sleep 0.3
  assert_equals 2 "$(opened_count "$home")" "once opened, a board is not offered again"
  pass "an opener that says try later is retried and then left alone"
}

test_failing_opener_gives_up() {
  local home pair tries
  home=$(make_home failing)
  echo 1 > "$home/opener-exit"
  raise "$home" tool-7 "$SESSION_A"
  scan "$home" >/dev/null
  wait_finished "$home" 1
  # Each failure is read on the next scan, which waits 1, 5, then 15 minutes.
  tries=1
  for pair in 1:61 62:362 363:1263; do
    scan "$home" "${pair%:*}" >/dev/null
    scan "$home" "$((${pair#*:} - 1))" >/dev/null
    scan "$home" "${pair#*:}" >/dev/null
    tries=$((tries + 1))
    wait_finished "$home" "$tries"
  done
  scan "$home" 1264 >/dev/null
  scan "$home" 5000 >/dev/null
  scan "$home" 9000 >/dev/null
  sleep 0.3
  assert_equals 4 "$(opened_count "$home")" "a failing opener is tried four times in all"
  assert_grep 'gave up opening tool-7' "$home/state/board-open/log" "giving up is logged"
  pass "a failing opener is retried with backoff and then given up"
}


test_watcher_wakes_on_a_refused_title() {
  local home out pid i
  home=$(make_home watcher)
  raise "$home" plan-x "$SESSION_B"
  out="$home/watch.out"
  fm_test_track_watcher_state "$home/state"
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" LAVISH_AXI_STATE_DIR="$home/lavish" \
    FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 FM_HEARTBEAT_MAX=999999 \
    FM_SECONDMATE_LIVENESS_SECS=99999999 "$ROOT/bin/fm-watch.sh" > "$out" 2>&1 &
  pid=$!
  i=0
  while [ "$i" -lt 100 ] && kill -0 "$pid" 2>/dev/null; do
    sleep 0.1
    i=$((i + 1))
  done
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  assert_contains "$(cat "$out")" "check: board title refused: plan-x http://mac:4387/session/$SESSION_B Plan review" \
    "watcher surfaced the refused board title"
  assert_equals 0 "$(opened_count "$home")" "the watcher did not open a ticketless board"
  pass "the watcher wakes firstmate when a raised board's title is refused"
}

test_address_parser
test_title_rule
test_no_opener_is_inert
test_opens_once_and_again_after_a_new_round
test_refuses_ticketless_title_until_retitled
test_busy_opener_retries
test_failing_opener_gives_up
test_watcher_wakes_on_a_refused_title
