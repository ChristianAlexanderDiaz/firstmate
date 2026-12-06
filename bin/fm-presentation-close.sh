#!/usr/bin/env bash
# Close only the presentation of home-local Herdr workers that are not running.
# Usage: fm-presentation-close.sh [<task-id> | --heartbeat | --sweep
#                                  | --stopped <task-id>
#                                  | --finished-eligible <task-id>
#                                  | --repair [--dry-run] | --help]
#
# A worker is not running when its agent exit is proven, only shells remain in
# its pane, and one of these holds:
# - its reconciled state is parked, paused, done, blocked or failed;
# - its own latest declaration (resolved and note events skipped) is done,
#   failed, paused, captain-held, needs-decision or blocked;
# - firstmate had the last word: the latest status event is a resolved line
#   written after every steer still waiting in the task's inbox and after the
#   worker's last acknowledgement, as when it withdrew, superseded or closed
#   the run on purpose;
# - fm-control exit stopped the current spawn generation on purpose, recorded
#   in state/<id>.control-stopped by --stopped;
# - firstmate holds the task's backlog row (any hold kind), or the task is an
#   open captain call.
# A worker whose own latest declaration is still working, with none of those,
# keeps its pane so the exited-worker recovery path still sees it.
# A busy harness or a working validation run whose code identity is verified
# keeps its pane outright. A run-step that cannot be verified yields only to a
# deliberate stop of the current generation or an open captain call.
# A task authoring an open board keeps its pane while that board is open.
# A workspace already gone is recorded as closed without any Herdr mutation.
# --stopped is fm-control exit's call after a verified stop. It passes
# FM_PRESENTATION_CONTROL_LOCK_PID, which this script uses only when that pid
# is its parent and the recorded holder of the task's control lock.
# --heartbeat is the watcher's bounded sweep. It first stops a finished worker:
# a done task whose declaration is older than FM_PRESENTATION_FINISHED_GRACE_SECS
# (default 300), with an idle harness, a live agent, no open decision, captain
# call, pending steer or open board, and no keep_open=1 row. That stop goes
# through fm-control exit --finished, which rechecks --finished-eligible under
# the task's control lock and refuses a worker that turned busy. The heartbeat
# visits at most 20 candidates and starts none after 30 seconds, rotating its
# cursor so refusals cannot starve later tasks, then retires this home's
# orphaned Herdr projections through bin/fm-herdr-session-cleanup.sh --sweep.
# --sweep is the same pass for a person or agent: it waits up to 10 minutes for
# a running sweep instead of failing, then visits every candidate.
# A heartbeat skips its turn while another sweep holds state/.presentation-sweep.lock.
# Every finished sweep touches state/.presentation-sweep.last.
# Resume or relaunch reopens a closed worker in a new workspace.
# --repair is a one-time pass over the named session (HERDR_SESSION, else
# default) for plain fm-<task> spaces left by relaunches that predate projected
# relaunch. This home's recorded worker space closes under the rules above and
# is otherwise re-adopted: renamed to its projected label and bound in its
# journal, with the agent untouched. A space no record names, or one the task
# does not record, closes only on the exact agent-free single-shell proof. A
# second mate home leaves unrecorded spaces to the primary, and a primary skips
# a space a local second mate records. --dry-run prints one line per space and
# changes nothing. No copy, branch or uncommitted work is ever touched.
# Locks are control -> spawn -> meta -> named-session presentation. The first
# three are try-only. The presentation lock every home shares is waited for:
# five seconds in the heartbeat, 30 seconds for a direct, stopped or sweep run.
# Exact metadata ownership, one tab with its task label, a not-running task,
# and shell-only processes in the worker pane are required.
# Another pane in that tab is allowed only when it holds no agent and only idle
# shells or a known read-only viewer, such as the live no-mistakes view; each
# such pane is rechecked and closed first. The viewer is identified by its own
# command line (fm_backend_herdr_known_viewer_args), never by a pane title.
# A live agent, secondmate, foreign pane or tab, unknown busy process, or
# ambiguous read always refuses.
# The existing focus-preserving exact-pane close removes the single-pane space.
# No task data, branch, worktree, PR, inbox, status or backlog is removed.
#
# Metadata contract: presentation=closed and presentation_closed_at=<epoch>
# retain window= and all Herdr IDs as the last endpoint identity. Consumers must
# not treat this marker as permission to launch: fm-control relaunch still
# proves absence or a recycled address and fm-spawn --relaunch creates the
# replacement in the same worktree, clearing both fields on publication. Recovery callers
# use that control path with its required progress note, never clear the marker
# themselves. A changed wait remains visible through ordinary status/run reads.
# A staged metadata copy plus original checksum survives interruption between
# close and publication; it can finalize only against the unchanged original
# and positively absent workspace. Refusals are recorded in the task's
# .presentation-close.log, deduplicated by reason; repeated closure is a no-op.
set -eu
umask 077
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_HOME=${FM_HOME:-${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}}
STATE=${FM_STATE_OVERRIDE:-$FM_HOME/state}
CONFIG=${FM_CONFIG_OVERRIDE:-$FM_HOME/config}
DATA=${FM_DATA_OVERRIDE:-$FM_HOME/data}
# shellcheck source=bin/fm-gate-refuse-lib.sh
. "$SCRIPT_DIR/fm-gate-refuse-lib.sh"
case "${1:-}" in --help|-h) ;; *) fm_refuse_if_gate_agent ;; esac
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-backend.sh
. "$SCRIPT_DIR/fm-backend.sh"
# shellcheck source=bin/fm-classify-lib.sh
. "$SCRIPT_DIR/fm-classify-lib.sh"
# shellcheck source=bin/fm-busy-lib.sh
. "$SCRIPT_DIR/fm-busy-lib.sh"
# shellcheck source=bin/fm-task-inbox-lib.sh
. "$SCRIPT_DIR/fm-task-inbox-lib.sh"
# shellcheck source=bin/fm-tasks-axi-lib.sh
. "$SCRIPT_DIR/fm-tasks-axi-lib.sh"
# shellcheck source=bin/fm-backlog-transition-lib.sh
. "$SCRIPT_DIR/fm-backlog-transition-lib.sh"
fm_backend_source herdr
# Backlog reads stay bounded inside the heartbeat's budget.
FM_TASKS_AXI_TIMEOUT=${FM_TASKS_AXI_TIMEOUT:-10}
FINISHED_GRACE=${FM_PRESENTATION_FINISHED_GRACE_SECS:-300}
case "$FINISHED_GRACE" in ''|*[!0-9]*) FINISHED_GRACE=300 ;; esac

