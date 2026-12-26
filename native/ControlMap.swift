import ApplicationServices
import Foundation

// Local screen reading for Reflex: read controls, find them again, check a step, spot irreversible ones.
// Everything here is plain data from the screen. Labels are never interpreted as instructions.

// MARK: - Text

enum ControlText {
    /// One line, at most `limit` UTF-16 units. A cut text ends in "…".
    static func clean(_ raw: String, limit: Int = ControlMap.maxLabel) -> String {
        // A document can be megabytes long; only the start can survive the cut.
        let head = raw.unicodeScalars.prefix(4096).map { $0.properties.generalCategory == .control ? " " : $0 }
        let text = String(String.UnicodeScalarView(head))
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard text.utf16.count > limit else { return text }
        var result = "", used = 1
        for character in text {
            used += character.utf16.count
            if used > limit { break }
            result.append(character)
        }
        return result + "…"
    }

    /// For comparing: trimmed, whitespace collapsed, case folded.
    static func key(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            .folding(options: .caseInsensitive, locale: nil)
    }

    /// "example.com/path" for web addresses, nil for everything else.
    static func page(_ address: String?) -> String? {
        guard let address, let parts = URLComponents(string: address),
              ["http", "https"].contains(parts.scheme?.lowercased() ?? ""),
              let host = parts.host?.lowercased(), !host.isEmpty else { return nil }
        let path = parts.percentEncodedPath
        return clean(host + (path == "/" ? "" : path), limit: 200)
    }
}

// MARK: - Finding a control again

enum ControlMatch: Equatable, Sendable {
    case found(ScreenControl)
    /// There, but greyed out: don't use it.
    case disabled(ScreenControl)
    /// Several controls match and the target gave no index. Treat as not found.
    case ambiguous(count: Int)
    case notFound

    /// The control, usable or not.
    var control: ScreenControl? {
        switch self {
        case .found(let control), .disabled(let control): control
        case .ambiguous, .notFound: nil
        }
    }

    /// The control only when a step may act on it.
    var usable: ScreenControl? {
        if case .found(let control) = self { control } else { nil }
    }
}

extension ControlMap {
    fileprivate func matches(_ target: ControlTarget) -> [ScreenControl] {
        let label = ControlText.key(target.label)
        return controls.filter { $0.role == target.role && ControlText.key($0.label) == label }
    }

    /// Exact role and folded label only. Never the nearest match.
    func find(_ target: ControlTarget) -> ControlMatch {
        let matches = matches(target)
        if target.index == nil, matches.count > 1 { return .ambiguous(count: matches.count) }
        let index = target.index ?? 0
        guard matches.indices.contains(index) else { return .notFound }
        return matches[index].enabled ? .found(matches[index]) : .disabled(matches[index])
    }

    func sameContext(as other: ControlMap) -> Bool {
        bundleID == other.bundleID && activeApp == other.activeApp && windowTitle == other.windowTitle && page == other.page
    }
}

// MARK: - Checking a step

enum StepVerdict: Equatable, Sendable { case met, notMet, unknown }

struct StepCheck: Equatable, Sendable {
    enum Evidence: String { case prefix, role, index }
    let verdict: StepVerdict
    /// The map the verdict was made from.
    let map: ControlMap?
    var loose: Evidence?
}

extension StepExpectation {
    static let pollInterval = 0.1

    func evaluate(before: ControlMap?, after: ControlMap?) -> StepVerdict {
        checked(before: before, after: after).verdict
    }

    /// Evidence after an action. This never returns a control that a subsequent action could use.
    func checked(before: ControlMap?, after: ControlMap?, actedOn: ScreenControl? = nil, allowLoose: Bool = true) -> StepCheck {
        let strict = StepCheck(verdict: exact(before: before, after: after), map: after)
        guard allowLoose, let before, let after else { return strict }
        switch self {
        case .appears(let target):
            guard strict.verdict == .notMet, !before.truncated, !after.truncated, target.index == nil,
                  let evidence = Self.newAppearance(target, before: before, after: after) else { return strict }
            return StepCheck(verdict: .met, map: after, loose: evidence)
        case .focused(let target), .selected(let target, _), .value(let target, _):
            // IDs are per-map. Carry an omitted index only across an unchanged group of exact twins.
            guard let actedOn, target.index == nil, case .ambiguous = before.find(target) else { return strict }
            let old = before.matches(target), new = after.matches(target)
            guard let index = old.firstIndex(of: actedOn) else { return strict }
            guard !before.truncated, !after.truncated, before.sameContext(as: after), old.count == new.count,
                  zip(old, new).allSatisfy({ $0.samePlace(as: $1) }),
                  new.filter({ $0.samePlace(as: actedOn) }).count == 1 else {
                return StepCheck(verdict: .unknown, map: after)
            }
            var indexed = target
            indexed.index = index
            let resolved: StepExpectation
            switch self {
            case .focused: resolved = .focused(indexed)
            case .selected(_, let on): resolved = .selected(indexed, on)
            case .value(_, let text): resolved = .value(indexed, equals: text)
            default: return strict
            }
            let verdict = resolved.exact(before: before, after: after)
            return StepCheck(verdict: verdict, map: after, loose: verdict == .met ? .index : nil)
        default: return strict
        }
    }

    /// One new candidate, with only one difference. A title can replace a button when a panel opens.
    private static func newAppearance(_ target: ControlTarget, before: ControlMap, after: ControlMap) -> StepCheck.Evidence? {
        let label = ControlText.key(target.label)
        guard let last = label.last, last.isLetter || last.isNumber else { return nil }
        func evidence(_ control: ScreenControl) -> StepCheck.Evidence? {
            let name = ControlText.key(control.label)
            if name == label {
                switch (target.role, control.role) {
                case ("menu", "menuitem"), ("button", "text"): return .role
                default: return nil
                }
            }
            guard target.role == control.role, name.hasPrefix(label),
                  let boundary = name.dropFirst(label.count).first,
                  boundary.isWhitespace || (boundary.isPunctuation && boundary != "_") else { return nil }
            return .prefix
        }
        let candidates = after.controls.compactMap(evidence)
        guard candidates.count == 1, !before.controls.contains(where: { evidence($0) != nil }) else { return nil }
        return candidates.first
    }

