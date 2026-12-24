#!/usr/bin/env bash
# Exercise the macOS packaging script in a disposable tree: the bundle's two
# version fields must be whatever the built executable reports, so a release
# edits one Swift constant and nothing else; and the opt-in signed mode must
# make the calls notarization and the in-app updater's signature gate require,
# in that order, and fail closed at every step.
#
#   bash scripts/test-build-macos-app.sh          stubbed `swift build`; any host, seconds
#   bash scripts/test-build-macos-app.sh --real   real release build; macOS only, minutes
#
# Neither mode writes to this checkout. Written for the bash 3.2 macOS ships.
set -Eeuo pipefail
trap 'echo "Packaging test failed on line $LINENO: $BASH_COMMAND" >&2' ERR

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
constant_file="menubar-app/LLMMonitor/Sources/UsageStore.swift"
host_os=$(uname -s)

case "${1:-}" in
    "") mode=stubbed ;;
    --real) mode=real ;;
    *) echo "usage: $0 [--real]" >&2; exit 2 ;;
esac

fixture=$(mktemp -d)
trap 'rm -rf "$fixture"' EXIT

fail() {
    echo "FAIL: $*" >&2
    if [[ -s "$fixture/output" ]]; then
        echo "--- packaging output ---" >&2
        cat "$fixture/output" >&2
    fi
    exit 1
}

# The `read:` / `bump:` commands /repo:release runs, taken from the policy file
# itself so the test exercises the documented command and not a copy of it.
policy_command() {
    sed -n "s/^- $1: \`\(.*\)\`\$/\1/p" "$repo/.repo/release-policy.md"
}

# On macOS the plist is read with PlistBuddy and linted with plutil, always:
# the choice is by platform, not by which tools happen to exist, so a pass
# there means both ran. Other hosts have neither and read the XML directly.
plist_value() {
    local plist="$1" key="$2"
    if [[ "$host_os" == Darwin ]]; then
        /usr/libexec/PlistBuddy -c "Print :$key" "$plist"
    else
        sed -n "/<key>$key<\/key>/{n;s/.*<string>\(.*\)<\/string>.*/\1/p;}" "$plist"
    fi
}

# Both version fields and the bundled executable must agree on `expected`.
check_bundle() {
    local app="$1" expected="$2"
    local plist="$app/Contents/Info.plist" key actual signature
    [[ -f "$plist" ]] || fail "no Info.plist at $plist"
    for key in CFBundleVersion CFBundleShortVersionString; do
        actual=$(plist_value "$plist" "$key")
        [[ "$actual" == "$expected" ]] || fail "$key is '$actual', expected '$expected'"
    done
    actual=$("$app/Contents/MacOS/LLMMonitor" --version)
    [[ "$actual" == "llm-monitor $expected" ]] \
        || fail "bundled executable printed '$actual', expected 'llm-monitor $expected'"
    if [[ "$host_os" == Darwin ]]; then
        plutil -lint "$plist" >/dev/null || fail "plutil -lint rejected $plist"
        # Built without an identity, the bundle carries no team identifier
        # for the updater's gate to read.
        signature=$(codesign -dv "$app" 2>&1 || true)
        if printf '%s\n' "$signature" | grep -Eq '^TeamIdentifier=[0-9A-Z]{10}$'; then
            fail "the unsigned build carries a team identifier: $signature"
        fi
    fi
}

# --- stubbed build ----------------------------------------------------------

# A miniature project root: the real packaging script, a Swift constant, and
# the icon it copies. The script locates everything relative to itself.
new_tree() {
    local root="$1" version="$2"
    mkdir -p "$root/scripts" "$root/menubar-app/LLMMonitor/Assets" "$root/$(dirname "$constant_file")"
    cp "$repo/scripts/build-macos-app.sh" "$root/scripts/"
    : > "$root/menubar-app/LLMMonitor/Assets/AppIcon.icns"
    set_constant "$root" "$version"
}

set_constant() {
    printf 'struct AppVersion {\n    static let current = "%s"\n}\n' "$2" > "$1/$constant_file"
}

