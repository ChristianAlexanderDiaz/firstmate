#!/usr/bin/env bash
# Automatically attempt ordinary teardown of completed tasks in an opted-in home.
# Usage: fm-auto-teardown.sh <task-id> | --sweep | --help
# Internal locked check: fm-auto-teardown.sh --eligible <task-id> <spawn-gen>
# config/auto-teardown is a presence flag, absent by default. Metadata with any
# keep_open=1 row is skipped; remove that row to restore automatic cleanup.
# Called for tasks whose wakes or captain outcomes main has acknowledged.
# A completed task whose attempt does not finish (its harness still busy, a
# pending steer, a branch not landed yet, or a refused teardown) is remembered
# in state/<id>.auto-teardown-retry with its spawn generation and status-log
# checksum. --sweep, run by the watcher heartbeat, retries at most ten such
# tasks per run, starting none after 30 seconds and rotating its cursor. A
# record whose task, generation or status log changed is not retried: newer
# status is cleaned up only after main acknowledges it again.
# Ships require an identity-matched merge-poll notification, or a local-only
# branch reachable from the project's checked-out default branch (origin/HEAD,
# falling back to a local main or master branch).
# Scouts require their report and the existing captain-call verify gate.
# Done followed only by resolved events is also complete. Scouts may finish
# with a recorded, fully answered captain-call inventory instead of done.
# A ship or scout without that proof is also complete when
# state/<id>.ticket-closed, written by bin/fm-linear-lib.sh closed-tickets,
# records its Linear ticket closed or reassigned for this spawn generation
# within two hours. Such a task also needs no open captain call, and only
# teardown's landed-work test then decides whether its copy still holds work.
# Its refusals print "kept: <reason>" (needs the captain) or "waiting:
# <reason>" (passes on its own), and --eligible prints which proof applied.
# Under either proof, a ship whose Steps left after merge declaration
# (bin/fm-merge-steps-lib.sh) still lists steps or cannot be read is kept.
# All kinds require an idle or exited harness (a closed presentation proves the
# exit) and no unhandled steering inbox records; active runs, resumed work, and
# open status decisions remain ineligible.
# fm-teardown.sh rechecks eligibility and incarnation under its lifecycle locks
# and owns every ordinary safety check.
# Refusals are reduced to one output line; nothing is forced or discarded here,
# and only --sweep retries.
# Successful teardown retires metadata, making subsequent calls no-ops.
set -eu
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_HOME=${FM_HOME:-${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}}
STATE=${FM_STATE_OVERRIDE:-$FM_HOME/state}
CONFIG=${FM_CONFIG_OVERRIDE:-$FM_HOME/config}
DATA=${FM_DATA_OVERRIDE:-$FM_HOME/data}
if [ "${1:-}" = --help ] || [ "${1:-}" = -h ]; then
  sed -n '2,/^set -eu/p' "${BASH_SOURCE[0]}" | sed '$d; s/^# \{0,1\}//'
  exit 0
fi
CHECK_ONLY=0
SWEEP=0
if [ "${1:-}" = --eligible ]; then CHECK_ONLY=1; shift; fi
if [ "${1:-}" = --sweep ] && [ "$#" -eq 1 ]; then SWEEP=1; fi
[ -e "$CONFIG/auto-teardown" ] || exit "$CHECK_ONLY"
# Main owns cleanup; branch drains must not mutate tasks outside their grants.
[ "${FM_SUPERVISION_ACTOR:-main}" = main ] || exit "$CHECK_ONLY"
# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"
# shellcheck source=bin/fm-task-inbox-lib.sh
. "$SCRIPT_DIR/fm-task-inbox-lib.sh"
# shellcheck source=bin/fm-busy-lib.sh
. "$SCRIPT_DIR/fm-busy-lib.sh"
# shellcheck source=bin/fm-classify-lib.sh
. "$SCRIPT_DIR/fm-classify-lib.sh"
# shellcheck source=bin/fm-dod-lib.sh
. "$SCRIPT_DIR/fm-dod-lib.sh"
# shellcheck source=bin/fm-merge-steps-lib.sh
. "$SCRIPT_DIR/fm-merge-steps-lib.sh"
if [ "$CHECK_ONLY" -eq 1 ]; then
  [ "$#" -eq 2 ] && [ -n "$2" ] || exit 2