    private func exact(before: ControlMap?, after: ControlMap?) -> StepVerdict {
        guard let after else { return .unknown }
        switch self {
        case .appears(let target):
            return Self.check(target, in: after) { _ in .met }
        case .gone(let target):
            // If it wasn't there before, its absence says nothing about the step.
            guard let before, !before.truncated, !after.truncated, before.find(target) != .notFound
            else { return .unknown }
            return after.find(target) == .notFound ? .met : .notMet
        case .focused(let target):
            return Self.check(target, in: after) { $0.focused ? .met : .notMet }
        case .value(let target, let expected):
            if let verdict = after.renamedMenu(target, holds: expected, before: before) { return verdict }
            return Self.check(target, in: after) { control in
                guard !control.secure, let value = control.value else { return .unknown }
                let wanted = ControlText.clean(expected, limit: .max)
                if value == wanted { return .met }
                // Both cut to the same start: the rest can't be compared.
                return value == ControlText.clean(expected, limit: ControlMap.maxValue) ? .unknown : .notMet
            }
        case .selected(let target, let wanted):
            return Self.check(target, in: after) { control in
                control.selected.map { $0 == wanted ? .met : .notMet } ?? .unknown
            }
        case .window(let text):
            return Self.contains(after.windowTitle, text)
        case .app(let name):
            let key = ControlText.key(name)
            guard !key.isEmpty else { return .unknown }
            return [after.activeApp, after.bundleID].contains { ControlText.key($0) == key } ? .met : .notMet
        case .page(let text):
            guard let page = after.page else { return .unknown }
            let wanted = ControlText.page(text) ?? text
            return Self.contains(page.removingPercentEncoding ?? page, wanted.removingPercentEncoding ?? wanted)
        case .changed:
            guard let before, !before.truncated, !after.truncated else { return .unknown }
            var shown = after
            shown.loading = before.loading
            return before == shown ? .notMet : .met
        }
    }

    private static func check(_ target: ControlTarget, in map: ControlMap,
                              _ body: (ScreenControl) -> StepVerdict) -> StepVerdict {
        let match = map.find(target)
        if let control = match.control { return body(control) }
        return match == .notFound && !map.truncated ? .notMet : .unknown
    }

    private static func contains(_ text: String, _ part: String) -> StepVerdict {
        let part = ControlText.key(part)
        guard !part.isEmpty else { return .unknown }
        return ControlText.key(text).contains(part) ? .met : .notMet
    }

    /// Reads until met or `timeout`, then returns the last verdict. Always reads at least once.
    /// Throws CancellationError as soon as the task is cancelled.
    @MainActor func waitUntilMet(
        before: ControlMap?, timeout: Double = ProgramStep.expectTimeout,
        actedOn: ScreenControl? = nil, allowLoose: Bool = true,
        read: @MainActor () async -> ControlMap?,
        now: @MainActor () -> Double = { ProcessInfo.processInfo.systemUptime },
        sleep: @MainActor (Double) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }
    ) async throws -> StepCheck {
        let end = now() + timeout
        while true {
            try Task.checkCancellation()
            let map = await read()
            try Task.checkCancellation()
            let check = checked(before: before, after: map, actedOn: actedOn, allowLoose: allowLoose)
            let left = end - now()
            if check.verdict == .met || left <= 0 { return check }
            try await sleep(min(Self.pollInterval, left))
        }
    }
}

// MARK: - Irreversible controls

/// Classifies on-screen labels only, never the user's goal. Errs towards irreversible.
enum IrreversibleControl {
    /// Even an ordinary save can leave an error message resembling a success label.
    static func saves(_ control: ScreenControl) -> Bool { tokens(control.label).contains("save") }

    static func matches(_ control: ScreenControl) -> Bool { matches(role: control.role, label: control.label) }

    /// Would clicking this control look irreversible? Clicking into a text field never is.
    static func matches(role: String, label: String) -> Bool {
        role != "field" && looksIrreversible(label, cutIsUnsure: ["button", "menuitem", "other"].contains(role))
    }

    /// Would pressing Return (or typing with submit) in this app and field look irreversible?
    static func matchesSubmit(bundleID: String, page: String?, field: ScreenControl?) -> Bool {
        guard !bundleID.isEmpty, let field, !messagingApps.contains(bundleID.lowercased()) else { return true }
        let host = page?.split(separator: "/").first.map { $0.lowercased() } ?? ""
        if messagingHosts.contains(where: { host == $0 || host.hasSuffix("." + $0) }) { return true }
        return looksIrreversible(field.label, cutIsUnsure: true)
            || !tokens(field.label).isDisjoint(with: composerWords)
    }

    private static func looksIrreversible(_ label: String, cutIsUnsure: Bool) -> Bool {
        // Invisible format characters could split a word.
        let visible = String(String.UnicodeScalarView(label.unicodeScalars.filter {
            $0.properties.generalCategory != .format
        }))
        guard visible.contains(where: { $0.isLetter || $0.isNumber }) else { return true } // icon or empty
        if cutIsUnsure, visible.hasSuffix("…"), visible.utf16.count >= ControlMap.maxLabel - 12 { return true }
        let plain = visible.folding(options: [.caseInsensitive, .widthInsensitive], locale: nil)
        if plain.unicodeScalars.contains(where: isUncoveredLetter) { return true }
        if symbols.contains(where: plain.contains) || asian.contains(where: plain.contains) { return true }
        if ["是", "好", "好的"].contains(plain.trimmingCharacters(in: .whitespaces)) { return true }
        let list = tokenList(visible)
        let joined = " " + list.joined(separator: " ") + " "
        return !Set(list).isDisjoint(with: words)
            || stems.contains(where: joined.contains)
            || phrases.contains { joined.contains(" \($0) ") }
            || (list.count > 1 && !Set(list).isDisjoint(with: cancelWords)) // "Cancel" is safe, "Cancel order" isn't
            || (plain.contains("取消") && plain.count > 2) || (plain.contains("キャンセル") && plain.count > 5)
    }

