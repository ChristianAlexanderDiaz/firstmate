#!/usr/bin/env bash
# Behavior tests for bin/fm-bearings-board.sh: fail-closed payload validation,
# slot-injection round-trip through the built page, bind-before-arm, and
# idempotent re-arm of the stable board source.
set -u

# shellcheck source=tests/lib.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

BOARD="$ROOT/bin/fm-bearings-board.sh"
TMP_ROOT=$(fm_test_tmproot fm-bearings-board)
# Every build here arms a real detached listener, and the shipped three-second
# confirmation window is too short for a busy host: the arm then fails with
# "listener is not running" although nothing is wrong. The wait ends the moment
# the listener is live, so a generous window only removes that dependence.
export FM_PROCEVENT_LAUNCH_CONFIRM_SECONDS=30

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }

# A lavish-axi stub that reproduces the shapes verified against the real
# lavish-axi 0.1.61, because the build's liveness verdict is read from what the
# vendor emits. The load-bearing shape is the refusal: opening a session the
# captain ended from the browser EXITS 0 while reporting `status: user-ended`,
# and that session is absent from the server's listing. `--reopen` restores it.
# Markers under lavish-state drive the fixture: `user-ended` makes the next
# plain open refuse, and `refuse-reopen` makes even --reopen leave it dead.
make_home() {  # <name>
  local home="$TMP_ROOT/$1" fakebin
  # Registered with tests/lib.sh, not with a shell array: make_home is called
  # inside a command substitution, so an array append here never reaches the
  # caller and every listener this suite started used to survive the run.
  fm_test_track_procevent_home "$home" "$home/procevent-claims"
  mkdir -p "$home/state" "$home/data" "$home/lavish-state"
  fakebin=$(fm_fakebin "$home")
  cat > "$fakebin/lavish-axi" <<'SH'
#!/usr/bin/env bash
set -u
state=${LAVISH_FAKE_STATE:?}
emit() {  # <canonical-file> <status>
  printf 'session:\n'
  printf '  file: %s\n' "$1"
  printf '  url: "http://127.0.0.1:4387/session/0123456789abcdef"\n'
  printf '  status: %s\n' "$2"
}
case "${1-}" in
  --version) printf '0.1.61\n'; exit 0 ;;
  poll)
    # A real blocking listener: it returns only when the trigger appears, so a
    # live owner in these tests is a live process rather than a timing artifact.
    # Both waits are bounded, so a listener that escapes its test cannot keep
    # spawning processes for as long as the host stays up.
    limit=${FM_TEST_STUB_MAX_BLOCK_SECONDS:-120}
    while [ ! -e "$state/poll-trigger" ]; do
      [ "$SECONDS" -lt "$limit" ] || exit 75
      sleep 0.05
    done
    printf 'session:\n  status: ended\n'
    if [ -e "$state/hold-after-terminal" ]; then
      : > "$state/terminal-emitted"
      while [ -e "$state/hold-after-terminal" ]; do
        [ "$SECONDS" -lt "$limit" ] || exit 75
        sleep 0.05
      done
    fi
    exit 0
    ;;
  '')
    if [ -e "$state/end-before-next-list" ]; then
      : > "$state/open"
      rm -f "$state/end-before-next-list"
    fi
    printf 'sessions[1]{file,status,url,pending_prompts}:\n'
    if [ -s "$state/open" ]; then
      while IFS= read -r listed; do
        [ -n "$listed" ] || continue
        printf '  %s,open,"http://127.0.0.1:4387/session/0123456789abcdef",0\n' "$listed"
      done < "$state/open"
    fi
    exit 0
    ;;
  end)
    [ ! -e "$state/fail-end" ] || exit 1
    printf 'end\n' >> "$state/ends"
    : > "$state/open"; printf 'session:\n  status: ended\n'; exit 0 ;;
esac
file=$1
shift
reopen=0
for arg in "$@"; do [ "$arg" != --reopen ] || reopen=1; done
real=$(cd "$(dirname "$file")" && pwd -P)/$(basename "$file")
if [ -e "$state/user-ended" ] && [ "$reopen" = 0 ]; then
  emit "$real" user-ended
  exit 0
fi
if [ -e "$state/refuse-reopen" ]; then
  emit "$real" user-ended
  exit 0
fi
rm -f -- "$state/user-ended"
printf '%s\n' "$real" > "$state/open"
jq -n --arg file "$real" \
  '{sessions:{"0123456789abcdef":{file:$file,url:"http://127.0.0.1:4387/session/0123456789abcdef"}}}' \
  > "$state/state.json"
emit "$real" opened
exit 0
SH
  chmod +x "$fakebin/lavish-axi"
  printf '%s\n' "$home"
}

end_session_as_captain() { : > "$1/lavish-state/user-ended"; : > "$1/lavish-state/open"; }

run_board() {  # <home> <args...>
  local home=$1
  shift
  PATH="$home/fakebin:$PATH" FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_PROCEVENT_CLAIM_ROOT="$home/procevent-claims" \
    LAVISH_FAKE_STATE="$home/lavish-state" LAVISH_AXI_STATE_DIR="$home/lavish-state" \
    "$BOARD" "$@"
}

run_procevent() {  # <home> <command args...>
  local home=$1
  shift
  PATH="$home/fakebin:$PATH" FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_PROCEVENT_CLAIM_ROOT="$home/procevent-claims" \
    LAVISH_AXI_STATE_DIR="$home/lavish-state" \
    "$ROOT/bin/fm-procevent.sh" "$@"
}

run_decisions() {  # <home> <command args...>
  local home=$1
  shift
  PATH="$home/fakebin:$PATH" FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    LAVISH_FAKE_STATE="$home/lavish-state" LAVISH_AXI_STATE_DIR="$home/lavish-state" \
    "$ROOT/bin/fm-decision-hold.sh" "$@"
}

# A realistic payload: a cross-origin full-identity decision key past the old
# 64-char cap, a merge card, a dispatchable charted row, and a string that
# tries to terminate the data block early.
write_valid_payload() {  # <path>
  cat > "$1" <<'EOF'
{
  "schema": "fm-bearings-board.v1",
  "home": "test-home",
  "generated": "2026-08-19T00:00Z",
  "prs_live": false,
  "captains_call": [
    {
      "key": "sample-instruction-layer-refinement-review-decision-perishable-first-admission-choice",
      "type": "decision",
      "repo": "sample",
      "title": "Perishable-first admission",
      "about": "A payload string that tries to break out: </script><b>x</b>",
      "decide": "Adopt it?",
      "options": [
        { "value": "yes", "label": "Adopt", "hint": "recommended" },
        { "value": "no", "label": "Keep current" }
      ],
      "allow_freeform": true
    },
    {
      "key": "merge.sample-task",
      "type": "merge",
      "repo": "sample",
      "title": "Merge: sample change",
      "detail": "validation green",
      "task_id": "sample-task",
      "pr_url": "https://github.com/example/sample/pull/1",
      "checks": "green",
      "risk": "low",
      "options": [
        { "value": "merge", "label": "Merge now" },
        { "value": "hold", "label": "Not yet" }
      ],
      "allow_freeform": true
    }
  ],
  "underway": [],
  "landed": [],
  "charted": [
    { "id": "sample-queued", "repo": "sample", "title": "Queued work", "reason": "", "dispatchable": true }
  ],
  "charted_more": 0
}
EOF
}

# Extract the injected payload back out of a built board page.
extract_payload() {  # <board-path>
  sed -n '/<script id="bearings-data" type="application\/json">/,/<\/script>/p' "$1" \
    | sed '1d;$d'
}

test_path_is_stable_and_home_scoped() {
  local home
  home=$(make_home path)
  [ "$(run_board "$home" path)" = "$home/.lavish/bearings-board.html" ] \
    || fail "the board path is not the stable home-scoped location"
  pass "path prints the stable home-scoped board location"
}