else
  [ "$#" -eq 1 ] || exit 2
fi
[ "$SWEEP" -eq 1 ] || fm_pr_task_id_valid "$1" || exit 2

meta_value() { sed -n "s/^$2=//p" "$1" | tail -1; }

# The task's own state proves completion.
completed() {  # <meta> <id> <kind> <crew-line>
  local meta=$1 id=$2 kind=$3 current=$4 last verb
  case "$current" in
    "state: done "*) ;;
    'state: unknown · source: none · no current-state source available'|\
    'state: unknown · source: status-log · presentation closed; waiting declaration changed · presentation: closed'|\
    'state: paused · source: status-log · '*|\
    'state: parked · source: status-log · '*)
      last=$(status_last_work_line "$STATE/$id.status") || return 1
      verb=$(status_line_verb "$last")
      case "$verb" in
        done)
          # Only the resolution-only fallback may recover an earlier done.
          case "$current" in
            'state: unknown · source: none · '*|'state: unknown · source: status-log · presentation closed; waiting declaration changed · presentation: closed') ;;
            *) return 1 ;;
          esac
          fm_dod_accept_ship_done "$kind" "$(meta_value "$meta" mode)" \
            "$(meta_value "$meta" worktree)" "$(meta_value "$meta" project)" \
            "$last" "$STATE" "$id" "$meta" >/dev/null || return 1
          ;;
        paused|captain-held|needs-decision)
          [ "$kind" = scout ] || return 1
          if [ "$verb" = paused ]; then
            [ "$(status_declared_wait_owner "$last")" = captain ] || return 1
          fi
          FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_DATA_OVERRIDE="$DATA" \
            FM_CONFIG_OVERRIDE="$CONFIG" "$SCRIPT_DIR/fm-captain-hold.sh" verify "$id" --answered >/dev/null 2>&1 || return 1
          ;;
        *) return 1 ;;
      esac
      ;;
    *) return 1 ;;
  esac
}

# bin/fm-linear-lib.sh closed-tickets records a closed or reassigned ticket for
# this spawn generation; a reading older than two hours proves nothing.
ticket_closed() {  # <meta> <id>
  local record="$STATE/$2.ticket-closed" observed gen
  [ -f "$record" ] && [ ! -L "$record" ] || return 1
  gen=$(meta_value "$1" spawn_gen)
  [ -n "$gen" ] && [ "$(meta_value "$record" spawn_gen)" = "$gen" ] || return 1
  observed=$(meta_value "$record" observed_at)
  case "$observed" in ''|*[!0-9]*) return 1 ;; esac
  [ "$(( $(date +%s) - observed ))" -le 7200 ]
}

