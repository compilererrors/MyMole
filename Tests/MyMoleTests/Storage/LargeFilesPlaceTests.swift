import Foundation
import StorageKit
import Testing

@testable import MyMole

/// Large Files by place: a folder and everything below it, nothing beside it.
@Suite struct LargeFilesPlaceTests {
    private func file(in folder: String) -> LargeFile {
        LargeFile(path: folder + "/a.zip", name: "a.zip", folder: folder, size: 1, modified: .now, kind: .archives)
    }

    @Test func aPlaceHoldsItsFolderAndWhatsInside() {
        let home = "/Users/synthetic"
        let downloads = home + "/Downloads"
        #expect(LargeFilesView.Place.downloads.contains(file(in: downloads), home: home))
        #expect(LargeFilesView.Place.downloads.contains(file(in: downloads + "/old/zips"), home: home))
        // A folder that only starts with the same name isn't in it.
        #expect(!LargeFilesView.Place.downloads.contains(file(in: downloads + " Backup"), home: home))
        #expect(!LargeFilesView.Place.desktop.contains(file(in: downloads), home: home))
        #expect(LargeFilesView.Place.anywhere.contains(file(in: "/Volumes/External"), home: home))
    }

    /// The list is prepared once: a row and a look-up per file, in the
    /// files' order, with the size of them all, so the view builds nothing
    /// per file when a row is selected or ticked.
    @MainActor @Test func theListIsPreparedWithItsRowsLookUpAndTotals() {
        var files: [LargeFile] = []
        for i in 0..<3_000 {
            let folder = "/Volumes/Synthetic/folder-\(i % 7)"
            let kind: FileKind = i % 2 == 0 ? .media : .archives
            files.append(LargeFile(path: folder + "/file-\(i).bin", name: "file-\(i).bin", folder: folder, size: Int64(1_000_000 + i),
                                   modified: Date(timeIntervalSince1970: Double(i)), kind: kind))
        }
        let looks = LargeFilesView.looks()
        let listed = LargeFilesView.listed(files, looks: looks)
        #expect(listed.files == files)
        #expect(listed.rows.count == files.count && listed.index.count == files.count)
        let ids: [String] = listed.rows.map { $0.id }
        let paths: [String] = files.map { $0.path }
        #expect(ids == paths)
        let bytes: Int64 = files.reduce(0) { $0 + $1.size }
        #expect(listed.bytes == bytes)
        #expect(listed.frees == nil)
        let row = listed.rows[1_234]
        #expect(row.name == "file-1234.bin")
        #expect(row.size == 1_001_234)
        #expect(row.location == "/Volumes/Synthetic/folder-2")
        #expect(row.kind == FileKind.media.title)
        #expect(row.symbol == FileKind.media.symbol)
        #expect(row.tint == looks[.media]?.tint)
        #expect(listed.file(files[2_999].path) == files[2_999])
        #expect(listed.file("/Volumes/Synthetic/absent.bin") == nil)
        #expect(FileKind.allCases.allSatisfy { looks[$0] != nil })
        // The same path twice: the first answers for it, as the table shows it.
        let twice = LargeFilesView.listed([files[0], files[0]], looks: looks)
        #expect(twice.rows.count == 2)
        #expect(twice.index[files[0].path] == 0)
        #expect(LargeFilesView.listed([], looks: looks).rows.isEmpty)
    }
}
