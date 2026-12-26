import Foundation

enum StreamPacket {
    private static func pack(_ magic: String, _ header: [String: Any], _ payload: Data) throws -> Data {
        let json = try JSONSerialization.data(withJSONObject: header, options: .sortedKeys)
        var packet = Data(magic.utf8)
        withUnsafeBytes(of: UInt32(json.count).bigEndian) { packet.append(contentsOf: $0) }
        packet.append(json)
        packet.append(payload)
        return packet
    }

    static func video(_ jpeg: Data, id: Int, width: Int, height: Int, milliseconds: Int) throws -> Data {
        try pack("PDV3", ["frame_id": id, "w": width, "h": height, "t_ms": milliseconds, "codec": "jpeg"], jpeg)
    }

    static func audio(_ pcm: Data, final: Bool = false) throws -> Data {
        guard (1...128000).contains(pcm.count / 2), pcm.count.isMultiple(of: 2) else {
            throw VisionFailure.message("Expected up to eight seconds of mono PCM16.")
        }
        return try pack("PDA3", ["samples": pcm.count / 2, "rate": 16000, "channels": 1,
                                 "format": "s16le", "final": final], pcm)
    }
}

@MainActor protocol WebSocketTransport: AnyObject, Sendable {
    func open(_ request: URLRequest) throws
    func send(_ message: URLSessionWebSocketTask.Message) async throws
    func receive() async throws -> Data
    /// Must unblock pending sends and receives.
    func close()
}

@MainActor private final class NativeSocket: WebSocketTransport {
    private var task: URLSessionWebSocketTask?

    func open(_ request: URLRequest) {
        task = HTTPVisionClient.session.webSocketTask(with: request)
        task?.resume()
    }

    func send(_ message: URLSessionWebSocketTask.Message) async throws {
        guard let task else { throw URLError(.notConnectedToInternet) }
        try await withTaskCancellationHandler {
            try await task.send(message)
        } onCancel: { task.cancel() }
    }

    func receive() async throws -> Data {
        guard let task else { throw URLError(.notConnectedToInternet) }
        let message = try await withTaskCancellationHandler {
            try await task.receive()
        } onCancel: { task.cancel() }
        switch message {
        case .string(let text): return Data(text.utf8)
        case .data(let data): return data
        @unknown default: throw URLError(.cannotParseResponse)
        }
    }

    func close() {
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
    }
}

@MainActor final class StreamVisionClient: VisionClient {
    let fastStepMode = true
    let taskLimit: Int
    private let settings: VisionSettings
    private let secrets: any SecretStore
    private let fallback: HTTPVisionClient
    private let injected: (any WebSocketTransport)?
    private var socket: (any WebSocketTransport)?
    private var denied: VisionFailure?
    private var requestID = 1
    private var frameID = 0
    private var lastJPEG: Data?
    private var lastPush = ContinuousClock.Instant.now
    private var sender: Task<Void, Never>?
    private var preparingStep = false
    private var generation = UUID()

    init(settings: VisionSettings, secrets: any SecretStore, httpFallback: HTTPVisionClient,
         transport: (any WebSocketTransport)? = nil, maxSteps: Int = 100) {
        self.settings = settings
        self.secrets = secrets
        fallback = httpFallback
        injected = transport
        taskLimit = maxSteps
    }

    private func disconnect() {
        sender?.cancel()
        sender = nil
        socket?.close()
        socket = nil
        lastJPEG = nil
    }

    func endRun() async {
        generation = UUID()
        disconnect()
        await fallback.endRun()
    }

    func beginRun(goal: String) async {
        await endRun()
        await fallback.beginRun(goal: goal)
        denied = nil
        requestID = 1
        frameID = 0
        preparingStep = false
        lastPush = .now - .seconds(1)
        // Keep the legacy protocol testable with an injected socket only.
        guard settings.mode == .bambooed, injected != nil || (settings.superFast && !fallback.usesInjectedHTTP),
              let base = VisionURLValidator.validateServerURL(settings.bambooedURL, allowLoopbackHTTP: true),
              var parts = URLComponents(url: base.appendingPathComponent("v1/pandadive/stream"),
                                        resolvingAgainstBaseURL: false),
              let key = try? secrets.read(account: HTTPVisionClient.bambooedKeyAccount), validBearer(key) else { return }
        parts.scheme = base.scheme?.lowercased() == "https" ? "wss" : "ws"
        guard let url = parts.url else { return }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        let ws = injected ?? NativeSocket()
        socket = ws
        let run = generation
        do {
            try ws.open(request)
            _ = try await exchange(ws, ["type": "set_goal", "id": 1, "goal": goal], expecting: "goal_ack")
        } catch {
            guard run == generation else { return }
            denied = error as? VisionFailure
            disconnect()
        }
    }

