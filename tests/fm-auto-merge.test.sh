#!/usr/bin/env bash
# Auto-merge rule through its public commands: the deny list's verdicts for a
# migration, money, sign-in and keys, production settings, data deletion and a
# clean change; project additions and config refusals; the independent-review
# gate; the exact-head GitHub read; the shadow record written at PR
# registration and at merge outcome, including from a secondmate home; and the
# comparison board built from that record.
set -u
export FM_GITHUB_CACHE_TTL=0
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
TMP_ROOT=$(fm_test_tmproot fm-auto-merge)
fm_git_identity fmtest fmtest@example.invalid
AM="$ROOT/bin/fm-auto-merge.sh"
HEAD_A=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
HEAD_B=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
URL=https://github.com/o/r/pull/8

# --- fixtures ----------------------------------------------------------------

# A git repository whose staged changes become the diffs the deny list reads.
REPO="$TMP_ROOT/repo"
mkdir -p "$REPO/src/components"
git -C "$REPO" init -q -b main
printf 'export const a = 1\n' > "$REPO/src/components/Button.tsx"
printf "import Stripe from 'stripe'\nexport const client = new Stripe(key)\n" > "$REPO/src/components/pay.ts"
git -C "$REPO" add -A && git -C "$REPO" commit -qm init

# staged_diff <file> <content> [append]: the diff of writing one file.
staged_diff() {
  local file=$1 content=$2 mode=${3:-write}
  mkdir -p "$REPO/$(dirname "$file")"
  if [ "$mode" = append ]; then
    printf '%s\n' "$content" >> "$REPO/$file"
  else
    printf '%s\n' "$content" > "$REPO/$file"
  fi
  git -C "$REPO" add -A
  git -C "$REPO" diff --cached
  git -C "$REPO" reset -q --hard
  git -C "$REPO" clean -qfd
}

new_home() {
  local home="$TMP_ROOT/$1"
  mkdir -p "$home/state" "$home/data" "$home/config" "$home/forge" "$home/fakebin" \
    "$home/projects/shop" "$home/projects/notes" "$home/wt"
  cat > "$home/fakebin/gh" <<'PY'
#!/usr/bin/env python3
import json, os, sys
from pathlib import Path
forge = Path(os.environ["FORGE"])
args = sys.argv[1:]
with open(forge / "calls", "a") as calls:
    calls.write(json.dumps(args) + "\n")
def head(n):
    sequence = forge / (n + ".heads")
    if sequence.exists():
        lines = sequence.read_text().splitlines()
        if lines:
            sequence.write_text("".join(line + "\n" for line in lines[1:]))
            return lines[0]
    return (forge / (n + ".head")).read_text().strip()
if args[:2] == ["pr", "view"]:
    n = args[2].rstrip("/").rsplit("/", 1)[-1]
    fields = args[args.index("--json") + 1]
    if fields == "headRefOid":
        print(head(n))
    elif fields == "isDraft":
        print(json.dumps({"isDraft": False}))
    else:
        state = forge / (n + ".state")
        print(json.dumps({"state": state.read_text().strip() if state.exists() else "OPEN",
                          "mergedAt": None, "headRefOid": head(n)}))
elif args[:1] == ["api"] and "/files" in args[1]:
    n = args[1].split("/pulls/")[1].split("/")[0]
    print(json.dumps([json.loads((forge / (n + ".files.json")).read_text())]))
else:
    print("unexpected gh call: " + " ".join(args), file=sys.stderr)
    sys.exit(1)
PY
  chmod +x "$home/fakebin/gh"
  printf '%s\n' "$home"
}

# am <home> <args...>: the rule's command as that home runs it.
am() {
  local home=$1
  shift
  PATH="$home/fakebin:$PATH" FORGE="$home/forge" GH_TOKEN=fixture-token \
    FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_CONFIG_OVERRIDE="$home/config" FM_GITHUB_CACHE_DIR="$home/github-cache" "$AM" "$@"
}

# task <home> <id> <project> <mode> [yolo] [number]: a ship record with a PR.
task() {
  local home=$1 id=$2 project=$3 mode=$4 yolo=${5:-off} number=${6:-8}
  fm_write_meta "$home/state/$id.meta" "kind=ship" "worktree=$home/wt" \
    "project=$home/projects/$project" "mode=$mode" "yolo=$yolo" \
    "pr=https://github.com/o/r/pull/$number"
  chmod 600 "$home/state/$id.meta"
}

