#!/usr/bin/env bash
# Named-lab presentation retirement, preservation, refusal, relaunch and repair.
# FM_PRESENTATION_STUB=1 uses a recording CLI and private tmux, never Herdr.
# FM_PRESENTATION_BASELINE_ROOT optionally measures a baseline watcher first.
# FM_PRESENTATION_PROOF_DIR retains raw output and preservation snapshots.
# FM_PRESENTATION_LAB_SESSION names the lab session, from fm-herdr-lab.sh name.
set -eu
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
[ "${FM_PRESENTATION_STUB:-0}" = 1 ] || command -v herdr >/dev/null || { echo 'skip: herdr missing'; exit 0; }
command -v jq >/dev/null || { echo 'skip: jq missing'; exit 0; }
HERDR_LAB_HELPER=${HERDR_LAB_HELPER:-$ROOT/bin/fm-herdr-lab.sh}
LAB_HOME_HELPER=${LAB_HOME_HELPER:-$ROOT/bin/fm-lab-home.sh}
# Relaunch requires physical paths, including on macOS where /var is a symlink.
TMP_ROOT=$(fm_test_tmproot fm-presentation-close)
HOME_DIR="$TMP_ROOT/home"
FAKEBIN="$TMP_ROOT/transport"
AGENTBIN="$TMP_ROOT/agentbin"
mkdir -p "$FAKEBIN" "$AGENTBIN"
HERDR_ORIGINAL_PATH="$AGENTBIN:$PATH"
# Agent launches run with a throwaway HOME and no host-budget configuration, as
# in CI, so a fixture launch never queues for one of this machine's real worker
# seats; every Herdr call keeps the real HOME, under which the lab's sockets live.
HERDR_ORIGINAL_HOME=$HOME
AGENT_HOME="$TMP_ROOT/agent-home"
mkdir -p "$AGENT_HOME"
if [ "${FM_PRESENTATION_STUB:-0}" = 1 ]; then
  HERDR_LAB_SESSION=fixture-presentation
else
  HERDR_LAB_SESSION=${FM_PRESENTATION_LAB_SESSION:-$("$HERDR_LAB_HELPER" name presentation-close)}
fi
export HERDR_LAB_HELPER HERDR_ORIGINAL_PATH HERDR_LAB_SESSION HERDR_ORIGINAL_HOME
unset TMUX TMUX_PANE HERDR_PANE_ID HERDR_WORKSPACE_ID HERDR_TAB_ID HERDR_SOCKET_PATH \
  FM_BACKEND_HERDR_BIN FM_BACKEND_HERDR_CLIENT_SESSION FM_STATE_OVERRIDE FM_DATA_OVERRIDE \
  FM_CONFIG_OVERRIDE FM_ROOT_OVERRIDE FM_PROJECTS_OVERRIDE
export SHELL=/bin/bash
cleanup() {
  local rc=$?
  trap - EXIT
  if [ "${FM_PRESENTATION_STUB:-0}" = 1 ]; then
    [ ! -f "$FM_HERDR_FIXTURE/calls.jsonl" ] || cp "$FM_HERDR_FIXTURE/calls.jsonl" "$PROOF/herdr-calls.jsonl"
    cp -R "$HOME_DIR/state" "$PROOF/final-state"
    [ -z "${TMUX_TMPDIR:-}" ] || "$FM_FIXTURE_TMUX" -L "$FM_FIXTURE_SOCKET" kill-server 2>/dev/null || rc=1
  else
    env PATH="$HERDR_ORIGINAL_PATH" "$HERDR_LAB_HELPER" teardown "$HERDR_LAB_SESSION" || rc=1
  fi
  "$LAB_HOME_HELPER" teardown "$HOME_DIR" || rc=1
  fm_test_remove_tree "$TMP_ROOT"
  exit "$rc"
}
trap cleanup EXIT
"$LAB_HOME_HELPER" create "$HOME_DIR" >/dev/null
PROOF=${FM_PRESENTATION_PROOF_DIR:-$TMP_ROOT/proof}
mkdir -p "$PROOF"
if [ "${FM_PRESENTATION_STUB:-0}" = 1 ]; then
  FM_FIXTURE_TMUX=$(command -v tmux)
  TMUX_TMPDIR=$("$LAB_HOME_HELPER" tmux-dir "$HOME_DIR")
  FM_HERDR_FIXTURE="$TMP_ROOT/fixture"
  FM_FIXTURE_SOCKET=presentation
  FM_PRESENTATION_FIXTURE="$ROOT/tests/herdr-presentation-fixture.py"
  export FM_PRESENTATION_STUB FM_FIXTURE_TMUX TMUX_TMPDIR FM_HERDR_FIXTURE FM_FIXTURE_SOCKET FM_PRESENTATION_FIXTURE
  mkdir -p "$FM_HERDR_FIXTURE"
  printf '{"next":1,"tabs":[],"workspaces":[]}\n' > "$FM_HERDR_FIXTURE/state.json"
fi
# Only a process stand-in, not a claim that a real model completed work.
cat > "$AGENTBIN/codex" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = --version ]; then echo 'codex-cli 0.0.0'; exit; fi
printf 'proceeded\n' > "$FM_TASK_INBOX/proceeded"
# An empty native composer, which a saved-session resume waits for.
printf '╭────╮\n│    │\n╰────╯\n'
if [ "${FM_PRESENTATION_STUB:-0}" = 1 ]; then
  python3 "$FM_PRESENTATION_FIXTURE" pane report-agent "$HERDR_PANE_ID" --source fixture --agent codex --state working --session "$HERDR_LAB_SESSION" >/dev/null
else
  env PATH="$HERDR_ORIGINAL_PATH" "$HERDR_LAB_HELPER" run "$HERDR_LAB_SESSION" \
    pane report-agent "$HERDR_PANE_ID" --source fixture --agent codex --state working >/dev/null
