import AVFoundation
import Speech

enum VoiceEvent {
    case transcript(String, final: Bool)
    case failure(String)
}

@MainActor
protocol VoiceSession: AnyObject {
    func authorizeSpeech(_ reply: @escaping @MainActor (Bool) -> Void)
    func authorizeMicrophone(_ reply: @escaping @MainActor (Bool) -> Void)
    func listen(_ emit: @escaping @MainActor (VoiceEvent) -> Void) throws
    func close()
}

@MainActor
final class VoiceInput {
    private let makeSession: () -> VoiceSession
    private var session: VoiceSession?
    private var onEnd: (@MainActor (String?) -> Void)?
    private var generation = 0

    convenience init() { self.init(makeSession: { LocalVoiceSession() }) }
    init(makeSession: @escaping @MainActor () -> VoiceSession) {
        self.makeSession = makeSession
    }

    isolated deinit { session?.close() }

    func start(onText: @escaping @MainActor (String) -> Void,
               onEnd: @escaping @MainActor (String?) -> Void) {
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
                            if final && self.generation == id { self.stop() }
                        case let .failure(message):
                            self.finish(message)
                        }
                    }
                } catch {
                    if self.generation == id { self.finish(error.localizedDescription) }
                }
            }
        }
    }

    // Each partial already replaced the draft. Stop commits that draft immediately.
    func stop() { finish(nil) }

    func cancel() {
        generation += 1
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
