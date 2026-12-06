#!/usr/bin/env bash
# Deliberate captain-wait parking, called by fm-control under its task lock.
# The watcher samples every WAIT_AGENT_CHECK_SECS using the exited-wait probe.
# Only a direct captain hold or an explicit [wait=captain] pause qualifies.
# Unrouted needs-decision lines belong to firstmate and never qualify alone.
# A generation-bound semantic idle record must remain unchanged for 1800s of
# observation. Missing generations, unknown busy state, and secondmates refuse.
# state/<id>.captain-wait is an atomic journal: observing -> stopping -> parked
# -> launching -> complete. It binds the full metadata (except retired busy_gen
# and a closed waiting presentation), generation, decision occurrence and
# status prefix. Answers are saved before
# launch. An interrupted launch is never retried automatically: the existing
# exited-wait recovery wake and once-per-gate marker request reconciliation.
# No lifecycle implementation lives here; exit/resume/relaunch remain fm-control's.
# STATE and VERB are fm-control's caller-owned globals, not the local lowercase
# variables used while parsing journal/status fields.
# --worker-limits (the watcher's call) keeps that captain parking and extends
# the journal to every declared pause and unanswered worker decision, parked
# after 86400s. That clock (wait_since) starts at the first observation of the
# occurrence in this generation and survives watcher restarts and turn activity;
# a replacement, a changed wait or an open board restarts it. Current run-step
# execution vetoes parking. A provably busy worker is never parked for a wait:
# its turn stays with the ceiling below. Unknown semantic state is not called
# idle, so it parks only under the 86400s bound, after an interrupt that ends
# any hidden turn. A backend without recovery-grade liveness is refused, not
# exited. Open board authors remain exempt.
# The separate <id>.turn-limit observation bounds one continuously non-idle
# turn to FM_WORKER_TURN_MAX_SECS (default 86400, positive integer). A generation
# change, completed-turn notification, or observed idle starts a new episode;
# progress and rendered output never extend it. On adapters without a semantic
# turn source this is a conservative no-completion observation, not proof of
# busy state. The ceiling interrupts the turn, then exits via fm-control; it
# never kills a process.
# One durable check reports each exit, refusal and needed reconciliation,
# including board exemptions; interrupted actions are reconciled instead of
# blindly repeated. Wait answers must resolve the same occurrence; an `until`
# date alone is never an answer.
# shellcheck disable=SC2153

fm_captain_wait_meta() {  # <meta>
  sed -e '/^busy_gen=/d' -e '/^presentation=/d' -e '/^presentation_closed_at=/d' "$1"
}

# A parked worker is stopped when its agent is dead, or when the waiting-worker
# presentation was deliberately closed and its endpoint is now missing or a
# reused Herdr address; resume and relaunch prove that absence again before
# launching, and never send input to the address's new occupant.
fm_captain_wait_stopped() {
  case "$(agent_state)" in
    dead) return 0 ;;
    missing|reused) [ "$(fm_meta_get "$META" presentation)" = closed ] ;;
    *) return 1 ;;
  esac
}

fm_captain_wait_save() {  # <record> <json>
  local tmp
  tmp=$(mktemp "$1.XXXXXX") || return 1
  printf '%s\n' "$2" > "$tmp" && mv "$tmp" "$1"
}

fm_captain_wait_phase() {  # <record> <phase>
  local json
  json=$(jq --arg phase "$2" '.phase=$phase' "$1") || return 1
  fm_captain_wait_save "$1" "$json"
}

# Parked keeps the first parking time: a clearing time declared for after it
# is still owed one notice while nothing can recheck it.
fm_captain_wait_park() {  # <record>
  local json
  json=$(jq --argjson at "$(date +%s)" '.phase="parked" | .parked_at=(.parked_at // $at)' "$1") || return 1
  fm_captain_wait_save "$1" "$json"
}