fi
exec -a codex /bin/sleep 900
SH
cat > "$AGENTBIN/no-mistakes" <<'SH'
#!/usr/bin/env bash
exit 1
SH
chmod +x "$AGENTBIN/"*
cat > "$FAKEBIN/herdr" <<'SH'
#!/usr/bin/env bash
set -eu
args=("$@")
last=$((${#args[@]}-1)); flag=$((last-1))
if [ "$flag" -ge 0 ] && [ "${args[$flag]}" = --session ]; then
  [ "${args[$last]}" = "$HERDR_LAB_SESSION" ] || exit 9
  unset 'args[last]' 'args[flag]'
fi
for arg in "${args[@]}"; do case "$arg" in --session|--session=*) exit 9 ;; esac; done
# Only the fixture launch substitutes its inert executable, even if a user's
# interactive shell startup reset PATH. The actual source file is unchanged.
if [ "${args[0]:-}" = pane ] && [ "${args[1]:-}" = send-text ]; then
  case "${args[3]:-}" in
    '. '*)
      printf -v fixture_path '%q' "$HERDR_ORIGINAL_PATH"
      args[3]="export PATH=$fixture_path; ${args[3]}"
      if [ "${FM_PRESENTATION_STUB:-0}" = 1 ]; then
        printf -v fixture_pane '%q' "${args[2]}"
        args[3]="export HERDR_PANE_ID=$fixture_pane; ${args[3]}"
      fi
      ;;
  esac
fi
if [ "${FM_PRESENTATION_STUB:-0}" = 1 ]; then
  if [ -f "$FM_HERDR_FIXTURE/stall" ]; then
    : > "$FM_HERDR_FIXTURE/stalled"
    exec sleep 60
  fi
  if [ "${args[0]:-}" = --version ]; then args=(status --json); fi
  exec python3 "$FM_PRESENTATION_FIXTURE" "${args[@]}" --session "$HERDR_LAB_SESSION"
fi
# Production version checks are read-only and are routed to lab status too.
if [ "${args[0]:-}" = --version ]; then
  exec env HOME="$HERDR_ORIGINAL_HOME" PATH="$HERDR_ORIGINAL_PATH" "$HERDR_LAB_HELPER" run "$HERDR_LAB_SESSION" status --json
fi
exec env HOME="$HERDR_ORIGINAL_HOME" PATH="$HERDR_ORIGINAL_PATH" "$HERDR_LAB_HELPER" run "$HERDR_LAB_SESSION" "${args[@]}"
SH
chmod +x "$FAKEBIN/herdr"
export PATH="$FAKEBIN:$HERDR_ORIGINAL_PATH"
lab() {
  if [ "${FM_PRESENTATION_STUB:-0}" = 1 ]; then
    python3 "$FM_PRESENTATION_FIXTURE" "$@" --session "$HERDR_LAB_SESSION"
  else
    env PATH="$HERDR_ORIGINAL_PATH" "$HERDR_LAB_HELPER" run "$HERDR_LAB_SESSION" "$@"
  fi
}
# An agent-launching control verb, isolated from this machine's host budget.
launch_control() {
  HOME="$AGENT_HOME" FM_RESOURCE_CONFIG='' FM_CONTROL_LAUNCH_WAIT=15 "$ROOT/bin/fm-control.sh" "$@"
}
if [ "${FM_PRESENTATION_STUB:-0}" = 1 ]; then
  "$FM_FIXTURE_TMUX" -L "$FM_FIXTURE_SOCKET" -f /dev/null new-session -d -s fixture
else
  env PATH="$HERDR_ORIGINAL_PATH" "$HERDR_LAB_HELPER" provision "$HERDR_LAB_SESSION"
fi
export FM_HOME="$HOME_DIR" HERDR_SESSION="$HERDR_LAB_SESSION" FM_SPAWN_NO_GUARD=1
printf 'manual\n' > "$HOME_DIR/config/backlog-backend"
printf 'herdr\n' > "$HOME_DIR/config/backend"
printf 'off\n' > "$HOME_DIR/config/herdr-presentation-spaces"
printf '## In flight\n- [ ] sample - Waiting for review\n' > "$HOME_DIR/data/backlog.md"
PROJECT="$TMP_ROOT/project"
mkdir "$PROJECT"
git -C "$PROJECT" init -q
git -C "$PROJECT" -c user.name=Tests -c user.email=tests@example.invalid commit --allow-empty -qm initial
# Independent fixture clones avoid administering the real worktree pool.
for id in sample extra live foreign withdrawn acked crashed; do
  wt="$TMP_ROOT/$id"
  git clone -q "$PROJECT" "$wt"
  git -C "$wt" checkout -qb "fm/$id"
  mkdir -p "$HOME_DIR/data/$id" "$HOME_DIR/state/$id.inbox/handled"
  printf 'retained artifact\n' > "$HOME_DIR/data/$id/artifact.txt"
  printf 'preserve\n' > "$HOME_DIR/state/$id.inbox/handled/1.msg"
  printf '# Task\n\nContinue the isolated fixture.\n' > "$HOME_DIR/data/$id/brief.md"
  created=$(lab workspace create --cwd "$wt" --label "fm-$id" --no-focus)
  ws=$(printf '%s' "$created" | jq -er '.result.workspace.workspace_id')
  seed=$(printf '%s' "$created" | jq -er '.result.root_pane.pane_id')
  created=$(lab tab create --workspace "$ws" --cwd "$wt" --label "fm-$id" --no-focus)
  tab=$(printf '%s' "$created" | jq -er '.result.tab.tab_id')
  pane=$(printf '%s' "$created" | jq -er '.result.root_pane.pane_id')
  lab pane close "$seed" >/dev/null
  cat > "$HOME_DIR/state/$id.meta" <<META
window=$HERDR_LAB_SESSION:$pane
endpoint_task_id=$id
worktree=$wt
project=$PROJECT
harness=codex
model=default
effort=default
kind=ship
mode=local-only
yolo=off
branch=fm/$id
backend=herdr
herdr_session=$HERDR_LAB_SESSION
herdr_workspace_id=$ws
herdr_tab_id=$tab
herdr_pane_id=$pane
META
  if [ "$id" = sample ]; then
    printf 'pr=https://github.com/o/r/pull/1\npr_head=%s\n' \
      "$(git -C "$wt" rev-parse HEAD)" >> "$HOME_DIR/state/$id.meta"
  fi
  printf 'paused: waiting for review\n' > "$HOME_DIR/state/$id.status"
  cp "$HOME_DIR/state/$id.meta" "$PROOF/$id.meta.before"
done
# Three exited workers whose own last word is still "working". Firstmate
# withdrew one after its last acknowledgement; another took an answer and then
# stopped, and the third simply stopped. Only the withdrawal is a closed run.
now=$(date +%s)
printf 'working [at=%s]: building the fix\nresolved [at=%s]: withdrawn on purpose\n' \
  "$((now - 120))" "$((now - 60))" > "$HOME_DIR/state/withdrawn.status"
touch -t 200001010000 "$HOME_DIR/state/withdrawn.inbox/handled"
printf 'needs-decision [key=path] [at=%s]: pick a path\nworking [at=%s]: continuing meanwhile\nresolved [key=path] [at=%s]: answered: take path one\n' \
  "$((now - 120))" "$((now - 110))" "$((now - 60))" > "$HOME_DIR/state/acked.status"
touch "$HOME_DIR/state/acked.inbox/handled"
printf 'working [at=%s]: building the fix\n' "$((now - 120))" > "$HOME_DIR/state/crashed.status"
# Both protected spaces carry waiting declarations, so process/topology proof
# (not a status shortcut) must keep them open during the same heartbeat.
field() { sed -n "s/^$2=//p" "$HOME_DIR/state/$1.meta"; }
lab pane run "$(field live herdr_pane_id)" 'exec -a codex /bin/sleep 900' >/dev/null
lab pane report-agent "$(field live herdr_pane_id)" --source fixture --agent codex --state idle >/dev/null
lab tab create --workspace "$(field foreign herdr_workspace_id)" --cwd "$TMP_ROOT" --label foreign --no-focus >/dev/null
anchor=$(lab workspace create --cwd "$TMP_ROOT" --label anchor --focus)
anchor_tab=$(printf '%s' "$anchor" | jq -er '.result.tab.tab_id')
field() { sed -n "s/^$2=//p" "$HOME_DIR/state/$1.meta"; }
count_open() {
  local id count=0
  for id in sample extra; do
    if lab workspace get "$(field "$id" herdr_workspace_id)" >/dev/null 2>&1; then count=$((count+1)); fi
  done
  printf '%s\n' "$count"
}
# Suppress only already-reported fixture status, so the real watcher reaches
# its first heartbeat without an unrelated initial signal ending the turn.
. "$ROOT/bin/fm-wake-lib.sh"
for id in sample extra live foreign withdrawn acked crashed; do
  f="$HOME_DIR/state/$id.status"
  fm_wake_status_reported_commit "$HOME_DIR/state" "$f" "$(fm_wake_signal_sig "$f")"
done
heartbeat() {
  local root=$1 rc=0 sequence generation
  rm -f "$HOME_DIR/state/.presentation-sweep.last"
  touch -t 200001010000 "$HOME_DIR/state/.last-heartbeat"
  touch "$HOME_DIR/state/.last-nm-review-pane" "$HOME_DIR/state/home-summary.json"
  touch -r "$HOME_DIR/state/.last-heartbeat" "$PROOF/heartbeat.before"
  : > "$PROOF/heartbeat.log"
  for _ in $(seq 1 12); do
    rc=0
    FM_HEARTBEAT=999999 FM_HEARTBEAT_MAX=999999 FM_POLL=1 FM_SIGNAL_GRACE=0 \
      FM_CHECK_INTERVAL=999999 FM_HOME_SUMMARY_INTERVAL=999999 \
      "$root/bin/fm-watch-checkpoint.sh" --seconds 90 >> "$PROOF/heartbeat.log" 2>&1 || rc=$?
    [ "$rc" = 0 ] || [ "$rc" = 124 ] || { cat "$PROOF/heartbeat.log"; fail "watcher exit $rc"; }
    # Acknowledge unrelated initial notifications through the public interface.
    # The long interval permits exactly one heartbeat after the old timestamp.
    "$root/bin/fm-wake-drain.sh" > "$PROOF/drain.log" 2> "$PROOF/drain.err"
    sequence=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) --recovery-generation .*/\1/p' "$PROOF/drain.err")
    generation=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p' "$PROOF/drain.err")
    if [ -n "$sequence" ] && [ -n "$generation" ]; then
      "$root/bin/fm-wake-drain.sh" --ack-through "$sequence" --recovery-generation "$generation" >> "$PROOF/heartbeat.log" 2>&1
    fi
    [ ! "$HOME_DIR/state/.last-heartbeat" -nt "$PROOF/heartbeat.before" ] || break
  done
  [ "$HOME_DIR/state/.last-heartbeat" -nt "$PROOF/heartbeat.before" ] \
    || { cat "$PROOF/heartbeat.log"; fail 'heartbeat did not complete'; }
  # The sweep runs beside the watcher; a baseline watcher may predate its stamp.
  [ "$root" = "$ROOT" ] || return 0
  for _ in $(seq 1 600); do
    [ ! -e "$HOME_DIR/state/.presentation-sweep.last" ] || return 0
    sleep 0.2
  done
  cat "$PROOF/heartbeat.log" "$HOME_DIR/state/.presentation-close.log" 2>/dev/null || true
  fail 'heartbeat presentation sweep did not finish'
}
if [ -n "${FM_PRESENTATION_BASELINE_ROOT:-}" ]; then
  printf 'baseline_before=%s\n' "$(count_open)"
  heartbeat "$FM_PRESENTATION_BASELINE_ROOT"
  cp "$PROOF/heartbeat.log" "$PROOF/baseline-heartbeat.log"
  printf 'baseline_after=%s\n' "$(count_open)"
  [ "$(count_open)" = 2 ] || fail 'baseline unexpectedly closed waiting workspaces'
