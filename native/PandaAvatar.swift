import AppKit
import SceneKit
import SwiftUI
import os

enum PandaMood: String, CaseIterable, Sendable {
    case idle, hover, looking, thinking, runningTool, listening, done, error
}

/// Pointer offset from the panda's centre in points (SwiftUI axes); nil when away.
/// Written on the main thread, read on SceneKit's render thread.
final class PandaGaze: Sendable {
    private let state = OSAllocatedUnfairLock<CGPoint?>(initialState: nil)
    var point: CGPoint? {
        get { state.withLock { $0 } }
        set { state.withLock { $0 = newValue } }
    }
}

/// One frame of the panda's body language. Moods blend as weighted sums of poses.
struct PandaPose {
    var lift: Float = 0
    var breathe: Float = 0
    var head = SIMD3<Float>.zero      // pitch (down +), yaw, roll
    var earDroop: Float = 0
    var earsUp: Float = 0
    var eyeOpen: Float = 1
    var squint: Float = 0
    var look = SIMD2<Float>.zero
    var raise = SIMD2<Float>.zero     // left, right arm lifted sideways
    var reach = SIMD2<Float>.zero     // left, right arm swung forward
    var mouth: Float = 0
    var blush: Float = 0.7
    var dots: Float = 0

    static func + (a: Self, b: Self) -> Self {
        Self(lift: a.lift + b.lift, breathe: a.breathe + b.breathe, head: a.head + b.head,
             earDroop: a.earDroop + b.earDroop, earsUp: a.earsUp + b.earsUp, eyeOpen: a.eyeOpen + b.eyeOpen,
             squint: a.squint + b.squint, look: a.look + b.look, raise: a.raise + b.raise, reach: a.reach + b.reach,
             mouth: a.mouth + b.mouth, blush: a.blush + b.blush, dots: a.dots + b.dots)
    }

    static func * (a: Self, w: Float) -> Self {
        Self(lift: a.lift * w, breathe: a.breathe * w, head: a.head * w, earDroop: a.earDroop * w,
             earsUp: a.earsUp * w, eyeOpen: a.eyeOpen * w, squint: a.squint * w, look: a.look * w,
             raise: a.raise * w, reach: a.reach * w, mouth: a.mouth * w, blush: a.blush * w, dots: a.dots * w)
    }

    static let zero = PandaPose(eyeOpen: 0, blush: 0)

    /// Deterministic pose: `t` is the clock, `local` the seconds since the mood began, `gaze` in -1...1.
    static func of(_ mood: PandaMood, t: Float, local: Float, gaze: SIMD2<Float>?) -> PandaPose {
        var p = PandaPose()
        p.breathe = 0.022 * sin(t * 2.1)
        p.head.z = 0.05 * sin(t * 0.45)
        p.eyeOpen = blink(t)
        p.earDroop = 0.22 * pulse(t, every: 6.3, length: 0.28)
        p.look = gaze ?? SIMD2(0.25 * sin(t * 0.37), 0.12 * sin(t * 0.53))
        switch mood {
        case .idle: break
        case .hover:
            let wave = max(0, 1 - local / 1.6)
            p.lift = 0.05 + 0.1 * abs(sin(local * 6)) * max(0, 1 - local / 0.55)
            p.earsUp = 0.35
            p.head += SIMD3(-p.look.y * 0.22, p.look.x * 0.38, -p.look.x * 0.08)
            p.raise.y = smooth(min(local / 0.25, 1)) * (2.1 + 0.4 * sin(local * 13)) * wave
            p.mouth = 0.6
            p.blush = 1
        case .looking:
            let scan = sin(t * 1.4)
            p.look = SIMD2(scan * 0.95, 0.15)
            p.head += SIMD3(-0.05, scan * 0.5, scan * 0.05)
            p.earsUp = 0.15
        case .thinking:
            p.lift = 0.05 * sin(t * 3.6)
            p.look = SIMD2(0.55, 0.7)
            p.head += SIMD3(-0.12, 0.18, 0.16 + 0.04 * sin(t * 1.8))
            p.reach.x = 1.25
            p.raise.x = 0.5
            p.dots = 1
        case .runningTool:
            p.lift = 0.012 * sin(t * 15)
            p.look = SIMD2(0, -0.6)
            p.head += SIMD3(0.2, 0, 0)
            p.reach = SIMD2(0.95 + 0.3 * sin(t * 15), 0.95 + 0.3 * sin(t * 15 + .pi))
        case .listening:
            p.earsUp = 0.5 + 0.18 * sin(t * 5)
            p.lift = 0.02 * sin(t * 5)
            p.head += SIMD3(-0.06, 0, 0.16)
            p.look = gaze ?? .zero
            p.mouth = 0.25
        case .done:
            let hop = abs(sin(local * .pi / 0.42)) * max(0, 1 - local / 0.84)
            p.lift = 0.32 * hop
            p.raise = SIMD2(repeating: 1.5 * hop)
            p.head.z += 0.06 * sin(t * 2)
            p.squint = 1
            p.mouth = 1
            p.blush = 1.15
        case .error:
            p.lift = -0.06
            p.head += SIMD3(0.3, -0.08, -0.14)
            p.earDroop = 0.75
            p.eyeOpen *= 0.55
            p.look = SIMD2(-0.2, -0.6)
            p.blush = 0.15
        }
        return p
    }