fm_captain_wait_decision() {  # <task> -> JSON
  local task=$1 call line key open position rc=0
  if call=$("$SCRIPT_DIR/fm-captain-hold.sh" open "$task" --identity 2>/dev/null); then
    [ -n "${call%#*}" ] || return 1
    [ -z "$(status_own_open_decisions "$STATE/$task.status")" ] || return 1
    jq -cn --arg call "$call" '{type:"hold",identity:$call}'
    return
  else
    rc=$?
  fi
  [ "$rc" != 2 ] || return 2
  line=$(status_declared_wait_line "$STATE/$task.status")
  if [ "${WORKER_LIMITS:-0}" = 1 ]; then
    if [ -z "$line" ]; then
      line=$(status_current_line "$STATE/$task.status" "${KIND:-ship}")
      case "$(status_line_verb "$line")" in needs-decision|blocked) ;; *) return 1 ;; esac
      key=$(_fm_decision_key "$line") || return 1
      # current_line folds decisions into display prose; bind the actual log
      # occurrence so its timestamp and appended resolution remain verifiable.
      line=$(while IFS= read -r call; do
        [ "$(_fm_decision_key "$call")" = "$key" ] || continue
        case "$(status_line_verb "$call")" in needs-decision|blocked) printf '%s\n' "$call" ;; esac
      done < "$STATE/$task.status" | tail -1)
    fi
    status_is_captain_held "$line" && return 1 # Must bind through the hold owner above.
  else
    [ "$(status_declared_wait_owner "$line")" = captain ] || return 1
  fi
  key=$(_fm_decision_key "$line") || return 1
  # A different unanswered item is not licensed by this captain pause.
  open=$(status_own_open_decisions "$STATE/$task.status")
  [ -z "$(printf '%s\n' "$open" | awk -F '\t' -v key="$key" 'NF && $1 != key')" ] || return 1
  position=$(FM_CAPTAIN_WAIT_LINE="$line" awk '$0 == ENVIRON["FM_CAPTAIN_WAIT_LINE"] { position=NR } END { print position+0 }' "$STATE/$task.status") || return 2
  [ "$position" -gt 0 ] || return 2
  jq -cn --arg line "$line" --arg key "$key" --argjson position "$position" \
    '{type:"status",identity:$line,key:$key,position:$position}'
}

fm_captain_wait_matches() {  # <record> <meta> <task>
  local gen saved
  [ -f "$1" ] && [ -f "$2" ] || return 1
  [ "$(jq -r '.meta' "$1")" = "$(fm_captain_wait_meta "$2")" ] || return 1
  gen=$(fm_busy_current_gen "$STATE" "$3" 2>/dev/null) || gen=
  saved=$(jq -er '.gen | select(type == "string" and length > 0)' "$1") || return 1
  [ -n "$saved" ] && { [ "$gen" = "$saved" ] || [ -z "$gen" ]; }
}

fm_captain_wait_gen() { # <task>
  fm_busy_current_gen "$STATE" "$1" 2>/dev/null && return
  fm_meta_get "$STATE/$1.meta" spawn_gen
}

fm_captain_wait_evidence() { # <task> -> stable evidence; unknown is not idle
  local busy record
  busy=$(fm_busy_classify_meta "$STATE/$1.meta" "$1" "$STATE")
  record=$(fm_busy_record_read "$STATE" "$1" 2>/dev/null) || record=
  if [ "${WORKER_LIMITS:-0}" != 1 ]; then
    [ "${busy%% *}" = idle ] && [ "${record%% *}" = idle ] || return 1
  fi
  printf '%s|%s' "$busy" "$record"
}

# The bound that applies to <decision> under <evidence>: 1800 for the original
# idle captain wait, 86400 for any other wait whose worker is not provably busy,
# and nothing while a busy turn leaves the worker to the turn ceiling.
fm_captain_wait_limit() { # <decision-json> <evidence>
  local busy=${2%%|*} record=${2#*|} line
  if [ "${busy%% *}" = idle ] && [ "${record%% *}" = idle ]; then
    case "$(jq -r .type <<< "$1")" in
      hold) printf 1800; return ;;
      status)
        line=$(jq -r .identity <<< "$1")
        if [ "$(status_declared_wait_owner "$line")" = captain ]; then printf 1800; return; fi
        ;;
    esac
  fi
  [ "${WORKER_LIMITS:-0}" = 1 ] && [ "${busy%% *}" != busy ] || return 0
  printf 86400
}

fm_captain_wait_run_allows_parking() {
  [ "${WORKER_LIMITS:-0}" = 1 ] || return 0
  local line
  line=$(fm_run_timed 20 "${FM_CREW_STATE_BIN:-$SCRIPT_DIR/fm-crew-state.sh}" "$ID" 2>/dev/null) || return 1
  case "$line" in
    'state: working · source: run-step · '*|'state: done · '*|'state: failed · '*|'') return 1 ;;
  esac
}

