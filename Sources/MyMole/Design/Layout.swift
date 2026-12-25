import SwiftUI

// Every pane has the same skeleton:
//
//   toolbar           pane title + one-line scope; global actions only
//   DSPaneHeader      summary (big number + caption) and pane actions,
//                     then a fixed-height status strip of DSCapsules
//   content           DSPage of DSSections, or a list/table edge to edge
//   DSActionBar       what's selected, and the pane's one primary action
//
// DSNotice is for things that need attention (errors, a tip with an
// action); progress and freshness live in the status strip instead.

/// Keep related controls and content on the same axis. A native table or
/// a split workspace can use all the space offered by its window.
package enum DSPageWidth: Sendable {
    case full, readable, form

    @MainActor var limit: CGFloat {
        switch self {
        case .full: .infinity
        case .readable: DS.Size.pageMaxWidth
        case .form: DS.Size.formMaxWidth
        }
    }

    /// Keep the three-column status breakpoint clear. Settings has a
    /// narrower column and can start adding space at the minimum pane size.
    private var growthStart: CGFloat {
        switch self {
        case .full: .infinity
        case .readable: 960
        case .form: 760
        }
    }

    @MainActor package var metrics: Metrics {
        Metrics(limit: limit, inset: DS.Space.page, growthStart: growthStart, growth: DS.Space.pageMarginGrowth)
    }

    package struct Metrics {
        let limit: CGFloat
        let inset: CGFloat
        let growthStart: CGFloat
        let growth: CGFloat

        package func contentWidth(in width: CGFloat) -> CGFloat {
            guard width.isFinite else { return limit }
            let margin = inset + max(0, width - growthStart) * growth
            return min(limit, max(0, width - 2 * margin))
        }
    }
}

extension EnvironmentValues {
    @Entry package var dsPageWidth: DSPageWidth = .full
}

private struct PageColumn: ViewModifier {
    @Environment(\.dsPageWidth) private var inherited
    let width: DSPageWidth?

    func body(content: Content) -> some View {
        let style = width ?? inherited
        PageColumnLayout(metrics: style.metrics) {
            content.frame(maxWidth: style.limit, alignment: .leading)
        }
    }
}

/// Derive both measurement and placement from the proposed pane width.
/// A resize never writes geometry into state or replaces the content.
private struct PageColumnLayout: Layout {
    let metrics: DSPageWidth.Metrics

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let child = subviews.first else { return .zero }
        let width = proposal.width.map { metrics.contentWidth(in: $0) }
        let size = child.sizeThatFits(.init(width: width, height: proposal.height))
        let offered = proposal.width.flatMap { $0.isFinite ? $0 : nil }
        return CGSize(width: offered ?? (size.width + 2 * metrics.inset), height: size.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: CGPoint(x: bounds.midX, y: bounds.minY), anchor: .top,
                              proposal: .init(width: metrics.contentWidth(in: bounds.width), height: proposal.height))
    }

    func explicitAlignment(of guide: HorizontalAlignment, in bounds: CGRect, proposal: ProposedViewSize,
                           subviews: Subviews, cache: inout ()) -> CGFloat? { nil }
    func explicitAlignment(of guide: VerticalAlignment, in bounds: CGRect, proposal: ProposedViewSize,
                           subviews: Subviews, cache: inout ()) -> CGFloat? { nil }
}

extension View {
    /// Apply inside the scroll view so scroll bars, dividers and bar
    /// backgrounds stay at the window edges.
    package func dsPageColumn(_ width: DSPageWidth? = nil) -> some View {
        modifier(PageColumn(width: width))
    }
}

package struct DSPage<Content: View>: View {
    package var width: DSPageWidth?
    @ViewBuilder package var content: Content

    package init(width: DSPageWidth? = nil, @ViewBuilder content: () -> Content) {
        self.width = width
        self.content = content()
    }

    package var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: DS.Space.section) {
                content
            }
            .dsPageColumn(width)
            .padding(.vertical, DS.Space.lg)
        }
    }
}

