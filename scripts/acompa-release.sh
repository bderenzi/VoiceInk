#!/bin/bash
# Builds "VoiceInk Local" (bundle id com.acompahealth.voiceink): the `acompa` branch of the bderenzi/VoiceInk
# fork, signed with the Acompa, Inc. Developer ID (team HUYCRD9366), notarized and stapled. Recipe copied from
# acompa-apps/apps/kettle/scripts/release.sh.
#
#   scripts/acompa-release.sh              -> build/acompa/notarized/VoiceInk Local.app (+ .zip in build/acompa/)
#   scripts/acompa-release.sh --publish    -> also signs the zip for Sparkle and publishes it, with a new
#                                             appcast.xml, on jiko's apps service (svc:apps, /voiceink/)
#   scripts/acompa-release.sh --install    -> also replaces /Applications/VoiceInk Local.app (quits it first)
#
# It never touches the official /Applications/VoiceInk.app (com.prakashjoshipax.VoiceInk).
#
# Updates: other Macs update themselves with Sparkle from https://apps.sawfish-sun.ts.net/voiceink/appcast.xml.
# On jiko, jiko/voiceink-update.sh runs every day (studioctl job voiceink-update). It rebases on the newest
# upstream release, runs the tests, runs this script with --publish and installs the result itself.
#
# Build number: CFBundleVersion is <upstream build>.<UTC yyyymmddHHMM> (e.g. 227.202611281530). So every
# rebuild of the same upstream release is newer for Sparkle, and the next upstream release (228) is newer
# still. Set VOICEINK_BUILD_NUMBER to override it.
#
# Sparkle signing key: EdDSA, in the login keychain under account "voiceink-local" (generate_keys --account
# voiceink-local). Back it up to 1Password as studio/voiceink-sparkle. Without it no update can be published.
#
# Needs Xcode signed in (Settings > Accounts) to an Apple ID in the Acompa team with Developer ID access.
# Signing and notarization both go through that account (-allowProvisioningUpdates).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BUILD="$ROOT/build/acompa"
TEAM_ID="HUYCRD9366"
PRODUCT="VoiceInk Local"
BUNDLE_ID="com.acompahealth.voiceink"
OPTIONS="$ROOT/release/ExportOptions.acompa.plist"
WHISPER_FRAMEWORK="$HOME/VoiceInk-Dependencies/whisper.cpp/build-apple/whisper.xcframework"
FEED_URL="https://apps.sawfish-sun.ts.net/voiceink/appcast.xml"
DOWNLOAD_BASE="https://apps.sawfish-sun.ts.net/voiceink"
PUBLIC_ED_KEY="I2yb49MeHX/pUMWALxbtzhvNWZzVakTYdYVIzbpRTc4="
SPARKLE_ACCOUNT="voiceink-local"
APPS_DIR="${VOICEINK_APPS_DIR:-$HOME/studio/data/apps/voiceink}"
# A fixed copy of Sparkle's tools, so the keychain item's access list keeps matching the binary that reads it.
SPARKLE_BIN="${VOICEINK_SPARKLE_BIN:-$HOME/studio/data/voiceink-update/sparkle-bin}"
INSTALL=0
PUBLISH=0
for a in "$@"; do
    case "$a" in
        --install) INSTALL=1 ;;
        --publish) PUBLISH=1 ;;
        *) printf 'usage: %s [--publish] [--install]\n' "$0" >&2; exit 2 ;;
    esac
done

log() { printf '\n==> %s\n' "$*"; }
fail() { printf 'error: %s\n' "$*" >&2; exit 1; }

if [ -z "${DEVELOPER_DIR:-}" ] && [ -d /Applications/Xcode-27.2.0.app ]; then
    export DEVELOPER_DIR=/Applications/Xcode-27.2.0.app/Contents/Developer
fi

