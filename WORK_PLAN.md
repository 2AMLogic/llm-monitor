# Work Plan

Backlog snapshot from current GitHub label state, maintained by the Guide role.
Direction lives in the hand-written roadmap: [docs/ROADMAP.md](docs/ROADMAP.md).

The body below is a snapshot of GitHub label state as of the last merged docs-maintenance PR — it may lag live labels until the next one merges. The `_Generated:` stamp at the top of the generated region dates the snapshot; `git log -1 -- WORK_PLAN.md` finds the merge that wrote it. See [WORK_LOG.md](WORK_LOG.md) for completed work.

<!-- Maintained automatically by the Guide triage agent. Manual edits are fine but may be overwritten. -->

<!-- guide:plan-body:start -->
_Generated: 2026-11-28T13:05:00Z (snapshot; compare against live labels)_
## Operator Attention: Merge-Risk-Hold Pileup

Judge-approved PRs under a hold (`loom:blocked` or `loom:operator`) — a human merge decision, or the prerequisite shown, is missing.

- **#325**: feat: add in-app update check and one-click self-install for macOS *(held: champion merge-risk hold: human evidence gate)*
- **#366**: refactor!: remove the Claude Monitor compatibility shims *(held: champion merge-risk hold)*
- **#371**: feat: register Loom Codex profiles discovered mid-run on the poll tick *(held: champion merge-risk hold)*
- **#384**: chore: resync installed Loom surfaces *(held: champion merge-risk hold)*

## Very Important

`loom:very-important` (one counts per workspace); every stage takes these first.

_None._

## Important

`loom:important`; taken before unlabelled work.

_None._

## Ready

Human-approved issues (`loom:issue`) ready for implementation — excluding held (`loom:blocked`/`loom:operator`/`loom:frozen`), `loom:building`, and issues with an open linked PR (native admission `OPEN_PR`; listed under Issues with Open PRs).

_None._

## Issues with Open PRs (Not Dispatchable)

`loom:issue` issues an open linked PR already holds — native admission would refuse them (`OPEN_PR`); listed with the PR and its stage, not counted above.

- **#338**: Per-account scope (personal | work): push/export skip personal accounts; popover marks them — open PR #340 (held)

## In Progress

Issues currently being built (`loom:building`).

- **#210**: Remove Claude Monitor → LLM Monitor compatibility shims (~/.claude-monitor symlink, claude-monitor alias)
- **#285**: Show each account's available usage-limit resets (weekly and per-model) alongside utilization
- **#320**: Codex accounts show "usage unknown" on a host that no longer runs Codex, though other hosts hold fresh readings
- **#323**: Offer an in-app "Update now" when a newer release is available
- **#368**: Register new Loom Codex profiles on a poll tick, not only at launch or by codex list

## PRs Awaiting Review

PRs waiting on Judge (`loom:review-requested`).

_None._

## Approved (Awaiting Merge)

PRs that passed review (`loom:pr`); unmarked PRs are queued for Champion auto-merge, PRs marked `*(held …)*` are not (the hold decides).

- **#325**: feat: add in-app update check and one-click self-install for macOS — closes #323 *(held: champion merge-risk hold: human evidence gate)*
- **#366**: refactor!: remove the Claude Monitor compatibility shims — closes #210 *(held: champion merge-risk hold)*
- **#371**: feat: register Loom Codex profiles discovered mid-run on the poll tick — closes #368 *(held: champion merge-risk hold)*
- **#384**: chore: resync installed Loom surfaces *(held: champion merge-risk hold)*

## Proposed

Issues carrying `loom:curated`.

- **#249**: Opt in to selected Z.ai shared-pool seats and show sub-1% quota usage *(curated)* *(held)*
- **#285**: Show each account's available usage-limit resets (weekly and per-model) alongside utilization *(curated)*
- **#320**: Codex accounts show "usage unknown" on a host that no longer runs Codex, though other hosts hold fresh readings *(curated)*
- **#323**: Offer an in-app "Update now" when a newer release is available *(curated)*
- **#338**: Per-account scope (personal | work): push/export skip personal accounts; popover marks them *(curated)*
- **#368**: Register new Loom Codex profiles on a poll tick, not only at launch or by codex list *(curated)*

## Proposed (Architect / Hermit)

_None._

## Epics

_None._

## Backlog Balance

| Bucket | Count |
|------|-------|
| Operator merge-risk holds | 4 |
| Very important | 0 |
| Important | 0 |
| Ready (`loom:issue`, net of holds/building/open-linked-PRs) | 0 |
| In Progress (`loom:building`) | 5 |
| Held, no other bucket | 6 |
| PRs awaiting review | 0 |
| Approved PRs awaiting merge | 4 |
| Curated | 6 |
| Architect / Hermit proposals | 0 |
| Active epics | 0 |
<!-- guide:plan-body:end -->
