import Foundation
import Network
import AppKit
import Security

typealias HTTPTransport = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

// Never forward a screenshot or credentials to a redirect target.
private final class VisionSessionDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

@MainActor
final class HTTPVisionClient: VisionClient {
    static let bambooedKeyAccount = "bambooed-api-key"
    private let settings: VisionSettings
    private let secrets: SecretStore
    private let transport: HTTPTransport
    /// Earlier turns sent with every Bambooed step (already cut to the context limits).
    var conversation: [ConversationTurn] = []

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 60
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        return URLSession(configuration: config, delegate: VisionSessionDelegate(), delegateQueue: nil)
    }()

    init(settings: VisionSettings, secrets: SecretStore = FileSecretStore(), transport: HTTPTransport? = nil) {
        self.settings = settings
        self.secrets = secrets
        self.transport = transport ?? { [session = Self.session] request in
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw VisionFailure.network("Expected an HTTP response.")
            }
            return (data, http)
        }
    }

    func step(goal: String, latest: VisionObservation, priorJPEG: Data?,
              history: [String], stepNumber: Int) async throws -> VisionStepResult {
        try await step(goal: goal, latest: latest, priorJPEG: priorJPEG, history: history,
                       stepNumber: stepNumber, toolOutput: nil)
    }

    func step(goal: String, latest: VisionObservation, priorJPEG: Data?, history: [String],
              stepNumber: Int, toolOutput: VisionToolOutput?) async throws -> VisionStepResult {
        try Task.checkCancellation()
        var body: [String: Any] = [
            "goal": goal, "image_b64": latest.imageJPEG.base64EncodedString(),
            "history": Array(history.suffix(12)), "step": stepNumber,
            "screen": ["width": latest.screenWidth, "height": latest.screenHeight],
            "active_app": latest.activeApp, "window_title": latest.windowTitle
        ]
        body["prior_image_b64"] = priorJPEG?.base64EncodedString()
        // Opt in to batches; servers that don't know the field ignore it and send one action.
        if settings.mode == .bambooed {
            body["max_actions"] = VisionStepResult.maxActions
            body["tools"] = true
            body["actions_v2"] = true
            if !conversation.isEmpty {
                body["conversation"] = conversation.suffix(ConversationStore.contextTurns).map {
                    let turn = $0.forContext
                    return ["id": turn.id, "user": turn.user, "assistant": turn.assistant, "status": turn.status.rawValue]
                }
            }
            if let toolOutput {
                body["tool_output"] = ["kind": toolOutput.kind, "ok": toolOutput.result.ok,
                                       "output": String(toolOutput.result.output.prefix(VisionToolOutput.cap))]
            }
        }
        let data = try await request(settings.mode, "v1/pandadive/step",
                                     body: JSONSerialization.data(withJSONObject: body))
        guard let result = try? JSONDecoder().decode(StepResponse.self, from: data) else {
            throw VisionFailure.message("The vision model returned an invalid step or an unsupported action.")
        }
        return VisionStepResult(model: result.model, thought: result.thought,
                                action: result.action.value, quota: result.quota, actions: result.actions)
    }

    // One unauthenticated GET so DNS, TCP and TLS are done before the first step. Errors are ignored.
    func warmUp() async {
        guard settings.mode == .bambooed,
              let base = VisionURLValidator.validateServerURL(settings.bambooedURL, allowLoopbackHTTP: true)
        else { return }
        var request = URLRequest(url: base.appendingPathComponent("healthz"))
        request.timeoutInterval = 10
        _ = try? await transport(request)
    }

    func checkHealth() async -> Result<String, VisionFailure> {
        struct Health: Decodable {
            let model: String
            let device: String?
            let mode: String?
            let ok: Bool?
        }
        do {
            let data = try await request(.local, "healthz")
            let health = try JSONDecoder().decode(Health.self, from: data)
            guard health.ok != false, !health.model.isEmpty else {
                return .failure(.network("The local model is not ready."))
            }
            return .success([health.model, health.device ?? health.mode].compactMap { $0 }.joined(separator: " · "))
        } catch let failure as VisionFailure {
            return .failure(failure)
        } catch is CancellationError {
            return .failure(.network("Health check cancelled."))
        } catch {
            return .failure(.network("Invalid local model health response."))
        }
    }

    func fetchQuota() async throws -> VisionQuota {
        let data = try await request(.bambooed, "v1/pandadive/quota")
        guard let quota = try? JSONDecoder().decode(VisionQuota.self, from: data) else {
            throw VisionFailure.network("Invalid Bambooed quota response.")
        }
        return quota
    }

    private func request(_ mode: VisionProviderMode, _ path: String, body: Data? = nil) async throws -> Data {
        try Task.checkCancellation()
        let raw = mode == .local ? settings.localURL : settings.bambooedURL
        guard let base = VisionURLValidator.validateServerURL(raw, allowLoopbackHTTP: true) else {
            throw VisionFailure.notConfigured("Use an HTTPS server URL or a local loopback address.")
        }
        var request = URLRequest(url: base.appendingPathComponent(path))
        if mode == .bambooed {
            guard let key = try secrets.read(account: Self.bambooedKeyAccount), validBearer(key) else {
                throw VisionFailure.authRequired("Sign in with Bambooed in Settings to use the cloud model.")
            }
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }
        if let body {
            request.httpMethod = "POST"
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let data: Data
        let response: HTTPURLResponse
        do {
            (data, response) = try await transport(request)
        } catch {
            if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled {
                throw CancellationError()
            }
            if let failure = error as? VisionFailure { throw failure }
            if mode == .local, let urlError = error as? URLError,
               [.cannotConnectToHost, .notConnectedToInternet, .cannotFindHost].contains(urlError.code) {
                throw VisionFailure.notConfigured("Local PandaDive model is not running at \(raw). Run ./PandaDive/setup-local-model.sh or switch to Bambooed in Settings.")
            }
            throw VisionFailure.network(error.localizedDescription)
        }
        try Task.checkCancellation()
        let status = response.statusCode
        if (200..<300).contains(status) { return data }
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        let nested = json?["error"] as? [String: Any]
        let message = nested?["message"] as? String ?? json?["error"] as? String
            ?? json?["message"] as? String ?? "HTTP \(status)"
        switch status {
        case 401: throw VisionFailure.authRequired(message)
        case 402: throw VisionFailure.paymentRequired(message)
        case 429: throw VisionFailure.quotaExceeded(message)
        default: throw VisionFailure.network(message)
        }
    }
}

