import Foundation
import Synchronization
import Testing

@testable import MyMole

@MainActor
@Suite struct ChosenFoldersTests {
    /// Counts what is opened and closed; a bookmark here is just the path.
    /// Whether a saved bookmark was resolved on the main thread.
    final class ThreadSeen: Sendable {
        let onMain = Mutex(false)
    }

    @MainActor final class Fake {
        var started: [String] = []
        var stopped: [String] = []
        /// Paths whose disk isn't mounted when saved bookmarks are resolved.
        let absent: Set<String>
        let resolved = ThreadSeen()

        init(absent: Set<String> = []) { self.absent = absent }

        var bookmarks: FolderAccess.Bookmarks {
            let absent = absent
            let seen = resolved
            return FolderAccess.Bookmarks(
                resolve: { data in
                    let path = String(decoding: data, as: UTF8.self)
                    return FileManager.default.fileExists(atPath: path) ? (URL(fileURLWithPath: path), false) : nil
                },
                startAccessing: { self.started.append($0.standardizedFileURL.path); return true },
                stopAccessing: { self.stopped.append($0.standardizedFileURL.path) },
                make: { Data($0.standardizedFileURL.path.utf8) }, choose: { _ in nil },
                resolveSaved: { data, path in
                    if Thread.isMainThread { seen.onMain.withLock { $0 = true } }
                    if absent.contains(path) { return .volumeAbsent }
                    let saved = String(decoding: data, as: UTF8.self)
                    return FileManager.default.fileExists(atPath: saved) ? .found(URL(fileURLWithPath: saved), stale: false) : .invalid
                })
        }
    }

    private let dir = FileManager.default.temporaryDirectory.appending(path: "chosen-\(UUID().uuidString)")

    private func folder(_ name: String) throws -> URL {
        let url = dir.appending(path: name)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// The pane lists the folder, as Installers and Duplicates save theirs.
    private func list(_ urls: [URL], for owner: ChosenFolders.Owner, in defaults: UserDefaults) {
        defaults.set(urls.map(\.standardizedFileURL.path), forKey: owner.savedListKey!)
    }

    @Test func aChosenFolderIsKeptAcrossLaunchesUntilReleased() async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let folder = try folder("Disk")
        let path = folder.standardizedFileURL.path
        let defaults = testDefaults(in: dir.appending(path: "prefs"))

        let first = ChosenFolders(defaults: defaults, sandboxed: true, bookmarks: Fake().bookmarks)
        #expect(first.keep(folder, for: .installers))
        list([folder], for: .installers, in: defaults)
        #expect(first.paths == [path])
        // The next launch opens it again.
        let next = ChosenFolders(defaults: defaults, sandboxed: true, bookmarks: Fake().bookmarks)
        await next.restore().value
        #expect(next.paths == [path])
        next.release(path, for: .installers)
        defaults.removeObject(forKey: InstallersModel.extraKey)
        let after = ChosenFolders(defaults: defaults, sandboxed: true, bookmarks: Fake().bookmarks)
        await after.restore().value
        #expect(after.paths.isEmpty)
    }

