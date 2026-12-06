#!/usr/bin/env bash
# Steps remaining after a ship lands.
# Usage: bash bin/fm-merge-steps-lib.sh <id>
#        bash bin/fm-merge-steps-lib.sh --stage <id> <landed-reference>
# The first form prints the merge prompt: "merge, and the ticket is done", or
# "merge, N steps left" followed by the list. --stage records the next stage
# after a confirmed landing, for a merge whose outcome reported an unreadable
# declaration once that declaration is fixed.
# Source it for fm_merge_steps_read <data> <id>, which sets FM_MERGE_STEPS (a
# JSON array) and FM_MERGE_STEPS_COUNT; an empty or absent list needs no jq.
# bin/fm-brief.sh owns the worker declaration and ready-note contract.
# The exact `## Steps left after merge` section in data/<id>/brief.md is the
# source of truth: one nonempty `- ` item per line, no nested lists or prose.
# Empty or absent sections mean zero steps (including legacy tasks), except
# that a recorded next stage requires an explicit declaration until cleanup.
# Malformed declarations refuse a merge or cleanup instead of implying done.
# fm_merge_steps_stage <home> <state> <id> <landed-reference> records the next
# stage in data/<id>/post-merge.md and the existing backlog body, preserving
# its other fields. Repeating a stage replaces only the block delimited by
# <!-- firstmate:post-merge --> and <!-- /firstmate:post-merge --> rather than
# adding another task. Manual/no-backlog homes retain the same durable artifact.
# Call only after confirmed landing, under the task control lock (or let this
# function acquire it); FM_LINEAR_CONTROL_LOCK_HELD=1 denotes an owned lock.
# A stage with steps loads the tasks-axi, backlog-transition, and wake libraries
# into the calling shell; only STATE and the wake queue paths are local to it.
# fm_merge_steps_open <data> <id> is true while that recorded stage still
# lists steps or its declaration cannot be read.
# Clearing the declaration after verified completion permits ordinary cleanup.

_FM_MERGE_STEPS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=bin/fm-brief-heading-lib.sh
. "$_FM_MERGE_STEPS_DIR/fm-brief-heading-lib.sh"

fm_merge_steps_read() {  # <data> <id>; sets FM_MERGE_STEPS and FM_MERGE_STEPS_COUNT
  local file="$1/$2/brief.md" stage="$1/$2/post-merge.md" body
  FM_MERGE_STEPS='[]'
  FM_MERGE_STEPS_COUNT=0
  case "$2" in ''|.|..|*[!A-Za-z0-9._-]*) return 1 ;; esac
  if [ ! -e "$file" ] && [ ! -L "$file" ]; then
    [ ! -e "$stage" ] && [ ! -L "$stage" ] && return 0
    printf 'error: missing merge-step declaration for recorded next stage: %s\n' "$stage" >&2
    return 1
  fi
  [ -f "$file" ] && [ -r "$file" ] && [ ! -L "$file" ] || return 1
  if ! fm_brief_heading_present "$file" '## Steps left after merge'; then
    [ ! -e "$stage" ] && [ ! -L "$stage" ] && return 0
    printf 'error: missing merge-step declaration for recorded next stage: %s\n' "$stage" >&2
    return 1
  fi
  body=$(fm_brief_heading_body "$file" '## Steps left after merge') || return 1
  case "$body" in *[![:space:]]*) ;; *) return 0 ;; esac
  command -v jq >/dev/null 2>&1 || {
    printf 'error: reading Steps left after merge in %s requires jq on PATH\n' "$file" >&2
    return 1
  }
  FM_MERGE_STEPS=$(printf '%s' "$body" | jq -Rse '
    split("\n") | map(select(test("^\\s*$") | not)) |
    if all(.[]; test("^- \\S[^\\r\\n]*$") and (explode | all(.[]; . >= 32 and . != 127)))
    then map(.[2:]) else error("invalid steps left after merge") end') || {
      FM_MERGE_STEPS='[]'
      printf 'error: invalid Steps left after merge in %s\n' "$file" >&2
      return 1
    }
  FM_MERGE_STEPS_COUNT=$(printf '%s' "$FM_MERGE_STEPS" | jq length) || return 1
}

fm_merge_steps_prompt() {  # <data> <id>
  fm_merge_steps_read "$1" "$2" || return 1
  if [ "$FM_MERGE_STEPS_COUNT" -eq 0 ]; then
    printf 'merge, and the ticket is done\n'
    return 0
  fi
  printf '%s' "$FM_MERGE_STEPS" | jq -r '
    "merge, \(length) step\(if length == 1 then "" else "s" end) left", (.[] | "- " + .)'
}

