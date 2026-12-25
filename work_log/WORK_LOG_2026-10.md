# Work Log Archive — 2026-10

Sections moved byte-for-byte from [WORK_LOG.md](../WORK_LOG.md) by `loom-daemon work-docs archive`.

### 2026-10-25

- **Issue #265** (closed): syncClaudeTokenFiles rewrites accounts.env, fighting external managers (claudeauth)

### 2026-10-23

- **Issue #246** (closed): Linux: top-bar tray indicator (AppIndicator) reading ranking.json

### 2026-10-21

- **PR #261**: Bump Repo Skills 0.24.3 -> 0.24.7

### 2026-10-17

- **Issue #259** (closed): Add a LICENSE file
- **PR #258**: chore: gitignore .loom/accounts.json (per-host Loom account pool state)
- **PR #242**: chore(claude): track .claude/settings.json

### 2026-10-16

- **PR #254**: Bump Repo Skills 0.24.1 -> 0.24.3

### 2026-10-15

- **PR #252**: Bump Repo Skills 0.19.5 -> 0.24.1

### 2026-10-07

- **Issue #243** (closed): Calibration alert: replace menu-bar dot with popover footer notice; ignore near-empty token days
- **PR #244**: Calibration alert: popover footer notice; ignore near-empty token days (#243)

### 2026-10-05

- **PR #237**: feat(ui): say why a stale or never-read row is blank
- **PR #241**: fix: keep a stored 401 sticky and stop treating a missing credential as one
- **PR #240**: fix: persist 401 poll failures and export revoked credentials as blocked
### 2026-10-03

- **Issue #238** (closed): Second launch of LLMMonitor should not start a second instance
- **PR #239**: Refuse a second LLMMonitor instance on the same data directory

### 2026-10-02

- **PR #236**: Resizable popover, no empty launch window, drop even-burn mark

### 2026-10-01

- **Issue #234** (closed): selftest push: stub ssh re-execs Bundle.main.executablePath → unbounded recursion when suite runs from a standalone binary
- **PR #235**: fix(selftest): stop the push check re-execing a non-CLI host (#234)
