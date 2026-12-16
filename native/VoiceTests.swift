import Foundation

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

@main
struct VoiceTests {
    @MainActor static func main() {
        var passed = 0
        func pass(_ name: String) {
            passed += 1
            print("PASS", name)
        }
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
        print("\(passed) passed, 0 skipped")
    }
}
