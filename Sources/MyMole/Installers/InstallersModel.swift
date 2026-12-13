import MyMoleDesign
import AppKit
import Foundation
import StorageKit
import Observation

/// State of the Installers pane: the installers found, which are chosen for
/// the Trash, and what the last move can undo. Lives on `AppModel`, so
/// leaving the pane mid-scan keeps the scan.
@MainActor
@Observable
final class InstallersModel {
    typealias Notice = TrashNotice

    /// Build once with the scan or saved result. Selection, menus and
    /// sidebar updates all read the same snapshot.
    private struct Index: Sendable {
        let files: [InstallerFile]
        var byPath: [String: InstallerFile] = [:]
        var total: Int64 = 0
        var incomplete = false

        init(_ files: [InstallerFile]) {
            self.files = files
            byPath.reserveCapacity(files.count)
            for file in files {
                byPath[file.path] = file
                total += file.bytes
                if file.incomplete { incomplete = true }
            }
        }
    }

    let filtered = OffMain<InstallersView.Listed>(.init())
    private var index = Index([]) {
        didSet {
            invalidateRows()
            recount()
            RetiredValue(oldValue).releaseLater()
        }
    }
    var files: [InstallerFile] { index.files }
    func file(at path: String) -> InstallerFile? { index.byPath[path] }
    private func invalidateRows() {
        dashboardRevision &+= 1
        filtered.reset(to: .init())
    }
    private(set) var dashboardRevision: UInt64 = 0
    private(set) var scanning = false
    private(set) var startedAt: Date?
    /// When the shown result was complete; nil before the first full scan.
    private(set) var scannedAt: Date?
    /// The list is the saved result of an earlier launch.
    private(set) var isStale = false
    private let removal = TrashFlow<Run>()
    var moveStopping: Bool { removal.moveStopping }
    var moveProgress: (done: Int, total: Int)? { removal.moveProgress }
    var canStopMove: Bool { trashing && removal.canStopMove }
    /// Ends the move before its next item. What already moved can be undone.
    func stopMove() { removal.stopMove() }
    var notice: Notice? { removal.notice }
    var chosen = Set<String>() { didSet { recount() } }
    var selection = Set<String>()
    /// What the user keeps elsewhere: Deep Clean's keep list and the paths
    /// kept in Projects. Tests use lists of their own.
    var protections: UserProtections = .live { didSet { keep = SharedKeep(protections: protections) } }
    private(set) var keep = SharedKeep(protections: .live) {
        didSet { if keep.kept != oldValue.kept || keep.ownPaths != oldValue.ownPaths { invalidateRows() } }
    }

    private(set) var locations: [InstallerLocation]

    /// Folders the user added to the search, by path.
    static let extraKey = "installers.extraFolders"
    static func extraLocations(in defaults: UserDefaults = .standard) -> [InstallerLocation] {
        (defaults.stringArray(forKey: extraKey) ?? []).filter { $0.hasPrefix("/") }.map { InstallerLocation(path: $0, depth: 2) }
    }
    var addedFolders: Set<String> { Set(Self.extraLocations().map(\.path)) }

