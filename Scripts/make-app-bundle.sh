#!/bin/bash
# MIT License
# Copyright (c) 2026 Ronan Le Meillat - SCTG Development
#
# Wraps the compiled ble_probe executable in a minimal .app bundle so macOS's TCC privacy
# subsystem has a real bundle identity to prompt against and remember a grant for. A bare
# executable (.build/.../e09_reverse) has no CFBundleIdentifier/Info.plist, so CoreWLAN's
# Location-Services-gated Wi-Fi scanning (see WifiAutoJoiner.swift) can NEVER prompt or work for
# it — this is the whole reason this script exists.
#
# Usage: Scripts/make-app-bundle.sh [debug|release]
#
# Optional environment variables (used by the release workflow; defaults keep the local behaviour):
#   UNIVERSAL=1       build a universal binary (arm64 + x86_64) instead of the host architecture only.
#   E09_SKIP_SIGN=1   do not sign or register the bundle here: the caller signs it afterwards (CI
#                     signs the executable with Scripts/ci-codesign.sh and a Developer ID certificate).
#   APP_VERSION=x.y.z value of CFBundleShortVersionString (default 1.0).
# Then run the app DIRECTLY (not via `open`, which would detach stdin/stdout from your terminal):
#   ./BleProbe.app/Contents/MacOS/BleProbe --validate

set -euo pipefail
cd "$(dirname "$0")/.."

CONFIG="${1:-debug}"
APP_NAME="BleProbe"
BUNDLE_ID="com.sctg-development.ble-probe"
EXECUTABLE_PRODUCT="e09_reverse"  # matches the executable name in Package.swift

# ARCH_ARGS is intentionally left unquoted below so that it expands to separate arguments (or to
# nothing). With two --arch flags SwiftPM builds both slices and merges them (lipo) under
# .build/apple/Products/<Config>, which --show-bin-path reports when given the same flags.
ARCH_ARGS=""
if [ "${UNIVERSAL:-0}" = "1" ]; then
    ARCH_ARGS="--arch arm64 --arch x86_64"
fi
APP_VERSION="${APP_VERSION:-1.0}"

echo "Building ($CONFIG${UNIVERSAL:+, universal})..."
# shellcheck disable=SC2086
swift build -c "$CONFIG" $ARCH_ARGS
# shellcheck disable=SC2086
BIN_PATH="$(swift build -c "$CONFIG" $ARCH_ARGS --show-bin-path)"

APP_DIR="${APP_NAME}.app"
rm -rf "$APP_DIR"
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources"

cp "$BIN_PATH/$EXECUTABLE_PRODUCT" "$APP_DIR/Contents/MacOS/$APP_NAME"