fi
printf 'branch_before=%s\n' "$(count_open)"
if [ "${FM_PRESENTATION_STUB:-0}" = 1 ]; then
  : > "$FM_HERDR_FIXTURE/stall"
  python3 - "$ROOT/bin/fm-presentation-close.sh" "$FM_HERDR_FIXTURE/stalled" <<'PY'
import os
import signal
import subprocess
import sys
import time

process = subprocess.Popen([sys.argv[1], '--heartbeat'], start_new_session=True)
try:
    deadline = time.monotonic() + 15
    while not os.path.exists(sys.argv[2]) and time.monotonic() < deadline:
        if process.poll() is not None:
            raise SystemExit('sweep exited before reaching the stalled call')
        time.sleep(0.05)
    if not os.path.exists(sys.argv[2]):
        raise SystemExit('sweep did not reach the stalled call')
finally:
    os.killpg(process.pid, signal.SIGTERM)
    process.wait(timeout=10)
PY
  rm "$FM_HERDR_FIXTURE/stall"
  "$ROOT/bin/fm-presentation-close.sh" --heartbeat
  [ "$(field sample presentation)" = closed ] || fail 'interrupted candidate starved later workspace'
  pass 'interrupted candidate does not starve a later waiting workspace'
fi
heartbeat "$ROOT"
printf 'branch_after=%s\n' "$(count_open)"
for id in live foreign; do
  lab workspace get "$(field "$id" herdr_workspace_id)" > "$PROOF/$id.workspace.json" || fail "$id protection failed"
  cmp "$PROOF/$id.meta.before" "$HOME_DIR/state/$id.meta" || fail "$id metadata changed"
done
printf 'protected_before=2\nprotected_after=2\n'
[ "$(count_open)" = 0 ] || { cat "$HOME_DIR/state/"*.presentation-close.log; fail 'waiting workspaces survived'; }
[ "$(field withdrawn presentation)" = closed ] \
  || { cat "$HOME_DIR/state/withdrawn.presentation-close.log"; fail 'a withdrawn task kept its tab'; }
if lab workspace get "$(field withdrawn herdr_workspace_id)" >/dev/null 2>&1; then
  fail 'the withdrawn task workspace survived its recorded closure'
fi
[ "$(git -C "$TMP_ROOT/withdrawn" symbolic-ref HEAD)" = refs/heads/fm/withdrawn ] \
  || fail 'closing the withdrawn tab changed its branch'
for id in acked crashed; do
  lab workspace get "$(field "$id" herdr_workspace_id)" >/dev/null || fail "$id lost its tab"
  cmp "$PROOF/$id.meta.before" "$HOME_DIR/state/$id.meta" || fail "$id metadata changed"
done
pass 'a withdrawn task closes; a worker that stopped mid-work or after taking an answer keeps its tab'
for id in sample extra; do
  [ "$(field "$id" presentation)" = closed ] || fail 'closure not durable'
  sed '/^presentation=/d; /^presentation_closed_at=/d' "$HOME_DIR/state/$id.meta" > "$PROOF/$id.meta.after"
  cmp "$PROOF/$id.meta.before" "$PROOF/$id.meta.after" || fail 'task metadata changed beyond presentation'
done
. "$ROOT/bin/fm-pr-lib.sh"
fm_pr_metadata_identity_parse "$HOME_DIR/state/sample.meta" \
  || fail 'closing a presentation invalidated its open PR identity'
[ "$FM_PR_META_URL" = https://github.com/o/r/pull/1 ] || fail 'closure changed the PR identity'
pass 'closing a presentation preserves its open PR identity for merge watches'
cp "$HOME_DIR/data/backlog.md" "$PROOF/backlog.before"
cp "$HOME_DIR/state/sample.inbox/handled/1.msg" "$PROOF/inbox.before"
git -C "$TMP_ROOT/sample" rev-parse HEAD > "$PROOF/head.before"
git -C "$TMP_ROOT/sample" symbolic-ref HEAD > "$PROOF/branch.before"
cp "$HOME_DIR/state/sample.meta" "$PROOF/closed.meta"
"$ROOT/bin/fm-presentation-close.sh" --heartbeat
cmp "$PROOF/closed.meta" "$HOME_DIR/state/sample.meta" || fail 'repeat changed closed metadata'
state=$("$ROOT/bin/fm-crew-state.sh" sample)
case "$state" in 'state: paused '*'presentation: closed'*) ;; *) fail "closed task lost its wait: $state" ;; esac
printf 'crew_state=%s\n' "$state"
pass 'two exited waiting tasks close; task records and repeated cycles are preserved'
# Reproduce interruption after the close but before metadata publication.
cp "$HOME_DIR/state/extra.meta" "$HOME_DIR/state/extra.presentation-close.pending"
cp "$PROOF/extra.meta.before" "$HOME_DIR/state/extra.meta"
cksum < "$HOME_DIR/state/extra.meta" > "$HOME_DIR/state/extra.presentation-close.checksum"
"$ROOT/bin/fm-presentation-close.sh" extra
[ "$(field extra presentation)" = closed ] || fail 'interrupted publication did not converge'
pass 'interrupted close publication recovers against the unchanged task record'

# Recreate through the public control path, including its note contract.
# The agent fixture is placed on PATH by the named server and the replacement
# is checked as a process, without submitting a model prompt.
launch_control sample relaunch --note 'Continue the fixture after presentation retirement.' \
  > "$PROOF/relaunch.log" 2>&1 || { cat "$PROOF/relaunch.log"; fail 'relaunch failed'; }
