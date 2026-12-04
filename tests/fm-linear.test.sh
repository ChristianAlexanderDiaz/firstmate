#!/usr/bin/env bash
# Linear sync through its event CLI and actual lifecycle producers. All network
# calls are stubbed; backlog mutations use tasks-axi against disposable homes.
set -eu
# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"
TMP_ROOT=$(fm_test_tmproot fm-linear)
command -v jq >/dev/null || { echo 'skip: jq unavailable'; exit 0; }
command -v tasks-axi >/dev/null || { echo 'skip: tasks-axi unavailable'; exit 0; }
TEAM=00000000-0000-4000-8000-000000000001
STARTED=00000000-0000-4000-8000-000000000002
DONE=00000000-0000-4000-8000-000000000003
TODO=00000000-0000-4000-8000-000000000005
LABEL=00000000-0000-4000-8000-000000000004
PR=https://github.com/example/sample/pull/7

make_case() {
  CASE="$TMP_ROOT/$1"
  HOME_DIR="$CASE/home"
  mkdir -p "$HOME_DIR/data" "$HOME_DIR/state" "$HOME_DIR/config"
  cp "$ROOT/.tasks.toml" "$HOME_DIR/.tasks.toml"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$HOME_DIR/data/backlog.md"
  cat > "$HOME_DIR/config/linear" <<CONFIG
project=sample|$TEAM
waiting_label=$LABEL
CONFIG
  FAKEBIN=$(fm_fakebin "$CASE")
  fm_test_fake_tmux_spawn "$FAKEBIN"
  fm_fake_exit0 "$FAKEBIN" treehouse no-mistakes
  cat > "$FAKEBIN/gh-axi" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_TEST_LINEAR/forge-argv"
[ ! -f "$FM_TEST_LINEAR/forge-fail" ] || exit 1
case "$*" in
  'pr list --state merged --head '*) cat "$FM_TEST_LINEAR/pr-list" 2>/dev/null; exit 0 ;;
  'pr view 7 --repo example/sample') cat "$FM_TEST_LINEAR/pr-state" 2>/dev/null; exit 0 ;;
  *'--repo example/sample --hostname github.com --full'*) ;;
  *) exit 1 ;;
esac
cat "$FM_TEST_LINEAR/pr-body"
SH
  # The PR state reader prefers gh; failing it routes the read to the gh-axi stub.
  printf '#!/usr/bin/env bash\nexit 1\n' > "$FAKEBIN/gh"
  chmod +x "$FAKEBIN/gh"
  cat > "$FAKEBIN/curl" <<'PY'
#!/usr/bin/env python3
import json, os, pathlib, re, sys, time
root = pathlib.Path(os.environ['FM_TEST_LINEAR'])
argv = sys.argv[1:]
with (root / 'argv').open('a') as f:
    f.write(json.dumps(argv) + '\n')
header = sys.stdin.read()
assert argv[0] == '-q'
assert argv[argv.index('--header') + 1] == '@-'
assert argv[argv.index('--max-time') + 1] == '10'
assert header == 'Authorization: fake-secret-value\n'
assert 'fake-secret-value' not in json.dumps(argv)
assert 'FM_LINEAR_API_KEY' not in os.environ
payload = json.loads(argv[argv.index('--data-binary') + 1])
with (root / 'requests').open('a') as f:
    f.write(json.dumps(payload) + '\n')
if (root / 'slow').exists():
    time.sleep(30)
if (root / 'transient-error').exists():
    (root / 'transient-error').unlink()
    sys.exit(22)
if (root / 'error').exists():
    print(json.dumps({'errors': [{'message': 'fake-secret-value'}]}))
    sys.exit(0)
if (root / 'http-error').exists():
    print('fake-secret-value', file=sys.stderr)
    sys.exit(22)
q, v = payload['query'], payload['variables']
team = '00000000-0000-4000-8000-000000000001'
started = '00000000-0000-4000-8000-000000000002'
done = '00000000-0000-4000-8000-000000000003'
todo = '00000000-0000-4000-8000-000000000005'
relationfile = root / 'relations.json'
relations = json.loads(relationfile.read_text()) if relationfile.exists() else []
issuefile = root / 'issues.json'
attachfile = root / 'attachments.json'
attachments = json.loads(attachfile.read_text()) if attachfile.exists() else []
issues = json.loads(issuefile.read_text())
def api_issue(issue):
    if issue is None:
        return None
    result = dict(issue)
    result['labels'] = {'nodes': [
        {'id': label, 'name': label.removeprefix('loop-'),
         'parent': {'name': 'Loop'} if label.startswith('loop-') else None}
        for label in issue.get('labels', [])], 'pageInfo': {'hasNextPage': (root / 'partial-labels').exists()}}
    # Match GraphQL projection: a test cannot read a field it forgot to request.
    for field in ['description', 'priority', 'estimate', 'sortOrder', 'cycle', 'labels']:
        if not re.search(r'\b' + field + r'\b', q):
            result.pop(field, None)
    return result
if q.startswith('query Teams'):
    states = [{'id': 'fallback', 'name': 'Working', 'type': 'started'},
              {'id': started, 'name': 'In Progress', 'type': 'started'},
              {'id': done, 'name': 'Done', 'type': 'completed'},
              {'id': todo, 'name': 'Todo', 'type': 'unstarted'}]
    if (root / 'fallback').exists():
        states = states[:1] + states[2:]
    data = {'teams': {'nodes': [{'id': team, 'key': 'ABC', 'states': {
        'nodes': states, 'pageInfo': {'hasNextPage': False}}}],
        'pageInfo': {'hasNextPage': False}}}
elif q.startswith('query LoopLabels'):
    data = {'issueLabels': {'nodes': [dict(id='loop-' + name, name=name,
        parent={'name': 'Loop'}, team=None)
        for name in ['agent', 'agent-reviewed', 'milestones', 'Christian']],
        'pageInfo': {'hasNextPage': False}}}
elif q.startswith('query Relations'):
    nodes = [dict(id=r['id'], type=r['type'], issue=next(i for i in issues if i['id'] == r['issueId']))
             for r in relations if r['relatedIssueId'] == v['id']]
    data = {'issue': {'inverseRelations': {'nodes': nodes, 'pageInfo': {'hasNextPage': False}}}}
elif q.startswith('mutation Block'):
    assert not any(r['id'] == v['input']['id'] for r in relations)
    relations.append(v['input'])
    data = {'issueRelationCreate': {'success': True}}
elif q.startswith('mutation Unblock'):
    relations = [r for r in relations if r['id'] != v['id']]
    data = {'issueRelationDelete': {'success': True}}
elif q.startswith('mutation Comment'):
    data = {'commentCreate': {'success': True}}
elif q.startswith('query CreatedIssue'):
    data = {'issues': {'nodes': [api_issue(i) for i in issues if i['id'] == v['id']]}}
elif q.startswith('query Issue'):
    data = {'issue': api_issue(next((i for i in issues if i['identifier'] == v['id'] or i.get('alias') == v['id']), None))}
elif q.startswith('mutation CreateIssue'):
    value = v['input']
    assert not any(i['id'] == value['id'] for i in issues), 'duplicate create'
    issue = {'id': value['id'], 'identifier': 'ABC-101', 'team': {'id': team},
             'state': {'id': value['stateId'], 'type': 'unstarted' if value['stateId'] == todo else 'started'}, 'labels': ['unrelated']}
    issues.append(issue)
    data = {'issueCreate': {'success': True, 'issue': api_issue(issue)}}
elif q.startswith('mutation UpdateIssue'):
    issue = next(i for i in issues if i['id'] == v['id'])
    assert issue['state']['type'] != 'triage'
    value = v['input']
    assert set(value) <= {'stateId', 'addedLabelIds', 'removedLabelIds', 'priority', 'estimate'}
    for key in ['priority', 'estimate']:
        if key in value:
            issue[key] = value[key]
    if 'stateId' in value:
        issue['state'] = {'id': value['stateId'], 'type': 'completed' if value['stateId'] == done else 'unstarted' if value['stateId'] == todo else 'started'}
    issue['labels'] = sorted(set(issue.get('labels', []) + value.get('addedLabelIds', [])) - set(value.get('removedLabelIds', [])))
    data = {'issueUpdate': {'success': not (root / 'mutation-fail').exists()}}
elif q.startswith('query Attachments'):
    if (root / 'attachments-fail').exists():
        sys.exit(22)
    data = {'issue': {'attachments': {'nodes': [{'url': u} for u in attachments],
                                      'pageInfo': {'hasNextPage': False}}}}
elif q.startswith('mutation AttachPR'):
    attachments.append(v['input']['url'])
    data = {'attachmentCreate': {'success': True}}
elif q.startswith('query Closure'):
    # Read-only and possibly concurrent with the heartbeat's background check,
    # so it answers without writing the fixture back.
    issue = next((i for i in issues if i['identifier'] == v['id']), None)
    print(json.dumps({'data': {'viewer': {'id': 'me'}, 'issue': None if issue is None else {
        'identifier': issue['identifier'],
        'state': {'type': issue['state']['type'], 'name': issue['state'].get('name', '')},
        'assignee': {'id': 'me'}, 'history': {'nodes': [], 'pageInfo': {'hasNextPage': False}}}}}))
    sys.exit(0)
else:
    raise AssertionError(q)
issuefile.write_text(json.dumps(issues))
relationfile.write_text(json.dumps(relations))
attachfile.write_text(json.dumps(attachments))
if (root / 'lost-create').exists() and q.startswith('mutation CreateIssue'):
    sys.exit(28)
print(json.dumps({'data': data}))
PY
  chmod +x "$FAKEBIN/curl" "$FAKEBIN/gh-axi"
  printf '[]\n' > "$CASE/issues.json"
  : > "$CASE/requests"
  : > "$CASE/argv"
  : > "$CASE/pr-body"
  TASK=work
  tasks add "$TASK" 'Sample work' --repo sample --kind ship --body 'Original body' >/dev/null
}

tasks() { (cd "$HOME_DIR" && tasks-axi "$@"); }
run() {
  env FM_HOME="$HOME_DIR" FM_STATE_OVERRIDE="$HOME_DIR/state" FM_DATA_OVERRIDE="$HOME_DIR/data" \
    FM_CONFIG_OVERRIDE="$HOME_DIR/config" FM_LINEAR_API_KEY=fake-secret-value \
    FM_TEST_LINEAR="$CASE" PATH="$FAKEBIN:$PATH" "$@"
}
sync_event() { run bash "$ROOT/bin/fm-linear-lib.sh" "$@"; }
seed_issue() {
  jq -n --arg type "${1:-unstarted}" --arg team "$TEAM" --arg started "$STARTED" \
    '[{id:"00000000-0000-4000-8000-000000000010",identifier:"ABC-42",team:{id:$team},
       state:{id:(if $type == "started" then $started else "old" end),type:$type},labels:["unrelated"]}]' > "$CASE/issues.json"
}
seed_review() {
  seed_issue started
  jq '.[0].state={id:"review",name:"In Review",type:"started"}' "$CASE/issues.json" > "$CASE/new"
  mv "$CASE/new" "$CASE/issues.json"
}
count() { jq -sr --arg prefix "$1" '[.[] | select(.query | startswith($prefix))] | length' "$CASE/requests"; }
mutations() { jq -sr '[.[] | select(.query | startswith("mutation"))] | length' "$CASE/requests"; }

