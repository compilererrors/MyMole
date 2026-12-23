import MyMoleDesign
import AppKit
import SwiftUI
import Testing

@testable import MyMole

@MainActor
@Suite struct FileTableSortTests {
    @Test func aDeferredBadgeTintCanBeReplacedAndReset() {
        var row = FileRow(id: "/synthetic/kept", name: "Kept", badgeTint: .systemOrange)
        #expect(row.badgeTint == .systemOrange)
        row.useSecondaryBadgeTint()
        #expect(row.badgeTint == .secondaryLabelColor)
        row.badgeTint = .systemBlue
        #expect(row.badgeTint == .systemBlue)
        row.badgeTint = nil
        #expect(row.badgeTint == nil)
    }

    /// Sorting by a value, then each run of equal values by name, gives the
    /// order of one sort with the name as tie-break: pinned rows first,
    /// whatever the direction.
    @Test func equalValuesAreOrderedByNameAsOneSortWouldOrderThem() {
        var generator = SplitMix(seed: 7)
        let rows: [FileRow] = (0..<2_000).map { i in
            var r = FileRow(id: "/synthetic/\(i)", name: "Item \(generator.next() % 300)", size: Int64(generator.next() % 40))
            r.modified = Date(timeIntervalSinceReferenceDate: Double(generator.next() % 25))
            r.pinned = generator.next() % 50 == 0
            return r
        }
        func reference<T: Comparable>(_ key: (FileRow) -> T, ascending: Bool) -> [String] {
            rows.sorted { a, b in
                if a.pinned != b.pinned { return a.pinned }
                let (x, y) = (key(a), key(b))
                if x == y { return a.name.localizedStandardCompare(b.name) == .orderedAscending }
                return ascending ? x < y : x > y
            }.map(\.name)
        }
        for ascending in [true, false] {
            // Rows with the same value and the same name may come in either order; their names may not.
            #expect(FileTable.sorted(rows, by: .size, ascending: ascending).map(\.name) == reference({ $0.size ?? -1 }, ascending: ascending))
            #expect(FileTable.sorted(rows, by: .modified, ascending: ascending).map(\.name) == reference({ $0.modified ?? .distantPast }, ascending: ascending))
        }
    }

    @Test func pinsStayFirstInBothSortDirectionsWithoutChangingEligibility() {
        var pinned = FileRow(id: "/synthetic/Pinned", name: "Zeta", size: 1)
        pinned.pinned = true
        pinned.canChoose = false
        let ordinary = FileRow(id: "/synthetic/Ordinary", name: "Alpha", size: 10_000)
        for column in [FileColumn.name, .size] {
            for ascending in [true, false] {
                let sorted = FileTable.sorted([ordinary, pinned], by: column, ascending: ascending)
                #expect(sorted.first?.id == pinned.id)
                #expect(sorted.first?.canChoose == false)
            }
        }
    }
    private func fixture(selection: Binding<Set<String>> = .constant([])) -> (FileTable.Coordinator, FileTableView) {
        let view = FileTable(rows: [], columns: [.name, .size], autosave: "synthetic.sort", selection: selection)
        let coordinator = view.makeCoordinator()
        let table = FileTableView()
        table.sortDescriptors = [NSSortDescriptor(key: "size", ascending: false)]
        table.dataSource = coordinator
        coordinator.table = table
        return (coordinator, table)
    }

    private func rows(_ prefix: String, count: Int = 20_000) -> [FileRow] {
        (0..<count).map { FileRow(id: "/synthetic/\(prefix)/\($0)", name: "file-\($0)", size: Int64($0)) }
    }

    @Test func anOrderPreparedBeforeMountingHasNoSelectionOrMarks() async throws {
        let input = rows("prewarmed", count: 2_000)
        let cache = await Task.detached {
            FileTable.SortCache(rows: input, column: .size, ascending: false)
        }.value
        let (first, table) = fixture()
        first.parent.sortCache = cache
        first.load(input, marks: [input[0].id], selection: [input[1].id])
        #expect(first.sortJob == nil && table.numberOfRows == input.count)
        #expect(first.shown.first?.id == input.last?.id)
        let (second, other) = fixture()
        second.parent.sortCache = cache
        second.load(input, marks: [], selection: [])
        #expect(other.selectedRowIndexes.isEmpty && second.sortJob == nil)
        var checked = Set<String>()
        second.parent.onSetMarks = { ids, _ in checked = Set(ids) }
        second.setListedMarks(true)
        #expect(checked == Set(input.map(\.id)))
    }