    private static func blink(_ t: Float) -> Float {
        let close = max(pulse(t, every: 3.9, length: 0.16), pulse(t + 0.3, every: 11.7, length: 0.16))
        return 1 - close
    }

    /// 0...1...0 bump of `length` seconds once per `every` seconds.
    private static func pulse(_ t: Float, every: Float, length: Float) -> Float {
        let phase = t.truncatingRemainder(dividingBy: every)
        guard phase < length else { return 0 }
        return sin(phase / length * .pi)
    }

    private static func smooth(_ x: Float) -> Float { x * x * (3 - 2 * x) }
}

/// A procedurally modelled panda. All scene mutation happens through `update(at:)`
/// (SceneKit's render thread while playing, the main thread for stills).
final class PandaRig: NSObject, SCNSceneRendererDelegate, @unchecked Sendable {
    let scene = SCNScene()
    let camera = SCNNode()
    let parts: PandaParts
    private let gaze: PandaGaze?
    private let input = OSAllocatedUnfairLock<(mood: PandaMood, contrast: Bool)>(initialState: (.idle, false))
    // Render-thread state.
    private var weights: [Float] = PandaMood.allCases.map { $0 == .idle ? 1 : 0 }
    private var applied: PandaPose?
    private var shown: PandaMood = .idle
    private var since: TimeInterval = 0
    private var last: TimeInterval?
    private var look = SIMD2<Float>.zero
    private var outlined: Bool?
    /// Called on the render thread when the shown mood (hover included) changes.
    var onShown: (@Sendable (PandaMood) -> Void)?

    private static let moods = PandaMood.allCases
    static let span: Float = 2.85  // world height of the panda's 1-box (feet to ear tips)
    static let centre: Float = -0.36

    init(gaze: PandaGaze? = nil, overflow: CGFloat = 1) {
        self.gaze = gaze
        parts = PandaParts.build(in: scene.rootNode)
        super.init()
        scene.background.contents = NSColor.clear
        let lens = SCNCamera()
        lens.usesOrthographicProjection = true
        lens.orthographicScale = Double(Self.span) * overflow / 2
        lens.zNear = 1
        lens.zFar = 30
        camera.camera = lens
        camera.position = SCNVector3(0, CGFloat(Self.centre), 12)
        scene.rootNode.addChildNode(camera)
        PandaParts.light(scene.rootNode)
        update(at: 0)
    }

