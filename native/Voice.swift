import AVFoundation
import Speech

enum VoiceEvent {
    case transcript(String, final: Bool)
    case failure(String)
    /// Progress for the status line. Empty restores the listening hint.
    case status(String)
}

@MainActor
protocol VoiceSession: AnyObject {
    func authorizeSpeech(_ reply: @escaping @MainActor (Bool) -> Void)
    func authorizeMicrophone(_ reply: @escaping @MainActor (Bool) -> Void)
    func listen(_ emit: @escaping @MainActor (VoiceEvent) -> Void) throws
    /// True when the session will emit a final transcript or failure later (e.g. after transcribing).
    func finishListening() -> Bool
    func close()
}

extension VoiceSession {
    func finishListening() -> Bool { false }
}

@MainActor
final class VoiceInput {
    private let makeSession: () -> VoiceSession
    private var session: VoiceSession?
    private var onEnd: (@MainActor (String?) -> Void)?
    private var generation = 0
    private var stopping = false

    convenience init() { self.init(makeSession: { VoiceInput.session(for: DictationPreferences.selected()) }) }

    static func session(for model: DictationModel) -> VoiceSession {
        model.engine == .apple ? LocalVoiceSession() :
            RecordingVoiceSession(model: model, transcriber: TranscriberClient.shared, recorder: WAVRecorder())
    }

    init(makeSession: @escaping @MainActor () -> VoiceSession) {
        self.makeSession = makeSession
    }

    isolated deinit { session?.close() }

    func start(onText: @escaping @MainActor (String) -> Void,
               onEnd: @escaping @MainActor (String?) -> Void,
               onStatus: @escaping @MainActor (String) -> Void = { _ in }) {
        cancel()
        let id = generation
        let current = makeSession()
        session = current
        self.onEnd = onEnd
        current.authorizeSpeech { [weak self] granted in
            guard let self, self.generation == id else { return }
            guard granted else {
                self.finish("Allow Speech Recognition in Privacy & Security to use dictation.")
                return
            }
            self.session?.authorizeMicrophone { [weak self] granted in
                guard let self, self.generation == id else { return }
                guard granted else {
                    self.finish("Allow Microphone access in Privacy & Security to use dictation.")
                    return
                }
                do {
                    try self.session?.listen { [weak self] event in
                        guard let self, self.generation == id else { return }
                        switch event {
                        case let .transcript(text, final):
                            if !text.isEmpty { onText(text) }
                            // onText may itself cancel or start another session.
                            if final && self.generation == id { self.finish(nil) }
                        case let .failure(message):
                            self.finish(message)
                        case let .status(text):
                            onStatus(text)
                        }
                    }
                } catch {
                    if self.generation == id { self.finish(error.localizedDescription) }
                }
            }
        }
    }

    // Each partial already replaced the draft. Stop commits that draft immediately,
    // unless the session still has to transcribe; then its final transcript ends it.
    // A second stop while transcribing is ignored.
    func stop() {
        if session != nil {
            guard !stopping else { return }
            stopping = true
            if session?.finishListening() == true { return }
        }
        finish(nil)
    }

    func cancel() {
        generation += 1
        stopping = false
        let previous = session
        session = nil
        onEnd = nil
        previous?.close()
    }

    private func finish(_ error: String?) {
        let callback = onEnd
        cancel()
        callback?(error)
    }
}

// The tap runs on an audio thread. Serialize endAudio with any in-flight append.
private final class VoiceBufferSink: @unchecked Sendable {
    private let lock = NSLock()
    private var request: SFSpeechAudioBufferRecognitionRequest?

    init(_ request: SFSpeechAudioBufferRecognitionRequest) { self.request = request }

    func append(_ buffer: AVAudioPCMBuffer) {
        lock.withLock { request?.append(buffer) }
    }

    func end() {
        lock.withLock {
            request?.endAudio()
            request = nil
        }
    }
}

@MainActor
private final class LocalVoiceSession: VoiceSession {
    private var engine: AVAudioEngine?
    private var sink: VoiceBufferSink?
    private var recognizer: SFSpeechRecognizer?
    private var task: SFSpeechRecognitionTask?
    private var observer: NSObjectProtocol?
    private var tapped = false

    func authorizeSpeech(_ reply: @escaping @MainActor (Bool) -> Void) {
        SFSpeechRecognizer.requestAuthorization { status in
            DispatchQueue.main.async { reply(status == .authorized) }
        }
    }