private func validBearer(_ key: String) -> Bool {
    !key.isEmpty && key.utf8.allSatisfy { (33...126).contains($0) }
}

private struct StepResponse: Decodable {
    let model, thought: String
    let action: WireAction
    let quota: VisionQuota?
    /// Optional batch; absent, malformed or out-of-range means nil, so the single action runs.
    let actions: [VisionAction]?

    private enum CodingKeys: String, CodingKey { case model, thought, action, quota, actions }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        model = try fields.decode(String.self, forKey: .model)
        thought = try fields.decode(String.self, forKey: .thought)
        action = try fields.decode(WireAction.self, forKey: .action)
        quota = try fields.decodeIfPresent(VisionQuota.self, forKey: .quota)
        let batch = (try? fields.decodeIfPresent([WireAction].self, forKey: .actions))?.map(\.value)
        actions = batch.flatMap { (1...VisionStepResult.maxActions).contains($0.count) ? $0 : nil }
    }
}

private struct WireAction: Decodable {
    let value: VisionAction
    private enum Field: String, CodingKey {
        case kind, x, y, x2, y2, text, submit, keys, dy, dx, url, name, app, seconds, time, status, modifiers, path
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: Field.self)
        let invalid = VisionFailure.message("Invalid vision action.")
        func coordinate(_ field: Field) throws -> Double {
            let number = try fields.decode(Double.self, forKey: field)
            guard number.isFinite, (0...1).contains(number) else { throw invalid }
            return number
        }
        func string(_ field: Field, limit: Int) throws -> String {
            let text = try fields.decode(String.self, forKey: field)
            guard !text.isEmpty, text.count <= limit else { throw invalid }
            return text
        }

        func modifiers() throws -> [String] {
            guard fields.contains(.modifiers) else { return [] }
            guard let names = VisionKeyValidator.normalizeModifiers(try fields.decode([String].self, forKey: .modifiers))
            else { throw invalid }
            return names
        }

