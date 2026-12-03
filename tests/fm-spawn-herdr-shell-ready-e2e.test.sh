#!/usr/bin/env bash
# A real Herdr terminal can accept input without executing it: an exited
# agent's lease wrapper can keep the terminal's foreground until its budget
# owner answers, so the kernel echoes typed text that no shell reads, ignores
# ctrl+c, and the shell later drops it. Model that holder as a foreground job
# that ignores SIGINT and never reads, then prove one production relaunch uses a
# fresh terminal and preserves work. No model runtime or model tokens are
# needed; an executable records where it actually ran. Every Herdr call goes
# through the isolated named-session helper.
set -eu

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
fm_live_gate default-on FM_HERDR_SHELL_READY_E2E herdr jq
# shellcheck source=tests/herdr-test-safety.sh
. "$ROOT/tests/herdr-test-safety.sh"
herdr_forget_inherited_pane

HERDR_LAB_HELPER=${HERDR_LAB_HELPER:-$ROOT/bin/fm-herdr-lab.sh}
HERDR_ORIGINAL_PATH=$PATH
HERDR_LAB_SESSION=$("$HERDR_LAB_HELPER" name tool-79)
TMP_ROOT=$(fm_test_tmproot fm-herdr-shell-ready)
ID="shell-ready-$$"
HOLDER_PID=
FAKEBIN="$TMP_ROOT/bin"
HOME_DIR="$TMP_ROOT/home"
PROJECT="$TMP_ROOT/project"
WT="$TMP_ROOT/worktree"
HERDR_TEST_CALLS="$TMP_ROOT/herdr-calls"
export HERDR_LAB_HELPER HERDR_ORIGINAL_PATH HERDR_LAB_SESSION HERDR_TEST_CALLS
cleanup() {
  local status=$? dir
  trap - EXIT
  [ -z "$HOLDER_PID" ] || kill "$HOLDER_PID" 2>/dev/null || true
  env PATH="$HERDR_ORIGINAL_PATH" "$HERDR_LAB_HELPER" teardown "$HERDR_LAB_SESSION" || status=1
  for dir in "/tmp/fm-$ID" "/tmp/fm-$ID+"*; do
    [ ! -d "$dir" ] || fm_test_remove_tree "$dir"
  done
  fm_test_cleanup
  exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
"$HERDR_LAB_HELPER" provision "$HERDR_LAB_SESSION"
lab() { env PATH="$HERDR_ORIGINAL_PATH" "$HERDR_LAB_HELPER" run "$HERDR_LAB_SESSION" "$@"; }

mkdir -p "$FAKEBIN" "$HOME_DIR/state" "$HOME_DIR/config" "$HOME_DIR/data/$ID"
cat > "$FAKEBIN/herdr" <<'SH'
#!/usr/bin/env bash
set -eu
printf '%s\n' "$*" >> "$HERDR_TEST_CALLS"
args=("$@")
last=$((${#args[@]} - 1)); flag=$((last - 1))
if [ "$flag" -ge 0 ] && [ "${args[$flag]}" = --session ]; then
  [ "${args[$last]}" = "$HERDR_LAB_SESSION" ] || exit 9
  unset 'args[last]' 'args[flag]'
fi
for arg in "${args[@]}"; do case "$arg" in --session|--session=*) exit 9 ;; esac; done
exec env PATH="$HERDR_ORIGINAL_PATH" "$HERDR_LAB_HELPER" run "$HERDR_LAB_SESSION" "${args[@]}"
SH
chmod +x "$FAKEBIN/herdr"
fm_git_worktree "$PROJECT" "$WT" "fm/$ID"
printf 'uncommitted work\n' > "$WT/preserved.txt"
cat > "$HOME_DIR/data/$ID/brief.md" <<EOF
# Task
## Captain's intent
Verify recovery of a stopped shell without changing project files.

## Firstmate spec
Run the inert launch marker in the recorded local copy.

Delivery contract: mode=local-only
Ship branch: fm/$ID
EOF
CREATE=$(lab workspace create --cwd "$WT" --label tool-79-shell --no-focus)
WS=$(printf '%s' "$CREATE" | jq -er '.result.workspace.workspace_id')
CREATE=$(lab tab create --workspace "$WS" --cwd "$WT" --label "fm-$ID" --no-focus)
PANE=$(printf '%s' "$CREATE" | jq -er '.result.root_pane.pane_id')
TAB=$(printf '%s' "$CREATE" | jq -er '.result.tab.tab_id')
fm_write_meta "$HOME_DIR/state/$ID.meta" \
  "window=$HERDR_LAB_SESSION:$PANE" "endpoint_task_id=$ID" \
  "worktree=$WT" "project=$PROJECT" harness=codex kind=ship \
  mode=local-only yolo=off "branch=fm/$ID" backend=herdr \
  "herdr_session=$HERDR_LAB_SESSION" "herdr_workspace_id=$WS" \
  "herdr_tab_id=$TAB" "herdr_pane_id=$PANE"
printf 'paused [wait=captain]: waiting for a choice\n' > "$HOME_DIR/state/$ID.status"
for ((i = 0; i < 100; i++)); do
  if [ "$((i % 10))" -eq 0 ]; then
    lab pane run "$PANE" ": > '$TMP_ROOT/shell-ready'" >/dev/null
  fi
  [ ! -e "$TMP_ROOT/shell-ready" ] || break
  sleep 0.1
done
[ -e "$TMP_ROOT/shell-ready" ] || fail 'the original shell never became ready before fault injection'
lab pane run "$PANE" "sh -c 'echo \$\$ > \"$TMP_ROOT/holder.pid\"; trap \"\" INT; exec sleep 600'" >/dev/null
for _ in $(seq 1 50); do
  [ ! -s "$TMP_ROOT/holder.pid" ] || break
  sleep 0.1
done
[ -s "$TMP_ROOT/holder.pid" ] || fail 'the terminal holder never started'
HOLDER_PID=$(cat "$TMP_ROOT/holder.pid")
lab pane run "$PANE" ": > '$TMP_ROOT/ignored-command'" >/dev/null \
  || fail 'the transport did not accept input to the held terminal'
lab pane send-keys "$PANE" ctrl+c >/dev/null || fail 'could not send ctrl+c to the held terminal'
sleep 0.5
[ ! -e "$TMP_ROOT/ignored-command" ] || fail 'the held terminal executed input'
kill -0 "$HOLDER_PID" 2>/dev/null || fail 'ctrl+c released the held terminal, so the fault was not modelled'

# Record actual execution, not transport acceptance or the shell's old cwd.
cat > "$FAKEBIN/codex" <<EOF
#!/usr/bin/env bash
[ -n "\${HERDR_PANE_ID:-}" ] || exit 1
printf '%s\n' "\$HERDR_PANE_ID" > '$TMP_ROOT/launched-pane'
pwd -P > '$TMP_ROOT/launched-cwd'
EOF
chmod +x "$FAKEBIN/codex"
OUT=$(env PATH="$FAKEBIN:$HERDR_ORIGINAL_PATH" FM_HOME="$HOME_DIR" \
  FM_SPAWN_NO_GUARD=1 HERDR_SESSION="$HERDR_LAB_SESSION" \
  bash "$ROOT/bin/fm-spawn.sh" "$ID" --relaunch --harness "$FAKEBIN/codex marker" 2>&1) \
  || fail "held-terminal relaunch failed: $OUT"
for _ in $(seq 1 100); do
  [ ! -e "$TMP_ROOT/launched-cwd" ] || break
  sleep 0.1
done
[ -e "$TMP_ROOT/launched-cwd" ] || fail 'the replacement launch never executed'
NEW_PANE=$(sed -n 's/^herdr_pane_id=//p' "$HOME_DIR/state/$ID.meta")
[ "$NEW_PANE" != "$PANE" ] || fail 'relaunch adopted the held terminal'
[ "$(cat "$TMP_ROOT/launched-pane")" = "$NEW_PANE" ] || fail 'launch ran outside the rebound terminal'
[ "$(cat "$TMP_ROOT/launched-cwd")" = "$(cd "$WT" && pwd -P)" ] || fail 'launch ran outside the recorded local copy'
[ "$(cat "$WT/preserved.txt")" = 'uncommitted work' ] || fail 'relaunch changed uncommitted work'
assert_contains "$(cat "$HOME_DIR/state/$ID.status")" 'waiting for a choice' 'relaunch lost the parked decision'
assert_not_contains "$(cat "$HERDR_TEST_CALLS")" "pane send-text $PANE " 'a launch was sent to the unresponsive terminal'
kill "$HOLDER_PID"
HOLDER_PID=
pass 'real Herdr: one relaunch replaces a terminal held by a non-reading foreground job and executes in the preserved local copy'