# files <home> <number> <json>: the forge's file listing for that PR.
files() {
  printf '%s\n' "$3" > "$1/forge/$2.files.json"
}

CLEAN_FILES='[{"filename":"src/components/Button.tsx","status":"modified","additions":1,"deletions":0,"patch":"@@ -1 +1,2 @@\n export const a = 1\n+export const b = 2"}]'
MIGRATION_FILES='[{"filename":"supabase/migrations/20261203_rooms.sql","status":"added","additions":1,"deletions":0,"patch":"@@ -0,0 +1 @@\n+create table rooms (id int);"}]'

# verdict_of: "<verdict> [<categories>] [<gates>]", leaving out an empty list.
verdict_of() {
  python3 -c 'import json,sys; d=json.load(sys.stdin); print(" ".join(x for x in (d["verdict"], ",".join(d["categories"]), ",".join(d["gates"])) if x))'
}

ledger_events() {  # <home>: one "event verdict source" line per row
  python3 - "$1/data/auto-merge.jsonl" <<'PY'
import json, sys
for line in open(sys.argv[1]):
    row = json.loads(line)
    print(row["event"], row.get("verdict", row.get("authority", row.get("result", ""))), row.get("source", ""))
PY
}

# --- the deny list -------------------------------------------------------------

test_deny_categories() {
  local home case_name file content mode expected out
  home=$(new_home deny)
  while IFS='|' read -r case_name file content mode expected; do
    out=$(staged_diff "$file" "$content" "$mode" | am "$home" classify shop --mode no-mistakes | verdict_of)
    assert_equals "$expected" "$out" "$case_name"
  done <<'CASES'
a database migration|supabase/migrations/20261203_rooms.sql|create table rooms (id int);|write|needs-you migration deny
a Stripe webhook path|app/api/stripe/webhook/route.ts|export async function POST() {}|write|needs-you money deny
a sign-in folder|src/auth/session.ts|export const session = 1|write|needs-you auth deny
a key file|config/keys/service.pem|-----BEGIN KEY-----|write|needs-you auth deny
a production env file|.env.production|SITE_URL=https://example.invalid|write|needs-you prod-config deny
a data-deleting query|src/components/rooms.ts|await db.query('DELETE FROM rooms WHERE closed')|write|needs-you data-deletion deny
a data-deleting client call|src/components/Button.tsx|await supabase.from('rooms').delete().eq('id', id)|append|needs-you data-deletion deny
a clean in-scope change|src/components/Button.tsx|export const Button = () => null|append|would-auto-merge
a keyword inside a test file|tests/pay.test.ts|const stripe = makeStripe()|write|would-auto-merge
CASES
  # A removed line counts as much as an added one: dropping payment code is a money change.
  printf 'export const client = 1\n' > "$REPO/src/components/pay.ts"
  out=$(git -C "$REPO" diff | am "$home" classify shop --mode no-mistakes | verdict_of)
  git -C "$REPO" checkout -q .
  assert_equals "needs-you money deny" "$out" "removing a Stripe line must still need the captain"
  pass "the deny list sends migrations, money, sign-in and keys, live settings and data deletion to the captain"
}

test_review_gate() {
  local home diff out rc
  home=$(new_home review-gate)
  diff=$(staged_diff src/components/Button.tsx 'export const c = 3' append)
  out=$(printf '%s\n' "$diff" | am "$home" classify shop --mode direct-PR | verdict_of)
  assert_equals "needs-you review" "$out" "direct-PR work without a separate review"
  out=$(printf '%s\n' "$diff" | am "$home" classify shop --mode direct-PR --reviewed | verdict_of)
  assert_equals "would-auto-merge" "$out" "direct-PR work with a clean separate review"
  printf '%s\n' "$diff" | am "$home" classify shop --mode local-only >/dev/null; rc=$?
  expect_code 1 "$rc" "local-only work has no independent review and is never safe alone"
  printf '%s\n' "$diff" | am "$home" classify shop --mode no-mistakes >/dev/null; rc=$?
  expect_code 0 "$rc" "a clean no-mistakes change classifies as safe"
  pass "the independent-review gate holds for each delivery mode"
}