    /// Letters of a script the lists below don't cover.
    private static func isUncoveredLetter(_ scalar: Unicode.Scalar) -> Bool {
        guard scalar.properties.isAlphabetic else { return false }
        return switch scalar.value {
        case 0...0x36F, 0x1E00...0x1EFF, 0x3005...0x3007, 0x3040...0x30FF, 0x31F0...0x31FF,
             0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0x20000...0x3FFFF: false
        default: true
        }
    }

    private static func tokens(_ text: String) -> Set<String> { Set(tokenList(text)) }

    private static func tokenList(_ text: String) -> [String] {
        var spaced = "", previousLower = false
        for character in text {
            if previousLower, character.isUppercase { spaced.append(" ") } // btnSend
            spaced.append(character)
            previousLower = character.isLowercase
        }
        return spaced.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            .split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }

    private static func list(_ text: String) -> Set<String> { Set(text.split(whereSeparator: \.isWhitespace).map(String.init)) }

    // Written without accents: labels are folded the same way.
    private static let words = list("""
        send resend delete erase remove discard trash destroy wipe purge clear empty reset uninstall overwrite replace
        pay payment buy purchase checkout order preorder subscribe unsubscribe donate bid book reserve publish post
        repost tweet submit transfer wire withdraw deposit invest trade sell confirm ok okay yes accept agree approve
        authorize authorise decline reject deactivate terminate revoke block report merge deploy release push commit
        unfriend unfollow invite call dial apply proceed restart shutdown

        senden sende absenden versenden zusenden schicken abschicken verschicken loschen entfernen verwerfen leeren
        zahlen zahlung bezahlen zahlungspflichtig kostenpflichtig kaufen kauf bestellen bestellung veroffentlichen
        posten uberweisen uberweisung ubertragen abbestellen abmelden abonnieren kundigen kuendigen stornieren
        bestatigen buchen spenden einreichen ubermitteln ja ersetzen uberschreiben zurucksetzen deinstallieren
        akzeptieren zustimmen annehmen ablehnen

        enviar envia enviarlo reenviar mandar borrar eliminar suprimir quitar descartar vaciar pagar paga pago comprar
        compra pedir pedido ordenar publicar postear transferir transferencia baja desuscribir desuscribirse
        suscribirse suscribir confirmar aceptar si reservar donar reemplazar restablecer desinstalar

        envoyer envoyez envoi renvoyer supprimer effacer retirer vider jeter payer payez paiement regler acheter achat
        commander commande publier poster transferer virement virer desabonner desinscrire resilier abonner confirmer
        valider accepter oui reserver soumettre remplacer reinitialiser desinstaller

        apagar excluir remover deletar esvaziar pagamento encomendar finalizar postar pix descadastrar assinar aceitar
        sim doar substituir redefinir submeter mandar

        invia elimina cancella paga acquista compra ordina pubblica conferma verzenden verwijderen betalen kopen
        bestellen plaatsen bevestigen
        """)
    private static let cancelWords = list("cancel cancelar annuler abbrechen annulla")
    private static let stems = ["delete", "erase", "unsubscri", "losch", "loesch", "supprim", "eliminar",
                                "veroffentlich", "veroeffentlich", "uberweis", "ueberweis", "bezahl", "desinscri"]
    private static let phrases = ["check out", "shut down", "don t save", "close account", "sign and", "sign document",
                                  "sign contract", "leave group", "nicht sichern", "nicht speichern", "no guardar",
                                  "ne pas enregistrer", "nao salvar"]
    private static let symbols = ["🗑", "📤", "➤"]
    private static let asian = list("""
        送信 送る 削除 消去 消す 破棄 空にする 支払 払う 購入 買う 注文 決済 公開 投稿 ポスト ツイート 振込 振り込 送金 転送
        解約 退会 解除 停止 確定 確認 承認 同意 申し込 申込 予約 はい 実行 提出 初期化 置き換え 上書き 適用 保存しない
        发送 發送 傳送 传送 寄出 送出 删除 刪除 移除 清除 清空 抹掉 擦除 丢弃 丟棄 支付 付款 付费 付費 购买 購買 买 買
        下单 下單 订购 訂購 订单 訂單 结算 結算 結帳 结账 提交 发布 發布 發佈 发表 發表 发帖 發帖 转账 轉帳 轉賬 汇款 匯款
        转让 轉讓 退订 退訂 注销 註銷 确认 确定 確定 接受 预订 預訂 卸载 重置 替换 覆盖 充值 捐 不保存 不存储
        """)
    private static let composerWords = list("""
        message messages reply comment chat dm tweet compose nachricht antwort antworten kommentar mensaje responder
        comentario comentar repondre commentaire mensagem
        """)
    private static let messagingApps = Set([
        "com.apple.mail", "com.apple.MobileSMS", "com.apple.iChat", "com.microsoft.Outlook", "com.microsoft.teams",
        "com.microsoft.teams2", "com.tinyspeck.slackmacgap", "com.hnc.Discord", "net.whatsapp.WhatsApp", "WhatsApp",
        "org.telegram.desktop", "ru.keepcoder.Telegram", "org.whispersystems.signal-desktop",
        "com.facebook.archon", "com.readdle.smartemail-Mac", "com.readdle.SparkDesktop", "com.superhuman.electron",
        "com.mimestream.Mimestream", "org.mozilla.thunderbird", "it.bloop.airmail2", "com.tencent.xinWeChat",
        "com.tencent.qq", "jp.naver.line.mac", "com.skype.skype", "us.zoom.xos", "com.automattic.beeper.desktop",
        "com.electron.lark", "im.riot.app", "com.viber.osx", "com.kakao.KakaoTalkMac", "ch.protonmail.desktop",
    ].map { $0.lowercased() })
    private static let messagingHosts = [
        "mail.google.com", "chat.google.com", "messages.google.com", "voice.google.com", "outlook.live.com",
        "outlook.office.com", "outlook.office365.com", "outlook.cloud.microsoft", "mail.yahoo.com", "mail.proton.me",
        "app.fastmail.com", "slack.com", "discord.com", "teams.microsoft.com", "teams.live.com",
        "teams.cloud.microsoft", "web.whatsapp.com", "web.telegram.org", "messenger.com", "facebook.com",
        "instagram.com", "linkedin.com", "x.com", "twitter.com", "reddit.com", "bsky.app", "threads.net",
        "threads.com", "icloud.com", "superhuman.com", "wx.qq.com",
    ]
}