make_case create
sync_event spawn "$TASK"
assert_equals 1 "$(jq length "$CASE/issues.json")" 'spawn creates one issue'
assert_contains "$(tasks show "$TASK" --full)" 'Linear issue: ABC-101' 'created linkage recorded'
sync_event spawn "$TASK"
assert_equals 1 "$(jq length "$CASE/issues.json")" 'spawn retry reuses linkage'
sync_event merge "$TASK" "$PR"
assert_equals "$DONE" "$(jq -r '.[0].state.id' "$CASE/issues.json")" 'merge completes issue'
assert_equals "$PR" "$(jq -sr '[.[] | select(.query | startswith("mutation AttachPR"))][0].variables.input.url' "$CASE/requests")" 'merge attaches PR URL'
assert_not_contains "$(cat "$CASE/argv")" fake-secret-value 'key absent from curl argv'
pass 'spawn creates, persists, reuses; merge completes and attaches'

# The intake and pre-launch read use the same event CLI; curl is always fake.
make_case loop-intake
tasks update "$TASK" --body $'Linear priority: 3\nLinear estimate: 2\nLoop: agent\nLoop finish: bash tests/rate-limit.test.sh proves rejection above the limit' >/dev/null
sync_event intake "$TASK"
assert_equals "$TODO" "$(jq -r '.[0].state.id' "$CASE/issues.json")" 'intake does not start a worker'
assert_equals '3:2:loop-agent' "$(jq -r '.[0] | "\(.priority):\(.estimate):\(.labels[] | select(startswith("loop-")))"' "$CASE/issues.json")" 'intake sets impact cost and Loop'
assert_equals true "$(jq '.[0].labels | index("unrelated") != null' "$CASE/issues.json")" 'intake preserves other labels'
# A correction in Linear wins over every local default at pickup.
jq '.[0] |= (.priority=2 | .estimate=1 | .labels=["unrelated","loop-agent-reviewed"] | .cycle={startsAt:"2026-10-19T00:00:00Z"} | .sortOrder=12)' "$CASE/issues.json" > "$CASE/new"
mv "$CASE/new" "$CASE/issues.json"
out=$(sync_event dispatch "$TASK")
assert_contains "$out" 'Loop: agent-reviewed' 'dispatch overlay uses corrected loop'
assert_contains "$out" 'approved rubric' 'reviewed loop carries review instruction'
assert_contains "$(tasks show "$TASK" --full)" 'Linear priority: 2' 'priority correction saved'
assert_contains "$(tasks show "$TASK" --full)" 'Linear estimate: 1' 'estimate correction saved'
assert_contains "$(tasks show "$TASK" --full)" 'Loop cycle: 2026-10-19' 'cycle read for refill'
sync_event intake "$TASK"
assert_equals 2 "$(jq '.[0].priority' "$CASE/issues.json")" 'later intake preserves correction'
pass 'intake writes metadata in Todo; dispatch reads corrections and produces worker instructions'

before=$(mutations)
jq '.[0] |= (.priority=0 | .estimate=null | .labels=["unrelated"] | .description="")' "$CASE/issues.json" > "$CASE/new"
mv "$CASE/new" "$CASE/issues.json"
for attempt in 1 2; do
  sync_event intake "$TASK"
  out=$(sync_event dispatch "$TASK")
  assert_equals '' "$out" 'cleared Loop stays unclassified after repeated reads'
done
assert_equals "$before" "$(mutations)" 'cleared values never restore initial defaults or snapshots'
assert_equals true "$(jq '.[0] | .priority == 0 and .estimate == null and .labels == ["unrelated"]' "$CASE/issues.json")" 'all remote clears remain authoritative'
pass 'cleared impact cost and ownership survive repeated intake and dispatch without writes'

make_case local-finish-declaration
seed_issue
tasks update "$TASK" --body $'Linear issue: ABC-42\nLoop: agent\nLoop finish: a local test rejects expired invites' >/dev/null
sync_event intake "$TASK"
out=$(sync_event dispatch "$TASK")
assert_contains "$out" 'Test-decidable finish: a local test rejects expired invites' 'initial local declaration survives intake and dispatch'
sync_event intake "$TASK"
out=$(sync_event dispatch "$TASK")
assert_contains "$out" 'Test-decidable finish: a local test rejects expired invites' 'explicit local declaration is retained independently of snapshots'
jq '.[0].description="Loop finish: a remote test rejects expired invites"' "$CASE/issues.json" > "$CASE/new"
mv "$CASE/new" "$CASE/issues.json"
out=$(sync_event dispatch "$TASK")
assert_contains "$out" 'Test-decidable finish: a remote test rejects expired invites' 'remote declaration supersedes local declaration'
jq '.[0].description=""' "$CASE/issues.json" > "$CASE/new"
mv "$CASE/new" "$CASE/issues.json"
sync_event intake "$TASK"
out=$(sync_event dispatch "$TASK")
assert_contains "$out" 'Loop: milestones' 'removing remote check cannot resurrect prior local declaration'
pass 'local finish declarations persist until superseded; removed remote checks demote agents'

make_case loop-guard
seed_issue
tasks update "$TASK" --body 'Linear issue: ABC-42' >/dev/null
jq '.[0].labels += ["loop-agent"]' "$CASE/issues.json" > "$CASE/new"
mv "$CASE/new" "$CASE/issues.json"
out=$(sync_event dispatch "$TASK")
assert_contains "$out" 'Loop: milestones' 'agent without check refuses autonomous loop'
assert_equals true "$(jq '.[0].labels | index("loop-milestones") != null and index("loop-agent") == null and index("unrelated") != null' "$CASE/issues.json")" 'guard replaces only Loop label'
assert_contains "$(tasks show "$TASK" --full)" 'Loop: milestones' 'effective loop persisted'
# An ordinary description mentioning tests is not a finish declaration.
jq '.[0] |= (.labels=["loop-agent"] | .description="We should test the polished result")' "$CASE/issues.json" > "$CASE/new"
mv "$CASE/new" "$CASE/issues.json"
sync_event dispatch "$TASK" > "$CASE/overlay"
assert_contains "$(cat "$CASE/overlay")" 'Loop: milestones' 'vague prose never grants an agent loop'
# Explicit remote finish declarations are accepted without executing them.
jq '.[0] |= (.labels=["loop-agent"] | .description="Loop finish: a pgTAP check proves the old invite cannot open a room")' "$CASE/issues.json" > "$CASE/new"
mv "$CASE/new" "$CASE/issues.json"
out=$(sync_event dispatch "$TASK")
assert_contains "$out" 'Loop: agent' 'test-decidable check retains agent'
assert_contains "$out" 'pgTAP check' 'remote finish read'
pass 'missing test-decidable finish demotes agent to milestones; explicit checks permit agent'

make_case christian-dispatch
seed_issue
tasks update "$TASK" --body 'Linear issue: ABC-42' >/dev/null
jq '.[0].labels += ["loop-Christian"]' "$CASE/issues.json" > "$CASE/new"
mv "$CASE/new" "$CASE/issues.json"
rc=0; sync_event dispatch "$TASK" > "$CASE/overlay" 2> "$CASE/dispatch-error" || rc=$?
assert_equals 25 "$rc" 'human loop cannot launch a worker'
assert_equals '' "$(cat "$CASE/overlay")" 'refused dispatch has no worker overlay'
assert_equals old "$(jq -r '.[0].state.id' "$CASE/issues.json")" 'dispatch read does not start work'
assert_contains "$(tasks show "$TASK" --full)" 'hold_kind: captain' 'Christian ticket enters Captain Call'
assert_contains "$(tasks show "$TASK" --full)" 'ABC-42' 'hold names the Linear ticket'
held=$(tasks show "$TASK" --full)
rc=0
run bash -c '
  . "$1/bin/fm-wake-lib.sh"
  fm_lock_acquire_wait "$FM_STATE_OVERRIDE/.control-$2.lock"
  FM_LINEAR_CONTROL_LOCK_HELD=1 bash "$1/bin/fm-linear-lib.sh" dispatch "$2"
  rc=$?
  [ -d "$FM_STATE_OVERRIDE/.control-$2.lock" ] || exit 99
  fm_lock_release "$FM_STATE_OVERRIDE/.control-$2.lock"
  exit "$rc"
' _ "$ROOT" "$TASK" >/dev/null 2>&1 || rc=$?
assert_equals 25 "$rc" 'repeated refusal shares and preserves caller control lock'
assert_equals "$held" "$(tasks show "$TASK" --full)" 'repeated refusal preserves one existing hold'
touch "$CASE/http-error"
rc=0; sync_event dispatch "$TASK" >/dev/null 2>&1 || rc=$?
[ "$rc" != 0 ] || fail 'unreadable dispatch metadata was admitted'
pass 'human loops and unreadable configured metadata refuse launch'

make_case unlinked-dispatch
rc=0; sync_event dispatch "$TASK" > "$CASE/overlay" 2>/dev/null || rc=$?
[ "$rc" != 0 ] || fail 'mapped work without intake was admitted'
assert_equals '' "$(cat "$CASE/overlay")" 'missing ticket has no overlay'
assert_equals 0 "$(mutations)" 'dispatch never creates an unlinked ticket'
tasks update "$TASK" --repo unmapped >/dev/null
sync_event intake "$TASK"
sync_event dispatch "$TASK" > "$CASE/overlay"
assert_equals '' "$(cat "$CASE/overlay")" 'unmapped work still skips Linear'
pass 'missing mapped intake refuses dispatch while unmapped work remains unaffected'

make_case loop-incomplete-labels
seed_issue
tasks update "$TASK" --body 'Linear issue: ABC-42' >/dev/null
touch "$CASE/partial-labels"
rc=0; sync_event dispatch "$TASK" >/dev/null 2>&1 || rc=$?
[ "$rc" != 0 ] || fail 'partial Loop labels were treated as complete'
assert_equals 0 "$(mutations)" 'partial label page never changes the Loop'
pass 'partial label metadata refuses dispatch without mutation'