test_project_additions_and_refusals() {
  local home diff out rc
  home=$(new_home additions)
  cat > "$home/config/auto-merge.json" <<'JSON'
{"schemaVersion": 1, "defaultMode": "shadow",
 "projects": {"shop": {"deny": {"design": {"paths": ["src/screens/**"]},
                                 "money": {"keywords": ["lounge_points"]}}},
              "notes": {"mode": "off"}}}
JSON
  assert_equals shadow "$(am "$home" policy shop)" "a listed project takes defaultMode"
  assert_equals shadow "$(am "$home" policy unlisted)" "an unlisted project takes defaultMode"
  assert_equals off "$(am "$home" policy notes)" "a project may switch itself off"
  diff=$(staged_diff src/screens/Home.tsx 'export const Home = () => null')
  out=$(printf '%s\n' "$diff" | am "$home" classify shop --mode no-mistakes | verdict_of)
  assert_equals "needs-you design deny" "$out" "a project's own design surface"
  out=$(printf '%s\n' "$diff" | am "$home" classify notes --mode no-mistakes | verdict_of)
  assert_equals "would-auto-merge" "$out" "another project's additions do not apply"
  out=$(staged_diff src/components/Button.tsx 'const lounge_points = 5' append \
    | am "$home" classify shop --mode no-mistakes | verdict_of)
  assert_equals "needs-you money deny" "$out" "a project's own money keyword"
  am "$home" rules shop | python3 -c 'import json,sys; d=json.load(sys.stdin); r=d["rules"]
assert "src/screens/**" in r["design"]["paths"] and "*.sql" in r["migration"]["paths"], r' \
    || fail "rules must show the shipped list plus the project's additions"

  for bad in \
    '{"schemaVersion": 1, "projects": {"shop": {"mode": "on"}}}' \
    '{"schemaVersion": 1, "defaultMode": "on"}' \
    '{"schemaVersion": 1, "projects": {"shop": {"deny": {"payments": {"paths": ["x"]}}}}}' \
    '{"schemaVersion": 1, "projects": {"shop": {"deny": {"money": {"keywords": ["("]}}}}}' \
    '{"schemaVersion": 1, "projects": {"shop": {"allow": {"migration": {}}}}}' \
    '{"defaultMode": "shadow"}' \
    'not json'; do
    printf '%s\n' "$bad" > "$home/config/auto-merge.json"
    out=$(am "$home" policy shop 2>&1); rc=$?
    expect_code 1 "$rc" "config must be refused: $bad"
    assert_contains "$out" "error:" "a refused config names its problem"
  done
  printf '{"schemaVersion": 1, "projects": {"shop": {"mode": "on"}}}\n' > "$home/config/auto-merge.json"
  out=$(am "$home" policy shop 2>&1)
  assert_contains "$out" "not available yet" "on is refused until a merge gate consults the rule"
  rm "$home/config/auto-merge.json"
  printf '{"schemaVersion": 1, "defaultMode": "shadow"}\n' > "$home/real.json"
  ln -s "$home/real.json" "$home/config/auto-merge.json"
  am "$home" policy shop >/dev/null 2>&1; rc=$?
  expect_code 1 "$rc" "a symlinked config is refused"
  rm "$home/config/auto-merge.json"
  assert_equals off "$(am "$home" policy shop)" "an absent config is off everywhere"
  pass "projects only add to the deny list, and a malformed or premature config is refused"
}

# --- the shadow record -----------------------------------------------------------

test_tag_off_is_silent() {
  local home rc
  home=$(new_home off)
  task "$home" t1 shop no-mistakes
  printf '%s\n' "$HEAD_A" > "$home/forge/8.head"
  files "$home" 8 "$CLEAN_FILES"
  am "$home" tag t1 >/dev/null; rc=$?
  expect_code 0 "$rc" "tag is a quiet no-op without a config"
  am "$home" landed t1 "$URL" attended; rc=$?
  expect_code 0 "$rc" "landed is a quiet no-op without a config"
  assert_absent "$home/data/auto-merge.jsonl" "nothing is recorded while the rule is off"
  assert_absent "$home/forge/calls" "nothing is read from the forge while the rule is off"
  printf '{"schemaVersion": 1, "projects": {"shop": {"mode": "off"}}}\n' > "$home/config/auto-merge.json"
  am "$home" tag t1 >/dev/null
  assert_absent "$home/data/auto-merge.jsonl" "a project switched off records nothing"
  pass "the rule records and reads nothing until it is opted in"
}

