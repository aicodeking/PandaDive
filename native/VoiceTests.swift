import AVFoundation

@MainActor
private final class FakeSession: VoiceSession {
    var speech: (@MainActor (Bool) -> Void)?
    var microphone: (@MainActor (Bool) -> Void)?
    var event: (@MainActor (VoiceEvent) -> Void)?
    var failStartup = false
    var closes = 0

    func authorizeSpeech(_ reply: @escaping @MainActor (Bool) -> Void) { speech = reply }
    func authorizeMicrophone(_ reply: @escaping @MainActor (Bool) -> Void) { microphone = reply }
    func listen(_ emit: @escaping @MainActor (VoiceEvent) -> Void) throws {
        event = emit
        if failStartup { throw CocoaError(.fileReadUnknown) }
    }

    func allow() {
        speech!(true)
        microphone!(true)
    }

    func close() {
        closes += 1
        // Model a callback delivered synchronously by task cancellation.
        event?(.failure("cancelled"))
    }
}

@main @MainActor
struct VoiceTests {
    static var passed = 0
    static func pass(_ name: String) {
        passed += 1
        print("PASS", name)
    }

    static func main() async {
        inputTests()
        catalogTests()
        await clientTests()
        await recordingTests()
        print("\(passed) passed, 0 failed, 0 skipped")
    }

    static func inputTests() {
        var sessions: [FakeSession] = []
        let voice = VoiceInput(makeSession: {
            let session = FakeSession()
            sessions.append(session)
            return session
        })
        var texts: [String] = []
        var ends: [String?] = []
        @MainActor func start() -> FakeSession {
            texts = []
            ends = []
            voice.start(onText: { texts.append($0) }, onEnd: { ends.append($0) })
            return sessions.last!
        }

        voice.stop()
        precondition(sessions.isEmpty)
        pass("no session before start")

        let pending = start()
        voice.cancel()
        pending.speech!(true)
        precondition(pending.microphone == nil && pending.closes == 1 && ends.isEmpty)
        pass("cancel during speech authorization")

        let waiting = start()
        waiting.speech!(true)
        voice.stop()
        waiting.microphone!(true)
        precondition(waiting.event == nil && ends == [nil])
        pass("stop during microphone authorization")

        let denied = start()
        denied.speech!(false)
        precondition(denied.microphone == nil && ends.count == 1 && ends[0] != nil)
        pass("speech denial")

        let muted = start()
        muted.speech!(true)
        muted.microphone!(false)
        precondition(muted.event == nil && ends.count == 1 && ends[0] != nil)
        pass("microphone denial")

        let partial = start()
        partial.allow()
        partial.event!(.transcript("open", final: false))
        partial.event!(.transcript("open notes", final: false))
        precondition(ends.isEmpty)
        voice.stop()
        voice.stop()
        partial.event!(.transcript("late", final: true))
        precondition(texts == ["open", "open notes"] && ends == [nil])
        pass("stop retains partial and ignores late final")

        let replaced = start()
        replaced.allow()
        let fresh = start()
        fresh.allow()
        replaced.event!(.failure("late"))
        replaced.event!(.transcript("stale", final: true))
        fresh.event!(.transcript("new", final: true))
        precondition(texts == ["new"] && ends == [nil])
        pass("restart isolates old callbacks and final completes once")

        let interrupted = start()
        interrupted.allow()
        interrupted.event!(.failure("audio changed"))
        interrupted.event!(.failure("late"))
        precondition(ends == ["audio changed"])
        pass("interruption")

        let broken = start()
        broken.failStartup = true
        broken.allow()
        precondition(ends.count == 1 && ends[0] != nil && broken.closes == 1)
        pass("startup failure cleanup")

        let cancelled = start()
        cancelled.allow()
        voice.cancel()
        cancelled.event!(.transcript("late", final: false))
        precondition(texts.isEmpty && ends.isEmpty)
        pass("silent cancellation")

        let released = FakeSession()
        var ephemeral: VoiceInput? = VoiceInput(makeSession: { released })
        ephemeral?.start(onText: { _ in fatalError() }, onEnd: { _ in fatalError() })
        released.allow()
        ephemeral = nil
        precondition(released.closes == 1 && sessions.allSatisfy { $0.closes == 1 })
        pass("release and exactly-once cleanup")
    }
}