    /// Adds a folder of the user's choice to the search and searches again.
    /// In the App Sandbox only folders in the home folder can be read.
    func addFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.message = String(localized: "Choose a folder to look for installers in, two levels deep")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let path = url.standardizedFileURL.path
        // Outside the home folder the sandbox needs the folder kept open.
        if !path.hasPrefix(Home.path + "/"), !ChosenFolders.shared.keep(url, for: .installers) {
            problem = String(localized: "MyMole couldn't keep access to that folder.")
            return
        }
        guard !locations.contains(where: { $0.path == path }) else { return }
        UserDefaults.standard.set(Array(addedFolders.union([path])).sorted(), forKey: Self.extraKey)
        locations.append(InstallerLocation(path: path, depth: 2))
        scan()
    }

    func removeFolder(_ path: String) {
        ChosenFolders.shared.release(path, for: .installers)
        UserDefaults.standard.set(Array(addedFolders.subtracting([path])).sorted(), forKey: Self.extraKey)
        locations.removeAll { $0.path == path }
        index = Index(files.filter { !$0.path.hasPrefix(path + "/") })
        chosen = chosen.filter { !$0.hasPrefix(path + "/") }
        scan()
    }

    /// Why adding a folder didn't work, until it's dismissed.
    var problem: String?
    private let base: URL
    private let logURL: URL
    /// A move that can still be put back, and the installers it took off the list.
    private typealias Run = FileTrashRun<InstallerFile>
    var undoLogID: UUID? { removal.latestID }
    var canUndo: Bool { removal.canUndo() }
    func canUndo(run id: UUID) -> Bool { removal.canUndo(id) }
    private var progress: ScanProgress?
    private let trash: TrashBackend
    /// Where its moves and Undos wait their turn among every pane's.
    /// Hears when a keep list is saved anywhere, to mark what's kept at once.
    @ObservationIgnored private var keepWatch: NSObjectProtocol?
    var jobs: TrashJobs {
        get { removal.jobs }
        set { removal.jobs = newValue }
    }
    private var scannedThisLaunch = false

    init(
        locations: [InstallerLocation] = InstallerFinder.defaultLocations() + InstallersModel.extraLocations(), base: URL = InstallerStore.defaultBase,
        logURL: URL = CleanupLog.defaultURL, trash: TrashBackend = .live
    ) {
        self.trash = trash
        self.locations = locations
        self.base = base
        self.logURL = logURL
        restoreJob = Task { [weak self] in
            let saved = await Task.detached(priority: .userInitiated) {
                InstallerStore.load(for: locations, base: base).map { (Index($0.files), $0.date) }
            }.value
            await self?.restore(saved)
        }
        keepWatch = NotificationCenter.default.addObserver(forName: KeepChanges.name, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in await self?.reloadKept() }
        }
    }

    /// Reading the saved result off the main actor, so a caller can wait for it.
    private(set) var restoreJob: Task<Void, Never>?

    /// Shows the saved result once read, unless a scan has started first:
    /// that scan's result, or its stop, decides what's shown.
    private func restore(_ saved: (Index, Date)?) async {
        guard let saved, !scannedThisLaunch, scannedAt == nil else { return }
        index = saved.0
        scannedAt = saved.1
        isStale = true
        await reloadKept()
    }

    // MARK: Scanning

    /// A complete result younger than this isn't scanned again when the
    /// pane opens; Rescan always scans.
    static let freshFor: TimeInterval = 10 * 60

    let fileScans = FileScanJobs()
    private(set) var scanJob: Task<Void, Never>? {
        didSet { fileScans.track(scanJob) }
    }

    var needsScan: Bool {
        guard scannedThisLaunch, let at = scannedAt else { return true }
        return Date().timeIntervalSince(at) >= Self.freshFor
    }

    func scanIfNeeded() {
        guard !scanning, needsScan else { return }
        scan()
    }

    func scan(background: Bool = false) {
        // The list mustn't change under a move or Undo; it's scanned after.
        guard !trashing else {
            scanAfterTrash = true
            return
        }
        progress?.cancel()
        let p = ScanProgress()
        progress = p
        scannedThisLaunch = true
        scanning = true
        startedAt = .now
        let locations = locations
        scanJob = Task.detached(priority: PerformanceLevel.inEffect().priority(background: background)) { [weak self] in
            let found = await ScanBudget.shared.walk(background: background, progress: p) { InstallerFinder.list(in: locations, progress: p) }
            await self?.finished(found.map { (Index($0.files), $0) }, run: p)
        }
    }

    func stop() { progress?.cancel() }

    /// Only a complete scan replaces the list and is saved.
    private func finished(_ result: (Index, InstallerListing)?, run: ScanProgress) async {
        guard run === progress else { return }
        scanning = false
        progress = nil
        guard !run.isCancelled, let (snapshot, found) = result else { return }
        index = snapshot
        scannedAt = .now
        isStale = false
        unreadableFolders = found.unreadable
        chosen = chosen.filter { index.byPath[$0] != nil }
        selection = selection.filter { index.byPath[$0] != nil }
        await reloadKept()
        let locations = locations
        let base = base
        // In the order the scans finished, so an older one never lands last.
        StoreWrites.submit { InstallerStore.save(found, locations: locations, base: base) }
    }

    /// Folders the last scan couldn't read: installers there aren't shown.
    private(set) var unreadableFolders: [String] = []

    // MARK: Reading

    var totalBytes: Int64 { index.total }
    var hasIncomplete: Bool { index.incomplete }
    var chosenFiles: [InstallerFile] { files.filter { chosen.contains($0.path) } }
    private(set) var chosenBytes: Int64 = 0
    private func recount() {
        chosenBytes = chosen.reduce(0) { $0 + (index.byPath[$1]?.bytes ?? 0) }
    }

    // MARK: Choosing

    /// What's kept can't be chosen.
    func toggle(_ path: String) {
        if chosen.contains(path) { chosen.remove(path) } else if !keep.protects(path) { chosen.insert(path) }
    }

    func choose(_ paths: some Sequence<String>) { chosen.formUnion(paths.filter { !keep.protects($0) }) }

    func chooseAll() { chosen = Set(files.map(\.path).filter { !keep.protects($0) }) }

    // MARK: Keep

    /// Reads the keep lists again and lets go of what they now keep.
    func refreshKept() {
        keep.reload()
        chosen = chosen.filter { !keep.protects($0) }
    }

    /// `refreshKept`, with the lists read off the main thread.
    func reloadKept() async {
        keep = await keep.reloaded()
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

    /// Why the chosen installers can't go to the Trash right now, if so.
    var trashBlocker: String? {
        if chosen.isEmpty { return String(localized: "Choose at least one installer.") }
        if let why = keep.blocker { return why }
        if scanning { return String(localized: "Wait for the scan to finish.") }
        if trashing { return String(localized: "Moving to the Trash…") }
        return nil
    }

    private(set) var trashing: Bool {
        get { removal.isRunning }
        set { removal.isRunning = newValue }
    }
    /// The running move or Undo, so a caller can wait for it.
    private(set) var trashJob: Task<Void, Never>? {
        get { removal.job }
        set { removal.job = newValue }
    }

    /// Moves the chosen installers to the Trash off the main thread. Each one
    /// is checked again right before it moves, so a file replaced or moved
    /// since the scan is left alone.
    func trashChosen() {
        // The keep lists as they are now: what they keep stays, and a list
        // that can't be read stops the move.
        refreshKept()
        if let why = keep.blocker { show(Notice(text: why, canUndo: false)) }
        guard trashBlocker == nil else { return }
        let picked = chosenFiles
        let kept = keep.gate
        let locations = locations
        let backend = trash
        let byPath = Dictionary(picked.map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a })
        trashing = true
        trashJob = Task {
            let gate = TrashGate(still: { path in
                byPath[path].map { InstallerFinder.isStillInstaller($0, in: locations) } ?? false
            }, protections: kept)
            let outcome = await removal.move(picked.map(\.path), gate: gate, backend: backend)
            applyTrash(outcome, picked: picked)
        }
    }

    /// A scan asked for while a move or Undo ran.
    private var scanAfterTrash = false

    private func startScanAfterTrash() {
        guard scanAfterTrash else { return }
        scanAfterTrash = false
        scan()
    }

    private func applyTrash(_ outcome: TrashOutcome, picked: [InstallerFile]) {
        trashing = false
        defer { startScanAfterTrash() }
        let moved = Set(outcome.moved.map(\.original.path))
        let gone = picked.filter { moved.contains($0.path) }
        index = Index(files.filter { !moved.contains($0.path) })
        chosen.subtract(picked.map(\.path))
        let record = CleanupRecord(
            source: CleanupSource.installers.rawValue, items: gone.count, bytes: gone.reduce(0) { $0 + $1.bytes }, failed: outcome.failed.count)
        if !outcome.moved.isEmpty { removal.shelf.add(Run(id: record.id, records: outcome.moved, items: gone)) }
        CleanupLog.submit(record, to: logURL)
        let skipped = picked.count - gone.count
        var text = gone.isEmpty && !outcome.failed.isEmpty
            ? nothingMoved(outcome.failed)
            : String(localized: "Moved \(gone.count) installers (\(fmt(gone.reduce(0) { $0 + $1.bytes }))) to the Trash")
        if skipped > 0 { text += String(localized: " · \(skipped) left alone") }
        show(Notice(text: text, canUndo: !gone.isEmpty))
    }

    /// Puts a move back, off the main thread: the one of history record
    /// `id`, or the latest.
    @discardableResult
    func undoTrash(run id: UUID? = nil) -> Task<Void, Never>? {
        guard !trashing, let run = removal.runToRestore(id) else { return nil }
        trashing = true
        trashJob = Task {
            let result = await removal.restoreFiles(run, path: \.path, bytes: \.bytes, logURL: logURL)
            trashing = false
            defer { startScanAfterTrash() }
            index = Index((files + result.restored).sorted { $0.bytes != $1.bytes ? $0.bytes > $1.bytes : $0.path < $1.path })
            show(Notice(
                text: result.failedCount == 0
                    ? String(localized: "Restored \(result.restored.count) installers")
                    : TrashNotice.partialRestore(restored: result.restored.count, failed: result.failedCount),
                canUndo: result.failedCount > 0,
                undoTarget: result.failedCount > 0 ? .run(run.id) : nil))
        }
        return trashJob
    }

    private func show(_ notice: Notice) {
        removal.show(notice, resumeUndo: true)
    }

    func dismissNotice() { removal.dismissNotice() }
}

private func fmt(_ b: Int64) -> String { ByteCountFormatter.string(fromByteCount: b, countStyle: .file) }
