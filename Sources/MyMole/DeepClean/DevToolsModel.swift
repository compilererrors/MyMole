import MyMoleDesign
import AppKit
import Foundation
import StorageKit
import SwiftUI

/// The Developer Tools sheet: Docker, simulators, Android and virtual
/// machines as their own tools list them. Recommended items start chosen,
/// offered ones only on the user's choice, shown ones never. Removal runs
/// each tool's own command; the App Store edition runs none and only lists.
@MainActor
@Observable
final class DevToolsModel {
    private struct Inventory: Sendable {
        let listing: DevTools.Listing
        let rows: [FileRow]
        let itemsByID: [String: DevTools.Item]
        let removableIDs: Set<String>

        init(_ listing: DevTools.Listing) {
            self.listing = listing
            rows = listing.items.map(FileRow.init(developerItem:))
            itemsByID = Dictionary(listing.items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            removableIDs = Set(listing.items.filter(\.canRemove).map(\.id))
        }
    }

    private var inventory: Inventory?
    private(set) var loading = false
    private(set) var removing = false
    private(set) var report: DevTools.Report?
    /// How far the running removal has come, published on the scan clock.
    private(set) var removalProgress: (done: Int, total: Int)?
    private(set) var stopping = false
    @ObservationIgnored private var run: DevTools.RemovalProgress?
    @ObservationIgnored var jobs = TrashJobs.shared
    private(set) var chosen = Set<String>()
    var listing: DevTools.Listing? { inventory?.listing }
    var rows: [FileRow] { inventory?.rows ?? [] }

    let home: String
    private let runner: CommandRunner
    private let running: @Sendable () -> Set<String>?
    private let logURL: URL

    init(home: String = Home.path, runner: CommandRunner = DevToolsModel.liveRunner,
         running: @escaping @Sendable () -> Set<String>? = { RunningTools.names() }, logURL: URL) {
        self.logURL = logURL
        self.home = home
        self.runner = runner
        self.running = running
    }

    static var liveRunner: CommandRunner {
        #if APPSTORE
        CommandRunner(run: { _, _ in (1, "") }, exists: { _ in false })
        #else
        CommandRunner.processes(timeLimit: 120)
        #endif
    }

    /// The App Store edition can inspect tool-managed files.
    nonisolated static var allowsTrashRemoval: Bool {
        #if APPSTORE
        false
        #else
        true
        #endif
    }

    func load() async {
        guard !loading, !removing else { return }
        loading = true
        defer { loading = false }
        // The loading flag keeps the selection fixed while these rows are prepared.
        let earlier = inventory, previousChoices = chosen
        let (home, runner, running) = (home, runner, running)
        let (updated, choices) = await Task.detached(priority: .userInitiated) {
            let tools = DevTools.Tools.find(home: home, exists: runner.exists)
            let listing = DevTools.inventory(home: home, tools: tools, runner: runner, running: running(), trash: Self.allowsTrashRemoval)
            let updated = Inventory(listing)
            if let earlier {
                let retained = previousChoices.filter { id in
                    updated.removableIDs.contains(id) && updated.itemsByID[id]?.removal == earlier.itemsByID[id]?.removal
                }
                return (updated, retained)
            }
            let recommended = listing.items.filter { $0.handling == .recommend && $0.bytes != nil && $0.canRemove }
            return (updated, Set(recommended.map(\.id)))
        }.value
        inventory = updated
        chosen = choices
    }

    var canChangeChoices: Bool { !loading && !removing }
    var hasRemovableItems: Bool { !(inventory?.removableIDs.isEmpty ?? true) }
    var allRemovableChosen: Bool { hasRemovableItems && inventory?.removableIDs == chosen }

    func toggleAllChoices() {
        guard canChangeChoices, let inventory else { return }
        chosen = allRemovableChosen ? [] : inventory.removableIDs
    }

    func item(_ id: String) -> DevTools.Item? { inventory?.itemsByID[id] }

