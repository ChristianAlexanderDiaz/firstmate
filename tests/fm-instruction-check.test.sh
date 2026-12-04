#!/usr/bin/env bash
# Behavior tests for bin/fm-instruction-check.sh: the repository's own instruction
# surface passes, and each rule (budget, frontmatter, triggers, pointers, style)
# refuses a fixture tree that breaks it and accepts the repaired tree.
# shellcheck disable=SC2016 # Backticks in fixtures and expected messages are literal Markdown.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

CHECK="$ROOT/bin/fm-instruction-check.sh"
TMP_ROOT=$(fm_test_tmproot fm-instruction-check) || fail "could not create a fixture root"

# write_skill <tree> <name> <user-invocable> <description> [body]
write_skill() {
  local tree=$1 name=$2 invocable=$3 description=$4 body=${5:-Body.}
  mkdir -p "$tree/.agents/skills/$name"
  printf '%s\n' '---' "name: $name" "description: $description" "user-invocable: $invocable" \
    'metadata:' '  internal: true' '---' '' "# $name" '' "$body" \
    > "$tree/.agents/skills/$name/SKILL.md"
}

# new_tree <name>: a valid tree whose always-loaded contract is exactly ten words.
new_tree() {
  local tree="$TMP_ROOT/$1"
  mkdir -p "$tree/bin"
  printf '%s\n' '# Contract' '' 'Load `alpha` before spawning.' > "$tree/AGENTS.md"
  write_skill "$tree" alpha false 'One two three four.'
  printf '%s\n' "$tree"
}

expect_failure() {  # <expected text> <command...>
  local expected=$1 out rc
  shift
  out=$("$@" 2>&1)
  rc=$?
  expect_code 1 "$rc" "expected a refusal containing '$expected'"
  assert_contains "$out" "$expected" "refusal did not explain itself"
}

expect_pass() {  # <label> <command...>
  local label=$1 out
  shift
  out=$("$@" 2>&1) || fail "$label: $out"
  assert_contains "$out" 'fm-instruction-check: ok ' "$label did not report success"
}

test_repository_passes() {
  local out
  out=$("$CHECK") || fail "the repository instruction surface failed its own check"
  assert_contains "$out" 'fm-instruction-check: ok words=' "check did not report the measured word count"
  assert_contains "$out" ' limit=9000 ' "check did not report the default ceiling"
  pass "the repository instruction surface is inside its budget and structurally sound"
}

test_budget_counts_agents_and_descriptions() {
  local tree out
  tree=$(new_tree budget)
  out=$("$CHECK" --root "$tree" --max-words 10) || fail "a contract at the ceiling was refused: $out"
  assert_contains "$out" 'words=10 limit=10 ' "ten always-loaded words were not counted as ten"
  expect_failure 'budget: AGENTS.md: the always-loaded contract is 10 words, over the 9-word ceiling' \
    "$CHECK" --root "$tree" --max-words 9

  mkdir -p "$tree/.agents/skills/folded"
  printf '%s\n' '---' 'name: folded' 'description: >-' '  five six seven' '  eight nine ten' \
    'user-invocable: true' 'metadata:' '  internal: true' '---' '' '# folded' '' 'Body words never count.' \
    > "$tree/.agents/skills/folded/SKILL.md"
  out=$("$CHECK" --root "$tree") || fail "a folded description was refused: $out"
  assert_contains "$out" 'words=16 limit=9000 ' "a folded description did not count each word once"

  rm -f "$tree/AGENTS.md"
  expect_failure 'budget: AGENTS.md: missing' "$CHECK" --root "$tree"
  pass "the budget counts AGENTS.md plus every description and refuses a tree over the ceiling"
}

test_frontmatter_contract() {
  local tree
  tree=$(new_tree frontmatter)
  sed -i.bak 's/^name: alpha$/name: other/' "$tree/.agents/skills/alpha/SKILL.md"
  expect_failure "frontmatter: .agents/skills/alpha/SKILL.md: name 'other' is not the directory name 'alpha'" \
    "$CHECK" --root "$tree"
  write_skill "$tree" alpha maybe 'One two three four.'
  expect_failure 'user-invocable must be true or false' "$CHECK" --root "$tree"
  write_skill "$tree" alpha false ''
  expect_failure 'description is empty' "$CHECK" --root "$tree"
  printf '%s\n' '---' 'name: alpha' 'description: One two three four.' 'user-invocable: false' '---' '' '# alpha' \
    > "$tree/.agents/skills/alpha/SKILL.md"
  expect_failure 'metadata.internal must be true' "$CHECK" --root "$tree"
  printf '%s\n' '# alpha' '' 'No front matter here.' > "$tree/.agents/skills/alpha/SKILL.md"
  expect_failure 'no front matter block' "$CHECK" --root "$tree"
  rm -f "$tree/.agents/skills/alpha/SKILL.md.bak"
  pass "a skill whose front matter breaks the contract is refused by name"
}