# eligible sets COMPLETE=1 once completion is proven, so a refusal after that
# point is remembered for the heartbeat retry. COMPLETION names the proof
# (normal or ticket-closed). A ticket-closed refusal also sets REASON:
# "kept: ..." for what needs the captain, "waiting: ..." for what passes on its
# own. An ordinary refusal stays silent, as before.
COMPLETE=0
COMPLETION=normal
REASON=
refuse() {  # <reason>; the caller returns 1 after it
  [ "$COMPLETION" != ticket-closed ] || REASON=$1
}
eligible() {
  local meta=$1 id=$2 kind mode project branch default ref current inbox record activity hold steps
  COMPLETE=0
  COMPLETION=normal
  REASON=
  if grep -qx 'keep_open=1' "$meta"; then
    if ticket_closed "$meta" "$id"; then COMPLETION=ticket-closed; fi
    refuse 'kept: kept open on purpose (keep_open=1)'
    return 1
  fi
  # A landed ship is not a finished ticket while steps remain after merge.
  steps='kept: steps left after merge'
  if fm_merge_steps_read "$DATA" "$id" 2>/dev/null; then
    [ "$FM_MERGE_STEPS_COUNT" -gt 0 ] || steps=
  else
    steps='kept: its steps left after merge cannot be read'
  fi
  if [ -n "$steps" ]; then
    if ticket_closed "$meta" "$id"; then COMPLETION=ticket-closed; fi
    refuse "$steps"
    return 1
  fi
  current=$(FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_DATA_OVERRIDE="$DATA" \
    FM_CONFIG_OVERRIDE="$CONFIG" FM_CREW_STATE_NO_FORGE=1 "$SCRIPT_DIR/fm-crew-state.sh" "$id") || return 1
  kind=$(meta_value "$meta" kind)
  kind=${kind:-ship}
  if ! completed "$meta" "$id" "$kind" "$current"; then
    ticket_closed "$meta" "$id" || return 1
    case "$kind" in ship|crewmate|scout) ;; *) return 1 ;; esac
    COMPLETION=ticket-closed
    # A busy harness or an attributed validation run is still work; a stale
    # working line under an idle or exited harness is not.
    case "$current" in
      'state: working · source: pane'*|*'source: run-step'*) refuse 'waiting: the worker is still working'; return 1 ;;
    esac
  fi
  COMPLETE=1
  inbox=$(fm_task_inbox_dir "$STATE" "$id")
  if [ -e "$inbox" ] || [ -L "$inbox" ]; then
    [ -d "$inbox" ] && [ -r "$inbox" ] && [ -x "$inbox" ] && [ ! -L "$inbox" ] || return 1
    for record in "$inbox"/*.msg; do
      [ ! -e "$record" ] && [ ! -L "$record" ] || { refuse 'waiting: a steer is still unread'; return 1; }
    done
  fi
  activity=$(fm_busy_classify_meta "$meta" "$id" "$STATE") || return 1
  case "$activity" in
    "idle "*|"dead "*) ;;
    *)
      [ "$(meta_value "$meta" presentation)" = closed ] \
        || { refuse 'waiting: the worker is still working'; return 1; }
      ;;
  esac
  [ -z "$(status_open_decisions "$STATE/$id.status" "$kind")" ] || { refuse 'kept: an open decision'; return 1; }
  if [ "$COMPLETION" = ticket-closed ]; then
    # Only a definite "no call" (absent or not held for the captain) proceeds.
    hold=0
    FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_DATA_OVERRIDE="$DATA" FM_CONFIG_OVERRIDE="$CONFIG" \
      "$SCRIPT_DIR/fm-captain-hold.sh" open "$id" --distinguish-absent >/dev/null 2>&1 || hold=$?
    case "$hold" in
      1|3) ;;
      0) refuse 'kept: an open captain call'; return 1 ;;
      *) refuse 'kept: its captain calls could not be read'; return 1 ;;
    esac
  fi
  case "$kind" in
    scout)
      [ -f "$DATA/$id/report.md" ] || { refuse 'kept: no report yet'; return 1; }
      FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_DATA_OVERRIDE="$DATA" \
        FM_CONFIG_OVERRIDE="$CONFIG" "$SCRIPT_DIR/fm-captain-hold.sh" verify "$id" >/dev/null 2>&1 \
        || { refuse 'kept: an unanswered captain call'; return 1; }
      return 0
      ;;
    ship|crewmate|'') ;;
    *) return 1 ;;
  esac
  # For a closed ticket, teardown's landed-work test alone decides whether the
  # copy still holds work.
  [ "$COMPLETION" = normal ] || return 0
  mode=$(meta_value "$meta" mode)
  if [ "$mode" = local-only ]; then
    project=$(meta_value "$meta" project)
    branch=$(meta_value "$meta" branch)
    branch=${branch:-fm/$id}
    git check-ref-format --branch "$branch" >/dev/null 2>&1 || return 1
    ref=$(git -C "$project" symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null || true)
    default=${ref#origin/}
    if [ -z "$default" ]; then
      for default in main master; do
        git -C "$project" show-ref --verify --quiet "refs/heads/$default" && break
      done
    fi
    [ "$(git -C "$project" symbolic-ref --quiet --short HEAD 2>/dev/null)" = "$default" ] || return 1
    git -C "$project" merge-base --is-ancestor "refs/heads/$branch" "refs/heads/$default" 2>/dev/null
  else
    fm_pr_metadata_identity_parse "$meta" || return 1
    fm_pr_poll_merge_already_notified "$STATE" "$id" "$FM_PR_META_PROVIDER" \
      "$FM_PR_META_HOST" "$FM_PR_META_PATH" "$FM_PR_META_NUMBER"
  fi
}

if [ "$CHECK_ONLY" -eq 1 ]; then
  meta="$STATE/$1.meta"
  [ -f "$meta" ] && [ ! -L "$meta" ] || exit 1
  [ "$(meta_value "$meta" spawn_gen)" = "$2" ] || exit 1
  eligible "$meta" "$1" || exit 1
  printf '%s\n' "$COMPLETION"
  exit 0
fi

status_sum() { cksum < "$STATE/$1.status" 2>/dev/null || printf 'absent'; }

# Remember an acknowledged, completed task whose cleanup has not finished.
retry_remember() {  # <id> <spawn-gen>
  local stage
  [ ! -L "$STATE/$1.auto-teardown-retry" ] || return 0
  stage=$(mktemp "$STATE/.$1.auto-teardown-retry.XXXXXX") || return 0
  if printf 'spawn_gen=%s\nstatus=%s\n' "$2" "$(status_sum "$1")" > "$stage"; then
    mv "$stage" "$STATE/$1.auto-teardown-retry" || rm -f "$stage"
  else
    rm -f "$stage"
  fi
}

attempt() {
  local meta=$1 id output gen rc=0
  [ -f "$meta" ] && [ ! -L "$meta" ] || return 0
  id=${meta##*/}; id=${id%.meta}
  fm_pr_task_id_valid "$id" || return 0
  gen=$(meta_value "$meta" spawn_gen)
  [ -n "$gen" ] || return 0
  if ! eligible "$meta" "$id"; then
    if [ "$COMPLETE" = 1 ]; then retry_remember "$id" "$gen"; else rm -f "${STATE:?}/${id:?}.auto-teardown-retry"; fi
    [ -z "$REASON" ] || printf 'auto-teardown: %s %s\n' "$id" "$REASON"
    return 0
  fi
  output=$(FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_CONFIG_OVERRIDE="$CONFIG" \
    "$SCRIPT_DIR/fm-teardown.sh" "$id" --auto "$gen" 2>&1) || rc=$?
  if [ "$rc" -eq 0 ]; then
    rm -f "${STATE:?}/${id:?}.auto-teardown-retry"
    printf 'auto-teardown: %s complete\n' "$id"
  else
    retry_remember "$id" "$gen"
    printf 'auto-teardown: %s: %s\n' "$id" "$(printf '%s\n' "$output" | awk '/^(REFUSED|error:|Error:)/ {print; found=1; exit} NF {last=$0} END {if (!found) print last}')"
  fi
}

