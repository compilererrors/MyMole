import AppKit
import SwiftUI

/// Content buttons share the control size of their surface. Prominence only changes the finish.
private struct ContentControls: ViewModifier {
    @Environment(\.layoutDensity) private var density
    @Environment(\.palette) private var palette

    func body(content: Content) -> some View {
        content
            .buttonStyle(SecondaryActionStyle())
            .buttonBorderShape(.roundedRectangle(radius: DS.Radius.control))
            .controlSize(density == .compact ? .small : .regular)
            .tint(palette.accent.color)
    }
}

private struct SecondaryActionStyle: PrimitiveButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        Button(configuration)
            .buttonStyle(.bordered)
            .tint(nil)
            .multilineTextAlignment(.center)
    }
}

extension View {
    /// Apply at a window, sheet, or popover's content boundary.
    package func dsControls() -> some View { modifier(ContentControls()) }

    /// Use for the main action in a group. The enclosing surface supplies its size and corners.
    package func primaryAction(expanding: Bool = false) -> some View {
        buttonStyle(.borderedProminent)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: !expanding, vertical: true)
    }

    /// Done or Close is the main action when the sheet offers nothing else to do.
    @ViewBuilder package func primaryAction(when active: Bool) -> some View {
        if active { primaryAction() } else { self }
    }

    /// A compact action group embedded in a notice, list row, or status region.
    package func compactControls() -> some View { controlSize(.small) }
}

extension ControlSize {
    package var appKitSize: NSControl.ControlSize {
        switch self {
        case .mini: .mini
        case .small: .small
        case .regular: .regular
        case .large, .extraLarge: .large
        @unknown default: .regular
        }
    }
}