/// Buffers values until a test awaits them, so ordering never depends on timing.
@MainActor
private final class Inbox<T> {
    private var items: [T] = []
    private var waiter: CheckedContinuation<T, Never>?

    func send(_ value: T) {
        if let waiter {
            self.waiter = nil
            waiter.resume(returning: value)
        } else { items.append(value) }
    }

    func next() async -> T {
        if !items.isEmpty { return items.removeFirst() }
        return await withCheckedContinuation { waiter = $0 }
    }
}

private final class FakeHelper: TranscriberProcess, @unchecked Sendable {
    let onLine: @Sendable (Data) -> Void
    let onExit: @Sendable () -> Void
    var requests: [[String: Any]] = []
    var script: (FakeHelper, [String: Any]) -> Void = { _, _ in }
    var terminated = false

    init(onLine: @escaping @Sendable (Data) -> Void, onExit: @escaping @Sendable () -> Void) {
        self.onLine = onLine
        self.onExit = onExit
    }

    func send(_ line: Data) throws {
        precondition(line.last == 0x0A && line.dropLast().firstIndex(of: 0x0A) == nil)
        let request = try JSONSerialization.jsonObject(with: line) as! [String: Any]
        requests.append(request)
        script(self, request)
    }

    func reply(_ json: String) { onLine(Data(json.utf8)) }
    func terminate() { terminated = true }
}

@MainActor
private final class FakeTranscriber: SpeechTranscribing {
    var downloaded: Bool
    var text: String
    var failure: String?
    var downloadFailure: String?
    var hold = false
    var downloads = 0
    var wavs: [URL] = []
    let events = Inbox<String>()
    private var gate: CheckedContinuation<Void, Never>?

    init(downloaded: Bool, text: String = "") {
        self.downloaded = downloaded
        self.text = text
    }

    func release() {
        gate?.resume()
        gate = nil
    }

    func status(_ model: DictationModel) async throws -> TranscriberStatus {
        events.send("status")
        return TranscriberStatus(downloaded: downloaded, bytes: nil)
    }

    func download(_ model: DictationModel, progress: @escaping @MainActor (Double) -> Void) async throws {
        downloads += 1
        events.send("download")
        if let downloadFailure { throw TranscriberError(downloadFailure) }
        progress(0.42)
        progress(1)
        downloaded = true
    }

    func transcribe(_ model: DictationModel, wav: URL,
                    progress: @escaping @MainActor (Double) -> Void) async throws -> String {
        precondition(FileManager.default.fileExists(atPath: wav.path))
        wavs.append(wav)
        events.send("transcribe")
        if hold { await withCheckedContinuation { gate = $0 } }
        if let failure { throw TranscriberError(failure) }
        return text
    }

    func delete(_ model: DictationModel) async throws {}
}

@MainActor
private final class FakeRecorder: AudioRecorder {
    var allow = true
    var starts = 0
    var stops = 0
    var failure: (@MainActor (String) -> Void)?

    func authorize(_ reply: @escaping @MainActor (Bool) -> Void) { reply(allow) }
    func start(writingTo url: URL, onFailure: @escaping @MainActor (String) -> Void) throws {
        starts += 1
        failure = onFailure
        precondition(FileManager.default.createFile(atPath: url.path, contents: Data("RIFF".utf8)))
    }
    func stop() { stops += 1 }
}

