#!/bin/bash
# voiceink-update: keeps VoiceInk Local (com.acompahealth.voiceink) current with upstream VoiceInk, on jiko.
# Runs as the studioctl job `voiceink-update` (jiko/studio.yaml, daily 04:00). It needs nobody to watch it.
#
#  1. Fetches upstream tags. The newest release tag (vX.Y) is the base.
#  2. Nothing to do when `acompa` already contains that tag, was built last time, and that build is installed.
#  3. Otherwise, in its own worktree, it rebases `custom-endpoint-live-preview` onto the tag and `acompa` onto
#     that. It runs the unit tests and the live-preview integration test against the speech service
#     (127.0.0.1:8120). Then it builds with scripts/acompa-release.sh --publish (Developer ID, notarized,
#     stapled, Sparkle appcast on svc:apps, so other Macs update themselves) and pushes both branches to
#     origin (bderenzi/VoiceInk) with --force-with-lease.
#  4. Installs into /Applications only while VoiceInk Local is not capturing the microphone. It waits up to
#     VOICEINK_INSTALL_WAIT (3 h) and relaunches the app (in the background) if it was running.
#
# Any failure (rebase conflict, test, notarization, push) installs nothing and keeps the old app. It writes
# ~/studio/status/voiceink-update.json (jiko.job-status/v1) with ok=false and no snapshot_time, so the dash
# and the menu bar show it red. Logs: `studioctl logs voiceink-update`.
#
# Env: VOICEINK_REPO (default ~/src/personal/VoiceInk), VOICEINK_UPDATE_FORCE=1 (rebuild even when up to
# date), VOICEINK_INSTALL_WAIT (seconds), JIKO_STATUS_DIR.
set -uo pipefail

REPO="${VOICEINK_REPO:-$HOME/src/personal/VoiceInk}"
STATE_DIR="$HOME/studio/data/voiceink-update"
WT="$STATE_DIR/worktree"
STATE="$STATE_DIR/state.json"
STAGED="$STATE_DIR/staged/VoiceInk Local.app"   # last good notarized build, kept until installed
STATUS_DIR="${JIKO_STATUS_DIR:-$HOME/studio/status}"
STATUS="$STATUS_DIR/voiceink-update.json"
APP="/Applications/VoiceInk Local.app"
BUNDLE_ID="com.acompahealth.voiceink"
PREVIEW="custom-endpoint-live-preview"
OURS="acompa"
SPEECH="http://127.0.0.1:8120"
FORCE="${VOICEINK_UPDATE_FORCE:-0}"
INSTALL_WAIT="${VOICEINK_INSTALL_WAIT:-10800}"
HERE="$(cd "$(dirname "$0")" && pwd)"

export PATH="/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:$HOME/.local/bin"
[ -d /Applications/Xcode-27.2.0.app ] && export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode-27.2.0.app/Contents/Developer}"

mkdir -p "$STATE_DIR" "$STATUS_DIR"
STARTED="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
STATUS_WRITTEN=0
log() { printf '%s %s\n' "$(date '+%H:%M:%S')" "$*"; }

# write_status <exit code> <message>: jiko.job-status/v1. On success snapshot_time = now (the dash's
# freshness rule). On failure there is no snapshot_time, so the dash shows it down (red).
write_status() {
    STATUS_WRITTEN=1
    local code="$1" msg="$2" now
    now="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    jq -n --arg started "$STARTED" --arg finished "$now" --argjson code "$code" --arg msg "$msg" \
        --arg tag "${TAG:-}" --arg version "$(app_field "$APP" CFBundleShortVersionString)" \
        --arg build "$(app_field "$APP" CFBundleVersion)" '
        {schema: "jiko.job-status/v1", job: "voiceink-update", started_at: $started, finished_at: $finished,
         ok: ($code == 0), exit_code: $code, message: $msg, repo: "bderenzi/VoiceInk (acompa)",
         upstream_tag: $tag, installed_version: $version, installed_build: $build}
        + (if $code == 0 then {snapshot_time: $finished} else {} end)' >"$STATUS.tmp" && mv -f "$STATUS.tmp" "$STATUS"
}
fail() {
    log "FAILED: $*"
    write_status 1 "$*"
    exit 1
}
trap 'rc=$?; [ "$STATUS_WRITTEN" = 1 ] || [ "$rc" = 0 ] || write_status "$rc" "exited $rc before finishing; see studioctl logs voiceink-update"' EXIT