test_build_refuses_malformed_payloads_before_touching_the_board() {
  local home data board rc out
  home=$(make_home refusal)
  board="$home/.lavish/bearings-board.html"
  data="$home/payload.json"

  printf 'not json\n' > "$data"
  set +e; out=$(run_board "$home" build "$data" 2>&1); rc=$?; set -e
  [ "$rc" -ne 0 ] || fail "a non-JSON payload was accepted"
  assert_contains "$out" "not valid JSON" "the non-JSON refusal did not say why: $out"

  printf '{"schema":"fm-bearings-board.v2"}\n' > "$data"
  set +e; out=$(run_board "$home" build "$data" 2>&1); rc=$?; set -e
  [ "$rc" -ne 0 ] || fail "a wrong-schema payload was accepted"
  assert_contains "$out" "fm-bearings-board.v1" "the schema refusal did not name the contract: $out"

  write_valid_payload "$data"
  jq '.captains_call[0].key = (reduce range(129) as $i (""; . + "x"))' "$data" > "$data.tmp" \
    && mv "$data.tmp" "$data"
  set +e; out=$(run_board "$home" build "$data" 2>&1); rc=$?; set -e
  [ "$rc" -ne 0 ] || fail "a 129-char captains_call key was accepted"

  write_valid_payload "$data"
  jq 'del(.charted[0].dispatchable)' "$data" > "$data.tmp" && mv "$data.tmp" "$data"
  set +e; out=$(run_board "$home" build "$data" 2>&1); rc=$?; set -e
  [ "$rc" -ne 0 ] || fail "a charted row without a dispatchable boolean was accepted"

  write_valid_payload "$data"
  jq '.charted[0].kind = "alarm"' "$data" > "$data.tmp" && mv "$data.tmp" "$data"
  set +e; out=$(run_board "$home" build "$data" 2>&1); rc=$?; set -e
  [ "$rc" -ne 0 ] || fail "an unknown charted kind was accepted"

  write_valid_payload "$data"
  jq '.charted[0].kind = "warning"' "$data" > "$data.tmp" && mv "$data.tmp" "$data"
  set +e; out=$(run_board "$home" build "$data" 2>&1); rc=$?; set -e
  [ "$rc" -ne 0 ] || fail "a dispatchable warning row was accepted"

  write_valid_payload "$data"
  jq '.charted_warning_more = -1' "$data" > "$data.tmp" && mv "$data.tmp" "$data"
  set +e; out=$(run_board "$home" build "$data" 2>&1); rc=$?; set -e
  [ "$rc" -ne 0 ] || fail "a negative omitted-warning count was accepted"

  write_valid_payload "$data"
  jq '.captains_call[0].subject = {"artifact":"quota-axi","version":"0.1"}' "$data" > "$data.tmp" \
    && mv "$data.tmp" "$data"
  set +e; out=$(run_board "$home" build "$data" 2>&1); rc=$?; set -e
  [ "$rc" -ne 0 ] || fail "an invalid structured version subject was accepted"

  write_valid_payload "$data"
  jq '.captains_call[0].type = "verdict"' "$data" > "$data.tmp" && mv "$data.tmp" "$data"
  set +e; out=$(run_board "$home" build "$data" 2>&1); rc=$?; set -e
  [ "$rc" -ne 0 ] || fail "an unknown captains_call type was accepted"

  write_valid_payload "$data"
  jq 'del(.captains_call[0].options[0].value)' "$data" > "$data.tmp" && mv "$data.tmp" "$data"
  set +e; out=$(run_board "$home" build "$data" 2>&1); rc=$?; set -e
  [ "$rc" -ne 0 ] || fail "a captains_call option without an answer value was accepted"

  write_valid_payload "$data"
  jq '.captains_call[0].options[0].label = ""' "$data" > "$data.tmp" && mv "$data.tmp" "$data"
  set +e; out=$(run_board "$home" build "$data" 2>&1); rc=$?; set -e
  [ "$rc" -ne 0 ] || fail "a captains_call option with an empty label was accepted"

  write_valid_payload "$data"
  jq 'del(.charted[0].repo)' "$data" > "$data.tmp" && mv "$data.tmp" "$data"
  set +e; out=$(run_board "$home" build "$data" 2>&1); rc=$?; set -e
  [ "$rc" -ne 0 ] || fail "a fleet row without an explicit repo marker was accepted"

  write_valid_payload "$data"
  jq '.underway = [{"id":"sample-task","repo":"sample","state":"working",
    "kind":"ship","doing":"implementing"}]' "$data" > "$data.tmp" && mv "$data.tmp" "$data"
  set +e; out=$(run_board "$home" build "$data" 2>&1); rc=$?; set -e
  [ "$rc" -ne 0 ] || fail "an underway row without an explicit name marker was accepted"

  for invalid_filed in "last Tuesday" "2026-13-01" "2026-08-14T99:30:00Z" "2026-02-29"; do
    write_valid_payload "$data"
    jq --arg filed "$invalid_filed" '.charted[0].filed = $filed' "$data" > "$data.tmp" \
      && mv "$data.tmp" "$data"
    set +e; out=$(run_board "$home" build "$data" 2>&1); rc=$?; set -e
    [ "$rc" -ne 0 ] || fail "an invalid filed date was accepted: $invalid_filed"
  done

  write_valid_payload "$data"
  jq '.captains_call[0].allow_freeform = "yes"' "$data" > "$data.tmp" && mv "$data.tmp" "$data"
  set +e; out=$(run_board "$home" build "$data" 2>&1); rc=$?; set -e
  [ "$rc" -ne 0 ] || fail "a non-boolean renderer field was accepted"

  write_valid_payload "$data"
  jq '.captains_call[0].options = [] | .captains_call[0].allow_freeform = false' "$data" > "$data.tmp" \
    && mv "$data.tmp" "$data"
  set +e; out=$(run_board "$home" build "$data" 2>&1); rc=$?; set -e
  [ "$rc" -ne 0 ] || fail "an unanswerable captains_call item was accepted"

  write_valid_payload "$data"
  jq '.captains_call[1].pr_url = "javascript:alert(1)"' "$data" > "$data.tmp" && mv "$data.tmp" "$data"
  set +e; out=$(run_board "$home" build "$data" 2>&1); rc=$?; set -e
  [ "$rc" -ne 0 ] || fail "a non-HTTPS Captain’s Call PR URL was accepted"

  write_valid_payload "$data"
  jq '.landed = [{
    "id": "sample-landed",
    "repo": "sample",
    "what": "Landed work",
    "owner": "firstmate",
    "pr_url": "data:text/html,unsafe"
  }]' "$data" > "$data.tmp" && mv "$data.tmp" "$data"
  set +e; out=$(run_board "$home" build "$data" 2>&1); rc=$?; set -e
  [ "$rc" -ne 0 ] || fail "a non-HTTPS Landed PR URL was accepted"

  assert_absent "$board" "a refused payload still produced a board"
  pass "build refuses malformed payloads before touching the board"
}

test_build_injects_binds_then_arms() {
  local home data board out sid
  home=$(make_home build)
  data="$home/payload.json"
  board="$home/.lavish/bearings-board.html"
  write_valid_payload "$data"

  out=$(run_board "$home" build "$data") || fail "a valid payload did not build"
  assert_contains "$out" "board: $board" "build did not report the board path: $out"
  assert_contains "$out" "served: $board" "build did not establish the Lavish session: $out"
  assert_contains "$out" "bound: " "build did not report the answer binding: $out"
  assert_contains "$out" "armed: " "the first build did not arm the board source: $out"
  assert_present "$board" "build reported success without a board"

  # Round-trip: apart from the reconcile choice the build adds to every
  # decision card, the payload extracted from the built page is the same JSON
  # document, and the escaped </script> string can no longer terminate the
  # data block.
  extract_payload "$board" | jq -S . > "$home/extracted.json" \
    || fail "the built board does not carry parseable payload JSON"
  jq -S 'del(.completion_generation) | .captains_call = [.captains_call[]
      | .options = [.options[] | select(.value != "reconcile")]]' \
    "$home/extracted.json" > "$home/stripped.json"
  jq -S '.captains_call = [.captains_call[]
      | .options = [.options[] | select(.value != "reconcile")]]' \
    "$data" > "$home/expected.json"
  diff -u "$home/expected.json" "$home/stripped.json" >/dev/null \
    || fail "the injected payload does not round-trip to the input document"
  grep -qF '</script><b>' "$board" \
    && fail "a payload string embedded a live closing script tag in the page"
  grep -qxF '__FM_BEARINGS_BOARD_DATA__' "$board" \
    && fail "the data slot survived injection"

  sid=$(run_lavish_source_id "$home" "$board")
  assert_contains "$out" "bound: $sid" "the binding does not name the board source: $out"
  [ "$(run_decisions "$home" binding "$sid")" = "(any)" ] \
    || fail "the board source is not bound any-origin"
  run_procevent "$home" list | awk 'NR > 1 { print $1 }' | grep -Fxq "$sid" \
    || fail "the board source is not registered after build"
  pass "build injects the payload, binds any-origin, then arms the source"
}

