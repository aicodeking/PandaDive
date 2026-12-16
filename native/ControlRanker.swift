import Foundation

/// Scores visible English OCR labels only. No input events or app access.
struct ControlRanker: Sendable {
    private struct Model: Decodable, Sendable {
        let version: Int
        let features: [String]
        let weights: [Double]
        let prefixes, literal: [String]
        let aliases, phrases, noise: [String: String]
        let threshold, margin: Double
    }

    private let model: Model

    init(weights: Data) throws {
        model = try JSONDecoder().decode(Model.self, from: weights)
        guard model.version == 1,
              model.features == ["exact", "canonical", "compact", "ocr", "typo",
                                 "queryCoverage", "labelCoverage", "ordered", "length"],
              model.weights.count == model.features.count + 1,
              model.margin > 0 else {
            throw CocoaError(.fileReadCorruptFile)
        }
    }

    private func normalize(_ text: String) -> String {
        text.lowercased().replacingOccurrences(of: "&", with: " and ")
            .split { !($0 >= "a" && $0 <= "z" || $0 >= "0" && $0 <= "9") }
            .joined(separator: " ")
    }

    private func target(_ query: String) -> String {
        var text = normalize(query)
        if model.literal.contains(text) { return text }
        if let prefix = model.prefixes.first(where: { text.hasPrefix($0) }) {
            text.removeFirst(prefix.count)
        }
        if text.hasPrefix("the ") { text.removeFirst(4) }
        for suffix in [" button", " menu item"] where text.hasSuffix(suffix) {
            text.removeLast(suffix.count)
            break
        }
        return text
    }

    private struct Label {
        let raw: String
        let words: [String]
        let compact, folded: String

        init(_ text: String, _ model: Model) {
            raw = text
            words = (model.phrases[text] ?? text).split(separator: " ").map {
                model.aliases[String($0)] ?? String($0)
            }
            compact = words.joined()
            folded = compact.map { model.noise[String($0)] ?? String($0) }.joined()
        }
    }

    private func oneEdit(_ x: String, _ y: String) -> Bool {
        guard x != y, min(x.count, y.count) >= 7, abs(x.count - y.count) <= 1,
              !x.contains(where: \.isNumber), !y.contains(where: \.isNumber) else { return false }
        let (short, long) = x.count <= y.count ? (Array(x), Array(y)) : (Array(y), Array(x))
        for i in short.indices where short[i] != long[i] {
            let offset = short.count == long.count ? 1 : 0
            return i > 0 && i < short.count - 1 && short[(i+offset)...] == long[(i+1)...]
        }
        return false
    }

    private func score(_ a: Label, _ b: Label) -> Double {
        let overlap = Double(Set(a.words).intersection(b.words).count)
        let x = a.compact.count, y = b.compact.count
        let features: [Double] = [
            a.raw == b.raw ? 1 : 0,
            a.words == b.words ? 1 : 0,
            a.compact == b.compact ? 1 : 0,
            x >= 4 && a.folded == b.folded ? 1 : 0,
            oneEdit(a.compact, b.compact) ? 1 : 0,
            overlap / Double(a.words.count), overlap / Double(b.words.count),
            a.words.starts(with: b.words) || b.words.starts(with: a.words) ? 1 : 0,
            Double(min(x,y)) / Double(max(x,y))
        ]
        return zip(model.weights.dropFirst(), features).reduce(model.weights[0]) {
            $0 + $1.0 * $1.1
        }
    }

    func select(query: String, labels: [String]) -> Int? {
        let request = Label(target(query), model)
        guard !request.compact.isEmpty else { return nil }
        var first = -Double.infinity, second = -Double.infinity
        var winner: Int?
        for (index, text) in labels.enumerated() {
            let label = Label(normalize(text), model)
            guard !label.compact.isEmpty else { continue }
            let value = score(request, label)
            if value > first {
                second = first
                first = value
                winner = index
            } else {
                second = max(second, value)
            }
        }
        return first >= model.threshold && first - second >= model.margin ? winner : nil
    }
}