/// A titled group on a card. Its direct children become rows separated by
/// inset hairlines, like a grouped list in System Settings.
package struct DSSection<Content: View, Accessory: View>: View {
    package var title: Phrase?
    package var footer: Phrase?
    /// Rows get the standard padding and dividers; off for free-form content.
    package var rows = true
    @ViewBuilder package var content: Content
    @ViewBuilder package var accessory: Accessory
    package var fills = false
    private(set) package var lazyRows = false

    /// The card takes the height it's given, so sections side by side end level.
    package func filling() -> DSSection {
        var section = self
        section.fills = true
        return section
    }

    package var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.sm) {
            if title != nil || !(Accessory.self == EmptyView.self) {
                HStack(alignment: .firstTextBaseline) {
                    if let title { DSText(phrase: title, .heading) }
                    Spacer(minLength: DS.Space.sm)
                    accessory
                }
                .padding(.horizontal, DS.Space.xs)
            }
            Group {
                if rows {
                    Group(subviews: content) { subviews in
                        let last = subviews.last?.id
                        let entries = ForEach(subviews) { row in
                            VStack(alignment: .leading, spacing: 0) {
                                row
                                    .padding(.horizontal, DS.Space.lg)
                                    .padding(.vertical, DS.Space.md)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                if row.id != last {
                                    Divider().padding(.leading, DS.Space.lg)
                                }
                            }
                        }
                        if lazyRows {
                            LazyVStack(alignment: .leading, spacing: 0) { entries }
                        } else {
                            VStack(alignment: .leading, spacing: 0) { entries }
                        }
                    }
                } else {
                    content
                        .padding(DS.Space.lg)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .frame(maxHeight: fills ? .infinity : nil, alignment: .top)
            .dsCard()
            if let footer {
                DSText(phrase: footer, .metadata)
                    .frame(maxWidth: DS.Size.proseWidth, alignment: .leading)
                    .padding(.horizontal, DS.Space.xs)
            }
        }
    }
}

extension DSSection where Accessory == EmptyView {
    package init(_ title: LocalizedStringResource? = nil, footer: LocalizedStringResource? = nil, rows: Bool = true, lazyRows: Bool = false,
         @ViewBuilder content: () -> Content) {
        self.init(title: title.map(Phrase.init), footer: footer.map(Phrase.init), rows: rows, content: content, accessory: { EmptyView() }, lazyRows: lazyRows)
    }

    /// A title made elsewhere, shown as it is.
    @_disfavoredOverload
    package init(_ title: String, rows: Bool = true, @ViewBuilder content: () -> Content) {
        self.init(title: Phrase(verbatim: title), footer: nil, rows: rows, content: content, accessory: { EmptyView() })
    }

    /// A footer made elsewhere, shown as it is.
    @_disfavoredOverload
    package init(_ title: LocalizedStringResource? = nil, footer: String?, rows: Bool = true, @ViewBuilder content: () -> Content) {
        self.init(title: title.map(Phrase.init), footer: footer.map(Phrase.init(verbatim:)), rows: rows, content: content, accessory: { EmptyView() })
    }
}

extension DSSection {
    package init(_ title: LocalizedStringResource?, footer: LocalizedStringResource? = nil, rows: Bool = true,
         @ViewBuilder content: () -> Content, @ViewBuilder accessory: () -> Accessory) {
        self.init(title: title.map(Phrase.init), footer: footer.map(Phrase.init), rows: rows, content: content, accessory: accessory)
    }

    @_disfavoredOverload
    package init(_ title: LocalizedStringResource?, footer: String?, rows: Bool = true,
         @ViewBuilder content: () -> Content, @ViewBuilder accessory: () -> Accessory) {
        self.init(title: title.map(Phrase.init), footer: footer.map(Phrase.init(verbatim:)), rows: rows, content: content, accessory: accessory)
    }
}

extension View {
    /// The one card surface: a faint fill and a hairline, never heavy.
    package func dsCard(radius: CGFloat = DS.Radius.card) -> some View {
        modifier(CardSurface(radius: radius))
    }
}

/// The card surface in the theme's colours: faint over the workspace, or
/// opaque when the user asked macOS to reduce transparency.
package struct CardSurface: ViewModifier {
    package let radius: CGFloat
    @Environment(\.palette) private var palette
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    package func body(content: Content) -> some View {
        content
            .background(
                palette.card.color.opacity(Palette.cardOpacity(reduceTransparency: reduceTransparency)),
                in: .rect(cornerRadius: radius, style: .continuous)
            )
            .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous).strokeBorder(palette.separator.color, lineWidth: 1))
    }
}