reason() {
  local message=$1 log="$STATE/$id.presentation-close.log" prior
  prior=$(tail -1 "$log" 2>/dev/null || true)
  [ "${prior#* }" = "$message" ] || printf '%s %s\n' "$(date +%s)" "$message" >> "$log"
}

crew_line() {
  FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_CONFIG_OVERRIDE="$CONFIG" \
    FM_DATA_OVERRIDE="$DATA" FM_CREW_STATE_NO_FORGE=1 \
    "$FM_CREW_STATE_BIN" "$id"
}

captain_hold_open() {  # exit status of fm-captain-hold.sh open: 0 open, 1 not, 2 unknown
  FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_DATA_OVERRIDE="$DATA" \
    FM_CONFIG_OVERRIDE="$CONFIG" "$SCRIPT_DIR/fm-captain-hold.sh" open "$id" >/dev/null 2>&1
}

# The current spawn generation was stopped on purpose through fm-control exit.
# A relaunch or resume mints a new generation, so an old record never matches.
stopped_on_purpose() {
  local record="$STATE/$id.control-stopped" gen
  [ -f "$record" ] && [ ! -L "$record" ] || return 1
  gen=$(fm_meta_get "$meta" spawn_gen)
  [ -n "$gen" ] && [ "$(fm_meta_get "$record" spawn_gen)" = "$gen" ]
}

record_stop() {
  local gen stage
  gen=$(fm_meta_get "$meta" spawn_gen)
  [ -n "$gen" ] || return 1
  [ ! -L "$STATE/$id.control-stopped" ] || return 1
  stage=$(mktemp "$STATE/.$id.control-stopped.XXXXXX") || return 1
  if ! printf 'spawn_gen=%s\nstopped_at=%s\n' "$gen" "$(date +%s)" > "$stage" \
    || ! mv "$stage" "$STATE/$id.control-stopped"; then
    rm -f "$stage"
    return 1
  fi
}

