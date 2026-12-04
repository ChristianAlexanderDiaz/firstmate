---
name: crewmate-briefs
description: Agent-only procedure for crewmate briefs. Load before creating or changing a ship, scout, or secondmate brief.
user-invocable: false
metadata:
  internal: true
---

# Crewmate briefs

`bin/fm-brief.sh` and its help own scaffold syntax, generated variants, status protocol, delivery-mode definitions of done, and exact safety mechanics.
Use its scaffold as the contract, then fill `## Captain's intent` (`{TASK}`) with the captain's own ask and any boundary the captain stated, plus the context needed to read it, including the substance of any report, decision, or PR the ask refers to; never widen the ask there into a general goal or an enumerated coverage list, because the reviewer treats that subsection as acceptance criteria.
Fill `## Firstmate spec` (`{FIRSTMATE_SPEC}`) with only the build instructions that ask requires, naming what stays out of scope when the ask is narrow; a generalization, consistency sweep, or extra hardening the captain did not ask for is follow-up work to note, not scope to add.
In a ship brief, list under `## Steps left after merge` every step the ticket already says must follow the merge, such as dev settings, secrets, an infrastructure apply, or the prod half, and leave it empty only when the ticket is done at merge; `bin/fm-brief.sh` owns that declaration.
`bin/fm-dod-lib.sh` owns intent authoring without added speaker labels or direct address, its provenance markers, what a no-mistakes worker may pass as `--intent`, and the string's self-sufficiency rule.
Keep additions task-specific rather than repeating lifecycle instructions, and alter generated sections only when the task genuinely differs from the standard shape.
For plan review boards and research brief boards, point workers to [`bin/fm-plan-board.sh`](../../../bin/fm-plan-board.sh) and its shipped template instead of asking them to hand-build a page; its header owns the payload, the fifth-grade reading rule for decision boards, and the pre-show lint contract.
Record the choices already settled at intake in the ticket, and scaffold work needing a new board with `--needs-board` to declare its resident author at dispatch.

Every ship brief must retain the worktree-isolation assertion and stop if launched in the primary checkout.
If a ship task touches firstmate's shared tracked material, explicitly require `firstmate-coding-guidelines` before editing.
If a task will drive Herdr lifecycle behavior, scaffold with `--herdr-lab`; if that need appears after an unguarded scaffold, stop and regenerate rather than adding commands by hand.
The generated Herdr contract must use a named non-`default` isolated lab and its guarded helper for every lifecycle action.

Load `secondmate-provisioning` before creating or using a charter brief and preserve its idle-by-default and marked-return-channel contracts.
Status appends are sparse supervisor-actionable events, not routine progress; `bin/fm-classify-lib.sh` owns keyed open and resolved semantics.
The scaffold is a safety contract, not a suggestion.
