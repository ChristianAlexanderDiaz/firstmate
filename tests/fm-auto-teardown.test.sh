#!/usr/bin/env bash
# Task-scoped cleanup after handling acknowledgements and ordinary teardown safety.
set -eu
export FM_GITHUB_CACHE_TTL=0
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
TMP_ROOT=$(fm_test_tmproot fm-auto-teardown)
# shellcheck source=bin/fm-pr-lib.sh
. "$ROOT/bin/fm-pr-lib.sh"
# shellcheck source=bin/fm-gate-refuse-lib.sh
. "$ROOT/bin/fm-gate-refuse-lib.sh"
LAB_MODE=0

make_case() {
  CASE="$TMP_ROOT/$1"
  mkdir -p "$CASE"
  if [ "$LAB_MODE" -eq 1 ]; then
    fm_gate_lab_mark "$CASE" || fail 'could not mark empty lab home'
    mkdir -p "$CASE/projects"
  fi
  mkdir -p "$CASE/state" "$CASE/config" "$CASE/data/task-a" "$CASE/user-home"
  FAKEBIN=$(fm_fakebin "$CASE")
  fm_fake_exit0 "$FAKEBIN" tmux treehouse no-mistakes gh gh-axi herdr
  cat > "$FAKEBIN/tmux" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  list-windows) printf 'fm-task-a\nfm-task-b\n' ;;
  capture-pane) cat "$FM_HOME/pane-output" 2>/dev/null || printf 'idle\n' ;;
esac
exit 0
SH
  fm_git_worktree "$CASE/project" "$CASE/wt" fm/task-a
  printf 'manual\n' > "$CASE/config/backlog-backend"
  : > "$CASE/config/supervision-host-off"
  : > "$CASE/config/auto-teardown"
  touch "$CASE/state/.last-watcher-beat"
  fm_write_meta "$CASE/state/task-a.meta" \
    window=firstmate:fm-task-a endpoint_task_id=task-a \
    "project=$CASE/project" "worktree=$CASE/wt" kind=ship mode=local-only \
    branch=fm/task-a spawn_gen=auto-teardown-test harness=claude
  printf 'done: ready in branch fm/task-a\n' > "$CASE/state/task-a.status"
  printf 'change\n' > "$CASE/wt/change"
  git -C "$CASE/wt" add change
  git -C "$CASE/wt" -c user.name=Tests -c user.email=tests@example.invalid commit -qm change
  in_home "$ROOT/bin/fm-busy-event.sh" arm "$CASE/state" task-a --state idle --source claude-hook --event Stop >/dev/null
}
in_home() {
  local lab_env=()
  if [ "$LAB_MODE" -eq 1 ]; then
    lab_env=(env -u FM_DATA_OVERRIDE FM_GATE_REFUSE_BYPASS=0 NO_MISTAKES_GATE=test)
  fi
  env -u FM_TRACE_CONTEXT FM_ROOT_OVERRIDE='' FM_HOME="$CASE" \
    HOME="$CASE/user-home" FM_STATE_OVERRIDE="$CASE/state" FM_CONFIG_OVERRIDE="$CASE/config" \
    FM_DATA_OVERRIDE="$CASE/data" FM_SUPERVISION_ACTOR=main PATH="$FAKEBIN:$PATH" "${lab_env[@]}" "$@"
}
run_auto() { in_home "$ROOT/bin/fm-auto-teardown.sh" task-a; }
retained() { [ -f "$CASE/state/task-a.meta" ] && [ -d "$CASE/wt" ] || fail 'task was removed'; }
retired() { [ ! -e "$CASE/state/task-a.meta" ] || fail "task was retained: ${OUT:-}"; }
land() { git -C "$CASE/project" merge --ff-only fm/task-a >/dev/null; }

enqueue() {
  # shellcheck disable=SC2016 # The child shell expands its positional arguments.
  in_home bash -c '. "$1/bin/fm-wake-lib.sh"; fm_wake_append "$2" "$3" "$4"' _ "$ROOT" "$1" "$2" "${3:-wake}"
}
present_wakes() {
  OUT=$(in_home "$ROOT/bin/fm-wake-drain.sh" 2>&1)
  CUTOFF=$(printf '%s\n' "$OUT" | sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) --recovery-generation .*/\1/p')
  GENERATION=$(printf '%s\n' "$OUT" | sed -n 's/^WAKE_ACK_REQUIRED:.*--recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p')
  [ -n "$CUTOFF" ] && [ -n "$GENERATION" ] || fail "drain did not provide an acknowledgement: $OUT"
}
ack_wakes() {
  OUT=$(in_home "$ROOT/bin/fm-wake-drain.sh" --ack-through "${1:-$CUTOFF}" --recovery-generation "$GENERATION" 2>&1)
}
ack_task() {
  enqueue signal task-a.status 'signal: task-a.status'
  present_wakes
  retained
  ack_wakes
}
neighbor() {
  fm_git_worktree "$CASE/neighbor-project" "$CASE/neighbor-wt" fm/task-b
  fm_write_meta "$CASE/state/task-b.meta" window=firstmate:fm-task-b endpoint_task_id=task-b \
    "project=$CASE/neighbor-project" "worktree=$CASE/neighbor-wt" kind=ship mode=local-only \
    branch=fm/task-b spawn_gen=neighbor-generation harness=claude
  printf 'done: ready in branch fm/task-b\n' > "$CASE/state/task-b.status"
  in_home "$ROOT/bin/fm-busy-event.sh" arm "$CASE/state" task-b --state idle --source claude-hook --event Stop >/dev/null
  in_home "$ROOT/bin/fm-auto-teardown.sh" --eligible task-b neighbor-generation || fail 'neighbor is not independently eligible'
}
neighbor_retained() { [ -f "$CASE/state/task-b.meta" ] && [ -d "$CASE/neighbor-wt" ] || fail 'unacknowledged neighbor was removed'; }