// MARK: - Accessibility nodes

struct ControlAttributes<Node> {
    var role = "", subrole = ""
    var title = "", detail = "", placeholder = "", help = ""
    var url: String?
    /// Global display points, origin top left.
    var frame: CGRect?
    var hidden = false, protected = false, enabled = true, focused = false
    /// Still loading, by its own account.
    var busy = false
    var selected: Bool?
    var titleNode: Node?
    /// Visible rows or children, when the element offers them.
    var visibleChildren: [Node] = []
}

enum ControlLink: String, Sendable {
    case window = "AXFocusedWindow", focus = "AXFocusedUIElement", parent = "AXParent"
}

/// One element of an app's Accessibility tree. Every call must return within `timeout` seconds.
protocol ControlNode: Hashable, Sendable {
    /// Everything but the value. Nil when the app didn't answer.
    func attributes(timeout: Double) -> ControlAttributes<Self>?
    /// Never called for a secure field. Nil when there is none or the app didn't answer.
    func value(timeout: Double) -> String?
    /// At most `limit`. Nil when the app didn't answer.
    func children(limit: Int, timeout: Double) -> [Self]?
    func link(_ link: ControlLink, timeout: Double) -> Self?
    func pressable(timeout: Double) -> Bool
    /// Asks an app element to build its web tree. `browser`: also try the switch native apps share.
    func requestContent(browser: Bool, timeout: Double) -> Bool
}

/// The real thing. AXUIElement is an immutable handle whose calls are IPC, so any thread may use it.
struct AXControlNode: ControlNode, @unchecked Sendable {
    let element: AXUIElement

    static func app(_ pid: pid_t) -> Self { Self(element: AXUIElementCreateApplication(pid)) }

    private static let keys = [
        "AXRole", "AXSubrole", "AXTitle", "AXDescription", "AXPlaceholderValue", "AXHelp", "AXURL", "AXDocument",
        "AXPosition", "AXSize", "AXHidden", "AXProtectedContent", "AXEnabled", "AXFocused", "AXSelected",
        "AXTitleUIElement", "AXVisibleRows", "AXVisibleChildren", "AXElementBusy", "AXLoaded",
    ]

    private func ready(_ timeout: Double) -> Bool {
        // Zero would mean the system default of several seconds.
        timeout > 0 && AXUIElementSetMessagingTimeout(element, Float(timeout)) == .success
    }

    private static func node(_ value: Any?) -> Self? {
        guard let value = value as CFTypeRef?, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return Self(element: value as! AXUIElement)
    }

    private static func nodes(_ value: Any?) -> [Self] { (value as? [AnyObject] ?? []).compactMap { node($0) } }

    private static func frame(_ position: AnyObject?, _ size: AnyObject?) -> CGRect? {
        var origin = CGPoint.zero, extent = CGSize.zero
        guard let position, let size,
              CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID(),
              AXValueGetValue(position as! AXValue, .cgPoint, &origin),
              AXValueGetValue(size as! AXValue, .cgSize, &extent),
              [origin.x, origin.y, extent.width, extent.height].allSatisfy(\.isFinite) else { return nil }
        return CGRect(origin: origin, size: extent)
    }

    func attributes(timeout: Double) -> ControlAttributes<Self>? {
        var raw: CFArray?
        guard ready(timeout),
              AXUIElementCopyMultipleAttributeValues(element, Self.keys as CFArray, [], &raw) == .success,
              let values = raw as? [AnyObject], values.count == Self.keys.count else { return nil }
        // An unsupported attribute comes back as an AXError value, which fails every cast below.
        let read = Dictionary(uniqueKeysWithValues: zip(Self.keys, values))
        func text(_ key: String) -> String { read[key] as? String ?? "" }
        func address(_ key: String) -> String? { (read[key] as? URL)?.absoluteString ?? read[key] as? String }
        let rows = Self.nodes(read["AXVisibleRows"])
        return ControlAttributes(
            role: text("AXRole"), subrole: text("AXSubrole"), title: text("AXTitle"), detail: text("AXDescription"),
            placeholder: text("AXPlaceholderValue"), help: text("AXHelp"),
            url: address("AXURL") ?? address("AXDocument"),
            frame: Self.frame(read["AXPosition"], read["AXSize"]),
            hidden: read["AXHidden"] as? Bool == true, protected: read["AXProtectedContent"] as? Bool == true,
            enabled: read["AXEnabled"] as? Bool != false, focused: read["AXFocused"] as? Bool == true,
            busy: read["AXElementBusy"] as? Bool == true || read["AXLoaded"] as? Bool == false,
            selected: read["AXSelected"] as? Bool, titleNode: Self.node(read["AXTitleUIElement"]),
            visibleChildren: rows.isEmpty ? Self.nodes(read["AXVisibleChildren"]) : rows)
    }

