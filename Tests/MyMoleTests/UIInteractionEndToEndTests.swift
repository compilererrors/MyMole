#if DEBUG
import MyMoleDesign
import AppKit
import CoreTransferable
import SwiftUI
import Synchronization
import Testing

@testable import MyMole
import StorageKit
@testable import StorageCore
@testable import StorageCleanup

@MainActor @Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["MYMOLE_UI_E2E"] == "1"))
struct UIInteractionEndToEndTests {
    @Test func dialogWindowControlsCloseTheSheetOnlyWhenAllowed() async throws {
        let files = try EndToEndFixture()
        let geometry = DialogActionGeometry()
        let ui = UIInteractionWindow(DialogControlFixture(geometry: geometry))
        defer { ui.close() }
        try await ui.settle()
        try #require(try ui.element("synthetic.dialog.open").accessibilityPerformPress())
        try await files.wait { ui.window.attachedSheet != nil }
        try await ui.settle()

        let close = try #require(try ui.element("dialog.close").object as? NSButton)
        let sheet = try #require(ui.window.attachedSheet)
        #expect(close.window === sheet)
        #expect(close.frame.width > 0 && close.frame.height > 0)
        let buttons = try #require(close.superview?.subviews.compactMap { $0 as? NSButton })
        #expect(buttons.count == 3 && buttons.allSatisfy { !$0.isEnabled })
        let title = try ui.element("dialog.title").accessibilityFrame()
        let message = try ui.element("dialog.message").accessibilityFrame()
        let accessory = try ui.element("synthetic.dialog.accessory").accessibilityFrame()
        #expect(abs(title.union(message).midY - accessory.midY) <= 1.5)
        try await files.wait { geometry.frames.count == 4 }
        for action in ["secondary", "primary"] {
            let button = try #require(geometry.frames[action])
            let label = try #require(geometry.frames[action + ".label"])
            #expect(label.width > 0 && label.height > 0)
            #expect(abs(label.midX - button.midX) <= 1.5 && abs(label.midY - button.midY) <= 1.5)
        }
        close.performClick(nil)
        #expect(ui.window.attachedSheet === sheet)

        try #require(try ui.element("synthetic.dialog.allowClose").accessibilityPerformPress())
        try await files.wait { close.isEnabled }
        #expect(buttons.filter(\.isEnabled) == [close])
        close.performClick(nil)
        try await files.wait { ui.window.attachedSheet == nil }
        #expect(ui.window.isVisible)
        print("ui-e2e dialog.window-controls-close-and-busy-state")
    }

    private final class DialogActionGeometry {
        var frames: [String: CGRect] = [:]
    }

    private struct DialogControlFixture: View {
        let geometry: DialogActionGeometry
        @State private var presenting = false
        @State private var canClose = false

        var body: some View {
            Button("Open test dialog") { presenting = true }
                .accessibilityIdentifier("synthetic.dialog.open")
                .sheet(isPresented: $presenting) {
                    DSDialog("Example review", message: "Review these changes.\nUse the actions below.",
                             symbol: "checkmark", width: 440, canClose: canClose) {
                        Text("Example content")
                    } actions: {
                        measure("secondary") {
                            Button {} label: { measure("secondary.label") { Text("Review") } }
                        }
                        measure("primary") {
                            Button { canClose = true } label: { measure("primary.label") { Text("Allow Closing") } }
                                .primaryAction()
                                .accessibilityIdentifier("synthetic.dialog.allowClose")
                        }
                    }
                    .accessory {
                        Button("Options") {}
                            .accessibilityIdentifier("synthetic.dialog.accessory")
                    }
                    .coordinateSpace(name: "synthetic.dialog.geometry")
                }
        }

        private func measure<Content: View>(_ key: String, @ViewBuilder _ content: () -> Content) -> some View {
            content().onGeometryChange(for: CGRect.self) { proxy in
                proxy.frame(in: .named("synthetic.dialog.geometry"))
            } action: { frame in
                geometry.frames[key] = frame
            }
        }
    }

    @Test func diskMapBarKeepsItsPlaceAndOpensTheFolderAtItsRank() async throws {
        let files = try EndToEndFixture()
        let root = Folder(name: "Map", parent: nil, rootPath: "/synthetic/map")
        let first = Folder(name: "First", parent: root)
        let nested = Folder(name: "Nested", parent: first)
        let second = Folder(name: "Second", parent: root)
        nested.ownBytes[.other] = 4 << 20
        second.ownBytes[.other] = 1 << 20
        first.subfolders = [nested]
        root.subfolders = [first, second]
        root.finish()
        let model = StorageModel()
        model.present(root, rootPath: root.path, index: ScanIndex(root), large: [], opened: ("fixture", .distantPast))
        let ui = UIInteractionWindow(BarsChart(model: model).defaultAppStorage(testDefaults(in: files.root)))
        defer { ui.close() }
        try await ui.settle()

        let id = "disk-map.bar.0"
        let firstBar = try ui.element(id)
        let frame = firstBar.accessibilityFrame()
        try #require(frame.width > 0 && frame.height > 0)
        try #require(firstBar.accessibilityPerformPress())
        try await files.wait { model.current === first }
        try await ui.settle()

        let nestedBar = try ui.element(id)
        #expect(abs(nestedBar.accessibilityFrame().midY - frame.midY) <= 1)
        try #require(nestedBar.accessibilityPerformPress())
        try await files.wait { model.current === nested }
        print("ui-e2e storage.bars.rank-navigation")
    }

