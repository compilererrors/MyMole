import AppKit
import StorageCore
import Quartz
import SwiftUI

/// One row of a `FileTable`. Every column is optional; a table shows the
/// columns it was given.
package struct FileRow: Identifiable, Equatable, Sendable {
    /// The item's identity; file rows use their absolute path.
    package let id: String
    package var name: String
    /// nil while the item is still being measured ("Scanning…").
    package var size: Int64?
    /// Of `size`, what could be removed.
    package var freeable: Int64?
    /// Growth since an earlier measurement; negative when it shrank.
    package var change: Int64?
    private var customChangeHelp: String?
    /// The table only asks for this when it configures a visible change cell.
    package var changeHelp: String? {
        get {
            if let customChangeHelp { return customChangeHelp }
            guard let size, let change else { return nil }
            let (before, overflow) = size.subtractingReportingOverflow(change)
            guard !overflow, before >= 0 else { return nil }
            return "\(ByteCountFormatter.string(fromByteCount: before, countStyle: .file)) → \(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))"
        }
        set { customChangeHelp = newValue }
    }
    package var modified: Date?
    package var kind: String?
    package var items: Int?
    package var location: String?
    package var symbol = "doc"
    /// A second line under the name, as Mail shows a message's sender: what
    /// would otherwise need columns of its own in a narrow table.
    package var subtitle: String?
    package var tint: NSColor?
    package var badge: String?
    package var badgeHelp: String?
    // Resolve semantic AppKit colors only when a visible cell reads them.
    private enum BadgeColor: Equatable, Sendable {
        case secondary
        case custom(NSColor)
    }
    private var badgeColor: BadgeColor?
    package mutating func useSecondaryBadgeTint() { badgeColor = .secondary }
    /// Green unless the badge says something else than "fine".
    package var badgeTint: NSColor? {
        get {
            switch badgeColor {
            case .secondary: .secondaryLabelColor
            case .custom(let color): color
            case nil: nil
            }
        }
        set { badgeColor = newValue.map(BadgeColor.custom) }
    }
    package var locked = false
    /// A measured item may still be protected or required in this review.
    package var canChoose = true
    /// Some tools identify an item for removal without reporting its size.
    package var canChooseWithoutSize = false
    package var reviewBeforeChoosing = false
    /// A retained duplicate can still be chosen individually, but bulk choice keeps it.
    /// By default, bulk choice waits for a size. Some tools can identify removable items without one.
    package var bulkCheckable: Bool?
    package var showsChoiceControl = true
    package var choiceHelp: String?
    package var sizePlaceholder: String?
    package var pinned = false

    package init(
        id: String,
        name: String,
        size: Int64? = nil,
        freeable: Int64? = nil,
        change: Int64? = nil,
        changeHelp: String? = nil,
        modified: Date? = nil,
        kind: String? = nil,
        items: Int? = nil,
        location: String? = nil,
        symbol: String = "doc",
        subtitle: String? = nil,
        tint: NSColor? = nil,
        badge: String? = nil,
        badgeHelp: String? = nil,
        badgeTint: NSColor? = nil,
        locked: Bool = false,
        canChoose: Bool = true,
        canChooseWithoutSize: Bool = false,
        reviewBeforeChoosing: Bool = false,
        bulkCheckable: Bool? = nil,
        showsChoiceControl: Bool = true,
        choiceHelp: String? = nil,
        sizePlaceholder: String? = nil,
        pinned: Bool = false
    ) {
        self.id = id
        self.name = name
        self.size = size
        self.freeable = freeable
        self.change = change
        self.customChangeHelp = changeHelp
        self.modified = modified
        self.kind = kind
        self.items = items
        self.location = location
        self.symbol = symbol
        self.subtitle = subtitle
        self.tint = tint
        self.badge = badge
        self.badgeHelp = badgeHelp
        self.badgeColor = badgeTint.map(BadgeColor.custom)
        self.locked = locked
        self.canChoose = canChoose
        self.canChooseWithoutSize = canChooseWithoutSize
        self.reviewBeforeChoosing = reviewBeforeChoosing
        self.bulkCheckable = bulkCheckable
        self.showsChoiceControl = showsChoiceControl
        self.choiceHelp = choiceHelp
        self.sizePlaceholder = sizePlaceholder
        self.pinned = pinned
    }

    package var isChoiceEditable: Bool { canChoose && (size != nil || canChooseWithoutSize) }
}

package enum FileColumn: String, CaseIterable, Sendable {
    case name, size, change, freeable, modified, kind, items, location

    package var title: String {
        switch self {
        case .name: String(localized: "Name")
        case .size: String(localized: "Size")
        case .change: String(localized: "Change")
        case .freeable: String(localized: "Removable")
        case .modified: String(localized: "Modified")
        case .kind: String(localized: "Kind")
        case .items: String(localized: "Items")
        case .location: String(localized: "Location")
        }
    }

    /// Names and places read A→Z first; numbers and dates biggest/newest first.
    package var ascendingFirst: Bool { self == .name || self == .kind || self == .location }

    package var isNumber: Bool { self == .size || self == .change || self == .freeable || self == .items }

    /// Shared by every table and outline, so a column is as wide everywhere.
    package var width: (min: CGFloat, ideal: CGFloat, max: CGFloat) {
        switch self {
        case .name: (120, 200, 32_768)
        case .size: (64, 80, 32_768)
        case .change: (60, 72, 32_768)
        case .freeable: (64, 78, 32_768)
        case .modified: (100, 112, 32_768)
        case .kind: (60, 110, 32_768)
        case .items: (48, 64, 32_768)
        case .location: (120, 260, 32_768)
        }
    }
}

/// An entry of a table's context menu.
package enum TableMenuEntry {
    case action(String, () -> Void)
    /// Opens Quick Look on the rows the menu is for.
    case quickLook
    case divider
    case submenu(String, [TableMenuEntry])
}

/// A one-time menu request; later header clicks keep their native behavior.
package struct FileSortRequest: Equatable {
    /// Set once a table has sorted by it, so a table made later keeps the
    /// order the user has chosen in a header since then.
    @MainActor package final class Use {
        package var done = false
        nonisolated init() {}
    }

    package let id = UUID()
    package let use = Use()
    package let column: FileColumn
    package let ascending: Bool

    package init(column: FileColumn, ascending: Bool) {
        self.column = column
        self.ascending = ascending
    }

    package static func == (a: Self, b: Self) -> Bool { a.id == b.id }
}

