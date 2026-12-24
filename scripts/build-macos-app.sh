#!/bin/bash
# Build macOS menu bar app for distribution
# Output: LLMMonitor.app bundle, and LLMMonitor.zip

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(dirname "$SCRIPT_DIR")"
APP_DIR="$PROJECT_ROOT/menubar-app/LLMMonitor"
BUILD_DIR="$PROJECT_ROOT/build"
ZIP_FILE="$BUILD_DIR/LLMMonitor.zip"

# Opt-in signing for the in-app updater's signature gate (#446). Update Now
# replaces the installed app only with a bundle that passes
# `codesign --verify --deep --strict` and `spctl --assess --type execute` and
# carries a Developer ID team identifier (UpdateVerification.swift), which an
# unsigned build never can. With neither variable set the script is unchanged.
#   LLM_MONITOR_SIGNING_IDENTITY  Developer ID Application certificate in the
#                                 login keychain: its name or SHA-1 hash.
#   LLM_MONITOR_NOTARY_PROFILE    also notarize, through a `notarytool`
#                                 keychain profile (see README, "Build for
#                                 Distribution").
# Credentials stay in the keychain; nothing signing-related is stored here.
SIGNING_IDENTITY="${LLM_MONITOR_SIGNING_IDENTITY:-}"
NOTARY_PROFILE="${LLM_MONITOR_NOTARY_PROFILE:-}"

fail() {
    echo "ERROR: $*" >&2
    exit 1
}

# Refuse a signing request that cannot be honored before the release build,
# not after it.
check_signing_request() {
    if [ -z "$SIGNING_IDENTITY" ]; then
        if [ -n "$NOTARY_PROFILE" ]; then
            fail "LLM_MONITOR_NOTARY_PROFILE is set without LLM_MONITOR_SIGNING_IDENTITY: only a signed bundle can be notarized."
        fi
        return
    fi
    local tool missing=""
    for tool in codesign ditto spctl; do
        command -v "$tool" >/dev/null 2>&1 || missing="$missing $tool"
    done
    if [ -n "$NOTARY_PROFILE" ]; then
        command -v xcrun >/dev/null 2>&1 || missing="$missing xcrun"
    fi
    if [ -n "$missing" ]; then
        fail "signing needs macOS tools that are not on PATH:$missing. Run the signed build on macOS with Xcode or its Command Line Tools installed."
    fi
}

check_signing_request

echo "Building macOS app..."

cd "$APP_DIR"

# Auto-detect installed claude-code version for User-Agent header.
# Primary source: `claude --version` — it reports the binary actually on PATH,
# which stays current under the native installer's self-update. The npm global
# listing is only a fallback: a vestigial npm install left behind after
# switching to the native installer keeps reporting its frozen version, and
# preferring it would silently patch the User-Agent *backwards*.
CLAUDE_CODE_VERSION=""
if command -v claude >/dev/null 2>&1; then
    # e.g. "2.1.220 (Claude Code)" -> "2.1.220"
    CLAUDE_CODE_VERSION=$(claude --version 2>/dev/null | grep -oE '^[0-9]+\.[0-9]+\.[0-9]+')
fi

if [ -z "$CLAUDE_CODE_VERSION" ]; then
    CLAUDE_CODE_VERSION=$(npm list -g @anthropic-ai/claude-code --depth=0 2>/dev/null | grep claude-code | sed 's/.*@//')
fi

if [ -n "$CLAUDE_CODE_VERSION" ]; then
    echo "Detected claude-code version: $CLAUDE_CODE_VERSION"
    sed -i '' "s|claude-code/[0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*|claude-code/${CLAUDE_CODE_VERSION}|g" \
        Sources/AnthropicAPI.swift
else
    # Shipping a stale User-Agent is a silent correctness bug (it already
    # happened once at v1.17.0), so this is a hard failure rather than a
    # warning that's easy to lose in build output. Set
    # ALLOW_STALE_USER_AGENT=1 to explicitly opt into building anyway with
    # whatever User-Agent is already committed in AnthropicAPI.swift.
    echo "ERROR: could not detect claude-code version via 'npm list -g @anthropic-ai/claude-code' or 'claude --version'." >&2
    echo "       Install claude-code (npm or Homebrew) so it's on PATH before building," >&2
    echo "       or set ALLOW_STALE_USER_AGENT=1 to build anyway with the existing User-Agent." >&2
    if [ "${ALLOW_STALE_USER_AGENT:-}" != "1" ]; then
        exit 1
    fi
    echo "ALLOW_STALE_USER_AGENT=1 set — proceeding with the existing (possibly stale) User-Agent." >&2
