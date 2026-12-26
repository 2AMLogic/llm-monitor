#!/usr/bin/env bash
# Check a published GitHub Release the way the app's update feed reads it.
#
# ReleaseFeed.selection (menubar-app/LLMMonitor/Sources/UpdateFeed.swift)
# offers an update only when `releases/latest` answers with a stable release
# whose LLMMonitor.zip asset carries a `sha256:` digest. A release published
# without that archive installs no update on any Mac and reports no error
# anywhere, and Quick Install sends new users to the same asset. The feed
# rules below are that function read by hand: keep them in step with it. The
# one rule not repeated is "strictly newer", which depends on the version a
# Mac runs (#457 picked the number so that it holds for every build that has
# Update Now).
#
# The check then waits for the `release: published` run of build.yml, which
# attaches llm-monitor-linux-x64 for scripts/install-linux.sh.
#
# Usage: check-release.sh <tag>          from the repository checkout
# Exit:  0 every check passed, 1 a check failed, 2 the check could not run.
#
# CHECK_RELEASE_POLL_SECONDS (15) paces the waiting, CHECK_RELEASE_APPEAR_SECONDS
# (120) is how long GitHub gets to reflect a release just published, and
# CHECK_RELEASE_WAIT_SECONDS (1200) bounds the wait for the run to finish.
set -euo pipefail

archive="LLMMonitor.zip"
linux_asset="llm-monitor-linux-x64"
workflow="build.yml"
poll="${CHECK_RELEASE_POLL_SECONDS:-15}"
appear="${CHECK_RELEASE_APPEAR_SECONDS:-120}"
run_wait="${CHECK_RELEASE_WAIT_SECONDS:-1200}"

