#!/usr/bin/env bash
# Shared marker-or-plain-checkout predicate for tracked hooks that must act only
# in a genuine firstmate primary home.
# This file is sourced by hook entrypoints and has no side effects on source.
# fm_primary_root_matches is split out so a caller can confirm primary-home
# identity before its gitignored state dir exists, such as to create it.

# Return 0 when $1 carries a genuine secondmate-home marker.
fm_root_is_secondmate_home() {
  local marker="$1/.fm-secondmate-home" id LC_ALL=C
  [ -L "$marker" ] && return 1
  [ -f "$marker" ] || return 1
  IFS= read -r id < "$marker" 2>/dev/null || return 1
  id=${id//[[:space:]]/}
  [ -n "$id" ] || return 1
  case "$id" in
    *[!A-Za-z0-9._-]*) return 1 ;;
  esac
  return 0
}

# Print "plain" when $1 is in a plain git checkout and "linked" when it is in a
# linked worktree, whose git-dir differs from the shared common git-dir; fail
# when git cannot read it as a checkout.
fm_root_git_layout() {
  local root=$1 dirs git_dir git_common_dir
  dirs=$(git -C "$root" rev-parse --git-dir --git-common-dir 2>/dev/null) || return 1
  git_dir=${dirs%%$'\n'*}
  git_common_dir=${dirs#*$'\n'}
  [ -n "$git_dir" ] && [ -n "$git_common_dir" ] && [ "$git_dir" != "$dirs" ] || return 1
  if [ "$git_dir" = "$git_common_dir" ]; then
    printf 'plain\n'
  else
    printf 'linked\n'
  fi
}

# Return 0 when $1 is a genuine primary root, regardless of whether its state
# dir exists yet. A valid secondmate marker force-includes a linked secondmate
# home. Otherwise only a plain checkout is primary, never a linked task
# worktree.
fm_primary_root_matches() {
  local root=$1
  if ! fm_root_is_secondmate_home "$root"; then
    [ "$(fm_root_git_layout "$root")" = plain ] || return 1
  fi
  [ -f "$root/AGENTS.md" ] || return 1
  [ -d "$root/bin" ] || return 1
}

# Return 0 when $1 is a task copy: a linked worktree with no valid secondmate
# marker, the shape firstmate hands every ship and scout worker. A plain
# checkout, a marked secondmate home, and a directory git cannot read as a
# checkout are not task copies.
fm_root_is_task_copy() {
  local root=$1
  fm_root_is_secondmate_home "$root" && return 1
  [ "$(fm_root_git_layout "$root")" = linked ]
}

# Return 0 when $1 is a genuine primary root whose effective state dir $2
# already exists.
fm_primary_scope_matches() {
  local root=$1 state=$2
  fm_primary_root_matches "$root" && [ -d "$state" ]
}
