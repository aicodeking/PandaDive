import SwiftUI

/// The 3D panda mascot. Decorative: it never takes the mouse and is hidden from accessibility.
/// It keeps the old orb's `diameter` box; the scene canvas overflows it so ears, hops and dots are not clipped.
struct DiveOrb: View {
    let diameter: CGFloat
    var mood: PandaMood = .idle
    var gaze: PandaGaze? = nil
    /// False while the presenting view is hidden: rendering stops.
    var active = true
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var still

    static let overflow: CGFloat = 1.35

    var body: some View {
        let strong = contrast == .increased
        let canvas = diameter * Self.overflow
        ZStack {
            if still {
                // Reduce Motion: one static pose per mood, crossfaded.
                Image(nsImage: Self.still(mood, contrast: strong, points: canvas))
                    .resizable()
                    .id(mood)
                    .transition(.opacity)
            } else {
                PandaAvatar(mood: mood, gaze: gaze, active: active, contrast: strong, overflow: Self.overflow)
            }
        }
        .animation(still ? .easeInOut(duration: 0.3) : nil, value: mood)
        .frame(width: canvas, height: canvas)
        .frame(width: diameter, height: diameter)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private static var stills: [String: NSImage] = [:]

    private static func still(_ mood: PandaMood, contrast: Bool, points: CGFloat) -> NSImage {
        let key = "\(mood.rawValue)-\(contrast)-\(points)"
        if let image = stills[key] { return image }
        let image = PandaRig.snapshot(mood, local: 10, time: 0.9, contrast: contrast, points: points,
                                      overflow: overflow)
        stills[key] = image
        return image
    }
}
