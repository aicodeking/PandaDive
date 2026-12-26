import Foundation

// Reflex programs over Bambooed (team note spec-reflex-1225): one request, steps read as they arrive.
extension HTTPVisionClient: ProgramClient {
    func program(_ request: ProgramRequest,
                 onStep: @escaping @MainActor (Int, ProgramStep) -> Void) async throws -> ProgramReply {
        try Task.checkCancellation()
        guard settings.mode == .bambooed else {
            throw VisionFailure.notConfigured("Multi-step programs need Bambooed.")
        }
        var body = try stepBody(goal: request.goal, latest: request.latest, priorJPEG: request.priorJPEG,
                                history: request.history, stepNumber: request.stepNumber,
                                toolOutput: request.toolOutput, userNotes: request.userNotes)
        let controls = try request.controls.map { try ProgramWire.controls($0.controls) }
        let recipes = ProgramWire.recipes(request.recipes)
        body["program"] = 1
        body["stream"] = true
        body["controls"] = controls?.wire
        body["page"] = request.controls?.page.flatMap(ProgramWire.page)
        if !recipes.isEmpty {
            body["recipes"] = recipes.map { ["id": $0.id, "goal": $0.goal, "slots": $0.slots] }
        }
        var reader = ProgramReader(controlIDs: controls?.ids ?? [], recipes: recipes, appNames: offeredTools)
        let http = try urlRequest(.bambooed, "v1/pandadive/step", body: JSONSerialization.data(withJSONObject: body))
        do {
            let stream = try await streaming(http)
            defer { stream.cancel() }
            return try await withTaskCancellationHandler {
                try await Self.read(stream, into: &reader, onStep: onStep)
            } onCancel: { stream.cancel() }
        } catch { throw failure(error, .bambooed) }
    }

    private static func read(_ stream: HTTPStream, into reader: inout ProgramReader,
                             onStep: @MainActor (Int, ProgramStep) -> Void) async throws -> ProgramReply {
        let status = stream.response.statusCode
        let accepted = (200..<300).contains(status)
        // Anything else is one JSON object: an HTTP error, or a server without streaming.
        let lines = accepted && stream.response.mimeType?.lowercased() == "application/x-ndjson"
        var total = 0
        var pending = Data()
        for try await piece in stream.body {
            try Task.checkCancellation()
            total += piece.count
            guard total <= ProgramWire.maxReply else {
                if !accepted { break }
                throw VisionFailure.message("The vision model's reply is too large.")
            }
            pending.append(piece)
            guard lines else { continue }
            // Split on the newline byte, so a piece may end inside a UTF-8 character.
            while let end = pending.firstIndex(of: 0x0A) {
                let line = Data(pending[..<end])
                pending = Data(pending[(end + 1)...])
                if let step = try reader.accept(line) { onStep(reader.delivered.count - 1, step) }
                try Task.checkCancellation() // onStep may have stopped the run
            }
            try ProgramWire.checkLine(pending)
        }
        // A cancelled AsyncThrowingStream ends quietly.
        try Task.checkCancellation()
        guard accepted else { throw failure(status: status, body: pending) }
        if !lines {
            try reader.finalReply(pending)
        } else if !pending.isEmpty, let step = try reader.accept(pending) {
            onStep(reader.delivered.count - 1, step)
        }
        guard let reply = reader.reply else {
            throw VisionFailure.network("The reply ended before it was complete.")
        }
        if case .steps(let steps) = reply.body {
            for (index, step) in steps.enumerated().dropFirst(reader.delivered.count) {
                try Task.checkCancellation()
                onStep(index, step)
            }
        }
        return reply
    }
}

/// Limits and encoding of the fields a program request adds.
private enum ProgramWire {
    static let maxLine = 65_536, maxReply = 1_048_576
    static let maxRecipes = 8, maxSlots = 8, maxText = 1024
    static let invalid = VisionFailure.message("The vision model returned an invalid program.")

