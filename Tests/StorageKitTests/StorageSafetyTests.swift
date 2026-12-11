// Safety checks of the cleanup flows: shared helpers, project gates,
// worktrees, replaced installers, Undo, time limits and credential warnings.
import Darwin
import Foundation
import Synchronization
import Testing

final class StorageSafetyFixture: @unchecked Sendable {
 let root = FileManager.default.temporaryDirectory.appending(path: "mymole-safety-" + UUID().uuidString)
 init() throws { try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true) }
 deinit { try? FileManager.default.removeItem(at: root) }
 func file(_ rel: String, data: Data = Data(repeating: 65, count: 4096)) throws -> URL {
  let u = root.appending(path: rel)
  try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
  try data.write(to: u)
  return u
 }
 func folder(_ rel: String) throws -> String {
  let u = root.appending(path: rel)
  try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
  return u.path
 }
 func app(_ rel: String, id: String) throws -> AppBundle {
  let d = try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier":id], format: .xml, options: 0)
  _ = try file(rel + "/Contents/Info.plist", data: d)
  return AppBundle(path: root.appending(path: rel).path, name: "Synthetic", bundleID: id, version: nil, bytes: 4096, fromAppStore: false)
 }
}

import StorageKit
@testable import StorageCore
@testable import StorageAppRules
@testable import StorageCleanup
@testable import StorageProjects
@Suite struct StorageSafetyTests {
 @Test func sharedEmbeddedHelperMustStay() throws {
  let b = try StorageSafetyFixture()
  let a = try b.app("Applications/Editor.app", id: "com.example.Editor")
  let other = try b.app("Applications/Pro.app", id: "com.example.Pro")
  _ = try b.app("Applications/Editor.app/Contents/Library/LoginItems/Updater.app", id: "com.example.SharedUpdater")
  _ = try b.app("Applications/Pro.app/Contents/Library/LoginItems/Updater.app", id: "com.example.SharedUpdater")
  let cache = try b.file("Library/Caches/com.example.SharedUpdater/data").deletingLastPathComponent().path
  let own = try #require(AppIdentity.owned(for: a, installed: [a,other], readers: .init(groups: { _ in [] })))
  let found = AppLeftovers.find(for: a, home: b.root.path, installed: [a,other], identity: own)
  #expect(!found.contains { $0.path == cache })
 }
 @Test func normalProjectEntryMustPassItsActualGate() throws {
  let b = try StorageSafetyFixture()
  let top = try b.folder("Project/build")
  let gate = TrashGate(still: { p in
   (p == top || p.hasPrefix(top + "/")) && Trasher.noLinksBetween(top, and: p)
  }, protections: TrashGate.keepsNothing)
  #expect(Trasher.clear([top], through: gate).allowed == [top])
 }
 @Test func cleanWorktreeWithKeyMustStay() throws {
  let b = try StorageSafetyFixture()
  _ = try b.file("Worktree/.git/config", data: Data())
  _ = try b.file("Worktree/local.pem")
  let git = CommandRunner(run: { _,_ in (0, "") }, exists: { _ in true })
  #expect(ProjectGuard.reason(for: b.root.appending(path: "Worktree").path, project: b.root.path, worktree: true, runner: git) != nil)
 }
 @Test func replacedInstallerFileMustNotBecomeAcceptedDirectory() throws {
  let b = try StorageSafetyFixture()
  let path = try b.file("Downloads/Setup.dmg").path
  let locations = [InstallerLocation(path: b.root.appending(path: "Downloads").path, depth: 2)]
  let file = try #require(InstallerFinder.find(in: locations).first)
  try FileManager.default.removeItem(atPath: path)
  _ = try b.file("Downloads/Setup.dmg/important.txt")
  #expect(!InstallerFinder.isStillInstaller(file, in: locations))
 }
 @Test func undoMustRefuseRedirectedParent() throws {
  let b = try StorageSafetyFixture()
  let originalParent = try b.folder("Home/Target")
  let outside = try b.folder("OtherData")
  let trashed = try b.file("Bin/item")
  try FileManager.default.removeItem(atPath: originalParent)
  try FileManager.default.createSymbolicLink(atPath: originalParent, withDestinationPath: outside)
  let record = TrashRecord(original: URL(fileURLWithPath: originalParent + "/item"), trashed: trashed)
  #expect(Trasher.restore([record]).count == 1)
  #expect(!FileManager.default.fileExists(atPath: outside + "/item"))
 }
 @Test func timedOutProgramMustNotLeaveItsChildRunning() throws {
  let b = try StorageSafetyFixture()
  let pidFile = b.root.appending(path: "child.pid")
  let command = "/bin/sh -c 'trap \"\" TERM; echo $$ > \"$1\"; exec /bin/sleep 20' synthetic-child '" + pidFile.path + "' & wait"
  let result = CommandRunner.processes(timeLimit: 0.1).run("/bin/sh", ["-c", command])
  let child = try #require(Int32(String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
  defer { kill(child, SIGKILL) }
  #expect(result.code == CommandRunner.timedOut)
  #expect(kill(child, 0) != 0)
 }