fi

# Build release version
swift build -c release

# The bundle takes its version from the executable just built, so the two
# cannot disagree: `AppVersion.current` in UsageStore.swift is the only place a
# release edits. `--version` prints "llm-monitor <version>" and exits before
# any GUI startup. The in-app updater rejects a staged bundle whose
# CFBundleShortVersionString differs from the version it was offered, so an
# answer that is missing or malformed stops the packaging here instead of
# shipping a guess.
BUILT_EXECUTABLE=".build/release/LLMMonitor"
VERSION_PATTERN='^llm-monitor ([0-9]+\.[0-9]+\.[0-9]+)$'
if ! VERSION_OUTPUT=$("$BUILT_EXECUTABLE" --version); then
    echo "ERROR: could not read the app version: '$BUILT_EXECUTABLE --version' failed." >&2
    exit 1
fi
if [[ "$VERSION_OUTPUT" =~ $VERSION_PATTERN ]]; then
    APP_VERSION="${BASH_REMATCH[1]}"
else
    echo "ERROR: could not read the app version: '$BUILT_EXECUTABLE --version' printed" >&2
    echo "       '$VERSION_OUTPUT', expected 'llm-monitor <major>.<minor>.<patch>'." >&2
    exit 1
fi
echo "App version (from the built executable): $APP_VERSION"

# Create app bundle structure
APP_BUNDLE="$BUILD_DIR/LLMMonitor.app"
rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS"
mkdir -p "$APP_BUNDLE/Contents/Resources"

# Copy executable (the same file whose version was just read)
cp "$BUILT_EXECUTABLE" "$APP_BUNDLE/Contents/MacOS/"

# Copy app icon
cp "$APP_DIR/Assets/AppIcon.icns" "$APP_BUNDLE/Contents/Resources/"

# Create Info.plist. The heredoc is unquoted so both version fields expand
# from APP_VERSION; nothing else in it is subject to expansion.
cat > "$APP_BUNDLE/Contents/Info.plist" << EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key>
    <string>LLMMonitor</string>
    <key>CFBundleIdentifier</key>
    <string>com.llm-monitor.app</string>
    <key>CFBundleName</key>
    <string>LLM Monitor</string>
    <key>CFBundleDisplayName</key>
    <string>LLM Monitor</string>
    <key>CFBundleVersion</key>
    <string>${APP_VERSION}</string>
    <key>CFBundleShortVersionString</key>
    <string>${APP_VERSION}</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
</dict>
</plist>
EOF

# --- Signing (opt-in) -------------------------------------------------------

# Sign the assembled bundle, which seals Info.plist and every resource, with
# the hardened runtime and a secure timestamp: notarization requires both.
# --force replaces the ad-hoc signature the linker puts on an arm64 build.
sign_bundle() {
    local details team
    echo "Signing with: $SIGNING_IDENTITY"
    codesign --sign "$SIGNING_IDENTITY" --timestamp --options runtime --force "$APP_BUNDLE" \
        || fail "codesign --sign failed. List the identities in the keychain with: security find-identity -v -p codesigning"
    codesign --verify --deep --strict "$APP_BUNDLE" \
        || fail "the signed bundle does not pass 'codesign --verify --deep --strict'."
    details=$(codesign -d --verbose=2 "$APP_BUNDLE" 2>&1) \
        || fail "could not read the signature of the signed bundle."
    team=$(printf '%s\n' "$details" | sed -n 's/^TeamIdentifier=//p')
    if [ -z "$team" ] || [ "$team" = "not set" ]; then
        fail "'$SIGNING_IDENTITY' is not a Developer ID Application identity: the bundle has no team identifier, so Update Now would never install it."
    fi
    echo "$details"
}

# Submit the signed bundle to Apple's notary service and staple the ticket.
# Notarization takes a container, so the bundle is archived once more here;
# the archive built for distribution comes after stapling.
notarize_bundle() {
    local submission="$WORK_DIR/LLMMonitor-notarization.zip"
    ditto -c -k --sequesterRsrc --keepParent "$APP_BUNDLE" "$submission" \
        || fail "could not archive the signed bundle for notarization."
    echo "Submitting to Apple's notary service and waiting for the verdict (this takes minutes)..."
    xcrun notarytool submit "$submission" --keychain-profile "$NOTARY_PROFILE" --wait \
        || fail "notarization did not accept the bundle (output above). The profile is created once with: xcrun notarytool store-credentials \"$NOTARY_PROFILE\""
    xcrun stapler staple "$APP_BUNDLE" \
        || fail "could not staple the notarization ticket to the bundle."
}

