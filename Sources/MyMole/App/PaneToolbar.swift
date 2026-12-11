import AppKit
import SwiftUI

/// One control in a pane's toolbar. Panes describe their tools with these;
/// `MainToolbar` draws them with AppKit's own toolbar items. SwiftUI toolbar
/// items are measured again and attached to the window again on every
/// layout of the toolbar, which is every frame of a window or divider
/// resize; AppKit items only move.
struct PaneTool {
    enum Kind {
        case button(() -> Void)
        case toggle(isOn: Bool, set: (Bool) -> Void)
        /// A segmented choice, centred over the pane.
        case choice(titles: [String], selected: Int, set: (Int) -> Void)
        /// A pull-down menu of SwiftUI menu content; with a primary action,
        /// a click runs it and the arrow beside it opens the menu.
        case menu(primary: (() -> Void)?, content: () -> AnyView)
    }

    let id: String
    let title: String
    let symbol: String
    let help: String
    var enabled = true
    let kind: Kind

    var isChoice: Bool { if case .choice = kind { true } else { false } }

    static func button(_ id: String, _ title: LocalizedStringResource, symbol: String, help: LocalizedStringResource,
                       enabled: Bool = true, action: @escaping () -> Void) -> PaneTool {
        PaneTool(id: id, title: String(localized: title), symbol: symbol, help: String(localized: help), enabled: enabled, kind: .button(action))
    }

    static func toggle(_ id: String, _ title: LocalizedStringResource, symbol: String, help: LocalizedStringResource,
                       isOn: Binding<Bool>) -> PaneTool {
        PaneTool(id: id, title: String(localized: title), symbol: symbol, help: String(localized: help),
                 kind: .toggle(isOn: isOn.wrappedValue, set: { isOn.wrappedValue = $0 }))
    }

    static func choice<Value: Hashable>(_ id: String, _ title: LocalizedStringResource, selection: Binding<Value>,
                                        options: [(Value, String)]) -> PaneTool {
        let values = options.map(\.0)
        return PaneTool(id: id, title: String(localized: title), symbol: "", help: String(localized: title),
                        kind: .choice(titles: options.map(\.1), selected: values.firstIndex(of: selection.wrappedValue) ?? -1,
                                      set: { i in if values.indices.contains(i) { selection.wrappedValue = values[i] } }))
    }

    static func menu<Content: View>(_ id: String, _ title: LocalizedStringResource, symbol: String, help: LocalizedStringResource,
                                    enabled: Bool = true, primary: (() -> Void)? = nil,
                                    @ViewBuilder content: @escaping () -> Content) -> PaneTool {
        PaneTool(id: id, title: String(localized: title), symbol: symbol, help: String(localized: help), enabled: enabled,
                 kind: .menu(primary: primary, content: { AnyView(content()) }))
    }
}

@resultBuilder
enum PaneToolsBuilder {
    static func buildExpression(_ tool: PaneTool) -> [PaneTool] { [tool] }
    static func buildExpression(_ tools: [PaneTool]) -> [PaneTool] { tools }
    static func buildBlock(_ parts: [PaneTool]...) -> [PaneTool] { parts.flatMap(\.self) }
    static func buildOptional(_ part: [PaneTool]?) -> [PaneTool] { part ?? [] }
    static func buildEither(first part: [PaneTool]) -> [PaneTool] { part }
    static func buildEither(second part: [PaneTool]) -> [PaneTool] { part }
    static func buildArray(_ parts: [[PaneTool]]) -> [PaneTool] { parts.flatMap(\.self) }
}

/// What the window's toolbar shows for the pane on screen.
struct PaneChrome {
    let title: String
    let subtitle: String
    let tools: [PaneTool]
}
