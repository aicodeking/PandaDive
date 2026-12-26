#!/bin/sh
set -eu
cd "$(dirname "$0")"
d=$(mktemp -d)
trap 'rm -rf "$d"' EXIT
export MACOSX_DEPLOYMENT_TARGET=26.0
check() {
    swiftc -target arm64-apple-macosx26.0 -warnings-as-errors -parse-as-library "$@" -o "$d/check"
    "$d/check"
}
. ./native/app-sources.sh
check $speech native/VoiceTests.swift
check $dictation native/DictateAnywhereTests.swift
swiftc -target arm64-apple-macosx26.0 -warnings-as-errors -parse-as-library \
    -emit-module $vision -o "$d/VisionTypes.swiftmodule"
echo "PASS VisionTypes module"
check $vision native/VisionClient.swift native/StreamVisionClient.swift native/ProgramClient.swift \
    native/ProgramClientTests.swift native/VisionClientTests.swift
check $vision native/HarnessClient.swift native/HarnessClientTests.swift
check $vision $screen native/ScreenPrivacyView.swift native/ScreenDriverTests.swift
check $vision $screen $suggestions native/SuggestionsTests.swift
check $vision $routines native/RoutinesTests.swift
check $vision $screen native/ControlMap.swift native/ControlMapTests.swift
check $vision native/Recipes.swift native/RecipesTests.swift
check $vision $screen $reflex native/VisionClient.swift native/StreamVisionClient.swift native/ProgramClient.swift \
    native/VisionLoop.swift native/ProgramRunner.swift native/ProgramRunnerTests.swift native/VisionLoopTests.swift
check $vision native/ScreenPrivacy.swift $apple native/AppleToolsTests.swift
check $vision native/ScreenPrivacy.swift $mcp native/MCPServerTests.swift
mkdir "$d/privacy-home"
swiftc -target arm64-apple-macosx26.0 -warnings-as-errors -parse-as-library $vision $apple \
    native/ScreenPrivacy.swift native/VisionClient.swift native/PrivacyTests.swift -o "$d/privacy"
CFFIXED_USER_HOME="$d/privacy-home" "$d/privacy" "$(realpath "$d/privacy-home")"
check $vision native/ToolTypes.swift native/HarnessClient.swift native/HarnessAssistant.swift native/HarnessAssistantTests.swift
check $app_sources native/RenderTests.swift native/SessionTests.swift
check $vision native/LocalModelManager.swift native/LocalModelManagerTests.swift
check $system native/SystemToolsTests.swift
check $system native/ConversationStoreTests.swift
check native/Updater.swift native/UpdaterTests.swift
check native/ShortcutRecorder.swift native/ShortcutTests.swift
SKIP_MODELS=1 transcriber/test.sh
