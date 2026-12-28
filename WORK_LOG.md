# Work Log

Chronological record of merged PRs and closed issues, newest first. Maintained automatically by the Guide role.

## Archives

- [2026-10](work_log/WORK_LOG_2026-10.md)
- [2026-09](work_log/WORK_LOG_2026-09.md)
- [2026-08](work_log/WORK_LOG_2026-08.md)
- [2026-07](work_log/WORK_LOG_2026-07.md)
- [2025-12](work_log/WORK_LOG_2025-12.md)

## Entries

### 2026-12-28

- **PR #491**: fix: verify the Linux release download without gh, and fall back when gh is not logged in
- **Issue #488** (closed): Verify the Linux release download without gh, and fall back when gh is not logged in

### 2026-12-27

- **PR #501**: Keep the data directory private to its owner
- **Issue #500** (closed): Turn code scanning back on

### 2026-12-25

- **PR #498**: fix: count each Claude response once in the transcript importer (#486)
- **Issue #486** (closed): Count each Claude response once in the transcript importer: lines that share a message.id are summed
- **PR #494**: fix: keep every debug.log line when the app and a CLI command log at once
- **PR #492**: docs: refresh the roadmap for the December merges and today's tracker
- **Issue #487** (closed): Stop debug.log losing lines when the app and a CLI command log at the same time
- **Issue #489** (closed): Refresh docs/ROADMAP.md: five of six Next items are merged and the CodeQL hold list is out of date
- **PR #485**: Put the macOS release steps in .repo/release-policy.md: /repo:release publishes no LLMMonitor.zip
- **Issue #460** (closed): Put the macOS release steps in .repo/release-policy.md: /repo:release publishes no LLMMonitor.zip, so Update Now would offer nothing

### 2026-12-24

- **PR #484**: build: add opt-in Developer ID signing and notarization to build-macos-app.sh
- **Issue #446** (closed): Add an opt-in Developer ID signing and notarization step to build-macos-app.sh so Update Now can install a release
- **PR #455**: chore: read both bundle version fields from the built executable
- **Issue #437** (closed): Set both macOS bundle version fields from the built executable

### 2026-12-23

- **PR #461**: docs: reflow CLAUDE.md to one sentence per line with a CI cap
- **Issue #447** (closed): Reflow CLAUDE.md to one sentence per line so parallel PRs stop conflicting in it

### 2026-12-22

- **PR #480**: docs: name 2.3.0 as the release to publish and mark 2.2.0 unpublished
- **Issue #457** (closed): Number the first real release 2.3.0: Update Now can never install a release tagged v2.2.0
- **PR #477**: refactor!: remove import-time OpenAI renewal and UsageProviderClient
- **Issue #435** (closed): Remove the unused UsageProviderClient protocol and the import-time OpenAI token renewal left behind by #104

### 2026-12-21