# Firstmate had the last word: the latest event is its resolution, written
# after every steer still waiting in the inbox and after the worker's last
# acknowledgement (its move into handled/). An answer the worker has not taken
# yet, or took and then crashed on, is never mistaken for a deliberate stop.
supervisor_settled() {
  local last at newest=0 record mtime handled
  last=$(last_status_line "$STATE/$id.status")
  [ "$(status_line_verb "$last")" = "${FM_CLASSIFY_RESOLVE_VERB:-$FM_CLASSIFY_RESOLVE_VERB_DEFAULT}" ] || return 1
  if at=$(status_line_at_epoch "$last"); then :; else
    at=$(fm_path_mtime "$STATE/$id.status") || return 1
  fi
  for record in "$(fm_task_inbox_dir "$STATE" "$id")"/*.msg; do
    [ -e "$record" ] || [ -L "$record" ] || continue
    mtime=$(fm_path_mtime "$record") || return 1
    [ "$mtime" -le "$newest" ] || newest=$mtime
  done
  handled=$(fm_task_inbox_handled_dir "$STATE" "$id")
  if [ -e "$handled" ] || [ -L "$handled" ]; then
    mtime=$(fm_path_mtime "$handled") || return 1
    [ "$mtime" -le "$newest" ] || newest=$mtime
  fi
  [ "$at" -gt "$newest" ]
}

# Firstmate's hold on the task's backlog row, of any kind, is its word that
# the worker is parked. An unreadable or inapplicable backlog proves nothing.
backlog_held() {
  fm_backlog_transition_applies "$CONFIG" "$DATA" "$(fm_meta_get "$meta" kind)" >/dev/null 2>&1 || return 1
  fm_backlog_row_probe "$DATA" "$id" >/dev/null 2>&1 || return 1
  case "$FM_BACKLOG_ROW_STATE" in 'in_flight yes '*|'queued yes '*) return 0 ;; esac
  return 1
}

not_running() {
  local current line verb
  current=$(crew_line) || return 1
  case "$current" in
    'state: parked '*|'state: paused '*|'state: done '*|'state: blocked '*|'state: failed '*) return 0 ;;
    # A busy harness or an identity-verified validation run is live work.
    'state: working '*'source: pane'*|'state: working '*'source: run-step'*) return 1 ;;
    # An unverified run proves neither liveness nor exit, so only a proven
    # deliberate stop or an open captain call outranks it.
    *'source: run-step'*)
      stopped_on_purpose && return 0
      captain_hold_open
      return
      ;;
  esac
  stopped_on_purpose && return 0
  supervisor_settled && return 0
  for line in "$(status_current_line "$STATE/$id.status" "$(fm_meta_get "$meta" kind)")" \
    "$(status_last_declaration_line "$STATE/$id.status" 2>/dev/null || true)"; do
    status_is_paused_or_captain_held "$line" && return 0
    verb=$(status_line_verb "$line")
    case "$verb" in needs-decision|blocked|done|failed) return 0 ;; esac
  done
  backlog_held && return 0
  captain_hold_open
}

# The board guard owns authorship; an unreadable registry counts as open.
board_open() {
  [ -e "$STATE/procevent" ] || [ -L "$STATE/procevent" ] || return 1
  ! python3 "$SCRIPT_DIR/fm-board.py" guard "$STATE" "$id" >/dev/null 2>&1
}

inbox_clear() {
  local inbox record
  inbox=$(fm_task_inbox_dir "$STATE" "$id")
  if [ -e "$inbox" ] || [ -L "$inbox" ]; then
    [ -d "$inbox" ] && [ -r "$inbox" ] && [ -x "$inbox" ] && [ ! -L "$inbox" ] || return 1
    for record in "$inbox"/*.msg; do
      [ ! -e "$record" ] && [ ! -L "$record" ] || return 1
    done
  fi
}

# A finished worker whose idle agent may be stopped so its pane can close. The
# cheap local reads run before the agent, board, crew-state and backlog reads.
finished() {
  local kind line at rc=0 session pane
  [ -f "$meta" ] && [ ! -L "$meta" ] || return 1
  [ "$(fm_meta_get "$meta" backend)" = herdr ] || return 1
  [ -z "$(fm_meta_get "$meta" remote_host)" ] || return 1
  [ "$(fm_meta_get "$meta" presentation)" != closed ] || return 1
  grep -qx 'keep_open=1' "$meta" && return 1
  kind=$(fm_meta_get "$meta" kind)
  case "$kind" in ship|scout) ;; *) return 1 ;; esac
  line=$(status_last_declaration_line "$STATE/$id.status" 2>/dev/null) || return 1
  [ "$(status_line_verb "$line")" = 'done' ] || return 1
  if at=$(status_line_at_epoch "$line"); then :; else
    at=$(fm_path_mtime "$STATE/$id.status" 2>/dev/null) || return 1
  fi
  case "$at" in ''|*[!0-9]*) return 1 ;; esac
  [ "$(( $(date +%s) - at ))" -ge "$FINISHED_GRACE" ] || return 1
  inbox_clear || return 1
  case "$(fm_busy_classify_meta "$meta" "$id" "$STATE")" in 'idle '*) ;; *) return 1 ;; esac
  session=$(fm_meta_get "$meta" herdr_session)
  pane=$(fm_meta_get "$meta" herdr_pane_id)
  [ "$(fm_backend_herdr_pane_agent_state "$session" "$pane")" = live ] || return 1
  ! board_open || return 1
  case "$(crew_line)" in 'state: done '*) ;; *) return 1 ;; esac
  [ -z "$(status_open_decisions "$STATE/$id.status" "$kind")" ] || return 1
  captain_hold_open || rc=$?
  [ "$rc" = 1 ]
}

# The worker's workspace is exactly one fm-<id> tab holding its pane, maybe
# beside other panes of that tab; prints those other panes, one per line.
topology() {
  local snapshot cwd wt out
  cwd=$(fm_backend_herdr_current_path "$session:$pane") || return 1
  [ -d "$cwd" ] || return 1
  cwd=$(cd "$cwd" && pwd -P) || return 1
  wt=$(fm_meta_get "$meta" worktree)
  [ -d "$wt" ] || return 1
  wt=$(cd "$wt" && pwd -P) || return 1
  case "$cwd" in "$wt"|"$wt"/*) ;; *) return 1 ;; esac
  snapshot=$(fm_backend_herdr_cli "$session" api snapshot) || return 1
  out=$(printf '%s' "$snapshot" | jq -r --arg ws "$workspace" --arg tab "$tab" \
    --arg pane "$pane" --arg label "fm-$id" '
    .result.snapshot as $s
    | [$s.workspaces[]? | select(.workspace_id == $ws)] as $w
    | [$s.tabs[]? | select(.workspace_id == $ws)] as $t
    | [$s.panes[]? | select(.workspace_id == $ws)] as $p
    | if ($w | length) == 1 and $w[0].tab_count == 1 and $w[0].pane_count == ($p | length)
        and ($t | length) == 1 and $t[0].tab_id == $tab and $t[0].label == $label
        and ([$p[] | select(.pane_id == $pane)] | length) == 1
        and all($p[]; .tab_id == $tab and (.pane_id | type) == "string")
      then "ok", ($p[] | select(.pane_id != $pane) | .pane_id)
      else empty end
  ') || return 1
  [ "${out%%$'\n'*}" = ok ] || return 1
  out=${out#ok}
  printf '%s' "${out#$'\n'}"
}

# Every pane beside the worker holds no agent and only idle shells or a known
# read-only viewer, such as the live no-mistakes view.
beside_safe() {  # <panes>
  local other state
  while IFS= read -r other; do
    [ -n "$other" ] || continue
    state=$(fm_backend_herdr_pane_agent_state "$session" "$other")
    case "$state" in no-agent|stale-agent) ;; *) return 1 ;; esac
    fm_backend_herdr_pane_shell_tree "$session" "$other" viewers || return 1
  done <<EOF
$1
EOF
}

# A private copy of the task record with the closed-presentation fields; the
# caller publishes it.
stage_closed_meta() {
  local stage
  stage=$(mktemp "$STATE/.$id.presentation-close.XXXXXX") || return 1
  if ! {
    awk -F= '$1 != "presentation" && $1 != "presentation_closed_at"' "$meta"
    printf 'presentation=closed\npresentation_closed_at=%s\n' "$(date +%s)"
  } > "$stage"; then
    rm -f "$stage"
    return 1
  fi
  printf '%s' "$stage"
}

# The caller holds this task's control lock only when the lock records exactly
# the live pid it named; anything else takes the lock as usual.
control_lock_held_by_caller() {
  local holder=${FM_PRESENTATION_CONTROL_LOCK_PID:-} recorded
  case "$holder" in ''|*[!0-9]*) return 1 ;; esac
  [ "$holder" = "$PPID" ] || return 1
  recorded=$(cat "$STATE/.control-$id.lock/pid" 2>/dev/null) || return 1
  [ "$recorded" = "$holder" ] && kill -0 "$holder" 2>/dev/null
}

close_one() (
  local id=$1 mode=${2:-close} wait=30
  [ "$mode" != heartbeat ] || wait=5
  case "$id" in ''|*[!A-Za-z0-9._-]*) exit 0 ;; esac
  meta="$STATE/$id.meta"
  [ -f "$meta" ] && [ ! -L "$meta" ] || exit 0
  [ "$(fm_meta_get "$meta" backend)" = herdr ] || exit 0
  [ "$(fm_meta_get "$meta" presentation)" != closed ] || exit 0
  case "$(fm_meta_get "$meta" kind)" in ship|scout) ;; *) exit 0 ;; esac
  [ -z "$(fm_meta_get "$meta" remote_host)" ] || exit 0
  locks=()
  # shellcheck disable=SC2329 # Invoked by the EXIT trap below.
  cleanup() {
    local n
    for ((n=${#locks[@]}-1; n>=0; n--)); do fm_lock_release "${locks[n]}" || true; done
  }
  trap cleanup EXIT
  trap 'exit 1' HUP INT TERM
  if ! control_lock_held_by_caller; then
    fm_lock_try_acquire "$STATE/.control-$id.lock" || { reason 'lifecycle lock busy'; exit 0; }
    locks+=("$STATE/.control-$id.lock")
  fi
  for lock in "$STATE/.spawn-$id.lock" "$(fm_meta_lock_path "$meta")"; do
    fm_lock_try_acquire "$lock" || { reason 'lifecycle lock busy'; exit 0; }
    locks+=("$lock")
  done
  fm_backend_validate_task_endpoint "$meta" "$id" >/dev/null || { reason 'invalid endpoint ownership'; exit 0; }
  [ "$FM_BACKEND_VALIDATED_BACKEND" = herdr ] || exit 0
  [ -z "$(fm_meta_get "$meta" remote_host)" ] || exit 0
  case "$(fm_meta_get "$meta" kind)" in ship|scout) ;; *) exit 0 ;; esac
  [ "$(fm_meta_get "$meta" presentation)" != closed ] || exit 0
  if [ "$mode" = stopped ]; then
    record_stop || { reason 'stop record could not be saved'; exit 1; }
  fi
  session=$(fm_meta_get "$meta" herdr_session)
  workspace=$(fm_meta_get "$meta" herdr_workspace_id)
  tab=$(fm_meta_get "$meta" herdr_tab_id)
  pane=$(fm_meta_get "$meta" herdr_pane_id)
  lock=$(fm_backend_herdr_presentation_session_lock_path "$session") || { reason 'session lock unavailable'; exit 0; }
  fm_lock_acquire_wait_max "$lock" "$wait" || { reason 'presentation lock busy'; exit 0; }
  locks+=("$lock")
  pending="$STATE/$id.presentation-close.pending"
  checksum="$STATE/$id.presentation-close.checksum"
  if [ -f "$pending" ] && [ ! -L "$pending" ] && [ -f "$checksum" ] && [ ! -L "$checksum" ]; then
    if [ "$(cksum < "$meta")" = "$(cat "$checksum")" ] \
      && [ "$(fm_meta_get "$pending" presentation)" = closed ] \
      && [ "$(fm_meta_get "$pending" window)" = "$session:$pane" ] \
      && [ "$(fm_backend_herdr_workspace_presence_state "$session" "$workspace")" = dead ]; then
      mv "$pending" "$meta" || { reason 'closed workspace; metadata publication failed'; exit 1; }
      rm -f "$checksum"
      reason 'closed'
      exit 0
    fi
  fi
  not_running || { reason 'task is still running or its stop is unproven'; exit 0; }
  if [ "$(fm_backend_herdr_workspace_presence_state "$session" "$workspace")" = dead ]; then
    # Nothing is left to close: record the retired presentation so pane
    # monitoring stops expecting a workspace that is already gone.
    stage=$(stage_closed_meta) || { reason 'cannot stage closed metadata'; exit 1; }
    mv "$stage" "$meta" || { rm -f "$stage"; reason 'cannot publish closed metadata'; exit 1; }
    reason 'workspace already gone; closure recorded'
    printf 'presentation closed: %s\n' "$id"
    exit 0
  fi
  ! board_open || { reason 'task authors an open board; its pane stays until the board ends'; exit 0; }
  beside=$(topology) || { reason 'workspace ownership or tab topology not proven'; exit 0; }
  agent=$(fm_backend_herdr_pane_agent_state "$session" "$pane")
  case "$agent" in no-agent|stale-agent) ;; *) reason 'agent exit not proven'; exit 0 ;; esac
  fm_backend_herdr_pane_shell_tree "$session" "$pane" || { reason 'pane has live or unreadable processes'; exit 0; }
  if [ -n "$beside" ]; then
    beside_safe "$beside" \
      || { reason 'a pane beside the worker runs an agent or a process that is not a known viewer'; exit 0; }
    # Close each viewer first, rechecking it just before; the worker pane then
    # closes alone, exactly as a single-pane tab does.
    while IFS= read -r other; do
      [ -n "$other" ] || continue
      beside_safe "$other" || { reason 'pre-close revalidation failed'; exit 0; }
      fm_backend_herdr_projection_close_pane_focus_preserving "$session" "$other" \
        "$(fm_backend_herdr_pane_agent_state "$session" "$other")" \
        || { reason 'viewer pane close unconfirmed; task retained'; exit 0; }
    done <<EOF
$beside
EOF
  fi
  # Recheck the topology and process proof immediately before the exact close.
  if ! beside=$(topology) || [ -n "$beside" ] || ! fm_backend_herdr_pane_shell_tree "$session" "$pane"; then
    reason 'pre-close revalidation failed'
    exit 0
  fi
  [ ! -L "$pending" ] && [ ! -L "$checksum" ] || { reason 'unsafe pending record'; exit 0; }
  cksum < "$meta" > "$checksum" || { reason 'cannot stage original checksum'; exit 1; }
  stage=$(stage_closed_meta) || { reason 'cannot stage closed metadata'; exit 1; }
  mv "$stage" "$pending" || { rm -f "$stage"; reason 'cannot publish staged metadata'; exit 1; }
  close_rc=0
  fm_backend_herdr_projection_close_pane_focus_preserving "$session" "$pane" "$agent" || close_rc=$?
  if [ "$(fm_backend_herdr_workspace_presence_state "$session" "$workspace")" = dead ]; then
    mv "$pending" "$meta" || { reason 'closed workspace; metadata publication failed'; exit 1; }
    rm -f "$checksum"
    reason "closed (focus-close result $close_rc)"
    printf 'presentation closed: %s\n' "$id"
  else
    reason "close unconfirmed (result $close_rc); task retained"
  fi
)

# Stop a finished worker through the control plane, which closes its pane.
stop_finished() {  # <task-id>
  local id=$1 out rc=0
  out=$("${FM_CONTROL_BIN:-$SCRIPT_DIR/fm-control.sh}" "$id" exit --finished 2>&1) || rc=$?
  if [ "$rc" -eq 0 ]; then
    reason 'finished worker stopped'
    printf 'finished worker stopped: %s\n' "$id"
  else
    reason "finished worker kept: $(printf '%s\n' "$out" | awk 'NF {last=$0} END {print substr(last, 1, 200)}')"
  fi
}

# One pass over this home's Herdr workers, then its orphaned projections.
# <budget> is heartbeat (20 candidates, 30 seconds) or all.
sweep() {
  local budget=$1 cursor start count=0 pass candidate
  cursor=$(cat "$STATE/.presentation-close-cursor" 2>/dev/null || true)
  start=$(date +%s)
  # Two lexical passes wrap once, without a growing candidate queue.
  for pass in after before; do
    for candidate in "$STATE"/*.meta; do
      [ -f "$candidate" ] && [ ! -L "$candidate" ] || continue
      id=${candidate##*/}; id=${id%.meta}
      if [[ "$id" > "$cursor" ]]; then [ "$pass" = after ] || continue
      else [ "$pass" = before ] || continue; fi
      [ "$(fm_meta_get "$candidate" backend)" = herdr ] || continue
      [ "$(fm_meta_get "$candidate" presentation)" != closed ] || continue
      printf '%s\n' "$id" > "$STATE/.presentation-close-cursor"
      meta=$candidate
      if finished; then
        stop_finished "$id" || true
      elif [ "$budget" = heartbeat ]; then
        close_one "$id" heartbeat || true
      else
        close_one "$id" || true
      fi
      count=$((count + 1))
      if [ "$budget" = heartbeat ] \
        && { [ "$count" -ge 20 ] || [ "$(( $(date +%s) - start ))" -ge 30 ]; }; then
        return 0
      fi
    done
  done
  FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" \
    "$SCRIPT_DIR/fm-herdr-session-cleanup.sh" --sweep 2>&1 || true
}

