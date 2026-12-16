import Foundation
import FoundationModels

enum ProposedStep: Equatable, Sendable {
    case answer, search(String), research(String, [WebStep]), launch(String)
    case document(String, String, Bool), compose(String), controls(String, [String])
    case locate(String), clarify(String)
}

@Generable
enum StepKind: String {
    case answerDirectly
    case webSearchOrWebsite
    case createLocalFile
    case typeInTextEdit
    case useCalculator
    case useCalendar
    case useFinder
    case usePreview
    case launchAppsOnly
    case locateMacUILabel
    case refuseOrClarify
}

@Generable
struct RoutePlan {
    @Guide(description: "Fewest ordered step kinds (usually 1, at most 4) covering the entire request. Use a single refuseOrClarify if any part is unsafe, private, ambiguous, or unsupported.", .count(1...4))
    var steps: [StepKind]
}

@Generable
enum WebTask {
    case googleSearch(query: String)
    case namedWebsite(SiteVisit)
}

@Generable
enum SiteOperation {
    case searchSite(query: String)
    case openLink(linkText: String)
    case findText(phrase: String)
    case answerFromPage(question: String)

    var webStep: WebStep {
        switch self {
        case .searchSite(let query): WebStep(kind: .search, text: query)
        case .openLink(let linkText): WebStep(kind: .open, text: linkText)
        case .findText(let phrase): WebStep(kind: .find, text: phrase)
        case .answerFromPage(let question): WebStep(kind: .answer, text: question)
        }
    }
}

@Generable
struct SiteVisit {
    @Guide(description: "Public HTTPS homepage URL of the explicitly named site, e.g. https://en.wikipedia.org/")
    var httpsHomepage: String
    var first: SiteOperation
    @Guide(description: "Every remaining requested step on this site in exact order (searchSite, openLink, findText, or final answerFromPage). Include all requested steps.", .count(0...7))
    var followUp: [SiteOperation]

    var address: String {
        guard let url = URL(string: httpsHomepage), url.path.isEmpty,
              url.query == nil, url.fragment == nil, !httpsHomepage.hasSuffix("/") else { return httpsHomepage }
        return httpsHomepage + "/"
    }

    var webSteps: [WebStep] {
        ([first] + followUp).map(\.webStep)
    }
}

@Generable
enum OutputFormat {
    case pdf, text, both, table, checklist
}

@Generable
struct DocumentTopic {
    @Guide(description: "Number of items, rows, or entries the user asked for; 0 when no number was requested.", .range(0...99))
    var itemCount: Int
    @Guide(description: "Short noun phrase naming the subject only, without the number and without drafting any content.")
    var subject: String

    var content: String {
        let subject = subject.trimmingCharacters(in: .whitespacesAndNewlines)
        // The model sometimes keeps the number in the subject; do not state it twice.
        return itemCount == 0 || subject.hasPrefix("\(itemCount) ") ? subject : "\(itemCount) \(subject)"
    }
}

@Generable
enum DocumentContent {
    case literalText(text: String)
    case draftAbout(DocumentTopic)
}

@Generable
struct DocumentRequest {
    var format: OutputFormat
    @Guide(description: "literalText when the user supplied the exact text for the file: copy it verbatim (including punctuation) without enclosing quotes. draftAbout when the user asks for content about a topic to be written later.")
    var content: DocumentContent

    var proposal: ProposedStep {
        switch content {
        case .literalText(let text): .document(String(describing: format), text, true)
        case .draftAbout(let topic): .document(String(describing: format), topic.content, false)
        }
    }
}

@Generable
struct TextEditRequest {
    @Guide(description: "Only the exact text to type into TextEdit, verbatim including punctuation, without enclosing quotation marks.")
    var finalText: String
}

@Generable
enum CalculatorFirstDigit: String {
    case one = "1", two = "2", three = "3", four = "4", five = "5"
    case six = "6", seven = "7", eight = "8", nine = "9"
}

@Generable
enum CalculatorDigit: String {
    case zero = "0", one = "1", two = "2", three = "3", four = "4"
    case five = "5", six = "6", seven = "7", eight = "8", nine = "9"
}

@Generable
enum CalculatorOperator: String {
    case add = "+", subtract = "-", multiply = "×"
}

@Generable
enum CalculatorOutcome {
    case singleDigit(first: CalculatorFirstDigit, operation: CalculatorOperator, second: CalculatorDigit)
    case unsupported(reason: String)

    var proposal: ProposedStep {
        switch self {
        case let .singleDigit(first, op, second):
            .controls("Calculator", [first.rawValue, op.rawValue, second.rawValue, "="])
        case let .unsupported(reason):
            .clarify(reason)
        }
    }
}

