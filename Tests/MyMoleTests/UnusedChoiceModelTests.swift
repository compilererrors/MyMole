import Foundation
import Testing

@testable import MyMole
import StorageKit
@testable import StorageCore
@testable import StorageProjects

/// Choose Unused in Disk Map and Projects, on synthetic trees and entries;
/// Spotlight's answer is the test's and nothing is moved.
@MainActor
@Suite struct UnusedChoiceModelTests {
    private final class Box {
        let url = FileManager.default.temporaryDirectory.appending(path: "unused-choice-\(UUID().uuidString)")
        var protections: UserProtections { UserProtections(root: url.appending(path: "support")) }
        deinit { try? FileManager.default.removeItem(at: url) }
    }

    private func ago(_ days: Double) -> Date { Date().addingTimeInterval(-days * 86_400) }

    private func folder(_ name: String, in parent: Folder, changed: Date) -> Folder {
        let f = Folder(name: name, parent: parent)
        f.riskListed = true
        f.ownBytes[.other] = 1 << 20
        f.latestChange = changed
        f.ownLatestChange = changed
        return f
    }

    private func entry(_ f: Folder, pending: Bool = false) -> DiskEntry {
        DiskEntry(path: f.path, name: f.name, size: f.size, modified: f.latestChange, kind: .other, kindTitle: "Folder",
                  items: 1, folder: f, pending: pending)
    }