    // Only one RPC reads at a time. Ignore telemetry and stale replies within a single deadline.
    private func exchange(_ ws: any WebSocketTransport, _ body: [String: Any],
                          expecting type: String) async throws -> [String: Any] {
        let deadline = watchdog(ws, seconds: type == "goal_ack" ? 5 : 20)
        defer { deadline.cancel() }
        let json = try JSONSerialization.data(withJSONObject: body)
        try await ws.send(.string(String(decoding: json, as: UTF8.self)))
        while true {
            try Task.checkCancellation()
            guard let reply = try JSONSerialization.jsonObject(with: await ws.receive()) as? [String: Any]
            else { throw URLError(.cannotParseResponse) }
            if let id = reply["id"] as? Int, id != requestID { continue }
            let status = reply["status"] as? Int
            let code = reply["code"] as? String
            let detail = reply["message"] as? String ?? reply["error"] as? String ?? code ?? "Request denied."
            if status == 401 || code == "auth_required" { throw VisionFailure.authRequired(detail) }
            if status == 402 || code == "payment_required" { throw VisionFailure.paymentRequired(detail) }
            if status == 429 || code == "quota_exceeded" { throw VisionFailure.quotaExceeded(detail) }
            if reply["type"] as? String == "error" { throw URLError(.badServerResponse) }
            if reply["type"] as? String == type, reply["id"] as? Int == requestID { return reply }
        }
    }

    private func watchdog(_ ws: any WebSocketTransport, seconds: Int) -> Task<Void, Never> {
        Task {
            try? await Task.sleep(for: .seconds(seconds))
            if !Task.isCancelled { ws.close() }
        }
    }

    private func sendFrame(_ ws: any WebSocketTransport, _ jpeg: Data, width: Int, height: Int) async throws {
        guard jpeg != lastJPEG else { return }
        frameID += 1
        let data = try StreamPacket.video(jpeg, id: frameID, width: width, height: height,
                                          milliseconds: Int(Date().timeIntervalSince1970 * 1000))
        let deadline = watchdog(ws, seconds: 5)
        defer { deadline.cancel() }
        try await ws.send(.data(data))
        if socket === ws { lastJPEG = jpeg }
    }

    // No backlog: while a frame is in flight, later samples are dropped. The RPC always
    // fences that send and refreshes the screenshot immediately before step_now.
    func pushLiveFrame(_ jpeg: Data, width: Int, height: Int) async {
        guard let ws = socket, !preparingStep, sender == nil, jpeg != lastJPEG,
              lastPush.duration(to: .now) >= .milliseconds(167) else { return }
        lastPush = .now
        let run = generation
        sender = Task {
            defer { if generation == run { sender = nil } }
            do { try await sendFrame(ws, jpeg, width: width, height: height) }
            catch { if generation == run { disconnect() } }
        }
    }

    func step(goal: String, latest: VisionObservation, priorJPEG: Data?,
              history: [String], stepNumber: Int) async throws -> VisionStepResult {
        try Task.checkCancellation()
        if let denied { throw denied }
        let run = generation
        preparingStep = true
        await sender?.value
        guard run == generation else { throw CancellationError() }
        try Task.checkCancellation()
        if let ws = socket {
            do {
                try await sendFrame(ws, latest.imageJPEG, width: latest.jpegWidth ?? latest.screenWidth,
                                    height: latest.jpegHeight ?? latest.screenHeight)
                guard run == generation else { throw CancellationError() }
                try Task.checkCancellation()
                requestID += 1
                var reply = try await exchange(ws, ["type": "step_now", "id": requestID,
                    "history": Array(history.suffix(12)), "active_app": latest.activeApp,
                    "window_title": latest.windowTitle], expecting: "step")
                guard run == generation else { throw CancellationError() }
                preparingStep = false
                reply["model"] = reply["model"] ?? "pandadive-v3"
                return try HTTPVisionClient.decodeStep(JSONSerialization.data(withJSONObject: reply))
            } catch {
                guard run == generation else { throw CancellationError() }
                disconnect()
                try Task.checkCancellation()
                if let failure = error as? VisionFailure { throw failure }
            }
        }
        return try await fallback.step(goal: goal, latest: latest, priorJPEG: nil,
                                       history: history, stepNumber: stepNumber)
    }
}
