import MyMoleDesign
import AppKit
import StorageKit
import Observation

/// State of the Deep Clean pane: caches, logs and tool downloads found by
/// MyMole's own rules, what's chosen, the user's keep list, and what the
/// last move can undo. Lives on `AppModel`, so leaving the pane keeps it.
@MainActor
@Observable
final class DeepCleanModel {
    typealias Notice = TrashNotice

    let filtered = OffMain<DeepCleanRows>(.init())
    /// The sheets' models, kept while the app runs: their removals outlive the pane.
    let developerTools: DevToolsModel
    let cloudDownloads: CloudDownloadsModel
    private(set) var rowsRevision: UInt64 = 0

    private func invalidateRows(keepVisible: Bool = false) {
        rowsRevision &+= 1
        if keepVisible && !filtered.value.rows.isEmpty {
            filtered.invalidateKeepingValue()
        } else {
            filtered.reset(to: .init())
        }
    }

    private(set) var candidates: [CleanCandidate] = []
    private(set) var dashboardRevision: UInt64 = 0

    /// Only a scan may bridge two populated snapshots. Moves, Undo and
    /// changes to protection rules immediately discard the old rows.
    private func replaceCandidates(_ items: [CleanCandidate], refreshing: Bool = false) {
        candidates = items
        dashboardRevision &+= 1
        invalidateRows(keepVisible: refreshing && !items.isEmpty)
        inUseKnown = [:]
        var totals: [CleanCategory: Int64] = [:]
        var incomplete = false
        for item in items {
            totals[item.category, default: 0] += item.bytes
            incomplete = incomplete || item.incomplete
        }
        categoryBytes = totals
        hasIncomplete = incomplete
        totalBytes = totals.values.reduce(0, +)
        recount()
    }
    private(set) var scanning = false
    private(set) var trashing: Bool {
        get { removal.isRunning }
        set { removal.isRunning = newValue }
    }
    private(set) var startedAt: Date?
    /// While scanning: how far it has come, 0 to 1.
    private(set) var scanFraction: Double?
    /// While the first scan runs and nothing is listed yet: what it has
    /// found so far, shown but not offered for choosing until it's complete.
    private(set) var preview: [CleanCandidate] = [] {
        didSet {
            previewBytes = preview.reduce(0) { $0 + $1.bytes }
            if !preview.isEmpty { rowsRevision &+= 1 }
            else if !oldValue.isEmpty && candidates.isEmpty { invalidateRows() }
        }
    }
    private(set) var previewBytes: Int64 = 0
    private(set) var scannedAt: Date?
    /// The list is the saved result of an earlier launch, or something
    /// changed since it was measured.
    private(set) var isStale = false
    private let removal = TrashFlow<Run>()
    var moveStopping: Bool { removal.moveStopping }
    var moveProgress: (done: Int, total: Int)? { removal.moveProgress }
    var canStopMove: Bool { trashing && removal.canStopMove }
    /// Ends the move before its next item. What already moved can be undone.
    func stopMove() { removal.stopMove() }
    var notice: Notice? { removal.notice }
    /// Current activity while visible; newly active caches lose their old choices.
    private(set) var running: Set<String> = [] {
        didSet { if running != oldValue { inUseKnown = [:]; rowsRevision &+= 1 } }
    }
    /// Whether each listed item is in use, worked out once for the apps and
    /// tools running now. The list asks for every row each time it is drawn,
    /// and an answer takes the rules of every tool.
    @ObservationIgnored private var inUseKnown: [String: Bool] = [:]
    /// Places the last scan couldn't read, such as app containers without
    /// Full Disk Access: what's there isn't listed.
    private(set) var unreadablePlaces: [String] = []
    private(set) var keepFile: KeepListFile {
        didSet { if keepFile.list != oldValue.list { dashboardRevision &+= 1; invalidateRows() } }
    }
    var keep: CleanKeepList { keepFile.list }
    /// Paths kept in Projects, as last read: shown as kept and never chosen.
    /// The move reads the project rules again itself.
    private(set) var keptInProjects = CleanKeepList() {
        didSet { if keptInProjects != oldValue { dashboardRevision &+= 1; invalidateRows() } }
    }
    /// Kept here or in Projects: itself, inside something kept, or holding it.
    func isKept(_ path: String) -> Bool { keep.protects(path) || keptInProjects.protects(path) }

