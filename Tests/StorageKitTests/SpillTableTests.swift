import Foundation
import Testing

import StorageKit
@testable import StorageCore

@Suite struct SpillTableTests {
    private func rows(_ n: Int) -> [SpillTable.Row] {
        (0..<n).map { i in
            SpillTable.Row(path: "/synthetic/folder-\(i % 7)/file-\(i).bin", size: Int64((i * 7_919) % 100_003),
                           modified: Date(timeIntervalSinceReferenceDate: Double(i)), kind: FileKind.allCases[i % FileKind.allCases.count])
        }
    }

    @Test func rowsReadBackExactlyAsWritten() throws {
        let box = try Sandbox()
        let input = rows(3_000)
        let table = try SpillTable(writing: input, in: box.url)
        #expect(table.count == 3_000)
        for i in [0, 1, 1_023, 1_024, 2_999] { #expect(table.row(at: i) == input[i]) }
        #expect(table.row(at: -1) == nil && table.row(at: 3_000) == nil)
        #expect(table.diskBytes > 0)
    }

    @Test func orderAndFilterMatchTheSameWorkInMemory() throws {
        let box = try Sandbox()
        let input = rows(5_000)
        let table = try SpillTable(writing: input, in: box.url)
        let bySize = try #require(table.ordered(by: .size, ascending: false))
        #expect(bySize.map { input[Int($0)].size } == input.map(\.size).sorted(by: >))
        let byName = try #require(table.ordered(by: .name, ascending: true))
        #expect(byName.count == input.count)
        let names = byName.map { input[Int($0)].name }
        #expect(zip(names, names.dropFirst()).allSatisfy { $0.localizedStandardCompare($1) != .orderedDescending })
        let filtered = try #require(table.ordered(by: .size, ascending: true, query: "FOLDER-3", keep: { $0.size > 100 }))
        let expected = input.indices.filter { input[$0].path.contains("folder-3") && input[$0].size > 100 }
        #expect(Set(filtered.map(Int.init)) == Set(expected))
    }

    @Test func orderingFindsVisibleSelectionsWithoutRereadingPages() throws {
        let box = try Sandbox()
        let input = rows(12_000)
        let table = try SpillTable(writing: input, in: box.url)
        let chosen = Set(input.enumerated().filter { $0.offset.isMultiple(of: 3) }.map { $0.element.path })
        let result = try #require(table.ordering(by: .size, ascending: false, selected: chosen, keep: { $0.size > 30_000 }))
        let expected = input.filter { $0.size > 30_000 }.sorted { $0.size > $1.size }
        #expect(result.order.map { input[Int($0)] } == expected)
        #expect(result.paths == input.filter { $0.size > 30_000 && chosen.contains($0.path) }.map(\.path))
        #expect(result.selection == IndexSet(expected.indices.filter { chosen.contains(expected[$0].path) }))
        #expect(table.hotPages == 0)
        var calls = 0
        let pages = (input.count + SpillTable.pageRows - 1) / SpillTable.pageRows
        let stopped = table.ordered(by: .size, ascending: false, stop: { calls += 1; return calls > pages + 1 })
        #expect(stopped == nil)
        table.remove()
        #expect(table.ordered(by: .size, ascending: false) == nil)
    }

    @Test(arguments: ["strings", "records"]) func validLookingSubstitutionsCannotRedirectAChoice(file: String) throws {
        let box = try Sandbox()
        let table = try SpillTable(writing: rows(600), in: box.url)
        let handle = try FileHandle(forWritingTo: table.folder.appending(path: file))
        defer { try? handle.close() }
        try handle.seek(toOffset: file == "strings" ? 1 : 29)
        try handle.write(contentsOf: Data([file == "strings" ? 97 : 1]))
        #expect(table.row(at: 0) == nil)
        #expect(table.ordered(by: .name, ascending: true) == nil)
        #expect(!table.visitRows([511, 0], stop: { false }) { _ in Issue.record("Damaged page was read") })
        #expect(table.row(at: 511) != nil)
    }

    @Test func onlyAFewPagesStayInMemory() throws {
        let box = try Sandbox()
        let table = try SpillTable(writing: rows(20_000), in: box.url, hotBytes: 2 * SpillTable.pageRows * 160)
        for i in stride(from: 0, to: 20_000, by: 500) { _ = table.row(at: i) }
        #expect(table.hotPages <= 2)
        // Ordering reads every page without keeping them.
        _ = table.ordered(by: .size, ascending: true)
        #expect(table.hotPages <= 2)
    }

    @Test func aStoppedWriteLeavesNothingBehind() throws {
        let box = try Sandbox()
        #expect(throws: SpillTable.Failure.self) { _ = try SpillTable(writing: rows(5_000), in: box.url, stop: { true }) }
        #expect(((try? FileManager.default.contentsOfDirectory(atPath: box.path)) ?? []).isEmpty)
    }

    @Test func aWriteThatCantStartThrows() throws {
        let box = try Sandbox()
        // The place to write is a file, not a folder.
        try box.file("blocked", bytes: 10)
        #expect(throws: SpillTable.Failure.self) { _ = try SpillTable(writing: rows(10), in: box.url.appending(path: "blocked")) }
    }

    @Test func aDamagedOrRemovedTableReadsAsNothingNeverAsWrongRows() throws {
        let box = try Sandbox()
        let table = try SpillTable(writing: rows(3_000), in: box.url, hotBytes: 1)
        let records = table.folder.appending(path: "records")
        try FileHandle(forWritingTo: records).truncate(atOffset: 100)
        #expect(table.row(at: 2_000) == nil)
        #expect(table.ordered(by: .size, ascending: true) == nil)
        table.remove()
        #expect(!FileManager.default.fileExists(atPath: table.folder.path))
        #expect(table.row(at: 0) == nil)
    }

    @Test func invalidPathOffsetsAreRejectedBeforeReadingText() throws {
        let box = try Sandbox()
        let table = try SpillTable(writing: rows(1), in: box.url)
        let handle = try FileHandle(forWritingTo: table.folder.appending(path: "records"))
        defer { try? handle.close() }
        try handle.seek(toOffset: 16)
        try handle.write(contentsOf: Data(repeating: 0xff, count: 8))
        #expect(table.row(at: 0) == nil)
    }

    @Test func aTableNobodyHoldsTakesItsFilesWithIt() throws {
        let box = try Sandbox()
        var table: SpillTable? = try SpillTable(writing: rows(10), in: box.url)
        let folder = try #require(table?.folder)
        #expect(FileManager.default.fileExists(atPath: folder.path))
        #expect(SpillTable.bytes(in: box.url) > 0)
        table = nil
        #expect(!FileManager.default.fileExists(atPath: folder.path))
        #expect(SpillTable.bytes(in: box.url) == 0)
    }

    @Test func automaticCleanupPreservesTablesWhileTheyAreWrittenAndInUse() throws {
        let box = try Sandbox()
        let input = rows(1)
        let table = try SpillTable(writing: input, in: box.url, stop: {
            SpillTable.removeAbandoned(in: box.url)
            return false
        })
        let foreign = UUID().uuidString, abandoned = UUID().uuidString, legacy = UUID().uuidString
        for id in [foreign, abandoned, legacy] { try box.file("\(id)/records", bytes: 32) }
        for id in [foreign, abandoned] { try box.file("\(id)/owner-v1", bytes: 0) }
        let owner = try FileHandle(forReadingFrom: box.url.appending(path: "\(foreign)/owner-v1"))
        try #require(flock(owner.fileDescriptor, LOCK_EX | LOCK_NB) == 0)
        defer { try? owner.close() }

        SpillTable.removeAbandoned(in: box.url)
        #expect(table.row(at: 0) == input.first)
        #expect(FileManager.default.fileExists(atPath: table.folder.path))
        #expect(FileManager.default.fileExists(atPath: box.path + "/\(foreign)/records"))
        #expect(FileManager.default.fileExists(atPath: box.path + "/\(legacy)/records"))
        #expect(!FileManager.default.fileExists(atPath: box.path + "/\(abandoned)"))

        SpillTable.removeLiveTables(in: box.url)
        #expect(!FileManager.default.fileExists(atPath: table.folder.path))
        #expect(table.row(at: 0) == nil)
        #expect(FileManager.default.fileExists(atPath: box.path + "/\(foreign)/records"))
        try #require(flock(owner.fileDescriptor, LOCK_UN) == 0)
        SpillTable.removeAbandoned(in: box.url)
        #expect(!FileManager.default.fileExists(atPath: box.path + "/\(foreign)"))
    }

    @Test func explicitlyClearingTheCacheRemovesOnlyTables() throws {
        let box = try Sandbox()
        let table = try SpillTable(writing: rows(10), in: box.url)
        defer { withExtendedLifetime(table) {} }
        try box.file("notes/kept.txt", bytes: 10)
        let unrelated = UUID().uuidString
        try box.file("\(unrelated)/records/kept.txt", bytes: 10)
        SpillTable.removeAll(in: box.url)
        #expect(!FileManager.default.fileExists(atPath: table.folder.path))
        #expect(FileManager.default.fileExists(atPath: box.path + "/notes/kept.txt"), "Not a table: stays")
        #expect(FileManager.default.fileExists(atPath: box.path + "/\(unrelated)/records/kept.txt"))
        // A UUID folder holding something other than a table's files stays too.
        #expect(((try? FileManager.default.contentsOfDirectory(atPath: box.path)) ?? []).count == 2)
    }
}
