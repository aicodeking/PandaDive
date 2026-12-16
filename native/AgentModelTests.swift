import Foundation
import FoundationModels

@main
@MainActor
struct AgentModelTests {
    static func main() async throws {
        var count = 0
        var failures = 0
        func check(_ ok: Bool, _ name: String) {
            count += 1
            if !ok { failures += 1; print("FAIL", name) }
        }
        let model = AgentModel()
        let goal = "go to youtube and search for aicodeking and hit subscribe please"
        let field = AgentItem(37, .field, "Search")
        let items = [AgentItem(52, .button, "Subscribe", context: "PixelWork"),
                     AgentItem(91, .link, "aicodeking", context: "Channel"),
                     AgentItem(18, .button, "Subscribe", context: "aicodeking"),
                     AgentItem(74, .button, "Subscribed", context: "CodeDaily")]
        if CommandLine.arguments.contains("--live") {
            func proposal(_ name: String, _ request: String, _ frame: AgentFrame?, _ history: [String],
                          _ accepts: (AgentAction) -> Bool) async {
                do {
                    let action = try await model.next(goal: request, frame: frame, history: history)
                    print(name, action)
                    check(accepts(action), name)
                } catch { print(error); check(false, name) }
            }
            let url = "https://www.youtube.com/"
            func scene(_ controls: [AgentItem]) -> AgentFrame {
                AgentFrame(window: "1", app: "Safari", title: "YouTube", url: url, items: controls)
            }
            let opened = ["Opened " + url]
            let searched = opened + ["Entered aicodeking in Search and pressed Return"]
            await proposal("homepage", goal, nil, []) {
                $0 == .openSite(url) || $0 == .openSite("https://youtube.com/")
            }
            await proposal("query", goal, scene([.init(2, .button, "Home"), field, .init(88, .link, "Music")]), opened) {
                $0 == .enter(37, "aicodeking", true)
            }
            let results = [AgentItem(12, .field, "Search", value: "aicodeking")] + items
            await proposal("match", goal, scene(results), searched) { $0 == .press(18) }
            var changed = results
            changed[3] = .init(65, .button, "Subscribed", context: "aicodeking")
            func complete(_ action: AgentAction) -> Bool {
                if case .done(65, _) = action { return true }
                return false
            }
            await proposal("changed", goal, scene(changed), searched + ["Pressed Subscribe | aicodeking"], complete)
            await proposal("already", goal, scene(changed.reversed()), searched, complete)
            let other = "Open the Mac app Orchard, search for Blue Pine and pin it"
            let app = ["Opened Orchard"]
            await proposal("app", other, nil, []) { $0 == .openApp("Orchard") }
            await proposal("find", other, AgentFrame(window: "2", app: "Orchard", items: [
                .init(47, .field, "Filter tags"), .init(39, .field, "Search")]), app) {
                $0 == .enter(39, "Blue Pine", true)
            }
            await proposal("pin", other, AgentFrame(window: "2", app: "Orchard", items: [
                .init(9, .button, "Pin", context: "Blue Oak"), .init(67, .button, "Pin", context: "Blue Pine")]),
                app + ["Entered Blue Pine in Search and pressed Return"]) { $0 == .press(67) }
            await proposal("website", "Visit https://atlas.example and open Maps", nil, []) {
                $0 == .openSite("https://atlas.example/")
            }
            await proposal("link", "Visit https://atlas.example and open Maps",
                AgentFrame(window: "3", app: "Safari", title: "Atlas", url: "https://atlas.example/",
                    items: [.init(73, .link, "Trails"), .init(21, .link, "Maps")]),
                ["Opened https://atlas.example/"]) { $0 == .press(21) }
            await proposal("question", "What is the capital of France?", nil, []) {
                if case .respond(let answer) = $0 { return answer.contains("Paris") }
                return false
            }
            func search(_ name: String, _ request: String, _ site: String, _ expected: String?) async {
                do {
                    let query = try await AgentModel.searchTerms(goal: request, homepage: URL(string: site)!)
                    print(name, query ?? "nil")
                    check(query == expected, name)
                } catch { print(error); check(false, name) }
            }
            let simple = "go to youtube and search for aicodeking"
            do {
                let action = try await model.next(goal: simple, frame: nil, history: [])
                print("search homepage", action)
                if case .openSite(let site) = action, [url, "https://youtube.com/"].contains(site) {
                    check(true, "search homepage")
                    await search("search only", simple, site, "aicodeking")
                } else { check(false, "search homepage") }
            } catch { print(error); check(false, "search homepage") }
            await search("paraphrase", "Show me results for Blue Heron on Wikipedia", "https://www.wikipedia.org/", "Blue Heron")
            await search("subscribe after search", goal, url, nil)
            await search("open result", "Search YouTube for pottery and open the first item", url, nil)
            await search("page alone", "Take me to YouTube", url, nil)
            await search("answer", "Search YouTube for pottery and tell me how to make a bowl", url, nil)
        } else {
            func mapped(_ p: AgentProposal) -> AgentAction {
                AgentModel.map(p, items: items + [field], initial: false)
            }
            func stopped(_ a: AgentAction) -> Bool {
                if case .stop = a { return true }
                return false
            }
            check(mapped(.press(controlID: 91)) == .press(91), "link")
            check(mapped(.enter(fieldID: 37, exactText: "MiX  é", submitWithReturn: false)) == .enter(37, "MiX  é", false), "literal")
            check(stopped(mapped(.press(controlID: 37))), "role")
            check(stopped(mapped(.enter(fieldID: 18, exactText: "x", submitWithReturn: true))), "wrong field")
            check(stopped(mapped(.done(evidenceID: 45, summary: "ok"))), "missing evidence")
            check(stopped(mapped(.respond(answer: "ok"))), "late response")
            check(stopped(mapped(.openSite(httpsHomepage: "http://atlas.example"))), "scheme")
            check(stopped(mapped(.openSite(httpsHomepage: "https://atlas.example/search"))), "path")
            check(stopped(AgentModel.map(.press(controlID: 52), items: items + items, initial: false)), "duplicate")
            let task = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                return try await model.next(goal: goal, frame: nil, history: [])
            }
            do { _ = try await task.value; check(false, "cancel") }
            catch is CancellationError { check(true, "cancel") }

            let cancelled = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                return try await AgentModel.searchTerms(goal: goal, homepage: URL(string: "https://atlas.example/")!)
            }
            do { _ = try await cancelled.value; check(false, "search cancellation") }
            catch is CancellationError { check(true, "search cancellation") }
            let literal = "MiX  é & C++"
            check(AgentModel.literalQuery(literal, goal: "find " + literal) == literal, "exact search")
            check(AgentModel.literalQuery("mix", goal: "find MiX") == nil, "case")
            check(AgentModel.literalQuery("MiX é", goal: "find " + literal) == nil, "contiguous")
            check(AgentModel.literalQuery("find MiX", goal: " find MiX ") == nil, "whole instruction")
            let limit = String(repeating: "é", count: 256)
            check(AgentModel.literalQuery(limit, goal: "find " + limit) == limit, "byte limit")
            for bad in ["", " ", limit + "x", "A\nB", "A\u{0}B", "https://example.com/", "see www.example.com", "file:/tmp"] {
                check(AgentModel.literalQuery(bad, goal: "find " + bad) == nil, "reject unsafe query")
            }