    var mood: PandaMood {
        get { input.withLock { $0.mood } }
        set { input.withLock { $0.mood = newValue } }
    }

    var contrast: Bool {
        get { input.withLock { $0.contrast } }
        set { input.withLock { $0.contrast = newValue } }
    }

    nonisolated func renderer(_ renderer: any SCNSceneRenderer, updateAtTime time: TimeInterval) {
        update(at: time)
    }

    /// Jump straight to `mood`, `local` seconds after it began (snapshots and tests).
    func settle(_ mood: PandaMood, local: TimeInterval, at time: TimeInterval) {
        self.mood = mood
        let effective = effectiveMood(mood)
        weights = PandaMood.allCases.map { $0 == effective ? 1 : 0 }
        applied = nil
        shown = effective
        since = time - local
        last = time
        look = target()
        update(at: time)
    }

    func update(at time: TimeInterval) {
        let (requested, strong) = input.withLock { ($0.mood, $0.contrast) }
        let dt = Float(min(max(time - (last ?? time), 0), 0.1))
        last = time
        let effective = effectiveMood(requested)
        if effective != shown {
            shown = effective
            since = time
            onShown?(effective)
        }
        let ease = 1 - exp(-dt * 7)
        let watched = gaze?.point != nil
        look += (target() - look) * (1 - exp(-dt * 10))
        var pose = PandaPose.zero
        var total: Float = 0
        for (index, mood) in Self.moods.enumerated() {
            let goal: Float = mood == effective ? 1 : 0
            let w = weights[index] + (goal - weights[index]) * ease
            weights[index] = w < 0.002 ? 0 : w
            guard weights[index] > 0 else { continue }
            let local = Float(mood == shown ? time - since : 10)
            pose = pose + PandaPose.of(mood, t: Float(time), local: local, gaze: watched ? look : nil) * w
            total += w
        }
        pose = pose * (1 / max(total, 0.001))
        parts.apply(pose, after: applied, spin: Float(time) * 4.2)
        applied = pose
        if outlined != strong { outlined = strong; parts.outline(strong: strong) }
    }

    private func effectiveMood(_ mood: PandaMood) -> PandaMood {
        mood == .idle && gaze?.point != nil ? .hover : mood
    }

    private func target() -> SIMD2<Float> {
        guard let point = gaze?.point else { return .zero }
        return SIMD2(Float(max(-1, min(1, point.x / 140))), Float(max(-1, min(1, -point.y / 50))))
    }

    /// A deterministic posed frame, rendered offscreen with a transparent background.
    @MainActor static func snapshot(_ mood: PandaMood, local: TimeInterval = 0.3, time: TimeInterval = 1.3,
                                    gaze point: CGPoint? = nil, contrast: Bool = false,
                                    points: CGFloat, scale: CGFloat = 2, overflow: CGFloat = 1) -> NSImage {
        let gaze = PandaGaze()
        gaze.point = point
        let rig = PandaRig(gaze: gaze, overflow: overflow)
        rig.contrast = contrast
        rig.settle(mood, local: local, at: time)
        let renderer = SCNRenderer(device: MTLCreateSystemDefaultDevice(), options: nil)
        renderer.scene = rig.scene
        renderer.pointOfView = rig.camera
        let pixels = (points * scale).rounded()
        let image = renderer.snapshot(atTime: time, with: CGSize(width: pixels, height: pixels),
                                      antialiasingMode: .multisampling4X)
        image.size = CGSize(width: points, height: points)
        return image
    }
}

/// Hosts the rig; never takes the mouse and renders only while active and on screen.
final class PandaSceneView: SCNView {
    let rig: PandaRig
    var active = false { didSet { if active != oldValue { syncPlaying() } } }