write_stubs() {
    local name
    mkdir -p "$fixture/stubs" "$fixture/signing-stubs"
    # Stands in for `swift build -c release`: "compiles" the Swift constant
    # into an executable that answers --version the way main.swift does.
    # FAKE_VERSION_COMMAND replaces that answer to model a broken executable.
    cat > "$fixture/stubs/swift" <<'STUB'
#!/bin/sh
[ "$*" = "build -c release" ] || { echo "swift stub: unexpected arguments: $*" >&2; exit 64; }
version=$(sed -n 's/.*static let current = "\([0-9.]*\)".*/\1/p' Sources/UsageStore.swift)
answer=${FAKE_VERSION_COMMAND:-"echo llm-monitor $version"}
mkdir -p .build/release
cat > .build/release/LLMMonitor <<EOF
#!/bin/sh
[ "\$1" = "--version" ] || exit 64
$answer
EOF
chmod +x .build/release/LLMMonitor
STUB
    # No claude-code is detectable, so the User-Agent patch (BSD `sed -i ''`)
    # is skipped and the same path runs on Linux and macOS.
    printf '#!/bin/sh\nexit 0\n' > "$fixture/stubs/npm"
    # Stands in for codesign, spctl, ditto and xcrun (notarytool, stapler).
    # Each call is appended to $SIGNING_TOOLS_LOG as "<tool> <arguments>"; a
    # call whose line matches the extended regex in $SIGNING_TOOLS_FAIL exits
    # non-zero. `codesign -d` reports $SIGNING_TOOLS_TEAM. ditto archives and
    # extracts for real, with zip and unzip, so the packaging script has an
    # archive to check.
    cat > "$fixture/signing-tool" <<'STUB'
#!/bin/sh
tool=${0##*/}
if [ "$tool" = xcrun ]; then tool=$1; shift; fi
line="$tool $*"
echo "$line" >> "$SIGNING_TOOLS_LOG"
failing=
if printf '%s\n' "$line" | grep -Eq "${SIGNING_TOOLS_FAIL:-^$}"; then failing=1; fi
last=
for arg in "$@"; do last=$arg; done
case "$tool" in
    codesign)
        [ "$1" != -d ] || echo "TeamIdentifier=${SIGNING_TOOLS_TEAM:-STUBTEAM123}" >&2 ;;
    spctl)
        if [ -n "$failing" ]; then
            echo "$last: rejected source=Unnotarized Developer ID" >&2
        else
            echo "$last: accepted source=Notarized Developer ID" >&2
        fi ;;
esac
if [ -n "$failing" ]; then
    echo "$tool stub: failing as asked" >&2
    exit 1
fi
if [ "$tool" = ditto ]; then
    # ditto -c -k [--sequesterRsrc] --keepParent <bundle> <zip>
    # ditto -x -k <zip> <directory>
    create=
    while [ $# -gt 2 ]; do
        [ "$1" != -c ] || create=1
        shift
    done
    if [ -n "$create" ]; then
        rm -f "$2"
        (cd "$(dirname "$1")" && zip -q "$2" "$(basename "$1")") || exit 1
    else
        mkdir -p "$2"
        (cd "$2" && unzip -q "$1") || exit 1
    fi
fi
exit 0
STUB
    for name in codesign spctl xcrun ditto; do
        cp "$fixture/signing-tool" "$fixture/signing-stubs/$name"
    done
    chmod +x "$fixture/stubs/swift" "$fixture/stubs/npm" "$fixture/signing-stubs/"*
}

# Globals a case sets before run_packaging: identity, notary_profile,
# signing_tools_fail (an extended regex; a stub call whose recorded line
# matches it exits non-zero), signing_tools_team, and signing_tools_dir (the
# directory holding the stub codesign, spctl, xcrun and ditto; empty for the
# host's own tools).
identity='' notary_profile='' signing_tools_fail='' signing_tools_team='' signing_tools_dir=''

# Add NAME=value to run_env when the case set a value, so a case that sets
# none leaves the variable out of the environment, as on a host that never
# heard of signing.
add_env() {
    if [[ -n "$2" ]]; then run_env+=("$1=$2"); fi
}