    static func checkLine(_ line: Data) throws {
        guard line.count <= maxLine else {
            throw VisionFailure.message("The vision model's reply has a line that is too long.")
        }
    }

    static func cut(_ text: String, _ limit: Int) -> String { String(text.unicodeScalars.prefix(limit)) }

    /// Keeps the first controls that fit. A repeated id could click the wrong control, so it is refused.
    static func controls(_ controls: [ScreenControl]) throws -> (wire: [[String: Any]], ids: Set<Int>) {
        var wire: [[String: Any]] = [], ids: Set<Int> = [], bytes = 2
        for control in controls.prefix(ControlMap.maxControls) {
            guard control.id >= 0, !ids.contains(control.id) else {
                throw VisionFailure.message("The on-screen control list is invalid.")
            }
            guard [control.x, control.y, control.width, control.height].allSatisfy(\.isFinite) else { continue }
            let entry = entry(control)
            bytes += try JSONSerialization.data(withJSONObject: entry).count + 1
            guard bytes <= ControlMap.maxBytes else { break }
            wire.append(entry)
            ids.insert(control.id)
        }
        return (wire, ids)
    }

    private static func entry(_ control: ScreenControl) -> [String: Any] {
        // Exact decimals: JSONSerialization writes a Double 0.1 as 0.10000000000000001, which wastes the byte limit.
        func units(_ value: Double, limit: Int = 10_000) -> Int { min(limit, Int((min(1, max(0, value)) * 10_000).rounded())) }
        let x = units(control.x), y = units(control.y)
        let box = [x, y, units(control.width, limit: 10_000 - x), units(control.height, limit: 10_000 - y)]
        var entry: [String: Any] = [
            "id": control.id, "role": control.role, "label": cut(control.label, ControlMap.maxLabel),
            "box": box.map { NSDecimalNumber(mantissa: UInt64($0), exponent: -4, isNegative: false) }
        ]
        // A password must never leave the Mac, even if the reader captured one by mistake.
        if !control.secure, let value = control.value { entry["value"] = cut(value, ControlMap.maxValue) }
        let states = [control.enabled ? nil : "disabled", control.focused ? "focused" : nil,
                      control.selected.map { $0 ? "selected" : "unselected" }, control.secure ? "secure" : nil]
        entry["state"] = states.compactMap { $0 }
        return entry
    }

    /// Host and path only, even if the caller passed more.
    static func page(_ page: String) -> String? {
        let place = page.prefix { $0 != "?" && $0 != "#" }
        guard !place.isEmpty, !place.prefix(while: { $0 != "/" }).contains("@"), !place.contains("://") else { return nil }
        return cut(String(place), 200)
    }

    static func recipes(_ offers: [RecipeOffer]) -> [RecipeOffer] {
        func matches(_ text: String, _ pattern: String) -> Bool {
            text.range(of: "\\A(?:\(pattern))\\z", options: .regularExpression) != nil
        }
        return Array(offers.filter { offer in
            matches(offer.id, "[A-Za-z0-9_-]{1,64}") && !offer.goal.isEmpty && offer.slots.count <= maxSlots
                && Set(offer.slots).count == offer.slots.count
                && offer.slots.allSatisfy { matches($0, "[a-z0-9_]{1,40}") }
        }.prefix(maxRecipes)).map { RecipeOffer(id: $0.id, goal: cut($0.goal, 300), slots: $0.slots) }
    }
}

/// Validates reply lines in order. Nothing it rejects reaches the caller.
@MainActor private struct ProgramReader {
    private let controlIDs: Set<Int>
    private let recipes: [RecipeOffer]
    private let appNames: Set<String>
    private let decoder: JSONDecoder
    private(set) var delivered: [ProgramStep] = []
    private(set) var reply: ProgramReply?