fm_merge_steps_open() {  # <data> <id>
  case "$2" in ''|.|..|*[!A-Za-z0-9._-]*) return 1 ;; esac
  [ -e "$1/$2/post-merge.md" ] || [ -L "$1/$2/post-merge.md" ] || return 1
  fm_merge_steps_read "$1" "$2" 2>/dev/null || return 0
  [ "$FM_MERGE_STEPS_COUNT" -gt 0 ]
}

fm_merge_steps_stage() {  # <home> <state> <id> <landed-reference>
  local data=${FM_DATA_OVERRIDE:-$1/data} lock=''
  # shellcheck disable=SC2034 # The sourced wake library consumes these globals.
  local STATE=$2 FM_WAKE_QUEUE='' FM_WAKE_QUEUE_LOCK=''
  fm_merge_steps_read "$data" "$3" || return 1
  [ "$FM_MERGE_STEPS_COUNT" -gt 0 ] || return 0
  # These libraries are canonical lint roots in their own right, so they stay
  # analysis boundaries here, as the wake library does in bin/fm-lease-lib.sh;
  # following them would re-expand their large graphs in every script that
  # sources this library.
  # shellcheck source=/dev/null
  . "$_FM_MERGE_STEPS_DIR/fm-tasks-axi-lib.sh"
  # shellcheck source=/dev/null
  . "$_FM_MERGE_STEPS_DIR/fm-backlog-transition-lib.sh"
  # shellcheck source=/dev/null
  . "$_FM_MERGE_STEPS_DIR/fm-wake-lib.sh"
  [ "${FM_LINEAR_CONTROL_LOCK_HELD:-0}" = 1 ] || lock="$2/.control-$3.lock"
  # The subshell holds the control lock under its own pid and releases it from
  # its EXIT trap. It sources and assigns nothing: ShellCheck follows this
  # library into every script that sources it and would report each variable
  # assigned in here as lost at the subshell's end wherever that script reads
  # the same name (SC2031).
  (
    if [ -n "$lock" ]; then
      fm_lock_acquire_wait "$lock" || exit 1
      trap 'fm_lock_release "$lock"' EXIT
    fi
    _fm_merge_steps_record "$1" "$data" "$3" "$4"
  )
}

_fm_merge_steps_record() {  # <home> <data> <id> <landed-reference>; under the control lock
  local data=$2 id=$3 landed=$4 config stage file tmp rc=0 row body
  config=${FM_CONFIG_OVERRIDE:-$1/config}
  stage=$(printf '%s' "$FM_MERGE_STEPS" | jq -r --arg landed "$landed" '
    "<!-- firstmate:post-merge -->\n## Next stage after merge\n\nLanded: " + $landed + "\n\n" +
    (map("- " + .) | join("\n")) + "\n<!-- /firstmate:post-merge -->"') || return 1
  file="$data/$id/post-merge.md"
  [ ! -L "$file" ] && [ ! -d "$file" ] || return 1
  tmp=$(mktemp "$data/$id/.post-merge.XXXXXX") || return 1
  if ! { printf '%s\n' "$stage" > "$tmp" && mv "$tmp" "$file"; }; then
    rm -f "$tmp"
    return 1
  fi
  fm_backlog_transition_applies "$config" "$data" ship || rc=$?
  case "$rc" in 1) return 0 ;; 0) ;; *) return 1 ;; esac
  row=$(fm_backlog_row_show "$data" "$id" --full) || return 1
  body=$(printf '%s\n' "$row" | sed -n 's/^  body: //p')
  case "$body" in \"*\") body=$(printf '%s' "$body" | jq -er 'select(type == "string")') || return 1 ;; -) body='' ;; esac
  # Linear may append its linkage after this block on the first merge attempt.
  # Preserve that and all other notes, including notes without their own heading.
  body=$(printf '%s\n' "$body" | awk '
    /^<!-- firstmate:post-merge -->$/ {skip=1; next}
    /^<!-- \/firstmate:post-merge -->$/ {skip=0; next}
    !skip {print}') || return 1
  fm_backlog_mutate "$data" update "$id" --body "${body}${body:+$'\n\n'}$stage" >/dev/null || return 1
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  _fm_merge_steps_home=${FM_HOME:-${FM_ROOT_OVERRIDE:-$(cd "$_FM_MERGE_STEPS_DIR/.." && pwd)}}
  case "${1:-}" in
    --help) sed -n '2,/^$/s/^# \{0,1\}//p' "$0" ;;
    --stage)
      [ "$#" -eq 3 ] && [ -n "$3" ] || exit 2
      fm_merge_steps_stage "$_fm_merge_steps_home" "${FM_STATE_OVERRIDE:-$_fm_merge_steps_home/state}" "$2" "$3"
      ;;
    *)
      [ "$#" -eq 1 ] || exit 2
      fm_merge_steps_prompt "${FM_DATA_OVERRIDE:-$_fm_merge_steps_home/data}" "$1"
      ;;
  esac
fi
