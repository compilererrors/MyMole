import MyMoleDesign
import AppKit
import Foundation
import StorageKit
import SwiftUI
import Synchronization
import Testing

@testable import MyMole

@MainActor @Suite struct LargeResultTests {
    private final class Box {
        let root = FileManager.default.temporaryDirectory.appending(path: "large-results-\(UUID().uuidString)")
        var home: String { root.appending(path: "home").path }
        init(files: Int = 3) throws {
            for i in 0..<files {
                let folder = root.appending(path: "home/f\(i)")
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try Data(repeating: UInt8(i), count: 1_100_000 + i).write(to: folder.appending(path: "big.bin"))
            }
        }
        deinit { try? FileManager.default.removeItem(at: root) }
        @MainActor func model() -> StorageModel {
            let model = StorageModel()
            model.snapshotBase = root.appending(path: "snapshots")
            model.protections = UserProtections(root: root.appending(path: "support"))
            model.logURL = root.appending(path: "history.json")
            model.trashBackend = testBin(root)
            model.jobs = TrashJobs()
            model.scanBudget = ScanBudget(slots: 1)
            model.mapsOnOpen = home
            return model
        }
    }

    @Test func collectingWithoutALimitKeepsEveryListedFile() throws {
        let box = try Box(files: 4)
        let root = StorageScanner.scan(path: box.home).root
        let all = StorageModel.collectLargeFiles(root, limit: .max)
        #expect(all.count == 4)
        #expect(all.map(\.size) == all.map(\.size).sorted(by: >))
        #expect(StorageModel.collectLargeFiles(root, limit: 2).count == 2)
    }

    @Test func criticalPressureLetsGoOfAMapThatIsntOnScreen() async throws {
        let box = try Box()
        let model = box.model()
        model.scan(path: box.home)
        await model.scanJob?.value
        #expect(model.root != nil)
        model.relieveMemory(critical: false, onScreen: false)
        #expect(model.root != nil, "A warning keeps a finished map")
        model.relieveMemory(critical: true, onScreen: true)
        #expect(model.root != nil, "The map on screen stays")
        model.relieveMemory(critical: true, onScreen: false)
        #expect(model.root == nil && model.largeFiles.isEmpty && model.index == nil)
    }

    @Test func anIdleMapGoesUnlessSomethingDependsOnIt() async throws {
        let box = try Box()
        let model = box.model()
        model.scan(path: box.home)
        await model.scanJob?.value
        let file = try #require(model.largeFiles.first)
        model.mark([file.marked])
        model.releaseIdleMap()
        #expect(model.root != nil, "A map with choices stays")
        model.unmark([file.path])
        model.releaseIdleMap()
        #expect(model.root == nil && model.largeFiles.isEmpty)
    }

    @Test func reliefDoesNothingUnlessItsSettingIsOn() async throws {
        let box = try Box()
        let model = box.model()
        let projects = ProjectsModel(footprints: [], base: box.root, defaults: testDefaults(in: box.root),
                                     logURL: box.root.appending(path: "projects.json"), keepList: box.root.appending(path: "keep.json"))
        model.scan(path: box.home)
        await model.scanJob?.value
        MemoryRelief.relieve(.critical, enabled: false, storage: model, projects: projects, diskMapOnScreen: false)
        #expect(model.root != nil && !model.largeFiles.isEmpty, "Off: a critical event changes nothing")
        MemoryRelief.relieve(.critical, enabled: true, storage: model, projects: projects, diskMapOnScreen: false)
        #expect(model.root == nil)
    }

