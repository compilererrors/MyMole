import MyMoleDesign
import SwiftUI

/// The tabs of Settings. Every section belongs to exactly one, so a page
/// holds one subject; search looks in all of them.
enum SettingsGroup: String, CaseIterable, Identifiable {
    case general, performance, cleanup, permissions, about

    var id: String { rawValue }

    var title: String {
        switch self {
        case .general: String(localized: "General")
        case .performance: String(localized: "Performance")
        case .cleanup: String(localized: "Cleanup")
        case .permissions: String(localized: "Permissions")
        case .about: String(localized: "About")
        }
    }
}

/// Search describes controls, rather than indexing private paths in their values.
enum SettingsSection: String, CaseIterable, Identifiable {
    case appearance, menuBar, background
    case performance, loading, timings
    case keep, systemKeep, diskMap, unused, temporary, confirmations
    case diskAccess, folderAccess, appManagement, systemTasks, privacy
    case about, uninstall

    var id: String { rawValue }

    struct Descriptor {
        enum Availability {
            case both, sandboxed, direct, systemTasks

            func includes(sandboxed: Bool, systemTasks: Bool) -> Bool {
                switch self {
                case .both: true
                case .sandboxed: sandboxed
                case .direct: !sandboxed
                case .systemTasks: systemTasks
                }
            }
        }

        let title: String
        let terms: String
        var availability: Availability = .both
        let view: @MainActor (SettingsView) -> AnyView
    }