    func authorizeMicrophone(_ reply: @escaping @MainActor (Bool) -> Void) {
        AVCaptureDevice.requestAccess(for: .audio) { granted in
            DispatchQueue.main.async { reply(granted) }
        }
    }

    func listen(_ emit: @escaping @MainActor (VoiceEvent) -> Void) throws {
        guard let recognizer = SFSpeechRecognizer(),
              recognizer.supportsOnDeviceRecognition, recognizer.isAvailable else {
            emit(.failure("On-device speech recognition is unavailable for the current language."))
            return
        }
        self.recognizer = recognizer
        let engine = AVAudioEngine()
        self.engine = engine
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            emit(.failure("No microphone is available."))
            return
        }
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = true
        let sink = VoiceBufferSink(request)
        self.sink = sink
        observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { _ in
            DispatchQueue.main.async { emit(.failure("Audio input changed. Start dictation again.")) }
        }
        #if compiler(>=6.4)
        if #available(macOS 27, *) {
            try input.installAudioTap(onBus: 0, bufferSize: 1024, format: nil) { buffer, _ in
                sink.append(AVAudioPCMBuffer(copying: buffer))
            }
        } else {
            installLegacyTap(input, sink)
        }
        #else
        installLegacyTap(input, sink)
        #endif
        tapped = true
        task = recognizer.recognitionTask(with: request) { result, error in
            let text = result?.bestTranscription.formattedString
            let final = result?.isFinal == true
            let failure = error?.localizedDescription
            DispatchQueue.main.async {
                if let text { emit(.transcript(text, final: final)) }
                if let failure, !final { emit(.failure(failure)) }
            }
        }
        try engine.start()
    }

    @available(macOS, deprecated: 27)
    private func installLegacyTap(_ input: AVAudioInputNode, _ sink: VoiceBufferSink) {
        input.installTap(onBus: 0, bufferSize: 1024, format: nil) { @Sendable buffer, _ in sink.append(buffer) }
    }

    func close() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        engine?.stop()
        if tapped { engine?.inputNode.removeTap(onBus: 0) }
        tapped = false
        sink?.end()
        sink = nil
        task?.cancel()
        task = nil
        recognizer = nil
        engine = nil
    }
}

/// Records the microphone to a 16 kHz mono Float32 WAV for the speech helper.
@MainActor
protocol AudioRecorder: AnyObject {
    func authorize(_ reply: @escaping @MainActor (Bool) -> Void)
    func start(writingTo url: URL, onFailure: @escaping @MainActor (String) -> Void) throws
    /// Stops and closes the file so it can be read.
    func stop()
}

/// Parakeet and Whisper: record, then transcribe the whole clip with the helper on stop.
@MainActor
final class RecordingVoiceSession: VoiceSession {
    let model: DictationModel
    private let transcriber: SpeechTranscribing
    private let recorder: AudioRecorder
    private let makeURL: () -> URL
    private var emit: (@MainActor (VoiceEvent) -> Void)?
    private var file: URL?
    private var download: Task<String?, Never>?
    private var work: Task<Void, Never>?
    private var recording = false
    private var closed = false

    init(model: DictationModel, transcriber: SpeechTranscribing, recorder: AudioRecorder,
         temporaryURL: @escaping () -> URL = {
             FileManager.default.temporaryDirectory.appendingPathComponent("pandadive-dictation-\(UUID().uuidString).wav")
         }) {
        self.model = model
        self.transcriber = transcriber
        self.recorder = recorder
        makeURL = temporaryURL
    }

    // Only the microphone is needed; the helper does the recognition.
    func authorizeSpeech(_ reply: @escaping @MainActor (Bool) -> Void) { reply(true) }
    func authorizeMicrophone(_ reply: @escaping @MainActor (Bool) -> Void) { recorder.authorize(reply) }

    func listen(_ emit: @escaping @MainActor (VoiceEvent) -> Void) throws {
        self.emit = emit
        let url = makeURL()
        file = url
        try recorder.start(writingTo: url) { [weak self] message in self?.send(.failure(message)) }
        recording = true
        let model = model, transcriber = transcriber
        // First use downloads the model while the user speaks.
        download = Task { [weak self] in
            do {
                guard try await !transcriber.status(model).downloaded else { return nil }
                self?.progress(0)
                try await transcriber.download(model) { self?.progress($0) }
                if self?.recording == true { self?.send(.status("")) }
                return nil
            } catch {
                if self?.recording == true { self?.send(.failure(error.localizedDescription)) }
                return error.localizedDescription
            }
        }
    }

