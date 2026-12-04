#!/usr/bin/env bash
# Lavish adapter for the generic process-to-event runner.
#
# Usage:
#   fm-procevent-lavish.sh arm <artifact.html> [--for <task-id>] [--agent-reply-file <path>]
#   fm-procevent-lavish.sh classify <result-file>
#   fm-procevent-lavish.sh terminal <result-file>
#   fm-procevent-lavish.sh silent <result-file>
#   fm-procevent-lavish.sh answers <result-file>
#   fm-procevent-lavish.sh round-json <result-file>
#   fm-procevent-lavish.sh apply-round <result-file> <source-id> <task-id>
# apply-round runs under the source publication lock, before owner notification.
# Only boards carrying the builder's round policy participate; legacy/live
# unmarked boards are unchanged. fm_board_rounds.py owns counting and records.
#   fm-procevent-lavish.sh reconciles <result-file>
#   fm-procevent-lavish.sh read <result-file>
#   fm-procevent-lavish.sh attention <source-id>
#   fm-procevent-lavish.sh author-state <state-directory> <task-id>
#   fm-procevent-lavish.sh idle-since <state-directory> <task-id>
#   fm-procevent-lavish.sh finish <artifact.html> --for <task-id>
#   fm-procevent-lavish.sh finish-answered <artifact.html>
#   fm-procevent-lavish.sh source-id <artifact.html>
#   fm-procevent-lavish.sh retire <artifact.html>
#   fm-procevent-lavish.sh poll <artifact.html> [--agent-reply-file <path>]
#   fm-procevent-lavish.sh deliver-reply poll <artifact.html> --agent-reply-file <path>
#
# finish ends only the named author's session and
# leaves its final acknowledgement to the normal terminal-round path.
# finish-answered ends a supervisor-owned fleet board only after
# bin/fm-captain-hold.sh answered confirms every offered pick of its current
# version is complete; the same terminal-round path then retires its source.
#
# classify   Print the lifecycle state a handler should act on: feedback, ended,
#            waiting, disconnected, missing, or unknown.
# attention  Read local registration, captures, and worker liveness only. Called
#            under the source lock by reconcile on each watcher cycle (normally
#            5 seconds), so an eligible stopped owner can be reported on the next
#            cycle while supervision is running.
#            Emit owner-stopped for a dead/missing worker and unanswered after
#            172800 seconds from registration or the latest captured feedback.
#            Repeat the recap-or-close reminder every two days; a terminal result
#            suppresses both, even before acknowledgement, and a fleet board that
#            ended after its last completed pick never gets the reminder.
#            Reconcile deduplicates each reminder per board generation. Unknown
#            liveness never proves death; backends without recovery-grade agent
#            classification retain that limitation. No Lavish server is queried.
# read       Print a structured presentation of one already-captured result so a
#            handler consumes every queued item without grepping the raw file.
#            It is read-only over the capture: it does not arm, poll, or change
#            what Lavish delivered. The freeform message (tag=message) is its
#            own labeled field, printed first and distinct from per-element
#            annotations; it is labeled SESSION-ENDING MESSAGE, and counted as
#            session_ending_message_count, only when the session ended, and is
#            otherwise CAPTAIN MESSAGE and captain_message_count. Declared and
#            presented item counts,
#            plus a completeness verdict, follow before all annotations so a
#            partial read is obvious. Each annotation retains its element uid,
#            selector, tag, and text. A non-choice freeform comment (`prompt`)
#            is printed as its own field even when a selector is also present
#            and even when that comment matches the element text, so typed
#            words are never dropped. Choice Context data is not a comment.
#            Captain-supplied body lines are visibly prefixed so they cannot
#            forge structural labels. Empty message and annotation sections
#            are reported explicitly.
#            Both table-form and list-form captures are supported; nested
#            targets and attachments are skipped while the item's own scalar
#            fields are retained. The shared parser below owns the wire format.
#            Malformed content or a declared/presented count mismatch yields
#            complete: no; inspect that verdict, not just the command's exit
#            status. A declared nonempty block parsed as empty is incomplete.
# arm        Register and confirm the listener, then make the board's own state
#            line say it is ready through bin/fm-board-live.sh, which owns that
#            line and how an open page stays current.
# poll       The registered listener command `arm` publishes, not a command to
#            run in a conversational turn. It runs the published blocking poll
#            and prints its response verbatim, absorbing only the one exact
#            transient interruption described below. A staged reply still
#            present when it starts is posted before the long-poll: through
#            `lavish-axi reply` when supported, otherwise through the legacy
#            best-effort `poll --agent-reply` path. Feedback that leaves the
#            session open flips the board's state line to working.
# deliver-reply
#            Run by `fm-procevent.sh register-task` under the source lock, only
#            after the task is eligible to own the board, with the listener argv
#            it is about to publish. Exit 0 once Lavish accepts the staged reply,
#            3 when the installed Lavish is a confirmed older release without
#            synchronous reply so the listener keeps the legacy path, and any
#            other status when the reply failed or the version is unknown.
# terminal   Exit 0 when the captured result means this Lavish source will never
#            produce another result, so the runner may retire it; any other exit
#            keeps it armed. This is the generic adapter contract bin/fm-procevent.sh
#            calls, and the only place Lavish's notion of "ended" is decided.
# silent     Exit 0 when the captured result is a routine no-op the runner should
#            record and never announce; any other exit publishes the wake. This
#            is the generic no-op contract bin/fm-procevent.sh calls, and the
#            only place Lavish's notion of "nothing was said" is decided.
#            Task-owned terminal rounds bypass generic silence so their owner
#            receives the stop-and-conclude instruction.
#
# AN EMPTY BOARD CLOSE IS NOT NEWS, and that is what `silent` exists to say.
# Closing a review surface that carried nothing is the single most common Lavish
# result: the captain reads a board, says nothing, and closes it. Announcing that
# put a wake in front of the handler whose entire content was that nothing
# happened. `silent` therefore holds two narrow, positively-determined shapes -
# a session this adapter classifies `ended` that carries no queued content block
# at all, or `browser_disconnected`, which carries no answer while the session
# remains open - and every other result stays announced.
#
# Deliberately narrow, in both directions. A `Send & End` close carrying the
# captain's actual answer arrives as `status: feedback` with `session_ended`, so
# it classifies `feedback`, never `ended`, and is announced exactly as before; so
# is any `ended` result that still carries a `prompts` or `feedback` block, which
# the published poll is not expected to produce but which must never be dropped
# on that expectation. A `waiting` session, a `missing` one, an `unknown` or
# unreadable result, and any error all stay announced, because none of them
# positively proves nothing was said. Silence is only ever an absence this
# adapter can see in the result, never an absence it assumes.
#
# This adapter is deliberately thin. It owns only what is specific to Lavish:
# canonical source identity, the argv for the currently published poll command,
# and how to read a completed result. Ownership, durable capture, publication,
# and restart recovery all belong to bin/fm-procevent.sh.
#
# The published poll vocabulary includes feedback, ended, waiting, and
# browser_disconnected. A waiting result from this no-timeout poll means a
# second poller was present; it is not a normal idle round. browser_disconnected
# means the session remains open and is handled as a silent reconnect wait.
# Before each poll attempt, resolve the artifact's saved URL from Lavish's own
# session store (LAVISH_AXI_STATE_DIR/state.json, default ~/.lavish-axi/state.json)
# and use its port with Lavish's default local-server discovery.
# Clear LAVISH_AXI_HOST: it controls server binding, so copying a saved URL's
# host into it disables automatic Tailscale binding when Lavish restarts.
# Opening the board writes that URL; polling does not.
# This is a routing lookup before the blocking call, not presence polling or a
# second route record. Ambient/configured addresses must not retarget a reply.
# An unreadable or missing session stops before the staged reply is consumed.
#
# `answers` is this adapter's half of the generic keyed-answer contract in
# bin/fm-procevent.sh. It reports what the captain actually chose, as
# `<task-id>\t<answer>\t<label>` lines, and stops there. It maps nothing to a
# task, records no decision, and closes nothing: a captain answer is not special
# to Lavish, so every rule about what a keyed answer DOES belongs to the one
# intake in bin/fm-captain-hold.sh, which the runner feeds. A Lavish review is
# just an ephemeral discussion format that happens to carry answers.
#
# Only rows tagged `choice` are read. A freeform captain message is prose that may
# contain anything, and must never be able to forge a decision key.
# `answers` and `reconciles` use the same parser as `read` for either emission
# form. Malformed content or a declared/parsed count mismatch prints a diagnostic
# to stderr and exits 3, even if valid choices were already printed to stdout;
# callers must not treat that output as a complete extraction.
#
# `read` is the presentation command summarized above; keyed intake remains
# the separate `answers` contract described here.
#
# It wraps the published `lavish-axi poll` and `lavish-axi reply` interfaces,
# verified against 0.1.80. `poll` long-polls indefinitely; `reply` exits only
# after the server confirms acceptance. Older compatible versions retain the
# legacy poll-with-reply path, without the synchronous handoff guarantee.
#
# BOUNDED QUIET RETRY, owned here and nowhere else. A live listener can be cut
# short by the server with exactly this two-line response while the session's
# marks remain available:
#
#   error: Lavish Editor poll response was interrupted
#   code: SERVER_ERROR
#
# That is an internal retry, not news, so registering the raw poll made the
# generic runner capture it and wake the whole fleet. `poll` therefore re-runs
# the published poll up to POLL_RETRY_LIMIT times for that exact response, with
# attempt starts at least POLL_RETRY_DELAY_DEFAULT seconds apart. The match is exact and
# deliberately narrow: real feedback, ended and missing sessions, any other
# SERVER_ERROR, and the same interruption still standing after the bound is
# spent are all printed straight through and captured normally. The retry is a
# Lavish fact, so the generic runner in bin/fm-procevent.sh stays
# adapter-agnostic and learns nothing about it.
#
# LOSS LIMITATION, stated plainly. The published poll destructively clears
# feedback before returning it. A result lost after that clearing and before the
# runner reads the process output is unrecoverable, and no Firstmate wrapper can
# close that source-side handoff window. Never describe this path as
# at-least-once, no-loss, or lossless. The only durability this proves is the
# runner's own: output that reached the runner is stored before it is announced.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"

# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-procevent-lib.sh
. "$SCRIPT_DIR/fm-procevent-lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"

die() { printf 'error: %s\n' "$1" >&2; exit 1; }
usage() { sed -n '2,/^set -u$/p' "${BASH_SOURCE[0]}" | sed '$d; s/^# \{0,1\}//'; exit 2; }

apply_session_port() {  # <artifact>
  local port
  port=$(perl -MJSON::PP -MCwd=realpath -MEncode=decode,FB_CROAK -e '
    use strict;
    use warnings;
    my ($path, $artifact) = @ARGV;
    my $real = realpath($artifact) // die "cannot resolve board artifact\n";
    $real = decode("UTF-8", $real, FB_CROAK);
    open my $file, "<", $path or die "cannot read Lavish session store\n";
    -f $file or die "Lavish session store is not a regular file\n";
    local $/;
    my $state = eval { decode_json(<$file>) };
    !$@ or die "invalid Lavish session store\n";
    ref($state) eq "HASH" && ref($state->{sessions}) eq "HASH"
      or die "invalid Lavish session store\n";
    my @sessions = grep {
      ref($_) eq "HASH" && defined($_->{file}) && $_->{file} eq $real
    } values %{$state->{sessions}};
    @sessions == 1 or die "board must have one saved Lavish session\n";
    my $url = $sessions[0]->{url} // "";
    $url =~ m{\Ahttp://(\[[0-9a-fA-F:]+\]|[A-Za-z0-9._-]+):([0-9]+)/session/[0-9a-f]{16}(?:\?[^\s#]*)?\z}
      or die "invalid saved Lavish session URL\n";
    my ($host, $port) = ($1, $2);
    $host =~ s/^\[|\]$//g;
    $host ne "0.0.0.0" && $host ne "::" && $port >= 1 && $port <= 65535
      or die "invalid saved Lavish server address\n";
    print "$port\n";
  ' "${LAVISH_AXI_STATE_DIR:-$HOME/.lavish-axi}/state.json" "$1") \
    || die "cannot resolve the board server from its Lavish session: $1"
  unset LAVISH_AXI_HOST
  LAVISH_AXI_PORT=$port
  export LAVISH_AXI_PORT
}

lavish_reply_compatible() {
  local status=0
  "$FM_ROOT/bin/fm-bootstrap.sh" lavish-reply-compatible >/dev/null 2>&1 || status=$?
  case "$status" in
    0|1) return "$status" ;;
  esac
  die "cannot confirm a supported lavish-axi version, so the staged reply was not posted; retry once \`lavish-axi --version\` reports a supported release"
}

post_lavish_reply() {  # <artifact> <reply-file>
  local output
  if ! output=$(lavish-axi reply "$1" --agent-reply-file "$2" 2>&1); then
    [ -n "$output" ] || output="lavish-axi reply exited nonzero"
    die "Lavish did not accept the staged reply: $output"
  fi
}

# Canonical identity is physical, not the path string: Lavish itself keys a
# session on the realpath of the artifact, so two names for one file are one
# source and must never become two owners.
cmd_source_id() {
  local artifact=${1-} real
  [ -n "$artifact" ] || usage
  case "$artifact" in *$'\n'*) die "artifact paths cannot contain newlines" ;; esac
  real=$(perl -MCwd=realpath -e '$p = realpath($ARGV[0]); defined($p) or exit 1; print "$p\n"' "$artifact" 2>/dev/null) \
    || die "cannot resolve the artifact path: $artifact"
  [ -f "$real" ] || die "artifact does not exist: $artifact"
  if command -v shasum >/dev/null 2>&1; then
    printf 'lavish-%s\n' "$(printf '%s' "$real" | shasum -a 256 | awk '{print substr($1,1,16)}')"
  else
    printf 'lavish-%s\n' "$(printf '%s' "$real" | sha256sum | awk '{print substr($1,1,16)}')"
  fi
}