    func items(withIDs ids: [String]) -> [DevTools.Item] { ids.compactMap(item) }

    func toggle(_ id: String) { setChosen([id], checked: !chosen.contains(id)) }

    func setChosen(_ ids: [String], checked: Bool) {
        guard canChangeChoices else { return }
        let eligible = items(withIDs: ids).filter(\.canRemove).map(\.id)
        if checked { chosen.formUnion(eligible) } else { chosen.subtract(eligible) }
    }

    var chosenItems: [DevTools.Item] {
        guard !chosen.isEmpty, let listing else { return [] }
        return listing.items.filter { chosen.contains($0.id) && $0.canRemove }
    }

    func remove(_ items: [DevTools.Item]) async {
        guard canChangeChoices, !items.isEmpty else { return }
        guard items == chosenItems else {
            var stale = DevTools.Report()
            stale.refused = items.map(\.id)
            report = stale
            return
        }
        removing = true
        let progress = DevTools.RemovalProgress(total: items.count)
        run = progress
        removalProgress = (0, items.count)
        // One destructive job at a time, and quitting stops it and waits.
        let job = jobs.prepare(.deleteForGood)
        let interval = Responsiveness.current().publishInterval
        let poller = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.run === progress else { return }
                if job.isStopped { self.stop() }
                if self.removalProgress?.done != progress.done { self.removalProgress = (progress.done, progress.total) }
                try? await Task.sleep(for: interval)
            }
        }
        _ = await jobs.begin(job)
        if job.isStopped { stop() }
        let (home, runner, running) = (home, runner, running)
        let result = await Task.detached(priority: .userInitiated) {
            let tools = DevTools.Tools.find(home: home, exists: runner.exists)
            return DevTools.remove(items, tools: tools, home: home, runner: runner, running: running,
                                   trash: Self.allowsTrashRemoval, progress: progress)
        }.value
        poller.cancel()
        // Only one removal runs at a time: `canChangeChoices` holds the next
        // until this one has published its report.
        run = nil
        removalProgress = nil
        stopping = false
        report = result
        CleanupLog.submit(Self.record(result, of: items), to: logURL)
        chosen.subtract(result.removed)
        removing = false
        jobs.end(job)
        await load()
    }

    /// History's line for a removal: what went to the Trash apart from what
    /// a tool deleted. An item Stop cut short counts as not removed.
    static func record(_ report: DevTools.Report, of items: [DevTools.Item]) -> CleanupRecord {
        let removed = Set(report.removed)
        let gone = items.filter { removed.contains($0.id) }
        let trashed = gone.count { $0.removal?.movesToTrash == true }
        return CleanupRecord(
            source: CleanupSource.developerTools.rawValue, items: trashed, bytes: gone.reduce(0) { $0 + ($1.bytes ?? 0) },
            failed: report.failed.count + report.refused.count + report.interrupted.count, deleted: gone.count - trashed)
    }

    var canStop: Bool { removing && !stopping }

    /// Ends the removal: the tool command running now stops, no other item
    /// begins, and what was removed stays removed.
    func stop() {
        guard canStop, let run else { return }
        stopping = true
        run.cancel()
    }
}

private extension FileRow {
    init(developerItem item: DevTools.Item) {
        let symbol = switch item.source {
        case .docker: "shippingbox"
        case .simulator: "iphone"
        case .android: "apps.iphone"
        case .virtualMachine: "desktopcomputer"
        case .aiModels: "cpu"
        }
        self.init(id: item.id, name: item.name, size: item.bytes, kind: item.source.title,
                  symbol: symbol, badge: item.canRemove ? nil : String(localized: "Shown only"),
                  badgeHelp: item.canRemove ? nil : item.reason, badgeTint: .secondaryLabelColor,
                  canChoose: item.canRemove, canChooseWithoutSize: true, bulkCheckable: true,
                  showsChoiceControl: item.canRemove, sizePlaceholder: "—")
    }
}