app_field() { /usr/libexec/PlistBuddy -c "Print :$2" "$1/Contents/Info.plist" 2>/dev/null || true; }
state_get() { [ -f "$STATE" ] && jq -r --arg k "$1" '.[$k] // empty' "$STATE" 2>/dev/null || true; }
state_set() {
    local tmp="$STATE.tmp"
    { [ -f "$STATE" ] && cat "$STATE" || echo '{}'; } | jq "$@" >"$tmp" && mv -f "$tmp" "$STATE"
}
g() { git -C "$REPO" "$@"; }

# Which commit is the real tip of <branch>: the local branch or origin's? A job that pushed but could not
# move the local branch leaves the local one at the pre-rebase sha (recorded as from_<branch>).
source_of() {
    local b="$1" loc org
    loc="$(g rev-parse -q --verify "refs/heads/$b" || true)"
    org="$(g rev-parse -q --verify "refs/remotes/origin/$b" || true)"
    if [ -z "$loc" ]; then echo "$org"; return; fi
    if [ -z "$org" ] || [ "$loc" = "$org" ] || g merge-base --is-ancestor "$org" "$loc"; then echo "$loc"; return; fi
    if g merge-base --is-ancestor "$loc" "$org" || [ "$loc" = "$(state_get "from_$b")" ]; then echo "$org"; return; fi
    echo ""
}

# Moves local <branch> to <sha>: directly when no worktree has it checked out, else with `reset --keep` in that
# worktree when it is clean and still at <old>. Otherwise it leaves it alone (source_of copes next time).
move_local() {
    local b="$1" new="$2" old="$3" wt
    wt="$(g worktree list --porcelain | awk -v ref="refs/heads/$b" '/^worktree /{w=substr($0,10)} $0=="branch "ref{print w}')"
    if [ -z "$wt" ]; then
        g branch -f "$b" "$new" >/dev/null && return
    elif [ -z "$(git -C "$wt" status --porcelain --untracked-files=no)" ] && [ "$(git -C "$wt" rev-parse HEAD)" = "$old" ]; then
        git -C "$wt" reset -q --keep "$new" && return
    fi
    log "note: local $b not moved (checked out with changes in $wt); origin/$b is the new tip"
}

# Builds this script's helper once (and again whenever its source changes).
mic_in_use() {
    local bin="$STATE_DIR/mic-in-use" src="$HERE/mic-in-use.swift" sum
    sum="$(shasum "$src" | cut -d' ' -f1)"
    if [ ! -x "$bin" ] || [ "$(cat "$bin.sha" 2>/dev/null)" != "$sum" ]; then
        xcrun swiftc -O -o "$bin" "$src" >/dev/null 2>&1 || { log "cannot build mic-in-use; assuming busy"; return 0; }
        echo "$sum" >"$bin.sha"
    fi
    "$bin" "$@" >/dev/null
}

# install_staged: replaces /Applications/VoiceInk Local.app with the staged build, never mid-recording.
install_staged() {
    local pid waited=0 was_running=0
    while :; do
        pid="$(pgrep -f "$APP/Contents/MacOS/VoiceInk Local" | head -n 1 || true)"
        [ -z "$pid" ] && break
        was_running=1
        if ! mic_in_use "$pid"; then
            sleep 15   # still idle 15 s later: not between two recordings or mid-transcription
            mic_in_use "$pid" || break
        fi
        [ "$waited" -lt "$INSTALL_WAIT" ] || return 1
        log "VoiceInk Local is recording; waiting"
        sleep 300
        waited=$((waited + 300))
    done
    if [ -n "$pid" ]; then
        osascript -e "tell application id \"$BUNDLE_ID\" to quit" >/dev/null 2>&1 || true
        for _ in $(seq 1 30); do kill -0 "$pid" 2>/dev/null || break; sleep 1; done
        kill -0 "$pid" 2>/dev/null && { log "VoiceInk Local did not quit"; return 1; }
    fi
    rm -rf "/Applications/.VoiceInk Local.app.new"
    ditto "$STAGED" "/Applications/.VoiceInk Local.app.new" || return 1
    rm -rf "$APP" && mv "/Applications/.VoiceInk Local.app.new" "$APP" || return 1
    [ "$was_running" = 1 ] && open -g "$APP"
    return 0
}