# The board's own state line belongs to bin/fm-board-live.sh. A failure there
# never fails the caller: by then the listener is live or the result is already
# on its way to the runner, and the line is a courtesy on top of both.
board_live() {  # <ready|working> <artifact>
  local out
  if out=$("$SCRIPT_DIR/fm-board-live.sh" "$1" "$2" 2>&1); then
    printf '%s\n' "$out"
  else
    printf 'note: the board state line was not updated: %s\n' "$out"
  fi
}

cmd_arm() {
  local artifact='' task='' reply_file='' id real owner listening
  local -a listener=()
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --for)
        [ "$#" -ge 2 ] || usage
        task=$2
        shift 2
        ;;
      --agent-reply-file)
        [ "$#" -ge 2 ] || usage
        reply_file=$2
        shift 2
        ;;
      --*) usage ;;
      *)
        [ -z "$artifact" ] || usage
        artifact=$1
        shift
        ;;
    esac
  done
  [ -n "$artifact" ] || usage
  [ -z "$reply_file" ] || [ -n "$task" ] || usage
  command -v lavish-axi >/dev/null 2>&1 || die "lavish-axi is not installed"
  poll_retry_delay >/dev/null
  id=$(cmd_source_id "$artifact") || exit 1
  real=$(perl -MCwd=realpath -e '$p = realpath($ARGV[0]); defined($p) or exit 1; print "$p\n"' "$artifact" 2>/dev/null) \
    || die "cannot resolve the artifact path: $artifact"
  listener=("$SCRIPT_DIR/fm-procevent-lavish.sh" poll "$real")
  [ -z "$reply_file" ] || listener+=(--agent-reply-file "$reply_file")
  if [ -n "$task" ]; then
    FM_HOME="$FM_HOME" "$SCRIPT_DIR/fm-procevent.sh" register-task lavish "$id" "$task" -- \
      "${listener[@]}" || exit $?
  else
    # This adapter's own listener command, which runs the plain blocking form
    # with no --timeout-ms so completion is a server event, and absorbs only
    # the exact transient interruption.
    FM_HOME="$FM_HOME" "$SCRIPT_DIR/fm-procevent.sh" register lavish "$id" \
      -- "${listener[@]}" || exit $?
  fi
  # A completed decision board uses the author's existing finish path. The
  # registration above acknowledges its last answer; this listener captures End.
  if [ -n "$task" ]; then
    local finished_rc=0
    fm_procevent_source_lock_acquire "$id" || return 1
    python3 "$SCRIPT_DIR/fm-board.py" refresh-round "${FM_STATE_OVERRIDE:-$FM_HOME/state}" "$id" "$real" "$task" || finished_rc=$?
    fm_procevent_source_lock_release "$id"
    [ "$finished_rc" -eq 0 ] || return "$finished_rc"
    python3 "$SCRIPT_DIR/fm-board.py" round-finished "${FM_STATE_OVERRIDE:-$FM_HOME/state}" "$id" "$real" || finished_rc=$?
    case "$finished_rc" in
      0) cmd_finish "$real" --for "$task" || return $? ;;
      3) ;;
      *) return "$finished_rc" ;;
    esac
  fi
  # Registration is not a running listener. Readiness is the process-event
  # owner's evidence for this generation; a miss retires a source that never
  # started so arm does not leave it registered.
  listening=0
  FM_HOME="$FM_HOME" "$SCRIPT_DIR/fm-procevent.sh" ensure-listening "$id" || listening=$?
  if [ "$listening" -eq 3 ]; then
    printf 'still-listening: %s\n' "$id"
    printf 'artifact: %s\n' "$real"
    [ -z "$task" ] || printf 'owner-task: %s\n' "$task"
    board_live ready "$real"
    printf 'note: an earlier listener is still live and serving this board; this registration takes effect only after the source is retired and armed again\n'
    exit 0
  fi
  if [ "$listening" -ne 0 ]; then
    owner=$(FM_HOME="$FM_HOME" "$SCRIPT_DIR/fm-procevent.sh" list 2>/dev/null \
      | awk -v id="$id" '$1 == id { print $3; exit }')
    case "$owner" in
      live|orphaned|task:*/listening|task:*/round-open) ;;
      *) FM_HOME="$FM_HOME" "$SCRIPT_DIR/fm-procevent.sh" retire "$id" >/dev/null 2>&1 || true ;;
    esac
    exit 1
  fi
  printf 'armed: %s\n' "$id"
  printf 'artifact: %s\n' "$real"
  [ -z "$task" ] || printf 'owner-task: %s\n' "$task"
  board_live ready "$real"
}

cmd_deliver_reply() {
  [ "$#" -eq 4 ] && [ "$1" = poll ] && [ "$3" = --agent-reply-file ] || usage
  lavish_reply_compatible || exit 3
  apply_session_port "$2"
  post_lavish_reply "$2" "$4"
}

cmd_retire() {
  local artifact=${1-} id
  [ -n "$artifact" ] || usage
  id=$(cmd_source_id "$artifact") || exit 1
  "$SCRIPT_DIR/fm-procevent.sh" retire "$id"
}

# The author explicitly finishes an accepted plan; the existing listener captures
# End and retains ownership until its terminal acknowledgement. Never infer plan
# acceptance from arbitrary freeform comments or from an empty feedback round.
cmd_finish() {
  [ "$#" -eq 3 ] && [ "$2" = --for ] || usage
  local id record owner
  id=$(cmd_source_id "$1") || return 1
  record="${FM_STATE_OVERRIDE:-$FM_HOME/state}/procevent/$id.source"
  owner=$(sed -n '/^argv:$/q; s/^owner_task=//p' "$record") || return 1
  [ -n "$owner" ] && [ "$owner" = "$3" ] || die 'only the registered author may finish this board'
  apply_session_port "$1"
  lavish-axi end "$1"
}

cmd_apply_round() {
  [ "$#" -eq 3 ] || usage
  local state artifact record
  state=${FM_STATE_OVERRIDE:-$FM_HOME/state}
  record="$state/procevent/$2.source"
  [ -f "$record" ] || return 0
  artifact=$(sed -n '/^argv:$/,$p' "$record" | sed -n '4p')
  [ -f "$artifact" ] || return 0
  python3 "$SCRIPT_DIR/fm-board.py" answer-round "$state" "$artifact" "$1" "$2" "$3"
}

cmd_finish_answered() {
  [ "$#" -eq 1 ] || usage
  local id record
  id=$(cmd_source_id "$1") || return 1
  record="${FM_STATE_OVERRIDE:-$FM_HOME/state}/procevent/$id.source"
  [ -f "$record" ] && [ ! -L "$record" ] || return 1
  [ -z "$(sed -n '/^argv:$/q; s/^owner_task=//p' "$record")" ] \
    || die 'task-owned boards use their author finish path'
  "$SCRIPT_DIR/fm-captain-hold.sh" answered "$id" || return 1
  apply_session_port "$1"
  lavish-axi end "$1"
}