    init(controlIDs: Set<Int>, recipes: [RecipeOffer], appNames: Set<String>) {
        self.controlIDs = controlIDs
        self.recipes = recipes
        self.appNames = appNames
        decoder = WireAction.decoder(systemTools: true, appNames: appNames)
    }

    private struct Line: Decodable { let type: String }
    private struct StepLine: Decodable { let index: Int; let step: WireStep }
    private struct ErrorLine: Decodable { let status: Int }

    private func decode<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T {
        guard let value = try? decoder.decode(type, from: data) else { throw ProgramWire.invalid }
        return value
    }

    /// The step on this line, or nil for the final reply.
    mutating func accept(_ line: Data) throws -> ProgramStep? {
        try ProgramWire.checkLine(line)
        guard reply == nil else { throw VisionFailure.message("The vision model sent data after its final reply.") }
        switch try decode(Line.self, line).type {
        case "step":
            let next = try decode(StepLine.self, line)
            guard next.index == delivered.count, next.index < ProgramStep.maxSteps else { throw ProgramWire.invalid }
            let step = try next.step.checked(at: next.index, controlIDs: controlIDs)
            delivered.append(step)
            return step
        case "final":
            try finalReply(line)
            return nil
        case "error":
            let status = try decode(ErrorLine.self, line).status
            guard (400...599).contains(status) else { throw ProgramWire.invalid }
            throw HTTPVisionClient.failure(status: status, body: line)
        default:
            throw ProgramWire.invalid
        }
    }

    mutating func finalReply(_ data: Data) throws {
        let final = try decode(FinalReply.self, data)
        let body: ProgramReply.Body
        if let wire = final.steps {
            guard (1...ProgramStep.maxSteps).contains(wire.count) else { throw ProgramWire.invalid }
            let steps = try wire.enumerated().map { try $1.checked(at: $0, controlIDs: controlIDs) }
            guard steps.starts(with: delivered) else { throw ProgramWire.invalid }
            body = .steps(steps)
        } else {
            guard delivered.isEmpty else { throw ProgramWire.invalid }
            if let call = final.recipe {
                guard let offer = recipes.first(where: { $0.id == call.id }), Set(call.values.keys) == Set(offer.slots),
                      call.values.values.allSatisfy({ (1...ProgramWire.maxText).contains($0.unicodeScalars.count) })
                else { throw ProgramWire.invalid }
                body = .recipe(RecipeCall(id: call.id, values: call.values))
            } else {
                body = Self.legacyBody(try HTTPVisionClient.decodeStep(data, allowHandoff: true, systemTools: true,
                                                                      appNames: appNames))
            }
        }
        reply = ProgramReply(model: final.model, thought: final.thought, body: body, quota: final.quota)
    }

    /// Today's reply shape. A batch of 2-3 screen actions keeps today's meaning: run in order, nothing to
    /// check. A tool, answer or done inside a batch ends it there; the model is asked again after the steps.
    private static func legacyBody(_ result: VisionStepResult) -> ProgramReply.Body {
        guard let actions = result.actions, let first = actions.first else { return .directive(result.directive) }
        let screen = actions.prefix(while: \.fitsProgram)
        return screen.count > 1 ? .steps(screen.map { ProgramStep(action: $0) }) : .directive(.action(first))
    }
}

private struct FinalReply: Decodable {
    struct Recipe: Decodable { let id: String; let values: [String: String] }
    let model, thought: String
    let quota: VisionQuota?
    let steps: [WireStep]?
    let recipe: Recipe?

    private enum Field: String, CodingKey { case model, thought, quota, steps, action }
    private struct Kind: Decodable { let kind: String }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: Field.self)
        model = try fields.decode(String.self, forKey: .model)
        thought = try fields.decode(String.self, forKey: .thought)
        quota = try fields.decodeIfPresent(VisionQuota.self, forKey: .quota)
        steps = fields.contains(.steps) ? try fields.decode([WireStep].self, forKey: .steps) : nil
        let isRecipe = try steps == nil && fields.decode(Kind.self, forKey: .action).kind == "run_recipe"
        recipe = isRecipe ? try fields.decode(Recipe.self, forKey: .action) : nil
    }
}