test_registration_cannot_consume_before_any_origin_binding() {
  local home data origin key hold board sid show
  home=$(make_home order-proof)
  data="$home/payload.json"
  origin=order-proof-review
  key=captain-choice
  hold="$origin-decision-$key"
  board="$home/.lavish/bearings-board.html"

  fm_test_tasks_toml "$home/.tasks.toml"
  cat > "$home/data/backlog.md" <<'EOF'
## In flight

## Queued

## Done
EOF
  fm_write_meta "$home/state/$origin.meta" "project=$home/projects/sample" "kind=scout"
  run_decisions "$home" hold "$origin" "$key" \
    --title "Choose the order proof" --reason "captain choice pending" --repo sample >/dev/null \
    || fail "could not create the order-proof captain hold"

  write_valid_payload "$data"
  jq --arg hold "$hold" '.captains_call[0].key = $hold' "$data" > "$data.tmp" \
    && mv "$data.tmp" "$data"

  cat > "$home/fakebin/lavish-axi" <<'SH'
#!/usr/bin/env bash
if [ -z "${1:-}" ]; then
  printf 'sessions[1]{file,status,url,pending_prompts}:\n'
  [ ! -s "$FM_HOME/order-open" ] \
    || printf '  %s,open,"http://127.0.0.1/session/order",0\n' "$(cat "$FM_HOME/order-open")"
  exit 0
fi
if [ "${1:-}" != poll ]; then
  real=$(cd "$(dirname "$1")" && pwd -P)/$(basename "$1")
  printf '%s\n' "$real" > "$FM_HOME/order-open"
  mkdir -p "$LAVISH_AXI_STATE_DIR"
  jq -n --arg file "$real" \
    '{sessions:{"0123456789abcdef":{file:$file,url:"http://127.0.0.1:14387/session/0123456789abcdef"}}}' \
    > "$LAVISH_AXI_STATE_DIR/state.json"
  printf 'session:\n  status: opened\n'
  exit 0
fi
cat <<EOF
session:
  status: feedback
  session_ended: false
prompts[1]{uid,prompt,selector,tag,text}:
  "2","Order proof: yes\\n\\nContext data:\\n{\\n  \\"schema\\": \\"fm-bearings-answer.v1\\",\\n  \\"question\\": \\"$ORDER_PROOF_HOLD\\",\\n  \\"selection\\": \\"yes\\",\\n  \\"note\\": \\"\\"\\n}","form",choice,"Order proof: yes"
EOF
SH
  chmod +x "$home/fakebin/lavish-axi"

  ORDER_PROOF_HOLD="$hold" run_board "$home" build "$data" >/dev/null \
    || fail "the order-proof board build failed"

  # Arm starts the listener, which captures the answer and closes the hold on
  # its own schedule after build returns.
  for _ in $(seq 1 100); do
    show=$(cd "$home" && tasks-axi show "$hold" --full) \
      || fail "the order-proof captain hold disappeared"
    case "$show" in *"state: done"*) break ;; esac
    sleep 0.1
  done
  assert_contains "$show" "state: done" \
    "registration consumed its answer before the any-origin binding existed"
  assert_contains "$show" "Resolution mode: answered" \
    "the answer was not closed through the real keyed-answer intake"
  sid=$(run_lavish_source_id "$home" "$board")
  [ "$(run_decisions "$home" binding "$sid")" = "(any)" ] \
    || fail "the order-proof source did not retain its any-origin binding"
  pass "registration can consume answers only after any-origin binding exists"
}

test_build_does_not_bind_or_arm_when_session_start_fails() {
  local home data rc sid
  home=$(make_home serve-failure)
  data="$home/payload.json"
  write_valid_payload "$data"
  cat > "$home/fakebin/lavish-axi" <<'SH'
#!/usr/bin/env bash
exit 1
SH
  chmod +x "$home/fakebin/lavish-axi"

  set +e
  run_board "$home" build "$data" >/dev/null 2>&1
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "build continued after Lavish session establishment failed"
  sid=$(run_lavish_source_id "$home" "$home/.lavish/bearings-board.html")
  ! run_decisions "$home" binding "$sid" >/dev/null 2>&1 \
    || fail "build bound the board before its Lavish session existed"
  ! run_procevent "$home" list | awk 'NR > 1 { print $1 }' | grep -Fxq "$sid" \
    || fail "build armed the board before its Lavish session existed"
  pass "build establishes the Lavish session before binding and arming"
}

run_lavish_source_id() {  # <home> <artifact>
  local home=$1
  PATH="$home/fakebin:$PATH" FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_PROCEVENT_CLAIM_ROOT="$home/procevent-claims" \
    "$ROOT/bin/fm-procevent-lavish.sh" source-id "$2"
}

test_rebuild_is_idempotent_and_does_not_double_arm() {
  local home data board out records generation
  home=$(make_home rearm)
  data="$home/payload.json"
  board="$home/.lavish/bearings-board.html"
  write_valid_payload "$data"
  run_board "$home" build "$data" >/dev/null || fail "the first build failed"
  generation=$(extract_payload "$board" | jq -r .completion_generation)

  jq '.generated = "2026-08-19T01:00Z"' "$data" > "$data.tmp" && mv "$data.tmp" "$data"
  out=$(run_board "$home" build "$data") || fail "the rebuild failed"
  assert_contains "$out" "already-armed: " "the rebuild re-armed an already registered source: $out"
  extract_payload "$board" | jq -e '.generated == "2026-08-19T01:00Z"' >/dev/null \
    || fail "the rebuild did not refresh the board payload in place"
  records=$(find "$home/state/procevent" -name '*.source' | wc -l | tr -d ' ')
  [ "$records" = 1 ] || fail "rebuilding left $records source registrations instead of 1"
  [ "$(extract_payload "$board" | jq -r .completion_generation)" != "$generation" ] \
    || fail 'rebuilding reused its old completion version'
  pass "rebuild refreshes the board in place without double-arming"
}

test_build_refuses_a_template_without_exactly_one_slot() {
  local home data rc out
  home=$(make_home badslot)
  data="$home/payload.json"
  write_valid_payload "$data"
  printf '<html><body>no slot</body></html>\n' > "$home/broken-template.html"
  set +e
  out=$(FM_BEARINGS_BOARD_TEMPLATE="$home/broken-template.html" run_board "$home" build "$data" 2>&1)
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "a template with no data slot was accepted"
  assert_contains "$out" "data slot" "the slot refusal did not say why: $out"
  assert_absent "$home/.lavish/bearings-board.html" "a refused template still produced a board"
  pass "build refuses a template without exactly one data slot"
}