[ -z "$(field sample presentation)" ] || fail 'relaunch kept closed marker'
lab workspace get "$(field sample herdr_workspace_id)" > "$PROOF/relaunched-workspace.json"
[ -e "$HOME_DIR/state/sample.inbox/proceeded" ] || fail 'replacement did not process its launch'
cmp "$PROOF/backlog.before" "$HOME_DIR/data/backlog.md" || fail 'backlog changed'
cmp "$PROOF/inbox.before" "$HOME_DIR/state/sample.inbox/handled/1.msg" || fail 'inbox changed'
git -C "$TMP_ROOT/sample" rev-parse HEAD > "$PROOF/head.after"
git -C "$TMP_ROOT/sample" symbolic-ref HEAD > "$PROOF/branch.after"
cmp "$PROOF/head.before" "$PROOF/head.after" || fail 'worktree HEAD changed'
cmp "$PROOF/branch.before" "$PROOF/branch.after" || fail 'branch changed'
cp "$HOME_DIR/state/sample.meta" "$PROOF/sample.meta.relaunched"
preserved=0
while IFS='=' read -r key value; do
  case "$key" in window|herdr_workspace_id|herdr_tab_id|herdr_pane_id) continue ;; esac
  [ "$(field sample "$key")" = "$value" ] || fail "relaunch changed original identity field $key"
  preserved=$((preserved+1))
done < "$PROOF/sample.meta.before"
printf 'preserved_original_metadata_fields=%s\n' "$preserved"
[ "$(cat "$HOME_DIR/data/sample/artifact.txt")" = 'retained artifact' ] || fail 'task artifact changed'
printf 'relaunched_workspaces=1\npreserved_head=1\npreserved_branch=1\npreserved_inbox=1\npreserved_backlog=1\n'
"$ROOT/bin/fm-presentation-close.sh" sample
lab workspace get "$(field sample herdr_workspace_id)" >/dev/null || fail 'live agent workspace closed'
pass 'public relaunch restores workspace and process, preserving work and task identity'
pass 'live process is never closed'
# Remove the live-process protection so the topology refusal stands alone.
lab pane send-keys "$(field sample herdr_pane_id)" ctrl+c >/dev/null
sleep 0.2
lab tab create --workspace "$(field sample herdr_workspace_id)" --cwd "$TMP_ROOT" --label foreign --no-focus >/dev/null
"$ROOT/bin/fm-presentation-close.sh" sample
lab workspace get "$(field sample herdr_workspace_id)" >/dev/null || fail 'foreign tab workspace closed'
pass 'workspace containing a foreign tab is never closed'
# Legacy/manual closure has no marker. The missing endpoint itself must be
# enough for the same exact, absence-proving relaunch path.
cp "$PROOF/extra.meta.before" "$HOME_DIR/state/extra.meta"
[ -z "$(field extra presentation)" ] || fail 'manual-close case still has a marker'
launch_control extra relaunch --note 'Continue after a manually closed workspace.' \
  > "$PROOF/manual-relaunch.log" 2>&1 || { cat "$PROOF/manual-relaunch.log"; fail 'unmarked missing endpoint relaunch failed'; }
lab workspace get "$(field extra herdr_workspace_id)" > "$PROOF/manual-relaunched-workspace.json"
[ -e "$HOME_DIR/state/extra.inbox/proceeded" ] || fail 'manual-close replacement did not proceed'
[ "$(field extra worktree)" = "$TMP_ROOT/extra" ] || fail 'manual-close relaunch changed worktree'
[ "$(git -C "$TMP_ROOT/extra" rev-parse HEAD)" = "$(cat "$PROOF/head.before")" ] || fail 'manual-close relaunch changed HEAD'
[ "$(git -C "$TMP_ROOT/extra" symbolic-ref HEAD)" = refs/heads/fm/extra ] || fail 'manual-close relaunch changed branch'
cmp "$PROOF/backlog.before" "$HOME_DIR/data/backlog.md" || fail 'manual-close relaunch changed backlog'
cmp "$PROOF/inbox.before" "$HOME_DIR/state/extra.inbox/handled/1.msg" || fail 'manual-close relaunch changed inbox'
printf 'unmarked_missing_workspace_relaunched=1\n'
pass 'an unmarked manually closed workspace is recreated with its task and work intact'

# A closed address can be recycled for a different task. Reproduce the durable
# collision by recording the live task's address as the retired task's old IDs.
lab pane send-keys "$(field extra herdr_pane_id)" ctrl+c >/dev/null
lab pane close "$(field extra herdr_pane_id)" >/dev/null
awk -F= -v window="$(field live window)" -v ws="$(field live herdr_workspace_id)" \
  -v tab="$(field live herdr_tab_id)" -v pane="$(field live herdr_pane_id)" '
  $1 == "window" { print "window=" window; next }
  $1 == "herdr_workspace_id" { print "herdr_workspace_id=" ws; next }
  $1 == "herdr_tab_id" { print "herdr_tab_id=" tab; next }
  $1 == "herdr_pane_id" { print "herdr_pane_id=" pane; next }
  { print }
' "$PROOF/extra.meta.before" > "$HOME_DIR/state/extra.meta"
cp "$HOME_DIR/state/live.meta" "$PROOF/reused-owner.meta.before"
lab pane process-info --pane "$(field live herdr_pane_id)" > "$PROOF/reused-owner.process.before"
rm -f "$HOME_DIR/state/extra.inbox/proceeded"
launch_control extra relaunch --note 'Continue after the retired address was reused.' \
  > "$PROOF/reused-relaunch.log" 2>&1 || { cat "$PROOF/reused-relaunch.log"; fail 'reused endpoint relaunch failed'; }
[ "$(field extra window)" != "$(field live window)" ] || fail 'relaunch adopted another task endpoint'
[ -e "$HOME_DIR/state/extra.inbox/proceeded" ] || fail 'replacement at fresh endpoint did not proceed'
lab pane process-info --pane "$(field live herdr_pane_id)" > "$PROOF/reused-owner.process.after"
cmp "$PROOF/reused-owner.process.before" "$PROOF/reused-owner.process.after" || fail 'relaunch changed the other task process'
cmp "$PROOF/reused-owner.meta.before" "$HOME_DIR/state/live.meta" || fail 'relaunch changed the other task metadata'
lab workspace get "$(field live herdr_workspace_id)" >/dev/null || fail 'relaunch closed the other task workspace'
lab workspace get "$(field extra herdr_workspace_id)" >/dev/null || fail 'relaunch did not create a fresh workspace'
printf 'reused_endpoint_relaunched=1\nreused_endpoint_owner_unchanged=1\n'
pass 'a recycled endpoint creates a fresh workspace and preserves its current live owner'

# Reverse the ambiguity: the displayed label matches the requested record,
# but the foreground process runs in the other claimant's worktree. Matching
# a mutable tab label must not authorize stopping that other worker.
cp "$HOME_DIR/state/live.meta" "$PROOF/collision.meta"
awk -F= -v wt="$TMP_ROOT/extra" '
  $1 == "worktree" { print "worktree=" wt; next }
  { print }
' "$PROOF/collision.meta" > "$HOME_DIR/state/live.meta"
sed 's/^endpoint_task_id=live$/endpoint_task_id=occupant/' \
  "$PROOF/collision.meta" > "$HOME_DIR/state/occupant.meta"
cp "$HOME_DIR/state/live.meta" "$PROOF/collision-requested.before"
cp "$HOME_DIR/state/occupant.meta" "$PROOF/collision-occupant.before"
lab pane process-info --pane "$(field live herdr_pane_id)" > "$PROOF/collision-process.before"
occupant_pid=$(jq -er '.result.process_info.foreground_processes[0].pid' "$PROOF/collision-process.before")
kill -0 "$occupant_pid" || fail 'collision fixture has no live occupant'
live_cwd=$(lab pane get "$(field live herdr_pane_id)" | jq -er '.result.pane.foreground_cwd')
[ "$live_cwd" = "$(cd "$TMP_ROOT/live" && pwd -P)" ] || fail 'collision process is not in the other worktree'
if "$ROOT/bin/fm-control.sh" live relaunch --note 'Preserve the other worker.' > "$PROOF/collision-relaunch.log" 2>&1; then
  fail 'conflicting ownership relaunch should refuse'