    @Test func aListPastTheBudgetIsKeptOnDiskAndGoesWithItsResult() async throws {
        let box = try Box(files: 5)
        let model = box.model()
        model.spillBase = box.root.appending(path: "spill")
        model.largeResultBudget = { 1 }
        model.scan(path: box.home)
        await model.scanJob?.value
        let first = try #require(model.largeFilesSpill)
        #expect(model.largeFiles.isEmpty && first.count == 5)
        #expect((0..<5).compactMap { first.row(at: $0)?.size }.allSatisfy { $0 > 1_000_000 })
        // A new scan replaces the table, and the old one's files go.
        model.scan(path: box.home)
        await model.scanJob?.value
        let second = try #require(model.largeFilesSpill)
        #expect(second !== first)
        for _ in 0..<200 where FileManager.default.fileExists(atPath: first.folder.path) { try await Task.sleep(for: .milliseconds(5)) }
        #expect(!FileManager.default.fileExists(atPath: first.folder.path))
        // Without a budget everything stays in memory.
        model.largeResultBudget = { nil }
        model.scan(path: box.home)
        await model.scanJob?.value
        #expect(model.largeFilesSpill == nil && model.largeFiles.count == 5)
    }

    @Test func aMovedFileLeavesTheSpilledList() async throws {
        let box = try Box(files: 3)
        let model = box.model()
        model.spillBase = box.root.appending(path: "spill")
        model.largeResultBudget = { 1 }
        model.scan(path: box.home)
        await model.scanJob?.value
        let spill = try #require(model.largeFilesSpill)
        let gone = try #require(spill.row(at: 0))
        let keep = model.spillKeep
        #expect(keep(gone))
        model.mark([Marked(path: gone.path, name: gone.name, size: gone.size, isFolder: false)])
        model.trashMarked()
        await model.trashJob?.value
        #expect(model.movedSinceIndex == [gone.path])
        #expect(!model.spillKeep(gone) && model.largeFilesSpill === spill)
        let duringMove = model.spillKeep
        await model.undoTrash()?.value
        #expect(model.spillKeep(gone) && model.largeFilesSpill === spill)
        #expect(!duringMove(gone))
    }

    @Test func aPartialUndoReturnsOnlyRestoredFilesAndFolderContentsToTheList() async throws {
        let box = try Box(files: 4)
        let model = box.model()
        model.largeResultBudget = { nil }
        model.scan(path: box.home)
        await model.scanJob?.value
        let original = model.largeFiles
        let folder = try #require(model.root?.find(path: box.home + "/f0"))
        let file = try #require(original.first { $0.folder == box.home + "/f1" })
        let first = model.largeFilesRevision
        model.mark([Marked(path: folder.path, name: folder.name, size: folder.size, isFolder: true), file.marked])
        model.trashMarked()
        await model.trashJob?.value
        #expect(model.largeFiles.count == 2 && model.largeFilesRevision != first)
        #expect(model.isRemoved(folder.path + "/big.bin"))
        #expect(!model.isRemoved(folder.path + "-extra/big.bin"))
        let replacement = URL(fileURLWithPath: file.path)
        try Data([42]).write(to: replacement, options: .withoutOverwriting)
        await model.undoTrash()?.value
        #expect(model.canUndo && model.movedSinceIndex == [file.path])
        #expect(model.largeFiles == original.filter { $0.path != file.path })
        #expect(!model.isRemoved(folder.path + "/big.bin"))
        #expect(try Data(contentsOf: replacement) == Data([42]))
        try FileManager.default.moveItem(at: replacement, to: box.root.appending(path: "replacement.bin"))
        await model.undoTrash()?.value
        #expect(!model.canUndo && model.movedSinceIndex.isEmpty)
        #expect(model.largeFiles == original)
        #expect(model.root?.fileCount == 4)
    }