    init(rig: PandaRig) {
        self.rig = rig
        super.init(frame: .zero, options: nil)
        scene = rig.scene
        pointOfView = rig.camera
        delegate = rig
        backgroundColor = .clear
        antialiasingMode = .multisampling4X
        preferredFramesPerSecond = Self.idleRate
        rig.onShown = { [weak self] mood in
            DispatchQueue.main.async { self?.preferredFramesPerSecond = mood == .idle ? Self.idleRate : 30 }
        }
        loops = true
        isPlaying = false
    }

    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    /// Idle breathing and blinking read fine at 15 fps and keep the launcher under ~3% CPU;
    /// hover and every busy mood run at 30.
    static let idleRate = 15

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override var mouseDownCanMoveWindow: Bool { true }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        NotificationCenter.default.removeObserver(self, name: NSWindow.didChangeOcclusionStateNotification, object: nil)
        if let newWindow {
            NotificationCenter.default.addObserver(self, selector: #selector(occlusionChanged),
                                                   name: NSWindow.didChangeOcclusionStateNotification, object: newWindow)
        }
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        syncPlaying()
    }

    override func viewDidHide() { super.viewDidHide(); syncPlaying() }
    override func viewDidUnhide() { super.viewDidUnhide(); syncPlaying() }

    @objc private func occlusionChanged() { syncPlaying() }

    private func syncPlaying() {
        let visible = window?.occlusionState.contains(.visible) == true && !isHiddenOrHasHiddenAncestor
        if isPlaying != (active && visible) { isPlaying = active && visible }
    }
}

struct PandaAvatar: NSViewRepresentable {
    let mood: PandaMood
    let gaze: PandaGaze?
    let active: Bool
    let contrast: Bool
    let overflow: CGFloat

    func makeNSView(context: Context) -> PandaSceneView {
        PandaSceneView(rig: PandaRig(gaze: gaze, overflow: overflow))
    }

    func updateNSView(_ view: PandaSceneView, context: Context) {
        view.rig.mood = mood
        view.rig.contrast = contrast
        view.active = active
    }

    static func dismantleNSView(_ view: PandaSceneView, coordinator: ()) { view.active = false }
}

/// The panda's nodes, built from primitives. Units: head radius 1, +y up, +z toward the viewer.
struct PandaParts {
    let root = SCNNode()
    let body: SCNNode
    let neck = SCNNode()
    let head = SCNNode()
    let ears: [SCNNode]
    let eyes: [SCNNode]
    let gleams: [SCNNode]
    let smiles: [SCNNode]
    let arms: [SCNNode]
    let mouth: SCNNode
    let blush: [SCNNode]
    let dots = SCNNode()
    let shadow: SCNNode
    private let bold: [SCNNode]
    private let thin: [SCNNode]

    static let fur = NSColor(white: 0.97, alpha: 1)
    static let ink = NSColor(white: 0.09, alpha: 1)
    static let bamboo = NSColor(red: 0.42, green: 0.78, blue: 0.36, alpha: 1)
    private static let eyePositions: [SCNVector3] = [SCNVector3(-0.34, 0, 0.97), SCNVector3(0.34, 0, 0.97)]

    static func build(in parent: SCNNode) -> PandaParts { PandaParts(parent: parent) }

