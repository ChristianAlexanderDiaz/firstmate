#!/usr/bin/env bash
# fm-control.sh: the agent lifecycle CONTROL plane.
# Pass --boards to refresh only board lifetime and pressure-exit regressions.
#
# These tests pin the control plane's observable behavior hermetically - a
# stubbed session provider, no real agent - through the executable interface
# firstmate actually calls:
#   1. Adapter contract: every verified harness gets its own verified exit
#      command and interrupt key, delivered as bytes to the endpoint.
#   2. Backend capability: a backend that cannot deliver the harness's
#      interrupt key, and a backend with no recovery-grade agent-state
#      classifier, both refuse instead of acting blind.
#   3. Exact-id scoping: a window label, an explicit endpoint, an unknown id,
#      and a record bound to another task are all refused.
#   4. Verb allowlist: no arbitrary text or raw keys; resume needs saved identity.
#   5. Lifecycle states: busy interrupts first, idle does not, already-stopped
#      is idempotent success, and an agent that does not stop fails closed.
#   6. Marker non-regression: a control command to a kind=secondmate task
#      carries NO from-firstmate marker and opens no pending-reply expectation,
#      while fm-send's marking of the same task is untouched.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=/dev/null
. "$ROOT/bin/fm-control-lib.sh"
# shellcheck source=/dev/null
. "$ROOT/bin/fm-marker-lib.sh"

CONTROL="$ROOT/bin/fm-control.sh"
SEND="$ROOT/bin/fm-send.sh"
# fm_test_tmproot's own cleanup trap fires when its command substitution exits,
# so recreate the root before resolving it and clean it up from this file's trap.
TMP_ROOT=$(fm_test_tmproot fm-control)
mkdir -p "$TMP_ROOT"
TMP_ROOT=$(cd "$TMP_ROOT" && pwd)
trap 'rm -rf "$TMP_ROOT"' EXIT

VERIFIED_HARNESSES="claude codex opencode pi pi-signed grok kimi cursor muse omp devin commandcode"

# The expectation table, written out independently of the implementation so a
# silent change to either side shows up here. The fourth field is the composer
# clear that must FOLLOW the interrupt key, empty for every adapter that leaves
# its composer empty on cancel.
verified_adapter_contract() {  # <harness> -> exit command, interrupt key, repeat, clear key
  case "$1" in
    claude) printf '/exit\tEscape\t1\t\n' ;;
    codex) printf '/quit\tEscape\t1\t\n' ;;
    opencode) printf '/exit\tEscape\t2\t\n' ;;
    pi) printf '/quit\tEscape\t1\t\n' ;;
    pi-signed) printf '/quit\tEscape\t1\t\n' ;;
    omp) printf '/quit\tEscape\t1\t\n' ;;
    devin) printf '/quit\tEscape\t2\t\n' ;;
    commandcode) printf '/quit\tEscape\t1\t\n' ;;
    grok) printf '/exit\tC-c\t1\t\n' ;;
    kimi) printf '/exit\tEscape\t1\t\n' ;;
    cursor) printf '/exit\tEscape\t1\t\n' ;;
    muse) printf '/exit\tEscape\t1\tC-u\n' ;;
    *) return 1 ;;
  esac
}

# --- fake session provider --------------------------------------------------
#
# A tmux stub whose whole model is four files under $FM_FAKE_DIR:
#   command  the pane's foreground process name, which IS the agent-state
#            classifier's input (bin/backends/tmux.sh).
#   cwd      the pane's current path.
#   literal  every `send-keys -l` payload, one per line - exactly what was
#            typed into the composer.
#   keys     every named key send, one per line.
#   pane     optional capture-pane override, for an adapter whose busy verdict
#            is read from the rendered tail.
#   key-times  every named key with its wall-clock send time.
#   devin    optional Devin screen model, which capture-pane renders as the
#            rows devin 3000.11.1 draws: `running`, `armed`, `cancelled`,
#            `idle`, `primed`, or `picker`. Escape moves running->armed (the
#            `esc again` hint), armed->cancelled, primed (an idle agent whose
#            last Escape was a moment ago) ->picker, and picker->idle unless
#            FM_FAKE_DEVIN_PICKER_STUCK is set. Real sleeps apply while it
#            exists, so key-times carry the true gap between presses.
# These transitions make it a lifecycle model rather than a recorder: a literal
# that is the harness's exit command flips `command` to a shell (the agent
# stopped), and a literal carrying a launch brief flips it to the value in
# `becomes` (a new agent came up). FM_FAKE_NEVER_DIES suppresses the first, so
# a stubborn agent can be tested too. With confirm-exit set, the second Enter
# stops the agent even when the literal exit command leaves it alive.
make_tmux_stub() {  # <dir> -> echoes fakebin dir
  local dir=$1 fb="$1/fakebin"
  mkdir -p "$fb"
  cat > "$fb/tmux" <<'SH'
#!/usr/bin/env bash
set -u
D=$FM_FAKE_DIR
# The rows devin 3000.11.1 renders for each modelled screen (live capture).
devin_screen() {  # <running|armed|cancelled|idle|picker>
  # The idle placeholder is dark truecolor text, as Devin draws it.
  local composer=$'❭ \e[38;2;124;124;124mAsk Devin to build features, fix bugs, or work on your code\e[0m'
  case "$1" in
    running|armed)
      printf ' ○ Running command\n │ $ sleep 30\n'
      if [ "$1" = armed ]; then
        printf '⢀⣀ Running tools · 6s (esc again to interrupt)\n'
      else
        printf '⢀⡄ Running tools · 6s (esc twice to interrupt)\n'
      fi
      composer='❭ Guide Devin while it works'
      ;;
    cancelled) printf ' ✗ Canceled due to user interrupt\n ✱ Canceled. What should Devin do?\n' ;;
    idle) printf ' done\n' ;;
    picker)
      printf ' done\nRevert to step:\n────\n/ Type to search\n────\n❭ Step 1\n  Append the line...\n'
      printf 'type search · ↑↓ select · ↵ revert · esc cancel\n'
      return 0
      ;;
  esac
  printf '──── (bypass permissions on) ─\n%s\n────\nSWE-2 Medium\n' "$composer"
}
case "${1:-}" in
  send-keys)
    shift
    literal=0
    while [ $# -gt 0 ]; do
      case "$1" in
        -t) shift 2 ;;
        -l) literal=1; shift ;;
        *) break ;;
      esac
    done
    payload=${1:-}
    if [ "$literal" = 1 ]; then
      printf '%s\n' "$payload" >> "$D/literal"
      if [ -z "${FM_FAKE_NEVER_DIES:-}" ] \
         && { [ "$payload" = /exit ] || [ "$payload" = /quit ]; }; then
        printf 'zsh' > "$D/command"
      fi
      case "$payload" in
        *'encode launch-brief'* | *'Firstmate operational input waiting: read'*) cat "$D/becomes" > "$D/command" ;;
      esac
    else
      printf '%s\n' "$payload" >> "$D/keys"
      printf '%s %s\n' "$(perl -MTime::HiRes=time -e 'printf "%.3f", time')" "$payload" >> "$D/key-times"
      if [ "$payload" = Enter ] && [ -f "$D/confirm-exit" ] \
         && [ "$(grep -c '^Enter$' "$D/keys")" -eq 2 ]; then
        printf 'zsh' > "$D/command"
      fi
      if [ "$payload" = Escape ] && [ -f "$D/on-escape" ]; then bash "$D/on-escape"; fi
      if [ "$payload" = Escape ] && [ -f "$D/devin" ]; then
        case "$(cat "$D/devin")" in
          running) printf armed > "$D/devin" ;;
          armed) printf cancelled > "$D/devin" ;;
          primed) printf picker > "$D/devin" ;;
          picker) [ -n "${FM_FAKE_DEVIN_PICKER_STUCK:-}" ] || printf idle > "$D/devin" ;;
        esac
      fi
      if [ -n "${FM_FAKE_INTERRUPT_STOPS_AGENT:-}" ] \
         && { [ "$payload" = Escape ] || [ "$payload" = C-c ]; }; then
        printf 'zsh' > "$D/command"
      fi
      if [ "$payload" = Escape ] && [ -n "${FM_FAKE_MUSE_LOG:-}" ]; then
        if [ -n "${FM_FAKE_MUSE_DISAPPEAR_BEFORE_ACK:-}" ]; then
          : > "$D/muse-ack-pending"
        else
          printf '%s\n' '{"schema_version":1,"payload_type":"runtime.session","payload":{"kind":"run","run_id":"run-1","event":{"kind":"terminal","terminal":"cancelled","reason":null}}}' >> "$FM_FAKE_MUSE_LOG"
        fi
      fi
    fi
    exit 0 ;;
  display-message)
    for a in "$@"; do
      case "$a" in
        *cursor_y*)
          # A modelled Devin screen parks the cursor on its composer row.
          if [ -f "$D/devin" ]; then
            devin_screen "$(cat "$D/devin")" | awk '/^❭ /{ print NR - 1; exit }'
          else
            printf '1\n'
          fi
          exit 0 ;;
        *pane_current_command*) cat "$D/command"; printf '\n'; exit 0 ;;
        *pane_current_path*) cat "$D/cwd"; printf '\n'; exit 0 ;;
      esac
    done
    printf 'fakepane\n'; exit 0 ;;
  capture-pane)
    if [ -f "$D/on-capture" ]; then bash "$D/on-capture"; rm -f "$D/on-capture"; fi
    if [ -f "$D/after-enter" ] && [ -f "$D/keys" ] && grep -qx Enter "$D/keys"; then
      # after-enter-late holds how many captures after Enter still show the
      # ordinary pane, for a screen that renders after the submit has read it.
      late=0
      [ ! -f "$D/after-enter-late" ] || late=$(cat "$D/after-enter-late")
      if [ "$late" -gt 0 ]; then
        printf '%s' "$((late - 1))" > "$D/after-enter-late"
      else
        cat "$D/after-enter"
        exit 0
      fi
    fi
    if [ -f "$D/devin" ]; then devin_screen "$(cat "$D/devin")"; elif [ -f "$D/pane" ]; then cat "$D/pane"; else printf '╭────╮\n│    │\n╰────╯\n'; fi
    exit 0 ;;
  list-windows)
    if [ -f "$D/windows" ]; then cat "$D/windows"; fi
    exit 0 ;;
esac
exit 0
SH
  chmod +x "$fb/tmux"
  cat > "$fb/sleep" <<'SH'
#!/usr/bin/env bash
if [ -f "$FM_FAKE_DIR/devin" ]; then exec /bin/sleep "$@"; fi
if [ -n "${FM_FAKE_MUSE_DISAPPEAR_BEFORE_ACK:-}" ] \
   && [ -e "$FM_FAKE_DIR/muse-ack-pending" ]; then
  rm -f "$FM_FAKE_DIR/muse-ack-pending"
  printf 'zsh' > "$FM_FAKE_DIR/command"
  printf '%s\n' '{"schema_version":1,"payload_type":"runtime.session","payload":{"kind":"run","run_id":"run-1","event":{"kind":"terminal","terminal":"cancelled","reason":null}}}' >> "$FM_FAKE_MUSE_LOG"
fi
exit 0
SH
  chmod +x "$fb/sleep"
  printf '%s\n' "$fb"
}

# new_case <name> -> echoes a case dir holding home/, fake/, and fakebin.
new_case() {
  local dir="$TMP_ROOT/$1-$RANDOM"
  mkdir -p "$dir/home/state" "$dir/home/data" "$dir/fake"
  : > "$dir/fake/literal"
  : > "$dir/fake/keys"
  printf 'zsh' > "$dir/fake/command"
  printf 'claude' > "$dir/fake/becomes"
  make_tmux_stub "$dir" >/dev/null
  printf '%s\n' "$dir"
}

# add_task <case-dir> <id> <harness> [kind] [backend] [window]
# Builds the task's worktree (a real git worktree so the relaunch checkpoint
# has something to account for), its brief, and its state/<id>.meta.
add_task() {
  local dir=$1 id=$2 harness=$3 kind=${4:-ship} backend=${5:-tmux}
  local window=${6:-fmses:fm-$id}
  local home="$dir/home" proj="$dir/proj-$id" wt="$dir/wt-$id"
  fm_git_worktree "$proj" "$wt" "task-$id"
  mkdir -p "$home/data/$id"
  printf '# brief for %s\n' "$id" > "$home/data/$id/brief.md"
  {
    echo "window=$window"
    echo "endpoint_task_id=$id"
    echo "worktree=$wt"
    echo "project=$proj"
    echo "harness=$harness"
    echo "kind=$kind"
    echo "mode=no-mistakes"
    echo "yolo=off"
    echo "model=default"
    echo "effort=default"
    [ "$backend" = tmux ] || echo "backend=$backend"
  } > "$home/state/$id.meta"
  printf '%s\n' "fm-$id" > "$dir/fake/windows"
  printf '%s' "$wt" > "$dir/fake/cwd"
}

