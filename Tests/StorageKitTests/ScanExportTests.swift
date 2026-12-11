import Foundation
import Testing

import StorageKit
@testable import StorageCore

@Suite struct ScanExportTests {
    @Test func aSavedScanOpensToTheSameTotals() throws {
        let box = try Sandbox()
        try box.file("Movies/film.mov", bytes: 3_000_000)
        try box.file("Movies/notes.txt", bytes: 500)
        try box.file("Code/a/b/c.bin", bytes: 1_200_000)
        let root = StorageScanner.scan(path: box.path, workers: 2).root
        let opened = try ScanExport.read(ScanExport(of: root).data()).tree()
        #expect(opened.path == root.path && opened.size == root.size && opened.fileCount == root.fileCount)
        #expect(opened.find(path: box.path + "/Movies")?.listedFiles.map(\.name) == ["film.mov"])
        #expect(opened.find(path: box.path + "/Code/a/b")?.size == root.find(path: box.path + "/Code/a/b")?.size)
    }

    @Test func anythingElseIsRefused() throws {
        #expect(throws: ScanExport.Failure.notAScan) { try ScanExport.read(Data("{}".utf8)) }
        #expect(throws: ScanExport.Failure.notAScan) { try ScanExport.read(Data("not json".utf8)) }
        let newer = #"{"format":"mymole-scan","version":99,"rootPath":"/synthetic","date":"2026-11-07T00:00:00Z","truncated":false,"items":[{"n":"synthetic","p":-1,"s":1,"m":0,"k":7,"c":0,"b":0}]}"#
        #expect(throws: ScanExport.Failure.newerVersion) { try ScanExport.read(Data(newer.utf8)) }
        // An item that names a later or missing folder, or a path in its name.
        let loop = #"{"format":"mymole-scan","version":1,"rootPath":"/synthetic","date":"2026-11-07T00:00:00Z","truncated":false,"items":[{"n":"synthetic","p":-1,"s":1,"m":0,"k":7,"c":0,"b":0},{"n":"x","p":5,"s":1,"m":0,"k":7}]}"#
        #expect(throws: ScanExport.Failure.damaged) { try ScanExport.read(Data(loop.utf8)) }
        let slash = #"{"format":"mymole-scan","version":1,"rootPath":"/synthetic","date":"2026-11-07T00:00:00Z","truncated":false,"items":[{"n":"synthetic","p":-1,"s":1,"m":0,"k":7,"c":0,"b":0},{"n":"../etc","p":0,"s":1,"m":0,"k":7}]}"#
        #expect(throws: ScanExport.Failure.damaged) { try ScanExport.read(Data(slash.utf8)) }
        // Sizes or counts whose totals can't be held.
        let head = #"{"format":"mymole-scan","version":1,"rootPath":"/synthetic","date":"2026-11-07T00:00:00Z","truncated":false,"items":[{"n":"synthetic","p":-1,"s":1,"m":0,"k":7,"c":0,"b":0},"#
        for rest in [
            #"{"n":"a","p":0,"s":9223372036854775807,"m":0,"k":7},{"n":"b","p":0,"s":1,"m":0,"k":7}]}"#,
            #"{"n":"a","p":0,"s":1,"m":0,"k":7,"c":0,"b":9223372036854775807}]}"#,
            #"{"n":"a","p":0,"s":0,"m":0,"k":7,"c":9223372036854775807,"b":0}]}"#,
            #"{"n":"a","p":0,"s":0,"m":0,"k":7,"c":0,"b":-1}]}"#,
        ] {
            #expect(throws: ScanExport.Failure.damaged) { _ = try ScanExport.read(Data((head + rest).utf8)).tree() }
        }
    }

    /// A saved scan of one chain of folders `levels` deep below its root.
    private func chain(_ levels: Int) -> Data {
        var items = [#"{"n":"synthetic","p":-1,"s":0,"m":0,"k":7,"c":0,"b":0}"#]
        for i in 0..<levels { items.append(#"{"n":"d","p":\#(i),"s":0,"m":0,"k":7,"c":0,"b":0}"#) }
        let head = #"{"format":"mymole-scan","version":1,"rootPath":"/synthetic","date":"2026-11-07T00:00:00Z","truncated":false,"items":["#
        return Data((head + items.joined(separator: ",") + "]}").utf8)
    }

    @Test func foldersDeeperThanAnyRealScanAreRefused() {
        #expect(throws: ScanExport.Failure.damaged) { try ScanExport.read(chain(ScanExport.depthLimit + 1)) }
    }

    @Test func foldersAsDeepAsTheLimitOpen() throws {
        let root = try ScanExport.read(chain(ScanExport.depthLimit)).tree()
        var deepest = root
        while let next = deepest.subfolders.first { deepest = next }
        #expect(deepest.path == "/synthetic" + String(repeating: "/d", count: ScanExport.depthLimit))
        let report = ScanReport(root: root, options: .init(depth: nil, files: nil, paths: .full, hidden: true), home: nil)
        #expect(report.folders.count == ScanExport.depthLimit)
        #expect(report.folders.last?.path == deepest.path && report.folders.last?.level == ScanExport.depthLimit)
    }
}