make_case refill-current-metadata
fm_fake_exit0 "$FAKEBIN" quota-axi
fm_git_init_commit "$HOME_DIR/projects/sample"
fm_git_add_origin "$HOME_DIR/projects/sample" "$CASE/sample.git"
printf '%s\n' 'reserve claude 0' 'reserve codex 0' 'lane sample' > "$HOME_DIR/config/quota-plan"
now=$(date +%s)
jq -n --argjson now "$now" --argjson reset "$((now+500000))" '
  {fetchedAt:$now,snapshot:{providers:[{provider:"codex",state:{status:"fresh",stale:false},
    windows:[{kind:"weekly",percentRemaining:100,resetsAt:($reset|todateiso8601)}]}]}}' \
  > "$HOME_DIR/state/quota-plan-snapshot.json"
seed_issue
tasks update "$TASK" --body 'Linear issue: ABC-42' >/dev/null
fm_git_init_commit "$HOME_DIR/projects/other"
fm_git_add_origin "$HOME_DIR/projects/other" "$CASE/other.git"
printf 'project=other|%s\n' "$TEAM" >> "$HOME_DIR/config/linear"
printf 'lane other\n' >> "$HOME_DIR/config/quota-plan"
tasks add other-work 'Other lane work' --repo other --kind ship --body 'Linear issue: ABC-45' >/dev/null
jq '. + [(.[0] | .id="00000000-0000-4000-8000-000000000013" | .identifier="ABC-45" | .priority=0)]' \
  "$CASE/issues.json" > "$CASE/new"
mv "$CASE/new" "$CASE/issues.json"
for attempt in 1 2; do
  sync_event intake "$TASK" || fail 'repeated intake rejected absent priority'
  run bash "$ROOT/bin/fm-procevent-refill.sh" check > "$CASE/no-priority-$attempt" || fail 'unprioritized work stalled refill'
  order=$(sed -n 's/^fingerprint: //p' "$CASE/no-priority-$attempt" | jq -r '.lanes | map(.lane + ":" + (.ready | map(.id) | join(","))) | join(";")')
  assert_equals 'sample:work;other:other-work' "$order" 'unprioritized mapped work remains eligible across both lanes'
done
assert_contains "$(tasks show "$TASK" --full)" 'Linear priority: 0' 'no-priority snapshot round-trips'
assert_equals 0 "$(mutations)" 'absent and zero priority never produce an API update'
pass 'repeated intake and refill preserve no-priority work and keep other lanes eligible'
tasks add next 'Next ticket' --repo sample --kind ship --body 'Linear issue: ABC-43' >/dev/null
tasks add recovered 'Previously human ticket' --repo sample --kind ship --body $'Linear issue: ABC-44\nLoop: Christian' >/dev/null
tasks add held 'Held ticket' --repo sample --kind ship --body 'Linear issue: ABC-999' >/dev/null
tasks hold held --reason 'Await captain' --kind captain >/dev/null
tasks add active 'Running ticket' --repo sample --kind ship --body 'Linear issue: ABC-998' >/dev/null
fm_write_meta "$HOME_DIR/state/active.meta" "project=$HOME_DIR/projects/sample" 'kind=ship'
jq '.[0] |= (.priority=4 | .estimate=3 | .labels=["loop-agent"] |
    .description="Loop finish: test exits zero only when expired invites fail" | .cycle={startsAt:"2026-10-19"}) |
  . + [ (.[0] | .id="00000000-0000-4000-8000-000000000011" | .identifier="ABC-43" | .priority=2 | .estimate=1),
         (.[0] | .id="00000000-0000-4000-8000-000000000012" | .identifier="ABC-44" | .priority=3 | .estimate=1) ]' \
  "$CASE/issues.json" > "$CASE/new"
mv "$CASE/new" "$CASE/issues.json"
run bash "$ROOT/bin/fm-procevent-refill.sh" check > "$CASE/refill" || fail 'refill failed to refresh existing tickets'
order=$(sed -n 's/^fingerprint: //p' "$CASE/refill" | jq -r '.lanes[0].ready | map(.id) | join(",")')
assert_equals next,recovered,work "$order" 'remote grid metadata ranks snapshotless and previously excluded tickets'
assert_contains "$(tasks show "$TASK" --full)" 'Linear priority: 4' 'refill persists intake metadata'
jq 'map(if .identifier == "ABC-42" then .priority=1 | .estimate=1
         elif .identifier == "ABC-43" then .priority=4 | .estimate=3
         else .labels=["loop-Christian"] end)' "$CASE/issues.json" > "$CASE/new"
mv "$CASE/new" "$CASE/issues.json"
run bash "$ROOT/bin/fm-procevent-refill.sh" check > "$CASE/corrected" || fail 'refill failed after remote correction'
order=$(sed -n 's/^fingerprint: //p' "$CASE/corrected" | jq -r '.lanes[0].ready | map(.id) | join(",")')
assert_equals work,next "$order" 'current priority estimate and Loop corrections change refill selection'
before=$(mutations)
jq 'map(if .identifier == "ABC-42" then .priority=0 | .estimate=null | .labels=["unrelated"] | .description="" else . end)' "$CASE/issues.json" > "$CASE/new"
mv "$CASE/new" "$CASE/issues.json"
for attempt in 1 2; do
  sync_event intake "$TASK"
  run bash "$ROOT/bin/fm-procevent-refill.sh" check > "$CASE/cleared-$attempt" || fail 'cleared metadata stalled refill'
  order=$(sed -n 's/^fingerprint: //p' "$CASE/cleared-$attempt" | jq -r '.lanes[0].ready | map(.id) | join(",")')
  assert_equals next,work "$order" 'cleared Loop uses unclassified order instead of old grid rank'
done
assert_equals "$before" "$(mutations)" 'refill never writes cleared metadata back from snapshots'
jq 'map(if .identifier == "ABC-43" then .description="" else . end)' "$CASE/issues.json" > "$CASE/new"
mv "$CASE/new" "$CASE/issues.json"
for attempt in 1 2; do
  run bash "$ROOT/bin/fm-procevent-refill.sh" check > "$CASE/removed-check-$attempt" || fail 'missing check stalled other work'
  order=$(sed -n 's/^fingerprint: //p' "$CASE/removed-check-$attempt" | jq -r '.lanes[0].ready | map(.id) | join(",")')
  assert_equals work "$order" 'removed remote finish excludes agent from refill'
done
assert_equals "$((before+1))" "$(mutations)" 'removed finish only demotes once'
assert_equals true "$(jq -s '[.[] | select(.query | startswith("mutation UpdateIssue"))][-1].variables.input == {addedLabelIds:["loop-milestones"],removedLabelIds:["loop-agent"]}' "$CASE/requests")" 'demotion never rewrites priority estimate or description'
pass 'remote clears survive repeated refill; removed checks only trigger safe demotion'
touch "$CASE/http-error"
rc=0; run bash "$ROOT/bin/fm-procevent-refill.sh" check > "$CASE/unreadable" 2>/dev/null || rc=$?
assert_equals 75 "$rc" 'unreadable intake defers refill'
assert_equals '' "$(cat "$CASE/unreadable")" 'failed refresh never emits stale candidates'
pass 'refill refreshes eligible queued ships before filtering and ranking, and refuses stale metadata'

make_case lost-response
touch "$CASE/lost-create"
out=$(sync_event spawn "$TASK" 2>&1)
assert_contains "$out" 'sync failed' 'lost response is best effort'
rm "$CASE/lost-create"
sync_event spawn "$TASK"
assert_equals 1 "$(jq length "$CASE/issues.json")" 'ambiguous create retry finds stable UUID'
assert_contains "$(tasks show "$TASK" --full)" 'Linear issue: ABC-101' 'recovered linkage recorded'
pass 'ambiguous creation is recovered without duplicate tickets'

for source in task title body pr; do
  make_case "link-$source"
  seed_issue
  case "$source" in
    task) TASK=fix-ABC-42-now; tasks add "$TASK" 'Fix issue' --repo sample --kind ship >/dev/null ;;
    title) tasks update "$TASK" --title 'Fix ABC-42' >/dev/null ;;
    body) tasks update "$TASK" --body 'Issue ABC-42 needs work' >/dev/null ;;
    pr) printf 'pull_request:\n  body: "Fixes\\nABC-42"\n' > "$CASE/pr-body" ;;
  esac
  sync_event merge "$TASK" "$PR"
  assert_equals "$DONE" "$(jq -r '.[0].state.id' "$CASE/issues.json")" "$source linkage"
  assert_contains "$(tasks show "$TASK" --full)" 'Linear issue: ABC-42' "$source persists linkage"
done
pass 'task id, title, body and PR linkage use mapped team keys'

make_case ambiguous
seed_issue
tasks update "$TASK" --body 'ABC-42 and ABC-43' >/dev/null
out=$(sync_event spawn "$TASK" 2>&1)
assert_contains "$out" ambiguous 'multiple mapped identifiers refuse'
assert_equals 0 "$(mutations)" 'ambiguous linkage never mutates'
pass 'ambiguous linkage is safe'

make_case persisted
seed_issue
tasks update "$TASK" --body 'Other reference ABC-43

Linear issue: ABC-42' >/dev/null
sync_event spawn "$TASK"
assert_equals "$STARTED" "$(jq -r '.[0].state.id' "$CASE/issues.json")" 'saved linkage takes priority'
make_case identifier-change
seed_issue
jq '.[0].alias="ABC-41"' "$CASE/issues.json" > "$CASE/new"
mv "$CASE/new" "$CASE/issues.json"
tasks update "$TASK" --body 'Keep this note.

Linear issue: ABC-41' >/dev/null
sync_event spawn "$TASK"
assert_contains "$(tasks show "$TASK" --full)" 'Linear issue: ABC-42' 'canonical identifier is refreshed'
assert_not_contains "$(tasks show "$TASK" --full)" 'Linear issue: ABC-41' 'obsolete marker is replaced'
assert_contains "$(tasks show "$TASK" --full)" 'Keep this note.' 'refresh preserves other notes'
sync_event merge "$TASK" "$PR"
assert_equals "$DONE" "$(jq -r '.[0].state.id' "$CASE/issues.json")" 'refreshed linkage remains usable'
pass 'a changed identifier replaces the saved marker without losing notes'

make_case boundary
seed_issue
tasks update "$TASK" --body 'Not an identifier: XABC-42 or ABC-42suffix; reference ABC-42.' >/dev/null
sync_event spawn "$TASK"
assert_equals "$STARTED" "$(jq -r '.[0].state.id' "$CASE/issues.json")" 'identifier token boundaries'
make_case unknown-team
tasks update "$TASK" --body 'XYZ-42 is outside configured teams' >/dev/null
sync_event spawn "$TASK"
assert_equals ABC-101 "$(jq -r '.[0].identifier' "$CASE/issues.json")" 'unmapped key never links'
make_case failed-forge
touch "$CASE/forge-fail"
sync_event merge "$TASK" "$PR" 2>/dev/null
assert_equals 0 "$(mutations)" 'failed PR read never creates'
make_case malformed-config
printf 'exclude_task work\n' >> "$HOME_DIR/config/linear"
sync_event spawn "$TASK" 2>/dev/null
assert_equals 0 "$(wc -l < "$CASE/requests" | tr -d ' ')" 'malformed exclusion fails closed'
pass 'saved linkage, token boundaries and invalid input are handled safely'

