import CryptoKit
import Foundation

// Local memory of tasks that worked. A finished run becomes a Recipe: its steps by control role and label,
// with the user's own text replaced by slots. See team note spec-reflex-1225.

/// Supplied by the control reader, so this file never decides how controls are matched.
struct RecipeChecks: Sendable {
    /// The one control a target means in this map, or nil.
    let resolve: @Sendable (ControlTarget, ControlMap) -> ScreenControl?
    /// True when the step can't be undone (send, delete, pay...). Asked again when a recipe is filled,
    /// then with a control that has only a role and a label.
    let irreversible: @Sendable (VisionAction, ScreenControl?) -> Bool
}

/// One step as it really ran.
struct ExecutedStep: Sendable {
    let action: VisionAction
    /// The control it hit: under the pointer, or the focused one for typing and keys.
    let control: ScreenControl?
    /// The map the step was chosen from, read before it ran.
    let map: ControlMap
    let expect: StepExpectation?
    /// Nil when there was nothing to check.
    let met: Bool?
    /// A password, card or other field the input guards protect. Secure controls count without it.
    let protected: Bool
    var untargeted = false
}

enum RecipeRejection: Error, Equatable, Sendable {
    case localMode, notSuccessful, noGoal, noSteps, badID
    case askedUser, handedOff, tookOver
    /// The user added instructions mid-run, so the goal alone no longer explains the steps.
    case userNote
    case noControl, rawCoordinates, toolUse, protectedField, badAction, unmetExpectation, unstorableURL
    case typedTextNotInGoal, privateText, invalidSlotText, tooManySlots
}

enum RecipeError: Error, Equatable, Sendable {
    case notFound, disabled, wrongSlots, invalidValue(String), badStep, unreadable
}

// MARK: - Text with slots

/// Text in pieces. Slots are structure, never markers inside a string, so no text can imitate one.
struct RecipeText: Codable, Equatable, Sendable {
    enum Part: Equatable, Sendable { case literal(String), slot(String) }
    let parts: [Part]

    var slots: [String] {
        parts.reduce(into: []) { names, part in
            if case .slot(let name) = part, !names.contains(name) { names.append(name) }
        }
    }

    /// For the model to read. Never parsed back.
    var display: String {
        parts.map { part in
            switch part {
            case .literal(let text): text
            case .slot(let name): "{\(name)}"
            }
        }.joined()
    }

    func filled(_ values: [String: String]) throws -> String {
        try parts.map { part in
            switch part {
            case .literal(let text): return text
            case .slot(let name):
                guard let value = values[name] else { throw RecipeError.wrongSlots }
                return value
            }
        }.joined()
    }

    /// Replaces whole-character, byte-equal occurrences inside literals only.
    func replacing(_ text: String, with slot: String) -> RecipeText {
        RecipeText(parts: parts.flatMap { part -> [Part] in
            guard case .literal(let literal) = part else { return [part] }
            let characters = Array(literal), width = text.count, bytes = Array(text.utf8)
            var found: [Part] = [], plain = "", index = 0
            while index < characters.count {
                if index + width <= characters.count, characters[index] == text.first,
                   String(characters[index..<index + width]).utf8.elementsEqual(bytes) {
                    if !plain.isEmpty { found.append(.literal(plain)) }
                    found.append(.slot(slot))
                    plain = ""
                    index += width
                } else {
                    plain.append(characters[index])
                    index += 1
                }
            }
            return plain.isEmpty ? found : found + [.literal(plain)]
        })
    }
}

extension RecipeText.Part: Codable {
    private enum Key: String, CodingKey { case text, slot }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: Key.self)
        if let name = try fields.decodeIfPresent(String.self, forKey: .slot) { self = .slot(name) } else {
            self = .literal(try fields.decode(String.self, forKey: .text))
        }
    }

    func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: Key.self)
        switch self {
        case .literal(let text): try fields.encode(text, forKey: .text)
        case .slot(let name): try fields.encode(name, forKey: .slot)
        }
    }
}

/// The user's typed texts during one run, in memory only.
private struct SlotTable {
    static let maxSlots = 8, maxValue = 2000
    /// A label may hold a clipped copy of a long text, so this many matching characters count as a leak.
    static let leakWidth = 12
    /// "5" or "hi" inside "inbox" or "Chrome" says nothing about what was typed.
    static let minLeak = 3