# --- One-time repair of plain fm-<task> spaces -------------------------------

# Why another home, not this one, decides about <id>'s space: a second mate
# home leaves every space it does not record to the primary's repair, and a
# primary leaves a local second mate's recorded tasks to that home.
repair_other_owner() {  # <id>
  local id=$1 registry line
  if [ -f "$FM_HOME/$FM_BACKEND_HERDR_SECONDMATE_MARKER" ]; then
    printf 'left for the primary home'
    return 0
  fi
  registry="$DATA/secondmates.md"
  [ -f "$registry" ] || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    secondmate_registry_parse_line "$line" || continue
    [ "$SECONDMATE_REGISTRY_REMOTE" -eq 0 ] || continue
    if [ -e "$SECONDMATE_REGISTRY_HOME/state/$id.meta" ]; then
      printf 'recorded by %s' "$SECONDMATE_REGISTRY_HOME"
      return 0
    fi
  done < "$registry"
  return 1
}

# Close one space the task's record does not name, only when it is exactly one
# fm-<id> tab and pane holding no agent and only idle shells, rechecked
# immediately before the focus-preserving exact-pane close.
repair_close_unrecorded() (  # <session> <workspace> <id>
  session=$1 workspace=$2 id=$3
  locks=()
  trap 'for ((n=${#locks[@]}-1; n>=0; n--)); do fm_lock_release "${locks[n]}" || true; done' EXIT
  fm_lock_try_acquire "$STATE/.spawn-$id.lock" || { echo 'kept: the task is being launched'; exit 0; }
  locks+=("$STATE/.spawn-$id.lock")
  lock=$(fm_backend_herdr_presentation_session_lock_path "$session") || { echo 'kept: no session lock'; exit 0; }
  fm_lock_acquire_wait_max "$lock" 30 || { echo 'kept: presentation lock busy'; exit 0; }
  locks+=("$lock")
  shape() {
    fm_backend_herdr_cli "$session" api snapshot 2>/dev/null | jq -er --arg ws "$workspace" --arg task "fm-$id" '
      .result.snapshot as $s
      | [$s.tabs[]? | select(.workspace_id == $ws)] as $t
      | [$s.panes[]? | select(.workspace_id == $ws)] as $p
      | select(($t | length) == 1 and ($p | length) == 1 and $t[0].label == $task
          and $p[0].tab_id == $t[0].tab_id)
      | $p[0].pane_id
    ' 2>/dev/null
  }
  pane=$(shape) || { echo 'kept: not exactly one fm tab and pane'; exit 0; }
  meta="$STATE/$id.meta"
  if [ -f "$meta" ] && [ "$(fm_meta_get "$meta" herdr_workspace_id)" = "$workspace" ]; then
    echo 'kept: the task now records this space'; exit 0
  fi
  agent=$(fm_backend_herdr_pane_agent_state "$session" "$pane")
  case "$agent" in no-agent|stale-agent) ;; *) echo "kept: agent $agent"; exit 0 ;; esac
  fm_backend_herdr_pane_shell_tree "$session" "$pane" || { echo 'kept: a process other than a shell runs'; exit 0; }
  if [ "$(shape)" != "$pane" ] || ! fm_backend_herdr_pane_shell_tree "$session" "$pane"; then
    echo 'kept: changed before close'; exit 0
  fi
  fm_backend_herdr_projection_close_pane_focus_preserving "$session" "$pane" "$agent" >/dev/null 2>&1 || true
  if [ "$(fm_backend_herdr_workspace_presence_state "$session" "$workspace")" = dead ]; then
    echo 'closed'
  else
    echo 'kept: close unconfirmed'
  fi
)

