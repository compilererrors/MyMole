import Foundation
import AppKit
import SwiftUI
import MyMoleDesign
import Synchronization
import Testing

@testable import MyMole
import StorageKit
@testable import StorageCore

/// Stop on a disk that doesn't answer: one read the system can't interrupt
/// is left to end on its own, and the map stops waiting for it.
@MainActor @Suite struct SlowDiskStopTests {
    private final class Box {
        let root = FileManager.default.temporaryDirectory.appending(path: "slow-disk-stop-\(UUID().uuidString)")
        var home: String { root.appending(path: "home").path }

        init() throws {
            try FileManager.default.createDirectory(at: root.appending(path: "home/a"), withIntermediateDirectories: true)
            try Data(repeating: 1, count: 4_000).write(to: root.appending(path: "home/a/f.bin"))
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
            return model
        }
    }

    @Test func delayedMapIndicatorAppearsOnlyWhileTheChartIsPending() async throws {
        let box = try Box()
        let model = box.model()
        let held = DispatchSemaphore(value: 0)
        defer { held.signal() }
        model.scanFolder = { path, progress, workers, root, subtree, skip in
            held.wait()
            return StorageScanner.scan(path: path, progress: progress, workers: workers, onRoot: root, onSubtree: subtree, skip: skip)
        }
        model.scan(path: box.home)
        try #require(model.awaitingChart)
        let host = NSHostingView(rootView: DeferredMapActivity(model: model))
        host.sizingOptions = []
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 440, height: 480),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        func rings() -> [CAGradientLayer] { loadingSweeps(in: host, type: .conic) }
        #expect(rings().isEmpty)
        let size = host.bounds.size
        for _ in 0..<250 where rings().isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        #expect(rings().count == 1 && host.bounds.size == size)
        held.signal()
        await model.scanJob?.value
        try #require(!model.awaitingChart)
        // Simulate a queued placeholder that enters after the scan finished.
        let late = NSHostingView(rootView: DeferredMapActivity(model: model))
        late.sizingOptions = []
        window.contentView = late
        late.layoutSubtreeIfNeeded()
        try await Task.sleep(for: DSLoading.delay + .milliseconds(90))
        #expect(loadingSweeps(in: late, type: .conic).isEmpty)
    }

    @Test func theFirstPublishedBytesRevealTheChartBeforeTheScanEnds() async throws {
        let box = try Box()
        let model = box.model()
        let startBranch = DispatchSemaphore(value: 0)
        let finish = DispatchSemaphore(value: 0)
        defer { startBranch.signal(); finish.signal() }
        model.scanFolder = { path, progress, workers, root, subtree, skip in
            let result = StorageScanner.scan(path: path, progress: progress, workers: workers, onRoot: {
                root($0)
                startBranch.wait()
            }, onSubtree: subtree, skip: skip)
            finish.wait()
            return result
        }
        model.scan(path: box.home)
        #expect(model.awaitingChart)
        for _ in 0..<500 where model.root == nil { try await Task.sleep(for: .milliseconds(5)) }
        try #require(model.root != nil && model.awaitingChart)
        let root = try #require(model.root)
        #expect(model.chartedSize(root) == 0)
        startBranch.signal()
        for _ in 0..<500 where model.awaitingChart { try await Task.sleep(for: .milliseconds(5)) }
        #expect(model.scanning && !model.awaitingChart)
        let bytes = model.chartedSize(root)
        #expect(bytes > 0 && bytes == root.subfolders.first?.size)
        finish.signal()
        await model.scanJob?.value
        #expect(!model.awaitingChart)
    }

    @Test func stopLetsGoOfADiskThatDoesntAnswer() async throws {
        let box = try Box()
        let model = box.model()
        model.scanBudget = ScanBudget(slots: 2)
        model.stopWait = .milliseconds(200)
        let held = DispatchSemaphore(value: 0)
        defer { held.signal() }
        let reading = Atomic(false)
        model.scanFolder = { path, progress, workers, root, subtree, skip in
            reading.store(true, ordering: .relaxed)
            // A read in the kernel: it ends when the disk answers, whatever Stop says.
            held.wait()
            return StorageScanner.scan(path: path, progress: progress, workers: workers, onRoot: root, onSubtree: subtree, skip: skip)
        }
        model.scan(path: box.home)
        let stopped = try #require(model.scanJob)
        for _ in 0..<500 where !reading.load(ordering: .relaxed) { try await Task.sleep(for: .milliseconds(5)) }
        let readStarted = reading.load(ordering: .relaxed)
        try #require(readStarted)
        model.cancelScan()
        for _ in 0..<400 where model.scanning { try await Task.sleep(for: .milliseconds(5)) }
        try #require(!model.scanning && model.root == nil)
        #expect(!model.awaitingChart)
        #expect(model.notice?.text.contains("slow to answer") == true)

        // Start a different map while the stopped read is still blocked.
        model.scanFolder = { path, progress, workers, root, subtree, skip in
            StorageScanner.scan(path: path, progress: progress, workers: workers, onRoot: root, onSubtree: subtree, skip: skip)
        }
        let path = box.home + "/a"
        model.scan(path: path)
        let replacement = try #require(model.scanJob)
        await replacement.value
        let map = try #require(model.root)
        #expect(map.path == path && map.fileCount == 1)

        held.signal()
        await stopped.value
        try await Task.sleep(for: .milliseconds(100))
        #expect(!model.scanning && model.root === map && model.current === map)
    }

    /// Only a stop seen to end within the wait says something: a busy Mac can
    /// hold it up past a short one, and then the notice is right. It's tried
    /// again with a longer wait.
    @Test func aDiskThatStopsAtOnceShowsNoNotice() async throws {
        for wait in [Duration.milliseconds(300), .seconds(1), .seconds(3), .seconds(10)] {
            let box = try Box()
            let model = box.model()
            model.stopWait = wait
            let reading = Atomic(false)
            model.scanFolder = { path, progress, workers, root, subtree, skip in
                reading.store(true, ordering: .relaxed)
                while !progress.isCancelled { usleep(2_000) }
                return StorageScanner.scan(path: path, progress: progress, workers: workers, onRoot: root, onSubtree: subtree, skip: skip)
            }
            model.scan(path: box.home)
            for _ in 0..<500 where !reading.load(ordering: .relaxed) { try await Task.sleep(for: .milliseconds(5)) }
            let asked = ContinuousClock.now
            model.cancelScan()
            await model.scanJob?.value
            let inTime = !model.scanning && ContinuousClock.now - asked < wait
            guard inTime else { continue }
            #expect(model.notice == nil)
            // The wait runs out after the stop, and still says nothing.
            try await Task.sleep(until: asked + wait + .milliseconds(200), clock: .continuous)
            #expect(!model.scanning && model.notice == nil)
            return
        }
        Issue.record("No stop ended within its wait")
    }
}
