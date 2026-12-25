import AppKit
import SwiftUI

@MainActor package protocol UserColumnTable: AnyObject {
    var defaultHiddenColumns: Set<String> { get set }
    var columnViewport: ColumnViewport? { get set }
    /// The Size column doesn't fit beside the others without scrolling,
    /// so the name cells show the size on their second line (`FileNameCell`).
    var sizeOutOfView: Bool { get set }
}

extension NSTableView {
    package func columnVisibilityMenu() -> NSMenu {
        let menu = NSMenu(title: String(localized: "Columns"))
        menu.autoenablesItems = false
        for column in tableColumns {
            let fixed = column.identifier.rawValue == FileColumn.name.rawValue
            let item = ClosureMenuItem(column.title) { [weak self] in
                guard !fixed, let self else { return }
                column.isHidden.toggle()
                fitFlexibleColumn(FileColumn.name.rawValue)
                updateScrollableWidth()
                columnsChanged()
            }
            item.state = column.isHidden ? .off : .on
            item.isEnabled = !fixed
            menu.addItem(item)
        }
        menu.addItem(.separator())
        menu.addItem(ClosureMenuItem(String(localized: "Show All Columns")) { [weak self] in
            guard let self else { return }
            for column in tableColumns { column.isHidden = false }
            fitFlexibleColumn(FileColumn.name.rawValue)
            updateScrollableWidth()
            columnsChanged()
        })
        if let defaults = (self as? any UserColumnTable)?.defaultHiddenColumns {
            menu.addItem(ClosureMenuItem(String(localized: "Restore Default Columns")) { [weak self] in
                guard let self else { return }
                for column in tableColumns { column.isHidden = defaults.contains(column.identifier.rawValue) && column.identifier.rawValue != "name" }
                fitFlexibleColumn(FileColumn.name.rawValue)
                updateScrollableWidth()
                columnsChanged()
            })
        }
        addColumnWidthActions(to: menu)
        return menu
    }

    /// Read the actual header when the menu opens. A header click can
    /// override an earlier menu request without changing that request.
    package func fileSortMenu(_ select: @escaping (FileSortRequest) -> Void) -> NSMenu {
        let menu = NSMenu(title: String(localized: "Sort"))
        menu.autoenablesItems = false
        let current = sortDescriptors.first
        func option(_ title: LocalizedStringResource, _ column: FileColumn, ascending: Bool) {
            guard tableColumns.contains(where: { $0.identifier.rawValue == column.rawValue }) else { return }
            let item = ClosureMenuItem(String(localized: title)) {
                select(FileSortRequest(column: column, ascending: ascending))
            }
            item.state = current?.key == column.rawValue && current?.ascending == ascending ? .on : .off
            menu.addItem(item)
        }
        option("Largest First", .size, ascending: false)
        option("Smallest First", .size, ascending: true)
        option("Newest First", .modified, ascending: false)
        option("Oldest First", .modified, ascending: true)
        option("Name, A to Z", .name, ascending: true)
        option("Kind", .kind, ascending: true)
        option("Most Files First", .items, ascending: false)
        return menu
    }

    package func addColumnSubmenu(to menu: NSMenu) {
        if !menu.items.isEmpty { menu.addItem(.separator()) }
        let item = NSMenuItem(title: String(localized: "Columns"), action: nil, keyEquivalent: "")
        item.submenu = columnVisibilityMenu()
        menu.addItem(item)
    }

    package func populateColumnHeader(_ menu: NSMenu) {
        menu.removeAllItems()
        menu.autoenablesItems = false
        for item in columnVisibilityMenu().items { item.menu?.removeItem(item); menu.addItem(item) }
    }
}

/// The first choices of a list's View menu, such as Tree and List.
package struct TableViewChoice {
    let title: String
    let symbol: String
    let isOn: Bool
    let isEnabled: Bool
    let choose: () -> Void

    package init(title: String, symbol: String, isOn: Bool, isEnabled: Bool, choose: @escaping () -> Void) {
        self.title = title
        self.symbol = symbol
        self.isOn = isOn
        self.isEnabled = isEnabled
        self.choose = choose
    }
}