for event in spawn merge; do
  make_case "incidental-$event"
  seed_issue completed
  if [ "$event" = spawn ]; then
    tasks update "$TASK" --body 'Regression from ABC-42' >/dev/null
  else
    printf 'pull_request:\n  body: "Related: ABC-42"\n' > "$CASE/pr-body"
  fi
  sync_event "$event" "$TASK" "$PR" 2>/dev/null
  assert_equals completed "$(jq -r '.[0].state.type' "$CASE/issues.json")" "$event leaves incidentally mentioned finished work"
  assert_equals 0 "$(mutations)" "$event incidental mention never mutates"
  assert_not_contains "$(tasks show "$TASK" --full)" 'Linear issue:' "$event incidental mention is not saved"
done
make_case saved-finished
seed_issue completed
tasks update "$TASK" --body 'Linear issue: ABC-42' >/dev/null
sync_event spawn "$TASK"
assert_equals "$STARTED" "$(jq -r '.[0].state.id' "$CASE/issues.json")" 'saved linkage may restart finished work'
make_case pr-without-keyword
seed_issue
printf 'pull_request:\n  body: "See ABC-42"\n' > "$CASE/pr-body"
sync_event merge "$TASK" "$PR" 2>/dev/null
assert_equals 0 "$(mutations)" 'PR mention without a closing keyword never links'
pass 'finished issues move only through saved linkage; PR bodies link only through closing keywords'

make_case hold
seed_issue
tasks update "$TASK" --body 'Issue ABC-42' >/dev/null
run bash "$ROOT/bin/fm-captain-hold.sh" hold "$TASK" --reason 'Choose an option' >/dev/null
assert_equals true "$(jq --arg label "$LABEL" '.[0].labels | index($label) != null' "$CASE/issues.json")" 'real hold adds label'
printf 'Proceed.\n' > "$CASE/answer"
run bash "$ROOT/bin/fm-captain-hold.sh" answer "$TASK" --decision-file "$CASE/answer" --release >/dev/null
assert_equals '["unrelated"]' "$(jq -c '.[0].labels' "$CASE/issues.json")" 'release removes only waiting label'
run bash "$ROOT/bin/fm-captain-hold.sh" hold "$TASK" --reason 'Choose again' >/dev/null
printf 'Finish this call.\n' > "$CASE/answer"
run bash "$ROOT/bin/fm-captain-hold.sh" answer "$TASK" --decision-file "$CASE/answer" >/dev/null
assert_equals '["unrelated"]' "$(jq -c '.[0].labels' "$CASE/issues.json")" 'answer removes label'
assert_equals unstarted "$(jq -r '.[0].state.type' "$CASE/issues.json")" 'holds never change issue state'
pass 'real hold, release and answer preserve unrelated labels and workflow state'

for event in spawn merge hold release idle teardown dependencies; do
  make_case "triage-$event"
  seed_issue triage
  tasks update "$TASK" --body 'ABC-42' >/dev/null
  out=$(sync_event "$event" "$TASK" "$PR" 2>&1)
  assert_contains "$out" triage 'triage diagnostic'
  assert_equals 0 "$(mutations)" 'triage never mutates'
done
pass 'every event leaves Triage untouched'

for skip in pattern scout unmapped config key; do
  make_case "skip-$skip"
  case "$skip" in
    pattern) printf 'exclude_task=w*\n' >> "$HOME_DIR/config/linear" ;;
    scout) tasks update "$TASK" --kind scout >/dev/null ;;
    unmapped) tasks update "$TASK" --repo other >/dev/null ;;
    config) rm "$HOME_DIR/config/linear" ;;
  esac
  if [ "$skip" = key ]; then
    out=$(run env -u FM_LINEAR_API_KEY bash "$ROOT/bin/fm-linear-lib.sh" spawn "$TASK" 2>&1)
  else
    out=$(sync_event spawn "$TASK" 2>&1)
  fi
  assert_equals 1 "$(printf '%s\n' "$out" | wc -l | tr -d ' ')" 'one quiet diagnostic'
  assert_equals 0 "$(wc -l < "$CASE/requests" | tr -d ' ')" "$skip makes no API call"
done
pass 'task exclusions, scouts, missing mapping/config/key skip before API access'

make_case no-config-lifecycle
rm "$HOME_DIR/config/linear"
tasks add prerequisite 'Prerequisite' --repo sample --kind ship >/dev/null
out=$(run bash "$ROOT/bin/fm-tasks-axi.sh" block "$TASK" --by prerequisite 2>&1)
assert_not_contains "$out" 'linear:' 'lifecycle command without config is silent'
pass 'a home without config/linear sees no Linear output from lifecycle commands'

make_case key-command
printf 'fake-secret-value\n' > "$CASE/secret"
printf 'key_command=cat "%s"\n' "$CASE/secret" >> "$HOME_DIR/config/linear"
out=$(run env -u FM_LINEAR_API_KEY bash -x "$ROOT/bin/fm-linear-lib.sh" spawn "$TASK" 2>&1)
assert_equals 1 "$(jq length "$CASE/issues.json")" 'key command works'
assert_not_contains "$out$(cat "$CASE/argv")" fake-secret-value 'key absent from trace and argv'
pass 'key command supports secure header stdin and tracing does not disclose it'

for error in error http-error mutation-fail; do
  make_case "$error"
  touch "$CASE/$error"
  out=$(sync_event spawn "$TASK" 2>&1)
  assert_contains "$out" 'sync failed' 'API errors do not fail lifecycle hook'
  assert_not_contains "$out" fake-secret-value 'errors never disclose response/credentials'
  assert_equals 1 "$(printf '%s\n' "$out" | wc -l | tr -d ' ')" 'one failure diagnostic'
done
pass 'GraphQL, HTTP and unsuccessful mutations are tolerated without leaking errors'

make_case fallback
touch "$CASE/fallback"
sync_event spawn "$TASK"
assert_equals fallback "$(jq -r '.[0].state.id' "$CASE/issues.json")" 'fallback started state'
make_case retired-state-directive
printf 'state=%s|started|fallback\n' "$TEAM" >> "$HOME_DIR/config/linear"
sync_event spawn "$TASK" 2>/dev/null
assert_equals 0 "$(wc -l < "$CASE/requests" | tr -d ' ')" 'unknown state directive fails closed'
pass 'state mapping prefers names and falls back by type'

for origin in self poll; do
  make_case "merge-$origin"
  seed_issue
  tasks update "$TASK" --body 'ABC-42' >/dev/null
  run bash -c '
    . "$1/bin/fm-merge-outcome-lib.sh"
    if [ "$4" = poll ]; then
      . "$1/bin/fm-wake-lib.sh"
      lock="$FM_STATE_OVERRIDE/.control-$2.lock"
      fm_lock_acquire_wait "$lock"
      trap '\''fm_lock_release "$lock"'\'' EXIT
      export FM_LINEAR_CONTROL_LOCK_HELD=1
    fi
    fm_merge_outcome_report "$FM_HOME" "$FM_STATE_OVERRIDE" "$2" "$3" "$4"
  ' \
    _ "$ROOT" "$TASK" "$PR" "$origin"
  assert_equals "$DONE" "$(jq -r '.[0].state.id' "$CASE/issues.json")" "$origin recorded merge syncs"
done
pass 'both performed and externally observed merge outcomes sync'

# The shared merge outcome, as the merge entrypoint (self) or the poll runs it.
merge_outcome() {  # <origin>
  run bash -c '
    . "$1/bin/fm-merge-outcome-lib.sh"
    if [ "$4" = poll ]; then
      . "$1/bin/fm-wake-lib.sh"
      lock="$FM_STATE_OVERRIDE/.control-$2.lock"
      fm_lock_acquire_wait "$lock"
      trap '\''fm_lock_release "$lock"'\'' EXIT
      export FM_LINEAR_CONTROL_LOCK_HELD=1
    fi
    fm_merge_outcome_report "$FM_HOME" "$FM_STATE_OVERRIDE" "$2" "$3" "$4"
  ' _ "$ROOT" "$TASK" "$PR" "$1"
}
# Age only the pending confirmation; the PR it names stays as recorded.
age_merge_confirmation() {
  { echo 1; sed -n '2p' "$HOME_DIR/state/$TASK.linear-merge"; } > "$CASE/aged"
  mv "$CASE/aged" "$HOME_DIR/state/$TASK.linear-merge"
}
issue_state() { jq -r '.[0].state.id' "$CASE/issues.json"; }
# The team's GitHub automation completing the ticket on its own schedule.
automation_completes() {
  jq '.[0].state={id:"old",type:"completed"}' "$CASE/issues.json" > "$CASE/new"
  mv "$CASE/new" "$CASE/issues.json"
}

for origin in self poll; do
  make_case "unfinished-merge-$origin"
  seed_issue completed
  tasks update "$TASK" --body $'Original body\nLinear issue: ABC-42' >/dev/null
  tasks start "$TASK" >/dev/null
  mkdir -p "$HOME_DIR/data/$TASK"
  printf '## Steps left after merge\n\n- Set up dev settings (owner: developer).\n- Add the dev secret.\n- Apply dev infrastructure.\n\n# Next heading\nUnrelated instructions.\n' > "$HOME_DIR/data/$TASK/brief.md"
  out=$(run bash "$ROOT/bin/fm-merge-steps-lib.sh" "$TASK")
  assert_contains "$out" 'merge, 3 steps left' 'prompt counts outstanding steps'
  assert_contains "$out" '- Add the dev secret.' 'prompt includes full list'
  for attempt in 1 2; do merge_outcome "$origin"; done
  assert_equals "$STARTED" "$(issue_state)" 'unfinished ticket returns to In Progress'
  assert_equals 1 "$(count 'mutation UpdateIssue')" 'duplicate notification does not repeat Linear write'
  assert_contains "$(cat "$HOME_DIR/state/.wake-queue")" '3 steps left; next stage:' 'merge outcome names unfinished ticket'
  assert_contains "$(cat "$HOME_DIR/data/$TASK/post-merge.md")" '- Apply dev infrastructure.' 'next stage preserves steps'
  row=$(tasks show "$TASK" --full)
  assert_contains "$row" 'Original body' 'stage preserves prior task body'
  assert_contains "$row" 'Next stage after merge' 'same task has next stage'
  assert_contains "$row" 'state: in_flight' 'task stays open'
  automation_completes
  sync_event tick
  assert_equals 1 "$(count 'mutation UpdateIssue')" 'confirmation waits for the automation'
  age_merge_confirmation
  sync_event tick
  assert_equals "$STARTED" "$(issue_state)" 'later automation move is corrected once'
  [ ! -e "$HOME_DIR/state/$TASK.linear-merge" ] || fail 'confirmed merge kept its pending record'
  sync_event tick
  assert_equals 2 "$(count 'mutation UpdateIssue')" 'confirmed merge is not rewritten again'
  sync_event idle "$TASK"
  assert_equals "$STARTED" "$(issue_state)" 'idle worker cannot demote unfinished stage'