    @Test func chooseUnusedFollowsTheSettingAndOnlyTicksRows() async throws {
        let files = try EndToEndFixture()
        let defaults = testDefaults(in: files.root)
        defaults.set(DiskFolderView.list.rawValue, forKey: "diskMap.folderView")
        let settings = UIInteractionWindow(UnusedDaysSection().padding(24).defaultAppStorage(defaults), width: 600, height: 240)
        defer { settings.close() }
        try await settings.settle()
        // What a click on the upper arrow ends in: one step up, then the action.
        // The stepper tracks the pointer in a loop of its own, which posted events don't reach.
        let stepper = try #require(settings.views(NSStepper.self).first)
        stepper.doubleValue += stepper.increment
        try #require(stepper.sendAction(stepper.action, to: stepper.target))
        settings.settleTracking()
        #expect(UnusedChoice.days(in: defaults) == 270)

        let mapPath = files.home + "/Map"
        for (name, age) in [("Old/item.bin", 400.0), ("Middle/item.bin", 200.0), ("Recent/item.bin", 3.0),
                            ("Repository/.git/HEAD", 400.0), ("Partial/item.bin", 400.0), ("Partial/Skipped/item.bin", 400.0)] {
            let path = try files.file("Map/" + name)
            try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-age * 86_400)], ofItemAtPath: path)
        }
        let before = try files.contents()
        let root = await Task.detached {
            StorageScanner.scan(path: mapPath, workers: 1, skip: [mapPath + "/Partial/Skipped"]).root
        }.value
        try #require(root.subfolders.first { $0.name == "Old" }?.riskComplete == true)
        try #require(root.subfolders.first { $0.name == "Partial" }?.riskComplete == false)
        try #require(root.subfolders.first { $0.name == "Repository" }?.canChooseByAge == false)
        let model = StorageModel()
        model.protections = files.protections
        model.openedSince = { _, _ in [] }
        model.present(root, rootPath: root.path, index: ScanIndex(root), large: [], opened: nil)
        let ui = UIInteractionWindow(InspectorList(model: model).defaultAppStorage(defaults), width: 520, height: 700)
        defer { ui.close() }
        try await ui.settle()
        try #require(try ui.element("disk.choose-unused").accessibilityPerformPress())
        // Nothing is ticked until the question is answered: Cancel leaves it all as it was.
        try await files.wait { model.unusedOffer != nil }
        try await ui.settle()
        #expect(try ui.element("confirmation.cancel").accessibilityPerformPress())
        try await files.wait { model.unusedOffer == nil }
        #expect(model.marked.isEmpty)
        try #require(try ui.element("disk.choose-unused").accessibilityPerformPress())
        try await files.wait { model.unusedOffer != nil }
        try await ui.settle()
        #expect(try ui.element("confirmation.accept").accessibilityPerformPress())
        try await files.wait { !model.marked.isEmpty }
        #expect(Set(model.marked.keys) == [root.path + "/Old"])
        #expect(model.selection.isEmpty)
        #expect(try files.contents() == before)
        print("ui-e2e storage.choose-unused.setting-and-ticks")
    }

    @Test func resizeReturningToOriginDoesNotClickAndShortDragsDoNotLeakState() async throws {
        let files = try EndToEndFixture()
        let state = UIStatusPreferences(defaults: testDefaults(in: files.root))
        let ui = UIInteractionWindow(UIStatusFixtureView(preferences: state))
        let diskState = UISplitPreferences()
        let disk = UIInteractionWindow(UIDiskSplitFixtureView(preferences: diskState))
        defer { ui.close(); disk.close() }
        try await ui.settle()
        try await disk.settle()
        let saved = state.layout
        let handle = try #require(ui.element("status.resize.cpu").object as? HorizontalDragHandleView)
        let start = NSPoint(x: handle.bounds.midX, y: handle.bounds.midY)
        try ui.trackMouse(in: handle, from: start, through: [NSPoint(x: start.x + 90, y: start.y), start])
        ui.settleTracking()
        #expect(state.layout == saved)
        try disk.drag("storage.list-width", by: NSSize(width: 3, height: 0))
        #expect(abs(diskState.width - 437) < 0.5)
        try disk.drag("storage.list-width", by: NSSize(width: -40, height: 0))
        #expect(abs(diskState.width - 477) < 0.5)
        print("ui-e2e resize.return-and-short-drag-state")
    }
    @Test func maximumPerformanceRestoresCustomChoicesAcrossReopen() async throws {
        let files = try EndToEndFixture()
        let defaults = testDefaults(in: files.root)
        defaults.set(false, forKey: LoadingSettings.prefetchKey)
        defaults.set(true, forKey: MemoryRelief.defaultsKey)
        func window() -> UIInteractionWindow {
            UIInteractionWindow(DSFormGrid {
                MaximumPerformanceControl()
                ListPreparationControl()
            }.padding(24).defaultAppStorage(defaults), width: 660, height: 330)
        }
        let first = window()
        defer { first.close() }
        try await first.settle()
        let mode = "settings.maximum-performance"
        let preparation = "settings.prepare-deep-clean"
        try #require(try first.element(mode).accessibilityPerformPress())
        try await first.settle()
        #expect(PerformanceLevel.current(in: defaults) == .balanced)
        #expect(Responsiveness.saved(in: defaults) == .balanced)
        #expect(ResultSize.current(in: defaults) == .balanced)
        #expect(defaults.object(forKey: PerformancePreset.preparationKey) as? Bool == false)
        defaults.set(PerformanceLevel.light.rawValue, forKey: PerformanceLevel.defaultsKey)
        defaults.set(Responsiveness.automatic.rawValue, forKey: Responsiveness.defaultsKey)
        try await first.settle()
        try #require(try first.element(mode).accessibilityPerformPress())
        try await first.settle()
        #expect(PerformanceLevel.current(in: defaults) == .full)
        #expect(PerformanceLevel.inEffect(in: defaults, lowPower: false, thermal: .serious) == .balanced)
        #expect(Responsiveness.saved(in: defaults) == .maximum)
        #expect(ResultSize.current(in: defaults) == .maximum)
        #expect(defaults.bool(forKey: PerformancePreset.preparationKey))
        #expect(MemoryRelief.isOn(in: defaults) && !LoadingSettings.prefetch(in: defaults))
        first.window.orderOut(nil)
        let reopened = window()
        defer { reopened.close() }
        try await reopened.settle()
        try #require(try reopened.element(mode).accessibilityPerformPress())
        try await reopened.settle()
        #expect(PerformanceLevel.current(in: defaults) == .light)
        #expect(Responsiveness.saved(in: defaults) == .automatic)
        #expect(ResultSize.current(in: defaults) == .balanced)
        #expect(!defaults.bool(forKey: PerformancePreset.preparationKey))
        try #require(try reopened.element(preparation).accessibilityPerformPress())
        try await reopened.settle()
        #expect(defaults.bool(forKey: PerformancePreset.preparationKey))
        #expect(PerformanceLevel.current(in: defaults) == .light)
        try #require(try reopened.element(mode).accessibilityPerformPress())
        try await reopened.settle()
        #expect(defaults.data(forKey: PerformancePreset.returnKey) != nil)
        try #require(try reopened.element(preparation).accessibilityPerformPress())
        try await reopened.settle()
        #expect(defaults.data(forKey: PerformancePreset.returnKey) == nil)
        #expect(!defaults.bool(forKey: PerformancePreset.preparationKey))
        for _ in 0..<2 {
            try #require(try reopened.element(mode).accessibilityPerformPress())
            try await reopened.settle()
        }
        #expect(!defaults.bool(forKey: PerformancePreset.preparationKey))
        #expect(PerformanceLevel.current(in: defaults) == .full)
        #expect(ResultSize.current(in: defaults) == .maximum)
        #expect(Responsiveness.saved(in: defaults) == .maximum)
        #expect(MemoryRelief.isOn(in: defaults) && !LoadingSettings.prefetch(in: defaults))
        print("ui-e2e settings.maximum-performance.restore")
    }

    @Test func scanSpeedAccessibilityResetAndPersistence() async throws {
        let files = try EndToEndFixture()
        let before = try files.contents()
        let state = UIScanSpeedPreferences(defaults: testDefaults(in: files.root))
        state.value = 1
        let ui = UIInteractionWindow(ScanSpeedControl(performance: state.binding).padding(24), width: 600, height: 240)
        defer { ui.close() }
        try await ui.settle()
        for expected in 2...PerformanceLevel.allCases.count {
            try ui.element("settings.scan-speed").adjust(1)
            ui.settleTracking()
            #expect(state.value == expected)
        }
        #expect(state.value == PerformanceLevel.hyperspeed.rawValue)
        // Maximum, one below Hyperspeed, is the default, so Reset appears away from it.
        try ui.element("settings.scan-speed").adjust(-1)
        ui.settleTracking()
        #expect(state.value == PerformanceLevel.full.rawValue)
        try ui.element("settings.scan-speed").adjust(-1)
        ui.settleTracking()
        #expect(state.value == PerformanceLevel.fast.rawValue)
        #expect(try ui.element("settings.scan-speed.reset").accessibilityPerformPress())
        ui.settleTracking()
        #expect(state.value == PerformanceLevel.standard.rawValue)
        #expect(UIScanSpeedPreferences(defaults: testDefaults(in: files.root)).value == state.value)
        #expect(try files.contents() == before)
        print("ui-e2e settings.scan-speed.accessibility-reset-persistence")
    }
    @Test func uninstallConfirmationMovesOnlyOwnedFixtureAndUndoRestoresBytes() async throws {
        let files = try EndToEndFixture()
        let path = try files.app()
        let kept = try files.file("Documents/never-selected.bin")
        _ = try files.file("Library/Caches/com.example.SyntheticEditor/cache.bin")
        let before = try files.contents()
        let model = AppsModel(home: files.home, folders: [files.home + "/Applications"],
                              base: files.root.appending(path: "apps"), logURL: files.log,
                              recycle: { paths in Trasher.moveToTrash(paths, through: .init(still: { _ in true }, protections: TrashGate.keepsNothing), backend: files.backend) },
                              isRunning: { _ in false }, otherCopies: { _ in [] },
                              system: .init(base: files.home + "/System", isReady: { false }, remove: { _, _, _, _ in .init() }),
                              trash: files.backend, protections: files.protections, imageOf: { _ in nil },
                              eject: { _ in "Disabled in UI verification" }, identityReaders: .init(groups: { _ in [] }), runtimeRoots: [])
        model.jobs = files.jobs
        model.load()
        await model.loadJob?.value
        let app = try #require(model.apps.first)
        _ = await model.leftovers(for: app)
        let ui = UIInteractionWindow(UninstallSheet(model: model, app: app).defaultAppStorage(testDefaults(in: files.root)), width: 760)
        defer { ui.close() }
        try await ui.settle()
        #expect(try ui.element("uninstall.submit").accessibilityPerformPress())
        try await ui.settle()
        #expect(try ui.element("confirmation.cancel").accessibilityPerformPress())
        try await files.wait { ui.window.sheets.isEmpty }
        try await ui.settle()
        #expect(try files.contents() == before)
        #expect(try ui.element("uninstall.submit").accessibilityPerformPress())
        try await ui.settle()
        #expect(try ui.element("confirmation.accept").accessibilityPerformPress())
        try await files.wait { !model.uninstalling && !files.exists(path) }
        #expect(files.exists(kept) && model.canUndo)
        model.undoUninstall()
        await model.undoJob?.value
        try await files.wait { files.exists(path) }
        #expect(try files.contents() == before)
        print("ui-e2e uninstall.confirm-cancel-owned-trash-restore")
    }
    @Test func inspectorNativeDividerMouseTracking() async throws {
        _ = try EndToEndFixture()
        let controller = InspectorSplitController(content: AnyView(Text("Synthetic results")), inspector: AnyView(Text("Synthetic inspector")))
        let ui = UIInteractionWindow(Text("Synthetic workspace"), width: 1_200, height: 600)
        ui.window.contentViewController = controller
        defer { ui.close() }
        controller.view.setFrameSize(NSSize(width: 1_200, height: 600))
        try await ui.settle()
        let split = controller.splitView
        let identities = controller.children.map(ObjectIdentifier.init)
        let initial = controller.inspector.view.frame.width
        let start = NSPoint(x: controller.content.view.frame.maxX + 0.5, y: split.bounds.midY)
        let widths: [CGFloat] = [460, 500, 520, 480]
        try ui.trackMouse(in: split, from: start, through: widths.map {
            NSPoint(x: split.bounds.width - split.dividerThickness - $0 + 0.5, y: start.y)
        })
        #expect(abs(controller.inspector.view.frame.width - 480) <= 2)
        #expect(abs(controller.inspector.view.frame.width - initial) > 20)
        split.setFrameSize(NSSize(width: 721, height: 600))
        split.adjustSubviews()
        split.setFrameSize(NSSize(width: 1_200, height: 600))
        split.adjustSubviews()
        #expect(abs(controller.inspector.view.frame.width - 480) <= 2)
        #expect(controller.children.map(ObjectIdentifier.init) == identities)
        #expect(!split.inLiveResize)
        print("ui-e2e inspector.divider.mouse-width-restoration")
    }

    @Test func tableNativeHeadersMenusSelectionAndKeyboard() async throws {
        let files = try EndToEndFixture()
        let contentBefore = try files.contents()
        let f = try await UINativeTableFixture(defaults: testDefaults(in: files.root))
        defer { f.close() }
        let column = f.table.tableColumns[1]
        let width = column.width
        let otherWidths = f.table.tableColumns.dropFirst(2).map(\.width)
        try f.resizeColumn(1, by: 70)
        #expect(column.width >= width + 60)
        #expect(f.table.tableColumns.dropFirst(2).map(\.width) == otherWidths)
        let order = f.table.tableColumns.map(\.identifier)
        try f.reorderColumn(1, to: 2)
        try f.reorderColumn(2, to: 1)
        #expect(f.table.tableColumns.map(\.identifier) == order)
        #expect(column.width >= width + 60)
        try f.invokeMenu(column.title)
        #expect(column.isHidden)
        try f.invokeMenu(String(localized: "Show All Columns"))
        #expect(!column.isHidden)
        #expect(column.width >= width + 60)
        try f.invokeMenu(String(localized: "Fit Visible Contents"))
        #expect(f.table.tableColumns.allSatisfy { $0.width >= $0.minWidth && $0.width <= $0.maxWidth })
        let rows = try #require(f.table.perform(NSSelectorFromString("accessibilityRows"))?.takeUnretainedValue() as? NSArray)
        try #require(rows.count > 2)
        _ = f.table.perform(NSSelectorFromString("setAccessibilitySelectedRows:"), with: [rows[2]])
        #expect(f.table.selectedRow == 2)
        f.ui.window.makeFirstResponder(f.table)
        try f.ui.key(51, characters: "\u{7f}")
        #expect(f.marks.count == 1)
        #expect(try files.contents() == contentBefore)
        print("ui-e2e table.header-mouse-reorder-menu-selection-keyboard")
    }

    @Test func developerToolsShowsBlockedReasonsAndLetsEligibleRowsBeChosen() async throws {
        let files = try EndToEndFixture()
        _ = try files.file(".android/avd/Example.ini", data: Data())
        _ = try files.file(".android/avd/Example.avd/config.ini", data: Data("avd.ini.displayname=Example Device".utf8))
        let model = developerToolsModel(home: files.home)
        let ui = UIInteractionWindow(DevToolsSheet(model: model).defaultAppStorage(testDefaults(in: files.root)))
        defer { ui.close() }
        try await files.wait { model.listing != nil && ui.views(FileTableView.self).first != nil }
        let table = try #require(ui.views(FileTableView.self).first)
        let coordinator = try #require(table.coordinator)
        coordinator.setPresentationActive(true)
        try await ui.settle()

        func select(_ row: Int) { table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false) }
        func checkbox(_ row: Int) throws -> NSButton {
            let column = table.column(withIdentifier: .init("name"))
            let cell = try #require(table.view(atColumn: column, row: row, makeIfNecessary: true) as? FileNameCell)
            return try #require(cell.subviews.compactMap { $0 as? NSButton }.first)
        }
        func invoke(_ title: String, on row: Int) throws {
            let rect = table.rect(ofRow: row)
            let point = table.convert(NSPoint(x: rect.minX + 80, y: rect.midY), to: nil)
            let menu = try #require(table.menu(for: try ui.event(.rightMouseDown, at: point)))
            menu.delegate?.menuNeedsUpdate?(menu)
            menu.update()
            let item = try #require(menu.items.first { $0.title == title }, "Missing \(title) in \(menu.items.map(\.title))")
            menu.performActionForItem(at: menu.index(of: item))
        }
        let protected = try #require(coordinator.shown.firstIndex { $0.name == "iOS 91.0 runtime" })
        select(protected)
        try await ui.settle()
        #expect(try !checkbox(protected).isEnabled)
        let details = try ui.element("devtools.rowReason").object as AnyObject
        let reason = String(localized: "Shut down the simulators using this runtime, then refresh.")
        let value: String? = details.accessibilityValue?()
        let reasonText = value ?? details.accessibilityLabel?() ?? details.accessibilityTitle?()
        #expect(reasonText?.contains(reason) == true)
        let nameFrame = try ui.element("devtools.rowName").accessibilityFrame()
        let reasonFrame = try ui.element("devtools.rowReason").accessibilityFrame()
        let detailsAction = try ui.element("devtools.details").accessibilityFrame()
        #expect(abs(nameFrame.union(reasonFrame).midY - detailsAction.midY) <= 1.5)
        #expect(!coordinator.keyboardMenu().items.contains { $0.title == String(localized: "Choose for Removal") })
        #expect(model.chosen.isEmpty)
        try invoke(String(localized: "Details"), on: protected)
        try await files.wait { ui.window.attachedSheet != nil }
        try await ui.settle()
        let name = try ui.element("devtools.details.name").object as AnyObject
        let detailName: String? = name.accessibilityValue?()
        #expect((name.accessibilityLabel?() ?? detailName) == "iOS 91.0 runtime")
        let close = try #require(ui.elements().filter { $0.accessibilityIdentifier() == "dialog.close" }
            .compactMap { $0.object as? NSButton }.first { $0.window === ui.window.attachedSheet })
        close.performClick(nil)
        try await files.wait { ui.window.attachedSheet == nil }
        #expect(table.selectedRow == protected)

        let eligible = try #require(coordinator.shown.firstIndex { $0.name == "iOS 92.0 runtime" })
        let eligibleID = coordinator.shown[eligible].id
        let check = try checkbox(eligible)
        try #require(check.isEnabled)
        check.performClick(nil)
        try await ui.settle()
        #expect(model.chosen == [eligibleID])
        select(eligible)
        try invoke(String(localized: "Uncheck All Listed"), on: eligible)
        try await ui.settle()
        #expect(model.chosen.isEmpty)
        try invoke(String(localized: "Choose for Removal"), on: eligible)
        try await ui.settle()
        #expect(model.chosen == [eligibleID])
        try invoke(String(localized: "Unchoose"), on: eligible)
        try await ui.settle()
        #expect(model.chosen.isEmpty && check.state == .off)
        ui.window.makeFirstResponder(table)
        try ui.key(51, characters: "\u{7f}")
        try await ui.settle()
        #expect(model.chosen == [eligibleID])

        let android = try #require(coordinator.shown.firstIndex { $0.name == "Example Device" })
        select(android)
        try await ui.settle()
        #expect(coordinator.selectedPaths == [files.home + "/.android/avd/Example.avd"])
        #expect(coordinator.keyboardMenu().items.contains { $0.title == String(localized: "Show in Finder") })
        #expect(!ui.elements().contains { $0.accessibilityIdentifier() == "devtools.rowChoice" })

        let orphan = try #require(coordinator.shown.firstIndex { $0.name == "Example Tablet" })
        let orphanID = coordinator.shown[orphan].id
        select(orphan)
        try await ui.settle()
        try #require(try ui.element("devtools.rowChoice").accessibilityPerformPress())
        try await ui.settle()
        #expect(model.chosen.contains(orphanID))
        try #require(try ui.element("devtools.rowChoice").accessibilityPerformPress())
        try await ui.settle()
        #expect(!model.chosen.contains(orphanID))
        select(android)
        try await ui.settle()
        let orphanCheck = try checkbox(orphan)
        try #require(orphanCheck.isEnabled)
        let center = NSPoint(x: orphanCheck.bounds.midX, y: orphanCheck.bounds.midY)
        let point = orphanCheck.convert(center, to: nil)
        let hit = ui.host.superview?.convert(point, from: nil) ?? point
        let target = ui.host.hitTest(hit)
        try #require(target === orphanCheck, "Checkbox click was routed to \(String(describing: target.map { type(of: $0) }))")
        try ui.trackMouse(in: orphanCheck, from: center, through: [center])
        ui.settleTracking()
        #expect(model.chosen.contains(orphanID))
        #expect(table.tableColumn(withIdentifier: .init("name"))!.width > table.visibleRect.width / 2)
        #expect(model.report == nil)
        print("ui-e2e devtools.disabled-reason-checkbox-menu-keyboard")
    }

    @Test func simulatorRuntimeRemovalShowsTheConsequenceAndCanBeCancelled() async throws {
        let files = try EndToEndFixture()
        let model = developerToolsModel(home: files.home)
        let ui = UIInteractionWindow(DevToolsSheet(model: model).defaultAppStorage(testDefaults(in: files.root)))
        defer { ui.close() }
        try await files.wait { model.listing != nil && model.canChangeChoices }
        let runtime = try #require(model.listing?.items.first { $0.hasDependentSimulators })
        model.toggle(runtime.id)
        try await ui.settle()
        try #require(try ui.element("devtools.remove").accessibilityPerformPress())
        try await files.wait { ui.window.attachedSheet != nil }
        try await ui.settle()
        let label = try ui.element("devtools.confirmation.reason").object as AnyObject
        let value: String? = label.accessibilityValue?()
        let warning = String(localized: "Simulator devices use this runtime. They won't start until you reinstall it in Xcode.")
        #expect((value ?? label.accessibilityLabel?())?.contains(warning) == true)
        try #require(try ui.element("confirmation.cancel").accessibilityPerformPress())
        try await files.wait { ui.window.attachedSheet == nil }
        #expect(model.report == nil && model.chosen == [runtime.id])
        print("ui-e2e devtools.runtime-confirmation-cancel")
    }

    @Test func developerToolsConfirmationRemovesTheReviewedDevice() async throws {
        let files = try EndToEndFixture()
        let model = developerToolsModel(home: files.home)
        let ui = UIInteractionWindow(DevToolsSheet(model: model).defaultAppStorage(testDefaults(in: files.root)))
        defer { ui.close() }
        try await files.wait { model.listing != nil && model.canChangeChoices }
        let device = try #require(model.listing?.items.first { $0.name == "Example Tablet" })
        model.toggle(device.id)
        try await ui.settle()

        try #require(try ui.element("devtools.remove").accessibilityPerformPress())
        try await ui.settle()
        try #require(try ui.element("confirmation.accept").accessibilityPerformPress())

        try await files.wait { model.report != nil && model.canChangeChoices }
        #expect(model.report?.removed == [device.id])
        print("ui-e2e devtools.confirm-reviewed-device")
    }

    @Test func developerToolsKeepsItsFrameAndChecksAllAvailableItems() async throws {
        let files = try EndToEndFixture()
        _ = try files.file(".android/avd/Example.ini", data: Data("path.rel=avd/Example.avd\n".utf8))
        _ = try files.file(".android/avd/Example.avd/config.ini", data: Data())
        let releaseScan = DispatchSemaphore(value: 0)
        defer { releaseScan.signal() }
        let model = developerToolsModel(home: files.home) { _ = releaseScan.wait(timeout: .now() + 10) }
        let density: Density = Edition.current.isSandboxed ? .compact : .spacious
        let ui = UIInteractionWindow(DeveloperToolsFixture(model: model)
            .environment(\.layoutDensity, density)
            .defaultAppStorage(testDefaults(in: files.root)))
        defer { ui.close() }
        try await ui.settle()
        try #require(try ui.element("synthetic.devtools.open").accessibilityPerformPress())
        try await files.wait { ui.window.attachedSheet != nil && model.loading }
        try await ui.settle()
        let sheet = try #require(ui.window.attachedSheet)
        let frame = sheet.frame
        let content = try #require(sheet.contentView)
        let table = try #require(ui.views(FileTableView.self, in: content).first)
        let resizes = Mutex(0)
        let observer = NotificationCenter.default.addObserver(forName: NSWindow.didResizeNotification, object: sheet, queue: nil) { _ in
            resizes.withLock { $0 += 1 }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        releaseScan.signal()
        try await files.wait { model.listing != nil && !model.loading }
        try await ui.settle()

        #expect(sheet.frame == frame)
        #expect(resizes.withLock { $0 } == 0)
        #expect(ui.views(FileTableView.self, in: content).first === table)

        let eligible = try #require(model.listing).items.filter(\.canRemove)
        #expect(eligible.contains { $0.hasDependentSimulators })
        #expect(eligible.contains { $0.source == .android } == DevToolsModel.allowsTrashRemoval)
        let coordinator = try #require(table.coordinator)
        // The isolated test host can be occluded. Resume its queued native table snapshot.
        coordinator.setPresentationActive(true)
        let header = try #require(table.headerView as? TableChoiceHeader)
        try await files.wait { header.check.isEnabled }
        header.check.performClick(nil)
        try await ui.settle()
        #expect(model.chosen == Set(eligible.map(\.id)), "Checked \(model.chosen.count) of \(eligible.count) eligible items")
        try #require(try ui.element("devtools.checkAll").accessibilityPerformPress())
        try await ui.settle()
        #expect(model.chosen.isEmpty && sheet.frame == frame)
        try #require(try ui.element("devtools.checkAll").accessibilityPerformPress())
        try await ui.settle()
        #expect(model.chosen == Set(eligible.map(\.id)))
        let actions = try ["devtools.refresh", "devtools.remove", "devtools.close", "devtools.checkAll"].map {
            try ui.element($0).accessibilityFrame()
        }
        let height = try #require(actions.first?.height)
        #expect(height > 0 && actions.allSatisfy { abs($0.height - height) < 1 }, "Action heights: \(actions.map(\.height))")
        print("ui-e2e devtools.steady-sheet-and-check-all")
    }

    private struct DeveloperToolsFixture: View {
        let model: DevToolsModel
        @State private var presenting = false

        var body: some View {
            Button("Open Developer Tools") { presenting = true }
                .accessibilityIdentifier("synthetic.devtools.open")
                .sheet(isPresented: $presenting) { DevToolsSheet(model: model) }
        }
    }

    private func developerToolsModel(home: String, beforeDevices: @escaping @Sendable () -> Void = {}) -> DevToolsModel {
        let runner = CommandRunner(run: { _, arguments in
            switch arguments {
            case ["simctl", "list", "-j", "devices"]:
                beforeDevices()
                return (0, """
                {"devices":{"com.apple.CoreSimulator.SimRuntime.iOS-91-0":[{"isAvailable":true,"state":"Booted","udid":"AAAAAAAA-2222-3333-4444-555555555555"}],
                "com.apple.CoreSimulator.SimRuntime.iOS-92-0":[{"isAvailable":true,"state":"Shutdown","udid":"BBBBBBBB-2222-3333-4444-555555555555"}],
                "com.apple.CoreSimulator.SimRuntime.iOS-90-0":[{"isAvailable":false,"state":"Shutdown","udid":"CCCCCCCC-2222-3333-4444-555555555555","name":"Example Tablet","dataPathSize":18300000}]}}
                """)
            case ["simctl", "runtime", "list", "-j"]:
                return (0, """
                {"a":{"identifier":"11111111-2222-3333-4444-555555555555","runtimeIdentifier":"com.apple.CoreSimulator.SimRuntime.iOS-91-0","version":"91.0","sizeBytes":8000000000,"deletable":true},
                "b":{"identifier":"11111111-2222-3333-4444-666666666666","runtimeIdentifier":"com.apple.CoreSimulator.SimRuntime.iOS-92-0","version":"92.0","sizeBytes":7000000000,"deletable":true}}
                """)
            case ["simctl", "delete", "CCCCCCCC-2222-3333-4444-555555555555"]: return (0, "")
            default: return (1, "")
            }
        }, exists: { $0 == DevTools.xcrunPath })
        return DevToolsModel(home: home, runner: runner, running: { [] }, logURL: URL(filePath: home + "/history.json"))
    }

    @Test func statusWidthMouseKeyboardAndPersistence() async throws {
        let files = try EndToEndFixture()
        let defaults = testDefaults(in: files.root)
        let state = UIStatusPreferences(defaults: defaults)
        let ui = UIInteractionWindow(UIStatusFixtureView(preferences: state))
        defer { ui.close() }
        try await ui.settle()
        let before = try ui.element("status.card.cpu").accessibilityFrame()
        try ui.drag("status.resize.cpu", by: NSSize(width: 90, height: 0))
        #expect(state.layout.visible.first { $0.id == .cpu }?.size == .wide)
        let after = try ui.element("status.card.cpu").accessibilityFrame()
        #expect(after.width > before.width * 1.5)
        try ui.click("status.resize.cpu")
        #expect(state.layout.visible.first { $0.id == .cpu }?.size == .standard)
        try ui.key(124, characters: "\u{F703}")
        ui.settleTracking()
        #expect(state.layout.visible.first { $0.id == .cpu }?.size == .wide)
        #expect(UIStatusPreferences(defaults: testDefaults(in: files.root)).layout == state.layout)
        print("ui-e2e status.resize.mouse-keyboard-persistence")
    }

    @Test func statusEditorUsesRealControls() async throws {
        let files = try EndToEndFixture()
        let state = UIStatusPreferences(defaults: testDefaults(in: files.root))
        let ui = UIInteractionWindow(UIStatusFixtureView(preferences: state, editor: true))
        defer { ui.close() }
        try await ui.settle()
        #expect(try ui.element("status.visible.cpu").accessibilityPerformPress())
        try await ui.settle()
        #expect(state.layout.hidden.contains { $0.id == .cpu })
        #expect(try ui.element("status.later.cpu").accessibilityPerformPress())
        try await ui.settle()
        #expect(state.layout.cards[1].id == .cpu)
        #expect(try ui.element("status.show-all").accessibilityPerformPress())
        try await ui.settle()
        #expect(state.layout.hidden.isEmpty && state.layout.cards[1].id == .cpu)
        #expect(try ui.element("status.restore-default").accessibilityPerformPress())
        try await ui.settle()
        #expect(state.layout == StatusLayout())
        #expect(UIStatusPreferences(defaults: testDefaults(in: files.root)).layout == state.layout)
        print("ui-e2e status.editor.visibility-order-persistence")
    }

    @Test func everyStatusCardResizesAndNarrowWindowsDisableWidthEdits() async throws {
        let files = try EndToEndFixture()
        let state = UIStatusPreferences(defaults: testDefaults(in: files.root))
        let ui = UIInteractionWindow(UIStatusFixtureView(preferences: state))
        defer { ui.close() }
        try await ui.settle()
        for id in StatusCardID.allCases {
            let handleID = "status.resize." + id.rawValue
            try ui.reveal(handleID)
            let original = try #require(ui.element(handleID).object as? HorizontalDragHandleView)
            try ui.drag(handleID, by: NSSize(width: 90, height: 0))
            #expect(state.layout.cards.first { $0.id == id }?.size == .wide)
            try ui.drag(handleID, by: NSSize(width: -90, height: 0))
            #expect(state.layout.cards.first { $0.id == id }?.size == .standard)
            #expect(try ui.element(handleID).object === original)
        }
        let saved = state.layout
        ui.window.setContentSize(NSSize(width: 430, height: 800))
        ui.settleTracking()
        let handle = try #require(ui.element("status.resize.cpu").object as? HorizontalDragHandleView)
        #expect(!handle.isEnabled && !handle.accessibilityPerformPress())
        #expect(!handle.accessibilityPerformIncrement())
        #expect(state.layout == saved)
        ui.window.setContentSize(NSSize(width: 1_100, height: 800))
        ui.settleTracking()
        #expect(handle.isEnabled)
        #expect(UIStatusPreferences(defaults: testDefaults(in: files.root)).layout == saved)
        print("ui-e2e status.all-cards.resize-narrow-identity")
    }

    @Test func cancellingNativeResizeRestoresPreferences() async throws {
        let files = try EndToEndFixture()
        let state = UIStatusPreferences(defaults: testDefaults(in: files.root))
        let ui = UIInteractionWindow(UIStatusFixtureView(preferences: state))
        let diskState = UISplitPreferences()
        let disk = UIInteractionWindow(UIDiskSplitFixtureView(preferences: diskState))
        defer { ui.close(); disk.close() }
        try await ui.settle()
        try await disk.settle()
        let saved = state.layout
        try ui.drag("status.resize.cpu", by: NSSize(width: 100, height: 0), cancel: true)
        #expect(state.layout == saved)
        #expect(UIStatusPreferences(defaults: testDefaults(in: files.root)).layout == saved)
        try disk.drag("storage.list-width", by: NSSize(width: -100, height: 0), cancel: true)
        #expect(diskState.width == 440)
        print("ui-e2e resize.escape-cancels-without-saving")
    }

    @Test func statusDropDecodingAndSessionIsolation() async throws {
        let files = try EndToEndFixture()
        let state = UIStatusPreferences(defaults: testDefaults(in: files.root))
        let ui = UIInteractionWindow(UIStatusFixtureView(preferences: state))
        defer { ui.close() }
        try await ui.settle()
        for valid in [true, false] {
            let before = state.layout
            let payload = StatusCardDrag(card: .memory, session: valid ? state.session : UUID())
            let data = try await payload.exported(as: StatusCardDrag.contentType)
            let provider = NSItemProvider()
            provider.registerDataRepresentation(forTypeIdentifier: StatusCardDrag.contentType.identifier, visibility: .ownProcess) { complete in
                complete(data, nil)
                return nil
            }
            let decoded: StatusCardDrag = try await withCheckedThrowingContinuation { continuation in
                _ = provider.loadTransferable(type: StatusCardDrag.self) { continuation.resume(with: $0) }
            }
            #expect(state.accept([decoded], before: .cpu) == valid)
            try await ui.settle()
            if valid {
                #expect(state.layout.visible.first?.id == .memory)
                #expect(state.layout != before)
            } else {
                #expect(state.layout == before)
            }
        }
        #expect(UIStatusPreferences(defaults: testDefaults(in: files.root)).layout == state.layout)
        print("ui-e2e status.drop.decoding-session-isolation")
    }

    @Test func diskMapDividerMouseDrag() async throws {
        let files = try EndToEndFixture()
        let untouched = try files.contents()
        let state = UISplitPreferences()
        let ui = UIInteractionWindow(UIDiskSplitFixtureView(preferences: state))
        defer { ui.close() }
        try await ui.settle()
        try ui.drag("storage.list-width", by: NSSize(width: -100, height: 0))
        #expect(state.width > 500)
        try ui.drag("storage.list-width", by: NSSize(width: 1_600, height: 0))
        #expect(state.width == Double(ListSplitController.listWidth(saved: 0, total: ui.host.bounds.width)))
        #expect(try files.contents() == untouched)
        print("ui-e2e storage.divider.mouse-clamping")
    }

    private struct CleanEntry: View {
        let model: DeepCleanModel
        @State private var opened = false

        var body: some View {
            if opened {
                DeepCleanView(model: model)
            } else {
                DSPage(width: .readable) {
                    Button("Deep Clean") { opened = true }
                        .accessibilityIdentifier("synthetic.open-clean")
                }
            }
        }
    }

    @Test func deepCleanKeepsItsTableWhenOpenedFromAnOverview() async throws {
        let f = try EndToEndFixture()
        let defaults = testDefaults(in: f.root)
        _ = try f.file("Library/Caches/com.example.Alpha/blob")
        _ = try f.file("Library/Caches/com.example.Beta/blob")
        for warm in [false, true] {
            let model = DeepCleanModel(home: f.home, temporary: [f.home + "/Temp"],
                base: f.root.appending(path: warm ? "warm" : "cold"), keepURL: f.protections.keepList,
                logURL: f.log, runningApps: { [] }, runningTools: { [] }, trash: f.backend,
                projectRules: f.protections.projectBase, quietFor: 0)
            model.jobs = f.jobs
            await model.restoreJob?.value
            let release = DispatchSemaphore(value: 0)
            defer { release.signal() }
            model.findTemporary = { roots, _ in
                release.wait()
                let extra = CleanCandidate(path: roots[0] + "/entry", bytes: 42, modified: .distantPast,
                                           category: .temporary, safety: .review, owner: nil, reason: "Synthetic")
                return TemporaryListing(candidates: [extra])
            }
            if warm {
                model.scan(background: true)
                await model.scanJob?.value
            }
            let ui = UIInteractionWindow(CleanEntry(model: model).defaultAppStorage(defaults))
            defer { ui.close() }
            try await ui.settle()
            try #require(try ui.element("synthetic.open-clean").accessibilityPerformPress())
            var mounted: FileTableView?
            var topEdge: CGFloat?
            var counts: [Int] = []
            for _ in 0..<300 {
                ui.host.layoutSubtreeIfNeeded()
                ui.window.displayIfNeeded()
                if let table = ui.views(FileTableView.self).first {
                    if let mounted { try #require(table === mounted) }
                    else { mounted = table }
                    table.coordinator?.setPresentationActive(true)
                    if let scroll = table.enclosingScrollView, !scroll.bounds.isEmpty {
                        let frame = scroll.convert(scroll.bounds, to: ui.host)
                        let top = ui.host.isFlipped ? frame.minY : frame.maxY
                        if let topEdge { try #require(abs(topEdge - top) <= 1) }
                        else { topEdge = top }
                    }
                    if counts.last != table.numberOfRows {
                        counts.append(table.numberOfRows)
                        #expect(!ui.elements().contains { $0.accessibilityIdentifier() == "deep-clean.start" })
                        if table.numberOfRows == 2 { release.signal() }
                        if table.numberOfRows == 3 { break }
                    }
                } else {
                    #expect(mounted == nil)
                }
                try await Task.sleep(for: .milliseconds(5))
            }
            #expect(topEdge != nil)
            #expect(counts.filter { $0 > 0 }.suffix(2) == [2, 3])
            #expect(!counts.drop(while: { $0 == 0 }).contains(0))
            #expect(model.filtered.settled && model.candidates.count == 3)
        }
        print("ui-e2e deep-clean.overview-to-results")
    }

    /// The window is AppKit's, as in the app: a pane's filter must change the
    /// list while typing and keep its text when something else redraws it.
    @Test func paneFilterFieldsFilterAndKeepTheirText() async throws {
        let f = try EndToEndFixture()
        let defaults = testDefaults(in: f.root)
        let alpha = try f.file("Downloads/Alpha.pkg")
        _ = try f.file("Downloads/Beta.dmg")
        let installers = InstallersModel(locations: [.init(path: f.home + "/Downloads", depth: 1)],
            base: f.root.appending(path: "installers"), logURL: f.log, trash: f.backend)
        installers.protections = f.protections
        installers.jobs = f.jobs
        installers.scan()
        await installers.scanJob?.value
        try await expectFilter(InstallersView(model: installers), defaults: defaults, key: "installers.filter",
                               prompt: "Filter by name or folder", rows: 2) { installers.chosen = [alpha] }

        _ = try f.plist("Library/LaunchAgents/com.example.alpha.plist", ["Label": "com.example.alpha", "Program": f.home + "/missing-alpha"])
        _ = try f.plist("Library/LaunchAgents/com.example.beta.plist", ["Label": "com.example.beta", "Program": f.home + "/missing-beta"])
        let startup = StartupModel(home: f.home, root: f.home + "/System", logURL: f.log, trash: f.backend)
        startup.jobs = f.jobs
        startup.protections = f.protections
        startup.readLive = { nil }
        startup.load()
        await startup.job?.value
        try await expectFilter(StartupView(model: startup), defaults: defaults, key: "startup.filter",
                               prompt: "Filter by name or program", rows: 2) { startup.chosen = Set(startup.items.prefix(1).map(\.path)) }

        _ = try f.file("Library/Caches/com.example.Alpha/blob")
        _ = try f.file("Library/Caches/com.example.Beta/blob")
        let clean = DeepCleanModel(home: f.home, base: f.root.appending(path: "clean"), keepURL: f.protections.keepList,
            logURL: f.log, runningApps: { [] }, runningTools: { [] }, trash: f.backend, projectRules: f.protections.projectBase, quietFor: 0)
        clean.jobs = f.jobs
        clean.scan()
        await clean.scanJob?.value
        try await expectFilter(DeepCleanView(model: clean), defaults: defaults, key: "deepClean.filter",
                               prompt: "Filter by name or folder", rows: 2) { clean.chosen = [f.home + "/Library/Caches/com.example.Alpha"] }
        print("ui-e2e pane.filter.type-filter-keep")
    }

    /// Types "Alpha" into the pane's filter: one of its `rows` stays, and the
    /// text stays too after `redraw` changes something else.
    private func expectFilter<V: View>(_ pane: V, defaults: UserDefaults, key: String, prompt: String, rows: Int,
                                       redraw: () -> Void) async throws {
        let ui = UIInteractionWindow(pane.defaultAppStorage(defaults), width: 1_100, height: 700)
        defer { ui.close() }
        try await ui.settle()
        // Shown even where the screen is locked or covered, as the table fixture does.
        func shown() { for t in ui.views(FileTableView.self) { t.coordinator?.setPresentationActive(true) } }
        func count() -> Int { ui.views(NSTableView.self).first?.numberOfRows ?? -1 }
        for _ in 0..<100 where count() != rows { shown(); try await ui.settle() }
        try #require(count() == rows, "\(key): rows \(count()), fields \(ui.views(NSTextField.self).map { $0.placeholderString ?? "-" })")
        let field = try #require(ui.views(NSTextField.self).first { $0.placeholderString == prompt }, "\(key): no field")
        #expect(ui.window.makeFirstResponder(field))
        for character in "Alpha" { try ui.key(0, characters: String(character)) }
        for _ in 0..<100 where count() != 1 { shown(); try await ui.settle() }
        try #require(count() == 1, "\(key): rows \(count()), field \(field.stringValue), kept \(defaults.string(forKey: key) ?? "nil")")
        redraw()
        try await ui.settle()
        #expect(field.stringValue == "Alpha", "\(key)")
        #expect(count() == 1, "\(key)")
        #expect(defaults.string(forKey: key) == "Alpha", "\(key)")
    }
}
#endif
