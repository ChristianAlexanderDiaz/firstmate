#!/usr/bin/env bash
# Shared session-lock harness identity.
#
# ONE owner of the "which verified-harness process holds this home's session
# lock, and does the current process run inside that same session?" decision.
# bin/fm-lock.sh uses it to acquire and inspect state/.lock and its
# state/.lock-session sidecar; bin/fm-claude-stop-autoarm.sh uses it to prove a
# Stop hook fires inside the lock-owning primary session before it may arm or
# rewake. Two signals decide ownership, either one sufficient: the recorded pid
# is a member of this process's contiguous harness ancestry, or the trusted
# Claude or Codex app session id below matches the id recorded beside a live
# lock. Neither signal ever fails open: no id, no sidecar, an untrusted id, or a
# different recorded id leaves the ancestry verdict exactly as it was.
# This file is sourced by scripts and has no side effects on source.

# Cursor process identity is NOT expressible as a command-name pattern and is
# deliberately not added to the tables below: Cursor's installed names are
# cursor-agent and the far-too-generic legacy alias `agent`, and it runs as a
# bundled node script. bin/fm-cursor-lib.sh is the fleet's single owner of that
# decision, so this file delegates to it rather than widening the name match.
_FM_SESSION_LOCK_LIB_DIR=${BASH_SOURCE[0]%/*}
[ "$_FM_SESSION_LOCK_LIB_DIR" != "${BASH_SOURCE[0]}" ] || _FM_SESSION_LOCK_LIB_DIR=.
# shellcheck source=bin/fm-cursor-lib.sh
. "${_FM_SESSION_LOCK_LIB_DIR:-/}/fm-cursor-lib.sh"
# The Codex app-server thread query (fm_session_lock_codex_session_live).
FM_CODEX_THREADS_HELPER="${_FM_SESSION_LOCK_LIB_DIR:-/}/fm-codex-threads.py"
unset _FM_SESSION_LOCK_LIB_DIR

# Known harness command names; extend when a new adapter is verified. omp is
# anchored exactly like pi: its process name is the bare word `omp` (verified,
# omp 18.1.11), and a substring match would claim ompd or comp.
FM_HARNESS_RE='claude|codex|opencode|grok|kimi|^pi$|^pi-signed$|^omp$'

# The same harnesses as exact executable names. Keep in sync with
# FM_HARNESS_RE. Used only for the stricter path evidence below, where the
# loose regex would also match ordinary firstmate paths such as
# bin/fm-claude-stop-autoarm.sh.
FM_HARNESS_NAMES=(claude codex opencode grok kimi pi-signed pi omp)

# Print the exact harness name carried by executable path $1 - its own basename
# or any directory component - or return 1.
#
# This exists because Claude Code's native installer names the per-session
# executable by its version (~/.local/share/claude/versions/2.1.220), so the
# basename identifies nothing while the install path still says claude. Matching
# whole path components only is what keeps that widening safe: an ordinary path
# such as bin/fm-claude-stop-autoarm.sh or ~/.claude/hooks/notify.sh has no
# "claude" component and is correctly not a harness process.
fm_harness_path_name() {  # <path>
  local path=$1 name
  [ -n "$path" ] || return 1
  for name in "${FM_HARNESS_NAMES[@]}"; do
    case "/$path/" in
      */"$name"/*) printf '%s' "$name"; return 0 ;;
    esac
  done
  return 1
}

# True when the process described by command name $1 and full argument string $2
# is a verified harness. Sets FM_HARNESS_IS_CLAUDE for the ancestry walk.
#
# Evidence, in order:
#   1. the basename of the reported command name, against FM_HARNESS_RE.
#   2. an exact harness component in that command path or in argv[0]. Both are
#      needed because the two platforms report different things: macOS reports
#      argv[0] in `ps -o comm=`, while procps on Linux reports the kernel exec
#      name and ignores argv[0] entirely, so a version-named Claude Code binary
#      is identified by its install path on macOS and by argv[0] on Linux.
#   3. a bare interpreter (node, python) running a harness script path.
#   4. Cursor's own structural identity, owned by bin/fm-cursor-lib.sh.
FM_HARNESS_IS_CLAUDE=0
fm_harness_process_matches() {  # <comm> <args>
  local comm=$1 args=$2 base argv0 name
  FM_HARNESS_IS_CLAUDE=0
  base=$(basename -- "$comm")
  if printf '%s' "$base" | grep -qE "$FM_HARNESS_RE"; then
    case "$base" in *claude*) FM_HARNESS_IS_CLAUDE=1 ;; esac
    return 0
  fi
  argv0=${args%% *}
  if name=$(fm_harness_path_name "$comm") || name=$(fm_harness_path_name "$argv0"); then
    case "$name" in claude) FM_HARNESS_IS_CLAUDE=1 ;; esac
    return 0
  fi
  # Bare interpreter (e.g. node): match the harness name in its script path.
  case "$comm" in
    *node*|*python*)
      if printf '%s' "$args" | grep -qE "$FM_HARNESS_RE"; then
        case "$args" in *claude*) FM_HARNESS_IS_CLAUDE=1 ;; esac
        return 0
      fi
      ;;
  esac
  # Cursor: its own owner decides, from Cursor's name or versioned install tree
  # in the command path or argv[0]. Without this a Cursor primary can never
  # locate its own harness in the ancestry, so every session start refuses the
  # fleet lock as read-only and the park can never arm.
  fm_cursor_process_matches "$comm" "$args" "$argv0" && return 0
  return 1
}

# True when command name $1 and argument string $2 describe a Codex app-server:
# the Codex executable (or npm's node shim running codex.js) whose subcommand,
# the first word after its global options, is app-server. The word must be in
# command position, so a prompt or path that merely mentions app-server is not
# a server. Linux procps can report a truncated kernel name, so argv[0] is
# consulted too.
fm_codex_server_process() {  # <comm> <args>
  local base argv0 rest word
  base=${1##*/}
  argv0=${2%% *}
  rest=${2#"$argv0"}
  case "$base:${argv0##*/}" in
    codex:*|*:codex) ;;
    node:*|nodejs:*)
      read -r word rest <<< "$rest"
      case "${word##*/}" in codex|codex.js) ;; *) return 1 ;; esac
      ;;
    *) return 1 ;;
  esac
  while [ -n "$rest" ]; do
    read -r word rest <<< "$rest"
    case "$word" in
      -c|--config|--enable|--disable|-m|--model|-p|--profile|-C|--cd|-s|--sandbox|-a|--ask-for-approval|--add-dir|-i|--image)
        read -r word rest <<< "$rest"
        ;;
      -*) ;;
      app-server) return 0 ;;
      *) return 1 ;;
    esac
  done
  return 1
}