# run_control <case-dir> <args...>: run fm-control against the case's home with
# the stubbed provider on PATH. Echoes combined output; returns its exit code.
run_control() {
  local dir=$1; shift
  env PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" FM_FAKE_DIR="$dir/fake" \
    FM_CONTROL_POLL=0.01 FM_CONTROL_SETTLE_WAIT=0.05 \
    FM_CONTROL_EXIT_WAIT=0.05 FM_CONTROL_LAUNCH_WAIT=0.05 \
    FM_FAKE_MUSE_LOG="${FM_FAKE_MUSE_LOG:-}" \
    FM_FAKE_MUSE_DISAPPEAR_BEFORE_ACK="${FM_FAKE_MUSE_DISAPPEAR_BEFORE_ACK:-}" \
    FM_FAKE_INTERRUPT_STOPS_AGENT="${FM_FAKE_INTERRUPT_STOPS_AGENT:-}" \
    FM_FAKE_DEVIN_PICKER_STUCK="${FM_FAKE_DEVIN_PICKER_STUCK:-}" \
    "$CONTROL" "$@" 2>&1
}

alive_as() {  # <case-dir> <command-name>
  printf '%s' "$2" > "$1/fake/command"
}

literals() {  # <case-dir>
  cat "$1/fake/literal"
}

# Every named key EXCEPT Enter, which is submission mechanics shared with every
# text send rather than a control-plane key.
keys_sent() {  # <case-dir>
  grep -v '^Enter$' "$1/fake/keys" || true
}

# --- 1. adapter contract across every verified harness -----------------------

test_sleep_interrupts_recorded_harnesses_without_exit() {
  local harness dir out rc
  for harness in claude codex; do
    dir=$(new_case "sleep-$harness")
    add_task "$dir" t1 "$harness"
    alive_as "$dir" "$harness"
    out=$(PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" FM_FAKE_DIR="$dir/fake" \
      FM_CONTROL_SETTLE_WAIT=0.05 FM_CONTROL_POLL=0.01 "$ROOT/bin/fm-sleep.sh" on 2>&1); rc=$?
    expect_code 0 "$rc" "sleep should interrupt $harness: $out"
    [ "$(keys_sent "$dir")" = Escape ] || fail "sleep must use $harness control interrupt"
    [ -z "$(literals "$dir")" ] || fail "sleep must type no lifecycle text"
    [ -f "$dir/home/state/.sleep" ] || fail "sleep hold missing"
    [ -d "$dir/wt-t1" ] || fail "sleep removed the worktree"
    [ "$(cat "$dir/fake/command")" = "$harness" ] || fail "sleep exited the agent"
    out=$(run_control "$dir" t1 relaunch --note 'should stay asleep'); rc=$?
    [ "$rc" != 0 ] || fail "sleep allowed relaunch"
    assert_contains "$out" 'relaunch refused while sleep' "relaunch must refuse before lifecycle changes"
  done
  pass "sleep: Claude and Codex are interrupted through the control plane without exiting or discarding work"
}


test_sleep_watcher_reinterrupts_busy_workers() {
  local dir gen watcher gnhf before i
  dir=$(new_case sleep-sweep)
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  gen=$("$ROOT/bin/fm-busy-event.sh" arm "$dir/home/state" t1 --state idle)
  printf 'busy_gen=%s\n' "$gen" >> "$dir/home/state/t1.meta"
  # The ordinary lifecycle fixtures skip sleeps; this one exercises real polls.
  printf '#!/usr/bin/env bash\nexec /bin/sleep "$@"\n' > "$dir/fakebin/sleep"
  : > "$dir/home/state/.sleep"
  bash -c 'exec -a gnhf sleep 90' &
  gnhf=$!
  PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" FM_FAKE_DIR="$dir/fake" \
    FM_CONTROL_SETTLE_WAIT=0.05 FM_CONTROL_POLL=0.01 FM_POLL=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    "$ROOT/bin/fm-watch.sh" > "$dir/watch.out" 2> "$dir/watch.err" &
  watcher=$!
  for i in $(seq 1 150); do [ ! -e "$dir/home/state/.sleep-sweep-errors" ] || break; /bin/sleep 0.1; done
  [ -e "$dir/home/state/.sleep-sweep-errors" ] || fail 'sleep sweep never ran'
  [ ! -s "$dir/fake/keys" ] || fail 'sleep watcher interrupted an idle worker'
  "$ROOT/bin/fm-busy-event.sh" apply "$dir/home/state" t1 busy --gen "$gen" --source claude-hook --event turn-start >/dev/null
  for i in $(seq 1 150); do [ "$(grep -c '^Escape$' "$dir/fake/keys")" -lt 2 ] || break; /bin/sleep 0.1; done
  [ "$(grep -c '^Escape$' "$dir/fake/keys")" -ge 2 ] || fail 'busy worker was not re-interrupted on successive sleep polls'
  "$ROOT/bin/fm-busy-event.sh" apply "$dir/home/state" t1 idle --gen "$gen" --source claude-hook --event turn-end >/dev/null
  /bin/sleep 2
  before=$(cat "$dir/fake/keys")
  /bin/sleep 2
  [ "$(cat "$dir/fake/keys")" = "$before" ] || fail 'sleep kept interrupting after the worker became idle'
  kill -0 "$gnhf" || fail 'sleep watcher touched standalone gnhf'
  [ ! -s "$dir/watch.out" ] || fail 'sleep sweep emitted a wake'
  [ -z "$(literals "$dir")" ] || fail 'sleep sweep typed lifecycle text'
  [ "$(cat "$dir/fake/command")" = claude ] || fail 'sleep sweep exited the worker'
  kill "$watcher" "$gnhf"
  wait "$watcher" "$gnhf" 2>/dev/null || true
  pass 'sleep: watcher re-interrupts busy workers each poll while leaving idle workers and standalone gnhf alone'
}

test_sleep_sweep_skips_secondmates_without_exported_home() {
  local dir gen parked i
  dir=$(new_case sleep-sweep-home)
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  gen=$("$ROOT/bin/fm-busy-event.sh" arm "$dir/home/state" t1 --state idle)
  printf 'busy_gen=%s\n' "$gen" >> "$dir/home/state/t1.meta"
  "$ROOT/bin/fm-busy-event.sh" apply "$dir/home/state" t1 busy --gen "$gen" --source claude-hook --event turn-start >/dev/null
  printf '#!/usr/bin/env bash\nexec /bin/sleep "$@"\n' > "$dir/fakebin/sleep"
  : > "$dir/home/state/.sleep"
  # Watchers resolve the home as an unexported shell variable.
  # shellcheck disable=SC2016 # expanded by the child shell
  env -u FM_HOME PATH="$dir/fakebin:$PATH" FM_FAKE_DIR="$dir/fake" \
    FM_CONTROL_SETTLE_WAIT=0.05 FM_CONTROL_POLL=0.01 FM_POLL=1 \
    bash -c 'FM_HOME=$2; . "$1/bin/fm-wake-lib.sh"; fm_sleep_wait "$STATE" watcher' _ "$ROOT" "$dir/home" &
  parked=$!
  for i in $(seq 1 150); do grep -q '^Escape$' "$dir/fake/keys" && break; /bin/sleep 0.1; done
  rm "$dir/home/state/.sleep"
  wait "$parked" 2>/dev/null || true
  grep -q '^Escape$' "$dir/fake/keys" || fail "sleep sweep did not run without an exported FM_HOME: $(cat "$dir/home/state/.sleep-sweep-errors" 2>/dev/null)"
  sed -i.bak 's/^kind=ship$/kind=secondmate/' "$dir/home/state/t1.meta"
  : > "$dir/fake/keys"
  : > "$dir/home/state/.sleep"
  PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" FM_FAKE_DIR="$dir/fake" \
    FM_CONTROL_SETTLE_WAIT=0.05 FM_CONTROL_POLL=0.01 "$ROOT/bin/fm-sleep.sh" sweep \
    || fail 'sleep sweep failed on a secondmate primary'
  [ ! -s "$dir/fake/keys" ] || fail 'sleep sweep interrupted a busy secondmate primary'
  pass 'sleep: the watcher sweep runs with an unexported home and never interrupts a secondmate primary'
}

test_exit_types_each_harness_verified_command() {
  local dir out rc harness expected key repeat clear
  for harness in $VERIFIED_HARNESSES; do
    dir=$(new_case "exit-$harness")
    add_task "$dir" t1 "$harness"
    case "$harness" in
      cursor) alive_as "$dir" cursor-agent ;;
      commandcode) alive_as "$dir" command-code ;;
      *) alive_as "$dir" "$harness" ;;
    esac
    out=$(run_control "$dir" t1 exit); rc=$?
    expect_code 0 "$rc" "exit on $harness should succeed"$'\n'"$out"
    IFS=$'\t' read -r expected key repeat clear <<< "$(verified_adapter_contract "$harness")"
    [ "$(literals "$dir")" = "$expected" ] \
      || fail "exit on $harness should type exactly '$expected', got: $(literals "$dir")"
    assert_contains "$out" "stopped t1 harness=$harness" "exit should report the stop for $harness"
  done
  pass "fm-control exit: every verified harness gets its own verified exit command"
}

test_interrupt_sends_each_harness_verified_key() {
  local dir out rc harness expected key repeat clear got want
  for harness in $VERIFIED_HARNESSES; do
    dir=$(new_case "int-$harness")
    add_task "$dir" t1 "$harness"
    # Devin sends its second press only onto a running turn.
    [ "$harness" != devin ] || printf running > "$dir/fake/devin"
    case "$harness" in
      cursor) alive_as "$dir" cursor-agent ;;
      commandcode) alive_as "$dir" command-code ;;
      *) alive_as "$dir" "$harness" ;;
    esac
    out=$(run_control "$dir" t1 interrupt); rc=$?
    expect_code 0 "$rc" "interrupt on $harness should succeed"$'\n'"$out"
    IFS=$'\t' read -r expected key repeat clear <<< "$(verified_adapter_contract "$harness")"
    want=$(for _ in $(seq 1 "$repeat"); do printf '%s\n' "$key"; done)
    [ -z "$clear" ] || want="$want"$'\n'"$clear"
    got=$(keys_sent "$dir")
    [ "$got" = "$want" ] \
      || fail "interrupt on $harness should send $repeat x $key${clear:+ then $clear}, got: $got"
    [ -z "$(literals "$dir")" ] \
      || fail "interrupt on $harness must type no text, got: $(literals "$dir")"
  done
  pass "fm-control interrupt: every verified harness gets its own verified key and repeat count"
}

devin_as() {  # <case-dir> <screen>
  alive_as "$1" devin
  printf '%s' "$2" > "$1/fake/devin"
}

# Seconds between the first two named keys sent.
first_key_gap() {  # <case-dir>
  awk 'NR == 1 { a = $1 } NR == 2 { printf "%.3f", $1 - a; exit }' "$1/fake/key-times"
}

test_devin_interrupt_invalidates_busy() {
  local dir out gap
  dir=$(new_case devin-busy)
  add_task "$dir" t1 devin
  devin_as "$dir" running
  "$ROOT/bin/fm-busy-event.sh" arm "$dir/home/state" t1 >/dev/null
  out=$(run_control "$dir" t1 interrupt) || fail "Devin interrupt failed: $out"
  assert_contains "$out" 'cancel=unconfirmed' 'Devin cancellation must not claim semantic confirmation'
  assert_grep 'state=unknown source=fm-interrupt' "$dir/home/state/t1.busy-state" 'cancelled Devin turn stayed busy'
  [ "$(cat "$dir/fake/devin")" = cancelled ] || fail "the second press should have cancelled the armed turn"
  gap=$(first_key_gap "$dir")
  awk -v g="$gap" 'BEGIN{exit !(g >= 0.5)}' \
    || fail "Devin's second Escape came ${gap}s after the first; under 0.5s a turn ending between them pairs into the revert picker"
  pass "fm-control Devin interrupt: second press only after the armed hint, then busy invalidated without fabricating idle"
}

# The revert-picker hazard: on an idle Devin a fast double Escape opens the
# /revert picker, where Enter reverts file changes. A turn that ended just
# before the interrupt must get exactly one Escape and keep its busy record.
test_devin_idle_interrupt_sends_one_press() {
  local dir out before
  dir=$(new_case devin-idle)
  add_task "$dir" t1 devin
  devin_as "$dir" idle
  "$ROOT/bin/fm-busy-event.sh" arm "$dir/home/state" t1 >/dev/null
  before=$(cat "$dir/home/state/t1.busy-state")
  out=$(run_control "$dir" t1 interrupt) || fail "an idle Devin interrupt should still deliver: $out"
  [ "$(keys_sent "$dir")" = Escape ] \
    || fail "an idle Devin must receive exactly one Escape, never the pair that opens its revert picker, got: $(keys_sent "$dir")"
  assert_contains "$out" 'cancel=not-running' 'an unarmed Devin interrupt must say no running turn was cancelled'
  [ "$(cat "$dir/home/state/t1.busy-state")" = "$before" ] \
    || fail "an interrupt that cancelled nothing must not rewrite Devin's busy record"
  [ "$(cat "$dir/fake/devin")" = idle ] || fail "the idle Devin screen changed: $(cat "$dir/fake/devin")"
  pass "fm-control Devin interrupt: an idle agent gets one Escape and reports not-running"
}

