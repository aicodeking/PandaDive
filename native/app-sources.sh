# Shared by make-app.sh and test-native.sh. Source paths have no whitespace.
speech="native/Voice.swift native/SpeechModels.swift"
dictation="$speech native/ShortcutRecorder.swift native/DictateAnywhere.swift"
system="native/ToolFilePrivacy.swift native/SystemTools.swift native/ConversationStore.swift"
vision="native/VisionTypes.swift native/ReflexTypes.swift $system"
screen="native/StepTrace.swift native/ScreenPrivacy.swift native/ScreenDriver.swift native/ScreenInput.swift"
suggestions="native/Suggestions.swift native/Onboarding.swift"
routines="native/Routines.swift native/RoutinesView.swift"
apple="native/ToolTypes.swift native/AppleTools.swift native/BrowserTools.swift"
mcp="$apple native/MCPServer.swift native/MCPPairing.swift native/MCPPairingView.swift"
reflex="native/ControlMap.swift native/Recipes.swift native/ReflexSeen.swift"
app_sources="$dictation $vision $screen $suggestions $routines $mcp $reflex
    native/Panel.swift native/PanelSettings.swift native/ProviderSettings.swift native/DictationSettings.swift
    native/DiveOrb.swift native/PandaAvatar.swift native/ActivityOverlay.swift native/ScreenPrivacyView.swift
    native/VisionClient.swift native/StreamVisionClient.swift native/HarnessClient.swift native/VisionLoop.swift
    native/HarnessAssistant.swift native/MarkdownView.swift native/ToolCards.swift native/HarnessPicker.swift
    native/AssistantSession.swift native/LocalModelManager.swift native/Updater.swift
    native/ProgramClient.swift native/ProgramRunner.swift native/ReflexSettingsView.swift"
