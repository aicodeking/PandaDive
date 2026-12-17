import FluidAudio
import Foundation
import Synchronization
import WhisperKit

typealias ProgressSink = @Sendable (Double) -> Void

/// On-disk layout: <root>/<engine>/<model>/ holds everything for one model.
///   parakeet: <root>/parakeet/<id>/<FluidAudio repo folder>/{*.mlmodelc, vocab json}
///   whisper:  <root>/whisper/<name>/hub/models/argmaxinc/whisperkit-coreml/<name>/{*.mlmodelc, ...}
///             plus the tokenizer under <root>/whisper/<name>/hub/models/openai/...
/// A model counts as downloaded only once `completeMarker` is written after a successful download + load.
struct ModelStore: Sendable {
    static let completeMarker = ".pandadive-complete"
    static let whisperRepo = "argmaxinc/whisperkit-coreml"

    let root: URL

    func directory(_ ref: ModelRef) -> URL {
        root.appendingPathComponent(ref.engine.rawValue, isDirectory: true)
            .appendingPathComponent(ref.model, isDirectory: true)
    }

    func parakeetVersion(_ ref: ModelRef) -> (AsrModelVersion, Repo) {
        ref.model == "parakeet-tdt-0.6b-v2" ? (.v2, .parakeetV2) : (.v3, .parakeetV3)
    }

    /// The `to:` directory FluidAudio expects: it stores the repo folder next to it, keyed by its last component.
    func parakeetTarget(_ ref: ModelRef) -> URL {
        directory(ref).appendingPathComponent(parakeetVersion(ref).1.folderName, isDirectory: true)
    }

    func whisperHub(_ ref: ModelRef) -> URL {
        directory(ref).appendingPathComponent("hub", isDirectory: true)
    }

    func whisperFolder(_ ref: ModelRef) -> URL {
        HubApiWrapper(downloadBase: whisperHub(ref))
            .localRepoLocation(HubApiWrapper.Repo(id: Self.whisperRepo))
            .appendingPathComponent(ref.model, isDirectory: true)
    }

    func isDownloaded(_ ref: ModelRef) -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: directory(ref).appendingPathComponent(Self.completeMarker).path) else {
            return false
        }
        switch ref.engine {
        case .parakeet:
            return AsrModels.modelsExist(at: parakeetTarget(ref), version: parakeetVersion(ref).0)
        case .whisper:
            let folder = whisperFolder(ref)
            return ["MelSpectrogram", "AudioEncoder", "TextDecoder"].allSatisfy {
                fm.fileExists(atPath: folder.appendingPathComponent("\($0).mlmodelc").path)
                    || fm.fileExists(atPath: folder.appendingPathComponent("\($0).mlpackage").path)
            }
        }
    }

    func bytes(_ ref: ModelRef) -> Int? {
        let dir = directory(ref)
        guard FileManager.default.fileExists(atPath: dir.path),
            let walker = FileManager.default.enumerator(
                at: dir, includingPropertiesForKeys: [.totalFileAllocatedSizeKey, .isRegularFileKey])
        else { return nil }
        var total = 0
        for case let url as URL in walker {
            let values = try? url.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .isRegularFileKey])
            if values?.isRegularFile == true { total += values?.totalFileAllocatedSize ?? 0 }
        }
        return total
    }

    func markComplete(_ ref: ModelRef) throws {
        try Data().write(to: directory(ref).appendingPathComponent(Self.completeMarker))
    }
}

/// Turns FluidAudio's per-file progress (which restarts at 0 for each model file) into one monotonic fraction.
final class SegmentedProgress: Sendable {
    private struct State {
        var segment = 0
        var lastRaw = 0.0
        var lastSent = 0.0
    }

    private let segments: Double
    private let sink: ProgressSink
    private let state = Mutex(State())

    init(segments: Int, sink: @escaping ProgressSink) {
        self.segments = Double(segments)
        self.sink = sink
    }

    func report(_ raw: Double) {
        let value: Double? = state.withLock { s in
            if raw + 0.5 < s.lastRaw { s.segment += 1 }
            s.lastRaw = raw
            let overall = min(0.99, (Double(s.segment) + raw) / segments)
            guard overall >= s.lastSent + 0.01 else { return nil }
            s.lastSent = overall
            return overall
        }
        if let value { sink(value) }
    }
}

final class FractionThrottle: Sendable {
    private let sink: ProgressSink
    private let last = Mutex(0.0)

    init(sink: @escaping ProgressSink) { self.sink = sink }

    func report(_ raw: Double) {
        let value = min(0.99, raw)
        let send = last.withLock { last in
            guard value >= last + 0.01 else { return false }
            last = value
            return true
        }
        if send { sink(value) }
    }
}