test_triggers_need_a_reachable_owner() {
  local tree
  tree=$(new_tree triggers)
  write_skill "$tree" beta false 'Five six.'
  expect_failure 'triggers: .agents/skills/beta/SKILL.md: nothing reachable names `beta`' "$CHECK" --root "$tree"

  write_skill "$tree" agent-skill-trigger-index true 'Seven.' 'The index lists `beta`.'
  expect_failure 'nothing reachable names `beta`' "$CHECK" --root "$tree"

  write_skill "$tree" alpha false 'One two three four.' 'Load `beta` when the fleet is empty.'
  expect_pass "a skill named by a reachable skill" "$CHECK" --root "$tree"

  write_skill "$tree" gamma true 'Eight.'
  expect_pass "a user-invocable skill nothing names" "$CHECK" --root "$tree"
  pass "an agent-only skill must be named by AGENTS.md or by a reachable skill, never only by the audit index"
}

test_pointers_must_exist() {
  local tree
  tree=$(new_tree pointers)
  printf '%s\n' 'Run `bin/fm-absent.sh` first.' >> "$tree/AGENTS.md"
  expect_failure 'pointers: AGENTS.md:4: `bin/fm-absent.sh` does not exist' "$CHECK" --root "$tree"
  : > "$tree/bin/fm-absent.sh"
  printf '%s\n' 'A placeholder such as `bin/fm-<name>.sh` is not a path.' >> "$tree/AGENTS.md"
  expect_pass "an existing script pointer beside a placeholder" "$CHECK" --root "$tree"
  printf '%s\n' 'Read `.agents/skills/alpha/missing.md` next.' >> "$tree/.agents/skills/alpha/SKILL.md"
  expect_failure 'pointers: .agents/skills/alpha/SKILL.md:12: `.agents/skills/alpha/missing.md` does not exist' \
    "$CHECK" --root "$tree"
  : > "$tree/.agents/skills/alpha/missing.md"
  printf '%s\n' 'The owner is `docs/owner.md`, and `tests/<subject>.test.sh` is a pattern.' >> "$tree/AGENTS.md"
  expect_failure 'pointers: AGENTS.md:6: `docs/owner.md` does not exist' "$CHECK" --root "$tree"
  mkdir -p "$tree/docs" && : > "$tree/docs/owner.md"
  expect_pass "existing script, skill, and documentation pointers" "$CHECK" --root "$tree"
  pass "a backticked repository path that does not exist is refused where it is written"
}

test_markdown_style() {
  local tree notes em_dash=$'\xe2\x80\x94'
  tree=$(new_tree style)
  notes="$tree/docs/notes.md"
  mkdir -p "$tree/docs"
  cat > "$notes" <<'MD'
---
description: Front matter may hold two sentences. It is not prose.
---

# A heading. With two parts

One sentence stays on its own line.
An abbreviation, e.g. This one, is not a sentence end.

| Cell one. Cell two. | ok |

```sh
echo "First. Second."
```

> A quoted line. It keeps its shape.
MD
  printf '%s\n' '' '```' "A dash $em_dash inside a fence." '```' "Inline \`code $em_dash span\` is not prose." >> "$notes"
  expect_pass "prose that follows the style beside exempt blocks" "$CHECK" --root "$tree"

  printf '%s\n' 'First sentence. Second sentence.' >> "$notes"
  expect_failure 'style: docs/notes.md:22: more than one sentence on the line' "$CHECK" --root "$tree"
  sed -i.bak '$d' "$notes"
  printf '%s\n' '- A list item ends with `code`. `Another` sentence follows.' >> "$notes"
  expect_failure 'style: docs/notes.md:22: more than one sentence on the line' "$CHECK" --root "$tree"
  sed -i.bak '$d' "$notes"
  printf '%s\n' "A dash that is too long $em_dash here." >> "$notes"
  expect_failure 'style: docs/notes.md:22: em dash' "$CHECK" --root "$tree"
  rm -f "$notes.bak"
  pass "Markdown prose holds one sentence per line and no em dash, and non-prose blocks are left alone"
}

test_usage_errors() {
  local rc
  "$CHECK" --no-such-flag >/dev/null 2>&1
  rc=$?
  expect_code 2 "$rc" "an unknown flag"
  "$CHECK" --root "$TMP_ROOT/absent" >/dev/null 2>&1
  rc=$?
  expect_code 2 "$rc" "a root that is not a directory"
  pass "usage errors exit 2"
}

test_repository_passes
test_budget_counts_agents_and_descriptions
test_frontmatter_contract
test_triggers_need_a_reachable_owner
test_pointers_must_exist
test_markdown_style
test_usage_errors
