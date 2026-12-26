#!/usr/bin/env bash
# install-linux.sh — one-command install/upgrade of the headless llm-monitor
# daemon on a Linux host (see README "Headless Mode / Linux").
#
# Acquires a binary (GitHub release, a from-source container build, or a
# local file), refuses to install one that is dynamically linked against the
# Swift runtime (the failure mode that left both fleet workers with a unit
# that couldn't start — see issue #187), installs it to a prefix (no sudo
# required for the default ~/.local prefix), installs/refreshes the systemd
# user unit with a rewritten ExecStart=, seeds accounts.env, and verifies the
# result with --version / selftest / systemctl status.
#
# An identical executable skips reinstallation. A different build replaces
# the installed executable and restarts the unit, even at the same version.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(dirname "$SCRIPT_DIR")"
REPO="rjwalters/llm-monitor"
ASSET_NAME="llm-monitor-linux-x64"
UNIT_NAME="llm-monitor.service"
UNIT_SRC="$SCRIPT_DIR/$UNIT_NAME"
# swift:6.1 + SQLite dev headers (scripts/Dockerfile.swift-linux), built once
# and cached by docker; see acquire_from_source.
SWIFT_IMAGE="llm-monitor-swift-linux:6.1"

MODE=""
RELEASE_TAG=""
BINARY_PATH=""
PREFIX="$HOME/.local"
ACCOUNTS_ENV_PATH=""

log()  { printf '\033[0;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[0;33mwarning:\033[0m %s\n' "$*" >&2; }
fail() { printf '\033[0;31merror:\033[0m %s\n' "$*" >&2; exit 1; }

