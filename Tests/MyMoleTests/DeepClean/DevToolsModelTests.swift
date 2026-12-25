import Foundation
import StorageKit
import Synchronization
import Testing

@testable import MyMole

/// The Developer Tools sheet's model with an injected command runner: what
/// starts chosen, and that only the chosen items' own commands run.
@MainActor
@Suite struct DevToolsModelTests {
    final class Fake: Sendable {
        let calls = Mutex<[[String]]>([])
        let output: String
        init(_ output: String) { self.output = output }
        var runner: CommandRunner {
            CommandRunner(run: { exe, args in
                self.calls.withLock { $0.append([exe] + args) }
                return args.first == "system" ? (0, self.output) : (0, "")
            }, exists: { $0 == "/usr/local/bin/docker" })
        }
    }

    /// A log no test reads: its folder can't be made, so nothing is written.
    static let unwritten = URL(filePath: "/dev/null/history.json")

    static let df = """
    {"Images":[{"Containers":"0","ID":"sha256:aaa1","Repository":"<none>","Tag":"<none>","Size":"120MB"},\
    {"Containers":"0","ID":"sha256:bbb2","Repository":"web","Tag":"1.0","Size":"1.5GB"}],\
    "Containers":[],"Volumes":[{"Name":"pgdata","Labels":"","Links":"0","Size":"2GB"}],"BuildCache":[]}
    """

    @Test func onlyWhatRebuildsStartsChosenAndOnlyChosenItemsAreRemoved() async throws {
        let fake = Fake(Self.df)
        let model = DevToolsModel(home: "/var/empty", runner: fake.runner, running: { [] }, logURL: Self.unwritten)
        await model.load()
        let listing = try #require(model.listing)
        #expect(listing.items.count == 3)
        #expect(model.chosen == ["docker.image.sha256:aaa1"])
        let taggedImage = try #require(listing.items.first { $0.name == "web:1.0" })
        let volume = try #require(listing.items.first { $0.name == "pgdata" })
        #expect(taggedImage.canRemove)
        #expect(!volume.canRemove)
        model.toggle("docker.volume.pgdata")
        #expect(model.chosen == ["docker.image.sha256:aaa1"])
        await model.remove(model.chosenItems)
        let removals = fake.calls.withLock { $0 }.filter { $0.dropFirst().first != "system" }
        #expect(removals == [["/usr/local/bin/docker", "image", "rm", "sha256:aaa1"]])
        #expect(model.report?.removed == ["docker.image.sha256:aaa1"])
    }

    @Test func aReviewForAnEarlierChoiceDoesNotRunAModifiedSelection() async {
        let fake = Fake(Self.df)
        let model = DevToolsModel(home: "/var/empty", runner: fake.runner, running: { [] }, logURL: Self.unwritten)
        await model.load()
        let reviewed = model.chosenItems
        let callsBeforeReview = fake.calls.withLock { $0 }

        model.toggle("docker.image.sha256:bbb2")
        #expect(model.chosen == ["docker.image.sha256:aaa1", "docker.image.sha256:bbb2"])
        await model.remove(reviewed)

        #expect(model.report?.refused == ["docker.image.sha256:aaa1"])
        #expect(fake.calls.withLock { $0 } == callsBeforeReview)
    }

    @Test func aRefreshKeepsItsSelectionUntilItsInventoryIsReady() async throws {
        let fake = Fake(Self.df)
        let reads = Mutex(0)
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let model = DevToolsModel(home: "/var/empty", runner: fake.runner, running: {
            let count = reads.withLock { $0 += 1; return $0 }
            if count == 2 { _ = release.wait(timeout: .now() + 5) }
            return []
        }, logURL: Self.unwritten)
        await model.load()
        model.toggle("docker.image.sha256:aaa1")
        model.toggle("docker.image.sha256:bbb2")
        let refresh = Task { await model.load() }
        for _ in 0..<200 where reads.withLock({ $0 }) < 2 { try await Task.sleep(for: .milliseconds(5)) }
        try #require(model.loading)
        model.toggleAllChoices()
        await model.load()
        #expect(reads.withLock { $0 } == 2)
        release.signal()
        await refresh.value
        #expect(!model.loading && model.chosen == ["docker.image.sha256:bbb2"])
    }