# Print the pid of the Codex app-server this process runs under, or return 1.
# The climb passes ordinary processes only: the first harness-shaped ancestor
# must be the server itself, so a shell inside a Claude, TUI, or other session
# that was merely started from a Codex app shell is not a Codex app session.
fm_codex_server_ancestor_pid() {
  local pid=$$ comm args
  for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16; do
    comm=$(ps -o comm= -p "$pid" 2>/dev/null) || return 1
    args=$(ps -o args= -p "$pid" 2>/dev/null)
    if fm_codex_server_process "$comm" "$args"; then
      printf '%s\n' "$pid"
      return 0
    fi
    fm_harness_process_matches "$comm" "$args" && return 1
    pid=$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d ' ')
    case "$pid" in '' | *[!0-9]*) return 1 ;; esac
    [ "$pid" -ge 1 ] || return 1
  done
  return 1
}

# Walk the current process ancestry (up to 16 hops) and print this session's
# contiguous verified-harness ancestry, innermost pid first.
#
# The walk climbs freely until the first harness match, because the caller is
# normally an ordinary shell several levels below its session. After that first
# match it stops at the first non-harness ancestor, so it can never cross a gap
# into an unrelated harness further up the real process tree - for example the
# live session that launched a test as its own subprocess.
#
# For every harness except Claude the innermost match is the session, which is
# where e.g. Pi's shared signed-wrapper ancestry actually holds the lock: a
# "pi-signed" launcher can be the direct parent of the inner "pi" engine pid that
# owns the lock, and the wrapper pid above it is not that owner. Claude Code
# instead runs hooks several levels below the session inside its own nested
# worker chain (hook shell -> claude bg-spare -> claude bg-pty-host -> claude ->
# claude), with no non-harness process between them. Which pid in that run is the
# session cannot be read off the ancestry at all, so the whole contiguous run is
# reported and the callers below decide what they need from it.
#
# A Codex app-server (fm_codex_server_process) is a hard boundary that is never
# reported: it is one shared daemon hosting many sessions, so ancestry through
# it proves nothing about which session a shell belongs to. A Codex app session
# is identified by its trusted thread id instead (see the trusted identity
# section below), and its shell has no ancestry here at all.
fm_harness_ancestry_pids() {
  local pid=$$ comm args extending=0 printed=0
  for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16; do
    comm=$(ps -o comm= -p "$pid" 2>/dev/null) || break
    args=$(ps -o args= -p "$pid" 2>/dev/null)
    fm_codex_server_process "$comm" "$args" && break
    if fm_harness_process_matches "$comm" "$args"; then
      printf '%s\n' "$pid"
      printed=1
      [ "$FM_HARNESS_IS_CLAUDE" -eq 1 ] || break
      extending=1
    elif [ "$extending" -eq 1 ]; then
      break
    fi
    pid=$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d ' ')
    # Examine the top of the chain before stopping. Inside a PID namespace the
    # harness itself is pid 1, so stopping as soon as the next pid is 1 hides the
    # very process this walk exists to find. A host's real pid 1 (init, systemd,
    # launchd) is not harness-shaped, so fm_harness_process_matches rejects it.
    case "$pid" in '' | *[!0-9]*) break ;; esac
    [ "$pid" -ge 1 ] || break
  done
  [ "$printed" -eq 1 ]
}

