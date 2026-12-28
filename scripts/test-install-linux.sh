#!/usr/bin/env bash
# Exercise fresh installs and upgrades without touching the user's home or systemd session.
set -euo pipefail
trap 'echo "Installer test failed on line $LINENO: $BASH_COMMAND" >&2' ERR
installer="$(dirname "$0")/install-linux.sh"
fixture=$(mktemp -d)
test_home="$fixture/home"
release_home="$fixture/release-home"
cleanup() {
    for home in "$test_home" "$release_home"; do
        if [[ -f "$home/service.pid" ]]; then
            pid=$(cat "$home/service.pid" 2>/dev/null || true)
            if [[ -n "${pid:-}" ]]; then
                kill "$pid" 2>/dev/null || true
                wait "$pid" 2>/dev/null || true
            fi
        fi
    done
    rm -rf "$fixture"
}
trap cleanup EXIT

bin="$test_home/.local/bin"
data="$test_home/.llm-monitor"
legacy="$test_home/.claude-monitor"
mkdir -p "$test_home" "$fixture/stubs"

cat > "$fixture/stubs/systemctl" <<'STUB'
#!/bin/sh
echo "$*" >> "$HOME/systemctl.log"
start_daemon() {
    "$HOME/.local/bin/llm-monitor" </dev/null >/dev/null 2>&1 &
    echo "$!" > "$HOME/service.pid"
}
is_running() {
    # A zombie retains its PID, but /proc no longer exposes its executable.
    [ -e "/proc/$1/exe" ]
}
stop_daemon() {
    pid=$(live_pid)
    if [ "$pid" != 0 ]; then
        kill "$pid" 2>/dev/null || true
        attempts=0
        while is_running "$pid"; do
            if [ "$attempts" -ge 100 ]; then
                echo "systemctl stub timed out stopping fixture PID $pid after SIGTERM" >&2
                return 1
            fi
            sleep 0.02
            attempts=$((attempts + 1))
        done
    fi
    rm -f "$HOME/service.pid"
}
live_pid() {
    if [ -f "$HOME/service.pid" ]; then
        pid=$(cat "$HOME/service.pid" 2>/dev/null || true)
        if [ -n "$pid" ] && is_running "$pid"; then
            echo "$pid"
            return
        fi
    fi
    echo 0
}
case "$*" in
    "--user show-environment")
        [ ! -f "$HOME/deny-systemd" ]
        ;;
    "--user show -p MainPID --value llm-monitor.service")
        live_pid
        ;;
    "--user enable --now llm-monitor.service")
        if [ "$(live_pid)" = "0" ]; then
            start_daemon
        fi
        ;;
    "--user restart llm-monitor.service")
        stop_daemon || exit 1
        start_daemon
        ;;
    "--user status llm-monitor.service --no-pager")
        echo "Active: active (running) ( MainPID=$(live_pid) )"
        ;;
esac
STUB

cat > "$fixture/stubs/loginctl" <<'STUB'
#!/bin/sh
echo yes
STUB

cat > "$fixture/stubs/sudo" <<'STUB'
#!/bin/sh
echo "$*" >> "$HOME/sudo.log"
echo "Unexpected sudo call: $*" >&2
exit 77
STUB
chmod +x "$fixture/stubs/"*

cat > "$fixture/candidate.c" <<'CSRC'
#include <stdio.h>
#include <string.h>
#include <unistd.h>

__attribute__((used)) static const char build_tag[] = BUILD_TAG;

int main(int argc, char **argv) {
    if (argc == 1) {
        for (;;) pause();
    }
    if (argc == 2 && strcmp(argv[1], "--version") == 0) {
        puts("llm-monitor 2.2.0");
        return 0;
    }
    if (argc == 2 && strcmp(argv[1], "selftest") == 0) {
        return 0;
    }
    return 1;
}
CSRC

