import Foundation
import Testing

import StorageKit
@testable import StorageCore

/// Reading only what changed: the folders FSEvents names, mapped onto the
/// map, and a map patched folder by folder that equals a full scan.
@Suite struct ChangedFoldersTests {
    @Test func outermostKeepsEachPathOnceAndNoneInsideAnother() {
        #expect(ChangedFolders.outermost(["/s/a/b", "/s/a", "/s/ab", "/s/a/b/c", "/s/a"]) == ["/s/a", "/s/ab"])
    }

    /// Watchers let go while events arrive, as a map that is replaced lets
    /// go of its own. The stream is ended on the queue its events come on,
    /// so no event reaches a watcher that is gone; before, one in flight
    /// read memory that had been freed.
    @Test func watchersLetGoWhileEventsArriveLeaveNothingBehind() async throws {
        let box = try Sandbox()
        try box.file("w/seed.bin", bytes: 1)
        let root = box.path + "/w"
        let writing = Task.detached {
            var i = 0
            while !Task.isCancelled {
                FileManager.default.createFile(atPath: root + "/n\(i % 64).bin", contents: nil)
                i += 1
                if i % 32 == 0 { try? await Task.sleep(for: .milliseconds(1)) }
            }
        }
        defer { writing.cancel() }
        for round in 0..<40 {
            let watcher = try #require(ChangedFolders.Watcher(root: root, since: ChangedFolders.now()))
            if round % 3 == 0 { try await Task.sleep(for: .milliseconds(1 + round % 6)) }
            if round % 5 == 0 { _ = watcher.flush() }
            // Half are stopped; the others are only let go.
            if round % 2 == 0 { watcher.stop() }
        }
        writing.cancel()
        _ = await writing.value
        // A stopped watcher answers nothing, and stopping it again is harmless.
        let last = try #require(ChangedFolders.Watcher(root: root, since: ChangedFolders.now()))
        last.stop()
        last.stop()
        #expect(last.flush() == nil)
    }

    @Test func aFolderMadeOrRemovedSinceIsReadThroughItsParent() throws {
        let box = try Sandbox()
        try box.file("A/x/one.bin", bytes: 10)
        try box.file("B/two.bin", bytes: 10)
        let map = StorageScanner.scan(path: box.path, workers: 1).root
        let read = ChangedFolders.toRead([box.path + "/A/x", box.path + "/A/new/deeper", box.path + "/C/gone"], in: map)
        // /A/new isn't in the map: its parent /A is read, which holds /A/x too. /C isn't either: the root.
        #expect(read == [box.path])
        #expect(ChangedFolders.toRead([box.path + "/A/x", box.path + "/B"], in: map) == [box.path + "/A/x", box.path + "/B"])
    }

    @Test func missingDescendantsUseTheirNearestKnownFolderWithinTheMap() {
        let root = Folder(name: "Map", parent: nil, rootPath: "/synthetic/map")
        let docs = Folder(name: "Docs", parent: root)
        let drafts = Folder(name: "Drafts", parent: docs)
        docs.subfolders = [drafts]
        root.subfolders = [docs, Folder(name: "DocsArchive", parent: root)]

        let paths = [
            "/synthetic/map/Docs/Drafts/New/Inner",
            "/synthetic/map/Docs/Drafts/Deleted",
            "/synthetic/map/DocsArchive",
            "/synthetic/map-copy/Docs",
            "/synthetic",
        ]
        #expect(ChangedFolders.toRead(paths, in: root) == ["/synthetic/map/Docs/Drafts", "/synthetic/map/DocsArchive"])
    }

    @Test func aMapPatchedFolderByFolderEqualsAFullScan() throws {
        let box = try Sandbox()
        try box.file("Docs/a/one.bin", bytes: 2 << 20)
        try box.file("Docs/b/two.bin", bytes: 3 << 20)
        try box.file("Other/three.bin", bytes: 1 << 20)
        var map = StorageScanner.scan(path: box.path, workers: 1).root
        // Changes in two folders: a file added in one, one removed and a folder made in the other.
        try box.file("Docs/a/four.bin", bytes: 4 << 20)
        try FileManager.default.removeItem(atPath: box.path + "/Docs/b/two.bin")
        try box.file("Docs/b/new/five.bin", bytes: 5 << 20)
        for path in ChangedFolders.toRead([box.path + "/Docs/a", box.path + "/Docs/b/new"], in: map) {
            let part = StorageScanner.scan(path: path, workers: 1).root
            map = try #require(map.replacingSubtree(at: path, with: part))
        }
        let full = StorageScanner.scan(path: box.path, workers: 1).root
        #expect(map.size == full.size && map.fileCount == full.fileCount)
        #expect(map.find(path: box.path + "/Docs/b/new")?.size == full.find(path: box.path + "/Docs/b/new")?.size)
        #expect(map.find(path: box.path + "/Docs/b")?.listedFiles.isEmpty == true)
    }

