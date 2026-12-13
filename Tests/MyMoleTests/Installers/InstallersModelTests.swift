import MyMoleDesign
import TestSupport
import Foundation
import StorageKit
import Synchronization
import Testing

@testable import MyMole

/// Each test owns a temporary folder with synthetic installers; anything
/// moved to the Trash is put back by Undo or removed from there afterwards.
@MainActor
@Suite(.serialized) struct InstallersModelTests {
    private final class Box {
        let url = FileManager.default.temporaryDirectory.appending(path: "installers-\(UUID().uuidString)")
        var path: String { url.path }
        var downloads: String { path + "/Downloads" }

        init() throws { try FileManager.default.createDirectory(atPath: path + "/Downloads", withIntermediateDirectories: true) }
        deinit { try? FileManager.default.removeItem(at: url) }

        @discardableResult
        func file(_ name: String, bytes: Int = 2_000) throws -> String {
            let p = downloads + "/" + name
            try Data(repeating: 7, count: bytes).write(to: URL(fileURLWithPath: p))
            return p
        }

        @MainActor func model() -> InstallersModel {
            let m = InstallersModel(
                locations: [InstallerLocation(path: downloads, depth: 1)], base: url.appending(path: "store"),
                logURL: url.appending(path: "history.json"), trash: testBin(url))
            m.protections = UserProtections(root: url.appending(path: "lists"))
            return m
        }

    }

    @Test func combinedFiltersMatchTheReferenceForFoldersAndUnicodePaths() throws {
        let box = try Box()
        let keep = SharedKeep(protections: UserProtections(root: box.url))
        let paths = ["/one.pkg", "/synthetic/.hidden/two.pkg", "/synthetic/Övrigt/three.dmg",
                     "/synthetic/四/Install.app", "/synthetic/backup//old.pkg", "/synthetic/bundle.pkg/"]
        let files = paths.enumerated().map { i, path in
            InstallerFile(path: path, bytes: Int64(i + 1) * 500_000, modified: .distantPast,
                          kind: .package, isFolder: i == 3 || i == 5)
        }
        let queries = ["", "övrigt THREE", "pkg -old", "size:>1MB ext:pkg", "size:invalid", "kind:apps",
                       "kind:folder", "-kind:folder hidden:no", "hidden:yes", "kind:archives -ext:dmg"]
        for query in queries {
            let search = TextQuery(query)
            let expected = files.filter { file in
                search.query.matches(texts: [file.name, file.path],
                                     facts: SearchQuery.facts(path: file.path, size: file.bytes, modified: file.modified, isFolder: file.isFolder))
            }
            let listed = InstallersView.listed(files, query: query, keep: keep)
            #expect(listed.rows.map(\.id) == expected.map(\.path))
            #expect(listed.rows.map(\.name) == expected.map(\.name))
            #expect(listed.rows.compactMap(\.location) == expected.map(\.folder))
        }
    }

    @Test func aLargeKeepListMatchesTheOriginalRulesAcrossReloads() throws {
        let box = try Box()
        let rules = UserProtections(root: box.url)
        var keep = SharedKeep(protections: rules)
        var paths = Set((0..<250).map { "/synthetic/group-\($0)/child/item" })
        paths.formUnion(["/synthetic/ä", "/synthetic/文/件", "/synthetic//double", "/synthetic/trailing/"])
        let reference = CleanKeepList(paths: paths)
        try reference.save(to: rules.keepList)
        keep.reload()
        try #require(keep.blocker == nil)
        let probes = ["/", "/synthetic", "/synthetic/group", "/synthetic/group-1/children", "/synthetic/group-250",
                      "/synthetic/a\u{308}/file", "/synthetic/文", "/synthetic//double/new", "/synthetic/trailing/file"]
        for path in probes + paths.flatMap({ [$0, $0 + "/child", $0 + "-sibling", ($0 as NSString).deletingLastPathComponent] }) {
            #expect(keep.protects(path) == reference.protects(path))
        }
        let snapshot = keep
        try Data("invalid".utf8).write(to: rules.keepList)
        keep.reload()
        #expect(keep.blocker != nil && keep.protects("/synthetic/group-1"))
        try CleanKeepList(paths: ["/synthetic/new"]).save(to: rules.keepList)
        keep.reload()
        #expect(keep.blocker == nil && keep.protects("/synthetic/new"))
        #expect(!keep.protects("/synthetic/group-1") && snapshot.protects("/synthetic/group-1"))
    }

