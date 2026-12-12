import MyMoleDesign
import AppKit
import SwiftUI
import SystemKit
import Testing

@testable import MyMole

@Suite struct DashboardTests {
    @MainActor @Test func readingsWrapInPairsAndKeepTheirHeightWhenTheSampleArrives() {
        let cpu = SystemSnapshot.CPU(usage: 100, perCore: Array(repeating: 100, count: 32), load: nil)
        let memory = SystemSnapshot.Memory(used: 32_000_000_000, total: 32_000_000_000, swapUsed: 0, swapTotal: 0, pressure: .warning)
        func height(_ width: CGFloat, loaded: Bool) -> CGFloat {
            let view = DashboardReadings(health: nil, cpu: loaded ? cpu : nil, memory: loaded ? memory : nil,
                                         lastCleanup: nil, open: { _ in })
            return NSHostingView(rootView: view.frame(width: width)).fittingSize.height
        }
        let wide = height(960, loaded: true)
        #expect(wide > 0 && wide == height(960, loaded: false))
        #expect(abs(height(480, loaded: true) - wide * 2) <= 1)
    }

    @MainActor @Test func theDiskReadingDoesNotMoveTheControlsBelowIt() {
        let empty = NSHostingView(rootView: DashboardDisk(volume: nil))
        let disk = SystemSnapshot.Volume(name: String(repeating: "Volume ", count: 15), mount: "/",
                                         total: 1_000_000_000_000, available: 123_000_000_000, isInternal: true)
        let full = NSHostingView(rootView: DashboardDisk(volume: disk))
        #expect(empty.fittingSize.height > 0)
        #expect(empty.fittingSize.height == full.fittingSize.height)
        #expect(full.fittingSize.width < 500)
    }

    @Test func tilesFillEveryRowAsEvenlyAsCanBe() {
        func rows(_ count: Int, _ width: CGFloat) -> [Int] { DSTiles.rows(count: count, width: width, minimum: 230, spacing: 15) }
        // Four fit in 1200: seven are four and three, six are three and three.
        #expect(rows(7, 1200) == [4, 3])
        #expect(rows(6, 1200) == [3, 3])
        // Three fit in 800, two in 696.
        #expect(rows(8, 800) == [3, 3, 2])
        #expect(rows(7, 696) == [2, 2, 2, 1])
        // Narrower than one tile: still one per row. Wider than all: one row.
        #expect(rows(3, 100) == [1, 1, 1])
        #expect(rows(2, 5000) == [2])
        #expect(rows(0, 1200).isEmpty)
        // Whatever the width, every tile is placed and no two rows differ by more than one.
        for count in 1...12 {
            for width in stride(from: CGFloat(100), through: 1400, by: 50) {
                let r = rows(count, width)
                #expect(r.reduce(0, +) == count && (r.max() ?? 0) - (r.min() ?? 0) <= 1 && r == r.sorted(by: >))
            }
        }
    }

    @Test func theBiggestFindsListAPathOnceWhereItIsBigger() {
        let finds = [
            Find(pane: .clean, path: "/a", name: "a", bytes: 5),
            Find(pane: .projects, path: "/a", name: "a", bytes: 9),
            Find(pane: .installer, path: "/b", name: "b", bytes: 7),
            Find(pane: .clean, path: "/c", name: "c", bytes: 0),
            Find(pane: .clean, path: "/d", name: "d", bytes: 1),
        ]
        #expect(Find.biggest(finds, limit: 2).map(\.id) == ["projects:/a", "installer:/b"])
        // Nothing of no size, and nothing twice.
        #expect(Find.biggest(finds, limit: 10).map(\.path) == ["/a", "/b", "/d"])
    }

    @Test func overlappingLeadersLeaveRoomForIndependentResultsFartherDown() {
        let project = Find(pane: .projects, path: "/synthetic/Workspace", name: "Workspace", bytes: 1_000)
        let overlapping = (1...24).map {
            Find(pane: .clean, path: "/synthetic/Workspace/stage-\($0)", name: "Stage \($0)", bytes: Int64(100 - $0))
        }
        let separate = ["A", "B", "C", "D"].map {
            Find(pane: .clean, path: "/synthetic/Other/" + $0, name: $0, bytes: 30)
        }
        let finds = separate.reversed() + overlapping + [project]
        #expect(Find.biggest(finds, limit: 4) == [project] + Array(separate.prefix(3)))
        #expect(Find.biggest(finds, limit: 0).isEmpty)
    }

    /// Two finds of one name are told apart by where they are.
    @Test func aFindSaysTheFolderItIsIn() {
        let home = "/Users/synthetic"
        #expect(Find(pane: .clean, path: home + "/Library/Caches/com.example.Editor", name: "com.example.Editor", bytes: 1).location(home: home) == "~/Library/Caches")
        #expect(Find(pane: .installer, path: home + "/Editor.dmg", name: "Editor.dmg", bytes: 1).location(home: home) == "~")
        #expect(Find(pane: .clean, path: "/synthetic/tmp/old-build", name: "old-build", bytes: 1).location(home: home) == "/synthetic/tmp")
    }

    @Test func aFindInsideAnotherIsTheSameSpace() {
        let finds = [
            Find(pane: .projects, path: "/synthetic/App", name: "App", bytes: 9),
            Find(pane: .clean, path: "/synthetic/App/.cache", name: ".cache", bytes: 4),
            Find(pane: .clean, path: "/synthetic/AppOther", name: "AppOther", bytes: 3),
        ]
        #expect(Find.biggest(finds, limit: 10).map(\.path) == ["/synthetic/App", "/synthetic/AppOther"])
    }
}
