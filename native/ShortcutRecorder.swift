import AppKit
import Carbon.HIToolbox
import SwiftUI

/// The global launch hotkey, stored as Carbon key code + Carbon modifier mask.
struct LaunchShortcut: Codable, Equatable {
    var keyCode: UInt32
    var carbonModifiers: UInt32

    static let `default` = LaunchShortcut(keyCode: UInt32(kVK_Space), carbonModifiers: UInt32(controlKey | optionKey))
    static let fallback = LaunchShortcut(keyCode: UInt32(kVK_Space), carbonModifiers: UInt32(controlKey | optionKey | shiftKey))
    static let defaultsKey = "launchShortcut"

    struct Invalid: LocalizedError, Equatable {
        let message: String
        var errorDescription: String? { message }
    }

    var label: String {
        let m = Int(carbonModifiers)
        var s = ""
        if m & controlKey != 0 { s += "⌃" }
        if m & optionKey != 0 { s += "⌥" }
        if m & shiftKey != 0 { s += "⇧" }
        if m & cmdKey != 0 { s += "⌘" }
        return s + Self.keyName(Int(keyCode))
    }

    var isFunctionKey: Bool { Self.functionKeys[Int(keyCode)] != nil }

    func validate() -> Invalid? {
        let m = Int(carbonModifiers)
        let k = Int(keyCode)
        if k == kVK_Escape && m == 0 { return Invalid(message: "Esc alone can't be the launch shortcut.") }
        if m == cmdKey {
            switch k {
            case kVK_ANSI_Q: return Invalid(message: "⌘Q quits apps; pick another shortcut.")
            case kVK_ANSI_W: return Invalid(message: "⌘W closes windows; pick another shortcut.")
            case kVK_Tab: return Invalid(message: "⌘Tab switches apps; pick another shortcut.")
            case kVK_Space: return Invalid(message: "⌘Space opens Spotlight; pick another shortcut.")
            default: break
            }
        }
        if m & (cmdKey | controlKey | optionKey) == 0 && !isFunctionKey {
            return Invalid(message: "Add ⌘, ⌃ or ⌥ (only F-keys work alone).")
        }
        return nil
    }

    static func carbon(from flags: NSEvent.ModifierFlags) -> UInt32 {
        var m = 0
        if flags.contains(.control) { m |= controlKey }
        if flags.contains(.option) { m |= optionKey }
        if flags.contains(.shift) { m |= shiftKey }
        if flags.contains(.command) { m |= cmdKey }
        return UInt32(m)
    }

    static func load(_ defaults: UserDefaults = .standard) -> LaunchShortcut {
        guard let data = defaults.data(forKey: defaultsKey),
              let s = try? JSONDecoder().decode(LaunchShortcut.self, from: data),
              s.validate() == nil else { return .default }
        return s
    }

    func save(_ defaults: UserDefaults = .standard) {
        if self == .default { defaults.removeObject(forKey: Self.defaultsKey); return }
        if let data = try? JSONEncoder().encode(self) { defaults.set(data, forKey: Self.defaultsKey) }
    }

    private static let functionKeys: [Int: String] = [
        kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4", kVK_F5: "F5", kVK_F6: "F6",
        kVK_F7: "F7", kVK_F8: "F8", kVK_F9: "F9", kVK_F10: "F10", kVK_F11: "F11", kVK_F12: "F12",
        kVK_F13: "F13", kVK_F14: "F14", kVK_F15: "F15", kVK_F16: "F16", kVK_F17: "F17",
        kVK_F18: "F18", kVK_F19: "F19", kVK_F20: "F20",
    ]

    // ponytail: ANSI (US) layout table; switch to UCKeyTranslate if non-US labels matter.
    private static let named: [Int: String] = [
        kVK_Space: "Space", kVK_Return: "Return", kVK_Tab: "Tab", kVK_Escape: "Esc",
        kVK_Delete: "Delete", kVK_ForwardDelete: "⌦", kVK_LeftArrow: "←", kVK_RightArrow: "→",
        kVK_UpArrow: "↑", kVK_DownArrow: "↓", kVK_Home: "Home", kVK_End: "End",
        kVK_PageUp: "Page Up", kVK_PageDown: "Page Down",
        kVK_ANSI_A: "A", kVK_ANSI_B: "B", kVK_ANSI_C: "C", kVK_ANSI_D: "D", kVK_ANSI_E: "E",
        kVK_ANSI_F: "F", kVK_ANSI_G: "G", kVK_ANSI_H: "H", kVK_ANSI_I: "I", kVK_ANSI_J: "J",
        kVK_ANSI_K: "K", kVK_ANSI_L: "L", kVK_ANSI_M: "M", kVK_ANSI_N: "N", kVK_ANSI_O: "O",
        kVK_ANSI_P: "P", kVK_ANSI_Q: "Q", kVK_ANSI_R: "R", kVK_ANSI_S: "S", kVK_ANSI_T: "T",
        kVK_ANSI_U: "U", kVK_ANSI_V: "V", kVK_ANSI_W: "W", kVK_ANSI_X: "X", kVK_ANSI_Y: "Y",
        kVK_ANSI_Z: "Z", kVK_ANSI_0: "0", kVK_ANSI_1: "1", kVK_ANSI_2: "2", kVK_ANSI_3: "3",
        kVK_ANSI_4: "4", kVK_ANSI_5: "5", kVK_ANSI_6: "6", kVK_ANSI_7: "7", kVK_ANSI_8: "8",
        kVK_ANSI_9: "9", kVK_ANSI_Minus: "-", kVK_ANSI_Equal: "=", kVK_ANSI_LeftBracket: "[",
        kVK_ANSI_RightBracket: "]", kVK_ANSI_Semicolon: ";", kVK_ANSI_Quote: "'",
        kVK_ANSI_Comma: ",", kVK_ANSI_Period: ".", kVK_ANSI_Slash: "/", kVK_ANSI_Backslash: "\\",
        kVK_ANSI_Grave: "`",
    ]