PBXPROJ="$ROOT/VoiceInk.xcodeproj/project.pbxproj"
grep -q "PRODUCT_BUNDLE_IDENTIFIER = $BUNDLE_ID;" "$PBXPROJ" || fail "project.pbxproj does not set $BUNDLE_ID (wrong branch? use 'acompa')"
grep -q "<string>$TEAM_ID</string>" "$OPTIONS" || fail "$OPTIONS does not name team $TEAM_ID"
if [ "$PUBLISH" = 1 ]; then
    [ -x "$SPARKLE_BIN/sign_update" ] || fail "no Sparkle sign_update in $SPARKLE_BIN"
    [ "$("$SPARKLE_BIN/generate_keys" --account "$SPARKLE_ACCOUNT" -p 2>/dev/null)" = "$PUBLIC_ED_KEY" ] \
        || fail "the login keychain has no Sparkle key '$SPARKLE_ACCOUNT' matching $PUBLIC_ED_KEY (restore studio/voiceink-sparkle from 1Password: generate_keys --account $SPARKLE_ACCOUNT -f <file>)"
fi

# The app target's Release block carries upstream's build number.
UPSTREAM_BUILD="$(awk '/E11473D92CBE0F0B00318EE4 \/\* Release \*\/ = \{/,/name = Release;/' "$PBXPROJ" \
    | sed -n 's/.*CURRENT_PROJECT_VERSION = \([0-9][0-9]*\);.*/\1/p' | head -n 1)"
[ -n "$UPSTREAM_BUILD" ] || fail "could not read CURRENT_PROJECT_VERSION of the app's Release config"
BUILD_NUMBER="${VOICEINK_BUILD_NUMBER:-$UPSTREAM_BUILD.$(date -u +%Y%m%d%H%M)}"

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
log "Archiving Release, build $BUILD_NUMBER (this takes a few minutes)"
ARCHIVE="$BUILD/$PRODUCT.xcarchive"
rm -rf "$ARCHIVE" "$BUILD/upload" "$BUILD/notarized"
mkdir -p "$BUILD"
xcodebuild -project "$ROOT/VoiceInk.xcodeproj" -scheme VoiceInk -configuration Release \
    -destination 'generic/platform=macOS' -derivedDataPath "$BUILD/DerivedData" -archivePath "$ARCHIVE" \
    -skipPackagePluginValidation -skipMacroValidation \
    -allowProvisioningUpdates -quiet CURRENT_PROJECT_VERSION="$BUILD_NUMBER" archive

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
plist() { /usr/libexec/PlistBuddy -c "Print :$1" "$APP/Contents/Info.plist" 2>/dev/null || true; }
codesign --verify --strict --deep "$APP"
info="$(codesign -dvv "$APP" 2>&1)"
[ "$(sed -n 's/^TeamIdentifier=//p' <<<"$info")" = "$TEAM_ID" ] || fail "app is not signed by team $TEAM_ID"
grep -q '^Authority=Developer ID Application:' <<<"$info" || fail "app is not signed with Developer ID"
[ "$(plist CFBundleIdentifier)" = "$BUNDLE_ID" ] || fail "bundle id is not $BUNDLE_ID"
# Sparkle must use our feed and key, never upstream's: those would replace this app with the official one.
[ "$(plist SUFeedURL)" = "$FEED_URL" ] || fail "SUFeedURL is '$(plist SUFeedURL)', not $FEED_URL"
[ "$(plist SUPublicEDKey)" = "$PUBLIC_ED_KEY" ] || fail "SUPublicEDKey is '$(plist SUPublicEDKey)', not ours"
xcrun stapler validate "$APP"
spctl --assess --type execute --verbose=2 "$APP"

VERSION="$(plist CFBundleShortVersionString)"
BUILDNUM="$(plist CFBundleVersion)"
[ "$BUILDNUM" = "$BUILD_NUMBER" ] || fail "CFBundleVersion is $BUILDNUM, expected $BUILD_NUMBER"
ZIPNAME="VoiceInk-Local-$VERSION-$BUILDNUM.zip"
ZIP="$BUILD/$ZIPNAME"
rm -f "$BUILD"/VoiceInk-Local-*.zip
ditto -c -k --keepParent "$APP" "$ZIP"

