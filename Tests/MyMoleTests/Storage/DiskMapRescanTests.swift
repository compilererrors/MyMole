import Foundation
import StorageKit
import Synchronization
import Testing

@testable import MyMole

/// Scanning a folder of the test's own again: the earlier map stays on
/// screen until the new one is in, and stays when the new scan is stopped.
@MainActor
@Suite(.serialized) struct DiskMapRescanTests {
    private final class Box {
        let root = FileManager.default.temporaryDirectory.appending(path: "rescan-\(UUID().uuidString)")
        var mapped: String { root.appending(path: "home").path }

        init() throws {
            for rel in ["home/Projects/App/a.bin", "home/Projects/App/b.bin", "home/Music/c.bin"] {
                let u = root.appending(path: rel)
                try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data(repeating: 1, count: 2_000_000).write(to: u)
            }
        }

        deinit { try? FileManager.default.removeItem(at: root) }

        @MainActor func model() -> StorageModel {
            let m = StorageModel()
            m.snapshotBase = root.appending(path: "snapshots")
            m.protections = UserProtections(root: root.appending(path: "support"))
            return m
        }
    }

    private func settle(_ m: StorageModel) async throws {
        await m.scanJob?.value
        for _ in 0..<400 where m.scanning { try await Task.sleep(for: .milliseconds(5)) }
    }

    @Test(arguments: [false, true])
    func launchPreparationOnlyTrustsACompleteHistoryPoint(partial: Bool) async throws {
        let box = try Box()
        let model = box.model()
        model.freshWindow = { _ in 60 }
        let point = Snapshot(rootPath: box.mapped, date: .now, sizes: ["": 1], incomplete: partial)
        let key = Volumes.historyKey(for: box.mapped)
        try #require(SnapshotStore.save(point, key: key, base: model.snapshotBase) != nil)

        await model.prewarm(path: box.mapped)
        if partial {
            let job = try #require(model.scanJob)
            await job.value
            #expect(model.root?.path == box.mapped && model.incomplete == false)
        } else {
            #expect(model.scanJob == nil && model.root == nil)
        }
    }

    /// A disk that can't say which it is (no UUID, no address to mount it
    /// again from) keeps no history: no saved scan is trusted at launch and
    /// none is saved. A disk with a key saves under it.
    @Test func aDiskWithoutAnIdentityKeepsNoHistory() async throws {
        let box = try Box()
        let model = box.model()
        let asked = Mutex<[String]>([])
        model.historyKeyOf = { path in asked.withLock { $0.append(path) }; return nil }
        model.freshWindow = { _ in 60 }
        let point = Snapshot(rootPath: box.mapped, date: .now, sizes: ["": 1])
        try #require(SnapshotStore.save(point, key: box.mapped, base: model.snapshotBase) != nil)

        await model.prewarm(path: box.mapped)
        let job = try #require(model.scanJob)
        await job.value
        try await settle(model)
        // Waited for off the main thread, which the other suites' work shares.
        await Task.detached { StoreWrites.flush() }.value
        #expect(model.root?.path == box.mapped && !model.incomplete && model.history.isEmpty)
        #expect(!asked.withLock { $0 }.isEmpty)
        let folders = try FileManager.default.contentsOfDirectory(atPath: model.snapshotBase.path)
        #expect(folders.count == 1 && SnapshotStore.history(for: box.mapped, base: model.snapshotBase).count == 1)

        model.historyKeyOf = { $0 }
        model.scan(path: box.mapped)
        try await settle(model)
        // Handed over once the key is known: waited for, and then nothing else was saved.
        for _ in 0..<400 where SnapshotStore.history(for: box.mapped, base: model.snapshotBase).count < 2 {
            try await Task.sleep(for: .milliseconds(10))
        }
        await Task.detached { StoreWrites.flush() }.value
        #expect(SnapshotStore.history(for: box.mapped, base: model.snapshotBase).count == 2)
    }

