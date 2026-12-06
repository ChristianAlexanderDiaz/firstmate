#!/usr/bin/env bash
# fm-linear-lib.sh - Linear lifecycle sync and intake/dispatch metadata.
# Usage: fm-linear-lib.sh spawn|merge|closed|hold|release|idle|teardown|dependencies|refresh <task-id> [pr-url]
#        fm-linear-lib.sh tick
#        fm-linear-lib.sh closed-tickets
#        fm-linear-lib.sh intake|dispatch <task-id>
# intake uses explicit backlog lines Linear priority: 1..4, Linear estimate:
# 1|2|3|5 and Loop: agent|agent-reviewed|milestones|Christian as defaults for
# missing fields before the first metadata snapshot, creating an unstarted
# ticket when needed. Priority 0 means no default. Existing values win.
# Loop finish: names a test-decidable check (never executed by this script).
# An initial local check is retained as Loop local finish: until a remote
# declaration supersedes it. Loop finish: then records only the effective check.
# dispatch reads these fields before launch, saves them in the backlog, and
# prints a worker instruction overlay. Agent without a declared check becomes
# milestones; Christian records a captain hold and returns 25 without launch.
# Unlike lifecycle events, intake and dispatch propagate sync errors so
# configured work cannot launch unread.
# Loop cycle: and Loop sort: are read-only cycle start/manual order snapshots.
# FM_HOME and FM_{STATE,DATA,CONFIG}_OVERRIDE address the owning home.
# FM_LINEAR_TEARDOWN_{BRANCH,REPO} name a zero-work teardown's branch and clone;
# its issue is demoted only after a GitHub lookup there lists no merged PR.
# Configuration schema: docs/configuration.md, "Linear sync".
#
# Call lifecycle events only AFTER the local lifecycle action succeeds. Every
# lifecycle invocation returns zero, emits at most one generic diagnostic, and bounds the
# entire attempt (including credentials, backlog and forge reads) to 10 seconds.
# No API response, credential-command output or curl error is printed.
# The key travels to curl through its header stdin, never argv or a file.
#
# Linkage is a `Linear issue: ABC-123` line in the existing backlog body.
# A deterministic client issue UUID, derived from the data root, task and team,
# prevents duplicate creation after an ambiguous timeout or failed link write.
# Only intake and spawn create; dispatch refuses a missing mapped issue, while
# other events skip work without an existing issue.
# `closed` returns a started issue (In Progress or a review state) to Todo when
# its recorded PR is closed without merging and no worker is on it. Teardown
# produces it with the recorded PR URL; the heartbeat produces it for a ship
# whose worker the busy classifier reports idle or dead.
# A relaunch (FM_LINEAR_RELAUNCH=1) preserves a started In Review issue.
# `merge` skips an attachment the issue already has for that PR URL. While the
# ship declares steps left after merge (bin/fm-merge-steps-lib.sh), it selects
# In Progress instead of Done and records <id>.linear-merge before any network
# call. The team's GitHub automation can move the issue after that first write
# and is never changed here, so the first heartbeat at least a minute later
# repeats the merge event once, retiring the record when it succeeds or the work
# is excluded, unmapped, unlinked, ambiguous, Triage, or without a credential.
# Idle and teardown demotion leave a recorded next stage that still lists steps.
# Private runtime records: <id>.linear-idle stores observation signature and
# epoch, <id>.linear-dependencies keeps dependency clearing eligible after the
# worker ends, <id>.linear-merge stores that pending confirmation's epoch and PR
# URL, and .linear-cursor rotates the existing heartbeat over tasks.
# Dependencies use deterministic home/source/target UUIDs; only owned blocking
# relations are removed. No issue is deleted.
# Triage issues and excluded/unmapped work are never mutated.
# State choices and additive/subtractive label updates do not write cycles.
#
# --run is the internal bounded child, not a lifecycle entry point. The hold,
# relaunch, teardown and merge-poll producers set FM_LINEAR_CONTROL_LOCK_HELD=1 while
# holding the task's control lock; other callers acquire that same lock before
# reading/updating its body.
#
# closed-tickets is the watcher heartbeat's closed-ticket check. It reads Linear
# and never writes it. config/linear's key (FM_LINEAR_API_KEY or its
# key_command, as for sync) reads that workspace, and
# each config/linear-tickets line `<TEAM>[,<TEAM>...]=<key command>` reads the
# named teams of another workspace; a team named there never falls back to
# another key. A local ship or scout links to its ticket by its backlog body's
# `Linear issue:` line, else by a task id that is the identifier in any letter
# case; config/linear exclude_task patterns stay excluded. A ticket whose state
# is completed (done) or canceled (canceled, duplicate), or that was once
# assigned to the key's own user and no longer is (unassigned), is recorded in
# state/<id>.ticket-closed with the spawn generation and observation time; a
# ticket that reads open again removes it. A ship's recorded PR must read
# closed without a merge: a merged one belongs to the merge watch, and an open
# one keeps the task. In a home with config/auto-teardown the record completes
# the task for bin/fm-auto-teardown.sh, which cleans it up through ordinary
# teardown under a "no PR merged" backlog note; the landed-work test still
# decides. A task kept for any lasting reason (unlanded work, an open PR,
# captain call or decision, a missing report, automatic cleanup off) is reported
# once per generation, ticket, verdict and reason as a `check: ticket-closed`
# notification. A run visits at most 20 tasks, starts none after 60 seconds,
# and rotates state/.ticket-closed-cursor.

fm_linear_api() {  # <query> <variables-json>; sets LINEAR_RESPONSE
  local payload
  payload=$(jq -cn --arg query "$1" --argjson variables "$2" '{query:$query,variables:$variables}')
  LINEAR_RESPONSE=$(printf 'Authorization: %s\n' "$LINEAR_KEY" |
    curl -q --silent --fail --connect-timeout 3 --max-time 10 \
      --header @- --header 'Content-Type: application/json' \
      --data-binary "$payload" https://api.linear.app/graphql) || return 1
  printf '%s' "$LINEAR_RESPONSE" | jq -e '(.errors // [] | length) == 0 and (.data | type == "object")' >/dev/null
}

fm_linear_field() {  # <tasks-axi-show> <field>
  local value
  value=$(printf '%s\n' "$1" | sed -n "s/^  $2: //p" | head -1)
  case "$value" in
    \"*\") printf '%s' "$value" | jq -er 'select(type == "string")' ;;
    -) printf '' ;;
    *) printf '%s' "$value" ;;
  esac
}

fm_linear_candidates() {  # <text>; one distinct identifier per line
  printf '%s' "$1" | jq -Rrs --argjson teams "$LINEAR_TEAMS" '
    [scan("(?<![A-Za-z0-9])[A-Z][A-Z0-9]*-[0-9]+(?![A-Za-z0-9])")
      | . as $id | select(any($teams[]; .key == ($id | split("-")[0])))] | unique | .[]'
}

fm_linear_state() {  # <team-id> <started|completed|unstarted>
  local name
  case "$2" in started) name='In Progress' ;; completed) name=Done ;; unstarted) name=Todo ;; esac
  printf '%s' "$LINEAR_TEAMS" | jq -er --arg team "$1" --arg type "$2" --arg name "$name" '
    [.[] | select(.id == $team) | .states.nodes[] | select(.type == $type)] |
    ([.[] | select(.name == $name)][0].id // .[0].id) | select(type == "string" and length > 0)'
}

fm_linear_closing_references() {  # <text>; identifiers named by a closing keyword
  printf '%s' "$1" | jq -Rrs '
    [scan("(?<![A-Za-z])(?i:fixes|closes|resolves):?\\s+([A-Z][A-Z0-9]*-[0-9]+)(?![A-Za-z0-9])") | .[0]] | .[]'
}