usage="usage: check-release.sh <tag>    e.g. check-release.sh v2.3.0"
if [[ $# -eq 1 && ( "$1" == -h || "$1" == --help ) ]]; then
    echo "$usage"
    exit 0
fi
if [[ $# -ne 1 || -z "$1" ]]; then
    echo "$usage" >&2
    exit 2
fi
tag="$1"
if ! command -v gh >/dev/null 2>&1; then
    echo "check-release: needs gh (https://cli.github.com), logged in to the repository" >&2
    exit 2
fi

failures=0
fail() { echo "FAIL $tag: $*" >&2; failures=$((failures + 1)); }

# One line from the release the app reads: stable, archive count, archive
# digest, archive URL, every asset name, Linux asset count. The fields are
# joined with the unit separator, because `read` collapses a run of tabs and
# an empty digest would otherwise shift every field after it.
matching() { printf '[.assets // [] | .[] | select(.name == "%s") | .%s]' "$1" "$2"; }
sep=$'\x1f'
filter="[(((.prerelease // false) or (.draft // false)) | not),
        ($(matching "$archive" name) | length),
        ($(matching "$archive" digest) | first // \"\"),
        ($(matching "$archive" browser_download_url) | first // \"\"),
        ([.assets // [] | .[].name] | join(\", \")),
        ($(matching "$linux_asset" name) | length)]
       | map(tostring) | join(\"\\u001f\")"
read_release() {
    local line
    if ! line="$(gh api "repos/{owner}/{repo}/releases/tags/$tag" --jq "$filter")"; then
        echo "check-release: cannot read release $tag: is it published, and is gh logged in?" >&2
        exit 1
    fi
    IFS="$sep" read -r stable archives digest url names linux_count <<< "$line"
}
read_release

# Rule 1: a version-shaped tag. `v2.10.0` is one; `release-2026` and
# `v2.11.0-rc1` are not, and the app offers nothing for them.
version="$tag"
if [[ "$tag" == [vV]* ]]; then version="${tag:1}"; fi
number='^[0-9]+(\.[0-9]+)*$'
if [[ "$version" =~ $number ]]; then
    echo "ok   $tag is a version the app parses"
else
    fail "tag is not a version the app parses: Update Now ignores it"
fi

# Rule 2: stable. A prerelease or a draft is never offered.
if [[ "$stable" == true ]]; then
    echo "ok   $tag is stable"
else
    fail "release is a prerelease or a draft: Update Now ignores it"
fi

# Rule 3: one asset named exactly LLMMonitor.zip, with a sha256 digest, over
# HTTPS. The updater refuses bytes it cannot check.
if [[ "$archives" == 0 ]]; then
    fail "no $archive asset (found: ${names:-none}): Update Now offers nothing, and Quick Install has nothing to download"
else
    hex='^[0-9a-fA-F]{64}$'
    algorithm="$(printf '%s' "${digest%%:*}" | tr '[:upper:]' '[:lower:]')"
    if [[ "$algorithm" == sha256 && "${digest#*:}" =~ $hex ]]; then
        echo "ok   $archive has a sha256 digest"
    else
        fail "$archive carries no sha256 digest (GitHub reports '${digest:-none}')"
    fi
    scheme="$(printf '%s' "${url%%:*}" | tr '[:upper:]' '[:lower:]')"
    if [[ "$scheme" == https ]]; then
        echo "ok   $archive downloads over HTTPS"
    else
        fail "$archive does not download over HTTPS ($url)"
    fi
fi

# wait_up <seconds> <command...>: poll until the command succeeds.
wait_up() {
    local deadline=$((SECONDS + $1)); shift
    until "$@"; do
        ((SECONDS < deadline)) || return 1
        sleep "$poll"
    done
}

# Rule 4: `releases/latest` is the only release the app reads, so the tag
# has to be the one it returns.
latest_is_tag() {
    [[ "$(gh api "repos/{owner}/{repo}/releases/latest" --jq .tag_name 2>/dev/null)" == "$tag" ]]
}
if wait_up "$appear" latest_is_tag; then
    echo "ok   releases/latest is $tag"
else
    latest="$(gh api "repos/{owner}/{repo}/releases/latest" --jq .tag_name 2>/dev/null)" || latest="unreadable"
    fail "releases/latest is $latest, not $tag: the app reads only the latest release, so it offers $tag to nobody"
fi

# The Linux binary is attached by the `release: published` run of build.yml.
run=""
find_run() {
    run="$(gh run list --workflow "$workflow" --event release --branch "$tag" --limit 1 --json databaseId --jq '.[0].databaseId // empty')" || return 1
    [[ -n "$run" ]]
}
status="" conclusion=""
failed_jobs() {
    failed="$(gh run view "$run" --json jobs --jq '[.jobs[] | select(.conclusion != "success") | .name] | join(", ")' 2>/dev/null)" || failed=""
}
run_done() {
    local line
    line="$(gh run view "$run" --json status,conclusion --jq '[.status, (.conclusion // "")] | join("\u001f")')" || return 1
    IFS="$sep" read -r status conclusion <<< "$line"
    [[ "$status" == completed ]]
}
if wait_up "$appear" find_run; then
    if wait_up "$run_wait" run_done; then
        read_release
        if [[ "$linux_count" == 0 ]]; then
            failed_jobs
            fail "$linux_asset is not attached: run $run ended $conclusion (${failed:-no failing job})"
        else
            echo "ok   $linux_asset is attached (run $run ended $conclusion)"
            if [[ "$conclusion" != success ]]; then
                failed_jobs
                echo "note   run $run ended $conclusion (${failed:-no failing job}): the release carries every asset, but a build of this tag is red"
            fi
        fi
    else
        fail "run $run is still $status after ${run_wait}s: $linux_asset is not attached yet"
    fi
else
    fail "no $workflow run for the release event on $tag after ${appear}s: nothing will attach $linux_asset"
fi

if ((failures)); then
    echo "check-release: $tag: $failures check(s) failed" >&2
    exit 1
fi
echo "ok   $tag passes every check the update feed applies"