test_charted_kind_is_optional_and_accepts_both_values() {
  local home data
  home=$(make_home chartedkind)
  data="$home/payload.json"
  write_valid_payload "$data"
  jq '.charted = [
        {"id":"a","repo":"sample","title":"Queued","reason":"","dispatchable":true},
        {"id":"b","repo":"sample","title":"Queued too","reason":"gated","dispatchable":true,"kind":"queued"},
        {"id":"c","repo":"sample","title":"Integrity notice","reason":"main inventory","dispatchable":false,"kind":"warning"}
      ] | .charted_warning_more = 2' "$data" > "$data.tmp" && mv "$data.tmp" "$data"
  run_board "$home" build "$data" >/dev/null \
    || fail "an omitted, queued, and warning charted kind was refused"
  extract_payload "$home/.lavish/bearings-board.html" | jq -e '
    ([.charted[] | .kind // "queued"]) == ["queued", "queued", "warning"]
      and .charted_warning_more == 2
  ' >/dev/null || fail "the built board did not carry the charted kinds and omitted-warning count it was given"
  pass "charted kind is optional and accepts queued and warning"
}


# --- part 1: never arm a poll on an ended session ---------------------------

test_build_reopens_a_session_the_captain_ended() {
  local home data board out sid claim old_pid old_token new_pid new_token
  home=$(make_home ended-session)
  data="$home/payload.json"
  board="$home/.lavish/bearings-board.html"
  write_valid_payload "$data"
  run_board "$home" build "$data" >/dev/null || fail "the first build failed"
  sid=$(run_lavish_source_id "$home" "$board")
  claim="$home/procevent-claims/$sid.claim"
  old_pid=$(sed -n '2p' "$claim")
  old_token=$(sed -n '3p' "$claim")

  # The reported case: the captain ends the board from the browser, so opening
  # it again keeps the same session id, reports it ended, and EXITS 0. A build
  # that trusts the exit status arms a poll nothing can ever attach to.
  : > "$home/lavish-state/hold-after-terminal"
  : > "$home/lavish-state/poll-trigger"
  for _ in $(seq 1 100); do
    [ -e "$home/lavish-state/terminal-emitted" ] && break
    sleep 0.05
  done
  [ -e "$home/lavish-state/terminal-emitted" ] \
    || fail "the old listener did not receive its terminal result"
  rm -f "$home/lavish-state/poll-trigger"
  end_session_as_captain "$home"
  out=$(run_board "$home" build "$data") || fail "the rebuild refused a recoverable ended session"
  rm -f "$home/lavish-state/hold-after-terminal"
  assert_contains "$out" "session: reopened" \
    "the rebuild did not reopen the ended session: $out"
  [ ! -e "$home/lavish-state/user-ended" ] \
    || fail "the rebuild reported success while the session was still ended"
  new_pid=$(sed -n '2p' "$claim")
  new_token=$(sed -n '3p' "$claim")
  [ "$new_pid" != "$old_pid" ] || [ "$new_token" != "$old_token" ] \
    || fail "the rebuild accepted the pre-reopen source generation"
  [ "$(run_procevent "$home" list | awk -v id="$sid" 'NR > 1 && $1 == id { print $3 }')" = live ] \
    || fail "the reopened board has no live listener"
  pass "a board build reopens a session the captain ended instead of arming a dead one"
}

test_build_reopens_when_an_opened_session_ends_before_listing() {
  local home data out board sid
  home=$(make_home establish-list-race)
  data="$home/payload.json"
  board="$home/.lavish/bearings-board.html"
  write_valid_payload "$data"
  : > "$home/lavish-state/end-before-next-list"
  out=$(run_board "$home" build "$data") || fail "the raced session build failed: $out"
  assert_contains "$out" "session: reopened" \
    "the build trusted an opened response after the server no longer listed it: $out"
  sid=$(run_lavish_source_id "$home" "$board")
  [ -s "$home/lavish-state/open" ] || fail "the raced session was not live before arming"
  [ "$(run_procevent "$home" list | awk -v id="$sid" 'NR > 1 && $1 == id { print $3 }')" = live ] \
    || fail "the replacement session did not receive a live listener"
  pass "build reopens a session that ends between establish and listing"
}

test_build_refuses_to_arm_when_the_session_stays_ended() {
  local home data rc out sid
  home=$(make_home dead-session)
  data="$home/payload.json"
  write_valid_payload "$data"
  # An ended session that will not come back: the build must stop rather than
  # register a poll against it.
  : > "$home/lavish-state/refuse-reopen"
  set +e
  out=$(run_board "$home" build "$data" 2>&1)
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "build armed a poll on a session that stayed ended: $out"
  assert_contains "$out" "ended session" "the refusal did not say why: $out"
  sid=$(run_lavish_source_id "$home" "$home/.lavish/bearings-board.html")
  ! run_decisions "$home" binding "$sid" >/dev/null 2>&1 \
    || fail "build bound the board to a session that stayed ended"
  ! run_procevent "$home" list | awk 'NR > 1 { print $1 }' | grep -Fxq "$sid" \
    || fail "build armed the board against a session that stayed ended"
  pass "build refuses to arm a poll on a session that stays ended"
}

test_build_starts_a_listener_for_an_already_armed_board() {
  local home data board out sid claim
  home=$(make_home relisten)
  data="$home/payload.json"
  board="$home/.lavish/bearings-board.html"
  write_valid_payload "$data"
  run_board "$home" build "$data" >/dev/null || fail "the first build failed"
  sid=$(run_lavish_source_id "$home" "$board")

  # Registered is not listening: drop the listener the way a crashed generation
  # would, then rebuild. `already-armed` must not be the end of the story.
  claim="$home/procevent-claims/$sid.claim"
  assert_present "$claim" "the first build left no listener to lose"
  kill -KILL -"$(sed -n '2p' "$claim")" 2>/dev/null || true
  kill -KILL "$(sed -n '2p' "$claim")" 2>/dev/null || true
  sleep 1

  out=$(run_board "$home" build "$data") || fail "the rebuild failed"
  assert_contains "$out" "already-armed: $sid" "the rebuild re-registered the source: $out"
  [ "$(run_procevent "$home" list | awk -v id="$sid" 'NR > 1 && $1 == id { print $3 }')" = live ] \
    || fail "the rebuilt board is registered but nothing is listening"
  pass "a rebuild starts a listener when an already-armed board has none"
}

# --- part 2: a landed subject is not a live call ----------------------------

test_build_drops_decision_cards_whose_subject_already_landed() {
  local home data board out
  home=$(make_home landed-cards)
  data="$home/payload.json"
  board="$home/.lavish/bearings-board.html"
  write_valid_payload "$data"
  jq '.captains_call = [
        {"key":"landed-by-task","type":"decision","repo":"sample","title":"Already shipped",
         "options":[{"value":"yes","label":"Yes"}]},
        {"key":"timeout-reattach","type":"decision","repo":"sample","title":"Already merged",
         "pr_url":"https://github.com/sample/sample/pull/7",
         "options":[{"value":"yes","label":"Yes"}]},
        {"key":"quota-version","type":"decision","repo":"sample","title":"Old quota release",
         "subject":{"artifact":"quota-axi","version":"0.1.37"},
         "options":[{"value":"yes","label":"Yes"}]},
        {"key":"still-open","type":"decision","repo":"sample","title":"Genuinely open",
         "subject":{"artifact":"quota-axi","version":"0.2.0"},
         "options":[{"value":"yes","label":"Yes"}]}
      ]
      | .landed = [
        {"id":"landed-by-task","repo":"sample","what":"shipped it","owner":"crew"},
        {"id":"some-other-task","repo":"sample","what":"merged timeout reattach","owner":"crew",
         "pr_url":"https://github.com/sample/sample/pull/7"},
        {"id":"quota-release","repo":"sample","what":"published quota-axi","owner":"crew",
         "subject":{"artifact":"quota-axi","version":"0.1.38"}},
        {"id":"unrelated\nstill-open","repo":"sample","what":"unrelated multiline identity","owner":"crew"}
      ]' "$data" > "$data.tmp" && mv "$data.tmp" "$data"

  out=$(run_board "$home" build "$data" 2>&1) || fail "the hygiene build failed: $out"
  assert_contains "$out" "dropped-landed-card: landed-by-task" \
    "the build did not report dropping the landed work item card: $out"
  assert_contains "$out" "dropped-landed-card: timeout-reattach" \
    "the build did not report dropping the merged timeout/reattach card: $out"
  assert_contains "$out" "dropped-landed-card: quota-version" \
    "the build did not report dropping the superseded quota-axi version card: $out"
  extract_payload "$board" | jq -e '[.captains_call[].key] == ["still-open"]' >/dev/null \
    || fail "the board dropped an open card or kept one whose subject already landed"
  pass "build drops decision cards whose subject already landed and keeps open ones"
}

test_build_keeps_a_decision_absent_from_the_main_backlog() {
  local home data board out
  home=$(make_home remote-decision-card)
  data="$home/payload.json"
  board="$home/.lavish/bearings-board.html"
  fm_test_tasks_toml "$home/.tasks.toml"
  cat > "$home/data/backlog.md" <<'EOF'
## In flight

## Queued

## Done
EOF
  write_valid_payload "$data"
  jq '.captains_call = [{
        "key":"remote-mate-call","type":"decision","repo":"sample",
        "title":"Remote secondmate decision",
        "options":[{"value":"yes","label":"Yes"}]
      }]
      | .landed = []' "$data" > "$data.tmp" && mv "$data.tmp" "$data"

  out=$(run_board "$home" build "$data" 2>&1) || fail "the remote-card build failed: $out"
  assert_not_contains "$out" "dropped-landed-card: remote-mate-call" \
    "an absent remote card was reported as landed: $out"
  extract_payload "$board" | jq -e '
    [.captains_call[] | select(.key == "remote-mate-call")] | length == 1
  ' >/dev/null || fail "the hygiene check dropped a decision absent from the main backlog"
  pass "build keeps remote decisions absent from the main backlog"
}