usage() {
    cat <<'EOF'
Usage: install-linux.sh (--from-release [TAG] | --from-source | --binary PATH)
                         [--prefix PATH] [--accounts-env PATH]

Install or upgrade the llm-monitor headless daemon on this Linux host:
acquires a binary, refuses one that is dynamically linked, installs it,
installs/refreshes the systemd user unit (rewriting ExecStart= to match),
seeds ~/.llm-monitor/accounts.env, and verifies the result. Idempotent —
safe to re-run for upgrades.

Binary source (exactly one required):
  --from-release [TAG]   Download the llm-monitor-linux-x64 asset from a
                          GitHub Release (latest if TAG is omitted) and
                          verify its checksum against the digest the release
                          publishes. A digest mismatch stops the install.
                          With TAG, the metadata must name that exact tag.
                          Metadata comes from the 'gh' CLI when that works,
                          otherwise from the public GitHub API via curl (no
                          gh login needed); needs jq. If the metadata omits
                          the Linux asset, retry once it is listed. Unreachable
                          metadata or a listed asset without a digest allows
                          installation with a warning. The asset is x86_64-only:
                          other architectures (aarch64/arm64) are refused
                          before any download.
  --from-source           Build inside the swift:6.1 Docker image (SQLite
                          headers preinstalled) as the invoking user, with
                          --static-swift-stdlib (requires docker, no local
                          Swift toolchain needed).
  --binary PATH            Use an already-built binary from the local
                          filesystem.

Options:
  --prefix PATH           Install prefix; the binary goes to PATH/bin/
                          llm-monitor. Default: ~/.local (no sudo
                          required). A prefix not writable by the current
                          user (e.g. /usr/local) is installed via sudo.
  --accounts-env PATH     Seed ~/.llm-monitor/accounts.env from this file
                          (ACCOUNT_EMAIL_N / ACCOUNT_KEY_N pairs — see
                          README "Multiple Accounts"). Without this flag, an
                          empty 0600 placeholder is created if one doesn't
                          already exist.
  -h, --help               Show this help and exit.

Examples:
  install-linux.sh --from-release
  install-linux.sh --from-source
  install-linux.sh --binary ./LLMMonitor --prefix /usr/local
  install-linux.sh --from-release v2.1.0 --accounts-env ~/accounts.env
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --from-release)
            [[ -z "$MODE" ]] || fail "Only one of --from-release/--from-source/--binary may be given."
            MODE="release"
            shift
            if [[ $# -gt 0 && "$1" != -* ]]; then
                RELEASE_TAG="$1"
                shift
            fi
            ;;
        --from-source)
            [[ -z "$MODE" ]] || fail "Only one of --from-release/--from-source/--binary may be given."
            MODE="source"
            shift
            ;;
        --binary)
            [[ -z "$MODE" ]] || fail "Only one of --from-release/--from-source/--binary may be given."
            MODE="binary"
            [[ $# -ge 2 ]] || fail "--binary requires a PATH argument."
            BINARY_PATH="$2"
            shift 2
            ;;
        --prefix)
            [[ $# -ge 2 ]] || fail "--prefix requires a PATH argument."
            PREFIX="$2"
            shift 2
            ;;
        --accounts-env)
            [[ $# -ge 2 ]] || fail "--accounts-env requires a PATH argument."
            ACCOUNTS_ENV_PATH="$2"
            shift 2
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            fail "Unknown option '$1' (see --help)."
            ;;
    esac
done

[[ -n "$MODE" ]] || { usage >&2; fail "One of --from-release, --from-source, or --binary is required."; }

# Expand a leading ~ in --prefix (the shell only does this without quotes).
PREFIX="${PREFIX/#\~/$HOME}"
INSTALL_DIR="$PREFIX/bin"
INSTALL_BIN="$INSTALL_DIR/llm-monitor"
UNIT_DEST_DIR="$HOME/.config/systemd/user"
UNIT_DEST="$UNIT_DEST_DIR/$UNIT_NAME"
RESTART_STAMP="$UNIT_DEST_DIR/.${UNIT_NAME}.restart-pending"

STAGE_DIR="$(mktemp -d)"
trap 'rm -rf "$STAGE_DIR"' EXIT
STAGE_BIN="$STAGE_DIR/llm-monitor"

# --- Step 1: acquire a candidate binary into $STAGE_BIN -------------------

verify_digest() {
    local file="$1" digest="$2" algo expected actual
    algo="${digest%%:*}"
    expected="${digest#*:}"
    if [[ "$algo" != "sha256" ]]; then
        warn "Unsupported digest algorithm '$algo' on release asset — skipping checksum verification."
        return
    fi
    actual="$(sha256sum "$file" | awk '{print $1}')"
    if [[ "$actual" != "$expected" ]]; then
        fail "Checksum mismatch for downloaded binary: expected sha256:$expected, got sha256:$actual. Refusing to install a corrupted/tampered download."
    fi
    log "Checksum verified (sha256:$actual)."
}

# The release asset is x86_64-only; refuse other hosts before downloading.
# $1 is the machine string (`uname -m`); the override env var is a test seam.
require_x64_for_release() {
    local machine="$1"
    case "$machine" in
        x86_64|amd64) ;;
        *)
            fail "--from-release ships an x86_64 binary only, but this host is '$machine'. Use --from-source to build natively, or --binary PATH."
            ;;
    esac
}

release_tag_path_segment() {
    jq -nr --arg tag "$1" '$tag | @uri'
}

acquire_from_release() {
    local api_path api_url resolved_tag digest release_json metadata_source
    local http_status="" curl_status=0 metadata_reason url
    require_x64_for_release "${LLM_MONITOR_INSTALL_MACHINE:-$(uname -m)}"
    command -v jq >/dev/null 2>&1 \
        || fail "--from-release needs 'jq' to read the release metadata — install the jq package, or use --from-source/--binary instead."
    if [[ -n "$RELEASE_TAG" ]]; then
        api_path="repos/$REPO/releases/tags/$(release_tag_path_segment "$RELEASE_TAG")"
    else
        api_path="repos/$REPO/releases/latest"
    fi
    api_url="https://api.github.com/$api_path"

    # The metadata (tag + asset digest) comes from 'gh api' when that works
    # and otherwise from the public GitHub API with curl: the repository is
    # public, so no gh login is needed. -L follows the 301 the API answers
    # for a moved repository path. The asset is then downloaded from the
    # release the metadata named, so the digest and the bytes describe the
    # same release even if a new one is published in between.
    release_json="" metadata_source=""
    if command -v gh >/dev/null 2>&1; then
        log "Fetching release metadata via 'gh api $api_path'..."
        if release_json="$(gh api "$api_path")"; then
            metadata_source="gh"
        else
            # gh's own error (not logged in, no network) is already on stderr.
            warn "'gh api $api_path' failed — falling back to the public GitHub API via curl."
        fi
    fi
    if [[ -z "$metadata_source" ]]; then
        command -v curl >/dev/null 2>&1 \
            || fail "Neither a working 'gh' nor 'curl' is available to fetch the release metadata from $api_url."
        log "Fetching release metadata via curl from $api_url..."
        # No -f here: the status code is the diagnosis (403 = rate limited).
        http_status="$(curl -sSL -o "$STAGE_DIR/release.json" -w '%{http_code}' "$api_url")" && curl_status=0 || curl_status=$?
        # A failed transfer reports 000, which is not an answer.
        [[ "$curl_status" == 0 ]] || http_status=""
        if [[ "$http_status" == "200" ]]; then
            release_json="$(cat "$STAGE_DIR/release.json")"
            metadata_source="curl"
        elif [[ "$http_status" == "404" ]]; then
            fail "No release found at $api_url (the GitHub API answered HTTP 404). Use --from-source/--binary, or name another tag."
        fi
    fi

    resolved_tag="" digest=""
    if [[ -n "$metadata_source" ]]; then
        resolved_tag="$(jq -r '.tag_name | strings' <<< "$release_json")" \
            || fail "Could not read the release metadata for '$api_path' as JSON."
        [[ -n "$resolved_tag" ]] || fail "No release found at '$api_path'."
        if [[ -n "$RELEASE_TAG" && "$resolved_tag" != "$RELEASE_TAG" ]]; then
            fail "Requested tag '$RELEASE_TAG' but release metadata names '$resolved_tag'."
        fi
        # jq -e fails if the filter emits nothing. A listed asset with no
        # digest emits an empty string and succeeds.
        digest="$(jq -er --arg name "$ASSET_NAME" '.assets[] | select(.name == $name) | .digest // ""' <<< "$release_json")" \
            || fail "$ASSET_NAME is not yet available in release $resolved_tag. Retry once the asset is listed."
        log "Release $resolved_tag (metadata via $metadata_source)."
    else
        # Unverified, as before: the pinned tag, if any, still names the release.
        resolved_tag="$RELEASE_TAG"
        if [[ -n "$http_status" ]]; then
            metadata_reason="the GitHub API answered HTTP $http_status for $api_url"
        else
            metadata_reason="curl exit $curl_status reaching $api_url"
        fi
        warn "Could not fetch release metadata ($metadata_reason) — downloading without checksum verification."
    fi

    case "$metadata_source" in
        gh)
            log "Downloading $ASSET_NAME from release $resolved_tag..."
            gh release download "$resolved_tag" --repo "$REPO" --pattern "$ASSET_NAME" --dir "$STAGE_DIR" --clobber \
                || fail "Download failed for release '$resolved_tag' asset '$ASSET_NAME'."
            mv "$STAGE_DIR/$ASSET_NAME" "$STAGE_BIN"
            ;;
        *)
            command -v curl >/dev/null 2>&1 \
                || fail "Neither a working 'gh' nor 'curl' is available to download the release asset."
            if [[ -n "$resolved_tag" ]]; then
                url="https://github.com/$REPO/releases/download/$(release_tag_path_segment "$resolved_tag")/$ASSET_NAME"
            else
                url="https://github.com/$REPO/releases/latest/download/$ASSET_NAME"
            fi
            log "Downloading $ASSET_NAME from $url..."
            curl -fsSL -o "$STAGE_BIN" "$url" || fail "Download failed: $url"
            ;;
    esac

    if [[ -n "$digest" ]]; then
        verify_digest "$STAGE_BIN" "$digest"
    elif [[ -n "$metadata_source" ]]; then
        warn "Release asset has no published checksum digest — skipping checksum verification."
    fi
}

