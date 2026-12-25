import Foundation
import Observation
import StorageKit
import Testing

@testable import MyMole

/// Choosing folders and files inside a project's entries, in a synthetic
/// project folder; nothing is moved.
@MainActor
@Suite struct ProjectChoiceTests {
    final class Box {
        let root = FileManager.default.temporaryDirectory.appending(path: "choice-\(UUID().uuidString)").path
        init() throws {
            for f in ["App/.local/a/one.log", "App/.local/a/two.log", "App/.local/b/three.log", "App/.local/c.txt", "App/.build/x.o"] {
                let url = URL(fileURLWithPath: root + "/" + f)
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data(repeating: 1, count: 4096).write(to: url)
            }
        }
        deinit { try? FileManager.default.removeItem(atPath: root) }
        var project: String { root + "/App" }
    }

    private func model(_ box: Box) -> (ProjectsModel, FootprintItem, FootprintItem) {
        let p = box.project
        let local = FootprintItem(
            id: p + "#local", category: .localData, title: ".local", location: p, attribution: .inside,
            entries: [FootprintEntry(path: p + "/.local", bytes: 16384, modified: .distantPast)])
        let build = FootprintItem(
            id: p + "#build", category: .build, title: ".build", location: p, attribution: .inside,
            entries: [FootprintEntry(path: p + "/.build", bytes: 4096, modified: .distantPast)])
        let source = FootprintItem(
            id: p + "#source", category: .source, title: "Source", location: p, attribution: .inside,
            entries: [FootprintEntry(path: p + "/Sources", bytes: 100, modified: .distantPast)])
        let f = ProjectFootprint(project: DevProject(path: p, markers: [".git"]), items: [local, build, source])
        let store = URL(fileURLWithPath: box.root + "/store")
        let m = ProjectsModel(footprints: [f], base: store, defaults: testDefaults(in: store), logURL: store.appending(path: "history.json"))
        return (m, local, build)
    }

    @Test func choosingInsideAnEntryChoosesOnlyThatPart() async throws {
        let box = try Box()
        let (m, local, _) = model(box)
        let a = box.project + "/.local/a"
        m.toggle(path: a)
        #expect(m.chosen == [a])
        #expect(m.state(of: a) == .on)
        #expect(m.state(of: a + "/one.log") == .on)
        #expect(m.state(of: box.project + "/.local") == .mixed)
        #expect(m.check(local) == .mixed)
        let picked = try #require(m.chosenEntries.first)
        #expect(picked.part && picked.entry.path == a && picked.project == box.project)
        // Its size is measured off the main thread and arrives.
        for _ in 0..<100 where (m.chosenEntries.first?.entry.bytes ?? 0) == 0 { try await Task.sleep(for: .milliseconds(20)) }
        #expect(m.chosenBytes == 8192)
        #expect(m.chosenEntries.first?.entry.isDirectory == true)
    }

    /// A file part is read off the main thread too, where a share that
    /// stops answering can't hold up the window; it counts nothing until then.
    @Test func aFilePartChosenInsideAnEntryIsMeasuredInTheBackground() async throws {
        let box = try Box()
        let (m, _, _) = model(box)
        let c = box.project + "/.local/c.txt"
        m.toggle(path: c)
        #expect(m.chosen == [c])
        for _ in 0..<100 where (m.chosenEntries.first?.entry.bytes ?? 0) == 0 { try await Task.sleep(for: .milliseconds(20)) }
        let picked = try #require(m.chosenEntries.first)
        #expect(picked.part && picked.entry.path == c && picked.entry.isDirectory == false)
        #expect(m.chosenBytes == 4096)
    }

    @Test func aPartThatIsGoneCountsNothing() async throws {
        let box = try Box()
        let (m, _, _) = model(box)
        let gone = box.project + "/.local/missing.txt"
        m.toggle(path: gone)
        try await Task.sleep(for: .milliseconds(200))
        #expect(m.chosenBytes == 0)
    }

    @Test func bulkChoiceResolvesPartialItemsWithoutChangingOtherProjectItems() throws {
        let box = try Box()
        let (m, local, build) = model(box)
        m.toggle(build)
        m.toggle(path: box.project + "/.local/a")
        m.setListedItems([local], checked: true)
        #expect(m.check(local) == .on && m.check(build) == .on)
        m.setListedItems([local], checked: false)
        #expect(m.check(local) == .off && m.check(build) == .on)
    }