fi
assert_grep 'also recorded by task occupant' "$PROOF/collision-relaunch.log" 'refusal must name the conflicting record'
kill -0 "$occupant_pid" || fail 'relaunch stopped the other worker'
lab pane process-info --pane "$(field live herdr_pane_id)" > "$PROOF/collision-process.after"
cmp "$PROOF/collision-process.before" "$PROOF/collision-process.after" || fail 'relaunch changed the live occupant process'
cmp "$PROOF/collision-requested.before" "$HOME_DIR/state/live.meta" || fail 'refusal changed requested metadata'
cmp "$PROOF/collision-occupant.before" "$HOME_DIR/state/occupant.meta" || fail 'refusal changed occupant metadata'
pass 'conflicting records refuse relaunch despite a matching label and preserve the other worker PID and worktree'

# The same two records, with the process proven inside the requested task's
# own worktree and outside the other claimant's, leave the owner in control.
cp "$PROOF/collision.meta" "$HOME_DIR/state/live.meta"
awk -F= -v wt="$TMP_ROOT/foreign" '
  $1 == "worktree" { print "worktree=" wt; next }
  { print }
' "$PROOF/collision-occupant.before" > "$HOME_DIR/state/occupant.meta"
# shellcheck disable=SC2016 # The inner Bash expands positional arguments.
owner_state=$(bash -c '. "$1/bin/fm-backend.sh"; . "$1/bin/fm-control-lib.sh"; fm_control_task_agent_state herdr "$2" "$3" live' \
  _ "$ROOT" "$(field live window)" "$HOME_DIR/state/live.meta" 2> "$PROOF/stale-owner.err") \
  || fail 'the proven owner could not be classified'
[ "$owner_state" = alive ] || { cat "$PROOF/stale-owner.err"; fail "a stale record stranded the proven owner ($owner_state)"; }
kill -0 "$occupant_pid" || fail 'classifying the proven owner stopped it'
rm "$HOME_DIR/state/occupant.meta"
pass 'a stale record naming the same endpoint leaves its proven live owner in control'

# One fixture task in a configured backlog, for the hold rule.
new_task() {  # <home> <id>; the pane runs only its shell
  local home=$1 id=$2 wt="$TMP_ROOT/$2" created ws seed tab pane
  git clone -q "$PROJECT" "$wt"
  git -C "$wt" checkout -qb "fm/$id"
  mkdir -p "$home/data/$id" "$home/state/$id.inbox/handled"
  printf '# Task\n\nContinue the isolated fixture.\n' > "$home/data/$id/brief.md"
  created=$(lab workspace create --cwd "$wt" --label "fm-$id" --no-focus)
  ws=$(printf '%s' "$created" | jq -er '.result.workspace.workspace_id')
  seed=$(printf '%s' "$created" | jq -er '.result.root_pane.pane_id')
  created=$(lab tab create --workspace "$ws" --cwd "$wt" --label "fm-$id" --no-focus)
  tab=$(printf '%s' "$created" | jq -er '.result.tab.tab_id')
  pane=$(printf '%s' "$created" | jq -er '.result.root_pane.pane_id')
  lab pane close "$seed" >/dev/null
  cat > "$home/state/$id.meta" <<META
window=$HERDR_LAB_SESSION:$pane
endpoint_task_id=$id
worktree=$wt
project=$PROJECT
harness=codex
model=default
effort=default
kind=ship
mode=local-only
yolo=off
branch=fm/$id
backend=herdr
spawn_gen=$id-1
herdr_session=$HERDR_LAB_SESSION
herdr_workspace_id=$ws
herdr_tab_id=$tab
herdr_pane_id=$pane
META
  printf 'working [at=%s]: building the fix\n' "$(date +%s)" > "$home/state/$id.status"
}
if command -v tasks-axi >/dev/null 2>&1; then
  HELD_HOME="$TMP_ROOT/held-home"
  mkdir -p "$HELD_HOME/state" "$HELD_HOME/config" "$HELD_HOME/data"
  fm_test_tasks_toml "$HELD_HOME/.tasks.toml"
  printf '%s\n' '# Backlog' '' '## In flight' '' '## Queued' '' '## Done' > "$HELD_HOME/data/backlog.md"
  tasks-axi add held 'held fixture' --kind ship --file "$HELD_HOME/data/backlog.md" >/dev/null
  tasks-axi start held --file "$HELD_HOME/data/backlog.md" >/dev/null
  new_task "$HELD_HOME" held
  printf 'parked change\n' > "$TMP_ROOT/held/parked.txt"
  held_field() { sed -n "s/^$1=//p" "$HELD_HOME/state/held.meta"; }
  FM_HOME="$HELD_HOME" "$ROOT/bin/fm-presentation-close.sh" held
  lab workspace get "$(held_field herdr_workspace_id)" >/dev/null || fail 'an unheld stopped worker lost its tab'
  tasks-axi hold held --reason 'quota exhausted' --kind external --file "$HELD_HOME/data/backlog.md" >/dev/null
  FM_HOME="$HELD_HOME" "$ROOT/bin/fm-presentation-close.sh" held
  [ "$(held_field presentation)" = closed ] \
    || { cat "$HELD_HOME/state/held.presentation-close.log"; fail 'a held task kept its tab'; }
  if lab workspace get "$(held_field herdr_workspace_id)" >/dev/null 2>&1; then
    fail 'the held task workspace survived its recorded closure'
  fi
  [ "$(cat "$TMP_ROOT/held/parked.txt")" = 'parked change' ] || fail 'closing a held tab lost uncommitted work'
  [ "$(git -C "$TMP_ROOT/held" symbolic-ref HEAD)" = refs/heads/fm/held ] || fail 'closing a held tab changed its branch'
  pass 'a held task with no running agent closes its tab and keeps its work'
else
  printf 'ok - skipped the held-task case (tasks-axi is not installed)\n'
fi

# A validation run whose code identity cannot be verified (TOOL-220). The
# stand-in reader returns the exact crew-state line such a run produces, so
# only the close rule's ordering is under test, not run attribution.
CREW_LINE_BIN="$TMP_ROOT/crew-line-bin"
mkdir -p "$CREW_LINE_BIN"
cat > "$CREW_LINE_BIN/fm-crew-state.sh" <<'SH'
#!/usr/bin/env bash
cat "$FM_TEST_CREW_LINE"
SH
chmod +x "$CREW_LINE_BIN/fm-crew-state.sh"
UNVERIFIED_LINE='state: unknown · source: run-step · selected run code identity unverified; run ids: R1'
VERIFIED_LINE='state: working · source: run-step · running: review'
close_with_line() {  # <home> <id> <crew line>
  printf '%s\n' "$3" > "$TMP_ROOT/crew-line"
  FM_HOME="$1" FM_CREW_STATE_BIN="$CREW_LINE_BIN/fm-crew-state.sh" FM_TEST_CREW_LINE="$TMP_ROOT/crew-line" \
    "$ROOT/bin/fm-presentation-close.sh" "$2"
}
keeps_tab() {  # <home> <id> <why>
  [ -z "$(sed -n 's/^presentation=//p' "$1/state/$2.meta")" ] || fail "$3 was recorded closed"
  lab workspace get "$(sed -n 's/^herdr_workspace_id=//p' "$1/state/$2.meta")" >/dev/null || fail "$3 lost its tab"
}
new_task "$HOME_DIR" unverified
close_with_line "$HOME_DIR" unverified "$UNVERIFIED_LINE"
keeps_tab "$HOME_DIR" unverified 'an unverified run with no stop on record'
printf 'spawn_gen=unverified-0\nstopped_at=1\n' > "$HOME_DIR/state/unverified.control-stopped"
close_with_line "$HOME_DIR" unverified "$UNVERIFIED_LINE"
keeps_tab "$HOME_DIR" unverified 'an unverified run stopped in an earlier generation'
printf 'spawn_gen=unverified-1\nstopped_at=1\n' > "$HOME_DIR/state/unverified.control-stopped"
close_with_line "$HOME_DIR" unverified "$VERIFIED_LINE"
keeps_tab "$HOME_DIR" unverified 'a verified live run'
pass 'a verified live run, or an unverified one without a stop of this generation, keeps its tab'
close_with_line "$HOME_DIR" unverified "$UNVERIFIED_LINE"
[ "$(field unverified presentation)" = closed ] \
  || { cat "$HOME_DIR/state/unverified.presentation-close.log"; fail 'a worker stopped on purpose kept its tab behind an unverified run'; }
