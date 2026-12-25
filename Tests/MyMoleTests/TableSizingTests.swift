import MyMoleDesign
import AppKit
import SwiftUI
import Testing

@testable import MyMole

@MainActor @Suite struct TableSizingTests {
    private final class Rows: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        var made = 0
        var rowViews: [LayoutRow] = []
        func numberOfRows(in tableView: NSTableView) -> Int { 50_000 }
        func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
            let view = LayoutRow()
            rowViews.append(view)
            return view
        }
        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            made += 1
            let cell = FileNameCell(identifier: .init("name"))
            cell.configure(FileRow(id: "synthetic-\(row)", name: String(repeating: "Readable ", count: 12), size: 1024), marked: nil, onToggle: {})
            return cell
        }
    }

    private final class LayoutRow: NSTableRowView {
        var layouts = 0
        override func layout() {
            layouts += 1
            super.layout()
        }
    }

    @Test func repeatedWidthUpdatesDeferCellLayoutUntilAppKitFlushes() throws {
        let table = FileTableView()
        table.addTableColumn(NSTableColumn(identifier: .init("name")))
        table.configureRows(height: 40)
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 500, height: 200))
        scroll.documentView = table
        let rows = Rows()
        table.dataSource = rows
        table.delegate = rows
        table.reloadData()
        _ = try #require(table.rowView(atRow: 0, makeIfNecessary: true))
        table.layoutSubtreeIfNeeded()
        let layouts = rows.rowViews.map(\.layouts)
        let made = rows.made
        for _ in 0..<100 { table.updateScrollableWidth() }
        #expect(rows.rowViews.map(\.layouts) == layouts)
        #expect(rows.made == made)
        table.layoutSubtreeIfNeeded()
        #expect(rows.rowViews.map(\.layouts) != layouts)
    }

    @Test func fittingVisibleTextDoesNotCreateOffscreenRowsInALargeTable() throws {
        let table = FileTableView()
        let column = NSTableColumn(identifier: .init("name"))
        column.minWidth = 120
        column.width = 150
        table.addTableColumn(column)
        table.rowHeight = 40
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 420, height: 180))
        scroll.documentView = table
        table.configureUserColumns()
        let rows = Rows()
        table.dataSource = rows
        table.delegate = rows
        table.reloadData()
        _ = try #require(table.view(atColumn: 0, row: 0, makeIfNecessary: true))
        let before = rows.made
        let width = table.visibleContentWidth(of: 0)
        #expect(width > 500)
        #expect(rows.made == before && rows.made < 256)
    }

    @Test(arguments: [0, 1, 2]) func wideningColumnsAndShrinkingTheViewportPreservesReadableWidths(kind: Int) async throws {
        let table: NSTableView = switch kind {
        case 1: DiskOutlineView()
        case 2: FootprintOutlineView()
        default: FileTableView()
        }
        table.frame = NSRect(x: 0, y: 0, width: 720, height: 200)
        table.style = DS.Table.style
        for field in FileColumn.allCases {
            let column = NSTableColumn(identifier: .init(field.rawValue))
            column.minWidth = field.width.min
            column.width = field.width.ideal
            table.addTableColumn(column)
        }
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 720, height: 200))
        scroll.documentView = table
        table.configureUserColumns()
        var observers = table.keepFitting("name")
        defer { NSTableView.stopFitting(&observers) }
        await Task.yield()
        let name = try #require(table.tableColumn(withIdentifier: .init("name")))
        let kind = try #require(table.tableColumn(withIdentifier: .init("kind")))
        name.width = 900
        kind.width = 800
        NotificationCenter.default.post(name: NSTableView.columnDidResizeNotification, object: table)
        #expect(name.width == 900 && kind.width == 800)
        #expect(table.frame.width > scroll.contentView.bounds.width)
        scroll.setFrameSize(NSSize(width: 420, height: 200))
        scroll.tile()
        await Task.yield()
        #expect(name.width == 900 && kind.width == 800)
        #expect(scroll.hasHorizontalScroller && table.allowsColumnResizing)
        #expect(table.headerView?.frame.width == table.frame.width)
        #expect(table.tableColumns.allSatisfy { $0.resizingMask.contains(.userResizingMask) && $0.maxWidth >= 4_096 })
    }

    @Test func switchingDensityInPlacePreservesSelectionAndUserColumnWidths() {
        let before = Density.current
        defer { Density.current = before }
        Density.current = .spacious
        var selected: Set<String> = ["sample"]
        let binding = Binding(get: { selected }, set: { selected = $0 })
        let view = FileTable(rows: [], columns: [.name, .size], autosave: "synthetic.density", selection: binding)
        let coordinator = view.makeCoordinator()
        let table = FileTableView()
        table.dataSource = coordinator
        table.delegate = coordinator
        coordinator.table = table
        table.addTableColumn(NSTableColumn(identifier: .init("name")))
        table.addTableColumn(NSTableColumn(identifier: .init("size")))
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
        scroll.documentView = table
        table.configureUserColumns()
        table.tableColumns[0].width = 900
        let column = table.tableColumns[0]
        coordinator.load([FileRow(id: "sample", name: "Sample", size: 1024)], marks: nil, selection: selected)
        for density in [Density.compact, .spacious, .compact, .spacious] {
            Density.current = density
            coordinator.applyDensity(density)
            #expect(table.tableColumns[0] === column && column.width == 900)
            #expect(table.rowHeight == DS.Table.row && table.style == DS.Table.style)
            #expect(selected == ["sample"] && table.selectedRow == 0)
        }
    }

    @Test(arguments: [0, 1, 2]) func transientWideLayoutDoesNotHideColumnsAndOnlyAutomaticFillerRetracts(_ kind: Int) throws {
        let table: NSTableView = kind == 0 ? FileTableView() : kind == 1 ? DiskOutlineView() : FootprintOutlineView()
        let name = NSTableColumn(identifier: .init("name"))
        name.width = 200
        table.addTableColumn(name)
        let size = NSTableColumn(identifier: .init("size"))
        size.width = 100
        table.addTableColumn(size)
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 1_200, height: 200))
        scroll.documentView = table
        table.configureUserColumns()
        var observers = table.keepFitting("name")
        defer { NSTableView.stopFitting(&observers) }
        let state = try #require((table as? any UserColumnTable)?.columnViewport)
        state.fit()
        #expect(name.width > 1_000)
        scroll.setFrameSize(NSSize(width: 500, height: 200))
        scroll.tile()
        state.fit()
        #expect(name.width >= 200 && name.width < 400)
        #expect(size.width == 100 && table.rect(ofColumn: 1).maxX <= scroll.contentView.bounds.width + 1)
        name.width = 900
        NotificationCenter.default.post(name: NSTableView.columnDidResizeNotification, object: table)
        scroll.setFrameSize(NSSize(width: 1_400, height: 200))
        scroll.tile()
        state.fit()
        #expect(name.width > 1_000)
        scroll.setFrameSize(NSSize(width: 420, height: 200))
        scroll.tile()
        state.fit()
        #expect(name.width == 900 && size.width == 100)
        #expect(table.frame.width > scroll.contentView.bounds.width)
    }

    @Test func savedUserWidthIsDistinctFromTheLastAutomaticallyFilledWidth() throws {
        let box = FileManager.default.temporaryDirectory.appending(path: "table-width-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: box) }
        let defaults = testDefaults(in: box)
        let table = FileTableView()
        let name = NSTableColumn(identifier: .init("name"))
        name.width = 200
        table.addTableColumn(name)
        table.autosaveName = "synthetic.width"
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 1_200, height: 200))
        scroll.documentView = table
        table.configureUserColumns()
        var observers = table.keepFitting("name", defaults: defaults)
        defer { NSTableView.stopFitting(&observers) }
        let state = try #require(table.columnViewport)
        state.fit()
        #expect(name.width > 1_000)
        // The width the list starts with is no choice, and nothing is saved for it.
        #expect(defaults.object(forKey: "table.flexibleWidth.v1.synthetic.width.name") == nil)
        // Native outlines can postpone the end-of-drag notification until
        // after the first viewport event. Fit must recognize the new width.
        NSTableView.stopFitting(&observers)
        name.width = 650
        state.fit()
        #expect(defaults.double(forKey: "table.flexibleWidth.v1.synthetic.width.name") == 650)
        #expect(name.width > 1_000)
        let restored = ColumnViewport(table: table, id: "name", defaults: defaults)
        scroll.setFrameSize(NSSize(width: 420, height: 200))
        scroll.tile()
        restored.fit()
        #expect(name.width == 650)
    }

    /// A window or pane resize fits the name column every frame. That fit
    /// is not the user's choice and writes no setting: each write to the
    /// defaults wakes every stored setting's view in the app, which drew the whole
    /// window anew on every frame of a resize.
    @Test(arguments: [0, 1, 2]) func fittingTheNameColumnWhileResizingWritesNoSetting(kind: Int) throws {
        let box = FileManager.default.temporaryDirectory.appending(path: "table-fit-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: box) }
        let defaults = testDefaults(in: box)
        let table: NSTableView = kind == 0 ? FileTableView() : kind == 1 ? DiskOutlineView() : FootprintOutlineView()
        let name = NSTableColumn(identifier: .init("name"))
        name.width = 200
        table.addTableColumn(name)
        let size = NSTableColumn(identifier: .init("size"))
        size.width = 100
        table.addTableColumn(size)
        table.persistColumns(as: "synthetic.fit.\(kind).\(UUID().uuidString)", defaults: defaults)
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 900, height: 200))
        scroll.documentView = table
        table.configureUserColumns()
        var observers = table.keepFitting("name", defaults: defaults)
        defer { NSTableView.stopFitting(&observers) }
        let state = try #require((table as? any UserColumnTable)?.columnViewport)
        state.fit()
        var writes = 0
        let token = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: nil) { _ in writes += 1 }
        defer { NotificationCenter.default.removeObserver(token) }
        var slack: Set<Int> = []
        for step in 0..<30 {
            scroll.setFrameSize(NSSize(width: 700 + CGFloat(step % 10) * 40, height: 200))
            scroll.tile()
            state.resized()
            slack.insert(Int((scroll.contentView.bounds.width - name.width).rounded()))
        }
        // Each fit fills the viewport and is kept, not undone by saved state.
        #expect(slack.count == 1)
        #expect(writes == 0, "\(writes) settings writes while the viewport resized")
        #expect(defaults.object(forKey: "table.flexibleWidth.v1.\(table.autosaveName ?? "").name") == nil)
    }

    /// A list with a name column of 280 points and a size column, as the
    /// disk map's has, in a scroll view `width` wide.
    private func narrowList(_ kind: Int, width: CGFloat, autosave: String, defaults: UserDefaults) -> (NSTableView, NSScrollView, NSTableColumn, NSTableColumn) {
        let table: NSTableView = kind == 0 ? FileTableView() : kind == 1 ? DiskOutlineView() : FootprintOutlineView()
        let name = NSTableColumn(identifier: .init("name"))
        name.minWidth = 140
        name.width = 280
        table.addTableColumn(name)
        let size = NSTableColumn(identifier: .init("size"))
        size.width = 80
        table.addTableColumn(size)
        table.persistColumns(as: autosave, defaults: defaults)
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: width, height: 200))
        scroll.documentView = table
        table.configureUserColumns()
        return (table, scroll, name, size)
    }

    /// The width a list starts with is the list's own, not the user's: in
    /// a pane too narrow for it the name gives way, so the column beside
    /// it stays in view rather than outside the pane.
    @Test(arguments: [0, 1, 2]) func theStartingWidthGivesWayInANarrowPane(_ kind: Int) throws {
        let box = FileManager.default.temporaryDirectory.appending(path: "table-narrow-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: box) }
        let defaults = testDefaults(in: box)
        let (table, scroll, name, _) = narrowList(kind, width: 300, autosave: "synthetic.narrow.\(kind).\(UUID().uuidString)", defaults: defaults)
        var observers = table.keepFitting("name", defaults: defaults)
        defer { NSTableView.stopFitting(&observers) }
        let state = try #require((table as? any UserColumnTable)?.columnViewport)
        state.fit()
        #expect(state.userWidth == nil)
        #expect(name.width >= ColumnViewport.unchosenFloor && name.width < 280)
        #expect(table.rect(ofColumn: 1).maxX <= scroll.contentView.bounds.width + 1)
        // Too narrow for both: the name stops giving way and the list scrolls.
        scroll.setFrameSize(NSSize(width: 200, height: 200))
        scroll.tile()
        state.fit()
        #expect(name.width == ColumnViewport.unchosenFloor)
        #expect(table.frame.width > scroll.contentView.bounds.width)
        scroll.setFrameSize(NSSize(width: 900, height: 200))
        scroll.tile()
        state.fit()
        #expect(name.width > 700)
    }

    /// Name, Size and Location, as most lists have them.
    private func listWithLocation(width: CGFloat, autosave: String, defaults: UserDefaults) -> (NSTableView, NSScrollView) {
        let table = FileTableView()
        for column in [FileColumn.name, .size, .location] {
            let c = NSTableColumn(identifier: .init(column.rawValue))
            c.minWidth = column.width.min
            c.width = column.width.ideal
            table.addTableColumn(c)
        }
        table.persistColumns(as: autosave, defaults: defaults)
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: width, height: 200))
        scroll.documentView = table
        table.configureUserColumns()
        return (table, scroll)
    }

    /// A folder reads well shortened and a name doesn't: Location gives way
    /// first and takes its width back, and none of it is saved as a choice.
    @Test func locationGivesWayBeforeTheName() throws {
        let box = FileManager.default.temporaryDirectory.appending(path: "table-location-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: box) }
        let defaults = testDefaults(in: box)
        let autosave = "synthetic.location.\(UUID().uuidString)"
        let (table, scroll) = listWithLocation(width: 560, autosave: autosave, defaults: defaults)
        var observers = table.keepFitting("name", defaults: defaults)
        defer { NSTableView.stopFitting(&observers) }
        let state = try #require((table as? any UserColumnTable)?.columnViewport)
        let name = try #require(table.tableColumn(withIdentifier: .init("name")))
        let location = try #require(table.tableColumn(withIdentifier: .init("location")))
        func fit(_ width: CGFloat) {
            scroll.setFrameSize(NSSize(width: width, height: 200))
            scroll.tile()
            state.fit()
        }
        // Room for a readable name: Location gives exactly what's missing.
        fit(620)
        #expect(name.width == ColumnViewport.readableName)
        #expect(location.width < 260 && location.width > location.minWidth)
        #expect(table.rect(ofColumn: 2).maxX <= scroll.contentView.bounds.width + 1)
        // Location at its minimum: now the name gives way, down to its floor.
        fit(420)
        #expect(location.width == location.minWidth)
        #expect(name.width < ColumnViewport.readableName && name.width >= ColumnViewport.unchosenFloor)
        table.columnsChanged()
        #expect(table.columnStore?.saved?.first { $0.id == "location" }?.width == 260)
        fit(1000)
        #expect(location.width == 260 && name.width > 500)
        #expect(state.userWidth == nil && !state.locationIsUsers)
    }

    /// A width the user gave Location is theirs in every window.
    @Test func aChosenLocationWidthIsKept() throws {
        let box = FileManager.default.temporaryDirectory.appending(path: "table-location-chosen-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: box) }
        let defaults = testDefaults(in: box)
        let autosave = "synthetic.location.chosen.\(UUID().uuidString)"
        let (table, scroll) = listWithLocation(width: 1000, autosave: autosave, defaults: defaults)
        var observers = table.keepFitting("name", defaults: defaults)
        let state = try #require((table as? any UserColumnTable)?.columnViewport)
        state.fit()
        let location = try #require(table.tableColumn(withIdentifier: .init("location")))
        location.width = 300
        #expect(state.locationIsUsers)
        scroll.setFrameSize(NSSize(width: 560, height: 200))
        scroll.tile()
        state.fit()
        #expect(location.width == 300)
        table.columnsChanged()
        NSTableView.stopFitting(&observers)
        // The next launch still knows it as the user's.
        let (again, _) = listWithLocation(width: 560, autosave: autosave, defaults: defaults)
        var later = again.keepFitting("name", defaults: defaults)
        defer { NSTableView.stopFitting(&later) }
        let restored = try #require((again as? any UserColumnTable)?.columnViewport)
        restored.fit()
        #expect(restored.locationIsUsers)
        #expect(again.tableColumn(withIdentifier: .init("location"))?.width == 300)
        // Reset hands both columns back to the list.
        again.resetColumnWidths()
        #expect(!restored.locationIsUsers && again.tableColumn(withIdentifier: .init("location"))!.width < 260)
    }

    /// An earlier build saved every list's starting width as if the user
    /// had chosen it. That value is no choice; a width that differs is one.
    @Test func aSavedWidthEqualToTheStartingWidthIsNoChoice() throws {
        let box = FileManager.default.temporaryDirectory.appending(path: "table-legacy-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: box) }
        let defaults = testDefaults(in: box)
        func fitted(saved: Double) throws -> (ColumnViewport, NSTableColumn) {
            let autosave = "synthetic.legacy.\(UUID().uuidString)"
            defaults.set(saved, forKey: "table.flexibleWidth.v1.\(autosave).name")
            let (table, _, name, _) = narrowList(0, width: 300, autosave: autosave, defaults: defaults)
            let state = ColumnViewport(table: table, id: "name", defaults: defaults)
            state.fit()
            return (state, name)
        }
        let (starting, narrowed) = try fitted(saved: 280)
        #expect(starting.userWidth == nil && narrowed.width < 280)
        let (chosen, kept) = try fitted(saved: 420)
        #expect(chosen.userWidth == 420 && kept.width == 420)
    }

    /// Reset Column Widths puts every column back at the list's own width
    /// and lets the name follow the viewport again.
    @Test func resettingColumnWidthsForgetsTheChosenWidth() throws {
        let box = FileManager.default.temporaryDirectory.appending(path: "table-reset-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: box) }
        let defaults = testDefaults(in: box)
        let autosave = "synthetic.reset.\(UUID().uuidString)"
        let key = "table.flexibleWidth.v1.\(autosave).name"
        let (table, scroll, name, size) = narrowList(0, width: 900, autosave: autosave, defaults: defaults)
        var observers = table.keepFitting("name", defaults: defaults)
        defer { NSTableView.stopFitting(&observers) }
        let state = try #require((table as? any UserColumnTable)?.columnViewport)
        state.fit()
        name.width = 650
        size.width = 300
        NotificationCenter.default.post(name: NSTableView.columnDidResizeNotification, object: table)
        // A step of a drag: the width is the user's at once, and written only when the drag is over.
        #expect(state.userWidth == 650 && defaults.object(forKey: key) == nil)
        state.saveUserWidth()
        #expect(defaults.double(forKey: key) == 650)
        table.resetColumnWidths()
        #expect(state.userWidth == nil && defaults.object(forKey: key) == nil && size.width == 80)
        scroll.setFrameSize(NSSize(width: 300, height: 200))
        scroll.tile()
        state.fit()
        #expect(name.width < 280 && table.rect(ofColumn: 1).maxX <= scroll.contentView.bounds.width + 1)
    }

    /// When the Size column can't fit beside the name without scrolling, the
    /// size moves under the name, and back when the pane grows again.
    @Test(arguments: [0, 1, 2]) func theSizeMovesUnderTheNameWhenItsColumnDoesNotFit(_ kind: Int) throws {
        let box = FileManager.default.temporaryDirectory.appending(path: "table-size-line-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: box) }
        let defaults = testDefaults(in: box)
        let (table, scroll, _, _) = narrowList(kind, width: 300, autosave: "synthetic.sizeline.\(kind).\(UUID().uuidString)", defaults: defaults)
        var observers = table.keepFitting("name", defaults: defaults)
        defer { NSTableView.stopFitting(&observers) }
        let state = try #require((table as? any UserColumnTable)?.columnViewport)
        let columns = try #require(table as? any UserColumnTable)
        state.fit()
        #expect(!columns.sizeOutOfView)
        scroll.setFrameSize(NSSize(width: 200, height: 200))
        scroll.tile()
        state.fit()
        #expect(columns.sizeOutOfView)
        scroll.setFrameSize(NSSize(width: 900, height: 200))
        scroll.tile()
        state.fit()
        #expect(!columns.sizeOutOfView)
    }

    @Test func theNameCellLeadsItsSecondLineWithTheSize() {
        let cell = FileNameCell(identifier: .init("name"))
        let row = FileRow(id: "/synthetic/Pictures", name: "Pictures", size: 4_200_000_000, subtitle: "340 files")
        cell.configure(row, marked: nil) {}
        #expect(cell.hoverHelp == "Pictures\n340 files")
        cell.sizeInSubtitle = true
        let size = FileCellResources.byteCount.string(fromByteCount: 4_200_000_000)
        #expect(cell.hoverHelp == "Pictures\n\(size) · 340 files")
        // A row without a second line gets one with the size alone.
        cell.configure(FileRow(id: "/synthetic/a.bin", name: "a.bin", size: 2_048), marked: nil) {}
        #expect(cell.hoverHelp == "a.bin\n\(FileCellResources.byteCount.string(fromByteCount: 2_048))")
        cell.sizeInSubtitle = false
        #expect(cell.hoverHelp == "a.bin")
    }

    /// The user's columns come back: order, widths and the hidden ones.
    /// The first time, what AppKit's own autosave kept is taken over.
    @Test func aListsColumnsComeBackAsTheUserLeftThem() throws {
        let box = FileManager.default.temporaryDirectory.appending(path: "table-columns-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: box) }
        let defaults = testDefaults(in: box)
        func table() -> NSTableView {
            let table = FileTableView()
            table.columnAutoresizingStyle = .noColumnAutoresizing
            for (id, width) in [("name", 200.0), ("size", 100.0), ("kind", 120.0)] {
                let column = NSTableColumn(identifier: .init(id))
                column.width = width
                column.maxWidth = 2_000
                table.addTableColumn(column)
            }
            return table
        }
        let name = "synthetic.columns.\(UUID().uuidString)"
        let first = table()
        first.persistColumns(as: name, defaults: defaults)
        first.tableColumns[1].width = 140
        first.tableColumns[2].isHidden = true
        first.moveColumn(1, toColumn: 0)
        first.columnsChanged()
        let second = table()
        second.persistColumns(as: name, defaults: defaults)
        #expect(second.tableColumns.map(\.identifier.rawValue) == ["size", "name", "kind"])
        #expect(second.tableColumns[0].width == 140 && second.tableColumns[2].isHidden)
        #expect(second.autosaveName == name && !second.autosaveTableColumns)
    }

    /// A list's cells carry no tooltip of their own: each would be a
    /// tracking rect redone on every frame of a resize. The view under the
    /// pointer shows its help; VoiceOver reads it on every cell.
    @Test func onlyTheViewUnderThePointerShowsItsHelp() throws {
        let row = FileRow(id: "/synthetic/a", name: "Synthetic name", size: 1, kind: "Archive", location: "/synthetic")
        let name = FileNameCell(identifier: .init("name"))
        name.configure(row, marked: nil) {}
        let value = FileTextCell(identifier: .init("kind"))
        value.configure(row, column: .kind)
        #expect(name.toolTip == nil && value.toolTip == nil)
        #expect(name.subviews.allSatisfy { $0.toolTip == nil })
        #expect(name.hoverHelp == "Synthetic name" && value.hoverHelp == "Archive")
        #expect(value.accessibilityHelp() == "Archive")
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 40))
        name.frame = NSRect(x: 0, y: 0, width: 200, height: 40)
        value.frame = NSRect(x: 200, y: 0, width: 200, height: 40)
        host.addSubview(name)
        host.addSubview(value)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        let tracker = HoverHelpTracker.install(on: host)
        func move(to x: CGFloat) throws {
            let event = try #require(NSEvent.mouseEvent(with: .mouseMoved, location: host.convert(NSPoint(x: x, y: 20), to: nil), modifierFlags: [],
                                                        timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 0, pressure: 0))
            tracker.mouseMoved(with: event)
        }
        try move(to: 300)
        #expect(value.toolTip == "Archive" && name.toolTip == nil)
        try move(to: 100)
        #expect(value.toolTip == nil && (name.toolTip ?? name.subviews.compactMap(\.toolTip).first) != nil)
    }

    /// Rows draw the lines from geometry the table keeps while its columns
    /// stay put; every change to the columns works it out again.
    @Test(arguments: [0, 1, 2]) func linesFollowEveryColumnChange(kind: Int) throws {
        let table: NSTableView = kind == 0 ? FileTableView() : kind == 1 ? DiskOutlineView() : FootprintOutlineView()
        let lined = try #require(table as? any LinedTable)
        table.columnAutoresizingStyle = .noColumnAutoresizing
        for (id, width) in [("name", 200.0), ("size", 100.0), ("kind", 120.0)] {
            let column = NSTableColumn(identifier: .init(id))
            column.width = width
            table.addTableColumn(column)
        }
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 900, height: 200))
        scroll.documentView = table
        lined.lines = .grid
        func expected() -> LineGeometry {
            let shown = table.tableColumns.indices.filter { !table.tableColumns[$0].isHidden }
            return LineGeometry(key: (0..<table.numberOfColumns).map { table.rect(ofColumn: $0).maxX }, left: table.rect(ofColumn: shown.first!).minX, right: table.rect(ofColumn: shown.last!).maxX,
                                columns: shown.dropLast().map { table.rect(ofColumn: $0).maxX.rounded(.down) - 1 })
        }
        func checkRowGeometry() {
            table.viewWillDraw()
            #expect(lined.lineGeometry == expected())
        }
        checkRowGeometry()
        table.tableColumns[0].width = 260
        checkRowGeometry()
        table.tableColumns[1].isHidden = true
        checkRowGeometry()
        table.moveColumn(2, toColumn: 0)
        checkRowGeometry()
    }

    @Test func clippedCellsExposeFullTextAndClearItWhenReused() throws {
        let title = "com.example.Editor.background.extension.with.a.long.name"
        let subtitle = "Found by an identity carried by the removed app"
        let kind = "Your data · Sandboxed Application Support"
        let path = "/synthetic/Library/Containers/com.example.Editor/Data/Library"
        let row = FileRow(id: path, name: title, size: 1024, kind: kind, location: path, subtitle: subtitle)
        let name = FileNameCell(identifier: .init("name"))
        name.frame.size = NSSize(width: 120, height: 46)
        name.configure(row, marked: false, onToggle: {})
        name.layoutSubtreeIfNeeded()
        #expect(name.hoverHelp == title + "\n" + subtitle)
        #expect(name.subviews.compactMap { $0 as? NSTextField }.contains { $0.hoverHelp == subtitle })
        #expect(name.preferredColumnWidth > name.frame.width)
        let value = FileTextCell(identifier: .init("kind"))
        value.configure(row, column: .kind)
        #expect(value.hoverHelp == kind)
        value.configure(row, column: .location)
        #expect(value.hoverHelp == path)
        value.configure(FileRow(id: "empty", name: "Empty"), column: .kind)
        #expect(value.hoverHelp == nil)
        name.configure(FileRow(id: "next", name: "Next"), marked: nil, onToggle: {})
        #expect(name.hoverHelp == "Next")
        #expect(!name.subviews.compactMap { $0 as? NSTextField }.contains { $0.hoverHelp == subtitle })
    }
}