/// Something the page needs to say: progress, a tip, a warning. One look for
/// all of them, so a warning never reads as body text.
package struct DSNotice<Actions: View>: View {
    @Environment(\.palette) private var palette
    package enum Kind { case info, working, success, warning, critical }

    package let kind: Kind
    package let text: Phrase
    @ViewBuilder package var actions: Actions

    package init(_ kind: Kind, _ text: LocalizedStringResource, @ViewBuilder actions: () -> Actions) {
        self.init(kind, phrase: Phrase(text), actions: actions)
    }

    @_disfavoredOverload
    package init(_ kind: Kind, _ text: String, @ViewBuilder actions: () -> Actions) {
        self.init(kind, phrase: Phrase(verbatim: text), actions: actions)
    }

    package init(_ kind: Kind, phrase text: Phrase, @ViewBuilder actions: () -> Actions) {
        self.kind = kind
        self.text = text
        self.actions = actions()
    }

    package var body: some View {
        DSActionGroup {
            HStack(alignment: .center, spacing: DS.Space.md) {
                Group {
                    if kind == .working {
                        PulseDot(tint: tint)
                    } else {
                        Image(systemName: symbol).foregroundStyle(tint)
                    }
                }
                .frame(width: DS.Size.iconColumn)
                DSText(phrase: text, .body)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        } trailing: {
            actions.compactControls()
        }
        .padding(.horizontal, DS.Space.md)
        .padding(.vertical, DS.Space.sm + 2)
        .background(tint.opacity(kind == .info ? 0.08 : 0.12), in: .rect(cornerRadius: DS.Radius.control))
    }

    private var tint: Color {
        switch kind {
        case .info: .secondary
        case .working: palette.accentText.color
        case .success: .green
        case .warning: .orange
        case .critical: .red
        }
    }

    private var symbol: String {
        switch kind {
        case .info: "info.circle.fill"
        case .working: "circle.dotted"
        case .success: "checkmark.circle.fill"
        case .warning: "exclamationmark.triangle.fill"
        case .critical: "xmark.octagon.fill"
        }
    }
}

extension DSNotice where Actions == EmptyView {
    package init(_ kind: Kind, _ text: LocalizedStringResource) {
        self.init(kind, phrase: Phrase(text)) { EmptyView() }
    }

    @_disfavoredOverload
    package init(_ kind: Kind, _ text: String) {
        self.init(kind, phrase: Phrase(verbatim: text)) { EmptyView() }
    }
}

/// Keeps an action's explanation with its buttons, including in narrow sheets.
package struct DSActionGroup<Leading: View, Trailing: View>: View {
    @ViewBuilder package var leading: Leading
    @ViewBuilder package var trailing: Trailing

    package init(@ViewBuilder leading: () -> Leading, @ViewBuilder trailing: () -> Trailing) {
        self.leading = leading()
        self.trailing = trailing()
    }

    package var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: DS.Space.md) {
                leading
                Spacer(minLength: DS.Space.md)
                HStack(spacing: DS.Space.sm) { trailing }.fixedSize()
            }
            VStack(alignment: .leading, spacing: DS.Space.sm) {
                leading
                DSFlow(spacing: DS.Space.sm, alignsToTrailing: true) { trailing }
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
        .withoutAlignmentGuides()
    }
}

/// The pane's bottom bar: choice summary and the primary action.
package struct DSActionBar<Leading: View, Trailing: View>: View {
    @ViewBuilder package var leading: Leading
    @ViewBuilder package var trailing: Trailing

    package init(@ViewBuilder leading: () -> Leading, @ViewBuilder trailing: () -> Trailing) {
        self.leading = leading()
        self.trailing = trailing()
    }

    package var body: some View {
        DSActionGroup {
            leading
        } trailing: {
            trailing
        }
        .dsPageColumn()
        .padding(.vertical, DS.Space.md)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
    }
}

/// A row's leading icon, in the fixed icon column.
package struct DSIcon: View {
    package let symbol: String
    package var tint: Color = .secondary
    package var large = false

    package init(symbol: String, tint: Color = .secondary, large: Bool = false) {
        self.symbol = symbol
        self.tint = tint
        self.large = large
    }

    package var body: some View {
        Image(systemName: symbol)
            .font(large ? .title3 : .body)
            .foregroundStyle(tint)
            .frame(width: large ? 28 : DS.Size.iconColumn)
    }
}