    /// Longest first, so a text inside another one never splits it.
    let entries: [(slot: String, value: String)]

    static func valid(_ value: String) -> Bool {
        !value.isEmpty && value.unicodeScalars.count <= maxValue && value.unicodeScalars.allSatisfy {
            $0 == "\n" || $0 == "\t" || $0.properties.generalCategory != .control
        }
    }

    private static func longestFirst(_ a: String, _ b: String) -> Bool {
        a.utf8.count == b.utf8.count ? a.utf8.lexicographicallyPrecedes(b.utf8) : a.utf8.count > b.utf8.count
    }

    /// Values from a recipe call. Equal values can't be told apart in a new step.
    init(values: [String: String]) throws {
        guard Set(values.values).count == values.count else { throw RecipeRejection.invalidSlotText }
        entries = values.sorted { Self.longestFirst($0.value, $1.value) }.map { ($0.key, $0.value) }
    }

    /// Finds each typed text in the goal and names the slots in goal order.
    static func learn(goal: String, typed: [String]) throws -> (table: SlotTable, goal: RecipeText) {
        let texts = Set(typed.filter { !$0.isEmpty }.map { Array($0.utf8) })
            .map { String(decoding: $0, as: UTF8.self) }.sorted(by: longestFirst)
        guard texts.allSatisfy(valid) else { throw RecipeRejection.invalidSlotText }
        guard texts.count <= maxSlots else { throw RecipeRejection.tooManySlots }
        var template = RecipeText(parts: [.literal(goal)])
        for (index, text) in texts.enumerated() {
            template = template.replacing(text, with: String(index))
            guard text.contains(where: { !$0.isWhitespace }), template.slots.contains(String(index)) else {
                throw RecipeRejection.typedTextNotInGoal
            }
        }
        // Skip names the goal already spells out, so the displayed goal stays readable.
        let free = (1...).lazy.map { "text_\($0)" }.filter { !goal.contains("{\($0)}") }
        let names = Dictionary(uniqueKeysWithValues: zip(template.slots, free))
        let renamed = RecipeText(parts: template.parts.map { part in
            if case .slot(let index) = part { return .slot(names[index]!) }
            return part
        })
        return (SlotTable(entries: texts.enumerated().map { (names[String($0)]!, $1) }), renamed)
    }

    private init(entries: [(slot: String, value: String)]) { self.entries = entries }

    /// Typed text must be exactly one slot. Empty text (just submit) holds nothing.
    func typed(_ text: String) throws -> RecipeText {
        if text.isEmpty { return RecipeText(parts: []) }
        guard let entry = entries.first(where: { $0.value.utf8.elementsEqual(text.utf8) }) else {
            throw RecipeRejection.typedTextNotInGoal
        }
        return RecipeText(parts: [.slot(entry.slot)])
    }

    /// Labels and expectations: slots where the text appears, and nothing left that resembles it.
    func text(_ raw: String) throws -> RecipeText {
        let result = entries.reduce(RecipeText(parts: raw.isEmpty ? [] : [.literal(raw)])) {
            $0.replacing($1.value, with: $1.slot)
        }
        for case .literal(let literal) in result.parts { _ = try plain(literal) }
        return result
    }

    /// Text that can't hold a slot.
    func plain(_ raw: String) throws -> String {
        func fold(_ text: String) -> String {
            let spaced = String(text.map { "-_+".contains($0) ? " " : $0 })
            return spaced.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
        }
        let place = fold(raw.removingPercentEncoding ?? raw)
        for entry in entries {
            let value = Array(fold(entry.value)), width = min(value.count, Self.leakWidth)
            guard width >= Self.minLeak, place.count >= width else { continue }
            if (0...value.count - width).contains(where: { place.contains(String(value[$0..<$0 + width])) }) {
                throw RecipeRejection.privateText
            }
        }
        return raw
    }
}

// MARK: - Stored steps

struct RecipeTarget: Codable, Equatable, Sendable {
    let role: String
    let label: RecipeText
    let index: Int?

    func filled(_ values: [String: String]) throws -> ControlTarget {
        ControlTarget(role: role, label: try label.filled(values), index: index)
    }
}

