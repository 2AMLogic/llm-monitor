#!/usr/bin/env bash
# Exercise the macOS packaging script in a disposable tree: the bundle's two
# version fields must be whatever the built executable reports, so a release
# edits one Swift constant and nothing else.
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
    local plist="$app/Contents/Info.plist" key actual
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
    mkdir -p "$fixture/stubs"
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
    chmod +x "$fixture/stubs/swift" "$fixture/stubs/npm"
}

# run_packaging <root> [what the executable does for --version]
run_packaging() {
    PATH="$fixture/stubs:/usr/bin:/bin" ALLOW_STALE_USER_AGENT=1 FAKE_VERSION_COMMAND="${2:-}" \
        bash "$1/scripts/build-macos-app.sh" > "$fixture/output" 2>&1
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

run_stubbed() {
    local bump root="$fixture/project"
    write_stubs

    new_tree "$root" 7.41.3
    run_packaging "$root" || fail "packaging failed"
    check_bundle "$root/build/LLMMonitor.app" 7.41.3
    echo "ok: both bundle version fields come from the built executable"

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
