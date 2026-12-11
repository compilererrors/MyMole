import MyMoleDesign
import AppKit
import CoreServices
import Foundation
import StorageKit
import Observation

/// What apps that are no longer on the Mac left in the user's Library, for
/// the sheet Uninstall opens: what's chosen, and what the last move can
/// undo. A fresh metadata-only inventory precedes every search, since an
/// app the list missed would make its own data look left behind.
@MainActor
@Observable
final class OrphansModel {
    static let source = CleanupSource.removedApps.rawValue

    typealias Notice = TrashNotice

    private var data = OrphanDataset() { didSet { presentationRevision &+= 1; chosenSummary = nil } }
    var items: [Orphan] { data.items }
    private(set) var presentationRevision: UInt64 = 0
    @ObservationIgnored private var chosenSummary: (paths: Set<String>, bytes: Int64)?
    private(set) var loading = false
    private(set) var loadedAt: Date?
    private(set) var searchProblem: String?
    private(set) var stopped = false
    private let removal = TrashFlow<Run>()
    var notice: Notice? { removal.notice }
    var chosen = Set<String>()
    var selection = Set<String>()
    /// Set when something outside Uninstall, such as a notification, asks
    /// for the sheet; Uninstall opens it and clears this.
    var requested = false
    /// What the user keeps elsewhere: Deep Clean's keep list and the paths
    /// kept in Projects. Tests use lists of their own.
    var protections: UserProtections = .live { didSet { keep = SharedKeep(protections: protections) } }
    private(set) var keep = SharedKeep(protections: .live) { didSet { presentationRevision &+= 1 } }

    private typealias Run = FileTrashRun<Orphan>

    private(set) var trashing: Bool {
        get { removal.isRunning }
        set { removal.isRunning = newValue }
    }
    /// The running search, move or Undo, so a caller can wait for it.
    private(set) var job: Task<Void, Never>? {
        get { removal.job }
        set { removal.job = newValue }
    }
    let fileScans = FileScanJobs()
    private var installed: [AppBundle] = []

    private let home: String
    private let logURL: URL
    private let trash: TrashBackend
    private let known: @Sendable (String) -> Bool
    private let running: @MainActor () -> Set<String>
    /// The apps installed right now, or nil when that can't be told.
    private let installedNow: @Sendable () -> [AppBundle]?
    private let scanBudget: ScanBudget
    private let identityReaders: AppIdentity.Readers
    private var progress: ScanProgress?
    /// Searched folders the last search couldn't read.
    private(set) var unreadable: [String] = []
    /// Hears when a keep list is saved anywhere, to mark what's kept at once.
    @ObservationIgnored private var keepWatch: NSObjectProtocol?
    var jobs: TrashJobs {
        get { removal.jobs }
        set { removal.jobs = newValue }
    }