/// A count with its label, in its status colour: "4 will make changes".
package struct DSCountChip: View {
    package let count: Int
    package let label: String
    package let tint: Color

    package init(_ count: Int, _ label: String, _ tint: Color) {
        self.count = count
        self.label = label
        self.tint = tint
    }

    package var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: DS.Space.xs) {
            Text(count.formatted()).font(.title3.weight(.semibold)).monospacedDigit().foregroundStyle(tint)
                .dsNumericTransition()
            DSText(label, .lead)
        }
        .padding(.horizontal, DS.Space.md)
        .padding(.vertical, DS.Space.sm)
        .background(tint.opacity(0.1), in: .rect(cornerRadius: DS.Radius.control))
        .keepWhole()
        .animation(Motion.snappy, value: count)
    }
}

/// A section heading over content that brings its own cards (grids of tiles).
package struct DSSectionHeader: View {
    package let title: Phrase

    package init(_ title: LocalizedStringResource) { self.title = Phrase(title) }
    @_disfavoredOverload
    package init(_ title: String) { self.title = Phrase(verbatim: title) }

    package var body: some View {
        DSText(phrase: title, .heading).padding(.horizontal, DS.Space.xs)
    }
}

// MARK: - Pane header and status strip

/// The top of a pane: its summary and actions, then a status strip of
/// capsules at a fixed height so the content below never jumps. Under it
/// sits anything the user folds open (the output), then the content.
package struct DSPaneHeader<Summary: View, Actions: View, Strip: View, Detail: View>: View {
    @ViewBuilder package var summary: Summary
    @ViewBuilder package var actions: Actions
    @ViewBuilder package var strip: Strip
    @ViewBuilder package var detail: Detail
    package var controlsTitle: LocalizedStringResource?
    package var controlsDetail: LocalizedStringResource?

    package init(
        @ViewBuilder summary: () -> Summary, @ViewBuilder actions: () -> Actions,
        @ViewBuilder strip: () -> Strip, @ViewBuilder detail: () -> Detail
    ) {
        self.summary = summary()
        self.actions = actions()
        self.strip = strip()
        self.detail = detail()
    }

    package func contextualControls(_ title: LocalizedStringResource, detail: LocalizedStringResource) -> Self {
        var header = self
        header.controlsTitle = title
        header.controlsDetail = detail
        return header
    }

    package var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.md) {
            if controlsTitle != nil {
                // The facts beside the summary when they fit, so the list's
                // controls follow straight under it.
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .center, spacing: DS.Space.lg) {
                        summary
                        HStack(spacing: DS.Space.md) { strip }
                            .frame(minHeight: DS.Size.stripHeight)
                        Spacer(minLength: 0)
                    }
                    VStack(alignment: .leading, spacing: DS.Space.md) {
                        summary
                        DSFlow(spacing: DS.Space.md) { strip }
                            .frame(minHeight: DS.Size.stripHeight, alignment: .leading)
                    }
                }
                .withoutAlignmentGuides()
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .center, spacing: DS.Space.lg) {
                        summary
                        HStack(spacing: DS.Space.md) { strip }
                            .frame(minHeight: DS.Size.stripHeight)
                        Spacer(minLength: DS.Space.md)
                        actions
                    }
                    VStack(alignment: .leading, spacing: DS.Space.md) {
                        ViewThatFits(in: .horizontal) {
                            HStack(alignment: .center, spacing: DS.Space.lg) {
                                summary
                                Spacer(minLength: DS.Space.md)
                                actions
                            }
                            VStack(alignment: .leading, spacing: DS.Space.sm) {
                                summary
                                actions
                            }
                        }
                        // A narrow window wraps the facts instead of cutting any off.
                        DSFlow(spacing: DS.Space.md) { strip }
                            .frame(minHeight: DS.Size.stripHeight, alignment: .leading)
                    }
                }
                .withoutAlignmentGuides()
            }
            if let controlsTitle, let controlsDetail {
                DSControlBar(controlsTitle, detail: controlsDetail) { actions }
            }
            detail
        }
        .dsPageColumn()
        .padding(.top, DS.Space.lg + 2)
        .padding(.bottom, DS.Space.md + 2)
    }
}

extension DSPaneHeader where Detail == EmptyView {
    package init(@ViewBuilder summary: () -> Summary, @ViewBuilder actions: () -> Actions, @ViewBuilder strip: () -> Strip) {
        self.init(summary: summary, actions: actions, strip: strip, detail: { EmptyView() })
    }
}