fm_linear_pr_body() {  # <url>; read only the supported forge's complete PR body
  local record
  fm_pr_url_parse "$1" || return 1
  case "$FM_PR_PROVIDER" in
    github)
      record=$(gh-axi pr view "$FM_PR_NUMBER" --repo "$FM_PR_PATH" --hostname "$FM_PR_HOST" --full) || return 1
      printf '%s\n' "$record" | grep -q '^  body: ' || return 1
      fm_linear_field "$record" body
      ;;
    gitlab) glab mr view "$FM_PR_NUMBER" --repo "$FM_PR_HOST/$FM_PR_PATH" --output json | jq -er '.description' ;;
    *) return 1 ;;
  esac
}

# Deterministic UUIDs let retries recognize only relations owned by this home.
fm_linear_relation_id() {
  printf '%s\n%s\n%s' "$1" "$2" "$3" |
    perl -MDigest::SHA=sha256_hex -e 'local $/; my $h=sha256_hex(<STDIN>); printf "%s-%s-4%s-8%s-%s", substr($h,0,8),substr($h,8,4),substr($h,13,3),substr($h,17,3),substr($h,20,12)'
}

# shellcheck disable=SC2016
fm_linear_dependencies() {  # <data> <state> <task> <row> <issue-id>
  local data=$1 state=$2 task=$3 row=$4 target=$5 active dep other text candidates project kind pattern skip
  local existing desired='[]' source relation record type
  active=$(fm_linear_field "$row" blocked_by)
  # The marker keeps queued tasks in the heartbeat rotation after their worker
  # disappears, until every owned relation has been removed.
  [ "$active" != none ] || active=''
  [ -n "$active" ] || [ -f "$state/$task.linear-dependencies" ] || return 0
  touch "$state/$task.linear-dependencies"
  fm_linear_api 'query Relations($id:String!){issue(id:$id){inverseRelations(first:250){nodes{id type issue{id state{type}}} pageInfo{hasNextPage}}}}' \
    "$(jq -cn --arg id "$target" '{id:$id}')"
  existing=$(printf '%s' "$LINEAR_RESPONSE" | jq -ec '.data.issue.inverseRelations | select(.pageInfo.hasNextPage == false) | .nodes')
  while IFS= read -r dep; do
    [ -n "$dep" ] || continue
    case "$dep" in *[!A-Za-z0-9._-]*) return 1 ;; esac
    other=$(fm_backlog_row_show "$data" "$dep" --full) || {
      printf '%s\n' "$other" | grep -q '^code: NOT_FOUND$' || return 1
      continue
    }
    project=$(fm_linear_field "$other" repo); kind=$(fm_linear_field "$other" kind)
    case "$kind" in scout|secondmate) continue ;; esac
    skip=0
    while IFS= read -r pattern; do
      # shellcheck disable=SC2254
      case "$dep" in $pattern) skip=1 ;; esac
    done < <(printf '%s' "$LINEAR_CONFIG" | jq -r '.[] | select(.key == "exclude_task") | .value')
    [ "$skip" = 0 ] || continue
    printf '%s' "$LINEAR_CONFIG" | jq -e --arg project "$project" '
      any(.[]; .key == "project" and (.value | split("|")[0]) == $project)' >/dev/null || continue
    text=$(fm_linear_field "$other" body)
    candidates=$(printf '%s\n' "$text" | sed -n 's/^Linear issue: //p')
    [ -n "$candidates" ] || candidates=$(fm_linear_candidates "$dep"$'\n'"$(fm_linear_field "$other" title)"$'\n'"$text")
    case "$candidates" in ''|*$'\n'*) continue ;; esac
    [ "$(fm_linear_candidates "$candidates")" = "$candidates" ] || continue
    fm_linear_api 'query Issue($id:String!){issue(id:$id){id identifier team{id} state{id name type}}}' \
      "$(jq -cn --arg id "$candidates" '{id:$id}')"
    printf '%s' "$LINEAR_RESPONSE" | jq -e --argjson teams "$LINEAR_TEAMS" \
      '.data.issue.team.id as $id | any($teams[]; .id == $id)' >/dev/null
    source=$(printf '%s' "$LINEAR_RESPONSE" | jq -er '.data.issue.id')
    type=$(printf '%s' "$LINEAR_RESPONSE" | jq -er '.data.issue.state.type')
    [ "$type" != triage ] || continue
    [ "$source" != "$target" ] || continue
    relation=$(fm_linear_relation_id "$(cd "$data" && pwd -P)" "$source" "$target")
    desired=$(printf '%s' "$desired" | jq -c --arg id "$relation" '. + [$id]')
    printf '%s' "$existing" | jq -e --arg source "$source" 'any(.[]; .type == "blocks" and .issue.id == $source)' >/dev/null && continue
    fm_linear_api 'mutation Block($input:IssueRelationCreateInput!){issueRelationCreate(input:$input){success}}' \
      "$(jq -cn --arg id "$relation" --arg source "$source" --arg target "$target" '{input:{id:$id,issueId:$source,relatedIssueId:$target,type:"blocks"}}')"
    printf '%s' "$LINEAR_RESPONSE" | jq -e '.data.issueRelationCreate.success == true' >/dev/null
  done < <(printf '%s\n' "$active" | tr ',' '\n' | sed 's/^ *//;s/ *$//')
  while IFS= read -r record; do
    source=$(printf '%s' "$record" | jq -r '.issue.id')
    relation=$(printf '%s' "$record" | jq -r '.id')
    [ "$relation" = "$(fm_linear_relation_id "$(cd "$data" && pwd -P)" "$source" "$target")" ] || continue
    printf '%s' "$desired" | jq -e --arg id "$relation" 'index($id) != null' >/dev/null && continue
    fm_linear_api 'mutation Unblock($id:String!){issueRelationDelete(id:$id){success}}' "$(jq -cn --arg id "$relation" '{id:$id}')"
    printf '%s' "$LINEAR_RESPONSE" | jq -e '.data.issueRelationDelete.success == true' >/dev/null
  done < <(printf '%s' "$existing" | jq -c '.[] | select(.type == "blocks" and .issue.state.type != "triage")')
  [ -n "$active" ] || rm -f "$state/$task.linear-dependencies"
}

fm_linear_review_state() {  # <issue-json>
  printf '%s' "$1" | jq -e '.state.type == "started" and ((.state.name // "") | ascii_downcase) == "in review"' >/dev/null
}

# One metadata format shared by intake, launch and the existing refill parser.
fm_linear_body_value() {  # <body> <literal key>
  printf '%s\n' "$1" | awk -v key="$2: " 'index($0,key)==1 {print substr($0,length(key)+1); exit}'
}

