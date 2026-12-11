import SwiftUI

/// The frame every custom sheet shares: a header that names the task and
/// says what it does, the sheet's own content, and a footer bar with its
/// status on the leading side and its buttons on the trailing side, the
/// main action last. Escape, ⌘W and the close control come with it.
package struct DSDialog<Accessory: View, Content: View, Status: View, Actions: View>: View {
    private let title: Phrase
    private let message: Phrase?
    private var icon: AnyView?
    private let width: CGFloat
    private let scrollHeight: CGFloat?
    private let canClose: Bool
    private var titleID: String?
    private var contentID: String?
    private let accessory: Accessory
    private let content: Content
    private let status: Status
    private let actions: Actions

    package var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            if let scrollHeight {
                DSReviewScroll(height: scrollHeight) { stack }
                    .accessibilityIdentifier(contentID ?? "dialog.scroll")
            } else {
                stack
            }
            footer
        }
        .frame(width: width)
        .dialogKeyboard(canClose: canClose)
    }

    private var header: some View {
        HStack(alignment: .center, spacing: DS.Space.md) {
            if let icon { icon.accessibilityHidden(true) }
            VStack(alignment: .leading, spacing: DS.Space.xxs) {
                title.text
                    .font(.title3.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier(titleID ?? "dialog.title")
                if let message {
                    message.text
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("dialog.message")
                }
            }
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            accessory
        }
        .padding(.horizontal, DS.Space.xl)
        .padding(.top, DS.Space.xxs)
        .padding(.bottom, DS.Space.lg)
    }

    private var stack: some View {
        VStack(alignment: .leading, spacing: DS.Space.md) { content }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, DS.Space.xl)
            .padding(.bottom, DS.Space.lg)
    }

    private var footer: some View {
        DSActionGroup {
            status
        } trailing: {
            actions
        }
        .frame(minHeight: DS.Size.formControlHeight)
        .padding(.horizontal, DS.Space.xl)
        .padding(.vertical, DS.Space.md)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
    }

    /// Shows the sheet's subject, such as an app's own icon, beside the title.
    package func icon<Icon: View>(@ViewBuilder _ view: () -> Icon) -> Self {
        var copy = self
        copy.icon = AnyView(view().frame(width: DSDialogSymbol.side, height: DSDialogSymbol.side))
        return copy
    }

    /// Names the title for tests and assistive tools.
    package func titleID(_ id: String) -> Self {
        var copy = self
        copy.titleID = id
        return copy
    }

    /// Names the scrolling viewport of a sheet that has one.
    package func contentID(_ id: String) -> Self {
        var copy = self
        copy.contentID = id
        return copy
    }

    /// Controls that act on the whole sheet, such as Refresh, beside the title.
    package func accessory<A: View>(@ViewBuilder _ view: () -> A) -> DSDialog<A, Content, Status, Actions> {
        DSDialog<A, Content, Status, Actions>(title: title, message: message, icon: icon, width: width, scrollHeight: scrollHeight,
                                              canClose: canClose, titleID: titleID, contentID: contentID, accessory: view(), content: content, status: status, actions: actions)
    }

    /// What is chosen or happening, on the leading side of the footer.
    package func status<S: View>(@ViewBuilder _ view: () -> S) -> DSDialog<Accessory, Content, S, Actions> {
        DSDialog<Accessory, Content, S, Actions>(title: title, message: message, icon: icon, width: width, scrollHeight: scrollHeight,
                                                 canClose: canClose, titleID: titleID, contentID: contentID, accessory: accessory, content: content, status: view(), actions: actions)
    }

    private init(title: Phrase, message: Phrase?, icon: AnyView?, width: CGFloat, scrollHeight: CGFloat?, canClose: Bool,
                 titleID: String? = nil, contentID: String? = nil, accessory: Accessory, content: Content, status: Status, actions: Actions) {
        self.titleID = titleID
        self.contentID = contentID
        self.title = title
        self.message = message
        self.icon = icon
        self.width = width
        self.scrollHeight = scrollHeight
        self.canClose = canClose
        self.accessory = accessory
        self.content = content
        self.status = status
        self.actions = actions
    }
}