- **PR #474**: fix: make the loom-daemon self-test independent of host installs
- **Issue #468** (closed): Self-test falsely reports a missing-binary check failure on hosts with loom-daemon installed
- **PR #463**: fix: fold the transcript home redactor into redactHomePaths(inText:)
- **PR #458**: fix: require a positive denominator for calibration per-point ratios
- **Issue #454** (closed): Fold TranscriptImporter.redactPath into redactHomePaths(inText:): two free-text home redactors, each missing a case the other handles
- **Issue #442** (closed): Keep calibration ratios undefined on days with zero quota points
- **PR #470**: fix: reject non-finite --min-points values in calibrate CLI
- **PR #448**: fix: list imported Claude resets before the first usage poll
- **PR #466**: fix: restart the calibration delta baseline after a reading gap
- **PR #467**: refactor: fold four helper-binary resolvers into one shared lookup
- **PR #465**: fix: install the Linux daemon without sudo in a fresh home
- **PR #464**: fix: keep an app bundle installed when an update cannot be confirmed
- **PR #456**: fix: stamp usage-free transcripts so bounded token sync advances
- **PR #453**: fix: reject a pasted reset grant list with non-object elements
- **PR #449**: fix(accounts): return an empty JSON array when listing finds no matches
- **PR #444**: fix: route Loom live check and peer fetch through runCapturing
- **PR #445**: fix: evaluate Claude reset advice per grant
- **Issue #469** (closed): calibrate --min-points inf fails the JSON export via the echoed threshold
- **Issue #439** (closed): Show imported Claude reset balances in accounts list before the first usage poll
- **Issue #452** (closed): Count quota points consistently across gaps in daily readings
- **Issue #462** (closed): Fold the four helper-binary resolvers (codex, loom-daemon, docker, ssh) into one shared lookup
- **Issue #459** (closed): Install the Linux daemon in a fresh home without invoking sudo
- **Issue #450** (closed): Keep a recoverable app bundle when update confirmation fails
- **Issue #441** (closed): Let bounded token sync advance past unchanged transcripts with no usage
- **Issue #443** (closed): Preserve the previous reset balance when a pasted grant list is malformed
- **Issue #440** (closed): Return an empty JSON array when accounts list finds no matches
- **Issue #433** (closed): Route LoomAccountsCheck.run and CodexPeerReadings.run through SubprocessIO.runCapturing (two hand-copied loops missed the #358 Linux fix)
- **Issue #438** (closed): Evaluate Claude reset expiry advice per grant
- **PR #436**: refactor: remove uncalled deactivateCredential and two dead accessors
- **Issue #432** (closed): Remove three uncalled declarations: OAuthPoller.deactivateCredential, SubprocessIO.sigpipeIsIgnored, QuotaCalibration.DailyRow.rawTokens

### 2026-12-20

- **PR #416**: fix: export the Fable weekly bucket (7d_oi) as models.fable in ranking.json

### 2026-12-19

- **PR #428**: feat: add claude env reconcile to recover stale env keys
- **Issue #420** (closed): Recover a Claude env entry that is more than one credential rotation behind

### 2026-12-18

- **PR #417**: fix: one account row per seat of a Claude org
- **Issue #404** (closed): Two seats in the same organization collapse into one account (account id = organization id)

### 2026-12-17

- **PR #422**: Bump Repo Skills 0.26.1 -> 0.29.20

### 2026-12-08

- **Issue #412** (closed): docs: record how `claudeauth` shares `accounts.env` with this app

### 2026-12-07

- **Issue #327** (closed): AppUpdater: pass the bundle path as an argv parameter, not interpolated into the relaunch shell script
- **Issue #323** (closed): Offer an in-app "Update now" when a newer release is available
- **PR #325**: feat: add in-app update check and one-click self-install for macOS
- **PR #340**: feat: exclude personal accounts from sync and clipboard exports
- **Issue #338** (closed): Per-account scope (personal | work): push/export skip personal accounts; popover marks them
- **Issue #285** (closed): Show each account's available usage-limit resets (weekly and per-model) alongside utilization
- **Issue #358** (closed): Codex quota container hardening: build retry, tarball pin, partial subprocess output
- **Issue #357** (closed): Codex quota container is replaced every cycle when LLM_MONITOR_CODEX_QUOTA_IMAGE is a digest reference
- **Issue #320** (closed): Codex accounts show "usage unknown" on a host that no longer runs Codex, though other hosts hold fresh readings

### 2026-12-06

- **PR #321**: feat: mirror Codex readings from peer hosts over ssh, read-only
- **PR #406**: fix(codex-quota): retry and verify image builds, keep partial output
- **PR #405**: fix: match quota containers by create-time image, not ps display
- **PR #334**: feat: show Claude limit resets from a pasted cedar_ember reading
- **Issue #394** (closed): Update CLAUDE.md reset-expiry guidance after PR #393 merges
- **PR #393**: feat: read app-server reset credits with per-credit expiry into ResetAdvisor
- **PR #356**: Read Codex quota through persistent per-profile containers
- **Issue #392** (closed): Codex app-server readings drop reset credits: parse rateLimitResetCredits, including each credit's expiry
- **Issue #379** (closed): Loom config resolver exits 126 once defaults.json is over 128 KB; create-pr.sh stops after the push