test_devin_exit_after_turn_ended_types_quit_once() {
  local dir out rc
  dir=$(new_case devin-exit-race)
  add_task "$dir" t1 devin
  devin_as "$dir" idle
  "$ROOT/bin/fm-busy-event.sh" arm "$dir/home/state" t1 >/dev/null
  out=$(run_control "$dir" t1 exit); rc=$?
  expect_code 0 "$rc" "exiting a Devin whose turn already ended should succeed"$'\n'"$out"
  [ "$(keys_sent "$dir")" = Escape ] \
    || fail "exit on a Devin whose turn already ended must send one Escape, got: $(keys_sent "$dir")"
  [ "$(literals "$dir")" = /quit ] || fail "exit should type /quit once, got: $(literals "$dir")"
  pass "fm-control Devin exit: a busy record whose turn already ended never opens the revert picker"
}

test_devin_interrupt_dismisses_revert_picker() {
  local dir out
  dir=$(new_case devin-picker)
  add_task "$dir" t1 devin
  devin_as "$dir" primed
  out=$(run_control "$dir" t1 interrupt) || fail "a Devin interrupt that opened the picker should close it: $out"
  assert_contains "$out" 'cancel=not-running revert-picker=dismissed' 'the dismissed picker should be reported'
  [ "$(cat "$dir/fake/devin")" = idle ] || fail "the revert picker was left open: $(cat "$dir/fake/devin")"
  [ -z "$(literals "$dir")" ] || fail "nothing may be typed into the revert picker, got: $(literals "$dir")"
  ! grep -qx Enter "$dir/fake/keys" || fail "Enter reverts in the picker and must never be sent"
  pass "fm-control Devin interrupt: a revert picker a press opened is closed with Escape, never Enter"
}

test_devin_stuck_picker_refuses_and_exit_types_nothing() {
  local dir out rc
  dir=$(new_case devin-stuck)
  add_task "$dir" t1 devin
  devin_as "$dir" primed
  out=$(FM_FAKE_DEVIN_PICKER_STUCK=1 run_control "$dir" t1 interrupt); rc=$?
  expect_code 1 "$rc" "a revert picker that will not close must fail the interrupt"$'\n'"$out"
  assert_contains "$out" 'never Enter' 'the refusal should warn against Enter'
  dir=$(new_case devin-exit-picker)
  add_task "$dir" t1 devin
  devin_as "$dir" picker
  out=$(FM_FAKE_DEVIN_PICKER_STUCK=1 run_control "$dir" t1 exit); rc=$?
  expect_code 1 "$rc" "exit must refuse while the revert picker is open"$'\n'"$out"
  [ -z "$(literals "$dir")" ] || fail "exit typed into the revert picker: $(literals "$dir")"
  ! grep -qx Enter "$dir/fake/keys" || fail "exit pressed Enter in the revert picker"
  pass "fm-control Devin: an open revert picker refuses every typed command"
}

# A recorded harness can carry a raw launch command's basename, so the tables
# are reached through one prefix rule rather than an exact string match.
test_harness_family_resolution() {
  local pair recorded want got
  for pair in claude:claude claude-latest:claude codex:codex codex-cli:codex \
      opencode:opencode grok:grok grok-2:grok kimi:kimi cursor:cursor \
      cursor-agent:cursor muse:muse muse-bin-0.1.0:muse pi:pi \
      pi-signed:pi-signed omp:omp devin:devin; do
    recorded=${pair%%:*}
    want=${pair#*:}
    got=$(fm_control_harness_family "$recorded") \
      || fail "'$recorded' should resolve to the $want adapter"
    [ "$got" = "$want" ] || fail "'$recorded' should resolve to $want, got '$got'"
  done
  fm_control_harness_family someagent \
    && fail "an unrecognized launch command must not be guessed into an adapter family"
  fm_control_harness_family '' \
    && fail "an empty harness must not resolve to an adapter family"
  # The signed adapter is a distinct launch profile, not a pi variant.
  [ "$(fm_control_harness_family pi-signed)" != "$(fm_control_harness_family pi)" ] \
    || fail "pi-signed must not collapse into pi"
  # omp is exact: an omp* prefix would claim unrelated commands such as ompd.
  fm_control_harness_family ompd \
    && fail "ompd must not be guessed into the omp adapter"
  fm_control_harness_family comp \
    && fail "comp must not be guessed into the omp adapter"
  pass "fm-control-lib: a recorded harness resolves to its verified adapter without guessing"
}

test_prefixed_recorded_harness_reaches_each_control_verb() {
  local dir out rc
  dir=$(new_case prefixed-interrupt)
  add_task "$dir" t1 grok-2
  alive_as "$dir" grok-2
  out=$(run_control "$dir" t1 interrupt); rc=$?
  expect_code 0 "$rc" "interrupt should resolve a prefixed recorded harness"$'\n'"$out"
  [ "$(keys_sent "$dir")" = C-c ] \
    || fail "a grok-prefixed task should receive grok's interrupt key"
  assert_contains "$out" "harness=grok" \
    "interrupt should report the verified adapter that supplied its mechanics"

  dir=$(new_case prefixed-exit)
  add_task "$dir" t1 grok-2
  alive_as "$dir" grok-2
  out=$(run_control "$dir" t1 exit); rc=$?
  expect_code 0 "$rc" "exit should resolve a prefixed recorded harness"$'\n'"$out"
  [ "$(literals "$dir")" = /exit ] \
    || fail "a grok-prefixed task should receive grok's exit command"
  assert_contains "$out" "stopped t1 harness=grok" \
    "exit should report the verified adapter that supplied its mechanics"
  pass "fm-control: prefixed recorded harnesses reach interrupt and exit mechanics"
}

test_opencode_interrupts_twice_and_others_once() {
  # The one adapter that differs, asserted through the delivered keys rather
  # than the table, so a regression in either shows up here.
  local dir
  dir=$(new_case int-double)
  add_task "$dir" t1 opencode
  alive_as "$dir" opencode
  run_control "$dir" t1 interrupt >/dev/null
  [ "$(keys_sent "$dir" | wc -l | tr -d ' ')" = 2 ] \
    || fail "opencode should receive a double Escape"
  dir=$(new_case int-single)
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  run_control "$dir" t1 interrupt >/dev/null
  [ "$(keys_sent "$dir" | wc -l | tr -d ' ')" = 1 ] \
    || fail "claude should receive a single Escape"
  pass "fm-control interrupt: opencode needs a double Escape, claude a single one"
}

test_unverified_harness_is_refused() {
  local dir out rc
  dir=$(new_case unverified)
  add_task "$dir" t1 someagent
  alive_as "$dir" someagent
  out=$(run_control "$dir" t1 exit); rc=$?
  expect_code 1 "$rc" "an unverified harness should refuse"
  assert_contains "$out" "no verified control mechanics" "refusal should name the missing verification"
  [ -z "$(literals "$dir")" ] || fail "an unverified harness must receive no bytes"
  pass "fm-control: a harness with no verified control mechanics is refused, not guessed at"
}

# --- 2. backend capability matrix -------------------------------------------

test_backend_key_capability_matrix() {
  local backend key
  for backend in tmux herdr zellij cmux paseo; do
    # C-u is the composer clear muse's interrupt needs; every session provider
    # but Orca normalizes it (bin/backends/*.sh).
    for key in Escape Enter C-c C-u; do
      fm_control_backend_supports_key "$backend" "$key" \
        || fail "$backend should be able to deliver $key"
    done
  done
  fm_control_backend_supports_key orca Escape \
    && fail "orca's terminal API has no Escape and must not claim it"
  fm_control_backend_supports_key orca C-u \
    && fail "orca's terminal API has no composer clear and must not claim one"
  fm_control_backend_supports_key orca C-c || fail "orca should deliver C-c"
  fm_control_backend_supports_key orca Enter || fail "orca should deliver Enter"
  pass "fm-control-lib: the backend key matrix matches each adapter's real send-key surface"
}

# A verified adapter is not automatically verified for every task kind, and the
# check has to sit on the pre-stop side of a relaunch: muse has no primary
# supervision protocol, so bin/fm-spawn.sh refuses it for a secondmate, and
# discovering that only after the running agent was stopped would strand the
# secondmate with no agent at all.
test_harness_kind_capability() {
  local harness
  for harness in $VERIFIED_HARNESSES; do
    fm_control_harness_supports_kind "$harness" ship \
      || fail "$harness should be able to run a ship task"
    fm_control_harness_supports_kind "$harness" scout \
      || fail "$harness should be able to run a scout task"
  done
  fm_control_harness_supports_kind muse secondmate \
    && fail "muse has no primary supervision protocol and must not claim a secondmate"
  fm_control_harness_supports_kind commandcode secondmate \
    && fail "commandcode has no primary supervision protocol and must not claim a secondmate"
  for harness in claude codex opencode pi pi-signed grok kimi omp; do
    fm_control_harness_supports_kind "$harness" secondmate \
      || fail "$harness should be able to run a secondmate"
  done
  fm_control_harness_supports_kind someagent ship \
    && fail "an unverified harness must not claim any kind"
  pass "fm-control-lib: adapter capability is per task kind, not per adapter alone"
}

test_orca_refuses_an_escape_harness_interrupt() {
  local dir out rc
  dir=$(new_case orca-escape)
  add_task "$dir" t1 claude ship orca "term-1"
  # Orca records its endpoint as terminal=, which endpoint validation requires.
  {
    cat "$dir/home/state/t1.meta"
    echo "terminal=term-1"
    echo "orca_worktree_id=wt-1::/orca/wt-1"
  } > "$dir/home/state/t1.meta.new"
  sed 's|^window=.*|window=fm-t1|' "$dir/home/state/t1.meta.new" > "$dir/home/state/t1.meta"
  out=$(run_control "$dir" t1 interrupt); rc=$?
  expect_code 1 "$rc" "an Escape harness on orca should refuse"
  assert_contains "$out" "cannot deliver" "refusal should name the undeliverable key"
  pass "fm-control interrupt: a backend that cannot deliver the harness's key refuses instead of sending another"
}

test_unverified_state_backends_refuse_stop_verbs() {
  local dir out rc backend
  for backend in zellij cmux; do
    dir=$(new_case "nostate-$backend")
    if [ "$backend" = zellij ]; then
      add_task "$dir" t1 claude ship zellij "sess:7"
      {
        echo "zellij_session=sess"
        echo "zellij_tab_id=1"
        echo "zellij_pane_id=7"
      } >> "$dir/home/state/t1.meta"
    else
      add_task "$dir" t1 claude ship cmux "ws1:surface1"
      {
        echo "cmux_workspace_id=ws1"
        echo "cmux_surface_id=surface1"
      } >> "$dir/home/state/t1.meta"
    fi
    out=$(run_control "$dir" t1 exit); rc=$?
    expect_code 1 "$rc" "exit on $backend should refuse"$'\n'"$out"
    assert_contains "$out" "no recovery-grade agent-state classifier" \
      "the $backend refusal should name the missing stop proof"
    [ -z "$(literals "$dir")" ] || fail "$backend must receive no exit command"
    out=$(run_control "$dir" t1 relaunch --note x); rc=$?
    expect_code 1 "$rc" "relaunch on $backend should refuse"$'\n'"$out"
    assert_contains "$out" "no recovery-grade agent-state classifier" \
      "the $backend relaunch refusal should name the missing stop proof"
  done
  pass "fm-control: a backend that cannot prove an agent stopped refuses exit and relaunch"
}

# bin/fm-spawn.sh refuses a Command Code launch off tmux and herdr, but only
# after a relaunch has stopped the old agent, so fm-control must refuse a
# relaunch onto commandcode there while the running agent is untouched.
test_commandcode_relaunch_off_tmux_and_herdr_refuses_before_stopping() {
  local dir out rc backend meta_before
  for backend in zellij cmux orca; do
    dir=$(new_case "cc-relaunch-$backend")
    case "$backend" in
      zellij)
        add_task "$dir" t1 claude ship zellij "sess:7"
        printf 'zellij_session=sess\nzellij_tab_id=1\nzellij_pane_id=7\n' >> "$dir/home/state/t1.meta"
        ;;
      cmux)
        add_task "$dir" t1 claude ship cmux "ws1:surface1"
        printf 'cmux_workspace_id=ws1\ncmux_surface_id=surface1\n' >> "$dir/home/state/t1.meta"
        ;;
      orca)
        add_task "$dir" t1 claude ship orca "term-1"
        sed 's|^window=.*|window=fm-t1|' "$dir/home/state/t1.meta" > "$dir/home/state/t1.meta.new"
        printf 'terminal=term-1\norca_worktree_id=wt-1::/orca/wt-1\n' >> "$dir/home/state/t1.meta.new"
        mv "$dir/home/state/t1.meta.new" "$dir/home/state/t1.meta"
        ;;
    esac
    alive_as "$dir" claude
    meta_before=$(cat "$dir/home/state/t1.meta")
    out=$(run_control "$dir" t1 relaunch --harness commandcode --note x); rc=$?
    expect_code 1 "$rc" "a commandcode relaunch on $backend should refuse"$'\n'"$out"
    [ -z "$(literals "$dir")" ] && [ -z "$(keys_sent "$dir")" ] \
      || fail "a refused commandcode relaunch on $backend must send the running agent nothing"
    [ "$(cat "$dir/fake/command")" = claude ] \
      || fail "the running agent on $backend must still be running"
    [ "$(cat "$dir/home/state/t1.meta")" = "$meta_before" ] \
      || fail "a refused commandcode relaunch on $backend must leave the task record unchanged"
    [ ! -e "$dir/home/state/t1.control-relaunch" ] && [ ! -e "$dir/home/state/t1.control-relaunch.meta-prior" ] \
      || fail "a refused commandcode relaunch on $backend must open no relaunch transaction"
  done
  pass "fm-control relaunch: commandcode off tmux and herdr is refused before the running agent is stopped"
}