acquire_from_source() {
    command -v docker >/dev/null 2>&1 || fail "--from-source requires docker (not found on PATH)."
    local src_dir="$REPO_ROOT/menubar-app/LLMMonitor"
    [[ -d "$src_dir" ]] || fail "Source directory not found at $src_dir — run this script from within an llm-monitor checkout."
    local dockerfile="$SCRIPT_DIR/Dockerfile.swift-linux"
    [[ -f "$dockerfile" ]] || fail "Dockerfile not found at $dockerfile — run this script from within an llm-monitor checkout."
    log "Preparing $SWIFT_IMAGE (swift:6.1 + SQLite headers; cached after the first run)..."
    docker build -f "$dockerfile" -t "$SWIFT_IMAGE" "$SCRIPT_DIR" \
        || fail "Could not build the $SWIFT_IMAGE image."
    # Run the build as the invoking user so .build/ is user-owned and
    # user-removable (issue #343): apt already ran at image-build time, and
    # HOME=/tmp gives the passwd-less uid a writable SwiftPM cache directory.
    log "Building in the $SWIFT_IMAGE container (~1 minute)..."
    docker run --rm --user "$(id -u):$(id -g)" -e HOME=/tmp \
        -v "$src_dir:/src" -w /src "$SWIFT_IMAGE" \
        swift build -c release --static-swift-stdlib \
        || fail "Container build failed."
    local built_bin="$src_dir/.build/release/LLMMonitor"
    [[ -f "$built_bin" ]] || fail "Container build did not produce $built_bin."
    cp "$built_bin" "$STAGE_BIN"
}

