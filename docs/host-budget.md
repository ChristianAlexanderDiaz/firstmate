# Per-user local workload budget

`bin/fm-resource-run` provides a deterministic owner for the local heavy-job budget shared by Firstmate homes.
It requires Python 3 with its standard library and performs no model calls.
The default shadow policy preserves the existing one-heavy-job admission rules while recording the proposed level on every tick.
`bin/fm-resource-run --help` and its subcommand help own configuration, command flags, reservations and the persisted protocol.

## Setup

Start from [the example policy](examples/host-budget.json), replacing every path and the user id with this machine's explicit canonical paths.
Store the private policy at `~/.config/firstmate/host-budget.json` and select that same file in every home with `FM_RESOURCE_CONFIG` or a `config/host-budget.json` symlink.
The socket and ledger must be outside home-specific state directories, with one private directory for each.
On macOS use `/private/tmp` rather than its `/tmp` symlink for a socket under temporary storage.
The durable ledger belongs outside temporary storage so an emergency latch survives reboot.
Never run independent policy owners for separate homes on the same user account.

On macOS, the dotfiles monitor publishes `~/Library/Application Support/mac-workload/status.json`.
The coordinator reads its schema 1 status and never changes that monitor, OS power settings, sleep behavior or backup exclusions.
Linux hosts can instead start from [the Linux PC example](examples/host-budget.pc.json), replacing the placeholder paths and numeric user id.
This explicitly selects kernel headroom readings without the Mac monitor; it does not provide thermal or battery protection.
The example allows two heavy jobs including visible running CI workers; its cap is a conservative starting point to calibrate using CPU load and available memory under representative workloads.
The owner observes those external jobs without controlling them, so a new CI job can temporarily take total concurrency above the cap while existing work finishes.
All relevant CI worker processes must be visible through `/proc`; restricted process visibility prevents complete accounting.
Start the owner explicitly with an absolute Python executable under the operator's chosen service manager:

```sh
/absolute/path/to/python3 /absolute/path/to/firstmate/bin/fm_resource.py --config /absolute/path/to/host-budget.json serve
```

No client starts or repairs an owner automatically.
For a LaunchAgent, use that exact argv, `RunAtLoad`, a conservative restart throttle and `Umask` 63; retain transition output with bounded logging.
Keep the executable and configuration paths stable across Firstmate worktree cleanup.

On owner startup, a capacity-only relaxation is accepted with live reservations: `maxResidentWorkers`, `memoryMiB` and `maxHeavyJobs` must all stay unchanged or increase (omitting `maxHeavyJobs` removes its ceiling), and `fullLevelEnabled` may change from false to true, with at least one increase and every other normalized policy field identical.
Schema validation still applies; `maxHeavyJobs` is now an optional emergency cap rather than the normal admission limit.
Changing `policyMode` changes cancellation and recovery semantics, so it is never classified as a live capacity relaxation.
Policy-mode changes can carry resident worker leases when the queue is empty and capacity does not decrease; reductions require an empty ledger and queue.
For an empty-ledger policy change, the owner verifies the saved digest, preserves emergency evidence and recorded peaks, discards the old client compatibility chain, and records the change.
Never delete the ledger to bypass a latch or a live reservation.
The owner atomically saves the accepted normalized policy and digest with the carried-forward ledger, records one `host-budget-capacity-relaxed` transition naming the old and new capacities, and uses the new limits for admissions under the existing telemetry rules.
Previously accepted policy digests remain compatible after a relaxation so running controllers can maintain their reservations across owner recovery.
Editing the policy file does not reload a running owner; its replacement accepts a capacity relaxation without requiring workers to drain.
Other changes with live reservations or queued requests retain the policy-change refusal; path changes and other non-capacity changes remain outside this configuration-change path.

Use `bin/fm-resource-install --help` for the installation command and atomic handoff preconditions.
The installer can wait for safe installation; a protocol-capable handoff activates headroom admission immediately with live leases and queued clients preserved.
A running legacy owner cannot provide an atomic handoff, even with an empty status snapshot; the installer reports that limitation and requires an offline empty ledger instead of signalling it.
Installation preserves the explicit heavy-job ceiling for Linux and external-process policies; its exact activation rules are owned by the installer help.
Upgraded clients tolerate bounded owner outages, and the replacement owner recovers the persisted process identities and reservations.
A legacy ledger containing only a digest cannot prove a relaxation; first start the updated owner with the matching original policy to record it, or reconcile the ledger before changing policy.