/// A virtualized native file table with sortable, resizable columns.
package struct FileTable: NSViewRepresentable {
    /// One immutable order owned by the projected rows. No views, callbacks,
    /// selection or marks survive the table that displayed them.
    @MainActor package final class SortCache {
        fileprivate var prepared: Coordinator.Prepared?
        package nonisolated init() {}

        /// A projection worker can prepare the first order before AppKit
        /// mounts the table. The coordinator still verifies storage and sort.
        package nonisolated init(rows: [FileRow], column: FileColumn, ascending: Bool) {
            prepared = Coordinator.prepare(rows, column: column, ascending: ascending, previousInput: [],
                                           previousRows: [], previousIndex: [:], sameSort: false)
        }

        package func warmVisibleResources() async {
            guard let prepared else { return }
            for row in prepared.rows.prefix(12) {
                guard !Task.isCancelled else { return }
                _ = FileCellResources.symbol(row.symbol)
                _ = FileCellResources.longestPart(of: row.name)
                await Task.yield()
            }
        }
    }

    package static func savedSort(for autosave: String) -> (column: FileColumn, ascending: Bool)? {
        guard let s = UserDefaults.standard.string(forKey: autosave + ".sort") else { return nil }
        let parts = s.split(separator: ":")
        guard parts.count == 2, let column = FileColumn(rawValue: String(parts[0])) else { return nil }
        return (column, parts[1] == "a")
    }

    package var sortCache: SortCache?
    package var rows: [FileRow]
    package var columns: [FileColumn]
    package var hiddenByDefault: Set<FileColumn> = []
    /// Column titles that read better for this table ("Last Active").
    package var titles: [FileColumn: String] = [:]
    /// Remembers column widths, order, visibility and sort.
    package var autosave: String
    package var defaultSort: FileColumn = .size
    package var sortRequest: FileSortRequest?
    @Binding package var selection: Set<String>
    /// Marked paths; nil hides the checkboxes.
    package var marks: Set<String>?
    package var onToggleMark: (String) -> Void = { _ in }
    package var onOpen: ([String]) -> Void = { _ in }
    package var onMark: (([String]) -> Void)?
    /// Explicit add/remove semantics; nil hides the bulk checkbox.
    package var onSetMarks: (([String], Bool) -> Void)?
    package var bulkChoiceHelp: String?
    package var bulkChoicesEnabled = true
    package var onHover: (String?) -> Void = { _ in }
    package var menu: ([String]) -> [TableMenuEntry] = { FileActions.inspectionMenu($0) }
    /// Groups and integration records map their IDs to real files explicitly.
    package var filePaths: ([String]) -> [String] = { FileActions.paths($0) }

    package init(
        rows: [FileRow],
        columns: [FileColumn],
        hiddenByDefault: Set<FileColumn> = [],
        titles: [FileColumn: String] = [:],
        autosave: String,
        defaultSort: FileColumn = .size,
        sortRequest: FileSortRequest? = nil,
        sortCache: SortCache? = nil,
        selection: Binding<Set<String>>,
        marks: Set<String>? = nil,
        onToggleMark: @escaping (String) -> Void = { _ in },
        onOpen: @escaping ([String]) -> Void = { _ in },
        onMark: (([String]) -> Void)? = nil,
        onSetMarks: (([String], Bool) -> Void)? = nil,
        bulkChoiceHelp: String? = nil,
        bulkChoicesEnabled: Bool = true,
        onHover: @escaping (String?) -> Void = { _ in },
        menu: @escaping ([String]) -> [TableMenuEntry] = { FileActions.inspectionMenu($0) },
        filePaths: @escaping ([String]) -> [String] = { FileActions.paths($0) }
    ) {
        self.rows = rows
        self.columns = columns
        self.hiddenByDefault = hiddenByDefault
        self.titles = titles
        self.autosave = autosave
        self.defaultSort = defaultSort
        self.sortRequest = sortRequest
        self.sortCache = sortCache
        _selection = selection
        self.marks = marks
        self.onToggleMark = onToggleMark
        self.onOpen = onOpen
        self.onMark = onMark
        self.onSetMarks = onSetMarks
        self.bulkChoiceHelp = bulkChoiceHelp
        self.bulkChoicesEnabled = bulkChoicesEnabled
        self.onHover = onHover
        self.menu = menu
        self.filePaths = filePaths
    }

    package static var rowHeight: CGFloat { DS.Table.row }

    package func makeCoordinator() -> Coordinator { Coordinator(self) }

    package func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSScrollView, context: Context) -> CGSize? {
        NativeListViewport.size(proposal)
    }

    package func makeNSView(context: Context) -> NSScrollView {
        let table = FileTableView()
        HoverHelpTracker.install(on: table)
        table.coordinator = context.coordinator
        context.coordinator.enabled = context.environment.isEnabled
        table.style = DS.Table.style
        table.configureRows(height: Self.rowHeight)
        table.apply(context.environment.palette, lines: context.environment.tableLines, stripes: true)
        table.allowsMultipleSelection = true
        table.allowsColumnReordering = true
        table.allowsColumnResizing = true
        table.columnAutoresizingStyle = .noColumnAutoresizing
        for c in columns {
            let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(c.rawValue))
            col.title = titles[c] ?? c.title
            col.minWidth = c.width.min
            col.width = c.width.ideal
            col.maxWidth = c.width.max
            col.resizingMask = .userResizingMask
            col.sortDescriptorPrototype = NSSortDescriptor(key: c.rawValue, ascending: c.ascendingFirst)
            if c.isNumber { col.headerCell.alignment = .right }
            // Room for the whole title in any language, with its sort arrow.
            if c != .name { col.width = max(c.width.ideal, ceil(col.headerCell.cellSize.width) + 18) }
            col.isHidden = hiddenByDefault.contains(c)
            table.addTableColumn(col)
        }
        table.persistColumns(as: autosave)
        table.sortDescriptors = [context.coordinator.savedSort ?? NSSortDescriptor(key: defaultSort.rawValue, ascending: defaultSort.ascendingFirst)]
        table.dataSource = context.coordinator
        table.delegate = context.coordinator
        table.target = context.coordinator
        table.doubleAction = #selector(Coordinator.doubleClicked)
        TableChoiceHeader.install(on: table)
        let rowMenu = NSMenu()
        rowMenu.delegate = context.coordinator
        table.menu = rowMenu
        let headerMenu = NSMenu()
        headerMenu.delegate = context.coordinator
        table.headerView?.menu = headerMenu
        context.coordinator.table = table
        context.coordinator.rowMenu = rowMenu
        context.coordinator.headerMenu = headerMenu
        context.coordinator.applySortRequest()

        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        context.coordinator.load(rows, marks: marks, selection: selection)
        table.configureUserColumns(hiddenByDefault: Set(hiddenByDefault.map(\.rawValue)))
        context.coordinator.fitting = table.keepFitting(FileColumn.name.rawValue)
        return scroll
    }

    package static func dismantleNSView(_ scroll: NSScrollView, coordinator: Coordinator) {
        coordinator.stopSorting()
        coordinator.stopPresentation()
        NSTableView.stopFitting(&coordinator.fitting)
    }

    package func updateNSView(_ scroll: NSScrollView, context: Context) {
        let c = context.coordinator
        c.parent = self
        c.enabled = context.environment.isEnabled
        c.applyDensity(context.environment.layoutDensity)
        c.table?.apply(context.environment.palette, lines: context.environment.tableLines, stripes: true)
        c.applySortRequest()
        c.load(rows, marks: marks, selection: selection)
    }

    /// `rows` in the order of a column, ties broken by name, as Finder does.
    /// The column's values are read out once and positions are sorted, so
    /// the rows themselves, which are large, move only once.
    package nonisolated static func sorted(_ rows: [FileRow], by col: FileColumn, ascending asc: Bool) -> [FileRow] {
        // Read out once: a sort compares a row many times, and each read of
        // the large row would copy it.
        let pins = rows.map(\.pinned)
        /// By the column's values alone, then each run of equal values by
        /// name: the same order as one sort with the name as a tie-break, with
        /// the costly name comparisons only where values are equal.
        func order<T: Comparable>(_ keys: [T]) -> [Int] {
            // Value and position side by side, so the sort reads them in place
            // rather than looking each value up; pinned rows are a group of their own.
            var pairs = rows.indices.map { (pinned: pins[$0], key: keys[$0], at: $0) }
            pairs.sort { a, b in
                if a.pinned != b.pinned { return a.pinned }
                return asc ? a.key < b.key : a.key > b.key
            }
            var positions = pairs.map(\.at)
            var start = 0
            while start < pairs.count {
                var end = start + 1
                while end < pairs.count, pairs[end].pinned == pairs[start].pinned, pairs[end].key == pairs[start].key { end += 1 }
                if (2...6).contains(end - start) {
                    // So few comparisons that converting the names first costs more.
                    positions[start..<end].sort { rows[$0].name.localizedStandardCompare(rows[$1].name) == .orderedAscending }
                } else if end - start > 6 {
                    var run = positions[start..<end].map { (name: StandardName(rows[$0].name), at: $0) }
                    run.sort { $0.name.compare($1.name) == .orderedAscending }
                    for (i, row) in run.enumerated() { positions[start + i] = row.at }
                }
                start = end
            }
            return positions
        }
        func byName() -> [Int] {
            let names = rows.map { StandardName($0.name) }
            return rows.indices.sorted { i, j in
                if pins[i] != pins[j] { return pins[i] }
                return names[i].compare(names[j]) == (asc ? .orderedAscending : .orderedDescending)
            }
        }
        let positions: [Int] = switch col {
        case .name: byName()
        case .size: order(rows.map { $0.size ?? -1 })
        case .freeable: order(rows.map { $0.freeable ?? -1 })
        case .change: order(rows.map { $0.change ?? 0 })
        case .modified: order(rows.map { $0.modified ?? .distantPast })
        case .kind: order(rows.map { $0.kind ?? "" })
        case .items: order(rows.map { $0.items ?? -1 })
        case .location: order(StandardName.ranks(rows.map { $0.location ?? "" }) ?? [])
        }
        if positions.indices.allSatisfy({ positions[$0] == $0 }) { return rows }
        return positions.map { rows[$0] }
    }

    // MARK: Coordinator

    @MainActor
    package final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
        package var parent: FileTable
        package var enabled = true {
            didSet {
                if enabled != oldValue, let table { refreshChoices(table) }
            }
        }
        package weak var table: FileTableView?
        package weak var rowMenu: NSMenu?
        package weak var headerMenu: NSMenu?
        package var fitting: [NSObjectProtocol] = []
        private var source: [FileRow] = []
        package private(set) var shown: [FileRow] = []
        private var marks: Set<String>? {
            didSet { listedChoice = choices.availability(marks ?? []) }
        }
        fileprivate struct Prepared: Sendable {
            let source: [FileRow]
            let rows: [FileRow]
            let index: [String: Int]
            let column: FileColumn
            let ascending: Bool
            let sameOrder: Bool
            let changes: TableRowChanges?
            let unchanged: Bool
            let choices: ListedChoices
        }
        package private(set) var sortGeneration = 0
        private var installedGeneration = -1
        private let sorter = OffMain<Prepared?>(nil)
        package private(set) var sortJob: Task<Void, Never>?
        private var appliedSource: [FileRow] = []
        private var appliedColumn: FileColumn?
        private var appliedAscending = false
        private var rowIndex: [String: Int] = [:]
        private var choices = ListedChoices([]) {
            didSet { listedChoice = choices.availability(marks ?? []) }
        }
        private var listedChoice = (state: ListedChoices.State.off, canCheck: false, canUncheck: false)
        private var requestedSelection: Set<String>?
        private var pendingDisplay: (Prepared, Int)?
        private var resume: DispatchWorkItem?
        package private(set) var presentationActive = true
        private weak var observedWindow: NSWindow?
        private var windowObservers: [NSObjectProtocol] = []
        /// Set while the table's selection is changed from code, so it isn't
        /// echoed back into the binding.
        private var syncing = false
        private var density = Density.current

        package init(_ parent: FileTable) { self.parent = parent }

        package func applyDensity(_ value: Density) {
            guard density != value, let table else { return }
            density = value
            let anchor = TableScrollAnchor(table) { self.shown.indices.contains($0) ? self.shown[$0].id : nil }
            table.style = DS.Table.style
            table.configureRows(height: DS.Table.row)
            refreshVisibleCells()
            // The inset style's margins come and go with density: Name gives way again.
            table.fitFlexibleColumn(FileColumn.name.rawValue)
            anchor.restore(in: table) { rowIndex[$0] }
        }

        package func applySortRequest() {
            guard let request = parent.sortRequest, !request.use.done, let table,
                  let column = table.tableColumns.first(where: { $0.identifier.rawValue == request.column.rawValue }) else { return }
            request.use.done = true
            column.isHidden = false
            table.sortDescriptors = [NSSortDescriptor(key: request.column.rawValue, ascending: request.ascending)]
            table.fitFlexibleColumn(FileColumn.name.rawValue)
            table.columnsChanged()
        }

        package var savedSort: NSSortDescriptor? {
            guard let sort = FileTable.savedSort(for: parent.autosave) else { return nil }
            return NSSortDescriptor(key: sort.column.rawValue, ascending: sort.ascending)
        }

        package func load(_ rows: [FileRow], marks: Set<String>?, selection: Set<String>) {
            guard let table else { return }
            let marksChanged = marks != self.marks
            let hadRows = !shown.isEmpty
            if marksChanged { self.marks = marks }
            if !Self.sameStorage(rows, source) && (max(rows.count, source.count) > 512 || rows != source) {
                source = rows
                resort()
            }
            if marksChanged, presentationActive, hadRows { refreshChoices(table) }
            if requestedSelection != selection { select(selection) }
            refreshChoiceHeader()
        }

        private func refreshChoiceHeader() {
            guard let header = table?.headerView as? TableChoiceHeader else { return }
            let state = listedChoice.state
            header.update(state: state, visible: marks != nil && parent.onSetMarks != nil,
                          enabled: canSetListedMarks && (listedChoice.canCheck || listedChoice.canUncheck),
                          help: parent.bulkChoiceHelp,
                          checksOnClick: state != .on && (state != .mixed || !choices.checkable.isEmpty)) { [weak self] in self?.setListedMarks() }
        }

        private var canSetListedMarks: Bool {
            enabled && parent.bulkChoicesEnabled && presentationActive && installedGeneration == sortGeneration
                && sortJob == nil && pendingDisplay == nil
        }

        package func setListedMarks(_ checked: Bool? = nil) {
            guard table != nil, canSetListedMarks, marks != nil, let action = parent.onSetMarks else { return }
            let checked = checked ?? listedChoice.canCheck
            let ids = checked ? choices.checkable : choices.clearable
            if !ids.isEmpty { action(Array(ids), checked) }
        }

        private func refreshChoices(_ table: NSTableView) {
            let col = table.column(withIdentifier: NSUserInterfaceItemIdentifier(FileColumn.name.rawValue))
            guard col >= 0 else { return }
            table.enumerateAvailableRowViews { rowView, row in
                guard row < self.shown.count, let cell = rowView.view(atColumn: col) as? FileNameCell else { return }
                cell.setChoosingEnabled(self.enabled)
                cell.setMarked(self.marks.map { $0.contains(self.shown[row].id) })
            }
        }

        private var selectedIDs: Set<String> {
            guard let table else { return [] }
            return Set(table.selectedRowIndexes.compactMap { $0 < shown.count ? shown[$0].id : nil })
        }

        private func select(_ ids: Set<String>, reveal: Bool = true) {
            guard let table else { return }
            requestedSelection = ids
            // In row order: an index set built in a set's order costs time by the square of a large selection.
            let set = IndexSet(ids.compactMap { rowIndex[$0] }.sorted())
            let wasSyncing = syncing
            syncing = true
            if table.selectedRowIndexes != set { table.selectRowIndexes(set, byExtendingSelection: false) }
            syncing = wasSyncing
            if reveal, let first = set.first, !table.rows(in: table.visibleRect).contains(first) { table.scrollRowToVisible(first) }
        }

        private static func sameStorage(_ rows: [FileRow], _ other: [FileRow]) -> Bool {
            rows.count == other.count && rows.withUnsafeBufferPointer { left in
                other.withUnsafeBufferPointer { left.baseAddress == $0.baseAddress }
            }
        }

        private func resort() {
            let descriptor = table?.sortDescriptors.first
            let column = descriptor.flatMap { $0.key }.flatMap(FileColumn.init) ?? parent.defaultSort
            let ascending = descriptor?.ascending ?? column.ascendingFirst
            sortGeneration += 1
            let generation = sortGeneration
            let input = source, previousInput = appliedSource, previousRows = shown, previousIndex = rowIndex
            let sameSort = column == appliedColumn && ascending == appliedAscending
            sortJob?.cancel()
            if previousRows.isEmpty, let cached = parent.sortCache?.prepared,
               cached.column == column, cached.ascending == ascending, Self.sameStorage(input, cached.source) {
                sortJob = nil
                install(cached, generation: generation)
                return
            }
            if input.count <= 512 {
                sortJob = nil
                install(Timings.measure(.sort, rows: input.count) {
                    Self.prepare(input, column: column, ascending: ascending, previousInput: previousInput,
                                 previousRows: previousRows, previousIndex: previousIndex, sameSort: sameSort)
                }, generation: generation)
                return
            }
            let sorter = sorter
            sortJob = Task { [weak self] in
                await sorter.update(count: input.count, inlineLimit: 512, step: .sort) {
                    Self.prepare(input, column: column, ascending: ascending, previousInput: previousInput,
                                 previousRows: previousRows, previousIndex: previousIndex, sameSort: sameSort)
                }
                guard let self, !Task.isCancelled, generation == self.sortGeneration, let prepared = sorter.value else { return }
                self.sortJob = nil
                self.install(prepared, generation: generation)
            }
            refreshChoiceHeader()
        }

        nonisolated fileprivate static func prepare(_ input: [FileRow], column: FileColumn, ascending: Bool,
                                                previousInput: [FileRow], previousRows: [FileRow], previousIndex: [String: Int], sameSort: Bool) -> Prepared {
            if sameSort, input == previousInput {
                return Prepared(source: input, rows: previousRows, index: previousIndex, column: column,
                                ascending: ascending, sameOrder: true, changes: nil, unchanged: true, choices: ListedChoices(input))
            }
            let sorted = FileTable.sorted(input, by: column, ascending: ascending)
            let sameOrder = sorted.count == previousRows.count && zip(sorted, previousRows).allSatisfy { $0.id == $1.id }
            let index = sameOrder ? previousIndex : Dictionary(sorted.enumerated().map { ($0.element.id, $0.offset) }, uniquingKeysWith: { a, _ in a })
            let changes = sameOrder ? nil : TableRowChanges.between(previousRows.map(\.id), sorted.map(\.id))
            return Prepared(source: input, rows: sorted, index: index, column: column, ascending: ascending, sameOrder: sameOrder, changes: changes, unchanged: false, choices: ListedChoices(input))
        }

        package func stopSorting() {
            sortGeneration += 1
            sortJob?.cancel()
            sortJob = nil
            let previous = RetiredValue(pendingDisplay)
            pendingDisplay = nil
            previous.releaseLater()
        }

        private func install(_ prepared: Prepared, generation: Int) {
            guard generation == sortGeneration, let table else { return }
            guard presentationActive else {
                let previous = RetiredValue(pendingDisplay)
                pendingDisplay = (prepared, generation)
                previous.releaseLater()
                return
            }
            // A new table always needs a full install, never the old table's diff.
            if let cache = parent.sortCache, !prepared.rows.isEmpty {
                cache.prepared = Prepared(source: prepared.source, rows: prepared.rows, index: prepared.index,
                                          column: prepared.column, ascending: prepared.ascending,
                                          sameOrder: false, changes: nil, unchanged: false, choices: prepared.choices)
            }
            let anchor = TableScrollAnchor(table) { self.shown.indices.contains($0) ? self.shown[$0].id : nil }
            let previous = RetiredValue((shown, appliedSource, rowIndex, choices))
            shown = prepared.rows
            appliedSource = prepared.source
            rowIndex = prepared.index
            appliedColumn = prepared.column
            appliedAscending = prepared.ascending
            choices = prepared.choices
            installedGeneration = generation
            previous.releaseLater()
            refreshChoiceHeader()
            guard !prepared.unchanged else { return }
            if prepared.sameOrder {
                Timings.measure(.refresh, rows: prepared.rows.count) { refreshVisibleCells() }
            } else {
                Timings.measure(.reload, rows: prepared.rows.count) {
                    syncing = true
                    table.withoutRowAnimation {
                        if let changes = prepared.changes {
                            table.beginUpdates()
                            table.removeRows(at: changes.removed, withAnimation: [])
                            table.insertRows(at: changes.inserted, withAnimation: [])
                            table.endUpdates()
                            // Surviving views may have changed contents.
                            refreshVisibleCells()
                        } else {
                            // A full reload asks the delegate for configured cells.
                            table.reloadData()
                        }
                        select(parent.selection, reveal: false)
                        anchor.restore(in: table) { rowIndex[$0] }
                    }
                    syncing = false
                }
            }
            if QLPreviewPanel.sharedPreviewPanelExists() && QLPreviewPanel.shared().isVisible { QLPreviewPanel.shared().reloadData() }
        }

        /// Update existing cells in place. Recreating visible views on each
        /// measurement flashes selection chrome and interrupts pointer tracking.
        package func refreshVisibleCells() {
            guard let table else { return }
            table.enumerateAvailableRowViews { rowView, row in
                guard self.shown.indices.contains(row) else { return }
                let value = self.shown[row]
                for (index, column) in table.tableColumns.enumerated() where !column.isHidden {
                    guard let field = FileColumn(rawValue: column.identifier.rawValue) else { continue }
                    if let cell = rowView.view(atColumn: index) as? FileNameCell {
                        self.configure(cell, for: value)
                    } else if let cell = rowView.view(atColumn: index) as? FileTextCell { cell.configure(value, column: field) }
                }
            }
        }

        package func bindWindow(_ window: NSWindow?) {
            if let window, observedWindow === window { return }
            for token in windowObservers { NotificationCenter.default.removeObserver(token) }
            windowObservers = []
            observedWindow = window
            guard let window else { setPresentationActive(false); return }
            for name in [NSWindow.didMiniaturizeNotification, NSWindow.didDeminiaturizeNotification, NSWindow.didChangeOcclusionStateNotification, NSWindow.didBecomeKeyNotification] {
                windowObservers.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.updateVisibility() }
                })
            }
            updateVisibility()
        }

        private func updateVisibility() {
            guard let window = observedWindow else { return }
            setPresentationActive(window.isVisible && !window.isMiniaturized && window.occlusionState.contains(.visible))
        }

        package func setPresentationActive(_ active: Bool) {
            guard presentationActive != active else { return }
            presentationActive = active
            resume?.cancel()
            guard active else {
                refreshChoiceHeader()
                return
            }
            // Preserve the last displayed rows for window restoration. Apply a
            // single latest snapshot on the next main-queue turn.
            let item = DispatchWorkItem { [weak self] in
                guard let self, self.presentationActive else { return }
                if let (prepared, generation) = self.pendingDisplay {
                    self.pendingDisplay = nil
                    self.install(prepared, generation: generation)
                }
                // A newer result may already be in place, which leaves `install` nothing to do.
                self.refreshChoiceHeader()
                if let table = self.table { self.refreshChoices(table) }
            }
            resume = item
            DispatchQueue.main.async(execute: item)
        }

        package func stopPresentation() {
            resume?.cancel()
            for token in windowObservers { NotificationCenter.default.removeObserver(token) }
            windowObservers = []
            observedWindow = nil
            presentationActive = false
        }

        // Rows the menu or a key acts on: the selection, or the clicked row
        // when it's outside the selection (as in Finder).
        package func targetIDs(clicked: Int) -> [String] {
            guard let table else { return [] }
            if clicked >= 0, clicked < shown.count, !table.selectedRowIndexes.contains(clicked) { return [shown[clicked].id] }
            return table.selectedRowIndexes.compactMap { $0 < shown.count ? shown[$0].id : nil }
        }

        package var selectedPaths: [String] { FileActions.paths(parent.filePaths(targetIDs(clicked: -1))) }
        package var previewURLs: [URL] { selectedPaths.map { URL(fileURLWithPath: $0) } }

        // MARK: Data source and delegate

        package func numberOfRows(in tableView: NSTableView) -> Int { shown.count }

        private func configure(_ cell: FileNameCell, for row: FileRow) {
            cell.configure(row, marked: marks.map { $0.contains(row.id) }, dimUnmeasured: parent.columns.contains(.size)) { [weak self] in
                guard let self, enabled else { return }
                parent.onToggleMark(row.id)
                // AppKit has already flipped the box; a refused choice
                // changes no marks, so nothing else would flip it back.
                DispatchQueue.main.async { [weak self] in
                    if let self, let table = self.table { self.refreshChoices(table) }
                }
            }
            cell.setChoosingEnabled(enabled)
        }

        package func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard let id = tableColumn?.identifier, let col = FileColumn(rawValue: id.rawValue), row < shown.count else { return nil }
            let r = shown[row]
            if col == .name {
                let cell = tableView.makeView(withIdentifier: id, owner: nil) as? FileNameCell ?? FileNameCell(identifier: id)
                configure(cell, for: r)
                return cell
            }
            let cell = tableView.makeView(withIdentifier: id, owner: nil) as? FileTextCell ?? FileTextCell(identifier: id)
            cell.configure(r, column: col)
            return cell
        }

        package func tableView(_ tableView: NSTableView, sizeToFitWidthOfColumn column: Int) -> CGFloat {
            tableView.visibleContentWidth(of: column)
        }

        package func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
            LinedRowView.make(in: tableView)
        }

        package func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
            if let d = tableView.sortDescriptors.first, let key = d.key {
                UserDefaults.standard.set("\(key):\(d.ascending ? "a" : "d")", forKey: parent.autosave + ".sort")
            }
            resort()
        }

        package func tableViewSelectionDidChange(_ notification: Notification) {
            guard !syncing else { return }
            let ids = selectedIDs
            requestedSelection = ids
            if ids != parent.selection { parent.selection = ids }
            if QLPreviewPanel.sharedPreviewPanelExists() && QLPreviewPanel.shared().isVisible {
                QLPreviewPanel.shared().reloadData()
            }
        }

        package func tableView(_ tableView: NSTableView, typeSelectStringFor tableColumn: NSTableColumn?, row: Int) -> String? {
            tableColumn?.identifier.rawValue == FileColumn.name.rawValue && row < shown.count ? shown[row].name : nil
        }

        @objc package func doubleClicked() {
            guard let table, table.clickedRow >= 0 else { return }
            open(clicked: table.clickedRow)
        }

        package func open(clicked: Int = -1) { let ids = targetIDs(clicked: clicked); if !ids.isEmpty { parent.onOpen(ids) } }
        package func mark() {
            let ids = targetIDs(clicked: -1)
            guard enabled, !ids.isEmpty else { return }
            if let action = parent.onMark {
                action(ids)
                return
            }
            guard canSetListedMarks, let marks, let action = parent.onSetMarks else { return }
            let editable = ids.compactMap { rowIndex[$0].map { shown[$0] } }.filter(\.isChoiceEditable)
            let unchosen = editable.filter { !$0.reviewBeforeChoosing && !marks.contains($0.id) }.map(\.id)
            if !unchosen.isEmpty {
                action(unchosen, true)
            } else {
                let chosen = editable.map(\.id).filter { marks.contains($0) }
                if !chosen.isEmpty { action(chosen, false) }
            }
        }
        package func hover(row: Int) { parent.onHover(row >= 0 && row < shown.count ? shown[row].id : nil) }

        // MARK: Menus

        package func menuNeedsUpdate(_ menu: NSMenu) {
            Timings.measure(.menu) { updateMenu(menu) }
        }

        private func updateMenu(_ menu: NSMenu) {
            menu.removeAllItems()
            guard let table else { return }
            if menu === headerMenu {
                table.populateColumnHeader(menu)
                return
            }
            let ids = targetIDs(clicked: table.clickedRow)
            if !ids.isEmpty { add(parent.menu(ids), to: menu) }
            addListedChoices(to: menu)
            table.addColumnSubmenu(to: menu)
        }

        package func keyboardMenu() -> NSMenu {
            let menu = NSMenu()
            add(parent.menu(targetIDs(clicked: -1)), to: menu, clickedRow: -1)
            addListedChoices(to: menu)
            table?.addColumnSubmenu(to: menu)
            return menu
        }

        /// A tracked menu can outlive a sort. Resolve its original identities,
        /// never a saved row number that now belongs to a different file.
        package func selectForPreview(_ ids: Set<String>) -> Bool {
            let current = Set(ids.filter { rowIndex[$0] != nil })
            guard !current.isEmpty else { return false }
            parent.selection = current
            select(current, reveal: false)
            return true
        }

        private func addListedChoices(to menu: NSMenu) {
            guard canSetListedMarks, marks != nil, parent.onSetMarks != nil else { return }
            let (_, canCheck, canUncheck) = listedChoice
            guard canCheck || canUncheck else { return }
            if !menu.items.isEmpty { menu.addItem(.separator()) }
            if canCheck { menu.addItem(ClosureMenuItem(String(localized: "Check All Listed")) { [weak self] in self?.setListedMarks(true) }) }
            if canUncheck { menu.addItem(ClosureMenuItem(String(localized: "Uncheck All Listed")) { [weak self] in self?.setListedMarks(false) }) }
        }

        private func add(_ entries: [TableMenuEntry], to menu: NSMenu, clickedRow: Int? = nil) {
            for e in entries {
                switch e {
                case .action(let title, let run): menu.addItem(ClosureMenuItem(title, run))
                case .quickLook:
                    let ids = Set(targetIDs(clicked: clickedRow ?? table?.clickedRow ?? -1))
                    menu.addItem(ClosureMenuItem(String(localized: "Quick Look")) { [weak self] in
                        guard let self, let table, selectForPreview(ids) else { return }
                        table.togglePreview()
                    })
                case .divider:
                    if let last = menu.items.last, !last.isSeparatorItem { menu.addItem(.separator()) }
                case .submenu(let title, let children):
                    let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                    let sub = NSMenu(title: title)
                    add(children, to: sub, clickedRow: clickedRow)
                    item.submenu = sub
                    menu.addItem(item)
                }
            }
            if let last = menu.items.last, last.isSeparatorItem { menu.removeItem(last) }
        }
    }
}