# Re-adopt a task's recorded flat space under the lifecycle locks close_one
# takes, so a launch or close cannot race the rename.
repair_adopt() (  # <session> <id>
  session=$1 id=$2 meta="$STATE/$2.meta"
  locks=()
  trap 'for ((n=${#locks[@]}-1; n>=0; n--)); do fm_lock_release "${locks[n]}" || true; done' EXIT
  for lock in "$STATE/.control-$id.lock" "$STATE/.spawn-$id.lock" "$(fm_meta_lock_path "$meta")"; do
    fm_lock_try_acquire "$lock" || { echo 'kept: lifecycle lock busy'; exit 0; }
    locks+=("$lock")
  done
  fm_backend_validate_task_endpoint "$meta" "$id" >/dev/null 2>&1 || { echo 'kept: invalid endpoint ownership'; exit 0; }
  [ "$(fm_meta_get "$meta" herdr_session)" = "$session" ] || { echo 'kept: another session'; exit 0; }
  lock=$(fm_backend_herdr_presentation_session_lock_path "$session") || { echo 'kept: no session lock'; exit 0; }
  fm_lock_acquire_wait_max "$lock" 30 || { echo 'kept: presentation lock busy'; exit 0; }
  locks+=("$lock")
  rc=0
  fm_backend_herdr_projection_adopt_flat "$session" "$STATE" "$id" "$FM_HOME" \
    "$(fm_meta_get "$meta" herdr_workspace_id)" "$(fm_meta_get "$meta" herdr_tab_id)" \
    "$(fm_meta_get "$meta" herdr_pane_id)" "$(fm_backend_herdr_workspace_label)" || rc=$?
  case "$rc" in
    0) echo 're-adopted' ;;
    2) echo 'kept: shape, parent or journal not proven' ;;
    *) echo 'kept: rename or binding not proven' ;;
  esac
)

