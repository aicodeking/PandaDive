import Foundation

enum DictationEngine: String, Codable, Sendable {
    case apple, parakeet, whisper

    var family: String {
        switch self {
        case .apple: "Apple"
        case .parakeet: "Parakeet"
        case .whisper: "Whisper"
        }
    }
}

struct DictationModel: Identifiable, Hashable, Sendable {
    let id: String
    let engine: DictationEngine
    let name: String
    let size: String
    let languages: String
    let blurb: String
    var recommended = false
    var custom = false

    static let defaultID = "parakeet-tdt-0.6b-v3"
    static let appleID = "apple"

    static let catalog: [DictationModel] = [
        .init(id: defaultID, engine: .parakeet, name: "Parakeet TDT 0.6B v3", size: "~650 MB",
              languages: "25 languages", blurb: "Fast and accurate. Runs on the Apple Neural Engine.", recommended: true),
        .init(id: "parakeet-tdt-0.6b-v2", engine: .parakeet, name: "Parakeet TDT 0.6B v2", size: "~650 MB",
              languages: "English", blurb: "The most accurate choice for English."),
        .init(id: "openai_whisper-large-v3-v20240930_turbo", engine: .whisper, name: "Whisper Large v3 Turbo",
              size: "~1.6 GB", languages: "99 languages", blurb: "Strong accuracy in many languages. Slower to load."),
        .init(id: "openai_whisper-small", engine: .whisper, name: "Whisper Small", size: "~480 MB",
              languages: "99 languages", blurb: "A good balance of speed and accuracy."),
        .init(id: "openai_whisper-base", engine: .whisper, name: "Whisper Base", size: "~145 MB",
              languages: "99 languages", blurb: "Small and quick. Fine for short notes."),
        .init(id: "openai_whisper-tiny", engine: .whisper, name: "Whisper Tiny", size: "~75 MB",
              languages: "99 languages", blurb: "The smallest download. Least accurate."),
        .init(id: appleID, engine: .apple, name: "Apple (built-in)", size: "No download",
              languages: "System language", blurb: "Uses macOS speech recognition and shows text as you speak."),
    ]

    static var standard: DictationModel { catalog[0] }

    /// WhisperKit folder names from argmaxinc/whisperkit-coreml.
    static func isValidCustomName(_ name: String) -> Bool {
        !name.isEmpty && name.count <= 128 && name != "." && name != ".."
            && name.unicodeScalars.allSatisfy {
                ("a"..."z").contains($0) || ("A"..."Z").contains($0) || ("0"..."9").contains($0) || "._-".unicodeScalars.contains($0)
            }
    }

    static func custom(_ name: String) -> DictationModel? {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isValidCustomName(name) else { return nil }
        if let known = catalog.first(where: { $0.id == name }) { return known }
        return .init(id: name, engine: .whisper, name: name, size: "Size varies", languages: "Varies",
                     blurb: "A custom Whisper model from WhisperKit.", custom: true)
    }

    /// Catalog entry, else a valid custom Whisper name, else the default.
    static func resolve(_ id: String?) -> DictationModel {
        guard let id else { return standard }
        return catalog.first { $0.id == id } ?? custom(id) ?? standard
    }
}

enum DictationPreferences {
    static let key = "dictationModel"
    static let customKey = "dictationCustomModels"

    static func selected(_ defaults: UserDefaults = .standard) -> DictationModel {
        DictationModel.resolve(defaults.string(forKey: key))
    }

    static func select(_ model: DictationModel, _ defaults: UserDefaults = .standard) {
        defaults.set(model.id, forKey: key)
    }

    static func customModels(_ defaults: UserDefaults = .standard) -> [DictationModel] {
        (defaults.stringArray(forKey: customKey) ?? []).compactMap(DictationModel.custom).filter(\.custom)
    }