# 1. What is there to do? ------------------------------------------------------------------------------------------
log "fetching upstream and origin"
g fetch -q upstream --tags --prune || fail "git fetch upstream failed"
g fetch -q origin --prune || fail "git fetch origin failed"
TAG="$(g tag -l 'v[0-9]*' --sort=-v:refname | grep -E '^v[0-9]+(\.[0-9]+)*$' | head -n 1)"
[ -n "$TAG" ] || fail "no upstream release tag found"
P_SRC="$(source_of "$PREVIEW")"; [ -n "$P_SRC" ] || fail "$PREVIEW: local and origin have diverged; sort it out by hand"
O_SRC="$(source_of "$OURS")";    [ -n "$O_SRC" ] || fail "$OURS: local and origin have diverged; sort it out by hand"
g merge-base --is-ancestor "$P_SRC" "$O_SRC" || fail "$OURS does not contain $PREVIEW; rebase it by hand once"

BUILT_SHA="$(state_get built_sha)"
BUILT_BUILD="$(state_get built_build)"
INSTALLED_BUILD="$(app_field "$APP" CFBundleVersion)"
NEEDS_REBASE=0
g merge-base --is-ancestor "$TAG" "$O_SRC" || NEEDS_REBASE=1
log "upstream $TAG; $OURS ${O_SRC:0:12}; last built ${BUILT_SHA:0:12} ($BUILT_BUILD); installed ${INSTALLED_BUILD:-none}"

if [ "$NEEDS_REBASE" = 0 ] && [ "$O_SRC" = "$BUILT_SHA" ] && [ "$FORCE" != 1 ]; then
    if [ -n "$BUILT_BUILD" ] && [ "$INSTALLED_BUILD" != "$BUILT_BUILD" ] && [ -d "$STAGED" ]; then
        log "installing the staged build $BUILT_BUILD"
        install_staged || fail "built $BUILT_BUILD but could not install it yet (VoiceInk Local busy or would not quit)"
        write_status 0 "installed $BUILT_BUILD (upstream $TAG)"
        exit 0
    fi
    write_status 0 "up to date: upstream $TAG, build ${INSTALLED_BUILD:-?}"
    log "up to date"
    exit 0
fi

# 2. Rebase in our own worktree --------------------------------------------------------------------------------------
if [ ! -d "$WT/.git" ] && [ ! -f "$WT/.git" ]; then
    rm -rf "$WT"
    g worktree add -q --detach "$WT" "$O_SRC" || fail "git worktree add failed"
fi
w() { git -C "$WT" "$@"; }
w rebase --abort >/dev/null 2>&1 || true
w reset -q --hard && w clean -q -fdx -e build/ || fail "cannot clean the worktree"

w checkout -q --detach "$P_SRC" || fail "checkout $PREVIEW failed"
if ! w merge-base --is-ancestor "$TAG" HEAD; then
    log "rebasing $PREVIEW onto $TAG"
    w rebase -q "$TAG" >/dev/null 2>&1 || { w rebase --abort; fail "rebase of $PREVIEW onto $TAG has conflicts; nothing installed"; }
fi
P_NEW="$(w rev-parse HEAD)"
w checkout -q --detach "$O_SRC" || fail "checkout $OURS failed"
if [ "$P_NEW" != "$P_SRC" ]; then
    log "rebasing $OURS onto the new $PREVIEW"
    w rebase -q --onto "$P_NEW" "$P_SRC" >/dev/null 2>&1 || { w rebase --abort; fail "rebase of $OURS onto $TAG has conflicts; nothing installed"; }
fi
O_NEW="$(w rev-parse HEAD)"
log "$PREVIEW ${P_NEW:0:12}, $OURS ${O_NEW:0:12}"

