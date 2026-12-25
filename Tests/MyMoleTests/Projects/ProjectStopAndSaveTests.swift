import Foundation
import StorageKit
import Synchronization
import Testing

@testable import MyMole
@testable import StorageCore

/// Stopping the pane's walks and moves, and what is saved after a change,
/// on synthetic projects of the test's own. Scans, measures and checks are
/// answered by the test; none walks a real folder.
@MainActor
@Suite struct ProjectStopAndSaveTests {
    private final class Box {
        let root = FileManager.default.temporaryDirectory.appending(path: "projects-stop-\(UUID().uuidString)")
        var store: URL { root.appending(path: "store") }
        var project: String { root.appending(path: "App").path }
        var build: String { project + "/.build" }

        deinit { try? FileManager.default.removeItem(at: root) }

        func file(_ rel: String) throws {
            let u = root.appending(path: rel)
            try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(repeating: 5, count: 2_000).write(to: u)
        }

        func exists(_ rel: String) -> Bool { FileManager.default.fileExists(atPath: root.path + "/" + rel) }

        private func item(_ name: String, _ category: FootprintCategory) -> FootprintItem {
            FootprintItem(
                id: "inside:" + name, category: category, title: name, location: project, attribution: .inside,
                entries: [FootprintEntry(path: project + "/" + name, bytes: 2_000, modified: .distantPast)])
        }

        var footprint: ProjectFootprint {
            ProjectFootprint(
                project: DevProject(path: project, markers: ["package.json"]),
                items: [item(".build", .build), item("node_modules", .dependencies)])
        }

        @MainActor func model() -> ProjectsModel {
            let m = ProjectsModel(
                footprints: [footprint], base: store, defaults: testDefaults(in: store), logURL: root.appending(path: "history.json"))
            m.trashBackend = testBin(root)
            m.jobs = TrashJobs()
            return m
        }
    }

    /// Waits for `condition`, for `seconds` at most.
    private func wait(seconds: Double = 10, _ condition: () -> Bool) async throws {
        for _ in 0..<Int(seconds * 200) where !condition() { try await Task.sleep(for: .milliseconds(5)) }
    }

    /// Holds a walk's thread until `progress` is stopped; the test always stops it,
    /// and a busy Mac may take seconds to get there.
    nonisolated private static func hold(until progress: ScanProgress) {
        for _ in 0..<4_000 where !progress.isCancelled { Thread.sleep(forTimeInterval: 0.005) }
    }

    private func titles(_ m: ProjectsModel) -> [String] {
        m.footprints.first?.items.map(\.title).sorted() ?? []
    }

    @Test func aScanStoppedWhileMeasuringKeepsTheProjectAsItWas() async throws {
        let box = Box()
        let m = box.model()
        m.chosen = [box.build]
        let unmeasured = ProjectFootprint(project: box.footprint.project, items: [], measured: false)
        m.listProjects = { _, _, progress, _, onFound, onProject in
            onFound([unmeasured])
            Self.hold(until: progress)
            // What a measure cut short by the stop holds: no inside data.
            onProject(unmeasured)
            return ProjectListing(footprints: [unmeasured])
        }
        m.scan()
        try await wait { m.footprints.first?.measured == false }
        m.stop()
        await m.scanJob?.value
        try await wait { !m.scanning }
        // Past the interval measured projects are delivered on.
        try await Task.sleep(for: .milliseconds(250))
        #expect(titles(m) == [".build", "node_modules"])
        #expect(m.chosen == [box.build])
    }

    @Test func aScanStoppedWhileLookingKeepsTheList() async throws {
        let box = Box()
        let m = box.model()
        m.listProjects = { _, _, progress, _, onFound, _ in
            Self.hold(until: progress)
            // What a search cut short by the stop found.
            onFound([])
            return ProjectListing(footprints: [])
        }
        m.scan()
        m.stop()
        await m.scanJob?.value
        try await wait { !m.scanning }
        try await Task.sleep(for: .milliseconds(50))
        #expect(titles(m) == [".build", "node_modules"])
    }

    /// Values sent before the main actor is free again arrive in one
    /// delivery, in the order sent, and later ones in the next.
    @Test func valuesSentTogetherArriveInOneDeliveryInOrder() async throws {
        let got = Mutex<[[Int]]>([])
        let batch = InOrderBatch<Int>(interval: .milliseconds(20)) { values in got.withLock { $0.append(values) } }
        // On the main actor with no suspension between them: no delivery can start in between.
        batch.send(1)
        batch.send(2)
        batch.send(3)
        try await wait { !got.withLock { $0 }.isEmpty }
        #expect(got.withLock { $0 } == [[1, 2, 3]])
        batch.send(4)
        try await wait { got.withLock { $0 }.count == 2 }
        #expect(got.withLock { $0 } == [[1, 2, 3], [4]])
    }

