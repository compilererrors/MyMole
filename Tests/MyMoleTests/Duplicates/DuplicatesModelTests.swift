import TestSupport
import MyMoleDesign
import Foundation
import Darwin
import StorageKit
import Synchronization
import Testing

@testable import MyMole
@testable import StorageDuplicates

/// The Duplicates pane on folders of the test's own.
@MainActor
@Suite struct DuplicatesModelTests {
    final class Box {
        let root = FileManager.default.temporaryDirectory.appending(path: "duplicates-\(UUID().uuidString)")
        var home: String { root.appending(path: "home").path }
        var log: URL { root.appending(path: "history.json") }

        deinit { try? FileManager.default.removeItem(at: root) }

        func file(_ rel: String, fill: UInt8, bytes: Int = 40_000) throws {
            let url = URL(fileURLWithPath: home + "/" + rel)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(repeating: fill, count: bytes).write(to: url)
        }

        func exists(_ rel: String) -> Bool { FileManager.default.fileExists(atPath: home + "/" + rel) }

        @MainActor func model(standardRoots: Bool = false, budget: ScanBudget = ScanBudget(slots: 1), search: @escaping DuplicatesModel.Search = DuplicatesModel.liveSearch,
                              trash: TrashBackend? = nil) -> DuplicatesModel {
            let roots = standardRoots ? DuplicateFinder.standardRoots(home: home) : [home + "/Documents", home + "/Downloads"]
            let m = DuplicatesModel(home: home, roots: roots, minimum: 10_000, logURL: log, trash: trash ?? testBin(root), scanBudget: budget, search: search)
            m.jobs = TrashJobs()
            m.protections = UserProtections(root: root.appending(path: "lists"))
            return m
        }
    }