    /// Why `c` is chosen or not, in the words the list and its explanation use.
    func choiceReason(_ c: CleanCandidate) -> String {
        if keep.protects(c.path) { return String(localized: "Not chosen: it's on your keep list.") }
        if keptInProjects.protects(c.path) { return String(localized: "Not chosen: it's kept in Projects, or holds something that is.") }
        if isRunning(c) { return String(localized: "Not chosen: the app it belongs to is open.") }
        if isJustWritten(c) { return String(localized: "Not chosen: something wrote to it in the last few minutes.") }
        if c.safety == .review { return String(localized: "Not chosen for you: look at it first.") }
        return chosen.contains(c.path) ? String(localized: "Chosen: it's rebuilt by itself.") : String(localized: "Rebuilt by itself; you unticked it.")
    }
    /// Set when the keep list couldn't be read: nothing is moved until it can.
    var keepError: Problem? { keepFile.readError }
    /// Set when the user's change to the list couldn't be saved: nothing is
    /// moved until it is, or the change is given up.
    var keepSaveError: Problem? { keepFile.saveError }
    var chosen = Set<String>() {
        didSet {
            if chosen != oldValue { choiceMade = true }
            recount()
        }
    }
    /// The safe items were chosen once this launch, or the user has chosen:
    /// from then on no scan ticks anything by itself.
    @ObservationIgnored private var choiceMade = false
    var selection = Set<String>()

    let home: String
    /// Temporary folders outside the home folder to look in as well, by
    /// their real paths; none unless the app names them.
    let temporary: [String]
    /// The temporary folders are being looked through, after the scan
    /// itself is in: they hold far more files than the caches, so what was
    /// found in the home folder is shown and can be chosen meanwhile, and
    /// neither the launch's other scans nor Smart Scan wait for them.
    private(set) var lookingInTemporary = false
    private(set) var temporaryJob: Task<Void, Never>? {
        didSet { fileScans.track(temporaryJob) }
    }
    @ObservationIgnored private var temporaryRun: ScanProgress?
    @ObservationIgnored private var temporaryDeferred = false
    /// Looks through the temporary folders; tests hold it to see what waits.
    @ObservationIgnored var findTemporary: @Sendable ([String], ScanProgress) -> TemporaryListing = {
        CleanScanner.temporary(in: $0, progress: $1, workers: PerformanceLevel.inEffect().workers(background: true), inUse: ProcessPaths.inUse())
    }
    /// Where the running programs are at work, read again right before a
    /// temporary item moves; tests give their own.
    @ObservationIgnored var programsAtWork: @Sendable () -> Set<String>? = { ProcessPaths.inUse() }
    /// The room taken in the temporary folders by what's still in use and
    /// so isn't listed, so the list doesn't read as all there is.
    private(set) var temporaryInUse: Int64 = 0
    private let base: URL
    private let keepURL: URL
    /// Where the project rules are saved.
    private let projectRules: URL
    private let logURL: URL
    private let runningApps: @MainActor () -> Set<String>
    /// Names of command-line tools running, nil when they can't be read.
    private let runningTools: @Sendable () -> Set<String>?
    @ObservationIgnored private var activityRevision: UInt64 = 0
    private(set) var tools: Set<String>? = [] {
        didSet { if tools != oldValue { inUseKnown = [:]; rowsRevision &+= 1 } }
    }
    private var progress: ScanProgress?
    /// The running scan was started ahead of need, not by the user.
    @ObservationIgnored private var scanInBackground = false
    /// A move that can still be put back: what moved, the entries it
    /// took off the list, and what each freed, by where it was.
    private struct Run: UndoableRun {
        let id: UUID
        var records: [TrashRecord]
        var candidates: [CleanCandidate]
        var sizes: [String: Int64]
    }