acquire_from_binary() {
    [[ -f "$BINARY_PATH" ]] || fail "--binary path does not exist: $BINARY_PATH"
    cp "$BINARY_PATH" "$STAGE_BIN"
}

case "$MODE" in
    release) acquire_from_release ;;
    source)  acquire_from_source ;;
    binary)  acquire_from_binary ;;
esac
chmod 755 "$STAGE_BIN"

# --- Step 2: refuse a dynamically-linked binary before touching anything --

if command -v ldd >/dev/null 2>&1; then
    LDD_OUTPUT="$(ldd "$STAGE_BIN" 2>&1 || true)"
    if printf '%s\n' "$LDD_OUTPUT" | grep -qi 'not found'; then
        printf '%s\n' "$LDD_OUTPUT" >&2
        fail "Refusing to install: the binary has unresolved dynamic dependencies (see 'not found' lines above). Use a --static-swift-stdlib build — see README \"Headless Mode / Linux\"."
    fi
    log "ldd check passed (no unresolved dynamic dependencies)."
else
    warn "'ldd' not found — skipping the dynamic-link safety check."
fi

# Smoke-test the staged binary and read its version before installing
# anything — this also catches an architecture mismatch early.
NEW_VERSION="$("$STAGE_BIN" --version 2>&1)" \
    || fail "Staged binary failed to run '--version': $NEW_VERSION"
log "Staged binary: $NEW_VERSION"

# --- Step 3: install the binary (upgrade-in-place / no-op detection) ------

maybe_sudo() {
    # On a first install, even the prefix may need to be created.
    local dir="$INSTALL_DIR"
    while [[ ! -e "$dir" ]]; do
        dir=$(dirname -- "$dir")
    done
    if [[ -w "$dir" && -x "$dir" ]]; then
        "$@"
    else
        log "'$PREFIX' is not writable by $(whoami) — using sudo for this step." >&2
        sudo "$@"
    fi
}

OLD_VERSION=""
if [[ -x "$INSTALL_BIN" ]]; then
    OLD_VERSION="$("$INSTALL_BIN" --version 2>/dev/null || true)"
fi

mark_restart_pending() {
    mkdir -p "$UNIT_DEST_DIR"
    : > "$RESTART_STAMP"
}

BINARY_CHANGED=false
if [[ -x "$INSTALL_BIN" && "$OLD_VERSION" == "$NEW_VERSION" ]] && cmp -s "$STAGE_BIN" "$INSTALL_BIN"; then
    log "llm-monitor is already up to date ($NEW_VERSION at $INSTALL_BIN) — no-op, skipping reinstall."
else
    maybe_sudo mkdir -p "$INSTALL_DIR"
    # Publish by rename so a running daemon can keep its old executable open.
    (
        replacement=$(maybe_sudo mktemp "$INSTALL_DIR/.llm-monitor.XXXXXXXX")
        trap 'maybe_sudo rm -f "$replacement"' EXIT
        maybe_sudo install -m 755 "$STAGE_BIN" "$replacement"
        mark_restart_pending
        maybe_sudo mv -fT "$replacement" "$INSTALL_BIN"
        trap - EXIT
    )
    BINARY_CHANGED=true
    if [[ -n "$OLD_VERSION" ]]; then
        log "Upgraded $INSTALL_BIN: $OLD_VERSION -> $NEW_VERSION"
    else
        log "Installed $INSTALL_BIN ($NEW_VERSION)"
    fi
fi

# Retire the pre-rename alias an earlier 2.x install left behind (it linked
# claude-monitor -> llm-monitor); nothing new is created (#210). A real
# binary at that name is not this script's to delete.
link_points_to() {
    # Compare the stored target literally, including any trailing newlines.
    readlink -- "$1" | cmp -s - <(printf '%s\n' "$2")
}

