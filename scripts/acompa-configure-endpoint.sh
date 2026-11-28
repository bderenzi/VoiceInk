#!/bin/bash
# Points "VoiceInk Local" (com.acompahealth.voiceink) at the shared speech service: adds a custom
# transcription model "Jiko Parakeet" with live preview on, selects it, points every mode at it (creating
# a default "Dictation" mode when there is none) and marks onboarding as done (onboarding only offers
# in-process or paid cloud models). Quits the app first; safe to run again.
#
#   scripts/acompa-configure-endpoint.sh                                   # jiko: http://127.0.0.1:8120
#   scripts/acompa-configure-endpoint.sh https://stt.sawfish-sun.ts.net    # laptop, over the tailnet
#   ... --copy-shortcut   also copy the recording shortcut, recorder style and microphone choice from the
#                         official VoiceInk (quit the official app first, or both react to the hotkey)
#
# The speech server ignores the API key and model name, but VoiceInk requires both to be non-empty.
# The key is handed over through the LocalKeychain_ fallback that LOCAL_BUILD already reads: on first
# use the app moves it into its login Keychain item and deletes the defaults copy.
set -euo pipefail

COPY_SHORTCUT=0
BASE="http://127.0.0.1:8120"
for a in "$@"; do
    case "$a" in
        --copy-shortcut) COPY_SHORTCUT=1 ;;
        *) BASE="$a" ;;
    esac
done
BASE="${BASE%/}"
DOMAIN="com.acompahealth.voiceink"
OFFICIAL="com.prakashjoshipax.VoiceInk"
# Fixed ids so re-running updates the same model and mode instead of adding more.
MODEL_ID="5E1D0C7A-1A2B-4C3D-8E9F-0A1B2C3D4E5F"
MODE_ID="10000000-0000-0000-0000-000000000001"
NAME="jiko-parakeet"

read_data() { defaults export "$DOMAIN" - 2>/dev/null | plutil -extract "$1" raw -o - - 2>/dev/null || true; }

osascript -e "tell application id \"$DOMAIN\" to quit" >/dev/null 2>&1 || true
sleep 1

curl -fsS --max-time 5 "$BASE/health" >/dev/null || echo "warning: $BASE/health did not answer; configuring anyway" >&2

PY_MODELS='
import base64, json, sys
base, model_id, name, existing = sys.argv[1:5]
try:
    models = json.loads(base64.b64decode(existing)) if existing else []
except Exception:
    models = []
models = [m for m in models if m.get("id") != model_id and m.get("name") != name]
models.append({
    "id": model_id, "name": name, "displayName": "Jiko Parakeet",
    "description": "Shared speech service (Parakeet v3)",
    "apiEndpoint": base + "/v1/audio/transcriptions",
    "modelName": "parakeet-tdt-0.6b-v3", "isMultilingualModel": True,
    "supportedLanguages": {"auto": "Auto-detect", "en": "English"},
    "isLivePreviewEnabled": True,
})
print(json.dumps(models).encode().hex())
'
PY_MODES='
import base64, json, sys
key, mode_id, existing = sys.argv[1:4]
try:
    modes = json.loads(base64.b64decode(existing)) if existing else []
except Exception:
    modes = []
if not modes:
    modes = [{
        "id": mode_id, "name": "Dictation", "isEnabled": True, "isDefault": True,
        "icon": {"kind": "symbol", "value": "mic.fill"}, "outputMode": "paste",
        "isAIEnhancementEnabled": False, "isTextFormattingEnabled": True, "selectedLanguage": "auto",
        "useClipboardContext": False, "useSelectedTextContext": False, "useScreenCapture": False,
        "autoSendKey": "none",
    }]
for m in modes:
    m["selectedTranscriptionModelName"] = key
    m["isRealtimeTranscriptionEnabled"] = True
print(json.dumps(modes).encode().hex())
'

models_hex="$(python3 -I -c "$PY_MODELS" "$BASE" "$MODEL_ID" "$NAME" "$(read_data customCloudModels)")"
modes_hex="$(python3 -I -c "$PY_MODES" "Custom:$MODEL_ID" "$MODE_ID" "$(read_data modeConfigurationsV2)")"

defaults write "$DOMAIN" customCloudModels -data "$models_hex"
defaults write "$DOMAIN" CurrentTranscriptionModel "Custom:$MODEL_ID"
defaults write "$DOMAIN" "LocalKeychain_customModel_${MODEL_ID}_APIKey" -data "$(printf local | xxd -p)"
defaults write "$DOMAIN" modeConfigurationsV2 -data "$modes_hex"
defaults read "$DOMAIN" activeConfigurationId >/dev/null 2>&1 || defaults write "$DOMAIN" activeConfigurationId "$MODE_ID"
defaults write "$DOMAIN" hasCompletedOnboardingV2 -bool true

if [ "$COPY_SHORTCUT" = 1 ]; then
    for k in Shortcut_primaryRecording Shortcut_secondaryRecording_cleared secondaryRecordingShortcut RecorderType \
        audioInputMode prioritizedDevices selectedAudioDeviceUID selectedAudioDeviceModelUID lastUsedMicrophoneDeviceUID; do
        v="$(defaults export "$OFFICIAL" - 2>/dev/null | plutil -extract "$k" xml1 -o - - 2>/dev/null || true)"
        if [ -n "$v" ]; then defaults write "$DOMAIN" "$k" "$v"; fi
    done
    echo "copied shortcut, recorder and microphone settings from the official VoiceInk"
fi

echo "VoiceInk Local: 'Jiko Parakeet' -> $BASE/v1/audio/transcriptions (live preview on), selected in every mode"