    @Test func aFolderThatsGoneIsDropped() async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let folder = try folder("Gone")
        let defaults = testDefaults(in: dir.appending(path: "prefs"))
        #expect(ChosenFolders(defaults: defaults, sandboxed: true, bookmarks: Fake().bookmarks).keep(folder, for: .duplicates))
        list([folder], for: .duplicates, in: defaults)
        try FileManager.default.removeItem(at: folder)
        let next = ChosenFolders(defaults: defaults, sandboxed: true, bookmarks: Fake().bookmarks)
        await next.restore().value
        #expect(next.paths.isEmpty)
        // Dropped for good: back again, it isn't opened without being chosen again.
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let later = ChosenFolders(defaults: defaults, sandboxed: true, bookmarks: Fake().bookmarks)
        await later.restore().value
        #expect(later.paths.isEmpty)
    }

    @Test func aDiskThatIsntMountedKeepsItsBookmarkAndTheOthersOpenOffTheMainActor() async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let unplugged = try folder("Unplugged")
        let here = try folder("Here")
        let defaults = testDefaults(in: dir.appending(path: "prefs"))
        let first = ChosenFolders(defaults: defaults, sandboxed: true, bookmarks: Fake().bookmarks)
        #expect(first.keep(unplugged, for: .duplicates) && first.keep(here, for: .duplicates))
        list([unplugged, here], for: .duplicates, in: defaults)

        let away = Fake(absent: [unplugged.standardizedFileURL.path])
        let launch = ChosenFolders(defaults: defaults, sandboxed: true, bookmarks: away.bookmarks)
        await launch.restore().value
        #expect(launch.paths == [here.standardizedFileURL.path])
        #expect(!away.resolved.onMain.withLock { $0 })
        // Plugged in by the next launch, it opens again.
        let back = ChosenFolders(defaults: defaults, sandboxed: true, bookmarks: Fake().bookmarks)
        await back.restore().value
        #expect(back.paths == [here, unplugged].map(\.standardizedFileURL.path).sorted())
    }

    @Test func aSavedFolderNoPaneListsIsDroppedAtLaunch() async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let build = try folder("Builds")
        let defaults = testDefaults(in: dir.appending(path: "prefs"))
        let fake = Fake()
        #expect(ChosenFolders(defaults: defaults, sandboxed: true, bookmarks: fake.bookmarks).keep(build, for: .appCopies))
        let next = ChosenFolders(defaults: defaults, sandboxed: true, bookmarks: fake.bookmarks)
        await next.restore().value
        #expect(next.paths.isEmpty && fake.started == [build.standardizedFileURL.path])
    }

    @Test func aFolderStaysOpenUntilEveryPaneThatUsesItHasLetItGo() async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let shared = try folder("Shared")
        let path = shared.standardizedFileURL.path
        let defaults = testDefaults(in: dir.appending(path: "prefs"))
        let fake = Fake()
        let folders = ChosenFolders(defaults: defaults, sandboxed: true, bookmarks: fake.bookmarks)
        #expect(folders.keep(shared, for: .installers))
        // Chosen twice by one pane, and once by another: opened once.
        #expect(folders.keep(shared, for: .installers) && folders.keep(shared, for: .duplicates))
        #expect(fake.started == [path])
        list([shared], for: .installers, in: defaults)
        list([shared], for: .duplicates, in: defaults)

        folders.release(path, for: .installers)
        defaults.removeObject(forKey: InstallersModel.extraKey)
        #expect(folders.paths == [path] && fake.stopped.isEmpty)
        let relaunch = ChosenFolders(defaults: defaults, sandboxed: true, bookmarks: Fake().bookmarks)
        await relaunch.restore().value
        #expect(relaunch.paths == [path])

        folders.release(path, for: .duplicates)
        #expect(folders.paths.isEmpty && fake.stopped == [path])
        let after = ChosenFolders(defaults: defaults, sandboxed: true, bookmarks: Fake().bookmarks)
        await after.restore().value
        #expect(after.paths.isEmpty)
    }

    @Test func ownersAtLaunchComeFromThePanesLists() async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let shared = try folder("Listed")
        let path = shared.standardizedFileURL.path
        let defaults = testDefaults(in: dir.appending(path: "prefs"))
        #expect(ChosenFolders(defaults: defaults, sandboxed: true, bookmarks: Fake().bookmarks).keep(shared, for: .installers))
        list([shared], for: .installers, in: defaults)
        list([shared], for: .duplicates, in: defaults)
        let fake = Fake()
        let launch = ChosenFolders(defaults: defaults, sandboxed: true, bookmarks: fake.bookmarks)
        await launch.restore().value
        launch.release(path, for: .duplicates)
        #expect(launch.paths == [path] && fake.stopped.isEmpty)
        launch.release(path, for: .installers)
        #expect(launch.paths.isEmpty && fake.stopped == [path])
    }
}