    @Test func returningToATableReusesOnlyItsExactInputAndOrder() async throws {
        let cache = FileTable.SortCache()
        let input = rows("original", count: 1_000)
        let (first, original) = fixture()
        first.parent.sortCache = cache
        first.load(input, marks: [], selection: [])
        await first.sortJob?.value
        #expect(original.numberOfRows == input.count)

        let (second, warm) = fixture()
        second.parent.sortCache = cache
        second.load(input, marks: [], selection: [])
        #expect(second.sortJob == nil && warm.numberOfRows == input.count)
        #expect(second.shown.first?.id == input.last?.id)
        var picked = [String]()
        second.parent.onSetMarks = { ids, _ in picked = ids }
        second.setListedMarks(true)
        #expect(Set(picked) == Set(input.map(\.id)))

        let (third, differentSort) = fixture()
        third.parent.sortCache = cache
        differentSort.sortDescriptors = [NSSortDescriptor(key: "size", ascending: true)]
        third.load(input, marks: [], selection: [])
        #expect(third.sortJob != nil)
        await third.sortJob?.value
        #expect(third.shown.first?.id == input.first?.id)

        var changed = input
        changed[0].canChoose = false
        let (fourth, replacement) = fixture()
        replacement.sortDescriptors = differentSort.sortDescriptors
        fourth.parent.sortCache = cache
        fourth.parent.onSetMarks = { ids, _ in picked = ids }
        fourth.load(changed, marks: [], selection: [])
        #expect(fourth.sortJob != nil)
        await fourth.sortJob?.value
        fourth.setListedMarks(true)
        #expect(picked.count == input.count - 1 && !picked.contains(changed[0].id))
    }

    @Test func largeSortKeepsEarlierRowsUsableAndRestoresSelection() async throws {
        let large = rows("large")
        var selected: Set<String> = [large[123].id]
        let (coordinator, table) = fixture(selection: Binding(get: { selected }, set: { selected = $0 }))
        let earlier = rows("earlier", count: 1)
        coordinator.load(earlier, marks: nil, selection: selected)
        coordinator.load(large, marks: nil, selection: selected)
        #expect(coordinator.shown == earlier)
        let job = try #require(coordinator.sortJob)
        await job.value
        #expect(coordinator.shown.map(\.size) == large.reversed().map(\.size))
        #expect(table.selectedRowIndexes == IndexSet(integer: large.count - 1 - 123))
        #expect(selected == [large[123].id])
        #expect(coordinator.sortJob == nil)
    }

    @Test func newerLargeResultWinsOverASortInFlight() async throws {
        let (coordinator, table) = fixture()
        coordinator.load(rows("old"), marks: nil, selection: [])
        _ = try #require(coordinator.sortJob)
        await Task.yield()
        let newest = rows("new")
        coordinator.load(newest, marks: nil, selection: [])
        await coordinator.sortJob?.value
        #expect(coordinator.shown.map(\.id) == newest.reversed().map(\.id))
        #expect(table.numberOfRows == newest.count)
        #expect(coordinator.sortJob == nil)
    }

    @Test func anEmptyResultSupersedesPendingWorkImmediately() async throws {
        let (coordinator, table) = fixture()
        coordinator.load(rows("old"), marks: nil, selection: [])
        let job = try #require(coordinator.sortJob)
        coordinator.load([], marks: nil, selection: [])
        #expect(coordinator.shown.isEmpty)
        await job.value
        #expect(coordinator.shown.isEmpty && table.numberOfRows == 0)
    }

    @Test func previewFromAMenuTargetsItsOriginalIdentityAfterSortingAndRefusesADisappearedRow() {
        var selection = Set<String>()
        let (coordinator, table) = fixture(selection: Binding(get: { selection }, set: { selection = $0 }))
        let first = FileRow(id: "/synthetic/a", name: "A", size: 100)
        let second = FileRow(id: "/synthetic/b", name: "B", size: 200)
        coordinator.load([first, second], marks: [], selection: [])
        let original = coordinator.shown[0].id
        var changed = first
        changed.size = 300
        coordinator.load([changed, second], marks: [], selection: [])
        #expect(coordinator.selectForPreview([original]))
        #expect(selection == [original] && coordinator.shown[table.selectedRow].id == original)
        coordinator.load([changed], marks: [], selection: selection)
        #expect(!coordinator.selectForPreview([original]))
        #expect(coordinator.shown.count == 1)
    }

    @Test func bulkChoiceWaitsForTheCurrentFilteredPresentationAndNeverChecksStaleRows() async throws {
        let (coordinator, table) = fixture()
        var requested: [String] = []
        coordinator.parent.onSetMarks = { ids, _ in requested = ids }
        let earlier = rows("earlier", count: 1)
        coordinator.load(earlier, marks: [], selection: [])
        let newest = rows("newest")
        coordinator.load(newest, marks: [], selection: [])
        coordinator.setListedMarks(true)
        #expect(requested.isEmpty)
        await coordinator.sortJob?.value
        coordinator.setListedMarks(true)
        #expect(Set(requested) == Set(newest.map(\.id)))
        #expect(table.numberOfRows == newest.count)
    }

