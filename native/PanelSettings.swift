import AppKit
import SwiftUI

struct SettingField: ViewModifier {
    @Environment(\.colorSchemeContrast) private var contrast
    @FocusState private var focused: Bool

    func body(content: Content) -> some View {
        content.textFieldStyle(.plain).focused($focused)
            .padding(.horizontal, 12).frame(height: 32)
            .modifier(DiveGlass(shape: RoundedRectangle(cornerRadius: 10), fallback: DiveColor.raised))
            .overlay(RoundedRectangle(cornerRadius: 10)
                .strokeBorder(contrast == .increased ? DiveColor.secondary : DiveColor.line))
            .overlay {
                if focused {
                    RoundedRectangle(cornerRadius: 12).stroke(DiveColor.raised, lineWidth: 4).padding(-2)
                    RoundedRectangle(cornerRadius: 13).stroke(DiveColor.accent, lineWidth: 2).padding(-3)
                }
            }
    }
}

private struct UpdateSettings: View {
    @ObservedObject var updater: Updater

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Toggle("Install updates automatically", isOn: $updater.autoInstall)
                    .toggleStyle(.switch).controlSize(.small).foregroundStyle(DiveColor.ink)
                    .disabled(!updater.enabled)
                Spacer(minLength: 0)
                Button(updater.checking ? "Checking…" : "Check now") { updater.checkNow() }
                    .controlSize(.small).disabled(!updater.enabled || updater.checking)
            }
            Text(verbatim: updater.status).font(.system(size: 12)).foregroundStyle(DiveColor.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

enum SettingsTab: String, CaseIterable {
    case provider = "Provider", general = "General", voice = "Dictation", privacy = "Privacy", connections = "Connections"
    case routines = "Routines"
}

struct PanelSettings: View {
    @ObservedObject var state: Session
    @Environment(\.accessibilityReduceMotion) private var still

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Picker("Settings", selection: $state.settingsTab) {
                ForEach(SettingsTab.allCases, id: \.self) { tab in Text(tab.rawValue).tag(tab) }
            }
            .labelsHidden().pickerStyle(.segmented)
            .padding(.horizontal, 20).padding(.vertical, 14)
            Divider()
            if state.settingsTab == .routines {
                RoutinesView(scheduler: state.routines, draft: state.routineDraft)
            } else {
                settingsContent
            }
        }
        .font(.system(size: 13, weight: .medium))
        .clipShape(RoundedRectangle(cornerRadius: 20))
    }

    private var settingsContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                switch state.settingsTab {
                case .routines: EmptyView()
                case .provider:
                    ProviderSettings(state: state)
                case .general:
                    general
                case .voice:
                    DictateAnywhereSettings(controller: state.dictateAnywhere)
                    Divider()
                    DictationSettings(store: state.dictation)
                case .privacy:
                    privacy
                case .connections:
                    Text("Claude Desktop, Cursor and other MCP clients").font(.headline)
                    MCPPairingView(pairing: state.pairing)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 20).padding(.vertical, 16)
        }
        .id(state.settingsTab)
        .scrollBounceBehavior(.basedOnSize)
    }

    private var general: some View {
        Group {
            HStack {
                Text("Launch shortcut")
                Spacer()
                ShortcutRecorderField(shortcut: state.launchShortcut, onChange: state.changeShortcut)
            }
            Divider()
            VStack(alignment: .leading, spacing: 5) {
                Toggle("Show suggestions for the active app", isOn: $state.suggestionsEnabled)
                    .toggleStyle(.switch).controlSize(.small)
                Text("PandaDive checks the app, window title and whether text is selected on this Mac.")
                    .foregroundStyle(.secondary).font(.caption)
            }
            Divider()
            HStack {
                Text("Provider, permissions and demo")
                Spacer()
                Button("Reopen setup") {
                    state.setup.reopen()
                    state.toggleSettings(reduceMotion: still)
                }.disabled(state.editing || state.expanded)
                .help("Open setup from an empty request")
            }
            if let updater = state.updater {
                Divider()
                UpdateSettings(updater: updater)
            }
        }
        .buttonStyle(DiveButton())
    }

    private var privacy: some View {
        Group {
            VStack(alignment: .leading, spacing: 5) {
                Toggle("Share chats between modes", isOn: $state.shareChatsBetweenModes)
                    .toggleStyle(.switch).controlSize(.small)
                Text("When on, all modes can use Bambooed and Harness chats. Local chats stay in Local mode.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            ScreenPrivacyView()
            Text("Private windows affect screen captures and control. Direct tools can still access app data.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
