import Foundation

@main enum SuggestionsTests {
    @MainActor static func main() async {
        var count = 0
        func check(_ condition: Bool, line: UInt = #line) {
            precondition(condition, "Failed check at line \(line)")
            count += 1
        }

        for (id, expected) in [
            ("com.apple.Safari", "Summarize this page"), ("com.google.Chrome", "Summarize this page"),
            ("com.apple.mail", "Draft a reply"), ("com.apple.Terminal", "Explain the last error"),
            ("com.apple.iCal", "What’s next today?"), ("com.apple.finder", "Summarize this folder"),
            ("com.apple.dt.Xcode", "Explain this code"), ("com.microsoft.VSCode", "Explain this code"),
            ("com.apple.Notes", "Summarize this note"), ("other", "What’s on my screen?")
        ] {
            check(Suggestions.chips(bundleID: id).first?.label == expected)
            let selected = Suggestions.chips(bundleID: id, selected: true, windowTitle: "Sample document")
            check(selected.count == 3 && selected.first?.label == "Explain selection")
            check(selected.allSatisfy { !$0.prompt.isEmpty && !$0.prompt.contains("Sample document") })
        }
        let mail = Suggestions.chips(bundleID: "com.apple.mail")
        check(!mail[0].submit && mail[1].label == "Turn this email into a plan")
        check(Suggestions.chips(bundleID: "other", category: "public.app-category.developer-tools").first?.label == "Explain this code")
        for id in ["com.apple.Passwords", "com.agilebits.onepassword7", "com.bitwarden.desktop",
                   "com.apple.keychainaccess", "org.keepassxc", "test.private", "com.dashlane.mac"] {
            check(Suggestions.chips(bundleID: id, selected: true).isEmpty)
        }
        for title in ["Private Browsing", "Incognito", "Sign in", "Bank account"] {
            check(Suggestions.chips(bundleID: "com.apple.Safari", windowTitle: title).isEmpty)
        }
        check(Suggestions.chips(bundleID: "other", category: "public.app-category.finance").isEmpty)
        let fast = await Suggestions.bounded { mail }
        check(fast == mail)
        let start = ContinuousClock.now
        let slow = await Suggestions.bounded {
            Thread.sleep(forTimeInterval: 0.15)
            return mail
        }
        let elapsed = start.duration(to: .now)
        check(slow == Suggestions.chips(bundleID: ""))
        check(elapsed < .milliseconds(50))

        let suite = "SuggestionsTests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        func setup(_ key: Bool = false, _ harness: Bool = false, _ history: Bool = false) -> OnboardingState {
            OnboardingState(hasSavedKey: key, hasHarness: harness, hasConversations: history, defaults: defaults)
        }
        for index in 0..<3 {
            defaults.removePersistentDomain(forName: suite)
            check(setup(index == 0, index == 1, index == 2).step == .done)
            check(setup().step == .done)
        }
        defaults.removePersistentDomain(forName: suite)
        let fresh = setup()
        check(fresh.step == .provider)
        fresh.advance()
        let resumed = setup(true)
        check(resumed.step == .permissions)
        resumed.advance()
        check(setup(true).step == .demo)
        resumed.advance()
        check(setup().step == .done)
        resumed.reopen()
        check(setup(true).step == .provider)
        for expected in [OnboardingState.Step.permissions, .demo, .done, .done] {
            resumed.skip()
            check(setup().step == expected)
        }
        _ = OnboardingCard(state: resumed, starterSteps: 7, connect: {}, chooseProvider: {}, tryPrompt: { _ in })
        _ = SuggestionRow(chips: mail) { _ in }
        print("PASS \(count) checks, timeout returned in \(elapsed)")
    }
}
