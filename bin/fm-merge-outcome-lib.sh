#!/usr/bin/env bash
# Shared durable, supervisor-facing outcome publication for a confirmed merge.
#
# Both a merge performed by this home and a merge detected by its existing poll
# use this operation, so neither outcome depends on an agent remembering it.
# This operation publishes the poll's local actionable row; the watcher
# immediately delivers that row as observation handling, not a second outcome
# path.
#
# The destination is the home's role, never the caller's choice:
#   - a secondmate home reports upward on its parent channel, resolved and
#     appended through bin/fm-parent-channel-lib.sh under its channel contract;
#   - a main home reports to the captain through the durable wake queue.
# A poll observed in a secondmate home also receives a local durable wake after
# the upward write, so the mate can handle its own poll observation.
# No new state file and no new transport are involved.
# A nonempty merge-step declaration (bin/fm-merge-steps-lib.sh) records the
# task's next stage before the notification marker is committed, so a failed
# record leaves this same merge eligible for retry, and the outcome names the
# remaining steps. An unreadable declaration is reported as such and is never
# staged or synced. The best-effort Linear sync that follows selects In Progress
# instead of Done while steps remain (bin/fm-linear-lib.sh). Cleanup checks the
# same declaration independently of the worker's done line.
# FM_BOARD_PICK_RESULT and FM_BOARD_PICK_KEY optionally carry the captured
# merge pick that fm-pr-merge.sh carried out. Once this home's own merge has its
# confirmed-landing record, including a retry that finds it already recorded,
# the pick's completion receipt goes through fm-captain-hold.sh. A poll never
# completes a pick. A receipt problem is reported as actionable on stderr and
# never changes the outcome status below, because the landing is recorded.
#
# Normal operation deduplicates the task's latest canonical PR identity through
# the merge-notification marker owned by bin/fm-pr-lib.sh. Main-home wake keys
# also include that PR identity so distinct PRs for a reused task remain
# distinct in queue presentation. The outcome is published before the marker
# is committed, so a failed commit stays eligible for at-least-once retry and
# may rarely duplicate rather than leave a merge silent.
#
# Sourced by bin/fm-pr-merge.sh, bin/fm-watch.sh, and tests. No side effects on
# source beyond its sourced libraries.

_FM_MERGE_OUTCOME_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=bin/fm-pr-lib.sh
. "$_FM_MERGE_OUTCOME_LIB_DIR/fm-pr-lib.sh"
# shellcheck source=bin/fm-parent-channel-lib.sh
. "$_FM_MERGE_OUTCOME_LIB_DIR/fm-parent-channel-lib.sh"
# shellcheck source=bin/fm-merge-steps-lib.sh
. "$_FM_MERGE_OUTCOME_LIB_DIR/fm-merge-steps-lib.sh"

# shellcheck disable=SC2034 # Public result consumed by sourcing callers.
FM_MERGE_OUTCOME_ALREADY_RECORDED=false

fm_merge_outcome_complete_pick() {  # <home> <state> <task-id> <origin> <pr-url>
  [ -n "${FM_BOARD_PICK_RESULT:-}" ] && [ "$4" = self ] || return 0
  if [ "${FM_BOARD_PICK_KEY:-}" != "merge.$3" ]; then
    printf 'actionable: merged %s, but the board pick %s is not the merge of %s, so no board pick was completed\n' \
      "$5" "${FM_BOARD_PICK_KEY:-(none)}" "$3" >&2
    return 0
  fi
  FM_HOME=$1 FM_STATE_OVERRIDE=$2 "$_FM_MERGE_OUTCOME_LIB_DIR/fm-captain-hold.sh" \
    picked "$FM_BOARD_PICK_RESULT" "$FM_BOARD_PICK_KEY" >/dev/null \
    || printf 'actionable: merged %s, but its board pick was not completed; once the cause above is fixed run bin/fm-captain-hold.sh picked %s %s, which never merges again\n' \
      "$5" "$FM_BOARD_PICK_RESULT" "$FM_BOARD_PICK_KEY" >&2
  return 0
}

