import AppKit
import SwiftUI

/// The lines between a table's rows and columns, chosen in Settings. Lines
/// tell the rows apart, so the stripes go; without lines, file lists keep
/// the system's stripes.
package enum TableLines: String, CaseIterable, Identifiable {
    case none, rows, grid

    package static let key = "appearance.tableLines"
    package static let standard = TableLines.grid

    package var id: String { rawValue }
    package var title: String {
        switch self {
        case .none: String(localized: "None")
        case .rows: String(localized: "Rows")
        case .grid: String(localized: "Grid")
        }
    }
}

private struct TableLinesKey: EnvironmentKey {
    static let defaultValue = TableLines.standard
}

extension EnvironmentValues {
    /// Set once at the root; a change redraws the tables' rows, nothing is made again.
    package var tableLines: TableLines {
        get { self[TableLinesKey.self] }
        set { self[TableLinesKey.self] = newValue }
    }
}

/// A table whose rows draw its lines (`LinedRowView`).
@MainActor package protocol LinedTable: NSTableView {
    var lines: TableLines { get set }
    var lineColor: NSColor { get set }
    /// Where the lines run, kept while the columns stay where they are.
    var lineGeometry: LineGeometry? { get set }
}

/// Where a table's lines run, in its own coordinates: from the first shown
/// column's start to the last one's end, and a grid's column lines. `key`
/// is where every column ends; a column resized, moved or hidden moves an
/// end, and the geometry is worked out again.
package struct LineGeometry: Equatable {
    package var key: [CGFloat] = []
    package let left: CGFloat
    package let right: CGFloat
    package let columns: [CGFloat]

    package init(key: [CGFloat] = [], left: CGFloat, right: CGFloat, columns: [CGFloat]) {
        self.key = key
        self.left = left
        self.right = right
        self.columns = columns
    }
}

/// A row that draws its table's lines: a hairline under it and, in a grid,
/// one after every column but the last. They span the columns, not the
/// margins of an inset table. A selected row draws none, and the row above
/// it leaves out its hairline, so a selection keeps clean edges.
package final class LinedRowView: NSTableRowView {
    private static let id = NSUserInterfaceItemIdentifier("row")

    /// A row of `table`, reused when one is spare.
    package static func make(in table: NSTableView) -> LinedRowView {
        if let row = table.makeView(withIdentifier: id, owner: nil) as? LinedRowView { return row }
        let row = LinedRowView()
        row.identifier = id
        return row
    }

    package override var isNextRowSelected: Bool {
        didSet { if isNextRowSelected != oldValue { needsDisplay = true } }
    }

    package override func drawBackground(in dirtyRect: NSRect) {
        super.drawBackground(in: dirtyRect)
        guard let table = superview as? LinedTable, table.lines != .none, !isSelected,
              let lines = table.lineGeometry ?? table.currentLineGeometry else { return }
        // Worked out once per column layout, not by every row on every frame.
        let left = lines.left - frame.minX
        let right = lines.right - frame.minX
        table.lineColor.setFill()
        if !isNextRowSelected {
            NSRect(x: left, y: isFlipped ? bounds.maxY - 1 : bounds.minY, width: right - left, height: 1).fill(using: .sourceOver)
        }
        // A heading spans the row: no column crosses it.
        guard table.lines == .grid, !isGroupRowStyle else { return }
        for x in lines.columns { NSRect(x: x - frame.minX, y: bounds.minY, width: 1, height: bounds.height).fill(using: .sourceOver) }
    }
}

extension LinedTable {
    /// AppKit calls the table before displaying its row subtree. Check the
    /// columns here once so every row can draw from the same geometry.
    package func prepareRowLines() {
        if lines != .none { _ = currentLineGeometry }
    }

    /// The lines' geometry, worked out again only when a column moved. A grid's column lines run along the last
    /// point of every shown column but the last, where the header draws
    /// its own dividers.
    package var currentLineGeometry: LineGeometry? {
        let count = numberOfColumns
        var key: [CGFloat] = []
        key.reserveCapacity(count)
        for i in 0..<count { key.append(rect(ofColumn: i).maxX) }
        if let lineGeometry, lineGeometry.key == key { return lineGeometry }
        let columns = tableColumns
        let shown = columns.indices.filter { !columns[$0].isHidden }
        guard let first = shown.first, let last = shown.last else {
            lineGeometry = nil
            return nil
        }
        var geometry = LineGeometry(left: rect(ofColumn: first).minX, right: rect(ofColumn: last).maxX,
                                    columns: shown.dropLast().map { rect(ofColumn: $0).maxX.rounded(.down) - 1 })
        geometry.key = key
        lineGeometry = geometry
        return geometry
    }

    package var columnLines: [CGFloat] { currentLineGeometry?.columns ?? [] }

    /// A grid's column lines across the margin an inset table leaves above
    /// its first row, so they reach the header.
    package func drawColumnLinesAboveRows(in clip: NSRect) {
        guard lines == .grid, numberOfRows > 0 else { return }
        let top = rect(ofRow: 0).minY
        guard top > 0, clip.minY < top else { return }
        lineColor.setFill()
        for x in columnLines { NSRect(x: x, y: 0, width: 1, height: top).fill(using: .sourceOver) }
    }
}

extension NSTableView {
    /// The theme's surface and the table's lines: the system's own surface,
    /// with its row stripes when `stripes` and no lines are drawn, or a
    /// themed family's workspace colour. Columns stand further apart in a
    /// grid, so text keeps clear of the line between them.
    package func apply(_ palette: Palette, lines: TableLines, stripes: Bool) {
        let native = palette.family == .native
        let alternating = stripes && native && lines == .none
        if usesAlternatingRowBackgroundColors != alternating { usesAlternatingRowBackgroundColors = alternating }
        let background: NSColor = native ? .controlBackgroundColor : palette.workspace.ns
        if backgroundColor != background { backgroundColor = background }
        let gap = NSSize(width: DS.Table.columnGap(lines), height: 0)
        if intercellSpacing != gap {
            intercellSpacing = gap
            fitFlexibleColumn(FileColumn.name.rawValue)
        }
        guard let lined = self as? LinedTable else { return }
        let color = palette.separator.ns
        guard lined.lines != lines || lined.lineColor != color else { return }
        lined.lines = lines
        lined.lineColor = color
        enumerateAvailableRowViews { row, _ in row.needsDisplay = true }
    }
}