/// The actions a recipe may hold. There is no case for coordinates, drags or tools.
enum RecipeAction: Codable, Equatable, Sendable {
    enum Pointer: String, Codable, Sendable { case left, double, right, triple, middle, move }
    case pointer(kind: Pointer, modifiers: [String])
    case type(text: RecipeText, submit: Bool)
    case key(keys: [String])
    case scroll(dy: Int, dx: Int)
    case openURL(url: String)
    case openApp(name: String)
    case wait(seconds: Double)

    func filled(_ values: [String: String]) throws -> VisionAction {
        switch self {
        case let .pointer(kind, modifiers):
            switch kind {
            case .left: return .leftClick(x: 0, y: 0, modifiers: modifiers)
            case .double: return .doubleClick(x: 0, y: 0, modifiers: modifiers)
            case .right: return .rightClick(x: 0, y: 0, modifiers: modifiers)
            case .triple: return .tripleClick(x: 0, y: 0, modifiers: modifiers)
            case .middle: return .middleClick(x: 0, y: 0)
            case .move: return .move(x: 0, y: 0)
            }
        case let .type(text, submit): return .type(text: try text.filled(values), submit: submit)
        case .key(let keys): return .key(keys: keys)
        case let .scroll(dy, dx): return .scroll(x: nil, y: nil, dy: dy, dx: dx)
        case .openURL(let url): return .openURL(url)
        case .openApp(let name): return .openApp(name)
        case .wait(let seconds): return .wait(seconds: seconds)
        }
    }
}

enum RecipeExpectation: Codable, Equatable, Sendable {
    case appears(target: RecipeTarget), gone(target: RecipeTarget), focused(target: RecipeTarget)
    case value(target: RecipeTarget, equals: RecipeText)
    case selected(target: RecipeTarget, is: Bool)
    case window(contains: RecipeText), app(name: RecipeText), page(contains: RecipeText)
    case changed

    func filled(_ values: [String: String]) throws -> StepExpectation {
        switch self {
        case .appears(let target): .appears(try target.filled(values))
        case .gone(let target): .gone(try target.filled(values))
        case .focused(let target): .focused(try target.filled(values))
        case let .value(target, text): .value(try target.filled(values), equals: try text.filled(values))
        case let .selected(target, on): .selected(try target.filled(values), on)
        case .window(let text): .window(contains: try text.filled(values))
        case .app(let name): .app(try name.filled(values))
        case .page(let text): .page(contains: try text.filled(values))
        case .changed: .changed
        }
    }
}

/// A recipe stays within one app and, when available, one website.
struct RecipeContext: Equatable, Sendable {
    let app: String
    let page: String?

    func matches(app current: String?, page address: String?) -> Bool {
        guard !app.isEmpty, current == app else { return false }
        // Saved without a site (a native app, or a page that couldn't be read): never run it on one.
        guard let page else { return address == nil }
        let host = page.prefix { $0 != "/" }
        return !host.isEmpty && address?.prefix { $0 != "/" } == host
    }
}

struct RecipeStep: Codable, Equatable, Sendable {
    // Required so legacy steps without focus information cannot be replayed.
    enum Focus: Codable, Equatable, Sendable {
        case none
        case control(RecipeTarget)
    }
    let focus: Focus
    let action: RecipeAction
    let target: RecipeTarget?
    let expect: RecipeExpectation?
    /// Ask the user before this step, every time. Required in the file; copies can only add it.
    let needsApproval: Bool

    func needingApproval(_ more: Bool) -> RecipeStep {
        RecipeStep(focus: focus, action: action, target: target, expect: expect, needsApproval: needsApproval || more)
    }
}

/// Turns one executed step into a stored one, or throws the reason it can't be.
private struct StepCompiler {
    let slots: SlotTable
    let checks: RecipeChecks

    /// Nil for a pure wait.
    func compile(_ step: ExecutedStep) throws -> RecipeStep? {
        if step.protected || step.control?.secure == true { throw RecipeRejection.protectedField }
        guard step.expect == nil || step.met == true else { throw RecipeRejection.unmetExpectation }
        if case .wait = step.action, step.expect == nil { return nil }
        let (action, pointed) = try self.action(step.action)
        let context = RecipeContext(app: step.map.bundleID, page: step.map.page)
        guard context.matches(app: step.map.bundleID, page: step.map.page) else { throw RecipeRejection.noControl }
        let focus: RecipeStep.Focus
        switch action {
        case .type where step.untargeted:
            focus = try focused(step, field: true)
        case .key(let keys) where keys != ["cmd", "s"] && keys != ["tab"]:
            focus = try focused(step, field: keys.contains("v") || keys.contains("x"))
        default:
            focus = .none
        }
        return RecipeStep(focus: focus, action: action, target: pointed ? try target(step) : nil,
                          expect: try step.expect.map(expectation),
                          needsApproval: checks.irreversible(step.action, step.control))
    }