    @Test func diskMapChoosesOnlyWhatIsUnusedReadableAndNotKept() async throws {
        let box = Box()
        let base = box.url.appending(path: "map").path
        let root = Folder(name: "map", parent: nil, rootPath: base)
        let old = folder("Old", in: root, changed: ago(400))
        let recent = folder("Recent", in: root, changed: ago(3))
        let opened = folder("Opened", in: root, changed: ago(400))
        let kept = folder("Kept", in: root, changed: ago(400))
        let unread = folder("Unread", in: root, changed: ago(400))
        unread.unreadable = true
        let pending = folder("Pending", in: root, changed: ago(400))
        root.subfolders = [old, recent, opened, kept, unread, pending]
        root.listedFiles = [FileItem(name: "old.mov", size: 2 << 20, modified: ago(200), kind: .media)]
        root.finish()
        try FileManager.default.createDirectory(atPath: kept.path, withIntermediateDirectories: true)
        try CleanKeepList(paths: [kept.path]).save(to: box.protections.keepList)

        let model = StorageModel()
        model.protections = box.protections
        model.openedSince = { _, _ in [base + "/Opened/clip.mov"] }
        model.present(root, rootPath: base, index: ScanIndex(root), large: [], opened: nil)
        let file = DiskEntry(path: base + "/old.mov", name: "old.mov", size: 2 << 20, modified: ago(200), kind: .media,
                             kindTitle: "Video", items: 1, folder: nil, pending: false)
        let rows = [old, recent, opened, kept, unread].map { entry($0) } + [entry(pending, pending: true), file]
        await model.chooseUnused(rows, days: 180)
        // Nothing is ticked before the user says yes.
        #expect(model.marked.isEmpty)
        let offer = try #require(model.unusedOffer)
        #expect(Set(offer.paths) == [old.path, base + "/old.mov"] && offer.bytes == (1 << 20) + (2 << 20) && offer.days == 180)
        model.acceptUnused(offer)
        #expect(Set(model.marked.keys) == [old.path, base + "/old.mov"])
        #expect(model.unusedOffer == nil && model.notice == nil)

        // A longer time leaves the file out; nothing chosen is taken back.
        model.unmark(model.marked.keys)
        await model.chooseUnused(rows, days: 300)
        model.acceptUnused(try #require(model.unusedOffer))
        #expect(Set(model.marked.keys) == [old.path])

        // Kept from the row menu: chosen no longer, and left out from then on.
        model.keepAlways([old.path])
        #expect(model.marked.isEmpty && model.keep.protects(old.path))
        await model.chooseUnused(rows, days: 180)
        #expect(model.unusedOffer?.paths == [base + "/old.mov"])
    }

    @Test func aCancelledOrOutdatedOfferTicksNothing() async throws {
        let box = Box()
        let base = box.url.appending(path: "map").path
        let root = Folder(name: "map", parent: nil, rootPath: base)
        let old = folder("Old", in: root, changed: ago(400))
        root.subfolders = [old]
        root.finish()
        let model = StorageModel()
        model.protections = box.protections
        model.openedSince = { _, _ in [] }
        model.present(root, rootPath: base, index: ScanIndex(root), large: [], opened: nil)
        await model.chooseUnused([entry(old)], days: 180)
        #expect(model.unusedOffer != nil)
        model.unusedOffer = nil
        #expect(model.marked.isEmpty)

        await model.chooseUnused([entry(old)], days: 180)
        let offer = try #require(model.unusedOffer)
        model.present(root, rootPath: base, index: ScanIndex(root), large: [], opened: nil)
        model.acceptUnused(offer)
        #expect(model.marked.isEmpty)
    }

    @Test func enclosingFoldersKeepSensitiveFilesWorkingCopiesAndUnreadSubtrees() async throws {
        let box = Box()
        let documents = box.url.appending(path: "Documents")
        for path in ["Images/guest.vmdk", "Works/Example/.git", "Incomplete/skip/file", "Incomplete/read", "Export/clip.mov"] {
            let url = documents.appending(path: path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data([1]).write(to: url)
        }
        let scan = StorageScanner.scan(path: documents.path, skip: [documents.appending(path: "Incomplete/skip").path])
        let model = StorageModel()
        model.protections = box.protections
        model.openedSince = { _, _ in [] }
        model.present(scan.root, rootPath: documents.path, index: ScanIndex(scan.root), large: [], opened: nil)

        let rows = scan.root.subfolders.map { entry($0) }
        await model.chooseUnused(rows, days: 180, now: Date().addingTimeInterval(400 * 86_400))
        #expect(model.unusedOffer?.paths == [documents.appending(path: "Export").path])
        let images = try #require(rows.first { $0.name == "Images" })
        let risk = try #require(model.scannedRisk(for: images.marked))
        #expect(risk.reason.contains("virtual machine"))
        #expect(PathRisk.isIrreplaceable(documents.appending(path: "Images/guest.vmdk").path))
    }

    @Test func anUnreadableKeepListOffersNothing() async throws {
        let box = Box()
        let base = box.url.appending(path: "map").path
        let root = Folder(name: "map", parent: nil, rootPath: base)
        let old = folder("Old", in: root, changed: ago(400))
        root.subfolders = [old]
        root.finish()
        try FileManager.default.createDirectory(at: box.protections.keepList.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not a keep list".utf8).write(to: box.protections.keepList)
        let model = StorageModel()
        model.protections = box.protections
        model.openedSince = { _, _ in [] }
        model.present(root, rootPath: base, index: ScanIndex(root), large: [], opened: nil)
        await model.chooseUnused([entry(old)], days: 180)
        #expect(model.unusedOffer == nil && model.marked.isEmpty)
        #expect(model.notice?.text == UnusedFailure.keepUnreadable.text)
    }

    @Test func diskMapSaysWhenNothingIsUnusedOrSpotlightDidNotAnswer() async throws {
        let box = Box()
        let base = box.url.appending(path: "map").path
        let root = Folder(name: "map", parent: nil, rootPath: base)
        let old = folder("Old", in: root, changed: ago(400))
        let recent = folder("Recent", in: root, changed: ago(3))
        root.subfolders = [old, recent]
        root.finish()
        let model = StorageModel()
        model.protections = box.protections
        model.present(root, rootPath: base, index: ScanIndex(root), large: [], opened: nil)

        model.openedSince = { _, _ in nil }
        await model.chooseUnused([entry(old), entry(recent)], days: 180)
        #expect(model.marked.isEmpty)
        #expect(model.notice?.text.contains("Spotlight") == true)

        model.openedSince = { _, _ in [] }
        await model.chooseUnused([entry(recent)], days: 180)
        #expect(model.marked.isEmpty)
        #expect(model.notice?.text.contains("180") == true)
    }

    @Test func aReadOnlyScanChoosesNothing() async throws {
        let box = Box()
        let base = box.url.appending(path: "map").path
        let root = Folder(name: "map", parent: nil, rootPath: base)
        let old = folder("Old", in: root, changed: ago(400))
        root.subfolders = [old]
        root.finish()
        let model = StorageModel()
        model.protections = box.protections
        model.openedSince = { _, _ in [] }
        model.present(root, rootPath: base, index: ScanIndex(root), large: [], opened: ("export", .distantPast))
        await model.chooseUnused([entry(old)], days: 180)
        #expect(model.marked.isEmpty)
    }

    @Test func projectsChooseOnlyWhatToolsRebuildInsideTheRepositoryAndAskFirst() async throws {
        let box = Box()
        let p = box.url.appending(path: "App").path
        try FileManager.default.createDirectory(atPath: p + "/.git", withIntermediateDirectories: true)
        let container = box.url.appending(path: "Containers/com.example.App").path
        func item(_ id: String, _ category: FootprintCategory, _ entries: [(String, Date)], by attribution: Attribution = .inside) -> FootprintItem {
            FootprintItem(id: p + "#" + id, category: category, title: id, location: p, attribution: attribution,
                          entries: entries.map { FootprintEntry(path: $0.0, bytes: 4096, modified: $0.1) })
        }
        let items = [
            item("build", .build, [(p + "/.build", ago(400)), (p + "/build", ago(2))]),
            item("local", .localData, [(p + "/logs", ago(300)), (p + "/META-INF", ago(400))]),
            item("deps", .dependencies, [(p + "/node_modules", ago(400))]),
            item("source", .source, [(p + "/Sources", ago(400))]),
            item("data", .appData, [(container, ago(400))], by: .recorded),
            item("app", .appData, [(box.url.appending(path: "Containers/com.example.Other").path, ago(400))], by: .nameMatch),
        ]
        let f = ProjectFootprint(project: DevProject(path: p, markers: [".git"]), items: items)
        let store = box.url.appending(path: "store")
        let m = ProjectsModel(footprints: [f], base: store, defaults: testDefaults(in: store), logURL: store.appending(path: "history.json"))
        m.openedSince = { scopes, _ in
            #expect(!scopes.contains(p + "/Sources") && !scopes.contains(p + "/build") && !scopes.contains(p + "/META-INF"))
            return [p + "/node_modules/pkg/index.js"]
        }
        await m.chooseUnused(in: [p], days: 180)
        #expect(m.chosen.isEmpty)
        let offer = try #require(m.unusedOffer)
        #expect(offer.paths == [p + "/.build", container] && offer.bytes == 8192)
        m.acceptUnused(offer)
        #expect(m.chosen == [p + "/.build", container])

        m.chosen = []
        m.openedSince = { _, _ in nil }
        await m.chooseUnused(in: [p], days: 180)
        #expect(m.chosen.isEmpty && m.unusedOffer == nil)
        #expect(m.notice?.text.contains("Spotlight") == true)
    }
}