    @Test func selectionReusesRowsAndKeepAndScanInvalidateThem() async throws {
        let box = try Box()
        let path = try box.file("Sample.pkg")
        try box.file("Second.dmg")
        let model = box.model()
        model.scan()
        await model.scanJob?.value
        let revision = model.dashboardRevision
        let (files, keep) = (model.files, model.keep)
        await model.filtered.update(count: files.count, inlineLimit: 0, key: revision) {
            InstallersView.listed(files, query: "Sample", keep: keep)
        }
        #expect(model.filtered.value.paths == [path])
        #expect(model.filtered.value.rows.first?.canChoose == true)
        model.toggle(path)
        #expect(model.filtered.matches(revision))
        #expect(model.chosenBytes == model.file(at: path)?.bytes)
        #expect(model.totalBytes == files.reduce(0) { $0 + $1.bytes })
        model.keepAlways([path])
        #expect(!model.filtered.settled && model.chosenBytes == 0)
        let kept = InstallersView.listed(files, query: "Sample", keep: model.keep)
        #expect(kept.rows.first?.canChoose == false)
        await model.filtered.update(count: 1, key: model.dashboardRevision) { kept }
        try box.file("New.pkg")
        model.scan()
        await model.scanJob?.value
        #expect(!model.filtered.settled && model.files.count == 3)
    }

