import AppKit
import SwiftUI

struct ProviderSettings: View {
    @ObservedObject var state: Session
    @Namespace private var selection
    @FocusState private var focusedProvider: VisionProviderMode?
    @Environment(\.colorSchemeContrast) private var contrast
    @AppStorage(ToolApproval.key) private var askBeforeTools = false
    private var local: Bool { state.settings.mode == .local }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            providerControls
            // Below the account controls, which must fit the sheet without scrolling.
            if state.settings.mode == .bambooed {
                Divider()
                ReflexSettingsView(state: state)
            }
        }
        .onAppear { focusedProvider = state.settings.mode }
        .onChange(of: state.focus) { focusedProvider = state.settings.mode }
    }

    var providerControls: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Text("Model provider").font(.headline)
                Spacer(minLength: 0)
                Button(state.newChatStarted ? "New chat started" : "New chat") { state.newChat() }
                    .controlSize(.small).disabled(state.running || state.newChatStarted)
                    .help("Archive this conversation and start fresh")
            }
            GlassEffectContainer {
                HStack(spacing: 0) {
                    provider(.bambooed, "Bambooed")
                    provider(.local, "Local Model")
                    provider(.harness, "CLI Harness")
                }
            }
            .padding(2)
            .background(DiveColor.ink.opacity(0.07), in: RoundedRectangle(cornerRadius: 10))
            .accessibilityElement(children: .contain).accessibilityLabel("Model provider")
            Text(verbatim: state.settings.mode.benefit).font(.system(size: 12))
                .foregroundStyle(DiveColor.secondary).fixedSize(horizontal: false, vertical: true)
            Toggle("Ask before running commands and changing files", isOn: $askBeforeTools)
                .toggleStyle(.switch).controlSize(.small).foregroundStyle(DiveColor.ink)
                .help("When off, shell, AppleScript and file edits run without asking.")
            if state.settings.mode == .harness {
                harnessControls
            } else {
                if local {
                    localControls
                } else {
                    serverControls
                    bambooedControls
                }
            }
        }
        .font(.system(size: 13, weight: .medium)).buttonStyle(DiveButton())
    }

    private func provider(_ mode: VisionProviderMode, _ title: String) -> some View {
        let selected = mode == state.settings.mode
        return Button { state.settings.mode = mode } label: {
            HStack(spacing: 5) {
                Text(title).minimumScaleFactor(0.8)
                if mode == .bambooed { BestTag(inverted: selected) }
            }
                .foregroundStyle(selected ? DiveColor.surface : DiveColor.ink)
                .frame(maxWidth: .infinity, minHeight: 32)
                .modifier(DiveGlass(shape: RoundedRectangle(cornerRadius: 8), interactive: true,
                                    active: selected, prominent: selected))
                .glassEffectID(selected ? "provider" : nil, in: selection)
        }
        .buttonStyle(DiveButton(kind: .plain))
        .focused($focusedProvider, equals: mode)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help(mode.benefit)
    }

    private var serverControls: some View {
        HStack(spacing: 8) {
            Text(local ? "Local URL" : "Bambooed URL").foregroundStyle(DiveColor.secondary)
            // A saved bearer token must never follow edits to the server address.
            TextField(local ? "Local URL" : "Bambooed URL",
                      text: local ? $state.settings.localURL : $state.settings.bambooedURL)
                .font(.system(size: 13, design: .monospaced)).modifier(SettingField())
                .disabled(!local && state.signedIn)
                .help(!local && state.signedIn ? "Sign out to change the server" : "Server URL")
            if local {
                Button("Test") { state.testLocal() }.disabled(state.checking)
            }
        }
    }

    private func harnessChoice(_ item: HarnessStatus) -> some View {
        let selected = item.kind == state.settings.harnessKind
        let outline = contrast == .increased ? DiveColor.secondary : DiveColor.line
        return Button { state.settings.harnessKind = item.kind } label: {
            HStack(spacing: 8) {
                Circle().strokeBorder(selected ? DiveColor.accent : DiveColor.secondary,
                                      lineWidth: selected ? 4 : 1.5).frame(width: 14, height: 14)
                Text(item.kind.shortLabel).foregroundStyle(DiveColor.ink)
                Spacer(minLength: 0)
                if item.installed {
                    Image(systemName: "checkmark").font(.system(size: 10, weight: .bold))
                }
            }
            .padding(.horizontal, 10).frame(height: 32)
            .modifier(DiveGlass(shape: RoundedRectangle(cornerRadius: 10),
                                tint: selected ? DiveColor.glassTint : nil, fallback: DiveColor.raised, interactive: true))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(selected ? DiveColor.accent : outline))
        }
        .buttonStyle(DiveButton(kind: .plain))
        .accessibilityLabel(item.kind.displayName)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityValue(item.installed ? "Installed" : "Not installed")
        .help(item.executablePath ?? "\(item.kind.displayName) is not installed")
    }

    @ViewBuilder private var harnessControls: some View {
        let kind = state.settings.harnessKind
        let path = state.harnessStatuses.first { $0.kind == kind }?.executablePath
        let location = path ?? "Install \(kind.displayName) (\(kind.executableName)) and reopen Settings."
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 132), spacing: 8)], spacing: 8) {
            ForEach(state.harnessStatuses, id: \.kind) { harnessChoice($0) }
        }
        Text(verbatim: location).lineLimit(1).truncationMode(.middle).help(location)
            .font(.system(size: 13, design: path == nil ? .default : .monospaced))
            .foregroundStyle(DiveColor.secondary).textSelection(.enabled)
        HStack(spacing: 8) {
            Text("Model").frame(width: 52, alignment: .leading).foregroundStyle(DiveColor.secondary)
            TextField(kind == .dsh ? "ACP profile default" : "Default harness model", text: $state.settings.harnessModel)
                .modifier(SettingField())
            Button("Test") { state.testHarness() }.disabled(state.checkingHarness || path == nil)
        }
        let hint = kind == .dsh ? "DSH uses the model configured in its ACP profile." :
            "Leave Model blank to use the harness default."
        status(state.checkingHarness ? "Checking \(kind.shortLabel)…" :
                state.harnessStatusText.isEmpty ? hint : state.harnessStatusText,
               connected: !state.harnessStatusText.isEmpty)
            .padding(.leading, 60)
    }

    private func status(_ message: String, connected: Bool = false) -> some View {
        let issue = !state.settingsError.isEmpty
        let text = issue ? state.settingsError : message
        return HStack(spacing: 7) {
            if state.checking || state.checkingHarness {
                ProgressView().controlSize(.mini)
            } else if issue || connected {
                Image(systemName: issue ? "exclamationmark.triangle" : "checkmark.circle.fill")
            }
            Text(verbatim: text).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
        }
        .font(.system(size: 13))
        .foregroundStyle(issue ? DiveColor.issue : connected ? DiveColor.accent : DiveColor.secondary)
    }

    @ViewBuilder private var localControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Local model · GUI-Owl 1.5 + owl_lora").font(.system(size: 13, weight: .semibold))
            LocalModelStatus(manager: state.localModel)
            Text("Command-line assistants have their own access to your files, including saved Local chats.")
                .font(.caption).foregroundStyle(DiveColor.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .modifier(DiveGlass(shape: RoundedRectangle(cornerRadius: 12), fallback: DiveColor.raised))
        DisclosureGroup("Advanced") {
            VStack(alignment: .leading, spacing: 8) {
                serverControls
                status(state.checking ? "Checking local model…" :
                        state.health.isEmpty ? "Point at another loopback server, or test this one." : state.health,
                       connected: !state.health.isEmpty)
            }.padding(.top, 6)
        }
        .foregroundStyle(DiveColor.secondary)
    }

    @ViewBuilder private var bambooedControls: some View {
        if state.signedIn {
            HStack {
                Label("Connected", systemImage: "checkmark.circle.fill").foregroundStyle(DiveColor.accent)
                Spacer()
                Button("Refresh") { state.refreshQuota() }.disabled(state.checking)
                Button("Sign out") { state.signOut() }
            }
            status(state.checking ? "Checking limits…" : state.quota?.summaryLine ?? "Checking limits…")
            if let count = state.quota?.starterStepsRemaining, count >= 0 {
                Text(count == 1 ? "1 free step left" : "\(count) free steps left").fontWeight(.semibold)
            }
        } else {
            HStack {
                Button(state.connecting ? "Cancel sign-in" : "Sign in with Bambooed") {
                    if state.connecting { state.cancelSignIn() } else { state.signIn() }
                }.buttonStyle(DiveButton(kind: .primary))
                if state.connecting {
                    Text("Continue in your browser…").foregroundStyle(DiveColor.secondary)
                } else if !state.settingsError.isEmpty {
                    status("")
                }
            }
            HStack {
                SecureField("Or paste API key", text: $state.apiKey).modifier(SettingField())
                    .onSubmit { state.saveKey(state.apiKey) }
                Button("Save") { state.saveKey(state.apiKey) }.disabled(state.apiKey.isEmpty)
            }.disabled(state.connecting)
        }
        Text("Plus 1,800/mo · Pro 6,000/mo · Studio 18,000/mo · API $0.015/step")
            .font(.system(size: 12.5)).foregroundStyle(DiveColor.secondary)
    }
}
