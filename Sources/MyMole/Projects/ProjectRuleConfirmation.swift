import MyMoleDesign
import AppKit
import StorageKit
import SwiftUI

extension ProjectsModel {
    enum RuleChange: Equatable {
        case whitelist([String], project: String)
        case blacklist([String], project: String)
        case whitelistName(String)
        case blacklistName(String)

        var whitelist: Bool {
            switch self { case .whitelist, .whitelistName: true; default: false }
        }
        var confirmation: ConfirmationAction { whitelist ? .projectWhitelist : .projectBlacklist }
        var explanation: String {
            switch self {
            case .whitelistName:
                String(localized: "These names are excluded inside Projects, including their contents. To protect a folder from Trash moves in other views too, whitelist its specific path.")
            case .whitelist:
                String(localized: "These items and everything inside them stay, even when a parent is chosen for cleanup. Path rules also protect moves to the Trash in other views.")
            case .blacklist, .blacklistName:
                String(localized: "This adds a cleanup suggestion on future scans. Nothing is removed now. Source control, protected locations and whitelist rules still take priority.")
            }
        }
        /// The first few paths a rule covers; a long list ends with how many more.
        var shortScope: String {
            let lines = scope.split(separator: "\n", omittingEmptySubsequences: false)
            guard lines.count > 4 else { return scope }
            return (lines.prefix(4).map(String.init) + [String(localized: "… and \(lines.count - 4) more")]).joined(separator: "\n")
        }
        var title: String { whitelist ? String(localized: "Whitelist — exclude from cleanup") : String(localized: "Blacklist — suggest for cleanup") }
        var scope: String {
            switch self {
            case .whitelist(let paths, _), .blacklist(let paths, _): paths.map(Breakable.path).joined(separator: "\n")
            case .whitelistName(let name), .blacklistName(let name): String(localized: "Every folder named “\(name)” in your projects")
            }
        }
    }

    func requestRule(_ change: RuleChange) {
        guard pendingRule == nil else { return }
        if ruleConfirmations.asks(change.confirmation) { pendingRule = change }
        else { applyRule(change) }
    }

    func confirmRule(_ change: RuleChange, remind: Bool) {
        guard pendingRule == change else { return }
        pendingRule = nil
        if !remind { ruleConfirmations.setAsking(false, for: change.confirmation) }
        applyRule(change)
    }

    private func applyRule(_ change: RuleChange) {
        switch change {
        case .whitelist(let paths, let project): keep(paths, in: project)
        case .blacklist(let paths, let project): clean(paths, in: project)
        case .whitelistName(let name): keepEverywhere(named: name)
        case .blacklistName(let name): cleanEverywhere(named: name)
        }
    }

    func pinFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = String(localized: "Pin")
        panel.message = String(localized: "Pin folders for quick access. Pinning doesn't change what can be cleaned.")
        guard panel.runModal() == .OK else { return }
        pins.set(panel.urls.map(\.path), pinned: true)
    }
}

/// An explicit decision, asked the way macOS asks: the window's own alert,
/// which covers nothing in the pane. It never starts a cleanup, and each rule
/// kind has its own reminder setting.
extension View {
    func projectRuleConfirmation(_ model: ProjectsModel) -> some View {
        alert(
            model.pendingRule?.title ?? "",
            isPresented: Binding(get: { model.pendingRule != nil }, set: { if !$0 { model.pendingRule = nil } }),
            presenting: model.pendingRule
        ) { change in
            Button("OK") { model.confirmRule(change, remind: true) }
                .keyboardShortcut(.defaultAction)
            Button("OK, Don't Remind Me") { model.confirmRule(change, remind: false) }
            Button("Cancel", role: .cancel) { model.pendingRule = nil }
        } message: { change in
            Text([change.explanation, change.shortScope, String(localized: "Change reminders in Settings → Confirmations.")]
                .joined(separator: "\n\n"))
        }
    }
}