    @Test func aSpilledChoiceBelongsToOnePresentationAndCannotReplaceNewerChoices() async throws {
        let box = try Box()
        let model = box.model()
        let rows = (0..<3_000).map { i in
            SpillTable.Row(path: "/synthetic/data/item-\(i)", size: 2_000_000, modified: .distantPast, kind: .other)
        }
        let table = try SpillTable(writing: rows, in: box.root.appending(path: "spill"))
        let order: [UInt32] = [512, 3, 1040]
        let pending = model.chooseSpilled(table, order: order, paths: nil, replacing: nil) { true }
        model.unmark([rows[3].path])
        await pending.value
        #expect(model.markedPaths.isEmpty)
        let previous = model.chooseSpilled(table, order: order, paths: nil, replacing: nil) { true }
        let other = Marked(path: "/synthetic/other", name: "other", size: 42, isFolder: false)
        model.mark([other])
        await previous.value
        #expect(model.markedPaths == [other.path])
        await model.chooseSpilled(table, order: order, paths: nil, replacing: nil) { false }.value
        #expect(model.markedPaths == [other.path])
        await model.chooseSpilled(table, order: order, paths: [rows[3].path, rows[5].path], replacing: nil) { true }.value
        #expect(model.markedPaths == [other.path, rows[3].path])
        #expect(model.markedBytes == 2_000_042)
        await model.chooseSpilled(table, order: [0, 4000], paths: nil, replacing: nil) { true }.value
        #expect(model.markedPaths == [other.path, rows[3].path])
        #expect(model.notice != nil)
        let first = model.chooseSpilled(table, order: nil, paths: nil, replacing: nil) { true }
        await model.chooseSpilled(table, order: order, paths: nil, replacing: first) { true }.value
        #expect(model.markedPaths == [other.path, rows[3].path, rows[512].path, rows[1040].path])
    }

    @Test func thePagedTableOrdersFromDiskAndKeepsTheSelection() async throws {
        let box = try Box()
        let rows = (0..<3_000).map { i in
            SpillTable.Row(path: "/synthetic/f\(i % 9)/file-\(i).bin", size: Int64((i * 7_919) % 100_003), modified: .distantPast, kind: .other)
        }
        let table = try SpillTable(writing: rows, in: box.root.appending(path: "spill"))
        var selection: Set<String> = [rows[42].path]
        var ordered: [UInt32] = []
        let paged = PagedFileTable(
            table: table, columns: [.name, .size], autosave: "test.paged.\(UUID().uuidString)", filterKey: AnyHashable(1),
            keep: { $0.path.contains("/f3/") },
            selection: Binding(get: { selection }, set: { selection = $0 }), onOrdered: { ordered = $0 })
        let coordinator = paged.makeCoordinator()
        let view = NSTableView()
        for c in [FileColumn.name, .size] { view.addTableColumn(NSTableColumn(identifier: .init(c.rawValue))) }
        view.allowsMultipleSelection = true
        view.sortDescriptors = [NSSortDescriptor(key: FileColumn.size.rawValue, ascending: false)]
        view.dataSource = coordinator
        view.delegate = coordinator
        coordinator.view = view
        coordinator.reorder()
        for _ in 0..<500 where ordered.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        let expected = rows.indices.filter { rows[$0].path.contains("/f3/") }
        #expect(ordered.count == expected.count && view.numberOfRows == expected.count)
        let sizes = (0..<ordered.count).compactMap { coordinator.row($0)?.size }
        #expect(sizes == sizes.sorted(by: >))
        // Row 42 is in folder f6, so it's filtered out: nothing stays selected.
        #expect(view.selectedRowIndexes.isEmpty)
        // A selected row that's listed is found again after a new order.
        selection = [rows[3].path]
        let fresh = PagedFileTable(
            table: table, columns: [.name, .size], autosave: paged.autosave, filterKey: AnyHashable(2), keep: { $0.path.contains("/f3/") },
            selection: Binding(get: { selection }, set: { selection = $0 }), onOrdered: { ordered = $0 })
        coordinator.parent = fresh
        ordered = []
        coordinator.reorder()
        for _ in 0..<500 where ordered.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        let selectedRow = try #require(view.selectedRowIndexes.first)
        #expect(coordinator.row(selectedRow)?.path == rows[3].path)

        ordered = []
        coordinator.parent.sortRequest = FileSortRequest(column: .size, ascending: true)
        #expect(coordinator.applySortRequest())
        for _ in 0..<500 where ordered.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        let ascending = (0..<ordered.count).compactMap { coordinator.row($0)?.size }
        #expect(ascending == sizes.sorted())
        let restored = try #require(view.selectedRowIndexes.first)
        #expect(coordinator.row(restored)?.path == rows[3].path)
        #expect(!coordinator.applySortRequest())
    }