    static func setCustomModels(_ models: [DictationModel], _ defaults: UserDefaults = .standard) {
        defaults.set(models.filter(\.custom).map(\.id), forKey: customKey)
    }
}

struct TranscriberError: LocalizedError, Equatable {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct TranscriberStatus: Equatable, Sendable {
    let downloaded: Bool
    let bytes: Int?
}

/// One running helper. Callbacks given to the launcher may arrive on any thread.
protocol TranscriberProcess: AnyObject {
    func send(_ line: Data) throws
    func terminate()
}

typealias TranscriberLauncher = (_ onLine: @escaping @Sendable (Data) -> Void,
                                 _ onExit: @escaping @Sendable () -> Void) throws -> TranscriberProcess

@MainActor
protocol SpeechTranscribing: AnyObject {
    func status(_ model: DictationModel) async throws -> TranscriberStatus
    func download(_ model: DictationModel, progress: @escaping @MainActor (Double) -> Void) async throws
    func transcribe(_ model: DictationModel, wav: URL, progress: @escaping @MainActor (Double) -> Void) async throws -> String
    func delete(_ model: DictationModel) async throws
}

/// Speaks the pandadive-transcribe JSON-lines protocol (team note spec-speech-models).
@MainActor
final class TranscriberClient: SpeechTranscribing {
    static let shared = TranscriberClient()
    static let crashMessage = "The speech helper stopped unexpectedly. Try again."

    private struct Request: Encodable {
        let id: Int
        let op: String
        let engine: String
        let model: String
        let wav: String?
    }

    private struct Response: Decodable, Sendable {
        let id: Int
        let ok: Bool?
        let progress: Double?
        let error: String?
        let text: String?
        let downloaded: Bool?
        let bytes: Int?
    }

    private struct Pending {
        let continuation: CheckedContinuation<Response, Error>
        let progress: (@MainActor (Double) -> Void)?
    }

    private let launcher: TranscriberLauncher
    private var process: TranscriberProcess?
    private var epoch = 0
    private var nextID = 1
    private var pending: [Int: Pending] = [:]
    private(set) var launches = 0

    init(launcher: @escaping TranscriberLauncher = TranscriberClient.launchHelper) {
        self.launcher = launcher
    }

    isolated deinit { process?.terminate() }

    func status(_ model: DictationModel) async throws -> TranscriberStatus {
        let reply = try await request("status", model)
        return TranscriberStatus(downloaded: reply.downloaded ?? false, bytes: reply.bytes)
    }

    func download(_ model: DictationModel, progress: @escaping @MainActor (Double) -> Void) async throws {
        _ = try await request("download", model, progress: progress)
    }

    func transcribe(_ model: DictationModel, wav: URL,
                    progress: @escaping @MainActor (Double) -> Void = { _ in }) async throws -> String {
        try await request("transcribe", model, wav: wav.path, progress: progress).text ?? ""
    }

    func delete(_ model: DictationModel) async throws {
        _ = try await request("delete", model)
    }

    func shutdown() {
        let running = process
        process = nil
        epoch += 1
        running?.terminate()
        failAll(TranscriberError("Speech helper closed."))
    }

    private func request(_ op: String, _ model: DictationModel, wav: String? = nil,
                         progress: (@MainActor (Double) -> Void)? = nil) async throws -> Response {
        guard model.engine != .apple else { throw TranscriberError("Apple dictation does not use the speech helper.") }
        let running = try ensureProcess()
        let id = nextID
        nextID += 1
        let line = try JSONEncoder().encode(Request(id: id, op: op, engine: model.engine.rawValue, model: model.id, wav: wav))
        return try await withCheckedThrowingContinuation { continuation in
            pending[id] = Pending(continuation: continuation, progress: progress)
            do { try running.send(line + Data([0x0A])) } catch {
                pending.removeValue(forKey: id)?.continuation.resume(throwing: error)
            }
        }
    }