done
pass 'performed and external merges keep three dev steps on the same task and keep Linear In Progress past the automation'

make_case unfinished-merge-linear-failure
seed_issue completed
tasks update "$TASK" --body 'Linear issue: ABC-42' >/dev/null
mkdir -p "$HOME_DIR/data/$TASK"
printf '## Steps left after merge\n- Finish production setup.\n' > "$HOME_DIR/data/$TASK/brief.md"
assert_equals $'merge, 1 step left\n- Finish production setup.' "$(run bash "$ROOT/bin/fm-merge-steps-lib.sh" "$TASK")" 'one remaining step reads singular'
touch "$CASE/http-error"
merge_outcome self 2>/dev/null || fail 'failed Linear write blocked the merge outcome'
assert_contains "$(cat "$HOME_DIR/state/.wake-queue")" '1 step left; next stage:' 'outcome published despite failed Linear write'
[ -f "$HOME_DIR/data/$TASK/post-merge.md" ] || fail 'failed sync lost remaining work'
body=$(tasks show "$TASK" --full | sed -n 's/^  body: //p' | jq -r .)
tasks update "$TASK" --body "$body"$'\n\nOperator note appended after the stage.' >/dev/null
run bash "$ROOT/bin/fm-merge-steps-lib.sh" --stage "$TASK" "$PR"
assert_equals 1 "$(tasks show "$TASK" --full | sed -n 's/^  body: //p' | jq -r . | grep -c '^## Next stage after merge$')" 'repeated stage does not duplicate'
assert_contains "$(tasks show "$TASK" --full)" 'Operator note appended after the stage.' 'repeated stage preserves later notes without a heading'
age_merge_confirmation
sync_event tick 2>/dev/null
[ -f "$HOME_DIR/state/$TASK.linear-merge" ] || fail 'failed confirmation was not kept for retry'
rm "$CASE/http-error"
sync_event tick
assert_equals "$STARTED" "$(issue_state)" 'heartbeat retries failed state correction'
[ ! -e "$HOME_DIR/state/$TASK.linear-merge" ] || fail 'retried confirmation kept its pending record'
pass 'failed correction never blocks the merge outcome and retries at the heartbeat'

for origin in self poll; do
  make_case "unreadable-merge-steps-$origin"
  seed_issue completed
  tasks update "$TASK" --body 'Linear issue: ABC-42' >/dev/null
  mkdir -p "$HOME_DIR/data/$TASK"
  printf '## Steps left after merge\nUnstructured work remains.\n' > "$HOME_DIR/data/$TASK/brief.md"
  merge_outcome "$origin" 2>/dev/null || fail 'unreadable declaration blocked the merge outcome'
  assert_contains "$(cat "$HOME_DIR/state/.wake-queue")" 'steps left after merge unreadable' 'outcome names the unreadable declaration'
  [ ! -e "$HOME_DIR/data/$TASK/post-merge.md" ] || fail 'unreadable declaration was staged'
  [ ! -e "$HOME_DIR/state/$TASK.linear-merge" ] || fail 'unreadable declaration armed a confirmation'
  assert_equals 0 "$(mutations)" 'unreadable declaration never syncs Linear'
done
printf '## Steps left after merge\n- Finish production setup.\n' > "$HOME_DIR/data/$TASK/brief.md"
run bash "$ROOT/bin/fm-merge-steps-lib.sh" --stage "$TASK" "$PR"
sync_event merge "$TASK" "$PR"
assert_contains "$(cat "$HOME_DIR/data/$TASK/post-merge.md")" '- Finish production setup.' 'fixed declaration records its stage'
assert_equals "$STARTED" "$(issue_state)" 'fixed declaration returns ticket to In Progress'
pass 'an unreadable declaration is reported without staging, then recorded once fixed'

make_case pre-merge-forecast-idle
seed_issue started
tasks update "$TASK" --body 'Linear issue: ABC-42' >/dev/null
mkdir -p "$HOME_DIR/data/$TASK"
printf '## Steps left after merge\n- Apply production infrastructure.\n' > "$HOME_DIR/data/$TASK/brief.md"
sync_event idle "$TASK"
assert_equals "$TODO" "$(issue_state)" 'forecast steps before merge keep idle demotion'
seed_issue started
run bash "$ROOT/bin/fm-merge-steps-lib.sh" --stage "$TASK" 'local main 1234567'
sync_event idle "$TASK"
assert_equals "$STARTED" "$(issue_state)" 'recorded next stage keeps its ticket In Progress'
printf '## Steps left after merge\n\n' > "$HOME_DIR/data/$TASK/brief.md"
sync_event idle "$TASK"
assert_equals "$TODO" "$(issue_state)" 'finished next stage restores idle demotion'
pass 'idle demotion waits only for a recorded next stage that still lists steps'

make_case unlinked-merge-confirmation
# A readable PR body without a closing reference: the work is unlinked, not unread.
printf 'pull_request:\n  body: "No linked ticket"\n' > "$CASE/pr-body"
mkdir -p "$HOME_DIR/data/$TASK"
printf '## Steps left after merge\n- Finish production setup.\n' > "$HOME_DIR/data/$TASK/brief.md"
sync_event merge "$TASK" "$PR" 2>/dev/null
[ -f "$HOME_DIR/state/$TASK.linear-merge" ] || fail 'merge with steps left armed no confirmation'
age_merge_confirmation
sync_event tick
[ ! -e "$HOME_DIR/state/$TASK.linear-merge" ] || fail 'unlinked work retried its confirmation forever'
assert_equals 0 "$(mutations)" 'unlinked work never mutates Linear'
pass 'a pending confirmation for work this sync skips retires at the heartbeat'

make_case merge-step-declarations
seed_issue completed
tasks update "$TASK" --body 'Linear issue: ABC-42' >/dev/null
mkdir -p "$HOME_DIR/data/$TASK"
printf '## Steps left after merge\n- Finish production setup.\n' > "$HOME_DIR/data/$TASK/brief.md"
run bash "$ROOT/bin/fm-merge-steps-lib.sh" --stage "$TASK" "$PR"
printf '## Steps left after merge\n\n# Other\nText\n' > "$HOME_DIR/data/$TASK/brief.md"
assert_equals 'merge, and the ticket is done' "$(run bash "$ROOT/bin/fm-merge-steps-lib.sh" "$TASK")" 'empty declaration means done'
sync_event merge "$TASK" "$PR"
assert_equals "$DONE" "$(issue_state)" 'verified final stage completes ticket through existing sync'
[ ! -e "$HOME_DIR/state/$TASK.linear-merge" ] || fail 'finished ticket armed a confirmation'
printf '## Steps left after merge\nUnstructured work remains.\n' > "$HOME_DIR/data/$TASK/brief.md"
if run bash "$ROOT/bin/fm-merge-steps-lib.sh" "$TASK" >/dev/null 2>&1; then fail 'malformed declaration implied completion'; fi
rm "$HOME_DIR/data/$TASK/brief.md"
if run bash "$ROOT/bin/fm-merge-steps-lib.sh" "$TASK" >/dev/null 2>&1; then fail 'missing instructions silently cleared recorded work'; fi
rm "$HOME_DIR/data/$TASK/post-merge.md"
assert_equals 'merge, and the ticket is done' "$(run bash "$ROOT/bin/fm-merge-steps-lib.sh" "$TASK")" 'legacy absent declaration remains compatible'
pass 'empty and legacy declarations land; malformed declarations refuse'

make_case watcher-merge
seed_issue
tasks update "$TASK" --body 'ABC-42' >/dev/null
fm_test_track_watcher_state "$HOME_DIR/state"
fm_write_meta "$HOME_DIR/state/$TASK.meta" "window=fm-$TASK" \
  "worktree=$CASE/wt" 'kind=ship' "pr=$PR"
# The watcher's merge poll reads the PR through the shared GitHub cache.
cat > "$FAKEBIN/gh" <<'SH'
#!/usr/bin/env bash
[ "$*" = 'pr view https://github.com/example/sample/pull/7 --json state,isDraft,headRefOid,url' ] || exit 1
printf '{"url":"https://github.com/example/sample/pull/7","state":"MERGED","isDraft":false,"headRefOid":"0123456789abcdef0123456789abcdef01234567"}\n'
SH
chmod +x "$FAKEBIN/gh"
run bash -c '
  . "$1/bin/fm-pr-lib.sh"
  fm_pr_poll_prepare "$FM_STATE_OVERRIDE" "$2" github "$3" github.com example/sample 7 "$1/bin/fm-pr-poll.sh"
  fm_pr_poll_publish_prepared
' _ "$ROOT" "$TASK" "$PR"
# shellcheck disable=SC2016 # The child shell expands its own positional arguments.
run env FM_CHECK_INTERVAL=0 FM_POLL=0.1 FM_HEARTBEAT=999999 FM_SIGNAL_GRACE=0 \
  bash -c '. "$1/bin/fm-timeout-lib.sh"; fm_run_timed 30 bash "$1/bin/fm-watch.sh"' _ "$ROOT" \
  > "$CASE/watch.out" 2> "$CASE/watch.err"
assert_equals "$DONE" "$(jq -r '.[0].state.id' "$CASE/issues.json")" \
  "watcher syncs while holding its control lock; watcher said: $(tail -n 20 "$CASE/watch.out" "$CASE/watch.err" 2>&1)"
assert_not_contains "$(cat "$CASE/watch.err")" 'timed out' 'watcher does not deadlock with Linear sync'
pass 'real watcher syncs an externally merged PR under its existing control lock'