# The main-home needs-decision fixture: design-call is in flight, not held for
# the captain, with an open ask. Its needs-decision card survives build, while a
# captain-hold card on an equally unheld task is still dropped as stale.
test_build_keeps_needs_decision_cards_and_checks_only_holds() {
  local home data board out
  home=$(make_home needs-decision-card)
  data="$home/payload.json"
  board="$home/.lavish/bearings-board.html"
  cp "$ROOT/.tasks.toml" "$home/.tasks.toml"
  cat > "$home/data/backlog.md" <<'EOF2'
## In flight
- [ ] design-call - Pick the design (repo: firstmate) (kind: ship) (since 2026-07-11)
- [ ] unheld-call - Not held (repo: firstmate) (kind: ship) (since 2026-07-11)

## Queued

## Done
EOF2
  printf 'needs-decision [key=pick-design]: choose A or B\n' > "$home/state/design-call.status"
  write_valid_payload "$data"
  jq '.captains_call = [
        {"key":"design-call","type":"decision","verb":"needs-decision","repo":"firstmate",
         "title":"Pick the design","options":[{"value":"a","label":"A"},{"value":"b","label":"B"}]},
        {"key":"wait-call","type":"decision","verb":"captain-wait","repo":"firstmate",
         "title":"Review flow","options":[{"value":"yes","label":"Yes"}]},
        {"key":"unheld-call","type":"decision","verb":"captain-hold","repo":"firstmate",
         "title":"Not held","options":[{"value":"yes","label":"Yes"}]}
      ]
      | .landed = []' "$data" > "$data.tmp" && mv "$data.tmp" "$data"

  out=$(run_board "$home" build "$data" 2>&1) || fail "the needs-decision build failed: $out"
  assert_not_contains "$out" "dropped-landed-card: design-call" \
    "a needs-decision card was checked as a captain hold and dropped: $out"
  assert_contains "$out" "dropped-landed-card: unheld-call (no longer an open captain call)" \
    "a captain-hold card on an unheld task escaped the stale check: $out"
  extract_payload "$board" | jq -e '
    [.captains_call[] | {key, verb, reconcile:any(.options[]; .value == "reconcile")}]
      == [{key:"design-call", verb:"needs-decision", reconcile:true},
          {key:"wait-call", verb:"captain-wait", reconcile:true}]
  ' >/dev/null || fail "the board did not keep exactly the needs-decision card"
  pass "build keeps needs-decision cards and stale-checks only captain-hold cards"
}

# A secondmate child ask's snapshot id is <mate>/<child>; its card key is
# <mate>.<child>, which passes the unchanged slug check, while the raw id refuses.
test_build_accepts_a_mate_child_ask_key_and_refuses_the_raw_id() {
  local home data board out
  home=$(make_home mate-child-ask-card)
  data="$home/payload.json"
  board="$home/.lavish/bearings-board.html"
  write_valid_payload "$data"
  jq '.captains_call = [
        {"key":"domain-alpha.merge-ask","type":"decision","verb":"needs-decision","repo":"sample",
         "title":"Merge word for the stack","options":[{"value":"yes","label":"Yes"}]}
      ]' "$data" > "$data.tmp" && mv "$data.tmp" "$data"
  out=$(run_board "$home" build "$data" 2>&1) || fail "the mate child ask build failed: $out"
  extract_payload "$board" | jq -e '[.captains_call[].key] == ["domain-alpha.merge-ask"]' >/dev/null \
    || fail "the board dropped the mate child ask card"
  jq '.captains_call[0].key = "domain-alpha/merge-ask"' "$data" > "$data.tmp" && mv "$data.tmp" "$data"
  if out=$(run_board "$home" build "$data" 2>&1); then
    fail "a raw <mate>/<child> key passed the slug check: $out"
  fi
  jq '.captains_call[0] |= (.key = "domain-alpha.merge-ask" | .verb = "blocked")' "$data" > "$data.tmp" \
    && mv "$data.tmp" "$data"
  if out=$(run_board "$home" build "$data" 2>&1); then
    fail "an unknown card verb passed validation: $out"
  fi
  pass "a mate child ask carded as <mate>.<child> builds; raw ids and unknown verbs refuse"
}

# --- part 3: every decision card offers reconcile ---------------------------

test_build_fails_when_reconcile_cannot_establish_a_listener() {
  local home data out rc sid
  home=$(make_home no-listener)
  data="$home/payload.json"
  write_valid_payload "$data"
  run_board "$home" build "$data" >/dev/null || fail "could not establish the listener fixture"
  sid=$(run_lavish_source_id "$home" "$home/.lavish/bearings-board.html")
  cat > "$home/fakebin/ps" <<'SH'
#!/usr/bin/env bash
exit 1
SH
  chmod +x "$home/fakebin/ps"
  set +e
  out=$(FM_PROC_ROOT_OVERRIDE="$home/no-proc" run_board "$home" build "$data" 2>&1)
  rc=$?
  set -e
  rm -f "$home/fakebin/ps"
  [ "$rc" -ne 0 ] || fail "a build with an uncertain listener reported success: $out"
  assert_contains "$out" "source $sid is not listening after reconcile" \
    "the refusal did not name the source: $out"
  assert_contains "$out" "observed owner: uncertain" \
    "the refusal did not name the observed owner: $out"
  pass "build fails when reconcile cannot prove a live listener"
}

test_every_decision_card_carries_the_reconcile_choice() {
  local home data board
  home=$(make_home reconcile-option)
  data="$home/payload.json"
  board="$home/.lavish/bearings-board.html"
  write_valid_payload "$data"
  run_board "$home" build "$data" >/dev/null || fail "the reconcile-option build failed"
  extract_payload "$board" | jq -e '
    ([.captains_call[] | select(.type == "decision")] | length) > 0
    and ([.captains_call[]
      | select(.type == "decision")
      | ([.options[] | select(.value == "reconcile")] | length) == 1
        and ([.options[] | select(.value == "reconcile") | .label | length > 0] | all)] | all)
  ' >/dev/null || fail "a decision card was published without the reconcile choice"
  extract_payload "$board" | jq -e '
    ([.captains_call[] | select(.type != "decision")
      | .options[] | select(.value == "reconcile")] | length) == 0
  ' >/dev/null || fail "reconcile was injected into a non-decision card"
  pass "every decision card carries exactly one reconcile choice"
}

test_build_refuses_a_payload_that_occupies_the_reconcile_value() {
  local home data rc out
  home=$(make_home reconcile-reserved)
  data="$home/payload.json"
  write_valid_payload "$data"
  jq '.captains_call[0].options += [{"value":"reconcile","label":"Something else"}]' \
    "$data" > "$data.tmp" && mv "$data.tmp" "$data"
  set +e
  out=$(run_board "$home" build "$data" 2>&1)
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "a payload occupying the reserved reconcile value was accepted"
  assert_absent "$home/.lavish/bearings-board.html" "a refused payload still produced a board"
  pass "build refuses a payload that occupies the reserved reconcile value"
}

test_build_refuses_a_nondecision_reconcile_value() {
  local home data rc out
  home=$(make_home merge-reconcile-reserved)
  data="$home/payload.json"
  write_valid_payload "$data"
  jq '.captains_call[1].options += [{"value":"reconcile","label":"Merge action"}]' \
    "$data" > "$data.tmp" && mv "$data.tmp" "$data"
  set +e
  out=$(run_board "$home" build "$data" 2>&1)
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "a merge card occupying the reconcile value was accepted"
  assert_absent "$home/.lavish/bearings-board.html" "a refused merge card still produced a board"
  pass "build reserves reconcile across non-decision cards"
}

# --- board completion receipts (contract: bin/fm-captain-hold.sh header) ------

COMPLETION_GENERATION=0123456789abcdef0123456789abcdef

run_captain() {  # <home> <command args...>
  local home=$1
  shift
  PATH="$home/fakebin:$PATH" FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    LAVISH_FAKE_STATE="$home/lavish-state" LAVISH_AXI_STATE_DIR="$home/lavish-state" \
    "$ROOT/bin/fm-captain-hold.sh" "$@"
}

# A refusal must be the named one: a usage error or a missing command would
# otherwise satisfy a bare negative assertion without testing anything.
expect_refused() {  # <home> <reason> <fm-captain-hold args...>
  local home=$1 reason=$2 out rc=0
  shift 2
  out=$(run_captain "$home" "$@" 2>&1) || rc=$?
  [ "$rc" -eq 1 ] || fail "expected the refusal '$reason' from: $* (rc=$rc): $out"
  assert_contains "$out" "$reason" "the refusal from $* did not say why"
}

expect_board_open() {  # <home> <source-id> <why>
  local rc=0
  run_captain "$1" answered "$2" || rc=$?
  [ "$rc" -eq 1 ] || fail "$3 (answered rc=$rc)"
}

end_count() {  # <home>
  if [ -f "$1/lavish-state/ends" ]; then wc -l < "$1/lavish-state/ends" | tr -d ' '; else printf '0\n'; fi
}

