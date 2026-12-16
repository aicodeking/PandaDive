import AppKit
import SwiftUI

@MainActor
final class ActivityOverlay {
    private let status = FeedbackPanel()
    private let ripple = FeedbackPanel()
    private var cueID: UUID?

    var isVisible: Bool { status.isVisible || ripple.isVisible }
    var isPassThrough: Bool {
        [status, ripple].allSatisfy { !$0.canBecomeKey && !$0.canBecomeMain && $0.ignoresMouseEvents }
    }

    func update(_ activity: DiveActivity?, shortcut: String, anchor: CGPoint) {
        guard let activity else {
            cueID = nil
            ripple.clear()
            status.clear()
            return
        }

        let pill = ActivityPill(activity: activity, shortcut: shortcut)
        let host = NSHostingView(rootView: pill)
        let size = host.fittingSize
        var frame = CGRect(origin: CGPoint(x: anchor.x - ActivityPill.orbX, y: anchor.y - size.height / 2),
                           size: size)
        let screens = NSScreen.screens
        if let bounds = (screens.first { $0.frame.contains(anchor) } ?? NSScreen.main)?.visibleFrame {
            frame.origin.x = max(bounds.minX, min(frame.minX, bounds.maxX - frame.width))
            frame.origin.y = max(bounds.minY, min(frame.minY, bounds.maxY - frame.height))
        }
        status.show(host, in: frame)
    }

    func click(at point: CGPoint) {
        guard status.isVisible, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
              let primary = NSScreen.screens.first else { return }
        // Quartz points share one top-left origin, even on displays with a different scale.
        let center = Self.appKitPoint(point, primary: primary.frame)
        let id = UUID()
        cueID = id
        let cue = ClickRings { [weak self] in
            guard let self, self.cueID == id else { return }
            self.cueID = nil
            self.ripple.clear()
        }
        ripple.show(NSHostingView(rootView: cue),
                    in: CGRect(x: center.x - 32, y: center.y - 32, width: 64, height: 64))
    }

    static func appKitPoint(_ point: CGPoint, primary: CGRect) -> CGPoint {
        CGPoint(x: primary.minX + point.x, y: primary.maxY - point.y)
    }
}

private final class FeedbackPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: true)
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        hidesOnDeactivate = false
        ignoresMouseEvents = true
        isMovable = false
        setAccessibilityElement(false)
    }

    // Only the status is clamped. At a display edge, clip the rings instead of moving their center.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }

    func show(_ view: NSView, in frame: CGRect) {
        contentView = view
        setFrame(frame, display: true)
        orderFrontRegardless()
    }

    func clear() {
        orderOut(nil)
        contentView = nil
    }
}

private struct ClickRings: View {
    let finish: @MainActor () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var expanded = false

    var body: some View {
        ZStack {
            Circle().stroke(DiveColor.highlight, lineWidth: 1.6).frame(width: 48, height: 48)
            Circle().stroke(.white, lineWidth: 1.3).frame(width: 34, height: 34)
        }
        .glassEffect(.clear.tint(DiveColor.glassTint), in: Circle())
        .shadow(color: .black.opacity(0.65), radius: 2)
        .scaleEffect(expanded ? 1 : 0.32)
        .opacity(expanded || reduceMotion ? 0 : 1)
        .frame(width: 64, height: 64)
        .accessibilityHidden(true)
        .allowsHitTesting(false)
        .onAppear {
            guard !reduceMotion else { finish(); return }
            withAnimation(.easeOut(duration: 0.38)) {
                expanded = true
            } completion: {
                finish()
            }
        }
    }
}

struct ActivityPill: View {
    let activity: DiveActivity
    let shortcut: String
    /// Wide enough for "Waiting for it to load · 120s"; longer tool labels truncate in the middle.
    var maxWidth: CGFloat = 380
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var started = false

    fileprivate static let orbX: CGFloat = 12 + 6 + 13