/// Tiles in rows that always fill the width. As many go on a row as fit at
/// `minimum`, and the tiles are spread over the rows as evenly as can be:
/// seven where four fit are four and three, never four, two and a gap. The
/// tiles of a row share its width, and every tile has the same height.
package struct DSTiles: Layout {
    package var minimum: CGFloat
    package var spacing: CGFloat

    package init(minimum: CGFloat, spacing: CGFloat) {
        self.minimum = minimum
        self.spacing = spacing
    }

    /// How many tiles each row takes.
    package static func rows(count: Int, width: CGFloat, minimum: CGFloat, spacing: CGFloat) -> [Int] {
        guard count > 0 else { return [] }
        let fit = min(count, max(1, Int((width + spacing) / (minimum + spacing))))
        let rows = (count + fit - 1) / fit
        return (0..<rows).map { count / rows + ($0 < count % rows ? 1 : 0) }
    }

    private func tileWidth(_ tiles: Int, in width: CGFloat) -> CGFloat {
        max(0, (width - spacing * CGFloat(tiles - 1)) / CGFloat(tiles))
    }

    /// The tallest tile at the width its row gives it.
    private func tileHeight(_ subviews: Subviews, rows: [Int], width: CGFloat) -> CGFloat {
        var first = 0
        var tallest: CGFloat = 0
        for tiles in rows {
            let proposal = ProposedViewSize(width: tileWidth(tiles, in: width), height: nil)
            for tile in subviews[first..<first + tiles] { tallest = max(tallest, tile.sizeThatFits(proposal).height) }
            first += tiles
        }
        return tallest
    }

    package func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let count = CGFloat(subviews.count)
        // Without a width to fill, all on one row at their minimum.
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? count * minimum + spacing * max(0, count - 1)
        let rows = Self.rows(count: subviews.count, width: width, minimum: minimum, spacing: spacing)
        let height = tileHeight(subviews, rows: rows, width: width)
        return CGSize(width: width, height: height * CGFloat(rows.count) + spacing * CGFloat(max(0, rows.count - 1)))
    }

    package func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let rows = Self.rows(count: subviews.count, width: bounds.width, minimum: minimum, spacing: spacing)
        let height = tileHeight(subviews, rows: rows, width: bounds.width)
        var first = 0
        var y = bounds.minY
        for tiles in rows {
            let width = tileWidth(tiles, in: bounds.width)
            for (i, tile) in subviews[first..<first + tiles].enumerated() {
                tile.place(at: CGPoint(x: bounds.minX + CGFloat(i) * (width + spacing), y: y), proposal: ProposedViewSize(width: width, height: height))
            }
            first += tiles
            y += height + spacing
        }
    }
}

/// A card that goes somewhere: the whole card is the button. Under the
/// pointer its outline takes the accent, and it dims while pressed.
package struct DSTileButtonStyle: ButtonStyle {
    package init() {}

    package func makeBody(configuration: Configuration) -> some View { Tile(configuration: configuration) }

    private struct Tile: View {
        let configuration: Configuration
        @Environment(\.palette) private var palette
        @State private var hovered = false

        var body: some View {
            let shape = RoundedRectangle(cornerRadius: DS.Radius.card, style: .continuous)
            configuration.label
                .contentShape(shape)
                .overlay(shape.strokeBorder(palette.accentText.color.opacity(hovered ? 0.6 : 0), lineWidth: 1))
                .opacity(configuration.isPressed ? 0.75 : 1)
                .onHover { hovered = $0 }
        }
    }
}