if [[ -L "$INSTALL_DIR/claude-monitor" ]] && link_points_to "$INSTALL_DIR/claude-monitor" llm-monitor; then
    maybe_sudo rm -f "$INSTALL_DIR/claude-monitor"
    log "Removed the leftover claude-monitor compatibility alias."
fi

# --- Step 4: install/refresh the systemd user unit -------------------------

[[ -f "$UNIT_SRC" ]] || fail "Reference unit file not found at $UNIT_SRC."

mkdir -p "$UNIT_DEST_DIR"

RENDERED_UNIT="$STAGE_DIR/$UNIT_NAME"
sed "s|^ExecStart=.*|ExecStart=$INSTALL_BIN|" "$UNIT_SRC" > "$RENDERED_UNIT"

UNIT_CHANGED=false
if [[ ! -f "$UNIT_DEST" ]] || ! cmp -s "$RENDERED_UNIT" "$UNIT_DEST"; then
    mark_restart_pending
    cp "$RENDERED_UNIT" "$UNIT_DEST"
    UNIT_CHANGED=true
    log "Installed/updated systemd user unit at $UNIT_DEST (ExecStart=$INSTALL_BIN)"
else
    log "systemd user unit already up to date at $UNIT_DEST."
fi

command -v systemctl >/dev/null 2>&1 || fail "systemctl not found — cannot manage the systemd user unit on this host."

systemctl --user show-environment >/dev/null 2>&1 \
    || fail "systemctl --user is not reachable in this session (no user D-Bus session). Use a full login shell (not 'ssh host cmd'), or have an admin run 'loginctl enable-linger $(whoami)' first, then re-run this script."

systemctl --user daemon-reload

# --- Step 4b: move the data directory to its 2.0 name ----------------------
#
# Mirrors AppPaths.migrateLegacyDataDirectory, but runs *before* the unit
# starts: seeding accounts.env below must not create ~/.llm-monitor beside a
# not-yet-moved ~/.claude-monitor (the daemon would then see two real
# directories and refuse to merge them). The move itself is kept for one
# more major version so a straggler 1.x host still upgrades cleanly; the
# 2.x compatibility symlink is no longer created, and a leftover one is
# removed — loom-daemon reads ~/.llm-monitor natively (#210).
DATA_DIR="$HOME/.llm-monitor"
LEGACY_DATA_DIR="$HOME/.claude-monitor"
if [[ -L "$LEGACY_DATA_DIR" ]]; then
    if link_points_to "$LEGACY_DATA_DIR" .llm-monitor; then
        mkdir -p "$DATA_DIR"
        rm -- "$LEGACY_DATA_DIR" || fail "Could not unlink $LEGACY_DATA_DIR."
        log "Removed the leftover $LEGACY_DATA_DIR compatibility symlink."
    else
        warn "Data directory conflict at $LEGACY_DATA_DIR. Preserving the custom symlink."
        [[ -d "$DATA_DIR" ]] || fail "Provide a working data directory at $DATA_DIR before continuing."
    fi
elif [[ -d "$LEGACY_DATA_DIR" ]]; then
    if [[ -e "$DATA_DIR" ]]; then
        fail "Both $LEGACY_DATA_DIR and $DATA_DIR exist as real directories. Merge or remove one, then re-run."
    fi
    mark_restart_pending
    mv "$LEGACY_DATA_DIR" "$DATA_DIR"
    log "Moved $LEGACY_DATA_DIR to $DATA_DIR."
else
    mkdir -p "$DATA_DIR"
fi

# --- Step 5: seed accounts.env (start-then-seed-then-restart ordering) ----
#
# The unit is enabled+started *before* accounts.env is seeded so the daemon
# has already created ~/.llm-monitor/usage.db's schema on first launch —
# this is independent of whether #188 has landed. accounts.env
# is picked up automatically on every poll cycle, but we still restart right
# after seeding it so a freshly-provisioned host doesn't wait a full poll
# interval for its first account sync.

systemctl --user enable --now "$UNIT_NAME"
log "systemd user unit '$UNIT_NAME' enabled and started."

if ! loginctl show-user "$(whoami)" -p Linger --value 2>/dev/null | grep -q '^yes$'; then
    log "Enabling lingering for $(whoami) so the poller survives logout..."
    if ! loginctl enable-linger "$(whoami)" 2>/dev/null; then
        warn "Could not enable lingering (loginctl denied it non-interactively). The unit will stop at logout unless an admin runs: sudo loginctl enable-linger $(whoami)"
    fi