test_state_verified_backends_are_exactly_tmux_and_herdr() {
  fm_control_backend_state_verified tmux || fail "tmux has a recovery-grade classifier"
  fm_control_backend_state_verified herdr || fail "herdr has a recovery-grade classifier"
  local backend
  for backend in zellij orca cmux paseo; do
    fm_control_backend_state_verified "$backend" \
      && fail "$backend has no recovery-grade classifier and must not claim one"
  done
  pass "fm-control-lib: stop-proving verbs are gated on the backends that really classify agent state"
}

# --- 3. exact-id scoping ----------------------------------------------------

test_window_label_is_refused_with_the_exact_id() {
  local dir out rc
  dir=$(new_case label)
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  out=$(run_control "$dir" fm-t1 exit); rc=$?
  expect_code 1 "$rc" "a window label should refuse"
  assert_contains "$out" "pass the exact task id 't1'" "the refusal should name the exact id"
  [ -z "$(literals "$dir")" ] || fail "a refused target must receive no bytes"
  pass "fm-control: a legacy window label is refused and the exact task id is named"
}

test_explicit_endpoint_is_refused() {
  local dir out rc
  dir=$(new_case endpoint)
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  out=$(run_control "$dir" "fmses:fm-t1" exit); rc=$?
  expect_code 1 "$rc" "an explicit endpoint should refuse"
  assert_contains "$out" "exact task id only" "the refusal should name the exact-id rule"
  [ -z "$(literals "$dir")" ] || fail "a refused target must receive no bytes"
  pass "fm-control: an explicit backend endpoint is never a control target"
}

test_unknown_task_is_refused() {
  local dir out rc
  dir=$(new_case unknown)
  add_task "$dir" t1 claude
  out=$(run_control "$dir" t2 exit); rc=$?
  expect_code 1 "$rc" "an unknown task should refuse"
  assert_contains "$out" "no task 't2'" "the refusal should name the missing task"
  pass "fm-control: an unrecorded task id is refused"
}

test_record_bound_to_another_task_is_refused() {
  local dir out rc
  dir=$(new_case foreign)
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  sed 's/^endpoint_task_id=t1$/endpoint_task_id=other/' "$dir/home/state/t1.meta" \
    > "$dir/home/state/t1.meta.tmp"
  mv "$dir/home/state/t1.meta.tmp" "$dir/home/state/t1.meta"
  out=$(run_control "$dir" t1 exit); rc=$?
  expect_code 1 "$rc" "a record bound to another task should refuse"
  assert_contains "$out" "belongs to task other" "the refusal should name the conflicting binding"
  [ -z "$(literals "$dir")" ] || fail "a foreign record must receive no bytes"
  pass "fm-control: a record whose endpoint identity names another task is refused"
}

# A remotely placed secondmate's agent runs on another host, so none of the
# postconditions this plane verifies could be read for it here. Endpoint
# validation would refuse the record anyway - `window=remote:<id>` can never
# match a local backend's shape - but it would blame malformed metadata for a
# correctly configured route, so the placement is named instead. Every verb
# refuses, and none of them reaches a local endpoint.
test_remote_secondmate_is_refused_by_placement() {
  local dir out rc verb
  for verb in interrupt exit relaunch; do
    dir=$(new_case "remote-$verb")
    add_task "$dir" t1 claude secondmate
    alive_as "$dir" claude
    {
      grep -v '^window=' "$dir/home/state/t1.meta"
      echo "window=remote:t1"
      echo "home=$dir/wt-t1"
      echo "remote_host=example.invalid"
      echo "remote_root=/srv/fm"
      echo "remote_backend=herdr"
      echo "remote_target=fm:pane-1"
    } > "$dir/home/state/t1.meta.tmp"
    mv "$dir/home/state/t1.meta.tmp" "$dir/home/state/t1.meta"
    if [ "$verb" = relaunch ]; then
      out=$(run_control "$dir" t1 "$verb" --note "x"); rc=$?
    else
      out=$(run_control "$dir" t1 "$verb"); rc=$?
    fi
    expect_code 1 "$rc" "$verb on a remotely placed secondmate should refuse"
    assert_contains "$out" "remotely placed secondmate on example.invalid" \
      "the $verb refusal should name the remote placement, not blame the record"
    assert_not_contains "$out" "malformed" \
      "a correctly configured remote route must not be reported as malformed"
    [ -z "$(literals "$dir")" ] && [ -z "$(keys_sent "$dir")" ] \
      || fail "$verb on a remote secondmate must reach no local endpoint"
  done
  pass "fm-control: a remotely placed secondmate is refused by placement, not by a metadata complaint"
}

hold_lifecycle_lock() {  # <lock-path>
  local lifecycle_lock_path=$1
  . "$ROOT/bin/fm-wake-lib.sh"
  fm_lock_try_acquire "$lifecycle_lock_path" || return 1
  sleep 30
}

test_interrupt_and_exit_lock_before_task_state_resolution() {
  local case_dir out rc verb lifecycle_lock_path holder i
  for verb in interrupt exit; do
    case_dir=$(new_case "locked-$verb")
    add_task "$case_dir" t1 claude
    alive_as "$case_dir" claude
    lifecycle_lock_path="$case_dir/home/state/.control-t1.lock"
    hold_lifecycle_lock "$lifecycle_lock_path" &
    holder=$!
    i=0
    while [ ! -e "$lifecycle_lock_path" ] && [ "$i" -lt 100 ]; do
      sleep 0.1
      i=$((i + 1))
    done
    [ -e "$lifecycle_lock_path" ] || fail "could not stage the lifecycle lock for $verb"
    sed 's/^endpoint_task_id=t1$/endpoint_task_id=other/' "$case_dir/home/state/t1.meta" \
      > "$case_dir/home/state/t1.meta.tmp"
    mv "$case_dir/home/state/t1.meta.tmp" "$case_dir/home/state/t1.meta"
    out=$(run_control "$case_dir" t1 "$verb"); rc=$?
    kill "$holder" 2>/dev/null || true
    wait "$holder" 2>/dev/null || true
    expect_code 1 "$rc" "$verb should refuse a held lifecycle lock"
    assert_contains "$out" "another lifecycle action is already running" \
      "$verb should serialize before reading mutable task state"
    [ -z "$(literals "$case_dir")" ] || fail "contended $verb must type no command"
    [ -z "$(keys_sent "$case_dir")" ] || fail "contended $verb must send no control key"
  done
  pass "fm-control: interrupt and exit lock before task-state resolution"
}

# --- 4. verb allowlist ------------------------------------------------------

test_verb_allowlist_is_closed() {
  local dir out rc
  dir=$(new_case verbs)
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  out=$(run_control "$dir" t1 restart); rc=$?
  expect_code 2 "$rc" "an unknown verb should be a usage error"
  assert_contains "$out" "is not a control verb" "the refusal should say so"
  assert_contains "$out" "interrupt" "the refusal should list the allowed verbs"
  out=$(run_control "$dir" t1 --key); rc=$?
  expect_code 2 "$rc" "a raw key is not a control verb"
  out=$(run_control "$dir" t1 clear); rc=$?
  expect_code 2 "$rc" "clear is not a control verb"
  out=$(run_control "$dir" t1 "please stop what you are doing"); rc=$?
  expect_code 2 "$rc" "arbitrary text is not a control verb"
  [ -z "$(literals "$dir")" ] || fail "a refused verb must send nothing"
  [ -z "$(keys_sent "$dir")" ] || fail "a refused verb must send no keys"
  pass "fm-control: the verb list is closed - no raw keys, arbitrary text, or clear verb"
}

test_resume_is_refused_with_its_reason() {
  local dir out rc
  dir=$(new_case resume)
  add_task "$dir" t1 claude
  alive_as "$dir" zsh
  out=$(run_control "$dir" t1 resume); rc=$?
  expect_code 3 "$rc" "missing saved conversation should be unavailable"
  assert_contains "$out" "missing or unreadable" "resume must explain its missing saved identity"
  [ -z "$(literals "$dir")" ] || fail "unavailable resume sent input"
  alive_as "$dir" claude
  out=$(run_control "$dir" t1 resume); rc=$?
  expect_code 1 "$rc" "a live agent must refuse, not offer fresh fallback"
  assert_contains "$out" "requires a stopped worker" "live resume must name the safety refusal"
  pass "fm-control: unavailable conversation differs from unsafe live resume"
}

test_relaunch_only_flags_are_rejected_on_other_verbs() {
  local dir out rc
  dir=$(new_case flags)
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  out=$(run_control "$dir" t1 exit --harness codex); rc=$?
  expect_code 1 "$rc" "--harness should not apply to exit"
  assert_contains "$out" "apply to 'relaunch' only" "the refusal should scope the flags"
  pass "fm-control: profile and note flags belong to relaunch only"
}

# --- 5. lifecycle states ----------------------------------------------------

test_already_stopped_exit_is_idempotent() {
  local dir out rc
  dir=$(new_case idempotent)
  add_task "$dir" t1 claude
  alive_as "$dir" zsh
  out=$(run_control "$dir" t1 exit); rc=$?
  expect_code 0 "$rc" "exiting an already-stopped agent should succeed"
  assert_contains "$out" "already-stopped t1" "the outcome should say it was already stopped"
  [ -z "$(literals "$dir")" ] || fail "an already-stopped agent must not be sent an exit command"
  pass "fm-control exit: an already-stopped agent is idempotent success with no bytes sent"
}

test_missing_tmux_endpoint_refuses_rather_than_claiming_a_stop() {
  local dir out rc
  dir=$(new_case gone)
  add_task "$dir" t1 claude
  : > "$dir/fake/windows"
  out=$(run_control "$dir" t1 exit); rc=$?
  # `missing` on tmux is not a finding about the endpoint. A task record carries
  # no socket identity for it, and any inventory describes only the tmux server
  # this process addresses, so a window that is merely on a server this seat
  # cannot reach is indistinguishable from one that was destroyed. exit refuses
  # rather than claim a stop it cannot see, and sends nothing to an address it
  # cannot trust. Reclaim of a destroyed endpoint is Herdr-only
  # (docs/agent-control.md "Reclaiming a task whose endpoint is gone").
  expect_code 1 "$rc" "a tmux endpoint whose absence cannot be proven must refuse"
  assert_not_contains "$out" "endpoint-gone" "exit must not report a stop it could not prove"
  [ -z "$(literals "$dir")" ] || fail "nothing may be sent into an endpoint exit cannot trust"
  pass "fm-control exit: an unprovable tmux endpoint refuses instead of claiming the agent stopped"
}

test_interrupt_refuses_when_no_agent_runs() {
  local dir out rc
  dir=$(new_case nointerrupt)
  add_task "$dir" t1 claude
  alive_as "$dir" zsh
  out=$(run_control "$dir" t1 interrupt); rc=$?
  expect_code 1 "$rc" "interrupting a stopped agent should refuse"
  assert_contains "$out" "nothing to interrupt" "the refusal should say there is no agent"
  [ -z "$(keys_sent "$dir")" ] || fail "no key should reach a stopped agent"
  pass "fm-control interrupt: refuses when no agent is running rather than keying a shell"
}

test_ambiguous_endpoint_refuses() {
  local dir out rc
  dir=$(new_case ambiguous)
  add_task "$dir" t1 claude
  alive_as "$dir" some-unrelated-process
  out=$(run_control "$dir" t1 exit); rc=$?
  expect_code 1 "$rc" "an unattributed endpoint should refuse"
  assert_contains "$out" "positively classified" "the refusal should name the missing attribution"
  [ -z "$(literals "$dir")" ] || fail "an unattributed endpoint must receive no bytes"
  pass "fm-control exit: an endpoint whose process cannot be attributed refuses"
}