    private func ensureProcess() throws -> TranscriberProcess {
        if let process { return process }
        epoch += 1
        let current = epoch
        launches += 1
        let started = try launcher({ [weak self] data in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.receive(data, current) } }
        }, { [weak self] in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.exited(current) } }
        })
        process = started
        return started
    }

    private func receive(_ data: Data, _ from: Int) {
        guard from == epoch, let reply = try? JSONDecoder().decode(Response.self, from: data) else { return }
        guard let waiting = pending[reply.id] else { return }
        if reply.ok == nil, let value = reply.progress {
            waiting.progress?(min(1, max(0, value)))
            return
        }
        pending.removeValue(forKey: reply.id)
        if reply.ok == true { waiting.continuation.resume(returning: reply) } else {
            waiting.continuation.resume(throwing: TranscriberError(reply.error ?? "The speech helper failed."))
        }
    }

    // The next request starts a fresh helper.
    private func exited(_ from: Int) {
        guard from == epoch else { return }
        process = nil
        epoch += 1
        failAll(TranscriberError(Self.crashMessage))
    }

    private func failAll(_ error: Error) {
        let waiting = pending
        pending.removeAll()
        for item in waiting.values { item.continuation.resume(throwing: error) }
    }

    nonisolated static func helperURL(environment: [String: String] = ProcessInfo.processInfo.environment,
                                      bundle: URL = Bundle.main.bundleURL) -> URL {
        if let path = environment["PANDADIVE_TRANSCRIBER"], !path.isEmpty { return URL(fileURLWithPath: path) }
        return bundle.appendingPathComponent("Contents/Helpers/pandadive-transcribe")
    }

    nonisolated static var modelsDirectory: URL {
        if let path = ProcessInfo.processInfo.environment["PANDADIVE_SPEECH_MODELS"], !path.isEmpty {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("PandaDive/SpeechModels", isDirectory: true)
    }

    nonisolated static func launchHelper(onLine: @escaping @Sendable (Data) -> Void,
                                         onExit: @escaping @Sendable () -> Void) throws -> TranscriberProcess {
        let helper = helperURL()
        guard FileManager.default.isExecutableFile(atPath: helper.path) else {
            throw TranscriberError("The speech helper is missing. Reinstall PandaDive or pick Apple (built-in).")
        }
        try FileManager.default.createDirectory(at: modelsDirectory, withIntermediateDirectories: true)
        return try HelperProcess(helper, models: modelsDirectory, onLine: onLine, onExit: onExit)
    }
}

private final class HelperProcess: TranscriberProcess, @unchecked Sendable {
    private let process = Process()
    private let input = Pipe()
    private let lock = NSLock()
    private var buffer = Data()

    init(_ executable: URL, models: URL, onLine: @escaping @Sendable (Data) -> Void,
         onExit: @escaping @Sendable () -> Void) throws {
        // A write to a helper that just exited must fail, not kill the app.
        signal(SIGPIPE, SIG_IGN)
        let output = Pipe()
        process.executableURL = executable
        process.arguments = ["--models", models.path]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.standardError
        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let chunk = handle.availableData
            if chunk.isEmpty { handle.readabilityHandler = nil; return }
            for line in self?.lines(chunk) ?? [] { onLine(line) }
        }
        process.terminationHandler = { _ in onExit() }
        try process.run()
    }

    private func lines(_ chunk: Data) -> [Data] {
        lock.withLock {
            buffer.append(chunk)
            var lines: [Data] = []
            while let end = buffer.firstIndex(of: 0x0A) {
                let line = buffer[buffer.startIndex..<end]
                if !line.isEmpty { lines.append(Data(line)) }
                buffer.removeSubrange(buffer.startIndex...end)
            }
            return lines
        }
    }

    func send(_ line: Data) throws {
        try input.fileHandleForWriting.write(contentsOf: line)
    }

    func terminate() {
        if process.isRunning { process.terminate() }
    }
}