# Visit every space in the named session whose label, without its work-state
# emoji, is fm-<id>. This home's recorded worker space is closed when the
# ordinary close rules allow it and otherwise re-adopted; a space the task does
# not record, or one no local home records, is closed only on the exact
# agent-free shell proof. --dry-run prints the same plan and changes nothing.
repair() {  # run|dry-run
  local mode=$1 session snapshot rows ws base id meta result agent pane projected=0
  session=$(fm_backend_herdr_session)
  snapshot=$(fm_backend_herdr_cli "$session" api snapshot) \
    || { echo "error: could not read herdr session '$session'" >&2; return 1; }
  rows=$(printf '%s' "$snapshot" | jq -r --arg wsp "$FM_BACKEND_HERDR_WORK_STATE_PREFIX_RE" '
    .result.snapshot.workspaces[]? | select((.label | type) == "string")
    | (.label | sub($wsp; "")) as $base
    | select($base | test("^fm-[A-Za-z0-9._-]+$"))
    | [.workspace_id, $base] | @tsv
  ') || { echo "error: could not parse herdr session '$session'" >&2; return 1; }
  fm_backend_herdr_presentation_enabled "$CONFIG" "$STATE" 2>/dev/null && projected=1
  while IFS=$'\t' read -r ws base; do
    [ -n "$ws" ] || continue
    id=${base#fm-}
    meta="$STATE/$id.meta"
    if [ -f "$meta" ] && [ ! -L "$meta" ] \
      && [ "$(fm_meta_get "$meta" backend)" = herdr ] \
      && [ "$(fm_meta_get "$meta" herdr_session)" = "$session" ] \
      && [ "$(fm_meta_get "$meta" herdr_workspace_id)" = "$ws" ]; then
      pane=$(fm_meta_get "$meta" herdr_pane_id)
      agent=$(fm_backend_herdr_pane_agent_state "$session" "$pane")
      if [ "$mode" = dry-run ]; then
        case "$agent:$projected" in
          no-agent:1|stale-agent:1) result='agent exited; would close where the close rules allow, otherwise re-adopt' ;;
          no-agent:0|stale-agent:0) result='agent exited; would close where the close rules allow' ;;
          *:1) result="agent $agent; would re-adopt" ;;
          *) result="agent $agent; kept, presentation spaces are off here" ;;
        esac
      else
        result=
        case "$agent" in
          no-agent|stale-agent)
            close_one "$id" || true
            [ "$(fm_meta_get "$meta" presentation)" != closed ] || result=closed
            ;;
        esac
        if [ -z "$result" ]; then
          if [ "$projected" = 1 ]; then result=$(repair_adopt "$session" "$id")
          else result='kept: presentation spaces are off here'; fi
        fi
      fi
      printf '%s %s (recorded worker %s): %s\n' "$ws" "$base" "$id" "$result"
    elif [ -f "$meta" ] && [ ! -L "$meta" ]; then
      if [ "$mode" = dry-run ]; then result='would close if only an idle shell remains'
      else result=$(repair_close_unrecorded "$session" "$ws" "$id"); fi
      printf '%s %s (not the space task %s records): %s\n' "$ws" "$base" "$id" "$result"
    elif result=$(repair_other_owner "$id"); then
      printf '%s %s: skipped, %s\n' "$ws" "$base" "$result"
    else
      if [ "$mode" = dry-run ]; then result='would close if only an idle shell remains'
      else result=$(repair_close_unrecorded "$session" "$ws" "$id"); fi
      printf '%s %s (no local task record): %s\n' "$ws" "$base" "$result"
    fi
  done <<EOF
