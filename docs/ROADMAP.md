# Roadmap

LLM Monitor shows subscription quota, reset times and usage trends for Claude,
OpenAI Codex and z.ai GLM Coding Plan accounts, as a macOS menu-bar app or a
headless Linux daemon.

Status as of 2026-12-05, `main` @ `00e6a76`.

[`WORK_PLAN.md`](../WORK_PLAN.md) is generated from issue labels and
[`WORK_LOG.md`](../WORK_LOG.md) records what merged; this file is the direction.

> This file is human-maintained and intentionally not read by Loom roles' roadmap
> lookup (which only checks `docs/roadmap.md` / `ROADMAP.md`); don't "fix" the path.

## Where it stands

Release state: the next release to publish is **2.3.0** (operator ruling
2026-12-22, #457). **2.2.0** was prepared on `main` on 2026-11-14
(`UsageStore.swift` reads `static let current = "2.2.0"`, and
`CHANGELOG.md` has `## [2.2.0] - 2026-11-14`) and will not be published under
that number: Update Now (#323, on `main` since 2026-12-07) offers only a
strictly newer release, and every build that has it reports 2.2.0, so a
release tagged `v2.2.0` would be offered to none of them. The version string
stays at 2.2.0 until the attended release step changes it. The latest tag and
published GitHub release are still **v2.1.0** (2026-09-26).

Done and on `main`:

- **Three providers.** Claude over OAuth (`AnthropicAPI.swift`), Codex over
  `codex app-server` with no stored OpenAI credential (`CodexAppServer.swift`,
  design in `docs/spikes/2026-07-30-codex-usage-probe.md`), and z.ai by API key
  (`ZaiAPI.swift`).
- **One portable core, two front ends.** The menu-bar UI is fenced with
  `#if os(macOS)`; the same package builds as a headless Linux daemon
  (`HeadlessMain.swift`, `scripts/install-linux.sh`, `scripts/llm-monitor.service`).
- **Outputs other tools read.** `ranking.json` (`RankingExporter.swift`),
  transcript token ingest (`TranscriptImporter.swift`, `tokens sync`) and the
  daily quota-calibration series (`QuotaCalibration.swift`, `calibrate`).
- **Multi-host.** `accounts push` / `pull` over ssh (`AccountSyncRemote.swift`),
  rolled Claude tokens read from Loom's pool (`ClaudeTokenFiles.swift`,
  `claude sync`), Loom Codex profiles read-only (`LoomAccountsCheck.swift`).
- **Tests and CI.** `llm-monitor selftest` (`SelfTest.swift`, about 11,000
  lines, ~149 test functions, no network, with `--list` and `--filter`) runs on
  macOS and Linux in `.github/workflows/build.yml`, which also builds a
  static-stdlib `llm-monitor-linux-x64` binary and attaches it to each
  published release.

Changes since the 2.2.0 prep, already recorded in `CHANGELOG.md` `[Unreleased]`
and shipping in 2.3.0 together with the `[2.2.0]` section (all
closed/merged): per-provider popover tabs and `llm-monitor accounts list`
(#297, #302), Codex unused limit-reset credits in `codex list`, the popover,
and `ranking.json` (#298, #299), the read-only `ResetAdvisor` (#303, #304,
#305), faster deterministic popover sorting (#330, #331, #333), removal of the
Claude Monitor compatibility shims (#210), and fixes for non-root Linux
container builds (#343), Docker Desktop `PATH` in the live Codex check (#346),
deterministic Codex usage archive truncation (#301, #312), and `latestUsage`
reset-row tie-breaking (#310, #311).

## Done since 2026-11-13

- **Prepared the 2.2.0 release** (#287, PR #293 — closed 2026-11-14). Rolled
  `CHANGELOG.md` and bumped `UsageStore.swift` and `scripts/build-macos-app.sh`
  to `2.2.0`. That version was never published: the release is numbered 2.3.0
  instead (#457), and publishing it remains an attended step under "Blocked
  and waiting".
- **`selftest --list` and `--filter`** (#288, PR #292 — closed 2026-11-14).
- **`install-linux.sh --from-release` non-x86_64 guard** (#289, PR #294 —
  closed 2026-11-14). Checks `uname -m` before downloading via
  `require_x64_for_release`.
- **Live verification of `LoomAccountsCheck`** (#231 — closed 2026-11-21).
  Verified against a populated `loom-daemon accounts check --live` report.
- **Removal of Claude Monitor → LLM Monitor compatibility shims** (#210, PR
  #366 — closed 2026-11-29).
- **Renovate proposal** (PR #208 — closed without merge 2026-11-15).
  `.github/dependabot.yml` remains actions-only.

## Now

None right now: no open issue can be started today without an open PR already
in flight or a human decision. All open feature issues either have open PRs
under "Next" or are held under "Blocked and waiting", and publishing 2.3.0 is
an attended maintainer step.

## Next

- **In-app macOS update check and one-click self-install** (#323, open
  `loom:building`; PR #325, open `loom:pr`). Judge-approved and awaiting merge
  (live macOS update test noted on the PR).
- **z.ai seats from Loom's shared API-key pool, and sub-1% burn display**
  (#249, open `loom:operator`; PR #352, open `loom:ci-failure`,
  `loom:operator`, replacing closed PR #250). Implements per-host opt-in
  selection of shared-pool seats and sub-1% quota display; held on the CodeQL
  gate under "Blocked and waiting".
- **Per-account scope (`personal` | `work`)** (#338, open `loom:issue`; PR
  #340, open `loom:ci-failure`, `loom:operator`). Excludes personal accounts
  from `accounts push`/`export` and clipboard exports while marking them in the
  popover; held on the CodeQL gate.
- **Per-account Claude usage-limit resets** (#285, open `loom:building`; PR
  #334, open `loom:changes-requested`, `loom:ci-failure`, `loom:operator`).
  Imports a pasted `cedar_ember` reading without storing a web cookie; live
  verification against a redacted response is tracked in #347 (open,
  `loom:operator`).
- **Codex app-server reset credits with per-credit expiry** (#392, open
  `loom:building`; PR #393, open `loom:ci-failure`, `loom:operator`). Parses
  `rateLimitResetCredits` and expiry into `ResetAdvisor`; code reviewed on the
  merits and parked on the advisory CodeQL gate.
- **Cross-host Codex usage mirroring and persistent per-profile quota
  containers** (#320, open `loom:building` / PR #321, open
  `loom:changes-requested`, `loom:ci-failure`, `loom:operator`; PR #356, open
  `loom:ci-failure`, `loom:operator`).

## Later

- **A linux-arm64 release asset.** Question first: does any host that runs the
  headless daemon need it, or is `--from-source` enough there?
- **Splitting `SelfTest.swift` and `OAuthPoller.swift`** (about 11,000 and
  3,600 lines). `selftest --list` and `--filter` (#288, closed) now remove the
  pain of running the full suite while working on one area; the remaining
  question is whether file navigation or compile-time ergonomics still justify
  a split without changing any assertion.
- **A real `lint` step.** `package.json`'s `lint` script is a placeholder.
  Question first: is the toolchain's `swift format lint` acceptable with a
  configuration that needs no mass reformat of the existing sources?

## Blocked and waiting

- **Publishing v2.3.0 (attended maintainer step).** The first release after
  `v2.1.0` is numbered 2.3.0, not the prepared 2.2.0 (operator ruling
  2026-12-22, #457): every build that has Update Now reports 2.2.0 and is
  offered only a strictly newer release, so 2.3.0 is the number that lets this
  release serve as the live test of Update Now (operator ruling 2026-12-07 on
  PR #325). `main` still carries the 2.2.0 prep (#287, PR #293 — closed). The
  release step changes the version strings to 2.3.0 when it tags, not in a
  prep PR beforehand, because a build made between a bump and the publish
  would report 2.3.0 and not be offered the release. Tagging and publishing
  requires a maintainer and triggers `publish-linux-release-asset` to attach
  `llm-monitor-linux-x64`. The step is `/repo:release`, whose seams for this
  repository live in `.repo/release-policy.md` (#460): they build
  `LLMMonitor.zip` from the tagged commit before the tag is pushed, publish
  with it attached, and `scripts/check-release.sh` then confirms the
  published release the way Update Now reads it.
- **CodeQL gate holds on open feature PRs** (PRs #321, #334, #340, #352, #356,
  #393 — all open with `loom:ci-failure` and `loom:operator`). The repo ruling
  (#341, closed) makes GitHub's default-setup CodeQL check advisory for
  `usage.db`, and these PRs are waiting on the organization-level CodeQL
  rollout / operator recheck.
- **#249 (open, `loom:operator`).** Held alongside PR #352 (`loom:ci-failure`,
  `loom:operator`) after replacing closed PR #250.
- **#347 (open, `loom:operator`).** Needs a redacted live Claude `cedar_ember`
  reset-credit response from an operator to verify PR #334's offline fixture
  against real wire data.
- **#379 (open, `loom:operator`).** Loom config resolver exits 126 once
  `defaults.json` exceeds 128 KB (`create-pr.sh` stops after push); waiting on
  operator/upstream handling.

## Not planned

- **A Linux tray indicator.** #246 (closed) was closed as not planned; Linux
  stays headless and other tools read `ranking.json`.
- **Storing an OpenAI credential.** The 2026-08-15 supersession in
  `docs/spikes/2026-07-30-codex-usage-probe.md` reversed that design; usage is
  read over `codex app-server`.
- **Calling claude.ai cookie endpoints from the app.** The README's roll-token
  section keeps those in a browser console; #285 (open, PR #334) keeps that
  boundary by reading a pasted response rather than storing a session cookie.
