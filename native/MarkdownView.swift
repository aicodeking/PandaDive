import AppKit
import SwiftUI

enum MarkdownBlock: Equatable {
    enum Marker: Equatable {
        case bullet, number(String), task(Bool)
    }
    struct Item: Equatable {
        let marker: Marker
        let text: String
        let nested: Bool
    }

    case heading(Int, String)
    case paragraph(String)
    case list([Item])
    case code(language: String, source: String)
    case quote(String)
    case table(header: [String], rows: [[String]])
    case rule

    static func parse(_ markdown: String) -> [MarkdownBlock] {
        let lines = markdown.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        var blocks = [MarkdownBlock]()
        var paragraph = [String]()
        var i = 0
        func flush() {
            if !paragraph.isEmpty {
                blocks.append(.paragraph(paragraph.joined(separator: "\n")))
                paragraph.removeAll(keepingCapacity: true)
            }
        }

        while i < lines.count {
            let raw = lines[i]
            let line = raw.trimmingCharacters(in: .whitespaces)
            i += 1
            let hashes = line.prefix { $0 == "#" }.count
            if line.isEmpty {
                flush()
            } else if line.hasPrefix("```") || line.hasPrefix("~~~") {
                flush()
                let fence = line.prefix { $0 == line.first }
                let label = line.dropFirst(fence.count).trimmingCharacters(in: .whitespaces)
                let start = i
                while i < lines.count {
                    let end = lines[i].trimmingCharacters(in: .whitespaces)
                    if end.hasPrefix(fence) && end.allSatisfy({ $0 == fence.first }) { break }
                    i += 1
                }
                blocks.append(.code(language: label, source: lines[start..<i].joined(separator: "\n")))
                if i < lines.count { i += 1 }
            } else if (1...3).contains(hashes), line.dropFirst(hashes).first?.isWhitespace == true {
                flush()
                blocks.append(.heading(hashes, line.dropFirst(hashes).trimmingCharacters(in: .whitespaces)))
            } else if isRule(line) {
                flush()
                blocks.append(.rule)
            } else if line.first == ">" {
                flush()
                var quote = [String]()
                i -= 1
                while i < lines.count {
                    let text = lines[i].trimmingCharacters(in: .whitespaces)
                    guard text.first == ">" else { break }
                    quote.append(text.dropFirst().trimmingCharacters(in: .whitespaces))
                    i += 1
                }
                blocks.append(.quote(quote.joined(separator: "\n")))
            } else if let first = item(raw) {
                flush()
                var items = [first]
                while i < lines.count, let next = item(lines[i]),
                      !isRule(lines[i].trimmingCharacters(in: .whitespaces)) {
                    items.append(next)
                    i += 1
                }
                blocks.append(.list(items))
            } else if line.contains("|"), i < lines.count, let header = tableHeader(raw, lines[i]) {
                flush()
                i += 1
                var rows = [[String]]()
                while i < lines.count, lines[i].contains("|") {
                    rows.append(cells(lines[i]))
                    i += 1
                }
                blocks.append(.table(header: header, rows: rows))
            } else {
                paragraph.append(line)
            }
        }
        flush()
        return blocks
    }

    private static func isRule(_ line: String) -> Bool {
        guard let mark = line.first, "-*_".contains(mark) else { return false }
        return line.allSatisfy { $0 == mark || $0.isWhitespace } && line.filter { $0 == mark }.count >= 3
    }

    private static func item(_ raw: Substring) -> Item? {
        var text = raw.drop(while: \.isWhitespace)
        let nested = raw.first?.isWhitespace == true
        var marker = Marker.bullet
        if let first = text.first, "*+-".contains(first) {
            text = text.dropFirst()
        } else {
            let digits = text.prefix(while: \.isNumber)
            guard !digits.isEmpty, let end = text.dropFirst(digits.count).first, ".)".contains(end) else { return nil }
            marker = .number(String(digits) + String(end))
            text = text.dropFirst(digits.count + 1)
        }
        guard text.first?.isWhitespace == true else { return nil }
        text = text.drop(while: \.isWhitespace)
        let box = text.prefix(3).lowercased()
        if (box == "[ ]" || box == "[x]"), text.count == 3 || text.dropFirst(3).first?.isWhitespace == true {
            marker = .task(box == "[x]")
            text = text.dropFirst(3).drop(while: \.isWhitespace)
        }
        return Item(marker: marker, text: String(text), nested: nested)
    }