if lab workspace get "$(field unverified herdr_workspace_id)" >/dev/null 2>&1; then
  fail 'the stopped worker tab survived its recorded closure'
fi
[ "$(git -C "$TMP_ROOT/unverified" symbolic-ref HEAD)" = refs/heads/fm/unverified ] || fail 'closing the tab changed the branch'
pass 'a worker stopped on purpose closes its tab even while its run identity is unverified'
if command -v tasks-axi >/dev/null 2>&1; then
  tasks-axi add callheld 'captain call fixture' --kind ship --file "$HELD_HOME/data/backlog.md" >/dev/null
  tasks-axi start callheld --file "$HELD_HOME/data/backlog.md" >/dev/null
  new_task "$HELD_HOME" callheld
  close_with_line "$HELD_HOME" callheld "$UNVERIFIED_LINE"
  keeps_tab "$HELD_HOME" callheld 'an unverified run with no captain call'
  FM_HOME="$HELD_HOME" "$ROOT/bin/fm-captain-hold.sh" hold callheld --reason 'pick a path' >/dev/null
  close_with_line "$HELD_HOME" callheld "$UNVERIFIED_LINE"
  [ "$(sed -n 's/^presentation=//p' "$HELD_HOME/state/callheld.meta")" = closed ] \
    || { cat "$HELD_HOME/state/callheld.presentation-close.log"; fail 'an open captain call kept its tab behind an unverified run'; }
  pass 'an open captain call closes its tab even while its run identity is unverified'
else
  printf 'ok - skipped the captain-call case (tasks-axi is not installed)\n'
fi

# A stopped worker whose branch holds unlanded work: exit closes its tab, and
# resume reopens the saved conversation in a new tab on the same branch.
new_task "$HOME_DIR" parked
git -C "$TMP_ROOT/parked" -c user.name=Tests -c user.email=tests@example.invalid \
  commit --allow-empty -qm 'parked work'
printf 'uncommitted\n' > "$TMP_ROOT/parked/draft.txt"
parked_head=$(git -C "$TMP_ROOT/parked" rev-parse HEAD)
uuid=11111111-2222-4333-8444-555555555555
session_root="$TMP_ROOT/codex-home"
mkdir -p "$session_root/sessions/2026/12/04"
jq -cn --arg id "$uuid" --arg cwd "$TMP_ROOT/parked" '{type:"session_meta",payload:{id:$id,cwd:$cwd}}' \
  > "$session_root/sessions/2026/12/04/rollout-date-$uuid.jsonl"
printf 'agent_session_id=%s\nagent_session_root=%s\n' "$uuid" "$session_root" >> "$HOME_DIR/state/parked.meta"
parked_ws=$(field parked herdr_workspace_id)
# The agent already exited; its registration lingers over a shell-only pane.
lab pane report-agent "$(field parked herdr_pane_id)" --source fixture --agent codex --state idle >/dev/null
out=$("$ROOT/bin/fm-control.sh" parked exit 2>&1) || { printf '%s\n' "$out"; fail 'stopping the parked worker failed'; }
case "$out" in *' presentation=closed'*) ;; *) fail "stopping the worker kept its tab: $out" ;; esac
if lab workspace get "$parked_ws" >/dev/null 2>&1; then fail 'the stopped worker tab survived'; fi
[ "$(field parked presentation)" = closed ] || fail 'the stopped worker closure is not recorded'
[ "$(git -C "$TMP_ROOT/parked" rev-parse HEAD)" = "$parked_head" ] || fail 'closing the tab moved the parked branch'
[ "$(git -C "$TMP_ROOT/parked" symbolic-ref HEAD)" = refs/heads/fm/parked ] || fail 'closing the tab changed the branch'
[ "$(cat "$TMP_ROOT/parked/draft.txt")" = uncommitted ] || fail 'closing the tab lost uncommitted work'
pass 'stopping a worker closes its tab and keeps its unlanded branch and uncommitted work'
out=$(launch_control parked resume 2>&1) \
  || { printf '%s\n' "$out"; fail 'resuming the parked worker failed'; }
case "$out" in *"resumed parked session=$uuid"*) ;; *) fail "resume did not reopen the saved conversation: $out" ;; esac
[ -z "$(field parked presentation)" ] || fail 'resume kept the closed marker'
[ "$(field parked spawn_gen)" != parked-1 ] || fail 'resume kept the stopped generation, so its stop record still applies'
lab workspace get "$(field parked herdr_workspace_id)" >/dev/null || fail 'resume did not reopen a tab'
[ -e "$HOME_DIR/state/parked.inbox/proceeded" ] || fail 'the resumed agent did not start'
[ "$(git -C "$TMP_ROOT/parked" rev-parse HEAD)" = "$parked_head" ] || fail 'resume moved the parked branch'
[ "$(git -C "$TMP_ROOT/parked" symbolic-ref HEAD)" = refs/heads/fm/parked ] || fail 'resume changed the branch'
[ "$(cat "$TMP_ROOT/parked/draft.txt")" = uncommitted ] || fail 'resume lost uncommitted work'
"$ROOT/bin/fm-presentation-close.sh" parked
lab workspace get "$(field parked herdr_workspace_id)" >/dev/null || fail 'the resumed live worker lost its tab'
pass 'resume reopens a stopped worker in a new tab on its unlanded branch'
# Stopping the resumed worker closes the tab the resume opened.
stop_worker() {  # <id>: end the fixture agent, then stop through the control plane
  local id=$1 ws out
  ws=$(field "$id" herdr_workspace_id)
  lab pane send-keys "$(field "$id" herdr_pane_id)" ctrl+c >/dev/null
  sleep 0.5
  out=$("$ROOT/bin/fm-control.sh" "$id" exit 2>&1) || { printf '%s\n' "$out"; fail "stopping $id failed"; }
  case "$out" in *' presentation=closed'*) ;; *)
    cat "$HOME_DIR/state/$id.presentation-close.log" 2>/dev/null || true
    fail "stopping $id kept its tab: $out" ;;
  esac
  if lab workspace get "$ws" >/dev/null 2>&1; then fail "the stopped $id tab survived"; fi
}
stop_worker parked
[ "$(cat "$TMP_ROOT/parked/draft.txt")" = uncommitted ] || fail 'closing the resumed tab lost uncommitted work'
pass 'stopping a resumed worker closes the tab its resume opened'