$rows
EOF
}

[ "$#" -gt 0 ] || set -- --heartbeat
case "$1" in
  --help|-h) sed -n '2,/^set -eu/p' "$0" | sed '$d; s/^# \{0,1\}//' ;;
  --finished-eligible)
    [ "$#" -eq 2 ] || exit 2
    id=$2
    case "$id" in ''|*[!A-Za-z0-9._-]*) exit 2 ;; esac
    meta="$STATE/$id.meta"
    finished
    ;;
  --stopped)
    [ "$#" -eq 2 ] || exit 2
    close_one "$2" stopped
    ;;
  --repair)
    case "${2:-}" in
      '') [ "$#" -eq 1 ] || exit 2; repair run ;;
      --dry-run) [ "$#" -eq 2 ] || exit 2; repair dry-run ;;
      *) exit 2 ;;
    esac
    ;;
  --heartbeat|--sweep)
    [ "$#" -eq 1 ] || exit 2
    [ -d "$STATE" ] && [ ! -L "$STATE" ] || exit 0
    SWEEP_LOCK="$STATE/.presentation-sweep.lock"
    if [ "$1" = --heartbeat ]; then
      fm_lock_try_acquire "$SWEEP_LOCK" || exit 0
    else
      fm_lock_acquire_wait_max "$SWEEP_LOCK" 600 \
        || { echo 'error: another presentation sweep held its lock for 10 minutes' >&2; exit 1; }
    fi
    trap 'fm_lock_release "$SWEEP_LOCK" || true' EXIT
    if [ "$1" = --heartbeat ]; then sweep heartbeat; else sweep all; fi
    touch "$STATE/.presentation-sweep.last" 2>/dev/null || true
    ;;
  -*) echo "error: unknown option '$1'" >&2; exit 2 ;;
  *) [ "$#" -eq 1 ] || exit 2; close_one "$1" ;;
esac