    var body: some View {
        HStack(spacing: 6) {
            DiveOrb(diameter: 26, mood: activity.pandaMood)
            symbol.frame(width: 18).foregroundStyle(DiveColor.ink)
            Text(activity.verb).font(.system(size: 15, weight: .medium)).minimumScaleFactor(0.85).truncationMode(.middle)
            Rectangle().fill(DiveColor.ink.opacity(contrast == .increased ? 0.8 : 0.35))
                .frame(width: 1, height: 20).padding(.horizontal, 2)
            HStack(spacing: 6) {
                Text(verbatim: shortcut).tracking(0.2)
                Text("Stop").opacity(contrast == .increased ? 1 : 0.88)
            }
            .font(.system(size: 12, weight: .medium))
            .fixedSize()
        }
        .lineLimit(1)
        .foregroundStyle(DiveColor.ink)
        .padding(.leading, 6)
        .padding(.trailing, 14)
        .frame(height: 40)
        .frame(maxWidth: maxWidth)
        .fixedSize()
        .modifier(DiveGlass(shape: Capsule(), tint: DiveColor.glassTint))
        .overlay(alignment: .top) { glint }
        .padding(12)
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(activity.label) Stop with \(shortcut)")
        .onAppear { started = true }
    }

    @ViewBuilder private var glint: some View {
        if !reduceMotion && !activity.isWaiting, !activity.isRunningTool {
            GeometryReader { geo in
                Capsule().fill(LinearGradient(colors: [.clear, .white, .clear],
                                              startPoint: .leading, endPoint: .trailing))
                    .frame(width: 56, height: 2)
                    .shadow(color: DiveColor.highlight, radius: 4)
                    .offset(x: started ? geo.size.width - 74 : 18)
                    .opacity(started ? 0 : 1)
                    .animation(.easeInOut(duration: 0.52), value: started)
            }
        }
    }

    @ViewBuilder private var symbol: some View {
        let animate = started && !reduceMotion
        let icon = Image(systemName: activity.actionSymbol).font(.system(size: 15, weight: .medium))
        switch activity {
        case .thinking:
            HStack(spacing: 3) {
                ForEach(0..<3) { index in
                    Circle().frame(width: 4, height: 4)
                        .opacity(animate ? 0.42 : 1)
                        .animation(reduceMotion ? nil : .easeInOut(duration: 0.54)
                            .repeatForever().delay(Double(index) * 0.14), value: animate)
                }
            }
        case .waiting, .waitingToLoad, .resuming, .runningTool: icon
        case .rethinking: icon.symbolEffect(.rotate, value: animate)
        case .hovering: icon.symbolEffect(.pulse, value: animate)
        case .typing: icon.symbolEffect(.wiggle.forward, value: animate)
        case .pressingKey: icon.symbolEffect(.bounce.down, value: animate)
        case .scrolling: icon.symbolEffect(.bounce.up, value: animate)
        case .dragging: icon.symbolEffect(.wiggle.right, value: animate)
        case .openingApp, .openingWebsite: icon.symbolEffect(.bounce, value: animate)
        case .doubleClicking: icon.symbolEffect(.pulse, options: .repeat(2), value: animate)
        case .looking, .clicking, .rightClicking: icon.symbolEffect(.pulse, value: animate)
        }
    }
}

private extension DiveActivity {
    var isRunningTool: Bool { if case .runningTool = self { true } else { false } }
    /// The countdown re-renders every second; no glint replay on each tick.
    var isWaiting: Bool {
        switch self {
        case .waiting, .waitingToLoad, .resuming: true
        default: false
        }
    }

    var verb: String {
        switch self {
        case .looking: "Looking…"
        case .openingApp, .openingWebsite: "Opening…"
        default: label
        }
    }

    var actionSymbol: String {
        switch self {
        case .looking: "eye"
        case .thinking: "ellipsis"
        case .clicking: "cursorarrow.click"
        case .doubleClicking: "2.circle"
        case .rightClicking: "computermouse"
        case .dragging: "hand.draw"
        case .typing: "keyboard"
        case .pressingKey: "command.square"
        case .scrolling: "arrow.up.arrow.down"
        case .openingWebsite: "globe"
        case .openingApp: "macwindow"
        case .waiting, .waitingToLoad: "hourglass"
        case .resuming: "play.circle"
        case .rethinking: "arrow.triangle.2.circlepath"
        case .hovering: "cursorarrow.motionlines"
        case .runningTool: "terminal"
        }
    }
}

extension DiveActivity {
    var pandaMood: PandaMood {
        switch self {
        case .looking: .looking
        case .thinking, .rethinking: .thinking
        case .waiting, .waitingToLoad, .resuming: .idle
        default: .runningTool
        }
    }
}