    @Test func aRescanKeepsTheMapTheFolderAndTheSelection() async throws {
        let box = try Box()
        let m = box.model()
        m.scan(path: box.mapped)
        try await settle(m)
        let app = try #require(m.root?.find(path: box.mapped + "/Projects/App"))
        m.selection = [app.path]
        #expect(m.isHighlighted(.folder(app)))
        m.open(app)
        m.selection = [box.mapped + "/Projects/App/a.bin"]
        let before = try #require(m.root)
        // Something changes in the open folder, so the rescan has a folder to read.
        try Data(repeating: 2, count: 1_000_000).write(to: box.root.appending(path: "home/Projects/App/d.bin"))
        // As when someone presses Rescan: the change has reached the history by then.
        try await Task.sleep(for: .seconds(1.5))

        m.rescan()
        // Straight away, and for as long as it runs, the earlier map stays.
        #expect(m.scanning && m.refreshing && !m.showingLive)
        #expect(!m.awaitingChart)
        #expect(m.root === before && m.current?.path == box.mapped + "/Projects/App")
        try await settle(m)
        #expect(!m.refreshing && m.root !== before)
        #expect(m.current?.path == box.mapped + "/Projects/App")
        #expect(m.selection == [box.mapped + "/Projects/App/a.bin"])
    }

    /// With nothing changed since the scan, a rescan says so and keeps the map.
    @Test func aRescanWithNothingChangedSaysSo() async throws {
        let box = try Box()
        // The setup's own writes are let settle, or they'd count as changes.
        try await Task.sleep(for: .seconds(1))
        let m = box.model()
        m.scan(path: box.mapped)
        try await settle(m)
        let before = try #require(m.root)
        m.rescan()
        await m.rescanJob?.value
        #expect(!m.scanning && m.root === before)
        #expect(m.notice?.text == String(localized: "Nothing has changed since the last scan."))
    }

    @Test func aStoppedRescanLeavesTheEarlierMap() async throws {
        let box = try Box()
        let m = box.model()
        m.scan(path: box.mapped)
        try await settle(m)
        let before = try #require(m.root)
        // A whole-map read, stopped at once.
        m.scan(path: box.mapped)
        m.cancelScan()
        try await settle(m)
        #expect(m.root === before && !m.refreshing)
    }

    @Test func anotherFolderStartsAFreshMap() async throws {
        let box = try Box()
        let m = box.model()
        m.scan(path: box.mapped)
        try await settle(m)
        m.scan(path: box.mapped + "/Music")
        #expect(!m.refreshing && m.showingLive)
        try await settle(m)
        #expect(m.root?.path == box.mapped + "/Music")
    }
}

@MainActor
@Suite struct DiskMapOpenedScanTests {
    @Test func aSavedScanIsOnlyLookedAt() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "opened-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let u = root.appending(path: "home/Movies/film.mov")
        try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 1, count: 2_000_000).write(to: u)
        let tree = StorageScanner.scan(path: root.appending(path: "home").path, workers: 2).root
        let file = root.appending(path: "saved.mymolescan")
        try ScanExport(of: tree).data().write(to: file)

        let m = StorageModel()
        m.snapshotBase = root.appending(path: "snapshots")
        m.tab = .skipped
        await m.largeFileRows.update(count: 0, key: "previous") { .init() }
        await m.open(exported: file)
        #expect(m.tab == .browse)
        #expect(!m.largeFileRows.settled)
        #expect(m.opened?.file == "saved.mymolescan" && m.root?.size == tree.size)
        // Nothing can be chosen, so nothing can be moved.
        m.mark([Marked(path: u.path, name: "film.mov", size: 2_000_000, isFolder: false)])
        #expect(m.marked.isEmpty && !m.canTrash)
        m.trashMarked()
        #expect(FileManager.default.fileExists(atPath: u.path))
    }

    /// Scanning the folder a saved scan shows starts a map of its own: the
    /// saved rows are from another moment and never become this scan's rows.
    @Test func scanningTheFolderOfASavedScanStartsAFreshMap() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "opened-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let u = root.appending(path: "home/Movies/film.mov")
        try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 1, count: 2_000_000).write(to: u)
        let tree = StorageScanner.scan(path: root.appending(path: "home").path, workers: 2).root
        let file = root.appending(path: "saved.mymolescan")
        try ScanExport(of: tree).data().write(to: file)
        // The film is gone by the time its folder is scanned again.
        try FileManager.default.removeItem(at: u)

        let m = StorageModel()
        m.snapshotBase = root.appending(path: "snapshots")
        await m.open(exported: file)
        #expect(m.opened != nil && m.root?.fileCount == 1 && m.largeFiles.count == 1)
        m.scan(path: m.rootPath)
        // The saved tree and its list are let go at once, not kept as the new scan's map.
        #expect(m.opened == nil && m.root == nil && m.largeFiles.isEmpty && !m.refreshing)
        await m.scanJob?.value
        #expect(m.root?.fileCount == 0 && m.largeFiles.isEmpty && !m.incomplete)
    }
}
