#!/usr/bin/env bash
# Exercise check-release.sh against GitHub-shaped release fixtures.
#
# `gh` is replaced by a stub that answers from fixture JSON and hands every
# --jq filter to the real jq, so the script's filters run exactly as written.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
check="$here/check-release.sh"
command -v jq >/dev/null 2>&1 || { echo "test-check-release: needs jq" >&2; exit 2; }

fixture=$(mktemp -d)
trap 'rm -rf "$fixture"' EXIT
mkdir -p "$fixture/bin" "$fixture/s"
export GH_FIXTURE="$fixture/s"

# Fake gh. The scenario is $GH_FIXTURE/scenario (name=value): `attach` is
# whether the finished run attaches the Linux binary, `in_progress` how many
# `run view` calls still find it running, `list_empty` how many `run list`
# calls precede the run. Call counts live in $GH_FIXTURE/<name>.count.
cat > "$fixture/bin/gh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
dir="$GH_FIXTURE"
knob() { local v; v="$(sed -n "s/^$1=//p" "$dir/scenario" | head -1)"; echo "${v:-${2:-}}"; }
bump() { local n=0; [[ -f "$dir/$1.count" ]] && n="$(cat "$dir/$1.count")"; echo $((n + 1)) > "$dir/$1.count"; }
filter="." args=()
while [[ $# -gt 0 ]]; do
    case "$1" in
        --jq) shift; filter="$1" ;;
        *) args+=("$1") ;;
    esac
    shift
done
case "${args[*]}" in
    "api repos/{owner}/{repo}/releases/latest")
        [[ -f "$dir/latest.json" ]] || { echo "gh: Not Found (HTTP 404)" >&2; exit 1; }
        jq -r "$filter" "$dir/latest.json" ;;
    "api repos/{owner}/{repo}/releases/tags/"*)
        file="$dir/release.json"
        [[ -f "$dir/attached" ]] && file="$dir/release-linux.json"
        [[ -f "$file" ]] || { echo "gh: Not Found (HTTP 404)" >&2; exit 1; }
        jq -r "$filter" "$file" ;;
    "run list "*)
        bump list
        [[ "$(cat "$dir/list.count")" -le "$(knob list_empty)" ]] && { echo "[]" | jq -r "$filter"; exit 0; }
        jq -r "$filter" "$dir/run.json" ;;
    "run view "*)
        bump view
        [[ "$(cat "$dir/view.count")" -le "$(knob in_progress)" ]] && { jq -r "$filter" "$dir/run-progress.json"; exit 0; }
        [[ "$(knob attach)" == 1 ]] && touch "$dir/attached"
        jq -r "$filter" "$dir/run-done.json" ;;
    *) echo "stub gh: unexpected call: $*" >&2; exit 3 ;;
esac
STUB
chmod +x "$fixture/bin/gh"

archive="LLMMonitor.zip"
linux="llm-monitor-linux-x64"
sha="sha256:288b60e6032826601be70f8d0dbcbf0a9651cd8ea80d1660b952047012ac2d7f"
base="https://github.com/2AMLogic/llm-monitor/releases/download/v2.1.0"

# asset <name> <digest> <url>: one release asset.
asset() {
    jq -cn --arg name "$1" --arg digest "$2" --arg url "$3" \
        '{name: $name, digest: $digest, browser_download_url: $url}'
}
# write_release <file> <tag> <prerelease> <draft>: a release whose assets
# arrive on stdin, one JSON object per line.
write_release() {
    jq -s --arg tag "$2" --argjson prerelease "$3" --argjson draft "$4" \
        '{tag_name: $tag, name: $tag, prerelease: $prerelease, draft: $draft, assets: .}' \
        > "$GH_FIXTURE/$1"
}

run_green='{"status":"completed","conclusion":"success","jobs":[
    {"name":"build-macos","conclusion":"success"},
    {"name":"build-linux","conclusion":"success"},
    {"name":"Attach llm-monitor-linux-x64 to GitHub Release","conclusion":"success"}]}'
run_running='{"status":"in_progress","conclusion":null,"jobs":[]}'
run_linux_failed='{"status":"completed","conclusion":"failure","jobs":[
    {"name":"build-macos","conclusion":"success"},
    {"name":"build-linux","conclusion":"failure"},
    {"name":"Attach llm-monitor-linux-x64 to GitHub Release","conclusion":"skipped"}]}'
