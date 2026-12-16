#!/bin/sh
# Reproducible local build. Supply an empty destination, or use the default dist.
set -eu
cd "$(dirname "$0")"
out=${1:-"$PWD/dist"}
app="$out/PandaDive.app"
if [ -e "$app" ] || [ -e "$out/PandaDive.dmg" ]; then
    echo 'Choose a fresh output folder, e.g. ./make-app.sh dist-next' >&2
    exit 1
fi
test "$(uname -m)" = arm64
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
c="$stage/PandaDive.app/Contents"
r="$c/Resources"
mkdir -p "$c/MacOS" "$r" "$stage/PandaDive.iconset"
cp native/Info.plist "$c/Info.plist"
cp -R native/Logos "$r/"
# One-click local model install: the setup script copies these into Application Support.
mkdir "$r/LocalModel"
cp setup-local-model.sh brain.py owl_lora.py local_vmodel.py owl_lora_metrics.json owl_lora.safetensors "$r/LocalModel/"
plutil -lint "$c/Info.plist"
swift native/Icon.swift "$stage/PandaDive.iconset"
iconutil -c icns "$stage/PandaDive.iconset" -o "$r/PandaDive.icns"
export MACOSX_DEPLOYMENT_TARGET=26.0
swiftc -target arm64-apple-macosx26.0 -O -warnings-as-errors -parse-as-library \
    native/PandaDive.swift native/Panel.swift native/DiveOrb.swift native/PandaAvatar.swift native/ActivityOverlay.swift native/Voice.swift native/VisionTypes.swift \
    native/VisionClient.swift native/HarnessClient.swift native/StepTrace.swift native/ScreenDriver.swift native/ScreenInput.swift native/VisionLoop.swift \
    native/ToolTypes.swift native/SystemTools.swift native/ConversationStore.swift native/AppleTools.swift native/MCPServer.swift native/HarnessAssistant.swift \
    native/MarkdownView.swift native/ToolCards.swift native/HarnessPicker.swift native/AssistantSession.swift native/LocalModelManager.swift native/Updater.swift native/ShortcutRecorder.swift \
    -o "$c/MacOS/PandaDive"
otool -L "$c/MacOS/PandaDive" > "$stage/libraries"
if grep -qi FoundationModels "$stage/libraries"; then
    echo 'Unexpected FoundationModels dependency in PandaDive' >&2
    exit 1
fi
xcrun vtool -show-build "$c/MacOS/PandaDive" | grep -Eq 'minos 26\.0$'
# A stable Developer ID designated requirement keeps TCC grants across updates (ad-hoc pins the cdhash).
# PANDADIVE_SIGN_IDENTITY overrides; '-' means ad-hoc. No hardened runtime: only notarization needs it.
if [ -n "${PANDADIVE_SIGN_IDENTITY:-}" ]; then
    identity=$PANDADIVE_SIGN_IDENTITY
else
    # First valid "Developer ID Application" identity, by SHA-1.
    identity=$(security find-identity -v -p codesigning | awk '/"Developer ID Application/ { print $2; exit }')
    if [ -z "$identity" ]; then
        echo "WARNING: no Developer ID Application identity found; signing ad-hoc. Privacy permissions will need re-granting after each update." >&2
        identity=-
    fi
fi
[ "$identity" = - ] || echo "Signing with $identity"
# A keychain access prompt can block codesign; give up after 120 s instead of hanging.
sign() {
    status=0
    perl -e 'alarm 120; exec @ARGV' codesign "$@" || status=$?
    if [ "$status" -eq 142 ]; then
        echo "codesign timed out: click 'Always Allow' on the keychain prompt for the signing key, then rebuild." >&2
        exit 1
    fi
    return "$status"
}
# The bundle has no nested code (single executable, no helpers or frameworks), so one signature covers it.
sign --force --sign "$identity" "$stage/PandaDive.app"
sign --verify --deep --strict --verbose=2 "$stage/PandaDive.app"
mkdir -p "$out"
ditto --noextattr --norsrc "$stage/PandaDive.app" "$app"
echo "Built $app"
./make-dmg.sh "$app" "$out/PandaDive.dmg"
# Ad-hoc signatures on a DMG add nothing; only sign with a real identity.
[ "$identity" = - ] || sign --force --sign "$identity" "$out/PandaDive.dmg"