for failure in no landed zero-work lookup-failed merge-commit fast-forward yes transient agent-mode; do
  make_case "real-spawn-$failure"
  fm_test_spawn_home "$HOME_DIR" claude
  printf '%s\n' "$$" > "$HOME_DIR/state/.lock"
  fm_test_spawn_brief "$HOME_DIR" "$TASK" 'Exercise automatic issue sync.'
  fm_git_worktree "$CASE/sample" "$CASE/wt" "fm/$TASK"
  [ "$failure" != yes ] || touch "$CASE/error"
  [ "$failure" != transient ] || touch "$CASE/transient-error"
  if [ "$failure" = agent-mode ]; then
    tasks update "$TASK" --body $'Loop: agent\nLoop finish: bash tests/rate-limit.test.sh rejects requests above the limit' >/dev/null
  fi
  if [ "$failure" = no ]; then
    tasks update "$TASK" --body $'Linear priority: 3\nLinear estimate: 1\nLoop: agent' >/dev/null
  fi
  if [ "$failure" = zero-work ]; then
    # Upstream moved past the local base before spawn.
    upstream=$(git -C "$CASE/sample" -c user.name=Test -c user.email=test@example.invalid \
      commit-tree "$(git -C "$CASE/sample" rev-parse 'HEAD^{tree}')" -p HEAD -m 'Upstream change')
    git -C "$CASE/sample" push -q origin "$upstream:refs/heads/main"
  fi
  out=$(run env FM_SPAWN_NO_GUARD=1 FM_FAKE_PANE_PATH="$CASE/wt" TMUX=fake,1,0 \
    HOME="$HOME_DIR/user-home" CLAUDE_CONFIG_DIR='' \
    bash "$ROOT/bin/fm-spawn.sh" "$TASK" "$CASE/sample" --mode direct-PR --yolo off 2>&1) \
    || { case "$failure" in yes|transient|agent-mode) ;; *) fail "real spawn failed: $out" ;; esac; }
  if [ "$failure" = yes ] || [ "$failure" = transient ]; then
    assert_contains "$out" 'intake metadata unreadable' 'preflight failure refuses launch'
    [ ! -f "$HOME_DIR/state/$TASK.meta" ] || fail 'failed preflight launched worker'
    continue
  fi
  if [ "$failure" = agent-mode ]; then
    assert_contains "$out" 'ABC-101 has Loop: agent' 'mode refusal names the Linear ticket'
    assert_contains "$out" 'requires mode=no-mistakes; received mode=direct-PR' 'agent refuses direct publication'
    [ ! -f "$HOME_DIR/state/$TASK.meta" ] || fail 'wrong delivery mode launched worker'
    [ ! -f "$HOME_DIR/data/$TASK/launch-brief.md" ] || fail 'wrong delivery mode published launch brief'
    continue
  fi
  assert_contains "$out" 'spawned work' 'spawn succeeds after sync attempt'
  if [ "$failure" = no ]; then
    assert_equals 1 "$(jq length "$CASE/issues.json")" 'actual ship spawn creates ticket'
    assert_contains "$(cat "$HOME_DIR/data/$TASK/launch-brief.md")" 'Loop: milestones' 'pre-launch guard reaches the real worker brief'
    assert_equals true "$(jq '.[0].labels | index("loop-milestones") != null' "$CASE/issues.json")" 'pickup intake demotes agent before launch'
    printf 'unlanded change\n' > "$CASE/wt/change"
    git -C "$CASE/wt" add change
    git -C "$CASE/wt" -c user.name=Test -c user.email=test@example.invalid commit -qm 'Test change'
    out=$(run env FM_SPAWN_NO_GUARD=1 FM_FAKE_PANE_PATH="$CASE/wt" TMUX=fake,1,0 \
      bash "$ROOT/bin/fm-teardown.sh" "$TASK" --force 2>&1) || fail "real teardown failed: $out"
    assert_equals "$TODO" "$(jq -r '.[0].state.id' "$CASE/issues.json")" 'successful unlanded teardown queues issue'
  elif [ "$failure" = landed ]; then
    # Harness leftovers are not unlanded work under teardown's own rule, and
    # pushed commits are on a remote.
    printf 'pushed change\n' > "$CASE/wt/change"
    git -C "$CASE/wt" add change
    git -C "$CASE/wt" -c user.name=Test -c user.email=test@example.invalid commit -qm 'Test change'
    git -C "$CASE/wt" push -q origin "HEAD:refs/heads/fm/$TASK"
    mkdir -p "$CASE/wt/.claude"
    printf '{}\n' > "$CASE/wt/.claude/settings.local.json"
    out=$(run env FM_SPAWN_NO_GUARD=1 FM_FAKE_PANE_PATH="$CASE/wt" TMUX=fake,1,0 \
      bash "$ROOT/bin/fm-teardown.sh" "$TASK" --force 2>&1) || fail "real teardown failed: $out"
    assert_equals "$STARTED" "$(jq -r '.[0].state.id' "$CASE/issues.json")" 'forced teardown of landed work keeps status'
  elif [ "$failure" = lookup-failed ]; then
    touch "$CASE/forge-fail"
    out=$(run env FM_SPAWN_NO_GUARD=1 FM_FAKE_PANE_PATH="$CASE/wt" TMUX=fake,1,0 \
      bash "$ROOT/bin/fm-teardown.sh" "$TASK" 2>&1) || fail "real teardown failed: $out"
    assert_equals "$STARTED" "$(jq -r '.[0].state.id' "$CASE/issues.json")" 'unknown landing keeps status'
  elif [ "$failure" = zero-work ]; then
    printf 'count: 0\npull_requests[0]:\n' > "$CASE/pr-list"
    out=$(run env FM_SPAWN_NO_GUARD=1 FM_FAKE_PANE_PATH="$CASE/wt" TMUX=fake,1,0 \
      bash "$ROOT/bin/fm-teardown.sh" "$TASK" 2>&1) || fail "real teardown failed: $out"
    assert_equals "$TODO" "$(jq -r '.[0].state.id' "$CASE/issues.json")" 'teardown of a ship without commits queues issue'
    assert_equals 1 "$(jq -s '[.[] | select(.query | startswith("mutation Comment"))] | length' "$CASE/requests")" 'zero-work teardown comments once'
  elif [ "$failure" = merge-commit ] || [ "$failure" = fast-forward ]; then
    # A PR merged without a recorded pr= leaves the ship's commits in the base.
    printf 'merged change\n' > "$CASE/wt/change"
    git -C "$CASE/wt" add change
    git -C "$CASE/wt" -c user.name=Test -c user.email=test@example.invalid commit -qm 'Test change'
    git -C "$CASE/wt" push -q origin "HEAD:refs/heads/fm/$TASK"
    if [ "$failure" = merge-commit ]; then
      git -C "$CASE/sample" -c user.name=Test -c user.email=test@example.invalid merge -q --no-ff -m 'Merge pull request' "fm/$TASK"
    else
      git -C "$CASE/sample" merge -q --ff-only "fm/$TASK"
    fi
    git -C "$CASE/sample" push -q origin main
    printf 'count: 1\npull_requests[1]{number,title,state,author,draft,review}:\n  7,Sample work,merged,example,no,none\n' > "$CASE/pr-list"
    out=$(run env FM_SPAWN_NO_GUARD=1 FM_FAKE_PANE_PATH="$CASE/wt" TMUX=fake,1,0 \
      bash "$ROOT/bin/fm-teardown.sh" "$TASK" 2>&1) || fail "real teardown failed: $out"
    assert_equals "$STARTED" "$(jq -r '.[0].state.id' "$CASE/issues.json")" "$failure landing without recorded PR keeps status"
  fi
done
pass 'real spawn reads Loop metadata before dispatch and syncs after it; unreadable preflight refuses launch; teardown demotes only unlanded work'

for attached in none other same slash; do
  make_case "merge-attach-$attached"
  seed_issue started
  tasks update "$TASK" --body 'Linear issue: ABC-42' >/dev/null
  case "$attached" in
    other) printf '["https://github.com/example/sample/pull/8"]\n' > "$CASE/attachments.json" ;;
    same) printf '["%s"]\n' "$PR" > "$CASE/attachments.json" ;;
    slash) printf '["%s/"]\n' "$PR" > "$CASE/attachments.json" ;;
  esac
  sync_event merge "$TASK" "$PR"
  assert_equals "$DONE" "$(jq -r '.[0].state.id' "$CASE/issues.json")" "$attached attachment still completes the issue"
  case "$attached" in
    none|other) assert_equals 1 "$(count 'mutation AttachPR')" "$attached attachment attaches the PR" ;;
    *) assert_equals 0 "$(count 'mutation AttachPR')" "$attached attachment is not attached twice" ;;
  esac
done
make_case merge-attach-lookup-fails
seed_issue started
tasks update "$TASK" --body 'Linear issue: ABC-42' >/dev/null
touch "$CASE/attachments-fail"
sync_event merge "$TASK" "$PR"
assert_equals 1 "$(count 'mutation AttachPR')" 'a failed attachment lookup still attaches the PR'
pass 'merge attaches the PR only when the issue does not already have it'

for kind in review mixed-case preview progress todo other; do
  make_case "relaunch-$kind"
  seed_issue started
  case "$kind" in
    review) seed_review ;;
    mixed-case) jq '.[0].state={id:"review",name:"iN rEvIeW",type:"started"}' "$CASE/issues.json" > "$CASE/new"; mv "$CASE/new" "$CASE/issues.json" ;;
    preview) jq '.[0].state={id:"preview",name:"Preview Deployment",type:"started"}' "$CASE/issues.json" > "$CASE/new"; mv "$CASE/new" "$CASE/issues.json" ;;
    progress) ;;
    todo) seed_issue unstarted ;;
    other) jq '.[0].state={id:"blocked",name:"Blocked",type:"started"}' "$CASE/issues.json" > "$CASE/new"; mv "$CASE/new" "$CASE/issues.json" ;;
  esac
  tasks update "$TASK" --body 'Linear issue: ABC-42' >/dev/null
  run env FM_LINEAR_RELAUNCH=1 bash "$ROOT/bin/fm-linear-lib.sh" spawn "$TASK"
  if [ "$kind" = review ] || [ "$kind" = mixed-case ]; then
    assert_equals review "$(jq -r '.[0].state.id' "$CASE/issues.json")" 'relaunch leaves a ticket in review'
    assert_equals 0 "$(mutations)" 'relaunch of a review ticket writes nothing'
    sync_event spawn "$TASK"
    assert_equals "$STARTED" "$(jq -r '.[0].state.id' "$CASE/issues.json")" 'a first spawn still starts a review ticket'
  else
    assert_equals "$STARTED" "$(jq -r '.[0].state.id' "$CASE/issues.json")" "relaunch moves a $kind ticket to In Progress"
  fi
done
pass 'relaunch keeps an In Review ticket in review; other tickets and first spawns still start'