extension DSDialog where Accessory == EmptyView, Status == EmptyView {
    /// - Parameters:
    ///   - symbol: An SF Symbol shown in a tile beside the title.
    ///   - scrollHeight: Content that can outgrow the sheet scrolls in a viewport this tall,
    ///     under a header and above a footer that stay in place.
    ///   - canClose: False while a job runs that the sheet must stay open for.
    package init(_ title: LocalizedStringResource, message: LocalizedStringResource? = nil, symbol: String? = nil,
         width: CGFloat = DS.Size.reviewWidth, scrollHeight: CGFloat? = nil, canClose: Bool = true,
         @ViewBuilder content: () -> Content, @ViewBuilder actions: () -> Actions) {
        self.init(phrase: Phrase(title), message: message.map(Phrase.init), symbol: symbol, width: width,
                  scrollHeight: scrollHeight, canClose: canClose, content: content, actions: actions)
    }

    package init(phrase title: Phrase, message: Phrase? = nil, symbol: String? = nil,
         width: CGFloat = DS.Size.reviewWidth, scrollHeight: CGFloat? = nil, canClose: Bool = true,
         @ViewBuilder content: () -> Content, @ViewBuilder actions: () -> Actions) {
        self.init(title: title, message: message, icon: symbol.map { AnyView(DSDialogSymbol(symbol: $0)) }, width: width,
                  scrollHeight: scrollHeight, canClose: canClose, accessory: EmptyView(), content: content(),
                  status: EmptyView(), actions: actions())
    }
}

/// A sheet's symbol on an accent tile, as System Settings marks its panes.
package struct DSDialogSymbol: View {
    package static let side: CGFloat = 36
    @Environment(\.palette) private var palette
    package let symbol: String
    package var tint: Color?

    package var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 17, weight: .semibold))
            .symbolRenderingMode(.monochrome)
            .foregroundStyle(.white)
            .frame(width: Self.side, height: Self.side)
            .background((tint ?? palette.accent.color).gradient, in: .rect(cornerRadius: 9, style: .continuous))
    }
}

/// A list, or the loading or empty state standing in for it, framed as one
/// inset box so an empty result reads as an empty list, not a gap.
package struct DSDialogWell<Content: View>: View {
    package var height: CGFloat
    @ViewBuilder package var content: Content

    package init(height: CGFloat, @ViewBuilder content: () -> Content) {
        self.height = height
        self.content = content()
    }

    package var body: some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .frame(height: height)
            .background(.background.secondary)
            .clipShape(.rect(cornerRadius: DS.Radius.card, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: DS.Radius.card, style: .continuous)
                    .strokeBorder(.separator)
            }
    }
}

extension View {
    /// Frames a list in a dialog as one inset box of a fixed height.
    package func dialogWell(height: CGFloat) -> some View { DSDialogWell(height: height) { self } }
}

/// What a dialog's list shows when it has nothing in it.
package struct DSDialogEmpty: View {
    package let title: Phrase
    package let symbol: String
    package var detail: Phrase?

    package init(_ title: LocalizedStringResource, symbol: String, detail: LocalizedStringResource? = nil) {
        self.title = Phrase(title)
        self.symbol = symbol
        self.detail = detail.map(Phrase.init)
    }

    @_disfavoredOverload
    package init<S: StringProtocol>(_ title: S, symbol: String, detail: LocalizedStringResource? = nil) {
        self.title = Phrase(verbatim: String(title))
        self.symbol = symbol
        self.detail = detail.map(Phrase.init)
    }

    package var body: some View {
        VStack(spacing: DS.Space.sm) {
            Image(systemName: symbol)
                .font(.system(size: 30, weight: .light))
                .foregroundStyle(.tertiary)
                .padding(.bottom, DS.Space.xxs)
            title.text.font(.headline)
            if let detail {
                detail.text
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: 360)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .multilineTextAlignment(.center)
        .padding(DS.Space.xl)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .combine)
    }
}