# 3. Tests -----------------------------------------------------------------------------------------------------------
curl -fsS -m 5 "$SPEECH/health" >/dev/null || fail "speech service ($SPEECH) is down, so the live-preview test cannot run; nothing installed"
TEST_WAV="$STATE_DIR/preview-test.wav"
[ -s "$TEST_WAV" ] || say -v Samantha -o "$TEST_WAV" --data-format=LEI16@16000 \
    "$(for i in 1 2 3 4 5 6 7 8; do echo "This is sentence number $i of a longer dictation test, which checks that the whole file is decoded without dropping any words along the way."; done)"
log "running unit tests"
TEST_LOG="$STATE_DIR/test.log"
# The test host "VoiceInk Dev.app" is signed with the Acompa Apple Development identity (team HUYCRD9366), not
# ad hoc: an ad-hoc signature changes every build, so macOS would forget its Accessibility/mic grants and prompt.
( cd "$WT" && TEST_RUNNER_VOICEINK_PREVIEW_TEST_URL="$SPEECH/v1/audio/transcriptions" TEST_RUNNER_VOICEINK_PREVIEW_TEST_WAV="$TEST_WAV" \
    xcodebuild test -project VoiceInk.xcodeproj -scheme VoiceInk -configuration Debug -destination platform=macOS \
    -derivedDataPath "$STATE_DIR/test-dd" -skipPackagePluginValidation -skipMacroValidation \
    CODE_SIGN_IDENTITY="Apple Development" CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM=HUYCRD9366 PROVISIONING_PROFILE_SPECIFIER= \
    CODE_SIGN_ENTITLEMENTS="$WT/VoiceInk/VoiceInk.local.entitlements" -only-testing:VoiceInkTests ) >"$TEST_LOG" 2>&1 \
    || fail "tests failed on $TAG (log: $TEST_LOG); nothing installed"
grep -q "previewStreamsPartialsFromRealServer()' passed" "$TEST_LOG" || fail "the live-preview integration test did not run (log: $TEST_LOG)"
log "tests passed ($(grep -c 'Test case .* passed' "$TEST_LOG"))"

# 4. Build, notarize, publish ----------------------------------------------------------------------------------------
log "building, notarizing and publishing"
REL_LOG="$STATE_DIR/release.log"
( cd "$WT" && scripts/acompa-release.sh --publish ) >"$REL_LOG" 2>&1 || fail "release failed: $(grep -m1 '^error:' "$REL_LOG" || tail -n 1 "$REL_LOG") (log: $REL_LOG); nothing installed"
NEW_APP="$WT/build/acompa/notarized/VoiceInk Local.app"
NEW_BUILD="$(app_field "$NEW_APP" CFBundleVersion)"
rm -rf "$STAGED" && mkdir -p "$(dirname "$STAGED")" && ditto "$NEW_APP" "$STAGED" || fail "cannot stage the new build"
state_set --arg sha "$O_NEW" --arg build "$NEW_BUILD" --arg tag "$TAG" '.built_sha=$sha | .built_build=$build | .built_tag=$tag'
log "published $NEW_BUILD"

# 5. Push the rebased branches (our own branches only; lease on what we started from) ------------------------------
push_branch() {
    local b="$1" new="$2" src="$3" org
    org="$(g rev-parse -q --verify "refs/remotes/origin/$b" || true)"
    [ "$new" = "$org" ] && return 0
    g push -q --force-with-lease="$b:$org" origin "$new:refs/heads/$b" || return 1
    state_set --arg k "from_$b" --arg v "$src" '.[$k]=$v'
    move_local "$b" "$new" "$src"
}
push_branch "$PREVIEW" "$P_NEW" "$P_SRC" || fail "built $NEW_BUILD but pushing $PREVIEW to origin failed (someone else pushed?)"
push_branch "$OURS" "$O_NEW" "$O_SRC" || fail "built $NEW_BUILD but pushing $OURS to origin failed (someone else pushed?)"
state_set --arg sha "$O_NEW" '.built_sha=$sha'

# 6. Install on jiko -------------------------------------------------------------------------------------------------
log "installing on jiko"
install_staged || fail "built and published $NEW_BUILD but VoiceInk Local stayed busy; install retried next run"
write_status 0 "updated to $(app_field "$APP" CFBundleShortVersionString) ($NEW_BUILD) on upstream $TAG; published to svc:apps"
log "done: $NEW_BUILD"