# shellcheck disable=SC2016
fm_linear_loop() {  # <event> <issue-json> <body> <data> <task> <team>
  local event=$1 issue=$2 body=$3 data=$4 task=$5 team=$6
  local loop priority estimate finish labels input='{}' wanted defaults='' local_finish description cycle sort_value updated
  loop=$(printf '%s' "$issue" | jq -er '
    [.labels.nodes[]? | select(.parent.name == "Loop") | .name] |
    if length <= 1 then .[0] // "" else error("multiple Loop labels") end') || return 1
  if ! printf '%s\n' "$body" | grep '^Loop cycle: ' >/dev/null; then defaults=$body; fi
  case "$loop" in ''|agent|agent-reviewed|milestones|Christian) ;; *) return 1 ;; esac
  priority=$(printf '%s' "$issue" | jq -r '.priority // 0')
  estimate=$(printf '%s' "$issue" | jq -r '.estimate // ""')
  if [ "$event" = intake ]; then
    if [ "$priority" = 0 ]; then
      wanted=$(fm_linear_body_value "$defaults" 'Linear priority')
      case "$wanted" in 1|2|3|4) priority=$wanted; input=$(printf '%s' "$input" | jq -c --argjson p "$wanted" '.priority=$p') ;; ''|0) ;; *) return 1 ;; esac
    fi
    if [ -z "$estimate" ]; then
      wanted=$(fm_linear_body_value "$defaults" 'Linear estimate')
      case "$wanted" in 1|2|3|5) estimate=$wanted; input=$(printf '%s' "$input" | jq -c --argjson e "$wanted" '.estimate=$e') ;; '') ;; *) return 1 ;; esac
    fi
    [ -n "$loop" ] || loop=$(fm_linear_body_value "$defaults" Loop)
  fi
  case "$loop" in ''|agent|agent-reviewed|milestones|Christian) ;; *) return 1 ;; esac
  # A declaration is a reviewed specification, not a keyword guess about prose.
  description=$(printf '%s' "$issue" | jq -r '.description // ""')
  finish=$(fm_linear_body_value "$description" 'Loop finish')
  local_finish=$(fm_linear_body_value "$body" 'Loop local finish')
  [ -n "$local_finish" ] || local_finish=$(fm_linear_body_value "$defaults" 'Loop finish')
  if printf '%s\n' "$description" | grep '^Loop finish: ' >/dev/null; then
    local_finish=''
  else
    finish=$local_finish
  fi
  if [ "$loop" = agent ] && ! printf '%s' "$finish" | grep -q '[^[:space:]]'; then
    loop=milestones
  fi
  if [ -n "$loop" ] && ! printf '%s' "$issue" | jq -e --arg name "$loop" \
      'any(.labels.nodes[]?; .parent.name == "Loop" and .name == $name)' >/dev/null; then
    fm_linear_api 'query LoopLabels{issueLabels(first:250){nodes{id name parent{name} team{id}} pageInfo{hasNextPage}}}' '{}'
    labels=$(printf '%s' "$LINEAR_RESPONSE" | jq -ec --arg name "$loop" --arg team "$team" '
      .data.issueLabels | select(.pageInfo.hasNextPage == false) | [.nodes[] |
        select(.parent.name == "Loop" and .name == $name and (.team == null or .team.id == $team))] |
      select(length == 1) | .[0].id') || return 1
    input=$(printf '%s' "$input" | jq -c --arg label "$(printf '%s' "$labels" | jq -r '.')" \
      --argjson issue "$issue" '.addedLabelIds=[$label] |
        .removedLabelIds=[$issue.labels.nodes[]? | select(.parent.name == "Loop") | .id]')
  fi
  if [ "$input" != '{}' ]; then
    fm_linear_api 'mutation UpdateIssue($id:String!,$input:IssueUpdateInput!){issueUpdate(id:$id,input:$input){success}}' \
      "$(jq -cn --arg id "$(printf '%s' "$issue" | jq -r .id)" --argjson input "$input" '{id:$id,input:$input}')"
    printf '%s' "$LINEAR_RESPONSE" | jq -e '.data.issueUpdate.success == true' >/dev/null || return 1
  fi
  cycle=$(printf '%s' "$issue" | jq -r '.cycle.startsAt // ""')
  sort_value=$(printf '%s' "$issue" | jq -r '.sortOrder // 0')
  updated=$(fm_backlog_row_show "$data" "$task" --full)
  updated=$(fm_linear_field "$updated" body | sed '/^Linear priority: /d; /^Linear estimate: /d; /^Loop: /d; /^Loop finish: /d; /^Loop local finish: /d; /^Loop cycle: /d; /^Loop sort: /d')
  updated="${updated}${updated:+$'\n'}Linear priority: $priority
Linear estimate: $estimate
Loop: $loop
Loop finish: $finish
Loop local finish: $local_finish
Loop cycle: $cycle
Loop sort: $sort_value"
  fm_backlog_mutate "$data" update "$task" --body "$updated"
  [ "$event" = dispatch ] || return 0
  if [ "$loop" = Christian ]; then
    FM_CAPTAIN_HOLD_CONTROL_LOCK_HELD=$task bash "$LINEAR_DIR/fm-captain-hold.sh" hold "$task" \
      --reason "Prepare Linear ticket $(printf '%s' "$issue" | jq -r .identifier) on the daily Bearings board for Christian" >/dev/null || return 1
    return 25
  fi
  [ -n "$loop" ] || return 0
  printf '\n# Linear dispatch metadata\nLinear issue: %s\nPriority (impact): %s\nEstimate (cost): %s\nLoop: %s\n' "$(printf '%s' "$issue" | jq -r .identifier)" "$priority" "$estimate" "$loop"
  case "$loop" in
    agent) printf 'Test-decidable finish: %s\n' "$finish" ;;
    agent-reviewed) printf 'Use the approved rubric and include PR screenshots for review.\n' ;;
    milestones) printf 'Name observable milestones before implementation and report each for review; this ticket is not an autonomous agent loop.\n' ;;
  esac
}

fm_linear_pr_closed() {  # <url>; succeeds only for a PR the forge reports closed and unmerged
  fm_pr_url_parse "$1" || return 1
  case "$FM_PR_PROVIDER" in
    github) fm_pr_github_read_record "$FM_PR_OWNER" "$FM_PR_REPO" "$FM_PR_NUMBER" || return 1 ;;
    gitlab) fm_pr_gitlab_read_record "$FM_PR_HOST" "$FM_PR_PATH" "$FM_PR_NUMBER" || return 1 ;;
    *) return 1 ;;
  esac
  [ "$FM_PR_RECORD_MERGED" = false ] || return 1
  case "$FM_PR_RECORD_STATE" in CLOSED|closed) ;; *) return 1 ;; esac
}

# A ship nobody is working on: a dead endpoint or hook-backed idle verdict.
# Missing evidence is never treated as absence of a worker.
fm_linear_worker_gone() {  # <state> <task>; sets LINEAR_VERDICT
  local state=$1 task=$2 meta="$1/$2.meta" backend target harness
  [ -f "$meta" ] || return 1
  # shellcheck source=bin/fm-backend.sh
  . "$LINEAR_DIR/fm-backend.sh"
  # shellcheck source=bin/fm-busy-lib.sh
  . "$LINEAR_DIR/fm-busy-lib.sh"
  [ "$(fm_meta_get "$meta" kind)" = ship ] || return 1
  backend=$(fm_backend_of_meta "$meta"); target=$(fm_backend_target_of_meta "$meta"); harness=$(fm_meta_get "$meta" harness)
  LINEAR_VERDICT=$(fm_busy_classify_live "$backend" "$target" "$harness" "$task" "$state")
  case "$LINEAR_VERDICT" in
    dead\ *) return 0 ;;
    idle\ *) [ -n "$(fm_busy_sources_for_harness "$harness")" ] ;;
    *) return 1 ;;
  esac
}

# A ship whose recorded PR was closed without merging while no worker is on it.
# The cheap local checks run before the forge read.
fm_linear_closed_due() {  # <state> <task>; sets LINEAR_CLOSED_URL
  local state=$1 task=$2 meta="$1/$2.meta"
  [ -f "$meta" ] || return 1
  # shellcheck source=bin/fm-backend.sh
  . "$LINEAR_DIR/fm-backend.sh"
  LINEAR_CLOSED_URL=$(fm_meta_get "$meta" pr)
  [ -n "$LINEAR_CLOSED_URL" ] || return 1
  fm_linear_worker_gone "$state" "$task" || return 1
  fm_linear_pr_closed "$LINEAR_CLOSED_URL"
}

# A merge that left steps, once the team's GitHub automation has had a minute.
fm_linear_merge_due() {  # <state> <task>; sets LINEAR_MERGE_URL
  local file="$1/$2.linear-merge" since
  [ -f "$file" ] && [ ! -L "$file" ] || return 1
  since=$(sed -n '1p' "$file")
  LINEAR_MERGE_URL=$(sed -n '2p' "$file")
  case "$since" in ''|*[!0-9]*) return 0 ;; esac
  [ "$(($(date +%s) - since))" -ge 60 ]
}