    private static func tableHeader(_ raw: Substring, _ separator: Substring) -> [String]? {
        guard separator.contains("|") else { return nil }
        let header = cells(raw)
        let alignment = cells(separator)
        guard !header.isEmpty, header.count == alignment.count, alignment.allSatisfy({ value in
            let rule = value.trimmingCharacters(in: CharacterSet(charactersIn: ":"))
            return rule.count >= 3 && rule.allSatisfy { $0 == "-" }
        }) else { return nil }
        return header
    }

    private static func cells(_ raw: Substring) -> [String] {
        let line = raw.trimmingCharacters(in: .whitespaces)
        var result = [String]()
        var field = ""
        for char in line.dropFirst(line.first == "|" ? 1 : 0) {
            if char == "|", field.last != "\\" {
                result.append(field.trimmingCharacters(in: .whitespaces))
                field = ""
            } else {
                field.append(char)
            }
        }
        if !field.isEmpty { result.append(field.trimmingCharacters(in: .whitespaces)) }
        return result
    }
}

// Shared by the answer, tool results and provider menu. Matches the private panel palette.
struct AnswerPalette {
    let scheme: ColorScheme

    func color(_ light: Int, _ dark: Int) -> Color {
        let rgb = scheme == .dark ? dark : light
        return Color(.sRGB, red: Double(rgb >> 16) / 255, green: Double((rgb >> 8) & 255) / 255,
                     blue: Double(rgb & 255) / 255)
    }

    var ink: Color { color(0x1D1D1F, 0xF5F5F7) }
    var secondary: Color { color(0x6E6E73, 0xA1A1A6) }
    var line: Color { color(0xD2D2D7, 0x3A3A3C) }
    var raised: Color { color(0xFFFFFF, 0x2C2C2E) }
    var surface: Color { color(0xF2F2F7, 0x1C1C1E) }
    var accent: Color { color(0x1D1D1F, 0xE5E5EA) }
    var glassTint: Color { color(0x3A3A3C, 0x000000).opacity(scheme == .dark ? 0.35 : 0.25) }
    var highlight: Color { color(0xC7C7CC, 0x8E8E93) }
    var issue: Color { color(0x983913, 0xFFB890) }
}

// ImageRenderer omits the AppKit scroll layer. In a non-scrolling export lay out
// the same SwiftUI children directly, clipped to the horizontal viewport.
struct AnswerScroll<Content: View>: View {
    let axis: Axis.Set
    @ViewBuilder let content: () -> Content
    @Environment(\.isScrollEnabled) private var enabled

    init(_ axis: Axis.Set, @ViewBuilder content: @escaping () -> Content) {
        self.axis = axis
        self.content = content
    }