    /// Reads `paths` again the way a rescan does: one set of counted hard
    /// links for all of them, seeded with those the rest of the map counts.
    private func refreshed(_ map: Folder, _ paths: [String], workers: Int = 1) throws -> Folder {
        let counted = CountedLinks(try #require(map.countedLinks(outside: paths)))
        let parts = paths.map { (target: $0, replacement: StorageScanner.scan(path: $0, workers: workers, counted: counted).root) }
        return try #require(map.replacingSubtrees(parts))
    }

    private func fileNumber(_ path: String) -> UInt64 {
        var st = stat()
        lstat(path, &st)
        return UInt64(st.st_ino)
    }

    private func expectSame(_ map: Folder, asFullScanOf path: String) {
        let full = StorageScanner.scan(path: path, workers: 1).root
        #expect(map.size == full.size && map.fileCount == full.fileCount)
    }

    /// A hard-linked file stays counted at the name outside the folder read
    /// again; the folder's own name of it adds nothing.
    @Test func aHardLinkCountedOutsideAFolderReadAgainIsNotCountedThere() throws {
        let box = try Sandbox()
        let film = try box.file("A/film.bin", bytes: 3 << 20)
        try box.folder("B")
        try FileManager.default.linkItem(at: film, to: box.url.appending(path: "B/film link.bin"))
        try box.file("B/notes.bin", bytes: 1 << 20)
        let map = StorageScanner.scan(path: box.path).root
        // Whichever name the walk met first holds the blocks; the other folder is read again.
        let other = try #require([box.path + "/A", box.path + "/B"].first { map.find(path: $0)?.ownLinks == nil })
        let patched = try refreshed(map, [other])
        expectSame(patched, asFullScanOf: box.path)
        #expect(patched.size == map.size)
        #expect(patched.find(path: other)?.ownLinks == nil)
    }

    /// Two folders read again that both hold names of one file, with no
    /// name of it elsewhere, count it once between them.
    @Test func aHardLinkInTwoFoldersReadAgainIsCountedOnce() throws {
        let box = try Sandbox()
        let film = try box.file("A/film.bin", bytes: 3 << 20)
        try box.folder("B")
        try FileManager.default.linkItem(at: film, to: box.url.appending(path: "B/film link.bin"))
        try box.file("C/other.bin", bytes: 1 << 20)
        let map = StorageScanner.scan(path: box.path).root
        let patched = try refreshed(map, [box.path + "/A", box.path + "/B"], workers: 2)
        expectSame(patched, asFullScanOf: box.path)
        #expect(patched.size == map.size)
    }

    @Test func aHardLinkWithEveryNameInTheFolderReadAgainIsCountedOnce() throws {
        let box = try Sandbox()
        let film = try box.file("A/x/film.bin", bytes: 3 << 20)
        try box.folder("A/y")
        try FileManager.default.linkItem(at: film, to: box.url.appending(path: "A/y/film link.bin"))
        try box.file("C/other.bin", bytes: 1 << 20)
        let map = StorageScanner.scan(path: box.path).root
        try box.file("A/added.bin", bytes: 1 << 20)
        let patched = try refreshed(map, [box.path + "/A"])
        expectSame(patched, asFullScanOf: box.path)
        #expect(patched.find(path: box.path + "/A")?.size == map.find(path: box.path + "/A").map { $0.size + box.allocated("A/added.bin") })
    }

    /// A name given since the scan to a file the map already counts adds
    /// nothing, and the map patched once still knows where it is counted,
    /// so reading again after another new name adds nothing either.
    @Test func aNewNameOfACountedFileAddsNothingTwiceInARow() throws {
        let box = try Sandbox()
        // A name outside the map makes the file hard-linked when it's scanned.
        let film = try box.file("elsewhere/film.bin", bytes: 3 << 20)
        try box.folder("map/A")
        try FileManager.default.linkItem(at: film, to: box.url.appending(path: "map/A/film.bin"))
        try box.file("map/B/notes.bin", bytes: 1 << 20)
        let root = box.path + "/map"
        let map = StorageScanner.scan(path: root).root
        #expect(map.find(path: root + "/A")?.ownLinks == [fileNumber(film.path)])

        try FileManager.default.linkItem(at: film, to: box.url.appending(path: "map/B/film link.bin"))
        let once = try refreshed(map, [root + "/B"])
        expectSame(once, asFullScanOf: root)
        #expect(once.size == map.size)
        // The untouched folder's copy keeps what it counts, in a record of its own.
        #expect(once.find(path: root + "/A")?.ownLinks == [fileNumber(film.path)])
        map.find(path: root + "/A")?.ownLinks = nil
        #expect(once.find(path: root + "/A")?.ownLinks == [fileNumber(film.path)])
        // A root keeps its path when its links come and go.
        map.ownLinks = [1]
        map.ownLinks = []
        #expect(map.ownLinks == nil && map.path == root && map.find(path: root + "/B")?.path == root + "/B")

        try box.folder("map/B/inner")
        try FileManager.default.linkItem(at: film, to: box.url.appending(path: "map/B/inner/film again.bin"))
        let twice = try refreshed(once, [root + "/B"])
        expectSame(twice, asFullScanOf: root)
        #expect(twice.size == map.size)
    }

    /// A counted name taken out of the map, as a move to the Trash does,
    /// leaves the file to be counted at a name in a folder read again; put
    /// back, it is counted where it was.
    @Test func aCountedNameTakenOutLeavesItsFileToTheFolderReadAgain() throws {
        let box = try Sandbox()
        let film = try box.file("elsewhere/film.bin", bytes: 3 << 20)
        try box.folder("map/A")
        try FileManager.default.linkItem(at: film, to: box.url.appending(path: "map/A/film.bin"))
        try box.file("map/A/notes.bin", bytes: 10)
        try box.file("map/B/notes.bin", bytes: 1 << 20)
        let root = box.path + "/map"
        let map = StorageScanner.scan(path: root).root
        let a = try #require(map.find(path: root + "/A"))
        let item = try #require(a.listedFiles.first { $0.name == "film.bin" })
        a.removeFile(named: "film.bin")
        #expect(a.ownLinks == nil)
        a.restoreFile(item)
        #expect(a.ownLinks == [fileNumber(film.path)])
        let small = a.removeSmallFiles()
        #expect(a.ownLinks == [fileNumber(film.path)])
        a.restoreSmallFiles(small)

        try FileManager.default.linkItem(at: film, to: box.url.appending(path: "map/B/film link.bin"))
        try FileManager.default.removeItem(at: box.url.appending(path: "map/A/film.bin"))
        a.removeFile(named: "film.bin")
        let patched = try refreshed(map, [root + "/B"])
        expectSame(patched, asFullScanOf: root)
    }

    /// The watcher names the folder a file was made in, by the path the
    /// map uses even through /var's link, and nothing outside its root.
    @Test func theWatcherNamesTheChangedFolder() async throws {
        let box = try Sandbox()
        try box.file("Watched/keep.bin", bytes: 10)
        try box.file("Outside/keep.bin", bytes: 10)
        try await Task.sleep(for: .seconds(1))
        let watcher = try #require(ChangedFolders.Watcher(root: box.path + "/Watched", since: ChangedFolders.now()))
        try box.file("Watched/inner/new.bin", bytes: 10)
        try box.file("Outside/new.bin", bytes: 10)
        var changed: [String] = []
        for _ in 0..<20 {
            changed = try #require(watcher.flush())
            if !changed.isEmpty { break }
            try await Task.sleep(for: .milliseconds(250))
        }
        #expect(!changed.isEmpty && changed.allSatisfy { $0.hasPrefix(box.path + "/Watched") })
        watcher.stop()
        #expect(watcher.flush() == nil)
        #expect(ChangedFolders.Watcher(root: box.path, since: 0) == nil)
    }
}