actor Service {
    let store: ModelStore
    private var loaded: ModelRef?
    private var asr: AsrManager?
    private var whisper: WhisperKit?

    init(root: URL) {
        store = ModelStore(root: root)
    }

    /// Downloads (if needed) and loads `ref`, unloading any other model first.
    func ensureLoaded(_ ref: ModelRef, progress: @escaping ProgressSink) async throws {
        if loaded == ref, store.isDownloaded(ref) { return }
        await unload()

        let needsDownload = !store.isDownloaded(ref)
        if needsDownload {
            log("downloading \(ref) into \(store.directory(ref).path)")
            progress(0)
        }
        let start = Date()
        try FileManager.default.createDirectory(at: store.directory(ref), withIntermediateDirectories: true)

        switch ref.engine {
        case .parakeet:
            let (version, _) = store.parakeetVersion(ref)
            let tracker = SegmentedProgress(segments: 5) { progress($0) }
            let handler: (@Sendable (DownloadProgress) -> Void)? =
                needsDownload ? { @Sendable (update: DownloadProgress) in tracker.report(update.fractionCompleted) } : nil
            let models = try await AsrModels.downloadAndLoad(
                to: store.parakeetTarget(ref), version: version, progressHandler: handler)
            let manager = AsrManager(config: .default)
            try await manager.loadModels(models)
            asr = manager
        case .whisper:
            let folder = try await needsDownload ? downloadWhisper(ref, progress: progress) : store.whisperFolder(ref)
            let config = WhisperKitConfig(
                modelFolder: folder.path, tokenizerFolder: store.whisperHub(ref),
                verbose: false, logLevel: .none, prewarm: false, load: true, download: false)
            whisper = try await WhisperKit(config)
        }

        if needsDownload {
            try store.markComplete(ref)
            progress(1)
        }
        loaded = ref
        log(String(format: "loaded %@ in %.2fs%@", ref.description, Date().timeIntervalSince(start),
                   needsDownload ? " (including download)" : ""))
    }

    private func downloadWhisper(_ ref: ModelRef, progress: @escaping ProgressSink) async throws -> URL {
        let hub = HubApiWrapper(downloadBase: store.whisperHub(ref))
        let repo = HubApiWrapper.Repo(id: ModelStore.whisperRepo)
        let glob = "\(ref.model)/*"
        let files = try await hub.getFilenames(from: repo, matching: [glob])
        guard !files.isEmpty else {
            try? FileManager.default.removeItem(at: store.directory(ref))
            throw ToolError("whisper model \"\(ref.model)\" not found in \(ModelStore.whisperRepo)")
        }
        let throttle = FractionThrottle { progress($0) }
        // Hub snapshots skip files already on disk, so retrying resumes after a flaky network drop.
        for attempt in 1... {
            do {
                let snapshot = try await hub.snapshot(from: repo, matching: [glob]) {
                    throttle.report($0.fractionCompleted)
                }
                return snapshot.appendingPathComponent(ref.model, isDirectory: true)
            } catch let error as URLError where attempt < 3 {
                log("whisper download attempt \(attempt) failed (\(error.localizedDescription)); retrying")
            }
        }
        fatalError("unreachable")
    }

    func transcribe(_ ref: ModelRef, wav: URL, progress: @escaping ProgressSink) async throws -> String {
        guard FileManager.default.fileExists(atPath: wav.path) else { throw ToolError("wav not found: \(wav.path)") }
        var samples = try Audio.load(wav)
        guard !samples.isEmpty else { throw ToolError("audio is empty") }
        try await ensureLoaded(ref, progress: progress)

        let start = Date()
        let duration = Double(samples.count) / Audio.sampleRate
        let text: String
        switch ref.engine {
        case .parakeet:
            guard let asr else { throw ToolError("parakeet model not loaded") }
            // Parakeet rejects clips shorter than ~1 s; pad short dictation with silence.
            let minimum = ASRConstants.minimumRequiredSamples(forSampleRate: Int(Audio.sampleRate)) + 1600
            if samples.count < minimum { samples += [Float](repeating: 0, count: minimum - samples.count) }
            var state = TdtDecoderState.make(decoderLayers: await asr.decoderLayerCount)
            text = try await asr.transcribe(samples, decoderState: &state).text
        case .whisper:
            guard let whisper else { throw ToolError("whisper model not loaded") }
            let options = DecodingOptions(
                task: .transcribe, detectLanguage: true, skipSpecialTokens: true, withoutTimestamps: true,
                chunkingStrategy: .vad)
            let results = try await whisper.transcribe(audioArray: samples, decodeOptions: options)
            text = results.map(\.text).joined(separator: " ")
        }
        let elapsed = Date().timeIntervalSince(start)
        log(String(format: "transcribed %.2fs of audio with %@ in %.2fs", duration, ref.description, elapsed))
        return text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    func delete(_ ref: ModelRef) async throws {
        if loaded == ref { await unload() }
        let dir = store.directory(ref)
        if FileManager.default.fileExists(atPath: dir.path) {
            try FileManager.default.removeItem(at: dir)
            log("deleted \(ref)")
        }
    }

    private func unload() async {
        if let asr { await asr.cleanup() }
        if let whisper { await whisper.unloadModels() }
        asr = nil
        whisper = nil
        if let current = loaded { log("unloaded \(current)") }
        loaded = nil
    }
}