    var descriptor: Descriptor {
        switch self {
        case .appearance:
            Descriptor(
                title: String(localized: "Appearance"),
                terms: String(localized: "Appearance Theme Layout Table lines light dark system density compact spacious grid rows Native Graphite Blue Fjord Paper")
            + " " + String(localized: "Language") + " " + LanguageSetting.available.map(LanguageSetting.name).joined(separator: " "),
                view: { AnyView($0.appearance) })
        case .menuBar:
            Descriptor(
                title: String(localized: "Menu Bar"),
                terms: String(localized: "Show MyMole in the menu bar Show free space beside the icon Open MyMole at login Open Login Items launch startup close window quit"),
                view: { AnyView($0.menuBarSection) })
        case .background:
            Descriptor(
                title: String(localized: "In the Background"),
                terms: String(localized: "Scan in the background Notify me when the disk is nearly full Notify me when a scan finds a lot to clean Notify me when an app in the Trash left things behind Notify me when an app keeps the processor busy notifications alerts schedule daily weekly"),
                view: { AnyView($0.backgroundSection) })
        case .performance:
            Descriptor(
                title: String(localized: "Performance"),
                terms: String(localized: "Scan speed Gentle Light Balanced Full Default Reset threads processor power Large results memory disk spill saved scans history points Responsiveness Automatic Gentle Light Fast Maximum Hyperspeed no limits interface cache charts icons repaint Low Power Free memory when macOS runs low pressure release")
                    + " " + String(localized: "Maximum performance") + " " + String(localized: "Prepare Deep Clean in advance"),
                view: { AnyView($0.performanceSection) })
        case .loading:
            Descriptor(
                title: String(localized: "Loading and Memory"),
                terms: String(localized: "Get every pane ready at launch Disk map history scans per folder Saved results Each kind Clear Saved Results Remove prefetch memory cache storage"),
                view: { AnyView($0.loadingSection) })
        case .diskMap:
            Descriptor(
                title: String(localized: "Disk Map"),
                terms: String(localized: "excluded skipped folders scan again browse"),
                view: { _ in AnyView(DiskMapSkipsSection()) })
        case .unused:
            Descriptor(
                title: String(localized: "Choose Unused"),
                terms: String(localized: "unused old files folders not opened last used changed days interval Disk Map Projects Spotlight"),
                view: { _ in AnyView(UnusedDaysSection()) })
        case .confirmations:
            Descriptor(
                title: String(localized: "Confirmations"),
                terms: String(localized: "ask again dialogs warnings trash delete safety restore reset remember")
                    + " " + ConfirmationAction.allCases.map(\.title).joined(separator: " "),
                view: { AnyView(ConfirmationsSection(projectRules: $0.app.projects.ruleConfirmations)) })
        case .diskAccess:
            Descriptor(
                title: String(localized: "Full Disk Access"),
                terms: String(localized: "permissions privacy protected folders settings"),
                view: { AnyView($0.diskAccessSection) })
        case .appManagement:
            Descriptor(
                title: String(localized: "App Management"),
                terms: String(localized: "permissions privacy uninstall cannot move Trash administrator approval delete other apps Finder"),
                view: { AnyView($0.appManagementSection) })
        case .timings:
            Descriptor(
                title: String(localized: "Timings"),
                terms: String(localized: "Keep timings of the interface Copy Timings Clear benchmark slow speed median p95 filter sort redraw menus first content"),
                view: { _ in AnyView(TimingsSection()) })
        case .folderAccess:
            Descriptor(
                title: String(localized: "Folder Access"),
                terms: String(localized: "Your home folder Applications The startup disk Give Access Take Back permissions bookmarks sandbox"), availability: .sandboxed,
                view: { AnyView($0.folderAccessSection) })
        case .systemTasks:
            Descriptor(
                title: String(localized: "System Tasks"),
                terms: String(localized: "administrator password root helper privileged enable disable approval Login Items Extensions"), availability: .direct,
                view: { AnyView($0.systemTasksSection) })
        case .keep:
            Descriptor(
                title: String(localized: "Deep Clean Keep List"),
                terms: String(localized: "Always Keep Remove Try Again Discard Change protected files folders never remove safety rules"),
                view: { AnyView($0.keepSection) })
        case .temporary:
            Descriptor(
                title: String(localized: "Temporary Folders"),
                terms: String(localized: "tmp temp temporary folders days untouched left alone age Deep Clean offered"), availability: .direct,
                view: { _ in AnyView(TemporaryDaysSection()) })
        case .systemKeep:
            Descriptor(
                title: String(localized: "System Clean Keep List"),
                terms: String(localized: "Always Keep Remove Try Again Discard Change protected files folders never remove safety rules"), availability: .systemTasks,
                view: { AnyView($0.systemKeepSection) })
        case .privacy:
            Descriptor(
                title: String(localized: "Privacy"),
                terms: String(localized: "network connections internet data stored kept saved scans history fingerprints permissions sandbox"),
                view: { _ in AnyView(PrivacySection()) })
        case .about:
            Descriptor(
                title: String(localized: "About"),
                terms: String(localized: "MyMole License Support website source available"),
                view: { AnyView($0.aboutSection) })
        case .uninstall:
            Descriptor(
                title: String(localized: "Uninstall MyMole"),
                terms: String(localized: "remove MyMole itself self uninstall quit leftovers settings caches data"),
                view: { AnyView($0.selfUninstallSection) })
        }
    }

    var title: String { descriptor.title }

    var group: SettingsGroup {
        switch self {
        case .appearance, .menuBar, .background: .general
        case .performance, .loading, .timings: .performance
        case .confirmations, .keep, .systemKeep, .unused, .temporary, .diskMap: .cleanup
        case .diskAccess, .appManagement, .folderAccess, .systemTasks, .privacy: .permissions
        case .about, .uninstall: .about
        }
    }

    /// What the page shows: a tab's sections, or every match while searching.
    static func shown(_ query: String, in group: SettingsGroup, sandboxed: Bool, systemTasks: Bool) -> [Self] {
        let matches = matching(query, sandboxed: sandboxed, systemTasks: systemTasks)
        return TextQuery(query).isEmpty ? matches.filter { $0.group == group } : matches
    }

    static func matching(_ query: String, sandboxed: Bool, systemTasks: Bool) -> [Self] {
        let search = TextQuery(query)
        return allCases.filter { section in
            let descriptor = section.descriptor
            return descriptor.availability.includes(sandboxed: sandboxed, systemTasks: systemTasks)
                && search.matches(descriptor.title, descriptor.terms)
        }
    }
}