# Eligibility-only regressions never invoke teardown or a runtime lifecycle.
make_case remaining-steps
printf '## Steps left after merge\n- Finish dev setup.\n' > "$CASE/data/task-a/brief.md"
OUT=$(in_home "$ROOT/bin/fm-merge-local.sh" task-a 2>&1)
assert_contains "$OUT" 'merge, 1 step left' 'local landing states remaining work'
assert_contains "$(cat "$CASE/data/task-a/post-merge.md")" '- Finish dev setup.' 'manual backlog still retains next stage'
if in_home "$ROOT/bin/fm-auto-teardown.sh" --eligible task-a auto-teardown-test; then fail 'unfinished ticket became eligible for cleanup'; fi
rc=0
in_home "$ROOT/bin/fm-teardown.sh" task-a > "$CASE/refusal" 2>&1 || rc=$?
[ "$rc" -ne 0 ] || fail 'ordinary cleanup discarded next stage'
assert_contains "$(cat "$CASE/refusal")" 'steps left after merge' 'cleanup names unfinished work'
retained
printf '## Steps left after merge\n\n' > "$CASE/data/task-a/brief.md"
in_home "$ROOT/bin/fm-auto-teardown.sh" --eligible task-a auto-teardown-test || fail 'finished next stage could not be cleaned up'
pass 'landing retains unfinished ticket until remaining steps are cleared'

make_case resolved-completion
land
printf 'resolved [key=review]: recorded\nresolved: acknowledged\n' >> "$CASE/state/task-a.status"
in_home "$ROOT/bin/fm-auto-teardown.sh" --eligible task-a auto-teardown-test || fail 'done followed only by resolutions was not eligible'
printf 'backend=herdr\npresentation=closed\n' >> "$CASE/state/task-a.meta"
in_home "$ROOT/bin/fm-auto-teardown.sh" --eligible task-a auto-teardown-test || fail 'closed presentation hid resolved completion'
printf 'working: resumed\nresolved: acknowledged\n' >> "$CASE/state/task-a.status"
if in_home "$ROOT/bin/fm-auto-teardown.sh" --eligible task-a auto-teardown-test; then fail 'resolved hid resumed work'; fi
printf 'done: ready\nneeds-decision [key=still-open]: choose\nresolved [key=other]: unrelated\n' > "$CASE/state/task-a.status"
if in_home "$ROOT/bin/fm-auto-teardown.sh" --eligible task-a auto-teardown-test; then fail 'unrelated resolution hid open decision'; fi

make_case answered-scout
sed 's/kind=ship/kind=scout/' "$CASE/state/task-a.meta" > "$CASE/meta"
mv "$CASE/meta" "$CASE/state/task-a.meta"
printf 'Findings.\n' > "$CASE/data/task-a/report.md"
fm_test_tasks_toml "$CASE/.tasks.toml"
printf '## In flight\n\n## Queued\n\n## Done\n' > "$CASE/data/backlog.md"
printf 'needs-decision [key=choice]: choose\n' > "$CASE/state/task-a.status"
for call in first second; do
  in_home "$ROOT/bin/fm-captain-hold.sh" hold "$call" --title "$call choice" --reason choose --origin task-a >/dev/null
done
in_home "$ROOT/bin/fm-captain-hold.sh" complete task-a first second >/dev/null
printf 'Use the proposed option.\n' > "$CASE/answer"
in_home "$ROOT/bin/fm-captain-hold.sh" answer first --decision-file "$CASE/answer" >/dev/null
if in_home "$ROOT/bin/fm-auto-teardown.sh" --eligible task-a auto-teardown-test; then fail 'scout with one unanswered call was eligible'; fi
in_home "$ROOT/bin/fm-captain-hold.sh" answer second --decision-file "$CASE/answer" >/dev/null
in_home "$ROOT/bin/fm-auto-teardown.sh" --eligible task-a auto-teardown-test || fail 'fully answered scout was not eligible'
printf 'working: another investigation\n' >> "$CASE/state/task-a.status"
if in_home "$ROOT/bin/fm-auto-teardown.sh" --eligible task-a auto-teardown-test; then fail 'answered inventory hid resumed scout work'; fi

make_case merge-wait-batch
git -C "$CASE/wt" update-ref refs/remotes/origin/fm/task-a HEAD
sed 's/mode=local-only/mode=no-mistakes/' "$CASE/state/task-a.meta" > "$CASE/meta"
mv "$CASE/meta" "$CASE/state/task-a.meta"
{
  printf 'backend=herdr\npresentation=closed\n'
  printf 'pr=https://github.com/example/sample/pull/7\n'
  printf 'pr_head=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\n'
} >> "$CASE/state/task-a.meta"
printf 'done: PR https://github.com/example/sample/pull/7\nresolved: recorded\n' > "$CASE/state/task-a.status"
sed 's/task-a/task-b/g; s@pull/7@pull/8@; s/mode=no-mistakes/mode=direct-PR/; /^pr_head=/d; /^backend=/d; /^presentation=/d' "$CASE/state/task-a.meta" > "$CASE/state/task-b.meta"
printf 'done: PR https://github.com/example/sample/pull/8\n' > "$CASE/state/task-b.status"
in_home "$ROOT/bin/fm-busy-event.sh" arm "$CASE/state" task-b --state idle --source claude-hook --event Stop >/dev/null
for id in task-a task-b; do
  number=7; [ "$id" != task-b ] || number=8
  fm_pr_poll_prepare "$CASE/state" "$id" github "https://github.com/example/sample/pull/$number" github.com example/sample "$number" "$ROOT/bin/fm-pr-poll.sh"
  fm_pr_poll_publish_prepared
done
cat > "$FAKEBIN/gh" <<'SH'
#!/usr/bin/env bash
[ "$1 $2" = 'api graphql' ] || exit 1
printf 'batch\n' >> "$FM_HOME/batch-calls"
head=$(git -C "$FM_HOME/wt" rev-parse HEAD)
printf 'w0\thttps://github.com/example/sample/pull/7\t%s\tfalse\t%s\n' "${FM_TEST_PR_STATE:-OPEN}" "${FM_TEST_PR_HEAD:-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa}"
printf 'w1\thttps://github.com/example/sample/pull/8\tOPEN\tfalse\t%s\n' "$head"
SH
cat > "$FAKEBIN/no-mistakes" <<'SH'
#!/usr/bin/env bash
[ -f "$FM_HOME/run-status" ] || exit 0
case "${1:-} ${2:-}" in
  'axi logs') printf 'all CI checks passed - still monitoring until merged or closed\n' ;;
  'axi '|'axi status')
    status=$(cat "$FM_HOME/run-status")
    head=$(git -C "$FM_HOME/wt" rev-parse HEAD)
    printf 'run:\n  id: "01RUN"\n  branch: fm/task-a\n  status: %s\n  head: "%s"\n  pr: "https://github.com/example/sample/pull/7"\n  findings: none\n  steps[1]{step,status,findings,duration_ms}:\n    ci,running,0,0\n' "$status" "$head"
    ;;