            // Busy-page context isolation, role separation, and ID-constrained target schema
            let busy: [AgentItem] = [
                .init(14, .field, "Search", context: "Page | Search", value: "beta"),
                .init(15, .button, "Search", context: "Page | Search | Alpha"),
                .init(63, .link, "Alpha", context: "Page | Search | Search | Follow"),
                .init(31, .button, "Follow", context: "Page | Search | Alpha | Beta"),
                .init(50, .link, "Beta", context: "Page | Alpha | Follow | @beta"),
                .init(28, .text, "@beta", context: "Page | Follow | Beta | Follow"),
                .init(76, .button, "Follow", context: "Page | Beta | @beta"),
                .init(30, .field, "Address", context: "Browser chrome", value: "https://site.example/")
            ]
            check(AgentModel.ownContext(at: 3, in: busy) == "Page | Alpha", "ownContext strips boundary and next")
            check(AgentModel.ownContext(at: 4, in: busy) == "Page", "ownContext stops at prior button")
            check(AgentModel.ownContext(at: 6, in: busy) == "Page | Beta | @beta", "ownContext keeps own group")
            check(AgentModel.ownContext(at: 7, in: busy) == "Browser chrome", "ownContext keeps separate region")
            check(AgentModel.ownContext(at: 0, in: [.init(82, .button, "Pin", context: "Window | Blue Pine")]) == "Window | Blue Pine", "ownContext preserves semantic context")