/// Lays its children out in rows, left to right, starting a new row when
/// the next one doesn't fit. Each child keeps its own size.
package struct DSFlow: Layout {
    package var spacing: CGFloat
    package var alignsToTop = false
    package var alignsToTrailing = false

    package init(spacing: CGFloat, alignsToTop: Bool = false, alignsToTrailing: Bool = false) {
        self.spacing = spacing
        self.alignsToTop = alignsToTop
        self.alignsToTrailing = alignsToTrailing
    }

    // SwiftUI invalidates the layout cache when children change, including
    // new scan counts. Reuse their ideal sizes across width probes and placement.
    package func makeCache(subviews: Subviews) -> [CGSize] {
        subviews.map { $0.sizeThatFits(.unspecified) }
    }

    private func sizes(_ subviews: Subviews, ideal: [CGSize], width: CGFloat?) -> [CGSize] {
        guard let width, width.isFinite, ideal.contains(where: { $0.width > width }) else { return ideal }
        var result = ideal
        for i in ideal.indices where ideal[i].width > width {
            result[i] = subviews[i].sizeThatFits(.init(width: max(0, width), height: nil))
        }
        return result
    }

    package func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout [CGSize]) -> CGSize {
        let rows = Self.rows(sizes(subviews, ideal: cache, width: proposal.width), width: proposal.width ?? .infinity, spacing: spacing)
        let width = rows.map(\.width).max() ?? 0
        let height = rows.map(\.height).reduce(0, +) + spacing * CGFloat(max(0, rows.count - 1))
        return CGSize(width: proposal.width.map { min($0, width) } ?? width, height: height)
    }

    package func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout [CGSize]) {
        let sizes = sizes(subviews, ideal: cache, width: bounds.width)
        var y = bounds.minY
        for row in Self.rows(sizes, width: bounds.width, spacing: spacing) {
            var x = alignsToTrailing ? bounds.maxX - row.width : bounds.minX
            for i in row.items {
                subviews[i].place(
                    at: CGPoint(x: x, y: y + (alignsToTop ? 0 : (row.height - sizes[i].height) / 2)),
                    proposal: ProposedViewSize(sizes[i]))
                x += sizes[i].width + spacing
            }
            y += row.height + spacing
        }
    }

    package struct Row: Equatable {
        package var items: [Int] = []
        package var width: CGFloat = 0
        package var height: CGFloat = 0
    }

    /// Which children go on which row: as many as fit in `width`, and at
    /// least one per row, so a child wider than the row still shows.
    package static func rows(_ sizes: [CGSize], width: CGFloat, spacing: CGFloat) -> [Row] {
        var rows: [Row] = []
        var row = Row()
        for (i, size) in sizes.enumerated() where size.width > 0 || size.height > 0 {
            let needed = row.items.isEmpty ? size.width : row.width + spacing + size.width
            if !row.items.isEmpty, needed > width {
                rows.append(row)
                row = Row()
            }
            row.width = row.items.isEmpty ? size.width : row.width + spacing + size.width
            row.height = max(row.height, size.height)
            row.items.append(i)
        }
        if !row.items.isEmpty { rows.append(row) }
        return rows
    }
}

/// The big number of a pane and what it counts: "1,24 GB found in 36 items".
package struct DSMetric: View {
    package let value: String
    package let caption: Phrase

    package init(_ value: String, _ caption: LocalizedStringResource) {
        self.value = value
        self.caption = Phrase(caption)
    }

    @_disfavoredOverload
    package init<S: StringProtocol>(_ value: String, _ caption: S) {
        self.value = value
        self.caption = Phrase(verbatim: String(caption))
    }

    package var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: DS.Space.sm) {
            Text(value)
                .font(DS.MetricRole.pane.font)
                .monospacedDigit()
                .dsNumericTransition()
            DSText(phrase: caption, .lead)
        }
        .keepWhole()
    }
}

/// One fact in a status strip: a count, a freshness, a state. Status colour
/// as a faint fill with a matching hairline; a pulse when it's live.
package struct DSCapsule: View {
    package let text: Phrase
    package var symbol: String?
    package var tint: Color = .secondary
    package var live = false
    /// Shown after the phrase as it is, such as a running time.
    package var suffix: String?

    package init(_ text: LocalizedStringResource, symbol: String? = nil, tint: Color = .secondary, live: Bool = false) {
        self.init(phrase: Phrase(text), symbol: symbol, tint: tint, live: live)
    }

    @_disfavoredOverload
    package init(_ text: String, symbol: String? = nil, tint: Color = .secondary, live: Bool = false) {
        self.init(phrase: Phrase(verbatim: text), symbol: symbol, tint: tint, live: live)
    }

    package init(phrase text: Phrase, symbol: String? = nil, tint: Color = .secondary, live: Bool = false, suffix: String? = nil) {
        self.text = text
        self.suffix = suffix
        self.symbol = symbol
        self.tint = tint
        self.live = live
    }

    package var body: some View {
        HStack(spacing: DS.Space.xs + 2) {
            if live {
                PulseDot(tint: tint == .secondary ? nil : tint, size: 6)
            } else if let symbol {
                Image(systemName: symbol).font(.caption2.weight(.semibold)).foregroundStyle(tint)
            }
            (suffix.map { Text("\(text.text) \($0)") } ?? text.text)
                .font(.caption.weight(.medium))
                .foregroundStyle(tint == .secondary ? Color.secondary : Color.primary)
                .monospacedDigit()
                .dsNumericTransition()
        }
        .padding(.horizontal, DS.Space.sm + 2)
        .frame(height: DS.Size.stripHeight)
        .background(tint.opacity(0.11), in: .rect(cornerRadius: DS.Radius.chip, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: DS.Radius.chip, style: .continuous).strokeBorder(tint.opacity(0.28), lineWidth: 1))
        .keepWhole()
    }
}

