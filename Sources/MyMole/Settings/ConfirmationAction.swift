import Foundation

enum ConfirmationAction: String, CaseIterable, Identifiable {
    case deepClean, installers, projects, duplicates, orphans, uninstall, reset, unverifiedMatches
    case similar, startup, ejectImage, cloudDownloads, quitApp, optimize, savedResults
    case projectWhitelist, projectBlacklist
    // What can't be undone.
    case uninstallSystem, systemClean, devTools, emptyTrash
    var id: String { rawValue }

    /// Deletes for good: there's nothing to undo or put back.
    var isPermanent: Bool { [.uninstallSystem, .systemClean, .devTools, .emptyTrash].contains(self) }

    var title: String {
        switch self {
        case .deepClean: String(localized: "Deep Clean")
        case .installers: String(localized: "Installers")
        case .projects: String(localized: "Projects")
        case .duplicates: String(localized: "Identical duplicates")
        case .orphans: String(localized: "Left by removed apps")
        case .uninstall: String(localized: "App uninstallation to the Trash")
        case .reset: String(localized: "Reset app data to the Trash")
        case .unverifiedMatches: String(localized: "Warn about unverified leftovers you chose")
        case .similar: String(localized: "Similar photos to the Trash")
        case .startup: String(localized: "Startup items to the Trash")
        case .ejectImage: String(localized: "Eject and move a disk image to the Trash")
        case .cloudDownloads: String(localized: "Remove iCloud downloads from this Mac")
        case .quitApp: String(localized: "Quit an app")
        case .optimize: String(localized: "Run maintenance tasks")
        case .uninstallSystem: String(localized: "Uninstall with system-wide parts, deleted for good")
        case .systemClean: String(localized: "Delete system items for good")
        case .devTools: String(localized: "Remove developer items for good")
        case .emptyTrash: String(localized: "Empty the Trash")
        case .savedResults: String(localized: "Clear saved scan results")
        case .projectWhitelist: String(localized: "Whitelist project folders")
        case .projectBlacklist: String(localized: "Blacklist project folders")
        }
    }
}

/// Skipping a repeated question never changes file selection or removal rules.
