import AppKit
import StorageCore
import SwiftUI

// MyMole's design components. Every view builds its text, rows, values and
// badges from these, so spacing, type and — above all — how long names
// behave is decided once:
//
// • Names and paths are never cut in the middle. They wrap, at the natural
//   break points of a file name (`/`, `-`, `_`, `.`, spaces) rather than
//   mid-word, and only text beyond a generous line count ends in "…", with
//   the full text in a tooltip.
// • Values (sizes, counts) and control labels never compress or wrap.

/// How much room the interface gives, chosen in Settings. Compact fits the
/// most on screen; Spacious, the default, gives margins, rows and gaps about
/// a quarter more room, so nothing feels cramped while no column or row of
/// information is given up. Every measure below follows it.
package enum Density: String, CaseIterable, Identifiable {
    case compact, spacious

    package static let key = "appearance.density"
    package static let standard = Density.spacious
    /// Observing the metrics redraws layout without destroying view identity,
    /// native column widths, open branches or a pending dialog.
    @MainActor package static var current: Density {
        get { DensityState.shared.value }
        set { DensityState.shared.value = newValue }
    }

    package var id: String { rawValue }
    package var title: String { self == .compact ? String(localized: "Compact") : String(localized: "Spacious") }

    @MainActor package static func pick(_ compact: CGFloat, _ spacious: CGFloat) -> CGFloat {
        current == .compact ? compact : spacious
    }
}

@MainActor @Observable private final class DensityState {
    static let shared = DensityState()
    var value = Density(rawValue: UserDefaults.standard.string(forKey: Density.key) ?? "") ?? .standard
}

private struct LayoutDensityKey: EnvironmentKey {
    static let defaultValue = Density.standard
}

extension EnvironmentValues {
    package var layoutDensity: Density {
        get { self[LayoutDensityKey.self] }
        set { self[LayoutDensityKey.self] = newValue }
    }
}

