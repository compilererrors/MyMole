import MyMoleDesign
import StorageKit
import SwiftUI

/// Rings of folders around the current one: the inner ring is its contents,
/// each ring out is the next level down. Click a segment to step into it,
/// click the middle to step back out.
struct SunburstChart: View {
    @Environment(\.palette) private var palette
    @Bindable var model: StorageModel
    @State private var arcs: [Arc] = []
    @State private var drawing: SunburstChart.LayoutKey?

    private static let rings = 4

    var body: some View {
        GeometryReader { geo in
            let arcs = arcs
            let g = Geometry(size: geo.size, rings: Self.rings)
            ZStack {
                Canvas { ctx, _ in
                    var batch = ShapeBatch()
                    for arc in arcs where g.isVisible(arc) {
                        let hot = model.isHighlighted(arc.segment)
                        let color = ChartColors.color(
                            for: arc.segment, branch: arc.branch, depth: arc.depth, byKind: model.colorByKind)
                        batch.add(g.path(arc), color: hot ? color.mix(with: .white, by: 0.35) : color)
                    }
                    batch.draw(in: ctx, edge: palette.workspace.color)
                }
                .dsCrossfade(value: drawing)
                DiskChartCenter(radius: g.hole, current: model.current, total: currentSize, hovered: model.hovered)
            }
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                switch phase {
                case .active(let p):
                    let seg = g.hit(p, arcs)?.segment
                    if model.hovered != seg { model.hovered = seg }
                case .ended:
                    if model.hovered != nil { model.hovered = nil }
                }
            }
            .onTapGesture { p in
                if g.inCenter(p) {
                    model.back()
                } else if case .folder(let f) = g.hit(p, arcs)?.segment {
                    model.open(f)
                }
            }
        }
        .task(id: LayoutKey(model)) {
            let key = LayoutKey(model)
            // A map still being written is laid out afresh every time.
            let map = model.showingLive ? nil : model.root.map(ObjectIdentifier.init)
            let next: [Arc]
            if let map, let kept = ChartLayouts.sunburst.value(key, map: map) {
                next = kept
            } else {
                next = model.current.map { Sunburst.layout($0, rings: Self.rings, include: model.hiding) } ?? []
                if let map { ChartLayouts.sunburst.keep(next, for: key, map: map) }
            }
            withAnimation(drawing == nil || model.showingLive ? nil : Motion.content) {
                arcs = next
                drawing = LayoutKey(model)
            }
            ChartLayouts.didInstall()
        }
        .padding(16)
    }

    /// Size of the current folder as charted (sums streamed parts mid-scan).
    private var currentSize: Int64 { model.current.map(model.chartedSize) ?? 0 }

    struct LayoutKey: Hashable {
        let folder: ObjectIdentifier?
        let revision: Int

        @MainActor init(_ m: StorageModel) {
            folder = m.current.map { ObjectIdentifier($0) }
            revision = m.revision
        }
    }

    /// Ring geometry for a given size.
    struct Geometry {
        let center: CGPoint
        let hole: CGFloat
        let ring: CGFloat

        init(size: CGSize, rings: Int) {
            let radius = max(min(size.width, size.height) / 2, 40)
            center = CGPoint(x: size.width / 2, y: size.height / 2)
            hole = radius * 0.34
            ring = (radius - hole) / CGFloat(rings)
        }

        func inCenter(_ p: CGPoint) -> Bool { hypot(p.x - center.x, p.y - center.y) < hole }

        /// At least half a pixel along its outer edge. A thinner segment is
        /// covered by its own 1-point edge, drawn in the background color.
        func isVisible(_ arc: Arc) -> Bool {
            let outer = hole + CGFloat(arc.depth) * ring
            return CGFloat(arc.end - arc.start) * outer >= 0.5
        }

        /// Arc angles run clockwise from 12 o'clock; SwiftUI's from 3 o'clock.
        private func angle(_ a: Double) -> Angle { .radians(a - .pi / 2) }

        func path(_ arc: Arc) -> Path {
            let inner = hole + CGFloat(arc.depth - 1) * ring + 0.5
            let outer = inner + ring - 1
            var p = Path()
            p.addArc(center: center, radius: outer, startAngle: angle(arc.start), endAngle: angle(arc.end), clockwise: false)
            p.addArc(center: center, radius: inner, startAngle: angle(arc.end), endAngle: angle(arc.start), clockwise: true)
            p.closeSubpath()
            return p
        }

        func hit(_ p: CGPoint, _ arcs: [Arc]) -> Arc? {
            let dx = p.x - center.x
            let dy = p.y - center.y
            let r = hypot(dx, dy)
            guard r >= hole else { return nil }
            let ringIndex = Int((r - hole) / ring) + 1
            var a = atan2(Double(dy), Double(dx)) + .pi / 2
            if a < 0 { a += 2 * .pi }
            // A segment too thin to draw can't be pointed at either.
            return Sunburst.hit(arcs, ring: ringIndex, angle: a).flatMap { isVisible($0) ? $0 : nil }
        }
    }
}

/// Both circular maps show the share of the open folder, even when the
/// pointer is several levels deep. Keep the label inside the circle.
struct DiskChartCenter: View {
    @Environment(\.palette) private var palette
    let radius: CGFloat
    let current: Folder?
    let total: Int64
    let hovered: Segment?

    static func fraction(bytes: Int64, total: Int64) -> Double? {
        guard total > 0, bytes >= 0, bytes <= total else { return nil }
        return Double(bytes) / Double(total)
    }

    static func percentLabel(_ share: Double) -> String {
        let style = FloatingPointFormatStyle<Double>.Percent.percent.precision(.fractionLength(0...1))
        if share > 0 && share < 0.001 { return "<" + 0.001.formatted(style) }
        if share > 0.999 && share < 1 { return ">" + 0.999.formatted(style) }
        return share.formatted(style)
    }

    var body: some View {
        let size = hovered?.size ?? total
        let share = hovered.flatMap { Self.fraction(bytes: $0.size, total: total) }
        let compact = radius < 72
        ZStack {
            if let share {
                Circle().inset(by: 4).stroke(palette.accentText.color.opacity(0.1), lineWidth: 3)
                Circle().inset(by: 4).trim(from: 0, to: share)
                    .stroke(palette.accentText.color, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            }
            VStack(spacing: compact ? DS.Space.xxs : DS.Space.xs) {
                DSName(hovered?.name ?? current?.name ?? "", compact ? .metadata : .heading, lines: compact ? 1 : 2)
                Text(ByteSize.format(size))
                    .font(.system(size: min(28, max(13, radius * 0.29)), weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .minimumScaleFactor(0.65)
                    .lineLimit(1)
                if let share {
                    let percent = Self.percentLabel(share)
                    ViewThatFits(in: .horizontal) {
                        if case .folder(let folder) = hovered {
                            Text("\(percent) · \(folder.fileCount) files")
                        }
                        Text(verbatim: percent)
                    }
                    .foregroundStyle(palette.accentText.color)
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .lineLimit(1)
                } else if hovered == nil, current?.parent != nil {
                    Label("Back", systemImage: "arrow.uturn.backward")
                        .font(.caption)
                        .lineLimit(1)
                        .foregroundStyle(.secondary)
                }
            }
            .multilineTextAlignment(.center)
            .frame(width: radius * 1.42)
        }
        .frame(width: radius * 2, height: radius * 2)
        .allowsHitTesting(false)
    }
}