    var body: some View {
        if enabled {
            ScrollView(axis, content: content).scrollBounceBehavior(.basedOnSize)
        } else if axis == .horizontal {
            content().fixedSize(horizontal: true, vertical: false)
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading).clipped()
        } else {
            content().fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct MarkdownView: View {
    let markdown: String
    /// Names from tool results ("Trick Dog"), underlined in the text color like links.
    var entities: [String] = []
    @Environment(\.colorScheme) private var scheme
    private var palette: AnswerPalette { AnswerPalette(scheme: scheme) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(MarkdownBlock.parse(markdown).enumerated()), id: \.offset) { _, block in
                content(block)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .font(.system(size: 13)).lineSpacing(4)
        .foregroundStyle(palette.ink).tint(palette.ink)
        .textSelection(.enabled)
    }

    private func inline(_ value: String) -> Text {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        guard var string = try? AttributedString(markdown: value, options: options) else { return Text(verbatim: value) }
        for run in string.runs where run.inlinePresentationIntent?.contains(.code) == true {
            string[run.range].font = Font.system(size: 12, design: .monospaced)
            string[run.range].backgroundColor = palette.line.opacity(0.42)
        }
        for run in string.runs where run.link != nil {
            string[run.range].foregroundColor = palette.ink
            string[run.range].underlineStyle = .single
        }
        for entity in entities where entity.count >= 3 {
            var start = string.startIndex
            while start < string.endIndex, let range = string[start...].range(of: entity) {
                string[range].underlineStyle = .single
                start = range.upperBound
            }
        }
        return Text(string)
    }

    @ViewBuilder private func content(_ block: MarkdownBlock) -> some View {
        switch block {
        case let .heading(level, text):
            inline(text).font(.system(size: level == 1 ? 18 : level == 2 ? 15 : 13, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
        case .paragraph(let text): inline(text)
        case .list(let items):
            VStack(alignment: .leading, spacing: 2) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Group {
                            switch item.marker {
                            case .bullet: Text(item.nested ? "◦" : "-").foregroundStyle(palette.secondary).accessibilityHidden(true)
                            case .number(let number): Text(verbatim: number).monospacedDigit()
                            case .task(let done):
                                Image(systemName: done ? "checkmark.square.fill" : "square")
                                    .accessibilityLabel(done ? "Complete" : "Incomplete")
                            }
                        }.foregroundStyle(palette.accent).frame(minWidth: 10, alignment: .leading)
                        inline(item.text)
                    }.padding(.leading, item.nested ? 16 : 0)
                }
            }
        case let .code(language, source): CodeSample(language: language, source: source)
        case .quote(let text):
            inline(text).foregroundStyle(palette.secondary).padding(.leading, 12).padding(.vertical, 2)
                .overlay(alignment: .leading) { Capsule().fill(palette.accent).frame(width: 3) }
        case let .table(header, rows):
            AnswerScroll(.horizontal) {
                Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
                    ForEach(Array(([header] + rows).enumerated()), id: \.offset) { index, row in
                        GridRow {
                            ForEach(Array(row.enumerated()), id: \.offset) { _, cell in
                                inline(cell).frame(maxWidth: 240, alignment: .leading)
                                    .padding(.horizontal, 8).padding(.vertical, 4)
                            }
                        }
                        .fontWeight(index == 0 ? .semibold : .regular)
                        .background(index == 0 ? palette.line.opacity(0.4) : palette.raised)
                        if index < rows.count { palette.line.frame(height: 1).gridCellUnsizedAxes(.horizontal) }
                    }
                }.font(.system(size: 12)).clipShape(RoundedRectangle(cornerRadius: 8))
            }
        case .rule: Rectangle().fill(palette.line).frame(height: 1)
        }
    }
}

private struct CodeSample: View {
    let language: String
    let source: String
    @State private var copied = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let palette = AnswerPalette(scheme: scheme)
        VStack(spacing: 0) {
            HStack {
                Text(verbatim: language.isEmpty ? "Code" : language).lineLimit(1)
                Spacer()
                Button {
                    NSPasteboard.general.clearContents()
                    copied = NSPasteboard.general.setString(source, forType: .string)
                } label: {
                    Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                        .frame(minHeight: 24)
                }
                .fixedSize().buttonStyle(.plain).foregroundStyle(palette.accent)
                .task(id: copied) {
                    guard copied else { return }
                    do { try await Task.sleep(for: .seconds(2)) } catch { return }
                    copied = false
                }
            }
            .font(.system(size: 11, weight: .medium)).foregroundStyle(palette.secondary)
            .padding(.horizontal, 8).background(palette.line.opacity(0.4))
            AnswerScroll(.horizontal) {
                Text(verbatim: source).font(.system(size: 12, design: .monospaced))
                    .fixedSize().padding(8)
            }
        }
        .clipShape(.rect(cornerRadius: 8))
        .glassEffect(.regular, in: .rect(cornerRadius: 8))
    }
}