private struct WireStep: Decodable {
    private let directive: VisionDirective
    private let id: Int?
    private let target: ControlTarget?
    private let expect: StepExpectation?

    private enum Field: String, CodingKey { case action, id, target, expect }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: Field.self)
        id = try fields.decodeIfPresent(Int.self, forKey: .id)
        target = try fields.decodeIfPresent(WireTarget.self, forKey: .target)?.value
        expect = try fields.decodeIfPresent(WireExpectation.self, forKey: .expect)?.value
        directive = try WireAction(from: fields.superDecoder(forKey: .action), placed: id != nil || target != nil).directive
    }

    /// Only the first step was chosen from the screen we sent, so only it may use an id or raw coordinates.
    func checked(at index: Int, controlIDs: Set<Int>) throws -> ProgramStep {
        guard let action = directive.action, action.fitsProgram, id == nil || target == nil else { throw ProgramWire.invalid }
        if let id { guard index == 0, controlIDs.contains(id) else { throw ProgramWire.invalid } }
        let placed = id != nil || target != nil
        let point: Bool // raw coordinates that `placed` does not replace
        switch action {
        case .leftClick, .doubleClick, .rightClick, .tripleClick, .middleClick, .move: point = !placed
        case .drag: point = true
        case .scroll(let x, let y, _, _): point = !placed && (x != nil || y != nil)
        case .type: point = false
        default:
            guard !placed else { throw ProgramWire.invalid }
            point = false
        }
        guard index == 0 || !point else { throw ProgramWire.invalid }
        return ProgramStep(action: action, controlID: id, target: target, expect: expect)
    }
}

private struct WireTarget: Decodable {
    let value: ControlTarget
    init(from decoder: Decoder) throws {
        value = try ControlTarget(from: decoder)
        guard (1...40).contains(value.role.unicodeScalars.count), (1...300).contains(value.label.unicodeScalars.count),
              value.index ?? 0 >= 0 else { throw ProgramWire.invalid }
    }
}

private struct WireExpectation: Decodable {
    let value: StepExpectation
    private struct Value: Decodable { let target: WireTarget; let equals: String }
    private struct Selected: Decodable { let target: WireTarget; let `is`: Bool }
    private struct Name: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }
        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: Name.self)
        guard fields.allKeys.count == 1, let key = fields.allKeys.first else { throw ProgramWire.invalid }
        func target() throws -> ControlTarget { try fields.decode(WireTarget.self, forKey: key).value }
        func text() throws -> String {
            let text = try fields.decode(String.self, forKey: key)
            guard (1...ProgramWire.maxText).contains(text.unicodeScalars.count) else { throw ProgramWire.invalid }
            return text
        }
        switch key.stringValue {
        case "appears": value = .appears(try target())
        case "gone": value = .gone(try target())
        case "focused": value = .focused(try target())
        case "value":
            let wanted = try fields.decode(Value.self, forKey: key)
            guard wanted.equals.unicodeScalars.count <= ProgramWire.maxText else { throw ProgramWire.invalid }
            value = .value(wanted.target.value, equals: wanted.equals)
        case "selected":
            let wanted = try fields.decode(Selected.self, forKey: key)
            value = .selected(wanted.target.value, wanted.is)
        case "window": value = .window(contains: try text())
        case "app": value = .app(try text())
        case "page": value = .page(contains: try text())
        case "changed":
            guard try fields.decode(Bool.self, forKey: key) else { throw ProgramWire.invalid }
            value = .changed
        default: throw ProgramWire.invalid
        }
    }
}

private extension VisionAction {
    /// Answers, done and tools are whole replies, never program steps.
    var fitsProgram: Bool {
        switch self {
        case .answer, .done, .tool, .appTool: false
        default: true
        }
    }
}
