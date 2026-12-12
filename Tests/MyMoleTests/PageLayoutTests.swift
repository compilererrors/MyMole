import MyMoleDesign
import AppKit
import SwiftUI
import Testing

@testable import MyMole

@MainActor @Suite struct PageLayoutTests {
    @Test func lazySectionStartsWithVisibleRowsAndCanReachTheEnd() async throws {
        final class Visits { var rows = Set<Int>() }
        let visits = Visits()
        let host = NSHostingView(rootView: DSPage {
            DSSection("Runs", lazyRows: true) {
                ForEach(0..<500, id: \.self) { index in
                    Text("\(index)").frame(height: 50).onAppear { visits.rows.insert(index) }
                }
            }
        })
        host.sizingOptions = []
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 960, height: 620),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        for _ in 0..<40 where visits.rows.isEmpty {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(visits.rows.contains(0) && visits.rows.count < 100)
        var views = [host as NSView], scrollView: NSScrollView?
        while let view = views.popLast() {
            if let scroll = view as? NSScrollView { scrollView = scroll; break }
            views += view.subviews
        }
        let scroll = try #require(scrollView)
        let document = try #require(scroll.documentView)
        for _ in 0..<20 where !visits.rows.contains(499) {
            scroll.contentView.scroll(to: NSPoint(x: 0, y: document.bounds.maxY - scroll.contentView.bounds.height))
            scroll.reflectScrolledClipView(scroll.contentView)
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(visits.rows.contains(499))
    }

    private func sweeps(in host: NSView, type: CAGradientLayerType) -> [CAGradientLayer] {
        host.layoutSubtreeIfNeeded()
        var layers = [CALayer]()
        var pending = [host as NSView]
        while let view = pending.popLast() {
            if let layer = view.layer { layers.append(layer) }
            pending += view.subviews
        }
        var found = Set<CAGradientLayer>()
        while let layer = layers.popLast() {
            if let gradient = layer as? CAGradientLayer, gradient.type == type { found.insert(gradient) }
            layers += layer.sublayers ?? []
        }
        return Array(found)
    }

    @Test func slowLoadingWaitsBeforeMountingASingleSweep() async throws {
        let host = NSHostingView(rootView: DSLoading("Loading…"))
        host.sizingOptions = []
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 440, height: 320),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        func bars() -> [CAGradientLayer] { sweeps(in: host, type: .axial) }
        #expect(bars().isEmpty)
        try await Task.sleep(for: .milliseconds(210))
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            #expect(bars().isEmpty)
        } else {
            for _ in 0..<100 where bars().isEmpty { try await Task.sleep(for: .milliseconds(10)) }
            #expect(bars().count == 1)
            #expect(bars().first?.animation(forKey: "sweep") != nil)
        }
    }

    @Test func mapLoadingKeepsOneSweepAsCountsArrive() async throws {
        let host = NSHostingView(rootView: DiskMapLoading(files: 0))
        host.sizingOptions = []
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 440, height: 480),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        func rings() -> [CAGradientLayer] { sweeps(in: host, type: .conic) }
        for _ in 0..<40 where rings().isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        let sweep = try #require(rings().first)
        #expect(sweep.bounds.width > 0)
        #expect(sweep.bounds.width == sweep.bounds.height)
        #expect((sweep.superlayer?.mask as? CAShapeLayer)?.path != nil)
        let visibleMotion = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        #expect((sweep.animation(forKey: "sweep") != nil) == visibleMotion)
        let bounds = sweep.bounds
        host.rootView = DiskMapLoading(files: 1_234_567)
        try await Task.sleep(for: .milliseconds(20))
        #expect(rings() == [sweep] && sweep.bounds == bounds)
        window.setContentSize(.init(width: DS.Size.chartMinWidth, height: 420))
        host.layoutSubtreeIfNeeded()
        #expect(rings() == [sweep] && sweep.bounds.width <= DS.Size.chartMinWidth)
    }

    @MainActor final class Measurement { var width: CGFloat = 0 }

    private func contentWidth(readable: Bool) async -> CGFloat {
        let measurement = Measurement()
        let host = NSHostingView(rootView: DSPage(width: readable ? .readable : .full) {
            Color.clear.frame(height: 40)
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { measurement.width = $0 }
        })
        host.sizingOptions = []
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 2000, height: 600),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        for _ in 0..<40 where measurement.width == 0 {
            host.layoutSubtreeIfNeeded()
            try? await Task.sleep(for: .milliseconds(5))
        }
        return measurement.width
    }

    @Test func fullWorkspaceUsesWideWindowsAndReadablePagesKeepTheirLimit() async {
        let full = await contentWidth(readable: false)
        let readable = await contentWidth(readable: true)
        #expect(full > 1800)
        #expect(readable >= 1199 && readable <= 1201)
    }

    @Test func densityChangesCardsAndSpacingWithoutChangingTextRoles() {
        let before = Density.current
        defer { Density.current = before }
        Density.current = .compact
        let compact = (DS.Size.appTileMinimum, DS.Size.appTileIcon, DS.Size.appTilePadding, DS.Space.page, DS.Table.row)
        Density.current = .spacious
        #expect(DS.Size.appTileMinimum > compact.0)
        #expect(DS.Size.appTileIcon > compact.1)
        #expect(DS.Size.appTilePadding > compact.2)
        #expect(DS.Space.page > compact.3 && DS.Table.row > compact.4)
    }
}