    private init(parent: SCNNode) {
        parent.addChildNode(root)
        var hulls = [SCNNode]()
        func shell(_ node: SCNNode) -> SCNNode { hulls.append(node); return node }
        shadow = Self.contactShadow()
        root.addChildNode(shadow)
        body = shell(Self.ball(0.74, Self.fur, at: (0, -1.22, 0), scale: (1, 0.92, 0.86)))
        root.addChildNode(body)
        for side: CGFloat in [-1, 1] {
            root.addChildNode(shell(Self.ball(0.27, Self.ink, at: (side * 0.42, -1.76, 0.28), scale: (1.05, 0.85, 1))))
        }
        arms = [-1, 1].map { (side: CGFloat) in
            let pivot = SCNNode()
            pivot.position = SCNVector3(side * 0.52, -0.88, 0.3)
            let paw = SCNNode(geometry: SCNCapsule(capRadius: 0.19, height: 0.64))
            paw.geometry?.firstMaterial = Self.material(Self.ink)
            paw.position = SCNVector3(0, -0.24, 0)
            pivot.addChildNode(shell(paw))
            return pivot
        }
        arms.forEach(root.addChildNode)
        neck.position = SCNVector3(0, -0.6, 0)
        root.addChildNode(neck)
        head.position = SCNVector3(0, 0.6, 0)
        neck.addChildNode(head)
        head.addChildNode(shell(Self.ball(1, Self.fur, at: (0, 0, 0), scale: (1.08, 0.96, 0.98))))
        ears = [-1, 1].map { (side: CGFloat) in
            let pivot = SCNNode()
            pivot.position = SCNVector3(side * 0.6, 0.62, -0.12)
            pivot.addChildNode(shell(Self.ball(0.34, Self.ink, at: (side * 0.14, 0.17, 0), scale: (1, 1, 0.6))))
            return pivot
        }
        ears.forEach(head.addChildNode)
        for side: CGFloat in [-1, 1] {
            let patch = Self.ball(0.27, Self.ink, at: (side * 0.36, -0.03, 0.84), scale: (0.82, 1.15, 0.45))
            patch.eulerAngles.z = side * 0.45
            head.addChildNode(patch)
        }
        (eyes, gleams, smiles) = Self.eyes(in: head)
        head.addChildNode(Self.ball(0.34, Self.fur, at: (0, -0.36, 0.76), scale: (1.25, 0.85, 0.75)))
        head.addChildNode(Self.ball(0.085, Self.ink, at: (0, -0.25, 1.02), scale: (1.5, 1, 0.8), shine: 0.7))
        mouth = Self.ball(0.07, NSColor(red: 0.62, green: 0.2, blue: 0.27, alpha: 1), at: (0, -0.46, 0.985),
                          scale: (1.2, 1, 0.5))
        head.addChildNode(mouth)
        blush = [-1, 1].map { (side: CGFloat) in
            let cheek = Self.ball(0.14, NSColor(red: 1, green: 0.56, blue: 0.62, alpha: 1),
                                  at: (side * 0.62, -0.3, 0.72), scale: (1.3, 0.7, 0.35))
            cheek.geometry?.firstMaterial?.lightingModel = .constant
            cheek.geometry?.firstMaterial?.writesToDepthBuffer = false
            return cheek
        }
        blush.forEach(head.addChildNode)
        dots.position = SCNVector3(1.18, 0.55, 0.6)
        for (index, size) in [1.0, 0.75, 0.5].enumerated() {
            let angle = CGFloat(index) * 2 * .pi / 3
            dots.addChildNode(shell(Self.ball(0.12 * size, Self.bamboo, at: (0.26 * cos(angle), 0.26 * sin(angle), 0))))
        }
        root.addChildNode(dots)
        thin = hulls.map { Self.hull($0, scale: 1.06, color: NSColor(white: 0.16, alpha: 1)) }
        bold = hulls.map { Self.hull($0, scale: 1.16, color: .white) }
    }

