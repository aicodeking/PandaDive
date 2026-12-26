import CoreGraphics
import Foundation

// Shared contract for Reflex: checked programs and local recipes. See team note spec-reflex-1225.
// Architect-owned; other files build on it and may only add to it.

/// One on-screen control from the Accessibility tree. All text is untrusted screen data.
struct ScreenControl: Equatable, Codable, Sendable {
    /// Unique within one ControlMap only. Never stored in a recipe.
    let id: Int
    /// button, link, field, checkbox, radio, menu, menuitem, tab, slider, row, image, text or other.
    let role: String
    let label: String
    /// Always nil for secure fields.
    let value: String?
    /// Fractions 0...1 of the captured display, origin top left.
    let x, y, width, height: Double
    var enabled = true
    var focused = false
    var selected: Bool?
    var secure = false

    var center: CGPoint { CGPoint(x: x + width / 2, y: y + height / 2) }
}

struct ControlMap: Equatable, Sendable {
    static let maxControls = 120, maxLabel = 80, maxValue = 80, maxBytes = 16_384
    let controls: [ScreenControl]
    let activeApp, bundleID, windowTitle: String
    /// Host and path only: no query, fragment or credentials.
    let page: String?
    /// The read hit its time or size limit, so "gone" can't be proved from this map.
    var truncated = false
    /// The page or window says it is still loading. Never sent, and not a change of the screen by itself.
    var loading = false
}

/// How to find a control again after the screen changed. No coordinates and no ids.
struct ControlTarget: Equatable, Codable, Hashable, Sendable {
    let role: String
    let label: String
    /// Zero-based position among controls with the same role and label. Nil means it must be the only one.
    var index: Int?
}

/// What must be true after a step. Checked on this Mac, without a model call.
enum StepExpectation: Equatable, Codable, Sendable {
    case appears(ControlTarget)
    case gone(ControlTarget)
    case focused(ControlTarget)
    case value(ControlTarget, equals: String)
    case selected(ControlTarget, Bool)
    case window(contains: String)
    case app(String)
    case page(contains: String)
    /// The control map differs from the one before the step.
    case changed
}

struct ProgramStep: Equatable, Sendable {
    /// Coordinates are placeholders when `controlID` or `target` is set; the resolved control supplies them.
    let action: VisionAction
    /// Only valid on the first step, against the map sent with the request.
    var controlID: Int?
    var target: ControlTarget?
    var expect: StepExpectation?

    static let maxSteps = 8
    static let expectTimeout = 5.0
}

/// A saved recipe offered to the model, or picked by it.
struct RecipeOffer: Equatable, Sendable {
    let id: String
    let goal: String
    let slots: [String]
}

struct RecipeCall: Equatable, Sendable {
    let id: String
    let values: [String: String]
}

struct ProgramRequest: Sendable {
    let goal: String
    let latest: VisionObservation
    let controls: ControlMap?
    let priorJPEG: Data?
    let history: [String]
    let stepNumber: Int
    let toolOutput: VisionToolOutput?
    let userNotes: [String]
    let recipes: [RecipeOffer]
}

struct ProgramReply: Equatable, Sendable {
    enum Body: Equatable, Sendable {
        case steps([ProgramStep])
        /// answer, done, tools, ask_user, hand_off: exactly today's behaviour.
        case directive(VisionDirective)
        case recipe(RecipeCall)
    }
    let model, thought: String
    let body: Body
    var quota: VisionQuota?
}

@MainActor protocol ProgramClient: VisionClient {
    /// Calls `onStep` in order as each validated step arrives, possibly before the reply is complete.
    /// Throws if the reply fails; steps already delivered stay delivered.
    func program(_ request: ProgramRequest,
                 onStep: @escaping @MainActor (Int, ProgramStep) -> Void) async throws -> ProgramReply
}

@MainActor protocol ControlReading: AnyObject {
    /// Nil when Accessibility is unavailable or the app exposes nothing useful. Bounded in time; never throws.
    func controls() async -> ControlMap?
}
