import AppKit
import SwiftUI

private struct DialogCloseKey: EnvironmentKey {
    static let defaultValue: (@MainActor @Sendable () -> Void)? = nil
}

extension EnvironmentValues {
    package var closeDialog: (@MainActor @Sendable () -> Void)? {
        get { self[DialogCloseKey.self] }
        set { self[DialogCloseKey.self] = newValue }
    }
}

/// Route app-local Command-W to the active presentation. Native menus and
/// unregistered windows retain their own responder chain.
@MainActor package final class DialogKeyboardRegistry {
    package static let shared = DialogKeyboardRegistry()
    private struct Entry {
        weak var window: NSWindow?
        let canClose: Bool
        let confirmation: Bool
        let close: () -> Void
    }
    private var entries: [UUID: Entry] = [:]
    private var monitor: Any?

    package init() {}

    package func start() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let handled = MainActor.assumeIsolated {
                guard Self.isClose(event), RunLoop.current.currentMode != .eventTracking,
                      let window = NSApp.keyWindow ?? event.window else { return false }
                return self.close(in: window)
            }
            return handled ? nil : event
        }
    }

    package static func isClose(_ event: NSEvent) -> Bool {
        event.modifierFlags.intersection([.command, .control, .option, .shift]) == .command
            && event.charactersIgnoringModifiers?.lowercased() == "w"
    }

    package func register(_ id: UUID, window: NSWindow?, canClose: Bool, confirmation: Bool = false, close: @escaping () -> Void) {
        entries[id] = window.map { Entry(window: $0, canClose: canClose, confirmation: confirmation, close: close) }
    }

    package func remove(_ id: UUID) { entries[id] = nil }

    /// Consume a blocked close too, so it cannot close the parent window.
    @discardableResult package func close(in window: NSWindow) -> Bool {
        var front = window
        var owner = window.sheetParent
        while true {
            if let sheet = front.attachedSheet { owner = front; front = sheet }
            else if let popover = front.childWindows?.reversed().first(where: { child in
                child.isVisible && entries.values.contains { !$0.confirmation && $0.window === child }
            }) { owner = nil; front = popover }
            else { break }
        }
        if let panel = front as? NSSavePanel { panel.cancel(nil); return true }
        // A native alert has its own window. Match only its immediate owner,
        // so cancelling it can never dismiss the registered review below it.
        guard let entry = entries.values.first(where: { !$0.confirmation && $0.window === front })
                ?? entries.values.first(where: { $0.confirmation && owner != nil && $0.window === owner }) else { return false }
        if entry.canClose { entry.close() }
        return true
    }
}

package struct DialogWindowReader: NSViewRepresentable {
    package static let controlsSize = CGSize(width: 60, height: 20)
    package let canClose: Bool
    package let close: () -> Void
    package var active = true
    package var confirmation = false
    package var showsWindowControls = false

    package final class Reader: NSView {
        package let token = UUID()
        package var registry = DialogKeyboardRegistry.shared
        private weak var attachedWindow: NSWindow?
        private weak var closeButton: NSButton?
        package var canClose = true
        package var close: () -> Void = {}
        package var active = true
        package var confirmation = false

        package func addWindowControls() {
            let style: NSWindow.StyleMask = [.titled, .closable, .miniaturizable, .resizable]
            let types: [NSWindow.ButtonType] = [.closeButton, .miniaturizeButton, .zoomButton]
            for (index, type) in types.enumerated() {
                guard let button = NSWindow.standardWindowButton(type, for: style) else { continue }
                button.autoresizingMask = []
                button.setFrameOrigin(NSPoint(x: CGFloat(index) * 20,
                                              y: (DialogWindowReader.controlsSize.height - button.frame.height) / 2))
                if type == .closeButton {
                    button.target = self
                    button.action = #selector(closeFromWindowControl)
                    button.setAccessibilityIdentifier("dialog.close")
                    button.setAccessibilityLabel(String(localized: "Close"))
                    closeButton = button
                } else {
                    button.isEnabled = false
                }
                addSubview(button)
            }
        }

        @objc private func closeFromWindowControl() {
            if let window = attachedWindow { registry.close(in: window) }
        }

        package override func viewWillMove(toWindow newWindow: NSWindow?) {
            super.viewWillMove(toWindow: newWindow)
            attachedWindow = newWindow
            update()
        }
        package func update() {
            // SwiftUI can update a departing popover while NSView.window still
            // points at its deallocating window. Use the zeroing reference
            // captured during attachment, never form a new weak reference to it.
            registry.register(token, window: active ? attachedWindow : nil, canClose: canClose, confirmation: confirmation, close: close)
            if let closeButton, closeButton.isEnabled != canClose { closeButton.isEnabled = canClose }
        }
    }

    package func makeNSView(context: Context) -> Reader {
        let reader = Reader()
        if showsWindowControls { reader.addWindowControls() }
        return reader
    }
    package func updateNSView(_ view: Reader, context: Context) {
        view.canClose = canClose
        view.close = close
        view.active = active
        view.confirmation = confirmation
        view.update()
    }
    package static func dismantleNSView(_ view: Reader, coordinator: ()) {
        view.registry.remove(view.token)
    }
}

private struct DialogKeyboard: ViewModifier {
    @Environment(\.dismiss) private var dismiss
    let canClose: Bool
    let windowControls: Bool

    private func close() { if canClose { dismiss() } }

    func body(content: Content) -> some View {
        VStack(spacing: 0) {
            if windowControls {
                DialogWindowReader(canClose: canClose, close: close, showsWindowControls: true)
                    .frame(width: DialogWindowReader.controlsSize.width, height: DialogWindowReader.controlsSize.height)
                    .padding(.leading, DS.Space.md)
                    .padding(.top, DS.Space.sm + 2)
                    .padding(.bottom, DS.Space.xs)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            content.dsControls()
        }
        .background {
            if !windowControls {
                DialogWindowReader(canClose: canClose, close: close).frame(width: 0, height: 0).accessibilityHidden(true)
            }
        }
        .environment(\.closeDialog, close)
        .focusSection()
        .onExitCommand(perform: close)
        .interactiveDismissDisabled(!canClose)
    }
}

extension View {
    /// The shared close control, Escape and Command-W for custom sheets and popovers.
    /// A popover or palette has no window controls; Escape and ⌘W close it.
    package func dialogKeyboard(canClose: Bool = true, windowControls: Bool = true) -> some View {
        modifier(DialogKeyboard(canClose: canClose, windowControls: windowControls))
    }

    /// Keep the native Cancel button's Escape equivalent. Register only
    /// while presented, and only for a confirmation attached to this window.
    package func confirmationKeyboard(isPresented: Binding<Bool>) -> some View {
        background {
            DialogWindowReader(canClose: true, close: { isPresented.wrappedValue = false },
                               active: isPresented.wrappedValue, confirmation: true)
                .frame(width: 0, height: 0).accessibilityHidden(true)
        }
    }
}