    /// Sets only the node groups whose inputs changed since `old`: idle frames touch a handful of nodes.
    func apply(_ pose: PandaPose, after old: PandaPose?, spin: Float) {
        func changed(_ value: (PandaPose) -> SIMD4<Float>) -> Bool { old.map { value($0) != value(pose) } ?? true }
        root.position.y = CGFloat(pose.lift)
        body.scale = SCNVector3(1, 0.92 * (1 + pose.breathe), 0.86)
        neck.position = SCNVector3(0, -0.6 + pose.breathe * 0.5, 0)
        neck.eulerAngles = SCNVector3(pose.head.x, pose.head.y, pose.head.z)
        if changed({ SIMD4($0.earDroop, $0.earsUp, 0, 0) }) { ears(pose) }
        if changed({ SIMD4($0.look.x, $0.look.y, $0.eyeOpen, $0.squint) }) { eyes(pose) }
        if changed({ SIMD4($0.reach.x, $0.reach.y, $0.raise.x, $0.raise.y) }) {
            arms[0].eulerAngles = SCNVector3(-pose.reach.x, 0, -(0.35 + pose.raise.x))
            arms[1].eulerAngles = SCNVector3(-pose.reach.y, 0, 0.35 + pose.raise.y)
        }
        if changed({ SIMD4($0.mouth, $0.blush, 0, 0) }) {
            mouth.scale = SCNVector3(1.2, max(0.001, pose.mouth), 0.5)
            mouth.isHidden = pose.mouth < 0.02
            blush.forEach { $0.opacity = CGFloat(min(1, pose.blush) * 0.55) }
        }
        if pose.dots > 0.01 || changed({ SIMD4($0.dots, 0, 0, 0) }) {
            dots.opacity = CGFloat(pose.dots)
            dots.isHidden = pose.dots < 0.01
            dots.eulerAngles = SCNVector3(0, 0, -spin)
        }
        if changed({ SIMD4(max(0, $0.lift), 0, 0, 0) }) {
            let hop = max(0, pose.lift)
            shadow.scale = SCNVector3(1 - hop * 1.2, 1 - hop * 1.2, 1)
            shadow.opacity = CGFloat(1 - hop * 1.5)
        }
    }

    private func ears(_ pose: PandaPose) {
        for (index, ear) in ears.enumerated() {
            let side: Float = index == 0 ? 1 : -1
            ear.eulerAngles.z = CGFloat(side * (pose.earDroop * 0.9 - pose.earsUp * 0.25))
            ear.scale = SCNVector3(1, 1 + pose.earsUp * 0.18, 1)
        }
    }

    private func eyes(_ pose: PandaPose) {
        let open = max(0.08, pose.eyeOpen + (0.2 - pose.eyeOpen) * pose.squint)
        for (index, eye) in eyes.enumerated() {
            let base = Self.eyePositions[index]
            eye.position = SCNVector3(base.x + CGFloat(pose.look.x * 0.06), base.y + CGFloat(pose.look.y * 0.05), base.z)
            eye.scale = SCNVector3(1, CGFloat(open), 1)
            eye.opacity = CGFloat(1 - pose.squint)
            smiles[index].opacity = CGFloat(pose.squint)
        }
        gleams.forEach { $0.opacity = CGFloat(min(1, max(0, pose.eyeOpen * 2 - 0.6))) }
    }

    /// Increase Contrast: a white halo keeps the silhouette legible on any backdrop.
    func outline(strong: Bool) {
        bold.forEach { $0.isHidden = !strong }
        thin.forEach { $0.scale = strong ? SCNVector3(1.08, 1.08, 1.08) : SCNVector3(1.06, 1.06, 1.06) }
    }

    static func light(_ parent: SCNNode) {
        let ambient = SCNNode()
        ambient.light = SCNLight()
        ambient.light?.type = .ambient
        ambient.light?.color = NSColor(white: 0.74, alpha: 1)
        parent.addChildNode(ambient)
        for (color, angles) in [(0.8, SCNVector3(-0.55, -0.5, 0)), (0.4, SCNVector3(-0.2, 0.9, 0))] {
            let lamp = SCNNode()
            lamp.light = SCNLight()
            lamp.light?.type = .directional
            lamp.light?.color = NSColor(white: color, alpha: 1)
            lamp.eulerAngles = angles
            parent.addChildNode(lamp)
        }
    }