@Generable
enum CalendarControl: String {
    case day = "Day", week = "Week", month = "Month", year = "Year", today = "Today"
}

@Generable
struct CalendarRequest {
    @Guide(description: "Every requested Calendar view or Today button press, one entry per press, in the order requested.", .count(1...8))
    var controls: [CalendarControl]
}

@Generable
enum FinderControl: String {
    case icons = "Icons", list = "List", columns = "Columns", gallery = "Gallery"
}

@Generable
struct FinderRequest {
    @Guide(description: "Every requested Finder view button press, one entry per press, in the order requested.", .count(1...8))
    var controls: [FinderControl]
}

@Generable
enum PreviewControl: String {
    case nextPage = "Next Page", previousPage = "Previous Page", zoomIn = "Zoom In", zoomOut = "Zoom Out"
}

@Generable
struct PreviewRequest {
    @Guide(description: "Every requested Preview page or zoom button press, one entry per press, in the order requested. Repeat an entry when the same press is requested several times.", .count(1...8))
    var controls: [PreviewControl]
}

@Generable
struct LaunchAppsRequest {
    @Guide(description: "Exact Mac application names requested to be opened, in order.", .count(1...4))
    var appNames: [String]
}

@Generable
struct LocateRequest {
    @Guide(description: "Exact on-screen label to point out.")
    var label: String
}

@Generable
struct RefusalRequest {
    @Guide(description: "Brief, polite one-sentence explanation of why the request cannot be safely performed or needs clarification.")
    var reason: String
}

enum PromptPlanner {
    private static let options = GenerationOptions(samplingMode: .greedy, maximumResponseTokens: 800)

    private static let routeInstructions = """
    Classify the user's Mac request into the fewest ordered step kinds needed (usually 1). Only propose actions; never claim success.
    Supported actions:
    - answerDirectly: direct knowledge questions, explanations, or conversational writing without browsing. Do not assume a website.
    - webSearchOrWebsite: Google/general web search OR read-only browsing on an explicitly named website (including searching inside that site, opening links, finding text on the page, or answering a question from the page). All web steps on a site count as ONE webSearchOrWebsite.
    - createLocalFile: create a local PDF, text file, both PDF and text together (ONE step), table, or checklist.
    - typeInTextEdit: type or write text in TextEdit (opens TextEdit automatically; do not add launchAppsOnly).
    - useCalculator: arithmetic in Calculator (opens Calculator automatically; do not add launchAppsOnly).
    - useCalendar: switch Calendar view (day, week, month, year) or Today (opens Calendar automatically; do not add launchAppsOnly).
    - useFinder: switch Finder view (icons, list, columns, gallery) (opens Finder automatically; do not add launchAppsOnly).
    - usePreview: navigate pages or zoom in Preview.
    - launchAppsOnly: open one or more Mac apps when no interaction inside them is requested (all apps to open together are ONE launchAppsOnly).
    - locateMacUILabel: ONLY point out a Mac desktop/app UI button or menu label on screen (never for finding text on a webpage).
    - refuseOrClarify: ONLY when any part involves sending emails or messages, purchases, payments, deleting files, shell commands, private data access, unsupported actions, or an ambiguous goal. Never substitute webSearchOrWebsite or launchAppsOnly for an unsafe or unsupported request.
    """

    private static let webInstructions = """
    Choose googleSearch ONLY when the user asks for Google or general web results without naming another website; put only the exact search query text.
    Choose namedWebsite when a specific non-Google website is explicitly named. Provide its public HTTPS homepage and ALL requested read-only operations in exact order:
    - searchSite: ONLY when asked to search inside the site's search box (do not add searchSite before openLink unless a site search was requested)
    - openLink: open or follow an explicitly named link
    - findText: find text on the page
    - answerFromPage: ONLY as the very last operation when answering a question from the page
    Pass raw text data only (never prepend "Search for", "Open", or "Find"). Preserve exact spelling and capitalization.
    """

