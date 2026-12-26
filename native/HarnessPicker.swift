import AppKit
import SwiftUI

struct HarnessLogo: View {
    let kind: HarnessKind?
    var size: CGFloat = 18
    @Environment(\.colorScheme) private var scheme

    // Load each bundled vector just once. Standalone swiftc previews run from the source tree.
    static let marks: [HarnessKind: NSImage] = {
        var result: [HarnessKind: NSImage] = [:]
        for kind in HarnessKind.allCases {
            let resource = Bundle.main.url(forResource: kind.rawValue, withExtension: "svg", subdirectory: "Logos")
            let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
                .appendingPathComponent("Logos/\(kind.rawValue).svg")
            if let url = resource ?? (Bundle.main.bundleURL.pathExtension == "app" ? nil : source),
               let image = NSImage(contentsOf: url) {
                // Keep the 24-unit SVG viewBox sharp on Retina menu and preview surfaces.
                image.size = NSSize(width: 96, height: 96)
                result[kind] = image
            }
        }
        return result
    }()

    private func brand(_ kind: HarnessKind) -> Color {
        let palette = AnswerPalette(scheme: scheme)
        switch kind {
        case .claude: return palette.color(0xD97757, 0xFF9E7D)
        case .gemini, .agy: return palette.color(0x8E75B2, 0xC6ABFA)
        case .dsh: return palette.color(0x5786FE, 0x90B4FF)
        case .codex, .opencode, .kimi: return palette.color(0x111111, 0xFFFFFF)
        }
    }

    var body: some View {
        Group {
            if let kind {
                if let mark = Self.marks[kind] {
                    Image(nsImage: mark).renderingMode(.template).resizable().scaledToFit()
                        .foregroundStyle(brand(kind))
                } else {
                    Text(verbatim: String(kind.shortLabel.prefix(1)))
                        .font(.system(size: size * 0.64, weight: .bold, design: .rounded))
                        .foregroundStyle(brand(kind)).frame(width: size, height: size)
                        .background(brand(kind).opacity(0.12), in: RoundedRectangle(cornerRadius: size * 0.25))
                }
            } else {
                orb
            }
        }
        .frame(width: size, height: size)
        .accessibilityLabel(kind?.displayName ?? "PandaDive")
    }

    // At menu scale only the reflection, rim and inset panda remain legible.
    private var orb: some View {
        let p = size / 48
        let glass = Color(white: 0.08)
        return ZStack {
            Circle().fill(.clear)
                .glassEffect(.regular.tint(Color(white: 0.24)), in: .circle)
            Circle().strokeBorder(.white.opacity(0.85), lineWidth: 1.5 * p)
            Ellipse().fill(.white.opacity(0.8)).frame(width: 16*p, height: 4*p)
                .rotationEffect(.degrees(-32)).offset(x: -8*p, y: -14*p)
            ForEach([-1.0, 1.0], id: \.self) { sign in
                Circle().fill(glass).frame(width: 9*p).offset(x: sign * 9*p, y: -6*p)
            }
            Ellipse().fill(.white).frame(width: 24*p, height: 19*p).offset(y: 2*p)
            ForEach([-1.0, 1.0], id: \.self) { sign in
                Ellipse().fill(glass).frame(width: 6*p, height: 8*p)
                    .rotationEffect(.degrees(-sign * 32)).offset(x: sign * 5*p, y: 2*p)
            }
            Ellipse().fill(glass).frame(width: 4*p, height: 3*p).offset(y: 6*p)
        }
        .shadow(color: glass.opacity(0.25), radius: size * 0.12)
    }
}

struct HarnessPicker: View {
    @Binding var mode: VisionProviderMode
    @Binding var kind: HarnessKind
    @Binding var model: String
    let installed: Set<HarnessKind>
    let models: (HarnessKind) -> [HarnessModelChoice]
    var compact = false
    var local: LocalModelManager? = nil
    @State private var open = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var still
    @Environment(\.colorSchemeContrast) private var contrast

    private var label: String {
        switch mode {
        case .local: "Local"
        case .bambooed: "Bambooed"
        case .harness: model.isEmpty ? kind.shortLabel : models(kind).first { $0.id == model }?.label ?? model
        }
    }