# The same recovery-grade backend verdict is used by attention and the fleet
# projection. Unknown transports never turn into a false alive/dead assertion.
cmd_author_state() {
  local state=${1:?state required} task=${2:?task required} backend target
  fm_pr_task_id_valid "$task" || return 1
  # shellcheck source=bin/fm-backend.sh
  . "$SCRIPT_DIR/fm-backend.sh"
  if [ ! -e "$state/$task.meta" ]; then
    printf 'missing\n'
  elif fm_backend_validate_task_endpoint "$state/$task.meta" "$task" >/dev/null 2>&1 \
    && ! grep -q '^remote_host=.' "$state/$task.meta"; then
    backend=$(fm_backend_of_meta "$state/$task.meta")
    target=$(fm_backend_target_of_meta "$state/$task.meta")
    fm_backend_agent_state "$backend" "$target"
  else
    printf 'unknown\n'
  fi
}

# Epoch of the current generation's semantic idle transition. Busy authors are
# never pressure candidates; unknown age cannot be ordered and refuses eviction.
cmd_idle_since() {
  local state=${1:?state required} task=${2:?task required} verdict before after stamp
  # shellcheck source=bin/fm-backend.sh
  . "$SCRIPT_DIR/fm-backend.sh"
  # shellcheck source=bin/fm-busy-lib.sh
  . "$SCRIPT_DIR/fm-busy-lib.sh"
  verdict=$(fm_busy_classify_meta "$state/$task.meta" "$task" "$state")
  case "$verdict" in busy\ *) printf 'busy\n'; return 0 ;; idle\ *) ;; *) return 1 ;; esac
  before=$(fm_busy_record_read "$state" "$task") || return 1
  case "$before" in idle\ *) ;; *) return 1 ;; esac
  stamp=$(sed -n 's/.* ts=\([0-9]*\).*/\1/p' "$state/$task.busy-state")
  after=$(fm_busy_record_read "$state" "$task") || return 1
  [ "$before" = "$after" ] && [ -n "$stamp" ] || return 1
  printf '%s\n' "$stamp"
}

# The bounded quiet retry described in the header. The bound is a constant
# because it is a property of the transient response, not an operator choice;
# only the delay takes an override, so a test can exercise the real bound
# without waiting it out.
POLL_RETRY_LIMIT=12
POLL_RETRY_DELAY_DEFAULT=5
POLL_RETRY_DELAY_MIN=1
POLL_RETRY_DELAY_MAX=60

# Exit 0 only for the exact two-line interruption, and nothing else. The whole
# response must be those two lines with those exact bytes: whitespace variants,
# a longer response that merely opens with them, and any other SERVER_ERROR are
# genuine errors this adapter must never swallow.
poll_response_filter() {  # <response-file>
  perl -e '
    use strict;
    use warnings;
    my ($stage) = @ARGV;
    my $expected = "error: Lavish Editor poll response was interrupted\ncode: SERVER_ERROR\n";
    open my $staged, ">", $stage or exit 2;
    binmode STDIN;
    binmode STDOUT;
    binmode $staged;
    my ($candidate, $streaming) = ("", 0);
    sub write_all {
      my ($handle, $bytes) = @_;
      my $offset = 0;
      while ($offset < length $bytes) {
        my $written = syswrite $handle, $bytes, length($bytes) - $offset, $offset;
        exit 2 unless defined $written;
        $offset += $written;
      }
    }
    while (1) {
      my $count = sysread STDIN, my $chunk, 65536;
      exit 2 unless defined $count;
      last if $count == 0;
      if ($streaming) {
        write_all(*STDOUT, $chunk);
        next;
      }
      my $room = length($expected) + 1 - length($candidate);
      my $take = length($chunk) < $room ? length($chunk) : $room;
      my $prefix = substr($chunk, 0, $take);
      $candidate .= $prefix;
      write_all($staged, $prefix);
      my $matches_prefix = length($candidate) <= length($expected)
        && substr($expected, 0, length($candidate)) eq $candidate;
      if (!$matches_prefix) {
        write_all(*STDOUT, $candidate);
        write_all(*STDOUT, substr($chunk, $take));
        $streaming = 1;
      }
    }
    exit 10 if !$streaming && $candidate eq $expected;
    write_all(*STDOUT, $candidate) unless $streaming;
  ' "$1"
}

# Minimum seconds between retry attempt starts. FM_LAVISH_POLL_RETRY_DELAY is a
# bounded test override; a malformed or out-of-range value is refused rather than quietly
# rounded, because silently changing a retry cadence is how a bound stops
# meaning anything.
poll_retry_delay() {
  local delay=${FM_LAVISH_POLL_RETRY_DELAY-}
  if [ -z "$delay" ]; then
    printf '%s\n' "$POLL_RETRY_DELAY_DEFAULT"
    return 0
  fi
  case "$delay" in
    *[!0-9]*) die "FM_LAVISH_POLL_RETRY_DELAY must be whole seconds from $POLL_RETRY_DELAY_MIN to $POLL_RETRY_DELAY_MAX: $delay" ;;
  esac
  [ "$delay" -ge "$POLL_RETRY_DELAY_MIN" ] && [ "$delay" -le "$POLL_RETRY_DELAY_MAX" ] \
    || die "FM_LAVISH_POLL_RETRY_DELAY must be whole seconds from $POLL_RETRY_DELAY_MIN to $POLL_RETRY_DELAY_MAX: $delay"
  printf '%s\n' "$delay"
}

poll_iteration_started() {
  perl -MTime::HiRes=clock_gettime,CLOCK_MONOTONIC -e \
    'printf "%.6f\\n", clock_gettime(CLOCK_MONOTONIC)'
}

poll_iteration_floor_wait() {
  perl -MTime::HiRes=clock_gettime,sleep,CLOCK_MONOTONIC -e '
    my ($started, $floor) = @ARGV;
    my $remaining = $floor - (clock_gettime(CLOCK_MONOTONIC) - $started);
    sleep($remaining) if $remaining > 0;
  ' "$1" "$2"
}