    init(
        home: String = Home.path, logURL: URL = CleanupLog.defaultURL, trash: TrashBackend = .live,
        known: @escaping @Sendable (String) -> Bool = OrphansModel.knownToLaunchServices,
        running: @escaping @MainActor () -> Set<String> = {
            Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
        },
        installedNow: (@Sendable () -> [AppBundle]?)? = nil,
        scanBudget: ScanBudget = .shared,
        identityReaders: AppIdentity.Readers = .live,
        knownCopies: KnownAppCopies? = nil
    ) {
        let folders = AppFinder.defaultFolders(home: home)
        let inventory = installedNow ?? { AppFinder.installedNow(in: folders) }
        self.installedNow = {
            guard let current = inventory() else { return nil }
            guard let knownCopies else { return current }
            return knownCopies.adding(to: current)
        }
        self.home = home
        self.logURL = logURL
        self.trash = trash
        self.known = known
        self.running = running
        self.scanBudget = scanBudget
        self.identityReaders = identityReaders
        keepWatch = NotificationCenter.default.addObserver(forName: KeepChanges.name, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.applyKeep(await self.keep.reloaded())
                self.chosen = self.chosen.filter { !self.keep.protects($0) }
            }
        }
    }

    /// Whether LaunchServices knows an app by `id` anywhere on the Mac,
    /// such as one on another disk or inside another app.
    /// An app in a Trash doesn't count: it's on its way out.
    nonisolated static func knownToLaunchServices(_ id: String) -> Bool {
        var error: Unmanaged<CFError>?
        guard let urls = LSCopyApplicationURLsForBundleIdentifier(id as CFString, &error)?.takeRetainedValue() as? [URL] else {
            // Unknown registration is protection, not evidence of an uninstall.
            guard let error = error?.takeRetainedValue() else { return true }
            return CFErrorGetDomain(error) as String != NSOSStatusErrorDomain || CFErrorGetCode(error) != Int(kLSApplicationNotFoundErr)
        }
        return urls.contains { !$0.path.contains("/.Trash/") && !$0.path.contains("/.Trashes/") }
    }

    // MARK: Searching

    /// Inventory needs identities, not the app sizes still being measured
    /// in Uninstall. A stale visible list must neither authorize removal
    /// nor hide an app just deleted in Finder.
    func load() {
        guard !loading, !trashing else { return }
        loading = true
        searchProblem = nil
        stopped = false
        closing = false
        let p = ScanProgress()
        progress = p
        let (home, known, running, installedNow, budget, readers) = (home, known, running(), installedNow, scanBudget, identityReaders)
        job = Task {
            let current = await Task.detached(priority: .userInitiated) { installedNow() }.value
            guard progress === p else { return }
            guard let current else {
                loading = false
                progress = nil
                searchProblem = String(localized: "The installed apps couldn't be read, so no leftovers were offered. Reload Apps and try again.")
                return
            }
            let owners = current
            let listing = await Task.detached(priority: .userInitiated) {
                await budget.walk(background: false, progress: p) {
                    Orphans.list(home: home, installed: owners, known: known, running: running, progress: p, readers: readers)
                }
            }.value
            guard progress === p else { return }
            guard !p.isCancelled, let listing, !listing.cancelled else {
                loading = false
                progress = nil
                stopped = !closing
                return
            }
            guard !listing.unknownOwners else {
                loading = false
                progress = nil
                searchProblem = String(localized: "Installed apps' helper identities couldn't be read, so no leftovers were offered. Try Scan Again after checking app access.")
                return
            }
            let refreshedKeep = await keep.reloaded()
            guard progress === p, !p.isCancelled else {
                loading = false
                progress = nil
                stopped = !closing
                return
            }
            let found = listing.orphans
            unreadable = listing.unreadable
            applyKeep(refreshedKeep)
            self.installed = owners
            let firstResult = loadedAt == nil
            let prepared = await Task.detached(priority: .userInitiated) { OrphanDataset(found) }.value
            guard progress === p else { return }
            guard !p.isCancelled else { loading = false; progress = nil; stopped = !closing; return }
            replaceData(prepared)
            loadedAt = .now
            loading = false
            progress = nil
            let paths = Set(found.map(\.path))
            chosen = firstResult ? Set(found.filter { $0.kind.chosenByDefault && !keep.protects($0.path) }.map(\.path)) : chosen.intersection(paths)
            selection.formIntersection(paths)
        }
        fileScans.track(job)
    }

    func loadIfNeeded(now: Date = .now) {
        guard !loading, !stopped, !trashing else { return }
        if let loadedAt, now.timeIntervalSince(loadedAt) < 60 { return }
        load()
    }

    func stop() { progress?.cancel() }

    /// The sheet closed while a search ran: the search ends, but that isn't
    /// the user's Stop, so the next opening searches again as it would have.
    func stopForClosing() {
        closing = true
        progress?.cancel()
    }

    @ObservationIgnored private var closing = false

    private func replaceData(_ replacement: OrphanDataset) {
        let previous = RetiredValue(data)
        data = replacement
        previous.releaseLater()
    }

    private func applyKeep(_ refreshed: SharedKeep) {
        guard keep.kept != refreshed.kept || keep.ownPaths != refreshed.ownPaths || keep.problem != refreshed.problem else { return }
        keep = refreshed
    }

    var totalBytes: Int64 { data.totalBytes }
    var chosenItems: [Orphan] { data.selected(chosen) }
    var chosenBytes: Int64 {
        if let cached = chosenSummary, cached.paths == chosen { return cached.bytes }
        let bytes = data.bytes(in: chosen)
        chosenSummary = (chosen, bytes)
        return bytes
    }

    // MARK: Choosing

    func toggle(_ path: String) {
        guard data.index[path] != nil else { return }
        if chosen.contains(path) { chosen.remove(path) } else if !keep.protects(path) { chosen.insert(path) }
    }

    func choose(_ paths: some Sequence<String>) { chosen.formUnion(paths.filter { data.index[$0] != nil && !keep.protects($0) }) }

    func keepAlways(_ paths: [String]) { changeKeep(keep: paths, stop: []) }
    func stopKeeping(_ paths: [String]) { changeKeep(keep: [], stop: paths) }

    private func changeKeep(keep add: [String], stop remove: [String]) {
        guard !trashing else {
            show(Notice(text: String(localized: "Wait for the move to finish before changing the keep list."), canUndo: false))
            return
        }
        if let why = keep.change(keep: add, stop: remove) { show(Notice(text: why, canUndo: false)) }
        chosen = chosen.filter { !keep.protects($0) }
    }

    // MARK: Trash

    var trashBlocker: String? {
        if chosen.isEmpty { return String(localized: "Choose at least one leftover.") }
        if let why = keep.blocker { return why }
        if let why = searchProblem { return why }
        if loading { return String(localized: "Wait for the search to finish.") }
        if trashing { return String(localized: "Moving to the Trash…") }
        return nil
    }

    var canUndo: Bool { removal.canUndo() }
    func canUndo(run id: UUID) -> Bool { removal.canUndo(id) }

    var moveStopping: Bool { removal.moveStopping }
    var moveProgress: (done: Int, total: Int)? { removal.moveProgress }
    var canStopMove: Bool { trashing && removal.canStopMove }

    /// Stops the move before its next leftover. What already moved can be undone.
    func stopMove() { removal.stopMove() }

    private func finishMove(_ job: TrashJob) {
        jobs.end(job)
        removal.endMove(job)
    }

    private struct Owners: Sendable {
        let apps: [AppBundle]
        let ids: Set<String>
    }

    /// Moves the chosen leftovers to the Trash. Each is checked again right
    /// before it moves: still named after an ID nothing on the Mac answers
    /// to, and not kept. Who's installed and running is read again once the
    /// move's turn has come, since apps may have been installed or opened
    /// while it waited; when the apps can't be read, nothing moves.
    func trashChosen() {
        guard trashBlocker == nil else { return }
        // Publish feedback before any disk read, decoding or large selection work.
        trashing = true
        let requested = chosen
        let input = data
        let keepSnapshot = keep
        let (home, backend, listed, known, installedNow, readers) = (home, trash, installed, known, installedNow, identityReaders)
        let job = jobs.prepare(.moveToTrash)
        let progress = removal.beginMove(job, total: requested.count)
        self.job = Task {
            let prepared = await Task.detached(priority: .userInitiated) {
                var refreshed = keepSnapshot
                refreshed.reload()
                let allowed = Set(requested.filter { !refreshed.protects($0) })
                return (refreshed, input.selected(allowed))
            }.value
            applyKeep(prepared.0)
            chosen = chosen.filter { !keep.protects($0) }
            guard prepared.0.blocker == nil, !prepared.1.isEmpty else {
                finishMove(job)
                trashing = false
                if let why = prepared.0.blocker { show(Notice(text: why, canUndo: false)) }
                return
            }
            let picked = prepared.1
            let kept = prepared.0.gate
            // Those the keep list took out are settled before the move.
            progress.add(requested.count - picked.count)
            _ = await jobs.begin(job)
            let current = await Task.detached(priority: .userInitiated) { () -> Owners? in
                guard let apps = installedNow(), let ids = Orphans.claimedIDs(of: apps, readers: readers) else { return nil }
                return Owners(apps: apps, ids: ids)
            }.value
            let runningNow = running()
            guard !job.isStopped, let current else {
                finishMove(job)
                trashing = false
                show(Notice(
                    text: job.isStopped
                        ? String(localized: "Stopped before anything was moved.")
                        : String(localized: "The installed apps couldn't be read, so nothing was moved."),
                    canUndo: false))
                return
            }
            let outcome = await Task.detached(priority: .userInitiated) {
                let owners = Orphans.Owners(installed: listed + current.apps, running: runningNow, claimedIDs: current.ids)
                return job.moveToTrash(picked.map(\.path), through: TrashGate(still: { p in
                    Orphans.isStillOrphan(p, home: home, owners: owners, known: known)
                }, protections: kept), backend: backend, progress: progress)
            }.value
            finishMove(job)
            let moved = Set(outcome.moved.map(\.original.path))
            let gone = picked.filter { moved.contains($0.path) }
            let remaining = await Task.detached(priority: .userInitiated) {
                OrphanDataset(input.items.filter { !moved.contains($0.path) })
            }.value
            replaceData(remaining)
            trashing = false
            chosen.subtract(picked.map(\.path))
            let record = CleanupRecord(source: Self.source, items: gone.count, bytes: gone.reduce(0) { $0 + $1.bytes }, failed: outcome.failed.count)
            if !outcome.moved.isEmpty { removal.shelf.add(Run(id: record.id, records: outcome.moved, items: gone)) }
            CleanupLog.submit(record, to: logURL)
            var text = gone.isEmpty
                ? String(localized: "Nothing was moved")
                : String(localized: "Moved \(gone.count) leftovers (\(ByteSize.format(gone.reduce(0) { $0 + $1.bytes }))) to the Trash")
            if picked.count > gone.count { text += String(localized: " · \(picked.count - gone.count) left alone") }
            show(Notice(text: text, canUndo: !gone.isEmpty))
        }
    }

    /// Puts a move back: the one of history record `id`, or the latest.
    @discardableResult
    func undoTrash(run id: UUID? = nil) -> Task<Void, Never>? {
        guard !trashing, let run = removal.runToRestore(id) else { return nil }
        trashing = true
        job = Task {
            let result = await removal.restoreFiles(run, path: \.path, bytes: \.bytes, logURL: logURL)
            let previous = items
            let restored = await Task.detached(priority: .userInitiated) {
                OrphanDataset((previous + result.restored).sorted { $0.bytes != $1.bytes ? $0.bytes > $1.bytes : $0.path < $1.path })
            }.value
            replaceData(restored)
            trashing = false
            show(Notice(
                text: result.failedCount == 0
                    ? String(localized: "Restored \(result.restored.count) leftovers")
                    : TrashNotice.partialRestore(restored: result.restored.count, failed: result.failedCount),
                canUndo: result.failedCount > 0,
                undoTarget: result.failedCount > 0 ? .run(run.id) : nil))
        }
        return job
    }

    private func show(_ notice: Notice) {
        removal.show(notice)
    }

    func dismissNotice() { removal.dismissNotice() }
}