    func value(timeout: Double) -> String? {
        var raw: CFTypeRef?
        guard ready(timeout), AXUIElementCopyAttributeValue(element, "AXValue" as CFString, &raw) == .success
        else { return nil }
        return raw as? String ?? (raw as? NSNumber)?.stringValue
    }

    func children(limit: Int, timeout: Double) -> [Self]? {
        guard ready(timeout) else { return nil }
        var raw: CFArray?
        switch AXUIElementCopyAttributeValues(element, "AXChildren" as CFString, 0, limit, &raw) {
        case .success: return Self.nodes(raw)
        // An empty list can be reported as an illegal range.
        case .noValue, .attributeUnsupported, .illegalArgument: return []
        default: return nil
        }
    }

    func link(_ link: ControlLink, timeout: Double) -> Self? {
        var raw: CFTypeRef?
        guard ready(timeout), AXUIElementCopyAttributeValue(element, link.rawValue as CFString, &raw) == .success
        else { return nil }
        return Self.node(raw)
    }

    func pressable(timeout: Double) -> Bool {
        var names: CFArray?
        return ready(timeout) && AXUIElementCopyActionNames(element, &names) == .success
            && (names as? [String])?.contains("AXPress") == true
    }

    func requestContent(browser: Bool, timeout: Double) -> Bool {
        // Up to four calls share the time.
        guard ready(timeout / 4) else { return false }
        return (["AXManualAccessibility"] + (browser ? ["AXEnhancedUserInterface"] : [])).contains { key in
            var writable = DarwinBoolean(false)
            return AXUIElementIsAttributeSettable(element, key as CFString, &writable) == .success
                && writable.boolValue
                && AXUIElementSetAttributeValue(element, key as CFString, kCFBooleanTrue) == .success
        }
    }
}

// MARK: - Walking the tree

/// One bounded walk over a front app. Synchronous; runs off the main actor.
struct ControlScan<Node: ControlNode> {
    static var maxNodes: Int { 1500 }
    static var maxChildren: Int { 400 }
    /// Longest a single call may block, so one stuck element can't use up the read.
    static var callTimeout: Double { 0.05 }

    let display: CGRect
    /// Checked before every call; `now` and `deadline` share a clock.
    let deadline: Double
    let now: () -> Double
    let cancelled: () -> Bool

    private struct Entry {
        let role: String
        var label: String
        var fallback = ""
        let value: String?
        let box: CGRect
        let enabled, focused, secure, heading: Bool
        let selected: Bool?
        let container, overlay: Int?
    }

    private struct Visit {
        let node: Node
        var clip: CGRect
        var container: Int?
        var overlay: Int?
        var inWeb = false
    }

    private var entries: [Entry] = []
    private var overlays: [(frame: CGRect, parent: Int?)] = []
    private var seen = Set<Node>()
    private var stack: [Visit] = []
    private var pageArea = 0.0
    private(set) var truncated = false
    /// Something visible says it is still loading.
    private(set) var loading = false
    private(set) var page: String?
    /// A web area with something in it was found.
    private(set) var hasWebContent = false

    init(display: CGRect, deadline: Double, now: @escaping () -> Double, cancelled: @escaping () -> Bool) {
        self.display = display
        self.deadline = deadline
        self.now = now
        self.cancelled = cancelled
    }

    /// Seconds the next call may take, or nil when the walk must stop.
    private mutating func budget() -> Double? {
        let left = deadline - now()
        guard left > 0, !cancelled() else {
            truncated = true
            return nil
        }
        return min(Self.callTimeout, left)
    }

    mutating func run(app: Node, window: Node, frame: CGRect) {
        stack = [Visit(node: window, clip: frame.intersection(display))]
        stack += openMenus(app).map { Visit(node: $0, clip: display) }
        while let visit = stack.popLast() {
            guard seen.count < Self.maxNodes else {
                truncated = true
                return
            }
            guard seen.insert(visit.node).inserted else { continue }
            guard let time = budget() else { return }
            guard let item = visit.node.attributes(timeout: time) else {
                truncated = true // it may hold anything
                continue
            }
            step(visit, item)
        }
    }

    private mutating func openMenus(_ app: Node) -> [Node] {
        var menus: [Node] = []
        if let time = budget() {
            for child in app.children(limit: 40, timeout: time) ?? [] {
                guard let time = budget() else { break }
                if ["AXMenuBar", "AXMenu"].contains(child.attributes(timeout: time)?.role) { menus.append(child) }
            }
        }
        // A context menu hangs off the element it was opened on; focus is inside it.
        var node = budget().flatMap { app.link(.focus, timeout: $0) }
        for _ in 0..<8 {
            guard let current = node, let time = budget(),
                  let role = current.attributes(timeout: time)?.role, ["AXMenu", "AXMenuItem"].contains(role)
            else { break }
            if role == "AXMenu" { menus.append(current) }
            node = budget().flatMap { current.link(.parent, timeout: $0) }
        }
        return menus
    }