cmd_poll() {
  local artifact=${1-} delay attempt=0 response cleanup_command rc filter_rc iteration_started
  local pipeline_status reply_file=''
  local reply_text='' reply_pending=0 delivered
  [ -n "$artifact" ] || usage
  if [ "$#" -eq 3 ] && [ "${2-}" = --agent-reply-file ]; then
    reply_file=$3
  elif [ "$#" -ne 1 ]; then
    usage
  fi
  command -v lavish-axi >/dev/null 2>&1 || die "lavish-axi is not installed"
  delay=$(poll_retry_delay) || exit 1
  response=$(mktemp "${TMPDIR:-/tmp}/fm-lavish-poll.XXXXXX") || die "cannot stage the poll response"
  delivered=$(mktemp "${TMPDIR:-/tmp}/fm-lavish-delivered.XXXXXX") || die "cannot stage the delivered response"
  printf -v cleanup_command 'rm -f -- %q %q' "$response" "$delivered"
  # shellcheck disable=SC2064 # $cleanup_command must expand now, while the staged path is still set.
  trap "$cleanup_command" EXIT
  # Retirement stops this listener by signalling its process group, and bash runs
  # no EXIT trap for an uncaught signal, so each one cleans up the staged
  # response and then re-raises itself with the default disposition, leaving the
  # process dying exactly as the runner expects.
  local signal
  for signal in INT TERM HUP; do
    # shellcheck disable=SC2064 # Same reason: expand now, while both are set.
    trap "$cleanup_command; trap - $signal; kill -$signal $$" "$signal"
  done
  while :; do
    iteration_started=$(poll_iteration_started) || die "cannot start the poll rate governor"
    [ -f "$artifact" ] && [ ! -L "$artifact" ] && [ -r "$artifact" ] \
      || die "artifact is no longer a readable file: $artifact"
    apply_session_port "$artifact"
    # Newer Lavish builds expose a one-shot reply command whose success is the
    # server's acceptance receipt. Consume the staged file only after that
    # confirmation; older compatible builds retain the published poll reply
    # behavior and its best-effort delivery boundary.
    if [ -f "$reply_file" ] && [ ! -L "$reply_file" ]; then
      if lavish_reply_compatible; then
        post_lavish_reply "$artifact" "$reply_file"
        rm -f -- "$reply_file" || die "cannot consume agent reply file: $reply_file"
      else
        reply_text=$(cat -- "$reply_file") \
          || die "cannot read agent reply file: $reply_file"
        rm -f -- "$reply_file" || die "cannot consume agent reply file: $reply_file"
        reply_pending=1
      fi
    fi
    if [ "$reply_pending" -eq 1 ]; then
      lavish-axi poll "$artifact" --agent-reply "$reply_text" | poll_response_filter "$response" | tee -- "$delivered"
    else
      lavish-axi poll "$artifact" | poll_response_filter "$response" | tee -- "$delivered"
    fi
    pipeline_status=("${PIPESTATUS[@]}")
    reply_pending=0
    rc=${pipeline_status[0]}
    filter_rc=${pipeline_status[1]}
    case "$filter_rc" in
      0) break ;;
      10)
        if [ "$attempt" -lt "$POLL_RETRY_LIMIT" ]; then
          attempt=$((attempt + 1))
          poll_iteration_floor_wait "$iteration_started" "$delay" \
            || die "cannot enforce the poll rate governor"
        else
          cat -- "$response"
          break
        fi
        ;;
      *) die "cannot classify the poll response" ;;
    esac
  done
  # Feedback that leaves the session open means a worker is about to change
  # the board, so its state line says so the moment the captain sends.
  if [ "$(cmd_classify "$delivered" 2>/dev/null)" = feedback ] \
    && ! (cmd_terminal "$delivered") >/dev/null 2>&1; then
    board_live working "$artifact" >/dev/null 2>&1 || true
  fi
  return "$rc"
}

# Read one field of the response's leading `session:` block. Those fields are
# INDENTED, so each is read as the first indented match inside that block rather
# than an anchored whole-line match; anchoring on "^status:" silently never
# matches and treats every ended review as feedback. Confining the read to the
# leading block is also what stops prompt payload text from forging a session
# field. <field> is a fixed field name supplied by this adapter, never by input.
session_field() {  # <result-file> <field>
  awk -v field="$2" '
    $0 == "session:" { in_s=1; next }
    in_s && $0 !~ /^[[:space:]]/ { exit }
    in_s && $0 ~ "^[[:space:]]+" field ":[[:space:]]*[A-Za-z_]+[[:space:]]*$" {
      sub("^[[:space:]]+" field ":[[:space:]]*", ""); sub(/[[:space:]]*$/, ""); print; exit }
  ' "$1"
}

cmd_attention() {
  local id=${1-} state reg record result task verdict stamp now artifact mode identity last_answer=0 age
  fm_procevent_source_id_valid "$id" || return 1
  state=${FM_STATE_OVERRIDE:-$FM_HOME/state}
  reg=$(fm_procevent_registry_dir "$state")
  record="$reg/$id.source"
  [ -f "$record" ] && [ ! -L "$record" ] || return 0
  [ "$(sed -n '/^argv:$/q; s/^adapter=//p' "$record")" = lavish ] || return 0
  mode=$(awk '/^argv:$/ { getline; getline; print; exit }' "$record")
  artifact=$(awk '/^argv:$/ { getline; getline; getline; print; exit }' "$record")
  [ "$mode" = poll ] && [ -n "$artifact" ] || return 0
  identity=$(fm_procevent_board_generation "$record") || return 0
  for result in "$(fm_procevent_inbox_dir "$state")/$id".*.result; do
    [ -f "$result" ] && [ ! -L "$result" ] || continue
    if [ -e "${result%.result}.registration" ] || [ -L "${result%.result}.registration" ]; then
      [ -f "${result%.result}.registration" ] && [ ! -L "${result%.result}.registration" ] || continue
      [ "$(cat "${result%.result}.registration")" = "$identity" ] || continue
    fi
    cmd_terminal "$result" && return 0
    if [ "$(cmd_classify "$result")" = feedback ]; then
      stamp=$(fm_path_mtime "$result") || return 1
      [ "$stamp" -le "$last_answer" ] || last_answer=$stamp
    fi
  done
  task=$(sed -n '/^argv:$/q; s/^owner_task=//p' "$record")
  if [ -n "$task" ] && fm_pr_task_id_valid "$task"; then
    # Reuse the same structural classifier as recovery; never infer death from
    # a quiet pane, a failed transport read, or an old status-log event.
    verdict=$(cmd_author_state "$state" "$task") || verdict=unknown
    case "$verdict" in
      dead|missing)
        printf 'owner-stopped\tLavish board %s (%s), task %s: its worker stopped; post a holding reply within 5 minutes. On an answer, use fm-control resume for this author; only exit 3 permits a fresh relaunch, which must be reported in its status.\n' "$artifact" "$id" "$task"
        ;;
    esac
  fi
  stamp=$(fm_procevent_registered_at "$record")
  [ "$last_answer" -le "$stamp" ] || stamp=$last_answer
  now=$(date +%s)
  age=$((now - stamp))
  if [ "$age" -ge 172800 ]; then
    # A completed fleet board awaits only its terminal capture.
    "$SCRIPT_DIR/fm-captain-hold.sh" answered "$id" --ended >/dev/null 2>&1 && return 0
    printf 'unanswered-%s-%s\tLavish board %s (%s), owner %s: unanswered for 2 days; provide a two-line recap or close.\n' "$stamp" "$((age / 172800))" "$artifact" "$id" "${task:-firstmate}"
  fi
}