fm_linear_idle_due() {  # <state> <task>; classifier owns all harness/backend facts
  local state=$1 task=$2 meta="$1/$2.meta" verdict signature old since now backend target harness
  [ -f "$meta" ] || return 1
  # shellcheck source=bin/fm-backend.sh
  . "$LINEAR_DIR/fm-backend.sh"
  # shellcheck source=bin/fm-busy-lib.sh
  . "$LINEAR_DIR/fm-busy-lib.sh"
  [ "$(fm_meta_get "$meta" kind)" = ship ] || return 1
  backend=$(fm_backend_of_meta "$meta"); target=$(fm_backend_target_of_meta "$meta"); harness=$(fm_meta_get "$meta" harness)
  # Recorded PRs use closure reconciliation instead of the inactivity rule.
  # Harnesses without busy-state hooks offer only sparse samples, which
  # cannot prove a continuous idle day.
  if [ -n "$(fm_meta_get "$meta" pr)" ] || [ -z "$(fm_busy_sources_for_harness "$harness")" ]; then
    rm -f "$state/$task.linear-idle"
    return 1
  fi
  verdict=$(fm_busy_classify_live "$backend" "$target" "$harness" "$task" "$state")
  case "$verdict" in idle\ *|dead\ *) ;; *) rm -f "$state/$task.linear-idle"; return 1 ;; esac
  signature=$(printf '%s\n%s\n%s' "$(fm_meta_get "$meta" spawn_gen)" "$(cat "$state/$task.busy-state" 2>/dev/null || true)" "$verdict" | cksum)
  old=$(sed -n '1p' "$state/$task.linear-idle" 2>/dev/null || true)
  since=$(sed -n '2p' "$state/$task.linear-idle" 2>/dev/null || true)
  now=$(date +%s)
  case "$since" in ''|*[!0-9]*) since=$now ;; esac
  if [ "$old" != "$signature" ]; then
    printf '%s\n%s\n' "$signature" "$now" > "$state/$task.linear-idle"
    return 1
  fi
  [ "$((now - since))" -gt 86400 ]
}

# Each heartbeat refreshes ship records, dependency markers and pending merge
# confirmations in rotation within one ten-second budget, starting no task with
# less than five seconds left. The cursor names the last task attempted, so a
# timed-out task waits for its next turn instead of starving the rest. This is
# part of the existing watcher, not a daemon.
fm_linear_tick() {
  local state=${FM_STATE_OVERRIDE:-${FM_HOME:-${FM_ROOT_OVERRIDE:-$(cd "$LINEAR_DIR/.." && pwd)}}/state}
  local previous task ids file deadline=$((SECONDS + 10)) LINEAR_BOUND
  previous=$(cat "$state/.linear-cursor" 2>/dev/null || true)
  ids=$({
    for file in "$state"/*.meta; do
      [ -f "$file" ] || continue
      [ "$(sed -n 's/^kind=//p' "$file" | tail -1)" = ship ] || continue
      task=${file##*/}; printf '%s\n' "${task%.meta}"
    done
    for file in "$state"/*.linear-dependencies "$state"/*.linear-merge; do
      [ -f "$file" ] || continue
      task=${file##*/}; task=${task%.linear-dependencies}; printf '%s\n' "${task%.linear-merge}"
    done
  } | LC_ALL=C sort -u | LC_ALL=C awk -v previous="$previous" '
    $0 > previous {print; next} {rest = rest $0 "\n"} END {printf "%s", rest}')
  while IFS= read -r task; do
    [ -n "$task" ] || continue
    LINEAR_BOUND=$((deadline - SECONDS))
    [ "$LINEAR_BOUND" -ge 5 ] || break
    fm_linear_main refresh "$task"
    printf '%s\n' "$task" > "$state/.linear-cursor"
  done <<< "$ids"
}

