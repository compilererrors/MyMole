import MyMoleDesign
import Foundation
import StorageKit
import Observation

/// State of the Startup Items pane: the launch agents and daemons found, and
/// the plug-ins in the Library,
/// which of the user's own are chosen for the Trash, and what the last move
/// can undo. Only the user's own agents can go; the ones that need an
/// administrator are shown and left.
@MainActor
@Observable
final class StartupModel {
    static let source = CleanupSource.startup.rawValue

    typealias Notice = TrashNotice

    private(set) var items: [StartupItem] = []
    /// A first, read-only list while plug-ins are being enumerated.
    private(set) var preview: [StartupItem] = []
    @ObservationIgnored var readPlugins: @Sendable (String, String, ScanProgress) -> StartupListing = {
        Plugins.list(home: $0, root: $1, progress: $2)
    }
    private(set) var unreadable: [String] = []
    /// Job lists that couldn't be read as one.
    private(set) var broken: [String] = []
    private(set) var loading = false
    private(set) var stopped = false
    private(set) var loadedAt: Date?
    private let removal = TrashFlow<Run>()
    var moveStopping: Bool { removal.moveStopping }
    var moveProgress: (done: Int, total: Int)? { removal.moveProgress }
    var canStopMove: Bool { trashing && removal.canStopMove }
    /// Ends the move before its next item. What already moved can be undone.
    func stopMove() { removal.stopMove() }
    var notice: Notice? { removal.notice }
    var chosen = Set<String>()
    var selection = Set<String>()
    /// What the user keeps elsewhere: Deep Clean's keep list and the paths
    /// kept in Projects. Tests use lists of their own.
    var protections: UserProtections = .live { didSet { keep = SharedKeep(protections: protections) } }
    private(set) var keep = SharedKeep(protections: .live)

    private typealias Run = FileTrashRun<StartupItem>

    private(set) var trashing: Bool {
        get { removal.isRunning }
        set { removal.isRunning = newValue }
    }
    /// The running load, move or Undo, so a caller can wait for it.
    private(set) var job: Task<Void, Never>? {
        get { removal.job }
        set { removal.job = newValue }
    }
    let fileScans = FileScanJobs()

    private let home: String
    private let root: String
    private let logURL: URL
    private let trash: TrashBackend
    /// Hears when a keep list is saved anywhere, to mark what's kept at once.
    @ObservationIgnored private var keepWatch: NSObjectProtocol?
    var jobs: TrashJobs {
        get { removal.jobs }
        set { removal.jobs = newValue }
    }

