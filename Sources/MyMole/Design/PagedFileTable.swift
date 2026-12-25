import AppKit
import StorageCore
import SwiftUI

/// The file table for a result kept on disk (`SpillTable`), used once a
/// result is past its memory budget. Only the order of the rows is in
/// memory, four bytes each; a row is read from disk as it scrolls into
/// view. Sorting and filtering run off the main thread against the table
/// and replace the order once done; a newer request supersedes an older one,
/// so a stale order is never shown. Cells, rows, lines and menus are
/// `FileTable`'s own.
package struct PagedFileTable: NSViewRepresentable {
    package let table: SpillTable
    package var columns: [FileColumn]
    package var hiddenByDefault: Set<FileColumn> = []
    package var autosave: String
    /// What the rows are filtered with; a change orders the table again.
    package var filterKey: AnyHashable
    package var keep: @Sendable (SpillTable.Row) -> Bool
    package var sortRequest: FileSortRequest?
    @Binding package var selection: Set<String>
    /// Marked paths; nil hides the checkboxes.
    package var marks: Set<String>?
    package var onToggleMark: (SpillTable.Row) -> Void = { _ in }
    package var onOpen: ([String]) -> Void = { _ in }
    package var menu: ([String]) -> [TableMenuEntry] = { FileActions.inspectionMenu($0) }
    /// The rows shown now, in order, once an ordering is done.
    package var onOrdered: ([UInt32]) -> Void = { _ in }
    package var onReadFailure: () -> Void

    package init(
        table: SpillTable,
        columns: [FileColumn],
        hiddenByDefault: Set<FileColumn> = [],
        autosave: String,
        filterKey: AnyHashable,
        keep: @escaping @Sendable (SpillTable.Row) -> Bool,
        sortRequest: FileSortRequest? = nil,
        selection: Binding<Set<String>>,
        marks: Set<String>? = nil,
        onToggleMark: @escaping (SpillTable.Row) -> Void = { _ in },
        onOpen: @escaping ([String]) -> Void = { _ in },
        menu: @escaping ([String]) -> [TableMenuEntry] = { FileActions.inspectionMenu($0) },
        onOrdered: @escaping ([UInt32]) -> Void = { _ in },
        onReadFailure: @escaping () -> Void = {}
    ) {
        self.table = table
        self.columns = columns
        self.hiddenByDefault = hiddenByDefault
        self.autosave = autosave
        self.filterKey = filterKey
        self.keep = keep
        self.sortRequest = sortRequest
        _selection = selection
        self.marks = marks
        self.onToggleMark = onToggleMark
        self.onOpen = onOpen
        self.menu = menu
        self.onOrdered = onOrdered
        self.onReadFailure = onReadFailure
    }

    package func makeCoordinator() -> Coordinator { Coordinator(self) }

    package func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSScrollView, context: Context) -> CGSize? {
        NativeListViewport.size(proposal)
    }

    package func makeNSView(context: Context) -> NSScrollView {
        let view = NSTableView()
        HoverHelpTracker.install(on: view)
        view.style = DS.Table.style
        view.configureRows(height: DS.Table.row)
        view.apply(context.environment.palette, lines: context.environment.tableLines, stripes: true)
        view.allowsMultipleSelection = true
        view.allowsColumnReordering = true
        view.allowsColumnResizing = true
        view.columnAutoresizingStyle = .noColumnAutoresizing
        for c in columns {
            let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(c.rawValue))
            col.title = c.title
            col.sortDescriptorPrototype = NSSortDescriptor(key: c.rawValue, ascending: c.ascendingFirst)
            col.isHidden = hiddenByDefault.contains(c)
            view.addTableColumn(col)
        }
        view.persistColumns(as: autosave + ".paged")
        if view.sortDescriptors.isEmpty { view.sortDescriptors = [NSSortDescriptor(key: FileColumn.size.rawValue, ascending: false)] }
        context.coordinator.view = view
        context.coordinator.applySortRequest()
        view.dataSource = context.coordinator
        view.delegate = context.coordinator
        view.target = context.coordinator
        view.doubleAction = #selector(Coordinator.doubleClicked)
        let menu = NSMenu()
        menu.delegate = context.coordinator
        view.menu = menu
        let scroll = NSScrollView()
        scroll.documentView = view
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        context.coordinator.reorder()
        return scroll
    }

    package func updateNSView(_ scroll: NSScrollView, context: Context) {
        let c = context.coordinator
        let changed = c.parent.table !== table || c.parent.filterKey != filterKey
        let marksChanged = c.parent.marks != marks
        c.parent = self
        // Setting a new descriptor starts ordering via the delegate.
        if !c.applySortRequest() && changed { c.reorder() }
        // The tick boxes are in the Name column, wherever the user has dragged it.
        if marksChanged { c.refreshChoices() }
    }

    package static func dismantleNSView(_ scroll: NSScrollView, coordinator: Coordinator) { coordinator.stop() }

    @MainActor package final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
        package var parent: PagedFileTable
        package weak var view: NSTableView?
        package private(set) var order: [UInt32] = []
        /// The table `order` was made for. A new table is handed over before
        /// its order is in; until then rows are read from the one on screen.
        private var orderedTable: SpillTable?
        private var generation = 0
        private var job: Task<Void, Never>?
        private var ordering = false
        private var selectionRead = 0
        private var selectionJob: Task<Void, Never>?
        private var menuSelection: (rows: IndexSet, paths: [String])?
        private var syncing = false
        /// Up to this many selected rows are read where the selection changes; more are read off the main thread.
        package static let inlineSelection = 64

        package init(_ parent: PagedFileTable) { self.parent = parent }

        @discardableResult package func applySortRequest() -> Bool {
            guard let request = parent.sortRequest, !request.use.done, let view,
                  let column = view.tableColumns.first(where: { $0.identifier.rawValue == request.column.rawValue }) else { return false }
            request.use.done = true
            if column.isHidden {
                column.isHidden = false
                view.fitFlexibleColumn(FileColumn.name.rawValue)
                view.updateScrollableWidth()
                view.columnsChanged()
            }
            let current = view.sortDescriptors.first
            guard current?.key != request.column.rawValue || current?.ascending != request.ascending else { return false }
            view.sortDescriptors = [NSSortDescriptor(key: request.column.rawValue, ascending: request.ascending)]
            return true
        }

        /// Every row that has a cell, also the few AppKit keeps ready past
        /// the edges, shows what is chosen now.
        package func refreshChoices() {
            guard let view else { return }
            let name = view.column(withIdentifier: NSUserInterfaceItemIdentifier(FileColumn.name.rawValue))
            if name >= 0 { view.reloadRowsWithViews(columns: IndexSet(integer: name)) }
        }

        /// Nothing goes on ordering or reading for a list that is gone.
        package func stop() {
            generation += 1
            selectionRead += 1
            job?.cancel()
            selectionJob?.cancel()
        }

        /// Orders the table again for the current sort and filter. The
        /// selection is carried over by path, found while ordering.
        package func reorder() {
            generation += 1
            let run = generation
            let previous = job
            previous?.cancel()
            ordering = true
            menuSelection = nil
            selectionRead += 1
            selectionJob?.cancel()
            let descriptor = view?.sortDescriptors.first
            let column = descriptor.flatMap { $0.key }.flatMap(FileColumn.init) ?? .size
            let ascending = descriptor?.ascending ?? false
            let (table, keep, selected) = (parent.table, parent.keep, parent.selection)
            let sortOrder: SpillTable.Order =
                switch column {
                case .name: .name
                case .modified: .modified
                case .kind: .kind
                case .location: .folder
                default: .size
                }
            job = Task { [weak self] in
                await previous?.value
                guard !Task.isCancelled else { return }
                let work = Task.detached(priority: .userInitiated) {
                    table.ordering(by: sortOrder, ascending: ascending, selected: selected, keep: keep, stop: { Task.isCancelled })
                }
                // A newer ordering stops this one, rather than letting both run to the end.
                let result = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
                guard let self, run == generation, parent.table === table else { return }
                job = nil
                ordering = false
                guard let (order, rows, paths) = result else {
                    orderedTable = nil
                    self.order = []
                    view?.reloadData()
                    parent.selection = []
                    parent.onReadFailure()
                    return
                }
                menuSelection = (rows, paths)
                install(order, of: table, selecting: rows)
            }
        }

        private func install(_ order: [UInt32], of table: SpillTable, selecting rows: IndexSet) {
            self.order = order
            orderedTable = table
            guard let view else { return }
            syncing = true
            view.reloadData()
            view.selectRowIndexes(rows, byExtendingSelection: false)
            syncing = false
            parent.onOrdered(order)
        }

        package func row(_ index: Int) -> SpillTable.Row? {
            guard index >= 0, index < order.count, let table = orderedTable else { return nil }
            return table.row(at: Int(order[index]))
        }

        private func fileRow(_ r: SpillTable.Row) -> FileRow {
            FileRow(id: r.path, name: r.name, size: r.size, modified: r.modified,
                    kind: r.isFolder ? String(localized: "Folder") : r.kind.title, location: r.folder,
                    symbol: r.isFolder ? "folder.fill" : r.kind.symbol)
        }

        package func numberOfRows(in tableView: NSTableView) -> Int { order.count }

        package func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard let id = tableColumn?.identifier, let col = FileColumn(rawValue: id.rawValue), let spilled = self.row(row) else { return nil }
            let r = fileRow(spilled)
            if col == .name {
                let cell = tableView.makeView(withIdentifier: id, owner: nil) as? FileNameCell ?? FileNameCell(identifier: id)
                cell.configure(r, marked: parent.marks.map { $0.contains(r.id) }, dimUnmeasured: false) { [weak self] in
                    guard let self else { return }
                    if !ordering, orderedTable === parent.table { parent.onToggleMark(spilled) }
                    // AppKit has already flipped the box; a refused choice
                    // changes no marks, so nothing else would flip it back.
                    DispatchQueue.main.async { [weak self] in self?.refreshChoices() }
                }
                return cell
            }
            let cell = tableView.makeView(withIdentifier: id, owner: nil) as? FileTextCell ?? FileTextCell(identifier: id)
            cell.configure(r, column: col)
            return cell
        }

        package func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { LinedRowView.make(in: tableView) }

        package func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) { reorder() }

        package func tableViewSelectionDidChange(_ notification: Notification) {
            guard !syncing, !ordering, let view, let table = orderedTable, table === parent.table else { return }
            let rows = view.selectedRowIndexes
            selectionRead += 1
            let read = selectionRead
            let previous = selectionJob
            previous?.cancel()
            menuSelection = nil
            guard rows.count > Self.inlineSelection else {
                selectionJob = nil
                let paths = rows.compactMap { row($0)?.path }
                let ids = paths.count == rows.count ? Set(paths) : []
                if ids != parent.selection { parent.selection = ids }
                if paths.count != rows.count { parent.onReadFailure() }
                return
            }
            if !parent.selection.isEmpty { parent.selection = [] }
            // Keep the index expansion and the path set off the main actor too.
            let order = order
            selectionJob = Task { [weak self] in
                await previous?.value
                guard !Task.isCancelled else { return }
                let work = Task.detached(priority: .userInitiated) { () -> (Set<String>, [String])? in
                    var paths: [String] = []
                    paths.reserveCapacity(rows.count)
                    let numbers = rows.compactMap { $0 < order.count ? order[$0] : nil }
                    guard numbers.count == rows.count,
                          table.visitRows(numbers, stop: { Task.isCancelled }, visit: { paths.append($0.path) }) else { return nil }
                    return (Set(paths), paths)
                }
                let result = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
                guard let self, read == selectionRead, table === parent.table else { return }
                selectionJob = nil
                if let (ids, paths) = result {
                    menuSelection = (rows, paths)
                    parent.selection = ids
                } else {
                    parent.onReadFailure()
                }
            }
        }

        @objc package func doubleClicked() {
            guard !ordering, orderedTable === parent.table, let view, let r = row(view.clickedRow) else { return }
            parent.onOpen([r.path])
        }

        /// The rows a menu is for: the selection, or the clicked row outside it.
        private func targets(clicked: Int) -> [String] {
            guard let view else { return [] }
            if clicked >= 0, !view.selectedRowIndexes.contains(clicked) { return row(clicked).map { [$0.path] } ?? [] }
            let selected = view.selectedRowIndexes
            if let menuSelection, menuSelection.rows == selected { return menuSelection.paths }
            guard selected.count <= Self.inlineSelection else { return [] }
            let paths = selected.compactMap { row($0)?.path }
            return paths.count == selected.count ? paths : []
        }

        package func menuNeedsUpdate(_ menu: NSMenu) {
            menu.removeAllItems()
            guard !ordering, orderedTable === parent.table, let view else { return }
            let paths = targets(clicked: view.clickedRow)
            guard !paths.isEmpty else { return }
            add(parent.menu(paths), to: menu)
        }

        private func add(_ entries: [TableMenuEntry], to menu: NSMenu) {
            for e in entries {
                switch e {
                case .action(let title, let run): menu.addItem(ClosureMenuItem(title, run))
                case .quickLook: continue
                case .divider:
                    if let last = menu.items.last, !last.isSeparatorItem { menu.addItem(.separator()) }
                case .submenu(let title, let children):
                    let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                    let sub = NSMenu(title: title)
                    add(children, to: sub)
                    item.submenu = sub
                    menu.addItem(item)
                }
            }
            if let last = menu.items.last, last.isSeparatorItem { menu.removeItem(last) }
        }
    }
}