    @Test func aScanAskedForDuringAMoveWaitsForIt() async throws {
        let box = try Box()
        let go = try box.file("Go.pkg")
        try box.file("Stay.dmg")
        let bin = box.url.appending(path: "Held")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let folder = TrashBackend.folder(bin.path)
        let held = DispatchSemaphore(value: 0)
        let entered = Mutex(false)
        let model = InstallersModel(
            locations: [InstallerLocation(path: box.downloads, depth: 1)], base: box.url.appending(path: "store"),
            logURL: box.url.appending(path: "history.json"),
            trash: TrashBackend { path in
                entered.withLock { $0 = true }
                held.wait()
                return folder.moveOne(path)
            })
        model.protections = UserProtections(root: box.url.appending(path: "lists"))
        model.scan()
        await model.scanJob?.value
        let scannedBefore = try #require(model.scannedAt)
        model.chosen = [go]
        model.trashChosen()
        while !entered.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(5)) }
        model.scan()
        #expect(!model.scanning && model.scannedAt == scannedBefore)
        held.signal()
        await model.trashJob?.value
        // The move landed on the list it was made from, then the scan ran.
        await model.scanJob?.value
        #expect(model.scannedAt != scannedBefore)
        #expect(model.files.map(\.name) == ["Stay.dmg"])
        model.undoTrash()
        await model.trashJob?.value
    }

    /// Stop during a move: the item under way goes, the next stays, the
    /// count covered the move while it ran, and what moved can be undone.
    @Test func stoppingAMoveLeavesTheNextItemsAndKeepsUndo() async throws {
        let box = try Box()
        let first = try box.file("A.pkg")
        let second = try box.file("B.pkg")
        let bin = box.url.appending(path: "Held")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let folder = TrashBackend.folder(bin.path)
        let held = DispatchSemaphore(value: 0)
        let entered = Mutex(0)
        let model = InstallersModel(
            locations: [InstallerLocation(path: box.downloads, depth: 1)], base: box.url.appending(path: "store"),
            logURL: box.url.appending(path: "history.json"),
            trash: TrashBackend { path in
                entered.withLock { $0 += 1 }
                // Held a fixed short time at most.
                _ = held.wait(timeout: .now() + 5)
                return folder.moveOne(path)
            })
        model.protections = UserProtections(root: box.url.appending(path: "lists"))
        model.scan()
        await model.scanJob?.value
        model.chosen = [first, second]
        model.trashChosen()
        while entered.withLock({ $0 }) == 0 { try await Task.sleep(for: .milliseconds(5)) }
        #expect(model.canStopMove && model.moveProgress?.total == 2)
        model.stopMove()
        #expect(model.moveStopping && !model.canStopMove)
        held.signal()
        await model.trashJob?.value
        #expect(entered.withLock { $0 } == 1)
        let moved = [first, second].filter { !FileManager.default.fileExists(atPath: $0) }
        #expect(moved.count == 1)
        #expect(!model.canStopMove && !model.moveStopping && model.moveProgress == nil)
        #expect(model.notice?.canUndo == true)
        model.undoTrash()
        await model.trashJob?.value
        #expect(FileManager.default.fileExists(atPath: first) && FileManager.default.fileExists(atPath: second))
    }

    @Test func trashesOnlyWhatIsStillAnInstallerAndUndoes() async throws {
        let box = try Box()
        let keep = try box.file("Keep.dmg")
        let go = try box.file("Go.pkg")
        let swapped = try box.file("Swapped.dmg")
        let model = box.model()
        model.scan()
        await model.scanJob?.value
        #expect(Set(model.files.map(\.name)) == ["Keep.dmg", "Go.pkg", "Swapped.dmg"])

        // Replaced by a link after the scan: must be left alone.
        try FileManager.default.removeItem(atPath: swapped)
        try FileManager.default.createSymbolicLink(atPath: swapped, withDestinationPath: keep)
        model.chosen = [go, swapped]
        let before = try TreeFingerprint(box.downloads)
        model.trashChosen()
        await model.trashJob?.value
        try expectOnlyMoved([go], in: box.downloads, since: before)

        #expect(!FileManager.default.fileExists(atPath: go))
        #expect(FileManager.default.fileExists(atPath: keep))
        #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: swapped)) == keep)
        #expect(model.chosen.isEmpty)
        #expect(Set(model.files.map(\.name)) == ["Keep.dmg", "Swapped.dmg"])
        #expect(model.notice?.canUndo == true)
        #expect(model.notice?.text.contains("1 left alone") == true)

        model.undoTrash()
        await model.trashJob?.value
        #expect(FileManager.default.fileExists(atPath: go))
        try expectOnlyMoved([], in: box.downloads, since: before)
        #expect(model.files.contains { $0.path == go })
    }

    @Test func anEarlierMoveOfTheSessionCanStillBePutBack() async throws {
        let box = try Box()
        let first = try box.file("First.dmg")
        let second = try box.file("Second.pkg")
        let model = box.model()
        model.scan()
        await model.scanJob?.value
        model.chosen = [first]
        model.trashChosen()
        await model.trashJob?.value
        let firstRun = try #require(model.undoLogID)
        model.chosen = [second]
        model.trashChosen()
        await model.trashJob?.value
        let secondRun = try #require(model.undoLogID)
        #expect(firstRun != secondRun && model.canUndo(run: firstRun) && model.canUndo(run: secondRun))

        // The earlier one, as History asks for it: only it comes back.
        model.undoTrash(run: firstRun)
        await model.trashJob?.value
        #expect(FileManager.default.fileExists(atPath: first) && !FileManager.default.fileExists(atPath: second))
        #expect(!model.canUndo(run: firstRun) && model.undoLogID == secondRun)
        // The latest is still Undo's.
        model.undoTrash()
        await model.trashJob?.value
        #expect(FileManager.default.fileExists(atPath: second) && !model.canUndo)
    }

    @Test func retryFromAnOlderRestoreNoticeDoesNotPutBackTheLatestMove() async throws {
        let box = try Box()
        let first = try box.file("First.dmg")
        let companion = try box.file("Companion.dmg")
        let latest = try box.file("Latest.pkg")
        let model = box.model()
        model.scan()
        await model.scanJob?.value

        model.chosen = [first, companion]
        model.trashChosen()
        await model.trashJob?.value
        let earlier = try #require(model.undoLogID)
        model.chosen = [latest]
        model.trashChosen()
        await model.trashJob?.value
        let newer = try #require(model.undoLogID)
        try box.file("First.dmg", bytes: 42)

        await model.undoTrash(run: earlier)?.value
        let retry = try #require(model.notice?.undoRunID)
        #expect(retry == earlier)
        #expect(FileManager.default.fileExists(atPath: companion))
        #expect(try Data(contentsOf: URL(fileURLWithPath: first)).count == 42)
        #expect(!FileManager.default.fileExists(atPath: latest))

        try FileManager.default.removeItem(atPath: first)
        await model.undoTrash(run: retry)?.value
        #expect(try Data(contentsOf: URL(fileURLWithPath: first)).count == 2_000)
        #expect(!FileManager.default.fileExists(atPath: latest))
        #expect(!model.canUndo(run: earlier) && model.canUndo(run: newer))
    }

    @Test func nothingIsTrashedWhileScanning() async throws {
        let box = try Box()
        let a = try box.file("A.dmg")
        let model = box.model()
        model.scan()
        await model.scanJob?.value
        model.chosen = [a]
        model.scan()
        #expect(model.trashBlocker != nil)
        model.trashChosen()
        await model.trashJob?.value
        #expect(FileManager.default.fileExists(atPath: a))
        await model.scanJob?.value
        #expect(model.trashBlocker == nil)
        #expect(model.chosen == [a])
    }

    @Test func opensOnTheSavedResultAndAStoppedScanKeepsIt() async throws {
        let box = try Box()
        try box.file("A.dmg")
        let first = box.model()
        first.scan()
        await first.scanJob?.value
        // The save runs in the background after the scan, queued behind other writes.
        StoreWrites.flush()
        #expect(InstallerStore.load(for: first.locations, base: box.url.appending(path: "store")) != nil)

        try box.file("B.dmg")
        let next = box.model()
        // The saved result is read off the main actor, then shown.
        await next.restoreJob?.value
        #expect(next.files.map(\.name) == ["A.dmg"])
        #expect(next.isStale)
        next.scan()
        next.stop()
        await next.scanJob?.value
        #expect(next.files.map(\.name) == ["A.dmg"])
        #expect(!next.scanning)
    }
}

@Suite struct NothingMovedTextTests {
    @Test func aMoveWhereNothingWentSaysSoWithTheReason() {
        #expect(nothingMoved([("/x", "Operation not permitted")]) == "Nothing was moved to the Trash; MyMole couldn't move it: Operation not permitted.")
        #expect(nothingMoved([("/x", "a."), ("/y", "b")]).contains("couldn't move 2 items: a."))
    }
}
