import SwiftUI
import AppKit

@MainActor final class OnboardingState: ObservableObject {
    enum Step: String { case provider, permissions, demo, done }
    private static let key = "PandaDive.setupStep"
    private let defaults: UserDefaults
    var onChange: () -> Void = {}
    @Published private(set) var step: Step {
        didSet { defaults.set(step.rawValue, forKey: Self.key); onChange() }
    }

    init(hasSavedKey: Bool, hasHarness: Bool, hasConversations: Bool, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        // Check legacy installs once. Connecting during setup or reopening from
        // Settings must still let the user resume after a permissions relaunch.
        let existing = hasSavedKey || hasHarness || hasConversations
        let saved = defaults.string(forKey: Self.key).flatMap(Step.init(rawValue:))
        step = saved ?? (existing ? .done : .provider)
        if saved == nil { defaults.set(step.rawValue, forKey: Self.key) }
    }

    func reopen() { step = .provider }
    func advance() {
        switch step {
        case .provider: step = .permissions
        case .permissions: step = .demo
        case .demo, .done: step = .done
        }
    }
    func skip() { advance() }
}

struct OnboardingCard: View {
    @ObservedObject var state: OnboardingState
    var starterSteps: Int? = nil
    let connect: () -> Void
    let chooseProvider: () -> Void
    let tryPrompt: (String) -> Void
    var requestScreen: () -> Void = MacPermissions.requestScreen
    var requestAccessibility: () -> Void = MacPermissions.requestAccessibility
    @State private var screen = false
    @State private var accessibility = false

    private func permission(_ title: String, why: String, granted: Bool, pane: String,
                            request: @escaping () -> Void) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).fontWeight(.medium)
                Text(why).foregroundStyle(.secondary)
            }
            Spacer()
            if granted {
                Label("Allowed", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            } else {
                Button("Open Settings") {
                    request()
                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_" + pane) {
                        NSWorkspace.shared.open(url)
                    }
                }
                .accessibilityLabel("Open \(title) settings")
            }
        }
    }

    @ViewBuilder private var content: some View {
        switch state.step {
        case .provider:
            Text("1 of 3 · Choose a provider").font(.headline)
            Text("Your provider answers questions and handles tasks you send.")
            HStack {
                Button("Connect Bambooed") { state.advance(); connect() }.buttonStyle(.glassProminent)
                Button("Choose another provider") { state.advance(); chooseProvider() }
            }
        case .permissions:
            Text("2 of 3 · Allow screen tasks").font(.headline)
            VStack(spacing: 10) {
                permission("Screen Recording", why: "Lets PandaDive see the screen for visual tasks.",
                           granted: screen, pane: "ScreenCapture", request: requestScreen)
                permission("Accessibility", why: "Lets PandaDive click and type for you.",
                           granted: accessibility, pane: "Accessibility", request: requestAccessibility)
            }
            .task {
                while !Task.isCancelled {
                    screen = CGPreflightScreenCaptureAccess()
                    accessibility = AXIsProcessTrusted()
                    try? await Task.sleep(for: .seconds(1))
                }
            }
            Text("After changing permissions, quit and reopen PandaDive if prompted.").foregroundStyle(.secondary)
        case .demo:
            Text("3 of 3 · Try it").font(.headline)
            Text("Choose a window without sensitive information. Your provider may receive a screenshot.")
            Button("What’s on my screen?") {
                state.advance()
                tryPrompt("What’s on my screen? Describe it briefly without clicking, typing or changing anything.")
            }.buttonStyle(.glassProminent)
        case .done: EmptyView()
        }
    }

    var body: some View {
        if state.step != .done {
            VStack(alignment: .leading, spacing: 12) {
                content
                if let count = starterSteps, count >= 0 {
                    Text(count == 1 ? "1 free step left" : "\(count) free steps left").fontWeight(.medium)
                }
                HStack {
                    Button(state.step == .demo ? "Skip demo" : "Skip this step") { state.skip() }
                    Spacer()
                    if state.step == .permissions {
                        Button("Continue") { state.advance() }.buttonStyle(.glassProminent)
                    }
                }
            }
            .font(.system(size: 13)).buttonStyle(.glass).controlSize(.small)
            .fixedSize(horizontal: false, vertical: true).padding(16)
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 20))
        }
    }
}
