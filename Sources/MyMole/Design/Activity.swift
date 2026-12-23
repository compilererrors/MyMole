import AppKit
import SwiftUI

// The one way MyMole shows that something is loading or running: a soft
// light that pulses in the colour of whatever is working. Bars, dots and
// whole cards use the same rhythm, so "busy" reads the same everywhere.
//
// The motion runs as Core Animation on plain layers: the window server plays
// it, so it costs the app nothing per frame. SwiftUI animations would
// re-run the view graph and the window layout on every frame. With Reduce
// Motion on, everything holds still.

package enum Pulse {
    /// One breath, in seconds.
    package static let period: CFTimeInterval = 1.4
}

/// A progress bar that breathes while work is going on. `value` nil means
/// "busy, amount unknown": the bar is full and a light sweeps along it.
package struct PulseBar: View {
    package var value: Double?
    /// Nil: the theme's accent.
    package var tint: Color?
    package var active = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.palette) private var palette

    package var body: some View {
        let tint = tint ?? palette.accentText.color
        GeometryReader { g in
            let fraction = min(max(value ?? 1, 0), 1)
            let filled = max(6, g.size.width * fraction)
            ZStack(alignment: .leading) {
                Capsule().fill(tint.opacity(0.15))
                Capsule()
                    .fill(tint.opacity(value == nil ? 0.35 : 0.9))
                    .frame(width: filled)
                if active {
                    LayerAnimation(kind: .sweep, tint: NSColor(tint))
                        .frame(width: filled)
                        .clipShape(Capsule())
                        .allowsHitTesting(false)
                }
            }
        }
        .frame(height: 6)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.3), value: value)
        .transaction(value: value == nil) { $0.disablesAnimations = true }
        .accessibilityElement()
        .accessibilityLabel(value.map { String(localized: "\(Int($0 * 100)) percent") } ?? String(localized: "In progress"))
    }
}

/// A small breathing dot: "this is working", for sidebars, badges, rows.
package struct PulseDot: View {
    /// Nil: the theme's accent.
    package var tint: Color?
    package var size: CGFloat = 8

    package init(tint: Color? = nil, size: CGFloat = 8) {
        self.tint = tint
        self.size = size
    }
    @Environment(\.palette) private var palette

    package var body: some View {
        LayerAnimation(kind: .dot, tint: tint.map { NSColor($0) } ?? palette.accentText.ns)
            .frame(width: size, height: size)
            .accessibilityLabel("Working")
    }
}