    private func focused(_ step: ExecutedStep, field: Bool) throws -> RecipeStep.Focus {
        guard let control = step.control, control.focused, !field || control.role == "field",
              step.map.controls.filter(\.focused) == [control] else { throw RecipeRejection.noControl }
        return .control(try target(step))
    }

    private func action(_ action: VisionAction) throws -> (RecipeAction, pointed: Bool) {
        switch action {
        case let .leftClick(_, _, held): return (.pointer(kind: .left, modifiers: held), true)
        case let .doubleClick(_, _, held): return (.pointer(kind: .double, modifiers: held), true)
        case let .rightClick(_, _, held): return (.pointer(kind: .right, modifiers: held), true)
        case let .tripleClick(_, _, held): return (.pointer(kind: .triple, modifiers: held), true)
        case .middleClick: return (.pointer(kind: .middle, modifiers: []), true)
        case .move: return (.pointer(kind: .move, modifiers: []), true)
        // A drag ends at a second point that no control names.
        case .drag: throw RecipeRejection.rawCoordinates
        case let .type(text, submit): return (.type(text: try slots.typed(text), submit: submit), true)
        case .key(let keys):
            guard let combo = VisionKeyValidator.normalizeCombo(keys) else { throw RecipeRejection.badAction }
            // A character key without Command or Control is typed text, one letter at a time.
            if combo.key.count == 1, !combo.modifiers.contains("cmd"), !combo.modifiers.contains("ctrl") {
                throw RecipeRejection.typedTextNotInGoal
            }
            return (.key(keys: combo.modifiers + [combo.key]), false)
        case let .scroll(x, y, dy, dx): return (.scroll(dy: dy, dx: dx), x != nil || y != nil)
        case .openURL(let raw):
            guard VisionURLValidator.validateServerURL(raw, allowLoopbackHTTP: false) != nil else {
                throw RecipeRejection.unstorableURL
            }
            return (.openURL(url: try slots.plain(raw)), false)
        case .openApp(let name): return (.openApp(name: try slots.plain(name)), false)
        case .wait(let seconds): return (.wait(seconds: VisionAction.clampWait(seconds)), false)
        case .answer, .done, .tool, .appTool: throw RecipeRejection.toolUse
        }
    }

    /// A target that finds this same control again in the map it came from.
    private func target(_ step: ExecutedStep) throws -> RecipeTarget {
        // An unlabelled control can only be known by position, except a field, which can't trigger anything.
        guard let control = step.control, !control.label.isEmpty || control.role == "field" else {
            throw RecipeRejection.noControl
        }
        let twins = step.map.controls.filter { $0.role == control.role && $0.label == control.label }
        let indexes: [Int?] = [nil, twins.firstIndex { $0.id == control.id }]
        for index in indexes {
            let target = ControlTarget(role: control.role, label: control.label, index: index)
            if checks.resolve(target, step.map)?.id == control.id { return try stored(target) }
        }
        throw RecipeRejection.noControl
    }

    private func stored(_ target: ControlTarget) throws -> RecipeTarget {
        RecipeTarget(role: target.role, label: try slots.text(target.label), index: target.index)
    }

    private func expectation(_ expect: StepExpectation) throws -> RecipeExpectation {
        switch expect {
        case .appears(let target): return .appears(target: try stored(target))
        case .gone(let target): return .gone(target: try stored(target))
        case .focused(let target): return .focused(target: try stored(target))
        case let .value(target, text): return .value(target: try stored(target), equals: try slots.text(text))
        case let .selected(target, on): return .selected(target: try stored(target), is: on)
        case .window(let text): return .window(contains: try slots.text(text))
        case .app(let name): return .app(name: try slots.text(name))
        case .page(let text):
            guard Self.storablePage(text) else { throw RecipeRejection.unstorableURL }
            return .page(contains: try slots.text(text))
        case .changed: return .changed
        }
    }

    /// Host and path only.
    static func storablePage(_ page: String) -> Bool {
        !page.contains { "?#".contains($0) } && !page.contains("://") && !page.prefix { $0 != "/" }.contains("@")
    }
}