esac
SH
chmod +x "$FAKEBIN/no-mistakes"
printf 'running\n' > "$CASE/run-status"
fm_test_tasks_toml "$CASE/.tasks.toml"
cat > "$CASE/batch-test.sh" <<'SH'
set -eu
. "$1/bin/fm-backend.sh"
. "$1/bin/fm-pr-lib.sh"
. "$1/bin/fm-classify-lib.sh"
. "$1/bin/fm-dod-lib.sh"
. "$1/bin/fm-busy-lib.sh"
. "$1/bin/fm-merge-wait-lib.sh"
printf '## Queued\n\n- [ ] task-a - Waiting for review (hold: choose) (hold-kind: captain)\n' > "$FM_HOME/data/backlog.md"
fm_merge_wait_collect "$FM_STATE_OVERRIDE" "$1/bin"
case "$FM_MERGE_WAIT_REQUESTS" in *task-a*) exit 1 ;; esac
case "$FM_MERGE_WAIT_REQUESTS" in *task-b*) ;; *) exit 1 ;; esac
printf '## Queued\n\n- [ ] task-a - Review answered\n' > "$FM_HOME/data/backlog.md"
fm_merge_wait_collect "$FM_STATE_OVERRIDE" "$1/bin"
[ -n "$FM_MERGE_WAIT_QUERY" ]
FM_MERGE_WAIT_RESULTS=$(fm_merge_wait_read "$FM_MERGE_WAIT_QUERY")
for id in task-a task-b; do
  fm_merge_wait_lookup "$FM_STATE_OVERRIDE" "$id" "$1/bin"
  [ "$FM_MERGE_WAIT_VERDICT" = waiting ]
done
[ "$(wc -l < "$FM_HOME/batch-calls")" -eq 1 ]
printf 'fixing\n' > "$FM_HOME/run-status"
if fm_merge_wait_lookup "$FM_STATE_OVERRIDE" task-a "$1/bin"; then exit 1; fi
printf 'running\n' > "$FM_HOME/run-status"
fm_merge_wait_lookup "$FM_STATE_OVERRIDE" task-a "$1/bin"
[ "$FM_MERGE_WAIT_VERDICT" = waiting ]
rm "$FM_HOME/run-status"
FM_MERGE_WAIT_RESULTS=$(FM_TEST_PR_STATE=MERGED fm_merge_wait_read "$FM_MERGE_WAIT_QUERY")
fm_merge_wait_lookup "$FM_STATE_OVERRIDE" task-a "$1/bin"
[ "$FM_MERGE_WAIT_VERDICT" = merged ]
FM_MERGE_WAIT_RESULTS=$(FM_TEST_PR_STATE=CLOSED fm_merge_wait_read "$FM_MERGE_WAIT_QUERY")
fm_merge_wait_lookup "$FM_STATE_OVERRIDE" task-a "$1/bin"
[ "$FM_MERGE_WAIT_VERDICT" = changed ]
FM_MERGE_WAIT_RESULTS=$(FM_TEST_PR_HEAD=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb fm_merge_wait_read "$FM_MERGE_WAIT_QUERY")
fm_merge_wait_lookup "$FM_STATE_OVERRIDE" task-a "$1/bin"
[ "$FM_MERGE_WAIT_VERDICT" = changed ]
FM_MERGE_WAIT_RESULTS=''
if fm_merge_wait_lookup "$FM_STATE_OVERRIDE" task-a "$1/bin"; then exit 1; fi
FM_MERGE_WAIT_RESULTS=$(fm_merge_wait_read "$FM_MERGE_WAIT_QUERY")
original_head=$(git -C "$FM_HOME/wt" rev-parse HEAD)
git -C "$FM_HOME/wt" update-ref HEAD "$(git -C "$FM_HOME/wt" rev-parse HEAD^)"
if fm_merge_wait_lookup "$FM_STATE_OVERRIDE" task-a "$1/bin"; then exit 1; fi
git -C "$FM_HOME/wt" update-ref HEAD "$original_head"
printf 'working: resumed\n' >> "$FM_STATE_OVERRIDE/task-a.status"
if fm_merge_wait_lookup "$FM_STATE_OVERRIDE" task-a "$1/bin"; then exit 1; fi
fm_merge_wait_lookup "$FM_STATE_OVERRIDE" task-b "$1/bin"
[ "$FM_MERGE_WAIT_VERDICT" = waiting ]
sed 's/harness=claude/harness=grok/' "$FM_STATE_OVERRIDE/task-b.meta" > "$FM_HOME/meta"
mv "$FM_HOME/meta" "$FM_STATE_OVERRIDE/task-b.meta"
rm "$FM_STATE_OVERRIDE/task-b.busy-state" "$FM_STATE_OVERRIDE/task-b.busy-gen"
printf 'done: PR https://github.com/example/sample/pull/7\nresolved: recorded\n' > "$FM_STATE_OVERRIDE/task-a.status"
fm_merge_wait_collect "$FM_STATE_OVERRIDE" "$1/bin"
FM_MERGE_WAIT_RESULTS=$(fm_merge_wait_read "$FM_MERGE_WAIT_QUERY")
fm_merge_wait_lookup "$FM_STATE_OVERRIDE" task-b "$1/bin"
[ "$FM_MERGE_WAIT_VERDICT" = waiting ]
printf 'Ctrl+c:cancel\n' > "$FM_HOME/pane-output"
if fm_merge_wait_lookup "$FM_STATE_OVERRIDE" task-b "$1/bin"; then exit 1; fi
rm "$FM_HOME/pane-output"
printf 'spawn_gen=replaced\n' >> "$FM_STATE_OVERRIDE/task-b.meta"
if fm_merge_wait_lookup "$FM_STATE_OVERRIDE" task-b "$1/bin"; then exit 1; fi
SH
in_home bash "$CASE/batch-test.sh" "$ROOT" || fail 'batched merge waiting or release failed'
# Exercise the actual watcher sweep as well: one batch supplies both tasks,
# and its merged row enters the ordinary authenticated merge-outcome path.
printf 'done: PR https://github.com/example/sample/pull/7\nresolved: recorded\n' > "$CASE/state/task-a.status"
sed '/^spawn_gen=replaced$/d' "$CASE/state/task-b.meta" > "$CASE/meta"
mv "$CASE/meta" "$CASE/state/task-b.meta"
sed '/^backend=herdr$/d; /^presentation=closed$/d; s/harness=grok/harness=claude/' "$CASE/state/task-a.meta" > "$CASE/meta"
mv "$CASE/meta" "$CASE/state/task-a.meta"
sed 's/harness=grok/harness=claude/' "$CASE/state/task-b.meta" > "$CASE/meta"
mv "$CASE/meta" "$CASE/state/task-b.meta"
in_home "$ROOT/bin/fm-busy-event.sh" arm "$CASE/state" task-b --state idle --source claude-hook --event Stop >/dev/null
: > "$CASE/batch-calls"
# The repository's portable bound; GNU timeout is absent on stock macOS.
# shellcheck disable=SC2016 # The child shell expands its positional arguments.
OUT=$(in_home env FM_TEST_PR_STATE=MERGED FM_CHECK_INTERVAL=0 FM_SIGNAL_GRACE=0 FM_HEARTBEAT=999999 \
  bash -c '. "$1/bin/fm-timeout-lib.sh"; fm_run_timed 60 bash "$1/bin/fm-watch.sh"' _ "$ROOT") \
  || fail "batch watcher failed: $OUT"
