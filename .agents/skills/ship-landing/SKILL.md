---
name: ship-landing
description: Load when a ship reports a PR or ready branch, when deciding or monitoring landing, and before task cleanup.
user-invocable: false
metadata:
  internal: true
---

# Ship landing

For PR-based ship tasks, the ready signal depends on mode: `no-mistakes` reports `done [at=<epoch>]: PR <url> checks green` after CI is green, while `direct-PR` reports `done [at=<epoch>]: PR <url>` after opening the PR, each only for a non-draft PR; a lane that deliberately holds a draft declares a wait instead, and `bin/fm-pr-check.sh` refuses to arm merge monitoring on a draft.
Run `bin/fm-pr-check.sh <id> <PR url>` with the URL copied from that ready signal or the resolved checks-green `fm-crew-state.sh` line - it records `pr=` and the forge's `pr_head=` when available in the task's meta and arms the watcher's merge poll.
`bin/fm-dod-lib.sh` owns the named-head gate on that ready signal: a ship `done:` whose named head exists only in the worker's disposable copy is not ready (`bin/fm-crew-state.sh` reports blocked, `bin/fm-pr-check.sh` refuses to register, and a secondmate does not publish that done upstream).
That blocked reading is the gate working, not a stuck worker, so steer the worker on the commit the refusal names rather than waiting.
A `forge=external` task reports `done [at=<epoch>]: review <url> uploaded for review` instead: run `bin/fm-review-check.sh <id> <review url>` to record the review without arming a merge watch, then always escalate the review URL to the captain whatever the yolo setting, because firstmate can neither observe nor perform its approval or merge.
A direct-PR worker pushes that commit to its PR branch, and a local-only worker commits it on its ship branch.
A no-mistakes worker re-validates it with /no-mistakes so the pipeline stays the one publisher; it never pushes from its copy.
In no-mistakes mode the earlier `done [at=<epoch>]: {summary}` is the pipeline handoff and is not gated.
Tell the captain the PR's full `https://...` URL copied from the worker's ready line, the resolved checks-green crew-state line, or the task's `pr=` metadata, a concise outcome summary, and the no-mistakes risk level when applicable.
A captain instruction to merge is explicit authority; `yolo` is the only standing routine merge authority.
Before asking to merge, read the ship's ready note and run the merge-completion reader in `bin/fm-merge-steps-lib.sh` against the owning home.
Use its exact prompt, either "merge, and the ticket is done" or "merge, N steps left", including the full remaining-step list.
The brief and ready-note declaration contract belongs to `bin/fm-brief.sh`; reconcile any disagreement before seeking approval.
For any custom `state/<id>.check.sh` you write yourself, keep it an ordinary single-link mode-`0700` file, print one line only when firstmate should wake, print nothing otherwise, finish before `FM_CHECK_TIMEOUT`, then bind its current bytes with `bin/fm-check-register.sh <id>` before the watcher may execute it.
Retire a custom check only through `bin/fm-check-unregister.sh <id>` (or `bin/fm-teardown.sh` for a spawned task); never hand-compose an `rm` with `$STATE`/`$ID`.

After a merge with steps left, continue the same task from its recorded next stage instead of reporting the ticket done or cleaning it up.
`bin/fm-merge-outcome-lib.sh` records that stage, including for externally observed merges, and the existing Linear sync returns a linked ticket to In Progress and confirms it once more after the team's GitHub automation has run (`bin/fm-linear-lib.sh`).
When the outcome reports an unreadable declaration instead, fix it in the brief, then record the stage with `bin/fm-merge-steps-lib.sh --stage <id> <PR URL>` and run `bin/fm-linear-lib.sh merge <id> <PR URL>`.
Keep Linear's team-wide GitHub automation unchanged.
For a manual backlog, copy the recorded next stage into that task's existing entry.
Complete or route the remaining steps within the accepted scope, retain any needed approval, and clear each step in the brief and ready note only after verifying its completion.
Once the list is empty, run the existing Linear merge event for the recorded PR to finish the ticket before cleanup.
Tear down a ship task only after landing is confirmed and its remaining-step declaration is empty.
A teardown refusal for uncommitted or unlanded work is a stop-and-investigate result, never an obstacle to bypass.
Never force teardown without explicit discard authority.
After successful teardown, record completion, retain only the configured recent Done history, and re-evaluate queued work whose blockers and time gates have cleared.

A secondmate is persistent and an empty queue is healthy.
Retire one only on an explicit captain or main-firstmate decision, after loading `secondmate-provisioning`; its home must contain no work under way, and forced discard still requires explicit captain authority.
