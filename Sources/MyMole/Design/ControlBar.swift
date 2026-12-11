import SwiftUI

/// A list's controls on one row above the list, as Finder and Mail keep
/// theirs: the search field first, then what narrows or chooses, and at the
/// trailing end an info button that says what the controls act on. A
/// narrow window wraps the row instead of cutting a control off.
package struct DSControlBar<Content: View>: View {
    package let title: LocalizedStringResource
    package let detail: LocalizedStringResource
    @ViewBuilder package var content: Content

    package init(_ title: LocalizedStringResource, detail: LocalizedStringResource, @ViewBuilder content: () -> Content) {
        self.title = title
        self.detail = detail
        self.content = content()
    }

    package var body: some View {
        let info = DSInfoButton(title: String(localized: title), detail: String(localized: detail))
        ViewThatFits(in: .horizontal) {
            HStack(spacing: DS.Space.md) {
                content
                Spacer(minLength: 0)
                info
            }
            HStack(alignment: .top, spacing: DS.Space.md) {
                DSFlow(spacing: DS.Space.md) { content }
                    .frame(maxWidth: .infinity, alignment: .leading)
                info
            }
        }
        .environment(\.dsControlBarRow, true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(title))
    }
}

extension EnvironmentValues {
    /// Inside a `DSControlBar`: fields sit on one row, labels beside them.
    @Entry package var dsControlBarRow = false
}

/// One control of a list. In a `DSControlBar` row a search field and a
/// control that names itself (a button, a menu, a checkbox, a segmented
/// choice) show no label of their own; any other control keeps its label
/// beside it, so a picker never shows a bare value. VoiceOver reads the
/// label either way.
package struct DSControlField<Content: View>: View {
    package enum Kind { case labelled, search, selfLabelled }

    package let title: LocalizedStringResource
    package var inline = false
    package var kind: Kind = .labelled
    @ViewBuilder package var content: Content
    @Environment(\.dsControlBarRow) private var inRow

    package init(_ title: LocalizedStringResource, inline: Bool = false, kind: Kind = .labelled, @ViewBuilder content: () -> Content) {
        self.title = title
        self.inline = inline
        self.kind = kind
        self.content = content()
    }

    package var body: some View {
        Group {
            if inRow {
                switch kind {
                case .search:
                    content.frame(minWidth: 200, idealWidth: 320, maxWidth: 420)
                case .selfLabelled:
                    content.fixedSize()
                case .labelled:
                    HStack(spacing: DS.Space.xs) {
                        Text(title).font(.callout).foregroundStyle(.secondary).fixedSize()
                        content.fixedSize()
                    }
                }
            } else if inline {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: DS.Space.sm) {
                        label.frame(width: 72, alignment: .leading)
                        content.frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
                    }
                    VStack(alignment: .leading, spacing: DS.Space.xs) {
                        label
                        content.frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: DS.Space.xs) {
                    label
                    content.frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(title))
    }

    private var label: some View {
        Text(title).font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// Noninteractive facts stay quieter than actions and warnings.
package struct DSStatusFact: View {
    package let text: LocalizedStringResource
    package let symbol: String

    package init(_ text: LocalizedStringResource, symbol: String) {
        self.text = text
        self.symbol = symbol
    }

    package var body: some View {
        Label {
            Text(text)
        } icon: {
            Image(systemName: symbol)
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.vertical, DS.Space.xs)
    }
}

/// Names each side of a master/detail list before its column headings.
package struct DSListHeading: View {
    package let title: LocalizedStringResource
    package let detail: LocalizedStringResource

    package init(_ title: LocalizedStringResource, detail: LocalizedStringResource) {
        self.title = title
        self.detail = detail
    }

    package var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.xxs) {
            Text(title).font(.headline).accessibilityAddTraits(.isHeader)
            Text(detail).font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, DS.Space.md)
        .padding(.vertical, DS.Space.sm)
        .background(.bar)
    }
}
