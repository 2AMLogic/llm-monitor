# Work Plan

Backlog snapshot from current GitHub label state, maintained by the Guide role.
Direction lives in the hand-written roadmap: [docs/ROADMAP.md](docs/ROADMAP.md).

The body below is a snapshot of GitHub label state as of the last merged docs-maintenance PR — it may lag live labels until the next one merges. The `_Generated:` stamp at the top of the generated region dates the snapshot; `git log -1 -- WORK_PLAN.md` finds the merge that wrote it. See [WORK_LOG.md](WORK_LOG.md) for completed work.

<!-- Maintained automatically by the Guide triage agent. Manual edits are fine but may be overwritten. -->

<!-- guide:plan-body:start -->
_Generated: 2026-12-21T19:58:32Z (snapshot; compare against live labels)_
## Operator Attention: Merge-Risk-Hold Pileup

Judge-approved PRs under a hold (`loom:blocked` or `loom:operator`) — a human merge decision, or the prerequisite shown, is missing.

- **#455**: chore: read both bundle version fields from the built executable *(held: champion critical-file hold)*
- **#461**: docs: reflow CLAUDE.md to one sentence per line with a CI cap *(held: champion critical-file hold)*

## Very Important

`loom:very-important` (one counts per workspace); every stage takes these first.

_None._

## Important

`loom:important`; taken before unlabelled work.

- **#446**: Add an opt-in Developer ID signing and notarization step to build-macos-app.sh so Update Now can install a release *(held)*
- **#457**: Number the first real release 2.3.0: Update Now can never install a release tagged v2.2.0 *(held)*
- **#460**: Put the macOS release steps in .repo/release-policy.md: /repo:release publishes no LLMMonitor.zip, so Update Now would offer nothing *(held)*

## Ready

Human-approved issues (`loom:issue`) ready for implementation — excluding held (`loom:blocked`/`loom:operator`/`loom:frozen`), `loom:building`, and issues with an open linked PR (native admission `OPEN_PR`; listed under Issues with Open PRs).

_None._

## Issues with Open PRs (Not Dispatchable)

`loom:issue` issues an open linked PR already holds — native admission would refuse them (`OPEN_PR`); listed with the PR and its stage, not counted above.

_None._

## In Progress

Issues currently being built (`loom:building`).

- **#437**: Set both macOS bundle version fields from the built executable
- **#442**: Keep calibration ratios undefined on days with zero quota points
- **#447**: Reflow CLAUDE.md to one sentence per line so parallel PRs stop conflicting in it
- **#454**: Fold TranscriptImporter.redactPath into redactHomePaths(inText:): two free-text home redactors, each missing a case the other handles
- **#468**: Self-test falsely reports a missing-binary check failure on hosts with loom-daemon installed
- **#469**: calibrate --min-points inf fails the JSON export via the echoed threshold

## PRs Awaiting Review

PRs waiting on Judge (`loom:review-requested`).

- **#463**: fix: fold the transcript home redactor into redactHomePaths(inText:)

## Approved (Awaiting Merge)

PRs that passed review (`loom:pr`); unmarked PRs are queued for Champion auto-merge, PRs marked `*(held …)*` are not (the hold decides).

- **#455**: chore: read both bundle version fields from the built executable — closes #437 *(held: champion critical-file hold)*
- **#458**: fix: require a positive denominator for calibration per-point ratios — closes #442
- **#461**: docs: reflow CLAUDE.md to one sentence per line with a CI cap — closes #447 *(held: champion critical-file hold)*

## Proposed

Issues carrying `loom:curated`.

- **#249**: Opt in to selected Z.ai shared-pool seats and show sub-1% quota usage *(curated)* *(held)*
- **#468**: Self-test falsely reports a missing-binary check failure on hosts with loom-daemon installed *(curated)*
- **#469**: calibrate --min-points inf fails the JSON export via the echoed threshold *(curated)*

## Proposed (Architect / Hermit)

- **#446**: Add an opt-in Developer ID signing and notarization step to build-macos-app.sh so Update Now can install a release *(architect)* *(held)*
- **#457**: Number the first real release 2.3.0: Update Now can never install a release tagged v2.2.0 *(architect)* *(held)*
- **#460**: Put the macOS release steps in .repo/release-policy.md: /repo:release publishes no LLMMonitor.zip, so Update Now would offer nothing *(architect)* *(held)*
- **#435**: Remove the unused UsageProviderClient protocol and the import-time OpenAI token renewal left behind by #104 *(hermit)* *(held)*

## Epics

_None._

## Backlog Balance

| Bucket | Count |
|------|-------|
| Operator merge-risk holds | 2 |
| Very important | 0 |
| Important | 3 |
| Ready (`loom:issue`, net of holds/building/open-linked-PRs) | 0 |
| In Progress (`loom:building`) | 6 |
| Held, no other bucket | 2 |
| PRs awaiting review | 1 |
| Approved PRs awaiting merge | 3 |
| Curated | 3 |
| Architect / Hermit proposals | 4 |
| Active epics | 0 |
<!-- guide:plan-body:end -->
