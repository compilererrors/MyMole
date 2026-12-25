import Foundation
import Testing

@testable import MyMole
@testable import StorageCore

/// The pointer finds only what the rings draw.
@MainActor @Suite struct SunburstHitTests {
    @Test func aSegmentTooThinToDrawCantBePointedAt() throws {
        let tree = Folder(name: "Synthetic", parent: nil, rootPath: "/synthetic")
        tree.subfolders = [900_000_000, 750_000].enumerated().map { i, size in
            let f = Folder(name: "Folder \(i)", parent: tree)
            f.smallFileCount = 1
            f.smallFileBytes = Int64(size)
            f.ownBytes[.other] = f.smallFileBytes
            return f
        }
        tree.finish()
        let arcs = Sunburst.layout(tree, rings: 4, include: { _ in true })
        let g = SunburstChart.Geometry(size: CGSize(width: 300, height: 300), rings: 4)
        func point(_ a: Arc) -> CGPoint {
            let r = g.hole + (CGFloat(a.depth) - 0.5) * g.ring, angle = (a.start + a.end) / 2
            return CGPoint(x: g.center.x + r * sin(angle), y: g.center.y - r * cos(angle))
        }
        let drawn = try #require(arcs.first { g.isVisible($0) })
        #expect(g.hit(point(drawn), arcs) != nil)
        let thin = try #require(arcs.first { !g.isVisible($0) })
        #expect(g.hit(point(thin), arcs) == nil)
    }
}