    var body: some View {
        let palette = AnswerPalette(scheme: scheme)
        let title = mode == .harness && !model.isEmpty ? "\(kind.displayName), \(label)" : label
        Button { open.toggle() } label: {
            HStack(spacing: 6) {
                HarnessLogo(kind: mode == .harness ? kind : nil, size: 18)
                if !compact {
                    Text(verbatim: label).lineLimit(1).truncationMode(.middle)
                    Image(systemName: "chevron.down").font(.system(size: 10, weight: .bold))
                        .rotationEffect(.degrees(open ? 180 : 0))
                }
            }
            .font(.system(size: 13, weight: .medium)).foregroundStyle(palette.ink)
            .padding(.horizontal, compact ? 7 : 10).frame(height: 32)
            .frame(maxWidth: compact ? 32 : 148).fixedSize(horizontal: true, vertical: false)
            .glassEffect(.regular.interactive(), in: .capsule)
            .overlay { if contrast == .increased { Capsule().strokeBorder(palette.secondary) } }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain).accessibilityLabel("Choose model").accessibilityValue(title).help(title)
        .animation(still ? nil : .spring(response: 0.26, dampingFraction: 0.96), value: open)
        .popover(isPresented: $open, arrowEdge: .top) {
            HarnessMenu(mode: $mode, kind: $kind, model: $model, installed: installed, models: models,
                        local: local, expanded: mode == .harness && installed.contains(kind) ? kind : nil) { open = false }
        }
    }
}

struct HarnessMenu: View {
    @Binding var mode: VisionProviderMode
    @Binding var kind: HarnessKind
    @Binding var model: String
    let installed: Set<HarnessKind>
    let models: (HarnessKind) -> [HarnessModelChoice]
    var local: LocalModelManager? = nil
    @State var expanded: HarnessKind?
    let close: () -> Void
    @State private var custom = false
    @State private var draft = ""
    @Environment(\.accessibilityReduceMotion) private var still
    @Environment(\.colorScheme) private var scheme
    @FocusState private var focus: Row?
    private var palette: AnswerPalette { AnswerPalette(scheme: scheme) }

    private enum Row: Hashable {
        case local, bambooed, harness(HarnessKind), model(HarnessKind, String), custom, input
    }

    private func choices(_ harness: HarnessKind) -> [HarnessModelChoice] {
        var choices = models(harness)
        if !choices.contains(where: { $0.id.isEmpty }) {
            choices.insert(HarnessModelChoice(id: "", label: "Default"), at: 0)
        }
        if harness == kind, !choices.contains(where: { $0.id == model }) {
            choices.append(.init(id: model, label: model))
        }
        return choices
    }

    private var order: [Row] {
        var result: [Row] = [.bambooed, .local]
        for harness in HarnessKind.allCases where installed.contains(harness) {
            result.append(.harness(harness))
            if expanded == harness {
                result += choices(harness).map { .model(harness, $0.id) }
                result.append(custom ? .input : .custom)
            }
        }
        return result
    }

    private func move(_ distance: Int) -> KeyPress.Result {
        let rows = order
        let current = focus.flatMap { rows.firstIndex(of: $0) } ?? 0
        focus = rows[(current + rows.count + distance) % rows.count]
        return .handled
    }

    private func select(_ provider: HarnessKind, _ id: String) {
        guard installed.contains(provider) else { return }
        kind = provider
        model = id
        mode = .harness
        close()
    }