    private func waitUntil(_ ready: () -> Bool) async -> Bool {
        for _ in 0..<300 {
            if ready() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return ready()
    }

    /// Sharing storage keeps both files, makes them one clone family and
    /// moves only the replaced copy to the test's Trash.
    @Test func sharingStorageKeepsEveryFileAndTheGroupTakesTheSpaceOfOne() async throws {
        let box = Box()
        try box.file("Documents/a.bin", fill: 7, bytes: 200_000)
        try box.file("Downloads/a.bin", fill: 7, bytes: 200_000)
        let model = box.model()
        model.scan()
        await model.scanJob?.value
        let g = try #require(model.groups.first)
        let copy = try #require(g.files.last?.path)
        model.toggle(copy)
        let plan = await model.sharePlan()
        try #require(!plan.shares.isEmpty, "the test folders are on APFS")
        model.share(plan)
        await model.trashJob?.value
        // The notice hides itself after a few seconds; it's read before the search after.
        #expect(model.notice?.canUndo == false && model.notice?.text.contains("1") == true)
        await model.scanJob?.value
        #expect(box.exists("Documents/a.bin") && box.exists("Downloads/a.bin"))
        #expect(model.chosen.isEmpty)
        #expect(model.groups.first?.spare == 0)
    }

    @Test func firstOpeningSearchesFoldersCreatedAfterInitializationAndDoesNotRestart() async throws {
        let box = Box()
        let model = box.model(standardRoots: true)
        try box.file("Documents/example.bin", fill: 2)
        try box.file("Downloads/example.bin", fill: 2)
        model.scanIfNeeded()
        await model.scanJob?.value
        #expect(model.groups.count == 1 && model.attempted && model.chosen.isEmpty)
        let completed = model.scannedAt
        model.scanIfNeeded()
        #expect(!model.scanning && model.scannedAt == completed)
    }

    @Test func stoppedQueuedSearchDoesNotBorrowAnotherScansSlotOrRestartOnOpening() async throws {
        let box = Box()
        let budget = ScanBudget(slots: 1)
        let (stream, release) = AsyncStream<Void>.makeStream()
        defer { release.yield(()); release.finish() }
        let hold = Task.detached {
            await budget.run(background: true) { for await _ in stream { break } }
        }
        try #require(await waitUntil { budget.running == 1 })
        let model = box.model(budget: budget)
        model.scanIfNeeded()
        try #require(await waitUntil { budget.waiting == 1 })
        #expect(model.step?.phase == .waiting)
        model.stop()
        await model.scanJob?.value
        #expect(!model.scanning && budget.waiting == 0 && budget.running == 1)
        model.scanIfNeeded()
        #expect(!model.scanning && model.scannedAt == nil && model.attempted)
        release.yield(()); release.finish()
        await hold.value
    }

    @Test func verifiedGroupsAppearBeforeCompletionButCannotBeChosenAndStopDiscardsThem() async throws {
        let box = Box()
        try box.file("Documents/example.bin", fill: 2)
        try box.file("Downloads/example.bin", fill: 2)
        let release = DispatchSemaphore(value: 0)
        let model = box.model(search: { roots, minimum, progress, workers, step, group in
            let found = DuplicatesModel.liveSearch(roots, minimum, progress, workers, step, group)
            release.wait()
            return found
        })
        model.scan()
        defer { model.stop(); release.signal() }
        try #require(await waitUntil { !model.preview.isEmpty })
        #expect(model.scanning && model.groups.isEmpty && model.displayGroups.count == 1)
        model.toggle(try #require(model.preview.first?.files.first?.path))
        model.chooseAll(keeping: .oldest)
        #expect(model.chosen.isEmpty)
        model.stop()
        release.signal()
        await model.scanJob?.value
        #expect(model.preview.isEmpty && model.displayGroups.isEmpty && model.scannedAt == nil)
    }

    @Test func aLateSearchCannotReplaceANewerResult() async throws {
        let box = Box()
        try box.file("Documents/example.bin", fill: 2)
        try box.file("Downloads/example.bin", fill: 2)
        let calls = Mutex(0)
        let release = DispatchSemaphore(value: 0)
        let model = box.model(budget: ScanBudget(slots: 2), search: { roots, minimum, progress, workers, step, group in
            let first = calls.withLock { count in count += 1; return count == 1 }
            let found = DuplicatesModel.liveSearch(roots, minimum, progress, workers, step, group)
            if first { release.wait() }
            return found
        })
        defer { model.stop(); release.signal() }
        model.scan()
        let old = model.scanJob
        try #require(await waitUntil { !model.preview.isEmpty })
        try box.file("Downloads/example.bin", fill: 9)
        model.scan()
        await model.scanJob?.value
        let completed = try #require(model.scannedAt)
        #expect(model.groups.isEmpty && !model.scanning)
        release.signal()
        await old?.value
        #expect(model.groups.isEmpty && model.preview.isEmpty && model.scannedAt == completed)
    }

    @Test func aRescanCannotPreserveChoicesThatWouldSelectEveryMemberOfANewGroup() async throws {
        let box = Box()
        for (name, fill) in [("first", UInt8(1)), ("second", UInt8(2))] {
            try box.file("Documents/\(name).bin", fill: fill)
            try box.file("Downloads/\(name).bin", fill: fill)
        }
        let model = box.model()
        model.scan()
        await model.scanJob?.value
        #expect(model.groups.count == 2)
        model.selection = []
        model.chooseAll(keeping: .oldest)
        let picked = model.chosen
        try #require(picked.count == 2)
        for path in picked { try Data(repeating: 9, count: 40_000).write(to: URL(fileURLWithPath: path)) }
        model.scan()
        await model.scanJob?.value
        let group = try #require(model.groups.first)
        #expect(model.groups.count == 1 && Set(group.files.map(\.path)) == picked)
        #expect(model.chosen.count == 1)
        #expect(group.files.contains { !model.chosen.contains($0.path) })
    }

    private func searched(_ box: Box) async throws -> DuplicatesModel {
        try box.file("Documents/report.bin", fill: 1)
        try box.file("Downloads/report.bin", fill: 1)
        try box.file("Downloads/report copy.bin", fill: 1)
        try box.file("Documents/other.bin", fill: 2)
        let model = box.model()
        model.scan()
        await model.scanJob?.value
        return model
    }

    @Test func oneCopyOfEveryGroupAlwaysStays() async throws {
        let box = Box()
        let model = try await searched(box)
        let group = try #require(model.groups.first)
        #expect(model.groups.count == 1 && group.files.count == 3 && model.spareBytes == 2 * group.bytes)
        #expect(model.selection == [group.id])

        // Two of three can be ticked; the third is refused, and says why.
        let paths = group.files.map(\.path)
        model.toggle(paths[0])
        model.toggle(paths[1])
        model.toggle(paths[2])
        #expect(model.chosen == [paths[0], paths[1]] && model.notice != nil)

        // Choosing all but one in one go keeps exactly one.
        model.chooseAll(keeping: .newest)
        #expect(model.chosen.count == 2 && !model.chosen.contains(group.files.last!.path))
        model.chooseAll(keeping: .oldest)
        #expect(model.chosen.count == 2 && !model.chosen.contains(group.files.first!.path))
    }

    @Test func bulkCheckingListedCopiesKeepsNewestAndPreservesUnlistedChoices() async throws {
        let box = Box()
        let model = try await searched(box)
        let group = try #require(model.groups.first)
        let retained = try #require(group.files.last)
        let hidden = box.home + "/Elsewhere/unlisted.bin"
        model.chosen = [retained.path, hidden]
        model.setListedCopies(group.files.map(\.path), checked: true)
        #expect(!model.chosen.contains(retained.path))
        #expect(model.chosen == Set(group.files.dropLast().map(\.path)).union([hidden]))
        model.setListedCopies(group.files.map(\.path), checked: false)
        #expect(model.chosen == [hidden])
    }

    @Test func theChosenCopiesGoToTheTrashAndUndoPutsThemBack() async throws {
        let box = Box()
        let model = try await searched(box)
        let group = try #require(model.groups.first)
        model.chooseAll(keeping: .oldest)
        let going = model.chosen
        let before = try TreeFingerprint(box.home)

        model.trashChosen()
        await model.trashJob?.value
        try expectOnlyMoved(Array(going), in: box.home, since: before)
        #expect(going.allSatisfy { !FileManager.default.fileExists(atPath: $0) })
        #expect(FileManager.default.fileExists(atPath: group.files[0].path) && box.exists("Documents/other.bin"))
        // With one copy left it isn't a duplicate any more.
        #expect(model.groups.isEmpty && model.chosen.isEmpty && model.canUndo)
        let record = try #require(CleanupLog.load(from: box.log).first)
        #expect(record.source == DuplicatesModel.source && record.items == 2 && record.bytes == 2 * group.bytes)

        model.undoTrash(run: record.id)
        await model.trashJob?.value
        await model.scanJob?.value
        #expect(going.allSatisfy { FileManager.default.fileExists(atPath: $0) })
        try expectOnlyMoved([], in: box.home, since: before)
        #expect(model.groups.count == 1 && model.groups[0].files.count == 3 && !model.canUndo)
        #expect(CleanupLog.load(from: box.log).first?.restored == 2)
    }

    @Test func aCopyIsLeftWhenTheOneThatWasToStayChanged() async throws {
        let box = Box()
        let model = try await searched(box)
        let group = try #require(model.groups.first)
        model.chooseAll(keeping: .oldest)
        // The copy that stays is rewritten after the search: the others aren't spare any more.
        try Data(repeating: 9, count: 40_000).write(to: URL(fileURLWithPath: group.files[0].path))

        model.trashChosen()
        await model.trashJob?.value
        #expect(group.files.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
        #expect(!model.canUndo && model.notice?.text.hasPrefix("Nothing was moved") == true)
    }

    @Test(arguments: [false, true])
    func changedContentsAreKeptEvenWhenTheOriginalModificationDateIsRestored(keeperChanges: Bool) async throws {
        let box = Box()
        let model = try await searched(box)
        let group = try #require(model.groups.first)
        model.chooseAll(keeping: .oldest)
        let path = try #require(keeperChanges ? group.files.first?.path : model.chosen.sorted().first)
        var before = stat()
        try #require(lstat(path, &before) == 0)
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
        try handle.seek(toOffset: 20_000)
        try handle.write(contentsOf: Data([8]))
        try handle.close()
        var times = [before.st_atimespec, before.st_mtimespec]
        try #require(utimensat(AT_FDCWD, path, &times, AT_SYMLINK_NOFOLLOW) == 0)
        model.trashChosen()
        await model.trashJob?.value
        #expect(FileManager.default.fileExists(atPath: path))
        if keeperChanges {
            #expect(group.files.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
            #expect(!model.canUndo)
        } else {
            #expect(FileManager.default.fileExists(atPath: group.files[0].path))
        }
    }

    @Test func theCopyInAChosenFolderStays() async throws {
        let box = Box()
        let model = try await searched(box)
        model.chooseAll(keeping: .inFolder(box.home + "/Documents"))
        #expect(model.chosen == [box.home + "/Downloads/report.bin", box.home + "/Downloads/report copy.bin"])
        // A folder with no copy of the file chooses nothing of it.
        model.chosen = []
        model.chooseAll(keeping: .inFolder(box.home + "/Elsewhere"))
        #expect(model.chosen.isEmpty && model.notice != nil)
    }

    @Test func aKeeperChangedBetweenMovesStopsTheRestOfTheBatchAndUndoPreservesItsNewData() async throws {
        let box = Box()
        try box.file("Documents/original.bin", fill: 1)
        try box.file("Downloads/copy.bin", fill: 1)
        try box.file("Downloads/another copy.bin", fill: 1)
        let keeper = box.home + "/Documents/original.bin"
        var before = stat()
        try #require(lstat(keeper, &before) == 0)
        let atimeSeconds = before.st_atimespec.tv_sec, atimeNanoseconds = before.st_atimespec.tv_nsec
        let mtimeSeconds = before.st_mtimespec.tv_sec, mtimeNanoseconds = before.st_mtimespec.tv_nsec
        let bin = testBin(box.root)
        let changed = Mutex(false)
        let mutationFailed = Mutex(false)
        let backend = TrashBackend { path in
            let result = bin.moveOne(path)
            if result.trashed != nil && !changed.withLock({ $0 }) {
                do {
                    let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: keeper))
                    try handle.write(contentsOf: Data([9]))
                    try handle.close()
                    var times = [timespec(tv_sec: atimeSeconds, tv_nsec: atimeNanoseconds),
                                 timespec(tv_sec: mtimeSeconds, tv_nsec: mtimeNanoseconds)]
                    if utimensat(AT_FDCWD, keeper, &times, AT_SYMLINK_NOFOLLOW) != 0 { mutationFailed.withLock { $0 = true } }
                    changed.withLock { $0 = true }
                } catch { mutationFailed.withLock { $0 = true } }
            }
            return result
        }
        let model = box.model(trash: backend)
        model.scan()
        await model.scanJob?.value
        model.chooseAll(keeping: .inFolder(box.home + "/Documents"))
        let chosen = model.chosen
        try #require(chosen.count == 2)
        model.trashChosen()
        await model.trashJob?.value
        #expect(changed.withLock { $0 } && !mutationFailed.withLock { $0 })
        #expect(chosen.filter { FileManager.default.fileExists(atPath: $0) }.count == 1)
        #expect(try Data(contentsOf: URL(fileURLWithPath: keeper)).first == 9)
        model.undoTrash()
        await model.trashJob?.value
        await model.scanJob?.value
        #expect(chosen.allSatisfy { FileManager.default.fileExists(atPath: $0) })
        #expect(try Data(contentsOf: URL(fileURLWithPath: keeper)).first == 9)
    }

