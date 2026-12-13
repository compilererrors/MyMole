import AppKit
import SwiftUI

package struct InspectorSplit<Content: View, Inspector: View>: NSViewControllerRepresentable {
    /// Where the inspector's width is kept between sessions; nil keeps none.
    package var widthKey: String?
    @ViewBuilder package var content: () -> Content
    @ViewBuilder package var inspector: () -> Inspector

    package init(
        widthKey: String? = nil,
        @ViewBuilder content: @escaping () -> Content,
        @ViewBuilder inspector: @escaping () -> Inspector
    ) {
        self.widthKey = widthKey
        self.content = content
        self.inspector = inspector
    }

    package func makeNSViewController(context: Context) -> InspectorSplitController {
        InspectorSplitController(content: AnyView(content().environment(\.self, context.environment)),
                                 inspector: AnyView(inspector().environment(\.self, context.environment)),
                                 widthKey: widthKey)
    }

    package func updateNSViewController(_ controller: InspectorSplitController, context: Context) {
        controller.content.rootView = AnyView(content().environment(\.self, context.environment))
        controller.inspector.rootView = AnyView(inspector().environment(\.self, context.environment))
    }

    package func sizeThatFits(_ proposal: ProposedViewSize, nsViewController: InspectorSplitController, context: Context) -> CGSize? {
        CGSize(width: proposal.width.flatMap { $0.isFinite ? max(0, $0) : nil } ?? 1_000,
               height: proposal.height.flatMap { $0.isFinite ? max(0, $0) : nil } ?? 600)
    }
}

package final class InspectorSplitController: NSViewController, NSSplitViewDelegate {
    package let splitView = NSSplitView()
    package let content: NSHostingController<AnyView>
    package let inspector: NSHostingController<AnyView>
    private var inspectorWidth: CGFloat
    private var arranging = false
    private let widthKey: String?
    private var pendingSave: DispatchWorkItem?

    package static let standardInspector: CGFloat = 440

    /// The narrowest each pane may be. The inspector may take the rest.
    package static let minContent: CGFloat = 380
    package static let minInspector: CGFloat = 340

    package init(content: AnyView, inspector: AnyView, widthKey: String? = nil) {
        self.content = NSHostingController(rootView: content)
        self.inspector = NSHostingController(rootView: inspector)
        self.widthKey = widthKey
        let saved = widthKey.map { UserDefaults.standard.double(forKey: $0) } ?? 0
        inspectorWidth = saved >= Self.minInspector ? saved : Self.standardInspector
        super.init(nibName: nil, bundle: nil)
    }

    /// Written once the divider has rested, not on every step of a drag:
    /// a write per frame would wake every observer of the defaults.
    private func saveSoon() {
        pendingSave?.cancel()
        guard let key = widthKey else { return }
        let width = Double(inspectorWidth)
        let save = DispatchWorkItem { UserDefaults.standard.set(width, forKey: key) }
        pendingSave = save
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: save)
    }

    package required init?(coder: NSCoder) { fatalError() }

    package override func loadView() { view = splitView }

    package override func viewDidLoad() {
        super.viewDidLoad()
        splitView.isVertical = true
        splitView.dividerStyle = .thin
        splitView.delegate = self
        // The split owns its frames. SwiftUI intrinsic sizing
        // would otherwise remeasure both entire panes during every drag.
        // The parent has already inset both panes below the native toolbar.
        // Neither embedded host owns window chrome or needs another sizing pass.
        for host in [content, inspector] {
            host.sizingOptions = []
            host.sceneBridgingOptions = []
            host.safeAreaRegions = []
        }
        addChild(content)
        addChild(inspector)
        splitView.addSubview(content.view)
        splitView.addSubview(inspector.view)
    }

    package func splitView(_ splitView: NSSplitView, resizeSubviewsWithOldSize oldSize: NSSize) {
        arranging = true
        defer { arranging = false }
        let divider = min(splitView.dividerThickness, splitView.bounds.width)
        let available = max(0, splitView.bounds.width - divider)
        let width = min(available, inspectorWidth, max(Self.minInspector, available - Self.minContent))
        let main = available - width
        content.view.frame = NSRect(x: 0, y: 0, width: main, height: splitView.bounds.height)
        inspector.view.frame = NSRect(x: main + divider, y: 0,
                                      width: width, height: splitView.bounds.height)
    }

    package func splitView(_ splitView: NSSplitView, constrainSplitPosition proposedPosition: CGFloat,
                   ofSubviewAt dividerIndex: Int) -> CGFloat {
        let available = splitView.bounds.width - splitView.dividerThickness
        let position = min(max(Self.minContent, available - Self.minInspector), max(Self.minContent, proposedPosition))
        if !arranging {
            inspectorWidth = max(Self.minInspector, available - position)
            saveSoon()
        }
        return position
    }

    package func splitView(_ splitView: NSSplitView, constrainMinCoordinate proposedMinimumPosition: CGFloat,
                   ofSubviewAt dividerIndex: Int) -> CGFloat {
        Self.minContent
    }

    package func splitView(_ splitView: NSSplitView, constrainMaxCoordinate proposedMaximumPosition: CGFloat,
                   ofSubviewAt dividerIndex: Int) -> CGFloat {
        max(Self.minContent, splitView.bounds.width - splitView.dividerThickness - Self.minInspector)
    }
}