extension VoiceTests {
    static func catalogTests() {
        let ids = DictationModel.catalog.map(\.id)
        precondition(ids == ["parakeet-tdt-0.6b-v3", "parakeet-tdt-0.6b-v2", "openai_whisper-large-v3-v20240930_turbo",
                             "openai_whisper-small", "openai_whisper-base", "openai_whisper-tiny", "apple"])
        precondition(DictationModel.standard.id == "parakeet-tdt-0.6b-v3" && DictationModel.standard.engine == .parakeet)
        precondition(DictationModel.catalog.filter(\.recommended).map(\.id) == ["parakeet-tdt-0.6b-v3"])
        precondition(DictationModel.standard.languages == "25 languages")
        precondition(DictationModel.catalog.allSatisfy { !$0.name.isEmpty && !$0.size.isEmpty && !$0.blurb.isEmpty })
        precondition(DictationModel.resolve("apple").engine == .apple)
        let suite = "pandadive.voicetests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        precondition(DictationPreferences.key == "dictationModel")
        precondition(DictationPreferences.selected(defaults).id == DictationModel.defaultID)
        DictationPreferences.select(DictationModel.resolve("openai_whisper-tiny"), defaults)
        precondition(defaults.string(forKey: "dictationModel") == "openai_whisper-tiny")
        precondition(DictationPreferences.selected(defaults).engine == .whisper)
        defaults.set("../../etc", forKey: "dictationModel")
        precondition(DictationPreferences.selected(defaults).id == DictationModel.defaultID)
        pass("catalog default and persisted selection")

        for name in ["openai_whisper-medium", "distil-whisper_distil-large-v3", "openai_whisper-large-v3_947MB", "a.b_c-9"] {
            precondition(DictationModel.isValidCustomName(name), name)
        }
        for name in ["", "a b", "../x", "x/y", "..", ".", "whisper;rm", "é", String(repeating: "a", count: 129)] {
            precondition(!DictationModel.isValidCustomName(name), name)
            precondition(DictationModel.custom(name) == nil)
        }
        let custom = DictationModel.custom("  openai_whisper-medium ")!
        precondition(custom.id == "openai_whisper-medium" && custom.engine == .whisper && custom.custom)
        precondition(DictationModel.custom("openai_whisper-tiny")?.custom == false)
        precondition(DictationModel.resolve("openai_whisper-medium") == custom)
        DictationPreferences.setCustomModels([custom, DictationModel.standard], defaults)
        precondition(DictationPreferences.customModels(defaults) == [custom])
        pass("custom whisper name validation")

        let override = TranscriberClient.helperURL(environment: ["PANDADIVE_TRANSCRIBER": "/tmp/fake-helper"],
                                                   bundle: URL(fileURLWithPath: "/Applications/PandaDive.app"))
        let bundled = TranscriberClient.helperURL(environment: [:], bundle: URL(fileURLWithPath: "/Applications/PandaDive.app"))
        precondition(override.path == "/tmp/fake-helper")
        precondition(bundled.path == "/Applications/PandaDive.app/Contents/Helpers/pandadive-transcribe")
        precondition(TranscriberClient.modelsDirectory.path.hasSuffix("Library/Application Support/PandaDive/SpeechModels"))
        pass("helper path and models directory")
    }