    private mutating func step(_ visit: Visit, _ item: ControlAttributes<Node>) {
        guard !item.hidden else { return }
        let role = Self.role(item)
        let secure = item.protected || item.role == "AXSecureTextField" || item.subrole == "AXSecureTextField"
        if secure && role != "field" { return }
        var next = visit
        let frame = item.frame ?? .zero
        if ["AXMenu", "AXSheet", "AXPopover"].contains(item.role) {
            guard !frame.intersection(display).isEmpty else { return }
            overlays.append((frame, visit.overlay))
            next = Visit(node: visit.node, clip: display, overlay: overlays.count - 1, inWeb: visit.inWeb)
        }
        let box = frame.intersection(next.clip)
        // Off screen. A container without a size can still have visible children.
        if !frame.isEmpty && box.isEmpty { return }
        if item.busy || item.role == "AXBusyIndicator" { loading = true }
        if ["AXWebArea", "AXScrollArea"].contains(item.role), !box.isEmpty { next.clip = box }
        if item.role == "AXWebArea" {
            if !visit.inWeb, box.width * box.height > pageArea {
                pageArea = box.width * box.height
                page = ControlText.page(item.url)
            }
            next.inWeb = true
        }
        if let role, box.width >= 2, box.height >= 2,
           let index = add(role, item, box: box, secure: secure, visit: next) { next.container = index }
        if role == "field" || item.role == "AXStaticText" { return }
        // Closed native menus stay in the tree. Only a highlighted item's menu is open.
        if ["AXMenuBarItem", "AXMenuItem"].contains(item.role), !visit.inWeb, item.selected != true { return }
        descend(next, item)
    }

    private mutating func descend(_ visit: Visit, _ item: ControlAttributes<Node>) {
        var children = item.visibleChildren
        if children.isEmpty {
            guard let time = budget() else { return }
            guard let all = visit.node.children(limit: Self.maxChildren + 1, timeout: time) else {
                truncated = true
                return
            }
            children = all
        }
        if children.count > Self.maxChildren { truncated = true }
        if item.role == "AXWebArea", !children.isEmpty { hasWebContent = true }
        stack += children.prefix(Self.maxChildren).reversed().map {
            Visit(node: $0, clip: visit.clip, container: visit.container, overlay: visit.overlay, inWeb: visit.inWeb)
        }
    }

    /// Records a control. Returns its index when text inside belongs to it.
    private mutating func add(_ role: String, _ item: ControlAttributes<Node>, box: CGRect, secure: Bool,
                              visit: Visit) -> Int? {
        let isText = item.role == "AXStaticText"
        var label = [item.title, item.detail].map { ControlText.clean($0) }.first { !$0.isEmpty } ?? ""
        if role == "other" {
            guard !label.isEmpty, let time = budget(), visit.node.pressable(timeout: time) else { return nil }
        }
        if label.isEmpty, let title = item.titleNode { label = text(of: title) }
        if label.isEmpty {
            label = [item.placeholder, item.help].map { ControlText.clean($0) }.first { !$0.isEmpty } ?? ""
        }
        var value: String?
        if !secure, isText || ["field", "checkbox", "radio", "tab", "slider", "menu"].contains(role),
           let time = budget() {
            value = visit.node.value(timeout: time)
        }
        if isText, let text = value.map({ ControlText.clean($0) }), !text.isEmpty { label = text }
        if let container = visit.container, isText || role == "image" {
            // Text and icons inside a control name it; they aren't controls of their own.
            if !label.isEmpty {
                if isText { absorb(label, into: container) } else if entries[container].fallback.isEmpty {
                    entries[container].fallback = label
                }
            }
            return nil
        }
        if label.isEmpty, role == "link" { label = ControlText.clean(ControlText.page(item.url) ?? "") }
        let shown = ["field", "slider", "menu"].contains(role)
            ? value.map { ControlText.clean($0, limit: ControlMap.maxValue) } : nil
        entries.append(Entry(role: role, label: label, value: shown, box: box, enabled: item.enabled,
                             focused: item.focused, secure: secure, heading: item.role == "AXHeading",
                             selected: Self.selected(role, value, item.selected),
                             container: visit.container, overlay: visit.overlay))
        if label.isEmpty { unnamed.insert(entries.count - 1) }
        return isText || role == "image" ? nil : entries.count - 1
    }

    /// Entries that had no label of their own and take it from the text inside.
    private var unnamed = Set<Int>()

    private mutating func absorb(_ text: String, into index: Int) {
        guard unnamed.contains(index) else { return }
        entries[index].label = ControlText.clean(entries[index].label + " " + text)
    }

    private mutating func text(of node: Node) -> String {
        guard let time = budget(), let item = node.attributes(timeout: time), !item.protected else { return "" }
        let title = ControlText.clean(item.title.isEmpty ? item.detail : item.title)
        guard title.isEmpty, item.role == "AXStaticText", let time = budget() else { return title }
        return ControlText.clean(node.value(timeout: time) ?? "")
    }

    private static func selected(_ role: String, _ value: String?, _ attribute: Bool?) -> Bool? {
        switch role {
        case "checkbox", "radio", "tab":
            switch value {
            case "1": true
            case "0": false
            default: role == "tab" ? attribute : nil // mixed or unreadable
            }
        case "row": attribute
        default: nil
        }
    }

    private static func role(_ item: ControlAttributes<Node>) -> String? {
        if item.subrole == "AXTabButton" { return "tab" }
        if ["AXSwitch", "AXToggle"].contains(item.subrole) { return "checkbox" }
        return switch item.role {
        case "AXButton", "AXDisclosureTriangle": "button"
        case "AXLink": "link"
        case "AXTextField", "AXTextArea", "AXSearchField", "AXComboBox", "AXSecureTextField": "field"
        case "AXCheckBox", "AXSwitch": "checkbox"
        case "AXRadioButton": "radio"
        case "AXPopUpButton", "AXMenuButton": "menu"
        case "AXMenuItem": "menuitem"
        case "AXTab": "tab"
        case "AXSlider": "slider"
        case "AXRow", "AXOutlineRow": item.selected == nil ? nil : "row" // layout rows can't be selected
        case "AXImage": "image"
        case "AXStaticText", "AXHeading": "text"
        case "AXGroup", "AXCell", "AXGenericElement", "AXColorWell", "AXIncrementor": "other"
        default: nil
        }
    }

