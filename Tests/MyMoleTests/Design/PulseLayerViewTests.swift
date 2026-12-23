import AppKit
import Testing

@testable import MyMoleDesign

/// The light in a progress bar moves on while the bar grows.
@MainActor @Suite
struct PulseLayerViewTests {
    private func sweeps(in layer: CALayer?) -> [CALayer] {
        guard let layer else { return [] }
        return (layer.animation(forKey: "sweep") == nil ? [] : [layer]) + (layer.sublayers ?? []).flatMap(sweeps)
    }

    @Test func aGrowingBarNeverStartsItsLightAgain() throws {
        let view = PulseLayerView(kind: .sweep)
        view.update(tint: .systemBlue, still: false)
        let started = view.restarts
        for width in stride(from: 6.0, through: 400, by: 7) {
            view.frame = NSRect(x: 0, y: 0, width: width, height: 6)
            view.layoutSubtreeIfNeeded()
        }
        view.update(tint: .systemBlue, still: false)
        #expect(view.restarts == started)
        let light = try #require(sweeps(in: view.layer).first)
        // It crosses the whole bar, from outside one end to outside the other.
        let move = try #require(light.animation(forKey: "sweep") as? CABasicAnimation)
        let strip = try #require(light.superlayer)
        let from = try #require(move.fromValue as? CGFloat), to = try #require(move.toValue as? CGFloat)
        let half = light.bounds.width / 2
        #expect(strip.convert(CGPoint(x: from + half, y: 0), to: view.layer).x <= 0.01)
        #expect(strip.convert(CGPoint(x: to - half, y: 0), to: view.layer).x >= view.bounds.width - 0.01)
    }

    @Test func aViewPutBackInAWindowMovesAgain() {
        let view = PulseLayerView(kind: .sweep)
        view.update(tint: .systemBlue, still: false)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 40), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        view.frame = NSRect(x: 0, y: 0, width: 200, height: 6)
        window.contentView?.addSubview(view)
        view.removeFromSuperview()
        view.layer?.sublayers?.forEach { $0.sublayers?.forEach { $0.removeAllAnimations() } }
        #expect(sweeps(in: view.layer).isEmpty)
        window.contentView?.addSubview(view)
        #expect(sweeps(in: view.layer).count == 1)
    }

    @Test func reduceMotionHoldsStill() {
        let view = PulseLayerView(kind: .sweep)
        view.update(tint: .systemBlue, still: true)
        view.frame = NSRect(x: 0, y: 0, width: 200, height: 6)
        view.layoutSubtreeIfNeeded()
        #expect(sweeps(in: view.layer).isEmpty)
    }
}