case "$OUT" in *'check: '*'task-a.check.sh: merged'*) ;; *) fail "batch merge was not surfaced: $OUT" ;; esac
[ "$(wc -l < "$CASE/batch-calls")" -eq 1 ] || fail 'watcher performed more than one batch read in its sweep'
[ ! -e "$CASE/state/task-a.check.sh" ] || fail 'merged task did not leave the polling list'
retained

# Exercise both acknowledgement entrypoints with the real marked-lab guard.
# Tool shims isolate runtime/forge dependencies; teardown and its guard are real.
LAB_MODE=1
for acknowledgement in wake outcome; do
  make_case "lab-$acknowledgement"
  land
  if [ "$acknowledgement" = wake ]; then
    ack_task
  else
    SEQ=$(in_home "$ROOT/bin/fm-branch-outcome.sh" append --task task-a --verdict captain --summary handled)
    in_home "$ROOT/bin/fm-branch-outcome.sh" present >/dev/null
    in_home "$ROOT/bin/fm-branch-outcome.sh" mark-read --through "$SEQ"
    retained
    OUT=$(in_home "$ROOT/bin/fm-branch-outcome.sh" mark-processed --through "$SEQ" 2>&1)
  fi
  retired
done
LAB_MODE=0

make_case default-off
land
rm "$CASE/config/auto-teardown"
OUT=$(run_auto); retained
[ -z "$OUT" ] || fail 'default-off emitted output'

make_case local-not-landed
OUT=$(run_auto); retained
[ -z "$OUT" ] || fail 'unlanded branch triggered teardown'

make_case resumed-local
land
printf 'working: resumed after the old done event\n' >> "$CASE/state/task-a.status"
OUT=$(run_auto); retained
[ -z "$OUT" ] || fail 'historical done event closed a resumed worker'

make_case local-landing
OUT=$(in_home "$ROOT/bin/fm-merge-local.sh" task-a 2>&1)
retained
ack_task
retired

make_case branch-actor
land
OUT=$(in_home env FM_SUPERVISION_ACTOR=branch "$ROOT/bin/fm-auto-teardown.sh" task-a); retained
[ -z "$OUT" ] || fail 'branch actor attempted cleanup'

make_case keep-open
land
printf 'keep_open=1\n' >> "$CASE/state/task-a.meta"
OUT=$(run_auto); retained
sed '/^keep_open=/d' "$CASE/state/task-a.meta" > "$CASE/meta"
mv "$CASE/meta" "$CASE/state/task-a.meta"
OUT=$(run_auto); retired

make_case refusal
land
printf 'uncommitted\n' >> "$CASE/wt/change"
OUT=$(run_auto); retained
[ "$(printf '%s\n' "$OUT" | wc -l | tr -d ' ')" = 1 ] || fail "refusal was not one line: $OUT"
case "$OUT" in *'auto-teardown: task-a:'*) ;; *) fail "refusal not reported: $OUT" ;; esac
grep -q uncommitted "$CASE/wt/change" || fail 'refusal discarded work'

make_case merged-pr
# Real landed-work safety is independent of the poll trigger.
land
sed 's/mode=local-only/mode=direct-PR/' "$CASE/state/task-a.meta" > "$CASE/meta"
mv "$CASE/meta" "$CASE/state/task-a.meta"
printf 'pr=https://github.com/example/sample/pull/7\n' >> "$CASE/state/task-a.meta"
OUT=$(run_auto); retained
[ -z "$OUT" ] || fail 'open PR triggered teardown'
fm_pr_poll_merge_mark_notified "$CASE/state" task-a github github.com example/sample 8
OUT=$(run_auto); retained
[ -z "$OUT" ] || fail 'different PR notification triggered teardown'
fm_pr_poll_merge_mark_notified "$CASE/state" task-a github github.com example/sample 7
printf 'done: PR https://github.com/example/sample/pull/7\n' > "$CASE/state/task-a.status"
PR_HEAD=$(git -C "$CASE/wt" rev-parse HEAD)
cat > "$FAKEBIN/gh" <<SH
#!/usr/bin/env bash
printf '%s\\t%s\\t%s\\n' MERGED '$PR_HEAD' 'https://github.com/example/sample/pull/7'
SH
printf 'keep_open=1\n' >> "$CASE/state/task-a.meta"
fm_pr_poll_prepare "$CASE/state" task-a github https://github.com/example/sample/pull/7 github.com example/sample 7 "$ROOT/bin/fm-pr-poll.sh"
fm_pr_poll_publish_prepared
fm_pr_poll_snapshot_capture "$CASE/state" task-a "$ROOT/bin/fm-pr-poll.sh" || fail 'retention disabled merge polling'
OUT=$(run_auto); retained
sed '/^keep_open=/d' "$CASE/state/task-a.meta" > "$CASE/meta"
mv "$CASE/meta" "$CASE/state/task-a.meta"
in_home "$ROOT/bin/fm-busy-event.sh" apply "$CASE/state" task-a busy --current-gen --source claude-hook --event UserPromptSubmit
OUT=$(run_auto); retained
[ -z "$OUT" ] || fail 'merged PR evidence closed a busy worker'
in_home "$ROOT/bin/fm-busy-event.sh" apply "$CASE/state" task-a idle --current-gen --source claude-hook --event Stop
enqueue check "$CASE/state/task-a.check.sh" merged
present_wakes
retained
ack_wakes
retired

