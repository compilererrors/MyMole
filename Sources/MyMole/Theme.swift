import MyMoleDesign
import AppKit
import SwiftUI

// MyMole's design system. Following Apple's HIG for macOS 26: pane title and tools live in the window toolbar, content is
// plain lists and cards, each pane has at most one prominent action, and the
// accent color marks that action and little else. Liquid Glass is left to
// the system controls (toolbar, sidebar) rather than painted onto content.

enum Theme {
    // The accent and the other colour roles are the theme's: see
    // Design/Palette.swift and `EnvironmentValues.palette`.

    // Aliases into the design tokens (Design/DesignComponents.swift).
    // Computed, so they follow a change of density like the tokens do.
    @MainActor static var pad: CGFloat { DS.Space.page }  // content inset from the pane edges
    @MainActor static var gap: CGFloat { DS.Space.md }  // between cards and grid cells
    static let radius = DS.Radius.card

    /// Green → amber → red as a percentage climbs.
    static func load(_ pct: Double) -> Color {
        pct < 60 ? .green : pct < 85 ? .orange : .red
    }
}

/// The app icon, as macOS loaded it from the bundle — one source for the
/// Dock and the window.
struct AppIconImage: View {
    var size: CGFloat = 32

    var body: some View {
        Image(nsImage: NSApp.applicationIconImage)
            .resizable()
            .interpolation(.high)
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

// MARK: - Pane chrome

extension View {
    /// Standard content container: one radius, one fill, one hairline;
    /// card padding follows the density unless a tighter one is asked for.
    func card(padding: CGFloat? = nil) -> some View {
        self.padding(padding ?? DS.Space.lg)
            .frame(maxWidth: .infinity, alignment: .leading)
            .dsCard()
    }
}

/// Setup and empty states share a readable card with the page's margins.
/// Short windows scroll the complete content, including its actions.
struct CenterCard<Actions: View>: View {
    let symbol: String?
    let title: LocalizedStringResource
    let subtitle: LocalizedStringResource
    @ViewBuilder var actions: Actions
    @Environment(\.palette) private var palette

    var body: some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(alignment: .leading, spacing: DS.Space.lg) {
                    Group {
                        if let symbol { Image(systemName: symbol).font(.system(size: 30, weight: .medium)).foregroundStyle(palette.accent.color) }
                        else { PulseDot(size: 16) }
                    }.accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: DS.Space.sm) {
                        Text(title).font(.title2.weight(.semibold))
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityAddTraits(.isHeader)
                        Text(subtitle).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    actions
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(DS.Space.xl)
                .frame(maxWidth: 600, alignment: .leading)
                .dsCard()
                .padding(DS.Space.page)
                .frame(maxWidth: .infinity, minHeight: geometry.size.height, alignment: .center)
            }
        }
    }
}

/// A linked Dashboard metric. Prefer the full title to a decorative
/// icon when the window is narrow or the localized name is long.
struct StatTile<Content: View>: View {
    @Environment(\.palette) private var palette
    let caption: Phrase
    let symbol: String
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.sm) {
            HStack(spacing: DS.Space.xs) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: DS.Space.sm) {
                        DSIcon(symbol: symbol, tint: palette.accentText.color)
                            .frame(height: DS.Size.iconColumn)
                            .background(palette.accentText.color.opacity(0.09), in: .rect(cornerRadius: DS.Radius.chip))
                            .accessibilityHidden(true)
                        caption.text
                    }
                    caption.text
                }
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
                .frame(minHeight: DS.Size.iconColumn)
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
            content
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(DS.Space.md)
    }
}

/// The one big-number style, so every metric reads the same.
struct Metric: View {
    let text: String

    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .font(DS.MetricRole.tile.font)
            .monospacedDigit()
            .dsNumericTransition()
    }
}

struct UsageBar: View {
    let fraction: Double
    var tint: Color? = nil
    var height: CGFloat = 6

    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(.quaternary)
                Capsule()
                    .fill(tint ?? Theme.load(fraction * 100))
                    .frame(width: g.size.width * min(max(fraction, 0), 1))
            }
        }
        .frame(height: height)
    }
}
