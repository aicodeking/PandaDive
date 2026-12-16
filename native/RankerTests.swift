import Foundation

@main
struct RankerTests {
    struct Metrics: Decodable {
        struct Prediction: Decodable {
            let query: String
            let labels: [String]
            let selected: Int
        }
        let parity: [Prediction]
    }

    static func main() throws {
        let weights = try Data(contentsOf: URL(fileURLWithPath: "control_weights.json"))
        let ranker = try ControlRanker(weights: weights)
        let cases: [(String, [String], Int?)] = [
            ("", ["Open"], nil), ("show me", [], nil), ("Print", [], nil),
            ("...", ["", "..."], nil), ("Find Bluetooth", ["Sound", "Network"], nil),
            ("Show me Export", ["Export Audio", "Export Video"], nil),
            ("Highlight Save As", ["Save", "Save All"], nil),
            ("where is reset", ["Reset…", "Reset"], nil),
            ("find settings", ["Preferences", "Settings"], nil),
            ("where is the Save As button?", ["Save", "Save As…", "Save All"], 1),
            ("find Preferences", ["Help", "Settings"], 1),
            ("highlight delete bookmark", ["Remove Bookmark", "Add Bookmark"], 0),
            ("Show me the waveform monitor", ["Waveform", "Monitor", "Waveform Monitor"], 2),
            ("where is color balance", ["Colour Balance", "White Balance"], 0),
            ("Find Next", ["Next", "Find Next"], 1),
            ("find source control", ["Source", "Source Control"], 1),
            ("show me Find", ["Find Next", "Find"], 1),
            ("highlight Print", ["Print Preview", "Pr1nt"], 1),
            ("find Snap to Grid", ["", "Snap to Guides", "Snap to Grid"], 2),
            ("find Layer 1", ["Layer 2", "Layer 10"], nil)
        ]
        for (q, labels, expected) in cases {
            let actual = ranker.select(query: q, labels: labels)
            precondition(actual == expected, "Failed \(q) — got \(String(describing: actual))")
        }
        let data = try Data(contentsOf: URL(fileURLWithPath: "control_metrics.json"))
        let fixtures = try JSONDecoder().decode(Metrics.self, from: data).parity
        precondition(!fixtures.isEmpty)
        for f in fixtures {
            let actual = ranker.select(query: f.query, labels: f.labels) ?? -1
            precondition(actual == f.selected, "Parity failed for \(f.query)")
        }
        print("Passed \(cases.count) selection cases and \(fixtures.count) Python parity cases")
    }
}