    func finishListening() -> Bool {
        guard recording, !closed else { return false }
        recording = false
        recorder.stop()
        work = Task { [weak self] in await self?.transcribe() }
        return true
    }

    private func transcribe() async {
        if let failure = await download?.value {
            send(.failure(failure))
            removeFile()
            return
        }
        guard let file, !closed else { removeFile(); return }
        send(.status("Transcribing…"))
        do {
            let text = try await transcriber.transcribe(model, wav: file) { [weak self] in self?.progress($0) }
            removeFile()
            send(.transcript(text.trimmingCharacters(in: .whitespacesAndNewlines), final: true))
        } catch {
            removeFile()
            send(.failure(error.localizedDescription))
        }
    }

    private func progress(_ value: Double) {
        send(.status("Downloading \(model.engine.family)… \(Int((value * 100).rounded(.down)))%"))
    }

    private func send(_ event: VoiceEvent) {
        guard !closed else { return }
        emit?(event)
    }

    private func removeFile() {
        if let file { try? FileManager.default.removeItem(at: file) }
        file = nil
    }

    func close() {
        guard !closed else { return }
        closed = true
        emit = nil
        if recording { recorder.stop() }
        recording = false
        download?.cancel()
        // An in-flight transcription removes the file once the helper is done with it.
        if work == nil { removeFile() }
    }
}

// Converts tap buffers to the output format and writes them, serialized with end().
final class WAVSink: @unchecked Sendable {
    private let lock = NSLock()
    private let converter: AVAudioConverter
    private let format: AVAudioFormat
    private var file: AVAudioFile?

    init(file: AVAudioFile, converter: AVAudioConverter, format: AVAudioFormat) {
        self.file = file
        self.converter = converter
        self.format = format
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        lock.withLock {
            guard let file, buffer.frameLength > 0 else { return }
            let ratio = format.sampleRate / buffer.format.sampleRate
            let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 64
            guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return }
            nonisolated(unsafe) var fed = false
            var error: NSError?
            converter.convert(to: output, error: &error) { _, status in
                if fed {
                    status.pointee = .noDataNow
                    return nil
                }
                fed = true
                status.pointee = .haveData
                return buffer
            }
            if error == nil, output.frameLength > 0 { try? file.write(from: output) }
        }
    }

    func end() {
        lock.withLock {
            file?.close()
            file = nil
        }
    }
}

@MainActor
final class WAVRecorder: AudioRecorder {
    static let sampleRate = 16_000.0
    private var engine: AVAudioEngine?
    private var sink: WAVSink?
    private var observer: NSObjectProtocol?
    private var tapped = false

    func authorize(_ reply: @escaping @MainActor (Bool) -> Void) {
        AVCaptureDevice.requestAccess(for: .audio) { granted in
            DispatchQueue.main.async { reply(granted) }
        }
    }

    func start(writingTo url: URL, onFailure: @escaping @MainActor (String) -> Void) throws {
        let engine = AVAudioEngine()
        self.engine = engine
        let input = engine.inputNode
        let source = input.outputFormat(forBus: 0)
        guard source.sampleRate > 0, source.channelCount > 0 else {
            throw TranscriberError("No microphone is available.")
        }
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Self.sampleRate,
                                         channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: source, to: format) else {
            throw TranscriberError("Couldn’t prepare audio recording.")
        }
        converter.downmix = true
        let file = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: Self.sampleRate, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ], commonFormat: .pcmFormatFloat32, interleaved: false)
        let sink = WAVSink(file: file, converter: converter, format: format)
        self.sink = sink
        observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { _ in
            DispatchQueue.main.async { onFailure("Audio input changed. Start dictation again.") }
        }
        #if compiler(>=6.4)
        if #available(macOS 27, *) {
            try input.installAudioTap(onBus: 0, bufferSize: 4096, format: nil) { buffer, _ in
                sink.append(AVAudioPCMBuffer(copying: buffer))
            }
        } else {
            installLegacyTap(input, sink)
        }
        #else
        installLegacyTap(input, sink)
        #endif
        tapped = true
        do { try engine.start() } catch {
            stop()
            throw error
        }
    }

    @available(macOS, deprecated: 27)
    private func installLegacyTap(_ input: AVAudioInputNode, _ sink: WAVSink) {
        input.installTap(onBus: 0, bufferSize: 4096, format: nil) { @Sendable buffer, _ in sink.append(buffer) }
    }

    func stop() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        engine?.stop()
        if tapped { engine?.inputNode.removeTap(onBus: 0) }
        tapped = false
        sink?.end()
        sink = nil
        engine = nil
    }
}