# fm_merge_outcome_report <home> <state> <task-id> <pr-url> <origin> [authority]
#
# <origin> says who observed the merge, because that decides whether the
# existing poll path also needs a local wake:
#   self - this home performed the merge.
#   poll - this home's merge poll detected the merge, so the canonical outcome
#          also wakes this home after any upward hop needed by a secondmate.
# Optional <authority> is away, attended, or external (the retired yolo and
# away-grant values are still accepted for a persisted authority written before
# the words model landed). Away, external, and the retired tags are appended to
# the ledger line; attended remains untagged. The merge entrypoint supplies its
# authority after forge acceptance, while the poll supplies the persisted
# identity-bound value or external when no matching record proves that this
# home authorized the merge.
#
# Returns 0 when the outcome is recorded (or already was), 2 on an invalid
# request, 3 when this home's own role or parent binding cannot be read well
# enough to say where the outcome belongs, and 1 on any other failure to
# record. A caller that has already merged must report a non-zero return rather
# than treat it as success: the merge landed and the record did not.
fm_merge_outcome_report() {  # <home> <state> <task-id> <pr-url> <origin> [authority]
  local home=$1 state=$2 id=$3 url=$4 origin=$5
  local authority=${6-} suffix=
  local self_rc=0 destination='' line lock status=0
  local provider host path number steps_count=0 data
  # shellcheck disable=SC2034 # Sourced wake helpers consume these scoped globals.
  local STATE FM_WAKE_QUEUE FM_WAKE_QUEUE_LOCK
  FM_MERGE_OUTCOME_ALREADY_RECORDED=false
  case "$origin" in self|poll) ;; *) return 2 ;; esac
  case "$authority" in
    away|external|yolo|away-grant) suffix=" $authority" ;;
    attended|'') ;;
    *) return 2 ;;
  esac
  fm_pr_task_id_valid "$id" || return 2
  fm_pr_url_parse "$url" || return 2
  provider=$FM_PR_PROVIDER
  host=$FM_PR_HOST
  path=$FM_PR_PATH
  number=$FM_PR_NUMBER
  [ -d "$state" ] && [ ! -L "$state" ] || return 1
  data=${FM_DATA_OVERRIDE:-$home/data}
  # -1 marks an unreadable declaration: the merge stays reported, not staged.
  steps_count=-1
  if fm_merge_steps_read "$data" "$id"; then
    steps_count=$FM_MERGE_STEPS_COUNT
  fi

  # Before the notification lock: the poll already owns the task control lock,
  # while an attended caller needs to acquire it. Never invert that order.
  if [ "$steps_count" -gt 0 ] && ! fm_pr_poll_merge_already_notified "$state" "$id" \
      "$provider" "$host" "$path" "$number"; then
    fm_merge_steps_stage "$home" "$state" "$id" "$url" || return 1
  fi
  case "$steps_count" in
    0) ;;
    -1) suffix="$suffix; steps left after merge unreadable in $data/$id/brief.md; fix it before cleanup" ;;
    1) suffix="$suffix; 1 step left; next stage: $data/$id/post-merge.md" ;;
    *) suffix="$suffix; $steps_count steps left; next stage: $data/$id/post-merge.md" ;;
  esac

  if destination=$(fm_parent_channel_destination "$home" "$state"); then
    line="done [key=merged-$id]: merged $id $FM_PR_URL$suffix"
    [ "$steps_count" -eq 0 ] || line="working [key=merged-$id]: merged $id $FM_PR_URL$suffix"
  else
    self_rc=$?
    [ "$self_rc" -eq 1 ] || return 3
    destination=''
  fi

  # shellcheck disable=SC2034 # The sourced fm-wake-lib.sh below reads this scoped STATE.
  STATE=$state
  # shellcheck source=bin/fm-wake-lib.sh
  . "$_FM_MERGE_OUTCOME_LIB_DIR/fm-wake-lib.sh"
  lock="$state/$id.pr-poll-merge-notified.lock"
  fm_lock_acquire_wait "$lock" "$state" || return 1
  if fm_pr_poll_merge_already_notified "$state" "$id" \
    "$provider" "$host" "$path" "$number"; then
    # shellcheck disable=SC2034 # Public result consumed by sourcing callers.
    FM_MERGE_OUTCOME_ALREADY_RECORDED=true
    fm_lock_release "$lock"
    fm_merge_outcome_complete_pick "$home" "$state" "$id" "$origin" "$url"
    return 0
  fi

  if [ -n "$destination" ]; then
    fm_parent_channel_append_once "$destination" "$(status_stamp_line "$line")" || status=1
  fi
  if [ "$status" -eq 0 ] && { [ "$origin" = poll ] || [ -z "$destination" ]; }; then
    fm_wake_append check "merged-$id-$FM_PR_URL" \
      "check: merge landed: $id $FM_PR_URL$suffix" || status=1
  fi
  if [ "$status" -eq 0 ]; then
    fm_pr_poll_merge_mark_notified "$state" "$id" \
      "$provider" "$host" "$path" "$number" || status=1
  fi
  fm_lock_release "$lock"
  # Opt-in fleet activity ledger (docs/fleet-ledger.md); off costs one file test.
  [ ! -e "${FM_CONFIG_OVERRIDE:-$home/config}/fleet-ledger" ] || [ "$status" -ne 0 ] || FM_HOME=$home FM_STATE_OVERRIDE=$state "$_FM_MERGE_OUTCOME_LIB_DIR/fm-fleet-ledger.sh" merged "$id" pr "$FM_PR_URL" || true
  if [ "$status" -eq 0 ] && [ "$steps_count" -ge 0 ] && [ -f "${FM_CONFIG_OVERRIDE:-$home/config}/linear" ]; then
    FM_HOME=$home FM_STATE_OVERRIDE=$state \
      bash "$_FM_MERGE_OUTCOME_LIB_DIR/fm-linear-lib.sh" merge "$id" "$url" || true
  fi
  if [ "$status" -eq 0 ]; then
    fm_merge_outcome_complete_pick "$home" "$state" "$id" "$origin" "$url"
  fi
  return "$status"
}
