import Foundation
import Testing

import StorageKit
@testable import StorageCore

@Suite struct FolderRefreshTests {
    private func child(_ name: String, parent: Folder, bytes: Int64, date: TimeInterval) -> Folder {
        let folder = Folder(name: name, parent: parent)
        folder.ownBytes[folder.inheritedKind ?? .other] = bytes
        folder.smallFileBytes = bytes
        folder.smallFileCount = 1
        folder.ownLatestChange = Date(timeIntervalSince1970: date)
        folder.latestChange = folder.ownLatestChange
        parent.subfolders.append(folder)
        return folder
    }

    @Test func replacingABranchRecomputesAncestorsAndSharesNoMutableNodes() throws {
        let root = Folder(name: "Map", parent: nil, rootPath: "/synthetic/map")
        let scope = child("Current", parent: root, bytes: 100, date: 300)
        let sibling = child("Other", parent: root, bytes: 20, date: 200)
        root.finish()
        let replacement = Folder(name: "Current", parent: nil, rootPath: scope.path)
        replacement.ownBytes[.other] = 30
        replacement.smallFileBytes = 30
        replacement.smallFileCount = 1
        replacement.ownLatestChange = Date(timeIntervalSince1970: 100)
        replacement.latestChange = replacement.ownLatestChange
        replacement.finish()
        let updated = try #require(root.replacingSubtree(at: scope.path, with: replacement))
        #expect(updated.size == 50 && updated.fileCount == 2)
        #expect(updated.latestChange == sibling.latestChange)
        #expect(updated.find(path: sibling.path) !== sibling)
        #expect(updated.find(path: scope.path) !== scope && updated.find(path: scope.path) !== replacement)
        #expect(updated.find(path: scope.path)?.parent === updated)
        root.remove(sibling)
        #expect(updated.size == 50 && updated.find(path: sibling.path) != nil)
    }

    @Test func replacingABranchRetainsInheritedClassificationAndSupportsCancellation() throws {
        let root = Folder(name: "Map", parent: nil, rootPath: "/synthetic/map")
        let cache = child("Caches", parent: root, bytes: 100, date: 1)
        _ = child("Sample", parent: cache, bytes: 20, date: 1)
        root.finish()
        let replacement = Folder(name: "Caches", parent: nil, rootPath: cache.path)
        _ = child("Sample", parent: replacement, bytes: 40, date: 2)
        replacement.finish()
        let updated = try #require(root.replacingSubtree(at: cache.path, with: replacement))
        #expect(updated.find(path: cache.path + "/Sample")?.inheritedKind == .caches)
        #expect(updated.totalBytes[.caches] == 40)
        #expect(root.replacingSubtree(at: cache.path, with: replacement, stop: { true }) == nil)
        #expect(root.size == 120)
    }

    /// Every folder of a map as one line, in an order of their own, so two
    /// maps can be compared whatever order equal-sized folders ended up in.
    private func described(_ root: Folder) -> [String] {
        var out: [String] = []
        var stack = [root]
        while let folder = stack.popLast() {
            out.append("\(folder.path) \(folder.size) \(folder.fileCount) \(folder.latestChange.timeIntervalSince1970) \(folder.isFinished)")
            stack.append(contentsOf: folder.subfolders)
        }
        return out.sorted()
    }

    private func largestFirst(_ root: Folder) -> Bool {
        var stack = [root]
        while let folder = stack.popLast() {
            guard zip(folder.subfolders, folder.subfolders.dropFirst()).allSatisfy({ $0.size >= $1.size }) else { return false }
            stack.append(contentsOf: folder.subfolders)
        }
        return true
    }

    private func map() -> Folder {
        let root = Folder(name: "Map", parent: nil, rootPath: "/synthetic/map")
        for i in 0..<12 {
            let top = child("top-\(i)", parent: root, bytes: Int64(100 + i), date: Double(i))
            for j in 0..<6 {
                let mid = child("mid-\(j)", parent: top, bytes: Int64(10 + j), date: Double(i * 10 + j))
                _ = child("leaf", parent: mid, bytes: Int64(1 + i + j), date: 1)
            }
        }
        root.finish()
        return root
    }

    private func fresh(_ name: String, at target: String, bytes: Int64, date: TimeInterval) -> Folder {
        let folder = Folder(name: (target as NSString).lastPathComponent, parent: nil, rootPath: target)
        _ = child(name, parent: folder, bytes: bytes, date: date)
        folder.finish()
        return folder
    }

    @Test func severalBranchesGoIntoOneCopyAndGiveWhatOneAfterAnotherGives() throws {
        let root = map()
        let before = described(root)
        let branches = [(0, 1), (0, 4), (3, 2), (7, 5), (11, 0)].map { i, j -> (target: String, replacement: Folder) in
            let target = root.path + "/top-\(i)/mid-\(j)"
            return (target, fresh("new-\(i)-\(j)", at: target, bytes: Int64(1_000 * (i + 1) + j), date: Double(900 + i)))
        }
        let together = try #require(root.replacingSubtrees(branches))
        var oneByOne = root
        for (target, replacement) in branches { oneByOne = try #require(oneByOne.replacingSubtree(at: target, with: replacement)) }
        #expect(described(together) == described(oneByOne))
        #expect(largestFirst(together))
        #expect(together.find(path: branches[2].target + "/new-3-2")?.size == 4_002)
        // An independent map: nothing of the earlier map or of a fresh branch is in it, and neither changed.
        #expect(together.find(path: branches[0].target) !== branches[0].replacement)
        #expect(together.find(path: root.path + "/top-5") !== root.find(path: root.path + "/top-5"))
        #expect(described(root) == before)
        #expect(branches.allSatisfy { $0.replacement.parent == nil })
    }

    @Test func aBranchInsideAnotherIsTakenInOrderAndAMissingOneGivesNothing() throws {
        let root = map()
        let outer = root.path + "/top-2"
        let inner = outer + "/kept"
        let outerFresh = fresh("kept", at: outer, bytes: 50, date: 400)
        let innerFresh = fresh("deep", at: inner, bytes: 70, date: 500)
        let together = try #require(root.replacingSubtrees([(outer, outerFresh), (inner, innerFresh)]))
        let oneByOne = try #require(root.replacingSubtree(at: outer, with: outerFresh)?.replacingSubtree(at: inner, with: innerFresh))
        #expect(described(together) == described(oneByOne))
        #expect(together.find(path: inner + "/deep")?.size == 70)
        // The inner one first: its folder isn't in the map yet.
        #expect(root.replacingSubtrees([(inner, innerFresh), (outer, outerFresh)]) == nil)
        #expect(root.replacingSubtrees([(outer, outerFresh), (root.path + "/gone", fresh("x", at: root.path + "/gone", bytes: 1, date: 1))]) == nil)
        #expect(root.replacingSubtrees([(outer, outerFresh), (root.path + "/top-9", fresh("y", at: root.path + "/top-9", bytes: 1, date: 1))], stop: { true }) == nil)
    }
}