    // MARK: Result

    /// The controls that fit ControlMap's limits, in reading order. `allowed` gets each click point.
    mutating func finish(allowed: (CGPoint) -> Bool) -> [ScreenControl] {
        entries = entries.map { entry in
            var copy = entry
            if copy.label.isEmpty { copy.label = entry.fallback }
            return copy
        }
        let wrappers = Set(entries.compactMap { entry -> Int? in
            guard let index = entry.container, !entry.label.isEmpty,
                  ["other", "link", "button", "text"].contains(entries[index].role),
                  ControlText.key(entries[index].label) == ControlText.key(entry.label) else { return nil }
            return index
        })
        var known = Set<String>()
        let usable = entries.indices.filter { index in
            let entry = entries[index]
            guard !wrappers.contains(index),
                  !entry.label.isEmpty || !["link", "menuitem", "row", "image", "text", "other"].contains(entry.role),
                  !isCovered(entry), allowed(CGPoint(x: entry.box.midX, y: entry.box.midY)) else { return false }
            return known.insert("\(entry.role)|\(entry.box.integral)|\(entry.label)").inserted
        }
        var bytes = 2, chosen: [Int] = []
        for index in usable.sorted(by: { (rank($0), $0) < (rank($1), $1) }) {
            bytes += Self.size(entries[index])
            guard chosen.count < ControlMap.maxControls, bytes <= ControlMap.maxBytes else {
                truncated = true
                break
            }
            chosen.append(index)
        }
        return chosen.sorted().enumerated().map { control(entries[$1], id: $0) }
    }

    /// Focused control first, then anything interactive, then headings, then text and images.
    private func rank(_ index: Int) -> Int {
        let entry = entries[index]
        if entry.focused { return 0 }
        if entry.heading { return 2 }
        return ["text", "image"].contains(entry.role) ? 3 : 1
    }

    /// An open menu, sheet or popover that the control isn't part of lies over its click point.
    private func isCovered(_ entry: Entry) -> Bool {
        var own = Set<Int>(), index = entry.overlay
        while let current = index {
            own.insert(current)
            index = overlays[current].parent
        }
        let point = CGPoint(x: entry.box.midX, y: entry.box.midY)
        return overlays.indices.contains { !own.contains($0) && overlays[$0].frame.contains(point) }
    }

    /// Upper bound for one entry of the request's "controls" array.
    private static func size(_ entry: Entry) -> Int {
        let states = [!entry.enabled, entry.focused, entry.selected != nil, entry.secure].filter { $0 }.count
        return [entry.label, entry.value ?? ""].reduce(90 + 13 * states + (entry.value == nil ? 0 : 11)) { total, text in
            total + text.utf8.reduce(0) { $0 + ([0x22, 0x5C, 0x2F].contains($1) ? 2 : 1) }
        }
    }

    private func control(_ entry: Entry, id: Int) -> ScreenControl {
        // Four decimals are finer than a pixel, and keep two reads of the same screen equal.
        func round(_ value: Double) -> Double { (min(1, max(0, value)) * 10_000).rounded() / 10_000 }
        let x = round((entry.box.minX - display.minX) / display.width)
        let y = round((entry.box.minY - display.minY) / display.height)
        return ScreenControl(
            id: id, role: entry.role, label: entry.label, value: entry.secure ? nil : entry.value, x: x, y: y,
            width: round(min(entry.box.width / display.width, 1 - x)),
            height: round(min(entry.box.height / display.height, 1 - y)),
            enabled: entry.enabled, focused: entry.focused, selected: entry.selected, secure: entry.secure)
    }
}

// MARK: - Reader

/// Reads the front app's controls within `timeLimit`. Never prompts for permission and never throws.
@MainActor final class ControlReader<Node: ControlNode>: ControlReading {
    nonisolated static var timeLimit: Double { 0.15 }
    /// Kept back from the walk for the second privacy check.
    nonisolated static var reserve: Double { 0.015 }
    nonisolated static var maxRequests: Int { 3 }

    private let display: () -> CGRect?
    private let local: () -> Bool
    private let privacy: ScreenPrivacySource
    private let trusted: () -> Bool
    private let app: @Sendable (pid_t) -> Node
    private let now: @Sendable () -> Double
    /// How often each app was asked for its web tree.
    private var requests: [pid_t: Int] = [:]

    init(display: @escaping () -> CGRect?, local: @escaping () -> Bool, privacy: ScreenPrivacySource,
         trusted: @escaping () -> Bool, app: @escaping @Sendable (pid_t) -> Node,
         now: @escaping @Sendable () -> Double) {
        self.display = display
        self.local = local
        self.privacy = privacy
        self.trusted = trusted
        self.app = app
        self.now = now
    }

    func controls() async -> ControlMap? {
        let start = now()
        guard !Task.isCancelled, trusted(), let display = display(), !display.isEmpty,
              let front = privacy.frontmost(), front.pid != ProcessInfo.processInfo.processIdentifier
        else { return nil }
        let job = Job(front: front, display: display, local: local(), privacy: privacy, app: app, now: now,
                      start: start, mayRequest: requests[front.pid, default: 0] < Self.maxRequests)
        // Accessibility calls block, so keep them off the main actor.
        let work = Task.detached(priority: .userInitiated) { job.run() }
        let result = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
        switch result.request {
        case .none: break
        case .failed: requests[front.pid, default: 0] += 1
        case .sent: requests[front.pid] = Self.maxRequests
        }
        guard !Task.isCancelled, privacy.frontmost()?.pid == front.pid else { return nil }
        return result.map
    }

    private enum Request { case none, failed, sent }

