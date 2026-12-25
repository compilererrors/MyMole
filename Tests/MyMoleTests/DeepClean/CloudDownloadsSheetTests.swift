import Foundation
import StorageKit
import Synchronization
import Testing

@testable import MyMole

/// Choosing iCloud downloads many at a time: the same as one at a time.
@MainActor @Suite struct CloudDownloadsSheetTests {
    private func item(_ name: String, uploaded: Bool = true) -> CloudDownloads.Item {
        CloudDownloads.Item(path: "/Users/synthetic/Library/Mobile Documents/com~apple~CloudDocs/" + name, bytes: 2_000_000, lastOpened: nil, uploaded: uploaded)
    }

    @Test func tickingManyRowsChoosesOnlyWhatIsUploadedInFull() {
        let items = [item("a.mov"), item("b.mov", uploaded: false), item("c.mov"), item("d.mov")]
        let paths = items.map(\.path)
        let all = CloudDownloadsModel.marks([], setting: paths, to: true, in: items)
        #expect(all == [paths[0], paths[2], paths[3]])
        // A row that is no longer listed isn't chosen either.
        #expect(CloudDownloadsModel.marks([], setting: [paths[0], "/elsewhere/x.mov"], to: true, in: items) == [paths[0]])
        // Unticking takes only the rows named, and leaves the others chosen.
        #expect(CloudDownloadsModel.marks(all, setting: [paths[2], paths[1]], to: false, in: items) == [paths[0], paths[3]])
        #expect(CloudDownloadsModel.marks(all, setting: [], to: true, in: items) == all)
    }

    /// Quitting asks every job to stop and waits for them: a removal ends
    /// after the file under way, and tells what stayed.
    @Test func aQuitStopsTheRemovalBetweenFilesAndCanWaitForIt() async throws {
        let items = [item("a.mov"), item("b.mov"), item("c.mov")]
        let begun = Mutex<[String]>([])
        let release = DispatchSemaphore(value: 0)
        let model = CloudDownloadsModel(list: { _ in items }, removeOne: { path in
            begun.withLock { $0.append(path) }
            _ = release.wait(timeout: .now() + 5)
            return ([path], [:])
        }, logURL: URL(filePath: "/dev/null/history.json"))
        let jobs = TrashJobs()
        model.jobs = jobs
        await model.load()
        model.setChosen(items.map(\.path), checked: true)
        let run = Task { await model.remove() }
        for _ in 0..<500 where begun.withLock({ $0.isEmpty }) { try await Task.sleep(for: .milliseconds(5)) }
        #expect(jobs.isBusy && model.working && model.removalProgress?.total == 3)
        // The list isn't read again under a removal, as when its pane comes back.
        await model.load()
        #expect(model.items?.count == 3)
        jobs.stop()
        release.signal()
        await run.value
        #expect(!jobs.isBusy && !model.working)
        #expect(begun.withLock { $0 } == [items[0].path])
        #expect(model.items?.map(\.path) == [items[1].path, items[2].path])
        model.closed()
        #expect(model.result == nil)
    }

    /// A removed download is still in iCloud: History counts it as freed,
    /// never as deleted for good or as something in the Trash.
    @Test func aRemovalIsKeptInHistory() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "cloud-log-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let log = root.appending(path: "history.json")
        let items = [item("a.mov"), item("b.mov"), item("c.mov")]
        let model = CloudDownloadsModel(list: { _ in items }, removeOne: { path in
            path.hasSuffix("b.mov") ? ([], [path: "busy"]) : ([path], [:])
        }, logURL: log)
        await model.load()
        model.setChosen(items.map(\.path), checked: true)
        await model.remove()
        let run = try #require(CleanupLog.load(from: log).first)
        #expect(run.kind == .cloudDownloads && run.items == 2 && run.failed == 1 && run.deleted == 0)
        #expect(run.bytes == items[0].bytes + items[2].bytes)
        #expect(!HistoryView.inTrashWithoutUndo(run, undoable: false))
    }
}