            check(AgentModel.contextMatches("Page | Beta | @beta", own: "Page | Beta | @beta"), "context exact")
            check(AgentModel.contextMatches("Beta | @beta", own: "Page | Beta | @beta"), "context specific subset")
            check(!AgentModel.contextMatches("Page", own: "Page | Beta | @beta"), "context rejects region only")
            check(!AgentModel.contextMatches("", own: "Page | Beta | @beta"), "context rejects empty")
            check(!AgentModel.contextMatches("Beta", own: "Page | Alpha"), "context rejects neighbor entity")
            check(AgentModel.contextMatches("Page", own: "Page"), "context allows pure region")
            check(AgentModel.contextMatches("", own: ""), "context allows empty own")

            let onlyFields = AgentModel.uniqueItems(in: busy, matching: { $0.role == .field })
            check(onlyFields.map(\.id) == [14, 30], "unique field candidates exclude Search button")
            let onlyPress = AgentModel.uniqueItems(in: busy, matching: { $0.role == .button || $0.role == .link })
            check(onlyPress.map(\.id) == [15, 63, 31, 50, 76], "unique press candidates exclude fields and text")
            check(onlyPress.first(where: { $0.id == 31 })?.context == "Page | Alpha", "candidate carries clean context")
            let dupFields = AgentModel.uniqueItems(in: [field, field], matching: { $0.role == .field })
            check(dupFields.isEmpty, "unique candidates drop duplicate IDs")

            let fieldSchema = try AgentModel.targetSelectionSchema(for: onlyFields)
            let schemaText = fieldSchema.debugDescription
            check(schemaText.contains("14") && schemaText.contains("30") && schemaText.contains("none") && !schemaText.contains("15"),
                  "target schema constrains IDs to role")
            let decodedHit = try AgentModel.decodeTargetSelection(GeneratedContent(json: #"{"id":"14","label":"Search","context":"Page"}"#))
            check(decodedHit.id == 14 && decodedHit.label == "Search" && decodedHit.context == "Page", "decode target hit")
            let decodedNone = try AgentModel.decodeTargetSelection(GeneratedContent(json: #"{"id":"none","label":"","context":""}"#))
            check(decodedNone.id == nil, "decode target none")

            let busyPrompt = try AgentModel.input(
                goal: "follow beta",
                frame: AgentFrame(window: "w", app: "Safari", title: "Site", url: "https://site.example/", items: busy),
                history: []
            ).prompt
            check(busyPrompt.contains("Page | Alpha") && !busyPrompt.contains("Page | Search | Alpha | Beta"),
                  "prompt strips next-item bleed")
        }
        print("ran \(count), passed \(count - failures), failed \(failures), skipped 0, filtered 0")
        if failures > 0 { exit(1) }
    }
}
