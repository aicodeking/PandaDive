import Foundation

// What the screen shows where a program's check failed, for the model's history. Everything here is untrusted screen text.

extension ReflexRules {
    /// Screen text as quoted data: it can't close its own quotes, and a card number never shows.
    @MainActor private static func quoted(_ text: String, limit: Int) -> String {
        guard !InputReview.containsCard(text) else { return "(hidden)" }
        return "“" + ControlText.clean(text, limit: limit).replacing("“", with: "'").replacing("”", with: "'") + "”"
    }

    /// What the screen shows where a check failed, in one line the server keeps whole. Nil when there is nothing to add.
    @MainActor static func seen(_ expect: StepExpectation, in map: ControlMap) -> String? {
        let text: String? = switch expect {
        case .appears(let target), .gone(let target), .focused(let target), .value(let target, _), .selected(let target, _):
            seen(target, in: map)
        case .window: "the window title is " + quoted(map.windowTitle, limit: 80)
        case .app: quoted(map.activeApp, limit: 60) + " is in front"
        case .page: map.page.map { "the page is " + quoted($0, limit: 100) }
        case .changed: nil
        }
        return text.map { "Seen instead: " + $0 }
    }

    @MainActor private static func seen(_ target: ControlTarget, in map: ControlMap) -> String {
        let match = map.find(target)
        if let control = match.control { return state(control) }
        if case .ambiguous(let count) = match { return "\(count) controls match" }
        let names = similar(target, in: map).map { "\($0.role) " + quoted($0.label, limit: 24) }
        return "not on screen" + (names.isEmpty ? "" : ", similar: " + names.joined(separator: ", "))
    }

    @MainActor private static func state(_ control: ScreenControl) -> String {
        var parts = ["\(control.role) " + quoted(control.label, limit: 40)]
        if control.secure {
            parts.append("contents hidden")
        } else if let value = control.value {
            // The same tests as the card guard, which also stops at numbers in a field it can't identify.
            let hide = InputReview.protects(.type(text: value, submit: false), label: control.label)
                || (control.label.isEmpty && value.contains(where: \.isNumber))
            parts.append(hide ? "contents hidden" : value.isEmpty ? "empty" : "holds " + quoted(value, limit: 40))
        }
        if control.role == "field" || control.focused { parts.append(control.focused ? "focused" : "not focused") }
        if let selected = control.selected { parts.append(selected ? "selected" : "not selected") }
        if !control.enabled { parts.append("greyed out") }
        return parts.joined(separator: ", ")
    }

    /// At most three: a label that shares a word first, then the same role.
    private static func similar(_ target: ControlTarget, in map: ControlMap) -> [ScreenControl] {
        func words(_ label: String) -> Set<Substring> {
            Set(ControlText.key(label).split { !$0.isLetter && !$0.isNumber }.filter { $0.count > 2 })
        }
        let wanted = words(target.label)
        let named = map.controls.filter { !$0.label.isEmpty }
        let alike = named.filter { !words($0.label).isDisjoint(with: wanted) }
        let sameRole = named.filter { $0.role == target.role && words($0.label).isDisjoint(with: wanted) }
        return Array((alike + sameRole).prefix(3))
    }
}