# The archive for distribution. A signed bundle is archived with ditto, the
# tool the updater extracts with, so what it seals - the stapled ticket
# included - survives the round trip.
make_archive() {
    rm -f "$ZIP_FILE"
    if [ -z "$SIGNING_IDENTITY" ]; then
        cd "$BUILD_DIR"
        zip -r "LLMMonitor.zip" "LLMMonitor.app"
        return
    fi
    ditto -c -k --sequesterRsrc --keepParent "$APP_BUNDLE" "$ZIP_FILE" \
        || { rm -f "$ZIP_FILE"; fail "could not archive the signed bundle."; }
}

# Run the updater's own gate (AppUpdater.measureSignatureGate) on the finished
# archive: extract it exactly as the updater does, then run the gate's two
# commands on the extracted bundle, so the file that gets uploaded is known
# to pass. Called with `if !`, so every failure returns rather than exiting.
check_archive() {
    local extracted="$WORK_DIR/extract/LLMMonitor.app"
    ditto -x -k "$ZIP_FILE" "$WORK_DIR/extract" \
        || { echo "ERROR: could not extract $ZIP_FILE." >&2; return 1; }
    codesign --verify --deep --strict "$extracted" \
        || { echo "ERROR: the bundle inside $ZIP_FILE does not pass 'codesign --verify --deep --strict'." >&2; return 1; }
    if spctl --assess --type execute -vv "$extracted" 2>&1; then
        echo "Gatekeeper accepts the bundle inside the archive."
    elif [ -n "$NOTARY_PROFILE" ]; then
        echo "ERROR: Gatekeeper rejects the bundle inside $ZIP_FILE, so Update Now would refuse it." >&2
        return 1
    else
        echo "Note: Gatekeeper refuses the bundle inside the archive, as it does any Developer ID build that is not notarized."
    fi
    if [ -n "$NOTARY_PROFILE" ]; then
        xcrun stapler validate "$extracted" \
            || { echo "ERROR: the notarization ticket did not survive inside $ZIP_FILE." >&2; return 1; }
    fi
    return 0
}

if [ -n "$SIGNING_IDENTITY" ]; then
    # Fail closed: an archive left by an earlier build must not outlive a
    # signed build that fails, so it goes before the first signing step.
    rm -f "$ZIP_FILE"
    WORK_DIR="$(mktemp -d)"
    trap 'rm -rf "$WORK_DIR"' EXIT
    sign_bundle
    if [ -n "$NOTARY_PROFILE" ]; then
        notarize_bundle
    fi
fi

echo ""
echo "App bundle created successfully!"
echo "  Bundle: $APP_BUNDLE"
echo "  Size: $(du -sh "$APP_BUNDLE" | cut -f1)"
echo ""

make_archive

echo "Distribution archive:"
echo "  File: $ZIP_FILE"
echo "  Size: $(du -h "$ZIP_FILE" | cut -f1)"
echo ""

if [ -n "$SIGNING_IDENTITY" ]; then
    echo "Checking the archive the way Update Now will:"
    if ! check_archive; then
        rm -f "$ZIP_FILE"
        echo "ERROR: removed $ZIP_FILE: a signed archive that fails the updater's gate must not be distributed." >&2
        exit 1
    fi
fi

if [ -z "$SIGNING_IDENTITY" ]; then
    echo "Note: The app is not signed. Users will need to:"
    echo "  1. Right-click and select 'Open' the first time"
    echo "  2. Or: System Settings > Privacy & Security > Open Anyway"
    echo "Update Now cannot install this build: the in-app updater replaces the app"
    echo "only with a Developer ID signed, notarized release. To package one, set"
    echo "LLM_MONITOR_SIGNING_IDENTITY and LLM_MONITOR_NOTARY_PROFILE (README,"
    echo "\"Build for Distribution\")."
elif [ -z "$NOTARY_PROFILE" ]; then
    echo "Note: The app is signed but not notarized. Gatekeeper refuses it on first"
    echo "launch (users: right-click > Open, or System Settings > Privacy & Security >"
    echo "Open Anyway) and Update Now cannot install it. Set"
    echo "LLM_MONITOR_NOTARY_PROFILE to notarize the bundle and staple the ticket."
else
    echo "The app is signed, notarized and stapled: Gatekeeper accepts it on first"
    echo "launch, and Update Now installs it over an install signed by the same team."
    echo "An install with no team identifier (every release before the first signed"
    echo "one) still updates by manual download."
fi