for case_name in closed merged open lookup-fails completed unstarted progress held; do
  make_case "closed-$case_name"
  seed_review
  tasks update "$TASK" --body 'Linear issue: ABC-42' >/dev/null
  printf 'pull_request:\n  state: closed\n' > "$CASE/pr-state"
  expected=$TODO
  case "$case_name" in
    merged) printf 'state: merged\n' > "$CASE/pr-state"; expected=review ;;
    open) printf 'state: open\n' > "$CASE/pr-state"; expected=review ;;
    lookup-fails) touch "$CASE/forge-fail"; expected=review ;;
    completed) seed_issue completed; expected=old ;;
    unstarted) seed_issue unstarted; expected=old ;;
    progress) seed_issue started; expected=$TODO ;;
    held)
      run bash "$ROOT/bin/fm-captain-hold.sh" hold "$TASK" --reason 'Choose an option' >/dev/null
      expected=review
      ;;
  esac
  before=$(count 'mutation Comment')
  sync_event closed "$TASK" "$PR"
  assert_equals "$expected" "$(jq -r '.[0].state.id' "$CASE/issues.json")" "closed PR with $case_name ticket"
  if [ "$expected" = "$TODO" ]; then
    assert_equals "$((before + 1))" "$(count 'mutation Comment')" 'closed PR comments once'
    sync_event closed "$TASK" "$PR"
    assert_equals "$((before + 1))" "$(count 'mutation Comment')" 'repeat does not comment again'
  else
    assert_equals "$before" "$(count 'mutation Comment')" "$case_name ticket gets no reason comment"
  fi
done
pass 'a closed unmerged PR returns started tickets to Todo once; every other state keeps its status'

make_case closed-scout-and-exclusion
seed_review
tasks update "$TASK" --body 'Linear issue: ABC-42' --kind scout >/dev/null
printf 'state: closed\n' > "$CASE/pr-state"
sync_event closed "$TASK" "$PR" 2>/dev/null
assert_equals review "$(jq -r '.[0].state.id' "$CASE/issues.json")" 'scouts never sync a closed PR'
make_case closed-excluded
seed_review
tasks update "$TASK" --body 'Linear issue: ABC-42' >/dev/null
printf 'exclude_task=w*\n' >> "$HOME_DIR/config/linear"
printf 'state: closed\n' > "$CASE/pr-state"
sync_event closed "$TASK" "$PR" 2>/dev/null
assert_equals 0 "$(wc -l < "$CASE/requests" | tr -d ' ')" 'excluded work makes no API call for a closed PR'
pass 'closed-PR sync honors scouts and task exclusions'

make_case closed-heartbeat
seed_review
tasks update "$TASK" --body 'Linear issue: ABC-42' >/dev/null
printf 'state: closed\n' > "$CASE/pr-state"
write_ship_meta() {
  fm_write_meta "$HOME_DIR/state/$TASK.meta" 'kind=ship' 'backend=tmux' 'window=fm-work' "harness=${1:-claude}" 'spawn_gen=example' "pr=$PR"
}
write_ship_meta
printf 'example\n' > "$HOME_DIR/state/$TASK.busy-gen"
printf 'v1 gen=example seq=1 state=busy source=claude-hook event=UserPromptSubmit ts=1\n' > "$HOME_DIR/state/$TASK.busy-state"
sync_event tick
assert_equals review "$(jq -r '.[0].state.id' "$CASE/issues.json")" 'a busy worker keeps its ticket despite a closed PR'
write_ship_meta grok
printf 'v1 gen=example seq=2 state=idle source=claude-hook event=Stop ts=2\n' > "$HOME_DIR/state/$TASK.busy-state"
sync_event tick
assert_equals review "$(jq -r '.[0].state.id' "$CASE/issues.json")" 'a live harness without busy hooks is never judged idle'
write_ship_meta
printf 'state: open\n' > "$CASE/pr-state"
sync_event tick
assert_equals review "$(jq -r '.[0].state.id' "$CASE/issues.json")" 'an open PR keeps its ticket'
printf 'state: closed\n' > "$CASE/pr-state"
sync_event tick
assert_equals "$TODO" "$(jq -r '.[0].state.id' "$CASE/issues.json")" 'idle worker with a closed PR returns the ticket to Todo'
assert_equals 1 "$(count 'mutation Comment')" 'heartbeat comments once'
before=$(mutations)
rm -f "$HOME_DIR/state/.linear-cursor"
sync_event tick
assert_equals "$before" "$(mutations)" 'a closed PR already in Todo makes no further mutations'
printf 'state: open\n' > "$CASE/pr-state"
seed_review
sync_event tick
assert_equals review "$(jq -r '.[0].state.id' "$CASE/issues.json")" 'a reopened PR stays in review'
printf 'state: closed\n' > "$CASE/pr-state"
sync_event tick
assert_equals "$TODO" "$(jq -r '.[0].state.id' "$CASE/issues.json")" 'closing the reopened PR returns its ticket to Todo again'
assert_equals 2 "$(count 'mutation Comment')" 'each closure comments once'
pass 'heartbeat reconciles repeated PR closures without duplicate transitions or comments'

for harness in claude grok; do
  make_case "closed-dead-$harness"
  seed_review
  tasks update "$TASK" --body 'Linear issue: ABC-42' >/dev/null
  printf 'state: closed\n' > "$CASE/pr-state"
  write_ship_meta "$harness"
  printf '#!/usr/bin/env bash\nexit 1\n' > "$FAKEBIN/tmux"
  sync_event tick
  assert_equals "$TODO" "$(jq -r '.[0].state.id' "$CASE/issues.json")" "a dead $harness endpoint returns a closed-PR ticket to Todo"
  assert_equals 1 "$(count 'mutation Comment')" 'a dead endpoint closure comments once'
done
pass 'dead endpoints reconcile closed PRs with or without harness hooks'

for pr_state in closed merged; do
  make_case "real-teardown-$pr_state"
  fm_test_spawn_home "$HOME_DIR" claude
  printf '%s\n' "$$" > "$HOME_DIR/state/.lock"
  fm_test_spawn_brief "$HOME_DIR" "$TASK" 'Exercise closed-PR teardown sync.'
  fm_git_worktree "$CASE/sample" "$CASE/wt" "fm/$TASK"
  run env FM_SPAWN_NO_GUARD=1 FM_FAKE_PANE_PATH="$CASE/wt" TMUX=fake,1,0 \
    HOME="$HOME_DIR/user-home" CLAUDE_CONFIG_DIR='' \
    bash "$ROOT/bin/fm-spawn.sh" "$TASK" "$CASE/sample" --mode direct-PR --yolo off >/dev/null 2>&1 \
    || fail 'real spawn failed'
  jq '.[0].state={id:"review",name:"In Review",type:"started"}' "$CASE/issues.json" > "$CASE/new"
  mv "$CASE/new" "$CASE/issues.json"
  printf 'pr=%s\n' "$PR" >> "$HOME_DIR/state/$TASK.meta"
  printf 'state: %s\n' "$pr_state" > "$CASE/pr-state"
  out=$(run env FM_SPAWN_NO_GUARD=1 FM_FAKE_PANE_PATH="$CASE/wt" TMUX=fake,1,0 \
    bash "$ROOT/bin/fm-teardown.sh" "$TASK" --force 2>&1) || fail "real teardown failed: $out"
  if [ "$pr_state" = closed ]; then
    assert_equals "$TODO" "$(jq -r '.[0].state.id' "$CASE/issues.json")" 'teardown of a closed-PR ship returns its ticket to Todo'
  else
    assert_equals review "$(jq -r '.[0].state.id' "$CASE/issues.json")" 'teardown of a merged-PR ship leaves its ticket'
  fi
done
pass 'real teardown syncs a closed unmerged PR and leaves a merged one alone'


for event in idle teardown; do
  make_case "$event"
  seed_issue started
  tasks update "$TASK" --body 'Linear issue: ABC-42' >/dev/null
  sync_event "$event" "$TASK"
  assert_equals "$TODO" "$(jq -r '.[0].state.id' "$CASE/issues.json")" "$event queues inactive work"
  assert_equals 1 "$(jq -s '[.[] | select(.query | startswith("mutation Comment"))] | length' "$CASE/requests")" 'reason comment'
  before=$(mutations)
  sync_event "$event" "$TASK"
  assert_equals "$before" "$(mutations)" 'repeat does not comment again'
  seed_issue completed
  sync_event "$event" "$TASK"
  assert_equals completed "$(jq -r '.[0].state.type' "$CASE/issues.json")" 'completed work stays completed'
done
pass 'inactive and unlanded work returns to Todo with one reason; repeats and completed issues are safe'

for guard in review held; do
  make_case "keep-$guard"
  seed_issue started
  tasks update "$TASK" --body 'Linear issue: ABC-42' >/dev/null
  if [ "$guard" = review ]; then
    jq '.[0].state.id="review"' "$CASE/issues.json" > "$CASE/new"
    mv "$CASE/new" "$CASE/issues.json"
  else
    run bash "$ROOT/bin/fm-captain-hold.sh" hold "$TASK" --reason 'Choose an option' >/dev/null
  fi
  for event in idle teardown; do
    sync_event "$event" "$TASK"
    assert_equals started "$(jq -r '.[0].state.type' "$CASE/issues.json")" "$guard issue survives $event"
  done
  assert_equals 0 "$(jq -s '[.[] | select(.query | startswith("mutation Comment"))] | length' "$CASE/requests")" "$guard issue gets no reason comment"
done
pass 'other started states and captain-held work keep their status'

make_case dependencies
seed_issue started
tasks update "$TASK" --body 'Linear issue: ABC-42' >/dev/null
tasks add prerequisite 'ABC-43 prerequisite' --repo sample --kind ship >/dev/null
jq '. + [.[0] | .id="00000000-0000-4000-8000-000000000011" | .identifier="ABC-43"]' "$CASE/issues.json" > "$CASE/new"
mv "$CASE/new" "$CASE/issues.json"
run bash "$ROOT/bin/fm-tasks-axi.sh" block "$TASK" --by prerequisite >/dev/null
assert_equals 1 "$(jq length "$CASE/relations.json")" 'real backlog block creates relation'
assert_equals '00000000-0000-4000-8000-000000000011' "$(jq -r '.[0].issueId' "$CASE/relations.json")" 'blocker is the source'
assert_equals '00000000-0000-4000-8000-000000000010' "$(jq -r '.[0].relatedIssueId' "$CASE/relations.json")" 'dependent is the target'
run bash "$ROOT/bin/fm-tasks-axi.sh" block "$TASK" --by prerequisite >/dev/null
assert_equals 1 "$(jq length "$CASE/relations.json")" 'repeat block is idempotent'
run bash "$ROOT/bin/fm-tasks-axi.sh" unblock "$TASK" --by prerequisite >/dev/null
assert_equals 0 "$(jq length "$CASE/relations.json")" 'explicit unblock removes owned relation'
run bash "$ROOT/bin/fm-tasks-axi.sh" block "$TASK" --by prerequisite >/dev/null
tasks "done" prerequisite >/dev/null
sync_event tick
assert_equals 0 "$(jq length "$CASE/relations.json")" 'heartbeat removes dependency cleared by completion'
# A manually authored relation is outside this integration's ownership.
printf '[{"id":"manual","type":"blocks","issueId":"00000000-0000-4000-8000-000000000011","relatedIssueId":"00000000-0000-4000-8000-000000000010"}]' > "$CASE/relations.json"
tasks reopen prerequisite >/dev/null
run bash "$ROOT/bin/fm-tasks-axi.sh" block "$TASK" --by prerequisite >/dev/null
run bash "$ROOT/bin/fm-tasks-axi.sh" unblock "$TASK" --by prerequisite >/dev/null
assert_equals manual "$(jq -r '.[0].id' "$CASE/relations.json")" 'unrelated relation is preserved'
assert_equals started "$(jq -r '.[0].state.type' "$CASE/issues.json")" 'dependencies leave workflow state unchanged'
pass 'real block/unblock and dependency completion sync directional owned relations without changing status'


