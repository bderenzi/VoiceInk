#!/bin/bash
# Builds "VoiceInk Local" (bundle id com.acompahealth.voiceink): the `acompa` branch of the bderenzi/VoiceInk
# fork, signed with the Acompa, Inc. Developer ID (team HUYCRD9366), notarized, stapled, and optionally
# installed to /Applications. Recipe copied from acompa-apps/apps/kettle/scripts/release.sh.
#
#   scripts/acompa-release.sh             -> build/acompa/notarized/VoiceInk Local.app (+ .zip in build/acompa/)
#   scripts/acompa-release.sh --install   -> also replaces /Applications/VoiceInk Local.app
#
# It never touches the official /Applications/VoiceInk.app (com.prakashjoshipax.VoiceInk).
#
# Needs Xcode signed in (Settings > Accounts) to an Apple ID in the Acompa team with Developer ID access.
# Signing and notarization both go through that account (-allowProvisioningUpdates): Apple's cloud-managed
# Developer ID certificate signs the export and Xcode uploads it to the notary service. No local Developer ID
# certificate and no notarytool profile are needed.
#
# The build has Sparkle switched off (no feed URL, updater never started; see ACOMPA_BUILD). Update it by
# rebasing the `acompa` branch on upstream and running this script again.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BUILD="$ROOT/build/acompa"
TEAM_ID="HUYCRD9366"
PRODUCT="VoiceInk Local"
BUNDLE_ID="com.acompahealth.voiceink"
OPTIONS="$ROOT/release/ExportOptions.acompa.plist"
WHISPER_FRAMEWORK="$HOME/VoiceInk-Dependencies/whisper.cpp/build-apple/whisper.xcframework"
INSTALL=0
[ "${1:-}" = "--install" ] && INSTALL=1

log() { printf '\n==> %s\n' "$*"; }
fail() { printf 'error: %s\n' "$*" >&2; exit 1; }

if [ -z "${DEVELOPER_DIR:-}" ] && [ -d /Applications/Xcode-27.2.0.app ]; then
    export DEVELOPER_DIR=/Applications/Xcode-27.2.0.app/Contents/Developer
fi

grep -q "PRODUCT_BUNDLE_IDENTIFIER = $BUNDLE_ID;" "$ROOT/VoiceInk.xcodeproj/project.pbxproj" \
    || fail "project.pbxproj does not set $BUNDLE_ID (wrong branch? use 'acompa')"
grep -q "<string>$TEAM_ID</string>" "$OPTIONS" || fail "$OPTIONS does not name team $TEAM_ID"

# whisper.cpp's build-xcframework.sh needs cmake; borrow one from uv's cache instead of installing it.
if [ ! -d "$WHISPER_FRAMEWORK" ]; then
    if ! command -v cmake >/dev/null; then
        CMAKE_BIN="$(uvx --from cmake python -c 'import cmake; print(cmake.CMAKE_BIN_DIR)')"
        export PATH="$CMAKE_BIN:$PATH"
    fi
    log "Building whisper.xcframework"
    make -C "$ROOT" whisper
fi

# 1. Archive -------------------------------------------------------------------------------------------------------
log "Archiving Release (this takes a few minutes)"
ARCHIVE="$BUILD/$PRODUCT.xcarchive"
rm -rf "$ARCHIVE" "$BUILD/upload" "$BUILD/notarized"
mkdir -p "$BUILD"
xcodebuild -project "$ROOT/VoiceInk.xcodeproj" -scheme VoiceInk -configuration Release \
    -destination 'generic/platform=macOS' -derivedDataPath "$BUILD/DerivedData" -archivePath "$ARCHIVE" \
    -skipPackagePluginValidation -skipMacroValidation \
    -allowProvisioningUpdates -quiet archive

# 2. Developer ID signing and notarization through Xcode's account ------------------------------------------------
log "Signing with Developer ID ($TEAM_ID) and uploading to Apple's notary service"
xcodebuild -exportArchive -archivePath "$ARCHIVE" -exportOptionsPlist "$OPTIONS" -exportPath "$BUILD/upload" \
    -allowProvisioningUpdates -quiet

log "Waiting for notarization (usually a few minutes)"
NOTARIZED="$BUILD/notarized"
for i in $(seq 1 90); do
    if xcodebuild -exportNotarizedApp -archivePath "$ARCHIVE" -exportPath "$NOTARIZED" \
        -allowProvisioningUpdates -quiet >"$BUILD/notarize-poll.log" 2>&1; then
        break
    fi
    if grep -Eqi 'rejected|invalid' "$BUILD/notarize-poll.log"; then
        cat "$BUILD/notarize-poll.log" >&2
        fail "Apple rejected the upload. See Xcode > Organizer > Archives > $PRODUCT > Show Status Log."
    fi
    [ "$i" -lt 90 ] || { cat "$BUILD/notarize-poll.log" >&2; fail "notarization did not finish in 30 minutes"; }
    sleep 20
done

APP="$NOTARIZED/$PRODUCT.app"
[ -d "$APP" ] || fail "the notarized export has no $PRODUCT.app"

# 3. Check the result ----------------------------------------------------------------------------------------------
log "Checking the signature, the ticket, Gatekeeper and the update feed"
codesign --verify --strict --deep "$APP"
info="$(codesign -dvv "$APP" 2>&1)"
[ "$(sed -n 's/^TeamIdentifier=//p' <<<"$info")" = "$TEAM_ID" ] || fail "app is not signed by team $TEAM_ID"
grep -q '^Authority=Developer ID Application:' <<<"$info" || fail "app is not signed with Developer ID"
[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$APP/Contents/Info.plist")" = "$BUNDLE_ID" ] \
    || fail "bundle id is not $BUNDLE_ID"
if /usr/libexec/PlistBuddy -c 'Print :SUFeedURL' "$APP/Contents/Info.plist" >/dev/null 2>&1; then
    fail "the app still has a Sparkle SUFeedURL; it could update itself to the official VoiceInk"
fi
xcrun stapler validate "$APP"
spctl --assess --type execute --verbose=2 "$APP"

VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")"
BUILDNUM="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$APP/Contents/Info.plist")"
ZIP="$BUILD/VoiceInk-Local-$VERSION.zip"
rm -f "$ZIP"
ditto -c -k --keepParent "$APP" "$ZIP"

# 4. Install -------------------------------------------------------------------------------------------------------
if [ "$INSTALL" = 1 ]; then
    log "Installing to /Applications/$PRODUCT.app"
    osascript -e "tell application id \"$BUNDLE_ID\" to quit" >/dev/null 2>&1 || true
    rm -rf "/Applications/$PRODUCT.app"
    ditto "$APP" "/Applications/$PRODUCT.app"
fi

log "Done: $PRODUCT $VERSION ($BUILDNUM), $BUNDLE_ID, Developer ID, notarized, team $TEAM_ID"
echo "  $APP"
echo "  $ZIP"