/// The table view itself: keys, hover, Quick Look.
package final class FileTableView: NSTableView, LinedTable, UserColumnTable {
    package var lineGeometry: LineGeometry?

    package override func viewWillDraw() {
        prepareRowLines()
        super.viewWillDraw()
    }

    package var defaultHiddenColumns = Set<String>()
    package var columnViewport: ColumnViewport?
    package var sizeOutOfView = false
    package weak var coordinator: FileTable.Coordinator?
    package var lines = TableLines.none
    package var lineColor = NSColor.separatorColor
    private var tracking: NSTrackingArea?

    package override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        coordinator?.bindWindow(window)
    }

    package override func drawBackground(inClipRect clipRect: NSRect) {
        super.drawBackground(inClipRect: clipRect)
        drawColumnLinesAboveRows(in: clipRect)
    }

    package override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        guard hit != nil, let superview else { return hit }
        if let event = window?.currentEvent,
           event.type == .rightMouseDown || (event.type == .leftMouseDown && event.modifierFlags.contains(.control)) {
            return hit
        }
        let location = convert(point, from: superview)
        guard visibleRect.contains(location) else { return hit }
        let column = column(at: location)
        guard column >= 0, tableColumns[column].identifier.rawValue == FileColumn.name.rawValue else { return hit }
        let row = row(at: location)
        guard row >= 0, let cell = view(atColumn: column, row: row, makeIfNecessary: false) as? FileNameCell else { return hit }
        // AppKit can route the first click through the table for row selection.
        // An enabled checkbox handles its own click even on an unselected row.
        return cell.choosingControl(at: cell.convert(location, from: self)) ?? hit
    }

    package override func keyDown(with event: NSEvent) {
        if handleFileKey(event) { return }
        let plain = event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty
        switch event.keyCode {
        case 49 where plain:  // Space
            togglePreview()
        case 36, 76:  // Return, Enter
            guard plain else { super.keyDown(with: event); return }
            coordinator?.open()
        case 51 where event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting(.command).isEmpty:  // ⌫, ⌘⌫
            coordinator?.mark()
        default:
            super.keyDown(with: event)
        }
    }

    package override func performKeyEquivalent(with event: NSEvent) -> Bool {
        handleFileKey(event) || super.performKeyEquivalent(with: event)
    }

    private func handleFileKey(_ event: NSEvent) -> Bool {
        guard window?.firstResponder === self, let action = FileKeyboard.action(event) else { return false }
        switch action {
        case .menu: if let menu = coordinator?.keyboardMenu() { showKeyboardMenu(menu) }
        case .copyAbsolutePath: FileActions.copy(coordinator?.selectedPaths ?? [], as: .absolutePath)
        }
        return true
    }

    package func togglePreview() {
        let panel = QLPreviewPanel.shared()!
        if QLPreviewPanel.sharedPreviewPanelExists() && panel.isVisible {
            panel.orderOut(nil)
        } else if !(coordinator?.previewURLs.isEmpty ?? true) {
            panel.makeKeyAndOrderFront(nil)
        }
    }

    package override func updateTrackingAreas() {
        super.updateTrackingAreas()
        guard tracking == nil else { return }
        let t = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self)
        addTrackingArea(t)
        tracking = t
    }

    package override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        coordinator?.hover(row: row(at: convert(event.locationInWindow, from: nil)))
    }

    package override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        coordinator?.hover(row: -1)
    }

    package override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { true }

    // Quick Look declares these without an actor, but always calls them on
    // the main thread, where the panel's data source is set.
    package override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated { panel.dataSource = self }
    }

    package override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated { panel.dataSource = nil }
    }
}