test_busy_agent_is_interrupted_before_the_exit_command() {
  local dir out rc
  dir=$(new_case busy)
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  # Arm the semantic busy contract and record a busy turn, exactly as the
  # harness's own lifecycle hook would.
  gen=$("$ROOT/bin/fm-busy-event.sh" arm "$dir/home/state" t1)
  printf 'busy_gen=%s\n' "$gen" >> "$dir/home/state/t1.meta"
  out=$(run_control "$dir" t1 exit); rc=$?
  expect_code 0 "$rc" "exiting a busy agent should succeed"$'\n'"$out"
  [ "$(keys_sent "$dir")" = "Escape" ] \
    || fail "a busy agent should be interrupted once before its exit command, got: $(keys_sent "$dir")"
  [ "$(literals "$dir")" = "/exit" ] || fail "the exit command should follow the interrupt"
  pass "fm-control exit: a busy agent receives interrupt delivery before the exit command"
}

exit_picker_screen() {
  printf '%s\n' \
    'Background work is running' \
    'The following will stop when you exit:' \
    'shell · sleep 300' \
    '❯ 1. Exit and stop tasks' \
    '  2. Stay' \
    'Enter to confirm · Esc to cancel'
}

test_exit_refuses_an_open_background_picker() {
  local dir out rc
  dir=$(new_case open-picker)
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  exit_picker_screen > "$dir/fake/pane"
  out=$(run_control "$dir" t1 exit); rc=$?
  expect_code 1 "$rc" "an open exit picker should refuse"$'\n'"$out"
  assert_contains "$out" "blocked on a prompt: Claude background-task exit picker" \
    "the refusal should name the dialog"
  assert_not_contains "$out" "Esc" "the refusal must not name a dismissal key"
  [ ! -s "$dir/fake/literal" ] || fail "an open picker must not be typed into"
  [ ! -s "$dir/fake/keys" ] || fail "an open picker must receive no keys"
  pass "fm-control exit: an already-open background-task picker is not typed into"
}

# The picker may render inside submit or only on a later postcondition poll.
# The captured screen remains after process death, so success must use liveness.
test_exit_confirms_its_background_picker() {
  local dir out rc enters late
  for late in 0 3; do
    dir=$(new_case "confirm-picker-$late")
    add_task "$dir" t1 claude
    alive_as "$dir" claude
    exit_picker_screen > "$dir/fake/after-enter"
    printf '%s' "$late" > "$dir/fake/after-enter-late"
    : > "$dir/fake/confirm-exit"
    out=$(env FM_FAKE_NEVER_DIES=1 PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" \
      FM_FAKE_DIR="$dir/fake" FM_CONTROL_POLL=0.01 FM_CONTROL_EXIT_WAIT=0.1 \
      "$CONTROL" t1 exit 2>&1); rc=$?
    expect_code 0 "$rc" "exit should confirm its background picker (delay $late)"$'\n'"$out"
    assert_contains "$out" 'stopped t1 harness=claude' "exit must verify the stopped agent"
    [ "$(literals "$dir")" = /exit ] || fail "exit must type its command once"
    enters=$(grep -c '^Enter$' "$dir/fake/keys" || true)
    [ "$enters" -eq 2 ] || fail "expected submission plus one confirmation, got $enters"
  done
  pass "fm-control exit: confirms its immediate or delayed background-task picker once"
}

test_exit_does_not_repeat_confirmation_or_confirm_other_screens() {
  local dir out rc enters screen expected
  for screen in stuck foreign trust imports bypass stay; do
    dir=$(new_case "no-confirm-$screen")
    if [ "$screen" = foreign ]; then
      add_task "$dir" t1 codex
      alive_as "$dir" codex
    else
      add_task "$dir" t1 claude
      alive_as "$dir" claude
    fi
    case "$screen" in
      stuck|foreign) exit_picker_screen ;;
      trust) printf '%s\n' 'Quick safety check: Is this a project you created or one you trust?' '❯ 2. No, exit' 'Enter to confirm · Esc to cancel' ;;
      imports) printf '%s\n' 'Allow external CLAUDE.md file imports?' '❯ 2. No, disable external imports' 'Enter to confirm · Esc to cancel' ;;
      bypass) printf '%s\n' 'Bypass Permissions mode' '❯ 2. No, exit' 'Enter to confirm · Esc to cancel' ;;
      stay) exit_picker_screen | sed 's/❯ 1\./  1./;s/  2\. Stay/❯ 2. Stay/' ;;
    esac > "$dir/fake/after-enter"
    out=$(env FM_FAKE_NEVER_DIES=1 PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" \
      FM_FAKE_DIR="$dir/fake" FM_CONTROL_POLL=0.01 FM_CONTROL_EXIT_WAIT=0.05 \
      FM_CONTROL_EXIT_RETRIES=1 "$CONTROL" t1 exit 2>&1); rc=$?
    expect_code 1 "$rc" "a $screen screen must not claim a stop"$'\n'"$out"
    expected=1
    [ "$screen" != stuck ] || expected=2
    enters=$(grep -c '^Enter$' "$dir/fake/keys" || true)
    [ "$enters" -eq "$expected" ] || fail "$screen expected $expected Enter presses, got $enters"
  done
  pass "fm-control exit: never repeats confirmation or confirms another harness, dialog, or selection"
}

test_idle_agent_is_not_interrupted() {
  local dir out rc gen
  dir=$(new_case idle)
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  gen=$("$ROOT/bin/fm-busy-event.sh" arm "$dir/home/state" t1 --state idle --source fm-spawn --event seed)
  printf 'busy_gen=%s\n' "$gen" >> "$dir/home/state/t1.meta"
  out=$(run_control "$dir" t1 exit); rc=$?
  expect_code 0 "$rc" "exiting an idle agent should succeed"$'\n'"$out"
  [ -z "$(keys_sent "$dir")" ] \
    || fail "an idle agent needs no interrupt, got keys: $(keys_sent "$dir")"
  [ "$(literals "$dir")" = "/exit" ] || fail "the exit command should still be sent"
  pass "fm-control exit: an idle agent goes straight to its exit command"
}

test_exit_drops_meta_busy_gen_with_the_sidecar() {
  local dir out rc gen changed
  dir=$(new_case codex-retire)
  add_task "$dir" t1 codex
  alive_as "$dir" codex
  gen=$("$ROOT/bin/fm-busy-event.sh" arm "$dir/home/state" t1)
  printf 'busy_gen=%s\n' "$gen" >> "$dir/home/state/t1.meta"
  grep -v '^busy_gen=' "$dir/home/state/t1.meta" > "$dir/expected.meta"
  out=$(run_control "$dir" t1 exit); rc=$?
  expect_code 0 "$rc" "exiting a codex agent should succeed"$'\n'"$out"
  [ ! -e "$dir/home/state/t1.busy-gen" ] && [ ! -e "$dir/home/state/t1.busy-state" ] \
    || fail "exit should retire the busy sidecar and record"
  changed=$(diff "$dir/expected.meta" "$dir/home/state/t1.meta") \
    || fail "exit should drop only busy_gen from the task record:"$'\n'"$changed"
  pass "fm-control exit: retiring a codex incarnation drops busy_gen with the sidecar"
}

test_interrupt_without_acknowledgement_preserves_busy_state() {
  local dir gen before after out rc
  dir=$(new_case unconfirmed)
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  gen=$("$ROOT/bin/fm-busy-event.sh" arm "$dir/home/state" t1)
  printf 'busy_gen=%s\n' "$gen" >> "$dir/home/state/t1.meta"
  before=$(cat "$dir/home/state/t1.busy-state")
  out=$(run_control "$dir" t1 interrupt); rc=$?
  expect_code 0 "$rc" "an interrupt without acknowledgement should still deliver"$'\n'"$out"
  after=$(cat "$dir/home/state/t1.busy-state")
  grep -q "^busy_gen=$gen$" "$dir/home/state/t1.meta" \
    || fail "an interrupt must leave the task record's busy_gen in place"
  [ "$after" = "$before" ] || fail "an unconfirmed interrupt must preserve adapter-owned busy state"
  assert_contains "$out" "verified=agent-alive cancel=unconfirmed" \
    "the result should distinguish delivery proof from unconfirmed cancellation"
  assert_not_contains "$out" "cancel=confirmed" \
    "an adapter without acknowledgement must not report cancellation"
  pass "fm-control interrupt: unconfirmed delivery preserves observed busy state"
}

test_muse_interrupt_confirms_adapter_acknowledgement() {
  local dir root log out rc
  dir=$(new_case confirmed)
  add_task "$dir" t1 muse
  alive_as "$dir" muse
  root="$dir/muse-sessions"
  log="$root/2026/08/08/session-1/session.jsonl"
  mkdir -p "$(dirname "$log")"
  printf '%s\n' \
    "{\"schema_version\":1,\"payload_type\":\"runtime.session.metadata\",\"payload\":{\"kind\":\"metadata\",\"record\":{\"workspace_root\":\"$dir/wt-t1\"}}}" \
    '{"schema_version":1,"payload_type":"runtime.session","payload":{"kind":"run","run_id":"run-1","event":{"kind":"started","prompt":"work"}}}' > "$log"
  printf 'sessions_root=%s\nworkspace_root=%s\nbinding_id=test\n' \
    "$root" "$dir/wt-t1" > "$dir/home/state/t1.muse-session"
  out=$(FM_FAKE_MUSE_LOG="$log" run_control "$dir" t1 interrupt); rc=$?
  expect_code 0 "$rc" "muse interrupt should observe its adapter acknowledgement"$'\n'"$out"
  assert_contains "$out" "verified=agent-alive cancel=confirmed" \
    "the result should report muse's cancelled terminal acknowledgement"
  pass "fm-control interrupt: muse confirms cancellation from its session log"
}

test_interrupt_revalidates_agent_after_acknowledgement_wait() {
  local dir root log out rc
  dir=$(new_case ack-race)
  add_task "$dir" t1 muse
  alive_as "$dir" muse
  root="$dir/muse-sessions"
  log="$root/2026/08/08/session-1/session.jsonl"
  mkdir -p "$(dirname "$log")"
  printf '%s\n' \
    "{\"schema_version\":1,\"payload_type\":\"runtime.session.metadata\",\"payload\":{\"kind\":\"metadata\",\"record\":{\"workspace_root\":\"$dir/wt-t1\"}}}" \
    '{"schema_version":1,"payload_type":"runtime.session","payload":{"kind":"run","run_id":"run-1","event":{"kind":"started","prompt":"work"}}}' > "$log"
  printf 'sessions_root=%s\nworkspace_root=%s\nbinding_id=test\n' \
    "$root" "$dir/wt-t1" > "$dir/home/state/t1.muse-session"
  out=$(FM_FAKE_MUSE_LOG="$log" FM_FAKE_MUSE_DISAPPEAR_BEFORE_ACK=1 \
    run_control "$dir" t1 interrupt); rc=$?
  expect_code 1 "$rc" "interrupt should fail when the agent stops during acknowledgement polling"
  assert_contains "$out" "agent is 'dead' after its interrupt key" \
    "the final postcondition should observe the agent after acknowledgement polling"
  assert_not_contains "$out" "interrupt-delivered" \
    "a stale pre-wait liveness proof must not be published"
  pass "fm-control interrupt: postconditions are revalidated after acknowledgement polling"
}

test_exit_accepts_agent_stopped_by_busy_interrupt() {
  local dir out rc gen
  dir=$(new_case interrupt-stops)
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  gen=$("$ROOT/bin/fm-busy-event.sh" arm "$dir/home/state" t1)
  printf 'busy_gen=%s\n' "$gen" >> "$dir/home/state/t1.meta"
  out=$(FM_FAKE_INTERRUPT_STOPS_AGENT=1 run_control "$dir" t1 exit); rc=$?
  expect_code 0 "$rc" "exit should accept a busy agent stopped by interrupt"$'\n'"$out"
  assert_contains "$out" "stopped t1 harness=claude" \
    "the authoritative gone-state should complete exit successfully"
  [ "$(keys_sent "$dir")" = Escape ] \
    || fail "exit should deliver the busy agent's interrupt sequence"
  [ -z "$(literals "$dir")" ] \
    || fail "exit should not type a command after interrupt already stopped the agent"
  [ ! -e "$dir/home/state/t1.busy-gen" ] && [ ! -e "$dir/home/state/t1.busy-state" ] \
    || fail "exit should retire busy wiring for an agent stopped by interrupt"
  pass "fm-control exit: an interrupt-stopped agent satisfies the gone-state postcondition"
}