    var body: some View {
        ScrollViewReader { reader in
            AnswerScroll(.vertical) {
                VStack(alignment: .leading, spacing: 2) {
                    row(.bambooed, VisionProviderMode.bambooed.title, subtitle: VisionProviderMode.bambooed.benefit,
                        best: true, selected: mode == .bambooed) {
                        mode = .bambooed
                        close()
                    }
                    HStack(spacing: 4) {
                        row(.local, VisionProviderMode.local.title, subtitle: VisionProviderMode.local.benefit,
                            selected: mode == .local) {
                            mode = .local
                            // Stay open so an Install or Retry button is one click away.
                            switch local?.state {
                            case .notInstalled?, .needsTools?, .failed?: break
                            default: close()
                            }
                        }
                        if let local { LocalModelStatus(manager: local, compact: true).padding(.trailing, 4) }
                    }
                    Divider().padding(.vertical, 4)
                    Text(VisionProviderMode.harness.benefit).font(.system(size: 11)).foregroundStyle(palette.secondary)
                        .fixedSize(horizontal: false, vertical: true).padding(.horizontal, 8).padding(.bottom, 2)
                    ForEach(HarnessKind.allCases, id: \.self) { harness in
                        let show = expanded == harness
                        row(.harness(harness), harness.displayName, selected: mode == .harness && kind == harness && !show) {
                            custom = false
                            expanded = show ? nil : harness
                        }.disabled(!installed.contains(harness))
                        if show && installed.contains(harness) { modelRows(harness) }
                    }
                }
                .padding(10)
                .animation(still ? nil : .spring(response: 0.26, dampingFraction: 0.96), value: expanded)
                .onChange(of: focus) { _, row in
                    if let row { reader.scrollTo(row) }
                }
            }
            .frame(width: 320).frame(maxHeight: 480)
            .glassEffect(.regular, in: .rect(cornerRadius: 18))
            .tint(palette.accent)
            .onAppear {
                focus = mode == .harness && installed.contains(kind) ? .model(kind, model)
                    : mode == .bambooed ? .bambooed : .local
            }
            .onKeyPress(.upArrow) { move(-1) }
            .onKeyPress(.downArrow) { move(1) }
            .onExitCommand {
                if custom { custom = false; focus = .custom }
                else { close() }
            }
        }
    }

    @ViewBuilder private func modelRows(_ harness: HarnessKind) -> some View {
        ForEach(choices(harness), id: \.id) { choice in
            row(.model(harness, choice.id), choice.label,
                selected: mode == .harness && kind == harness && choice.id == model) {
                select(harness, choice.id)
            }
        }
        if custom {
            let id = draft.trimmingCharacters(in: .whitespacesAndNewlines)
            HStack {
                TextField("Model ID", text: $draft)
                    .focused($focus, equals: .input)
                    .onSubmit { if !id.isEmpty { select(harness, id) } }
                    .onAppear { focus = .input }
                Button("Use") { select(harness, id) }.buttonStyle(.glass).disabled(id.isEmpty)
            }
            .padding(.leading, 32).frame(height: 32).id(Row.input)
        } else {
            row(.custom, "Custom model…", selected: false) {
                draft = harness == kind && !models(kind).contains(where: { $0.id == model }) ? model : ""
                custom = true
            }
        }
    }

    private func row(_ id: Row, _ title: String, subtitle: String? = nil, best: Bool = false,
                     selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                switch id {
                case .local, .bambooed: HarnessLogo(kind: nil).accessibilityHidden(true)
                case .harness(let harness): HarnessLogo(kind: harness).accessibilityHidden(true)
                default: Color.clear.frame(width: 34, height: 1)
                }
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        Text(verbatim: title).lineLimit(1).truncationMode(.middle)
                        if best { BestTag() }
                    }
                    if let subtitle {
                        Text(verbatim: subtitle).font(.system(size: 11)).foregroundStyle(palette.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 0)
                if selected {
                    Image(systemName: "checkmark").fontWeight(.semibold).foregroundStyle(palette.accent)
                        .accessibilityHidden(true)
                }
                if case .harness(let harness) = id {
                    if installed.contains(harness) {
                        Image(systemName: "chevron.right").font(.system(size: 10, weight: .bold))
                            .rotationEffect(.degrees(expanded == harness ? 90 : 0))
                            .accessibilityLabel(expanded == harness ? "Expanded" : "Collapsed")
                    } else {
                        Text("Not installed").font(.system(size: 12))
                    }
                }
            }
            .font(.system(size: 13, weight: selected ? .semibold : .medium)).foregroundStyle(palette.ink)
            .padding(.horizontal, 8).padding(.vertical, subtitle == nil ? 0 : 6)
            .frame(minHeight: 32).contentShape(Rectangle())
            .glassEffect(selected ? .regular.tint(palette.glassTint).interactive() : .identity,
                         in: .rect(cornerRadius: 8))
        }
        .buttonStyle(.plain).focusable().focused($focus, equals: id)
        .overlay {
            if focus == id {
                RoundedRectangle(cornerRadius: 8).strokeBorder(palette.accent, lineWidth: 2)
                    .allowsHitTesting(false)
            }
        }
        .focusEffectDisabled()
        .onKeyPress(.return) { action(); return .handled }
        .accessibilityAddTraits(selected ? .isSelected : []).help(subtitle ?? title).id(id)
    }
}

