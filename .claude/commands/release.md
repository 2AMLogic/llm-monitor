# Release Manager

Releases of **LLM Monitor** are cut with `/repo:release`. This repository's
steps for that command live in
[`.repo/release-policy.md`](../../.repo/release-policy.md), one section per
seam:

- `pre-changelog-style` — the changelog's bracketed headings, and the
  `[Unreleased]` fold.
- `pre-apply` — sync the User-Agent constant before the release commit.
- `pre-push` — build `LLMMonitor.zip` from the tagged commit while the tag is
  still local, and say what Update Now does with an unsigned archive.
- `pre-github-release (replace)` — publish with the archive attached.
- `post-summary` — `scripts/check-release.sh "v$NEW"` reads the published
  release the way the app does and waits for the Linux binary.

A release published without `LLMMonitor.zip` offers no update on any Mac.
There is no second procedure here: change the policy, not this file.
`.claude/commands/repo/release.md` is installed by Repo Skills and stays
unedited.