package enum DS {
    /// Empties the choice beside a removal. Its own phrase: next to chosen
    /// files, "clear" as a filter field says it reads as delete in many languages.
    package static var clearChoice: String { String(localized: "choice.clear", defaultValue: "Clear", comment: "Unchoose everything chosen for a removal; nothing is deleted") }

    @MainActor package enum Space {
        package static var xxs: CGFloat { Density.pick(2, 3) }
        package static var xs: CGFloat { Density.pick(4, 5) }
        package static var sm: CGFloat { Density.pick(8, 10) }
        package static var md: CGFloat { Density.pick(12, 15) }
        package static var lg: CGFloat { Density.pick(16, 20) }
        /// Minimum side margin. Bounded pages also give a small share of
        /// each additional point to each side before reaching the width cap.
        package static var page: CGFloat { Density.pick(24, 32) }
        package static var pageMarginGrowth: CGFloat { Density.pick(1 / 24, 1 / 16) }
        package static var xl: CGFloat { Density.pick(24, 30) }
        /// Between sections of a page.
        package static var section: CGFloat { Density.pick(20, 28) }
    }

    /// Rows of the AppKit tables and outlines, and the gap between their columns.
    @MainActor package enum Table {
        package static var row: CGFloat { Density.pick(34, 40) }
        package static var compactRow: CGFloat { Density.pick(26, 32) }
        package static var tallRow: CGFloat { Density.pick(46, 54) }
        package static var headerRow: CGFloat { Density.pick(32, 38) }
        package static var columnGap: CGFloat { Density.pick(6, 10) }
        /// The gap with the table's lines: wider in a grid, where a line runs down its middle.
        package static func columnGap(_ lines: TableLines) -> CGFloat { columnGap + (lines == .grid ? 6 : 0) }
        package static var cellInset: CGFloat { Density.pick(2, 6) }
        /// The slot an outline's disclosure arrow is centred in, and the gap after it.
        package static let disclosure: CGFloat = 16
        package static var disclosureGap: CGFloat { Density.pick(2, 4) }
        /// One level of an outline: a slot and its gap, so a row's arrow sits under its parent's tick box.
        package static var indent: CGFloat { disclosure + disclosureGap }
        /// A tick box, or an icon, and the gap to what follows it.
        package static var tickStep: CGFloat { Density.pick(22, 24) }
        package static let iconStep: CGFloat = 22
        /// Inset rows with rounded selection, as Finder and Mail draw them, when there's room.
        package static var style: NSTableView.Style { Density.current == .compact ? .fullWidth : .inset }
    }

    package static func mono(_ size: CGFloat, relativeTo style: Font.TextStyle = .body) -> Font {
        .system(size: size, design: .monospaced)
    }

    package static func monoNSFont(_ size: CGFloat, weight: NSFont.Weight = .regular) -> NSFont {
        .monospacedSystemFont(ofSize: size, weight: weight)
    }

    /// The two big-number roles. A tile's number stands alone in a dashboard
    /// card, so it's a little larger; a pane's sits beside its caption in
    /// the pane header.
    package enum MetricRole {
        /// `hero` is the one number a page leads with, such as the Dashboard's free space.
        case tile, pane, hero

        package var font: Font {
            .system(size: self == .hero ? 34 : self == .tile ? 28 : 26, weight: .semibold, design: .rounded)
        }
    }

    /// Continuous radii: chips 7,
    /// controls and rows 8, cards and panels 10, sheets 12.
    package enum Radius {
        package static let chip: CGFloat = 7
        package static let control: CGFloat = 8
        package static let card: CGFloat = 10
        package static let sheet: CGFloat = 12
    }

    @MainActor package enum Size {
        package static var rowMinHeight: CGFloat { Density.pick(28, 34) }
        package static var iconColumn: CGFloat { Density.pick(20, 22) }
        package static let inspectorWidth: CGFloat = 320
        /// The narrowest a chart beside a list may get.
        package static let chartMinWidth: CGFloat = 280
        /// A draggable divider: wide enough to grab, drawn as a hairline.
        package static let splitHandle: CGFloat = 7
        /// Widest a page's content gets; wider windows centre it.
        package static let pageMaxWidth: CGFloat = 1200
        package static let reviewWidth: CGFloat = 820
        /// Long reviews scroll their body and keep the action footer reachable.
        package static let reviewBodyMaxHeight: CGFloat = 640
        /// The status strip under a pane header: fixed, so nothing jumps.
        package static var stripHeight: CGFloat { Density.pick(26, 28) }
        package static var appTileMinimum: CGFloat { Density.pick(128, 172) }
        package static var appTileIcon: CGFloat { Density.pick(44, 64) }
        package static var appTilePadding: CGFloat { Density.pick(10, 20) }
        /// A settings form's label column, the narrowest its control column
        /// gets before the label goes above it, and every control line's height.
        package static var formLabel: CGFloat { Density.pick(160, 180) }
        package static let formControlMinimum: CGFloat = 240
        package static let formControlHeight: CGFloat = 28
        /// Help under a control, and section footers: a readable line.
        package static let formHelpWidth: CGFloat = 520
        package static let proseWidth: CGFloat = 640
        /// A form column, so controls and help stay near their labels in a wide window.
        package static let formMaxWidth: CGFloat = 860
        /// From a checkbox's box to its title, where its help starts.
        package static let checkboxIndent: CGFloat = 20
    }
}

/// What a piece of text is, which fixes its font and color everywhere.
package enum TextRole {
    case title, heading, body, lead, metadata, mono

    package var font: Font {
        switch self {
        case .title: .title2.weight(.semibold)
        case .heading: .headline
        case .body: .body
        case .lead: .callout
        case .metadata: .caption
        case .mono: DS.mono(11, relativeTo: .caption)
        }
    }

    package var style: HierarchicalShapeStyle {
        switch self {
        case .title, .heading, .body, .mono: .primary
        case .lead, .metadata: .secondary
        }
    }
}