build_candidate() {
    local tag="$1"
    if command -v cc >/dev/null 2>&1; then
        cc -O0 -DBUILD_TAG="\"$tag\"" "$fixture/candidate.c" -o "$fixture/candidate"
    else
        cat > "$fixture/candidate" <<STUB
#!/bin/sh
# build: $tag
if [ "\$#" -eq 0 ]; then
    # Keep the running script's inode visible in /proc even after a replacement.
    exec sleep 300 < "\$0"
fi
case "\$1" in
    --version) echo 'llm-monitor 2.2.0' ;;
    selftest) exit 0 ;;
    *) exit 1 ;;
esac
STUB
        chmod +x "$fixture/candidate"
    fi
}

running_exe_id() {
    local pid
    pid=$(cat "$test_home/service.pid")
    if [[ "$(LC_ALL=C head -c 2 "$bin/llm-monitor")" == '#!' ]]; then
        local fd target
        for fd in "/proc/$pid/fd"/*; do
            [[ -L "$fd" ]] || continue
            target=$(readlink -- "$fd" 2>/dev/null || true)
            if [[ "$target" == "$bin/llm-monitor" || "$target" == "$bin/llm-monitor (deleted)" ]]; then
                stat -Lc '%d:%i' "$fd"
                return
            fi
        done
    fi
    stat -Lc '%d:%i' "/proc/$pid/exe"
}

# PATH the installer runs with; the --from-release checks below replace it
# with one that really lacks gh, jq and curl.
installer_path="$fixture/stubs:$PATH"

run_install() {
    HOME="$test_home" PATH="$installer_path" bash "$installer" --binary "$fixture/candidate" > "$fixture/output" 2>&1 || {
        cat "$fixture/output" >&2
        return 1
    }
}

run_install_expect_fail() {
    if HOME="$test_home" PATH="$installer_path" bash "$installer" --binary "$fixture/candidate" "$@" > "$fixture/output" 2>&1; then
        echo "Expected installer to fail, but it succeeded:" >&2
        cat "$fixture/output" >&2
        exit 1
    fi
}

# A fresh home needs no sudo to install or rerun the identical binary.
build_candidate "older-build"
run_install
test -x "$bin/llm-monitor"
test -O "$bin/llm-monitor"
run_install
grep -Fq 'skipping reinstall' "$fixture/output"
grep -Fq 'Nothing changed this run' "$fixture/output"
test ! -e "$test_home/sudo.log"

# A prefix the user cannot create still goes through sudo (root bypasses the
# permission check, so the decision cannot be exercised as root).
if [[ "$(id -u)" != 0 ]]; then
    mkdir "$fixture/protected"
    chmod 555 "$fixture/protected"
    run_install_expect_fail --prefix "$fixture/protected/opt"
    grep -Fxq "mkdir -p $fixture/protected/opt/bin" "$test_home/sudo.log"
    test ! -e "$fixture/protected/opt"
    chmod 755 "$fixture/protected"
fi

# An older executable can have the same version and still require replacement.
build_candidate "build-1"
ln -s llm-monitor "$bin/claude-monitor"
ln -s .llm-monitor "$legacy"
echo marker > "$data/marker"
run_install
cmp "$fixture/candidate" "$bin/llm-monitor"
test ! -L "$bin/claude-monitor"
test ! -L "$legacy"
test "$(cat "$data/marker")" = marker
test "$(running_exe_id)" = "$(stat -Lc '%d:%i' "$bin/llm-monitor")"

# A different build restarts an already-configured unit. An identical one skips both steps.
build_candidate "build-2"
: > "$test_home/systemctl.log"
run_install
cmp "$fixture/candidate" "$bin/llm-monitor"
grep -Fxq -- '--user restart llm-monitor.service' "$test_home/systemctl.log"
test "$(running_exe_id)" = "$(stat -Lc '%d:%i' "$bin/llm-monitor")"
: > "$test_home/systemctl.log"
before_inode=$(stat -Lc '%d:%i' "$bin/llm-monitor")
before_pid=$(cat "$test_home/service.pid")
run_install
test "$(stat -Lc '%d:%i' "$bin/llm-monitor")" = "$before_inode"
test "$(cat "$test_home/service.pid")" = "$before_pid"
grep -Fq 'skipping reinstall' "$fixture/output"
grep -Fq 'Nothing changed this run' "$fixture/output"
if grep -Fq -- '--user restart' "$test_home/systemctl.log"; then
    echo 'Identical binary triggered a restart' >&2
    exit 1
fi

# An upgrade interrupted when the user systemd session is unreachable finishes
# restarting the active service on retry, then returns to a no-op when healthy.
build_candidate "build-3-interrupted"
old_pid=$(cat "$test_home/service.pid")
old_inode=$(stat -Lc '%d:%i' "$bin/llm-monitor")
touch "$test_home/deny-systemd"
run_install_expect_fail
cmp "$fixture/candidate" "$bin/llm-monitor"
new_inode=$(stat -Lc '%d:%i' "$bin/llm-monitor")
test "$new_inode" != "$old_inode"
test "$(cat "$test_home/service.pid")" = "$old_pid"
test "$(running_exe_id)" = "$old_inode"

rm -f "$test_home/deny-systemd"
: > "$test_home/systemctl.log"
run_install
grep -Fq 'skipping reinstall' "$fixture/output"
grep -Fxq -- '--user restart llm-monitor.service' "$test_home/systemctl.log"
restarted_pid=$(cat "$test_home/service.pid")
test "$restarted_pid" != "$old_pid"
test "$(running_exe_id)" = "$new_inode"

: > "$test_home/systemctl.log"
run_install
test "$(cat "$test_home/service.pid")" = "$restarted_pid"
grep -Fq 'Nothing changed this run' "$fixture/output"
if grep -Fq -- '--user restart' "$test_home/systemctl.log"; then
    echo 'Healthy post-retry service triggered a restart' >&2
    exit 1
fi

# Even without a pending-restart marker (e.g. an earlier installer or manual
# copy replaced the binary while the service kept running), a rerun detects the
# stale running executable and restarts the unit once.
build_candidate "build-4-external-swap"
cp "$fixture/candidate" "$bin/llm-monitor.swap"
mv -fT "$bin/llm-monitor.swap" "$bin/llm-monitor"
test ! -e "$test_home/.config/systemd/user/.llm-monitor.service.restart-pending"
test "$(running_exe_id)" = "$new_inode"
swap_inode=$(stat -Lc '%d:%i' "$bin/llm-monitor")
test "$swap_inode" != "$new_inode"
: > "$test_home/systemctl.log"
run_install
grep -Fq 'skipping reinstall' "$fixture/output"
grep -Fxq -- '--user restart llm-monitor.service' "$test_home/systemctl.log"
test "$(running_exe_id)" = "$swap_inode"

: > "$test_home/systemctl.log"
run_install
if grep -Fq -- '--user restart' "$test_home/systemctl.log"; then
    echo 'Healthy post-swap service triggered a restart' >&2
    exit 1
fi

# An interrupted unit-file update also finishes restarting on retry.
printf '\n# local comment\n' >> "$test_home/.config/systemd/user/llm-monitor.service"
touch "$test_home/deny-systemd"
run_install_expect_fail
rm -f "$test_home/deny-systemd"
: > "$test_home/systemctl.log"
run_install
grep -Fxq -- '--user restart llm-monitor.service' "$test_home/systemctl.log"
: > "$test_home/systemctl.log"
run_install
if grep -Fq -- '--user restart' "$test_home/systemctl.log"; then
    echo 'Healthy post-unit-retry service triggered a restart' >&2
    exit 1
fi

# Preserve a working canonical path that reaches external storage via the old name.
mv "$data" "$test_home/storage"
ln -s storage "$legacy"
ln -s .claude-monitor "$data"
run_install
grep -Fq "Data directory conflict at $legacy" "$fixture/output"
test "$(readlink "$legacy")" = storage
test "$(cat "$data/marker")" = marker

# --- --from-release, offline --------------------------------------------------
#
# Stub gh and curl answer from files under $HOME, and the installer runs with
# a PATH holding only the external programs it uses: prepending a stub
# directory would leave the host's own gh and jq visible, and "no gh" / "no
# jq" have to mean absent. LLM_MONITOR_INSTALL_MACHINE lets this run anywhere.
command -v jq >/dev/null 2>&1 || { echo "test-install-linux.sh needs jq to exercise --from-release" >&2; exit 1; }

stubs="$fixture/stubs"
release_gh_stub="$fixture/release-gh-stub"
release_curl_stub="$fixture/release-curl-stub"
release_tools="$fixture/release-tools"
release_jq="$fixture/release-jq"
release_asset="$release_home/asset"
release_bin="$release_home/.local/bin/llm-monitor"
release_output="$fixture/release-output"
asset_name=llm-monitor-linux-x64
repo=$(sed -n 's/^REPO="\(.*\)"$/\1/p' "$installer")
mkdir -p "$release_home" "$release_gh_stub" "$release_curl_stub" "$release_tools" "$release_jq"

cat > "$release_gh_stub/gh" <<'STUB'
#!/bin/sh
# Offline stand-in for the GitHub CLI; every call is logged to $HOME/gh.log.
# $HOME/gh-down makes 'gh api' fail, as it does when nobody is logged in.
case "$1 ${2:-}" in
    "api repos/"*)
        echo "$*" >> "$HOME/gh.log"
        if [ -f "$HOME/gh-down" ]; then
            echo "gh: not logged in (stub)" >&2
            exit 1
        fi
        cat "$HOME/api.json"
        ;;
    "release download")
        echo "$*" >> "$HOME/gh.log"
        [ ! -f "$HOME/download-down" ] || exit 1
        while [ $# -gt 0 ]; do
            case "$1" in
                --dir) dir=$2 ;;
                --pattern) pattern=$2 ;;
            esac
            shift
        done
        cp "$HOME/asset" "$dir/$pattern"
        ;;
    *)
        echo "Unexpected gh call: $*" >&2
        exit 99
        ;;
esac
STUB

cat > "$release_curl_stub/curl" <<'STUB'
#!/bin/sh
# Offline stand-in for curl; every URL is logged to $HOME/curl.log. A GitHub
# API request is answered from $HOME/api.json with the status in
# $HOME/api-status (200 unless set), and fails like a dead network when
# $HOME/api-down exists (curl's own exit 7 and a 000 status). $HOME/api-redirect
# makes it a 301 with an empty body unless -L is passed, as the real API
# answers a moved repository path. A release download serves $HOME/asset,
# failing with curl's HTTP-error exit when $HOME/download-down exists.
out=/dev/null write_out=0 follow=0 url= status=200 exit_code=0
while [ $# -gt 0 ]; do
    case "$1" in
        -o) out=$2; shift ;;
        -w) write_out=1; shift ;;
        -*)
            opts=${1#-}
            while [ -n "$opts" ]; do
                case "$opts" in
                    f*|s*|S*) ;;
                    L*) follow=1 ;;
                    *) echo "curl stub: unsupported option -$opts" >&2; exit 99 ;;
                esac
                opts=${opts#?}
            done
            ;;
        *) url=$1 ;;
    esac
    shift
done
echo "$url" >> "$HOME/curl.log"
case "$url" in
    https://api.github.com/*)
        if [ -f "$HOME/api-down" ]; then
            status=000 exit_code=7
        elif [ -f "$HOME/api-redirect" ] && [ "$follow" = 0 ]; then
            status=301
            : > "$out"
        else
            [ ! -f "$HOME/api-status" ] || status=$(cat "$HOME/api-status")
            cat "$HOME/api.json" > "$out"
        fi
        ;;
    https://github.com/*/releases/*/*)
        [ ! -f "$HOME/download-down" ] || exit 22
        cp "$HOME/asset" "$out"
        ;;
    *)
        echo "curl stub: unexpected URL $url" >&2
        exit 99
        ;;
esac
if [ "$write_out" = 1 ]; then printf '%s' "$status"; fi
exit "$exit_code"
STUB
chmod +x "$release_gh_stub/gh" "$release_curl_stub/curl"

# Only what install-linux.sh runs besides gh, jq and curl, so those three are
# absent unless a scenario's PATH adds a stub or the real jq.
for tool in awk bash cat chmod cmp cp dirname grep head install ldd mkdir mktemp mv readlink rm sed sha256sum sleep stat touch uname whoami; do
    tool_path=$(command -v "$tool") || { echo "test-install-linux.sh needs '$tool' on PATH" >&2; exit 1; }
    ln -s "$tool_path" "$release_tools/$tool"
done
ln -s "$(command -v jq)" "$release_jq/jq"

path_no_gh="$release_curl_stub:$stubs:$release_tools:$release_jq"
path_gh="$release_gh_stub:$release_curl_stub:$stubs:$release_tools:$release_jq"

run_release_install() {
    HOME="$release_home" PATH="$installer_path" LLM_MONITOR_INSTALL_MACHINE=x86_64 \
        bash "$installer" --from-release "$@" > "$release_output" 2>&1 || {
        cat "$release_output" >&2
        return 1
    }
}

run_release_install_expect_fail() {
    if HOME="$release_home" PATH="$installer_path" LLM_MONITOR_INSTALL_MACHINE=x86_64 \
        bash "$installer" --from-release "$@" > "$release_output" 2>&1; then
        echo "Expected the release install to fail, but it succeeded:" >&2
        cat "$release_output" >&2
        exit 1
    fi
}

expect_unverified() {
    if grep -Fq 'Checksum verified' "$release_output"; then
        echo 'An unverified download logged "Checksum verified":' >&2
        cat "$release_output" >&2
        exit 1
    fi
}

set_release_metadata() {
    # $1 is the asset's JSON digest ('"sha256:…"' or null); $2 is the tag.
    cat > "$release_home/api.json" <<JSON
{"tag_name": "$2", "assets": [{"name": "$asset_name", "digest": $1}]}
JSON
}

# A metadata refusal must leave the working install intact, even if the
# download stub could serve a replacement.
expect_metadata_refusal() {
    local message="$1"
    shift
    : > "$release_home/gh.log"
    : > "$release_home/curl.log"
    run_release_install_expect_fail "$@"
    grep -Fq "$message" "$release_output"
    cmp "$fixture/release-good" "$release_bin"
    if grep -Fq "$asset_name" "$release_home/gh.log" "$release_home/curl.log"; then
        echo "Requested a release asset after rejecting metadata" >&2
        exit 1
    fi
}

build_candidate "release-build"
cp "$fixture/candidate" "$release_asset"
cp "$release_asset" "$fixture/release-good"
good_digest="\"sha256:$(sha256sum "$release_asset" | awk '{print $1}')\""
pinned_tag='v2.1.0#candidate/1%2F2'
encoded_tag='v2.1.0%23candidate%2F1%252F2'
touch "$release_home/api-redirect"

# No gh: the public API supplies the tag and the digest (the request follows
# the redirect), and the asset comes from the release the metadata named.
set_release_metadata "$good_digest" v2.1.0
installer_path="$path_no_gh"
run_release_install
grep -Fq 'Checksum verified' "$release_output"
cmp "$release_asset" "$release_bin"
test ! -e "$release_home/gh.log"
grep -Fxq "https://api.github.com/repos/$repo/releases/latest" "$release_home/curl.log"
grep -Fxq "https://github.com/$repo/releases/download/v2.1.0/$asset_name" "$release_home/curl.log"

# No gh, wrong bytes: stop before installing anything.
build_candidate "release-build-next"
cp "$fixture/candidate" "$release_asset"
run_release_install_expect_fail
grep -Fq 'Checksum mismatch' "$release_output"
expect_unverified
cmp "$fixture/release-good" "$release_bin"

# During publication the download can already serve new bytes while the
# metadata still lists only the macOS archive. Both clients must wait.
echo '{"tag_name":"v2.1.0","assets":[{"name":"LLMMonitor.zip","digest":null}]}' > "$release_home/api.json"
for installer_path in "$path_no_gh" "$path_gh"; do
    expect_metadata_refusal "$asset_name is not yet available"
done

# The Linux asset and digest are valid, but belong to a different tag.
next_digest="\"sha256:$(sha256sum "$release_asset" | awk '{print $1}')\""
set_release_metadata "$next_digest" v2.1.0
for installer_path in "$path_no_gh" "$path_gh"; do
    expect_metadata_refusal "Requested tag '$pinned_tag' but release metadata names 'v2.1.0'" "$pinned_tag"
done

# gh present but failing: curl supplies the metadata and the download, verified.
touch "$release_home/gh-down"
installer_path="$path_gh"
: > "$release_home/gh.log"
: > "$release_home/curl.log"
run_release_install
grep -Fq 'Checksum verified' "$release_output"
grep -Fq 'falling back' "$release_output"
grep -Fxq "api repos/$repo/releases/latest" "$release_home/gh.log"
grep -Fxq "https://api.github.com/repos/$repo/releases/latest" "$release_home/curl.log"
cmp "$release_asset" "$release_bin"

# gh working: metadata and download both go through it, still verified.
rm "$release_home/gh-down"
: > "$release_home/gh.log"
: > "$release_home/curl.log"
run_release_install
grep -Fq 'Checksum verified' "$release_output"
grep -Fxq "api repos/$repo/releases/latest" "$release_home/gh.log"
grep -Eq "^release download v2\.1\.0 --repo $repo --pattern $asset_name --dir .+ --clobber$" "$release_home/gh.log"
test ! -s "$release_home/curl.log"

# Encode tags inside URLs and pass the literal tag as the gh download argument.
set_release_metadata "$next_digest" "$pinned_tag"
run_release_install "$pinned_tag"
grep -Fxq "api repos/$repo/releases/tags/$encoded_tag" "$release_home/gh.log"
grep -Fq "release download $pinned_tag --repo " "$release_home/gh.log"
touch "$release_home/gh-down"
run_release_install "$pinned_tag"
grep -Fxq "https://api.github.com/repos/$repo/releases/tags/$encoded_tag" "$release_home/curl.log"
grep -Fxq "https://github.com/$repo/releases/download/$encoded_tag/$asset_name" "$release_home/curl.log"

# Anything that cannot be verified is refused: the installed binary stays and
# no asset is requested, although the download stub could serve a new one.
cp "$release_bin" "$fixture/release-good"
build_candidate "release-build-unverifiable"
cp "$fixture/candidate" "$release_asset"
if cmp -s "$release_asset" "$release_bin"; then
    echo 'The unverifiable candidate must differ from the installed binary' >&2
    exit 1
fi

# No digest, or one this script cannot check, through either client.
rm "$release_home/gh-down"
for digest in null '"md5:0123456789abcdef0123456789abcdef"' '"sha256:"'; do
    set_release_metadata "$digest" "$pinned_tag"
    for installer_path in "$path_no_gh" "$path_gh"; do
        expect_metadata_refusal 'publishes no SHA-256 checksum digest'
        expect_unverified
    done
done

# An API that refuses (rate limited) or cannot be reached: name the reason.
set_release_metadata "$good_digest" "$pinned_tag"
installer_path="$path_no_gh"
echo 403 > "$release_home/api-status"
expect_metadata_refusal 'HTTP 403'
grep -Fq 'could not be verified' "$release_output"
rm "$release_home/api-status"
touch "$release_home/api-down"
for tag in "" "$pinned_tag"; do
    expect_metadata_refusal 'curl exit 7' ${tag:+"$tag"}
    grep -Fq 'could not be verified' "$release_output"
    if grep -Fq 'HTTP 000' "$release_output"; then
        echo 'A failed transfer was reported as an HTTP answer:' >&2
        cat "$release_output" >&2
        exit 1
    fi
done

# An unknown release stops too.
rm "$release_home/api-down"
echo 404 > "$release_home/api-status"
expect_metadata_refusal 'No release found'

# No jq: stop before any network access, whichever tools are present.
rm "$release_home/api-status"
: > "$release_home/curl.log"
: > "$release_home/gh.log"
installer_path="$release_curl_stub:$stubs:$release_tools"
run_release_install_expect_fail
grep -Fq "needs 'jq'" "$release_output"
test ! -s "$release_home/curl.log"
installer_path="$release_gh_stub:$release_curl_stub:$stubs:$release_tools"
run_release_install_expect_fail v2.1.0
grep -Fq "needs 'jq'" "$release_output"
test ! -s "$release_home/curl.log"
test ! -s "$release_home/gh.log"
