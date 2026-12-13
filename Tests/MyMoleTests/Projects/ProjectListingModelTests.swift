import Foundation
import StorageKit
import Testing

@testable import MyMole

/// The Projects pane on a search folder that can't be read.
@MainActor
@Suite struct ProjectListingModelTests {
    @Test func projectedRowsUseTheMatchingFactsActivityHistoryAndPins() async throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let recent = ProjectFootprint(project: DevProject(path: "/sample/Recent", markers: [".git"]), items: [])
        let older = ProjectFootprint(project: DevProject(path: "/sample/Older", markers: [".git"]), items: [], measured: false)
        let facts = [
            recent.id: ProjectsModel.ProjectFacts(bytes: 4_000_000, removableBytes: 120, lastActivity: now),
            older.id: ProjectsModel.ProjectFacts(bytes: 0, removableBytes: 0, lastActivity: now.addingTimeInterval(-400 * 86_400)),
        ]
        let history = [recent.id: [
            ProjectStore.Sample(date: now.addingTimeInterval(-3 * 86_400), bytes: 1_000_000),
            ProjectStore.Sample(date: now, bytes: 4_000_000),
        ]]
        let rows = await Task.detached {
            ProjectRows.make([recent, older], facts: facts, history: history, pinned: [recent.id],
                             query: "recent", active: .week, now: now)
        }.value
        let row = try #require(rows.first)
        #expect(rows.count == 1 && row.id == recent.id && row.pinned)
        #expect(row.freeable == 120 && row.size == 4_000_000 && row.change == 3_000_000)
        #expect(row.badge != nil && row.changeHelp != nil)
        let inactive = ProjectRows.make([recent, older], facts: facts, history: history, pinned: [],
                                        query: "", active: .olderYear, now: now)
        #expect(inactive.count == 1 && inactive.first?.id == older.id)
        #expect(inactive.first?.size == nil && inactive.first?.badge == nil)
        let none = ProjectRows.make([recent, older], facts: facts, history: [:], pinned: [],
                                    query: "older", active: .week, now: now)
        #expect(none.isEmpty)
    }

    @Test func anUnreadableRootShowsAsIncompleteNotAsNoProjects() async throws {
        let box = FileManager.default.temporaryDirectory.appending(path: "projects-model-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: box) }
        let root = box.appending(path: "roots")
        let project = root.appending(path: "web")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: project.appending(path: "package.json"))
        let store = box.appending(path: "store")
        let defaults = testDefaults(in: store)
        defaults.set([root.path], forKey: "projects.roots")

        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: root.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path) }
        let model = ProjectsModel(
            base: store, defaults: defaults, logURL: box.appending(path: "history.json"), keepList: box.appending(path: "keep.json"))
        await model.restoreJob?.value
        model.scan()
        await model.scanJob?.value
        while model.scanning { try await Task.sleep(for: .milliseconds(5)) }
        #expect(model.footprints.isEmpty)
        // The model also looks in the real home folder, which the test
        // sandbox closes, so other places may be listed beside the root.
        #expect(model.incomplete && model.unreadablePlaces.contains(root.path))
    }
}