package enum Breakable {
    /// Inserts invisible break opportunities after file-name separators so
    /// long names wrap between their parts instead of mid-word. A separator
    /// that opens a part (the dot of `.rustup`, `/.cache`) stays with it.
    package static func text(_ s: String) -> String {
        var out = ""
        out.reserveCapacity(s.count + 8)
        var previous: Character? = nil
        for ch in s {
            out.append(ch)
            if isSeparator(ch), let previous, !isSeparator(previous) || ch == "/" { out.append("\u{200B}") }
            previous = ch
        }
        return out
    }

    private static func isSeparator(_ ch: Character) -> Bool { ch == "/" || ch == "-" || ch == "_" || ch == "." }

    /// A path for display: home shown as `~`, breakable at every `/`.
    package static func path(_ p: String) -> String {
        let home = Home.path
        let short = p == home ? "~" : p.hasPrefix(home + "/") ? "~" + p.dropFirst(home.count) : p
        return text(short)
    }
}

/// What a component shows: a phrase of the interface, looked up in the
/// string catalog (Localization/Localizable.xcstrings), or a value shown as
/// it is, such as a name, a path, a size or text made elsewhere. A literal
/// handed to a component is a phrase; a `String` value is shown as it is.
///
/// A component's `String` form is generic over `StringProtocol`, as SwiftUI's
/// own text views are: a concrete `LocalizedStringResource` then outranks it
/// for a literal, which `@_disfavoredOverload` alone doesn't manage once a
/// second argument is given, so the phrase reaches the catalog.
package struct Phrase {
    private let resource: LocalizedStringResource?
    private let verbatim: String

    package init(_ resource: LocalizedStringResource) {
        self.resource = resource
        verbatim = ""
    }

    package init(verbatim: String) {
        resource = nil
        self.verbatim = verbatim
    }

    package var text: Text { resource.map { Text($0) } ?? Text(verbatim: verbatim) }
    /// As the reader sees it, for tooltips and accessibility.
    package var string: String { resource.map { String(localized: $0) } ?? verbatim }
}

