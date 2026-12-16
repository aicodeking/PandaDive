/// Read-only actions shared by the planner, validator and bundled browser.
/// The text is data, even if it contains words like “then” or “open”.
struct WebStep: Codable, Sendable, Equatable {
    enum Kind: String, Codable, Sendable { case search, open, find, answer }

    let kind: Kind
    let text: String
}