# Print the outermost pid of this session's contiguous harness run for callers
# that need that ancestry identity. This is not necessarily the pid written to
# the session lock: fm_session_lock_anchor_pid owns that choice and uses a
# trusted Claude session's model-loop pid instead. Every non-Claude harness
# reports a single pid, so this remains its innermost match unchanged.
fm_harness_ancestry_pid() {
  local pids
  pids=$(fm_harness_ancestry_pids) || return 1
  _fm_harness_outermost_pid "$pids"
}

# Print the last (outermost) pid of ancestry list $1, or return 1 when empty.
_fm_harness_outermost_pid() {  # <ancestry-pids>
  local pid outermost=''
  while IFS= read -r pid; do
    [ -n "$pid" ] && outermost=$pid
  done <<EOF
$1
EOF
  [ -n "$outermost" ] || return 1
  printf '%s\n' "$outermost"
}

# True when pid $1 is one of the lines of ancestry list $2.
fm_harness_pid_listed() {  # <pid> <ancestry-pids>
  local pid
  while IFS= read -r pid; do
    [ "$pid" = "$1" ] && return 0
  done <<EOF
$2
EOF
  return 1
}

# True if $1 is a live process that looks like a verified harness.
fm_harness_pid_alive() {
  local pid=$1 comm args
  kill -0 "$pid" 2>/dev/null || return 1
  comm=$(ps -o comm= -p "$pid" 2>/dev/null) || return 1
  args=$(ps -o args= -p "$pid" 2>/dev/null)
  fm_harness_process_matches "$comm" "$args"
}

# True if $2, the pid recorded on line 1 of state dir $1's session lock, is a
# live verified harness that is still the process that took the lock.
# bin/fm-lock.sh records that process's boot and start time in
# state/.lock-identity, and fm_lock_holder_alive (bin/fm-wake-lib.sh) rejects a
# holder that no longer matches it: a pid handed to another harness after a
# reboot. A lock without that record, or a caller that has not loaded
# bin/fm-wake-lib.sh, keeps the harness test alone. A Codex app-server holder
# additionally needs its session alive (fm_session_lock_codex_session_live),
# because the shared daemon outlives every session it hosts.
fm_session_lock_holder_alive() {  # <state> <pid>
  fm_harness_pid_alive "$2" || return 1
  if command -v fm_lock_holder_alive >/dev/null 2>&1; then
    fm_lock_holder_alive "$1/.lock-identity" "$2" || return 1
  fi
  fm_session_lock_codex_session_live "$1" "$2"
}

