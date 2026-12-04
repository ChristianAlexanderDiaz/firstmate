#!/usr/bin/env bash
# Auto-merge rule: a deterministic per-PR tag saying whether a ready change could
# land without the captain ("would-auto-merge") or must wait for him
# ("needs-you"), and the durable shadow record that calibrates it against his
# own calls before any project may rely on it.
#
# Usage: fm-auto-merge.sh policy <project>
#        fm-auto-merge.sh rules <project>
#        fm-auto-merge.sh classify <project> --mode <no-mistakes|direct-PR|local-only> [--reviewed] < git-diff
#        fm-auto-merge.sh tag <task-id>
#        fm-auto-merge.sh review <task-id> <head> clean|findings <report-file>
#        fm-auto-merge.sh landed <task-id> <pr-url> <authority>
#        fm-auto-merge.sh check <task-id> <pr-url> <head>
#        fm-auto-merge.sh compare [--since <epoch-seconds>]
#        fm-auto-merge.sh board <out-dir> [--since <epoch-seconds>]
#
# Opt-in. config/auto-merge.json in the machine's root Firstmate home (the home
# bin/fm-wake-lib.sh's fm_firstmate_root_home resolves, so every local secondmate
# home reads and records in one place) turns the rule on per project; while it
# is absent every project is off, tag and landed exit before reading anything,
# and nothing is written. Format:
#   {"schemaVersion": 1, "defaultMode": "off|shadow",
#    "projects": {"<project>": {"mode": "off|shadow",
#                               "deny": {"<category>": {"paths": [...], "keywords": [...]}}}}}
# <project> is the registered name: the basename of the task record's project=
# clone directory. A project's mode defaults to defaultMode, which defaults to
# off. shadow records a tag for every PR its tasks register and changes nothing
# else. on - letting a would-auto-merge PR land without the captain - is refused
# with every other unknown value, because no merge gate consults this rule yet;
# the exact-head check below is the predicate such a gate will call. Unknown
# keys, an unknown category, an empty or multi-line pattern, a keyword that is
# not a valid Python regular expression, or a file that is not a regular JSON
# file refuses the whole config rather than guessing.
#
# The deny list. Six fixed categories - migration, money, auth (sign-in,
# security and keys, including CI and review-gate config), prod-config
# (production config and environment settings), data-deletion, and design
# (design or product calls; the shipped list covers vision documents and brand
# assets, and a project adds its own design surfaces) - each hold path globs and
# keywords. `rules <project>` prints the effective list and its digest. The
# shipped defaults live in bin/fm-auto-merge.py and a project's entries only add
# to them, so no config can exempt a category. A path glob without "/" matches
# the file name at any depth; with "/" it matches the whole path from the
# repository root; "*" stays inside one folder, "**" spans folders, matching
# ignores case. A keyword is a case-insensitive Python regular expression
# searched in every added and every removed line and in each changed path
# (old and new name of a rename), except in test files (tests, fixtures, specs,
# snapshots), whose content alone cannot change what ships. Any match is a
# needs-you reason; no model judges anything here.
#
# A tag's gates, all deterministic, read for one exact head:
#   read    the whole change was read at that head: GitHub's file listing for
#           the PR, with the head read before and after it; a moved head, a
#           file too large to show, or the listing's 3000-file cap fails it.
#           A failed read records verdict unknown, never would-auto-merge.
#   forge   only GitHub PRs are read; any other forge is needs-you.
#   review  an independent review passed for that exact head: no-mistakes
#           work by its pipeline's ready report (the tag recorded at PR
#           registration), direct-PR work by a clean separate review recorded
#           with `review`, and nothing else.
#   deny    no deny-list category matched.
# Green CI and ticket scope are not tag gates: bin/fm-pr-merge.sh reads CI live
# at merge time for every merge, and scope stays firstmate's judgment.
# Local-only work is never tagged: it has neither CI nor an independent review,
# so its landing is always the captain's.
#
# The shadow record: data/auto-merge.jsonl in the same root home, private JSON
# Lines appended under a lock and never rewritten. Every row carries v (1), at
# (epoch seconds), event, task, project and pr. Events:
#   tag     source (ready at PR registration, review after a recorded review),
#           verdict, categories, gates, reasons (at most 12, with reasonCount),
#           head, change (a digest of the added and removed lines per file that
#           a rebase does not move), mode, yolo, policy, rules (rules digest).
#   review  head, result (clean|findings), report (path) and reportSha256.
#   landed  authority (attended, away, external, or a retired value) and yolo.
# Readers ignore members and events they do not know.
#
# Subcommands. policy prints off or shadow. classify reads a diff in git's
# format on stdin and prints the verdict JSON without recording anything; for
# that what-if, no-mistakes stands for its pipeline review and --reviewed for a
# recorded separate review of direct-PR work. tag records the task's registered
# PR at its live head and prints one line; bin/fm-pr-check.sh runs it for every
# PR it registers (not for its merge-time re-record), discarding stdout so the
# captain's calls stay independent of the tag during a shadow week. review
# records a separate review of direct-PR work and re-tags that head. landed
# records who landed a change; bin/fm-merge-outcome-lib.sh runs it once per
# published merge outcome, for firstmate's own merges and for merges its poll
# observed. check classifies the exact head now, records nothing, and exits 0
# only for would-auto-merge. compare joins each PR's tag for its first ready
# head with its final forge state and landed authority: landed with the same
# change digest is "landed as shown", a different digest "changed first", a
# closed PR "turned down". A call made under away or standing yolo authority is
# firstmate's and is not compared. board writes payload.json and picture.svg
# for `bin/fm-plan-board.sh build`: one yes-or-no question per project with at
# least one judged call, flagged requires_explicit merge, recommending yes only
# after five judged calls with no change marked safe that the captain changed or
# turned down.
#
# Exit status: 0 on success (tag, landed: also when the rule is off); 1 for a
# refused request, a non-would-auto-merge classify or check verdict, or a
# failed write; 2 for bad usage. A read that fails while tagging still records
# an unknown tag and exits 0.
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
export FM_HOME