/// A count in a status strip, number first: "5 will make changes".
package struct DSCountCapsule: View {
    package let count: Int
    package let label: Phrase
    package var tint: Color = .secondary

    package init(_ count: Int, _ label: LocalizedStringResource, tint: Color = .secondary) {
        self.count = count
        self.label = Phrase(label)
        self.tint = tint
    }

    @_disfavoredOverload
    package init<S: StringProtocol>(_ count: Int, _ label: S, tint: Color = .secondary) {
        self.count = count
        self.label = Phrase(verbatim: String(label))
        self.tint = tint
    }

    package var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: DS.Space.xs) {
            Text(count.formatted()).font(.callout.weight(.semibold)).foregroundStyle(tint == .secondary ? Color.primary : tint)
                .monospacedDigit().dsNumericTransition()
            label.text.font(.caption.weight(.medium)).foregroundStyle(.secondary)
        }
        .padding(.horizontal, DS.Space.sm + 2)
        .frame(height: DS.Size.stripHeight)
        .background(tint.opacity(0.11), in: .rect(cornerRadius: DS.Radius.chip, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: DS.Radius.chip, style: .continuous).strokeBorder(tint.opacity(0.28), lineWidth: 1))
        .keepWhole()
        .animation(Motion.snappy, value: count)
    }
}

/// A small text action in a status strip ("Show Output", "Stop").
package struct DSStripButton: View {
    @Environment(\.palette) private var palette
    package let title: Phrase
    package var symbol: String?
    package let action: () -> Void

    package init(_ title: LocalizedStringResource, symbol: String? = nil, action: @escaping () -> Void) {
        self.init(phrase: Phrase(title), symbol: symbol, action: action)
    }

    @_disfavoredOverload
    package init(_ title: String, symbol: String? = nil, action: @escaping () -> Void) {
        self.init(phrase: Phrase(verbatim: title), symbol: symbol, action: action)
    }

    package init(phrase title: Phrase, symbol: String? = nil, action: @escaping () -> Void) {
        self.title = title
        self.symbol = symbol
        self.action = action
    }

    package var body: some View {
        Button(action: action) {
            HStack(spacing: DS.Space.xs) {
                if let symbol { Image(systemName: symbol).font(.caption2.weight(.semibold)) }
                title.text.font(.caption.weight(.medium))
            }
            .padding(.horizontal, DS.Space.sm)
            .frame(height: DS.Size.stripHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(palette.accentText.color)
        .fixedSize()
    }
}

/// "Scanning… 0:12" while a job runs: the live capsule with its timer.
package struct DSRunningCapsule: View {
    @Environment(\.palette) private var palette
    package let text: Phrase
    package let since: Date?

    package init(text: LocalizedStringResource, since: Date?) {
        self.text = Phrase(text)
        self.since = since
    }

    @_disfavoredOverload
    package init<S: StringProtocol>(text: S, since: Date?) {
        self.text = Phrase(verbatim: String(text))
        self.since = since
    }

    package var body: some View {
        if let since {
            TimelineView(.periodic(from: .now, by: 1)) { ctx in
                let secs = max(0, Int(ctx.date.timeIntervalSince(since)))
                DSCapsule(phrase: text, tint: palette.accentText.color, live: true,
                          suffix: secs >= 2 ? Duration.seconds(secs).formatted(.time(pattern: .minuteSecond)) : nil)
            }
        } else {
            DSCapsule(phrase: text, tint: palette.accentText.color, live: true, suffix: nil)
        }
    }
}

/// How far a scan has come, beside its running capsule: a bar and the
/// percentage. Nil while the amount isn't known yet.
package struct DSScanProgress: View {
    package let fraction: Double?

    package init(fraction: Double?) {
        self.fraction = fraction
    }

    package var body: some View {
        HStack(spacing: DS.Space.xs) {
            PulseBar(value: fraction)
                .frame(width: 120)
            Text(fraction ?? 1, format: .percent.precision(.fractionLength(0)))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(minWidth: 36, alignment: .leading)
                .opacity(fraction == nil ? 0 : 1)
                .accessibilityHidden(fraction == nil)
        }
        .accessibilityElement(children: .combine)
    }
}

/// How far a job over a known number of items has come, in a dialog's
/// footer status: a bar and "3 of 8 items".
package struct DSItemProgress: View {
    package let done: Int
    package let total: Int
    /// What is counted, when it isn't items: "2 of 5 tasks".
    package let text: Phrase?

    package init(done: Int, total: Int, text: Phrase? = nil) {
        self.done = done
        self.total = total
        self.text = text
    }

    package var body: some View {
        let done = min(max(done, 0), total)
        HStack(spacing: DS.Space.xs) {
            PulseBar(value: total > 0 ? Double(done) / Double(total) : nil)
                .frame(width: 120)
            Group {
                if let text { text.text } else { Text("\(done) of \(total) items") }
            }
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .accessibilityElement(children: .combine)
    }
}

/// Digits that roll as a number changes, unless the user asked macOS to
/// reduce motion.
package struct NumericTransition: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    package func body(content: Content) -> some View {
        content.contentTransition(reduceMotion ? .identity : .numericText())
    }
}

extension View {
    package func dsNumericTransition() -> some View { modifier(NumericTransition()) }

    /// The outgoing drawing stays in the same bounds while its prepared
    /// replacement fades in. Callers change identity with the prepared data.
    package func dsCrossfade<ID: Hashable>(value: ID) -> some View {
        ZStack { self.id(value).transition(.opacity) }
    }

    /// Keep the native viewport mounted. A delayed indicator owns its fade-in;
    /// remove it immediately when rows arrive so it can't cover the first result.
    package func dsEmptyOverlay<Empty: View>(showing: Bool, @ViewBuilder content: () -> Empty) -> some View {
        overlay {
            if showing { content().transition(.identity) }
        }
    }

    /// The bottom of a working pane: the feedback of the last job, then the
    /// action bar while something is chosen. Both are docked under the
    /// content, so neither ever covers a row, a control or the other.
    package func dsBottom<Bar: View, Toast: View>(
        showing bar: Bool, feedback: String? = nil, @ViewBuilder bar content: () -> Bar, @ViewBuilder toast: () -> Toast
    ) -> some View {
        safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                toast()
                if bar { content().transition(.move(edge: .bottom).combined(with: .opacity)) }
            }
            // A scan can publish rows and its default choices together.
            // Animate the bar alone so the table and header stay still.
            .animation(Motion.content, value: bar)
            .animation(Motion.snappy, value: feedback)
        }
    }
}