    init(home: String = Home.path, root: String = "", logURL: URL = CleanupLog.defaultURL, trash: TrashBackend = .live, edition: Edition = .current) {
        readLive = { edition.readsLaunchd ? LaunchdStatus.loaded() : nil }
        self.home = home
        self.root = root
        self.logURL = logURL
        self.trash = trash
        keepWatch = NotificationCenter.default.addObserver(forName: KeepChanges.name, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in await self?.reloadKept() }
        }
    }

    // MARK: Reading

    /// Reads the launch folders off the main thread. They hold a few dozen
    /// small files, so it's done again whenever the pane opens.
    func load() {
        guard !loading, !trashing else { return }
        liveRevision &+= 1
        loading = true
        stopped = false
        let (home, root) = (home, root)
        let p = ScanProgress()
        progress = p
        job = Task {
            let jobs = await Task.detached(priority: .userInitiated) { StartupItems.list(home: home, root: root) }.value
            if !p.isCancelled, loadedAt == nil { preview = jobs.items }
            let plugins = await Task.detached(priority: .userInitiated) { [readPlugins] in
                p.isCancelled ? StartupListing(items: []) : readPlugins(home, root, p)
            }.value
            progress = nil
            preview = []
            // A stopped look keeps what was listed before.
            guard !p.isCancelled else {
                stopped = true
                loading = false
                return
            }
            items = jobs.items + plugins.items
            unreadable = jobs.unreadable + plugins.unreadable
            broken = jobs.broken
            loadedAt = .now
            loading = false
            let paths = Set(items.map(\.path))
            chosen.formIntersection(paths)
            selection.formIntersection(paths)
            await reloadKept()
            await refreshLive()
        }
        fileScans.track(job)
    }

    /// What launchd has loaded now, by label; nil when it couldn't be asked
    /// (the App Sandbox can't). Only the user's own session is seen.
    private(set) var live: [String: LaunchdStatus.State]?
    @ObservationIgnored var readLive: @Sendable () -> [String: LaunchdStatus.State]?
    @ObservationIgnored private var liveRevision: UInt64 = 0

    /// Session status changes independently of the launch files. Never reload choices
    /// or walk plug-in folders just to update a process badge.
    func refreshLive() async {
        guard !loading, !trashing else { return }
        liveRevision &+= 1
        let revision = liveRevision
        let read = readLive
        let current = await Task.detached(priority: .utility) { read() }.value
        guard !Task.isCancelled, revision == liveRevision, !loading, !trashing else { return }
        if current != live { live = current }
    }

    /// The running look, which Stop ends.
    @ObservationIgnored private var progress: ScanProgress?

    func stop() { progress?.cancel() }

    /// Only the user's own agents can be moved; the others need an administrator.
    func isRemovable(_ item: StartupItem) -> Bool { item.scope == .user && !keep.protects(item.path) }

    var leftovers: Int { items.filter(\.programMissing).count }
    var chosenItems: [StartupItem] { items.filter { chosen.contains($0.path) } }

    // MARK: Choosing

    func toggle(_ path: String) {
        guard let item = items.first(where: { $0.path == path }), isRemovable(item) else { return }
        if chosen.contains(path) { chosen.remove(path) } else { chosen.insert(path) }
    }

    func choose(_ paths: some Sequence<String>) {
        let removable = Set(items.filter(isRemovable).map(\.path))
        chosen.formUnion(paths.filter(removable.contains))
    }

    /// The user's own agents whose program is gone: nothing can start them.
    func chooseLeftovers(in listed: [StartupItem]) { choose(listed.filter(\.programMissing).map(\.path)) }

    // MARK: Keep

    /// Reads the keep lists again and lets go of what they now keep.
    /// `refreshKept`, with the lists read off the main thread.
    func reloadKept() async {
        keep = await keep.reloaded()
        chosen = chosen.filter { !keep.protects($0) }
    }

    func refreshKept() {
        keep.reload()
        chosen = chosen.filter { !keep.protects($0) }
    }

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
        if chosen.isEmpty { return String(localized: "Choose at least one of your own login agents.") }
        if let why = keep.blocker { return why }
        if loading { return String(localized: "Wait for the list to load.") }
        if trashing { return String(localized: "Moving to the Trash…") }
        return nil
    }

    var canUndo: Bool { removal.canUndo() }
    func canUndo(run id: UUID) -> Bool { removal.canUndo(id) }

    /// Moves the chosen agents' files to the Trash, each checked again
    /// right before it moves. A job that's running keeps running until the
    /// next login; its file in the Trash can be put back.
    func trashChosen() {
        // The keep lists as they are now: what they keep stays, and a list
        // that can't be read stops the move.
        refreshKept()
        if let why = keep.blocker { show(Notice(text: why, canUndo: false)) }
        guard trashBlocker == nil else { return }
        let picked = chosenItems
        let kept = keep.gate
        let (home, backend) = (home, trash)
        trashing = true
        liveRevision &+= 1
        job = Task {
            let gate = TrashGate(still: {
                StartupItems.isStillRemovable($0, home: home) || Plugins.isStillRemovable($0, home: home)
            }, protections: kept)
            let outcome = await removal.move(picked.map(\.path), gate: gate, backend: backend)
            trashing = false
            let moved = Set(outcome.moved.map(\.original.path))
            let gone = picked.filter { moved.contains($0.path) }
            items.removeAll { moved.contains($0.path) }
            chosen.subtract(picked.map(\.path))
            let record = CleanupRecord(source: Self.source, items: gone.count, bytes: gone.reduce(0) { $0 + $1.bytes }, failed: outcome.failed.count)
            if !outcome.moved.isEmpty { removal.shelf.add(Run(id: record.id, records: outcome.moved, items: gone)) }
            CleanupLog.submit(record, to: logURL)
            var text = gone.isEmpty
                ? nothingMoved(outcome.failed)
                : String(localized: "Moved \(gone.count) startup items to the Trash. It takes effect at the next login")
            if picked.count > gone.count { text += String(localized: " · \(picked.count - gone.count) left alone") }
            show(Notice(text: text, canUndo: !gone.isEmpty))
        }
    }

    /// Puts a move back: the one of history record `id`, or the latest.
    @discardableResult
    func undoTrash(run id: UUID? = nil) -> Task<Void, Never>? {
        guard !trashing, let run = removal.runToRestore(id) else { return nil }
        trashing = true
        liveRevision &+= 1
        job = Task {
            let result = await removal.restoreFiles(run, path: \.path, bytes: \.bytes, logURL: logURL)
            trashing = false
            show(Notice(
                text: result.failedCount == 0
                    ? String(localized: "Restored \(result.restored.count) startup items")
                    : TrashNotice.partialRestore(restored: result.restored.count, failed: result.failedCount),
                canUndo: result.failedCount > 0,
                undoTarget: result.failedCount > 0 ? .run(run.id) : nil))
            load()
        }
        return job
    }

    private func show(_ notice: Notice) {
        removal.show(notice)
    }

    func dismissNotice() { removal.dismissNotice() }
}
