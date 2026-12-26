import AppKit
import SwiftUI

// Non-modal so a second connection can still receive a busy error, the user can
// revoke access in Settings, and cancellation can close the outstanding prompt.
@MainActor
final class MCPApprovalPanel: NSObject, NSWindowDelegate {
    private var decision: CheckedContinuation<Bool, Never>?
    private let panel = NSPanel(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: false)

    static func ask(client: String, tool: String, arguments: String) async -> Bool {
        let prompt = MCPApprovalPanel()
        return await withTaskCancellationHandler {
            guard !Task.isCancelled else { return false }
            return await withCheckedContinuation { reply in
                prompt.decision = reply
                prompt.present(client, tool, arguments)
            }
        } onCancel: {
            Task { @MainActor in prompt.finish(false) }
        }
    }

    private func present(_ client: String, _ tool: String, _ arguments: String) {
        panel.title = "PandaDive · MCP approval"
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        panel.hidesOnDeactivate = false
        panel.level = .floating
        panel.contentView = NSHostingView(rootView: VStack(alignment: .leading, spacing: 12) {
            Text("Allow \(client) to use \(tool)?").font(.headline).fixedSize(horizontal: false, vertical: true)
            ScrollView {
                Text(verbatim: arguments).font(.system(.body, design: .monospaced))
                    .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            }.frame(height: 165)
            HStack {
                Spacer()
                Button("Deny") { [weak self] in self?.finish(false) }.keyboardShortcut(.cancelAction)
                Button("Allow once") { [weak self] in self?.finish(true) }
            }
        }.padding(20).frame(width: 490))
        panel.setContentSize(panel.contentView!.fittingSize)
        panel.center()
        NSApp.activate()
        panel.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) { finish(false) }

    private func finish(_ answer: Bool) {
        guard let decision else { return }
        self.decision = nil
        panel.orderOut(nil)
        decision.resume(returning: answer)
    }
}

private extension MCPGroup {
    var title: String {
        switch self {
        case .appleRead: "Read Apple apps, browser tab, screen and clipboard"
        case .appleChange: "Change Apple apps, open links and run Shortcuts"
        case .filesRead: "Read and search files"
        case .filesWrite: "Write and edit files"
        case .web: "Fetch web pages"
        case .shell: "Run shell commands"
        case .appleScript: "Run AppleScript"
        case .computerUse: "Control this Mac"
        }
    }
}

struct MCPPairingView: View {
    @ObservedObject var pairing = MCPPairing.shared
    @State private var kind = "Claude Desktop"
    @State private var customName = ""
    @State private var errorMessage: String?
    @State private var copied: String?
    private var name: String { kind == "Other" ? customName.trimmingCharacters(in: .whitespacesAndNewlines) : kind }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle("Share PandaDive tools over MCP", isOn: Binding(
                get: { pairing.running }, set: { value in perform { try pairing.setEnabled(value) } }
            )).toggleStyle(.switch)
            Text("Only pair clients you trust. Any app running as you on this Mac can use a paired client’s credentials. Changes always require approval.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if pairing.running {
                HStack {
                    Picker("Client", selection: $kind) {
                        ForEach(["Claude Desktop", "Cursor", "Claude Code", "Other"], id: \.self) { Text($0) }
                    }.frame(maxWidth: 190)
                    if kind == "Other" { TextField("Client name", text: $customName) }
                    Button("Add client") {
                        perform { try pairing.add(name: name); customName = "" }
                    }.disabled(name.isEmpty || name.count > 64 ||
                               pairing.clients.contains { $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame })
                }
            }
            ForEach(pairing.clients) { client in
                Divider()
                clientRow(client)
            }
            if !pairing.clients.isEmpty {
                Text("Paste the config into the client’s MCP settings. Reconnect after permission changes. Keep PandaDive open while using tools.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if let message = pairing.problem {
                Text(message).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
            if let message = errorMessage {
                Text(message).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func clientRow(_ client: MCPClient) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: client.name).fontWeight(.medium)
                    Text(client.lastUsed.map { "Last used \($0.formatted(date: .abbreviated, time: .shortened))" } ?? "Never used")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button(copied == client.id ? "Copied" : "Copy config") {
                    perform {
                        guard let path = Bundle.main.executablePath else { throw POSIXError(.ENOENT) }
                        let config = try client.configuration(executable: path)
                        NSPasteboard.general.clearContents()
                        guard NSPasteboard.general.setString(config, forType: .string) else { throw POSIXError(.EIO) }
                        copied = client.id
                    }
                }
                Button("Revoke", role: .destructive) { perform { try pairing.revoke(client.id) } }
            }
            DisclosureGroup("Permissions (\(client.groups.count))") {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(MCPGroup.allCases, id: \.self) { group in
                        Toggle(group.title, isOn: Binding(get: { client.groups.contains(group) }, set: { on in
                            var groups = client.groups
                            if on { groups.insert(group) } else { groups.remove(group) }
                            perform { try pairing.setGroups(groups, for: client.id) }
                        })).toggleStyle(.checkbox)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(.top, 4)
            }
        }.controlSize(.small)
    }

    private func perform(_ operation: () throws -> Void) {
        errorMessage = nil
        copied = nil
        do { try operation() }
        catch { errorMessage = "Could not update MCP settings. \(error.localizedDescription)" }
    }
}