# Classify a completed result into a lifecycle state for the handler.
cmd_classify() {
  local file=${1-} status error_code error_message
  [ -n "$file" ] || usage
  [ -f "$file" ] || die "result file does not exist: $file"
  status=$(session_field "$file" status)
  case "$status" in
    feedback)            printf 'feedback\n'; return 0 ;;
    ended)               printf 'ended\n'; return 0 ;;
    waiting)             printf 'waiting\n'; return 0 ;;
    browser_disconnected) printf 'disconnected\n'; return 0 ;;
  esac
  error_message=$(awk 'NR == 1 && /^error:[[:space:]]*/ { sub(/^error:[[:space:]]*/, ""); print }' "$file")
  error_code=$(awk '
    NR == 1 && /^error:[[:space:]]*/ { in_error=1; next }
    in_error && /^code:[[:space:]]*[A-Z_]+[[:space:]]*$/ {
      sub(/^code:[[:space:]]*/, ""); sub(/[[:space:]]*$/, ""); print; exit }
    in_error { exit }
  ' "$file")
  if [ "$error_code" = NOT_FOUND ] || [[ "$error_message" == "No active Lavish Editor session"* ]]; then
    printf 'missing\n'
  else
    printf 'unknown\n'
  fi
}

# Whether a captured result ends this source, for the generic runner's automatic
# retirement. Lavish's notion of "ended" lives here and nowhere else: an ended
# session produces nothing further, a missing session has nothing left to
# produce, and the published poll delivers the final feedback of a `Send & End`
# review marked with session_ended and returns only empty ended sessions after
# it. Anything else - including an unreadable result - keeps the source armed.
cmd_terminal() {
  local file=${1-}
  [ -n "$file" ] || usage
  [ -f "$file" ] || die "result file does not exist: $file"
  case "$(cmd_classify "$file")" in
    ended|missing) return 0 ;;
  esac
  case "$(session_field "$file" session_ended)" in
    true|True|TRUE) return 0 ;;
  esac
  return 1
}

# Print the shared result parser described in its own leading comment, for
# prepending to a command's perl program.
lavish_result_parser() {
  cat <<'PERL'
use strict; use warnings;
# The one reader of a captured result's queued-content block, shared by `read`,
# `answers`, and `reconciles` so the two emission forms are parsed in exactly one
# place. lavish-axi encodes its response as TOON and picks the form itself:
#
#   table form, when every item carries the same scalar fields:
#     prompts[N]{uid,prompt,selector,tag,text}:
#       "1","a comment",div#a,div,"Element text"
#   list form, when items differ, for example when some carry a nested
#   `target` object or an `attachments` table:
#     prompts[N]:
#       - uid: "1"
#         prompt: "a comment"
#         target:
#           type: table-cell
#
# Only a column-zero header opens a block, and the block is the indented lines
# that follow it. Every captain-supplied value is a single encoded line, so an
# item or field boundary is only ever an indentation the encoder wrote: in list
# form an item starts at the first item's hyphen indent, its own fields sit one
# indent deeper, and anything deeper still is skipped only beneath a field that
# opened a nested object or array. Only an item's own scalar fields are
# returned. A line or item the parser cannot fully account for is counted as
# malformed rather than dropped, and a column-zero line that names the block
# but is not a recognized header makes the whole result malformed, so a form
# this reader does not know can never look like a complete, empty result.
#
# lavish_result(<path>, <block-name-regex>) returns
# (form, declared, [item hashes], malformed), with form one of none, table,
# list, or unrecognized.
sub lavish_unescape {
  my ($v) = @_;
  $v =~ s/\\(.)/$1 eq "n" ? "\n" : $1 eq "t" ? "\t" : $1 eq "r" ? "\r" : $1/ge;
  return $v;
}
sub lavish_table_rows {
  my ($fields, $rows) = @_;
  my (@items, $malformed);
  $malformed = 0;
  for my $row (@$rows) {
    $row =~ s/^\s+//;
    my @vals;
    while (length $row) {
      if ($row =~ s/^"((?:[^"\\]|\\.)*)"//) {
        push @vals, $1;
      } else {
        $row =~ s/^([^,]*)//;
        push @vals, $1;
      }
      last unless $row =~ s/^,//;
    }
    # An unquoted prompt or text value may carry commas; rejoin the surplus
    # into that one field rather than shifting every later column.
    if (@vals > @$fields) {
      my ($preserve) = grep { $fields->[$_] eq "prompt" } 0 .. $#$fields;
      ($preserve) = grep { $fields->[$_] eq "text" } 0 .. $#$fields unless defined $preserve;
      if (defined $preserve) {
        my $count = @vals - @$fields + 1;
        my @parts = splice @vals, $preserve, $count;
        splice @vals, $preserve, 0, join(",", @parts);
      }
    }
    if (@vals != @$fields) {
      $malformed++;
      next;
    }
    my %f;
    $f{$fields->[$_]} = lavish_unescape($vals[$_]) for 0 .. $#$fields;
    push @items, \%f;
  }
  return (\@items, $malformed);
}
sub lavish_list_items {
  my ($lines) = @_;
  my (@items, $unit, $cur, $bad, $nested, %keys);
  my ($malformed, $stray) = (0, 0);
  my $finish = sub {
    return unless $cur;
    if ($bad || !%$cur) { $malformed++ } else { push @items, $cur }
    ($cur, $bad, $nested) = (undef, 0, 0);
  };
  my $field = sub {
    my ($s) = @_;
    my $key;
    if ($s =~ s/^"((?:[^"\\]|\\.)*)"//) {
      $key = lavish_unescape($1);
    } elsif ($s =~ s/^([A-Za-z_][A-Za-z0-9_.]*)//) {
      $key = $1;
    } else {
      $bad = 1;
      return;
    }
    $bad = 1 if $keys{$key}++;
    $nested = 0;
    if ($s =~ /^(?::|\[\d+\](?:\{[^}]*\})?:)\s*$/) {
      $nested = 1;
    } elsif ($s =~ /^\[\d+\]: /) {
      # An inline primitive array is not an item field this adapter reads.
    } elsif ($s =~ /^: (.*)$/) {
      my $v = $1;
      if ($v =~ /^"/) {
        if ($v =~ /^"((?:[^"\\]|\\.)*)"\s*$/) {
          $cur->{$key} = lavish_unescape($1);
        } else {
          $bad = 1;
        }
      } else {
        $v =~ s/\s+$//;
        $cur->{$key} = $v;
      }
    } else {
      $bad = 1;
    }
  };
  for my $line (@$lines) {
    $line =~ /^( *)(.*)$/s;
    my ($ind, $rest) = (length $1, $2);
    $unit = $ind if !defined($unit) && $ind > 0 && $rest =~ /^-(?: |$)/;
    if (defined($unit) && $ind == $unit && $rest =~ /^-(?: (.*))?$/s) {
      my $first = $1;
      $finish->();
      ($cur, $bad, $nested) = ({}, 0, 0);
      %keys = ();
      if (defined $first) { $field->($first) } else { $bad = 1 }
    } elsif ($cur && $ind == 2 * $unit) {
      $field->($rest);
    } elsif ($cur && $nested && $ind > 2 * $unit) {
      next;
    } elsif ($cur) {
      $bad = 1;
    } else {
      $stray = 1;
    }
  }
  $finish->();
  return (\@items, $malformed + $stray);
}
sub lavish_result {
  my ($path, $names) = @_;
  open my $fh, "<", $path or return;
  my ($form, $want, @fields, @body) = ("none", 0);
  while (my $line = <$fh>) {
    chomp $line;
    if ($form eq "none") {
      next unless $line =~ /^(?:$names)/;
      if ($line =~ /^(?:$names)\[(\d+)\]\{([^}]*)\}:\s*$/) {
        ($form, $want, @fields) = ("table", $1, split /,/, $2);
      } elsif ($line =~ /^(?:$names)\[(\d+)\]:\s*$/) {
        ($form, $want) = ("list", $1);
      } else {
        $form = "unrecognized";
        $want = $1 if $line =~ /^(?:$names)\[(\d+)\]/;
        last;
      }
      next;
    }
    last unless $line =~ /^\s/;
    last if $form eq "table" && @body >= $want;
    push @body, $line;
  }
  close $fh;
  return ($form, $want, [], 1) if $form eq "unrecognized";
  return ($form, $want, [], 0) if $form eq "none";
  my ($items, $malformed) = $form eq "table"
    ? lavish_table_rows(\@fields, \@body)
    : lavish_list_items(\@body);
  return ($form, $want, $items, $malformed);
}
PERL
}