# shellcheck disable=SC2016 # GraphQL variables are literal; JSON variables carry their values.
fm_linear_event() {
  local event=$1 id=$2 url=${3:-} home state data config row project kind team ids
  local key_command key_count pattern label title body linked candidates issue issue_id issue_team state_id input
  local idle_due=0 closed_due=0 merge_due=0 attached confirm
  local identifier marker pr_body create_id lock='' metadata meta_kind meta_project issue_type merged
  home=${FM_HOME:-${FM_ROOT_OVERRIDE:-$(cd "$LINEAR_DIR/.." && pwd)}}
  state=${FM_STATE_OVERRIDE:-$home/state}
  data=${FM_DATA_OVERRIDE:-$home/data}
  config=${FM_CONFIG_OVERRIDE:-$home/config}/linear
  case "$event" in intake|dispatch|spawn|merge|closed|hold|release|idle|teardown|dependencies|refresh) ;; *) exit 1 ;; esac
  case "$id" in ''|*[!A-Za-z0-9._-]*) exit 1 ;; esac
  [ -f "$config" ] || exit 20
  command -v jq >/dev/null
  command -v curl >/dev/null
  LINEAR_CONFIG=$(jq -Rn '[inputs | select((test("^\\s*$") | not) and (test("^\\s*#") | not)) |
    if test("^[^=]+=.*$") then capture("^(?<key>[^=]+)=(?<value>.*)$") else error("invalid directive") end]' < "$config")
  printf '%s' "$LINEAR_CONFIG" | jq -e 'all(.[];
    (.key == "key_command" or .key == "waiting_label" or .key == "project" or
     .key == "exclude_task") and
    (.value | length > 0) and (.value | explode | all(.[]; . >= 32 and . != 127))) and
    all(.[] | select(.key == "project"); (.value | split("|") | length == 2 and all(.[]; length > 0)))' >/dev/null
  while IFS= read -r pattern; do
    # shellcheck disable=SC2254 # Configured shell globs deliberately match patterns.
    case "$id" in $pattern) exit 22 ;; esac
  done < <(printf '%s' "$LINEAR_CONFIG" | jq -r '.[] | select(.key == "exclude_task") | .value')

  # The shared addressing owner supports markdown and non-markdown backlogs.
  # shellcheck source=bin/fm-tasks-axi-lib.sh
  . "$LINEAR_DIR/fm-tasks-axi-lib.sh"
  # shellcheck source=bin/fm-backlog-transition-lib.sh
  . "$LINEAR_DIR/fm-backlog-transition-lib.sh"
  # shellcheck source=bin/fm-wake-lib.sh
  . "$LINEAR_DIR/fm-wake-lib.sh"
  # shellcheck source=bin/fm-merge-steps-lib.sh
  . "$LINEAR_DIR/fm-merge-steps-lib.sh"
  # A heartbeat with nothing due must not contend for the lifecycle lock.
  if [ "$event" = refresh ]; then
    if fm_linear_merge_due "$state" "$id"; then merge_due=1; fi
    if fm_linear_idle_due "$state" "$id"; then idle_due=1; fi
    if [ "$idle_due" = 0 ] && fm_linear_closed_due "$state" "$id"; then closed_due=1; fi
    [ "$merge_due" = 1 ] || [ "$idle_due" = 1 ] || [ "$closed_due" = 1 ] ||
      [ -f "$state/$id.linear-dependencies" ] || exit 0
  fi
  if [ "${FM_LINEAR_CONTROL_LOCK_HELD:-0}" != 1 ]; then
    lock="$state/.control-$id.lock"
    fm_lock_acquire_wait "$lock"
    LINEAR_LOCK=$lock
    trap 'fm_lock_release "$LINEAR_LOCK"' EXIT
  fi
  if [ "$merge_due" = 1 ]; then
    fm_linear_merge_due "$state" "$id" || merge_due=0
  fi
  if [ "$idle_due" = 1 ]; then
    fm_linear_idle_due "$state" "$id" || idle_due=0
  fi
  if [ "$closed_due" = 1 ]; then
    fm_linear_closed_due "$state" "$id" || closed_due=0
  fi
  if [ "$event" = refresh ]; then
    [ "$merge_due" = 1 ] || [ "$idle_due" = 1 ] || [ "$closed_due" = 1 ] ||
      [ -f "$state/$id.linear-dependencies" ] || exit 0
  fi
  if [ "$merge_due" = 1 ]; then
    url=$LINEAR_MERGE_URL
    # A record naming no PR can never be confirmed.
    fm_pr_url_parse "$url" || { rm -f "$state/$id.linear-merge"; exit 1; }
  elif [ "$closed_due" = 1 ]; then
    url=$LINEAR_CLOSED_URL
  fi
  case "$event" in
    merge|closed) fm_pr_url_parse "$url" ;;
    *) [ "$merge_due" = 1 ] || [ "$closed_due" = 1 ] || url='' ;;
  esac
  if [ "$event" = merge ]; then
    fm_merge_steps_read "$data" "$id"
    if [ "$FM_MERGE_STEPS_COUNT" -gt 0 ] && [ ! -e "$state/$id.linear-merge" ]; then
      confirm=$(mktemp "$state/.$id.linear-merge.XXXXXX")
      printf '%s\n%s\n' "$(date +%s)" "$url" > "$confirm"
      mv "$confirm" "$state/$id.linear-merge"
    fi
  fi
  row=$(fm_backlog_row_show "$data" "$id" --full) || {
    # An archived or removed task has no dependencies or merge left to sync.
    [ "$event" = refresh ] && printf '%s\n' "$row" | grep -q '^code: NOT_FOUND$' || exit 1
    rm -f "$state/$id.linear-dependencies" "$state/$id.linear-merge"
    exit 0
  }
  body=$(fm_linear_field "$row" body)
  title=$(fm_linear_field "$row" title)
  project=$(fm_linear_field "$row" repo)
  kind=$(fm_linear_field "$row" kind)
  metadata="$state/$id.meta"
  if [ -f "$metadata" ]; then
    [ ! -L "$metadata" ]
    meta_kind=$(sed -n 's/^kind=//p' "$metadata" | tail -1)
    meta_project=$(sed -n 's/^project=//p' "$metadata" | tail -1)
    [ -z "$meta_kind" ] || kind=$meta_kind
    if [ -n "$meta_project" ]; then
      project=${meta_project%/}; project=${project##*/}
    fi
  fi
  case "$kind" in scout|secondmate) exit 22 ;; esac
  team=$(printf '%s' "$LINEAR_CONFIG" | jq -er --arg project "$project" '
    [.[] | select(.key == "project") | .value | split("|") | select(.[0] == $project) | .[1]] |
    if length == 0 then "" elif length == 1 then .[0] else error("duplicate project") end')
  [ -n "$team" ] || exit 22
  label=$(printf '%s' "$LINEAR_CONFIG" | jq -r '[.[] | select(.key == "waiting_label") | .value] |
    if length > 1 then error("duplicate label") else .[0] // "" end')
  case "$event" in hold|release) [ -n "$label" ] || exit 22 ;; esac
  key_count=$(printf '%s' "$LINEAR_CONFIG" | jq '[.[] | select(.key == "key_command")] | length')
  [ "$key_count" -le 1 ]
  LINEAR_KEY=${FM_LINEAR_API_KEY:-}
  unset FM_LINEAR_API_KEY
  if [ -z "$LINEAR_KEY" ]; then
    key_command=$(printf '%s' "$LINEAR_CONFIG" | jq -r '.[] | select(.key == "key_command") | .value')
    [ -n "$key_command" ] || exit 21
    LINEAR_KEY=$(bash -c "$key_command" 2>/dev/null) || exit 21
  fi
  [ -n "$LINEAR_KEY" ] || exit 21
  case "$LINEAR_KEY" in *$'\n'*|*$'\r'*) exit 1 ;; esac

  ids=$(printf '%s' "$LINEAR_CONFIG" | jq '[.[] | select(.key == "project") | .value | split("|")[1]] | unique')
  fm_linear_api 'query Teams($ids:[ID!]!){teams(filter:{id:{in:$ids}},first:250){nodes{id key states(first:250){nodes{id name type} pageInfo{hasNextPage}}} pageInfo{hasNextPage}}}' \
    "$(jq -cn --argjson ids "$ids" '{ids:$ids}')"
  printf '%s' "$LINEAR_RESPONSE" | jq -e --argjson ids "$ids" '
    .data.teams | .pageInfo.hasNextPage == false and
    ([.nodes[].id] | sort) == ($ids | sort) and
    all(.nodes[]; (.key | test("^[A-Z][A-Z0-9]*$")) and .states.pageInfo.hasNextPage == false)' >/dev/null
  LINEAR_TEAMS=$(printf '%s' "$LINEAR_RESPONSE" | jq -c '.data.teams.nodes')
  marker=$(printf '%s\n' "$body" | sed -n 's/^Linear issue: //p')
  if [ -n "$marker" ]; then
    candidates=$(fm_linear_candidates "$marker")
    [ "$candidates" = "$marker" ] && [ -n "$candidates" ]
  else
    candidates=$(fm_linear_candidates "$id"$'\n'"$title"$'\n'"$body")
    if [ -z "$candidates" ] && [ -n "$url" ]; then
      # A failed forge read is not proof that the PR has no ticket. Only a
      # closing keyword makes a PR mention a link.
      pr_body=$(fm_linear_pr_body "$url")
      candidates=$(fm_linear_candidates "$(fm_linear_closing_references "$pr_body")")
    fi
  fi
  case "$candidates" in *$'\n'*) exit 23 ;; esac
  linked=$candidates
  if [ -n "$linked" ]; then
    fm_linear_api 'query Issue($id:String!){issue(id:$id){id identifier description priority estimate sortOrder cycle{startsAt} labels(first:250){nodes{id name parent{name}} pageInfo{hasNextPage}} team{id} state{id name type}}}' \
      "$(jq -cn --arg id "$linked" '{id:$id}')"
    issue=$(printf '%s' "$LINEAR_RESPONSE" | jq -ec '.data.issue | select(.id != null)')
  else
    # The UUID is stable across retries, even when create succeeded but its
    # response or the backlog write was lost. No local credential/state cache.
    create_id=$(printf '%s\n%s\n%s' "$(cd "$data" && pwd -P)" "$id" "$team" |
      perl -MDigest::SHA=sha256_hex -e 'local $/; my $h=sha256_hex(<STDIN>); printf "%s-%s-4%s-8%s-%s", substr($h,0,8),substr($h,8,4),substr($h,13,3),substr($h,17,3),substr($h,20,12)')
    fm_linear_api 'query CreatedIssue($id:ID!){issues(filter:{id:{eq:$id}},first:1){nodes{id identifier description priority estimate sortOrder cycle{startsAt} labels(first:250){nodes{id name parent{name}} pageInfo{hasNextPage}} team{id} state{id name type}}}}' \
      "$(jq -cn --arg id "$create_id" '{id:$id}')"
    printf '%s' "$LINEAR_RESPONSE" | jq -e '.data.issues.nodes | type == "array"' >/dev/null
    issue=$(printf '%s' "$LINEAR_RESPONSE" | jq -c '.data.issues.nodes[0] // empty')
    if [ -z "$issue" ]; then
      case "$event" in spawn|intake) ;; dispatch) exit 1 ;; *) exit 22 ;; esac
      [ -n "$title" ]
      if [ "$event" = intake ]; then
        state_id=$(fm_linear_state "$team" unstarted)
      else
        state_id=$(fm_linear_state "$team" started)
      fi
      input=$(jq -cn --arg id "$create_id" --arg team "$team" --arg title "$title" --arg body "$body" --arg state "$state_id" \
        '{input:{id:$id,teamId:$team,title:$title,description:$body,stateId:$state}}')
      fm_linear_api 'mutation CreateIssue($input:IssueCreateInput!){issueCreate(input:$input){success issue{id identifier description priority estimate sortOrder cycle{startsAt} labels(first:250){nodes{id name parent{name}} pageInfo{hasNextPage}} team{id} state{id name type}}}}' "$input"
      printf '%s' "$LINEAR_RESPONSE" | jq -e '.data.issueCreate.success == true' >/dev/null
      issue=$(printf '%s' "$LINEAR_RESPONSE" | jq -ec '.data.issueCreate.issue | select(.id != null)')
    fi
  fi
  issue_id=$(printf '%s' "$issue" | jq -er '.id')
  identifier=$(printf '%s' "$issue" | jq -er '.identifier')
  issue_team=$(printf '%s' "$issue" | jq -er '.team.id')
  printf '%s' "$LINEAR_TEAMS" | jq -e --arg team "$issue_team" 'any(.[]; .id == $team)' >/dev/null
  [ "$(fm_linear_candidates "$identifier")" = "$identifier" ]
  issue_type=$(printf '%s' "$issue" | jq -er '.state.type | select(type == "string" and length > 0)')
  [ "$issue_type" != triage ] || exit 24
  # Finished work is reopened or re-completed only through its saved linkage,
  # never through an incidental mention.
  case "$issue_type" in completed|canceled)
    if [ -z "$marker" ]; then
      case "$event" in intake|dispatch) exit 1 ;; *) exit 22 ;; esac
    fi
    ;; esac
  if [ "$marker" != "$identifier" ]; then
    # Re-read before writing, preserving current body and all other fields.
    row=$(fm_backlog_row_show "$data" "$id" --full)
    body=$(fm_linear_field "$row" body | sed '/^Linear issue: /d')
    fm_backlog_mutate "$data" update "$id" --body "${body}${body:+$'\n\n'}Linear issue: $identifier"
  fi
  case "$event" in intake|dispatch)
    # Never interpret a partial label page as absence of a correction.
    printf '%s' "$issue" | jq -e '.labels.pageInfo.hasNextPage == false' >/dev/null
    fm_linear_loop "$event" "$issue" "$body" "$data" "$id" "$issue_team"
    exit $?
    ;; esac
  case "$event" in dependencies|refresh)
    fm_linear_dependencies "$data" "$state" "$id" "$row" "$issue_id"
    if [ "$event" = refresh ] && [ "$merge_due" = 1 ]; then
      event=merge
    elif [ "$event" = refresh ] && [ "$closed_due" = 1 ]; then
      event=closed
    elif [ "$event" = refresh ] && [ "$idle_due" = 1 ]; then
      event=idle
    else
      exit 0
    fi
    ;; esac
  case "$event" in
    idle|teardown)
      # A merged ship whose next stage still lists steps is still being worked.
      ! fm_merge_steps_open "$data" "$id" || exit 0
      # Only the In Progress state this sync sets means a working ship. Other
      # states, including custom review or waiting states, and captain-held
      # work keep their status.
      [ "$(printf '%s' "$issue" | jq -r '.state.id')" = "$(fm_linear_state "$issue_team" started)" ] || exit 0
      [ "$(fm_linear_field "$row" hold_kind)" != captain ] || [ "$(fm_linear_field "$row" state)" = "done" ] || exit 0
      if [ "$event" = teardown ] && [ -n "${FM_LINEAR_TEARDOWN_BRANCH:-}" ]; then
        # Merged, failed or unreadable lookups are not proof that nothing landed.
        [ -n "${FM_LINEAR_TEARDOWN_REPO:-}" ] || exit 0
        merged=$(cd "$FM_LINEAR_TEARDOWN_REPO" && gh-axi pr list --state merged \
          --head "$FM_LINEAR_TEARDOWN_BRANCH" --limit 1 2>/dev/null) || exit 0
        printf '%s\n' "$merged" | grep -qx 'count: 0' || exit 0
      fi
      state_id=$(fm_linear_state "$issue_team" unstarted)
      input=$(jq -cn --arg id "$issue_id" --arg state "$state_id" '{id:$id,input:{stateId:$state}}')
      ;;
    closed)
      # Any started state, including In Review, means the ticket still claims
      # work whose PR is no longer open. Captain-held work keeps its status.
      [ "$issue_type" = started ] || exit 0
      [ "$(fm_linear_field "$row" hold_kind)" != captain ] || [ "$(fm_linear_field "$row" state)" = "done" ] || exit 0
      fm_linear_pr_closed "$url" || exit 0
      state_id=$(fm_linear_state "$issue_team" unstarted)
      input=$(jq -cn --arg id "$issue_id" --arg state "$state_id" '{id:$id,input:{stateId:$state}}')
      ;;
    spawn|merge)
      if [ "$event" = spawn ]; then
        kind=started
        # A relaunch resumes work on a ticket whose PR is already up for review.
        if [ "${FM_LINEAR_RELAUNCH:-0}" = 1 ] && fm_linear_review_state "$issue"; then kind=''; fi
      else
        kind=completed
        fm_merge_steps_read "$data" "$id"
        [ "$FM_MERGE_STEPS_COUNT" -eq 0 ] || kind=started
      fi
      if [ -n "$kind" ]; then
        state_id=$(fm_linear_state "$issue_team" "$kind")
        input=$(jq -cn --arg id "$issue_id" --arg state "$state_id" '{id:$id,input:{stateId:$state}}')
      else
        input=''
      fi
      ;;
    hold) input=$(jq -cn --arg id "$issue_id" --arg label "$label" '{id:$id,input:{addedLabelIds:[$label]}}') ;;
    release) input=$(jq -cn --arg id "$issue_id" --arg label "$label" '{id:$id,input:{removedLabelIds:[$label]}}') ;;
  esac
  if [ -n "$input" ]; then
    fm_linear_api 'mutation UpdateIssue($id:String!,$input:IssueUpdateInput!){issueUpdate(id:$id,input:$input){success}}' "$input"
    printf '%s' "$LINEAR_RESPONSE" | jq -e '.data.issueUpdate.success == true' >/dev/null
  fi
  case "$event" in idle|teardown|closed)
    local reason='Worker has been idle or gone for more than a day; returned to Todo.'
    [ "$event" != teardown ] || reason='Worker was torn down without landed work; returned to Todo.'
    [ "$event" != closed ] || reason='Pull request was closed without merging and no worker is on it; returned to Todo.'
    fm_linear_api 'mutation Comment($input:CommentCreateInput!){commentCreate(input:$input){success}}' \
      "$(jq -cn --arg id "$issue_id" --arg body "$reason" '{input:{issueId:$id,body:$body}}')"
    printf '%s' "$LINEAR_RESPONSE" | jq -e '.data.commentCreate.success == true' >/dev/null
    ;; esac
  if [ "$event" = spawn ]; then
    fm_linear_dependencies "$data" "$state" "$id" "$row" "$issue_id"
  fi
  if [ "$event" = merge ]; then
    [ -n "$url" ]
    # Linear's own GitHub integration usually attaches the PR first.
    attached=0
    if fm_linear_api 'query Attachments($id:String!){issue(id:$id){attachments(first:250){nodes{url} pageInfo{hasNextPage}}}}' \
        "$(jq -cn --arg id "$issue_id" '{id:$id}')" &&
        printf '%s' "$LINEAR_RESPONSE" | jq -e --arg url "${url%/}" \
          'any(.data.issue.attachments.nodes[]?; (.url | rtrimstr("/")) == $url)' >/dev/null; then
      attached=1
    fi
    if [ "$attached" = 0 ]; then
      fm_linear_api 'mutation AttachPR($input:AttachmentCreateInput!){attachmentCreate(input:$input){success}}' \
        "$(jq -cn --arg id "$issue_id" --arg url "$url" '{input:{issueId:$id,url:$url,title:"Merged pull request"}}')"
      printf '%s' "$LINEAR_RESPONSE" | jq -e '.data.attachmentCreate.success == true' >/dev/null
    fi
    [ "$merge_due" = 0 ] || rm -f "$state/$id.linear-merge"
  fi
}