/// Plain copy in a text role. Wraps to show everything unless `lines` caps it.
package struct DSText: View {
    package let text: Phrase
    package var role: TextRole = .body
    package var lines: Int? = nil

    package init(_ text: LocalizedStringResource, _ role: TextRole = .body, lines: Int? = nil) {
        self.init(phrase: Phrase(text), role, lines: lines)
    }

    @_disfavoredOverload
    package init<S: StringProtocol>(_ text: S, _ role: TextRole = .body, lines: Int? = nil) {
        self.init(phrase: Phrase(verbatim: String(text)), role, lines: lines)
    }

    package init(phrase: Phrase, _ role: TextRole = .body, lines: Int? = nil) {
        text = phrase
        self.role = role
        self.lines = lines
    }

    package var body: some View {
        text.text
            .font(role.font)
            .foregroundStyle(role.style)
            .lineLimit(lines)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// A file, folder or app name. Wraps at name separators up to `lines`
/// lines; anything longer ends in "…" and the full name is in the tooltip.
package struct DSName: View {
    package let name: String
    package var role: TextRole = .body
    package var lines = 3
    /// Keeps the height of all `lines` even for a short name, so a grid of
    /// names stays even.
    package var reservesSpace = false

    package init(_ name: String, _ role: TextRole = .body, lines: Int = 3, reservesSpace: Bool = false) {
        self.name = name
        self.role = role
        self.lines = lines
        self.reservesSpace = reservesSpace
    }

    package var body: some View {
        Text(Breakable.text(name))
            .font(role.font)
            .foregroundStyle(role.style)
            .lineLimit(lines, reservesSpace: reservesSpace)
            .truncationMode(.tail)
            .fixedSize(horizontal: false, vertical: true)
            .help(name)
            .accessibilityLabel(name)
    }
}

/// A path, with home as `~`, wrapping at `/`.
package struct DSPath: View {
    package let path: String
    package var role: TextRole = .metadata
    package var lines = 3

    package init(_ path: String, _ role: TextRole = .metadata, lines: Int = 3) {
        self.path = path
        self.role = role
        self.lines = lines
    }

    package var body: some View {
        Text(Breakable.path(path))
            .font(role.font)
            .foregroundStyle(role.style)
            .lineLimit(lines)
            .truncationMode(.tail)
            .fixedSize(horizontal: false, vertical: true)
            .help(path)
            .accessibilityLabel(path)
            .focusable(interactions: .activate)
            .contextMenu { FileMenuItems(paths: [path], canOpen: false) }
    }
}

/// A number that must read whole: sizes, counts, percentages.
package struct DSValue: View {
    package let text: String
    package var role: TextRole = .lead
    package var weight: Font.Weight = .regular

    package init(_ text: String, _ role: TextRole = .lead, weight: Font.Weight = .regular) {
        self.text = text
        self.role = role
        self.weight = weight
    }

    package init(bytes: Int64, _ role: TextRole = .lead, weight: Font.Weight = .regular) {
        self.init(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file), role, weight: weight)
    }

    package var body: some View {
        Text(text)
            .font(role.font.weight(weight).monospacedDigit())
            .foregroundStyle(role.style)
            .lineLimit(1)
            .fixedSize()
    }
}

/// A small colored capsule label.
package struct DSBadge: View {
    package let text: Phrase
    package let tint: Color

    package init(_ text: LocalizedStringResource, tint: Color) {
        self.text = Phrase(text)
        self.tint = tint
    }

    @_disfavoredOverload
    package init<S: StringProtocol>(_ text: S, tint: Color) {
        self.text = Phrase(verbatim: String(text))
        self.tint = tint
    }

    package var body: some View {
        text.text
            .font(.caption2.weight(.semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(tint.opacity(0.15), in: .capsule)
            .lineLimit(1)
            .fixedSize()
    }
}

/// The standard list row: fixed icon column, a title and optional detail
/// that wrap as needed, and a trailing area that never compresses.
package struct DSRow<Icon: View, Detail: View, Trailing: View>: View {
    package let title: String
    package var titleRole: TextRole = .body
    @ViewBuilder package var icon: Icon
    @ViewBuilder package var detail: Detail
    @ViewBuilder package var trailing: Trailing

    package init(
        title: String,
        titleRole: TextRole = .body,
        @ViewBuilder icon: () -> Icon,
        @ViewBuilder detail: () -> Detail,
        @ViewBuilder trailing: () -> Trailing
    ) {
        self.title = title
        self.titleRole = titleRole
        self.icon = icon()
        self.detail = detail()
        self.trailing = trailing()
    }

    package var body: some View {
        HStack(alignment: .center, spacing: DS.Space.sm) {
            icon.frame(width: DS.Size.iconColumn)
            VStack(alignment: .leading, spacing: DS.Space.xxs) {
                DSName(title, titleRole)
                detail
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            trailing.fixedSize()
        }
        .frame(minHeight: DS.Size.rowMinHeight)
        .padding(.vertical, DS.Space.xxs)
        .contentShape(Rectangle())
    }
}

extension DSRow where Detail == EmptyView {
    package init(
        title: String, titleRole: TextRole = .body,
        @ViewBuilder icon: () -> Icon, @ViewBuilder trailing: () -> Trailing
    ) {
        self.init(title: title, titleRole: titleRole, icon: icon, detail: { EmptyView() }, trailing: trailing)
    }
}

extension View {
    /// For control labels and short UI words: take natural width, never wrap.
    package func keepWhole() -> some View { lineLimit(1).fixedSize() }
}

/// The filter field above a list: magnifying glass, placeholder, and a
/// clear button once there's text. Looks like the system search field.
package struct DSFilterField: View {
    @Environment(\.closeDialog) private var closeDialog
    /// "· 3 chosen hidden by the filter", so a choice the filter hides is never a surprise.
    package static func hiddenNote(chosen: Set<String>, shown: some Collection<String>) -> String {
        let hidden = chosen.count { !shown.contains($0) }
        return hidden == 0 ? "" : String(localized: " · \(hidden) hidden by the filter")
    }

    package let prompt: String
    @Binding package var text: String
    /// Whether the list checks conditions such as size: and kind: itself.
    package let conditions: Bool
    @Environment(\.palette) private var palette
    @Environment(\.findRequest) private var findRequest
    @FocusState private var focused: Bool

    package init(_ prompt: String, text: Binding<String>, conditions: Bool = false) {
        self.prompt = prompt
        _text = text
        self.conditions = conditions
    }

    package var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            field
            // How the text was read, once it's more than plain words.
            if let line = QueryExplanation.line(for: text, conditions: conditions) {
                Label {
                    Text(line.text).fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: line.isProblem ? "exclamationmark.triangle.fill" : "line.3.horizontal.decrease")
                        .foregroundStyle(line.isProblem ? palette.warning : .secondary)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("filter.explanation")
            }
        }
    }

    private var field: some View {
        HStack(spacing: DS.Space.xs) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField(prompt, text: $text, prompt: Text(prompt))
                .textFieldStyle(.plain)
                .focused($focused)
                // A dialog closes first; main-pane search clears its query.
                .onExitCommand {
                    if let closeDialog { closeDialog() }
                    else if text.isEmpty { focused = false }
                    else { text = "" }
                }
                .onChange(of: findRequest) { focused = true }
                .accessibilityLabel(prompt)
                .help(conditions ? QueryExplanation.help : "")
            if !text.isEmpty {
                Button {
                    text = ""
                } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary)
                }
                .buttonStyle(.borderless)
                .help("Clear")
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, DS.Space.sm)
        .frame(height: 28)
        .background(palette.field.color, in: .rect(cornerRadius: DS.Radius.control))
        .overlay {
            RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous)
                .strokeBorder(focused ? palette.accentText.color : palette.separator.color, lineWidth: 1)
                .allowsHitTesting(false)
        }
    }
}