# A read-only viewer left beside a stopped worker in its tab (TOOL-213). The
# stand-in's real command line is "no-mistakes attach --run R1", as the live
# no-mistakes view's is; only the process proves it, never the pane title.
VIEWER_DIR="$TMP_ROOT/viewer-standin"
mkdir -p "$VIEWER_DIR"
printf 'sleep 900;\n' > "$VIEWER_DIR/attach"
VIEWER_CMD="(cd $VIEWER_DIR && exec -a no-mistakes perl attach --run R1)"
beside() {  # <id> <command>: run <command> in a new pane beside the worker's
  local pane
  pane=$(lab pane split "$(field "$1" herdr_pane_id)" --direction down --ratio 0.55 \
    --cwd "$(field "$1" worktree)" --no-focus | jq -er '.result.pane.pane_id')
  lab pane rename "$pane" no-mistakes >/dev/null
  lab pane run "$pane" "$2" >/dev/null
  printf '%s' "$pane"
}
wait_args() {  # <pattern>: wait until a process whose command line matches <pattern> runs
  local n
  for n in $(seq 1 50); do
    ! pgrep -f -- "$1" >/dev/null || return 0
    sleep 0.2
  done
  fail "no process ran: $1"
}
if command -v perl >/dev/null 2>&1; then
  new_task "$HOME_DIR" viewer
  printf 'paused: waiting for review\n' > "$HOME_DIR/state/viewer.status"
  lab pane report-agent "$(field viewer herdr_pane_id)" --source fixture --agent codex --state idle >/dev/null
  viewer_ws=$(field viewer herdr_workspace_id)
  viewer_pane=$(beside viewer "$VIEWER_CMD")
  new_task "$HOME_DIR" besidebusy
  printf 'paused: waiting for review\n' > "$HOME_DIR/state/besidebusy.status"
  beside besidebusy 'exec /bin/sleep 901' >/dev/null
  new_task "$HOME_DIR" liveview
  lab pane run "$(field liveview herdr_pane_id)" 'exec -a codex /bin/sleep 902' >/dev/null
  lab pane report-agent "$(field liveview herdr_pane_id)" --source fixture --agent codex --state working >/dev/null
  beside liveview "$VIEWER_CMD" >/dev/null
  wait_args 'no-mistakes attach --run R1'
  wait_args 'sleep 901'
  wait_args 'codex 902'
  for id in viewer besidebusy liveview; do "$ROOT/bin/fm-presentation-close.sh" "$id"; done
  [ "$(field viewer presentation)" = closed ] \
    || { cat "$HOME_DIR/state/viewer.presentation-close.log"; fail 'a stopped worker beside a viewer kept its tab'; }
  if lab workspace get "$viewer_ws" >/dev/null 2>&1; then fail 'the stopped worker tab with a viewer survived'; fi
  if lab pane get "$viewer_pane" >/dev/null 2>&1; then fail 'the viewer pane survived its tab'; fi
  [ "$(git -C "$TMP_ROOT/viewer" symbolic-ref HEAD)" = refs/heads/fm/viewer ] || fail 'closing the viewer tab changed the branch'
  pass 'a stopped worker whose tab also holds a no-mistakes viewer loses the whole tab'
  lab workspace get "$(field besidebusy herdr_workspace_id)" >/dev/null || fail 'a tab with an unknown busy process closed'
  [ -z "$(field besidebusy presentation)" ] || fail 'a tab with an unknown busy process was recorded closed'
  grep -F 'not a known viewer' "$HOME_DIR/state/besidebusy.presentation-close.log" >/dev/null \
    || { cat "$HOME_DIR/state/besidebusy.presentation-close.log"; fail 'the busy-pane refusal was not recorded'; }
  pass 'a stopped worker whose tab also runs an unknown process keeps its tab'
  lab workspace get "$(field liveview herdr_workspace_id)" >/dev/null || fail 'a live worker beside a viewer lost its tab'
  [ -z "$(field liveview presentation)" ] || fail 'a live worker beside a viewer was recorded closed'
  pass 'a live worker keeps its tab even beside a viewer'
  # A finished worker past its grace period is stopped by the sweep, and its
  # whole tab, viewer included, then closes; one that finished just now stays.
  # The stand-in has Claude's boxed composer and leaves on a submitted /exit;
  # an idle Claude hook record is what lets the sweep see the worker idle.
  # It runs as a child of the pane shell, as a real worker does, so its exit
  # leaves that shell rather than the pane itself disappearing.
  cat > "$TMP_ROOT/claude-standin.pl" <<'PL'
use strict; use warnings; use utf8;
binmode STDOUT, ':encoding(UTF-8)';
$| = 1;
system('stty raw -echo');
my $buf = '';
sub draw {
  print "\e[2J\e[H\x{256d}" . ("\x{2500}" x 38) . "\x{256e}\r\n";
  printf "\x{2502} > %-35s\x{2502}\r\n", $buf;
  print "\x{2570}" . ("\x{2500}" x 38) . "\x{256f}\r\n";
}
draw();
while (sysread(STDIN, my $c, 1)) {
  if ($c eq "\r" || $c eq "\n") {
    if ($buf =~ m{/exit}) { system('stty sane'); exit 0; }
    $buf = '';
  } elsif ($c eq "\x7f" || $c eq "\x08") { chop $buf; }
  elsif ($c eq "\x03" || $c eq "\e") { $buf = ''; }
  elsif ($c ge ' ') { $buf .= $c; }
  draw();
}
PL
  finished_task() {  # <id> <done-epoch>: an idle Claude-shaped worker beside a viewer
    local id=$1
    new_task "$HOME_DIR" "$id"
    awk '{ print ($0 == "harness=codex") ? "harness=claude" : $0 }' "$HOME_DIR/state/$id.meta" \
      > "$HOME_DIR/state/$id.meta.tmp" && mv "$HOME_DIR/state/$id.meta.tmp" "$HOME_DIR/state/$id.meta"
    printf 'done [at=%s]: ready in branch fm/%s\n' "$2" "$id" > "$HOME_DIR/state/$id.status"
    printf 'g1\n' > "$HOME_DIR/state/$id.busy-gen"
    printf 'v1 gen=g1 seq=1 state=idle source=claude-hook event=Stop ts=%s\n' "$(date +%s)" \
      > "$HOME_DIR/state/$id.busy-state"
    lab pane run "$(field "$id" herdr_pane_id)" "(exec -a claude perl $TMP_ROOT/claude-standin.pl)" >/dev/null
    lab pane report-agent "$(field "$id" herdr_pane_id)" --source fixture --agent claude --state idle >/dev/null
    beside "$id" "$VIEWER_CMD"
  }
  finished_viewer=$(finished_task finished "$(( $(date +%s) - 3600 ))")
  finished_ws=$(field finished herdr_workspace_id)
  finished_task freshdone "$(date +%s)" >/dev/null
  wait_args "claude $TMP_ROOT/claude-standin.pl"
  sleep 1
  FM_PRESENTATION_FINISHED_GRACE_SECS=600 "$ROOT/bin/fm-presentation-close.sh" --sweep > "$PROOF/finished-sweep.log" 2>&1
  [ "$(field finished presentation)" = closed ] \
    || { cat "$PROOF/finished-sweep.log" "$HOME_DIR/state/finished.presentation-close.log"; fail 'a finished worker beside a viewer kept its tab'; }
  if lab workspace get "$finished_ws" >/dev/null 2>&1; then fail 'the finished worker tab survived'; fi
  if lab pane get "$finished_viewer" >/dev/null 2>&1; then fail 'the finished worker viewer survived its tab'; fi
  pass 'a finished worker beside a no-mistakes viewer is stopped after its grace period and its whole tab closes'
  lab workspace get "$(field freshdone herdr_workspace_id)" >/dev/null || fail 'a worker that just finished lost its tab'
  [ -z "$(field freshdone presentation)" ] || fail 'a worker that just finished was recorded closed'
  pass 'a worker that finished inside its grace period keeps its tab and agent'
else
  printf 'ok - skipped the viewer cases (perl is not installed)\n'
fi

