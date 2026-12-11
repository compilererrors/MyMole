import Foundation
import Synchronization
import Testing

import StorageKit
@testable import StorageCore

/// Choose Unused on synthetic paths, with Spotlight's answer given by the test.
@Suite struct UnusedChoiceTests {
    private let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
    private func ago(_ days: Double) -> Date { now.addingTimeInterval(-days * 86_400) }
    private var cutoff: Date { UnusedChoice.cutoff(days: 180, now: now) }

    @Test func theDaysStayInRangeAndStepAlongTheStops() {
        #expect(UnusedChoice.days(saved: nil) == 180)
        #expect(UnusedChoice.days(saved: 0) == 1 && UnusedChoice.days(saved: 99_999) == 3_650 && UnusedChoice.days(saved: 45) == 45)
        #expect(UnusedChoice.step(180, up: true) == 270 && UnusedChoice.step(180, up: false) == 90)
        #expect(UnusedChoice.step(45, up: true) == 60 && UnusedChoice.step(45, up: false) == 30)
        #expect(UnusedChoice.step(3_650, up: true) == 3_650 && UnusedChoice.step(7, up: false) == 7)
    }

    @Test func onlyWhatNothingChangedOrOpenedSinceTheCutoffIsChosen() {
        let candidates = [
            UnusedChoice.Candidate(path: "/m/Recent", lastChange: ago(3)),
            UnusedChoice.Candidate(path: "/m/Old", lastChange: ago(400)),
            UnusedChoice.Candidate(path: "/m/Opened", lastChange: ago(400)),
            UnusedChoice.Candidate(path: "/m/Unknown", lastChange: .distantPast),
            UnusedChoice.Candidate(path: "/m/old.mov", lastChange: ago(181)),
            UnusedChoice.Candidate(path: "/m/OpenedName", lastChange: ago(300)),
        ]
        let asked = Mutex<[[String]]>([])
        let found = UnusedChoice.unused(candidates, since: cutoff) { scopes, since in
            asked.withLock { $0.append(scopes) }
            #expect(since == cutoff)
            // A file deep inside one folder, and one beside another whose name it starts with.
            return ["/m/Opened/a/b/report.pdf", "/m/OpenedName2/x"]
        }
        #expect(found == ["/m/Old", "/m/old.mov", "/m/OpenedName"])
        // Spotlight is asked only about what its changes leave unused.
        #expect(asked.withLock { $0 } == [["/m/Old", "/m/Opened", "/m/OpenedName", "/m/old.mov"]])
    }

    @Test func somethingOpenedInsideANestedFolderKeepsEveryFolderAroundIt() {
        let candidates = [
            UnusedChoice.Candidate(path: "/m/Outer", lastChange: ago(500)),
            UnusedChoice.Candidate(path: "/m/Outer/Inner", lastChange: ago(500)),
            UnusedChoice.Candidate(path: "/m/Outer/Other", lastChange: ago(500)),
        ]
        let found = UnusedChoice.unused(candidates, since: cutoff) { scopes, _ in
            #expect(scopes == ["/m/Outer"])
            return ["/m/Outer/Inner/doc.txt"]
        }
        #expect(found == ["/m/Outer/Other"])
    }

    @Test func noAnswerChoosesNothingAndNothingStaleAsksNothing() {
        let old = [UnusedChoice.Candidate(path: "/m/Old", lastChange: ago(400))]
        #expect(UnusedChoice.unused(old, since: cutoff) { _, _ in nil } == nil)
        let recent = [UnusedChoice.Candidate(path: "/m/New", lastChange: ago(1))]
        #expect(UnusedChoice.unused(recent, since: cutoff) { _, _ in
            Issue.record("Spotlight asked with nothing unused")
            return []
        } == [])
    }

    /// A synthetic repository like a real project: age alone never makes its
    /// source or metadata a candidate, only what tools rebuild.
    @Test func insideAWorkingCopyOnlyWhatToolsRebuildIsChosen() throws {
        let base = FileManager.default.temporaryDirectory.appending(path: "unused-repo-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        let root = try #require(Trasher.realPath(FileManager.default.temporaryDirectory.path)) + "/" + base.lastPathComponent
        for dir in ["Repo/.git", "Repo/META-INF", "Repo/Sources", "Repo/.build", "Repo/.swiftpm", "Repo/assets/old",
                    "Worktree", "Archive/Old Photos", "Archive/Tool.app/Contents"] {
            try FileManager.default.createDirectory(atPath: root + "/" + dir, withIntermediateDirectories: true)
        }
        // A linked worktree marks its top with a .git file.
        try Data("gitdir: elsewhere".utf8).write(to: URL(fileURLWithPath: root + "/Worktree/.git"))
        try Data(repeating: 1, count: 16).write(to: URL(fileURLWithPath: root + "/Repo/notes.txt"))
        try Data(repeating: 1, count: 16).write(to: URL(fileURLWithPath: root + "/Archive/old.zip"))
        let old = ago(400)
        let candidates = [
            UnusedChoice.Candidate(path: root + "/Repo/META-INF", lastChange: old),
            UnusedChoice.Candidate(path: root + "/Repo/Sources", lastChange: old),
            UnusedChoice.Candidate(path: root + "/Repo/assets/old", lastChange: old),
            UnusedChoice.Candidate(path: root + "/Repo/notes.txt", lastChange: old, isFolder: false),
            UnusedChoice.Candidate(path: root + "/Repo/.swiftpm", lastChange: old),
            UnusedChoice.Candidate(path: root + "/Repo/.build", lastChange: old, rebuildable: true),
            UnusedChoice.Candidate(path: root + "/Repo", lastChange: old),
            UnusedChoice.Candidate(path: root + "/Worktree", lastChange: old),
            UnusedChoice.Candidate(path: root + "/Archive/Tool.app", lastChange: old),
            UnusedChoice.Candidate(path: root + "/Archive/Old Photos", lastChange: old),
            UnusedChoice.Candidate(path: root + "/Archive/old.zip", lastChange: old, isFolder: false),
        ]
        let found = UnusedChoice.unused(candidates, since: cutoff) { _, _ in [] }
        #expect(found == [root + "/Repo/.build", root + "/Archive/Old Photos", root + "/Archive/old.zip"])
    }

    @Test func hiddenItemsAndWhatCantBeRecreatedAreNeverChosenByAge() {
        let old = ago(400)
        let candidates = [
            UnusedChoice.Candidate(path: "/m/.config", lastChange: old),
            UnusedChoice.Candidate(path: "/m/.DS_Store", lastChange: old, isFolder: false),
            UnusedChoice.Candidate(path: "/m/Library/Safari", lastChange: old),
            UnusedChoice.Candidate(path: "/m/Pictures/Old.photoslibrary", lastChange: old),
            UnusedChoice.Candidate(path: "/m/Downloads/setup.pkg", lastChange: old, isFolder: false),
            UnusedChoice.Candidate(path: "/m/Downloads/clip.mov", lastChange: old, isFolder: false),
        ]
        #expect(UnusedChoice.unused(candidates, since: cutoff) { _, _ in [] } == ["/m/Downloads/clip.mov"])
    }

    /// Guarded runs never reach Spotlight's index of the Mac's own files.
    @Test func guardedRunsAskSpotlightNothing() {
        guard ProcessInfo.processInfo.environment["MYMOLE_GUARDED_TEST"] == "1" else { return }
        #expect(UnusedChoice.spotlightOpened(["/"], .distantPast) == [])
    }
}