    @Test func measuredProjectsArriveTogetherInOrder() async throws {
        let box = Box()
        let m = box.model()
        let projects = ["A", "B", "C"].map { DevProject(path: box.root.path + "/" + $0, markers: ["package.json"]) }
        let unmeasured = projects.map { ProjectFootprint(project: $0, items: [], measured: false) }
        let measured = projects.map { ProjectFootprint(project: $0, items: []) }
        let release = Mutex(false)
        m.listProjects = { _, _, progress, _, onFound, onProject in
            onFound(unmeasured)
            for f in measured { onProject(f) }
            for _ in 0..<4_000 where !release.withLock({ $0 }) && !progress.isCancelled { Thread.sleep(forTimeInterval: 0.005) }
            return ProjectListing(footprints: measured)
        }
        m.scan()
        try await wait { m.footprints.count == 3 }
        let revision = m.dashboardRevision
        let early = m.measuredCount
        try await wait { m.measuredCount == 3 }
        #expect(m.measuredCount == 3 && m.footprints.allSatisfy(\.measured))
        #expect(m.footprints.map(\.id) == projects.map(\.path))
        // Never more than a change of the list each; one for all three unless
        // the sender was held up between them on a busy Mac.
        let changes = Int(m.dashboardRevision - revision)
        #expect(early == 3 ? changes == 0 : (1...3).contains(changes))
        release.withLock { $0 = true }
        await m.scanJob?.value
        try await wait { !m.scanning }
    }

    @Test func checksBeforeAMoveDontHoldTheTurn() async throws {
        let box = Box()
        try box.file("App/.build/out")
        let m = box.model()
        let checks = Mutex(0)
        m.guardPath = { _, _, _ in
            checks.withLock { $0 += 1 }
            Thread.sleep(forTimeInterval: 0.3)
            return nil
        }
        #expect(m.freeableBytes == 4_000)
        // Any wait for the turn counts as long here, so the entry is checked again.
        m.checksStayFreshFor = .zero
        m.chosen = [box.build]
        m.trashChosen()
        try await wait { checks.withLock { $0 } >= 1 }
        // Another pane's move gets its turn while Projects is still checking.
        let other = await m.jobs.perform(.moveToTrash) { _ in true }
        #expect(other && m.trashing && box.exists("App/.build/out"))
        try await wait { !m.trashing }
        #expect(!box.exists("App/.build"))
        // Checked once before and once more as the move reached it.
        #expect(checks.withLock { $0 } == 2)
        #expect(m.freeableBytes == 2_000 && m.heatCounts().values.reduce(0, +) == 1)
        #expect(!m.jobs.isBusy)
    }

    /// With the turn free, the move goes on the checks it just made: other
    /// panes never wait for a second round of Git inside the turn.
    @Test func aMoveThatGetsItsTurnAtOnceGoesOnTheChecksItMade() async throws {
        let box = Box()
        try box.file("App/.build/out")
        let m = box.model()
        let checks = Mutex(0)
        m.guardPath = { _, _, _ in
            checks.withLock { $0 += 1 }
            return nil
        }
        m.chosen = [box.build]
        m.trashChosen()
        try await wait { !m.trashing }
        #expect(!box.exists("App/.build"))
        #expect(checks.withLock { $0 } == 1)
    }

    @Test func aStopDuringTheChecksMovesNothing() async throws {
        let box = Box()
        try box.file("App/.build/out")
        let m = box.model()
        let checks = Mutex(0)
        m.guardPath = { _, _, _ in
            checks.withLock { $0 += 1 }
            Thread.sleep(forTimeInterval: 0.3)
            return nil
        }
        m.chosen = [box.build]
        m.trashChosen()
        try await wait { checks.withLock { $0 } >= 1 }
        #expect(m.jobs.isBusy && m.jobs.running == nil)
        m.jobs.stop()
        try await wait { !m.trashing }
        #expect(box.exists("App/.build/out") && titles(m) == [".build", "node_modules"])
        #expect(m.notice?.text == "Nothing was moved to the Trash; MyMole couldn't move it: Stopped before it was moved.")
        #expect(checks.withLock { $0 } == 1 && !m.jobs.isBusy)
    }

    @Test func aMoveOrARescanForgetsTheSavedResult() async throws {
        let box = Box()
        try box.file("App/.build/out")
        let m = box.model()
        ProjectStore.save(m.footprints, roots: [], base: box.store)
        #expect(ProjectStore.loadLast(roots: [], base: box.store) != nil)
        m.chosen = [box.build]
        m.trashChosen()
        try await wait { !m.trashing }
        #expect(!box.exists("App/.build"))
        StoreWrites.flush()
        #expect(ProjectStore.loadLast(roots: [], base: box.store) == nil)

        ProjectStore.save(m.footprints, roots: [], base: box.store)
        let now = try #require(m.footprints.first)
        m.measureProject = { _, _, _ in now }
        m.rescan(box.project)
        try await wait { m.rescanning.isEmpty }
        StoreWrites.flush()
        #expect(ProjectStore.loadLast(roots: [], base: box.store) == nil)
    }

    @Test func aCompleteScanIsSavedWithTheOtherSavedResults() async throws {
        let box = Box()
        let m = box.model()
        let listing = ProjectListing(footprints: [box.footprint])
        m.listProjects = { _, _, _, _, _, _ in listing }
        m.scan()
        await m.scanJob?.value
        try await wait { !m.scanning }
        StoreWrites.flush()
        #expect(ProjectStore.loadLast(roots: [], base: box.store)?.footprints.count == 1)
    }