# Keys read this run, one "<source>\t<key>" line each; never written anywhere.
LINEAR_CLOSED_KEYS=
# FM_LINEAR_API_KEY, taken out of the environment before any child starts.
LINEAR_CLOSED_ENV_KEY=

# Every config/linear-tickets line names teams and a key command.
fm_linear_closed_sources_valid() {  # <config-dir>
  local file=$1/linear-tickets line
  [ -e "$file" ] || [ -L "$file" ] || return 0
  [ -f "$file" ] && [ ! -L "$file" ] || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in ''|'#'*) continue ;; esac
    printf '%s\n' "$line" | LC_ALL=C grep -Eqx '[A-Z][A-Z0-9]*(,[A-Z][A-Z0-9]*)*=[[:print:]]+' || return 1
  done < "$file"
}

# Sets LINEAR_KEY for <team>: the config/linear-tickets line naming the team,
# else config/linear's key, read as its sync reads it (FM_LINEAR_API_KEY, then
# its single key_command).
fm_linear_closed_key() {  # <config-dir> <team-key>
  local config=$1 team=$2 source='' command='' line number=0 teams
  LINEAR_KEY=
  if [ -f "$config/linear-tickets" ]; then
    while IFS= read -r line || [ -n "$line" ]; do
      number=$((number + 1))
      case "$line" in ''|'#'*) continue ;; esac
      teams=${line%%=*}
      case ",$teams," in *",$team,"*) source=tickets:$number; command=${line#*=}; break ;; esac
    done < "$config/linear-tickets"
  fi
  if [ -z "$source" ] && [ -f "$config/linear" ]; then
    source=linear
    if [ -z "$LINEAR_CLOSED_ENV_KEY" ]; then
      command=$(sed -n 's/^key_command=//p' "$config/linear")
      case "$command" in ''|*$'\n'*) return 1 ;; esac
    fi
  fi
  [ -n "$source" ] || return 1
  LINEAR_KEY=$(printf '%s' "$LINEAR_CLOSED_KEYS" | awk -F '\t' -v want="$source" '$1 == want { print $2; exit }')
  [ -z "$LINEAR_KEY" ] || return 0
  if [ "$source" = linear ] && [ -n "$LINEAR_CLOSED_ENV_KEY" ]; then
    LINEAR_KEY=$LINEAR_CLOSED_ENV_KEY
  else
    LINEAR_KEY=$(bash -c "$command" 2>/dev/null) || { LINEAR_KEY=; return 1; }
  fi
  case "$LINEAR_KEY" in ''|*$'\n'*|*$'\r'*|*$'\t'*) LINEAR_KEY=; return 1 ;; esac
  LINEAR_CLOSED_KEYS="$LINEAR_CLOSED_KEYS$source"$'\t'"$LINEAR_KEY"$'\n'
}