completion_fixture() {  # <home>
  local home=$1
  mkdir -p "$home/.lavish" "$home/state/procevent-inbox"
  jq -n --arg generation "$COMPLETION_GENERATION" '{schema:"fm-bearings-board.v1",home:"test",
    generated:"2026-12-03",prs_live:false,completion_generation:$generation,
    captains_call:[
      {key:"direct",type:"decision",verb:"needs-decision",repo:"sample",title:"Choose",
        options:[{value:"yes",label:"Yes"},{value:"reconcile",label:"Re-check"}]},
      {key:"access",type:"credential",repo:"sample",title:"Sign in",options:[{value:"yes",label:"Ready"}]}
    ],underway:[],landed:[],
    charted:[{id:"next",repo:"sample",title:"Start",reason:"",dispatchable:true}]}' > "$home/payload.json"
  completion_publish "$home"
}

# Publish payload.json as the board page, open its session, and register and
# bind the source without starting any listener. Repeating it is a re-arm of
# the same board version.
completion_publish() {  # <home>
  local home=$1 board="$1/.lavish/bearings-board.html" sid
  { printf '<script id="bearings-data" type="application/json">\n'
    cat "$home/payload.json"
    printf '</script>\n'
  } > "$board"
  sid=$(run_lavish_source_id "$home" "$board")
  LAVISH_FAKE_STATE="$home/lavish-state" "$home/fakebin/lavish-axi" "$board" >/dev/null
  run_procevent "$home" register lavish "$sid" -- "$ROOT/bin/fm-procevent-lavish.sh" poll "$board" >/dev/null \
    || fail 'cannot register the inert completion board'
  run_captain "$home" bind "$sid" --board "$board" >/dev/null || fail 'cannot bind the completion board'
}

# The TOON prompt cell the Lavish poll emits for one structured board choice.
choice_prompt_cell() {  # <key> <selection> <generation>
  local context
  if [ "$1" = dispatch.charted ]; then
    context=$(jq -cn --arg key "$1" --arg answer "$2" --arg generation "$3" \
      '{question:$key,answer:$answer,generation:$generation}')
  else
    context=$(jq -cn --arg key "$1" --arg selection "$2" --arg generation "$3" \
      '{schema:"fm-bearings-answer.v1",question:$key,selection:$selection,note:"",generation:$generation}')
  fi
  jq -rn --arg context "$context" '("Pick\n\nContext data:\n" + $context) | tojson'
}

# Write one captured round holding one choice, exactly where the runner keeps
# it, and print its path.
completion_capture() {  # <home> <sequence> <key> <selection> [generation]
  local home=$1 seq=$2 sid result
  sid=$(run_lavish_source_id "$home" "$home/.lavish/bearings-board.html")
  result="$home/state/procevent-inbox/$sid.$seq.result"
  printf 'session:\n  status: feedback\n  session_ended: false\nprompts[1]{uid,prompt,selector,tag,text}:\n  "1",%s,"form",choice,"Pick"\n' \
    "$(choice_prompt_cell "$3" "$4" "${5:-$COMPLETION_GENERATION}")" > "$result"
  printf 'lavish\n' > "${result%.result}.adapter"
  printf '%s\n' "$result"
}

# Record the merge outcome of task `ship`, carrying one captured board pick.
completion_merge_report() {  # <home> <capture> <pr-url> <origin> <pick-key>
  PATH="$1/fakebin:$PATH" FM_HOME="$1" FM_STATE_OVERRIDE="$1/state" \
    LAVISH_FAKE_STATE="$1/lavish-state" LAVISH_AXI_STATE_DIR="$1/lavish-state" \
    FM_BOARD_PICK_RESULT="$2" FM_BOARD_PICK_KEY="$5" \
    bash -c '. "$1/bin/fm-merge-outcome-lib.sh"; fm_merge_outcome_report "$2" "$2/state" ship "$3" "$4" attended' \
    _ "$ROOT" "$1" "$3" "$4" 2>&1
}

# A stub tmux that lets fm-send deliver to a task's durable inbox and ring it.
send_stubs() {  # <home> -> echoes the stub directory
  local dir="$1/sendbin"
  mkdir -p "$dir"
  cat > "$dir/tmux" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  display-message)
    for a in "$@"; do case "$a" in *cursor_y*) printf '1\n'; exit 0 ;; esac; done
    printf 'fakepane\n' ;;
  capture-pane) printf '╭────╮\n│    │\n╰────╯\n' ;;
  list-windows) printf 'fm-direct\n' ;;
esac
exit 0
SH
  chmod +x "$dir/tmux"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$dir/sleep"
  chmod +x "$dir/sleep"
  printf '%s\n' "$dir"
}

board_attention() {  # <home> <source-id>
  PATH="$1/fakebin:$PATH" FM_HOME="$1" "$ROOT/bin/fm-procevent-lavish.sh" attention "$2"
}