/// Small accent capsule marking the recommended provider.
struct BestTag: View {
    /// Swap colours when sitting on an accent-filled (selected) background.
    var inverted = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let palette = AnswerPalette(scheme: scheme)
        Text("Best").font(.system(size: 10, weight: .bold))
            .foregroundStyle(inverted ? palette.accent : palette.surface)
            .padding(.horizontal, 6).padding(.vertical, 1)
            .background(inverted ? palette.surface : palette.accent, in: Capsule())
            .fixedSize()
            .accessibilityLabel("Best, recommended")
    }
}

/// Install, progress, start and error states for the local model. Compact fits a menu row.
struct LocalModelStatus: View {
    @ObservedObject var manager: LocalModelManager
    var compact = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let palette = AnswerPalette(scheme: scheme)
        HStack(spacing: 8) {
            switch manager.state {
            case .notInstalled:
                if !compact { note("Runs privately on this Mac. One-time setup.", palette) }
                Button("Install · \(manager.downloadLabel)") { manager.install() }
                    .help("Download and set up the local model")
            case .needsTools:
                if !compact { note("Python is needed to run the local model.", palette) }
                Button(compact ? "Get Tools" : "Install Command Line Tools") {
                    LocalModelManager.installCommandLineTools()
                }.help("Runs xcode-select --install")
            case .installing(let progress, let step):
                if !compact { note(step, palette) }
                ring(progress, palette)
                    .accessibilityElement().accessibilityLabel("Installing local model")
                    .accessibilityValue("\(Int(progress * 100)) percent, \(step)")
                Button { manager.cancelInstall() } label: {
                    Image(systemName: "xmark").font(.system(size: 10, weight: .bold))
                }.accessibilityLabel("Cancel install").help("Cancel install")
            case .installed:
                if !compact { note("Installed. Starts when you use it.", palette) }
                Button("Start") { manager.start() }
            case .starting:
                if !compact { Spacer(minLength: 0) }
                ProgressView().controlSize(.mini)
                Text("Starting…").foregroundStyle(palette.secondary)
            case .ready:
                if !compact { note(manager.external ? "Using the server already running." : "Running on this Mac.", palette) }
                Label("Ready", systemImage: "checkmark.circle.fill").foregroundStyle(palette.accent)
            case .failed(let message):
                if compact {
                    Image(systemName: "exclamationmark.triangle").foregroundStyle(palette.issue).help(message)
                } else {
                    Label { Text(verbatim: message).lineLimit(3).textSelection(.enabled) } icon: {
                        Image(systemName: "exclamationmark.triangle")
                    }
                    .foregroundStyle(palette.issue).frame(maxWidth: .infinity, alignment: .leading)
                }
                Button("Retry") { manager.retry() }
            }
        }
        .font(.system(size: compact ? 12 : 13, weight: .medium))
        .buttonStyle(.glass).tint(palette.accent)
        .animation(.default, value: manager.state)
    }

    private func note(_ text: String, _ palette: AnswerPalette) -> some View {
        Text(verbatim: text).foregroundStyle(palette.secondary).lineLimit(2)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func ring(_ progress: Double, _ palette: AnswerPalette) -> some View {
        ZStack {
            Circle().stroke(palette.line, lineWidth: 2.5)
            Circle().trim(from: 0, to: max(0.02, progress))
                .stroke(palette.accent, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                .rotationEffect(.degrees(-90))
        }
        .frame(width: 16, height: 16)
    }
}