# Projected relaunch and the one-time repair rename spaces, which only the real
# server implements; the recording CLI covers the flat cases above.
if [ "${FM_PRESENTATION_STUB:-0}" != 1 ]; then
  printf 'on\n' > "$HOME_DIR/config/herdr-presentation-spaces"
  lab workspace create --cwd "$TMP_ROOT" --label firstmate --no-focus > "$PROOF/parent.json"
  parent_ws=$(jq -er '.result.workspace.workspace_id' "$PROOF/parent.json")
  label_of() { lab workspace get "$1" | jq -er '.result.workspace.label' | sed -E 's/^([^ ]+ )*(└ |fm-)/\2/'; }
  journal_field() { sed -n "s/^$2=//p" "$HOME_DIR/state/$1.herdr-presentation"; }
  # A relaunched worker whose tab is gone gets the projected space a fresh spawn
  # gets, and its journal binds the new space, so its stop closes that tab.
  assert_projected() {  # <id>
    local id=$1 ws
    ws=$(field "$id" herdr_workspace_id)
    [ "$(journal_field "$id" version)" = 2 ] || fail "$id journal is not an exact binding"
    [ "$(journal_field "$id" workspace_id)" = "$ws" ] || fail "$id journal names another space"
    [ "$(journal_field "$id" tab_id)" = "$(field "$id" herdr_tab_id)" ] || fail "$id journal names another tab"
    [ "$(journal_field "$id" pane_id)" = "$(field "$id" herdr_pane_id)" ] || fail "$id journal names another pane"
    [ "$(journal_field "$id" parent_workspace_id)" = "$parent_ws" ] || fail "$id journal names another parent"
    [ "$(label_of "$ws")" = "└ $id · p:$(journal_field "$id" projection_id)" ] \
      || fail "$id space is not labeled like a fresh spawn: $(label_of "$ws")"
    lab tab list --workspace "$ws" | jq -e --arg t "fm-$id" '[.result.tabs[].label] == [$t]' >/dev/null \
      || fail "$id tab is not labeled fm-$id"
  }
  new_task "$HOME_DIR" moved
  printf 'paused: waiting for review\n' > "$HOME_DIR/state/moved.status"
  "$ROOT/bin/fm-presentation-close.sh" moved
  [ "$(field moved presentation)" = closed ] || fail 'the waiting worker kept its tab'
  launch_control moved relaunch --note 'Continue in a projected tab.' > "$PROOF/moved-relaunch.log" 2>&1 \
    || { cat "$PROOF/moved-relaunch.log"; fail 'relaunching the closed worker failed'; }
  assert_projected moved
  first_token=$(journal_field moved projection_id)
  stop_worker moved
  pass 'a relaunched worker gets a projected tab bound in its journal, and stopping it closes that tab'
  launch_control moved relaunch --note 'Continue once more.' > "$PROOF/moved-relaunch-2.log" 2>&1 \
    || { cat "$PROOF/moved-relaunch-2.log"; fail 'relaunching the worker again failed'; }
  assert_projected moved
  [ "$(journal_field moved projection_id)" = "$first_token" ] || fail 'a second relaunch changed the space label'
  stop_worker moved
  [ "$(git -C "$TMP_ROOT/moved" symbolic-ref HEAD)" = refs/heads/fm/moved ] || fail 'relaunches changed the branch'
  pass 'a second relaunch keeps the same label and its stop closes the tab again'

  # One-time repair of plain fm-<id> spaces. A live recorded worker is
  # re-adopted; a waiting one whose agent exited closes; a space the task does
  # not record, or no task records, closes only when it holds just a shell.
  new_task "$HOME_DIR" adopt
  lab pane run "$(field adopt herdr_pane_id)" 'exec -a codex /bin/sleep 900' >/dev/null
  lab pane report-agent "$(field adopt herdr_pane_id)" --source fixture --agent codex --state working >/dev/null
  lab pane process-info --pane "$(field adopt herdr_pane_id)" > "$PROOF/adopt.process.before"
  new_task "$HOME_DIR" waiting
  printf 'paused: waiting for review\n' > "$HOME_DIR/state/waiting.status"
  orphan_space() {  # <label> [command]
    local created ws seed pane
    created=$(lab workspace create --cwd "$TMP_ROOT" --label "$1" --no-focus)
    ws=$(printf '%s' "$created" | jq -er '.result.workspace.workspace_id')
    seed=$(printf '%s' "$created" | jq -er '.result.root_pane.pane_id')
    created=$(lab tab create --workspace "$ws" --cwd "$TMP_ROOT" --label "$1" --no-focus)
    pane=$(printf '%s' "$created" | jq -er '.result.root_pane.pane_id')
    lab pane close "$seed" >/dev/null
    [ -z "${2:-}" ] || lab pane run "$pane" "$2" >/dev/null
    printf '%s' "$ws"
  }
  stray_ws=$(orphan_space fm-moved)
  ghost_ws=$(orphan_space fm-ghost)
  busy_ws=$(orphan_space fm-busy 'exec /bin/sleep 900')
  sleep 1
  for id in adopt waiting; do cp "$HOME_DIR/state/$id.meta" "$PROOF/$id.meta.repair-before"; done
  lab workspace list > "$PROOF/repair.before.json"
  "$ROOT/bin/fm-presentation-close.sh" --repair --dry-run > "$PROOF/repair-dry-run.txt"
  cat "$PROOF/repair-dry-run.txt"
  lab workspace list > "$PROOF/repair.after-dry-run.json"
  jq -S '[.result.workspaces[] | {workspace_id, label}]' "$PROOF/repair.before.json" > "$PROOF/a.json"
  jq -S '[.result.workspaces[] | {workspace_id, label}]' "$PROOF/repair.after-dry-run.json" > "$PROOF/b.json"
  cmp "$PROOF/a.json" "$PROOF/b.json" || fail 'the dry run changed a space'
  [ ! -e "$HOME_DIR/state/adopt.herdr-presentation" ] || fail 'the dry run wrote a journal'
  grep -F "fm-adopt (recorded worker adopt): agent live; would re-adopt" "$PROOF/repair-dry-run.txt" >/dev/null \
    || fail 'the dry run did not plan to re-adopt the live worker'
  grep -F "fm-ghost (no local task record): would close" "$PROOF/repair-dry-run.txt" >/dev/null \
    || fail 'the dry run did not plan the unrecorded space'
  pass 'the repair dry run lists its plan and changes nothing'
  "$ROOT/bin/fm-presentation-close.sh" --repair > "$PROOF/repair.txt"
  cat "$PROOF/repair.txt"
  assert_projected adopt
  lab pane process-info --pane "$(field adopt herdr_pane_id)" > "$PROOF/adopt.process.after"
  cmp "$PROOF/adopt.process.before" "$PROOF/adopt.process.after" || fail 'the repair touched the live worker'
  cmp "$PROOF/adopt.meta.repair-before" "$HOME_DIR/state/adopt.meta" || fail 'the repair changed the live task record'
  [ "$(field waiting presentation)" = closed ] || fail 'the repair kept the waiting worker tab'
  for ws in "$stray_ws" "$ghost_ws"; do
    if lab workspace get "$ws" >/dev/null 2>&1; then fail "the repair kept shell-only space $ws"; fi
  done
  lab workspace get "$busy_ws" >/dev/null || fail 'the repair closed a space with a running process'
  lab workspace get "$(field crashed herdr_workspace_id)" >/dev/null || fail 'the repair closed a worker that stopped mid-work'
  [ "$(git -C "$TMP_ROOT/waiting" symbolic-ref HEAD)" = refs/heads/fm/waiting ] || fail 'the repair changed a branch'
  "$ROOT/bin/fm-presentation-close.sh" --repair > "$PROOF/repair-again.txt"
  grep -F 'fm-adopt' "$PROOF/repair-again.txt" && fail 'a second repair revisited the re-adopted worker'
  pass 'the repair re-adopts live workers and closes only agent-free spaces'
  # The re-adopted worker's tab closes like any projected worker once it stops.
  stop_worker adopt
  pass 'a re-adopted worker loses its tab when it stops'
fi
lab tab focus "$anchor_tab" >/dev/null
lab status --json > "$PROOF/herdr-version.json"