        switch try fields.decode(String.self, forKey: .kind) {
        case "left_click", "click":
            value = try .leftClick(x: coordinate(.x), y: coordinate(.y), modifiers: modifiers())
        case "double_click":
            value = try .doubleClick(x: coordinate(.x), y: coordinate(.y), modifiers: modifiers())
        case "right_click":
            value = try .rightClick(x: coordinate(.x), y: coordinate(.y), modifiers: modifiers())
        case "triple_click":
            value = try .tripleClick(x: coordinate(.x), y: coordinate(.y), modifiers: modifiers())
        case "middle_click":
            value = try .middleClick(x: coordinate(.x), y: coordinate(.y))
        case "move":
            value = try .move(x: coordinate(.x), y: coordinate(.y))
        case "drag":
            let raw = try fields.decodeIfPresent([[Double]].self, forKey: .path) ?? []
            guard raw.count <= VisionAction.maxPathPoints,
                  raw.allSatisfy({ $0.count == 2 && $0.allSatisfy { $0.isFinite && (0...1).contains($0) } })
            else { throw invalid }
            value = try .drag(x: coordinate(.x), y: coordinate(.y), toX: coordinate(.x2), toY: coordinate(.y2),
                              path: raw.map { CGPoint(x: $0[0], y: $0[1]) }, modifiers: modifiers())
        case "type":
            let submit = fields.contains(.submit) ? try fields.decode(Bool.self, forKey: .submit) : false
            value = try .type(text: string(.text, limit: 1024), submit: submit)
        case "key":
            let keys = try fields.decode([String].self, forKey: .keys)
            guard let combo = VisionKeyValidator.normalizeCombo(keys) else { throw invalid }
            value = .key(keys: combo.modifiers + [combo.key])
        case "scroll":
            let dy = try fields.decodeIfPresent(Int.self, forKey: .dy) ?? 0
            let dx = try fields.decodeIfPresent(Int.self, forKey: .dx) ?? 0
            guard dy != 0 || dx != 0 else { throw invalid }
            value = try .scroll(x: fields.contains(.x) ? coordinate(.x) : nil,
                                y: fields.contains(.y) ? coordinate(.y) : nil,
                                dy: min(2000, max(-2000, dy)), dx: min(2000, max(-2000, dx)))
        case "open_url":
            let url = try fields.decode(String.self, forKey: .url)
            guard VisionURLValidator.validatePublicHTTPS(url) != nil else { throw invalid }
            value = .openURL(url)
        case "open_app":
            let name = try string(fields.contains(.name) ? .name : .app, limit: 120)
            guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !name.contains("/"), name.rangeOfCharacter(from: .controlCharacters) == nil else { throw invalid }
            value = .openApp(name)
        case "wait":
            let seconds = try fields.decode(Double.self, forKey: fields.contains(.seconds) ? .seconds : .time)
            guard seconds.isFinite else { throw invalid }
            value = .wait(seconds: VisionAction.clampWait(seconds))
        case "answer":
            value = try .answer(string(.text, limit: 4096))
        case "done":
            value = try .done(success: fields.decode(String.self, forKey: .status) == "success",
                              text: fields.decode(String.self, forKey: .text))
        case let kind where SystemTools.kinds.contains(kind):
            // Lenient: unknown fields are ignored; a wrong-typed field makes it invalid like any other action.
            value = try .tool(SystemToolCall(from: decoder))
        default:
            throw invalid
        }
    }
}

@MainActor
final class BambooedConnect {
    private let openBrowser: (URL) -> Bool
    private let timeout: TimeInterval
    private var listener: NWListener?
    private var timer: DispatchSourceTimer?
    private var pending: [ObjectIdentifier: NWConnection] = [:]
    private var continuation: CheckedContinuation<String, Error>?

    init(timeout: TimeInterval = 180, openBrowser: @escaping (URL) -> Bool = { NSWorkspace.shared.open($0) }) {
        self.openBrowser = openBrowser
        self.timeout = timeout
    }

