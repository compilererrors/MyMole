import AppKit
import SwiftUI

extension View {
    /// Puts Back and Forward, then the pane's title and subtitle, at the
    /// leading edge of the window toolbar and its tools at the trailing
    /// edge, the same on every pane.
    func paneToolbar(_ title: LocalizedStringResource, subtitle: LocalizedStringResource,
                     @PaneToolsBuilder tools: () -> [PaneTool] = { [] }) -> some View {
        let chrome = PaneChrome(title: String(localized: title), subtitle: String(localized: subtitle), tools: tools())
        return background(PaneChromeSink(chrome: chrome)).navigationTitle(Text(title))
    }
}

/// Hands the pane's chrome to the window's toolbar each time the pane is
/// drawn anew; it takes no room and draws nothing. Only the pane that came
/// into the window last is heard: one being taken away may still be drawn
/// once more, and its tools would come back.
private struct PaneChromeSink: NSViewRepresentable {
    let chrome: PaneChrome

    final class Sink: NSView {
        var chrome: PaneChrome?
        var environment = EnvironmentValues()

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil {
                MainToolbar.shared.leave(self)
            } else {
                MainToolbar.shared.enter(self)
                if let chrome { MainToolbar.shared.show(chrome, environment: environment, from: self) }
            }
        }
    }

    func makeNSView(context: Context) -> Sink {
        let view = Sink()
        view.setAccessibilityElement(false)
        return view
    }

    func updateNSView(_ view: Sink, context: Context) {
        view.chrome = chrome
        view.environment = context.environment
        MainToolbar.shared.show(chrome, environment: context.environment, from: view)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: Sink, context: Context) -> CGSize? { .zero }
}