# Print the control socket of the live Codex app-server pid $1, or return 1.
# Only a Unix-socket listener can be asked anything: `--listen unix://PATH`
# names it, and a bare `unix://` is the daemon's default under CODEX_HOME. A
# stdio server has no socket, but it also exits with the one client it serves.
fm_codex_server_socket() {  # <pid>
  local args word listen=''
  args=$(ps -ww -o args= -p "$1" 2>/dev/null) || return 1
  set -f
  # shellcheck disable=SC2086 # Deliberate word split of the argument string.
  set -- $args
  set +f
  while [ "$#" -gt 0 ]; do
    word=$1
    shift
    case "$word" in
      --listen) listen=${1:-}; [ "$#" -eq 0 ] || shift ;;
      --listen=*) listen=${word#--listen=} ;;
    esac
  done
  case "$listen" in
    unix://) printf '%s\n' "${CODEX_HOME:-$HOME/.codex}/app-server-control/app-server-control.sock" ;;
    unix://?*) printf '%s\n' "${listen#unix://}" ;;
    *) return 1 ;;
  esac
}

# True unless lock holder $2 of state dir $1 is a Codex app-server whose
# recorded session has provably ended. A Codex app session has no process of
# its own: its tool shells are direct children of the shared daemon, so the
# session is the thread recorded beside the lock, and it is alive while the
# daemon still lists that thread as loaded. The daemon unloads a thread a short
# delay (Codex thread_unload_delay_secs) after its last client leaves it idle.
# A lock recorded against the daemon by an older firstmate has no thread id;
# it stays held while any other loaded thread's working directory is this home.
# The question goes to the daemon's own control socket and must be answered by
# that very pid (bin/fm-codex-threads.py); a missing socket, a different server,
# or no answer is uncertainty, and uncertainty keeps the lock held.
fm_session_lock_codex_session_live() {  # <state> <pid>
  local state=$1 pid=$2 comm args recorded socket session_home self rc
  comm=$(ps -o comm= -p "$pid" 2>/dev/null) || return 0
  args=$(ps -o args= -p "$pid" 2>/dev/null)
  fm_codex_server_process "$comm" "$args" || return 0
  socket=$(fm_session_lock_recorded_codex_socket "$state") \
    || socket=$(fm_codex_server_socket "$pid") || return 0
  recorded=$(fm_session_lock_recorded_session_id "$state" 2>/dev/null || true)
  case "$recorded" in
    codex-thread:?*)
      python3 "$FM_CODEX_THREADS_HELPER" loaded "$socket" "$pid" "${recorded#codex-thread:}" 2>/dev/null
      rc=$?
      ;;
    *)
      session_home=$(cd "${FM_HOME:-${state%/*}}" 2>/dev/null && pwd -P) || return 0
      self=$(fm_session_lock_trusted_session_id 2>/dev/null || true)
      case "$self" in codex-thread:*) self=${self#codex-thread:} ;; *) self='' ;; esac
      python3 "$FM_CODEX_THREADS_HELPER" home "$socket" "$pid" "$session_home" ${self:+"$self"} 2>/dev/null
      rc=$?
      ;;
  esac
  [ "$rc" -ne 1 ]
}

# --- trusted same-session identity -------------------------------------------
# Claude Code hands every hook and tool shell CLAUDE_CODE_SESSION_ID (the
# session's conversation id) and CLAUDE_PID (the pid of the process running the
# model loop). A background session runs that model loop in a transient helper
# bridged to its front-end by a shared daemon, and when that bridge is recycled
# the contiguous claude-named ancestry from a hook to the recorded lock owner
# breaks while the owner pid stays alive, so ancestry alone reads the session's
# own lock as another live session's. The id is the one identity that survives
# the recycling, so it is accepted as a second ownership signal - but only from
# an environment proven to belong to the current Claude run.
#
# Trust gate: CLAUDE_PID must be a Claude-shaped member of this process's
# contiguous harness ancestry. An id merely retained in a helper environment
# fails that membership and is ignored: a hand-started Pi or codex primary under
# a Claude pane still carries the pane's CLAUDE_CODE_SESSION_ID and CLAUDE_PID,
# and must never own a lock with them. Ids are read from the environment only,
# never from ps argv, where prompts and briefs are visible.
#
# A --fork-session successor mints a new id, so it stays a foreign live owner
# until the pre-fork process exits; that is the safe direction and a documented
# non-goal. Two genuinely different live sessions sharing one id is not a
# supported state (Claude refuses to resume a running session under its id).
#
# A Codex app session hands every tool shell CODEX_THREAD_ID, and its shell is
# a direct child of the shared `codex app-server` daemon with no per-session
# process in between. Trust gate: the first harness-shaped ancestor of this
# process is that daemon (fm_codex_server_ancestor_pid), so a thread id
# retained by a Claude, TUI, or other session started from a Codex app shell
# is ignored. Its id is reported as codex-thread:<id>, which can never equal a
# Claude id, and the lock records the daemon pid as its anchor.