test_agent_that_does_not_stop_fails_closed() {
  local dir out rc gen
  dir=$(new_case stubborn)
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  gen=$("$ROOT/bin/fm-busy-event.sh" arm "$dir/home/state" t1)
  printf 'busy_gen=%s\n' "$gen" >> "$dir/home/state/t1.meta"
  out=$(env FM_FAKE_NEVER_DIES=1 PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" \
    FM_FAKE_DIR="$dir/fake" FM_CONTROL_POLL=0.01 FM_CONTROL_EXIT_WAIT=0.05 \
    "$CONTROL" t1 exit 2>&1); rc=$?
  expect_code 1 "$rc" "an agent that ignores its exit command should fail closed"
  assert_contains "$out" "did not stop" "the failure should say the agent did not stop"
  assert_contains "$out" "exit-delivered t1 interrupt=delivered verified=agent-alive cancel=unconfirmed exit-command=delivered agent-state=alive exit=unconfirmed" \
    "the failure should distinguish delivered lifecycle input from the unconfirmed exit"
  assert_not_contains "$out" "nothing was changed" \
    "the failure must not deny the lifecycle input that was delivered"
  [ "$(keys_sent "$dir")" = Escape ] \
    || fail "a stubborn busy agent should receive its interrupt sequence"
  [ "$(literals "$dir")" = /exit ] \
    || fail "a stubborn busy agent should receive its exit command"
  grep -q "^busy_gen=$gen$" "$dir/home/state/t1.meta" \
    || fail "a failed exit must leave busy_gen in the task record"
  pass "fm-control exit: a stubborn agent reports delivered input and an unconfirmed exit"
}

test_grok_interrupt_without_acknowledgement_reports_unconfirmed() {
  local dir out rc
  dir=$(new_case nosettle)
  add_task "$dir" t1 grok
  alive_as "$dir" grok
  printf '╭────╮\n│    │\n╰────╯\n Ctrl+c:cancel\n' > "$dir/fake/pane"
  out=$(run_control "$dir" t1 interrupt); rc=$?
  expect_code 0 "$rc" "grok interrupt delivery should not depend on inferred cancellation"$'\n'"$out"
  assert_contains "$out" "verified=agent-alive cancel=unconfirmed" \
    "a rendered busy hint is not a cancellation acknowledgement"
  pass "fm-control interrupt: grok reports delivery without claiming cancellation"
}

test_grok_idle_footer_does_not_confirm_cancellation() {
  local dir out rc
  dir=$(new_case settles)
  add_task "$dir" t1 grok
  alive_as "$dir" grok
  printf '╭────╮\n│    │\n╰────╯\n Shift+Tab:mode │ Ctrl+.:shortcuts\n' > "$dir/fake/pane"
  out=$(run_control "$dir" t1 interrupt); rc=$?
  expect_code 0 "$rc" "grok interrupt delivery should succeed"$'\n'"$out"
  assert_contains "$out" "verified=agent-alive cancel=unconfirmed" \
    "an idle footer is not an explicit cancellation acknowledgement"
  [ "$(keys_sent "$dir")" = "C-c" ] || fail "grok should receive C-c, got: $(keys_sent "$dir")"
  pass "fm-control interrupt: grok's idle footer does not confirm cancellation"
}

# --- 6. marker non-regression -----------------------------------------------

test_secondmate_control_command_carries_no_marker() {
  local dir out rc typed home
  dir=$(new_case sm-marker)
  home="$dir/home"
  add_task "$dir" domain claude secondmate
  # A secondmate's worktree IS its home; give it the marker its records need.
  printf '%s\n' domain > "$dir/wt-domain/.fm-secondmate-home"
  alive_as "$dir" claude
  out=$(run_control "$dir" domain exit); rc=$?
  expect_code 0 "$rc" "exiting a secondmate's agent should succeed"$'\n'"$out"
  typed=$(literals "$dir")
  [ "$typed" = "/exit" ] \
    || fail "a secondmate control command must be the bare exit command, got: $typed"
  case "$typed" in
    *"$FM_FROMFIRST_MARK"*) fail "a control command must never carry the from-firstmate marker" ;;
  esac
  case "$typed" in
    *corr=*) fail "a control command must never carry a pending-reply correlation id" ;;
  esac
  [ -z "$(find "$home/state/pending-replies" -type f 2>/dev/null | head -n 1)" ] \
    || fail "a control command must not open a pending-reply expectation"
  pass "fm-control: a lifecycle command to a secondmate is unmarked and opens no reply expectation"
}

test_fm_send_still_marks_the_same_secondmate_task() {
  local dir log out rc
  dir=$(new_case sm-send)
  add_task "$dir" domain claude secondmate
  log="$dir/fake/sendlog"
  : > "$log"
  out=$(env PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" FM_FAKE_DIR="$dir/fake" \
    FM_SEND_SETTLE=0 FM_ROOT_OVERRIDE="$dir/home" \
    "$SEND" domain "audit the build" 2>&1); rc=$?
  expect_code 0 "$rc" "fm-send to a secondmate should still succeed"$'\n'"$out"
  # The marked steer rides fm-send's durable inbox plane; only the doorbell is
  # typed, so the marker is asserted on the recorded body.
  case "$(bash -c '. "$1"; fm_task_inbox_body "$2"' _ "$ROOT/bin/fm-task-inbox-lib.sh" \
    "$dir/home/state/domain.inbox/001.msg")" in
    "$FM_FROMFIRST_MARK"*) : ;;
    *) fail "fm-send must still mark a kind=secondmate target: $(literals "$dir")" ;;
  esac
  pass "fm-control's arrival leaves fm-send's from-firstmate marking untouched"
}

# Only an adapter whose runtime records an exact per-pane agent session has a
# relaunch resume form, and only a reference its OWN agent reported may be
# handed to it: resuming another adapter's reference would inject that agent's
# conversation into this launch. Every other pair must print nothing so the
# relaunch stays a fresh session exactly as it does today.
test_relaunch_resume_flag_is_per_adapter_and_reference_owner() {
  local got harness label want
  # (harness | registered agent label | expected flag) lines, written out
  # independently of the implementation.
  local cases='pi|pi|--session
pi-signed|pi|--session
pi||
pi-signed||
pi|codex|
pi-signed|claude|
claude|claude|
codex|codex|
opencode|opencode|
omp|omp|
grok|grok|
kimi|kimi|
cursor|cursor|
muse|muse|
rovo|rovo|
agy|agy|'
  while IFS='|' read -r harness label want; do
    [ -n "$harness" ] || continue
    got=$(fm_control_relaunch_resume_flag "$harness" "$label") \
      || fail "the resume-flag lookup must never fail; it did for '$harness'/'$label'"
    [ "$got" = "$want" ] \
      || fail "$harness with a '$label' registration should print '$want', got '$got'"
  done <<EOF
$cases
EOF
  pass "fm-control-lib: only a runtime's own recorded session has a relaunch resume form"
}


# Deliberate parking uses only fixture records and the inert tmux CLI above.
# The clock is fixed so the 1799/1800 boundary is independent of machine load.
captain_wait_fixture() {
  local dir=$1 gen
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  gen=$("$ROOT/bin/fm-busy-event.sh" arm "$dir/home/state" t1 --state idle --source fm-spawn --event seed)
  printf 'busy_gen=%s\n' "$gen" >> "$dir/home/state/t1.meta"
  printf 'needs-decision [key=choice]: choose\npaused [key=choice] [wait=captain]: captain review\n' > "$dir/home/state/t1.status"
  printf '10000\n' > "$dir/fake/clock"
  cat > "$dir/fakebin/date" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = +%s ]; then cat "$FM_FAKE_DIR/clock"; else exec /bin/date "$@"; fi
SH
  chmod +x "$dir/fakebin/date"
}

test_board_author_never_parks_or_exits() {
  local dir out rc=0
  dir=$(new_case board-author)
  captain_wait_fixture "$dir"
  out=$(run_control "$dir" t1 exit --captain-wait) || fail "board initial observation: $out"
  mkdir -p "$dir/home/state/procevent"
  printf 'adapter=lavish\nowner_task=t1\nargv:\n%s\npoll\n%s\n' \
    "$ROOT/bin/fm-procevent-lavish.sh" "$dir/board.html" > "$dir/home/state/procevent/lavish-test.source"
  printf '11800\n' > "$dir/fake/clock"
  out=$(run_control "$dir" t1 exit --captain-wait) || fail "board parking guard: $out"
  [ ! -s "$dir/fake/literal" ] || fail 'captain-wait exited board author'
  [ ! -e "$dir/home/state/t1.captain-wait" ] || fail 'board retained stale parking observation'
  out=$(run_control "$dir" t1 exit) || rc=$?
  [ "$rc" != 0 ] || fail 'ordinary exit stopped board author'
  [ ! -s "$dir/fake/literal" ] || fail 'exit typed into board author pane'
  alive_as "$dir" zsh
  out=$(run_control "$dir" t1 exit) || fail "stopped board author blocked recovery's no-op exit: $out"
  assert_contains "$out" already-stopped 'stopped author was not idempotent'
  alive_as "$dir" claude
  rm "$dir/home/state/procevent/lavish-test.source"
  out=$(run_control "$dir" t1 exit) || fail "finished board could not exit: $out"
  [ "$(literals "$dir")" = /exit ] || fail 'finished board author did not exit'
  pass 'board author remains resident until review registration is retired'
}

test_pressure_exit_requires_evidence_and_oldest_idle_author() (
  local dir out rc gen task
  dir=$(new_case board-pressure)
  export FM_PROCEVENT_CLAIM_ROOT="$dir/claims" LAVISH_AXI_STATE_DIR="$dir/lavish"
  export FM_RESOURCE_CONFIG="$dir/pressure-config.json"
  mkdir -p "$dir/lavish" "$dir/home/state/procevent"
  for task in t1 t2; do
    add_task "$dir" "$task" claude
    gen=$("$ROOT/bin/fm-busy-event.sh" arm "$dir/home/state" "$task" --state idle --source fm-spawn --event seed)
    printf 'busy_gen=%s\n' "$gen" >> "$dir/home/state/$task.meta"
    printf 'adapter=lavish\nowner_task=%s\nargv:\n%s\npoll\n%s\n' \
      "$task" "$ROOT/bin/fm-procevent-lavish.sh" "$dir/$task.html" > "$dir/home/state/procevent/lavish-$task.source"
  done
  printf 'fm-t1\nfm-t2\n' > "$dir/fake/windows"
  alive_as "$dir" claude
  # Fixture timestamps use actual valid busy records, then distinguish the two
  # idle transitions. Pressure samples bind to this test host's boot and uptime.
  sed -i.bak 's/ ts=[0-9]*/ ts=10000/' "$dir/home/state/t1.busy-state"
  sed -i.bak 's/ ts=[0-9]*/ ts=20000/' "$dir/home/state/t2.busy-state"
  write_pressure_sample() {
    python3 - "$ROOT/bin" "$dir" "$1" "${2:-0}" <<'PY'
import json, pathlib, sys, time
sys.dont_write_bytecode = True
sys.path.insert(0, sys.argv[1])
from fm_resource import boot_id, uptime
directory = pathlib.Path(sys.argv[2])
config = dict(schemaVersion=1, stateDirectory=str(directory / "budget"),
              socketPath="/tmp/fm-board-fixture.sock", monitorPath=str(directory / "monitor.json"))
(directory / "pressure-config.json").write_text(json.dumps(config))
sample = dict(schemaVersion=1, lifecycle="running", bootSessionUUID=boot_id(),
              timestamp=time.time()-int(sys.argv[4]), uptimeSeconds=uptime()-int(sys.argv[4]),
              unavailable=[], memory=dict(pressure=sys.argv[3]), thermalState="nominal")
(directory / "monitor.json").write_text(json.dumps(sample))
PY
  }
  write_pressure_sample normal
  rc=0; out=$(run_control "$dir" t1 exit --machine-pressure) || rc=$?
  [ "$rc" != 0 ] && [ ! -s "$dir/fake/literal" ] || fail 'normal machine allowed pressure exit'
  write_pressure_sample warning 20
  rc=0; out=$(run_control "$dir" t1 exit --machine-pressure) || rc=$?
  [ "$rc" != 0 ] && [ ! -s "$dir/fake/literal" ] || fail 'stale pressure allowed exit'
  write_pressure_sample warning
  rc=0; out=$(run_control "$dir" t2 exit --machine-pressure) || rc=$?
  [ "$rc" != 0 ] && [ ! -s "$dir/fake/literal" ] || fail 'newer idle author exited before older one'
  write_pressure_sample warning
  printf 'board_pressure_closed_at=1\n' >> "$dir/home/state/t1.meta"
  out=$(run_control "$dir" t1 exit --machine-pressure) || fail "oldest pressure exit failed: $out"
  [ "$(literals "$dir")" = /exit ] || fail 'eligible pressure exit not sent'
  grep -q '^board_pressure_closed_at=[0-9]' "$dir/home/state/t1.meta" || fail 'pressure closure not recorded for resume'
  [ "$(grep -c '^board_pressure_closed_at=' "$dir/home/state/t1.meta")" = 1 ] || fail 'pressure exit duplicated its resume marker'
  ! grep -q '^board_pressure_closed_at=1$' "$dir/home/state/t1.meta" || fail 'pressure exit retained an earlier closure timestamp'
  [ -f "$dir/home/state/procevent/lavish-t1.source" ] || fail 'pressure exit retired the answer listener'
  pass 'pressure exception requires current pressure, oldest idle author, and records resume intent'
)

