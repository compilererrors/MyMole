import AppKit
import SwiftUI

/// The main window's sidebar beside the pane.
package struct MainSplit<Sidebar: View, Detail: View>: View {
    @Binding package var sidebarShown: Bool
    @ViewBuilder package var sidebar: () -> Sidebar
    @ViewBuilder package var detail: () -> Detail

    package init(
        sidebarShown: Binding<Bool>,
        @ViewBuilder sidebar: @escaping () -> Sidebar,
        @ViewBuilder detail: @escaping () -> Detail
    ) {
        _sidebarShown = sidebarShown
        self.sidebar = sidebar
        self.detail = detail
    }

    /// The width the sidebar opens at: the one the user last left it at.
    /// Read once; a drag is saved once it rests, never per frame.
    @State private var opening = MainSplitMetrics.savedWidth
    @State private var saver = SidebarWidthSaver()

    package var body: some View {
        NavigationSplitView(columnVisibility: Binding(
            get: { sidebarShown ? .all : .detailOnly },
            set: { sidebarShown = $0 != .detailOnly })) {
            sidebar()
                .navigationSplitViewColumnWidth(min: MainSplitMetrics.sidebarMin, ideal: opening,
                                                max: MainSplitMetrics.sidebarMax)
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { saver.saveSoon($0) }
                .background(SidebarWidthRestorer(width: opening))
        } detail: {
            detail()
        }
    }
}

package enum MainSplitMetrics {
    package static let sidebarMin: CGFloat = 210
    package static let sidebarIdeal: CGFloat = 230
    package static let sidebarMax: CGFloat = 320
    package static let widthKey = "layout.sidebarWidth"

    /// The saved width, kept within the sidebar's limits; the ideal before any.
    package static func opening(saved: Double) -> CGFloat {
        saved > 0 ? min(max(CGFloat(saved), sidebarMin), sidebarMax) : sidebarIdeal
    }

    static var savedWidth: CGFloat { opening(saved: UserDefaults.standard.double(forKey: widthKey)) }
}

/// NavigationSplitView opens its sidebar at its own width whatever `ideal`
/// says, so the saved width is set once on the split view it is built on,
/// when the sidebar first has a window.
private struct SidebarWidthRestorer: NSViewRepresentable {
    let width: CGFloat

    func makeNSView(context: Context) -> RestoringView { RestoringView(width: width) }
    func updateNSView(_ view: RestoringView, context: Context) {}

    final class RestoringView: NSView {
        private let width: CGFloat
        private var restored = false

        init(width: CGFloat) {
            self.width = width
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { fatalError() }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window != nil, !restored, width != MainSplitMetrics.sidebarIdeal else { return }
            restored = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                var view: NSView? = superview
                while let v = view, !(v is NSSplitView) { view = v.superview }
                guard let split = view as? NSSplitView, split.isVertical, split.subviews.count > 1 else { return }
                split.setPosition(width, ofDividerAt: 0)
            }
        }
    }
}

/// Keeps the sidebar's width once a resize has rested. The first width of
/// a launch is the one it opened at, so it isn't written back.
@MainActor final class SidebarWidthSaver {
    private var pending: DispatchWorkItem?
    private var last: CGFloat?

    func saveSoon(_ width: CGFloat) {
        guard width >= MainSplitMetrics.sidebarMin, width <= MainSplitMetrics.sidebarMax + 1 else { return }
        defer { last = width }
        guard let last, abs(last - width) >= 0.5 else { return }
        pending?.cancel()
        let save = DispatchWorkItem { UserDefaults.standard.set(Double(width.rounded()), forKey: MainSplitMetrics.widthKey) }
        pending = save
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: save)
    }
}
