import Darwin
import Foundation
import Synchronization
import Testing

@testable import MyMole
import StorageKit

/// Rescan Entire Map reads only the folders the event history says
/// changed, and the map it makes equals a full scan of the same folder.
@MainActor @Suite struct IncrementalRescanTests {
    private final class Box {
        let root = FileManager.default.temporaryDirectory.appending(path: "incremental-rescan-\(UUID().uuidString)")
        var home: String { root.appending(path: "home").path }

        init() throws { try FileManager.default.createDirectory(at: root.appending(path: "home"), withIntermediateDirectories: true) }
        deinit { try? FileManager.default.removeItem(at: root) }

        func file(_ rel: String, bytes: Int) throws {
            let url = root.appending(path: "home/" + rel)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(repeating: 1, count: bytes).write(to: url)
        }

        @MainActor func model() -> StorageModel {
            let model = StorageModel()
            model.snapshotBase = root.appending(path: "snapshots")
            model.protections = UserProtections(root: root.appending(path: "support"))
            model.logURL = root.appending(path: "history.json")
            model.trashBackend = testBin(root)
            model.jobs = TrashJobs()
            model.scanBudget = ScanBudget(slots: 1)
            return model
        }
    }

    private func settle(_ model: StorageModel) async throws {
        for _ in 0..<2_000 {
            if !model.scanning { await model.scanJob?.value; if !model.scanning { return } }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw NSError(domain: "RescanTimeout", code: 1)
    }

    @Test func stoppingMapAccessCancelsThePendingRecheckAndClosesTheWatcher() async throws {
        let box = try Box()
        try box.file("Folder/item.bin", bytes: 32)
        try await Task.sleep(for: .seconds(1))
        let model = box.model()
        model.scan(path: box.home)
        await model.scanJob?.value
        model.rescan()
        let first = try #require(model.rescanJob)
        model.rescan()
        let second = try #require(model.rescanJob)
        await first.value
        #expect(first.isCancelled && model.rescanJob == second)

        model.stop()
        await second.value
        #expect(second.isCancelled && model.rescanJob == nil && model.notice == nil)
        // After the next grant the unobserved interval requires a fresh map.
        model.rescan()
        #expect(model.scanning && model.rescanJob == nil)
        await model.scanJob?.value
    }

    @Test func onlyTheChangedFoldersAreReadAndTheMapEqualsAFullScan() async throws {
        let box = try Box()
        try box.file("Projects/app/src/main.bin", bytes: 2 << 20)
        try box.file("Projects/web/index.bin", bytes: 1 << 20)
        try box.file("Music/song.bin", bytes: 3 << 20)
        // The history numbers an event when it takes it in: the files are let settle first, or
        // their own events would come after the scan and make the whole map be read again.
        try await Task.sleep(for: .seconds(1))
        let model = box.model()
        model.scan(path: box.home)
        await model.scanJob?.value
        #expect(model.lastDuration != nil)
        try await Task.sleep(for: .milliseconds(300))
        try box.file("Projects/app/src/extra.bin", bytes: 4 << 20)
        try box.file("Projects/web/assets/logo.bin", bytes: 2 << 20)
        // The history is written a moment after the change.
        try await Task.sleep(for: .seconds(1))
        model.rescan()
        try await settle(model)
        let full = StorageScanner.scan(path: box.home, workers: 1).root
        #expect(model.root?.size == full.size && model.root?.fileCount == full.fileCount)
        #expect(model.root?.find(path: box.home + "/Projects/web/assets")?.size == full.find(path: box.home + "/Projects/web/assets")?.size)
        // Read folder by folder, not as a whole map: a whole scan records how long it took.
        #expect(model.lastDuration == nil)
    }

    /// The watcher that takes over after a rescan starts from a moment
    /// taken before the last one is asked, so a change made in between is
    /// in at least one of them. With nothing to read, the last one stays.
    @Test func theNextWatcherStartsBeforeTheLastIsAsked() async throws {
        let box = try Box()
        try box.file("Folder/item.bin", bytes: 32)
        try box.file("Other/item.bin", bytes: 32)
        let model = box.model()
        let log = Mutex<[String]>([])
        let clock = Mutex<ChangedFolders.EventID>(0)
        let since = Mutex<[ObjectIdentifier: ChangedFolders.EventID]>([:])
        let changed = Mutex<[String]?>([])
        // Real watchers of the test's folder, from now: the moments the model asks for are only noted.
        let start = ChangedFolders.now()
        model.changeWatch = .init(
            now: { clock.withLock { $0 += 1; let t = $0; log.withLock { $0.append("now \(t)") }; return t } },
            watch: { root, from in
                guard let w = ChangedFolders.Watcher(root: root, since: start) else { return nil }
                since.withLock { $0[ObjectIdentifier(w)] = from }
                log.withLock { $0.append("watch \(from)") }
                return w
            },
            flush: { w in
                let from = since.withLock { $0[ObjectIdentifier(w)] ?? 0 }
                log.withLock { $0.append("flush \(from)") }
                return changed.withLock { $0 }
            })
        func take() -> [String] { log.withLock { let l = $0; $0 = []; return l } }

        model.scan(path: box.home)
        try await settle(model)
        #expect(take() == ["now 1", "watch 1"])

        changed.withLock { $0 = [box.home + "/Folder"] }
        model.rescan()
        #expect(take() == ["now 2", "watch 2", "flush 1"])
        try await settle(model)
        #expect(model.lastDuration == nil && model.root?.find(path: box.home + "/Folder") != nil)

        // Nothing changed: the watcher from moment 2 is asked again, and stays.
        changed.withLock { $0 = [] }
        model.rescan()
        #expect(take() == ["now 3", "watch 3", "flush 2"])
        await model.rescanJob?.value
        #expect(take() == ["flush 2"])
        #expect(model.notice?.text == String(localized: "Nothing has changed since the last scan."))

        changed.withLock { $0 = [box.home + "/Other"] }
        model.rescan()
        #expect(take() == ["now 4", "watch 4", "flush 2"])
        try await settle(model)
        model.stop()
    }

    /// A folder read again that now holds another name of a file the map
    /// counts elsewhere leaves the map's size as it was.
    @Test func anotherNameOfACountedFileAddsNothingToTheMap() async throws {
        let box = try Box()
        try box.file("Music/song.bin", bytes: 3 << 20)
        try box.file("Projects/readme.bin", bytes: 32)
        // A name outside the map, so the file is hard-linked when the map is made.
        let song = box.home + "/Music/song.bin"
        #expect(link(song, box.root.path + "/song outside.bin") == 0)
        let model = box.model()
        let changed = Mutex<[String]?>([])
        let start = ChangedFolders.now()
        model.changeWatch = .init(
            now: { start },
            watch: { root, _ in ChangedFolders.Watcher(root: root, since: start) },
            flush: { _ in changed.withLock { $0 } })
        model.scan(path: box.home)
        try await settle(model)
        let before = try #require(model.root?.size)

        #expect(link(song, box.home + "/Projects/song link.bin") == 0)
        changed.withLock { $0 = [box.home + "/Projects"] }
        model.rescan()
        try await settle(model)
        #expect(model.lastDuration == nil)
        #expect(model.root?.size == before)
        let full = StorageScanner.scan(path: box.home, workers: 1).root
        #expect(model.root?.size == full.size && model.root?.fileCount == full.fileCount)
        model.stop()
    }
}
