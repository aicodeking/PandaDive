import Foundation

enum TaskRoute: Equatable, Sendable {
    case googleSearch(URL), answer(String), launch(URL), browse(String, [WebStep]), locate(String)
    case document(String, String, Bool), compose(String), control(String?, [String]), unavailable(String)
}

@MainActor enum TaskRouter {
    private static let apps = ["Calculator", "Calendar", "Clock", "Dictionary", "Freeform", "Maps", "Music",
                               "Notes", "Photos", "Preview", "Reminders", "System Settings", "TextEdit", "Weather"]
    private static let invalid = [TaskRoute.unavailable("I couldn’t safely plan that. Please describe a smaller task or clarify the intended result.")]

    static func plan(_ input: String) async -> [TaskRoute] {
        await plan(input, planner: PromptPlanner.plan)
    }

    static func plan(_ input: String, planner: @MainActor (String) async throws -> [ProposedStep]) async -> [TaskRoute] {
        guard input.utf8.count <= 12000, clean(input, multiline: true) else {
            return [.unavailable("Use a nonempty request of up to 12,000 bytes without control keys.")]
        }
        do {
            try Task.checkCancellation()
            let proposals = try await planner(input)
            try Task.checkCancellation()
            guard (1...4).contains(proposals.count) else { return invalid }
            var routes = [TaskRoute]()
            for (index, step) in proposals.enumerated() {
                guard let route = validate(step, input: input) else { return invalid }
                switch route {
                case .locate where index != proposals.count - 1: return invalid
                case .unavailable: return [route]
                default: routes.append(route)
                }
            }
            try Task.checkCancellation()
            return routes
        } catch is CancellationError {
            return []
        } catch {
            if Task.isCancelled { return [] }
            return [.unavailable("Couldn’t plan locally. Check that Apple Intelligence is enabled and its on-device model is available, then try again.")]
        }
    }

    private static func validate(_ step: ProposedStep, input: String) -> TaskRoute? {
        switch step {
        case .answer: return .answer(input)
        case let .launch(name):
            guard let app = apps.first(where: { $0.lowercased() == name.lowercased() }) else { return nil }
            return .launch(URL(fileURLWithPath: "/System/Applications/\(app).app", isDirectory: true))
        case let .document(format, content, literal):
            guard Workbench.accepts(format: format, content: content, literal: literal) else { return nil }
            return .document(format, content, literal)
        case let .controls(name, labels):
            let app = name.isEmpty ? nil : name
            guard DesktopRun.accepts(app: app, labels: labels) else { return nil }
            return .control(app, labels)
        case let .compose(text):
            guard text.utf16.count <= 4096, clean(text, multiline: true),
                  !text.unicodeScalars.contains(where: { (0xF700...0xF8FF).contains($0.value) }),
                  text.allSatisfy({ String($0).utf16.count <= 16 }) else { return nil }
            return .compose(text)
        case let .locate(label):
            guard label.utf16.count <= 120, clean(label) else { return nil }
            return .locate(label)
        case let .clarify(reason):
            guard reason.utf16.count <= 500, clean(reason), !sensitive(reason) else { return nil }
            return .unavailable(reason)
        case let .search(query):
            let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
            guard query.utf16.count <= 500, clean(query), !sensitive(query), !sensitive(query.removingPercentEncoding ?? query),
                  !query.contains("://"),
                  let encoded = query.addingPercentEncoding(withAllowedCharacters: allowed),
                  let url = URL(string: "https://www.google.com/search?q=" + encoded, encodingInvalidCharacters: false)
            else { return nil }
            return .googleSearch(url)
        case let .research(address, steps):
            guard publicAddress(address), (1...8).contains(steps.count) else { return nil }
            var remaining = 500
            for (index, step) in steps.enumerated() {
                guard step.kind != .answer || index == steps.count - 1,
                      step.text.utf16.count <= remaining, readOnlyArgument(step.text) else { return nil }
                remaining -= step.text.utf16.count
            }
            return .browse(address, steps)
        }
    }

    private static func clean(_ value: String, multiline: Bool = false) -> Bool {
        !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        value.unicodeScalars.allSatisfy {
            (multiline && $0 == "\n") || (!CharacterSet.controlCharacters.contains($0) && !CharacterSet.newlines.contains($0))
        }
    }

    private static func sensitive(_ value: String) -> Bool {
        let normalized = value.precomposedStringWithCompatibilityMapping
            .replacingOccurrences(of: "+", with: " ")
        return normalized.range(of: #"(?i)@|(?<![a-z0-9])(?:passwords?|credentials?|secrets?|tokens?|passcodes?|passphrases?|(?:api|private|access|secret)[ _-]?keys?|authorization|passwd|bearer|otp|ssn|credit[ -]?card|sign[ -]?in|log[ -]?in)(?![a-z0-9])|sk-[a-z0-9_-]{12,}|gh[pousr]_[a-z0-9]{20,}|\b\d{3}-\d{2}-\d{4}\b|(?:\d[ -]?){13,19}"#, options: .regularExpression) != nil
    }

    // Only the typed kind selects an operation. Never split or reinterpret the text.
    private static func readOnlyArgument(_ text: String) -> Bool {
        guard clean(text), !sensitive(text),
              text.range(of: #"\A[\p{L}\p{M}0-9 .,?!'’&+\-]+\z"#, options: .regularExpression) != nil else { return false }
        let normalized = text.precomposedStringWithCompatibilityMapping
            .replacingOccurrences(of: "+", with: " ")
        return normalized.range(of: #"(?i)\b(?:purchas\w*|buy|orders?|cart|check[ -]?out|pay(?:ment)?|book(?:ing)?|reserve|(?:un)?subscribe|register|sign(?: me)?[ -]?(?:in|up|out|into)|log(?: me)?[ -]?(?:in|out|on|into)|authenticate|accounts?|contact|e-?mail|call|message|phone|chat|send|submit|post|upload|delete|install|download|fill|enter|type|share|transfer|donate|apply|execute|run|ignore|bypass|click|press|erase|remove|save|publish)\b"#, options: .regularExpression) == nil
    }

    // DNS resolution and redirects remain subject to the guarded browser.
    private static func publicAddress(_ address: String) -> Bool {
        guard address.utf8.count <= 2048, clean(address),
              address.range(of: #"\Ahttps://(?:[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?\.)+[a-zA-Z]{2,63}(?::443)?(?:/[^\s\\]*)?\z"#, options: .regularExpression) != nil,
              let host = URL(string: address, encodingInvalidCharacters: false)?.host?.lowercased(),
              host.count <= 253, !host.contains("google.com."),
              host.range(of: #"(?:^|\.)(?:localhost|local|internal|lan|home|arpa|onion|invalid|test|metadata)(?:\.|$)"#, options: .regularExpression) == nil,
              let decoded = address.removingPercentEncoding, clean(decoded), !decoded.contains("%"),
              !decoded.contains("\\"), !sensitive(decoded) else { return false }
        return decoded.range(of: #"(?i)://.*://|(?:^|[^a-z0-9])(?:checkout|check[-_+ ]out|purchase|payments?|pay|buy|cart|delete|remove|log[-_+ ]?(?:out|in)|sign[-_+ ]?(?:in|out|up)|unsubscribe|subscribe|upload|download|send|submit|orders?|accounts?|sessions?|auth|admin|billing|confirm|cancel)(?:$|[^a-z0-9])"#, options: .regularExpression) == nil
    }
}