# Print the session id this process may own with, or return 1. $1 is the
# ancestry list an earlier walk already produced, so a caller that walked once
# need not walk again.
fm_session_lock_trusted_session_id() {  # [<ancestry-pids>]
  fm_session_lock_trusted_claude_id "${1:-}" && return 0
  fm_session_lock_trusted_codex_id
}

fm_session_lock_trusted_codex_id() {
  local id=${CODEX_THREAD_ID:-}
  case "$id" in ''|*[!A-Za-z0-9-]*) return 1 ;; esac
  fm_codex_server_ancestor_pid >/dev/null || return 1
  printf 'codex-thread:%s\n' "$id"
}

fm_session_lock_trusted_claude_id() {  # [<ancestry-pids>]
  local id=${CLAUDE_CODE_SESSION_ID:-} claude_pid=${CLAUDE_PID:-} pids=${1:-} pid comm args
  [ -n "$id" ] || return 1
  case "$id" in *$'\n'*|*$'\r'*) return 1 ;; esac
  case "$claude_pid" in ''|*[!0-9]*) return 1 ;; esac
  if [ -z "$pids" ]; then
    pids=$(fm_harness_ancestry_pids) || return 1
  fi
  while IFS= read -r pid; do
    [ "$pid" = "$claude_pid" ] || continue
    comm=$(ps -o comm= -p "$pid" 2>/dev/null) || return 1
    args=$(ps -o args= -p "$pid" 2>/dev/null)
    fm_harness_process_matches "$comm" "$args" || return 1
    [ "$FM_HARNESS_IS_CLAUDE" -eq 1 ] || return 1
    printf '%s\n' "$id"
    return 0
  done <<EOF
$pids
EOF
  return 1
}

# Print the session id recorded beside the lock in state dir $1, or return 1.
# bin/fm-lock.sh is the only writer of state/.lock-session; a missing,
# symlinked, unreadable, or empty sidecar, or one whose first line contains a
# newline or carriage return, is simply no recorded id.
fm_session_lock_recorded_session_id() {  # <state>
  local state=$1 recorded
  [ -f "$state/.lock-session" ] && [ ! -L "$state/.lock-session" ] || return 1
  recorded=$(head -n 1 "$state/.lock-session" 2>/dev/null) || return 1
  [ -n "$recorded" ] || return 1
  case "$recorded" in *$'\n'*|*$'\r'*) return 1 ;; esac
  printf '%s\n' "$recorded"
}