# Whether a completed result carries any queued content block at all. The
# published response frames content as a top-level `prompts[N]{...}:` or
# `feedback[N]{...}:` table header, or a `prompts[N]:` list header, whose items
# are INDENTED, so this anchors on column zero: an indented payload line is captain-supplied text and must never be able
# to forge - or, here, to hide behind - a content header. Any recognized block
# is content regardless of its declared count, while a malformed top-level
# prompts or feedback header makes the result indeterminate.
#
# 0 = content present, 1 = provably no content, anything else = the check did
# not complete. The caller must distinguish those three, because "the check
# failed" is never proof that nothing was said.
result_has_queued_content() {  # <result-file>
  awk '
    /^(prompts|feedback)\[[0-9]+\](\{[^}]*\})?:[[:space:]]*$/ {
      verdict = "present"
      exit
    }
    /^(prompts|feedback)/ {
      verdict = "indeterminate"
      exit
    }
    END {
      if (verdict == "present") exit 0
      if (verdict == "indeterminate") exit 2
      exit 1
    }
  ' "$1"
}

# Whether a captured result is a routine no-op the runner should record without
# announcing, for the generic runner's silence seam. Lavish's notion of "nothing
# was said" lives here and nowhere else: an ended session carrying no queued
# content block is a board the captain closed without saying anything, and the
# handler learns nothing from being told. Anything else - a real answer, a
# missing or waiting session, an unreadable result - is announced.
cmd_silent() {
  local file=${1-} content_rc
  [ -n "$file" ] || usage
  [ -f "$file" ] && [ ! -L "$file" ] || die "result file does not exist: $file"
  [ "$(cmd_classify "$file")" = disconnected ] && return 0
  [ "$(cmd_classify "$file")" = ended ] || return 1
  result_has_queued_content "$file"
  content_rc=$?
  # Only a completed check that proved the result carries nothing declares
  # silence; a check that could not complete announces, like every other
  # uncertainty here.
  [ "$content_rc" -eq 1 ]
}

# Print `key<TAB>answer<TAB>label[<TAB>mode]` for each non-reconcile structured choice the
# captain submitted in a captured result; the optional mode column relays the
# card's declared close mode (`done` or `release`) to the keyed-answer intake.
# Items come from the shared result parser above, in either emission form, and
# only items whose `tag` field is `choice` are read.
# The header owns the partial-output and failure contract.
# A freeform `message` row is captain prose and is deliberately never a
# source of decision keys. A row that does not carry both a slug-shaped `question`
# and the versioned `selection` and `note` fields inside its `Context data:` block
# is skipped. A time-limited rollout branch accepts the old question/answer
# shape only for ordinary answers and rejects its bare or annotated reconcile
# values because old rows do not separate the selected option from its note.
# The question cap is 128 so any task id fits, including the long legacy
# `<origin>-decision-<key>` identities pre-collapse decks still carry; the
# security property is the slug SHAPE, which is unchanged.
cmd_choice_rows() {
  local selection=$1 file=${2-}
  [ -n "$file" ] || usage
  [ -f "$file" ] && [ ! -L "$file" ] || die "result file does not exist: $file"
  perl -MJSON::PP -e "$(lavish_result_parser)"'
    use strict; use warnings;
    my ($selection, $path) = @ARGV;
    my ($form, $want, $items, $malformed) = lavish_result($path, "prompts");
    defined $form or exit 1;
    my %seen;
    my %submissions;
    my @choices;
    for my $item (@$items) {
      my %f = %$item;
      next unless defined $f{tag} && $f{tag} eq "choice";
      my $prompt = $f{prompt};
      next unless defined $prompt && $prompt =~ /Context data:\s*(\{.*\})/s;
      my $ctx = $1;
      my $data = eval { decode_json($ctx) };
      next unless ref($data) eq "HASH";
      my ($key, $selected, $note, $answer, $legacy);
      if (defined($data->{schema}) && !ref($data->{schema})
          && $data->{schema} eq "fm-bearings-answer.v1") {
        $key = $data->{question};
        $selected = $data->{selection};
        $note = $data->{note};
        next if !defined($key) || ref($key) || !defined($selected) || ref($selected)
          || !defined($note) || ref($note);
        next unless $selected eq "" || $selected =~ /\A[A-Za-z0-9._-]{1,128}\z/;
        next unless length($note) <= 512;
        next unless length($selected) || length($note);
        $answer = length($selected) ? $selected : $note;
        $legacy = 0;
      # Time-limited compatibility for captures from pre-change boards; remove
      # once no board carrying the old question/answer context can remain armed.
      } elsif (!exists($data->{schema}) && !exists($data->{selection})
          && !exists($data->{note})) {
        $key = $data->{question};
        $answer = $data->{answer};
        next if !defined($key) || ref($key) || !defined($answer) || ref($answer);
        next unless length($answer) && length($answer) <= 512;
        next if $answer eq "reconcile" || index($answer, "reconcile - ") == 0;
        $selected = "";
        $note = "";
        $legacy = 1;
      } else {
        next;
      }
      next unless $key =~ /\A[A-Za-z0-9._-]{1,128}\z/;
      if (defined($data->{submission}) && !ref($data->{submission}) && $data->{submission} =~ /\A[A-Za-z0-9._-]{1,128}\z/) {
        $submissions{$data->{submission}} = 1;
      }
      my $mode = "";
      if (exists $data->{close}) {
        next if !defined($data->{close}) || ref($data->{close})
          || ($data->{close} ne "done" && $data->{close} ne "release");
        $mode = $data->{close};
      }
      my $label = defined $f{text} ? $f{text} : "";
      s/[\x00-\x1f\x7f]/ /g for ($answer, $note, $label);
      $label = substr($label, 0, 512);
      if (defined $seen{$key}) { $choices[$seen{$key}] = undef }
      $seen{$key} = scalar @choices;
      push @choices, {
        key => $key, selection => $selected, note => $note, legacy => $legacy,
        answer => $answer, label => $label, mode => $mode,
        generation => (defined($data->{generation}) && !ref($data->{generation}) ? $data->{generation} : "")
      };
    }
    if ($selection eq "round-json") {
      exit 3 if $malformed || @$items != $want;
      print encode_json({count => $want, choices => [grep { defined } @choices], submissions => [sort keys %submissions]}), "\n";
      exit 0;
    }
    for my $choice (grep { defined } @choices) {
      if ($selection eq "reconciles") {
        next if $choice->{legacy};
        if ($choice->{selection} eq "reconcile") {
          print length($choice->{note})
            ? "$choice->{key}\t$choice->{note}\n"
            : "$choice->{key}\n";
        }
        next;
      }
      next if $choice->{selection} eq "reconcile";
      print length $choice->{mode}
        ? "$choice->{key}\t$choice->{answer}\t$choice->{label}\t$choice->{mode}\n"
        : "$choice->{key}\t$choice->{answer}\t$choice->{label}\n";
    }
    if ($malformed || @$items != $want) {
      print STDERR "error: the result is not fully accounted for: declared $want, parsed ",
        scalar(@$items), ", malformed $malformed\n";
      exit 3;
    }
  ' "$selection" "$file"
}