sweep() {
  local cursor record id meta pass start count=0
  [ -d "$STATE" ] && [ ! -L "$STATE" ] || return 0
  cursor=$(cat "$STATE/.auto-teardown-cursor" 2>/dev/null || true)
  start=$(date +%s)
  for pass in after before; do
    for record in "$STATE"/*.auto-teardown-retry; do
      [ -f "$record" ] && [ ! -L "$record" ] || continue
      id=${record##*/}; id=${id%.auto-teardown-retry}
      if [[ "$id" > "$cursor" ]]; then [ "$pass" = after ] || continue
      else [ "$pass" = before ] || continue; fi
      fm_pr_task_id_valid "$id" || continue
      meta="$STATE/$id.meta"
      if [ ! -f "$meta" ] || [ -L "$meta" ] \
        || [ "$(meta_value "$meta" spawn_gen)" != "$(meta_value "$record" spawn_gen)" ]; then
        rm -f "$record"
        continue
      fi
      # Newer status lines wait for main's acknowledgement, which retries them.
      [ "$(status_sum "$id")" = "$(meta_value "$record" status)" ] || continue
      printf '%s\n' "$id" > "$STATE/.auto-teardown-cursor"
      attempt "$meta"
      count=$((count + 1))
      if [ "$count" -ge 10 ] || [ "$(( $(date +%s) - start ))" -ge 30 ]; then return 0; fi
    done
  done
}

if [ "$SWEEP" -eq 1 ]; then
  sweep
  exit 0
fi
attempt "$STATE/$1.meta"