fm_captain_wait_answer() {  # <record> <task> -> answer, only for the same occurrence
  local record=$1 task=$2 type identity prefix current key line verb found=0
  type=$(jq -r '.decision.type' "$record") || return 1
  identity=$(jq -r '.decision.identity' "$record") || return 1
  if [ "$type" = hold ]; then
    "$SCRIPT_DIR/fm-captain-hold.sh" answer-for "$task" "$identity"
    return
  fi
  [ "$type" = status ] || return 1
  prefix=$(jq -r '.status' "$record") || return 1
  current=$(cat "$STATE/$task.status") || return 1
  # Truncation/replacement is not an answer. Search only the appended suffix.
  case "$current" in
    "$prefix") return 1 ;;
    "$prefix"$'\n'*) current=${current#"$prefix"$'\n'} ;;
    *) return 2 ;;
  esac
  key=$(jq -r '.decision.key' "$record") || return 1
  while IFS= read -r line; do
    [ "$(_fm_decision_key "$line")" = "$key" ] || continue
    status_line_verb "$line" verb
    case "$verb" in
      resolved)
        _fm_decision_key_transition_allowed "$key" "$(status_line_note "$line")" || continue
        identity=$line; found=1 ;;
      needs-decision|blocked|paused|captain-held) return 2 ;;
    esac
  done <<< "$current"
  [ "$found" = 1 ] || return 1
  printf '%s\n' "$identity"
}

fm_captain_wait_closed_relaunch() {  # <task> <row>
  local task=$1 row=$2 record="$STATE/$1.captain-wait" answer
  case "$row" in done\ *) ;; *) return 1 ;; esac
  [ "${FM_CAPTAIN_WAIT_RELAUNCH:-}" = "$task" ] || return 1
  [ "$(jq -r '.phase' "$record" 2>/dev/null)" = launching ] || return 1
  [ "$(jq -r '.decision.type' "$record")" = hold ] || return 1
  answer=$(fm_captain_wait_answer "$record" "$task") || return 1
  [ "$answer" = "$(jq -r '.answer' "$record")" ]
}

# Called immediately before exit submission too: never interrupt a newly busy
# worker or exit after its decision was answered during composer inspection.
fm_captain_wait_exit_guard() {
  local record="$STATE/$ID.captain-wait" decision busy
  python3 "$SCRIPT_DIR/fm-board.py" guard "$STATE" "$ID" >/dev/null 2>&1 || return 1
  fm_captain_wait_matches "$record" "$META" "$ID" || return 1
  [ "$(fm_captain_wait_gen "$ID")" = "$(jq -r '.gen' "$record")" ] || return 1
  busy=$(fm_captain_wait_evidence "$ID") || return 1
  [ "$busy" = "$(jq -r '.busy' "$record")" ] || return 1
  fm_captain_wait_run_allows_parking || return 1
  decision=$(fm_captain_wait_decision "$ID") || return 1
  [ "$decision" = "$(jq -c '.decision' "$record")" ] || return 1
  [ -n "$(fm_captain_wait_limit "$decision" "$busy")" ]
}

fm_captain_wait_control() {
  local record="$STATE/$ID.captain-wait" phase gen busy decision json now since answer rc limit clock interrupt
  case "$KIND" in ship|scout) ;; *) return 0 ;; esac
  now=$(date +%s)
  phase=$(jq -r '.phase // empty' "$record" 2>/dev/null) || phase=
  case "$phase" in
    complete)
      fm_captain_wait_matches "$record" "$META" "$ID" && return 0
      ;;
    stopping|parked|launching|failed)
      if ! fm_captain_wait_matches "$record" "$META" "$ID"; then
        # A separately recovered successor must not inherit this journal.
        gen=$(fm_captain_wait_gen "$ID") || gen=
        if [ -n "$gen" ] && [ "$gen" != "$(jq -r '.gen' "$record")" ]; then
          rm -f "$record"
        fi
        return 0
      fi
      case "$phase" in launching|complete|failed) return 0 ;; esac
      if ! fm_captain_wait_stopped; then
        fm_captain_wait_phase "$record" failed
        return 1
      fi
      fm_captain_wait_park "$record" || return 1
      rc=0
      decision=$(fm_captain_wait_decision "$ID") || rc=$?
      if [ "$rc" = 2 ] || { [ "$rc" = 0 ] && [ "$decision" != "$(jq -c '.decision' "$record")" ]; }; then
        fm_captain_wait_phase "$record" failed
        return 1
      fi
      rc=0
      answer=$(fm_captain_wait_answer "$record" "$ID") || rc=$?
      [ "$rc" != 1 ] || return 0
      if [ "$rc" != 0 ]; then
        fm_captain_wait_phase "$record" failed
        return 1
      fi
      case "$VERB" in resume|relaunch) ;; *) return 0 ;; esac
      # Claim before invoking the existing transaction. Its own journal and
      # replacement generation resolve interruption; never launch twice blindly.
      json=$(jq --arg answer "$answer" '.answer=$answer | .phase="launching"' "$record") || return 1
      fm_captain_wait_save "$record" "$json" || return 1
      # shellcheck disable=SC2034 # Consumed by fm-control's do_relaunch.
      NOTE="Resume this task after its recorded wait. The recorded answer is:
$answer"
      # shellcheck disable=SC2034 # Consumed by fm-control's do_relaunch.
      NOTE_SET=1
      if [ -f "$CONFIG/$FM_WORKER_ACCOUNT_FAILOVER_FILE" ]; then
        fm_worker_account_decision_start "$CONFIG" || return 1
      fi
      fm_captain_wait_matches "$record" "$META" "$ID" || return 1
      fm_captain_wait_stopped || return 1
      rc=0
      FM_CAPTAIN_WAIT_RELAUNCH="$ID" do_resume || rc=$?
      case "$rc" in
        0)
          "$SCRIPT_DIR/fm-send.sh" "$ID" "$NOTE" || return 1
          ;;
        3)
          printf 'working [at=%s]: saved conversation unavailable; falling back to a fresh relaunch with the recorded board answer\n' "$(date +%s)" >> "$STATE/$ID.status"
          FM_CAPTAIN_WAIT_RELAUNCH="$ID" do_relaunch || return $?
          ;;
        *) return "$rc" ;;
      esac
      fm_captain_wait_phase "$record" complete
      return
      ;;
  esac
  [ "$VERB" = exit ] || return 0
  # A board author stays resident even between listener rounds. Discard the
  # old idle observation so finishing a board cannot trigger immediate parking.
  if ! python3 "$SCRIPT_DIR/fm-board.py" guard "$STATE" "$ID" >/dev/null 2>&1; then
    rm -f "$record"
    return 0
  fi
  gen=$(fm_captain_wait_gen "$ID") || return 0
  [ -n "$gen" ] || return 0
  if ! busy=$(fm_captain_wait_evidence "$ID") || ! decision=$(fm_captain_wait_decision "$ID"); then
    rm -f "$record"
    return 0
  fi
  if ! fm_captain_wait_matches "$record" "$META" "$ID" \
    || [ "$(jq -c '.decision' "$record")" != "$decision" ]; then
    json=$(jq -cn --arg meta "$(fm_captain_wait_meta "$META")" --arg gen "$gen" \
      --arg busy "$busy" --argjson decision "$decision" --argjson since "$now" \
      --arg status "$(cat "$STATE/$ID.status" 2>/dev/null || true)" \
      '{phase:"observing",meta:$meta,gen:$gen,busy:$busy,decision:$decision,since:$since,wait_since:$since,status:$status}') || return 1
    fm_captain_wait_save "$record" "$json" || return 1
  elif [ "$(jq -r '.busy' "$record")" != "$busy" ]; then
    # Turn activity restarts the idle clock, never the wait occurrence's clock.
    json=$(jq -c --arg busy "$busy" --argjson since "$now" \
      --arg status "$(cat "$STATE/$ID.status" 2>/dev/null || true)" \
      '.wait_since=(.wait_since // .since) | .busy=$busy | .since=$since | .status=$status' "$record") || return 1
    fm_captain_wait_save "$record" "$json" || return 1
  fi
  limit=$(fm_captain_wait_limit "$decision" "$busy")
  [ -n "$limit" ] || return 0
  clock=since
  [ "$limit" = 1800 ] || clock=wait_since
  since=$(jq -r --arg clock "$clock" '.[$clock] // .since' "$record") || return 1
  case "$since" in ''|*[!0-9]*) return 1 ;; esac
  [ "$((now - since))" -ge "$limit" ] || return 0
  case "$(agent_state)" in
    alive) ;;
    unverified)
      # No recovery-grade liveness can prove the exit: retain the worker and
      # leave one refusal for the caller to report.
      [ "${WORKER_LIMITS:-0}" = 1 ] || return 0
      [ "$(jq -r '.phase // empty' "$record")" = refused ] && return 0
      json=$(jq --argjson limit "$limit" \
        '.phase="refused" | .limit=$limit | .notice="wait reached its \($limit)s bound; this backend cannot prove an exit, so the worker is retained"' \
        "$record") || return 1
      fm_captain_wait_save "$record" "$json"
      return
      ;;
    *) return 0 ;;
  esac
  fm_captain_wait_exit_guard || return 0
  json=$(jq --argjson limit "$limit" '.phase="stopping" | .limit=$limit' "$record") || return 1
  fm_captain_wait_save "$record" "$json" || return 1
  # Unknown semantic state can hide an open turn: end it before the exit.
  interrupt=0
  [ "${busy%% *}" = idle ] || interrupt=1
  EXIT_INTERRUPT_UNKNOWN=$interrupt do_exit || return $?
  fm_captain_wait_park "$record"
}