/// An indeterminate sweep through a disk map's rings. The surrounding
/// view supplies the label and any actual counts.
package struct PulseRings: View {
    @Environment(\.palette) private var palette

    package init() {}

    package var body: some View {
        LayerAnimation(kind: .rings, tint: palette.accentText.ns)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// The glow of `pulsing`, in the theme's accent unless told otherwise.
private struct PulseGlow: View {
    let tint: Color?
    let cornerRadius: CGFloat
    @Environment(\.palette) private var palette

    var body: some View {
        LayerAnimation(kind: .glow(cornerRadius), tint: tint.map { NSColor($0) } ?? palette.accentText.ns)
            .allowsHitTesting(false)
    }
}

extension View {
    /// A soft light breathing over the view while `active`, in the colour of
    /// what's working: for a card or row whose content is being refreshed.
    package func pulsing(_ active: Bool, tint: Color? = nil, cornerRadius: CGFloat = DS.Radius.card) -> some View {
        overlay {
            if active { PulseGlow(tint: tint, cornerRadius: cornerRadius) }
        }
    }
}

/// A whole area that's loading: the pulse with a line saying what.
package struct DSLoading: View {
    package static let delay: Duration = .milliseconds(120)
    package var text: Phrase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var visible = false

    package init(_ text: LocalizedStringResource = "Loading…") { self.text = Phrase(text) }
    @_disfavoredOverload
    package init(_ text: String) { self.text = Phrase(verbatim: text) }

    package var body: some View {
        VStack(spacing: DS.Space.md) {
            PulseBar(value: nil, active: visible && !reduceMotion)
                .frame(maxWidth: 124)
                .accessibilityHidden(true)
            DSText(phrase: text, .lead)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .opacity(visible ? 1 : 0)
        .accessibilityHidden(!visible)
        .allowsHitTesting(false)
        .task {
            // Delay only the placeholder. A warm view never mounts a sweep.
            guard !visible else { return }
            do { try await Task.sleep(for: Self.delay) } catch { return }
            guard !Task.isCancelled else { return }
            withAnimation(reduceMotion ? nil : Motion.content) { visible = true }
        }
    }
}

// MARK: - Core Animation

struct LayerAnimation: NSViewRepresentable {
    enum Kind: Equatable {
        case dot, sweep, rings
        case glow(CGFloat)
    }

    let kind: Kind
    let tint: NSColor
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeNSView(context: Context) -> PulseLayerView {
        PulseLayerView(kind: kind)
    }

    func updateNSView(_ view: PulseLayerView, context: Context) {
        view.update(tint: tint, still: reduceMotion)
    }
}

/// No animation here depends on the view's size, so a view that is resized
/// moves on from where it is. A progress bar grows many times a second: a
/// sweep started again each time would jump back and never get across.
final class PulseLayerView: NSView {
    private let kind: LayerAnimation.Kind
    private let core = CALayer()
    private let halo = CALayer()
    private let shine = CAGradientLayer()
    private var tint: NSColor?
    private var still = false
    private var laidOutSize: CGSize = .zero
    /// The sweep runs over a strip this wide, which is stretched to the bar.
    private static let strip: CGFloat = 100
    /// How many times the animation began anew, for tests.
    private(set) var restarts = 0

    init(kind: LayerAnimation.Kind) {
        self.kind = kind
        super.init(frame: .zero)
        wantsLayer = true
        switch kind {
        case .dot:
            layer?.addSublayer(halo)
            layer?.addSublayer(core)
        case .sweep:
            layer?.masksToBounds = true
            core.anchorPoint = .zero
            core.addSublayer(shine)
            layer?.addSublayer(core)
        case .rings:
            let mask = CAShapeLayer()
            mask.fillColor = nil
            mask.strokeColor = NSColor.black.cgColor
            mask.lineCap = .round
            core.mask = mask
            shine.type = .conic
            shine.startPoint = CGPoint(x: 0.5, y: 0.5)
            shine.endPoint = CGPoint(x: 0.5, y: 0)
            core.addSublayer(shine)
            layer?.addSublayer(core)
        case .glow:
            layer?.addSublayer(core)
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    func update(tint: NSColor, still: Bool) {
        guard tint != self.tint || still != self.still else { return }
        self.tint = tint
        self.still = still
        restart()
    }

    override func layout() {
        super.layout()
        guard bounds.size != laidOutSize else { return }
        laidOutSize = bounds.size
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let b = bounds
        switch kind {
        case .dot:
            core.frame = b
            core.cornerRadius = b.width / 2
            halo.frame = b
            halo.cornerRadius = b.width / 2
        case .sweep:
            let w = Self.strip * 0.3
            core.bounds = CGRect(x: 0, y: 0, width: Self.strip, height: b.height)
            core.position = .zero
            core.transform = CATransform3DMakeScale(b.width / Self.strip, 1, 1)
            shine.frame = CGRect(x: -w, y: 0, width: w, height: b.height)
        case .rings:
            // Only the light moves. Rebuild the stationary mask on resize.
            let side = min(b.width, b.height)
            core.frame = CGRect(x: b.midX - side / 2, y: b.midY - side / 2, width: side, height: side)
            shine.frame = core.bounds
            if let mask = core.mask as? CAShapeLayer {
                mask.frame = core.bounds
                mask.lineWidth = side * 0.032
                let center = CGPoint(x: side / 2, y: side / 2)
                let path = CGMutablePath()
                for ring in 0..<3 {
                    let radius = side * (0.37 + 0.055 * CGFloat(ring))
                    let step = 2 * CGFloat.pi / CGFloat(3 + ring)
                    for segment in 0..<(3 + ring) {
                        let start = CGFloat(segment) * step + CGFloat(ring) * 0.6
                        let arc = CGMutablePath()
                        arc.addArc(center: center, radius: radius, startAngle: start, endAngle: start + step - 0.14, clockwise: false)
                        path.addPath(arc)
                    }
                }
                mask.path = path
            }
        case .glow(let r):
            core.frame = b
            core.cornerRadius = r
        }
        CATransaction.commit()
    }

    /// Core Animation drops the animations of a layer that leaves the window.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { restart() }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        restart()
    }

    private func restart() {
        guard let tint else { return }
        restarts += 1
        core.removeAllAnimations()
        halo.removeAllAnimations()
        shine.removeAllAnimations()
        switch kind {
        case .dot:
            core.backgroundColor = tint.cgColor
            halo.backgroundColor = tint.withAlphaComponent(0.35).cgColor
            guard !still else { halo.opacity = 0; return }
            let scale = CABasicAnimation(keyPath: "transform.scale")
            scale.fromValue = 1
            scale.toValue = 2.2
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 1
            fade.toValue = 0
            let group = CAAnimationGroup()
            group.animations = [scale, fade]
            group.duration = Pulse.period
            group.timingFunction = CAMediaTimingFunction(name: .easeOut)
            group.repeatCount = .infinity
            halo.add(group, forKey: "pulse")
        case .sweep:
            shine.colors = [
                NSColor.white.withAlphaComponent(0).cgColor, NSColor.white.withAlphaComponent(0.5).cgColor,
                NSColor.white.withAlphaComponent(0).cgColor,
            ]
            shine.startPoint = CGPoint(x: 0, y: 0.5)
            shine.endPoint = CGPoint(x: 1, y: 0.5)
            guard !still else { return }
            let move = CABasicAnimation(keyPath: "position.x")
            move.fromValue = -Self.strip * 0.15
            move.toValue = Self.strip * 1.15
            move.duration = Pulse.period * 1.4
            move.repeatCount = .infinity
            shine.add(move, forKey: "sweep")
        case .rings:
            shine.colors = [0.12, 0.12, 0.35, 0.9, 0.12].map { tint.withAlphaComponent($0).cgColor }
            shine.locations = [0, 0.56, 0.83, 0.97, 1]
            guard !still else { return }
            let sweep = CABasicAnimation(keyPath: "transform.rotation.z")
            sweep.fromValue = 0
            sweep.toValue = 2 * Double.pi
            sweep.duration = Pulse.period * 1.6
            sweep.repeatCount = .infinity
            sweep.timingFunction = CAMediaTimingFunction(name: .linear)
            shine.add(sweep, forKey: "sweep")
        case .glow:
            core.backgroundColor = tint.withAlphaComponent(0.12).cgColor
            guard !still else { core.opacity = 0.5; return }
            let breathe = CABasicAnimation(keyPath: "opacity")
            breathe.fromValue = 0.15
            breathe.toValue = 1
            breathe.duration = Pulse.period / 2
            breathe.autoreverses = true
            breathe.repeatCount = .infinity
            breathe.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            core.add(breathe, forKey: "glow")
        }
    }
}