/// A reason to set inside another sentence, without the full stop its
/// language ends it with.
package func withoutFullStop(_ reason: String) -> String {
    reason.trimmingCharacters(in: CharacterSet(charactersIn: ".。।"))
}

/// The notice for a move where nothing reached the Trash, with the first
/// reason, so it never reads as "Moved Zero KB".
package func nothingMoved(_ failed: [(path: String, reason: String)]) -> String {
    guard let reason = failed.first.map({ withoutFullStop($0.reason) }) else {
        return String(localized: "Nothing was moved to the Trash.")
    }
    return failed.count == 1
        ? String(localized: "Nothing was moved to the Trash; MyMole couldn't move it: \(reason).")
        : String(localized: "Nothing was moved to the Trash; MyMole couldn't move \(failed.count) items: \(reason).")
}

/// An empty result from a scan that couldn't read everything: nothing was
/// found in what could be read, which isn't the same as nothing being there.
package struct DSIncompleteEmpty: View {
    package let what: String
    package let unreadable: [String]
    package let retry: () -> Void

    package init(what: String, unreadable: [String], retry: @escaping () -> Void) {
        self.what = what
        self.unreadable = unreadable
        self.retry = retry
    }

    package var body: some View {
        ContentUnavailableView {
            Label("No \(what) in What Could Be Read", systemImage: "exclamationmark.triangle")
        } description: {
            Text(Self.explanation(unreadable))
        } actions: {
            Button("Scan Again", action: retry)
        }
    }

    package static func explanation(_ unreadable: [String]) -> String {
        var places = unreadable.prefix(3).map { ($0 as NSString).abbreviatingWithTildeInPath }
        if unreadable.count > 3 { places.append(String(localized: "\(unreadable.count - 3) more")) }
        return String(localized: "MyMole couldn't read \(places.formatted(.list(type: .and))), so this may not be everything. ")
            + String(localized: "Give MyMole Full Disk Access or access to those folders, then scan again.")
    }
}

// MARK: - Find

private struct FindRequestKey: EnvironmentKey {
    static let defaultValue = 0
}

extension EnvironmentValues {
    /// Bumped by ⌘F: the search field of the pane showing takes the focus.
    package var findRequest: Int {
        get { self[FindRequestKey.self] }
        set { self[FindRequestKey.self] = newValue }
    }
}