    static func clientTests() async {
        var helpers: [FakeHelper] = []
        var script: (FakeHelper, [String: Any]) -> Void = { _, _ in }
        var launchError: Error?
        let client = TranscriberClient { onLine, onExit in
            if let launchError { throw launchError }
            let helper = FakeHelper(onLine: onLine, onExit: onExit)
            helper.script = { script($0, $1) }
            helpers.append(helper)
            return helper
        }
        let parakeet = DictationModel.standard
        let tiny = DictationModel.resolve("openai_whisper-tiny")

        // Answer both requests in reverse order once the second arrives.
        script = { helper, _ in
            guard helper.requests.count == 2 else { return }
            for request in helper.requests.reversed() {
                let id = request["id"] as! Int
                if request["op"] as? String == "status" {
                    helper.reply(#"{"id":\#(id),"ok":true,"downloaded":true,"bytes":1234}"#)
                } else {
                    helper.reply(#"{"id":\#(id),"ok":true,"text":"hello panda"}"#)
                }
            }
        }
        let first = Task { try await client.status(parakeet) }
        let second = Task { try await client.transcribe(tiny, wav: URL(fileURLWithPath: "/tmp/clip.wav")) }
        let status = try! await first.value
        let text = try! await second.value
        precondition(status == TranscriberStatus(downloaded: true, bytes: 1234) && text == "hello panda")
        precondition(helpers.count == 1 && client.launches == 1)
        let requests = helpers[0].requests
        let ids = Set(requests.map { $0["id"] as! Int })
        precondition(ids.count == 2)
        let transcribe = requests.first { $0["op"] as? String == "transcribe" }!
        precondition(transcribe["engine"] as? String == "whisper" && transcribe["model"] as? String == "openai_whisper-tiny"
                     && transcribe["wav"] as? String == "/tmp/clip.wav")
        let check = requests.first { $0["op"] as? String == "status" }!
        precondition(check["engine"] as? String == "parakeet" && check["model"] as? String == "parakeet-tdt-0.6b-v3"
                     && check["wav"] == nil)
        pass("helper replies matched by id")

        script = { helper, request in
            let id = request["id"] as! Int
            helper.reply("not json")
            helper.reply(#"{"id":999,"ok":true}"#)
            helper.reply(#"{"id":\#(id),"progress":0.25}"#)
            helper.reply(#"{"id":\#(id),"progress":0.5}"#)
            helper.reply(#"{"id":\#(id),"ok":true}"#)
        }
        var progress: [Double] = []
        try! await client.download(parakeet) { progress.append($0) }
        precondition(progress == [0.25, 0.5] && helpers.count == 1)
        pass("download progress and stray lines")

        script = { helper, request in
            helper.reply(#"{"id":\#(request["id"] as! Int),"ok":false,"error":"Model is in use"}"#)
        }
        do {
            try await client.delete(parakeet)
            preconditionFailure("delete should fail")
        } catch {
            precondition(error as? TranscriberError == TranscriberError("Model is in use"))
        }
        pass("helper error message")

        script = { helper, request in
            if request["op"] as? String == "transcribe" { helper.onExit() }
        }
        let crashed = Task { try await client.transcribe(parakeet, wav: URL(fileURLWithPath: "/tmp/a.wav")) }
        do {
            _ = try await crashed.value
            preconditionFailure("crash should fail the request")
        } catch {
            precondition(error.localizedDescription == TranscriberClient.crashMessage)
        }
        script = { helper, request in
            let id = request["id"] as! Int
            helpers[0].reply(#"{"id":\#(id),"ok":true,"downloaded":true}"#)
            helpers[0].onExit()
            helper.reply(#"{"id":\#(id),"ok":true,"downloaded":false}"#)
        }
        let restarted = try! await client.status(parakeet)
        precondition(!restarted.downloaded && helpers.count == 2 && client.launches == 2)
        pass("crash fails in-flight request and restarts helper")

        client.shutdown()
        precondition(helpers[1].terminated)
        launchError = TranscriberError("The speech helper is missing.")
        do {
            _ = try await client.status(parakeet)
            preconditionFailure("launch should fail")
        } catch {
            precondition(error.localizedDescription == "The speech helper is missing.")
        }
        do {
            _ = try await client.status(DictationModel.resolve("apple"))
            preconditionFailure("apple has no helper")
        } catch {}
        pass("launch failure and shutdown")
    }

    static func recordingTests() async {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("voicetests-\(UUID().uuidString)")
        try! FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        var counter = 0
        var files: [URL] = []
        let transcriber = FakeTranscriber(downloaded: true, text: "  hello panda \n")
        let recorder = FakeRecorder()
        var model = DictationModel.standard
        let voice = VoiceInput(makeSession: {
            RecordingVoiceSession(model: model, transcriber: transcriber, recorder: recorder, temporaryURL: {
                counter += 1
                let url = directory.appendingPathComponent("clip-\(counter).wav")
                files.append(url)
                return url
            })
        })
        var texts: [String] = []
        var statuses: [String] = []
        let ends = Inbox<String?>()
        func start() {
            texts = []
            statuses = []
            voice.start(onText: { texts.append($0) }, onEnd: { ends.send($0) }, onStatus: { statuses.append($0) })
        }
        func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

        start()
        precondition(recorder.starts == 1 && exists(files[0]))
        voice.stop()
        voice.stop()
        precondition(recorder.stops == 1)
        let end = await ends.next()
        precondition(end == nil && texts == ["hello panda"] && statuses == ["Transcribing…"])
        precondition(transcriber.wavs == [files[0]] && !exists(files[0]) && transcriber.downloads == 0)
        pass("stop transcribes into the draft and deletes the clip")

        start()
        voice.cancel()
        precondition(recorder.stops == 2 && !exists(files[1]))
        pass("cancel while recording discards the clip")

        while (await transcriber.events.next()) != "transcribe" {}
        transcriber.hold = true
        start()
        voice.stop()
        while (await transcriber.events.next()) != "transcribe" {}
        voice.cancel()
        transcriber.hold = false
        transcriber.release()
        transcriber.text = "second"
        start()
        voice.stop()
        let next = await ends.next()
        precondition(next == nil && texts == ["second"] && !exists(files[2]) && !exists(files[3]))
        pass("cancel during transcription drops the result")

        while (await transcriber.events.next()) != "transcribe" {}
        transcriber.failure = "Couldn’t read the recording."
        start()
        voice.stop()
        let failed = await ends.next()
        precondition(failed == "Couldn’t read the recording." && texts.isEmpty && !exists(files[4]))
        transcriber.failure = nil
        pass("transcription failure ends with a message")

        recorder.allow = false
        start()
        let denied = await ends.next()
        precondition(denied?.contains("Microphone") == true && recorder.starts == 5)
        recorder.allow = true
        pass("microphone permission only")

        while (await transcriber.events.next()) != "transcribe" {}
        model = DictationModel.resolve("parakeet-tdt-0.6b-v2")
        transcriber.downloaded = false
        transcriber.text = "downloaded"
        start()
        let checked = await transcriber.events.next(), fetched = await transcriber.events.next()
        precondition(checked == "status" && fetched == "download")
        precondition(statuses == ["Downloading Parakeet… 0%", "Downloading Parakeet… 42%", "Downloading Parakeet… 100%", ""])
        voice.stop()
        let downloaded = await ends.next()
        precondition(downloaded == nil && texts == ["downloaded"] && transcriber.downloads == 1)
        precondition(statuses.last == "Transcribing…")
        start()
        voice.stop()
        _ = await ends.next()
        precondition(transcriber.downloads == 1)
        pass("first use downloads the model with progress")

        while (await transcriber.events.next()) != "transcribe" {}
        transcriber.downloaded = false
        transcriber.downloadFailure = "No internet connection."
        start()
        let offline = await ends.next()
        precondition(offline == "No internet connection." && texts.isEmpty && !exists(files.last!))
        pass("download failure ends dictation")

        start()
        recorder.failure?("Audio input changed. Start dictation again.")
        let changed = await ends.next()
        precondition(changed == "Audio input changed. Start dictation again." && !exists(files.last!))
        pass("recorder failure ends dictation")

        let wav = directory.appendingPathComponent("convert.wav")
        let output = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: WAVRecorder.sampleRate, channels: 1, interleaved: false)!
        let source = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        let writer = try! AVAudioFile(forWriting: wav, settings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: WAVRecorder.sampleRate, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsBigEndianKey: false,
        ], commonFormat: .pcmFormatFloat32, interleaved: false)
        let converter = AVAudioConverter(from: source, to: output)!
        converter.downmix = true
        let sink = WAVSink(file: writer, converter: converter, format: output)
        for _ in 0..<10 {
            let buffer = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: 4800)!
            buffer.frameLength = 4800
            for channel in 0..<2 {
                for frame in 0..<4800 { buffer.floatChannelData![channel][frame] = sin(Float(frame) * 0.05) * 0.5 }
            }
            sink.append(buffer)
        }
        sink.end()
        sink.append(AVAudioPCMBuffer(pcmFormat: source, frameCapacity: 16)!)
        let reader = try! AVAudioFile(forReading: wav)
        let header = try! FileHandle(forReadingFrom: wav).read(upToCount: 4)
        precondition(header == Data("RIFF".utf8))
        precondition(reader.fileFormat.sampleRate == 16_000 && reader.fileFormat.channelCount == 1)
        precondition(reader.fileFormat.commonFormat == .pcmFormatFloat32)
        precondition(abs(Int(reader.length) - 16_000) < 400, "\(reader.length) frames")
        pass("wav sink writes 16 kHz mono Float32")
    }
}
