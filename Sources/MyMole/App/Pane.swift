import SwiftUI

enum Pane: String, CaseIterable, Identifiable {
    case dashboard, clean, systemClean, uninstall, startup, optimize, projects, installer, duplicates
    case diskMap, status, history, settings

    var id: String { rawValue }
    var title: String { descriptor.title() }
    var symbol: String { descriptor.symbol }
    var needsDiskAccess: Bool { descriptor.needsDiskAccess }
    var isAvailable: Bool { descriptor.available(in: .current) }
    var shortcut: KeyEquivalent? { descriptor.shortcut.map { KeyEquivalent($0) } }
    var hasSearch: Bool { descriptor.hasSearch }

    func waitsForFullDiskAccess(granted: Bool, limitedMap: Bool) -> Bool {
        needsDiskAccess && !granted && !(self == .diskMap && limitedMap)
    }

    static var groups: [(String, [Pane])] {
        PaneDescriptor.Group.allCases.map { group in
            (group.title, allCases.filter { $0.descriptor.group == group && $0.isAvailable })
        }
    }

    static let dashboardFindPanes = allCases.filter { $0.descriptor.dashboardFinds != nil }
    static let notificationFindPanes = ordered(by: \.notificationOrder)
    static let menuBarFindPanes = ordered(by: \.menuBarOrder)
    static let smartScanPanes = ordered(by: \.smartScan?.order)

    private static func ordered(by rank: KeyPath<PaneDescriptor, Int?>) -> [Pane] {
        let ranked: [(pane: Pane, rank: Int)] = allCases.compactMap { pane in
            pane.descriptor[keyPath: rank].map { (pane, $0) }
        }
        return ranked.sorted { $0.rank < $1.rank }.map(\.pane)
    }

    var descriptor: PaneDescriptor {
        switch self {
        case .dashboard: .dashboard
        case .clean: .clean
        case .systemClean: .systemClean
        case .uninstall: .uninstall
        case .startup: .startup
        case .optimize: .optimize
        case .projects: .projects
        case .installer: .installer
        case .duplicates: .duplicates
        case .diskMap: .diskMap
        case .status: .status
        case .history: .history
        case .settings: .settings
        }
    }
}

struct PaneDescriptor: Sendable {
    enum Group: CaseIterable {
        case cleanup, insight, more

        var title: String {
            switch self {
            case .cleanup: String(localized: "Cleanup")
            case .insight: String(localized: "Insight")
            case .more: String(localized: "More")
            }
        }
    }

    struct SmartScan: Sendable {
        let order: Int
        let job: @MainActor @Sendable (AppModel, Bool, Date) -> SmartScanPipeline.Job
        let stop: @MainActor @Sendable (AppModel) -> Void
    }

    typealias Action = (title: String, blocker: String?, run: @MainActor @Sendable () -> Void)
    typealias Undo = (title: String, run: @MainActor @Sendable () -> Void)

    let title: @Sendable () -> String
    let symbol: String
    var group: Group = .cleanup
    var shortcut: Character?
    var needsDiskAccess = false
    var hasSearch = false
    var requiresSystemTasks = false
    var fileModels: @MainActor @Sendable (AppModel) -> [any FilePaneWork] = { _ in [] }
    var busy: @MainActor @Sendable (AppModel) -> Bool = { _ in false }
    var scannedAt: @MainActor @Sendable (AppModel) -> Date? = { _ in nil }
    var scanState: @MainActor @Sendable (AppModel) -> ModuleState = { _ in .notYet }
    var found: @MainActor @Sendable (AppModel) -> Int64 = { _ in 0 }
    var notificationOrder: Int?
    var menuBarOrder: Int?
    var dashboardFinds: (@MainActor @Sendable (AppModel) -> DashboardFindSource)?
    var selectFind: @MainActor @Sendable (AppModel, String) -> Void = { _, _ in }
    var smartScan: SmartScan?
    let refresh: @MainActor @Sendable (AppModel, String?) -> Action
    var undo: @MainActor @Sendable (AppModel) -> Undo? = { _ in nil }
    let view: @MainActor @Sendable (AppModel) -> AnyView

    func available(in edition: Edition) -> Bool { !requiresSystemTasks || edition.hasSystemTasks }

    static func scanBlocker(_ access: String?, busy: Bool) -> String? {
        access ?? (busy ? String(localized: "It's already running.") : nil)
    }

    @MainActor static func trashUndo(_ model: any FilePaneWork) -> Undo? {
        guard model.canUndo else { return nil }
        return (String(localized: "Undo Move to Trash"), { @MainActor in _ = model.undoTrash(run: nil) })
    }

    static func resultState(running: Bool, scannedAt: Date?, partial: @autoclosure () -> Bool = false) -> ModuleState {
        if running { return .running }
        guard scannedAt != nil else { return .notYet }
        return partial() ? .partial : .done
    }
}