    /// The history record of the move Undo would put back.
    var undoLogID: UUID? { removal.latestID }
    /// Something from the last move can still be put back, and nothing else runs.
    var canUndo: Bool { removal.canUndo() }
    /// Whether the move of this history record can still be put back.
    func canUndo(run id: UUID) -> Bool { removal.canUndo(id) }
    private let trash: TrashBackend
    /// Where its moves and Undos wait their turn among every pane's.
    var jobs: TrashJobs {
        get { removal.jobs }
        set { removal.jobs = newValue }
    }
    private var scannedThisLaunch = false

    /// A cache written this recently is probably in use by something
    /// running in the background, which the check for running apps can't
    /// see: it's left unticked, as a running app's is.
    nonisolated static let quietFor: TimeInterval = 10 * 60
    let quiet: TimeInterval

    init(
        home: String = Home.path, temporary: [String] = [], base: URL = CleanStore.defaultBase, keepURL: URL = CleanKeepList.defaultURL,
        logURL: URL = CleanupLog.defaultURL,
        runningApps: @escaping @MainActor () -> Set<String> = {
            #if SMOKE
            return []
            #else
            Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
            #endif
        },
        runningTools: @escaping @Sendable () -> Set<String>? = RunningTools.names,
        trash: TrashBackend = .live, projectRules: URL = ProjectStore.defaultBase,
        quietFor: TimeInterval = DeepCleanModel.quietFor
    ) {
        self.trash = trash
        self.quiet = quietFor
        self.projectRules = projectRules
        self.home = home
        self.temporary = temporary
        self.base = base
        self.keepURL = keepURL
        self.logURL = logURL
        developerTools = DevToolsModel(logURL: logURL)
        cloudDownloads = CloudDownloadsModel(logURL: logURL)
        self.runningApps = runningApps
        self.runningTools = runningTools
        keepFile = KeepListFile(url: keepURL)
        restoreJob = Task { [weak self] in
            let saved = await Task.detached(priority: .userInitiated) { CleanStore.load(home: home, base: base) }.value
            self?.restore(saved)
        }
        // Kept in another pane or in Projects: marked here at once.
        keepWatch = NotificationCenter.default.addObserver(forName: KeepChanges.name, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.keptElsewhereChanged() }
        }
    }

    @ObservationIgnored private var keepWatch: NSObjectProtocol?

    private func keptElsewhereChanged() {
        if !keepFile.hasUnsavedChange { keepFile.reload() }
        let rules = projectRules
        Task {
            let kept = await Task.detached(priority: .utility) { (try? ProjectStore.loadRules(base: rules))?.keepPaths }.value
            if let kept { keptInProjects = CleanKeepList(paths: kept) }
            chosen = chosen.filter { !isKept($0) }
        }
    }

    /// Reading the saved result off the main actor, so a caller can wait for it.
    private(set) var restoreJob: Task<Void, Never>?

    /// Shows the saved result once read, unless a scan has started first:
    /// that scan's result, or its stop, decides what's shown.
    private func restore(_ saved: CleanStore.Saved?) {
        guard let saved, !scannedThisLaunch, scannedAt == nil else { return }
        replaceCandidates(saved.candidates)
        scannedAt = saved.date
        isStale = true
    }

    // MARK: Scanning

    static let freshFor: TimeInterval = 10 * 60
    let fileScans = FileScanJobs()
    private(set) var scanJob: Task<Void, Never>? {
        didSet { fileScans.track(scanJob) }
    }

    var needsScan: Bool {
        guard scannedThisLaunch, !isStale, let at = scannedAt else { return true }
        return Date().timeIntervalSince(at) >= Self.freshFor
    }

    func scanIfNeeded() {
        guard !scanning else { return }
        // A scan started ahead of need left the temporary folders for when
        // the pane is opened: nothing at launch reads them.
        if temporaryDeferred, !lookingInTemporary, !trashing {
            temporaryDeferred = false
            lookInTemporary(background: false)
        }
        if needsScan { scan() }
    }

    func scan(background: Bool = false) {
        // The list mustn't change under a move or Undo; it's scanned after.
        guard !trashing else {
            scanAfterTrash = (scanAfterTrash ?? true) && background
            return
        }
        progress?.cancel()
        temporaryRun?.cancel()
        let p = ScanProgress()
        progress = p
        scannedThisLaunch = true
        scanning = true
        scanInBackground = background
        activityRevision &+= 1
        startedAt = .now
        scanFraction = 0
        preview = []
        let home = home
        let level = PerformanceLevel.inEffect()
        let workers = level.workers(background: background)
        let lookUpTools = runningTools
        let projectRules = projectRules
        let steps = LatestOnly<CleanScanStep> { [weak self] step in self?.stepped(step, run: p) }
        scanJob = Task.detached(priority: level.priority(background: background)) { [weak self] in
            let found = await ScanBudget.shared.walk(background: background, progress: p) {
                CleanScanner.list(home: home, progress: p, workers: workers, onStep: { steps.send($0) })
            }
            // Reading every process's arguments is slow; it's done here, not on the main thread.
            let tools = p.isCancelled ? nil : lookUpTools()
            // Nil when the rules can't be read: what was known stays shown,
            // and a move stops on them by itself.
            let kept = p.isCancelled ? nil : (try? ProjectStore.loadRules(base: projectRules))?.keepPaths
            await self?.finished(found, run: p, tools: tools, keptInProjects: kept, background: background)
        }
    }

    func stop() {
        progress?.cancel()
        temporaryRun?.cancel()
    }

    /// The second, slower look, once the scan's own result is on screen. Its
    /// finds join the list unticked; an earlier look's stay until then.
    private func lookInTemporary(background: Bool) {
        temporaryRun?.cancel()
        guard !temporary.isEmpty else { return }
        let run = ScanProgress()
        temporaryRun = run
        lookingInTemporary = true
        let (roots, find) = (temporary, findTemporary)
        // Below the scans someone waits on, and behind them for a slot.
        temporaryJob = Task.detached(priority: .utility) { [weak self] in
            let found = await ScanBudget.shared.walk(background: true, progress: run) { find(roots, run) }
            await self?.foundTemporary(found, run: run)
        }
    }

    private func foundTemporary(_ found: TemporaryListing?, run: ScanProgress) {
        guard run === temporaryRun else { return }
        temporaryRun = nil
        lookingInTemporary = false
        guard !run.isCancelled, let found else { return }
        // The list mustn't change under a move or Undo: the look is made
        // again once that's done.
        guard !trashing else {
            temporaryDeferred = true
            return
        }
        temporaryInUse = found.inUseBytes
        let marked = Set(candidates.lazy.filter(isLikelyInUse).map(\.path))
        guard !candidates.lazy.filter({ $0.category == .temporary }).elementsEqual(found.candidates) else { return }
        replaceCandidates(CleanScanner.ordered(candidates.filter { $0.category != .temporary } + found.candidates), refreshing: true)
        pruneChoices(markedBefore: marked)
        selection.formIntersection(Set(candidates.map(\.path)))
    }

    private func stepped(_ step: CleanScanStep, run: ScanProgress) {
        guard run === progress, scanning else { return }
        scanFraction = step.fraction
        if candidates.isEmpty { preview = step.found }
    }

    /// A scan asked for while a move or Undo ran, and whether nobody is
    /// waiting on it: one asked for by the user counts over a background one.
    private var scanAfterTrash: Bool?

    private func startScanAfterTrash() {
        guard let background = scanAfterTrash else {
            // No scan waits, which would look itself: a look through the
            // temporary folders that ended under the move is made now.
            if temporaryDeferred, !lookingInTemporary, !scanning {
                temporaryDeferred = false
                lookInTemporary(background: false)
            }
            return
        }
        scanAfterTrash = nil
        scan(background: background)
    }

    /// Only a complete scan replaces the list. The first scan of a launch
    /// chooses the safe items of apps that aren't running, unless the user
    /// has already chosen from the saved list. Later ones only take choices
    /// away: of what's gone, and of what came into use since the last.
    private func finished(_ listing: CleanListing?, run: ScanProgress, tools found_tools: Set<String>?, keptInProjects kept: Set<String>?,
                          background: Bool = false) {
        guard run === progress else { return }
        scanning = false
        progress = nil
        scanFraction = nil
        guard !run.isCancelled, let listing else { preview = []; return }
        if let kept { keptInProjects = CleanKeepList(paths: kept) }
        // What the last look in the temporary folders found stays listed until the next one is in.
        let found = CleanScanner.ordered(listing.candidates + candidates.filter { $0.category == .temporary })
        let marked = Set(candidates.lazy.filter(isLikelyInUse).map(\.path))
        replaceCandidates(found, refreshing: true)
        preview = []
        unreadablePlaces = listing.unreadable
        scannedAt = .now
        isStale = false
        running = runningApps()
        tools = found_tools
        let paths = Set(found.map(\.path))
        if choiceMade {
            pruneChoices(markedBefore: marked)
        } else {
            chosen = Set(found.filter(isDefaultChoice).map(\.path))
            choiceMade = true
        }
        selection.formIntersection(paths)
        let home = home
        let base = base
        // In the order the scans finished, so an older one never lands last.
        // What's in the temporary folders isn't saved: it's looked for again each time.
        StoreWrites.submit { CleanStore.save(listing, home: home, base: base) }
        // A scan nobody waits on, as at launch, reads only the home folder:
        // the temporary folders are looked through once the pane is opened.
        if background {
            temporaryDeferred = !temporary.isEmpty
        } else {
            temporaryDeferred = false
            lookInTemporary(background: false)
        }
    }

    /// Drops choices of what's no longer listed, and of what has come into
    /// use since it was chosen; one the user made on a marked row stands.
    private func pruneChoices(markedBefore marked: Set<String>) {
        let kept = chosen
        chosen = Set(candidates.lazy.filter { kept.contains($0.path) && (marked.contains($0.path) || !self.isLikelyInUse($0)) }.map(\.path))
    }

    func isDefaultChoice(_ c: CleanCandidate) -> Bool {
        c.safety == .safe && !isLikelyInUse(c) && !isKept(c.path)
    }

    /// Marked as running or in use in the list: only the user ticks it.
    private func isLikelyInUse(_ c: CleanCandidate) -> Bool { isRunning(c) || isJustWritten(c) }

    /// Changed within `quietFor` of the scan that found it.
    func isJustWritten(_ c: CleanCandidate) -> Bool {
        (scannedAt ?? .now).timeIntervalSince(c.modified) < quiet
    }

    /// In use by an app or command-line tool running at the last check.
    func isRunning(_ c: CleanCandidate) -> Bool {
        // Read first, so a view that asks is drawn again when what runs changes.
        let (apps, tools) = (running, tools)
        if let known = inUseKnown[c.path] { return known }
        let answer = Self.inUse(c, home: home, apps: apps, tools: tools)
        inUseKnown[c.path] = answer
        return answer
    }

    func refreshActivity() async {
        guard !trashing else { return }
        let current = runningApps()
        if running != current {
            let before = activeChoices()
            running = current
            unchooseNewlyActive(before: before)
        }
        guard !scanning else { return }
        let revision = activityRevision
        let read = runningTools
        let found = await Task.detached(priority: .utility) { read() }.value
        guard !Task.isCancelled, revision == activityRevision, !scanning, !trashing else { return }
        guard tools != found else { return }
        let beforeTools = activeChoices()
        tools = found
        unchooseNewlyActive(before: beforeTools)
    }

    private func activeChoices() -> Set<String> {
        guard !chosen.isEmpty else { return [] }
        return Set(candidates.lazy.filter { self.chosen.contains($0.path) && self.isRunning($0) }.map(\.path))
    }

    private func unchooseNewlyActive(before: Set<String>) {
        let opening = activeChoices().subtracting(before)
        if !opening.isEmpty { chosen.subtract(opening) }
    }

    nonisolated static func inUse(_ c: CleanCandidate, home: String, apps: Set<String>, tools: Set<String>?) -> Bool {
        (c.owner.map(apps.contains) ?? false) || CleanRules.inUse(c.path, home: home, running: tools)
    }

    // MARK: Reading

    private(set) var totalBytes: Int64 = 0
    private(set) var hasIncomplete = false
    private var categoryBytes: [CleanCategory: Int64] = [:]
    var chosenCandidates: [CleanCandidate] { candidates.filter { chosen.contains($0.path) } }
    private(set) var chosenBytes: Int64 = 0
    private func recount() {
        let paths = chosen
        chosenBytes = paths.isEmpty ? 0 : candidates.reduce(0) { $0 + (paths.contains($1.path) ? $1.bytes : 0) }
    }

    func bytes(_ category: CleanCategory) -> Int64 {
        categoryBytes[category] ?? 0
    }

    // MARK: Choosing

    func toggle(_ path: String) {
        if chosen.contains(path) {
            chosen.remove(path)
        } else if !isKept(path) {
            chosen.insert(path)
        }
    }

    func choose(_ paths: some Sequence<String>) { chosen.formUnion(paths.filter { !isKept($0) }) }

    func chooseSafe() { chosen = Set(candidates.filter(isDefaultChoice).map(\.path)) }

    func choose(category: CleanCategory) {
        choose(candidates.filter { $0.category == category }.map(\.path))
    }

    // MARK: Keep list

    /// Reads the keep list again, and saves a change still waiting.
    func reloadKeepList() { keepFile.reload() }

    /// Gives up a change to the keep list that couldn't be saved.
    func discardKeepChange() { guard !trashing else { return }; keepFile.discardChange() }

    /// Never offers these for cleaning again. Not saved means nothing is
    /// moved until it is.
    func keepAlways(_ paths: [String]) {
        changeKeep(keep: paths, stop: [])
        chosen = chosen.filter { !isKept($0) }
    }

    func stopKeeping(_ paths: [String]) {
        changeKeep(keep: [], stop: paths)
    }

    /// Saved onto the list as it is on disk now, so another window's change
    /// isn't lost. A running move reads the file before each item, so the
    /// list only changes between runs.
    private func changeKeep(keep add: [String], stop remove: [String]) {
        guard !trashing else {
            show(Notice(text: String(localized: "Wait for the move to finish before changing the keep list."), canUndo: false))
            return
        }
        keepFile.change(keep: add, stop: remove)
        if let why = keepFile.readError {
            show(Notice(text: String(localized: "The keep list couldn't be read, so the change isn't saved yet: \(why.description)"), canUndo: false))
        } else if let why = keepFile.saveError {
            show(Notice(text: String(localized: "Couldn't save the keep list: \(why.description)"), canUndo: false))
        }
    }

    // MARK: Trash

    var trashBlocker: String? {
        if let why = keepFile.blocker { return why }
        if chosen.isEmpty { return String(localized: "Choose at least one item.") }
        if scanning { return String(localized: "Wait for the scan to finish.") }
        if trashing { return String(localized: "Moving to the Trash…") }
        return nil
    }

    /// Moves the chosen items to the Trash off the main thread. The keep
    /// list is read again from disk first and every item is checked against
    /// the rules again; a list that can't be read stops the whole run. Caches
    /// of apps running at that moment are left alone.
    func trashChosen() {
        guard !trashing, !scanning, !chosen.isEmpty else { return }
        trashing = true
        activityRevision &+= 1
        let savedKeep = keepFile
        let projectRules = projectRules
        let lookUpTools = runningTools
        let all = chosenCandidates
        let (home, temporary, programsAtWork) = (home, temporary, programsAtWork)
        let keepURL = keepURL
        let backend = trash
        let jobs = jobs
        let job = jobs.prepare(.moveToTrash)
        let progress = removal.beginMove(job, total: all.count)
        Task {
            _ = await jobs.begin(job)
            defer {
                jobs.end(job)
                removal.endMove(job)
            }
            let (reloaded, projects) = await Task.detached(priority: .userInitiated) {
                var reloaded = savedKeep
                reloaded.reload()
                let projects = try? ProjectStore.loadRules(base: projectRules)
                return (reloaded, projects)
            }.value
            keepFile = reloaded
            if let why = reloaded.blocker {
                trashing = false
                show(Notice(text: String(localized: "Nothing was moved: \(why.prefix(1).lowercased() + why.dropFirst())"), canUndo: false))
                startScanAfterTrash()
                return
            }
            guard let projects else {
                trashing = false
                show(Notice(text: String(localized: "Nothing was moved: your project rules couldn't be read."), canUndo: false))
                startScanAfterTrash()
                return
            }
            keptInProjects = CleanKeepList(paths: projects.keepPaths)
            let fresh = CleanKeepList(paths: reloaded.list.paths.union(keptInProjects.paths))
            var plan: [(CleanCandidate, [String])] = []
            var moved: [TrashRecord] = []
            var failed: [(path: String, reason: String)] = []
            var sizes: [String: Int64] = [:]
            for c in all {
                // Stop or a quit stops the job: what's left stays, and what went is recorded below.
                if job.isStopped { break }
                defer { progress.add(1) }
                // An app or tool may start at any point in the run, so each
                // item is checked against what's running right before it goes.
                let apps = runningApps()
                running = apps
                let step = await Task.detached(priority: .userInitiated) { () -> (paths: [String], outcome: TrashOutcome, sizes: [String: Int64], tools: Set<String>?) in
                    let tools = lookUpTools()
                    let none = TrashOutcome(moved: [], failed: [])
                    guard !Self.inUse(c, home: home, apps: apps, tools: tools) else { return ([], none, [:], tools) }
                    let paths = CleanScanner.trashPaths(for: c, keep: fresh)
                    guard !paths.isEmpty else { return ([], none, [:], tools) }
                    // Each path goes only while the item still meets the rules
                    // and the keep list as it is now protects none of it. The
                    // rules are read once for the item; the item is checked for each path.
                    let targets = c.category == .temporary ? nil : CleanRules.targets(home: home)
                    let gate = TrashGate(
                        still: { _ in
                            CleanScanner.isStillCandidate(c.path, home: home, temporary: temporary,
                                                          inUse: c.category == .temporary ? programsAtWork() : nil, targets: targets)
                        },
                        protections: {
                            let kept = try UserProtections.kept(keepList: keepURL, projectBase: projectRules)
                            return { kept.protects($0) }
                        })
                    let outcome = job.moveToTrash(paths, through: gate, backend: backend)
                    // What really went: the item at its measured size when it
                    // went itself, anything else measured where it landed,
                    // a file by its blocks and a folder by its tree.
                    var sizes: [String: Int64] = [:]
                    for r in outcome.moved {
                        sizes[r.original.path] = r.original.path == c.path
                            ? c.bytes : StorageScanner.sizeOnDisk(r.trashed.path, workers: 1) ?? 0
                    }
                    return (paths, outcome, sizes, tools)
                }.value
                tools = step.tools
                guard !step.paths.isEmpty else { continue }
                plan.append((c, step.paths))
                moved += step.outcome.moved
                failed += step.outcome.failed
                sizes.merge(step.sizes) { a, _ in a }
            }
            applyTrash(TrashOutcome(moved: moved, failed: failed), plan: plan, picked: all, sizes: sizes)
        }
    }

    private func applyTrash(_ outcome: TrashOutcome, plan: [(CleanCandidate, [String])], picked: [CleanCandidate], sizes: [String: Int64]) {
        trashing = false
        defer { startScanAfterTrash() }
        let moved = Set(outcome.moved.map(\.original.path))
        // Gone whole: every path planned for it moved, and it didn't keep anything back.
        let gone = plan.filter { c, paths in
            paths.allSatisfy(moved.contains) && (!c.contentsOnly || !isKept(c.path))
        }.map(\.0)
        let partly = plan.filter { _, paths in paths.contains(where: moved.contains) }.map(\.0.path)
        let goneSet = Set(gone.map(\.path))
        replaceCandidates(candidates.filter { !goneSet.contains($0.path) })
        if partly.count > gone.count { isStale = true }
        chosen.subtract(picked.map(\.path))
        let freed = sizes.values.reduce(0, +)
        let record = CleanupRecord(source: CleanupSource.deepClean.rawValue, items: outcome.moved.count, bytes: freed, failed: outcome.failed.count)
        CleanupLog.submit(record, to: logURL)
        if !outcome.moved.isEmpty {
            removal.shelf.add(Run(id: record.id, records: outcome.moved, candidates: gone, sizes: sizes))
        }
        let skipped = picked.count - plan.count
        var text = outcome.moved.isEmpty && !outcome.failed.isEmpty
            ? nothingMoved(outcome.failed) : String(localized: "Moved \(fmt(freed)) to the Trash")
        if !outcome.moved.isEmpty && !outcome.failed.isEmpty { text += String(localized: " · \(outcome.failed.count) couldn't be moved") }
        if skipped > 0 { text += String(localized: " · \(skipped) left alone") }
        show(Notice(text: text, canUndo: !outcome.moved.isEmpty))
    }

    /// The running Undo, so a caller can wait for it.
    private(set) var undoJob: Task<Void, Never>? {
        get { removal.job }
        set { removal.job = newValue }
    }

    /// Puts a move back, off the main thread: the one of history record
    /// `id`, or the latest.
    @discardableResult
    func undoTrash(run id: UUID? = nil) -> Task<Void, Never>? {
        guard !trashing, let run = removal.runToRestore(id) else { return nil }
        trashing = true
        activityRevision &+= 1
        undoJob = Task {
            let result = await removal.restore(run)
            trashing = false
            applyUndo(result, to: run)
            // A scan under way may have passed these before they came back:
            // it starts over, so its result has them.
            if scanning { scanAfterTrash = (scanAfterTrash ?? true) && scanInBackground }
            startScanAfterTrash()
        }
        return undoJob
    }

    private func applyUndo(_ result: TrashRestoration, to run: Run) {
        let back = Set(result.restoredPaths)
        // Only what really came back returns to the list, unless a scan
        // since the move has found it again.
        let listed = Set(candidates.map(\.path))
        let returned = run.candidates.filter { c in !listed.contains(c.path) && back.contains { $0 == c.path || $0.hasPrefix(c.path + "/") } }
        replaceCandidates((candidates + returned).sorted { $0.bytes != $1.bytes ? $0.bytes > $1.bytes : $0.path < $1.path })
        result.record(bytes: back.reduce(0) { $0 + (run.sizes[$1] ?? 0) }, in: logURL)
        // Emptied folders were never removed from the list; their sizes are
        // right again only once measured.
        isStale = true
        var remaining = run
        remaining.records = result.failed
        remaining.sizes = run.sizes.filter { !back.contains($0.key) }
        remaining.candidates = run.candidates.filter { c in
            result.failedPaths.contains { $0 == c.path || $0.hasPrefix(c.path + "/") }
        }
        removal.shelf.keepRemainder(remaining)
        show(result.notice)
    }

    private func show(_ notice: Notice) {
        removal.show(notice, resumeUndo: true)
    }

    func dismissNotice() { removal.dismissNotice() }
}

private func fmt(_ b: Int64) -> String { ByteCountFormatter.string(fromByteCount: b, countStyle: .file) }