    @Test func unchoosingInsideAChosenEntryKeepsTheRestChosen() async throws {
        let box = try Box()
        let (m, local, _) = model(box)
        m.toggle(local)
        #expect(m.check(local) == .on)
        let one = box.project + "/.local/a/one.log"
        m.toggle(path: one)
        let l = box.project + "/.local"
        // One path is left out, however many entries surround it.
        #expect(m.chosen == [l] && m.excluded == [one])
        #expect(m.state(of: one) == .off)
        #expect(m.state(of: l + "/a/two.log") == .on && m.state(of: l + "/b") == .on)
        #expect(m.state(of: l + "/a") == .mixed)
        #expect(m.check(local) == .mixed)
        // The whole entry goes, without what's left out of it, once the
        // left-out file is measured off the main thread.
        for _ in 0..<100 where m.chosenEntries.first?.part != true { try await Task.sleep(for: .milliseconds(20)) }
        let picked = try #require(m.chosenEntries.first)
        #expect(m.chosenEntries.count == 1 && picked.entry.path == l && picked.part)
        #expect(picked.entry.bytes == 16384 - 4096)
        #expect(m.excluded(inside: l) == [one])
        // Ticked again, it's back in.
        m.toggle(path: one)
        #expect(m.chosen == [l] && m.excluded.isEmpty && m.check(local) == .on)
    }