# Report under the queue lock so a drain cannot consume a notice before its
# journal says it was delivered. A journal reports each kind of event once
# (parked, refused, reconcile, ceiling), so a parked wait whose resume later
# fails still says so. No status event is appended: that would replace the
# declaration being preserved for the answer fold.
fm_worker_limits_report() { # <journal> <event> <message>
  local record=$1 event=$2 message=$3 json rc=0
  [ "$(jq -r '.notice_event // empty' "$record")" != "$event" ] || return 0
  json=$(jq --arg event "$event" --arg message "$message" '.notice=$message | .notice_event=$event' "$record") || return 1
  fm_lock_acquire_wait "$FM_WAKE_QUEUE_LOCK" "$STATE" || return 1
  fm_wake_append_locked check "worker-limit-$ID" "check: worker limit $ID: $message" \
    && fm_captain_wait_save "$record" "$json" || rc=$?
  fm_lock_release "$FM_WAKE_QUEUE_LOCK"
  return "$rc"
}

fm_worker_limits_turn_identity() {
  local gen completed
  gen=$(fm_captain_wait_gen "$ID") || return 1
  [ -n "$gen" ] || return 1
  completed=$(fm_path_mtime "$STATE/$ID.turn-ended" 2>/dev/null) || completed=none
  printf '%s:%s' "$gen" "$completed"
}

fm_worker_limits_turn_guard() {
  local record="$STATE/$ID.turn-limit"
  fm_captain_wait_matches "$record" "$META" "$ID" || return 1
  [ "$(fm_worker_limits_turn_identity)" = "$(jq -r .identity "$record")" ] || return 1
  [ "$(fm_busy_classify_meta "$META" "$ID" "$STATE" | cut -d ' ' -f1)" != idle ]
}

# After the ceiling's own interrupt, the ended turn and a fresh turn-end
# notification are expected; only the claimed stop of this incarnation remains.
fm_worker_limits_turn_owned() {
  local record="$STATE/$ID.turn-limit"
  fm_captain_wait_matches "$record" "$META" "$ID" || return 1
  [ "$(jq -r .phase "$record")" = stopping ]
}

