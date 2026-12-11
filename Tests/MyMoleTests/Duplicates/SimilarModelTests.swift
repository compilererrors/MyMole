import TestSupport
import CoreGraphics
import Foundation
import ImageIO
import StorageKit
import Synchronization
import Testing
import UniformTypeIdentifiers

@testable import MyMole
@testable import StorageDuplicates

/// Similar Photos on pictures the test draws in folders of its own.
@MainActor
@Suite struct SimilarModelTests {
    final class Box {
        let root = FileManager.default.temporaryDirectory.appending(path: "similar-\(UUID().uuidString)")
        var home: String { root.appending(path: "home").path }
        deinit { try? FileManager.default.removeItem(at: root) }

        func picture(_ rel: String, size: Int, type: UTType = .png) throws -> String {
            let url = URL(fileURLWithPath: home + "/" + rel)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let h = size * 3 / 4
            let ctx = try #require(CGContext(
                data: nil, width: size, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            for x in 0..<size {
                let v = Double(x) / Double(size)
                ctx.setFillColor(red: v, green: 1 - v, blue: 0.4, alpha: 1)
                ctx.fill(CGRect(x: x, y: 0, width: 1, height: h))
            }
            ctx.setFillColor(red: 0, green: 0, blue: 0, alpha: 1)
            ctx.fill(CGRect(x: size / 3, y: h / 2, width: size / 3, height: h / 4))
            let dest = try #require(CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil))
            CGImageDestinationAddImage(dest, try #require(ctx.makeImage()), nil)
            #expect(CGImageDestinationFinalize(dest))
            return url.path
        }
    }

    @Test func allButTheBestGoAndUndoPutsThemBack() async throws {
        let box = Box()
        let big = try box.picture("Pictures/big.png", size: 900)
        let small = try box.picture("Downloads/small.jpg", size: 300, type: .jpeg)
        let model = SimilarModel(
            home: box.home, roots: [box.home + "/Pictures", box.home + "/Downloads"], minimum: 1,
            logURL: box.root.appending(path: "history.json"), trash: testBin(box.root), cacheURL: box.root.appending(path: "prints.json"))
        model.jobs = TrashJobs()
        model.protections = UserProtections(root: box.root.appending(path: "lists"))
        model.scan()
        await model.scanJob?.value
        #expect(model.groups.count == 1 && model.chosen.isEmpty)

        // One always stays, by a tick or in one go.
        model.toggle(small)
        model.toggle(big)
        #expect(model.chosen == [small] && model.notice != nil)
        model.chosen = []
        model.chooseAllButBest()
        #expect(model.chosen == [small])

        model.chosen = [big]
        model.setListedCopies([big, small], checked: true)
        #expect(model.chosen == [small])
        model.setListedCopies([small], checked: false)
        #expect(model.chosen.isEmpty)
        model.chooseAllButBest()
        let before = try TreeFingerprint(box.home)

        #expect(model.chosenBytes == model.groups[0].images[1].bytes)
        model.trashChosen()
        await model.trashJob?.value
        #expect(model.chosenBytes == 0 && model.spareBytes == 0)
        try expectOnlyMoved([small], in: box.home, since: before)
        #expect(!FileManager.default.fileExists(atPath: small) && FileManager.default.fileExists(atPath: big))
        #expect(model.groups.isEmpty && model.canUndo)

        #expect(model.undoTrash(run: UUID()) == nil)
        #expect(model.canUndo && !FileManager.default.fileExists(atPath: small))
        let restore = try #require(model.undoTrash())
        await restore.value
        await model.scanJob?.value
        #expect(FileManager.default.fileExists(atPath: small) && model.groups.count == 1)
        try expectOnlyMoved([], in: box.home, since: before)
    }

    @Test func aRescanKeepsTheBestRemainingPictureWhenThePreviousBestIsGone() async throws {
        let box = Box()
        let largest = try box.picture("Pictures/large.png", size: 900)
        let medium = try box.picture("Pictures/medium.png", size: 600)
        let small = try box.picture("Pictures/small.png", size: 300)
        let model = SimilarModel(
            home: box.home, roots: [box.home + "/Pictures"], minimum: 1,
            logURL: box.root.appending(path: "history.json"), trash: testBin(box.root), cacheURL: nil)
        model.protections = UserProtections(root: box.root.appending(path: "lists"))
        model.scan()
        await model.scanJob?.value
        model.chooseAllButBest()
        try #require(model.chosen == [medium, small])

        try FileManager.default.removeItem(atPath: largest)
        model.scan()
        await model.scanJob?.value
        #expect(model.groups.first?.best?.path == medium)
        #expect(model.chosen == [small])
    }