test_completion_receipts_and_versions() {
  local home sid first access dispatch retry generation stubs out
  home=$(make_home completion)
  completion_fixture "$home"
  sid=$(run_lavish_source_id "$home" "$home/.lavish/bearings-board.html")
  first=$(completion_capture "$home" 1 direct yes)
  access=$(completion_capture "$home" 2 access yes)
  dispatch=$(completion_capture "$home" 3 dispatch.charted next)

  # A direct decision completes through the answer send that carried it out,
  # with no captain-held task anywhere.
  stubs=$(send_stubs "$home")
  fm_write_meta "$home/state/direct.meta" 'window=sess:fm-direct' 'kind=ship'
  printf 'needs-decision [key=choice]: choose\n' > "$home/state/direct.status"
  out=$(PATH="$stubs:$home/fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    LAVISH_FAKE_STATE="$home/lavish-state" LAVISH_AXI_STATE_DIR="$home/lavish-state" \
    FM_BOARD_PICK_RESULT="$first" FM_BOARD_PICK_KEY=direct FM_SEND_SETTLE=0 \
    "$ROOT/bin/fm-send.sh" direct --resolve-key choice yes 2>&1) \
    || fail "a successful direct decision send did not complete its pick: $out"
  grep -qxF "picked=direct"$'\t'"1" "$home/state/decision-bindings/$sid.origin" \
    || fail 'the send recorded no receipt for the direct decision'
  expect_board_open "$home" "$sid" 'a partly answered board counted as complete'
  [ "$(end_count "$home")" = 0 ] || fail 'a partly answered board ended'

  # Registering and binding the same version again is a re-arm: the receipt
  # and the board version survive it.
  completion_publish "$home"
  grep -qxF "picked=direct"$'\t'"1" "$home/state/decision-bindings/$sid.origin" \
    || fail 're-arming dropped an earlier receipt'
  run_captain "$home" picked "$access" access >/dev/null || fail 'the credential pick did not complete'
  expect_board_open "$home" "$sid" 'an unanswered dispatch picker did not keep the board open'
  # Two quiet days make an open board remind, which the end receipt must stop.
  sed 's/^registered_at=.*/registered_at=1/' "$home/state/procevent/$sid.source" > "$home/source.tmp"
  mv "$home/source.tmp" "$home/state/procevent/$sid.source"
  touch -t 202001010000 "$first" "$access" "$dispatch"
  assert_contains "$(board_attention "$home" "$sid")" 'unanswered for 2 days' \
    'an open quiet board did not remind'

  # The last receipt ends the board; a failed end stays retryable and the
  # retry never needs the action again.
  : > "$home/lavish-state/fail-end"
  expect_refused "$home" 'ending the board failed' picked "$dispatch" dispatch.charted
  rm "$home/lavish-state/fail-end"
  [ "$(end_count "$home")" = 0 ] || fail 'a failed end was recorded as an end'
  run_captain "$home" picked "$dispatch" dispatch.charted >/dev/null || fail 'the last pick did not retry its end'
  run_captain "$home" answered "$sid" || fail 'a completed board stayed open'
  run_captain "$home" answered "$sid" --ended || fail 'the session end was not retained'
  run_captain "$home" picked "$dispatch" dispatch.charted >/dev/null || fail 'a receipt replay failed'
  [ "$(end_count "$home")" = 1 ] || fail "the last pick ended the board $(end_count "$home") times"
  assert_absent "$home/data/backlog.md" 'completion invented a captain-held task'
  [ -z "$(board_attention "$home" "$sid")" ] \
    || fail 'a completed board kept reminding while it waited for its terminal capture'

  # A rebuild through the real builder, at the same path and source, is a new
  # version: nothing recorded against the old one carries over.
  jq '.captains_call |= map(.options |= map(select(.value != "reconcile")))' \
    "$home/payload.json" > "$home/rebuild.json"
  run_board "$home" build "$home/rebuild.json" >/dev/null || fail 'the replacement build failed'
  generation=$(extract_payload "$home/.lavish/bearings-board.html" | jq -r .completion_generation)
  [ "$generation" != "$COMPLETION_GENERATION" ] || fail 'the rebuild reused the old board version'
  expect_board_open "$home" "$sid" 'the replacement inherited old completions'
  run_captain "$home" answered "$sid" --ended && fail 'the replacement inherited the old end receipt'
  expect_refused "$home" 'earlier board version' picked "$first" direct
  retry=$(completion_capture "$home" 4 direct yes)
  expect_refused "$home" 'absent from this round' picked "$retry" direct
  retry=$(completion_capture "$home" 5 direct yes "$generation")
  run_captain "$home" picked "$retry" direct >/dev/null || fail 'the replacement refused its own current choice'
  expect_board_open "$home" "$sid" 'one answer completed the replacement board'
  [ "$(end_count "$home")" = 1 ] || fail 'an old receipt ended the replacement board'
  pass 'partial picks, last-pick end, retry, re-arm and rebuild keep their completion boundaries'
}

test_rechecks_and_failed_actions_stay_open() {
  local home sid first recheck dispatch access out
  home=$(make_home completion-refusals)
  completion_fixture "$home"
  sid=$(run_lavish_source_id "$home" "$home/.lavish/bearings-board.html")
  first=$(completion_capture "$home" 1 direct yes)
  run_captain "$home" picked "$first" direct >/dev/null || fail 'the first pick failed'
  run_captain "$home" picked "$(completion_capture "$home" 2 access yes)" access >/dev/null \
    || fail 'the credential pick failed'

  # A re-check reopens the pick even though nothing ever fed or observed its
  # round: completion is read from the captured rounds themselves.
  recheck=$(completion_capture "$home" 3 direct reconcile)
  dispatch=$(completion_capture "$home" 4 dispatch.charted next)
  run_captain "$home" picked "$dispatch" dispatch.charted >/dev/null || fail 'the dispatch pick failed'
  expect_board_open "$home" "$sid" 'a later re-check did not reopen its pick'
  expect_refused "$home" 're-check requests cannot complete' picked "$recheck" direct
  expect_refused "$home" 'superseded' picked "$first" direct

  # A newer choice of a completed pick needs its own successful action, and a
  # send that never happened records nothing.
  access=$(completion_capture "$home" 5 access yes)
  out=$(FM_BOARD_PICK_RESULT="$access" FM_BOARD_PICK_KEY=access FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" "$ROOT/bin/fm-send.sh" missing --resolve-key access ready 2>&1) \
    && fail "a send to a missing target succeeded: $out"
  grep -qxF "picked=access"$'\t'"5" "$home/state/decision-bindings/$sid.origin" \
    && fail 'a failed send recorded a receipt'
  expect_refused "$home" 'does not offer the pick' picked "$(completion_capture "$home" 6 unknown yes)" unknown
  expect_refused "$home" 'not a captured round' picked "$home/payload.json" access
  cp "$access" "$home/state/copied.5.result"
  expect_refused "$home" 'not a captured round in this home' picked "$home/state/copied.5.result" access
  run_captain "$home" picked "$(completion_capture "$home" 7 direct yes)" direct >/dev/null \
    || fail 'a fresh choice after the re-check failed'
  expect_board_open "$home" "$sid" 'an unhandled newer choice did not keep the board open'

  # A round that cannot be fully read might hold a newer choice or a re-check,
  # so it keeps every pick of that version open.
  printf 'session:\n  status: feedback\nprompts[2]{uid,prompt,selector,tag,text}:\n  "1",%s,"form",choice,"Pick"\n' \
    "$(choice_prompt_cell access yes "$COMPLETION_GENERATION")" > "$home/state/procevent-inbox/$sid.8.result"
  expect_refused "$home" 'cannot be fully read' picked "$access" access
  expect_board_open "$home" "$sid" 'an unreadable round did not keep the board open'
  [ "$(end_count "$home")" = 0 ] || fail 'a re-check, failed action or unreadable round ended the board'
  pass 'rechecks, newer choices, failed sends, unoffered picks and unreadable rounds keep the board open'
}

test_confirmed_merge_completes_without_a_hold() {
  local home sid result out rc url='https://github.com/example/project/pull/7'
  home=$(make_home completion-merge)
  completion_fixture "$home"
  jq --arg url "$url" '.charted=[] | .captains_call=[{key:"merge.ship",type:"merge",repo:"sample",
    title:"Merge?",risk:"normal",pr_url:$url,options:[{value:"merge",label:"Merge"}]}]' \
    "$home/payload.json" > "$home/payload.tmp"
  mv "$home/payload.tmp" "$home/payload.json"
  completion_publish "$home"
  sid=$(run_lavish_source_id "$home" "$home/.lavish/bearings-board.html")
  result=$(completion_capture "$home" 1 merge.ship merge)
  printf 'pr=%s\n' 'https://github.com/example/project/pull/8' > "$home/state/ship.meta"
  expect_refused "$home" 'changed since the board was built' picked "$result" merge.ship
  printf 'pr=%s\n' "$url" > "$home/state/ship.meta"
  expect_refused "$home" 'no confirmed landing' picked "$result" merge.ship

  merge_report() {  # <origin> <pick-key>
    completion_merge_report "$home" "$result" "$url" "$1" "$2"
  }
  # A poll only observes a landing; it never completes a board pick.
  out=$(merge_report poll merge.ship) || fail "the polled merge outcome failed: $out"
  expect_board_open "$home" "$sid" 'a polled merge completed a board pick'
  # A pick that is not this merge is reported and skipped without turning the
  # recorded landing into a failure.
  rc=0
  out=$(merge_report self merge.other) || rc=$?
  [ "$rc" -eq 0 ] || fail "a mismatched pick turned a recorded merge into a failure: $out"
  assert_contains "$out" 'is not the merge of ship' 'the mismatched pick was not reported'
  expect_board_open "$home" "$sid" 'a mismatched pick completed the merge card'
  out=$(merge_report self merge.ship) || fail "the confirmed merge outcome failed: $out"
  run_captain "$home" answered "$sid" --ended || fail 'the confirmed merge did not close the board'
  out=$(merge_report self merge.ship) || fail "a replayed merge outcome failed: $out"
  [ "$(end_count "$home")" = 1 ] || fail "the confirmed merge ended the board $(end_count "$home") times"
  assert_absent "$home/data/backlog.md" 'merge completion invented a captain-held task'
  pass 'only the confirmed merge this home carried out completes its pick, without a fake hold'
}

test_merge_with_steps_left_completes_once_its_stage_is_recorded() {
  local home sid result out rc url='https://github.com/example/project/pull/9'
  home=$(make_home completion-merge-steps)
  completion_fixture "$home"
  jq --arg url "$url" '.charted=[] | .captains_call=[{key:"merge.ship",type:"merge",repo:"sample",
    title:"Merge?",risk:"normal",pr_url:$url,options:[{value:"merge",label:"merge, 2 steps left"}]}]' \
    "$home/payload.json" > "$home/payload.tmp"
  mv "$home/payload.tmp" "$home/payload.json"
  completion_publish "$home"
  sid=$(run_lavish_source_id "$home" "$home/.lavish/bearings-board.html")
  result=$(completion_capture "$home" 1 merge.ship merge)
  printf 'pr=%s\n' "$url" > "$home/state/ship.meta"
  mkdir -p "$home/config" "$home/data/ship"
  printf 'manual\n' > "$home/config/backlog-backend"
  printf '## Steps left after merge\n- Set the dev secret.\n- Apply the prod infrastructure.\n' \
    > "$home/data/ship/brief.md"

  # A next stage that cannot be recorded leaves the landing unrecorded, so the
  # pick stays open and the same merge stays eligible for retry.
  mkdir "$home/data/ship/post-merge.md"
  rc=0
  out=$(completion_merge_report "$home" "$result" "$url" self merge.ship) || rc=$?
  [ "$rc" -eq 1 ] || fail "a merge whose next stage was not recorded returned rc=$rc: $out"
  expect_board_open "$home" "$sid" 'a merge whose next stage was not recorded completed its pick'
  rmdir "$home/data/ship/post-merge.md"

  # The pick asked for the merge, so it completes once the landing and its
  # next stage are recorded, while the remaining steps stay with the task.
  out=$(completion_merge_report "$home" "$result" "$url" self merge.ship) \
    || fail "the merge with steps left was not recorded: $out"
  run_captain "$home" answered "$sid" --ended || fail 'the merge with steps left did not complete its pick'
  assert_grep 'Apply the prod infrastructure.' "$home/data/ship/post-merge.md" \
    'the next stage lost a remaining step'
  assert_grep "merge landed: ship $url; 2 steps left" "$home/state/.wake-queue" \
    'the merge outcome hid the remaining steps'
  pass 'a merge with steps left completes its board pick once its next stage is recorded'
}

