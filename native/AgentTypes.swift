import Foundation

/// One snapshot of the visible foreground window. IDs are scoped to this snapshot.
struct AgentItem: Equatable, Sendable, Codable {
    enum Role: String, Sendable, Codable { case button, link, field, text }
    let id: Int
    let role: Role
    let label: String
    let context: String
    let value: String

    init(_ id: Int, _ role: Role, _ label: String, context: String = "", value: String = "") {
        self.id = id
        self.role = role
        self.label = label
        self.context = context
        self.value = value
    }
}

struct AgentFrame: Equatable, Sendable, Codable {
    let window: String
    let app: String
    let title: String
    let url: String
    let items: [AgentItem]

    init(window: String, app: String, title: String = "", url: String = "", items: [AgentItem]) {
        self.window = window
        self.app = app
        self.title = title
        self.url = url
        self.items = items
    }
}

enum AgentAction: Equatable, Sendable {
    case respond(String)                  // answer locally or from observed windows
    case observe                          // inspect current app
    case openSite(String)                 // public HTTPS URL including paths and queries
    case openApp(String)                  // display name
    case press(Int)                       // any visible target ID
    case enter(Int, String, Bool)         // field ID, text, Return afterwards
    case key(String)                      // canonical AgentKey name
    case scroll(Int)                      // -1 up, +1 down
    case wait
    case done(Int, String)                // evidence item ID, summary
    case stop(String)                     // missing context or user intervention
}

enum AgentKey {
    static let allowed: Set<String> = [
        "return", "escape", "tab", "shift+tab", "space", "backspace",
        "up", "down", "left", "right", "home", "end", "pageup", "pagedown",
        "cmd+l", "cmd+a", "cmd+c", "cmd+v", "cmd+f", "cmd+r", "cmd+t", "cmd+w", "cmd+[", "cmd+]"
    ]

    private static let aliases = [
        "enter": "return", "esc": "escape", "delete": "backspace",
        "arrowup": "up", "arrowdown": "down", "arrowleft": "left", "arrowright": "right"
    ]

    static func normalize(_ raw: String) -> String? {
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            .replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: "command+", with: "cmd+")
            .replacingOccurrences(of: "⌘", with: "cmd+")
        let canonical = aliases[key] ?? key
        return allowed.contains(canonical) ? canonical : nil
    }
}

enum AgentFailure: LocalizedError {
    case accessibility, stale, message(String)
    var errorDescription: String? {
        switch self {
        case .accessibility: "Allow PandaDive in Accessibility, then try again."
        case .stale: "The window or target changed. I stopped before sending more input."
        case .message(let message): message
        }
    }
}

@MainActor protocol AgentPolicy: AnyObject {
    func next(goal: String, frame: AgentFrame?, history: [String]) async throws -> AgentAction
}

@MainActor protocol AgentDriver: AnyObject {
    /// Recheck foreground and target against the exact snapshot before acting.
    /// Return a refreshed snapshot of the same window, or the explicitly opened app or site.
    func perform(_ action: AgentAction, on frame: AgentFrame?) async throws -> AgentFrame
    func cancel()
}