make_case scout
sed 's/kind=ship/kind=scout/' "$CASE/state/task-a.meta" > "$CASE/meta"
mv "$CASE/meta" "$CASE/state/task-a.meta"
OUT=$(run_auto); retained
[ -z "$OUT" ] || fail 'scout without report triggered teardown'
printf 'Investigation findings.\n' > "$CASE/data/task-a/report.md"
OUT=$(run_auto); retained
[ -z "$OUT" ] || fail 'scout without completion gate triggered teardown'
in_home "$ROOT/bin/fm-captain-hold.sh" complete task-a --none >/dev/null
in_home "$ROOT/bin/fm-busy-event.sh" apply "$CASE/state" task-a busy --current-gen --source claude-hook --event UserPromptSubmit
OUT=$(run_auto); retained
[ -z "$OUT" ] || fail 'reviewed scout report closed a busy worker'
in_home "$ROOT/bin/fm-busy-event.sh" apply "$CASE/state" task-a idle --current-gen --source claude-hook --event Stop
ack_task
retired
[ -f "$CASE/data/task-a/report.md" ] || fail 'scout report was removed'

make_case silently-resumed-local
land
in_home "$ROOT/bin/fm-busy-event.sh" apply "$CASE/state" task-a busy --current-gen --source claude-hook --event UserPromptSubmit
OUT=$(run_auto); retained
[ -z "$OUT" ] || fail 'historical local done event closed a busy worker'

FM_STATE_OVERRIDE="$CASE/state" . "$ROOT/bin/fm-wake-lib.sh"
for change in busy incarnation retention steering; do
  make_case "locked-$change"
  land
  fm_lock_try_acquire "$CASE/state/.meta-task-a.lock" || fail 'could not hold metadata lock'
  run_auto > "$CASE/auto.out" 2>&1 &
  auto_pid=$!
  tries=0
  while [ ! -d "$CASE/state/.control-task-a.lock" ] && [ "$tries" -lt 100 ]; do
    sleep 0.1
    tries=$((tries + 1))
  done
  [ -d "$CASE/state/.control-task-a.lock" ] || fail 'teardown never reached lifecycle lock'
  case "$change" in
    busy) in_home "$ROOT/bin/fm-busy-event.sh" apply "$CASE/state" task-a busy --current-gen --source claude-hook --event UserPromptSubmit ;;
    incarnation)
      sed 's/spawn_gen=auto-teardown-test/spawn_gen=replacement/' "$CASE/state/task-a.meta" > "$CASE/meta"
      mv "$CASE/meta" "$CASE/state/task-a.meta"
      ;;
    retention) printf 'keep_open=1\n' >> "$CASE/state/task-a.meta" ;;
    steering)
      # shellcheck disable=SC2016 # The child shell expands its positional arguments.
      in_home bash -c '. "$1/bin/fm-task-inbox-lib.sh"; fm_task_inbox_write "$2" task-a "iterate again"' _ "$ROOT" "$CASE/state" >/dev/null
      ;;
  esac
  fm_lock_release "$CASE/state/.meta-task-a.lock"
  wait "$auto_pid"
  OUT=$(cat "$CASE/auto.out"); retained
  case "$OUT" in *'no longer eligible'*) ;; *) fail "locked eligibility was not rechecked: $OUT" ;; esac
done

for kind in scout local pr; do
  for delivery in '' fire-and-forget; do
    make_case "steering-$kind-${delivery:-ordinary}"
    land
    case "$kind" in
      scout)
        sed 's/kind=ship/kind=scout/' "$CASE/state/task-a.meta" > "$CASE/meta"
        mv "$CASE/meta" "$CASE/state/task-a.meta"
        printf 'Findings.\n' > "$CASE/data/task-a/report.md"
        in_home "$ROOT/bin/fm-captain-hold.sh" complete task-a --none >/dev/null
        ;;
      pr)
        sed 's/mode=local-only/mode=direct-PR/' "$CASE/state/task-a.meta" > "$CASE/meta"
        mv "$CASE/meta" "$CASE/state/task-a.meta"
        printf 'pr=https://github.com/example/sample/pull/7\n' >> "$CASE/state/task-a.meta"
        printf 'done: PR https://github.com/example/sample/pull/7\n' > "$CASE/state/task-a.status"
        fm_pr_poll_merge_mark_notified "$CASE/state" task-a github github.com example/sample 7
        PR_HEAD=$(git -C "$CASE/wt" rev-parse HEAD)
        cat > "$FAKEBIN/gh" <<SH
#!/usr/bin/env bash
printf '%s\\t%s\\t%s\\n' MERGED '$PR_HEAD' 'https://github.com/example/sample/pull/7'
SH
        ;;
    esac
    # shellcheck disable=SC2016 # The child shell expands its positional arguments.
    RECORD=$(in_home bash -c '. "$1/bin/fm-task-inbox-lib.sh"; fm_task_inbox_write "$2" task-a "iterate again" "$3"' _ "$ROOT" "$CASE/state" "$delivery")
    OUT=$(run_auto); retained
    [ -f "$RECORD" ] || fail 'pending steer was discarded'
    mv "$RECORD" "$CASE/state/task-a.inbox/handled/"
    OUT=$(run_auto); retired
  done
done

make_case passed-run-active-harness
land
HEAD_SHA=$(git -C "$CASE/wt" rev-parse HEAD)
cat > "$CASE/run.toon" <<EOF
run:
  id: "01RUN"
  branch: fm/task-a
  status: completed
  head: "$HEAD_SHA"
  pr: ""
  findings: none
outcome: passed
EOF
cat > "$FAKEBIN/no-mistakes" <<'SH'
#!/usr/bin/env bash
case "${1:-}:${2:-}" in
  axi:|axi:status) cat "$FM_HOME/run.toon" ;;