test_captain_wait_parking_boundary_and_guards() {
  local dir out record variant gen
  dir=$(new_case captain-boundary)
  captain_wait_fixture "$dir"
  record="$dir/home/state/t1.captain-wait"
  out=$(run_control "$dir" t1 exit --captain-wait) || fail "initial observation: $out"
  [ ! -s "$dir/fake/literal" ] || fail 'initial observation exited worker'
  printf '11799\n' > "$dir/fake/clock"
  out=$(run_control "$dir" t1 exit --captain-wait) || fail "early observation: $out"
  [ ! -s "$dir/fake/literal" ] || fail 'parked before 30 minutes'
  printf '11800\n' > "$dir/fake/clock"
  out=$(run_control "$dir" t1 exit --captain-wait) || fail "due park: $out"
  [ "$(literals "$dir")" = /exit ] || fail 'did not exit exactly once at 30 minutes'
  [ "$(jq -r .phase "$record")" = parked ] || fail 'park journal not durable'
  [ -d "$dir/wt-t1" ] && [ -f "$dir/home/state/t1.meta" ] || fail 'parking removed task or copy'
  out=$(run_control "$dir" t1 exit --captain-wait) || fail "replayed park: $out"
  [ "$(literals "$dir")" = /exit ] || fail 'park retry exited twice'
  for variant in busy unknown firstmate secondmate generation resumed resolved; do
    dir=$(new_case "captain-$variant")
    captain_wait_fixture "$dir"
    out=$(run_control "$dir" t1 exit --captain-wait) || fail "$variant observe: $out"
    printf '11800\n' > "$dir/fake/clock"
    case "$variant" in
      busy|unknown)
        "$ROOT/bin/fm-busy-event.sh" apply "$dir/home/state" t1 "$variant" --current-gen --source fm-recovery --event changed >/dev/null ;;
      firstmate) printf 'needs-decision [key=choice]: firstmate answer owed\n' > "$dir/home/state/t1.status" ;;
      secondmate) sed -i.bak 's/kind=ship/kind=secondmate/' "$dir/home/state/t1.meta" ;;
      generation)
        gen=$("$ROOT/bin/fm-busy-event.sh" arm "$dir/home/state" t1 --state idle --source fm-spawn --event seed)
        sed -i.bak "s/^busy_gen=.*/busy_gen=$gen/" "$dir/home/state/t1.meta" ;;
      resumed)
        "$ROOT/bin/fm-busy-event.sh" apply "$dir/home/state" t1 busy --current-gen --source fm-recovery --event begin >/dev/null
        "$ROOT/bin/fm-busy-event.sh" apply "$dir/home/state" t1 idle --current-gen --source fm-recovery --event end >/dev/null ;;
      resolved) printf 'resolved [key=choice]: use option B\n' >> "$dir/home/state/t1.status" ;;
    esac
    out=$(run_control "$dir" t1 exit --captain-wait) || fail "$variant guarded observation: $out"
    [ ! -s "$dir/fake/literal" ] || fail "parked $variant worker"
  done
  pass 'captain parking: 1800s boundary, preserved work, and busy/unknown/owner/generation/answer guards'
}

test_captain_wait_direct_hold_with_other_question() {
  local dir out
  dir=$(new_case captain-direct-question)
  mkdir -p "$dir/hold-bin" "$dir/state"
  cat > "$dir/hold-bin/fm-captain-hold.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' 't1#hold-occurrence'
SH
  chmod +x "$dir/hold-bin/fm-captain-hold.sh"
  printf 'needs-decision [key=other]: firstmate answer owed\n' > "$dir/state/t1.status"
  if out=$(STATE="$dir/state" SCRIPT_DIR="$dir/hold-bin" bash -c '
    . "$1/bin/fm-classify-lib.sh"
    . "$1/bin/fm-captain-wait-lib.sh"
    fm_captain_wait_decision t1
  ' _ "$ROOT"); then
    fail "direct hold accepted an unrelated open question: $out"
  fi
  printf 'resolved [key=other]: answered\n' >> "$dir/state/t1.status"
  out=$(STATE="$dir/state" SCRIPT_DIR="$dir/hold-bin" bash -c '
    . "$1/bin/fm-classify-lib.sh"
    . "$1/bin/fm-captain-wait-lib.sh"
    fm_captain_wait_decision t1
  ' _ "$ROOT") || fail 'direct hold rejected after the other question was answered'
  [ "$(printf '%s' "$out" | jq -r .identity)" = 't1#hold-occurrence' ] || fail 'direct hold lost occurrence identity'
  pass 'direct captain hold excludes another unanswered question'
}

test_captain_wait_rechecks_before_exit_submission() {
  local dir out variant
  for variant in busy answer; do
    dir=$(new_case "captain-race-$variant")
    captain_wait_fixture "$dir"
    out=$(run_control "$dir" t1 exit --captain-wait) || fail "$variant observe: $out"
    printf '11800\n' > "$dir/fake/clock"
    if [ "$variant" = busy ]; then
      printf '%q apply %q t1 busy --current-gen --source fm-recovery --event begin\n' \
        "$ROOT/bin/fm-busy-event.sh" "$dir/home/state" > "$dir/fake/on-capture"
    else
      printf 'printf %q >> %q\n' 'resolved [key=choice]: answer during capture\n' \
        "$dir/home/state/t1.status" > "$dir/fake/on-capture"
    fi
    run_control "$dir" t1 exit --captain-wait >/dev/null 2>&1 || true
    [ ! -s "$dir/fake/literal" ] || fail "$variant change during composer inspection still exited worker"
    [ -z "$(keys_sent "$dir")" ] || fail "$variant race interrupted worker"
  done
  pass 'captain parking rechecks decision and busy state immediately before exit submission'
}

# Use the production policy entry point with inert lifecycle functions. The
# executable exit above supplied the journal; no real lifecycle can run here.
captain_wait_resume_policy() (
  local dir=$1
  SCRIPT_DIR="$ROOT/bin"
  STATE="$dir/home/state"
  export FM_HOME="$dir/home"
  CONFIG="$dir/home/config" FM_WORKER_ACCOUNT_FAILOVER_FILE=claude-failover
  ID=t1 META="$STATE/t1.meta" KIND=ship VERB=relaunch
  . "$ROOT/bin/fm-classify-lib.sh"
  . "$ROOT/bin/fm-busy-lib.sh"
  . "$ROOT/bin/fm-captain-wait-lib.sh"
  agent_state() { printf dead; }
  do_resume() {
    [ ! -f "$dir/fake/resume-refused" ] || return 1
    [ -f "$dir/fake/native-resume" ] || return 3
    printf 'resumed\n' >> "$dir/fake/resume-calls"
    printf 'replacement\n' > "$STATE/t1.busy-gen"
  }
  do_relaunch() {
    printf '%s\n' "$NOTE" >> "$dir/fake/relaunch-notes"
    if [ -f "$dir/fake/interrupt-launch" ]; then exit 77; fi
    printf 'replacement\n' > "$STATE/t1.busy-gen"
  }
  if [ -f "$dir/fake/native-resume" ]; then
    SCRIPT_DIR="$dir/send"
    mkdir -p "$SCRIPT_DIR"
    export FM_WAIT_TEST_DELIVERY="$dir/fake/answer-delivered"
    cat > "$SCRIPT_DIR/fm-send.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_WAIT_TEST_DELIVERY"
SH
    chmod +x "$SCRIPT_DIR/fm-send.sh"
  fi
  fm_captain_wait_control
)

test_captain_wait_answer_binding_and_interruption() {
  local dir variant out record
  for variant in answer native refused wrong-key new-wait replacement truncation interrupt; do
    dir=$(new_case "captain-answer-$variant")
    captain_wait_fixture "$dir"
    out=$(run_control "$dir" t1 exit --captain-wait) || fail "$variant observe: $out"
    printf '11800\n' > "$dir/fake/clock"
    out=$(run_control "$dir" t1 exit --captain-wait) || fail "$variant park: $out"
    record="$dir/home/state/t1.captain-wait"
    case "$variant" in
      wrong-key) printf 'resolved [key=other]: not this answer\n' >> "$dir/home/state/t1.status" ;;
      truncation) printf 'resolved [key=choice]: truncated record\n' > "$dir/home/state/t1.status" ;;
      *) printf 'resolved [key=choice]: use option B exactly\n' >> "$dir/home/state/t1.status" ;;
    esac
    case "$variant" in
      new-wait) printf 'paused [key=choice] [wait=captain]: new occurrence\n' >> "$dir/home/state/t1.status" ;;
      replacement) printf 'replacement\n' > "$dir/home/state/t1.busy-gen" ;;
      interrupt) touch "$dir/fake/interrupt-launch" ;;
      native) touch "$dir/fake/native-resume" ;;
      refused) touch "$dir/fake/resume-refused" ;;
    esac
    if ! captain_wait_resume_policy "$dir"; then
      case "$variant" in refused|interrupt|new-wait|truncation) ;; *) fail "$variant resume failed" ;; esac
    fi
    captain_wait_resume_policy "$dir" || fail "$variant replay failed"
    case "$variant" in
      native)
        [ "$(wc -l < "$dir/fake/resume-calls" | tr -d ' ')" = 1 ] || fail 'native session resumed more than once'
        assert_grep 'use option B exactly' "$dir/fake/answer-delivered" 'answer was not delivered after native resume'
        [ ! -e "$dir/fake/relaunch-notes" ] || fail 'native resume also started a fresh agent'
        ;;
      answer|interrupt)
        [ "$(grep -c '^Resume this task' "$dir/fake/relaunch-notes")" = 1 ] || fail "$variant launched more than once"
        assert_grep 'use option B exactly' "$dir/fake/relaunch-notes" 'answer absent from resume note'
        [ "$(jq -r .answer "$record")" = 'resolved [key=choice]: use option B exactly' ] || fail 'answer not saved before launch'
        assert_grep 'saved conversation unavailable; falling back' "$dir/home/state/t1.status" 'fresh fallback was not reported'
        ;;
      *) [ ! -e "$dir/fake/relaunch-notes" ] || fail "$variant launched wrong decision/incarnation" ;;
    esac
  done
  pass 'captain parking: resume first, explicit unavailable fallback, safe refusals and exactly-once answer'
}

worker_limits_fixture() {
  captain_wait_fixture "$1"
  printf 'spawn_gen=launch-one\n' >> "$1/home/state/t1.meta"
  printf 'paused [key=choice] [at=10000]: waiting for external review\n' > "$1/home/state/t1.status"
  cat > "$1/fakebin/crew-state" <<'SH'
#!/usr/bin/env bash
if [ -f "$FM_FAKE_DIR/crew-state" ]; then cat "$FM_FAKE_DIR/crew-state"; else
  printf 'state: paused · source: status-log · waiting for external review\n'
fi
SH
  chmod +x "$1/fakebin/crew-state"
}

run_limits() {
  local dir=$1; shift
  FM_CREW_STATE_BIN="$dir/fakebin/crew-state" run_control "$dir" t1 "$@" --worker-limits
}

