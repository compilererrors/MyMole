import Darwin
import Foundation
import Testing

import StorageKit
@testable import StorageProjects

/// A search that couldn't read a folder never passes for a complete one.
@Suite struct ProjectListingTests {
    private func sealed(_ path: String) throws -> () -> Void {
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: path)
        return { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path) }
    }

    @Test func anUnreadableSearchFolderIsReportedAndKeepsTheSavedResult() throws {
        let box = try Sandbox()
        let root = box.path + "/roots"
        try box.file("roots/web/package.json", bytes: 32)
        try box.file("roots/web/node_modules/left-pad/index.js", bytes: 4096)
        let home = box.path + "/home"
        let store = box.url.appending(path: "store")
        let complete = ProjectScanner.list(roots: [root], home: home, workers: 1)
        #expect(complete.isComplete && complete.footprints.count == 1)
        ProjectStore.save(complete, roots: [root], base: store)
        #expect(ProjectStore.loadLast(roots: [root], base: store)?.footprints.count == 1)

        let open = try sealed(root)
        defer { open() }
        let search = ProjectFinder.search(roots: [root])
        #expect(search.projects.isEmpty && search.unreadable == [root])
        let partial = ProjectScanner.list(roots: [root], home: home, workers: 1)
        #expect(partial.footprints.isEmpty && !partial.isComplete && partial.unreadable == [root])
        // Nothing found isn't "no projects": the last complete result stays.
        ProjectStore.save(partial, roots: [root], base: store)
        #expect(ProjectStore.loadLast(roots: [root], base: store)?.footprints.count == 1)
    }

    @Test func anUnreadableFolderInsideARootMarksTheListingButKeepsWhatWasFound() throws {
        let box = try Sandbox()
        let root = box.path + "/roots"
        try box.file("roots/web/package.json", bytes: 32)
        try box.file("roots/closed/app/Package.swift", bytes: 32)
        let open = try sealed(root + "/closed")
        defer { open() }
        let listing = ProjectScanner.list(roots: [root], home: box.path + "/home", workers: 1)
        #expect(listing.footprints.map(\.project.name) == ["web"])
        #expect(listing.unreadable == [root + "/closed"] && !listing.isComplete)
        // The project that was found is measured whole: its sizes aren't a lower bound.
        #expect(listing.footprints.allSatisfy { !$0.incomplete })
    }

    /// A stopped scan reports nothing it found or measured after the stop,
    /// so a list showing an earlier result keeps it.
    @Test func aStoppedListingReportsNothingAfterTheStop() throws {
        let box = try Sandbox()
        let root = box.path + "/roots"
        try box.file("roots/web/package.json", bytes: 32)
        try box.file("roots/web/node_modules/left-pad/index.js", bytes: 4096)
        try box.file("roots/api/Package.swift", bytes: 32)
        let home = box.path + "/home"

        // Stopped while looking for projects: nothing is reported.
        let before = ScanProgress()
        before.cancel()
        var found = 0
        var measured = 0
        _ = ProjectScanner.list(roots: [root], home: home, progress: before, workers: 1,
                                onFound: { _ in found += 1 }, onProject: { _ in measured += 1 })
        #expect(found == 0 && measured == 0)

        // Stopped once the projects are known: none is reported as measured,
        // not even with only its outside data.
        let during = ScanProgress()
        let listing = ProjectScanner.list(roots: [root], home: home, progress: during, workers: 1,
                                          onFound: { _ in found += 1; during.cancel() }, onProject: { _ in measured += 1 })
        #expect(found == 1 && measured == 0)
        #expect(listing.footprints.allSatisfy { !$0.measured })
    }

    @Test func forgettingTheLastResultLeavesTheHistoryAndCreatesNothing() throws {
        let box = try Sandbox()
        let root = box.path + "/roots"
        try box.file("roots/web/package.json", bytes: 32)
        let store = box.url.appending(path: "store")
        // Nothing saved: nothing is written.
        ProjectStore.forgetLast(base: store)
        #expect(!FileManager.default.fileExists(atPath: store.path))

        let complete = ProjectScanner.list(roots: [root], home: box.path + "/home", workers: 1)
        ProjectStore.save(complete, roots: [root], base: store)
        #expect(ProjectStore.loadLast(roots: [root], base: store) != nil)
        ProjectStore.forgetLast(base: store)
        #expect(ProjectStore.loadLast(roots: [root], base: store) == nil)
        #expect(ProjectStore.loadHistory(base: store).count == 1)
        // The next complete scan is saved as usual.
        ProjectStore.save(complete, roots: [root], base: store)
        #expect(ProjectStore.loadLast(roots: [root], base: store)?.footprints.count == 1)
    }

    @Test func aRootThatIsntThereIsSimplyEmpty() throws {
        let box = try Sandbox()
        let listing = ProjectScanner.list(roots: [box.path + "/missing"], home: box.path + "/home", workers: 1)
        #expect(listing.footprints.isEmpty && listing.isComplete)
    }
}