fm_worker_limits_control() {
  local record="$STATE/$ID.turn-limit" park="$STATE/$ID.captain-wait"
  local now limit identity phase json since busy output rc=0 decision
  case "$KIND" in ship|scout) ;; *) return 0 ;; esac
  # Captain parking and the longer wait bound share one journal and answer path.
  # It runs in this process, never a command substitution: fm-spawn accepts a
  # resume's relaunch only from the control lock's holder as its direct parent.
  # A step that dies is marked failed by fm-control's exit handler, and the next
  # check reports it.
  fm_captain_wait_control || rc=$?
  phase=$(jq -r '.phase // empty' "$park" 2>/dev/null) || phase=
  if [ "$rc" != 0 ]; then
    case "$phase" in
      stopping|launching) fm_captain_wait_phase "$park" failed || return 1; phase=failed ;;
    esac
  fi
  if fm_captain_wait_matches "$park" "$META" "$ID"; then
    case "$phase" in
      parked|stopping)
        fm_worker_limits_report "$park" parked "wait parked at its $(jq -r '.limit // 1800' "$park")s bound; task, local copy and listener records preserved; resumes when the recorded wait is resolved"
        return ;;
      refused)
        fm_worker_limits_report "$park" refused "$(jq -r .notice "$park")"
        return ;;
      failed|launching)
        fm_worker_limits_report "$park" reconcile "wait lifecycle requires reconciliation ($phase); reconcile $park before retrying"
        return ;;
    esac
  fi
  [ "$rc" = 0 ] || return "$rc"
  [ "$VERB" = exit ] || return 0
  # A completed/refused ceiling remains a single event until a replacement or
  # a completed turn changes its identity. A stopped worker cannot reset it.
  identity=$(fm_worker_limits_turn_identity) || return 0
  phase=$(jq -r '.phase // empty' "$record" 2>/dev/null) || phase=
  if fm_captain_wait_matches "$record" "$META" "$ID"; then
    case "$phase" in
      stopped|refused|stopping)
        fm_worker_limits_report "$record" ceiling "$(jq -r '.notice // "turn ceiling action interrupted; reconcile before retrying"' "$record")"
        # A new completion can re-arm a board exemption or a refused action.
        [ "$phase" != stopped ] && [ "$(jq -r .identity "$record")" != "$identity" ] || return 0
        ;;
    esac
  fi
  case "$(agent_state)" in alive|unverified) ;; *) return 0 ;; esac
  busy=$(fm_busy_classify_meta "$META" "$ID" "$STATE")
  if [ "${busy%% *}" = idle ]; then
    rm -f "$record"
    return 0
  fi
  now=$(date +%s)
  limit=${FM_WORKER_TURN_MAX_SECS:-86400}
  case "$limit" in ''|*[!0-9]*|0|0[0-9]*) limit=86400 ;; esac
  if ! fm_captain_wait_matches "$record" "$META" "$ID" \
    || [ "$(jq -r .identity "$record")" != "$identity" ]; then
    json=$(jq -cn --arg meta "$(fm_captain_wait_meta "$META")" --arg gen "$(fm_captain_wait_gen "$ID")" \
      --arg identity "$identity" --argjson since "$now" \
      '{phase:"observing",meta:$meta,gen:$gen,identity:$identity,since:$since}') || return 1
    fm_captain_wait_save "$record" "$json" || return 1
  fi
  since=$(jq -r .since "$record") || return 1
  case "$since" in ''|*[!0-9]*) return 1 ;; esac
  [ "$((now - since))" -ge "$limit" ] || return 0
  # A turn that ended since the observation above is not a ceiling hit.
  fm_worker_limits_turn_guard || return 0
  # Claim before touching the endpoint. A crash leaves a reconciliation notice,
  # never a second blind attempt. Board refusal is an observable ceiling hit.
  # The exit interrupts a busy or unknown turn first.
  fm_captain_wait_phase "$record" stopping || return 1
  rc=0
  output=$(CAPTAIN_WAIT=0 WORKER_TURN_STOP=1 EXIT_INTERRUPT_UNKNOWN=1 do_exit 2>&1) || rc=$?
  if [ "$rc" = 0 ]; then
    phase=stopped
    case "$output" in
      stopped) output="turn ceiling ${limit}s reached; worker exited; task, local copy and listener records preserved" ;;
      *) output="turn ceiling ${limit}s reached; worker already gone ($output); task, local copy and listener records preserved" ;;
    esac
    # A turn spent waiting retains its original answer binding even when the
    # turn ceiling, rather than the wait bound, caused the clean exit.
    if fm_captain_wait_matches "$park" "$META" "$ID" \
      && decision=$(fm_captain_wait_decision "$ID") \
      && [ "$decision" = "$(jq -c .decision "$park")" ]; then
      fm_captain_wait_park "$park" || return 1
      json=$(jq '.notice_event="parked"' "$park") || return 1
      fm_captain_wait_save "$park" "$json" || return 1
    fi
  else
    phase=refused
    output="turn ceiling ${limit}s reached; clean exit refused, worker retained: $output"
  fi
  json=$(jq --arg phase "$phase" --arg notice "$output" '.phase=$phase | .notice=$notice' "$record") || return 1
  fm_captain_wait_save "$record" "$json" || return 1
  fm_worker_limits_report "$record" ceiling "$output"
}
