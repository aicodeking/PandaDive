import Foundation

@main
struct AssistantTests {
    static let address = "https://example.org/"
    static let goal = [
        WebStep(kind: .search, text: "  \"quotes\"\nthen open café!  "),
        WebStep(kind: .open, text: "東京 & Paris: 2026"),
        WebStep(kind: .find, text: "now, then find 🐼"),
        WebStep(kind: .answer, text: "What happened then?")
    ]
    static let boundary = Array(repeating: WebStep(kind: .find, text: "x"), count: 7)
        + [WebStep(kind: .answer, text: String(repeating: "🐼", count: 246) + "?")]
    static let done = #"{"type":"done","url":"https://www.example.org/page","message":"Found","evidence":["café"]}"#

    // Run this executable again as an offline JSONL peer, with no shell or browser.
    static func fixture(_ mode: String) throws {
        let line = readLine()!
        let request = try JSONSerialization.jsonObject(with: Data(line.utf8)) as! [String: Any]
        let input = request["goal"] as! [String: Any]
        precondition(request["type"] as? String == "start" && input["mode"] as? String == "web")
        precondition(request.count == 2 && input.count == 4 && input["task"] == nil)
        precondition(input["url"] as? String == address && input["limit"] as? Int == 100)
        let steps = input["steps"] as! [[String: String]]
        let expected = mode == "boundary" ? boundary : goal
        precondition(steps.count == expected.count)
        for (step, action) in zip(steps, expected) {
            precondition(step.count == 2 && step["kind"] == action.kind.rawValue)
            precondition(step["text"]!.utf8.elementsEqual(action.text.utf8))
        }
        func write(_ text: String) {
            FileHandle.standardOutput.write(Data(text.utf8))
        }
        switch mode {
        case "success", "boundary":
            write(#"{"type":"run"#)
            write("ning\"}\n{\"type\":\"plan\",\"steps\":[\"Find\"]}\n")
            write("{\"type\":\"frame\",\"jpeg\":\"/9j/2Q==\"}\n")
            write("{\"type\":\"step\",\"message\":\"Verified\"}\n" + done + "\n" + done + "\n")
        case "cancel":
            write("{\"type\":\"running\"}\n")
            precondition(readLine() == #"{"type":"stop"}"# && readLine() == nil)
            write(done + "\n")
        case "blocked": write("{\"type\":\"blocked\",\"message\":\"Denied\"}\n")
        case "error": write("{\"type\":\"error\",\"message\":\"Failed\"}\n")
        case "insecure": write(done.replacingOccurrences(of: "https:", with: "http:") + "\n")
        case "offsite": write(done.replacingOccurrences(of: "example.org", with: "other.org") + "\n")
        case "empty": write(done.replacingOccurrences(of: "café", with: " ") + "\n")
        case "broken": write("bad json\n")
        case "eof": break
        default: fatalError()
        }
    }

    @MainActor static func run(_ mode: String) async {
        let child = Process()
        child.executableURL = Bundle.main.executableURL!
        child.arguments = [mode]
        child.environment = [:]
        let engine = AssistantEngine(testProcess: { child })
        var history = [String]()
        let exited = AsyncStream<Int32> { stream in
            child.terminationHandler = { process in
                stream.yield(process.terminationStatus)
                stream.finish()
            }
        }
        await withCheckedContinuation { (finished: CheckedContinuation<Void, Never>) in
            engine.browse(url: address, task: mode == "boundary" ? boundary : goal) { event in
                switch event {
                case .status(let text):
                    history.append(text)
                    if mode == "cancel", text == "Browsing…" { engine.cancel() }
                case .frame(let data):
                    precondition(data == Data([255,216,255,217]))
                    history.append("frame")
                case .answer(let text): history.append(text)
                case .source(let url): history.append(url)
                case .finished:
                    history.append("done")
                    finished.resume()
                case .failure(let reason):
                    history.append("failed " + reason)
                    finished.resume()
                }
            }
        }
        for await status in exited { precondition(status == 0, "\(mode) status \(status), \(history)") }
        engine.cancel()
        precondition(history.first == "Starting browser…")
        switch mode {
        case "success", "boundary":
            precondition(history.dropFirst() == ["Browsing…", "Find", "frame", "Verified",
                "Found\n\ncafé", "https://www.example.org/page", "done"])
        case "cancel": precondition(history.dropFirst() == ["Browsing…", "failed Cancelled."])
        case "blocked": precondition(history.dropFirst() == ["failed Denied"])
        case "error": precondition(history.dropFirst() == ["failed Failed"])
        default: precondition(history.count == 2 && history.last!.hasPrefix("failed "))
        }
        print("PASS", mode)
    }

    @MainActor static func main() async throws {
        if CommandLine.arguments.count == 2 { return try fixture(CommandLine.arguments[1]) }
        alarm(30)
        let modes = ["success", "boundary", "blocked", "error", "insecure", "offsite", "empty", "broken", "eof", "cancel"]
        for mode in modes { await run(mode) }
        let engine = AssistantEngine(testProcess: { fatalError("Unexpected launch") })
        var failures = 0
        let check: AssistantEngine.Emit = {
            guard case .failure = $0 else { fatalError() }
            failures += 1
        }
        engine.browse(url: "http://example.org", task: goal, emit: check)
        engine.browse(url: "https://name@example.org", task: goal, emit: check)
        engine.browse(url: address, task: [], emit: check)
        engine.browse(url: address, task: [goal[0], .init(kind: .find, text: " \n")], emit: check)
        engine.browse(url: address, task: Array(repeating: goal[0], count: 9), emit: check)
        engine.browse(url: address, task: [goal[3], goal[1]], emit: check)
        engine.browse(url: address, task: [.init(kind: .search, text: String(repeating: "🐼", count: 250)),
                                         .init(kind: .find, text: "x")], emit: check)
        engine.ask(" ", emit: check)
        precondition(failures == 8)
        print("PASS input validation (8 cases)")
        var local = [String]()
        engine.ask("Explain rainbows") { event in
            switch event {
            case .status: local.append("started")
            case .failure("Cancelled."): local.append("cancelled")
            default: fatalError("Unexpected local output")
            }
        }
        engine.ask(" ", emit: check)
        engine.cancel()
        await Task.yield()
        precondition(local == ["started", "cancelled"] && failures == 9)
        print("PASS local request replacement")
        print("\(modes.count + failures) passed, 0 failed, 0 skipped")
    }
}