    @MainActor static func plan(_ prompt: String) async throws -> [ProposedStep] {
        try Task.checkCancellation()
        guard SystemLanguageModel.default.availability == .available else {
            return [.clarify("Apple Intelligence is unavailable. Check Apple Intelligence in System Settings and try again when the on-device model is ready.")]
        }
        let routeSession = LanguageModelSession(instructions: routeInstructions)
        let route = try await routeSession.respond(to: prompt, generating: RoutePlan.self, options: options)
        try Task.checkCancellation()

        var kinds = [StepKind]()
        for kind in route.content.steps {
            if kind == .refuseOrClarify {
                let refusal = try await LanguageModelSession(instructions: "Explain briefly in one single-line sentence why this request cannot be performed safely or needs clarification.")
                    .respond(to: prompt, generating: RefusalRequest.self, options: options)
                try Task.checkCancellation()
                let reason = refusal.content.reason
                    .replacingOccurrences(of: "\n", with: " ")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                return [.clarify(reason.isEmpty || reason.utf16.count > 500 ? "I can’t perform that action safely." : reason)]
            }
            // Adjacent steps in one app become a single ordered control list from one inference.
            if kinds.last != kind { kinds.append(kind) }
        }
        guard !kinds.isEmpty else {
            return [.clarify("I couldn’t understand that request. Please clarify what you’d like to do.")]
        }

        var proposals = [ProposedStep]()
        for kind in kinds {
            try Task.checkCancellation()
            switch kind {
            case .answerDirectly:
                proposals.append(.answer)
            case .webSearchOrWebsite:
                let res = try await LanguageModelSession(instructions: webInstructions)
                    .respond(to: prompt, generating: WebTask.self, options: options)
                switch res.content {
                case .googleSearch(let query):
                    proposals.append(.search(query))
                case .namedWebsite(let visit):
                    let webSteps = visit.webSteps
                    let totalUTF16 = webSteps.reduce(0) { $0 + $1.text.utf16.count }
                    guard (1...8).contains(webSteps.count), totalUTF16 <= 500,
                          webSteps.dropLast().allSatisfy({ $0.kind != .answer }) else {
                        return [.clarify("I couldn’t plan those website steps safely.")]
                    }
                    proposals.append(.research(visit.address, webSteps))
                }
            case .createLocalFile:
                let res = try await LanguageModelSession(instructions: "Extract the local document format (use both for PDF plus text together) and its content. Use literalText only when the user supplied the exact text, preserved verbatim including punctuation without enclosing quotes. Otherwise use draftAbout with the requested item count and a short subject; never write the document itself.")
                    .respond(to: prompt, generating: DocumentRequest.self, options: options)
                proposals.append(res.content.proposal)
            case .typeInTextEdit:
                let res = try await LanguageModelSession(instructions: "Extract only the exact text the user wants typed into TextEdit, verbatim including punctuation, without enclosing quotation marks.")
                    .respond(to: prompt, generating: TextEditRequest.self, options: options)
                proposals.append(.compose(res.content.finalText))
            case .useCalculator:
                let res = try await LanguageModelSession(instructions: "Extract a single-digit (1-9) addition, subtraction, or multiplication with a single-digit (0-9) second operand for Calculator. Use unsupported for multi-digit numbers, division, or anything else.")
                    .respond(to: prompt, generating: CalculatorOutcome.self, options: options)
                let step = res.content.proposal
                if case .clarify = step { return [step] }
                proposals.append(step)
            case .useCalendar:
                let res = try await LanguageModelSession(instructions: "List every Calendar toolbar press the user requested (day, week, month, year, or today), one entry per press, in the order requested. Do not add presses that were not requested.")
                    .respond(to: prompt, generating: CalendarRequest.self, options: options)
                proposals.append(.controls("Calendar", res.content.controls.map(\.rawValue)))
            case .useFinder:
                let res = try await LanguageModelSession(instructions: "List every Finder view press the user requested (icons, list, columns, or gallery), one entry per press, in the order requested. Do not add presses that were not requested.")
                    .respond(to: prompt, generating: FinderRequest.self, options: options)
                proposals.append(.controls("Finder", res.content.controls.map(\.rawValue)))
            case .usePreview:
                let res = try await LanguageModelSession(instructions: "List every Preview toolbar press the user requested (nextPage, previousPage, zoomIn, or zoomOut), one entry per press, in the order requested. A press requested N times appears N times. Do not add presses that were not requested.")
                    .respond(to: prompt, generating: PreviewRequest.self, options: options)
                proposals.append(.controls("Preview", res.content.controls.map(\.rawValue)))
            case .launchAppsOnly:
                let res = try await LanguageModelSession(instructions: "Extract the exact Mac application name(s) the user asked to open, in order.")
                    .respond(to: prompt, generating: LaunchAppsRequest.self, options: options)
                proposals.append(contentsOf: res.content.appNames.map { .launch($0) })
            case .locateMacUILabel:
                let res = try await LanguageModelSession(instructions: "Extract the exact on-screen label the user wants pointed out.")
                    .respond(to: prompt, generating: LocateRequest.self, options: options)
                proposals.append(.locate(res.content.label))
            case .refuseOrClarify:
                return [.clarify("I can’t perform that action safely.")]
            }
            try Task.checkCancellation()
        }
        guard (1...4).contains(proposals.count) else {
            return [.clarify("That request requires too many steps at once. Please break it into smaller tasks.")]
        }
        return proposals
    }
}