    private static func eyes(in head: SCNNode) -> ([SCNNode], [SCNNode], [SCNNode]) {
        var eyes = [SCNNode](), gleams = [SCNNode](), smiles = [SCNNode]()
        let iris = NSColor(red: 0.07, green: 0.05, blue: 0.08, alpha: 1)
        for position in eyePositions {
            let eye = SCNNode()
            eye.position = position
            eye.addChildNode(ball(0.125, iris, at: (0, 0, 0), scale: (1, 1.1, 0.55), shine: 0.9))
            for (radius, x, y) in [(0.045, -0.035, 0.05), (0.02, 0.042, -0.038)] {
                let gleam = ball(radius, .white, at: (x, y, 0.068))
                gleam.geometry?.firstMaterial?.lightingModel = .constant
                eye.addChildNode(gleam)
                gleams.append(gleam)
            }
            head.addChildNode(eye)
            eyes.append(eye)
            let smile = SCNNode(geometry: happyArc())
            smile.position = SCNVector3(position.x, position.y - 0.03, position.z)
            smile.scale = SCNVector3(0.11, 0.11, 0.11)
            smile.opacity = 0
            head.addChildNode(smile)
            smiles.append(smile)
        }
        return (eyes, gleams, smiles)
    }

    /// A closed, happy "∩" eye.
    private static func happyArc() -> SCNGeometry {
        let arc = CGMutablePath()
        arc.addArc(center: .zero, radius: 1, startAngle: .pi * 0.14, endAngle: .pi * 0.86, clockwise: false)
        let outline = NSBezierPath(cgPath: arc.copy(strokingWithWidth: 0.42, lineCap: .round,
                                                    lineJoin: .round, miterLimit: 1))
        outline.flatness = 0.02
        let shape = SCNShape(path: outline, extrusionDepth: 0.3)
        shape.firstMaterial = material(fur)
        return shape
    }

    private static func contactShadow() -> SCNNode {
        let image = NSImage(size: CGSize(width: 128, height: 32), flipped: false) { rect in
            NSGradient(colors: [NSColor(white: 0, alpha: 0.42), NSColor(white: 0, alpha: 0)])?
                .draw(in: NSBezierPath(ovalIn: rect), relativeCenterPosition: .zero)
            return true
        }
        let plane = SCNPlane(width: 1.7, height: 0.4)
        let material = SCNMaterial()
        material.lightingModel = .constant
        material.diffuse.contents = image
        material.writesToDepthBuffer = false
        plane.firstMaterial = material
        let node = SCNNode(geometry: plane)
        node.position = SCNVector3(0, -1.98, -0.6)
        return node
    }

    private static func ball(_ radius: CGFloat, _ color: NSColor, at p: (CGFloat, CGFloat, CGFloat),
                             scale s: (CGFloat, CGFloat, CGFloat) = (1, 1, 1), shine: CGFloat = 0.12) -> SCNNode {
        let sphere = SCNSphere(radius: radius)
        sphere.segmentCount = 36
        sphere.firstMaterial = material(color, shine: shine)
        let node = SCNNode(geometry: sphere)
        node.position = SCNVector3(p.0, p.1, p.2)
        node.scale = SCNVector3(s.0, s.1, s.2)
        return node
    }

    private static func material(_ color: NSColor, shine: CGFloat = 0.12) -> SCNMaterial {
        let material = SCNMaterial()
        material.lightingModel = .blinn
        material.diffuse.contents = color
        material.specular.contents = NSColor(white: shine, alpha: 1)
        material.shininess = shine > 0.5 ? 0.9 : 0.12
        return material
    }

    /// Inverted hull: back faces of a slightly larger copy draw the outline.
    private static func hull(_ node: SCNNode, scale: CGFloat, color: NSColor) -> SCNNode {
        guard let geometry = node.geometry?.copy() as? SCNGeometry else { return SCNNode() }
        let material = SCNMaterial()
        material.lightingModel = .constant
        material.diffuse.contents = color
        material.cullMode = .front
        geometry.firstMaterial = material
        let outline = SCNNode(geometry: geometry)
        outline.scale = SCNVector3(scale, scale, scale)
        outline.renderingOrder = -1
        node.addChildNode(outline)
        return outline
    }
}