### 2026-12-05

- **PR #401**: docs: backfill CHANGELOG Unreleased entries since 2.2.0
- **PR #402**: docs: refresh roadmap for 2.2.0 prep and current issue states
- **Issue #397** (closed): Backfill CHANGELOG [Unreleased] with the user-visible fixes and feature merged since 2026-11-23
- **Issue #399** (closed): Refresh docs/ROADMAP.md: all three Now items and most of "Blocked and waiting" are done or closed
- **Issue #400** (closed): Refresh docs/ROADMAP.md: all three Now items and most of "Blocked and waiting" are done or closed
- **Issue #398** (closed): Backfill CHANGELOG [Unreleased] with the user-visible fixes and feature merged since 2026-11-23

### 2026-12-03

- **PR #371**: feat: register Loom Codex profiles discovered mid-run on the poll tick
- **Issue #368** (closed): Register new Loom Codex profiles on a poll tick, not only at launch or by codex list

### 2026-11-29

- **PR #366**: refactor!: remove the Claude Monitor compatibility shims
- **Issue #210** (closed): Remove Claude Monitor → LLM Monitor compatibility shims (~/.claude-monitor symlink, claude-monitor alias)

### 2026-11-28

- **Issue #388** (closed): WORK_PLAN.md plan-body region and render_plan_body() disagree, so each rewrites the other
- **Issue #385** (closed): Prune two retired Loom surfaces the resync cannot reach: clean-labels.sh and loom-reference.md
- **PR #386**: chore: drop orphaned Loom surfaces clean-labels.sh and loom-reference.md

### 2026-11-26

- **PR #381**: chore: gitignore loom-daemon's account-ranking cache
- **Issue #380** (closed): check-main-clean.sh exits 3 on a clean main because loom-daemon writes .loom/account-ranking.codex there
- **Issue #377** (closed): Describe Codex profile discovery in CLAUDE.md without naming the scan helper
- **PR #378**: docs: drop CodexProfiles.scan() reference from CLAUDE.md
- **Issue #375** (closed): CI flake in build-linux when the Ubuntu security index changes during SQLite setup
- **PR #373**: fix: honor archived provider rejections in the popover pool tally
- **Issue #372** (closed): Honor stored provider rejections in the popover pool tally
- **PR #370**: fix: classify stored windows at their cap as spent in the export status path
- **Issue #367** (closed): accounts list counts Codex seats at 100% weekly as usable while the popover counts them exhausted

### 2026-11-23

- **PR #360**: Dependabot: render dependabot.yml from the org policy
- **PR #355**: chore: repo hygiene fixes and identifier scrub

### 2026-11-22

- **Issue #350** (closed): Record the #346 child-PATH invariant (CLAUDE.md + CHANGELOG), and dedup the tilde-expansion block
- **PR #351**: refactor: share home expansion for Codex and Loom search paths
- **PR #346**: Give the Loom live Codex check a PATH that reaches the container runtime

### 2026-11-21

- **PR #345**: fix: build Linux container binaries as the invoking user
- **Issue #343** (closed): Linux container build writes root-owned .build into user checkouts (fleet clean residue)
- **Issue #231** (closed): Live-verify LoomAccountsCheck against a populated 'accounts check --live' report
- **Issue #341** (closed): ci: settle whether CodeQL swift/cleartext-storage-database is in scope for the by-design cleartext usage.db

### 2026-11-19

- **Issue #333** (closed): Popover: compareRows re-derives effectiveSortBy/visibleProviders and rateLimit per comparison (residual of #330/#331)
- **PR #335**: perf(popover): prepare sort keys once per sort instead of per comparison
- **Issue #331** (closed): Popover: hoist poolTallies/visibleProviders out of the per-row ForEach closure (residual of #330)
- **PR #332**: perf(popover): hoist poolTallies/visibleProviders out of the per-row closure
- **PR #329**: fix(popover): drop the per-row "resets: unknown" label
- **PR #330**: perf(popover): stop re-sorting every account per row on each redraw
- **Issue #326** (closed): Finish the repository-owner rename: stale rjwalters references outside the #323 scope