# run_packaging <root> [what the executable does for --version]
run_packaging() {
    local run_env=(
        "PATH=$fixture/stubs:${signing_tools_dir:+$signing_tools_dir:}/usr/bin:/bin:/usr/sbin"
        ALLOW_STALE_USER_AGENT=1
        "FAKE_VERSION_COMMAND=${2:-}"
        "SIGNING_TOOLS_LOG=$fixture/signing.log"
    )
    add_env LLM_MONITOR_SIGNING_IDENTITY "$identity"
    add_env LLM_MONITOR_NOTARY_PROFILE "$notary_profile"
    add_env SIGNING_TOOLS_FAIL "$signing_tools_fail"
    add_env SIGNING_TOOLS_TEAM "$signing_tools_team"
    : > "$fixture/signing.log"
    env "${run_env[@]}" bash "$1/scripts/build-macos-app.sh" > "$fixture/output" 2>&1
}

expect_packaging_failure() {
    local label="$1" root="$fixture/broken-$2"
    new_tree "$root" 7.41.3
    if run_packaging "$root" "$3"; then
        fail "packaging succeeded although the executable $label"
    fi
    grep -Fq 'could not read the app version' "$fixture/output" \
        || fail "packaging failed for another reason when the executable $label"
    if [[ -e "$root/build/LLMMonitor.app" || -e "$root/build/LLMMonitor.zip" ]]; then
        fail "a bundle was produced although the executable $label"
    fi
    echo "ok: packaging fails when the executable $label"
}

# The stub calls recorded by the last run, with the project tree and the
# script's scratch directory replaced by <root> and <work>. `mktemp -d` puts
# that directory under TMPDIR on Linux and under the user's temporary
# directory on macOS; in both it is a path ending in a `tmp.<name>` component.
recorded_calls() {
    sed -E -e "s|$root|<root>|g" \
        -e 's|(/[A-Za-z0-9._-]+)+/tmp\.[A-Za-z0-9]+|<work>|g' "$fixture/signing.log"
}

# expect_calls <label> <expected calls, one per argument>: exactly these, in
# this order, and nothing else.
expect_calls() {
    local label="$1" expected actual
    shift
    expected=$(printf '%s\n' "$@")
    actual=$(recorded_calls)
    if [[ "$actual" != "$expected" ]]; then
        fail "$label: the signing-tool calls were
--- expected ---
$expected
--- recorded ---
$actual"
    fi
}

# --- signing ----------------------------------------------------------------