// MARK: - Recipe

struct Recipe: Codable, Equatable, Sendable {
    /// Proves that a goal is one that worked, and where its slots are, without holding their text.
    /// ponytail: a plain hash, so someone who can read this 0600 file could test guesses of a short text.
    struct KnownGoal: Codable, Equatable, Sendable {
        let digest: String
        /// UTF-8 length of each slot in the goal, in order.
        let lengths: [Int]
    }
    static let maxKnownGoals = 20, maxFailures = 2

    let id: String
    let goal: RecipeText
    /// Newest last.
    let known: [KnownGoal]
    /// Where the run started.
    let app: String
    let page: String?
    let steps: [RecipeStep]
    let successes, failures, failuresInARow: Int
    let lastFailedStep: Int?
    let created, lastUsed: Date

    var context: RecipeContext { RecipeContext(app: app, page: page) }
    var slots: [String] { goal.slots }
    var isDisabled: Bool { failuresInARow >= Self.maxFailures }
    var successRate: Double { Double(successes) / Double(max(1, successes + failures)) }
    var offer: RecipeOffer { RecipeOffer(id: id, goal: goal.display, slots: slots) }

    static func normalized(_ goal: String) -> String {
        goal.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    static func digest(_ normalized: String) -> String {
        SHA256.hash(data: Data(normalized.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// The slot values of a goal that worked, cut out of the goal itself. Nil for any other goal.
    func values(inKnownGoal normalized: String, digest: String) -> [String: String]? {
        guard let match = known.last(where: { $0.digest == digest }) else { return nil }
        var rest = Array(normalized.utf8)[...], lengths = match.lengths[...], values: [String: String] = [:]
        for part in goal.parts {
            switch part {
            case .literal(let text):
                guard rest.starts(with: text.utf8) else { return nil }
                rest = rest.dropFirst(text.utf8.count)
            case .slot(let name):
                guard let length = lengths.popFirst(), length > 0, length <= rest.count,
                      let value = String(validating: rest.prefix(length), as: UTF8.self),
                      values[name].map({ $0.utf8.elementsEqual(value.utf8) }) ?? true else { return nil }
                values[name] = value
                rest = rest.dropFirst(length)
            }
        }
        return rest.isEmpty && lengths.isEmpty ? values : nil
    }

    fileprivate func updated(known: [KnownGoal]? = nil, steps: [RecipeStep]? = nil, successes: Int? = nil,
                             failures: Int? = nil, failuresInARow: Int? = nil, lastFailedStep: Int?? = nil,
                             lastUsed: Date) -> Recipe {
        Recipe(id: id, goal: goal, known: known ?? self.known, app: app, page: page, steps: steps ?? self.steps,
               successes: successes ?? self.successes, failures: failures ?? self.failures,
               failuresInARow: failuresInARow ?? self.failuresInARow,
               lastFailedStep: lastFailedStep ?? self.lastFailedStep, created: created, lastUsed: lastUsed)
    }

    /// A fresh successful run of the same goal text replaces the steps but keeps the id, the goals that worked
    /// and every approval already required.
    fileprivate func refreshed(by fresh: Recipe) -> Recipe {
        let steps = fresh.steps.map { step in
            step.needingApproval(self.steps.contains {
                $0.needsApproval && $0.action == step.action && $0.target == step.target
            })
        }
        let same = steps == self.steps
        let goals = known.filter { old in !fresh.known.contains { $0.digest == old.digest } } + fresh.known
        return Recipe(id: id, goal: goal, known: goals.suffix(Self.maxKnownGoals), app: fresh.app, page: fresh.page,
                      steps: steps, successes: same ? successes + 1 : 1, failures: same ? failures : 0,
                      failuresInARow: 0, lastFailedStep: nil, created: created, lastUsed: fresh.lastUsed)
    }
}

/// A filled recipe, ready for the run loop. May be longer than one model program.
struct RecipeProgram: Equatable, Sendable {
    let context: RecipeContext
    let focus: [ControlTarget?]
    let id: String
    let steps: [ProgramStep]
    /// Indexes into `steps` that must ask the user first.
    let needsApproval: Set<Int>
}

// MARK: - Recorder

/// Collects one run. Each call returns an updated copy. Holds the user's text in memory only.
struct RecipeRecorder: Sendable {
    private let goal: String
    private let checks: RecipeChecks
    let steps: [ExecutedStep]
    let rejection: RecipeRejection?

    init(goal: String, mode: VisionProviderMode, checks: RecipeChecks) {
        // Local chats stay out completely: not even the goal is kept.
        self.init(goal: mode == .local ? "" : goal, checks: checks, steps: [], rejection: mode == .local ? .localMode : nil)
    }

    private init(goal: String, checks: RecipeChecks, steps: [ExecutedStep], rejection: RecipeRejection?) {
        self.goal = goal
        self.checks = checks
        self.steps = steps
        self.rejection = rejection
    }

    func recording(_ step: ExecutedStep) -> RecipeRecorder {
        rejection == nil ? RecipeRecorder(goal: goal, checks: checks, steps: steps + [step], rejection: nil) : self
    }

    /// For askedUser, handedOff, tookOver and userNote. The first reason stays.
    func rejecting(_ reason: RecipeRejection) -> RecipeRecorder {
        RecipeRecorder(goal: "", checks: checks, steps: [], rejection: rejection ?? reason)
    }

    /// `ending` is the action that ended the run; only done(success: true) makes a recipe.
    func compile(ending: VisionAction?, id: String, now: Date) -> Result<Recipe, RecipeRejection> {
        do { return .success(try recipe(ending: ending, id: id, now: now)) } catch {
            return .failure(error as? RecipeRejection ?? .badAction)
        }
    }

    private func recipe(ending: VisionAction?, id: String, now: Date) throws -> Recipe {
        if let rejection { throw rejection }
        guard case .done(success: true, _) = ending else { throw RecipeRejection.notSuccessful }
        guard (1...64).contains(id.utf8.count),
              id.utf8.allSatisfy({ $0 == 45 || $0 == 95 || (48...57).contains($0) || (65...90).contains($0)
                  || (97...122).contains($0) }) else { throw RecipeRejection.badID }
        let goal = Recipe.normalized(goal)
        guard !goal.isEmpty else { throw RecipeRejection.noGoal }
        guard let start = steps.first?.map else { throw RecipeRejection.noSteps }
        // Name the field problem before the text problem.
        if steps.contains(where: { $0.protected || $0.control?.secure == true }) { throw RecipeRejection.protectedField }
        guard steps.allSatisfy({ StepCompiler.storablePage($0.map.page ?? "") }) else { throw RecipeRejection.unstorableURL }

        let typed = steps.compactMap { step -> String? in
            if case .type(let text, _) = step.action { text } else { nil }
        }
        let (slots, template) = try SlotTable.learn(goal: goal, typed: typed)
        let compiler = StepCompiler(slots: slots, checks: checks)
        let compiled = try steps.compactMap(compiler.compile)
        guard !compiled.isEmpty else { throw RecipeRejection.noSteps }
        let sizes = Dictionary(uniqueKeysWithValues: slots.entries.map { ($0.slot, $0.value.utf8.count) })
        let lengths = template.parts.compactMap { part -> Int? in
            if case .slot(let name) = part { sizes[name] } else { nil }
        }
        let context = RecipeContext(app: try slots.plain(start.bundleID), page: try start.page.map(slots.plain))
        guard steps.allSatisfy({ context.matches(app: $0.map.bundleID, page: $0.map.page)
            && (context.page == nil) == ($0.map.page == nil) }) else { throw RecipeRejection.noControl }
        return Recipe(id: id, goal: template, known: [.init(digest: Recipe.digest(goal), lengths: lengths)],
                      app: context.app, page: context.page, steps: compiled,
                      successes: 1, failures: 0, failuresInARow: 0, lastFailedStep: nil, created: now, lastUsed: now)
    }
}

// MARK: - Store

/// recipes.json (0600) in a 0700 folder. Safe to use from several places at once: every call locks the folder.
/// ponytail: reads and rewrites the whole file per call; fine for 200 recipes.
struct RecipeStore: Sendable {
    static let version = 1, maxRecipes = 200, maxOffers = 8, maxOfferGoal = 300
    static let asidePrefix = "recipes-unreadable-"
    private static let tempPrefix = ".recipes-"

    private struct Saved: Codable {
        var version = RecipeStore.version
        var learning = true
        var recipes: [Recipe] = []
    }

    let directory: URL
    private let checks: RecipeChecks

    init(directory: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("PandaDive", isDirectory: true), checks: RecipeChecks) {
        self.directory = directory
        self.checks = checks
    }

    var fileURL: URL { directory.appendingPathComponent("recipes.json") }

    // MARK: Settings and list

    /// Off when the file can't be read, so a broken disk never starts recording.
    var isLearning: Bool { (try? read().learning) ?? false }

    /// Off stops new recipes and repairs. Saved recipes stay usable until deleted.
    func setLearning(_ on: Bool) throws {
        try change { Saved(learning: on, recipes: $0.recipes) }
    }

    /// Most recently used first.
    func list() -> [Recipe] {
        ((try? read().recipes) ?? []).sorted { $0.lastUsed == $1.lastUsed ? $0.id < $1.id : $0.lastUsed > $1.lastUsed }
    }

    func delete(_ id: String) throws {
        try change { Saved(learning: $0.learning, recipes: $0.recipes.filter { $0.id != id }) }
    }

    /// Also removes set-aside copies, which can hold old goals.
    func deleteAll() throws {
        try change { Saved(learning: $0.learning) }
        try locked {
            let files = FileManager.default
            for name in try files.contentsOfDirectory(atPath: directory.path)
            where name.hasPrefix(Self.asidePrefix) || name.hasPrefix(Self.tempPrefix) {
                try files.removeItem(at: directory.appendingPathComponent(name))
            }
        }
    }

    // MARK: Learning

    /// Saves a compiled run. False when learning is off.
    @discardableResult
    func learn(_ fresh: Recipe) throws -> Bool {
        var learned = false
        try change { saved in
            guard saved.learning else { return nil }
            learned = true
            let old = saved.recipes.first { $0.goal == fresh.goal }
            let recipe = old?.refreshed(by: fresh) ?? fresh
            let others = saved.recipes.filter { $0.id != recipe.id }.sorted { $0.lastUsed > $1.lastUsed }
            return Saved(learning: true, recipes: [recipe] + others.prefix(Self.maxRecipes - 1))
        }
        return learned
    }

    /// A replay reached its end with every check met.
    func succeeded(_ id: String, now: Date) throws {
        try update(id) { recipe in
            recipe.updated(successes: recipe.successes + 1, failuresInARow: recipe.isDisabled ? nil : 0, lastUsed: now)
        }
    }

    /// A replay stopped at `step`. Two in a row, at any steps, disable the recipe.
    func failed(_ id: String, step: Int, now: Date) throws {
        try update(id) { recipe in
            guard recipe.steps.indices.contains(step) else { throw RecipeError.badStep }
            return recipe.updated(failures: recipe.failures + 1, failuresInARow: recipe.failuresInARow + 1,
                                  lastFailedStep: .some(step), lastUsed: now)
        }
    }

    /// Replaces one step with the one that worked instead. `call` is the replay it happened in. Same rules as a new
    /// recipe (throws RecipeRejection). Does not enable a disabled recipe. Ignored while learning is off.
    func repair(_ call: RecipeCall, step: Int, with executed: ExecutedStep, now: Date) throws {
        guard isLearning else { return }
        try update(call.id) { recipe in
            guard recipe.steps.indices.contains(step) else { throw RecipeError.badStep }
            try Self.checkValues(call.values, for: recipe)
            let compiler = StepCompiler(slots: try SlotTable(values: call.values), checks: checks)
            guard let fixed = try compiler.compile(executed) else { throw RecipeRejection.noSteps }
            guard recipe.context.matches(app: executed.map.bundleID, page: executed.map.page),
                  (recipe.page == nil) == (executed.map.page == nil) else { throw RecipeRejection.noControl }
            let old = recipe.steps[step]
            let steps = recipe.steps.enumerated().map { $0 == step ? fixed.needingApproval(old.needsApproval) : $1 }
            return recipe.updated(steps: steps, lastUsed: now)
        }
    }

    // MARK: Choosing and filling

    /// Only a goal that already worked, whitespace aside. Everything else is the model's choice through run_recipe.
    func exact(goal: String) -> RecipeCall? {
        let goal = Recipe.normalized(goal), digest = Recipe.digest(goal)
        return list().lazy.filter { !$0.isDisabled }.compactMap { recipe in
            recipe.values(inKnownGoal: goal, digest: digest).map { RecipeCall(id: recipe.id, values: $0) }
        }.first
    }

    /// Only offer goals usable here. Prefer an exact page match.
    func offers(app: String?, page: String?) -> [RecipeOffer] {
        func place(_ recipe: Recipe) -> Int {
            if let page, recipe.page == page { return 2 }
            return recipe.page == nil ? 0 : 1
        }
        // list() is already newest first; the offset keeps that order for ties.
        return list().enumerated()
            .filter { !$1.isDisabled && $1.context.matches(app: app, page: page)
                && $1.offer.goal.utf16.count <= Self.maxOfferGoal }
            .sorted { a, b in
                (place(b.element), b.element.successRate, a.offset) < (place(a.element), a.element.successRate, b.offset)
            }
            .prefix(Self.maxOffers).map(\.element.offer)
    }

    func program(for call: RecipeCall) throws -> RecipeProgram {
        guard let recipe = try read().recipes.first(where: { $0.id == call.id }) else { throw RecipeError.notFound }
        guard !recipe.isDisabled else { throw RecipeError.disabled }
        try Self.checkValues(call.values, for: recipe)
        let steps = try recipe.steps.map { step in
            ProgramStep(action: try step.action.filled(call.values), target: try step.target?.filled(call.values),
                        expect: try step.expect?.filled(call.values))
        }
        // A new value can turn a harmless label into "Delete", so ask again with the filled text.
        let approvals = steps.indices.filter { index in
            let control = steps[index].target.map {
                ScreenControl(id: -1, role: $0.role, label: $0.label, value: nil, x: 0, y: 0, width: 0, height: 0)
            }
            return recipe.steps[index].needsApproval || checks.irreversible(steps[index].action, control)
        }
        let focus = try recipe.steps.map { step -> ControlTarget? in
            guard case .control(let target) = step.focus else { return nil }
            return try target.filled(call.values)
        }
        return RecipeProgram(context: recipe.context, focus: focus, id: recipe.id,
                             steps: steps, needsApproval: Set(approvals))
    }

    private static func checkValues(_ values: [String: String], for recipe: Recipe) throws {
        guard Set(values.keys) == Set(recipe.slots) else { throw RecipeError.wrongSlots }
        for name in recipe.slots where !SlotTable.valid(values[name]!) { throw RecipeError.invalidValue(name) }
    }

    // MARK: File

    private func update(_ id: String, _ body: (Recipe) throws -> Recipe) throws {
        try change { saved in
            guard saved.recipes.contains(where: { $0.id == id }) else { throw RecipeError.notFound }
            return Saved(learning: saved.learning, recipes: try saved.recipes.map { $0.id == id ? try body($0) : $0 })
        }
    }

    private func read() throws -> Saved {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return Saved() }
        return try locked(load)
    }

    /// Nil from `body` leaves the file alone.
    private func change(_ body: (Saved) throws -> Saved?) throws {
        let files = FileManager.default
        try files.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        try locked { if let next = try body(load()) { try save(next) } }
    }

    /// The lock belongs to this open descriptor, so it also holds between two stores and two processes.
    private func locked<T>(_ body: () throws -> T) throws -> T {
        let folder = open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard folder >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(folder) }
        while flock(folder, LOCK_EX) != 0 {
            guard errno == EINTR else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
        return try body()
    }

    private func load() throws -> Saved {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return Saved() }
        let data = try Data(contentsOf: fileURL)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        if let saved = try? decoder.decode(Saved.self, from: data), saved.version == Self.version { return saved }
        // Damaged or from a newer app: keep it under another name. If that fails, throw before anything is written.
        let aside = directory.appendingPathComponent(Self.asidePrefix + UUID().uuidString + ".json")
        guard rename(fileURL.path, aside.path) == 0 else { throw RecipeError.unreadable }
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: aside.path)
        // Sorted keys put "learning" first, so "off" is still legible in a file cut short.
        let empty = Saved(learning: data.range(of: Data("\"learning\":false".utf8)) == nil)
        if !empty.learning { try save(empty) }
        return empty
    }

    private func save(_ saved: Saved) throws {
        let files = FileManager.default
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(saved)
        let temp = directory.appendingPathComponent(Self.tempPrefix + UUID().uuidString + ".json")
        do {
            guard files.createFile(atPath: temp.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
                throw CocoaError(.fileWriteUnknown)
            }
            guard rename(temp.path, fileURL.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        } catch {
            try? files.removeItem(at: temp)
            throw error
        }
    }
}
