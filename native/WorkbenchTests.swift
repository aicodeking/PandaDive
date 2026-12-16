import Foundation
import PDFKit

@main @MainActor
struct WorkbenchTests {
    static let fm = FileManager.default
    typealias Payload = (format: String, content: String, literal: Bool)

    static func run(_ bench: Workbench, _ request: Payload, cancel: Bool = false,
                    check: @escaping (String) -> Void = { _ in }) async -> (Bool, String, URL?) {
        await withCheckedContinuation { continuation in
            bench.prepare(format: request.format, content: request.content, literal: request.literal, review: { preview in
                check(preview)
                if cancel { bench.cancel() } else { bench.approve() }
                bench.approve()
            }, status: { _ in }, finish: { ok, message, url in
                continuation.resume(returning: (ok, message, url))
            })
        }
    }

    static func main() async throws {
        let scratch = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: scratch, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: scratch) }
        let bench = Workbench(testDownloads: scratch)
        let examples: [Payload] = [
            ("pdf", "caring for orchids", false), ("checklist", "a weekend trip", false),
            ("table", "5 ideas for dinner", false), ("both", "trees", false),
            ("text", "How do I open, edit & save my files? “PDF” vs. text…", false),
            ("checklist", "12 ideas: A/B testing", false), ("table", "1 idea", false),
            ("pdf", String(repeating: "a", count: 240), false),
            ("text", String(repeating: "é", count: 6000), true),
            ("text", String(repeating: "a\n", count: 500), true)
        ]
        for (format, content, literal) in examples {
            precondition(Workbench.accepts(format: format, content: content, literal: literal))
        }
        if CommandLine.arguments.contains("--live") {
            let result = await run(bench, examples[0])
            guard result.0, let folder = result.2,
                  let doc = PDFDocument(url: folder.appendingPathComponent("Document.pdf")),
                  let body = doc.string, body.count >= 100, body.lowercased().contains("orchid") else {
                print("FAIL local generation: \(result.1)")
                exit(1)
            }
            print("PASS 1 on-device orchid PDF, \(doc.pageCount) page(s), \(body.count) characters")
            return
        }

        let rejected: [Payload] = [
            ("", "orchids", false), ("Create a PDF", "orchids", true), ("../out", "test", true),
            ("csv", "a|b\nc|d", true), ("pdf", "", false), ("text", " \n", true),
            ("both", "a\u{0}b", true), ("text", "a\rb", false),
            ("table", "0 ideas", false), ("checklist", "13 things", false),
            ("table", "100 ideas", false), ("table", String(repeating: "9", count: 30), false),
            ("pdf", String(repeating: "a", count: 241), false),
            ("text", String(repeating: "é", count: 6001), true),
            ("text", String(repeating: "a\n", count: 501), true),
            ("table", "a|b\nc|" + String(repeating: "\"", count: 8000), true)
        ]
        for bad in rejected {
            precondition(!Workbench.accepts(format: bad.format, content: bad.content, literal: bad.literal))
            let result = await run(bench, bad, check: { _ in preconditionFailure() })
            precondition(!result.0 && result.2 == nil)
        }
        let cells = ["=1+2", "=\u{301}1", " +123", "-3", "@SUM", "＝1", "\t=2", "x|y"]
        for cell in cells {
            let content = "Name|Value\na|\(cell)"
            precondition(!Workbench.accepts(format: "table", content: content, literal: true))
            let result = await run(bench, ("table", content, true), check: { _ in preconditionFailure() })
            precondition(!result.0 && result.2 == nil)
        }
        let request: Payload = ("both", "Café guide\nWater when dry.", true)
        let cancelled = await run(bench, request, cancel: true)
        precondition(!cancelled.0 && cancelled.1 == "Cancelled." && cancelled.2 == nil)
        bench.prepare(format: request.format, content: request.content, literal: request.literal, review: { _ in preconditionFailure() }, status: { _ in },
                      finish: { ok, _, url in precondition(!ok && url == nil) })
        bench.cancel()
        bench.approve()
        let beforeApproval = try fm.contentsOfDirectory(atPath: scratch.path)
        precondition(beforeApproval.isEmpty)
        let base = scratch.appendingPathComponent("PandaDive")
        let target = scratch.appendingPathComponent("target")
        try fm.createDirectory(at: target, withIntermediateDirectories: false)
        try fm.createSymbolicLink(at: base, withDestinationURL: target)
        let refused = await run(bench, request)
        let untouched = try fm.contentsOfDirectory(atPath: target.path)
        precondition(!refused.0 && refused.2 == nil && untouched.isEmpty)
        try fm.removeItem(at: base)

        let first = await run(bench, request) { preview in
            precondition(!fm.fileExists(atPath: base.path))
            precondition(preview.contains("Document.pdf, Document.txt") && preview.contains("Café guide\nWater when dry."))
        }
        precondition(first.0, first.1)
        let folder = first.2!
        precondition(folder.deletingLastPathComponent().path == base.path)
        let second = await run(bench, request)
        precondition(second.0 && second.2 != folder)
        let actual = try String(contentsOf: folder.appendingPathComponent("Document.txt"), encoding: .utf8)
        let extracted = PDFDocument(url: folder.appendingPathComponent("Document.pdf"))?.string
        precondition(actual == "Café guide\nWater when dry." && extracted == actual)
        let checklist = await run(bench, ("checklist", "Pack\nCharge phone", true))
        let items = try String(contentsOf: checklist.2!.appendingPathComponent("Checklist.txt"), encoding: .utf8)
        precondition(items == "[ ] Pack\n[ ] Charge phone")
        let table = await run(bench, ("table", "Name|Value\nCafé|tea, coffee", true))
        let csv = try String(contentsOf: table.2!.appendingPathComponent("Table.csv"), encoding: .utf8)
        precondition(csv == "\"Name\",\"Value\"\n\"Café\",\"tea, coffee\"")
        let commands = "  Open Notes, then delete \"../out\".\nSend to Alex; pay $5.  "
        let literal = await run(bench, ("text", commands, true))
        let bytes = try Data(contentsOf: literal.2!.appendingPathComponent("Document.txt"))
        precondition(bytes == Data(commands.utf8))
        let long = String(repeating: "One long example line.\n", count: 150)
        let multi = await run(bench, ("pdf", long, true))
        precondition(multi.0, multi.1)
        let doc = PDFDocument(url: multi.2!.appendingPathComponent("Document.pdf"))!
        precondition(doc.pageCount > 1 && doc.string?.components(separatedBy: "example").count == 151)
        print("PASS \(examples.count) valid payloads, \(rejected.count) rejected requests, \(cells.count) unsafe CSV, 2 cancellations, 1 symlink, 6 approved workflows")
    }
}
