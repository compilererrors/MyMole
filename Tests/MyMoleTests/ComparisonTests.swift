import Foundation
import StorageKit
import Testing

@testable import MyMole

@MainActor @Suite struct ComparisonTests {
    let mib: Int64 = 1_048_576

    func scan(_ total: Int64, docs: Int64, incomplete: Bool = false, day: Double = 0) -> Snapshot {
        Snapshot(
            rootPath: "/Users/synthetic", date: Date(timeIntervalSince1970: 86_400 * day),
            sizes: ["": total * mib, "Documents": docs * mib], incomplete: incomplete)
    }

    @Test func twoCompleteScansHaveATotal() {
        let r = StorageModel.comparison(scan(900, docs: 100), scan(1_000, docs: 200, day: 1))
        #expect(r.delta == 100 * mib && r.problem == nil)
        #expect(r.changes.map(\.path) == ["Documents"])
    }

    @Test func preparingRowsOffMainPreservesCountsAndScopesMenusToVisibleChanges() async {
        let changes = StorageModel.comparison(scan(900, docs: 100), scan(1_000, docs: 200, day: 1)).changes
        let visible = await Task.detached {
            ChangesView.listed(changes, root: "/Sample", filter: .grew, showFiles: false)
        }.value
        #expect(visible.table.rows.map(\.id) == ["/Sample/Documents"])
        #expect(visible.table.byPath["/Sample/Documents"] == changes.first)
        let hidden = ChangesView.listed(changes, root: "/", filter: .shrank, showFiles: true)
        #expect(hidden.counts == visible.counts && hidden.counts[.grew] == 1)
        #expect(hidden.table.rows.isEmpty && hidden.table.byPath.isEmpty)
    }

    @Test func visibleChangesExplainBothSizesAndRetainCustomHelp() throws {
        for (old, new) in [(0, 100), (100, 0), (100, 250), (250, 100)] {
            let from = Int64(old), to = Int64(new)
            let changes = StorageModel.comparison(scan(900, docs: from), scan(1_000, docs: to, day: 1)).changes
            let result = ChangesView.listed(changes, root: "/", filter: .all, showFiles: true)
            var row = try #require(result.table.rows.first)
            #expect(row.changeHelp == "\(ByteSize.format(from * mib)) → \(ByteSize.format(to * mib))")
            #expect(row.id == "/Documents" && row.location == "/")
            row.changeHelp = "Custom"
            #expect(row.changeHelp == "Custom")
        }
    }

    @Test func anIncompleteScanLeavesTheTotalUnknown() {
        // Complete 900 MiB, then a partial 500 MiB: not a 400 MiB drop.
        let shrink = StorageModel.comparison(scan(900, docs: 400), scan(500, docs: 100, incomplete: true, day: 1))
        #expect(shrink.delta == nil && shrink.problem?.contains("newer scan") == true)
        #expect(shrink.changes.allSatisfy { $0.kind != .shrank && $0.kind != .vanished })
        let grow = StorageModel.comparison(scan(500, docs: 100, incomplete: true), scan(900, docs: 400, day: 1))
        #expect(grow.delta == nil && grow.problem?.contains("older scan") == true)
    }

    @Test func anUnreadableScanIsNotAComparisonToNothing() {
        let r = StorageModel.comparison(nil, scan(900, docs: 100))
        #expect(r.delta == nil && r.changes.isEmpty && r.problem?.contains("couldn't be read") == true)
    }
}