    @Test func stopEndsARescanWalk() async throws {
        let box = Box()
        let m = box.model()
        let before = m.footprints
        let started = Mutex(false)
        let stopped = Mutex(false)
        m.measureStopping = { project, _, _, progress in
            started.withLock { $0 = true }
            Self.hold(until: progress)
            stopped.withLock { $0 = progress.isCancelled }
            return ProjectFootprint(project: project, items: [])
        }
        m.rescan(box.project)
        // It may wait for a slot the other walks hold.
        try await wait { started.withLock { $0 } }
        m.stop()
        try await wait { stopped.withLock { $0 } }
        #expect(stopped.withLock { $0 } && m.rescanning.isEmpty)
        try await Task.sleep(for: .milliseconds(50))
        #expect(m.footprints == before)
    }

    @Test func aChangedEntryEndsItsMeasuring() async throws {
        let box = Box()
        let m = box.model()
        let started = Mutex(false)
        let stopped = Mutex(false)
        m.readContentsStopping = { _, _, progress in
            started.withLock { $0 = true }
            Self.hold(until: progress)
            stopped.withLock { $0 = progress.isCancelled }
            return nil
        }
        m.loadContents(box.build)
        try await wait { started.withLock { $0 } }
        m.dropContents(touching: [box.build])
        try await wait { stopped.withLock { $0 } }
        #expect(stopped.withLock { $0 })
        #expect(m.contents[box.build] == nil && m.loadingContents[box.build] == nil)
    }

    /// Chosen for having been left alone, on the saved result of an earlier
    /// day; the scan then finds that it was used since.
    @Test func whatAScanFindsChangedIsNoLongerChosenForItsAge() async throws {
        let box = Box()
        let old = Date().addingTimeInterval(-200 * 86_400)
        let project = box.footprint.project
        func footprint(_ dates: [(name: String, modified: Date)]) -> ProjectFootprint {
            ProjectFootprint(project: project, items: dates.map { d in
                FootprintItem(id: "inside:" + d.name, category: .build, title: d.name, location: project.path, attribution: .inside,
                              entries: [FootprintEntry(path: project.path + "/" + d.name, bytes: 2_000, modified: d.modified)])
            })
        }
        let before = footprint([(".build", old), ("dist", old)])
        let after = ProjectListing(footprints: [footprint([(".build", Date()), ("dist", old)])])
        let dist = project.path + "/dist"
        func scanned(_ choose: (ProjectsModel) -> Void) async throws -> Set<String> {
            let m = ProjectsModel(footprints: [before], base: box.store, defaults: testDefaults(in: box.store),
                                  logURL: box.root.appending(path: "history.json"))
            choose(m)
            #expect(m.chosen == [box.build, dist])
            m.listProjects = { _, _, _, _, _, _ in after }
            m.scan()
            await m.scanJob?.value
            try await wait { !m.scanning }
            return m.chosen
        }
        #expect(try await scanned { $0.chooseRebuildable(in: [project.id]) } == [dist])
        #expect(try await scanned { m in
            m.age = .quarter
            before.items.forEach(m.toggle)
        } == [dist])
        #expect(try await scanned { m in
            m.acceptUnused(UnusedOffer(paths: [box.build, dist], bytes: 4_000, days: 180, scope: [project.id]))
        } == [dist])
        // Ticked by hand, whatever its age: the user's own choice stands.
        #expect(try await scanned { m in before.items.forEach(m.toggle) } == [box.build, dist])
    }

    @Test func anOfferDoesntChooseWhatChangedSince() throws {
        let box = Box()
        let m = box.model()
        let item = FootprintItem(id: "inside:.build", category: .build, title: ".build", location: box.project, attribution: .inside,
                                 entries: [FootprintEntry(path: box.build, bytes: 2_000, modified: Date())])
        let changed = ProjectsModel(footprints: [ProjectFootprint(project: box.footprint.project, items: [item])], base: box.store,
                                    defaults: testDefaults(in: box.store), logURL: box.root.appending(path: "history.json"))
        let offer = UnusedOffer(paths: [box.build], bytes: 2_000, days: 180, scope: [box.project])
        m.acceptUnused(offer)
        changed.acceptUnused(offer)
        #expect(m.chosen == [box.build] && changed.chosen.isEmpty)
    }

    /// The last projects measured may not have been delivered when the scan ends.
    @Test func whatWasReadInsideAnEntryIsReadAgainAfterAQuickScan() async throws {
        let box = Box()
        let m = box.model()
        let tree = Folder(name: ".build", parent: nil, rootPath: box.build)
        m.contents[box.build] = tree
        let fresh = box.footprint
        m.listProjects = { _, _, _, _, onFound, onProject in
            onFound([fresh])
            onProject(fresh)
            return ProjectListing(footprints: [fresh])
        }
        m.scan()
        await m.scanJob?.value
        try await wait { !m.scanning }
        #expect(m.contents[box.build] == nil)
    }
}