# The opt-in signed mode against stubs, on any host: the calls, their order
# and the flags notarization needs; and fail-closed at every step, meaning a
# non-zero exit, no call past the failing one, and no LLMMonitor.zip left -
# not even one left by an earlier build.
run_signing_cases() {
    local root="$fixture/signed" entry pattern count
    new_tree "$root" 7.41.3
    identity="Developer ID Application: Stub (STUBTEAM123)"
    notary_profile=stub-profile

    # Every call the signed and notarized mode makes, in order: sign, check
    # the signature, archive for submission, notarize, staple, archive for
    # distribution, then the updater's gate on the extracted archive.
    notarized_calls=(
        "codesign --sign $identity --timestamp --options runtime --force <root>/build/LLMMonitor.app"
        "codesign --verify --deep --strict <root>/build/LLMMonitor.app"
        "codesign -d --verbose=2 <root>/build/LLMMonitor.app"
        "ditto -c -k --sequesterRsrc --keepParent <root>/build/LLMMonitor.app <work>/LLMMonitor-notarization.zip"
        "notarytool submit <work>/LLMMonitor-notarization.zip --keychain-profile stub-profile --wait"
        "stapler staple <root>/build/LLMMonitor.app"
        "ditto -c -k --sequesterRsrc --keepParent <root>/build/LLMMonitor.app <root>/build/LLMMonitor.zip"
        "ditto -x -k <root>/build/LLMMonitor.zip <work>/extract"
        "codesign --verify --deep --strict <work>/extract/LLMMonitor.app"
        "spctl --assess --type execute -vv <work>/extract/LLMMonitor.app"
        "stapler validate <work>/extract/LLMMonitor.app"
    )
    run_packaging "$root" || fail "signed and notarized packaging failed"
    [[ -s "$root/build/LLMMonitor.zip" ]] || fail "signed and notarized packaging wrote no archive"
    expect_calls "signed and notarized packaging" "${notarized_calls[@]}"
    grep -Fq "Gatekeeper accepts the bundle inside the archive." "$fixture/output" \
        || fail "signed and notarized packaging did not report Gatekeeper's acceptance"
    echo "ok: signed and notarized packaging signs, notarizes, staples, archives, then checks the archive"

    # Signed without a profile: nothing is submitted, and the Gatekeeper
    # refusal certain without notarization is reported, not fatal.
    signing_tools_fail="^spctl"
    notary_profile=''
    run_packaging "$root" || fail "signed packaging failed although only Gatekeeper refused"
    signing_tools_fail=''
    [[ -s "$root/build/LLMMonitor.zip" ]] || fail "signed packaging removed its archive on a Gatekeeper refusal"
    expect_calls "signed packaging" "${notarized_calls[@]:0:3}" "${notarized_calls[@]:6:4}"
    grep -Fq "Gatekeeper refuses the bundle inside the archive" "$fixture/output" \
        || fail "signed packaging did not report Gatekeeper's refusal"
    echo "ok: signed packaging without a profile reports Gatekeeper's refusal and keeps the archive"
    notary_profile=stub-profile

    # Each fatal step: <regex naming the call that fails>|<calls made before it>.
    for entry in "^codesign --sign|1" \
                 "^codesign --verify .*build/|2" \
                 "^codesign -d|3" \
                 "^ditto -c .*notarization|4" \
                 "^notarytool|5" \
                 "^stapler staple|6" \
                 "^ditto -c .*build/LLMMonitor.zip|7" \
                 "^ditto -x|8" \
                 "^codesign --verify .*extract/|9" \
                 "^spctl|10" \
                 "^stapler validate|11"; do
        pattern=${entry%%|*}
        count=${entry##*|}
        : > "$root/build/LLMMonitor.zip"
        signing_tools_fail=$pattern
        if run_packaging "$root"; then
            fail "packaging succeeded although '$pattern' failed"
        fi
        signing_tools_fail=''
        [[ ! -e "$root/build/LLMMonitor.zip" ]] \
            || fail "an archive was left behind when '$pattern' failed"
        expect_calls "a failing '$pattern'" "${notarized_calls[@]:0:$count}"
    done
    echo "ok: signed and notarized packaging stops at a failing step and leaves no archive"

    signing_tools_team="not set"
    : > "$root/build/LLMMonitor.zip"
    if run_packaging "$root"; then
        fail "packaging succeeded although the identity gave no team identifier"
    fi
    signing_tools_team=''
    [[ ! -e "$root/build/LLMMonitor.zip" ]] || fail "an archive was left behind by an identity with no team"
    expect_calls "an identity with no team identifier" "${notarized_calls[@]:0:3}"
    echo "ok: an identity that gives no team identifier fails the packaging"

    identity=''
    rm -rf "$root/menubar-app/LLMMonitor/.build"
    if run_packaging "$root"; then
        fail "packaging succeeded with a notary profile but no identity"
    fi
    [[ ! -e "$root/menubar-app/LLMMonitor/.build" ]] || fail "a profile without an identity still built"
    grep -Fq "LLM_MONITOR_NOTARY_PROFILE is set without LLM_MONITOR_SIGNING_IDENTITY" "$fixture/output" \
        || fail "a profile without an identity failed for another reason"
    echo "ok: a notary profile without an identity fails before the build"
    identity="Developer ID Application: Stub (STUBTEAM123)"

    if [[ "$host_os" == Darwin ]]; then
        # The host's own tools: codesign accepts the flags and refuses only
        # the identity, which no keychain holds.
        signing_tools_dir=''
        identity="Developer ID Application: No Such Identity (ZZZZZZZZZZ)"
        : > "$root/build/LLMMonitor.zip"
        if run_packaging "$root"; then
            fail "packaging succeeded with an identity that is not in the keychain"
        fi
        [[ ! -e "$root/build/LLMMonitor.zip" ]] \
            || fail "an archive was left behind by an identity that is not in the keychain"
        grep -Fq "codesign --sign failed" "$fixture/output" \
            || fail "an unknown identity failed the packaging for another reason"
        echo "ok: with the real tools, an identity that is not in the keychain fails the packaging and leaves no archive"
    fi
}

run_stubbed() {
    local bump root="$fixture/project"
    write_stubs
    signing_tools_dir="$fixture/signing-stubs"

    new_tree "$root" 7.41.3
    run_packaging "$root" || fail "packaging failed"
    check_bundle "$root/build/LLMMonitor.app" 7.41.3
    echo "ok: both bundle version fields come from the built executable"
    [[ ! -s "$fixture/signing.log" ]] || fail "with no identity set the packaging still called a signing tool"
    echo "ok: with no identity set no signing tool runs"

    set_constant "$root" 7.41.4
    run_packaging "$root" || fail "packaging failed after the constant changed"
    check_bundle "$root/build/LLMMonitor.app" 7.41.4
    echo "ok: editing only the Swift constant moves both fields"

    expect_packaging_failure "prints nothing" empty ':'
    expect_packaging_failure "prints no version" bare 'echo llm-monitor'
    expect_packaging_failure "prints a two-component version" short 'echo llm-monitor 7.41'
    expect_packaging_failure "prints a non-numeric version" alpha 'echo llm-monitor 7.41.x'
    expect_packaging_failure "omits the llm-monitor prefix" prefix 'echo 7.41.3'
    expect_packaging_failure "prints an extra line" lines 'echo note; echo llm-monitor 7.41.3'
    expect_packaging_failure "exits non-zero" status 'echo llm-monitor 7.41.3; exit 3'

    run_signing_cases

    : > "$fixture/output"   # the remaining check runs no packaging
    bump=$(policy_command bump)
    [[ -n "$bump" ]] || fail "no bump: command in .repo/release-policy.md"
    if [[ "$bump" == *build-macos-app* ]]; then
        fail "the release bump command still rewrites scripts/build-macos-app.sh"
    fi
    echo "ok: the release bump command leaves the packaging script alone"
}

# --- real release build -----------------------------------------------------

run_real() {
    local work="$fixture/checkout" before="$fixture/before"
    local read_command bump_command current next changed
    [[ "$host_os" == Darwin ]] || { echo "--real needs macOS (BSD sed, a macOS release build)" >&2; exit 2; }

    mkdir -p "$work"
    tar -cf - -C "$repo" --exclude .build .repo scripts menubar-app | tar -xf - -C "$work"
    cp -R "$work" "$before"
    cd "$work"

    read_command=$(policy_command read)
    bump_command=$(policy_command bump)
    [[ -n "$read_command" && -n "$bump_command" ]] || fail "no read:/bump: command in .repo/release-policy.md"

    # Bump the patch version exactly as /repo:release does, then confirm the
    # bump touched the Swift constant and nothing else.
    current=$(sh -c "$read_command")
    [[ "$current" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "read: command printed '$current'"
    next="${current%.*}.$(( ${current##*.} + 1 ))"
    sh -c "$bump_command" _ "$next"
    [[ "$(sh -c "$read_command")" == "$next" ]] || fail "bump to $next did not take"
    changed=$(find . -type f | sort | while IFS= read -r file; do
        cmp -s "$file" "$before/$file" || echo "${file#./}"
    done)
    [[ "$changed" == "$constant_file" ]] || fail "the bump changed: ${changed:-nothing}"
    echo "ok: the release bump command ($current -> $next) edits only $constant_file"

    ALLOW_STALE_USER_AGENT=1 bash scripts/build-macos-app.sh > "$fixture/output" 2>&1 || fail "packaging failed"
    check_bundle "$work/build/LLMMonitor.app" "$next"
    echo "ok: the packaged bundle and its executable both report $next"
}

if [[ "$mode" == real ]]; then
    run_real
else
    run_stubbed
fi
echo "Packaging test passed ($mode build)."