extension FileTableView: @preconcurrency QLPreviewPanelDataSource {
    package func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int { coordinator?.previewURLs.count ?? 0 }

    package func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        guard let urls = coordinator?.previewURLs, index < urls.count else { return nil }
        return urls[index] as NSURL
    }
}

// MARK: - Cells (laid out by hand: cheap, and exact at a fixed row height)

@MainActor package enum FileCellResources {
    package static let byteCount: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter
    }()
    private static let widths: NSCache<NSString, NSNumber> = {
        let cache = NSCache<NSString, NSNumber>()
        cache.countLimit = 512
        return cache
    }()
    /// The padlock of a folder that couldn't be read, loaded once for every
    /// cell: a symbol looked up for each new cell slowed a list's first rows.
    package static let lock = NSImage(systemSymbolName: "lock.fill", accessibilityDescription: String(localized: "Unreadable"))
    private static let symbols: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 64
        return cache
    }()

    /// Set from Settings → Responsiveness; NSCache also lets go under memory pressure.
    package static func setLimits(textWidths: Int, symbols: Int) {
        widths.countLimit = textWidths
        self.symbols.countLimit = symbols
    }

    fileprivate static func longestPart(of name: String) -> CGFloat {
        name.split(whereSeparator: { " /-_.".contains($0) })
            .map { namePartWidth(String($0)) }.max() ?? 0
    }

    package static func namePartWidth(_ text: String) -> CGFloat {
        if let width = widths.object(forKey: text as NSString) { return CGFloat(width.doubleValue) }
        let width = (text as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 13)]).width
        widths.setObject(NSNumber(value: Double(width)), forKey: text as NSString)
        return width
    }

    package static func symbol(_ name: String) -> NSImage? {
        if let image = symbols.object(forKey: name as NSString) { return image }
        guard let image = NSImage(systemSymbolName: name, accessibilityDescription: nil) else { return nil }
        symbols.setObject(image, forKey: name as NSString)
        return image
    }
}

