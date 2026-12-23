import AppKit
import SwiftUI
import Testing

@testable import MyMole

/// The main window's AppKit toolbar: a pane's tools become native items,
/// clicks reach the pane, and a chrome that comes again unchanged leaves
/// every item as it was.
@MainActor @Suite(.serialized)
struct MainToolbarTests {
    private final class Box {
        var ran: [String] = []
        var isOn = false
        var tab = 0
    }

    private func window() -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1_100, height: 700),
                              styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let split = NSSplitView(frame: window.contentView!.bounds)
        split.isVertical = true
        split.addArrangedSubview(NSView(frame: NSRect(x: 0, y: 0, width: 230, height: 700)))
        split.addArrangedSubview(NSView(frame: NSRect(x: 0, y: 0, width: 870, height: 700)))
        window.contentView = split
        return window
    }

    private func chrome(_ box: Box, subtitle: String = "Synthetic") -> PaneChrome {
        let isOn = Binding(get: { box.isOn }, set: { box.isOn = $0 })
        let tab = Binding(get: { box.tab }, set: { box.tab = $0 })
        return PaneChrome(title: "Pane", subtitle: subtitle, tools: [
            .choice("test.tab", "Section", selection: tab, options: [(0, "One"), (1, "Two")]),
            .button("test.run", "Run", symbol: "arrow.clockwise", help: "Run it") { box.ran.append("run") },
            .toggle("test.flag", "Flag", symbol: "flag", help: "Flag it", isOn: isOn),
            .menu("test.menu", "More", symbol: "ellipsis.circle", help: "More", primary: { box.ran.append("primary") }) {
                Button("Item") { box.ran.append("item") }
            },
        ])
    }

    @Test func changingMapToolsKeepsTheActiveSectionSelected() throws {
        let toolbar = MainToolbar()
        let window = window()
        defer { window.close() }
        toolbar.attach(to: window)
        let box = Box()
        let binding = Binding(get: { box.tab }, set: { box.tab = $0 })
        func show(_ index: Int, skipped: Bool = false) throws -> NSToolbarItemGroup {
            box.tab = index
            var options = [(0, "Browse"), (1, "Large Files"), (2, "Changes")]
            if skipped { options.append((3, "Skipped (1)")) }
            var tools = [PaneTool.choice("disk-map.section", "Section", selection: binding, options: options)]
            if index == 0 { tools.append(.button("map.chart", "Chart", symbol: "chart.pie", help: "Chart") {}) }
            tools.append(.button("map.refresh", "Refresh", symbol: "arrow.clockwise", help: "Refresh") {})
            toolbar.show(PaneChrome(title: "Disk Map", subtitle: "", tools: tools), environment: EnvironmentValues())
            window.layoutIfNeeded()
            let group = try #require(toolbar.toolbar.items.first { $0.itemIdentifier.rawValue == "tool.disk-map.section" } as? NSToolbarItemGroup)
            #expect(group.selectedIndex == index)
            #expect(group.isSelected(at: index))
            #expect(group.subitems.count == options.count)
            return group
        }
        let initial = try show(0)
        let refresh = toolbar.toolbar.items.last
        let files = try show(1)
        #expect(files === initial)
        #expect(toolbar.toolbar.items.last === refresh)
        // Simulate AppKit dropping the highlight when it reflows the toolbar.
        files.selectedIndex = 0
        _ = try show(1)
        _ = try show(2)
        _ = try show(0)
        _ = try show(3, skipped: true)
        _ = try show(1)
        toolbar.show(PaneChrome(title: "Other", subtitle: "", tools: []), environment: EnvironmentValues())
        _ = try show(2)
    }

    @Test func aPanesToolsBecomeNativeItemsThatReachThePane() throws {
        let toolbar = MainToolbar()
        let window = window()
        defer { window.close() }
        let box = Box()
        toolbar.attach(to: window)
        toolbar.show(chrome(box), environment: EnvironmentValues())
        window.orderFrontRegardless()
        window.layoutIfNeeded()
        window.displayIfNeeded()
        #expect(window.toolbar === toolbar.toolbar)
        let ids = toolbar.toolbar.items.map(\.itemIdentifier.rawValue)
        #expect(ids.contains("pane.title") && ids.contains("pane.history"))
        #expect(ids.filter { $0.hasPrefix("tool.") } == ["tool.test.tab", "tool.test.run", "tool.test.flag", "tool.test.menu"])
        #expect(toolbar.toolbar.centeredItemIdentifiers == [.init("tool.test.tab")])
        let run = try #require(toolbar.toolbar.items.first { $0.itemIdentifier.rawValue == "tool.test.run" })
        _ = run.target?.perform(run.action, with: run)
        let menu = try #require(toolbar.toolbar.items.first { $0.itemIdentifier.rawValue == "tool.test.menu" } as? NSMenuToolbarItem)
        _ = menu.target?.perform(menu.action, with: menu)
        #expect(box.ran == ["run", "primary"])
        let tab = try #require(toolbar.toolbar.items.first { $0.itemIdentifier.rawValue == "tool.test.tab" } as? NSToolbarItemGroup)
        tab.selectedIndex = 1
        _ = tab.target?.perform(tab.action, with: tab)
        #expect(box.tab == 1)
    }

    /// With room in the toolbar, a subtitle shows in full: the title's
    /// smallest width is for a crowded toolbar, not the width it's given.
    @Test func aSubtitleShowsInFullWhereTheToolbarHasRoom() async throws {
        let toolbar = MainToolbar()
        let window = window()
        defer { window.close() }
        window.setFrame(NSRect(x: 0, y: 0, width: 1_440, height: 700), display: false)
        toolbar.attach(to: window)
        let box = Box()
        let subtitle = "Caches, logs and tool downloads that are made again"
        toolbar.show(PaneChrome(title: "Pane", subtitle: subtitle, tools: [
            .button("test.run", "Run", symbol: "arrow.clockwise", help: "Run it") { box.ran.append("run") },
        ]), environment: EnvironmentValues())
        window.orderFrontRegardless()
        window.layoutIfNeeded()
        // The title is fitted once the update that showed it is done.
        try await Task.sleep(for: .milliseconds(50))
        window.layoutIfNeeded()
        window.displayIfNeeded()
        let item = try #require(toolbar.toolbar.items.first { $0.itemIdentifier.rawValue == "pane.title" })
        let labels = try #require((item.view as? NSStackView)?.arrangedSubviews.compactMap { $0 as? NSTextField })
        let label = try #require(labels.first { $0.stringValue == subtitle })
        #expect(label.frame.width >= label.intrinsicContentSize.width - 1, "subtitle \(label.frame.width) of \(label.intrinsicContentSize.width)")
    }

    /// Settings' tabs while a search shows sections from all of them.
    @Test func aChoiceWithoutAValueShowsNoSegmentAsChosen() throws {
        let toolbar = MainToolbar()
        let window = window()
        defer { window.close() }
        toolbar.attach(to: window)
        func show(_ value: Int?) {
            toolbar.show(PaneChrome(title: "Pane", subtitle: "", tools: [
                .choice("test.tab", "Section", selection: .constant(value), options: [(Optional(0), "First"), (Optional(1), "Second")]),
            ]), environment: EnvironmentValues())
        }
        show(1)
        let group = try #require(toolbar.toolbar.items.first { $0.itemIdentifier.rawValue == "tool.test.tab" } as? NSToolbarItemGroup)
        #expect(group.isSelected(at: 1))
        show(nil)
        #expect(!group.isSelected(at: 0) && !group.isSelected(at: 1))
        show(0)
        #expect(group.isSelected(at: 0) && !group.isSelected(at: 1))
    }

    /// The window's own toolbar has the sidebar's separator over a real split
    /// and a centred choice; neither may count as a tool without a place.
    @Test func aSubtitleShowsInFullBesideASidebarAndACentredChoice() async throws {
        let toolbar = MainToolbar()
        let window = window()
        defer { window.close() }
        let split = NSSplitViewController()
        split.addSplitViewItem(NSSplitViewItem(sidebarWithViewController: NSHostingController(rootView: Color.clear.frame(minWidth: 210))))
        split.addSplitViewItem(NSSplitViewItem(viewController: NSHostingController(rootView: Color.clear)))
        window.contentViewController = split
        window.setFrame(NSRect(x: 0, y: 0, width: 1_440, height: 700), display: false)
        toolbar.attach(to: window)
        let box = Box()
        let tab = Binding(get: { box.tab }, set: { box.tab = $0 })
        let subtitle = "What starts by itself, and the plug-ins that apps added"
        toolbar.show(PaneChrome(title: "Pane", subtitle: subtitle, tools: [
            .choice("test.tab", "Section", selection: tab, options: [(0, "First"), (1, "Second")]),
            .button("test.run", "Run", symbol: "arrow.clockwise", help: "Run it") { box.ran.append("run") },
        ]), environment: EnvironmentValues())
        window.orderFrontRegardless()
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(50))
        window.layoutIfNeeded()
        let labels = try #require((toolbar.toolbar.items.first { $0.itemIdentifier.rawValue == "pane.title" }?.view as? NSStackView)?
            .arrangedSubviews.compactMap { $0 as? NSTextField })
        let label = try #require(labels.first { $0.stringValue == subtitle })
        #expect(label.frame.width >= label.intrinsicContentSize.width - 1, "subtitle \(label.frame.width) of \(label.intrinsicContentSize.width)")
    }

    /// In a crowded toolbar the subtitle gives way before any tool leaves
    /// for the overflow menu, and the title stays whole.
    @Test func aCrowdedToolbarKeepsItsToolsAndCutsTheSubtitle() async throws {
        let toolbar = MainToolbar()
        let window = window()
        defer { window.close() }
        window.setFrame(NSRect(x: 0, y: 0, width: 980, height: 700), display: false)
        toolbar.attach(to: window)
        let box = Box()
        let tab = Binding(get: { box.tab }, set: { box.tab = $0 })
        let subtitle = "Caches, logs and tool downloads that are made again"
        let buttons = (0..<6).map { i in PaneTool.button("test.b\(i)", "Tool \(i)", symbol: "arrow.clockwise", help: "Tool \(i)") { box.ran.append("b\(i)") } }
        let tools = [PaneTool.choice("test.tab", "Section", selection: tab, options: [(0, "Browse"), (1, "Large Files"), (2, "Changes"), (3, "Skipped (1)")])] + buttons
        // What fits beside a title with nothing under it is what must still fit.
        toolbar.show(PaneChrome(title: "Pane Title", subtitle: "", tools: tools), environment: EnvironmentValues())
        window.orderFrontRegardless()
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(50))
        window.layoutIfNeeded()
        let fitting = try #require(toolbar.toolbar.visibleItems).count
        try #require(fitting < toolbar.toolbar.items.count, "the toolbar must be crowded for this to say anything")
        toolbar.show(PaneChrome(title: "Pane Title", subtitle: subtitle, tools: tools), environment: EnvironmentValues())
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(50))
        window.layoutIfNeeded()
        window.displayIfNeeded()
        let visible = try #require(toolbar.toolbar.visibleItems)
        #expect(visible.count == fitting, "\(visible.count) of \(fitting) items still shown")
        let shown = try #require((toolbar.toolbar.items.first { $0.itemIdentifier.rawValue == "pane.title" }?.view as? NSStackView))
        #expect(shown.frame.width <= MainToolbar.compactTitleWidth + 8, "title \(shown.frame.width) wide")
        let item = try #require(toolbar.toolbar.items.first { $0.itemIdentifier.rawValue == "pane.title" })
        let labels = try #require((item.view as? NSStackView)?.arrangedSubviews.compactMap { $0 as? NSTextField })
        let title = try #require(labels.first { $0.stringValue == "Pane Title" })
        #expect(title.frame.width >= title.intrinsicContentSize.width - 1)
    }

    /// A pane being taken away may be drawn once more after the next one
    /// came in; its tools must not come back.
    @Test func onlyThePaneShownLastSetsTheToolbar() throws {
        let toolbar = MainToolbar()
        let window = window()
        defer { window.close() }
        toolbar.attach(to: window)
        let leaving = NSView(), shown = NSView()
        toolbar.enter(leaving)
        toolbar.enter(shown)
        toolbar.show(PaneChrome(title: "Shown", subtitle: "", tools: [
            .button("shown.run", "Run", symbol: "play", help: "Run") {},
        ]), environment: EnvironmentValues(), from: shown)
        toolbar.show(PaneChrome(title: "Leaving", subtitle: "", tools: [
            .button("leaving.run", "Run", symbol: "play", help: "Run") {},
        ]), environment: EnvironmentValues(), from: leaving)
        toolbar.leave(leaving)
        let ids = toolbar.toolbar.items.map(\.itemIdentifier.rawValue)
        #expect(ids.contains("tool.shown.run") && !ids.contains("tool.leaving.run"))
        #expect(window.title == "Shown")
    }

    @Test func theSidebarButtonHidesAndShowsTheSidebar() throws {
        let toolbar = MainToolbar()
        let window = window()
        defer { window.close() }
        var toggled = 0
        toolbar.toggleSidebar = { toggled += 1 }
        toolbar.attach(to: window)
        let button = try #require(toolbar.toolbar.items.first { $0.itemIdentifier.rawValue == "pane.sidebar" })
        _ = button.target?.perform(button.action, with: button)
        #expect(toggled == 1)
    }

    /// Another set of tools rebuilds the items; every rebuilt item shows its
    /// symbol and label at once, not only after it was used.
    @Test func rebuiltItemsShowTheirSymbolsAndLabels() throws {
        let toolbar = MainToolbar()
        let window = window()
        defer { window.close() }
        let box = Box()
        toolbar.attach(to: window)
        toolbar.show(chrome(box), environment: EnvironmentValues())
        var tools = chrome(box).tools
        tools.insert(.button("test.extra", "Extra", symbol: "plus", help: "Extra") {}, at: 1)
        toolbar.show(PaneChrome(title: "Pane", subtitle: "Synthetic", tools: tools), environment: EnvironmentValues())
        toolbar.show(chrome(box), environment: EnvironmentValues())
        for tool in chrome(box).tools where !tool.symbol.isEmpty {
            let item = try #require(toolbar.toolbar.items.first { $0.itemIdentifier.rawValue == "tool.\(tool.id)" })
            let image = (item as? NSToolbarItemGroup)?.subitems.first?.image ?? item.image
            #expect(image != nil, "\(tool.id) has no symbol")
            #expect(item.label == tool.title, "\(tool.id) has no label")
            #expect(item.toolTip == tool.help, "\(tool.id) has no help")
        }
    }

    @Test func theSameChromeAgainChangesNoItem() throws {
        let toolbar = MainToolbar()
        let window = window()
        defer { window.close() }
        let box = Box()
        toolbar.attach(to: window)
        toolbar.show(chrome(box), environment: EnvironmentValues())
        let before = toolbar.toolbar.items.map(ObjectIdentifier.init)
        toolbar.show(chrome(box, subtitle: "Synthetic, later"), environment: EnvironmentValues())
        #expect(toolbar.toolbar.items.map(ObjectIdentifier.init) == before)
        box.isOn = true
        toolbar.show(chrome(box), environment: EnvironmentValues())
        let flag = try #require(toolbar.toolbar.items.first { $0.itemIdentifier.rawValue == "tool.test.flag" } as? NSToolbarItemGroup)
        #expect(flag.isSelected(at: 0))
        #expect(toolbar.toolbar.items.map(ObjectIdentifier.init) == before)
    }
}