esac
exit 0
SH
for activity in busy unknown; do
  in_home "$ROOT/bin/fm-busy-event.sh" apply "$CASE/state" task-a "$activity" --current-gen --source claude-hook --event UserPromptSubmit
  CURRENT=$(in_home "$ROOT/bin/fm-crew-state.sh" task-a)
  case "$CURRENT" in 'state: done '*'source: run-step'*) ;; *) fail "passed run did not override harness state: $CURRENT" ;; esac
  OUT=$(run_auto); retained
  OUT=$(in_home "$ROOT/bin/fm-teardown.sh" task-a --auto auto-teardown-test 2>&1) && fail 'locked auto teardown accepted a non-idle harness'
  retained
done
in_home "$ROOT/bin/fm-busy-event.sh" apply "$CASE/state" task-a idle --current-gen --source claude-hook --event Stop
OUT=$(run_auto); retired


make_case no-scan
land
neighbor
OUT=$(in_home "$ROOT/bin/fm-auto-teardown.sh" 2>&1) && fail 'cleanup accepted an unscoped fleet scan'
retained; neighbor_retained
OUT=$(in_home "$ROOT/bin/fm-wake-drain.sh" 2>&1)
retained; neighbor_retained

enqueue signal task-a.status 'signal: task-a.status'
enqueue signal task-b.status 'signal: task-b.status'
present_wakes
retained; neighbor_retained
OUT=$(in_home "$ROOT/bin/fm-wake-drain.sh" --ack-through 1 --recovery-generation ../invalid 2>&1) && fail 'invalid acknowledgement succeeded'
retained; neighbor_retained
ack_wakes 1
retired; neighbor_retained
grep -q 'task-b.status' "$CASE/state/.wake-queue" || fail 'later neighbor wake was pruned'
ack_wakes 2
[ ! -e "$CASE/state/task-b.meta" ] || fail 'acknowledged neighbor was retained'

make_case unrelated-ack
land
neighbor
enqueue check unrelated.check.sh 'unrelated check'
present_wakes
ack_wakes
retained; neighbor_retained
enqueue check "$CASE/state/task-a.check.sh" 'task poll result'
present_wakes
ack_wakes
retired; neighbor_retained

make_case reserved-ack
land
neighbor
enqueue signal task-a.status 'signal: task-a.status'
enqueue signal task-b.status 'signal: task-b.status'
in_home "$ROOT/bin/fm-wake-grant.sh" activate "$$" ack-scope
in_home "$ROOT/bin/fm-wake-grant.sh" publish ack-scope 1
present_wakes
ack_wakes
retained
[ ! -e "$CASE/state/task-b.meta" ] || fail 'main acknowledgement did not clean its own task'
OUT=$(in_home env FM_SUPERVISION_ACTOR=branch "$ROOT/bin/fm-wake-drain.sh" --ack-through 1 --recovery-generation "$GENERATION" 2>&1)
retained
ack_task
retired

make_case default-off-ack
land
rm "$CASE/config/auto-teardown"
ack_task
retained

make_case default-off-processed
land
rm "$CASE/config/auto-teardown"
SEQ=$(in_home "$ROOT/bin/fm-branch-outcome.sh" append --task task-a --verdict captain --summary handled)
in_home "$ROOT/bin/fm-branch-outcome.sh" present >/dev/null
in_home "$ROOT/bin/fm-branch-outcome.sh" mark-read --through "$SEQ"
in_home "$ROOT/bin/fm-branch-outcome.sh" mark-processed --through "$SEQ"
retained

make_case resumed-at-ack
land
enqueue signal task-a.status 'signal: task-a.status'
present_wakes
in_home "$ROOT/bin/fm-busy-event.sh" apply "$CASE/state" task-a busy --current-gen --source claude-hook --event UserPromptSubmit
ack_wakes
retained
in_home "$ROOT/bin/fm-busy-event.sh" apply "$CASE/state" task-a idle --current-gen --source claude-hook --event Stop
# shellcheck disable=SC2016 # The child shell expands its positional arguments.
RECORD=$(in_home bash -c '. "$1/bin/fm-task-inbox-lib.sh"; fm_task_inbox_write "$2" task-a "new instruction"' _ "$ROOT" "$CASE/state")
ack_task
retained
mv "$RECORD" "$CASE/state/task-a.inbox/handled/"
ack_task
retired

for verdict in captain routine; do
  make_case "withheld-$verdict"
  land
  neighbor
  rm "$CASE/config/supervision-host-off"
  printf 'claude\n' > "$CASE/config/supervision-host"
  PAYLOAD=$(printf '%0600d' 0)
  if [ "$verdict" = captain ]; then first='task-b'; last='task-a'; else first='task-a'; last='task-b'; fi
  in_home "$ROOT/bin/fm-branch-outcome.sh" append --task "$first" --verdict "$verdict" --summary "$first $PAYLOAD" >/dev/null
  i=1
  while [ "$i" -le 6 ]; do
    printf 'done: filler complete\n' > "$CASE/state/filler-$i.status"
    in_home "$ROOT/bin/fm-branch-outcome.sh" append --task "filler-$i" --verdict "$verdict" --summary "filler-$i $PAYLOAD" >/dev/null
    i=$((i + 1))
  done
  in_home "$ROOT/bin/fm-branch-outcome.sh" append --task "$last" --verdict "$verdict" --summary "$last $PAYLOAD" >/dev/null
  OUT=$(in_home env FM_TEST_HARNESS=claude "$ROOT/bin/fm-wake-drain.sh" 2>&1)
  case "$OUT" in *'held back (byte cap)'*|*'earlier routine outcome(s) not shown'*) ;; *) fail "budget omission was not exercised: $OUT" ;; esac
  retained; neighbor_retained
  if [ "$verdict" = captain ]; then
    THROUGH=$(printf '%s\n' "$OUT" | sed -n 's/^BRANCH OUTCOMES: after processing them run bin\/fm-branch-outcome.sh mark-processed --through \([0-9][0-9]*\).*/\1/p')
    [ -n "$THROUGH" ] && [ "$THROUGH" -lt 8 ] || fail 'withheld task was included in the offered acknowledgement'
    REAL_MV=$(command -v mv)
    cat > "$FAKEBIN/mv" <<'SH'