    static func keyName(_ code: Int) -> String {
        functionKeys[code] ?? named[code] ?? "Key \(code)"
    }
}

/// Owns the single Carbon hotkey (signature 'PDKY', id 1) and swaps it safely.
final class HotKeyRegistrar {
    typealias Handle = AnyObject
    struct RegistrationFailed: LocalizedError {
        let shortcut: LaunchShortcut
        var errorDescription: String? { "\(shortcut.label) is used by another app or by macOS. Pick another shortcut." }
    }

    static let signature: OSType = 0x50444B59
    static let id: UInt32 = 1

    private final class CarbonRef { let ref: EventHotKeyRef; init(_ r: EventHotKeyRef) { ref = r } }

    private let register: (LaunchShortcut) -> Handle?
    private let unregister: (Handle) -> Void
    private var handle: Handle?
    private(set) var current: LaunchShortcut?

    init(register: @escaping (LaunchShortcut) -> Handle? = HotKeyRegistrar.carbonRegister,
         unregister: @escaping (Handle) -> Void = HotKeyRegistrar.carbonUnregister) {
        self.register = register
        self.unregister = unregister
    }

    /// Registers `s` first; only on success releases the old binding. Returns the new label.
    func apply(_ s: LaunchShortcut) -> Result<String, Error> {
        if let invalid = s.validate() { return .failure(invalid) }
        if s == current { return .success(s.label) }
        guard let new = register(s) else { return .failure(RegistrationFailed(shortcut: s)) }
        if let old = handle { unregister(old) }
        handle = new
        current = s
        return .success(s.label)
    }

    static func carbonRegister(_ s: LaunchShortcut) -> Handle? {
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(s.keyCode, s.carbonModifiers, EventHotKeyID(signature: signature, id: id),
                                         GetApplicationEventTarget(), 0, &ref)
        guard status == noErr, let ref else { return nil }
        return CarbonRef(ref)
    }

    static func carbonUnregister(_ h: Handle) {
        if let c = h as? CarbonRef { UnregisterEventHotKey(c.ref) }
    }
}

/// Click, then press a key combo. Esc cancels, Delete resets to the default.
struct ShortcutRecorderField: View {
    let shortcut: LaunchShortcut
    /// Return nil on success or a user-facing error (the caller applies + persists).
    let onChange: (LaunchShortcut) -> String?

    @State private var recording = false
    @State private var error: String?
    @State private var monitor: Any?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Button(action: toggle) {
                    Text(recording ? "Type shortcut…" : shortcut.label)
                        .monospaced()
                        .frame(minWidth: 110)
                }
                .buttonStyle(.bordered)
                .tint(recording ? .accentColor : nil)
                .accessibilityLabel("Launch shortcut")
                .accessibilityValue(recording ? "Recording, press the new shortcut" : shortcut.label)
                .accessibilityHint("Activate, then press a key combination. Escape cancels.")

                Button("Reset to \(LaunchShortcut.default.label)") { commit(.default) }
                    .buttonStyle(.borderless)
                    .disabled(shortcut == .default)
                    .accessibilityLabel("Reset launch shortcut to Control Option Space")
            }
            if let error {
                Text(error).font(.caption).foregroundStyle(.red)
                    .accessibilityLabel("Shortcut error: \(error)")
            }
        }
        .onDisappear(perform: stop)
    }

    private func toggle() { recording ? stop() : start() }

    private func start() {
        error = nil
        recording = true
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let mods = LaunchShortcut.carbon(from: event.modifierFlags)
            switch (Int(event.keyCode), mods) {
            case (kVK_Escape, 0): stop()
            case (kVK_Delete, 0), (kVK_ForwardDelete, 0): commit(.default)
            default: commit(LaunchShortcut(keyCode: UInt32(event.keyCode), carbonModifiers: mods))
            }
            return nil
        }
    }

    private func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        recording = false
    }

    private func commit(_ s: LaunchShortcut) {
        stop()
        error = s.validate()?.message ?? onChange(s)
    }
}