    /// Stop during a removal ends the tool's command and begins no other
    /// item; the count shows the run's size while it runs, and the report
    /// says it was stopped.
    @Test func stopEndsTheRemovalAndReportsWhatStayed() async throws {
        let removals = Mutex<[[String]]>([])
        let df = Self.df
        let runner = CommandRunner(run: { _, args in
            args.first == "system" ? (0, df) : (0, "")
        }, exists: { $0 == "/usr/local/bin/docker" }, runStoppable: { exe, args, stop in
            if args.first == "system" { return (0, df) }
            removals.withLock { $0.append([exe] + args) }
            // Held a fixed short time at most: a command that isn't ended finishes.
            for _ in 0..<500 where !stop.isStopped { usleep(10_000) }
            return stop.isStopped ? (CommandRunner.stopped, "") : (0, "")
        })
        let model = DevToolsModel(home: "/var/empty", runner: runner, running: { [] }, logURL: Self.unwritten)
        await model.load()
        model.toggle("docker.image.sha256:bbb2")
        let chosen = model.chosenItems
        try #require(chosen.count == 2)
        let run = Task { await model.remove(chosen) }
        for _ in 0..<500 where removals.withLock({ $0.isEmpty }) { try await Task.sleep(for: .milliseconds(10)) }
        try #require(model.removing && model.canStop)
        #expect(model.removalProgress?.total == 2)
        model.stop()
        #expect(model.stopping && !model.canStop)
        await run.value
        #expect(removals.withLock { $0 }.count == 1)
        let report = try #require(model.report)
        #expect(report.wasStopped && report.removed.isEmpty)
        #expect(report.interrupted == [chosen[0].id] && report.stopped == [chosen[1].id])
        #expect(!model.removing && !model.stopping && model.removalProgress == nil)
    }

    /// History names the run, counts what a tool deleted apart from what
    /// went to the Trash, and keeps a run that stopped before any item out.
    @Test func aRemovalIsKeptInHistory() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "devtools-log-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let log = root.appending(path: "history.json")
        let model = DevToolsModel(home: "/var/empty", runner: Fake(Self.df).runner, running: { [] }, logURL: log)
        await model.load()
        await model.remove(model.chosenItems)
        let run = try #require(CleanupLog.load(from: log).first)
        #expect(run.kind == .developerTools && run.items == 0 && run.deleted == 1 && run.failed == 0)
        #expect(run.bytes == 120_000_000 && run.freedSomething)

        var stopped = DevTools.Report()
        stopped.stopped = ["a", "b"]
        CleanupLog.submit(DevToolsModel.record(stopped, of: []), to: log)
        #expect(CleanupLog.load(from: log).count == 1)
    }

    /// A removal is a job like a pane's move: it waits its turn, and a quit
    /// stops it and can wait for its end.
    @Test func aRemovalWaitsItsTurnAndAQuitStopsIt() async throws {
        let fake = Fake(Self.df)
        let model = DevToolsModel(home: "/var/empty", runner: fake.runner, running: { [] }, logURL: Self.unwritten)
        let jobs = TrashJobs()
        model.jobs = jobs
        await model.load()
        let chosen = model.chosenItems
        try #require(!chosen.isEmpty)
        let before = fake.calls.withLock { $0 }
        let other = await jobs.begin(.moveToTrash)
        let run = Task { await model.remove(chosen) }
        for _ in 0..<500 where jobs.waiting == 0 { try await Task.sleep(for: .milliseconds(5)) }
        #expect(model.removing && jobs.waiting == 1)
        #expect(fake.calls.withLock { $0 } == before)
        jobs.stop()
        jobs.end(other)
        await run.value
        #expect(!jobs.isBusy && !model.removing)
        #expect(model.report?.removed.isEmpty == true)
    }
}