 @Test func aTimedOutProgramThatQuitsWhenAskedIsLetGo() {
  // Run apart, so a reply that never comes fails the test instead of holding it.
  let replied = DispatchSemaphore(value: 0)
  let result = Mutex<(code: Int32, output: String)?>(nil)
  Thread.detachNewThread {
   let r = CommandRunner.processes(timeLimit: 0.2, grace: 5).run("/bin/sleep", ["30"])
   result.withLock { $0 = r }
   replied.signal()
  }
  #expect(replied.wait(timeout: .now() + 20) == .success)
  #expect(result.withLock { $0?.code } == CommandRunner.timedOut)
 }

 @Test func aStoppedJobEndsTheProgramRunningNowAndStartsNoOther() {
  let stop = CommandStop()
  let runner = CommandRunner.processes(timeLimit: 30, grace: 2).stopping(with: stop)
  // Run apart, so a program that isn't ended fails the test instead of holding it.
  let replied = DispatchSemaphore(value: 0)
  let result = Mutex<(code: Int32, output: String)?>(nil)
  Thread.detachNewThread {
   let r = runner.run("/bin/sleep", ["30"])
   result.withLock { $0 = r }
   replied.signal()
  }
  Thread.sleep(forTimeInterval: 0.2)
  stop.stop()
  #expect(replied.wait(timeout: .now() + 10) == .success)
  #expect(result.withLock { $0?.code } == CommandRunner.stopped)
  // Once stopped, nothing more starts.
  #expect(runner.run("/bin/echo", ["synthetic"]).code == CommandRunner.stopped)
  #expect(CommandRunner.processes(timeLimit: 5).stopping(with: CommandStop()).run("/bin/echo", ["synthetic"]).output == "synthetic\n")
 }

 @Test func aProgramIsReadAndWaitedForWhileTheSharedThreadsAreBusy() {
  // Every thread of the shared pool held: the program must still be read and waited for.
  let hold = DispatchSemaphore(value: 0)
  let holders = 256
  for _ in 0..<holders { DispatchQueue.global(qos: .utility).async { hold.wait() } }
  defer { for _ in 0..<holders { hold.signal() } }
  let result = CommandRunner.processes(timeLimit: 5, drain: 2).run("/bin/echo", ["synthetic"])
  #expect(result.code == 0 && result.output == "synthetic\n")
 }

 @Test func outputPastTheLimitStopsTheProgramAndIsNotUsed() {
  let result = CommandRunner.processes(timeLimit: 10, outputLimit: 1 << 20).run("/bin/sh", ["-c", "while :; do echo synthetic-noise; done"])
  #expect(result.code == CommandRunner.outputTooLarge)
  let small = CommandRunner.processes(timeLimit: 10, outputLimit: 1 << 20).run("/bin/echo", ["synthetic"])
  #expect(small.code == 0 && small.output == "synthetic\n")
 }

 @Test func aChildHoldingTheOutputOpenDoesntHoldTheReply() throws {
  let b = try StorageSafetyFixture()
  let pidFile = b.root.appending(path: "holder.pid")
  // The shell ends at once; the child it leaves keeps the output open.
  let command = "/bin/sh -c 'echo $$ > \"$1\"; exec /bin/sleep 20' synthetic-holder '" + pidFile.path + "' & echo partial"
  let started = Date()
  let result = CommandRunner.processes(timeLimit: 10, drain: 0.3).run("/bin/sh", ["-c", command])
  if let holder = Int32((try? String(contentsOf: pidFile, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "") {
   defer { kill(holder, SIGKILL) }
   #expect(kill(holder, 0) != 0)
  }
  // Let go by the drain, not the time limit, however busy the Mac is.
  #expect(result.code == CommandRunner.outputUnfinished)
  #expect(Date().timeIntervalSince(started) < 10)
 }

 @Test func smallCredentialInsideChosenFolderMustWarn() throws {
  let b = try StorageSafetyFixture()
  _ = try b.file("ToolState/.npmrc")
  let folder = StorageScanner.scan(path: b.root.appending(path: "ToolState").path, workers: 1).root
  #expect(PathRisk.inside(folder) != nil)
 }

}

@Suite struct FoundFilesBudgetTests {
    @Test func foundFilesAreKeptOnlyForSomeoneWhoDrainsThemAndAtMostTheLimit() {
        let quiet = ScanProgress()
        quiet.add([FoundFile(name: "a", folder: "/synthetic", size: 1, modified: .distantPast, kind: .other)])
        #expect(quiet.drainFound().isEmpty)

        let listening = ScanProgress(collectsFound: true)
        let many = (0..<(ScanProgress.foundLimit + 10)).map {
            FoundFile(name: "f\($0)", folder: "/synthetic", size: Int64($0), modified: .distantPast, kind: .other)
        }
        listening.add(many)
        let kept = listening.drainFound()
        #expect(kept.count == ScanProgress.foundLimit)
        // The largest stay.
        #expect(kept.map(\.size).min() == 10)
    }
}

@Suite struct HardLinkTests {
    @Test func aFileWithAnotherNameIsSaid() throws {
        let box = try Sandbox()
        let a = try box.file("a.bin", bytes: 100).path
        let single = try box.file("single.bin", bytes: 100).path
        #expect(link(a, box.path + "/b.bin") == 0)
        #expect(HardLinks.otherNames(of: [a, single]) == [a: 1])
    }
}