#!/usr/bin/env bash
for arg in "$@"; do destination=$arg; done
case "$destination" in */.branch-outcomes-processed) exit 1 ;; esac
exec "$FM_TEST_REAL_MV" "$@"
SH
    chmod +x "$FAKEBIN/mv"
    OUT=$(in_home env FM_TEST_REAL_MV="$REAL_MV" "$ROOT/bin/fm-branch-outcome.sh" mark-processed --through "$THROUGH" 2>&1) && fail 'failed marker commit was accepted'
    retained; neighbor_retained
    rm "$FAKEBIN/mv"
    OUT=$(in_home "$ROOT/bin/fm-branch-outcome.sh" mark-processed --through "$THROUGH" 2>&1)
    retained
    [ ! -e "$CASE/state/task-b.meta" ] || fail 'processed neighbor outcome did not trigger cleanup'
    OUT=$(in_home "$ROOT/bin/fm-branch-outcome.sh" mark-processed --through "$THROUGH" 2>&1) && fail 'replayed outcome acknowledgement succeeded'
    retained
    in_home "$ROOT/bin/fm-branch-outcome.sh" present >/dev/null
    in_home "$ROOT/bin/fm-branch-outcome.sh" mark-processed --through 8 >/dev/null
    retired
  else
    OUT=$(in_home "$ROOT/bin/fm-branch-outcome.sh" mark-processed --through 8 2>&1) && fail 'routine row was accepted as a captain acknowledgement'
    retained; neighbor_retained
    ack_task
    retired; neighbor_retained
  fi
done

# A closed or reassigned Linear ticket completes unfinished work that merged
# nothing, recorded by the closed-ticket check for this spawn generation.
ticket_record() {  # <verdict> [observed-at] [spawn-gen]
  printf 'spawn_gen=%s\nissue=TOOL-9\nverdict=%s\nobserved_at=%s\nreported=\n' \
    "${3:-auto-teardown-test}" "$1" "${2:-$(date +%s)}" > "$CASE/state/task-a.ticket-closed"
}
eligible_proof() { in_home "$ROOT/bin/fm-auto-teardown.sh" --eligible task-a auto-teardown-test; }
make_case ticket-closed-eligibility
printf 'working: building the fix\n' > "$CASE/state/task-a.status"
if eligible_proof >/dev/null; then fail 'unfinished work without a closed ticket was eligible'; fi
ticket_record 'done' "$(( $(date +%s) - 7300 ))"
if eligible_proof >/dev/null; then fail 'a closed-ticket reading over two hours old was eligible'; fi
ticket_record 'done' '' other-generation
if eligible_proof >/dev/null; then fail "another generation's closed ticket was eligible"; fi
ticket_record 'done'
OUT=$(eligible_proof) || fail 'a closed ticket did not complete idle unfinished work'
[ "$OUT" = ticket-closed ] || fail "eligibility named the wrong proof: $OUT"
printf 'keep_open=1\n' >> "$CASE/state/task-a.meta"
OUT=$(run_auto)
assert_contains "$OUT" 'auto-teardown: task-a kept: kept open on purpose (keep_open=1)' 'a kept-open task did not say why'
grep -vx 'keep_open=1' "$CASE/state/task-a.meta" > "$CASE/meta"
mv "$CASE/meta" "$CASE/state/task-a.meta"
in_home "$ROOT/bin/fm-busy-event.sh" apply "$CASE/state" task-a busy --current-gen --source claude-hook --event UserPromptSubmit
OUT=$(run_auto)
assert_contains "$OUT" 'auto-teardown: task-a waiting: the worker is still working' 'a busy worker was not left to work'
[ ! -e "$CASE/state/task-a.auto-teardown-retry" ] || fail 'a busy worker was remembered for cleanup'
in_home "$ROOT/bin/fm-busy-event.sh" apply "$CASE/state" task-a idle --current-gen --source claude-hook --event Stop
# shellcheck disable=SC2016 # The child shell expands its positional arguments.
RECORD=$(in_home bash -c '. "$1/bin/fm-task-inbox-lib.sh"; fm_task_inbox_write "$2" task-a "new instruction"' _ "$ROOT" "$CASE/state")
OUT=$(run_auto)
assert_contains "$OUT" 'auto-teardown: task-a waiting: a steer is still unread' 'an unread steer did not hold cleanup'
mv "$RECORD" "$CASE/state/task-a.inbox/handled/"
printf 'working: building the fix\nneeds-decision [key=scope]: which scope\n' > "$CASE/state/task-a.status"
OUT=$(run_auto)
assert_contains "$OUT" 'auto-teardown: task-a kept: an open decision' 'an open decision did not keep the task'
printf 'working: building the fix\n' > "$CASE/state/task-a.status"
fm_test_tasks_toml "$CASE/.tasks.toml"
printf '## In flight\n\n## Queued\n\n## Done\n' > "$CASE/data/backlog.md"
in_home "$ROOT/bin/fm-captain-hold.sh" hold task-a --title 'scope call' --reason 'pick a scope' >/dev/null
OUT=$(run_auto)
assert_contains "$OUT" 'auto-teardown: task-a kept: an open captain call' 'an open captain call did not keep the task'
# A backlog that cannot be read is not proof that no captain call is open.
mv "$CASE/data/backlog.md" "$CASE/backlog.saved"
mkdir "$CASE/data/backlog.md"
OUT=$(run_auto)
rmdir "$CASE/data/backlog.md"
mv "$CASE/backlog.saved" "$CASE/data/backlog.md"
assert_contains "$OUT" 'auto-teardown: task-a kept: its captain calls could not be read' 'an unreadable backlog was read as no captain call'
retained
pass 'a closed ticket completes idle unfinished work, and every lasting reason to keep it is named'

make_case ticket-closed-scout
sed 's/kind=ship/kind=scout/' "$CASE/state/task-a.meta" > "$CASE/meta"
mv "$CASE/meta" "$CASE/state/task-a.meta"
printf 'working: still investigating\n' > "$CASE/state/task-a.status"
ticket_record canceled
OUT=$(run_auto)
assert_contains "$OUT" 'auto-teardown: task-a kept: no report yet' 'a scout without its report was not kept'
retained
pass 'a closed-ticket scout still needs its report'

make_case ticket-closed-unlanded
printf 'working: building the fix\n' > "$CASE/state/task-a.status"
ticket_record canceled
OUT=$(run_auto)
assert_contains "$OUT" 'auto-teardown: task-a: REFUSED: local-only worktree' 'unlanded work was not refused by teardown'
retained
git -C "$CASE/wt" cat-file -e "$(git -C "$CASE/wt" rev-parse fm/task-a):change" || fail 'the unlanded commit was lost'
[ -f "$CASE/state/task-a.auto-teardown-retry" ] || fail 'the refused closed-ticket cleanup was not remembered'
pass 'a closed ticket never removes a copy that holds unlanded work'