`bin/fm-resource-run status` gives the compact exception view, active reservations, pending queue, monitor timestamp when available and last cause, with a `summary` line containing the UTC clock, policy mode, level, reason, since time, waiting tasks and earliest step-up time.
The owner appends cause changes with ISO-8601 UTC timestamps to its private `transitions.jsonl` and emits the same records to stdout.
Ordinary ready/hold changes remain available for diagnosis, but quarantine-note flickers alone do not create transitions.
An uninterrupted hold emits an additional record after ten minutes even when its reason never changes; its monotonic duration is recorded as `heldSeconds` and resets when admission becomes ready or the owner restarts.
The check relays only stuck-request alarms, long-held lease alarms, and hold records with `heldSeconds` greater than 600, preserving the timestamp when present and tolerating older untimestamped records.
For each supervising home with an existing state directory, run `bin/fm-resource-run register-check --directory /absolute/path/to/home/state` once with the same policy selected.
Before a fresh registration, use `bin/fm-resource-run transitions --cursor /absolute/path/to/home/state/.host-budget-cursor --start-at-end` to skip historical records without printing them.
That option refuses to replace an existing cursor: preserve an obsolete cursor under a different name before initializing its replacement, with the check retired during the change.
Existing state-directory permissions are preserved; generated check, trust, cursor and lock files are private.
Registration creates `host-budget.check.sh` and authenticates it through `bin/fm-check-register.sh`; the ordinary watcher check sweep uses that home's durable byte cursor and advances past quiet records too.
The transition file is append-only so a home that was offline can read its missed events.
Retire the check with `bin/fm-check-unregister.sh host-budget` in that home before changing its registration.

## Local launch boundaries

For a manual gaming session, create the home's `state/.gaming` flag and remove it when finished.
While present, new heavy stages take turns using `state/.heavy-job.lock`; queued stages recheck the flag and resume normal admission when it is removed.
Already running work is not interrupted, and the configured host budget remains authoritative after the gaming gate admits a stage.
This also works without a host policy through `fm-resource-stage.sh`, including the test and lint entry points; resident worker launches are unaffected.
When invoking tools from another installation or isolated copy, set `FM_HOME` to the home whose flag they should honor.
Never remove the lock file itself.
`bin/fm-resource-run gaming-run --help` owns state-directory selection and the standalone gate interface.

```sh
bin/fm-resource-run run --class test -- vitest run
bin/fm-resource-run run --class build -- npm run build
bin/fm-resource-run run --class exclusive -- nix build .
bin/fm-resource-run run --class browser -- ./task-owned-browser-and-server.sh
bin/fm-resource-stage.sh -- ./unknown-local-validation.sh
```

Queue holds and delayed owner replies keep commands waiting; `bin/fm-resource-run run --help` owns interruption, optional queue-deadline behavior, and `--priority` admission for merge-gating check jobs.