    /// `count` groups of three synthetic pictures, the best first; files aren't read.
    private func syntheticGroups(_ count: Int, from first: Int = 0) -> [SimilarGroup] {
        (first..<(first + count)).map { n in
            SimilarGroup(images: (0..<3).map { c in
                SimilarImage(path: "/Users/synthetic/Pictures/\(n)/picture-\(c).jpg", bytes: Int64(100_000 * (n + 1) - c), modified: .distantPast,
                             width: 300 - c, height: 200, inode: UInt64(n * 3 + c), length: 1)
            })
        }
    }

    private func model(_ box: Box, results: [[SimilarGroup]]) -> SimilarModel {
        let pending = Mutex(results)
        let model = SimilarModel(
            home: box.home, roots: [box.home + "/Pictures"], minimum: 1, logURL: box.root.appending(path: "history.json"),
            trash: testBin(box.root), cacheURL: nil,
            search: { _, _, _, _, limit, _, _ in
                DuplicateListing.Similar(groups: pending.withLock { $0.count > 1 ? $0.removeFirst() : $0[0] }, unreadable: [], truncated: false, limit: limit)
            })
        model.protections = UserProtections(root: box.root.appending(path: "lists"))
        return model
    }

    private func expectTotalsAddUp(_ model: SimilarModel, sourceLocation: SourceLocation = #_sourceLocation) {
        let chosen = model.chosen
        #expect(model.chosenBytes == model.groups.flatMap(\.images).filter { chosen.contains($0.path) }.reduce(0) { $0 + $1.bytes },
                sourceLocation: sourceLocation)
        #expect(model.spareBytes == model.groups.reduce(0) { $0 + $1.spare }, sourceLocation: sourceLocation)
    }

    @Test func choosingEveryPictureAtOnceLeavesTheSameOnesAsChoosingThemOneAtATime() async throws {
        let box = Box()
        let groups = syntheticGroups(30)
        let atOnce = model(box, results: [groups])
        let oneByOne = model(box, results: [groups])
        for model in [atOnce, oneByOne] {
            model.scan()
            await model.scanJob?.value
        }
        var paths = groups.flatMap { $0.images.map(\.path) } + ["/Users/synthetic/Pictures/elsewhere.jpg"]
        paths = paths.enumerated().sorted { ($0.offset * 7) % paths.count < ($1.offset * 7) % paths.count }.map(\.element)
        atOnce.choose(paths)
        for p in paths where !oneByOne.chosen.contains(p) { oneByOne.toggle(p) }
        #expect(atOnce.chosen == oneByOne.chosen)
        #expect(atOnce.notice == oneByOne.notice && atOnce.notice?.text.hasPrefix("One picture always stays") == true)
        for g in groups { #expect(g.images.filter { !atOnce.chosen.contains($0.path) }.count == 1) }
        expectTotalsAddUp(atOnce)
    }

    @Test func theStoredTotalsAddUpAfterChoosingUnchoosingAndANewResult() async throws {
        let box = Box()
        let model = model(box, results: [syntheticGroups(10), syntheticGroups(6, from: 5)])
        model.scan()
        await model.scanJob?.value
        expectTotalsAddUp(model)
        model.chooseAllButBest()
        #expect(model.chosenBytes > 0)
        expectTotalsAddUp(model)
        model.toggle(try #require(model.chosen.first))
        expectTotalsAddUp(model)
        model.chosen.subtract(model.groups[2].images.map(\.path))
        expectTotalsAddUp(model)
        model.setListedCopies(model.groups.flatMap { $0.images.map(\.path) }, checked: true)
        expectTotalsAddUp(model)
        model.scan()
        await model.scanJob?.value
        #expect(model.groups.count == 6 && !model.chosen.isEmpty)
        expectTotalsAddUp(model)
        model.chosen = []
        #expect(model.chosenBytes == 0)
    }
}