make_case ticket-closed-steps-left
land
printf 'working: finishing the next stage\n' > "$CASE/state/task-a.status"
ticket_record 'done'
printf '## Steps left after merge\n- Apply production infrastructure.\n' > "$CASE/data/task-a/brief.md"
OUT=$(run_auto)
assert_contains "$OUT" 'auto-teardown: task-a kept: steps left after merge' 'a closed ticket hid steps left after merge'
[ ! -e "$CASE/state/task-a.auto-teardown-retry" ] || fail 'listed steps were remembered as finished work'
printf '## Steps left after merge\nUnstructured work remains.\n' > "$CASE/data/task-a/brief.md"
OUT=$(run_auto)
assert_contains "$OUT" 'auto-teardown: task-a kept: its steps left after merge cannot be read' 'an unreadable declaration was not named'
retained
pass 'a closed ticket never cleans up a ship whose steps left after merge remain'

if command -v tasks-axi >/dev/null 2>&1 && command -v jq >/dev/null 2>&1; then
  # The heartbeat check end to end: Linear reads the ticket closed, and the
  # task is cleaned up with an honest note, or kept and reported once.
  ticket_case() {  # <name> <state-type> <state-name>
    make_case "$1"
    rm "$CASE/config/backlog-backend"
    fm_test_tasks_toml "$CASE/.tasks.toml"
    printf '## In flight\n\n## Queued\n\n## Done\n' > "$CASE/data/backlog.md"
    (cd "$CASE" && tasks-axi add task-a 'Sample work' --kind ship --body 'Linear issue: TOOL-9' >/dev/null \
      && tasks-axi start task-a >/dev/null)
    printf 'TOOL=printf fake-key\n' > "$CASE/config/linear-tickets"
    printf 'working: building the fix\n' > "$CASE/state/task-a.status"
    jq -cn --arg type "$2" --arg name "$3" '{data:{viewer:{id:"me"},issue:{identifier:"TOOL-9",
      state:{type:$type,name:$name},assignee:{id:"me"},history:{nodes:[],pageInfo:{hasNextPage:false}}}}}' \
      > "$CASE/closure.json"
    cat > "$FAKEBIN/curl" <<'PY'
#!/usr/bin/env python3
import json, os, pathlib, sys
root = pathlib.Path(os.environ['FM_HOME'])
argv = sys.argv[1:]
assert sys.stdin.read() == 'Authorization: fake-key\n'
payload = json.loads(argv[argv.index('--data-binary') + 1])
assert payload['query'].startswith('query Closure'), payload['query']
with (root / 'closure-requests').open('a') as f:
    f.write(payload['variables']['id'] + '\n')
print((root / 'closure.json').read_text())
PY
    chmod +x "$FAKEBIN/curl"
  }
  closed_tickets() { in_home bash "$ROOT/bin/fm-linear-lib.sh" closed-tickets; }

  ticket_case ticket-closed-cleanup completed Done
  land
  OUT=$(closed_tickets)
  assert_contains "$OUT" 'ticket-closed: task-a cleaned up; Linear TOOL-9 done' 'a closed ticket with landed work was not cleaned up'
  retired
  [ ! -e "$CASE/state/task-a.ticket-closed" ] || fail 'cleanup left the closed-ticket record'
  (cd "$CASE" && tasks-axi show task-a --full) > "$CASE/row" 2>&1 || true
  assert_contains "$(cat "$CASE/row")" 'state: done' 'cleanup did not close the work item'
  assert_contains "$(cat "$CASE/data/backlog.md" "$CASE/data/done-archive.md" 2>/dev/null)" \
    'no PR merged: Linear TOOL-9 done' 'cleanup did not record that no PR merged'
  pass 'a closed ticket cleans up landed work under a no-PR note'

  ticket_case ticket-closed-kept canceled Duplicate
  OUT=$(closed_tickets)
  assert_contains "$OUT" 'ticket-closed: task-a reported: kept: REFUSED: local-only worktree' 'kept unlanded work was not reported'
  retained
  present_wakes
  assert_contains "$OUT" 'ticket-closed task-a: Linear TOOL-9 is a duplicate, but the task was kept: REFUSED: local-only worktree' \
    'the kept task was not raised for firstmate'
  ack_wakes
  OUT=$(closed_tickets)
  assert_not_contains "$OUT" 'reported' 'an unchanged kept task was reported twice'
  retained
  printf '%s\n' '{"data":{"viewer":{"id":"me"},"issue":{"identifier":"TOOL-9","state":{"type":"started","name":"In Progress"},"assignee":{"id":"me"},"history":{"nodes":[],"pageInfo":{"hasNextPage":false}}}}}' \
    > "$CASE/closure.json"
  closed_tickets >/dev/null
  [ ! -e "$CASE/state/task-a.ticket-closed" ] || fail 'a reopened ticket kept its closed record'
  retained
  pass 'a closed ticket over unlanded work is reported once and never forced; a reopened ticket clears it'

  ticket_case ticket-closed-reassigned started 'In Progress'
  land
  printf '%s\n' '{"data":{"viewer":{"id":"me"},"issue":{"identifier":"TOOL-9","state":{"type":"started","name":"In Progress"},"assignee":{"id":"someone-else"},"history":{"nodes":[{"fromAssignee":{"id":"me"},"toAssignee":{"id":"someone-else"}}],"pageInfo":{"hasNextPage":false}}}}}' \
    > "$CASE/closure.json"
  rm "$CASE/config/auto-teardown"
  OUT=$(closed_tickets)
  assert_contains "$OUT" 'ticket-closed: task-a reported: kept: automatic cleanup is off in this home (config/auto-teardown)' \
    'a home without automatic cleanup did not report the reassigned ticket'
  retained
  [ "$(sed -n 's/^verdict=//p' "$CASE/state/task-a.ticket-closed")" = unassigned ] || fail 'the reassignment was not recorded'
  pass 'a ticket reassigned away is recorded, and a home without automatic cleanup is told instead'
else
  printf 'ok - skipped the closed-ticket check end to end (tasks-axi or jq is not installed)\n'
fi

printf 'PASS: task-scoped acknowledgement cleanup and ordinary teardown safety\n'