    @Test func aKeepSavedElsewhereIsMarkedHereAtOnce() async throws {
        let box = Box()
        let model = try await searched(box)
        let copy = box.home + "/Downloads/report.bin"
        model.choose([copy])
        #expect(model.chosen.contains(copy))
        // Another pane keeps it: no new search is needed for it to stay.
        _ = try CleanKeepList.update(at: model.protections.keepList) { $0.paths.insert(copy) }
        for _ in 0..<200 where model.chosen.contains(copy) { try await Task.sleep(for: .milliseconds(10)) }
        #expect(!model.chosen.contains(copy) && model.keep.protects(copy))
    }

    /// The live search, with the copies `mark` names given a disk or tags of their own.
    private func marking(_ mark: @escaping @Sendable (inout DuplicateFile) -> Void) -> DuplicatesModel.Search {
        { roots, minimum, progress, workers, step, group in
            var found = DuplicatesModel.liveSearch(roots, minimum, progress, workers, step, group)
            for g in found.groups.indices { for f in found.groups[g].files.indices { mark(&found.groups[g].files[f]) } }
            return found
        }
    }

    @Test func aCopyOnAnInternalDiskStaysByDefaultAndADisconnectableKeeperIsNamed() async throws {
        let box = Box()
        try box.file("Documents/report.bin", fill: 1)
        try box.file("Downloads/report.bin", fill: 1)
        try box.file("Downloads/report copy.bin", fill: 1)
        let model = box.model(search: marking { f in if f.folder.hasSuffix("/Downloads") { f.detachable = "Synthetic Disk" } })
        model.scan()
        await model.scanJob?.value
        let group = try #require(model.groups.first)
        let internalCopy = try #require(group.files.first { $0.detachable == nil })
        // The newest copies are on the disk that can go; the internal one stays.
        model.chooseAll(keeping: .newest)
        #expect(!model.chosen.contains(internalCopy.path) && model.chosen.count == 2)
        #expect(model.keptOnDetachable.isEmpty)
        model.chosen = Set(group.files.filter { $0.detachable == nil || $0.name == "report.bin" }.map(\.path))
        #expect(model.keptOnDetachable == ["Synthetic Disk"])
    }

