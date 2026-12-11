import Foundation
import StorageKit
import Testing

@testable import MyMole
@testable import StorageCore

/// What stays selected after a refresh is found folder by folder, and
/// answers as asking for each path on its own does.
@Suite struct DiskMapSelectionCarryTests {
    private func tree() -> Folder {
        let root = Folder(name: "map", parent: nil, rootPath: "/synthetic/map")
        for name in ["Projects", "Music", "Empty"] {
            let folder = Folder(name: name, parent: root)
            folder.listedFiles = (0..<4).map { FileItem(name: "file\($0).bin", size: 2_000_000, modified: .distantPast, kind: .other) }
            for inner in ["App", "Web"] where name != "Empty" {
                let sub = Folder(name: inner, parent: folder)
                sub.listedFiles = [FileItem(name: "main.bin", size: 1_000_000, modified: .distantPast, kind: .other)]
                folder.subfolders.append(sub)
            }
            root.subfolders.append(folder)
        }
        root.listedFiles = [FileItem(name: "top.bin", size: 3_000_000, modified: .distantPast, kind: .other)]
        root.finish()
        return root
    }

    @Test func theSelectionCarriedOverEqualsAskingForEachPath() throws {
        let root = tree()
        let base = "/synthetic/map"
        var paths: Set<String> = [base, "/synthetic", "/", "/synthetic/other", base + "/top.bin", base + "/missing.bin",
                                  base + "/Projects/App/main.bin", base + "/Projects/App/gone.bin", base + "/Gone/file0.bin",
                                  base + "/Empty/App", base + "/Music/Web", base + "/Music/Web/missing"]
        for name in ["Projects", "Music", "Empty"] {
            paths.insert(base + "/" + name)
            for i in 0..<6 { paths.insert(base + "/\(name)/file\(i).bin") }
        }
        let expected = paths.filter { StorageModel.holds(root, $0) }
        #expect(StorageModel.held(paths, in: root) == expected)
        #expect(expected.contains(base + "/Projects/App/main.bin") && !expected.contains(base + "/Projects/file5.bin"))
        // Asked of a folder inside the map, as when the open folder is kept.
        let projects = try #require(root.find(path: base + "/Projects"))
        #expect(StorageModel.held(paths, in: projects) == paths.filter { StorageModel.holds(projects, $0) })
        #expect(StorageModel.held([], in: root).isEmpty)
    }
}

/// The total of what's chosen is kept for the choice as it is, and choosing
/// more keeps only the outermost items, as `Trasher.outermost` would.
@MainActor @Suite struct DiskMapChosenTotalTests {
    private func item(_ path: String, _ size: Int64, folder: Bool = true) -> Marked {
        Marked(path: path, name: (path as NSString).lastPathComponent, size: size, isFolder: folder)
    }

    @Test func choosingMoreKeepsTheOutermostAndTheirTotal() {
        let model = StorageModel()
        let names = ["/s/a", "/s/a/b", "/s/a/b/c", "/s/a/d", "/s/e", "/s/e/f", "/s/g", "/s/ab", "/s/ab/x", "/s/a/b/c/z.bin"]
        var generator = SystemRandomNumberGenerator()
        var reference: [String: Marked] = [:]
        for round in 0..<40 {
            let batch = (0..<Int.random(in: 0...4, using: &generator)).map { i -> Marked in
                let path = names.randomElement(using: &generator)!
                return item(path, Int64(round * 10 + i + 1), folder: !path.hasSuffix(".bin"))
            }
            model.mark(batch)
            for m in batch { reference[m.path] = m }
            let outer = Set(Trasher.outermost(reference.keys))
            reference = reference.filter { outer.contains($0.key) }
            #expect(model.marked == reference, "round \(round)")
            #expect(model.markedBytes == reference.values.reduce(0) { $0 + $1.size })
            if round % 7 == 6 {
                let gone = Array(reference.keys.prefix(1))
                model.unmark(gone)
                for g in gone { reference[g] = nil }
                #expect(model.markedBytes == reference.values.reduce(0) { $0 + $1.size })
            }
        }
    }

    /// Many folders chosen at once, as Select All in a wide folder does.
    @Test func choosingAWholeFolderReplacesWhatWasChosenInside() {
        let model = StorageModel()
        model.mark((0..<40).map { item("/s/wide/f\($0)/inner", 1) })
        model.mark((0..<40).map { item("/s/wide/f\($0)", 10) } + [item("/s/other", 5)])
        #expect(model.marked.count == 41 && model.markedBytes == 405)
        model.mark([item("/s/wide", 1_000)])
        #expect(Set(model.marked.keys) == ["/s/wide", "/s/other"] && model.markedBytes == 1_005)
        // Set from outside `mark`, the total follows.
        model.marked = ["/s/x": item("/s/x", 7), "/s/x/y": item("/s/x/y", 3)]
        #expect(model.markedBytes == 7)
        model.mark([item("/s/x/y/z", 1)])
        #expect(Set(model.marked.keys) == ["/s/x"] && model.markedBytes == 7)
    }
}