run_macos_failed='{"status":"completed","conclusion":"failure","jobs":[
    {"name":"build-macos","conclusion":"failure"},
    {"name":"build-linux","conclusion":"success"},
    {"name":"Attach llm-monitor-linux-x64 to GitHub Release","conclusion":"success"}]}'

# scenario <latest tag> <attach 0|1> [<in-progress polls> [<empty run-list polls>]]:
# a fresh stub state. `appear`, `wait` and `tag` time and name the next run.
scenario() {
    rm -rf "$GH_FIXTURE"
    mkdir -p "$GH_FIXTURE"
    printf 'attach=%s\nin_progress=%s\nlist_empty=%s\n' "$2" "${3:-0}" "${4:-0}" > "$GH_FIXTURE/scenario"
    jq -n --arg tag "$1" '{tag_name: $tag}' > "$GH_FIXTURE/latest.json"
    echo '[{"databaseId":1234}]' > "$GH_FIXTURE/run.json"
    printf '%s\n' "$run_running" > "$GH_FIXTURE/run-progress.json"
    printf '%s\n' "$run_green" > "$GH_FIXTURE/run-done.json"
    appear=""; wait=""; tag=""
}
# The v2.1.0 release as published: stable, a digested archive, and the same
# release once the Linux binary is attached.
good_release() {
    { asset "$archive" "$sha" "$base/LLMMonitor.zip"; } \
        | write_release release.json v2.1.0 false false
    { asset "$archive" "$sha" "$base/LLMMonitor.zip"; asset "$linux" "$sha" "$base/llm-monitor-linux-x64"; } \
        | write_release release-linux.json v2.1.0 false false
}

failures=0
# expect <want-exit> <name> [<text the output must contain> [<text it must lack>]:
# runs the check on the current scenario.
expect() {
    local want=$1 name=$2 needle=${3:-} absent=${4:-} out got=0
    out=$(PATH="$fixture/bin:$PATH" CHECK_RELEASE_POLL_SECONDS=0.05 \
        CHECK_RELEASE_APPEAR_SECONDS="${appear:-2}" CHECK_RELEASE_WAIT_SECONDS="${wait:-2}" \
        bash "$check" "${tag:-v2.1.0}" 2>&1) || got=$?
    if [[ "$got" -ne "$want" ]]; then
        echo "FAIL $name: exit $got, expected $want" >&2
    elif [[ -n "$needle" && "$out" != *"$needle"* ]]; then
        echo "FAIL $name: output does not mention '$needle'" >&2
    elif [[ -n "$absent" && "$out" == *"$absent"* ]]; then
        echo "FAIL $name: output mentions '$absent'" >&2
    else
        echo "ok   $name"
        return
    fi
    printf '%s\n' "$out" >&2
    failures=$((failures + 1))
}

# v2.1.0, the release this check was written against.
scenario v2.1.0 1
good_release
expect 0 complete "passes every check" "FAIL"

# The run is still queued, then running; the asset shows up when it ends.
scenario v2.1.0 1 2 1
good_release
expect 0 waits-for-the-run "llm-monitor-linux-x64 is attached"
[[ "$(cat "$GH_FIXTURE/list.count")" -ge 2 && "$(cat "$GH_FIXTURE/view.count")" -ge 3 ]] \
    || { echo "FAIL waits-for-the-run: did not poll (${GH_FIXTURE})" >&2; failures=$((failures + 1)); }

# v1.20.0: its only asset is ClaudeMonitor.zip, and nothing attaches a Linux binary.
scenario v2.1.0 0 0 999
{ asset ClaudeMonitor.zip "$sha" "$base/ClaudeMonitor.zip"; } \
    | write_release release.json v1.20.0 false false
tag=v1.20.0 appear=0
expect 1 only-claude-monitor "no LLMMonitor.zip asset (found: ClaudeMonitor.zip)"

scenario v2.1.0 1
: | write_release release.json v2.1.0 false false
expect 1 no-assets "no LLMMonitor.zip asset (found: none)"