/// A visible alternative to the native header menu, scoped to this list
/// in this window: its columns or, with `views`, one View menu with how the
/// list is shown, its order and its columns. Only existing table views are
/// inspected, never their data.
package struct TableColumnsButton: NSViewRepresentable {
    /// What a View menu holds besides the columns.
    package struct Views {
        let choices: [TableViewChoice]
        let help: String
        let sort: (FileSortRequest) -> Void

        package init(choices: [TableViewChoice], help: String, sort: @escaping (FileSortRequest) -> Void) {
            self.choices = choices
            self.help = help
            self.sort = sort
        }
    }

    package let scope: String
    private let views: Views?

    package init(scope: String, views: Views? = nil) {
        self.scope = scope
        self.views = views
    }

    package func makeCoordinator() -> Coordinator { Coordinator(scope, views: views) }
    package func makeNSView(context: Context) -> NSPopUpButton {
        let button = NSPopUpButton(frame: .zero, pullsDown: true)
        button.bezelStyle = .rounded
        button.autoenablesItems = false
        button.altersStateOfSelectedItem = false
        button.toolTip = views?.help ?? String(localized: "Show or hide columns. You can also right-click a column heading.")
        button.setAccessibilityLabel(views == nil ? String(localized: "Show or Hide Columns") : String(localized: "View"))
        context.coordinator.button = button
        let menu = NSMenu(title: context.coordinator.title)
        menu.autoenablesItems = false
        menu.delegate = context.coordinator
        button.menu = menu
        context.coordinator.setTitle(in: menu)
        updateNSView(button, context: context)
        return button
    }
    package func updateNSView(_ button: NSPopUpButton, context: Context) {
        context.coordinator.scope = scope
        context.coordinator.views = views
        let identifier = (views == nil ? "columns." : "view.") + scope
        if button.accessibilityIdentifier() != identifier { button.setAccessibilityIdentifier(identifier) }
        let size = context.environment.controlSize.appKitSize
        let font = NSFont.systemFont(ofSize: NSFont.systemFontSize(for: size))
        if button.controlSize != size { button.controlSize = size }
        if button.font != font { button.font = font }
    }
    package func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSPopUpButton, context: Context) -> CGSize? { nsView.fittingSize }

    package static func table(in view: NSView, scope: String) -> NSTableView? {
        guard !view.isHidden else { return nil }
        if let table = view as? NSTableView,
           table.autosaveName == scope || table.autosaveName == scope + ".paged" { return table }
        for child in view.subviews { if let found = table(in: child, scope: scope) { return found } }
        return nil
    }

    @MainActor package final class Coordinator: NSObject, NSMenuDelegate {
        package var scope: String
        package weak var button: NSPopUpButton?
        var views: Views?
        var title: String { views == nil ? String(localized: "Columns") : String(localized: "View") }
        package init(_ scope: String, views: Views? = nil) {
            self.scope = scope
            self.views = views
        }

        package func setTitle(in menu: NSMenu) {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.image = NSImage(systemSymbolName: views == nil ? "tablecells" : "slider.horizontal.3", accessibilityDescription: nil)
            item.isHidden = true
            menu.addItem(item)
        }

        package func menuNeedsUpdate(_ menu: NSMenu) {
            menu.removeAllItems()
            setTitle(in: menu)
            let table = button?.window?.contentView.flatMap { TableColumnsButton.table(in: $0, scope: scope) }
            guard let views else {
                guard let options = table?.columnVisibilityMenu() else { return }
                for item in options.items { options.removeItem(item); menu.addItem(item) }
                return
            }
            Self.fill(menu, views: views, table: table)
        }

        /// How the list is shown comes first and needs no table; its order
        /// and columns are those of the list on screen now.
        package static func fill(_ menu: NSMenu, views: Views, table: NSTableView?) {
            for choice in views.choices {
                let item = ClosureMenuItem(choice.title) { choice.choose() }
                item.image = NSImage(systemSymbolName: choice.symbol, accessibilityDescription: nil)
                item.state = choice.isOn ? .on : .off
                item.isEnabled = choice.isEnabled
                menu.addItem(item)
            }
            guard let table else { return }
            menu.addItem(.separator())
            let sort = NSMenuItem(title: String(localized: "Sort"), action: nil, keyEquivalent: "")
            sort.submenu = table.fileSortMenu(views.sort)
            menu.addItem(sort)
            let columns = NSMenuItem(title: String(localized: "Columns"), action: nil, keyEquivalent: "")
            columns.submenu = table.columnVisibilityMenu()
            menu.addItem(columns)
        }
    }
}