test_held_answer_records_completion() {
  local home sid result old
  home=$(make_home completion-held)
  completion_fixture "$home"
  fm_test_tasks_toml "$home/.tasks.toml"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$home/data/backlog.md"
  run_captain "$home" hold held-call --reason choose --title Choose --repo sample >/dev/null \
    || fail 'could not create the held call'
  jq '.charted=[] | .captains_call=[.captains_call[0] | .key="held-call" | .verb="captain-hold"]' \
    "$home/payload.json" > "$home/payload.tmp"
  mv "$home/payload.tmp" "$home/payload.json"
  completion_publish "$home"
  sid=$(run_lavish_source_id "$home" "$home/.lavish/bearings-board.html")
  # An answer from an earlier version still closes the held task as before,
  # but completes nothing on the current board.
  old=$(completion_capture "$home" 1 held-call yes ffffffffffffffffffffffffffffffff)
  result=$(completion_capture "$home" 2 held-call yes)
  printf 'held-call\tyes\tPick\n' | run_captain "$home" answers --source 'captured board' --result "$old" >/dev/null \
    || fail 'an earlier version answer did not feed normally'
  expect_board_open "$home" "$sid" 'an earlier version answer completed the current board'
  printf 'held-call\tyes\tPick\n' | run_captain "$home" answers --source 'captured board' --result "$result" >/dev/null \
    || fail 'the held answer did not record its completion'
  run_captain "$home" answered "$sid" --ended || fail 'the last held answer did not end the board'
  printf 'held-call\tyes\tPick\n' | run_captain "$home" answers --source 'captured board' --result "$result" >/dev/null \
    || fail 'a held answer replay failed'
  [ "$(end_count "$home")" = 1 ] || fail 'a held answer replay repeated the end'
  pass 'held answers and their replays use the same board completion receipts'
}

# End to end through the real builder, listener and runner: the captain answers
# the board's only card, the runner feeds it to the intake, and the receipt
# ends the session. A Lavish listener stops after each announced round and the
# watcher's ordinary reconcile cycle restarts it, so that restart captures the
# ended session as the terminal round that retires the listener.
test_listener_answer_closes_the_board() {
  local home data board sid show deadline
  home=$(make_home completion-e2e)
  data="$home/payload.json"
  board="$home/.lavish/bearings-board.html"
  fm_test_tasks_toml "$home/.tasks.toml"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$home/data/backlog.md"
  run_captain "$home" hold e2e-call --reason choose --title Choose --repo sample >/dev/null \
    || fail 'could not create the held call'
  write_valid_payload "$data"
  jq '.charted=[] | .captains_call=[.captains_call[0] | .key="e2e-call"]' "$data" > "$data.tmp" \
    && mv "$data.tmp" "$data"
  cat > "$home/fakebin/lavish-axi" <<'SH'
#!/usr/bin/env bash
set -u
state=${LAVISH_FAKE_STATE:?}
case "${1:-}" in
  '')
    printf 'sessions[1]{file,status,url,pending_prompts}:\n'
    [ ! -s "$state/open" ] \
      || printf '  %s,open,"http://127.0.0.1:4387/session/0123456789abcdef",0\n' "$(cat "$state/open")"
    exit 0
    ;;
  end) printf 'end\n' >> "$state/ends"; : > "$state/open"; printf 'session:\n  status: ended\n'; exit 0 ;;
  poll)
    if [ -e "$state/answered" ]; then
      # Block like a real listener until the session ends, within a bound.
      while [ ! -s "$state/ends" ]; do
        [ "$SECONDS" -lt 120 ] || exit 75
        sleep 0.05
      done
      printf 'session:\n  status: ended\n'
      exit 0
    fi
    # The captain answers only after the build has returned.
    while [ ! -e "$state/answer-go" ]; do
      [ "$SECONDS" -lt 120 ] || exit 75
      sleep 0.05
    done
    : > "$state/answered"
    generation=$(sed -n '/<script id="bearings-data" type="application\/json">/,/<\/script>/p' "$2" \
      | sed '1d;$d' | jq -r .completion_generation)
    context=$(jq -cn --arg generation "$generation" \
      '{schema:"fm-bearings-answer.v1",question:"e2e-call",selection:"yes",note:"",generation:$generation}')
    printf 'session:\n  status: feedback\n  session_ended: false\nprompts[1]{uid,prompt,selector,tag,text}:\n  "1",%s,"form",choice,"Choose: yes"\n' \
      "$(jq -rn --arg context "$context" '("Choose: yes\n\nContext data:\n" + $context) | tojson')"
    exit 0
    ;;
esac
real=$(cd "$(dirname "$1")" && pwd -P)/$(basename "$1")
printf '%s\n' "$real" > "$state/open"
jq -n --arg file "$real" \
  '{sessions:{"0123456789abcdef":{file:$file,url:"http://127.0.0.1:4387/session/0123456789abcdef"}}}' \
  > "$state/state.json"
printf 'session:\n  file: %s\n  status: opened\n' "$real"
exit 0
SH
  chmod +x "$home/fakebin/lavish-axi"

  run_board "$home" build "$data" >/dev/null || fail 'the end-to-end board build failed'
  sid=$(run_lavish_source_id "$home" "$board")
  : > "$home/lavish-state/answer-go"
  # Nothing but the receipt ends the session, so no reconcile runs before it.
  deadline=$((SECONDS + 60))
  while [ ! -s "$home/lavish-state/ends" ] && [ "$SECONDS" -lt "$deadline" ]; do
    sleep 0.1
  done
  [ "$(end_count "$home")" = 1 ] || fail "the answered board ended $(end_count "$home") times"
  show=$(cd "$home" && tasks-axi show e2e-call --full) || fail 'the held call disappeared'
  assert_contains "$show" "state: done" 'the listener answer did not close the held call'
  deadline=$((SECONDS + 60))
  while [ -e "$home/state/procevent/$sid.source" ] && [ "$SECONDS" -lt "$deadline" ]; do
    LAVISH_FAKE_STATE="$home/lavish-state" run_procevent "$home" reconcile >/dev/null 2>&1 || true
    sleep 0.1
  done
  assert_absent "$home/state/procevent/$sid.source" 'the restarted listener did not retire on the ended session'
  [ "$(end_count "$home")" = 1 ] || fail 'capturing the ended session ended the board again'
  pass 'an answer captured by the listener closes the board through its receipt and retires the listener'
}

test_completion_receipts_and_versions
test_rechecks_and_failed_actions_stay_open
test_confirmed_merge_completes_without_a_hold
test_merge_with_steps_left_completes_once_its_stage_is_recorded
test_held_answer_records_completion
test_listener_answer_closes_the_board
test_path_is_stable_and_home_scoped
test_build_refuses_malformed_payloads_before_touching_the_board
test_charted_kind_is_optional_and_accepts_both_values
test_build_injects_binds_then_arms
test_registration_cannot_consume_before_any_origin_binding
test_build_does_not_bind_or_arm_when_session_start_fails
test_rebuild_is_idempotent_and_does_not_double_arm
test_build_refuses_a_template_without_exactly_one_slot
test_build_reopens_a_session_the_captain_ended
test_build_reopens_when_an_opened_session_ends_before_listing
test_build_refuses_to_arm_when_the_session_stays_ended
test_build_starts_a_listener_for_an_already_armed_board
test_build_drops_decision_cards_whose_subject_already_landed
test_build_keeps_a_decision_absent_from_the_main_backlog
test_build_keeps_needs_decision_cards_and_checks_only_holds
test_build_accepts_a_mate_child_ask_key_and_refuses_the_raw_id
test_build_fails_when_reconcile_cannot_establish_a_listener
test_every_decision_card_carries_the_reconcile_choice
test_build_refuses_a_payload_that_occupies_the_reconcile_value
test_build_refuses_a_nondecision_reconcile_value