    @Test func copiesWithDifferentTagsAreLeftForTheUserAndTheirTagsAreNamed() async throws {
        let box = Box()
        try box.file("Documents/report.bin", fill: 1)
        try box.file("Downloads/report.bin", fill: 1)
        let model = box.model(search: marking { f in if f.folder.hasSuffix("/Documents") { f.tags = ["Synthetic Red"] } })
        model.scan()
        await model.scanJob?.value
        let group = try #require(model.groups.first)
        #expect(group.tagsDiffer)
        model.chooseAll(keeping: .newest)
        #expect(model.chosen.isEmpty)
        #expect(model.notice?.text.contains("different tags") == true)
        let tagged = try #require(group.files.first { !$0.tags.isEmpty })
        model.toggle(tagged.path)
        #expect(model.tagsGoing == ["Synthetic Red"])
        model.toggle(tagged.path)
        model.toggle(try #require(group.files.first { $0.tags.isEmpty }).path)
        #expect(model.tagsGoing.isEmpty)
    }

    /// `count` groups of three synthetic copies; files aren't read, only listed.
    private func syntheticGroups(_ count: Int, from first: Int = 0) -> [DuplicateGroup] {
        (first..<(first + count)).map { n in
            let files = (0..<3).map { c in
                var f = DuplicateFile(path: "/Volumes/Synthetic/\(n)/copy-\(c).bin", modified: Date(timeIntervalSince1970: Double(c)), inode: UInt64(n * 3 + c))
                if c == 2, n % 3 == 0 { f.tags = ["Synthetic Blue"] }
                if c != 0, n % 4 == 1 { f.detachable = "Synthetic Disk" }
                return f
            }
            return DuplicateGroup(length: Int64(1_000 + n), bytes: Int64(4_096 * (n + 1)), digest: "synthetic-\(n)", files: files)
        }
    }

    private func listing(_ groups: [DuplicateGroup]) -> DuplicatesModel.Search {
        { _, _, _, _, _, _ in DuplicateListing(groups: groups) }
    }

    /// The totals as adding up every group gives them.
    private func expectTotalsAddUp(_ model: DuplicatesModel, sourceLocation: SourceLocation = #_sourceLocation) {
        let chosen = model.chosen
        let bytes = model.groups.reduce(0) { $0 + $1.freed(going: chosen).values.reduce(0, +) }
        let tags = Set(model.groups.flatMap { $0.tagsLost(going: chosen) }).sorted()
        let disks = Set(model.groups.compactMap { g in
            g.files.contains { chosen.contains($0.path) } ? g.keptOnlyOnDetachable(going: chosen) : nil
        }).sorted()
        #expect(model.chosenBytes == bytes, sourceLocation: sourceLocation)
        #expect(model.tagsGoing == tags, sourceLocation: sourceLocation)
        #expect(model.keptOnDetachable == disks, sourceLocation: sourceLocation)
        #expect(model.spareBytes == model.displayGroups.reduce(0) { $0 + $1.spare }, sourceLocation: sourceLocation)
    }

    @Test func choosingEveryCopyAtOnceLeavesTheSameCopiesAsChoosingThemOneAtATime() async throws {
        let box = Box()
        let groups = syntheticGroups(40)
        let atOnce = box.model(search: listing(groups))
        let oneByOne = box.model(search: listing(groups))
        for model in [atOnce, oneByOne] {
            model.scan()
            await model.scanJob?.value
        }
        // An order that mixes the groups, with a group's last copy now first and now last.
        var paths = groups.flatMap { $0.files.map(\.path) }
        paths = paths.enumerated().sorted { ($0.offset * 7) % paths.count < ($1.offset * 7) % paths.count }.map(\.element)
        let earlier = groups[5].files[1].path
        atOnce.toggle(earlier)
        oneByOne.toggle(earlier)

        atOnce.choose(paths)
        for p in paths where !oneByOne.chosen.contains(p) { oneByOne.toggle(p) }
        #expect(atOnce.chosen == oneByOne.chosen)
        #expect(atOnce.notice == oneByOne.notice && atOnce.notice?.text.hasPrefix("One copy always stays") == true)
        for g in groups { #expect(g.files.filter { !atOnce.chosen.contains($0.path) }.count == 1) }
        expectTotalsAddUp(atOnce)

        // A kept copy named last is passed over, and its notice is the one left.
        atOnce.chosen = []
        oneByOne.chosen = []
        let kept = groups[0].files[0].path
        atOnce.keepAlways([kept])
        oneByOne.refreshKept()
        let some = [groups[1].files[0].path, groups[1].files[1].path, groups[1].files[2].path, kept]
        atOnce.choose(some)
        for p in some where !oneByOne.chosen.contains(p) { oneByOne.toggle(p) }
        #expect(atOnce.chosen == oneByOne.chosen && atOnce.chosen.count == 2)
        #expect(atOnce.notice == oneByOne.notice && atOnce.notice?.text.contains("kept") == true)
    }

    @Test func theStoredTotalsAddUpAfterChoosingUnchoosingAndANewResult() async throws {
        let box = Box()
        let results = Mutex([syntheticGroups(12), syntheticGroups(8, from: 6)])
        let model = box.model(search: { _, _, _, _, _, _ in
            DuplicateListing(groups: results.withLock { $0.count > 1 ? $0.removeFirst() : $0[0] })
        })
        model.scan()
        await model.scanJob?.value
        expectTotalsAddUp(model)
        model.selection = []
        model.chooseAll(keeping: .newest)
        #expect(model.chosenBytes > 0)
        expectTotalsAddUp(model)
        model.toggle(try #require(model.chosen.first))
        expectTotalsAddUp(model)
        model.chosen.subtract(model.groups[3].files.map(\.path))
        expectTotalsAddUp(model)
        model.setListedCopies(model.groups.flatMap { $0.files.map(\.path) }, checked: true)
        #expect(model.tagsGoing == ["Synthetic Blue"])
        expectTotalsAddUp(model)
        model.chosen = Set(model.groups.map { $0.files[0].path })
        #expect(!model.keptOnDetachable.isEmpty)
        expectTotalsAddUp(model)
        // A new result keeps the choices of the groups still there.
        model.scan()
        await model.scanJob?.value
        #expect(model.groups.count == 8 && !model.chosen.isEmpty)
        expectTotalsAddUp(model)
        model.chosen = []
        #expect(model.chosenBytes == 0 && model.tagsGoing.isEmpty && model.keptOnDetachable.isEmpty)
    }

    @Test func theStoredTotalsAddUpAfterAMove() async throws {
        let box = Box()
        let model = try await searched(box)
        let group = try #require(model.groups.first)
        model.toggle(group.files[1].path)
        expectTotalsAddUp(model)
        #expect(model.chosenBytes == group.bytes)
        model.trashChosen()
        await model.trashJob?.value
        #expect(model.groups.first?.files.count == 2 && model.chosen.isEmpty)
        expectTotalsAddUp(model)
        model.toggle(try #require(model.groups.first?.files.last?.path))
        expectTotalsAddUp(model)
        #expect(model.chosenBytes == group.bytes)
    }

    @Test func aGroupWithNoCopyInTheChosenFolderLosesItsEarlierChoice() async throws {
        let box = Box()
        let model = try await searched(box)
        model.chooseAll(keeping: .newest)
        try #require(!model.chosen.isEmpty)
        model.chooseAll(keeping: .inFolder(box.home + "/Elsewhere"))
        #expect(model.chosen.isEmpty && model.notice?.text.contains("nothing of them is chosen") == true)
    }

    @Test func chosenCopiesTheFilterHidesAreCounted() async throws {
        let box = Box()
        let model = try await searched(box)
        model.chooseAll(keeping: .newest)
        let paths = Set(model.groups.flatMap { $0.files.map(\.path) })
        #expect(DuplicatesView.listed(model.groups).paths == paths && DuplicatesView.listed([]).paths.isEmpty)
        #expect(DSFilterField.hiddenNote(chosen: model.chosen, shown: DuplicatesView.listed([]).paths).contains("\(model.chosen.count) hidden"))
        #expect(DSFilterField.hiddenNote(chosen: model.chosen, shown: DuplicatesView.listed(model.groups).paths).isEmpty)
    }
}