    /// Many rows ticked at once end as they would one at a time, when none
    /// is inside another. Rows that depend on each other are refused with
    /// nothing changed, for the caller to take in order.
    @Test func manyUnrelatedPathsToggleAsTheyWouldOneAtATime() throws {
        let box = try Box()
        let l = box.project + "/.local"
        let siblings = [l + "/a", l + "/b", l + "/c.txt"]
        let asked = siblings + [l, l + "/a/one.log", l + "/a/two.log", l + "/b/three.log"]
        let starts: [[String]] = [[], [l + "/a/one.log"], [l], [l, l + "/a"], [l + "/b"], [l, l + "/a", l + "/a/two.log"]]
        for start in starts {
            let (together, _, _) = model(box)
            let (oneByOne, _, _) = model(box)
            for path in start {
                together.toggle(path: path)
                oneByOne.toggle(path: path)
            }
            // As the list does it: only the rows that aren't yet the way they should end.
            for on in [true, false, true] {
                let changing = siblings.filter { (together.state(of: $0) == .on) != on }
                #expect(together.toggle(paths: changing), "start \(start), on \(on)")
                for path in changing { oneByOne.toggle(path: path) }
                #expect(together.chosen == oneByOne.chosen, "start \(start), on \(on)")
                #expect(together.excluded == oneByOne.excluded, "start \(start), on \(on)")
                for path in asked { #expect(together.state(of: path) == oneByOne.state(of: path), "\(path), start \(start), on \(on)") }
            }
        }
        let (m, _, _) = model(box)
        // One inside another, or the same one twice.
        #expect(!m.toggle(paths: [l + "/a", l + "/a/one.log"]))
        #expect(!m.toggle(paths: [l + "/b", l + "/b"]))
        #expect(m.chosen.isEmpty && m.excluded.isEmpty)
        // Going different ways: one is chosen already, the other isn't.
        m.toggle(path: l + "/a")
        #expect(!m.toggle(paths: [l + "/a", l + "/b"]))
        #expect(m.chosen == [l + "/a"] && m.excluded.isEmpty)
        // Outside every removable entry: left alone, as one at a time.
        #expect(m.toggle(paths: [box.project + "/Sources/main.swift", box.project + "/README.md"]))
        #expect(m.chosen == [l + "/a"])
    }

    /// An entry can lie inside another entry, as a cleanup folder added by
    /// hand around a build folder does. Those rows depend on each other too.
    @Test func anEntryInsideAnotherEntryIsNotTakenTogetherWithIt() throws {
        let box = try Box()
        let p = box.project
        let outer = FootprintItem(
            id: p + "#local", category: .localData, title: ".local", location: p, attribution: .inside,
            entries: [FootprintEntry(path: p + "/.local", bytes: 16384, modified: .distantPast)])
        let inner = FootprintItem(
            id: p + "#a", category: .build, title: "a", location: p, attribution: .inside,
            entries: [FootprintEntry(path: p + "/.local/a", bytes: 8192, modified: .distantPast)])
        let f = ProjectFootprint(project: DevProject(path: p, markers: [".git"]), items: [outer, inner])
        let store = URL(fileURLWithPath: box.root + "/store")
        let m = ProjectsModel(footprints: [f], base: store, defaults: testDefaults(in: store), logURL: store.appending(path: "history.json"))
        #expect(!m.toggle(paths: [p + "/.local/a", p + "/.local"]))
        #expect(!m.toggle(paths: [p + "/.local", p + "/.local/a"]))
        #expect(m.chosen.isEmpty && m.excluded.isEmpty)
    }

    @Test func somethingInsideALeftOutFolderCanBeChosenAgain() throws {
        let box = try Box()
        let (m, local, _) = model(box)
        let l = box.project + "/.local"
        m.toggle(local)
        m.toggle(path: l + "/a")
        m.toggle(path: l + "/a/two.log")
        #expect(m.chosen == [l, l + "/a/two.log"] && m.excluded == [l + "/a"])
        #expect(m.state(of: l + "/a/one.log") == .off && m.state(of: l + "/a/two.log") == .on)
        #expect(m.state(of: l + "/a") == .mixed)
        // Two picks that don't overlap: the folder without "a", and the file in "a".
        #expect(Set(m.chosenEntries.map(\.entry.path)) == [l, l + "/a/two.log"])
        // The entry's box chooses it whole, then nothing.
        m.toggle(local)
        #expect(m.chosen == [l] && m.excluded.isEmpty)
        m.toggle(local)
        #expect(m.chosen.isEmpty && m.excluded.isEmpty)
    }

    @Test func choosingAFolderAbsorbsWhatWasChosenInsideIt() throws {
        let box = try Box()
        let (m, local, _) = model(box)
        let l = box.project + "/.local"
        m.toggle(path: l + "/a/one.log")
        #expect(m.state(of: l + "/a") == .mixed)
        // Partly chosen, a box chooses the whole; chosen, it unchooses.
        m.toggle(path: l + "/a")
        #expect(m.chosen == [l + "/a"])
        #expect(m.check(local) == .mixed)
        m.toggle(local)
        #expect(m.chosen == [l] && m.check(local) == .on)
        m.toggle(local)
        #expect(m.chosen.isEmpty && m.check(local) == .off)
    }

    @Test func onlyRemovableEntriesCanBeChosen() throws {
        let box = try Box()
        let (m, _, build) = model(box)
        m.toggle(path: box.project + "/Sources/main.swift")
        #expect(m.chosen.isEmpty)
        m.toggle(path: box.project + "/.build/x.o")
        m.clearChoice(in: [box.project])
        #expect(m.chosen.isEmpty && m.check(build) == .off)
    }

    @Test func dataTiedByANameAloneIsNeverChosenForTheUser() throws {
        let box = try Box()
        let p = box.project
        let outside = box.root + "/Caches/com.vendor.App"
        try FileManager.default.createDirectory(atPath: outside, withIntermediateDirectories: true)
        let named = FootprintItem(
            id: p + "#named", category: .build, title: "com.vendor.App", location: outside, attribution: .nameMatch,
            entries: [FootprintEntry(path: outside, bytes: 4096, modified: .distantPast)])
        let build = FootprintItem(
            id: p + "#build", category: .build, title: ".build", location: p, attribution: .inside,
            entries: [FootprintEntry(path: p + "/.build", bytes: 4096, modified: .distantPast)])
        let f = ProjectFootprint(project: DevProject(path: p, markers: [".git"]), items: [named, build])
        let store = URL(fileURLWithPath: box.root + "/store")
        let m = ProjectsModel(footprints: [f], base: store, defaults: testDefaults(in: store), logURL: store.appending(path: "history.json"))
        m.chooseRebuildable(in: [f.id])
        #expect(m.chosen == [p + "/.build"])
        #expect(m.notice?.text.contains("matched by name only") == true)
    }

    /// Two projects, each with a node_modules group and a cache group: the
    /// groups' ids are the same in both, as a scan makes them.
    private func twins(_ box: Box) -> (ProjectsModel, [ProjectFootprint]) {
        let all = ["One", "Two"].map { name in
            let p = box.root + "/" + name
            return ProjectFootprint(project: DevProject(path: p, markers: [".git"]), items: ["node_modules", ".cache"].map { group in
                FootprintItem(id: "inside:" + group, category: .dependencies, title: group, location: p, attribution: .inside,
                              entries: [FootprintEntry(path: p + "/" + group, bytes: 4096, modified: .distantPast)])
            })
        }
        let store = URL(fileURLWithPath: box.root + "/store")
        return (ProjectsModel(footprints: all, base: store, defaults: testDefaults(in: store), logURL: store.appending(path: "history.json")), all)
    }

    @Test func groupsOfTheSameNameInTwoProjectsAreChosenApart() throws {
        let box = try Box()
        let (m, all) = twins(box)
        let one = try #require(all[0].items.first { $0.title == "node_modules" })
        let two = try #require(all[1].items.first { $0.title == "node_modules" })
        m.toggle(one)
        #expect(m.check(one) == .on && m.check(two) == .off)
        m.toggle(two)
        #expect(m.check(one) == .on && m.check(two) == .on)
        #expect(m.chosen == [one.entries[0].path, two.entries[0].path])
        m.setListedItems([two], checked: false)
        #expect(m.check(one) == .on && m.check(two) == .off)
        m.toggle(two)
        m.clearChoice(in: [all[1].id])
        #expect(m.chosen == [one.entries[0].path])
    }

    @Test func clearingManyGroupsChangesTheChoiceOnce() throws {
        let box = try Box()
        let (m, all) = twins(box)
        m.setListedItems(all.flatMap(\.items), checked: true)
        try #require(m.chosen.count == 4)
        let changes = ChoiceChanges(m)
        m.clearChoice(in: all.map(\.id))
        #expect(m.chosen.isEmpty && changes.count == 1)
    }

    /// A folder one project added for cleanup can hold another project's
    /// data: that goes with it, and its row says so.
    @Test func anEntryInsideAnotherProjectsEntryShowsThatItGoes() async throws {
        let box = try Box()
        let outerPath = box.project + "/.local", innerPath = outerPath + "/a"
        let outer = FootprintItem(id: "user:marked", category: .marked, title: "Added", location: box.root, attribution: .user,
                                  entries: [FootprintEntry(path: outerPath, bytes: 16384, modified: .distantPast)])
        let inner = FootprintItem(id: "xcode:deriveddata", category: .build, title: "DerivedData", location: outerPath, attribution: .recorded,
                                  entries: [FootprintEntry(path: innerPath, bytes: 8192, modified: .distantPast)])
        let holder = ProjectFootprint(project: DevProject(path: box.root + "/One", markers: [".git"]), items: [outer])
        let held = ProjectFootprint(project: DevProject(path: box.root + "/Two", markers: [".git"]), items: [inner])
        let store = URL(fileURLWithPath: box.root + "/store")
        let m = ProjectsModel(footprints: [holder, held], base: store, defaults: testDefaults(in: store), logURL: store.appending(path: "history.json"))
        m.toggle(outer)
        #expect(m.state(of: innerPath) == .on && m.check(inner) == .on)
        // Choosing it as well counts it once.
        m.chooseRebuildable(in: [held.id])
        #expect(m.chosenEntries.count == 1 && m.chosenBytes == 16384)
        // Unticked, it stays while the rest goes.
        m.toggle(inner)
        #expect(m.check(inner) == .off && m.state(of: innerPath) == .off)
        #expect(m.check(outer) == .mixed && m.excluded(inside: outerPath) == [innerPath] && m.chosenBytes == 8192)
        m.toggle(path: innerPath)
        #expect(m.check(inner) == .on && m.check(outer) == .on)

        // Moved with the folder around it, it leaves the other project too, and comes back.
        m.trashBackend = testBin(URL(fileURLWithPath: box.root))
        m.jobs = TrashJobs()
        m.guardPath = { _, _, _ in nil }
        m.measureProject = { project, _, _ in
            let there = FileManager.default.fileExists(atPath: innerPath)
            return ProjectFootprint(project: project, items: there ? [inner] : [])
        }
        m.trashChosen()
        for _ in 0..<2_000 where m.trashing || !m.rescanning.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        #expect(m.footprints.allSatisfy(\.items.isEmpty) && m.chosen.isEmpty)
        m.undoTrash()
        for _ in 0..<2_000 where m.trashing || !m.rescanning.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        #expect(m.footprint(holder.id)?.items == [outer] && m.footprint(held.id)?.items == [inner])
    }

    /// A part is measured again after a scan: what it took before isn't
    /// what goes now.
    @Test func aChosenPartIsMeasuredAgainAfterAScan() async throws {
        let box = try Box()
        let (m, _, _) = model(box)
        let a = box.project + "/.local/a"
        func measured() async throws {
            for _ in 0..<1_000 where m.scanning || m.choiceSizeUnknown { try await Task.sleep(for: .milliseconds(5)) }
        }
        m.toggle(path: a)
        #expect(m.measuringChoice && m.choiceSizeUnknown)
        try await measured()
        #expect(m.chosenBytes == 8192 && !m.measuringChoice)
        try Data(repeating: 1, count: 40_960).write(to: URL(fileURLWithPath: a + "/more.log"))
        let listing = ProjectListing(footprints: m.footprints)
        m.listProjects = { _, _, _, _, _, _ in listing }
        m.scan()
        try await measured()
        #expect(m.chosen == [a] && m.chosenBytes == 8192 + 40_960)
        // Unticked during a scan, it's measured when it's next chosen.
        m.toggle(path: a)
        try FileManager.default.removeItem(atPath: a + "/more.log")
        m.scan()
        try await measured()
        m.toggle(path: a)
        try await measured()
        #expect(m.chosenBytes == 8192)
    }
}

/// Counts how often a model's choice changes.
@MainActor
final class ChoiceChanges {
    private(set) var count = 0
    private let model: ProjectsModel

    init(_ model: ProjectsModel) {
        self.model = model
        watch()
    }

    private func watch() {
        withObservationTracking { _ = model.chosen } onChange: { [weak self] in
            MainActor.assumeIsolated {
                self?.count += 1
                self?.watch()
            }
        }
    }
}
