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
check native/Voice.swift native/SpeechModels.swift native/VoiceTests.swift
swiftc -target arm64-apple-macosx26.0 -warnings-as-errors -parse-as-library \
    -emit-module native/VisionTypes.swift native/SystemTools.swift native/ConversationStore.swift -o "$d/VisionTypes.swiftmodule"
echo "PASS VisionTypes module"
check native/VisionTypes.swift native/SystemTools.swift native/ConversationStore.swift native/VisionClient.swift native/VisionClientTests.swift
check native/VisionTypes.swift native/SystemTools.swift native/ConversationStore.swift native/HarnessClient.swift native/HarnessClientTests.swift
check native/VisionTypes.swift native/SystemTools.swift native/ConversationStore.swift native/StepTrace.swift native/ScreenDriver.swift native/ScreenInput.swift native/ScreenDriverTests.swift
check native/VisionTypes.swift native/SystemTools.swift native/ConversationStore.swift native/StepTrace.swift native/VisionLoop.swift native/VisionLoopTests.swift
check native/ToolTypes.swift native/SystemTools.swift native/ConversationStore.swift native/AppleTools.swift native/AppleToolsTests.swift
check native/ToolTypes.swift native/SystemTools.swift native/ConversationStore.swift native/AppleTools.swift native/MCPServer.swift native/MCPServerTests.swift
check native/VisionTypes.swift native/SystemTools.swift native/ConversationStore.swift native/ToolTypes.swift native/HarnessClient.swift native/HarnessAssistant.swift native/HarnessAssistantTests.swift
check native/Panel.swift native/DiveOrb.swift native/PandaAvatar.swift native/ActivityOverlay.swift native/Voice.swift native/SpeechModels.swift native/VisionTypes.swift native/VisionClient.swift native/HarnessClient.swift native/StepTrace.swift native/ScreenDriver.swift native/ScreenInput.swift native/VisionLoop.swift native/ToolTypes.swift native/SystemTools.swift native/ConversationStore.swift native/AppleTools.swift native/MCPServer.swift native/HarnessAssistant.swift native/MarkdownView.swift native/ToolCards.swift native/HarnessPicker.swift native/AssistantSession.swift native/LocalModelManager.swift native/Updater.swift native/ShortcutRecorder.swift native/RenderTests.swift
check native/VisionTypes.swift native/SystemTools.swift native/ConversationStore.swift native/LocalModelManager.swift native/LocalModelManagerTests.swift
check native/SystemTools.swift native/ConversationStore.swift native/SystemToolsTests.swift
check native/SystemTools.swift native/ConversationStore.swift native/ConversationStoreTests.swift
check native/Updater.swift native/UpdaterTests.swift
check native/ShortcutRecorder.swift native/ShortcutTests.swift
SKIP_MODELS=1 transcriber/test.sh