case "${1:-}" in
  -h|--help) sed -n '2,/^set -eu$/s/^# \{0,1\}//p' "$0"; exit 0 ;;
  '') echo "usage: fm-auto-merge.sh <policy|rules|classify|tag|review|landed|check|compare|board> ..." >&2; exit 2 ;;
esac

# The root home's config and data, matching bin/fm-project-capacity-lib.sh: a
# home that is its own root honors its own overrides.
CONFIG_DIR="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
DATA_DIR="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
if [ -e "$FM_HOME/.fm-secondmate-parent" ] || [ -L "$FM_HOME/.fm-secondmate-parent" ]; then
  # shellcheck source=bin/fm-wake-lib.sh
  . "$SCRIPT_DIR/fm-wake-lib.sh"
  ROOT=$(fm_firstmate_root_home "$FM_HOME") || {
    echo "error: cannot resolve this machine's root Firstmate home" >&2
    exit 1
  }
  HOME_REAL=$(CDPATH='' cd -- "$FM_HOME" && pwd -P)
  if [ "$ROOT" != "$HOME_REAL" ]; then
    CONFIG_DIR="$ROOT/config"
    DATA_DIR="$ROOT/data"
  fi
fi

# The hooks stay a file test while the rule is off.
case "$1" in
  tag|landed)
    [ -e "$CONFIG_DIR/auto-merge.json" ] || [ -L "$CONFIG_DIR/auto-merge.json" ] || exit 0
    ;;
esac

exec python3 "$SCRIPT_DIR/fm-auto-merge.py" "$CONFIG_DIR" "$DATA_DIR" "$STATE" "$SCRIPT_DIR" "$@"