for flag in prerelease draft; do
    scenario v2.1.0 1
    pre=false draft=false
    if [[ "$flag" == prerelease ]]; then pre=true; else draft=true; fi
    { asset "$archive" "$sha" "$base/LLMMonitor.zip"; } | write_release release.json v2.1.0 "$pre" "$draft"
    expect 1 "is-$flag" "release is a prerelease or a draft"
done

# The app's digest rule: sha256 and 64 hex digits, or there is nothing to offer.
for variant in missing-digest md5-digest sha512-digest short-digest; do
    scenario v2.1.0 1
    case "$variant" in
        missing-digest) digest=null ;;
        md5-digest) digest="md5:${sha#sha256:}" ;;
        sha512-digest) digest="sha512:${sha#sha256:}" ;;
        short-digest) digest="sha256:abc" ;;
    esac
    asset "$archive" "$digest" "$base/LLMMonitor.zip" | write_release release.json v2.1.0 false false
    expect 1 "$variant" "carries no sha256 digest"
done
# The app compares the algorithm name without regard to case.
scenario v2.1.0 1
upper="SHA256:${sha#sha256:}"
{ asset "$archive" "$upper" "$base/LLMMonitor.zip"; } | write_release release.json v2.1.0 false false
{ asset "$archive" "$upper" "$base/LLMMonitor.zip"; asset "$linux" "$sha" "$base/llm-monitor-linux-x64"; } \
    | write_release release-linux.json v2.1.0 false false
expect 0 upper-case-algorithm "has a sha256 digest" "FAIL"

scenario v2.1.0 1
asset "$archive" "$sha" "http://github.com/2AMLogic/llm-monitor/releases/download/v2.1.0/LLMMonitor.zip" \
    | write_release release.json v2.1.0 false false
expect 1 http-url "does not download over HTTPS"

# A tag the app cannot parse is never offered, whatever its assets.
scenario nightly 1
good_release
tag=nightly
expect 1 not-a-version "tag is not a version the app parses"

# One leading `v` or `V` is stripped; anything else is not a version.
for name in v2.11.0-rc1 release-2026 V2.1.0 2.1.0; do
    scenario "$name" 1
    good_release
    tag="$name"
    case "$name" in
        V2.1.0 | 2.1.0) want=0; needle="is a version the app parses" ;;
        *) want=1; needle="tag is not a version the app parses" ;;
    esac
    expect "$want" "tag-$name" "$needle"
done

# The app reads `releases/latest` alone: a correct release that is not the
# latest one is offered to nobody.
scenario v2.0.0 1
good_release
appear=0
expect 1 not-latest "releases/latest is v2.0.0, not v2.1.0"

scenario v2.1.0 0
good_release
printf '%s\n' "$run_linux_failed" > "$GH_FIXTURE/run-done.json"
expect 1 attach-run-failed "is not attached: run 1234 ended failure (build-linux"

# A red macOS job does not take an asset away.
scenario v2.1.0 1
good_release
printf '%s\n' "$run_macos_failed" > "$GH_FIXTURE/run-done.json"
expect 0 red-macos-job "a build of this tag is red" "FAIL"

scenario v2.1.0 1 999 0
good_release
wait=1
expect 1 run-never-ends "is still in_progress after 1s"

scenario v2.1.0 1 0 999
good_release
appear=0
expect 1 no-run "no build.yml run for the release event on v2.1.0"

scenario v2.1.0 1
appear=0 wait=0 tag=v9.9.9
expect 1 unknown-tag "cannot read release v9.9.9"

tag=""
out=$(bash "$check" 2>&1) && got=0 || got=$?
if [[ "$got" -eq 2 && "$out" == *"usage: check-release.sh <tag>"* ]]; then
    echo "ok   usage"
else
    echo "FAIL usage: exit $got" >&2; printf '%s\n' "$out" >&2; failures=$((failures + 1))
fi

out=$(PATH="$fixture/empty" "$BASH" "$check" v2.1.0 2>&1) && got=0 || got=$?
if [[ "$got" -eq 2 && "$out" == *"needs gh"* ]]; then
    echo "ok   no-gh"
else
    echo "FAIL no-gh: exit $got" >&2; printf '%s\n' "$out" >&2; failures=$((failures + 1))
fi

if ((failures)); then
    echo "$failures check(s) failed" >&2
    exit 1
fi
echo "all checks passed"