# 4. Publish for Sparkle -------------------------------------------------------------------------------------------
if [ "$PUBLISH" = 1 ]; then
    log "Publishing $ZIPNAME and appcast.xml to $APPS_DIR"
    # The keychain item trusts only generate_keys (it made the item). sign_update reading it directly would make
    # macOS show a keychain prompt, which a nightly job must never do. So generate_keys exports the key into a
    # private temporary folder, sign_update reads that file, and the folder is deleted at once.
    KEYDIR="$(umask 077; mktemp -d "${TMPDIR:-/tmp}/voiceink-sparkle.XXXXXX")"
    trap 'rm -rf "$KEYDIR"' EXIT
    "$SPARKLE_BIN/generate_keys" --account "$SPARKLE_ACCOUNT" -x "$KEYDIR/key" >/dev/null || fail "cannot export the Sparkle key"
    sig="$("$SPARKLE_BIN/sign_update" --ed-key-file "$KEYDIR/key" "$ZIP")" || { rm -rf "$KEYDIR"; fail "sign_update failed"; }
    rm -rf "$KEYDIR"
    ed="$(sed -n 's/.*sparkle:edSignature="\([^"]*\)".*/\1/p' <<<"$sig")"
    [ -n "$ed" ] || fail "sign_update printed no signature"
    len="$(stat -f %z "$ZIP")"
    minos="$(plist LSMinimumSystemVersion)"
    sha="$(git -C "$ROOT" rev-parse --short HEAD)"
    base="$(git -C "$ROOT" describe --tags --abbrev=0 2>/dev/null || echo unknown)"
    mkdir -p "$APPS_DIR"
    # Zip first, appcast last: a Mac never sees an appcast whose zip is missing.
    cp "$ZIP" "$APPS_DIR/.$ZIPNAME.tmp"
    mv -f "$APPS_DIR/.$ZIPNAME.tmp" "$APPS_DIR/$ZIPNAME"
    {
        echo '<?xml version="1.0" encoding="utf-8"?>'
        echo '<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">'
        echo '  <channel>'
        echo '    <title>VoiceInk Local</title>'
        echo '    <item>'
        echo "      <title>$VERSION ($BUILDNUM)</title>"
        echo "      <pubDate>$(LC_ALL=C date -u '+%a, %d %b %Y %H:%M:%S +0000')</pubDate>"
        echo "      <sparkle:version>$BUILDNUM</sparkle:version>"
        echo "      <sparkle:shortVersionString>$VERSION</sparkle:shortVersionString>"
        echo "      <sparkle:minimumSystemVersion>${minos:-15.0}</sparkle:minimumSystemVersion>"
        echo "      <description><![CDATA[<p>VoiceInk $VERSION (upstream $base) with live preview for the shared speech service. Build $sha.</p>]]></description>"
        echo "      <enclosure url=\"$DOWNLOAD_BASE/$ZIPNAME\" length=\"$len\" type=\"application/octet-stream\" sparkle:edSignature=\"$ed\"/>"
        echo '    </item>'
        echo '  </channel>'
        echo '</rss>'
    } >"$APPS_DIR/.appcast.xml.tmp"
    mv -f "$APPS_DIR/.appcast.xml.tmp" "$APPS_DIR/appcast.xml"
    # Keep the current zip and the one before it, so a Mac that is mid-download still finds its file.
    ls -t "$APPS_DIR"/VoiceInk-Local-*.zip 2>/dev/null | tail -n +3 | while read -r old; do rm -f "$old"; done
    curl -fsS -o /dev/null "http://127.0.0.1:8130/voiceink/appcast.xml" || fail "the apps service does not serve the appcast"
    curl -fsS -o /dev/null "http://127.0.0.1:8130/voiceink/$ZIPNAME" || fail "the apps service does not serve $ZIPNAME"
fi

# 5. Install -------------------------------------------------------------------------------------------------------
if [ "$INSTALL" = 1 ]; then
    log "Installing to /Applications/$PRODUCT.app"
    osascript -e "tell application id \"$BUNDLE_ID\" to quit" >/dev/null 2>&1 || true
    sleep 2
    rm -rf "/Applications/$PRODUCT.app"
    ditto "$APP" "/Applications/$PRODUCT.app"
fi

log "Done: $PRODUCT $VERSION ($BUILDNUM), $BUNDLE_ID, Developer ID, notarized, team $TEAM_ID"
echo "  $APP"
echo "  $ZIP"
echo "VERSION=$VERSION BUILD=$BUILDNUM"