    func connect(bambooedURL: String) async throws -> String {
        try Task.checkCancellation()
        guard listener == nil else { throw VisionFailure.message("Bambooed sign-in is already in progress.") }
        guard let base = VisionURLValidator.validateServerURL(bambooedURL, allowLoopbackHTTP: true) else {
            throw VisionFailure.notConfigured("Check the Bambooed server URL.")
        }
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw VisionFailure.message("Couldn’t generate a secure sign-in request.")
        }
        let state = Data(bytes).base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let server = try NWListener(using: parameters)
        listener = server

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                self.continuation = continuation
                let timer = DispatchSource.makeTimerSource(queue: .main)
                timer.schedule(deadline: .now() + timeout)
                timer.setEventHandler { [weak self, weak server] in
                    guard let self, let server, self.listener === server else { return }
                    self.finish(.failure(VisionFailure.message("Bambooed sign-in timed out. Try again.")))
                }
                self.timer = timer
                timer.resume()
                server.stateUpdateHandler = { [weak self, weak server] status in
                    MainActor.assumeIsolated {
                        guard let self, let server, self.listener === server else { return }
                        switch status {
                        case .ready:
                            guard let port = server.port else {
                                self.finish(.failure(VisionFailure.network("No sign-in port available.")))
                                return
                            }
                            let url = base.appendingPathComponent("connect").appending(queryItems: [
                                URLQueryItem(name: "client", value: "pandadive"),
                                URLQueryItem(name: "port", value: String(port.rawValue)),
                                URLQueryItem(name: "state", value: state)
                            ])
                            if !self.openBrowser(url) {
                                self.finish(.failure(VisionFailure.message("Couldn’t open the browser for sign-in.")))
                            }
                        case .failed(let error):
                            self.finish(.failure(VisionFailure.network(error.localizedDescription)))
                        default: break
                        }
                    }
                }
                server.newConnectionHandler = { [weak self, weak server] connection in
                    MainActor.assumeIsolated {
                        guard let self, let server, self.listener === server, self.pending.count < 16 else {
                            connection.cancel()
                            return
                        }
                        self.pending[ObjectIdentifier(connection)] = connection
                        connection.start(queue: .main)
                        self.receive(connection, state: state, buffer: Data())
                    }
                }
                server.start(queue: .main)
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                if self?.listener === server { self?.cancel() }
            }
        }
    }

    func cancel() {
        finish(.failure(CancellationError()))
    }

    private func finish(_ result: Result<String, Error>) {
        timer?.cancel()
        timer = nil
        listener?.cancel()
        listener = nil
        for connection in pending.values { connection.cancel() }
        pending.removeAll()
        continuation?.resume(with: result)
        continuation = nil
    }

    private func receive(_ connection: NWConnection, state: String, buffer: Data) {
        let limit = 16_384
        connection.receive(minimumIncompleteLength: 1, maximumLength: limit - buffer.count) {
            [weak self] data, _, complete, error in
            MainActor.assumeIsolated {
                let id = ObjectIdentifier(connection)
                guard let self, self.pending[id] != nil else { return }
                var request = buffer
                if let data { request.append(data) }
                let end = request.range(of: Data("\r\n\r\n".utf8))
                if end == nil, request.count < limit, !complete, error == nil {
                    self.receive(connection, state: state, buffer: request)
                    return
                }
                self.pending[id] = nil
                let key = end.flatMap { _ in Self.callbackKey(request, state: state) }
                Self.reply(connection, accepted: key != nil)
                if let key { self.finish(.success(key)) }
            }
        }
    }

    private static func callbackKey(_ request: Data, state: String) -> String? {
        guard let lineEnd = request.range(of: Data("\r\n".utf8)),
              let line = String(data: request[..<lineEnd.lowerBound], encoding: .ascii) else { return nil }
        let parts = line.components(separatedBy: " ")
        guard parts.count == 3, parts[0] == "GET", ["HTTP/1.0", "HTTP/1.1"].contains(parts[2]),
              parts[1].hasPrefix("/bambooed/callback?"),
              let components = URLComponents(string: parts[1]), components.fragment == nil,
              let items = components.queryItems, items.count == 2,
              let received = items.first(where: { $0.name == "state" })?.value,
              received.utf8.count == state.utf8.count,
              timingsafe_bcmp(Array(received.utf8), Array(state.utf8), state.utf8.count) == 0,
              let key = items.first(where: { $0.name == "key" })?.value, validBearer(key) else { return nil }
        return key
    }

    private static func reply(_ connection: NWConnection, accepted: Bool) {
        let status = accepted ? "200 OK" : "400 Bad Request"
        let message = accepted ? "PandaDive is connected to Bambooed. You can close this tab."
            : "Invalid sign-in request. Return to Bambooed and try again."
        let body = "<!doctype html><meta charset=utf-8><title>PandaDive</title><p>\(message)</p>"
        let response = "HTTP/1.1 \(status)\r\nContent-Type: text/html; charset=utf-8\r\n"
            + "Cache-Control: no-store\r\nReferrer-Policy: no-referrer\r\nContent-Security-Policy: default-src 'none'\r\n"
            + "Connection: close\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)"
        connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in connection.cancel() })
    }
}