/// "Moved 3 items (1,2 GB) to the Trash · Undo", docked at the bottom of a
/// pane after a move to the Trash. Undo sits beside the text, away from
/// where the action bar's primary button was.
package struct DSUndoToast: View {
    package let text: String
    package let canUndo: Bool
    package let undo: () -> Void
    package let dismiss: () -> Void

    package init(
        text: String,
        canUndo: Bool,
        undo: @escaping () -> Void,
        dismiss: @escaping () -> Void
    ) {
        self.text = text
        self.canUndo = canUndo
        self.undo = undo
        self.dismiss = dismiss
    }

    package var body: some View {
        DSFeedbackBar(symbol: "trash", text: text, dismiss: dismiss) {
            if canUndo {
                Button("Undo", action: undo)
                    .primaryAction()
            }
        }
    }
}

/// One line of feedback docked at an edge of a pane, in the action bar's
/// chrome: its own actions follow the text and dismissing is at the far end.
/// It takes its own room, so it never covers what is under it.
package struct DSFeedbackBar<Actions: View>: View {
    package let symbol: String
    package let text: String
    package let dismiss: () -> Void
    @ViewBuilder package var actions: Actions

    package init(
        symbol: String,
        text: String,
        dismiss: @escaping () -> Void,
        @ViewBuilder actions: () -> Actions
    ) {
        self.symbol = symbol
        self.text = text
        self.dismiss = dismiss
        self.actions = actions()
    }

    package var body: some View {
        HStack(spacing: DS.Space.md) {
            Image(systemName: symbol).foregroundStyle(.secondary)
            Text(text).fixedSize(horizontal: false, vertical: true)
            actions
            Spacer(minLength: DS.Space.md)
            Button(action: dismiss) {
                Image(systemName: "xmark").font(.caption)
            }
            .buttonStyle(.borderless)
            .help("Dismiss")
            .accessibilityLabel("Dismiss")
        }
        .compactControls()
        .dsPageColumn()
        .padding(.vertical, DS.Space.sm)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
        .transition(.opacity)
    }
}