package final class FileNameCell: NSTableCellView, ColumnWidthProviding {
    private var check: NSButton?
    private var choosingEnabled = true
    private let icon = NSImageView()
    private let label = NSTextField(wrappingLabelWithString: "")
    // Most rows use only the name. Keep optional controls once a row
    // needs them, including when a column resize reveals the size.
    private var sub: NSTextField?
    private var badge: NSTextField?
    private var lock: NSImageView?
    private var showsCheck = false
    private var name = ""
    private var wrappedName = ""
    private var longestNamePart: CGFloat?
    private var nameWidth: CGFloat = 0
    private var subtitleWidth: CGFloat = 0
    private var subtitle: String?
    private var sizeBytes: Int64?
    /// The table's Size column is out of view, so the size leads the second line.
    package var sizeInSubtitle = false {
        didSet { if sizeInSubtitle != oldValue { showSubtitle() } }
    }
    private var badgeWidth: CGFloat = 0
    private var wrapsName: Bool?
    private var measuredTextSize: NSSize?
    private var measuredTextHeight: CGFloat = 0
    private var onToggle: () -> Void = {}
    private var normalBadgeTint = NSColor.systemGreen
    private var choiceIsEditable = true
    private var choiceHelp: String?
    private var showsChoiceControl = true
    private var reviewBeforeChoosing = false
    private var markedState: NSControl.StateValue = .off

    package override var backgroundStyle: NSView.BackgroundStyle {
        didSet { updateBadgeColors() }
    }

    package init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier
        icon.imageScaling = .scaleProportionallyDown
        label.font = .systemFont(ofSize: 13)
        label.maximumNumberOfLines = 2
        label.lineBreakMode = .byWordWrapping
        label.cell?.truncatesLastVisibleLine = true
        label.isSelectable = false
        addSubview(icon)
        addSubview(label)
    }

    private func badgeField() -> NSTextField {
        if let badge { return badge }
        let field = NSTextField(labelWithString: "")
        field.font = .systemFont(ofSize: 10, weight: .semibold)
        field.alignment = .center
        field.wantsLayer = true
        field.layer?.cornerRadius = 4
        addSubview(field)
        badge = field
        return field
    }

    package required init?(coder: NSCoder) { fatalError() }

    package func configure(_ r: FileRow, marked: Bool?, dimUnmeasured: Bool = true, onToggle: @escaping () -> Void) {
        reviewBeforeChoosing = r.reviewBeforeChoosing
        choiceIsEditable = r.isChoiceEditable
        choiceHelp = r.choiceHelp
        showsChoiceControl = r.showsChoiceControl
        choosingEnabled = true
        self.onToggle = onToggle
        icon.image = FileCellResources.symbol(r.symbol)
        icon.contentTintColor = r.tint ?? .secondaryLabelColor
        if name != r.name {
            name = r.name
            wrappedName = Breakable.text(name)
            let attributes: [NSAttributedString.Key: Any] = [.font: label.font as Any]
            nameWidth = (name as NSString).size(withAttributes: attributes).width
            longestNamePart = nil
            wrapsName = nil
        }
        setMarked(marked)
        subtitle = r.subtitle
        sizeBytes = r.size
        showSubtitle()
        measuredTextSize = nil
        label.textColor = dimUnmeasured && r.size == nil && !r.canChooseWithoutSize ? .secondaryLabelColor : .labelColor
        label.hoverHelp = r.name
        if let text = r.badge {
            let badge = badgeField()
            badge.isHidden = false
            if badge.stringValue != text {
                badge.stringValue = text
                badgeWidth = badge.intrinsicContentSize.width
            }
            normalBadgeTint = r.badgeTint ?? .systemGreen
            updateBadgeColors()
            badge.hoverHelp = r.badgeHelp ?? text
        } else {
            badge?.isHidden = true
            badge?.hoverHelp = nil
        }
        if r.locked, lock == nil {
            let image = NSImageView()
            image.image = FileCellResources.lock
            image.contentTintColor = .systemOrange
            addSubview(image)
            lock = image
        }
        lock?.isHidden = !r.locked
        lock?.hoverHelp = r.locked ? String(localized: "MyMole couldn't read inside this folder") : nil
        needsLayout = true
    }

    private func showSubtitle() {
        let size = sizeInSubtitle ? sizeBytes.map { FileCellResources.byteCount.string(fromByteCount: $0) } : nil
        let line = size.map { size in subtitle.map { String(localized: "\(size) · \($0)") } ?? size } ?? subtitle
        if line != nil, sub == nil {
            let field = NSTextField(labelWithString: "")
            field.font = .systemFont(ofSize: 11)
            field.textColor = .secondaryLabelColor
            field.lineBreakMode = .byTruncatingTail
            field.isSelectable = false
            addSubview(field)
            sub = field
        }
        if let sub, sub.stringValue != (line ?? "") {
            sub.stringValue = line ?? ""
            subtitleWidth = line.map { ($0 as NSString).size(withAttributes: [.font: sub.font as Any]).width } ?? 0
        }
        sub?.hoverHelp = line
        hoverHelp = line.map { name + "\n" + $0 } ?? name
        sub?.isHidden = line == nil
        setNameWrapping(line == nil && (wrapsName ?? true))
        measuredTextSize = nil
        needsLayout = true
    }

    package override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        sizeInSubtitle = (enclosingTable as? any UserColumnTable)?.sizeOutOfView ?? false
    }

    private var enclosingTable: NSTableView? {
        var view = superview
        while let v = view, !(v is NSTableView) { view = v.superview }
        return view as? NSTableView
    }

    package var preferredColumnWidth: CGFloat {
        let text = max(nameWidth, subtitleWidth)
        let trailing = (badge?.isHidden == false ? badgeWidth + 16 : 0) + (lock?.isHidden == false ? 18 : 0)
        return ceil(text + DS.Table.cellInset + DS.Table.iconStep + (showsCheck ? DS.Table.tickStep : 0) + trailing + 16)
    }

    private func updateBadgeColors() {
        guard let badge, !badge.isHidden else { return }
        let color: NSColor = backgroundStyle == .emphasized ? .selectedControlTextColor : normalBadgeTint
        badge.textColor = color
        badge.layer?.backgroundColor = color.withAlphaComponent(0.15).cgColor
    }

    package override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateBadgeColors()
    }

    @objc private func toggled() {
        guard let check, !check.isHidden, check.isEnabled else { return }
        if reviewBeforeChoosing { check.state = markedState }
        onToggle()
    }

    package func setMarked(_ marked: Bool?) {
        let visible = marked != nil
        if showsCheck != visible {
            showsCheck = visible
            needsLayout = true
        }
        // A read-only list never needs a checkbox or its key-view entry.
        // A later live result can enable choices without replacing the row.
        if visible, check == nil {
            let button = NSButton(checkboxWithTitle: "", target: self, action: #selector(toggled))
            addSubview(button, positioned: .below, relativeTo: icon)
            check = button
        }
        guard let check else { return }
        check.isHidden = !visible || !showsChoiceControl
        check.isEnabled = visible && choiceIsEditable && choosingEnabled
        if visible {
            check.setAccessibilityLabel(String(localized: "Choose \(name) for removal"))
            check.hoverHelp = choiceHelp ?? String(localized: "Choose for removal. ⌫ chooses or unchooses the selected rows.")
        } else {
            check.hoverHelp = nil
            check.setAccessibilityLabel(nil)
        }
        let state: NSControl.StateValue = marked == true ? .on : .off
        markedState = state
        if check.state != state { check.state = state }
    }

    package func setChoosingEnabled(_ enabled: Bool, help: String? = nil) {
        choosingEnabled = enabled
        guard let check else { return }
        let isEnabled = enabled && choiceIsEditable && showsCheck
        if check.isEnabled != isEnabled { check.isEnabled = isEnabled }
        if let help { check.hoverHelp = help }
    }

    package func choosingControl(at point: NSPoint) -> NSButton? {
        guard let check, check.isEnabled, !check.isHidden, check.frame.contains(point) else { return nil }
        return check
    }

    package override func layout() {
        super.layout()
        let h = bounds.height
        var x: CGFloat = DS.Table.cellInset
        if showsCheck {
            check?.frame = NSRect(x: x, y: (h - 18) / 2, width: 18, height: 18)
            x += DS.Table.tickStep
        }
        icon.frame = NSRect(x: x, y: (h - 16) / 2, width: 16, height: 16)
        x += DS.Table.iconStep
        var right = bounds.width - 2
        if let lock, !lock.isHidden {
            lock.frame = NSRect(x: right - 12, y: (h - 12) / 2, width: 12, height: 12)
            right -= 18
        }
        if let badge, !badge.isHidden {
            let w = badgeWidth + 10
            // The name comes first: the badge only shows where both fit.
            if right - w - 6 - x >= min(nameWidth, 120) {
                badge.frame = NSRect(x: right - w, y: (h - 16) / 2, width: w, height: 16)
                right -= w + 6
            } else {
                badge.frame = .zero
            }
        }
        let width = max(10, right - x)
        if let sub, !sub.isHidden {
            // Name and second line, one line each.
            setNameWrapping(false)
            let gap: CGFloat = 1
            label.frame = NSRect(x: x, y: h / 2 + gap - 1, width: width, height: 17)
            sub.frame = NSRect(x: x, y: h / 2 - 14 - gap, width: width, height: 14)
            return
        }
        // Wraps between a name's parts; a part too long for the column is
        // shortened in the middle, as Finder does, rather than broken.
        // A little room to spare: the field's own insets take some of it.
        let available = width - 6
        if nameWidth > available, longestNamePart == nil {
            longestNamePart = FileCellResources.longestPart(of: name)
        }
        setNameWrapping(nameWidth <= available || (longestNamePart ?? 0) <= available)
        // Once the whole name fits, increasing the available width cannot
        // change its height. Keep the text measurement across those frames.
        let textSize = NSSize(width: min(width, ceil(nameWidth) + 8), height: h)
        if measuredTextSize != textSize {
            let fit = label.cell?.cellSize(forBounds: NSRect(origin: .zero, size: textSize)) ?? .zero
            measuredTextHeight = min(ceil(fit.height), h)
            measuredTextSize = textSize
        }
        let lh = measuredTextHeight
        label.frame = NSRect(x: x, y: (h - lh) / 2, width: width, height: lh)
    }

    private func setNameWrapping(_ wraps: Bool) {
        guard wrapsName != wraps else { return }
        wrapsName = wraps
        label.maximumNumberOfLines = wraps ? 2 : 1
        label.lineBreakMode = wraps ? .byWordWrapping : .byTruncatingMiddle
        label.stringValue = wraps ? wrappedName : name
        measuredTextSize = nil
    }
}