# Print the Codex control socket recorded on line 2 of state dir $1's sidecar
# beside a codex-thread id, or return 1.
fm_session_lock_recorded_codex_socket() {  # <state>
  local state=$1 socket
  case "$(fm_session_lock_recorded_session_id "$state" 2>/dev/null)" in
    codex-thread:?*) ;;
    *) return 1 ;;
  esac
  socket=$(sed -n '2p' "$state/.lock-session" 2>/dev/null) || return 1
  case "$socket" in /*) printf '%s\n' "$socket" ;; *) return 1 ;; esac
}

# Print the whole sidecar bin/fm-lock.sh records for this session, or return 1
# when it proves no trusted id: the id, and for a Codex app session the
# daemon's control socket on line 2 so any later reader can ask that daemon.
fm_session_lock_sidecar_content() {  # [<ancestry-pids>]
  local trusted server socket
  trusted=$(fm_session_lock_trusted_session_id "${1:-}") || return 1
  printf '%s\n' "$trusted"
  case "$trusted" in codex-thread:*) ;; *) return 0 ;; esac
  server=$(fm_codex_server_ancestor_pid) || return 0
  socket=$(fm_codex_server_socket "$server") || return 0
  printf '%s\n' "$socket"
}

# True when the lock in state dir $1 was recorded by this same session: the
# trusted id equals the id recorded beside the lock. A Codex app session also
# needs line 1 to name its own daemon. No trusted id, no sidecar, or a
# different recorded id is false.
fm_session_lock_same_session() {  # <state> [<ancestry-pids>]
  local state=$1 trusted recorded
  trusted=$(fm_session_lock_trusted_session_id "${2:-}") || return 1
  recorded=$(fm_session_lock_recorded_session_id "$state") || return 1
  [ "$recorded" = "$trusted" ] || return 1
  case "$trusted" in
    codex-thread:*) [ "$(sed -n '1p' "$state/.lock" 2>/dev/null)" = "$(fm_codex_server_ancestor_pid)" ] ;;
  esac
}

# Print the pid bin/fm-lock.sh records on lock line 1 for this session. For a
# Claude session with a trusted id that is CLAUDE_PID, the model-loop process:
# never the shared transient daemon and never a front-end that outlives the
# session, so "recorded pid dead" keeps meaning "session gone" instead of
# wedging a home behind a live daemon whose session died. A replaced background
# helper leaves a dead pid that its own session's next hook reclaims, because
# the sidecar still names that session. A Codex app session records its
# daemon, whose liveness is then read through the recorded thread
# (fm_session_lock_codex_session_live). Every other session records the
# outermost pid of its contiguous run, exactly as before.
fm_session_lock_anchor_pid() {
  local pids
  pids=$(fm_harness_ancestry_pids) || pids=''
  if [ -n "$pids" ] && fm_session_lock_trusted_claude_id "$pids" >/dev/null; then
    printf '%s\n' "$CLAUDE_PID"
    return 0
  fi
  if [ -z "$pids" ]; then
    fm_session_lock_trusted_codex_id >/dev/null || return 1
    fm_codex_server_ancestor_pid
    return
  fi
  _fm_harness_outermost_pid "$pids"
}

# True when state dir $1 holds a session lock that this process's session owns:
# the recorded pid is ANY harness ancestor of the current process, or the lock
# was recorded by this same trusted Claude session and its recorded pid is still
# the live harness that took it (fm_session_lock_holder_alive). Membership is the honest ancestry test, because the lock owner
# sits at an unknown depth in a contiguous Claude run - it is the outermost pid
# when the hook fires inside the session's own nested worker chain, and an inner
# pid when a harness-named daemon parents the session. The same-session path
# requires the recorded pid alive so that a dead or reused one is reclaimed through
# bin/fm-lock.sh's ordinary stale-owner path, which refreshes line 1, rather than
# silently owned with a dead anchor. A missing lock, a malformed lock, a lock
# held by a harness outside this ancestry under another (or no) session id, or
# an ancestry that cannot be resolved all fail closed. A Codex app session has
# no ancestry and owns only through its trusted thread id.
fm_session_lock_owned_by_self() {
  local state=$1 lock_pid pids
  lock_pid=$(cat "$state/.lock" 2>/dev/null || true)
  case "$lock_pid" in
    ''|*[!0-9]*) return 1 ;;
  esac
  pids=$(fm_harness_ancestry_pids) || pids=''
  [ -n "$pids" ] && fm_harness_pid_listed "$lock_pid" "$pids" && return 0
  fm_session_lock_same_session "$state" "$pids" || return 1
  fm_session_lock_holder_alive "$state" "$lock_pid"
}

# True when state dir $1 records a live verified harness that took the lock
# (fm_session_lock_holder_alive), outside this process's contiguous harness
# ancestry, that was not recorded by this same trusted session. Sets
# FM_SESSION_LOCK_FOREIGN_OWNER_PID for a diagnostic caller. Malformed,
# missing, dead, reused, and ancestry-uncertain locks are not foreign-owner
# evidence.
# shellcheck disable=SC2034 # Output global, read by the sourcing guard caller.
FM_SESSION_LOCK_FOREIGN_OWNER_PID=
fm_session_lock_foreign_owner_live() {
  local state=$1 lock_pid pids
  FM_SESSION_LOCK_FOREIGN_OWNER_PID=
  [ -f "$state/.lock" ] && [ ! -L "$state/.lock" ] || return 1
  lock_pid=$(cat "$state/.lock" 2>/dev/null || true)
  case "$lock_pid" in
    ''|*[!0-9]*) return 1 ;;
  esac
  fm_session_lock_holder_alive "$state" "$lock_pid" || return 1
  pids=$(fm_harness_ancestry_pids) || pids=''
  if [ -n "$pids" ]; then
    fm_harness_pid_listed "$lock_pid" "$pids" && return 1
  else
    fm_session_lock_trusted_codex_id >/dev/null || return 1
  fi
  fm_session_lock_same_session "$state" "$pids" && return 1
  # shellcheck disable=SC2034 # Output global, read by the sourcing guard caller.
  FM_SESSION_LOCK_FOREIGN_OWNER_PID=$lock_pid
  return 0
}

# Read-only classification of state/.lock for machine-readable callers.
# Never acquires the lock. A held lock is not proof the holder is consuming
# wakes; that question belongs to the inbox readiness projection.
#
# Sets:
#   FM_LOCK_INSPECT_STATE         free|held|stale|unreadable|unknown
#   FM_LOCK_INSPECT_PID           recorded pid, or empty
#   FM_LOCK_INSPECT_LIVE_HARNESS  true|false|unknown
#
# held: the recorded pid is a live verified harness that took the lock.
# stale: the recorded pid is gone, or is a live harness that reused the number
# (fm_session_lock_holder_alive).
# unknown: the file or pid cannot be classified without guessing, including a
# live process that is not a verified harness. Existence of a lock file, a
# session record, or a pane is never treated as liveness.
# shellcheck disable=SC2034 # Output globals, read by lock status and inbox ready.
FM_LOCK_INSPECT_STATE=unknown
FM_LOCK_INSPECT_PID=
FM_LOCK_INSPECT_LIVE_HARNESS=unknown
fm_session_lock_inspect() {  # <state>
  local state=$1 lock pid
  # shellcheck disable=SC2034 # Output globals, read by lock status and inbox ready.
  FM_LOCK_INSPECT_STATE=unknown
  # shellcheck disable=SC2034 # Output globals, read by lock status and inbox ready.
  FM_LOCK_INSPECT_PID=
  # shellcheck disable=SC2034 # Output globals, read by lock status and inbox ready.
  FM_LOCK_INSPECT_LIVE_HARNESS=unknown
  lock="$state/.lock"
  if [ ! -e "$lock" ]; then
    FM_LOCK_INSPECT_STATE=free
    FM_LOCK_INSPECT_LIVE_HARNESS=false
    return 0
  fi
  if [ ! -f "$lock" ] || [ -L "$lock" ]; then
    FM_LOCK_INSPECT_STATE=unreadable
    return 0
  fi
  pid=$(cat "$lock" 2>/dev/null) || {
    FM_LOCK_INSPECT_STATE=unreadable
    return 0
  }
  pid=${pid%%$'\n'*}
  # shellcheck disable=SC2034 # Output global, read by lock status and inbox ready.
  FM_LOCK_INSPECT_PID=$pid
  case "$pid" in
    ''|*[!0-9]*)
      FM_LOCK_INSPECT_STATE=unknown
      return 0
      ;;
  esac
  if kill -0 "$pid" 2>/dev/null; then
    if fm_session_lock_holder_alive "$state" "$pid"; then
      FM_LOCK_INSPECT_STATE=held
      FM_LOCK_INSPECT_LIVE_HARNESS=true
    elif fm_harness_pid_alive "$pid"; then
      FM_LOCK_INSPECT_STATE=stale
      FM_LOCK_INSPECT_LIVE_HARNESS=false
    else
      FM_LOCK_INSPECT_STATE=unknown
      FM_LOCK_INSPECT_LIVE_HARNESS=false
    fi
    return 0
  fi
  if ps -o comm= -p "$pid" >/dev/null 2>&1; then
    FM_LOCK_INSPECT_STATE=unknown
    return 0
  fi
  # shellcheck disable=SC2034 # Output global, read by lock status and inbox ready.
  FM_LOCK_INSPECT_STATE=stale
  # shellcheck disable=SC2034 # Output global, read by lock status and inbox ready.
  FM_LOCK_INSPECT_LIVE_HARNESS=false
}