test_tag_records_exact_head() {
  local home out row
  home=$(new_home tag)
  printf '{"schemaVersion": 1, "defaultMode": "shadow"}\n' > "$home/config/auto-merge.json"
  task "$home" t1 shop no-mistakes
  printf '%s\n' "$HEAD_A" > "$home/forge/8.head"
  files "$home" 8 "$CLEAN_FILES"
  out=$(am "$home" tag t1) || fail "tag failed: $out"
  assert_contains "$out" "would-auto-merge shop $URL" "tag prints its verdict"
  files "$home" 8 "$MIGRATION_FILES"
  out=$(am "$home" tag t1) || fail "tag failed: $out"
  assert_contains "$out" "needs-you shop $URL (migration)" "tag names the category that needs the captain"
  row=$(tail -n 1 "$home/data/auto-merge.jsonl")
  printf '%s' "$row" | python3 -c "import json,sys; r=json.load(sys.stdin)
assert r['v'] == 1 and r['event'] == 'tag' and r['source'] == 'ready' and r['head'] == '$HEAD_A', r
assert r['task'] == 't1' and r['project'] == 'shop' and r['pr'] == '$URL' and r['policy'] == 'shadow', r
assert r['change'].startswith('sha256:') and r['rules'].startswith('sha256:') and r['categories'] == ['migration'], r" \
    || fail "the tag row must bind the verdict to the exact head and change: $row"
  [ "$(python3 -c 'import os,stat,sys; print(oct(stat.S_IMODE(os.stat(sys.argv[1]).st_mode)))' "$home/data/auto-merge.jsonl")" = 0o600 ] \
    || fail "the shadow record must be private"
  pass "tag records the verdict for the exact head it read"
}

test_tag_unreadable_change_is_unknown() {
  local home out
  home=$(new_home unreadable)
  printf '{"schemaVersion": 1, "defaultMode": "shadow"}\n' > "$home/config/auto-merge.json"
  task "$home" t1 shop no-mistakes
  printf '%s\n%s\n' "$HEAD_A" "$HEAD_B" > "$home/forge/8.heads"
  printf '%s\n' "$HEAD_B" > "$home/forge/8.head"
  files "$home" 8 "$CLEAN_FILES"
  out=$(am "$home" tag t1) || fail "a moving head must still record a tag: $out"
  assert_contains "$out" "unknown shop $URL (read)" "a head that moves while read is never safe"
  files "$home" 8 '[{"filename":"src/big.ts","status":"modified","additions":4000,"deletions":0}]'
  out=$(am "$home" tag t1) || fail "a truncated file must still record a tag: $out"
  assert_contains "$out" "unknown shop $URL (read)" "a file too large to read is never safe"
  files "$home" 8 '[{"filename":"assets/logo.png","status":"added","additions":0,"deletions":0,"sha":"1111111111111111111111111111111111111111"}]'
  out=$(am "$home" tag t1) || fail "a binary file must record a tag: $out"
  assert_contains "$out" "would-auto-merge shop $URL" "a binary file outside the deny list reads in full"
  pass "an incomplete or moving read records unknown, never safe"
}

