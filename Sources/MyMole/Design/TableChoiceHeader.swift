import AppKit

/// Bulk choices refer to the displayed list, independently of highlighted rows.
package struct ListedChoices: Sendable {
    package enum State { case off, mixed, on }
    package let checkable: Set<String>
    package let clearable: Set<String>

    package nonisolated init(_ rows: [FileRow]) {
        // Most tables allow the same rows to be checked and cleared. Share
        // their set until the first exception, without copying full FileRows.
        var editable = Set<String>()
        var allowed: Set<String>?
        for row in rows where row.isChoiceEditable {
            if (row.bulkCheckable ?? (row.size != nil)) && !row.reviewBeforeChoosing {
                allowed?.insert(row.id)
            } else if allowed == nil {
                allowed = editable
            }
            editable.insert(row.id)
        }
        checkable = allowed ?? editable
        clearable = editable
    }

    package nonisolated func state(_ marks: Set<String>) -> State {
        availability(marks).state
    }

    package nonisolated func availability(_ marks: Set<String>) -> (state: State, canCheck: Bool, canUncheck: Bool) {
        let canCheck = !checkable.isSubset(of: marks)
        let canUncheck = !clearable.isDisjoint(with: marks)
        let state: State = !checkable.isEmpty && !canCheck ? .on : canUncheck ? .mixed : .off
        return (state, canCheck, canUncheck)
    }
}

/// A native checkbox stays beside Name while columns scroll, resize or move.
package final class TableChoiceHeader: NSTableHeaderView {
    package let check = HeaderCheckbox(checkboxWithTitle: "", target: nil, action: nil)
    private var onChange: (() -> Void)?
    private var displayedState: NSControl.StateValue = .off

    package override init(frame: NSRect) {
        super.init(frame: frame)
        check.controlSize = .small
        check.allowsMixedState = true
        check.target = self
        check.action = #selector(toggled)
        check.isHidden = true
        check.setAccessibilityIdentifier("table.checkAllListed")
        addSubview(check)
    }

    package required init?(coder: NSCoder) { fatalError() }

    package static func install(on table: NSTableView) {
        let header = TableChoiceHeader(frame: table.headerView?.frame ?? NSRect(x: 0, y: 0, width: 0, height: 24))
        table.headerView = header
        if let column = table.tableColumns.first(where: { $0.identifier.rawValue == FileColumn.name.rawValue }) {
            column.headerCell = ChoiceNameHeaderCell(textCell: column.title)
        }
    }

    package func update(state: ListedChoices.State, visible: Bool, enabled: Bool, help: String?,
                checksOnClick: Bool? = nil, action: @escaping () -> Void) {
        onChange = action
        let value: NSControl.StateValue = switch state { case .off: .off; case .mixed: .mixed; case .on: .on }
        let label = (checksOnClick ?? (state != .on)) ? String(localized: "Check All Listed") : String(localized: "Uncheck All Listed")
        let tip = help ?? String(localized: "Check or uncheck eligible items in this list, including rows below the screen. Filters limit this choice. Highlighting rows is separate; nothing is removed here.")
        // Only what changed: each change lays the header out and draws it again.
        var changed = false
        if check.isHidden != !visible { check.isHidden = !visible; changed = true }
        if check.isEnabled != enabled { check.isEnabled = enabled }
        if check.state != value { check.state = value }
        displayedState = value
        if check.accessibilityLabel() != label { check.setAccessibilityLabel(label) }
        if check.toolTip != tip { check.toolTip = tip }
        if let cell = tableView?.tableColumns.first(where: { $0.identifier.rawValue == FileColumn.name.rawValue })?.headerCell as? ChoiceNameHeaderCell,
           cell.showsCheck != visible {
            cell.showsCheck = visible
            changed = true
        }
        if changed {
            needsLayout = true
            needsDisplay = true
        }
    }

    package override func layout() {
        super.layout()
        positionCheck()
    }

    package override func accessibilityChildren() -> [Any]? {
        var result = super.accessibilityChildren() ?? []
        if !check.isHidden, !result.contains(where: { ($0 as? NSView) === check }) { result.append(check) }
        return result
    }

    package override func accessibilityHitTest(_ point: NSPoint) -> Any? {
        let target: HeaderCheckbox? = MainActor.assumeIsolated {
            !check.isHidden && check.accessibilityFrame().contains(point) ? check : nil
        }
        if let target { return target }
        return super.accessibilityHitTest(point)
    }

    package override func draw(_ dirtyRect: NSRect) {
        positionCheck()
        super.draw(dirtyRect)
    }

    private func positionCheck() {
        guard let tableView else { return }
        let column = tableView.column(withIdentifier: .init(FileColumn.name.rawValue))
        let frame: NSRect
        if column >= 0, !tableView.tableColumns[column].isHidden {
            let rect = headerRect(ofColumn: column)
            frame = NSRect(x: rect.minX + DS.Table.cellInset, y: rect.midY - 9, width: 18, height: 18)
        } else {
            frame = .zero
        }
        // Drawing follows a column drag; an unchanged frame isn't set again.
        if check.frame != frame { check.frame = frame }
    }

    @objc private func toggled() {
        check.state = displayedState
        onChange?()
    }
}

package final class HeaderCheckbox: NSButton {
    package override func accessibilityFrame() -> NSRect {
        MainActor.assumeIsolated { NSAccessibility.screenRect(fromView: self, rect: bounds) }
    }
}

private final class ChoiceNameHeaderCell: NSTableHeaderCell {
    var showsCheck = false
    override func drawInterior(withFrame cellFrame: NSRect, in controlView: NSView) {
        var frame = cellFrame
        if showsCheck { frame.origin.x += DS.Table.tickStep; frame.size.width -= DS.Table.tickStep }
        super.drawInterior(withFrame: frame, in: controlView)
    }
}