/// A metadata column is a single, read-only native label. Avoid a wrapper
/// view, its layout pass and another node in each row's key-view loop.
package final class FileTextCell: NSTextField, ColumnWidthProviding {
    private var field: FileColumn?
    private var measuredTextSize: NSSize?
    private var measuredTextHeight: CGFloat = 0

    package init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier
        isEditable = false
        isSelectable = false
        isBordered = false
        drawsBackground = false
        focusRingType = .none
        lineBreakMode = .byWordWrapping
        cell?.truncatesLastVisibleLine = true
    }

    package required init?(coder: NSCoder) { fatalError() }

    package func configure(_ r: FileRow, column: FileColumn) {
        if field != column {
            field = column
            alignment = column.isNumber ? .right : .left
            maximumNumberOfLines = column == .location ? 2 : 1
            font = column == .size || column == .freeable || column == .change ? .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
                : column == .items ? .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
                : .systemFont(ofSize: column == .location ? 11 : 12)
        }
        var color = NSColor.secondaryLabelColor
        var help: String?
        switch column {
        case .size:
            stringValue = r.size.map { FileCellResources.byteCount.string(fromByteCount: $0) } ?? r.sizePlaceholder ?? String(localized: "Scanning…")
            color = r.size == nil ? .tertiaryLabelColor : .labelColor
        case .freeable:
            stringValue = r.freeable.map { $0 > 0 ? FileCellResources.byteCount.string(fromByteCount: $0) : "—" } ?? ""
            color = (r.freeable ?? 0) > 0 ? .systemGreen : .tertiaryLabelColor
        case .modified:
            stringValue = r.modified?.listText ?? "—"
            help = r.modified.map { $0.formatted(date: .complete, time: .shortened) }
        case .change:
            if let c = r.change, c != 0 {
                stringValue = (c > 0 ? "+" : "−") + FileCellResources.byteCount.string(fromByteCount: abs(c))
                color = c > 0 ? .systemOrange : .systemGreen
            } else {
                stringValue = ""
            }
            help = r.changeHelp
        case .kind: stringValue = r.kind ?? ""
        case .items: stringValue = r.items?.formatted() ?? ""
        case .location:
            stringValue = r.location.map(Breakable.path) ?? ""
            help = r.location
        case .name: stringValue = ""
        }
        if textColor != color { textColor = color }
        hoverHelp = help ?? (stringValue.isEmpty ? nil : stringValue)
        measuredTextSize = nil
        needsDisplay = true
    }

    package var preferredColumnWidth: CGFloat {
        ceil((stringValue as NSString).size(withAttributes: [.font: font as Any]).width + 16)
    }

    // A table gives its field the whole row. Draw the native text cell
    // centred in that space without moving or resizing the row's view.
    package var textBounds: NSRect {
        let h = bounds.height
        let singleLine = maximumNumberOfLines == 1
        let textSize = NSSize(width: singleLine ? 0 : bounds.width, height: h)
        if measuredTextSize != textSize {
            let fit = singleLine ? cell?.cellSize : cell?.cellSize(forBounds: bounds)
            measuredTextHeight = min(ceil(fit?.height ?? 0), h)
            measuredTextSize = textSize
        }
        let lh = measuredTextHeight
        return NSRect(x: bounds.minX, y: bounds.midY - lh / 2, width: bounds.width, height: lh)
    }

    package override func draw(_ dirtyRect: NSRect) {
        cell?.draw(withFrame: textBounds, in: self)
    }
}

extension NSTableView {
    /// Draws again the rows that have cells: those on screen and the few
    /// AppKit prepared just past its edges, which would otherwise show what
    /// they showed before when scrolled in.
    package func reloadRowsWithViews(columns: IndexSet? = nil) {
        var rows = IndexSet()
        enumerateAvailableRowViews { _, row in if row >= 0 { rows.insert(row) } }
        guard !rows.isEmpty else { return }
        reloadData(forRowIndexes: rows, columnIndexes: columns ?? IndexSet(integersIn: 0..<numberOfColumns))
    }
}

/// A menu item that runs a closure.
package final class ClosureMenuItem: NSMenuItem {
    private let run: () -> Void

    package init(_ title: String, _ run: @escaping () -> Void) {
        self.run = run
        super.init(title: title, action: #selector(fire), keyEquivalent: "")
        target = self
    }

    package required init(coder: NSCoder) { fatalError() }

    @objc private func fire() { run() }
}