    @Test func dismantlingPreventsALateSortFromPublishing() async throws {
        let (coordinator, table) = fixture()
        let earlier = rows("earlier", count: 1)
        coordinator.load(earlier, marks: nil, selection: [])
        coordinator.load(rows("old"), marks: nil, selection: [])
        let job = try #require(coordinator.sortJob)
        coordinator.stopSorting()
        await job.value
        #expect(coordinator.shown == earlier && table.numberOfRows == 1)
    }

    @Test func unchangedRowsAndSelectionReuseThePreparedSnapshot() async throws {
        let input = rows("unchanged")
        let (coordinator, table) = fixture()
        coordinator.load(input, marks: [], selection: [])
        await coordinator.sortJob?.value
        for _ in 0..<20 {
            coordinator.load(input, marks: [input[10].id], selection: [input[15].id])
            #expect(coordinator.sortJob == nil)
        }
        #expect(table.selectedRowIndexes == IndexSet(integer: input.count - 1 - 15))
        #expect(coordinator.shown.first?.id == input.last?.id)
    }

    @Test func hiddenTableKeepsItsRowsAndResumesWithOnlyTheLatestResult() async throws {
        let (coordinator, table) = fixture()
        let earlier = rows("earlier", count: 1)
        coordinator.load(earlier, marks: nil, selection: [])
        coordinator.setPresentationActive(false)
        coordinator.load(rows("intermediate"), marks: nil, selection: [])
        await coordinator.sortJob?.value
        let latest = rows("latest")
        coordinator.load(latest, marks: nil, selection: [])
        await coordinator.sortJob?.value
        #expect(coordinator.shown == earlier && table.numberOfRows == 1)
        coordinator.setPresentationActive(true)
        for _ in 0..<100 where coordinator.shown.count != latest.count { try await Task.sleep(for: .milliseconds(5)) }
        #expect(coordinator.shown.map(\.id) == latest.reversed().map(\.id))
        #expect(table.numberOfRows == latest.count)
    }
}

/// Off the main actor, which the suite above shares with every other
/// main-actor suite: in a build that isn't optimized these sorts take
/// seconds, and tests elsewhere would wait that long for their turn.
@Suite struct FileTableOrderTests {
    /// Enough rows for the threads: mixed names, folders and kinds come out
    /// as one sort with macOS's own comparison would order them.
    @Test func manyRowsAreOrderedByNameFolderAndKindAsOneSortWouldOrderThem() {
        var generator = SplitMix(seed: 11)
        let stems = ["IMG_", "Räkning ", "lib", "Ångström ", "é", "日本", "a", "A-"]
        let rows: [FileRow] = (0..<6_000).map { i in
            var r = FileRow(id: "/synthetic/\(i)", name: "\(stems[Int(generator.next() % 8)])\(generator.next() % 900).bin", size: 1,
                            kind: stems[Int(generator.next() % 5)], location: "/synthetic/\(stems[Int(generator.next() % 8)])\(generator.next() % 30)")
            r.pinned = generator.next() % 200 == 0
            return r
        }
        func reference(_ order: (FileRow, FileRow) -> ComparisonResult, ascending: Bool) -> [String] {
            rows.enumerated().sorted { x, y in
                let (a, b) = (x.element, y.element)
                if a.pinned != b.pinned { return a.pinned }
                let r = order(a, b)
                if r != .orderedSame { return r == (ascending ? .orderedAscending : .orderedDescending) }
                let names = a.name.localizedStandardCompare(b.name)
                return names == .orderedSame ? x.offset < y.offset : names == .orderedAscending
            }.map(\.element.id)
        }
        for ascending in [true, false] {
            #expect(FileTable.sorted(rows, by: .name, ascending: ascending).map(\.id)
                == reference({ $0.name.localizedStandardCompare($1.name) }, ascending: ascending))
            #expect(FileTable.sorted(rows, by: .location, ascending: ascending).map(\.id)
                == reference({ $0.location!.localizedStandardCompare($1.location!) }, ascending: ascending))
            #expect(FileTable.sorted(rows, by: .kind, ascending: ascending).map(\.id)
                == reference({ $0.kind! < $1.kind! ? .orderedAscending : $0.kind! == $1.kind! ? .orderedSame : .orderedDescending }, ascending: ascending))
        }
    }
}

/// A repeatable source of numbers for a test's rows.
private struct SplitMix {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