else
    log "Lingering already enabled for $(whoami)."
fi

ACCOUNTS_ENV_DEST="$DATA_DIR/accounts.env"
ACCOUNTS_SEEDED=false
if [[ -n "$ACCOUNTS_ENV_PATH" ]]; then
    [[ -f "$ACCOUNTS_ENV_PATH" ]] || fail "--accounts-env path does not exist: $ACCOUNTS_ENV_PATH"
    mark_restart_pending
    cp "$ACCOUNTS_ENV_PATH" "$ACCOUNTS_ENV_DEST"
    chmod 600 "$ACCOUNTS_ENV_DEST"
    ACCOUNTS_SEEDED=true
    log "Seeded $ACCOUNTS_ENV_DEST from $ACCOUNTS_ENV_PATH"
elif [[ ! -f "$ACCOUNTS_ENV_DEST" ]]; then
    cat > "$ACCOUNTS_ENV_DEST" <<'EOF'
# llm-monitor accounts.env — ACCOUNT_EMAIL_N / ACCOUNT_KEY_N pairs.
# See README "Multiple Accounts": https://github.com/rjwalters/llm-monitor#multiple-accounts
# Edits here are picked up automatically while the daemon is running.
EOF
    chmod 600 "$ACCOUNTS_ENV_DEST"
    log "Created empty placeholder $ACCOUNTS_ENV_DEST (0600)."
else
    log "$ACCOUNTS_ENV_DEST already exists — leaving it untouched."
fi

# --- Step 6: restart if anything changed or the running unit is stale ------

service_runs_stale_binary() {
    local main_pid installed_id running_id fd target
    main_pid="$(systemctl --user show -p MainPID --value "$UNIT_NAME" 2>/dev/null || true)"
    [[ "$main_pid" =~ ^[1-9][0-9]*$ ]] || return 1
    installed_id="$(stat -Lc '%d:%i' "$INSTALL_BIN" 2>/dev/null || true)"
    [[ -n "$installed_id" ]] || return 1

    # A `#!` stub in tests executes its interpreter (/bin/sh), so
    # /proc/<pid>/exe names the shell rather than $INSTALL_BIN. Compare any
    # open script descriptor for $INSTALL_BIN instead; for real ELF
    # binaries, compare /proc/<pid>/exe directly.
    if [[ "$(LC_ALL=C head -c 2 "$INSTALL_BIN" 2>/dev/null || true)" == '#!' ]]; then
        for fd in "/proc/$main_pid/fd"/*; do
            [[ -L "$fd" ]] || continue
            target="$(readlink -- "$fd" 2>/dev/null || true)"
            if [[ "$target" == "$INSTALL_BIN" || "$target" == "$INSTALL_BIN (deleted)" ]]; then
                running_id="$(stat -Lc '%d:%i' "$fd" 2>/dev/null || true)"
                [[ -n "$running_id" && "$running_id" != "$installed_id" ]] && return 0
                return 1
            fi
        done
        return 1
    fi

    running_id="$(stat -Lc '%d:%i' "/proc/$main_pid/exe" 2>/dev/null || true)"
    [[ -n "$running_id" && "$running_id" != "$installed_id" ]]
}

RESTART_NEEDED=false
if [[ "$BINARY_CHANGED" == true || "$UNIT_CHANGED" == true || "$ACCOUNTS_SEEDED" == true || -e "$RESTART_STAMP" ]] || service_runs_stale_binary; then
    RESTART_NEEDED=true
fi

if [[ "$RESTART_NEEDED" == true ]]; then
    log "Restarting '$UNIT_NAME' to pick up the change..."
    systemctl --user restart "$UNIT_NAME"
    rm -f "$RESTART_STAMP"
else
    log "Nothing changed this run — leaving the running unit as-is."
fi

# --- Step 7: verify ---------------------------------------------------------

echo
log "Installed version: $("$INSTALL_BIN" --version)"
log "Running selftest..."
"$INSTALL_BIN" selftest || fail "selftest failed against the installed binary — see output above."

echo
echo "== systemctl --user status $UNIT_NAME (head) =="
systemctl --user status "$UNIT_NAME" --no-pager 2>&1 | head -n 10 || true