# The task's ticket: its backlog body's single `Linear issue:` line, else the
# task id itself when it is an identifier.
fm_linear_closed_identifier() {  # <data-dir> <task-id>
  local row body marker=''
  if row=$(fm_backlog_row_show "$1" "$2" --full 2>/dev/null); then
    body=$(fm_linear_field "$row" body 2>/dev/null) || body=
    marker=$(printf '%s\n' "$body" | sed -n 's/^Linear issue: //p')
    case "$marker" in *$'\n'*) return 1 ;; esac
  fi
  [ -n "$marker" ] || marker=$(printf '%s' "$2" | tr '[:lower:]' '[:upper:]')
  printf '%s\n' "$marker" | LC_ALL=C grep -Eqx '[A-Z][A-Z0-9]*-[0-9]+' || return 1
  printf '%s\n' "$marker"
}

# Prints done, canceled, duplicate, unassigned or open. Unassigned needs the
# key's own user among the ticket's past assignees on a complete history page.
# shellcheck disable=SC2016 # GraphQL variables are literal; JSON variables carry their values.
fm_linear_closed_verdict() {  # <identifier>
  fm_linear_api 'query Closure($id:String!){viewer{id} issue(id:$id){identifier state{type name} assignee{id} history(first:100){nodes{fromAssignee{id} toAssignee{id}} pageInfo{hasNextPage}}}}' \
    "$(jq -cn --arg id "$1" '{id:$id}')" || return 1
  printf '%s' "$LINEAR_RESPONSE" | jq -er --arg want "$1" '
    .data.viewer.id as $me
    | .data.issue
    | select(.identifier == $want and ($me | type) == "string" and ($me | length) > 0)
    | if .state.type == "completed" then "done"
      elif .state.type == "canceled" then
        (if (.state.name | ascii_downcase) == "duplicate" then "duplicate" else "canceled" end)
      elif (.assignee.id // "") != $me
        and any(.history.nodes[]?; (.fromAssignee.id // "") == $me or (.toAssignee.id // "") == $me)
        then "unassigned"
      else "open" end'
}

fm_linear_closed_record() {  # <record> <spawn-gen> <issue> <verdict> <observed-at> <reported>
  local stage
  [ ! -L "$1" ] || return 1
  stage=$(mktemp "${1%/*}/.${1##*/}.XXXXXX") || return 1
  if printf 'spawn_gen=%s\nissue=%s\nverdict=%s\nobserved_at=%s\nreported=%s\n' \
      "$2" "$3" "$4" "$5" "$6" > "$stage" && mv -f "$stage" "$1"; then
    return 0
  fi
  rm -f "$stage"
  return 1
}

fm_linear_closed_one() {  # <state> <data> <config> <task-id>
  local state=$1 data=$2 config=$3 id=$4 meta record kind gen identifier verdict pr pattern
  local reason='' observed reported='' output line signature words
  meta="$state/$id.meta"
  record="$state/$id.ticket-closed"
  [ -f "$meta" ] && [ ! -L "$meta" ] || return 0
  kind=$(fm_meta_get "$meta" kind)
  case "$kind" in ship|scout) ;; *) return 0 ;; esac
  [ -z "$(fm_meta_get "$meta" remote_host)" ] || return 0
  gen=$(fm_meta_get "$meta" spawn_gen)
  [ -n "$gen" ] || return 0
  if [ -f "$config/linear" ]; then
    while IFS= read -r pattern; do
      # shellcheck disable=SC2254 # Configured shell globs deliberately match patterns.
      case "$id" in $pattern) return 0 ;; esac
    done < <(sed -n 's/^exclude_task=//p' "$config/linear")
  fi
  identifier=$(fm_linear_closed_identifier "$data" "$id") || return 0
  fm_linear_closed_key "$config" "${identifier%-*}" || return 0
  verdict=$(fm_linear_closed_verdict "$identifier") || return 0
  if [ "$verdict" = open ]; then
    if [ -f "$record" ] && [ ! -L "$record" ]; then rm -f "$record"; fi
    return 0
  fi
  observed=$(date +%s)
  pr=$(fm_meta_get "$meta" pr)
  FM_PR_RECORD_MERGED=
  FM_PR_RECORD_STATE=
  if [ "$kind" = ship ] && [ -n "$pr" ] && ! fm_linear_pr_closed "$pr"; then
    # A merged PR belongs to the merge watch; an unreadable one waits a heartbeat.
    case "$FM_PR_RECORD_MERGED:$FM_PR_RECORD_STATE" in
      false:OPEN|false:open|false:opened) reason="kept: its PR $pr is still open"; observed= ;;
      *) return 0 ;;
    esac
  fi
  if [ -f "$record" ] && [ ! -L "$record" ] && [ "$(fm_meta_get "$record" spawn_gen)" = "$gen" ] \
    && [ "$(fm_meta_get "$record" issue)" = "$identifier" ] \
    && [ "$(fm_meta_get "$record" verdict)" = "$verdict" ]; then
    reported=$(fm_meta_get "$record" reported)
  fi
  fm_linear_closed_record "$record" "$gen" "$identifier" "$verdict" "$observed" "$reported" || return 0
  if [ -z "$reason" ] && [ -e "$config/auto-teardown" ]; then
    output=$(FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$data" \
      FM_CONFIG_OVERRIDE="$config" bash "$LINEAR_DIR/fm-auto-teardown.sh" "$id" 2>/dev/null) || true
    line=$(printf '%s\n' "$output" | grep -F "auto-teardown: $id" | tail -1)
    if [ ! -e "$meta" ]; then
      printf 'ticket-closed: %s cleaned up; Linear %s %s\n' "$id" "$identifier" "$verdict"
      return 0
    fi
    case "$line" in
      "auto-teardown: $id kept: "*) reason="kept: ${line#"auto-teardown: $id kept: "}" ;;
      "auto-teardown: $id: "*) reason="kept: ${line#"auto-teardown: $id: "}" ;;
      *) return 0 ;;
    esac
  elif [ -z "$reason" ]; then
    reason='kept: automatic cleanup is off in this home (config/auto-teardown)'
  fi
  reason=$(printf '%s' "$reason" | cut -c1-300)
  signature="$gen|$identifier|$verdict|$reason"
  [ "$signature" != "$reported" ] || return 0
  case "$verdict" in
    duplicate) words='a duplicate' ;;
    unassigned) words="no longer assigned to the Linear key's user" ;;
    *) words=$verdict ;;
  esac
  fm_wake_append check "ticket-closed:$id" \
    "check: ticket-closed $id: Linear $identifier is $words, but the task was $reason. Relay this; cleanup is never forced." \
    || return 0
  fm_linear_closed_record "$record" "$gen" "$identifier" "$verdict" "$observed" "$signature" || true
  printf 'ticket-closed: %s reported: %s\n' "$id" "$reason"
}