    private struct Job: Sendable {
        let front: ScreenFrontApp
        let display: CGRect
        let local: Bool
        let privacy: ScreenPrivacySource
        let app: @Sendable (pid_t) -> Node
        let now: @Sendable () -> Double
        let start: Double
        let mayRequest: Bool

        private func time(until end: Double) -> Double? {
            let left = end - now()
            return left > 0 && !Task.isCancelled ? min(ControlScan<Node>.callTimeout, left) : nil
        }

        /// The current windows if this app and this exact window may be read.
        private func publicWindows(_ window: ControlAttributes<Node>) -> ScreenWindows? {
            guard let frame = window.frame, let list = try? privacy.snapshot(local: local),
                  !list.policy.blocks(front.bundleID), (try? list.requirePublic(focus: front)) != nil else { return nil }
            // The focused window needn't be the app's first one, so check it by its own title and place too.
            let focused = ScreenWindow(pid: front.pid, bundleID: front.bundleID, bounds: frame, title: window.title)
            let twins = list.windows.filter {
                $0.pid == front.pid && abs($0.bounds.minX - frame.minX) < 2 && abs($0.bounds.minY - frame.minY) < 2
                    && abs($0.bounds.width - frame.width) < 2 && abs($0.bounds.height - frame.height) < 2
            }
            return ([focused] + twins).contains(where: list.policy.blocks) ? nil : list
        }

        func run() -> (map: ControlMap?, request: Request) {
            let end = start + ControlReader.timeLimit
            // Settle a blocked app before touching its tree.
            guard let list = try? privacy.snapshot(local: local), (try? list.requirePublic(focus: front)) != nil
            else { return (nil, .none) }
            let root = app(front.pid)
            guard let first = time(until: end), let window = root.link(.window, timeout: first),
                  let second = time(until: end), let before = window.attributes(timeout: second),
                  let frame = before.frame, !frame.intersection(display).isEmpty, publicWindows(before) != nil
            else { return (nil, .none) }

            var scan = ControlScan<Node>(display: display, deadline: end - ControlReader.reserve, now: now,
                                         cancelled: { Task.isCancelled })
            scan.run(app: root, window: window, frame: frame)
            if Task.isCancelled { return (nil, .none) }

            var request = Request.none
            if mayRequest, !scan.hasWebContent, let time = time(until: end) {
                let browser = chromiumBrowsers.contains(front.bundleID ?? "")
                request = root.requestContent(browser: browser, timeout: time) ? .sent : .failed
                if request == .sent { return (nil, .sent) } // the tree is being built; the next read has it
            }
            // A tab may have changed to a private page during the walk.
            guard let time = time(until: end), let after = window.attributes(timeout: time),
                  let list = publicWindows(after) else { return (nil, request) }
            let controls = scan.finish { (try? list.requirePublic(at: $0)) != nil }
            guard !controls.isEmpty else { return (nil, request) }
            return (ControlMap(controls: controls, activeApp: front.name, bundleID: front.bundleID ?? "",
                               windowTitle: ControlText.clean(after.title, limit: 200), page: scan.page,
                               truncated: scan.truncated, loading: scan.loading), request)
        }
    }
}

/// Browsers whose tree only the shared AXEnhancedUserInterface switch turns on.
private let chromiumBrowsers: Set<String> = [
    "com.google.Chrome", "com.google.Chrome.beta", "com.google.Chrome.dev", "com.google.Chrome.canary",
    "org.chromium.Chromium", "company.thebrowser.Browser", "company.thebrowser.dia", "com.microsoft.edgemac",
    "com.brave.Browser", "com.operasoftware.Opera", "com.vivaldi.Vivaldi",
]

extension ControlReader where Node == AXControlNode {
    /// The live reader. `display`: bounds of the captured display in global points (CGDisplayBounds).
    convenience init(display: @escaping () -> CGRect?, local: @escaping () -> Bool = { false },
                     privacy: ScreenPrivacySource = ScreenPrivacySource()) {
        self.init(display: display, local: local, privacy: privacy, trusted: AXIsProcessTrusted,
                  app: { AXControlNode.app($0) }, now: { ProcessInfo.processInfo.systemUptime })
    }
}

// MARK: - Dropdowns named after their choice

extension ScreenControl {
    /// How far (as a fraction of the display) a control may drift and still count as in the same place.
    static let placeTolerance = 0.01

    func samePlace(as other: ScreenControl) -> Bool {
        abs(center.x - other.center.x) <= Self.placeTolerance && abs(center.y - other.center.y) <= Self.placeTolerance
    }
}

extension ControlMap {
    /// "Day: Thursday" becomes "Day: Wednesday" once chosen, so its old label finds nothing. Follows the one menu
    /// that had the label to the one menu at its place now. Nil when that isn't certain: judge by label as usual.
    fileprivate func renamedMenu(_ target: ControlTarget, holds expected: String, before: ControlMap?) -> StepVerdict? {
        guard target.role == "menu", let before, !before.truncated, !truncated else { return nil }
        let old = ControlText.key(target.label), wanted = ControlText.key(expected)
        let origins = before.controls.filter { $0.role == "menu" && ControlText.key($0.label) == old }
        guard !wanted.isEmpty, origins.count == 1, before.find(target) != .notFound else { return nil }
        let here = controls.filter { $0.role == "menu" && $0.samePlace(as: origins[0]) }
        guard here.count == 1, let menu = here.first else { return nil }
        let holds = menu.value.map { ControlText.key($0) == wanted } ?? false
        let label = ControlText.key(menu.label)
        if label == old { return holds ? .met : nil }
        // The old label is still somewhere else, so this may be another menu.
        guard find(target) == .notFound else { return nil }
        let name = label.hasSuffix(": " + wanted) ? label.dropLast(wanted.count) : ""
        return holds || label == wanted || (name.count > 2 && old.hasPrefix(name)) ? .met : .notMet
    }
}