for guard in triage unmapped unlinked; do
  make_case "dependency-$guard"
  seed_issue started
  tasks update "$TASK" --body 'Linear issue: ABC-42' >/dev/null
  tasks add prerequisite 'ABC-43 prerequisite' --repo sample --kind ship >/dev/null
  jq '. + [.[0] | .id="00000000-0000-4000-8000-000000000011" | .identifier="ABC-43"]' "$CASE/issues.json" > "$CASE/new"
  mv "$CASE/new" "$CASE/issues.json"
  case "$guard" in
    triage)
      jq '.[1].state.type="triage"' "$CASE/issues.json" > "$CASE/new"
      mv "$CASE/new" "$CASE/issues.json"
      ;;
    unmapped) tasks update prerequisite --repo private-sample >/dev/null ;;
    unlinked) tasks update prerequisite --title 'Unlinked prerequisite' >/dev/null ;;
  esac
  run bash "$ROOT/bin/fm-tasks-axi.sh" block "$TASK" --by prerequisite >/dev/null
  assert_equals 0 "$(mutations)" "$guard dependency never mutates Linear"
done
pass 'Triage, unmapped and unlinked dependencies never mutate Linear'

make_case periodic-idle
seed_issue started
tasks update "$TASK" --body 'Linear issue: ABC-42' >/dev/null
fm_write_meta "$HOME_DIR/state/$TASK.meta" 'kind=ship' 'backend=tmux' 'window=fm-work' 'harness=claude' 'spawn_gen=example'
# A sorted-earlier non-ship record must not consume the heartbeat.
fm_write_meta "$HOME_DIR/state/aaa-scout.meta" 'kind=scout' 'backend=tmux' 'window=fm-aaa-scout'
printf 'example\n' > "$HOME_DIR/state/$TASK.busy-gen"
printf 'v1 gen=example seq=1 state=idle source=claude-hook event=Stop ts=1\n' > "$HOME_DIR/state/$TASK.busy-state"
sync_event tick
assert_equals started "$(jq -r '.[0].state.type' "$CASE/issues.json")" 'first idle observation waits a day'
[ -f "$HOME_DIR/state/$TASK.linear-idle" ] || fail 'idle observation missing'
# Age only the observed idle interval; the classifier still reads real fixture records.
{ head -1 "$HOME_DIR/state/$TASK.linear-idle"; echo 1; } > "$CASE/idle"
mv "$CASE/idle" "$HOME_DIR/state/$TASK.linear-idle"
fm_test_track_watcher_state "$HOME_DIR/state"
# Exercise the actual heartbeat hook, bounded even when there is nothing to wake.
watch_rc=0
# shellcheck disable=SC2016 # The child expands its own positional arguments.
run env FM_HEARTBEAT=0 FM_HEARTBEAT_MAX=0 FM_POLL=0.1 FM_CHECK_INTERVAL=999999 \
  bash -c '. "$1/bin/fm-timeout-lib.sh"; fm_run_timed 15 bash "$1/bin/fm-watch.sh"' _ "$ROOT" \
  > "$CASE/idle-watch.out" 2> "$CASE/idle-watch.err" || watch_rc=$?
case "$watch_rc" in 0|124|137) ;; *) fail 'idle heartbeat watcher failed' ;; esac
assert_equals "$TODO" "$(jq -r '.[0].state.id' "$CASE/issues.json")" 'day-old idle is returned to Todo'
seed_issue started
printf 'v1 gen=example seq=2 state=busy source=claude-hook event=UserPromptSubmit ts=2\n' > "$HOME_DIR/state/$TASK.busy-state"
sync_event tick
assert_equals started "$(jq -r '.[0].state.type' "$CASE/issues.json")" 'busy worker stays started'
[ ! -e "$HOME_DIR/state/$TASK.linear-idle" ] || fail 'busy activity did not reset idle interval'
printf 'v1 gen=wrong seq=2 state=idle source=claude-hook event=Stop ts=2\n' > "$HOME_DIR/state/$TASK.busy-state"
sync_event tick
[ ! -e "$HOME_DIR/state/$TASK.linear-idle" ] || fail 'unknown state counted as idle'
printf 'v1 gen=example seq=3 state=idle source=claude-hook event=Stop ts=3\n' > "$HOME_DIR/state/$TASK.busy-state"
for skip in 'harness=grok' "pr=$PR"; do
  fm_write_meta "$HOME_DIR/state/$TASK.meta" 'kind=ship' 'backend=tmux' 'window=fm-work' 'harness=claude' 'spawn_gen=example' "$skip"
  sync_event tick
  [ ! -e "$HOME_DIR/state/$TASK.linear-idle" ] || fail "$skip counted toward idle"
done
pass 'periodic semantic idle check requires a full day and resets on activity, unknown state, hookless harness or recorded PR'

make_case heartbeat-quiet
printf 'exclude_task=private-*\n' >> "$HOME_DIR/config/linear"
tasks add private-work 'Private work' --repo sample --kind ship >/dev/null
fm_write_meta "$HOME_DIR/state/private-work.meta" 'kind=ship' 'backend=tmux' 'window=fm-private-work' 'harness=claude' 'spawn_gen=example'
touch "$HOME_DIR/state/gone.linear-dependencies"
out=$(sync_event tick 2>&1)
assert_equals '' "$out" 'heartbeat skips excluded work quietly'
[ ! -e "$HOME_DIR/state/gone.linear-dependencies" ] || fail 'dependency record for a removed task was kept'
rm -f "$HOME_DIR/state/.linear-cursor"
touch "$HOME_DIR/state/$TASK.linear-dependencies" "$CASE/slow"
sync_event tick 2>/dev/null
assert_equals "$TASK" "$(cat "$HOME_DIR/state/.linear-cursor")" 'timed-out task does not hold the rotation'
pass 'heartbeat is quiet for expected skips, retires orphaned records, and moves past a timed-out task'

make_case heartbeat-no-key
fm_write_meta "$HOME_DIR/state/$TASK.meta" 'kind=ship' 'backend=tmux' 'window=fm-work' 'harness=claude' 'spawn_gen=example'
out=$(run env -u FM_LINEAR_API_KEY bash "$ROOT/bin/fm-linear-lib.sh" tick 2>&1)
assert_equals '' "$out" 'heartbeat with nothing due is silent without a key'
rm -f "$HOME_DIR/state/.linear-cursor"
touch "$HOME_DIR/state/$TASK.linear-dependencies"
out=$(run env -u FM_LINEAR_API_KEY bash "$ROOT/bin/fm-linear-lib.sh" tick 2>&1)
assert_equals 'linear: sync off (no key)' "$out" 'due heartbeat reports the missing key once'
assert_equals 0 "$(wc -l < "$CASE/requests" | tr -d ' ')" 'missing key makes no API call'
pass 'heartbeat reports a missing key only when a refresh is due'

make_case heartbeat-lock
fm_write_meta "$HOME_DIR/state/$TASK.meta" 'kind=ship' 'backend=tmux' 'window=fm-work' 'harness=claude' 'spawn_gen=example'
# shellcheck disable=SC2016 # The child expands its own positional arguments.
run bash -c '. "$1/bin/fm-wake-lib.sh"; fm_lock_acquire_wait "$2"; touch "$3"; exec sleep 30' \
  _ "$ROOT" "$HOME_DIR/state/.control-$TASK.lock" "$CASE/locked" &
holder=$!
until [ -e "$CASE/locked" ]; do sleep 0.1; done
before=$SECONDS
out=$(sync_event tick 2>&1)
kill "$holder" 2>/dev/null || true
wait "$holder" 2>/dev/null || true
assert_equals '' "$out" 'heartbeat with nothing due ignores a held lifecycle lock'
[ "$((SECONDS - before))" -lt 5 ] || fail 'heartbeat waited on a held lifecycle lock'
pass 'heartbeat takes the lifecycle lock only when a task has work due'

make_case closed-ticket-check
seed_issue completed
tasks update "$TASK" --body 'Linear issue: ABC-42' >/dev/null
fm_write_meta "$HOME_DIR/state/$TASK.meta" 'kind=ship' 'backend=tmux' 'window=fm-work' 'harness=claude' \
  'spawn_gen=example' "pr=$PR"
printf 'state: open\n' > "$CASE/pr-state"
out=$(sync_event closed-tickets 2>&1)
assert_contains "$out" "ticket-closed: $TASK reported: kept: its PR $PR is still open" 'an open PR keeps a closed-ticket task'
assert_equals '' "$(sed -n 's/^observed_at=//p' "$HOME_DIR/state/$TASK.ticket-closed")" \
  'an open PR records no completion time'
assert_equals 0 "$(mutations)" 'the closed-ticket check never writes Linear'
out=$(sync_event closed-tickets 2>&1)
assert_equals '' "$out" 'an unchanged open PR is reported once'
printf 'exclude_task=wo*\n' >> "$HOME_DIR/config/linear"
rm "$HOME_DIR/state/$TASK.ticket-closed"
before=$(count 'query Closure')
out=$(sync_event closed-tickets 2>&1)
assert_equals '' "$out" 'excluded work is skipped quietly'
assert_equals "$before" "$(count 'query Closure')" 'excluded work is not read'
printf 'bad line\n' > "$HOME_DIR/config/linear-tickets"
out=$(sync_event closed-tickets 2>&1)
assert_equals 'ticket-closed: config/linear-tickets has a malformed line; nothing was checked' "$out" \
  'a malformed workspace line stops the check'
pass 'the closed-ticket check reads Linear only, keeps a task whose PR is open, and honors exclusions'

make_case timeout
touch "$CASE/slow"
before=$SECONDS
out=$(sync_event spawn "$TASK" 2>&1)
assert_contains "$out" 'timed out' 'whole event timeout'
[ "$((SECONDS - before))" -le 15 ] || fail 'sync exceeded whole-event bound'
pass 'hung API is bounded and cannot fail the lifecycle'

printf '\nAll Linear sync tests passed.\n'