fm_linear_closed_tick() {
  local home state data config previous ids file task start count=0
  home=${FM_HOME:-${FM_ROOT_OVERRIDE:-$(cd "$LINEAR_DIR/.." && pwd)}}
  state=${FM_STATE_OVERRIDE:-$home/state}
  data=${FM_DATA_OVERRIDE:-$home/data}
  config=${FM_CONFIG_OVERRIDE:-$home/config}
  [ -f "$config/linear" ] || [ -f "$config/linear-tickets" ] || return 0
  if ! fm_linear_closed_sources_valid "$config"; then
    printf 'ticket-closed: config/linear-tickets has a malformed line; nothing was checked\n'
    return 0
  fi
  command -v jq >/dev/null 2>&1 && command -v curl >/dev/null 2>&1 || return 0
  # Main owns cleanup; branch drains must not mutate tasks outside their grants.
  [ "${FM_SUPERVISION_ACTOR:-main}" = main ] || return 0
  LINEAR_CLOSED_ENV_KEY=${FM_LINEAR_API_KEY:-}
  unset FM_LINEAR_API_KEY
  export FM_HOME=$home
  # shellcheck source=bin/fm-backend.sh
  . "$LINEAR_DIR/fm-backend.sh"
  # shellcheck source=bin/fm-tasks-axi-lib.sh
  . "$LINEAR_DIR/fm-tasks-axi-lib.sh"
  # shellcheck source=bin/fm-backlog-transition-lib.sh
  . "$LINEAR_DIR/fm-backlog-transition-lib.sh"
  # shellcheck source=bin/fm-wake-lib.sh
  . "$LINEAR_DIR/fm-wake-lib.sh"
  FM_TASKS_AXI_TIMEOUT=${FM_TASKS_AXI_TIMEOUT:-10}
  previous=$(cat "$state/.ticket-closed-cursor" 2>/dev/null || true)
  ids=$(for file in "$state"/*.meta; do
      [ -f "$file" ] && [ ! -L "$file" ] || continue
      task=${file##*/}; printf '%s\n' "${task%.meta}"
    done | LC_ALL=C sort -u | LC_ALL=C awk -v previous="$previous" '
      $0 > previous {print; next} {rest = rest $0 "\n"} END {printf "%s", rest}')
  start=$SECONDS
  while IFS= read -r task; do
    [ -n "$task" ] || continue
    [ "$count" -lt 20 ] && [ $((SECONDS - start)) -lt 60 ] || break
    count=$((count + 1))
    printf '%s\n' "$task" > "$state/.ticket-closed-cursor"
    fm_linear_closed_one "$state" "$data" "$config" "$task" || true
  done <<< "$ids"
}

fm_linear_main() {
  local result=0 config
  LINEAR_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
  case "${1:-}" in
    -h|--help) sed -n '2,/^$/s/^# \{0,1\}//p' "${BASH_SOURCE[0]}"; return 0 ;;
    --run)
      shift
      set -euo pipefail
      fm_linear_event "$@"
      return 0
      ;;
    closed-tickets) fm_linear_closed_tick; return 0 ;;
  esac
  config=${FM_CONFIG_OVERRIDE:-${FM_HOME:-${FM_ROOT_OVERRIDE:-$(cd "$LINEAR_DIR/.." && pwd)}}/config}/linear
  if [ ! -f "$config" ]; then
    printf 'linear: sync off (no config)\n' >&2
    return 0
  fi
  if [ "${1:-}" = tick ]; then fm_linear_tick; return 0; fi
  # shellcheck source=bin/fm-timeout-lib.sh
  . "$LINEAR_DIR/fm-timeout-lib.sh"
  if [ "${1:-}" = intake ] || [ "${1:-}" = dispatch ]; then
    fm_run_timed "${LINEAR_BOUND:-10}" bash "$LINEAR_DIR/fm-linear-lib.sh" --run "$@" 2>/dev/null || result=$?
    case "$result" in
      0|22) return 0 ;;
      25) printf 'linear: Christian loop requires preparation, not a worker\n' >&2 ;;
      *) printf 'linear: %s metadata unreadable; retry before launch\n' "$1" >&2 ;;
    esac
    return "$result"
  fi
  fm_run_timed "${LINEAR_BOUND:-10}" bash "$LINEAR_DIR/fm-linear-lib.sh" --run "$@" >/dev/null 2>&1 || result=$?
  if [ "${1:-}" = refresh ]; then
    # Work this sync skips, or a home without a credential, can never confirm a
    # merge, so its pending confirmation retires instead of retrying forever.
    case "$result:${2:-}" in
      2[1-4]:*[!A-Za-z0-9._-]*|2[1-4]:) ;;
      2[1-4]:*) rm -f "${FM_STATE_OVERRIDE:-${FM_HOME:-${FM_ROOT_OVERRIDE:-$(cd "$LINEAR_DIR/.." && pwd)}}/state}/$2.linear-merge" ;;
    esac
    # Heartbeat refreshes revisit excluded, unmapped and unlinked work routinely.
    case "$result" in 22|23|24) return 0 ;; esac
  fi
  case "$result" in
    0) ;;
    20) printf 'linear: sync off (no config)\n' >&2 ;;
    21) printf 'linear: sync off (no key)\n' >&2 ;;
    22) printf 'linear: skipped (excluded, unmapped or unlinked work)\n' >&2 ;;
    23) printf 'linear: skipped (ambiguous ticket linkage)\n' >&2 ;;
    24) printf 'linear: skipped (triage issue)\n' >&2 ;;
    124|137) printf 'linear: sync timed out; lifecycle action succeeded\n' >&2 ;;
    *) printf 'linear: sync failed; lifecycle action succeeded\n' >&2 ;;
  esac
  return 0
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  # Do not let shell tracing expose credentials, including key-command output.
  set +x
  fm_linear_main "$@"
fi
