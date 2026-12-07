#!/usr/bin/env bash
# fm-watch-scope-lib.sh - where a watcher may run, and for how long.
#
# A watcher (bin/fm-watch.sh, armed through bin/fm-watch-arm.sh) is a
# long-lived loop. Two conditions make one outlive its purpose, and this
# library is the single owner of both checks. Sourced by bin/fm-watch-arm.sh,
# which refuses before touching any state, and by bin/fm-watch.sh, which
# refuses the same origins for a direct launch and applies the owner bound
# once per poll. No side effects on source. set -u safe.
#
# ORIGIN. A watcher runs only from, and only for, a firstmate home. A
# disposable checkout is not one:
#   - a no-mistakes validation checkout (a path containing
#     /.no-mistakes/worktrees/), checked first for its specific message;
#   - a task copy: a linked git worktree that carries no valid secondmate-home
#     marker, the shape firstmate hands every ship and scout worker. This is
#     the same durable fact bin/fm-primary-scope-lib.sh uses to keep tracked
#     hooks inert in task copies (fm_root_is_task_copy). A plain checkout and a
#     marked secondmate home, linked or not, are homes.
# Both the code root (the directory above the calling script's bin/) and the
# effective home (FM_HOME, defaulting as bin/fm-wake-lib.sh defaults it) are
# checked, so neither a task copy's scripts driving a real home nor a home's
# scripts driving a task copy can leave a watcher holding state a cleanup is
# about to delete. A directory git cannot read is not treated as a task copy.
# Two allowances keep disposable runs possible:
#   - a marked disposable lab home whose state lives inside it
#     (fm_gate_lab_permitted, bin/fm-gate-refuse-lib.sh), which the
#     no-mistakes lab recipe and similar evidence runs drive from a disposable
#     checkout and remove in the same turn;
#   - FM_GATE_REFUSE_BYPASS=1, which tests/lib.sh exports for temporary
#     sandbox homes; tests that verify the refusal clear it.
#
# OWNER. FM_WATCH_OWNER_PID, when set, names the process a watcher's lifetime
# is bound to. tests/lib.sh exports it for the test script that sources it, so
# every watcher a test starts, including one detached into a process group of
# its own, inherits the bound. A watcher whose owner is gone refuses to start
# and exits at its next poll, and an arm refuses to start one, so a test that
# dies before its cleanup runs (a hard kill skips every trap) cannot leave a
# watcher running on. The check is liveness alone: it fires within one poll of
# the owner's death, long before that pid could be reused, and a process
# identity would misread suites that fake the process table. Unset, the bound
# does not exist: a real home's watcher is never bound to a process.

_FM_WATCH_SCOPE_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=bin/fm-gate-refuse-lib.sh
. "$_FM_WATCH_SCOPE_LIB_DIR/fm-gate-refuse-lib.sh"
# shellcheck source=bin/fm-primary-scope-lib.sh
. "$_FM_WATCH_SCOPE_LIB_DIR/fm-primary-scope-lib.sh"
unset _FM_WATCH_SCOPE_LIB_DIR

# fm_watch_origin_refusal <script-dir>: when a watcher may not run from
# <script-dir> (the calling script's own bin directory, as it resolved it) for
# the effective home, print the reason and return 0; otherwise return 1
# without output.
fm_watch_origin_refusal() {
  local script_dir=$1 code_root code_physical home reason='' state_dir resolved_state lab_root
  [ "${FM_GATE_REFUSE_BYPASS:-}" != 1 ] || return 1
  code_root=$(cd "$script_dir/.." 2>/dev/null && pwd) || return 1
  code_physical=$(cd -P "$script_dir/.." 2>/dev/null && pwd -P) || code_physical=$code_root
  home=${FM_HOME:-${FM_ROOT_OVERRIDE:-$code_root}}
  case "$script_dir/:$code_physical/" in
    */.no-mistakes/worktrees/*)
      reason="refusing to arm from a disposable validation checkout: $script_dir" ;;
  esac
  if [ -z "$reason" ] && fm_root_is_task_copy "$code_root"; then
    reason="refusing to arm from a task copy (a linked worktree with no secondmate-home marker): $code_root"
  fi
  if [ -z "$reason" ] && [ "$home" != "$code_root" ] && [ -d "$home" ] && fm_root_is_task_copy "$home"; then
    reason="refusing to arm for a home that is a task copy (a linked worktree with no secondmate-home marker): $home"
  fi
  [ -n "$reason" ] || return 1
  if fm_gate_lab_permitted; then
    lab_root=$(cd -P -- "$FM_HOME" 2>/dev/null && pwd -P || true)
    state_dir=${FM_STATE_OVERRIDE:-${STATE:-$FM_HOME/state}}
    if [ -d "$state_dir" ]; then
      resolved_state=$(cd -P -- "$state_dir" 2>/dev/null && pwd -P || true)
    elif [ ! -e "$state_dir" ] && [ ! -L "$state_dir" ]; then
      resolved_state=$(cd -P -- "$(dirname -- "$state_dir")" 2>/dev/null && pwd -P)/$(basename -- "$state_dir")
    else
      resolved_state=
    fi
    case "$resolved_state" in "$lab_root"/*) return 1 ;; esac
  fi
  printf '%s\n' "$reason"
  return 0
}

# fm_watch_owner_gone: when FM_WATCH_OWNER_PID is set and that process is gone,
# set FM_WATCH_OWNER_GONE_REASON to a short description and return 0; otherwise
# return 1. It forks nothing, so the watcher can run it every poll.
fm_watch_owner_gone() {
  local pid=${FM_WATCH_OWNER_PID:-}
  FM_WATCH_OWNER_GONE_REASON=
  [ -n "$pid" ] || return 1
  case "$pid" in
    *[!0-9]*) FM_WATCH_OWNER_GONE_REASON="owning process $pid is not a pid"; return 0 ;;
  esac
  kill -0 "$pid" 2>/dev/null && return 1
  # shellcheck disable=SC2034 # read by the callers
  FM_WATCH_OWNER_GONE_REASON="owning process $pid is gone"
  return 0
}