### 2026-11-18

- **PR #316**: ci: qualify Build workflow for GitHub merge queues
- **Issue #318** (closed): ci: settle whether CodeQL default setup reports on merge_group before selecting required checks
- **Issue #315** (closed): ci: qualify PR checks for GitHub merge queues

### 2026-11-17

- **PR #312**: fix: walk flattenValue object keys in sorted order so archive truncation is deterministic
- **Issue #301** (closed): flatten's 200-field cap truncates wham/usage archives nondeterministically (unordered dictionary walk)
- **PR #311**: fix: tie-break usage_history newest-row reads to the real row after a reset
- **Issue #310** (closed): latestUsage's point-read can return the synthetic reset row (no rowid tiebreak, no is_synthetic filter)
- **PR #309**: refactor: share the pool-input assembly and record-based reset advice
- **Issue #305** (closed): ResetAdvisor wiring re-derives inputs the codebase already spells once
- **PR #307**: docs: document ProviderPoolSummary/ResetAdvisor entries and update menubar/exporter notes in CLAUDE.md
- **Issue #306** (closed): CLAUDE.md: add ResetAdvisor.swift / ProviderPoolSummary.swift entries, and main.swift's menubar description is now stale
- **PR #304**: feat: flag accounts that should spend a stored limit reset (read-only)
- **Issue #303** (closed): Flag when an account should spend a stored limit reset (read-only; operator spends by hand)
- **PR #302**: feat: per-provider pool summary tabs in the popover and an accounts list CLI
- **Issue #297** (closed): Separate accounts into one tab per provider (pools of ~20 accounts each)
- **PR #299**: feat: surface Codex unused limit-reset credits from wham/usage readings
- **Issue #298** (closed): Show Codex reset credits: wham/usage already returns rate_limit_reset_credits

### 2026-11-14

- **PR #295**: docs: link ROADMAP.md from README and mark it human-maintained
- **Issue #290** (closed): docs/ROADMAP.md is unreferenced and off the path Loom's roadmap lookup reads
- **PR #294**: fix: refuse install-linux.sh --from-release on non-x86_64 hosts
- **Issue #289** (closed): install-linux.sh --from-release: refuse a non-x86_64 host before downloading
- **PR #286**: docs: roadmap as of 2026-11-13
- **PR #293**: chore: roll CHANGELOG to 2.2.0 and bump version strings
- **Issue #287** (closed): Prepare the 2.2.0 release: roll CHANGELOG [Unreleased] and bump the version
- **PR #292**: feat: add --list and --filter to selftest
- **Issue #288** (closed): selftest: add --list and --filter <substring> to run part of the suite

### 2026-11-13

- **PR #283**: Bump Repo Skills 0.25.10 -> 0.26.1

### 2026-11-09

- **PR #279**: docs: document claude sync and LOOM_SHARED_TOKENS_DIR
- **Issue #278** (closed): Document `llm-monitor claude sync` and the token-directory overrides in README and --help

### 2026-11-07

- **PR #276**: Bump Repo Skills 0.25.1 -> 0.25.10

### 2026-11-06

- **PR #274**: docs(changelog): backfill Unreleased with user-visible changes since 2.1.0
- **Issue #273** (closed): Backfill CHANGELOG [Unreleased] with the user-visible PRs merged since 2.1.0

### 2026-11-01

- **PR #271**: Bump Repo Skills 0.24.7 -> 0.25.1

### 2026-10-31

- **PR #268**: ci: move build-macos runner from macos-14 to macos-15
- **Issue #267** (closed): CI: move macos-14 runner pins to macos-15 before the 2026-11-02 image retirement