    /// Rows AppKit keeps ready past the edge show a new choice as well, and a
    /// list that is gone leaves no ordering behind.
    @Test func everyPreparedRowOfAPagedListShowsWhatIsChosen() async throws {
        let box = try Box()
        let rows = (0..<200).map { SpillTable.Row(path: "/synthetic/m/file-\($0).bin", size: Int64(1_000 - $0), modified: .distantPast, kind: .other) }
        let table = try SpillTable(writing: rows, in: box.root.appending(path: "spill-marks"))
        var ordered: [UInt32] = []
        func paged(_ marks: Set<String>) -> PagedFileTable {
            PagedFileTable(table: table, columns: [.name, .size], autosave: "test.paged.marks", filterKey: AnyHashable(1), keep: { _ in true },
                           selection: .constant([]), marks: marks, onOrdered: { ordered = $0 })
        }
        let coordinator = paged([]).makeCoordinator()
        let view = NSTableView(frame: NSRect(x: 0, y: 0, width: 400, height: 4_000))
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
        scroll.documentView = view
        for c in [FileColumn.name, .size] { view.addTableColumn(NSTableColumn(identifier: .init(c.rawValue))) }
        view.sortDescriptors = [NSSortDescriptor(key: FileColumn.size.rawValue, ascending: false)]
        view.dataSource = coordinator
        view.delegate = coordinator
        coordinator.view = view
        coordinator.reorder()
        for _ in 0..<500 where ordered.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        scroll.layoutSubtreeIfNeeded()
        // Asked for ahead, as AppKit does while scrolling.
        let edge = NSMaxRange(view.rows(in: view.visibleRect)) + 1
        _ = view.view(atColumn: 0, row: edge, makeIfNecessary: true)
        coordinator.parent = paged(Set(rows.map(\.path)))
        coordinator.refreshChoices()
        var states: [NSControl.StateValue] = []
        view.enumerateAvailableRowViews { row, _ in
            if let cell = row.view(atColumn: 0) as? FileNameCell, let check = cell.subviews.compactMap({ $0 as? NSButton }).first { states.append(check.state) }
        }
        #expect(!states.isEmpty && states.allSatisfy { $0 == .on })
        ordered = []
        coordinator.reorder()
        coordinator.stop()
        try await Task.sleep(for: .milliseconds(100))
        #expect(ordered.isEmpty)
    }

