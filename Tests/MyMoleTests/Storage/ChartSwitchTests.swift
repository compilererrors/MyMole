import AppKit
import StorageKit
@testable import StorageCore
import SwiftUI
import Testing

@testable import MyMole

/// Switching chart never leaves the pane empty: the chart being left stays
/// until the next one is drawn.
@MainActor @Suite(.serialized)
struct ChartSwitchTests {
    /// The share of points in `host` that aren't the background.
    private func drawn(_ host: NSView) throws -> Double {
        host.layoutSubtreeIfNeeded()
        let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        var hits = 0, total = 0
        for x in stride(from: 4, to: rep.pixelsWide, by: 16) {
            for y in stride(from: 4, to: rep.pixelsHigh, by: 16) {
                total += 1
                if let c = rep.colorAt(x: x, y: y), c.alphaComponent > 0.2 { hits += 1 }
            }
        }
        return Double(hits) / Double(total)
    }

    /// The smallest share of `host` drawn from now until `done` says so, or
    /// until `limit` has passed. How soon a chart is drawn depends on what
    /// else the main actor is doing, so the wait is for the event.
    private func leastDrawn(_ host: NSView, for limit: Duration, until done: () -> Bool) async throws -> Double {
        let deadline = ContinuousClock.now + limit
        var least = try drawn(host)
        while !done(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
            least = min(least, try drawn(host))
        }
        return least
    }

    /// With Reduce Motion on, one chart replaces the other at once.
    @Test(.enabled(if: !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion))
    func theChartBeingLeftStaysUntilTheNextIsDrawn() async throws {
        let root = try uiFixtureDirectory()
        let tree = Folder(name: "Synthetic", parent: nil, rootPath: "/synthetic")
        tree.subfolders = (0..<8).map { i in
            let f = Folder(name: "Folder \(i)", parent: tree)
            f.smallFileCount = 1
            f.smallFileBytes = Int64(8 - i) * 1_000_000
            f.ownBytes[.other] = f.smallFileBytes
            return f
        }
        tree.finish()
        let model = StorageModel()
        model.snapshotBase = root.appending(path: "snapshots")
        model.settings = testDefaults(in: root)
        model.present(tree, rootPath: "/synthetic", index: ScanIndex(tree, limit: 100), large: [], opened: ("synthetic", .now))
        model.chart = .rings
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 320), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: DiskChart(model: model))
        host.sizingOptions = []
        window.contentView = host
        window.orderFrontRegardless()
        let deadline = ContinuousClock.now + .seconds(10)
        while try drawn(host) <= 0.1, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(try drawn(host) > 0.1, "the first chart is drawn")
        for chart in [StorageModel.Chart.boxes, .rings] {
            let installed = ChartLayouts.installed
            model.chart = chart
            // Watched until the next chart has its layout in place, and then
            // through the fade between the two. A chart gone back to while
            // it still fades out is only shown again and installs nothing,
            // so that wait is a short one.
            var least = try await leastDrawn(host, for: .seconds(1)) { ChartLayouts.installed != installed }
            least = min(least, try await leastDrawn(host, for: .seconds(1)) { false })
            #expect(least > 0.1, "\(chart): the pane was empty between two charts")
        }
    }
}