test_worker_wait_limit() {
  local dir variant out record gen due
  for variant in external captain captain-unknown firstmate unarmed busy generation running resolved board; do
    dir=$(new_case "limit-$variant")
    worker_limits_fixture "$dir"
    due=96400
    case "$variant" in
      captain)
        printf 'paused [key=choice] [wait=captain] [at=10000]: review\n' > "$dir/home/state/t1.status"
        due=11800
        ;;
      captain-unknown)
        printf 'paused [key=choice] [wait=captain] [at=10000]: review\n' > "$dir/home/state/t1.status"
        rm "$dir/home/state/t1.busy-gen" "$dir/home/state/t1.busy-state"
        ;;
      firstmate) printf 'needs-decision [key=choice] [at=10000]: choose\n' > "$dir/home/state/t1.status" ;;
      unarmed) rm "$dir/home/state/t1.busy-gen" "$dir/home/state/t1.busy-state" ;;
      generation) due=136400 ;;
      board)
        mkdir -p "$dir/home/state/procevent"
        printf 'adapter=lavish\nowner_task=t1\nargv:\n%s\npoll\n%s\n' "$ROOT/bin/fm-procevent-lavish.sh" "$dir/board.html" > "$dir/home/state/procevent/lavish-limit.source" ;;
    esac
    out=$(run_limits "$dir" exit) || fail "$variant observation: $out"
    case "$variant" in
      busy)
        "$ROOT/bin/fm-busy-event.sh" apply "$dir/home/state" t1 busy --current-gen --source fm-recovery --event begin >/dev/null ;;
      generation)
        # A replacement launched long after the declaration starts its own clock.
        printf '50000\n' > "$dir/fake/clock"
        gen=$("$ROOT/bin/fm-busy-event.sh" arm "$dir/home/state" t1 --state idle --source fm-spawn --event seed)
        sed -i.bak "s/^busy_gen=.*/busy_gen=$gen/" "$dir/home/state/t1.meta"
        out=$(run_limits "$dir" exit) || fail "replacement observation: $out"
        ;;
    esac
    printf '%s\n' "$((due - 1))" > "$dir/fake/clock"
    out=$(run_limits "$dir" exit) || fail "$variant early: $out"
    [ ! -s "$dir/fake/literal" ] || fail "$variant exited before its bound"
    case "$variant" in
      running) printf 'state: working · source: run-step · validating\n' > "$dir/fake/crew-state" ;;
      resolved) printf 'resolved [key=choice]: review complete\n' >> "$dir/home/state/t1.status" ;;
    esac
    printf '%s\n' "$due" > "$dir/fake/clock"
    out=$(run_limits "$dir" exit) || fail "$variant due: $out"
    if [ "$variant" = busy ]; then
      [ ! -s "$dir/fake/literal" ] && [ -z "$(keys_sent "$dir")" ] || fail 'busy waiting worker was interrupted or exited'
      # Its turn ends; that activity never restarted the wait, so it parks now.
      "$ROOT/bin/fm-busy-event.sh" apply "$dir/home/state" t1 idle --current-gen --source fm-recovery --event end >/dev/null
      printf '%s\n' "$((due + 1))" > "$dir/fake/clock"
      out=$(run_limits "$dir" exit) || fail "busy turn end: $out"
    fi
    case "$variant" in
      running|resolved|board)
        [ ! -s "$dir/fake/literal" ] || fail "$variant worker exited"
        ;;
      *)
        [ "$(literals "$dir")" = /exit ] || fail "$variant did not exit at its bound: $out"
        case "$variant" in
          unarmed|captain-unknown) [ "$(keys_sent "$dir")" = Escape ] || fail "$variant unknown state was not interrupted first" ;;
          *) [ -z "$(keys_sent "$dir")" ] || fail "$variant idle worker was interrupted" ;;
        esac
        record="$dir/home/state/t1.captain-wait"
        [ "$(jq -r .phase "$record")" = parked ] || fail "$variant was not parked"
        [ -d "$dir/wt-t1" ] && [ -f "$dir/home/state/t1.meta" ] || fail 'lost task or copy'
        out=$(run_limits "$dir" relaunch) || fail "$variant replay: $out"
        [ "$(wc -l < "$dir/home/state/.wake-queue" | tr -d ' ')" = 1 ] || fail "$variant notice repeated"
        if [ "$variant" = captain ]; then
          assert_grep 'its 1800s bound' "$dir/home/state/.wake-queue" 'captain parking did not name its bound'
        else
          assert_grep 'its 86400s bound' "$dir/home/state/.wake-queue" "$variant parking did not name its bound"
        fi
        printf 'resolved [key=choice]: review complete\n' >> "$dir/home/state/t1.status"
        WORKER_LIMITS=1 captain_wait_resume_policy "$dir" || fail "$variant did not resume"
        assert_grep 'review complete' "$dir/fake/relaunch-notes" 'wait resolution absent from relaunch'
        ;;
    esac
  done
  pass 'worker waits: 30m idle captain and 24h other bounds, unknown state interrupted first, busy waits deferred, replacement clock, active-run and board guards, resume and one notice'
}

test_worker_wait_limit_unverified_backend() {
  local dir out record
  dir=$(new_case limit-unverified)
  worker_limits_fixture "$dir"
  # Only tmux and Herdr can prove an exit; any other backend is refused once.
  sed -i.bak 's/^window=.*/window=sess:7/' "$dir/home/state/t1.meta"
  printf 'backend=zellij\nzellij_session=sess\nzellij_tab_id=1\nzellij_pane_id=7\n' >> "$dir/home/state/t1.meta"
  out=$(run_limits "$dir" exit) || fail "unverified observation: $out"
  printf '96400\n' > "$dir/fake/clock"
  out=$(run_limits "$dir" exit) || fail "unverified due: $out"
  out=$(run_limits "$dir" exit) || fail "unverified replay: $out"
  record="$dir/home/state/t1.captain-wait"
  [ ! -s "$dir/fake/literal" ] && [ -z "$(keys_sent "$dir")" ] || fail 'unverified backend received lifecycle input'
  [ "$(jq -r .phase "$record")" = refused ] || fail 'unverified refusal was not recorded'
  [ "$(grep -c 'cannot prove an exit' "$dir/home/state/.wake-queue")" = 1 ] || fail "unverified refusal was not reported exactly once: $out"
  pass 'worker waits: a backend without recovery-grade liveness is refused once, never exited'
}

test_worker_wait_limit_failed_resume_is_reported() {
  local dir out rc record queue
  dir=$(new_case limit-failed-resume)
  worker_limits_fixture "$dir"
  out=$(run_limits "$dir" exit) || fail "failed-resume observation: $out"
  printf '96400\n' > "$dir/fake/clock"
  out=$(run_limits "$dir" exit) || fail "failed-resume parking: $out"
  record="$dir/home/state/t1.captain-wait"
  queue="$dir/home/state/.wake-queue"
  [ "$(jq -r .phase "$record")" = parked ] || fail "the wait was not parked: $out"
  printf 'resolved [key=choice]: review complete\n' >> "$dir/home/state/t1.status"
  # No saved conversation, and the fresh-relaunch fallback then refuses
  # because the instructions are gone.
  rm "$dir/home/data/t1/brief.md"
  rc=0
  out=$(run_limits "$dir" relaunch) || rc=$?
  [ "$rc" != 0 ] || fail "a failed resume reported success: $out"
  assert_contains "$out" 'has no instructions' 'the failed resume lost its cause'
  [ "$(jq -r .phase "$record")" = failed ] || fail "the failed resume was not recorded: $(cat "$record")"
  # The next check reports the failed resume for reconciliation, once, even
  # though the parking was already reported, and never launches it again.
  out=$(run_limits "$dir" relaunch) || fail "failed-resume check: $out"
  assert_grep 'its 86400s bound' "$queue" 'parking was not reported'
  assert_grep 'requires reconciliation (failed)' "$queue" "a failed resume after parking was silent: $(cat "$queue")"
  out=$(run_limits "$dir" relaunch) || fail "failed-resume replay: $out"
  [ "$(wc -l < "$queue" | tr -d ' ')" = 2 ] || fail "a worker-limit notice repeated: $(cat "$queue")"
  [ "$(grep -c 'falling back to a fresh relaunch' "$dir/home/state/t1.status")" = 1 ] \
    || fail 'a claimed resume was attempted again'
  pass 'worker waits: a resume that fails after parking is reported once'
}

test_worker_turn_limit() {
  local dir variant out
  for variant in busy unknown settles board completed generation; do
    dir=$(new_case "turn-$variant")
    worker_limits_fixture "$dir"
    printf 'working [at=10000]: implementing\n' > "$dir/home/state/t1.status"
    "$ROOT/bin/fm-busy-event.sh" apply "$dir/home/state" t1 busy --current-gen --source fm-recovery --event begin >/dev/null
    case "$variant" in
      unknown) rm "$dir/home/state/t1.busy-gen" "$dir/home/state/t1.busy-state" ;;
      settles)
        # Adapters such as Pi close an interrupted turn and notify its end.
        printf '%q apply %q t1 idle --current-gen --source fm-recovery --event end >/dev/null\ntouch %q\n' \
          "$ROOT/bin/fm-busy-event.sh" "$dir/home/state" "$dir/home/state/t1.turn-ended" > "$dir/fake/on-escape" ;;
      board)
        mkdir -p "$dir/home/state/procevent"
        printf 'adapter=lavish\nowner_task=t1\nargv:\n%s\npoll\n%s\n' "$ROOT/bin/fm-procevent-lavish.sh" "$dir/board.html" > "$dir/home/state/procevent/lavish-limit.source" ;;
    esac
    out=$(run_limits "$dir" exit) || fail "$variant initial turn: $out"
    printf '96399\n' > "$dir/fake/clock"
    touch "$dir/home/state/t1.progress"
    out=$(run_limits "$dir" exit) || fail "$variant early turn: $out"
    [ ! -s "$dir/fake/literal" ] || fail "$variant exited before turn ceiling"
    case "$variant" in
      completed) touch "$dir/home/state/t1.turn-ended" ;;
      generation)
        "$ROOT/bin/fm-busy-event.sh" arm "$dir/home/state" t1 >/dev/null ;;
    esac
    printf '96400\n' > "$dir/fake/clock"
    out=$(run_limits "$dir" exit) || fail "$variant turn ceiling: $out"
    case "$variant" in
      busy|unknown|settles)
        [ "$(literals "$dir")" = /exit ] || fail "$variant did not stop at turn ceiling: $out"
        [ "$(keys_sent "$dir")" = Escape ] || fail "$variant turn was not interrupted before its exit"
        assert_grep 'worker exited' "$dir/home/state/.wake-queue" 'successful ceiling not reported'
        ;;
      board)
        [ ! -s "$dir/fake/literal" ] && [ -z "$(keys_sent "$dir")" ] || fail 'turn ceiling interrupted or exited board author'
        assert_grep 'clean exit refused' "$dir/home/state/.wake-queue" 'board exemption was silent'
        ;;
      *)
        [ ! -s "$dir/fake/literal" ] || fail "$variant inherited predecessor turn clock"
        [ ! -s "$dir/home/state/.wake-queue" ] || fail "$variant ended turn was reported as a ceiling hit"
        ;;
    esac
    out=$(run_limits "$dir" exit) || fail "$variant turn replay: $out"
    case "$variant" in busy|unknown|settles|board)
      [ "$(wc -l < "$dir/home/state/.wake-queue" | tr -d ' ')" = 1 ] || fail "$variant ceiling repeated" ;;
    esac
  done
  pass 'turn ceiling: exact boundary despite progress, interrupt then exit including settling adapters, unknown adapter, board exemption, completion/generation reset and once-only report'
}

test_worker_wait_limit
test_worker_wait_limit_unverified_backend
test_worker_wait_limit_failed_resume_is_reported
test_worker_turn_limit
[ "${1-}" != --limits ] || exit 0

test_board_author_never_parks_or_exits
test_pressure_exit_requires_evidence_and_oldest_idle_author
[ "${1-}" != --boards ] || exit 0
test_captain_wait_parking_boundary_and_guards
test_captain_wait_direct_hold_with_other_question
test_captain_wait_rechecks_before_exit_submission
test_captain_wait_answer_binding_and_interruption

test_exit_types_each_harness_verified_command
test_interrupt_sends_each_harness_verified_key
test_devin_interrupt_invalidates_busy
test_devin_idle_interrupt_sends_one_press
test_devin_exit_after_turn_ended_types_quit_once
test_devin_interrupt_dismisses_revert_picker
test_devin_stuck_picker_refuses_and_exit_types_nothing
test_opencode_interrupts_twice_and_others_once
test_unverified_harness_is_refused
test_harness_family_resolution
test_relaunch_resume_flag_is_per_adapter_and_reference_owner
test_prefixed_recorded_harness_reaches_each_control_verb
test_backend_key_capability_matrix
test_harness_kind_capability
test_orca_refuses_an_escape_harness_interrupt
test_unverified_state_backends_refuse_stop_verbs
test_commandcode_relaunch_off_tmux_and_herdr_refuses_before_stopping
test_state_verified_backends_are_exactly_tmux_and_herdr
test_window_label_is_refused_with_the_exact_id
test_explicit_endpoint_is_refused
test_unknown_task_is_refused
test_record_bound_to_another_task_is_refused
test_remote_secondmate_is_refused_by_placement
test_interrupt_and_exit_lock_before_task_state_resolution
test_verb_allowlist_is_closed
test_resume_is_refused_with_its_reason
test_relaunch_only_flags_are_rejected_on_other_verbs
test_already_stopped_exit_is_idempotent
test_missing_tmux_endpoint_refuses_rather_than_claiming_a_stop
test_interrupt_refuses_when_no_agent_runs
test_ambiguous_endpoint_refuses
test_busy_agent_is_interrupted_before_the_exit_command
test_idle_agent_is_not_interrupted
test_exit_drops_meta_busy_gen_with_the_sidecar
test_exit_refuses_an_open_background_picker
test_exit_confirms_its_background_picker
test_exit_does_not_repeat_confirmation_or_confirm_other_screens
test_interrupt_without_acknowledgement_preserves_busy_state
test_muse_interrupt_confirms_adapter_acknowledgement
test_interrupt_revalidates_agent_after_acknowledgement_wait
test_exit_accepts_agent_stopped_by_busy_interrupt
test_agent_that_does_not_stop_fails_closed
test_grok_interrupt_without_acknowledgement_reports_unconfirmed
test_grok_idle_footer_does_not_confirm_cancellation
test_secondmate_control_command_carries_no_marker
test_fm_send_still_marks_the_same_secondmate_task

test_sleep_interrupts_recorded_harnesses_without_exit
test_sleep_watcher_reinterrupts_busy_workers
test_sleep_sweep_skips_secondmates_without_exported_home
