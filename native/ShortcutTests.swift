import AppKit
import Carbon.HIToolbox

@main
@MainActor
struct ShortcutTests {
    static var checks = 0
    static func check(_ ok: Bool, _ msg: String, line: Int = #line) {
        checks += 1
        if !ok { print("FAIL line \(line): \(msg)"); exit(1) }
    }

    static func main() {
        let ctl = UInt32(controlKey), opt = UInt32(optionKey), sh = UInt32(shiftKey), cmd = UInt32(cmdKey)

        // Labels
        check(LaunchShortcut.default.label == "⌃⌥Space", LaunchShortcut.default.label)
        check(LaunchShortcut.fallback.label == "⌃⌥⇧Space", LaunchShortcut.fallback.label)
        check(LaunchShortcut(keyCode: UInt32(kVK_ANSI_K), carbonModifiers: cmd | sh | ctl | opt).label == "⌃⌥⇧⌘K", "order")
        check(LaunchShortcut(keyCode: UInt32(kVK_F5), carbonModifiers: 0).label == "F5", "F5")
        check(LaunchShortcut(keyCode: UInt32(kVK_Return), carbonModifiers: cmd).label == "⌘Return", "return")
        check(LaunchShortcut(keyCode: UInt32(kVK_UpArrow), carbonModifiers: opt).label == "⌥↑", "arrow")
        check(LaunchShortcut(keyCode: UInt32(kVK_ANSI_7), carbonModifiers: ctl).label == "⌃7", "digit")

        // Validation
        check(LaunchShortcut.default.validate() == nil, "default valid")
        check(LaunchShortcut(keyCode: UInt32(kVK_F13), carbonModifiers: 0).validate() == nil, "F13 alone ok")
        check(LaunchShortcut(keyCode: UInt32(kVK_ANSI_A), carbonModifiers: 0).validate() != nil, "A alone")
        check(LaunchShortcut(keyCode: UInt32(kVK_ANSI_A), carbonModifiers: sh).validate() != nil, "⇧A")
        check(LaunchShortcut(keyCode: UInt32(kVK_Escape), carbonModifiers: 0).validate()?.message.contains("Esc") == true, "esc")
        for (k, word) in [(kVK_ANSI_Q, "quits"), (kVK_ANSI_W, "closes"), (kVK_Tab, "switches"), (kVK_Space, "Spotlight")] {
            let e = LaunchShortcut(keyCode: UInt32(k), carbonModifiers: cmd).validate()
            check(e?.message.contains(word) == true, "⌘ reserved \(k)")
        }
        check(LaunchShortcut(keyCode: UInt32(kVK_Space), carbonModifiers: cmd | sh).validate() == nil, "⌘⇧Space ok")

        // Modifier conversion
        check(LaunchShortcut.carbon(from: [.control, .option]) == ctl | opt, "ctl opt")
        check(LaunchShortcut.carbon(from: [.command, .shift, .capsLock, .function]) == cmd | sh, "ignores others")
        check(LaunchShortcut.carbon(from: []) == 0, "none")

        // Codable + UserDefaults
        let s = LaunchShortcut(keyCode: UInt32(kVK_ANSI_J), carbonModifiers: cmd | opt)
        let decoded = try! JSONDecoder().decode(LaunchShortcut.self, from: JSONEncoder().encode(s))
        check(decoded == s, "codable")
        let d = UserDefaults(suiteName: "ShortcutTests-\(UUID())")!
        check(LaunchShortcut.load(d) == .default, "empty load")
        s.save(d)
        check(LaunchShortcut.load(d) == s, "save/load")
        d.set(Data("junk".utf8), forKey: LaunchShortcut.defaultsKey)
        check(LaunchShortcut.load(d) == .default, "junk load")
        check(LaunchShortcut.dictate.label == "⌃⌥D", "dictation default")
        check(LaunchShortcut.rewrite.label == "⌃⌥R", "rewrite default")
        s.save(d)
        LaunchShortcut.fallback.save(d, forKey: "other", fallback: .dictate)
        check(LaunchShortcut.load(d, forKey: "other", fallback: .dictate) == .fallback, "custom load")
        LaunchShortcut.dictate.save(d, forKey: "other", fallback: .dictate)
        check(d.data(forKey: "other") == nil && LaunchShortcut.load(d) == s, "reset leaves launch intact")
        d.set(Data("junk".utf8), forKey: "other")
        check(LaunchShortcut.load(d, forKey: "other", fallback: .rewrite) == .rewrite, "custom fallback")
        let field = ShortcutRecorderField(shortcut: s, resetTo: .rewrite, name: "Rewrite") { _ in nil }
        check(field.resetTo == .rewrite && field.name == "Rewrite", "custom field")
        check(ShortcutRecorderField(shortcut: s, onChange: { _ in nil }).resetTo == .default, "launch field")

        // Registrar: fake closures
        final class Tok { let s: LaunchShortcut; init(_ s: LaunchShortcut) { self.s = s } }
        var live: [LaunchShortcut] = []
        var failNext = false
        let r = HotKeyRegistrar(
            register: { s in if failNext { return nil }; live.append(s); return Tok(s) },
            unregister: { h in let t = h as! Tok; live.removeAll { $0 == t.s } })
        if case .success(let l) = r.apply(.default) { check(l == "⌃⌥Space", l) } else { check(false, "apply default") }
        check(live == [.default], "registered default")
        failNext = true
        if case .failure(let e) = r.apply(s) {
            check(e.localizedDescription.contains("another app"), e.localizedDescription)
        } else { check(false, "should fail") }
        check(live == [.default] && r.current == .default, "old kept on failure")
        failNext = false
        check((try? r.apply(s).get()) == s.label, "swap")
        check(live == [s] && r.current == s, "swapped")
        let bad = LaunchShortcut(keyCode: UInt32(kVK_ANSI_Q), carbonModifiers: cmd)
        check((try? r.apply(bad).get()) == nil && live == [s], "invalid rejected before register")

        print("PASS ShortcutTests (\(checks) checks)")
    }
}
