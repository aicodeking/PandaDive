import Foundation

signal(SIGPIPE, SIG_IGN)
let output = Output.shared

func usage() -> Never {
    log("usage: pandadive-transcribe --models <dir>")
    exit(2)
}

var modelsPath: String?
var arguments = CommandLine.arguments.dropFirst().makeIterator()
while let argument = arguments.next() {
    switch argument {
    case "--models": modelsPath = arguments.next()
    case "-h", "--help": usage()
    default:
        log("unknown argument \(argument)")
        usage()
    }
}
guard let modelsPath, !modelsPath.isEmpty else { usage() }
let modelsRoot = URL(fileURLWithPath: (modelsPath as NSString).expandingTildeInPath, isDirectory: true)
    .standardizedFileURL
let service = Service(root: modelsRoot)

struct Job: Sendable {
    let id: Int
    let op: String
    let ref: ModelRef
    let wav: String?
}

func errorText(_ error: Error) -> String {
    if let message = (error as? LocalizedError)?.errorDescription { return message }
    let ns = error as NSError
    return [NSURLErrorDomain, NSCocoaErrorDomain, NSOSStatusErrorDomain].contains(ns.domain)
        ? ns.localizedDescription : String(describing: error)
}

func status(_ id: Int, _ ref: ModelRef) {
    let store = service.store
    output.ok(id, ["downloaded": store.isDownloaded(ref), "bytes": store.bytes(ref) as Any? ?? NSNull()])
}

func run(_ job: Job) async {
    do {
        let progress: ProgressSink = { output.progress(job.id, $0) }
        switch job.op {
        case "download":
            try await service.ensureLoaded(job.ref, progress: progress)
            output.ok(job.id)
        case "transcribe":
            guard let wav = job.wav, !wav.isEmpty else { throw ToolError("missing \"wav\"") }
            let text = try await service.transcribe(job.ref, wav: URL(fileURLWithPath: wav), progress: progress)
            output.ok(job.id, ["text": text])
        case "delete":
            try await service.delete(job.ref)
            output.ok(job.id)
        default:
            throw ToolError("unknown op \"\(job.op)\"")
        }
    } catch {
        log("request \(job.id) (\(job.op) \(job.ref)) failed: \(errorText(error))")
        output.error(job.id, errorText(error))
    }
}

/// Parses one request line. `status` is answered immediately (it only reads the filesystem, so it
/// stays responsive during a long download); everything else is returned for the serial queue.
func parse(_ line: String) -> Job? {
    guard let data = line.data(using: .utf8),
        let object = try? JSONSerialization.jsonObject(with: data),
        let request = object as? [String: Any]
    else {
        output.error(0, "invalid JSON request")
        return nil
    }
    guard let number = request["id"] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
        let id = Int(exactly: number.doubleValue)
    else {
        output.error(0, "request needs an integer \"id\"")
        return nil
    }
    guard let op = request["op"] as? String else {
        output.error(id, "missing \"op\"")
        return nil
    }
    guard ["status", "download", "transcribe", "delete"].contains(op) else {
        output.error(id, "unknown op \"\(op)\"")
        return nil
    }
    let ref: ModelRef
    do {
        ref = try ModelRef(engine: request["engine"], model: request["model"])
    } catch {
        output.error(id, errorText(error))
        return nil
    }
    if op == "status" {
        status(id, ref)
        return nil
    }
    return Job(id: id, op: op, ref: ref, wav: request["wav"] as? String)
}

let (jobs, queue) = AsyncStream.makeStream(of: Job.self)
// Detached: the main thread stays blocked in readLine, so the worker must not inherit the main actor.
let worker = Task.detached {
    for await job in jobs { await run(job) }
}

log("ready (models: \(modelsRoot.path))")
while let line = readLine(strippingNewline: true) {
    if line.trimmingCharacters(in: .whitespaces).isEmpty { continue }
    if let job = parse(line) { queue.yield(job) }
}
queue.finish()
await worker.value
log("stdin closed, exiting")
exit(0)