# SwiftPM's generated Bundle.module accessor checks several candidate locations, including
# Bundle.main.resourceURL — which, now that we're running inside a REAL .app, correctly resolves
# to Contents/Resources/. Deliberately NOT placed in Contents/MacOS/: codesign's bundle-aware
# signing treats that directory as "the executable's own bundle" and chokes the moment it finds
# any other ".bundle"-suffixed directory sitting next to the executable there ("bundle format
# unrecognized"), even when asked to sign only the executable file itself. Contents/Resources/ is
# the standard, expected location for exactly this kind of accompanying data.
for bundle in "$BIN_PATH"/*.bundle; do
    [ -d "$bundle" ] && cp -R "$bundle" "$APP_DIR/Contents/Resources/"
done

cat > "$APP_DIR/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key>
    <string>${APP_NAME}</string>
    <key>CFBundleIdentifier</key>
    <string>${BUNDLE_ID}</string>
    <key>CFBundleName</key>
    <string>${APP_NAME}</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${APP_VERSION}</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSBluetoothAlwaysUsageDescription</key>
    <string>ble_probe connects to the Eyevue glasses over BLE to send/receive protocol test frames.</string>
    <key>NSLocationUsageDescription</key>
    <string>ble_probe needs Location Services to scan for and join the Eyevue glasses' temporary Wi-Fi access point — macOS requires this for any Wi-Fi scan/association API (CoreWLAN), even from a command-line tool.</string>
    <key>NSLocationWhenInUseUsageDescription</key>
    <string>ble_probe needs Location Services to scan for and join the Eyevue glasses' temporary Wi-Fi access point — macOS requires this for any Wi-Fi scan/association API (CoreWLAN), even from a command-line tool.</string>
</dict>
</plist>
PLIST

if [ "${E09_SKIP_SIGN:-0}" = "1" ]; then
    echo "E09_SKIP_SIGN=1: leaving the bundle unsigned here (the caller signs it)."
else
    # Sign with a real "Apple Development" identity if one is available (from Xcode's free personal
    # team) rather than ad-hoc (`--sign -`). This matters: ad-hoc signatures have been observed to
    # make System Settings' Location Services toggle silently bounce back to OFF right after being
    # turned on — TCC treats a real (even free, non-Distribution) developer signature far more
    # reliably than ad-hoc. Falls back to ad-hoc only if no such identity is found.
    DEV_IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null | grep -m1 'Apple Development:' | sed -E 's/^[[:space:]]*[0-9]+\)[[:space:]]+[A-F0-9]+[[:space:]]+"(.*)"$/\1/')"
    SIGN_IDENTITY="${DEV_IDENTITY:--}"
    if [ -n "$DEV_IDENTITY" ]; then
        echo "Signing with \"$DEV_IDENTITY\" (found via 'security find-identity')..."
    else
        echo "No 'Apple Development' identity found (security find-identity -v -p codesigning) — " \
             "falling back to ad-hoc signing. If Location Services keeps reverting to OFF for this " \
             "app, install a free personal team certificate via Xcode > Settings > Accounts and re-run " \
             "this script."
    fi

    # Sign ONLY the raw executable — not --deep, and not the resource bundle(s) or the outer .app
    # directory. SwiftPM's resource ".bundle" folders are plain data directories with no Info.plist,
    # and codesign's bundle-format auto-detection (triggered by the ".bundle" extension alone,
    # regardless of where it sits) fails hard on them ("bundle format unrecognized") the moment
    # codesign is asked to touch anything above the raw executable file. What actually matters for
    # TCC's process-identity/permission resolution is the running Mach-O binary having a valid
    # signature and macOS being able to walk up from its path to a real Info.plist — an aggregate
    # "sealed resources" signature on the whole .app is for distribution-time tamper verification,
    # not needed for a locally-run dev tool.
    #
    # --entitlements: declares com.apple.security.personal-information.location explicitly (see
    # BleProbe.entitlements) — not strictly required for a non-sandboxed app per Apple's docs, but
    # cheap to include and has been reported to matter in practice for personal-team-signed (free
    # Apple ID, no paid Developer Program) binaries specifically.
    codesign --force --sign "$SIGN_IDENTITY" "$APP_DIR/Contents/MacOS/$APP_NAME"

    # Clear the quarantine attribute Gatekeeper stamps on locally-built bundles — has also been
    # observed to interfere with TCC granting privacy permissions to a fresh local .app. Tolerate
    # failures on individual files inside bundled resources (broken symlinks in SwiftPM's resource
    # bundle, unrelated to the app itself).
    xattr -cr "$APP_DIR" 2>/dev/null || true

    # Register the bundle with LaunchServices explicitly. A .app that Finder/LaunchServices has never
    # "seen" (as is the case for one freshly assembled by a shell script rather than built/run through
    # Xcode or opened once in Finder) can fail to have its Info.plist correctly picked up for TCC
    # privacy prompts even when properly signed.
    LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
    if [ -x "$LSREGISTER" ]; then
        "$LSREGISTER" -f "$APP_DIR" || true
    fi
fi

echo ""
echo "Built ${APP_DIR}. Run it DIRECTLY from your terminal (NOT via 'open', which would detach"
echo "stdin/stdout and break the interactive tests):"
echo ""
echo "  ./${APP_DIR}/Contents/MacOS/${APP_NAME} --validate"
echo ""
echo "The first Wi-Fi-related test will trigger a Location Services permission prompt — accept it,"
echo "then re-run. If you ever need to reset it: tccutil reset All ${BUNDLE_ID}"
echo ""
echo "If Location Services shows \"${APP_NAME}\" but the toggle bounces back to OFF the moment you"
echo "turn it on: quit any running ${APP_NAME} process first, run 'tccutil reset All ${BUNDLE_ID}'"
echo "yourself in a real Terminal (needs your own auth, not scriptable from here), then retry"
echo "WITHOUT rebuilding in between (rebuilding changes the signature and invalidates the grant)."