test_check_and_review() {
  local home out rc report
  home=$(new_home check)
  printf '{"schemaVersion": 1, "defaultMode": "shadow"}\n' > "$home/config/auto-merge.json"
  task "$home" t1 shop no-mistakes
  printf '%s\n' "$HEAD_A" > "$home/forge/8.head"
  files "$home" 8 "$CLEAN_FILES"
  am "$home" check t1 "$URL" "$HEAD_A" >/dev/null; rc=$?
  expect_code 1 "$rc" "a no-mistakes head never reported ready has no review"
  am "$home" tag t1 >/dev/null || fail "ready tag failed"
  out=$(am "$home" check t1 "$URL" "$HEAD_A"); rc=$?
  expect_code 0 "$rc" "the ready head passes the exact-head check: $out"
  am "$home" check t1 "$URL" "$HEAD_B" >/dev/null; rc=$?
  expect_code 1 "$rc" "a head other than the live one is refused"
  out=$(am "$home" check t1 https://github.com/o/r/pull/9 "$HEAD_A" 2>&1); rc=$?
  expect_code 1 "$rc" "check is bound to the task's own PR"

  task "$home" t2 shop direct-PR off 9
  printf '%s\n' "$HEAD_B" > "$home/forge/9.head"
  files "$home" 9 "$CLEAN_FILES"
  am "$home" tag t2 >/dev/null || fail "ready tag failed"
  am "$home" check t2 https://github.com/o/r/pull/9 "$HEAD_B" >/dev/null; rc=$?
  expect_code 1 "$rc" "direct-PR work needs a recorded separate review"
  report="$home/review.md"
  printf 'No findings.\n' > "$report"
  out=$(am "$home" review t2 "$HEAD_B" clean "$report") || fail "review failed: $out"
  assert_contains "$out" "would-auto-merge shop" "a clean review re-tags the head"
  am "$home" check t2 https://github.com/o/r/pull/9 "$HEAD_B" >/dev/null; rc=$?
  expect_code 0 "$rc" "a clean separate review satisfies the gate for that exact head"
  am "$home" review t1 "$HEAD_A" clean "$report" >/dev/null 2>&1; rc=$?
  expect_code 1 "$rc" "a separate review is only for direct-PR work"
  am "$home" review t2 "$HEAD_B" clean "$home/missing.md" >/dev/null 2>&1; rc=$?
  expect_code 1 "$rc" "a review needs its report"
  pass "check reads one exact head, and a recorded separate review opens the gate for direct-PR work"
}

test_pr_registration_and_outcome_hooks() {
  local home out
  home=$(new_home hooks)
  mkdir -p "$home/root/bin"
  printf '#!/bin/sh\nexit 0\n' > "$home/root/bin/fm-guard.sh"
  chmod +x "$home/root/bin/fm-guard.sh"
  printf '{"schemaVersion": 1, "defaultMode": "shadow"}\n' > "$home/config/auto-merge.json"
  task "$home" t1 shop no-mistakes
  sed -i.bak '/^pr=/d' "$home/state/t1.meta" && rm -f "$home/state/t1.meta.bak"
  printf '%s\n' "$HEAD_A" > "$home/forge/8.head"
  files "$home" 8 "$MIGRATION_FILES"
  out=$(PATH="$home/fakebin:$PATH" FORGE="$home/forge" GH_TOKEN=fixture-token FM_HOME="$home" \
    FM_ROOT_OVERRIDE="$home/root" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_CONFIG_OVERRIDE="$home/config" FM_GITHUB_CACHE_DIR="$home/github-cache" \
    "$ROOT/bin/fm-pr-check.sh" t1 "$URL" 2>&1) || fail "PR registration failed: $out"
  assert_not_contains "$out" "needs-you" "registration keeps the shadow tag out of the captain's view"
  assert_equals "tag needs-you ready" "$(ledger_events "$home")" "registration records one ready tag"

  out=$(PATH="$home/fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" bash -c '
      . "$1/bin/fm-merge-outcome-lib.sh"
      fm_merge_outcome_report "$2" "$2/state" t1 "$3" self attended
      fm_merge_outcome_report "$2" "$2/state" t1 "$3" poll external' _ "$ROOT" "$home" "$URL" 2>&1) \
    || fail "outcome report failed: $out"
  assert_equals "tag needs-you ready
landed attended " "$(ledger_events "$home")" "a published merge records who landed it, once"
  pass "PR registration and merge outcome write the shadow record without changing what the captain sees"
}

test_secondmate_records_in_root_home() {
  local parent child out
  parent=$(new_home parent)
  child=$(new_home child)
  printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$parent" > "$child/.fm-secondmate-parent"
  printf '{"schemaVersion": 1, "defaultMode": "shadow"}\n' > "$parent/config/auto-merge.json"
  task "$child" t1 shop no-mistakes
  printf '%s\n' "$HEAD_A" > "$child/forge/8.head"
  files "$child" 8 "$CLEAN_FILES"
  out=$(PATH="$child/fakebin:$PATH" FORGE="$child/forge" GH_TOKEN=fixture-token FM_HOME="$child" \
    FM_STATE_OVERRIDE="$child/state" FM_GITHUB_CACHE_DIR="$child/github-cache" "$AM" tag t1) \
    || fail "a secondmate's tag failed: $out"
  assert_present "$parent/data/auto-merge.jsonl" "a secondmate records in the root home"
  assert_absent "$child/data/auto-merge.jsonl" "a secondmate keeps no record of its own"
  pass "every local home reads one config and writes one record in the root home"
}

# --- the comparison --------------------------------------------------------------

row() {  # <home> <json>
  printf '%s\n' "$2" >> "$1/data/auto-merge.jsonl"
}

test_compare_and_board() {
  local home n out digest_a digest_b board
  home=$(new_home compare)
  printf '{"schemaVersion": 1, "defaultMode": "shadow"}\n' > "$home/config/auto-merge.json"
  task "$home" t1 shop no-mistakes
  printf '%s\n' "$HEAD_A" > "$home/forge/8.head"
  files "$home" 8 "$CLEAN_FILES"
  am "$home" tag t1 >/dev/null || fail "tag failed"
  digest_a=$(python3 -c 'import json,sys; print(json.loads(open(sys.argv[1]).readline())["change"])' "$home/data/auto-merge.jsonl")
  files "$home" 8 "$MIGRATION_FILES"
  am "$home" tag t1 >/dev/null || fail "tag failed"
  digest_b=$(python3 -c 'import json,sys; print(json.loads(open(sys.argv[1]).readlines()[-1])["change"])' "$home/data/auto-merge.jsonl")
  : > "$home/data/auto-merge.jsonl"
  # shop: five safe changes landed as shown, one safe change he changed first,
  # one ask he landed unchanged, one ask he turned down, one standing-yolo
  # landing, and one still open. notes: a single matched call.
  for n in 11 12 13 14 15; do
    row "$home" "{\"v\":1,\"event\":\"tag\",\"at\":100,\"task\":\"s$n\",\"project\":\"shop\",\"pr\":\"https://github.com/o/r/pull/$n\",\"source\":\"ready\",\"head\":\"$HEAD_A\",\"change\":\"$digest_a\",\"verdict\":\"would-auto-merge\",\"categories\":[],\"gates\":[],\"yolo\":\"off\"}"
    row "$home" "{\"v\":1,\"event\":\"landed\",\"at\":200,\"task\":\"s$n\",\"project\":\"shop\",\"pr\":\"https://github.com/o/r/pull/$n\",\"authority\":\"attended\",\"yolo\":\"off\"}"
    printf 'MERGED\n' > "$home/forge/$n.state"
    files "$home" "$n" "$CLEAN_FILES"
  done
  row "$home" "{\"v\":1,\"event\":\"tag\",\"at\":100,\"task\":\"s16\",\"project\":\"shop\",\"pr\":\"https://github.com/o/r/pull/16\",\"source\":\"ready\",\"head\":\"$HEAD_A\",\"change\":\"$digest_a\",\"verdict\":\"would-auto-merge\",\"categories\":[],\"gates\":[],\"yolo\":\"off\"}"
  printf 'MERGED\n' > "$home/forge/16.state"
  files "$home" 16 "$MIGRATION_FILES"
  row "$home" "{\"v\":1,\"event\":\"tag\",\"at\":100,\"task\":\"s17\",\"project\":\"shop\",\"pr\":\"https://github.com/o/r/pull/17\",\"source\":\"ready\",\"head\":\"$HEAD_A\",\"change\":\"$digest_b\",\"verdict\":\"needs-you\",\"categories\":[\"migration\"],\"gates\":[\"deny\"],\"yolo\":\"off\"}"
  printf 'MERGED\n' > "$home/forge/17.state"
  files "$home" 17 "$MIGRATION_FILES"
  row "$home" "{\"v\":1,\"event\":\"tag\",\"at\":100,\"task\":\"s18\",\"project\":\"shop\",\"pr\":\"https://github.com/o/r/pull/18\",\"source\":\"ready\",\"head\":\"$HEAD_A\",\"change\":\"$digest_b\",\"verdict\":\"needs-you\",\"categories\":[\"money\"],\"gates\":[\"deny\"],\"yolo\":\"off\"}"
  printf 'CLOSED\n' > "$home/forge/18.state"
  row "$home" "{\"v\":1,\"event\":\"tag\",\"at\":100,\"task\":\"s19\",\"project\":\"shop\",\"pr\":\"https://github.com/o/r/pull/19\",\"source\":\"ready\",\"head\":\"$HEAD_A\",\"change\":\"$digest_a\",\"verdict\":\"would-auto-merge\",\"categories\":[],\"gates\":[],\"yolo\":\"on\"}"
  printf 'MERGED\n' > "$home/forge/19.state"
  files "$home" 19 "$CLEAN_FILES"
  row "$home" "{\"v\":1,\"event\":\"tag\",\"at\":100,\"task\":\"s20\",\"project\":\"shop\",\"pr\":\"https://github.com/o/r/pull/20\",\"source\":\"ready\",\"head\":\"$HEAD_A\",\"change\":\"$digest_a\",\"verdict\":\"would-auto-merge\",\"categories\":[],\"gates\":[],\"yolo\":\"off\"}"
  row "$home" "{\"v\":1,\"event\":\"tag\",\"at\":100,\"task\":\"n1\",\"project\":\"notes\",\"pr\":\"https://github.com/o/r/pull/21\",\"source\":\"ready\",\"head\":\"$HEAD_A\",\"change\":\"$digest_a\",\"verdict\":\"would-auto-merge\",\"categories\":[],\"gates\":[],\"yolo\":\"off\"}"
  printf 'MERGED\n' > "$home/forge/21.state"
  files "$home" 21 "$CLEAN_FILES"
  for n in 16 17 18 19 20 21; do printf '%s\n' "$HEAD_A" > "$home/forge/$n.head"; done
  for n in 11 12 13 14 15; do printf '%s\n' "$HEAD_A" > "$home/forge/$n.head"; done
  printf 'not json\n' >> "$home/data/auto-merge.jsonl"

  out=$(am "$home" compare) || fail "compare failed: $out"
  printf '%s' "$out" | python3 -c 'import json,sys; d=json.load(sys.stdin)
s = {p["project"]: p for p in d["projects"]}
shop, notes = s["shop"], s["notes"]
assert (shop["decided"], shop["matched"], shop["missed"], shop["extraAsks"]) == (8, 6, 1, 1), shop
assert (shop["firstmateCalls"], shop["open"], shop["recommend"]) == (1, 1, "no"), shop
assert shop["askCategories"] == {"migration": 1}, shop
assert (notes["decided"], notes["matched"], notes["recommend"]) == (1, 1, "no"), notes
assert d["unreadableRows"] == 1, d
m = {c["pr"].rsplit("/", 1)[-1]: c["match"] for c in d["changes"]}
assert m["16"] == "missed" and m["17"] == "extra-ask" and m["18"] == "matched-asked", m
assert m["19"] == "firstmate-call" and m["20"] == "open" and m["11"] == "matched-safe", m' \
    || fail "compare must join each tag with the captain's own call: $out"

  board="$home/board"
  am "$home" board "$board" >/dev/null || fail "board payload failed"
  python3 -c 'import json,sys; p=json.load(open(sys.argv[1]))
q = p["plans"][0]["questions"]
assert p["schema"] == "fm-plan-board.v3" and len(q) == 2, q
assert all(x["requires_explicit"] == ["merge"] and x["recommended"] == "no" for x in q), q' "$board/payload.json" || fail "the board asks one yes-or-no merge question per project"
  "$ROOT/bin/fm-plan-board.sh" build "$board/payload.json" "$board/board.html" >/dev/null 2>"$board/build.err" \
    || fail "the comparison board must pass the board builder and its lint: $(cat "$board/build.err")"
  "$ROOT/bin/fm-plan-board.sh" lint "$board/board.html" >/dev/null 2>&1 || fail "the built board must pass lint"

  : > "$home/data/auto-merge.jsonl"
  am "$home" board "$home/empty" >/dev/null 2>&1 && fail "an empty comparison must not build a board"
  pass "compare joins tags with the captain's calls, and the board builder emits a lint-clean decision board"
}

test_deny_categories
test_review_gate
test_project_additions_and_refusals
test_tag_off_is_silent
test_tag_records_exact_head
test_tag_unreadable_change_is_unknown
test_check_and_review
test_pr_registration_and_outcome_hooks
test_secondmate_records_in_root_home
test_compare_and_board