When configured, worker dispatch validates a restore manifest before starting the model CLI, reserves resident CLI memory separately from compute, and supplies task-owned PATH adapters for common package, compiler, graph, browser and Nix entry points.
The wrapper surrounds the existing launch command after account resolution and before backend delivery, so it applies to every harness and runtime backend without driving their lifecycle.
Supervisor sessions do not acquire resident worker leases: primary sessions start outside this wrapper, and persistent second mates keep the compute adapters and selected policy without waiting for resident capacity.
Their local compute commands still require stage reservations.
Interactive launches retain the controlling terminal, transfer foreground ownership to the verified child process group before execution, and restore it after completion; terminal interrupts reach the running CLI normally.
Existing account authentication and pin validation remain in the account adapter.
Worker manifest validation rejects changed directory, branch, task, account configuration or argv rather than choosing another account or directory.
Budget-owner recovery never automatically relaunches saved commands; worker recovery belongs to [supervision](architecture.md#event-driven-supervision).
Relaunch preparation creates a new manifest from the supervisor's validated task record.

PATH adapters catch ordinary graphify launches from commit hooks as well as worker commands.
Unclassified package scripts and local stages reserve exclusive capacity.
Direct interpreter invocations, absolute executable paths and tools that replace PATH must use `run` or `fm-resource-stage.sh` explicitly.
These integration boundaries are not an operating-system sandbox; the budget cannot constrain arbitrary unintegrated processes or unrelated desktop applications.
Supported read-only package queries (`npm`/`pnpm` view, info, ls/list, outdated, help and bare version; `yarn` info, list, outdated and help; version/help flags) do not require a compute reservation.

`fm-test-run.sh` and `fm-lint.sh` acquire exclusive stage reservations when configured, including when called by no-mistakes agents outside the original worker environment.
Their inspection modes remain available without compute.
Other projects can use `fm-resource-stage.sh` around existing local stage commands without changing the shared no-mistakes daemon.
Do not wrap an entire no-mistakes controller or its CI wait in a compute lease: only its local commands acquire capacity.
Keep the existing review, test, documentation, lint and CI requirements; no broad local suite is added by this integration.

## Composite work and cleanup

Reserve browser plus server as one outer stage and keep both in that stage's process group.
Give each task a new browser profile and a task-specific server port; only reuse a server after checking its task, process identity and build commit.
A browser stage creates a private profile, named Chrome automation session, server/bridge port candidates and a same-commit resource manifest, exported through `FM_RESOURCE_BROWSER_PROFILE`, `FM_RESOURCE_SERVER_PORT` and `FM_RESOURCE_BROWSER_MANIFEST`.
Nested browser stages initialize these resources if the outer compute reservation has none; otherwise they reuse the inherited profile and composite lifetime.
Project server configuration must consume that port and keep reuse disabled by default; a bind collision must fail rather than attach to a different server.
The Chrome adapter rejects short requests outside that composite lifetime and clears ambient auto-connect and browser URL settings when creating it.
The `npx chrome-devtools-mcp` adapter recovers the caller's existing browser reservation from verified process ancestry, including the detached bridge that `chrome-devtools-axi` starts inside a browser stage, whether or not the MCP transport filters lease environment variables.
It restores the owned browser context and attaches the bridge process group to that reservation without queuing a second job; a launch without a live ancestor browser reservation queues for its own browser reservation.
The wrapper exports `FM_RESOURCE_CPU_WORKERS` and `FM_RESOURCE_BROWSER_WORKERS` for project runners, and applies direct Vitest, Node test, Playwright, graphify and Nix caps where the command interface supports them.
Package-script Vitest runs inherit `VITEST_MAX_WORKERS` and the older thread/fork environment limits, with minimum workers set to one; see [Vitest's environment variable migration](https://vitest.dev/guide/migration.html).
Prepared launches and direct leased package-test runs install a Node PATH adapter that caps `node --test` before file arguments, including npm and pnpm package scripts.
Shadow operation retains two workers on desk power or one on portable power; enabled operation uses the admission level's worker count below.
Portable power means a non-AC source, or AC while the owner's recent battery history shows the charge falling; AC that holds its charge is desk power whatever the adapter wattage.
A client served by an owner that predates this classification applies the portable caps; one served by an owner without bridge recovery queues a bridge that lacks lease variables for its own browser reservation.
Explicit Node concurrency limits at or below the cap are preserved, and other Node invocations pass through unchanged.
For npm, pnpm and yarn `run <script>` or `test`, simple package scripts invoking `playwright test` receive one worker, while simple Node test scripts rely on the prepared Node adapter subject to the PATH limitations below.
Scripts containing `playwright test` or `node --test` tokens anywhere are refused unless they are recognized as a simple runner command; this includes shell compounds with setup or cleanup commands and script-level `--` terminators.
Package directory and single workspace selectors are resolved before inspecting the script; workspace selections that cannot be resolved to one package are refused.
Playwright forwarding is refused if npm receives a runner-level `--` after its forwarding separator, or if pnpm or yarn receives a forwarded `--`.
Worker-cap detection is limited to the supported explicit `run <script>` and `test` forms and recognized option operands.
It does not resolve package selection from npm configuration files or environment variables, npm option abbreviations or combined short flags, or indirect runners such as `bash tests.sh`.
Separate operands for unrecognized options, such as `npm --fetch-retry-mintimeout 10 run test` or `node --dns-result-order ipv4first --test`, are outside this containment; use the full `--option=value` form instead.
Package scripts invoking Node by an absolute path or shadowing `node` with a project-local executable bypass the PATH adapter; invoke that runner directly through `run` for a worker cap.
Yarn Classic 1.22.22 prepends its own temporary Node launcher ahead of the PATH adapter, so package scripts such as `node --test --test-concurrency=99 n*.cjs` remain uncapped with either new or inherited reservations on desk or portable power; invoke Node directly through `run` for a worker cap.
`playwright test # smoke` is an unsupported npm, pnpm and yarn package-script shape: a trailing shell comment can swallow the appended `--workers=1`, leaving the original Playwright concurrency unchanged.
These package scripts still reserve exclusive global capacity.
Project configuration still needs to consume the exported values for custom runners and Next compiler settings.
Neither a generic Node heap limit nor these worker defaults is a process-tree memory ceiling.
The reservations are planning budgets, with live memory pressure providing the admission veto.
An oversized project must request a larger `--memory-mib` reservation.

Nested stages inherit and, if necessary, atomically upgrade the outer reservation.
An upgrade that cannot be admitted at once, because the admission level holds its class, exclusive work would run beside other heavy leases, or the larger reservation does not fit, is refused with a message to re-run the work as its own top-level job of that class.
It never waits inside the lease: a waiting upgrade keeps its own lease while waiting for others to drain, so two such upgrades could wait on each other forever.
Start heavy or Nix work as its own top-level job instead of nesting it; `bin/fm-resource-run run --help` owns that rule.
Do not launch independent parallel stages behind a single composite token.
Keep the parent stage alive until all owned resources finish; detached sessions other than verified browser bridge groups need their own explicit leased lifetime.
In particular, a browser automation CLI's short connection request is not proof that its persistent browser or bridge stopped.
Launch the browser/server under the composite stage and connect the client to that owned instance; never attach the budget to an unrelated existing browser.

The ledger binds boot identity, kernel process start time, nonce and process group.
Heartbeat expiry alone cannot release capacity while the controller and an owned group survive.
Reconciliation releases an unbound lease when its controller identity is dead or was reparented to process 1 after requesting the lease; a bound lease retains capacity until its tracked groups drain, even if its controller dies or becomes orphaned.
The recorded-parent rule below applies to unbound leases, preserving launchd-parented controllers and recording the first observed parent for older ledgers.
An unanchored surviving group with a live controller is quarantined, retaining capacity without signaling an unverified process.
Cancellation sends TERM to verified members, then KILL after the configured grace, and never kills by executable name or port.
Stopping the owner preserves live reservations for reconciliation by its replacement.
Once a lease is released under these reconciliation rules, the owner checks the browser manifest's lease, boot and profile identity and removes the token directory, including its profile and caches.
The same reconciliation handles completion, cancellation, inherited browser stages, attached bridge groups and owner recovery.
Unknown or corrupt recovery state fails closed; preserve it for inspection rather than deleting it to regain slots.

## Exceptions and rollout

### Admission levels

`policyMode` defaults to `shadow`: every tick computes the level and appends its timestamp, reason, since time and next step-up time alongside the input sample and actual decision in private `policy.jsonl`; the existing rules still decide admissions, reservations, cancellations and worker caps.
The log retains the supplied wall, monotonic and uptime clocks and boot identity for offline replay without reconstructing freshness from a sample timestamp.
Observation storage is limited to two 64 MiB files, `policy.jsonl.1` followed by `policy.jsonl`; the owner will not replace an archive less than 48 hours old.
If a policy log append fails or its retention limit is reached, the owner reports the missing observation in status and stderr; the next successful record also identifies the preceding logging error.
Other persistence failures, including a full filesystem, can stop the owner and prevent the error marker from being saved.
Such gaps make the observation window incomplete and unsuitable as rollout proof.
The metrics ring and JSON status also include the policy decision.
Use retained policy logs for comparison and replay of measured history, including available incident readings; policy logs are separate from supervisor transition notifications.
Enabled operation uses live headroom by default; `fullLevelEnabled=false` remains a conservative single-job override.
The explicit installation command enables the policy automatically when its documented safety conditions hold.

With `policyMode=on` and monitor telemetry, one level sets admission and caps:

| Level | Measurements | Admission |
|---|---|---|
| Full | Wall power, nominal thermal, normal memory, Full enabled | Heavy jobs admitted by measured headroom, exclusive jobs run alone, four test workers |
| Normal | Healthy battery operation with lid open, fair thermal, or wall power with Full disabled | One heavy job, four test workers on wall power or two on battery |
| Reduced | Memory warning without growing swap, or staged recovery | One test, graph or browser job, two test workers; builds and exclusive jobs wait |
| Stop | Serious thermal, battery below 30%, missing/stale readings, growing swap during warning, sustained swap growth or AC discharge | No new compute; running jobs finish |
| Stop and cancel | Critical thermal or memory, battery below 15%, emergency latch, lid closed without wall power | Running heavy jobs are cancelled using the configured grace period |

The exact headroom thresholds, admission spacing, idle-lease accounting and optional emergency ceiling are owned by `bin/fm-resource-run --help`.
Playwright stays at one worker at every admitted level.
Worker caps are applied when a command starts; running tools retain their existing arguments, while new and nested commands receive the current owner cap without exceeding the outer command's cap.
Nested reservation growth uses the same headroom checks as queued work; nested exclusive work is refused while another heavy lease exists.
With monitor telemetry, admission combines measured free memory with pressure, swap, CPU load and reservations for recently admitted or increased work whose RSS has not caught up.
The resident-session exemption for warning memory pressure remains; sustained swap growth, unknown readings and critical pressure still hold resident admissions.

With monitor telemetry, level reductions are immediate; recovery climbs only one level per uninterrupted dwell: 240 seconds after heat, 60 after memory, and 30 after missing readings, source changes or sampling discontinuities.
A shorter intervening problem never shortens an outstanding heat dwell.
Adapter wattage changes alone on wall power do not restart recovery.
Thermal critical and emergency-sleep signals latch until explicit evidence-based clearing, including across owner recovery; critical memory, battery cancellation and lid cancellation do not create thermal latches.
After clearing a thermal latch, each recovery rung still requires the heat dwell.

Enabled reservations use the largest process-tree RSS peak recorded for the same task in the same class, plus 25% headroom, rounded up to 64 MiB; a task without history in that class uses the class default, and resident sessions retain 512 MiB.
One task's large peak never raises another task's reservation.
For example, a task whose exclusive job peaked at 1,591 MiB reserves 2,048 MiB for its next exclusive job, while another task's exclusive job still reserves the 4,096 MiB default.
Per-task peaks accumulate in the durable ledger, bounded to the most recently observed tasks per class, and are recovered from available metrics; older class-wide peaks are dropped rather than carried over as every task's floor.
Status reports the class defaults and each learned task's reservations.
An explicit reservation must meet the task's current measured minimum, or the class default without history, without exceeding the configured individual reservation limit; a refused reservation names that allowed range.
These observed peaks are planning estimates, not memory ceilings or proof that a different job of the same class will fit; request a larger reservation for a larger workload.
Enabled aggregate admission uses live headroom rather than the legacy total reservation budget; with monitor telemetry, measured pressure and swap growth remain independent safety inputs.

### Legacy admission during shadow observation

Missing, stale, unavailable, wrong-boot or malformed monitor samples hold new compute and resident workers.
Resident workers may start under warning memory pressure, subject to the resident count, actual memory reservations and other telemetry checks; critical or unknown pressure holds new workers.
Resident workers are also admitted during recovery hysteresis; serious or critical thermal holds them.
During shadow observation, heavy and exclusive jobs remain held under warning pressure.
A closed lid holds new compute and resident workers on battery, UPS or draining AC; steady AC permits admission subject to the other telemetry checks.
A missing or non-boolean lid reading still holds admission.
A closed lid on battery, UPS or draining AC cancels running heavy leases through the ordinary SIGTERM then SIGKILL path after `graceSeconds`, leaving resident worker leases running.
The queue admits requests that fit the available capacity without reserving memory for waiting non-priority requests, so a queued ordinary exclusive job cannot block workers or smaller compute jobs behind it; a waiting `--priority` request is the one exception, under the rule `bin/fm-resource-run run --help` owns.
Reconciliation drops queued requests whose controller identity is dead or whose controller was reparented to process 1 after it started waiting; such a controller cannot queue again.
A controller whose parent was already process 1 when it first asked, such as one started by launchd, is admitted normally.
A request from a client or ledger that predates parent tracking records the controller's observed parent when the owner first sees it, so only a later transition to process 1 drops it.
The owner uses the monitor's observation time and uptime, restarts recovery after source or monitor-instance changes, observed suspension or gaps longer than ten seconds, and persists its last blocking cause.
An explicit `emergency --evidence` records an observed emergency sleep; a critical thermal reading also latches conservatively without asserting that sleep occurred.
On macOS, an observed wake or monitor discontinuity also checks `pmset -g log` for `Thermal Emergency Sleep` from the second containing the last recorded sample, with a three-second command timeout.
Wall-clock/uptime divergence, sampling gaps longer than ten seconds, monitor restarts, sequence regression or jumps exceeding ten samples, and boot changes trigger that check; its sampling cursor survives owner restart.
A matching entry latches its log timestamp, cancels running heavy compute and refuses new compute even if current telemetry has cooled or is unavailable.
The monitor's `thermalEmergencySleep` flag remains an independent latch source.
Status exposes the latest `powerLogCheck`, including command unavailability or failure; these failures do not themselves latch, and Linux never runs the command.
Failed reads retain their unchecked interval across owner restart and retry at most once every ten seconds.
Consumed emergency timestamps are excluded from later reads so an explicit clear does not replay the same evidence.
With no prior sampling cursor, historical emergencies still require inspected OS evidence and the explicit `emergency` command.
Clear the latch only with `clear-emergency --evidence` after inspecting that evidence.
Heavy compute must still satisfy continuous recovery hysteresis after a clear, warning, wake or owner restart: `recoverySeconds` of uninterrupted nominal or fair thermal, normal memory pressure and an unchanged power source and monitor.
Fair is the ordinary thermal state of a Mac under sustained multi-worker load, below throttling, so it counts toward recovery and never holds admitted work.
After the running owner observes serious or critical thermal, the OS thermal warning or the emergency latch, its next recovery needs twice `recoverySeconds`, and any further serious reading restarts it.
The doubled-window marker is held in memory: an owner restart uses the base window unless it observes another thermal signal or the persisted emergency latch.

### Shared ownership and notifications

The bounded private metrics ring records telemetry and numeric resource usage by lease, without prompts, cookies or environment contents.
Transition history, current cause and quarantine status provide the Firstmate exception summary; there is no permanent AI health watcher.
A request waiting more than ten minutes, or waiting on capacity held by its own process or an ancestor compute stage rather than its resident worker lease, emits one stuck-request notification through the registered transition check.
The notification names the request, task, workload class, wait duration and blocking lease holders with their process and task identities, or the admission policy when no lease holds the requested capacity.
Its notification marker survives owner recovery, preventing repeated notifications for the same queued request.
An exclusive lease held for more than one hour emits one long-held notification naming its controller PID, task, workload class and elapsed holding time, even without a queued request.
Its separate per-lease notification marker survives owner recovery; the notification alone does not cancel a live job.
Indexing and backup policies stay with the opted-in dotfiles helper; this implementation never excludes worktrees or deletes unique work.

Use `bin/fm-test-run.sh tests/fm-resource.test.sh` to exercise socket admission, process ownership and fixture policy failures without generating thermal load.
Actual Herdr restore testing requires a separate guarded Herdr lab.
Full Playwright, real Nix and local no-mistakes calibration, idle service overhead measurement, sleep/wake/unplug trials and any higher concurrency need a coordinated quiet window.
Do not treat short fixture runs as thermal or capacity certification.