    /// A new table is handed over before its order is in. Until then the
    /// rows on screen, and what a click acts on, come from the table the
    /// order was made for; and a large selection is read off the main thread.
    @Test func aReplacedTableIsReadThroughItsOwnOrderAndALargeSelectionArrives() async throws {
        let box = try Box()
        func table(_ name: String, count: Int) throws -> SpillTable {
            try SpillTable(writing: (0..<count).map { i in
                SpillTable.Row(path: "/synthetic/\(name)/file-\(i).bin", size: Int64(1_000 + i), modified: .distantPast, kind: .other)
            }, in: box.root.appending(path: "spill-\(name)"))
        }
        let old = try table("old", count: 50)
        let new = try table("new", count: 2_500)
        var menuPaths: [String] = []
        var failed = false
        var selection: Set<String> = []
        var ordered: [UInt32] = []
        func paged(_ spill: SpillTable, key: Int) -> PagedFileTable {
            PagedFileTable(
                table: spill, columns: [.name, .size], autosave: "test.paged.\(UUID().uuidString)", filterKey: AnyHashable(key), keep: { _ in true },
                selection: Binding(get: { selection }, set: { selection = $0 }),
                menu: { menuPaths = $0; return [] }, onOrdered: { ordered = $0 }, onReadFailure: { failed = true })
        }
        let coordinator = paged(old, key: 1).makeCoordinator()
        let view = NSTableView()
        for c in [FileColumn.name, .size] { view.addTableColumn(NSTableColumn(identifier: .init(c.rawValue))) }
        view.allowsMultipleSelection = true
        view.sortDescriptors = [NSSortDescriptor(key: FileColumn.size.rawValue, ascending: false)]
        view.dataSource = coordinator
        view.delegate = coordinator
        coordinator.view = view
        coordinator.reorder()
        for _ in 0..<500 where ordered.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        #expect(ordered.count == 50)
        #expect(coordinator.row(0)?.path == "/synthetic/old/file-49.bin")
        // The new table is in the view's hands, its order not yet.
        coordinator.parent = paged(new, key: 2)
        #expect(coordinator.row(0)?.path == "/synthetic/old/file-49.bin")
        ordered = []
        coordinator.reorder()
        for _ in 0..<500 where ordered.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        #expect(ordered.count == new.count)
        #expect(coordinator.row(0)?.path.hasPrefix("/synthetic/new/") == true)
        // Everything selected: more rows than are read on the spot.
        view.selectAll(nil)
        for _ in 0..<500 where selection.count != new.count { try await Task.sleep(for: .milliseconds(5)) }
        #expect(selection.count == new.count)
        #expect(selection.contains("/synthetic/new/file-0.bin"))
        let pages = new.hotPages
        coordinator.menuNeedsUpdate(NSMenu())
        #expect(Set(menuPaths) == selection && new.hotPages == pages)
        // A few rows are read at once.
        view.selectRowIndexes([0, 2], byExtendingSelection: false)
        #expect(selection.count == 2)
        new.remove()
        coordinator.reorder()
        for _ in 0..<500 where !failed { try await Task.sleep(for: .milliseconds(5)) }
        #expect(failed && selection.isEmpty && coordinator.order.isEmpty)
    }

    @Test func aChosenMapIsNeverLetGo() async throws {
        let box = try Box()
        let model = box.model()
        model.scan(path: box.home)
        await model.scanJob?.value
        let file = try #require(model.largeFiles.first)
        model.mark([file.marked])
        model.relieveMemory(critical: true, onScreen: false)
        #expect(model.root != nil && !model.marked.isEmpty)
    }

    @Test func pressureStopsAScanStartedAheadOfNeedAndDropsItsPart() async throws {
        let box = try Box()
        let model = box.model()
        let held = DispatchSemaphore(value: 0)
        let reading = Atomic(false)
        model.scanFolder = { path, progress, workers, root, subtree, skip in
            let result = StorageScanner.scan(path: path, progress: progress, workers: workers, onRoot: root, onSubtree: subtree, skip: skip)
            reading.store(true, ordering: .relaxed)
            held.wait()
            return result
        }
        model.scan(path: box.home, background: true)
        for _ in 0..<500 where !reading.load(ordering: .relaxed) { try await Task.sleep(for: .milliseconds(5)) }
        model.relieveMemory(critical: false, onScreen: false)
        held.signal()
        await model.scanJob?.value
        for _ in 0..<500 where model.scanning { try await Task.sleep(for: .milliseconds(5)) }
        #expect(!model.scanning && model.root == nil)
    }

    @Test func aScanTheUserStartedIsNotStopped() async throws {
        let box = try Box()
        let model = box.model()
        let held = DispatchSemaphore(value: 0)
        let reading = Atomic(false)
        model.scanFolder = { path, progress, workers, root, subtree, skip in
            let result = StorageScanner.scan(path: path, progress: progress, workers: workers, onRoot: root, onSubtree: subtree, skip: skip)
            reading.store(true, ordering: .relaxed)
            held.wait()
            return result
        }
        model.scan(path: box.home)
        for _ in 0..<500 where !reading.load(ordering: .relaxed) { try await Task.sleep(for: .milliseconds(5)) }
        model.relieveMemory(critical: true, onScreen: false)
        held.signal()
        await model.scanJob?.value
        for _ in 0..<500 where model.scanning { try await Task.sleep(for: .milliseconds(5)) }
        #expect(model.root != nil && !model.incomplete)
    }
}
