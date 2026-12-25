# Release policy — llm-monitor

Steps that `/repo:release` runs in this repository, one section per seam.
`.claude/commands/release.md`, the older `release` command, points here.

The app version lives in one Swift source constant (see CLAUDE.md "Version
Management"). The packaging script reads it back from the executable it just
built and writes that value into both bundle version fields, so the `bump:`
command below edits the constant and nothing else.

A release must carry a `LLMMonitor.zip` asset with a `sha256:` digest:
`ReleaseFeed.selection` (`menubar-app/LLMMonitor/Sources/UpdateFeed.swift`)
offers no update without one, and Quick Install downloads the same asset. No
workflow builds it. The seams below build it on the maintainer's Mac and
publish it with the release, so a run here always ends in a GitHub Release
with the archive attached, whether or not the command finds a release
workflow: `build.yml` only attaches the Linux binary once a release exists.

## version-source

- read: `sed -n 's/.*static let current = "\([0-9.]*\)".*/\1/p' menubar-app/LLMMonitor/Sources/UsageStore.swift`
- bump: `sed -i '' "s/static let current = \"[0-9.]*\"/static let current = \"$1\"/" menubar-app/LLMMonitor/Sources/UsageStore.swift`

## seam: pre-changelog-style

`CHANGELOG.md` writes bracketed headings. The command's fold looks for
`## Unreleased` and finds nothing here, so apply it to the bracketed heading:

- Write the new entry as `## [X.Y.Z] - YYYY-MM-DD`: rename `## [Unreleased]`
  to it and leave an empty `## [Unreleased]` above, as
  [`97b5bf8a`](https://github.com/2AMLogic/llm-monitor/commit/97b5bf8a) did
  for 2.2.0. Phase 5's check for a surviving `## Unreleased` does not match
  the bracketed heading, so the empty one stays.
- Everything already under `[Unreleased]` stays in the entry, under its
  `### Added` / `### Changed` / `### Fixed` heading. Add the bullets drafted
  from the commits since the last tag to the matching heading, with the
  command's deduplication by `(#NNN)`.
- Open the entry with a `### Summary` paragraph on the release's theme. Bold
  the lead phrase of a bullet that names a feature
  (`**Headroom score column.**`) and reference issues as `(#NNN)`.

## seam: pre-apply

`scripts/build-macos-app.sh` rewrites the User-Agent in
`menubar-app/LLMMonitor/Sources/AnthropicAPI.swift` to the `claude-code`
installed on the building Mac. Sync the constant before the release commit,
so the tagged source, the macOS archive and the Linux binary built in CI all
report one version (`0ce9365e` is the model):

```bash
claude --version
grep -o 'claude-code/[0-9.]*' menubar-app/LLMMonitor/Sources/AnthropicAPI.swift
```

If they differ, ask which version to ship (the default is the installed one)
and apply the script's own substitution, then stage `AnthropicAPI.swift` with
the release commit beside `UsageStore.swift` and `CHANGELOG.md`:

```bash
sed -i '' "s|claude-code/[0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*|claude-code/<version>|g" menubar-app/LLMMonitor/Sources/AnthropicAPI.swift
```

## seam: pre-push

Build the macOS archive from the tagged commit while the tag is still local.
The build runs on the maintainer's Mac with the packaging script as it
stands, and nowhere else, so a failed build is found here and not after the
tag is public.

1. Confirm the checkout is the tagged commit with nothing uncommitted:
   ```bash
   test "$(git rev-parse HEAD)" = "$(git rev-parse "v$NEW^{commit}")" && test -z "$(git status --porcelain)"
   ```
2. Build: `./scripts/build-macos-app.sh`. It stops on a failed build or a
   version it cannot read. If it stops because it cannot detect a
   `claude-code` version, the maintainer decides: install it, or set
   `ALLOW_STALE_USER_AGENT=1` to ship the committed constant deliberately.
3. **Stop if the build failed, if `git status --porcelain` is no longer empty,
   or if the packaged version is not the tag's.** A changed
   `AnthropicAPI.swift` means the tag still holds a stale User-Agent: commit
   the synced constant, move the tag with `git tag -f -a "v$NEW" -m "v$NEW"`,
   and run this seam again.
   ```bash
   git status --porcelain
   build/LLMMonitor.app/Contents/MacOS/LLMMonitor --version    # llm-monitor $NEW
   ```
4. Say what Update Now does with the archive. It installs only a bundle that
   is Developer ID signed by the running app's team (`SignatureGate.decide`
   in `menubar-app/LLMMonitor/Sources/UpdateVerification.swift`). The script's
   default build is unsigned: such a release is offered, refused at install,
   and every user updates from the release page instead. Report what the
   bundle carries, and get the maintainer's confirmation before publishing
   one without a team:
   ```bash
   codesign -dv build/LLMMonitor.app 2>&1 | grep -E '^TeamIdentifier=' || echo "TeamIdentifier= not set (unsigned)"
   ```

## seam: pre-github-release (replace)

Publish with the archive attached, in place of the command's default
`gh release create`, which attaches nothing. This repository has no release
workflow, and that is not a reason to skip this step.

1. The notes are the new `CHANGELOG.md` section alone:
   ```bash
   NOTES_FILE="$(mktemp)"
   awk -v v="$NEW" '$0 ~ "^##[[:space:]]+v?\\[?" v "([[:space:]]|\\]|$)" {f=1; next} /^##[[:space:]]/ {f=0} f' CHANGELOG.md > "$NOTES_FILE"
   test -s "$NOTES_FILE" || { echo "no release notes for $NEW in CHANGELOG.md"; exit 1; }
   ```
2. From the repository root, in one call with the archive the `pre-push` seam
   built. `--verify-tag` refuses if the tag is not on the remote:
   ```bash
   gh release create "v$NEW" --verify-tag --title "v$NEW" --notes-file "$NOTES_FILE" build/LLMMonitor.zip
   ```
   If the call fails, run `gh release view "v$NEW"` before retrying. A release
   that exists without the archive takes
   `gh release upload "v$NEW" build/LLMMonitor.zip --clobber`, not a second
   create.
3. View it: `gh release view "v$NEW" --json name,assets,url --jq '.'` lists
   `LLMMonitor.zip`.

## seam: post-summary

Check the published release the way the app reads it, then wait for the Linux
binary:

```bash
scripts/check-release.sh "v$NEW"
```

It fails while `v$NEW` is not stable, is not what `releases/latest` returns,
or lacks a `LLMMonitor.zip` with a `sha256:` digest. It then waits for the
`release: published` run of `build.yml` to attach `llm-monitor-linux-x64`
(about four minutes; `scripts/install-linux.sh` downloads it) and fails if
that run ends without it. The release is public by now, so a failure is
repaired on the release page, not by releasing again: a missing archive is
`gh release upload "v$NEW" build/LLMMonitor.zip`. The script takes any tag,
so the same check can be run on a release that already exists.
