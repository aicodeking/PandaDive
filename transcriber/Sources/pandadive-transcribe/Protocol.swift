import Foundation
import Synchronization

/// Writes protocol responses to the real stdout, one complete line per write under a lock.
/// At init the original stdout is duplicated and fd 1 is pointed at stderr, so any stray
/// `print` from a library lands in stderr and never corrupts the JSON stream.
final class Output: Sendable {
    static let shared = Output()

    private let fd: Int32
    private let lock = Mutex(())

    private init() {
        fflush(stdout)
        fd = dup(STDOUT_FILENO)
        dup2(STDERR_FILENO, STDOUT_FILENO)
    }

    func send(_ object: [String: Any]) {
        guard var data = try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes])
        else {
            log("failed to encode response \(object)")
            return
        }
        data.append(0x0A)
        lock.withLock { _ in
            data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                var offset = 0
                while offset < raw.count {
                    let n = write(fd, base + offset, raw.count - offset)
                    if n < 0 {
                        if errno == EINTR { continue }
                        // The reader is gone; nothing left to do.
                        exit(0)
                    }
                    offset += n
                }
            }
        }
    }

    func ok(_ id: Int, _ extra: [String: Any] = [:]) {
        send(extra.merging(["id": id, "ok": true]) { _, new in new })
    }

    func error(_ id: Int, _ message: String) {
        send(["id": id, "ok": false, "error": message])
    }

    func progress(_ id: Int, _ fraction: Double) {
        send(["id": id, "progress": (min(max(fraction, 0), 1) * 1000).rounded() / 1000])
    }
}

func log(_ message: String) {
    FileHandle.standardError.write(Data("[pandadive-transcribe] \(message)\n".utf8))
}

struct ToolError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

enum Engine: String, Sendable {
    case parakeet, whisper
}

struct ModelRef: Hashable, Sendable, CustomStringConvertible {
    static let parakeetModels = ["parakeet-tdt-0.6b-v3", "parakeet-tdt-0.6b-v2"]

    let engine: Engine
    let model: String

    var description: String { "\(engine.rawValue)/\(model)" }

    init(engine rawEngine: Any?, model rawModel: Any?) throws {
        guard let name = rawEngine as? String, !name.isEmpty else { throw ToolError("missing \"engine\"") }
        guard let engine = Engine(rawValue: name) else {
            throw ToolError("unknown engine \"\(name)\" (expected \"parakeet\" or \"whisper\")")
        }
        guard let model = rawModel as? String, !model.isEmpty else { throw ToolError("missing \"model\"") }
        switch engine {
        case .parakeet:
            guard Self.parakeetModels.contains(model) else {
                throw ToolError(
                    "unknown parakeet model \"\(model)\" (expected one of \(Self.parakeetModels.joined(separator: ", ")))")
            }
        case .whisper:
            let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
            guard model.count <= 128, model.unicodeScalars.allSatisfy(allowed.contains),
                model.contains(where: { $0.isLetter || $0.isNumber })
            else {
                throw ToolError("invalid whisper model name \"\(model)\" (allowed characters: A-Z a-z 0-9 . _ -)")
            }
        }
        self.engine = engine
        self.model = model
    }
}