cmd_answers() { cmd_choice_rows answers "$@"; }
cmd_reconciles() { cmd_choice_rows reconciles "$@"; }

# Present one already-captured result for a handler. Body lines are prefixed
# so a captain-supplied string cannot forge a section label. A freeform message
# is printed before the count line and before any annotation, because that is
# the field a truncated grep of the raw capture historically dropped.
# A non-choice annotation that carries a freeform `prompt` prints that comment
# as its own field; a selector must not hide the typed words, even when the
# comment matches the captured element text. Choice rows keep Context data
# out of that field. A pure annotation has no prompt.
cmd_read() {
  local file=${1-} lifecycle session_ended
  [ -n "$file" ] || usage
  [ -f "$file" ] && [ ! -L "$file" ] || die "result file does not exist: $file"
  lifecycle=$(cmd_classify "$file")
  session_ended=$(session_field "$file" session_ended)
  perl -e "$(lavish_result_parser)"'
    use strict; use warnings;
    my ($path, $lifecycle, $session_ended) = @ARGV;
    my ($form, $want, $items, $malformed) = lavish_result($path, "prompts|feedback");
    defined $form or exit 1;
    my @parsed = @$items;
    my $presented = scalar @parsed;
    my $complete = ($presented == $want && !$malformed) ? "yes" : "no";
    my @messages;
    my @annotations;
    for my $f (@parsed) {
      my $tag = defined $f->{tag} ? $f->{tag} : "";
      if ($tag eq "message") {
        push @messages, $f;
      } else {
        push @annotations, $f;
      }
    }
    sub emit_body {
      my ($text) = @_;
      $text = "" unless defined $text;
      $text =~ s/\r\n/\n/g;
      $text =~ s/\r/\n/g;
      my @lines = split /\n/, $text, -1;
      pop @lines if @lines && $lines[-1] eq "";
      return if !@lines || (@lines == 1 && $lines[0] eq "");
      print "| $_\n" for @lines;
    }
    my $ended = $session_ended =~ /^(?:true|True|TRUE)$/;
    if (@messages) {
      my $message_label = $ended ? "SESSION-ENDING MESSAGE" : "CAPTAIN MESSAGE";
      print "$message_label\n";
      for my $i (0 .. $#messages) {
        print "$message_label PART ", ($i + 1), " of ", scalar(@messages), "\n" if @messages > 1;
        my $body = defined $messages[$i]{prompt} && length $messages[$i]{prompt}
          ? $messages[$i]{prompt}
          : (defined $messages[$i]{text} ? $messages[$i]{text} : "");
        emit_body($body);
      }
      print "END $message_label\n";
    } else {
      print "SESSION-ENDING MESSAGE: (none)\n";
    }
    print "\n";
    print "declared_items: $want\n";
    print "presented_items: $presented\n";
    print "malformed_items: $malformed\n";
    print "complete: $complete\n";
    print "lifecycle: $lifecycle\n";
    print "session_ended: ", (length $session_ended ? $session_ended : "(unset)"), "\n";
    print "annotation_count: ", scalar(@annotations), "\n";
    my $message_count_key = $ended ? "session_ending_message_count" : "captain_message_count";
    print "$message_count_key: ", scalar(@messages), "\n";
    print "\n";
    if (@annotations) {
      print "ANNOTATIONS\n";
      my $n = 0;
      for my $f (@annotations) {
        $n++;
        my $uid = defined $f->{uid} ? $f->{uid} : "";
        my $selector = defined $f->{selector} ? $f->{selector} : "";
        my $tag = defined $f->{tag} ? $f->{tag} : "";
        print "ANNOTATION $n of ", scalar(@annotations), "\n";
        print "element_uid: $uid\n";
        print "element_selector: $selector\n";
        print "tag: $tag\n";
        print "text:\n";
        my $elem = defined $f->{text} ? $f->{text} : "";
        my $comment = defined $f->{prompt} ? $f->{prompt} : "";
        my $body = length $elem ? $elem : $comment;
        emit_body($body);
        if ($tag ne "choice" && length $comment) {
          print "prompt:\n";
          emit_body($comment);
        }
      }
      print "END ANNOTATIONS\n";
    } else {
      print "ANNOTATIONS: (none)\n";
    }
    print "END LAVISH RESULT ($presented of $want)\n";
  ' "$file" "$lifecycle" "$session_ended"
}

case "${1-}" in
  arm)       shift; cmd_arm "$@" ;;
  attention) shift; cmd_attention "$@" ;;
  author-state) shift; cmd_author_state "$@" ;;
  idle-since) shift; cmd_idle_since "$@" ;;
  finish)    shift; cmd_finish "$@" ;;
  finish-answered) shift; cmd_finish_answered "$@" ;;
  retire)    shift; cmd_retire "$@" ;;
  poll)      shift; cmd_poll "$@" ;;
  deliver-reply) shift; cmd_deliver_reply "$@" ;;
  source-id) shift; cmd_source_id "$@" ;;
  classify)  shift; cmd_classify "$@" ;;
  terminal)  shift; cmd_terminal "$@" ;;
  silent)    shift; cmd_silent "$@" ;;
  answers)   shift; cmd_answers "$@" ;;
  round-json) shift; cmd_choice_rows round-json "$@" ;;
  apply-round) shift; cmd_apply_round "$@" ;;
  reconciles) shift; cmd_reconciles "$@" ;;
  read)      shift; cmd_read "$@" ;;
  ''|-h|--help|help) usage ;;
  *) die "unknown command: $1" ;;
esac
