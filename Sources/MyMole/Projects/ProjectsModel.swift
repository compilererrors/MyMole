import AppKit
import StorageKit
import SwiftUI

/// State of the Projects pane: every project's footprint, what grew since
/// the last scan, what's chosen for the Trash, and what the last move can
/// undo. Lives on `AppModel`, so leaving the pane mid-scan keeps the scan.
@MainActor
@Observable
final class ProjectsModel {
    /// Only data last changed before this is chosen.
    enum Age: Int, CaseIterable, Identifiable {
        case any = 0, week = 7, month = 30, quarter = 90, year = 365
        var id: Int { rawValue }

        var title: String {
            switch self {
            case .any: String(localized: "Any Age")
            case .week: String(localized: "Older than 1 Week")
            case .month: String(localized: "Older than 1 Month")
            case .quarter: String(localized: "Older than 3 Months")
            case .year: String(localized: "Older than 1 Year")
            }
        }

        var cutoff: Date? { self == .any ? nil : Date().addingTimeInterval(-Double(rawValue) * 86_400) }
    }

    struct Notice: Equatable {
        let text: String
        let canUndo: Bool
        /// Shown until it's closed, so what it says can be read.
        var stays = false
    }

    /// An entry with what it belongs to, for totals and undo. A part is a
    /// folder or file inside an entry, chosen on its own.
    struct Chosen {
        let project: String
        let item: FootprintItem
        let entry: FootprintEntry
        var part = false
    }

    private(set) var footprints: [ProjectFootprint] = [] {
        didSet { choiceIndex = nil }
    }
    private(set) var scanning = false
    private(set) var measuredCount = 0
    /// When the shown result was complete; nil before the first full scan.
    private(set) var scannedAt: Date?
    private(set) var history: [String: [ProjectStore.Sample]] = [:]
    private(set) var notice: Notice?
    /// The user's corrections: folders to clean that MyMole missed, and
    /// things it offers that must never be cleaned.
    private(set) var rules = ProjectRules()
    let pins: PinnedItems
    let ruleConfirmations: ConfirmationSettings
    var pendingRule: RuleChange?
    /// Set when the saved rules couldn't be read: nothing is moved, and the
    /// file isn't saved over, until they can be.
    private(set) var rulesError: Problem?
    private(set) var trashing = false
    /// Projects being measured again after their rules changed.
    private(set) var rescanning = Set<String>()

    var roots: [String] {
        didSet { defaults.set(roots, forKey: "projects.roots") }
    }
    /// Projects selected in the list.
    var selection = Set<String>() {
        didSet { if selection != oldValue { folderFocus = nil } }
    }
    struct FolderFocus: Equatable, Sendable {
        let project: String
        let entry: String
        let path: String
    }
    var folderFocus: FolderFocus?
    private(set) var refreshingContents: FolderFocus?
    @ObservationIgnored private(set) var contentsRefreshJob: Task<Void, Never>?
    @ObservationIgnored private var contentsRefreshProgress: ScanProgress?
    @ObservationIgnored private var contentsRefreshOwner: UUID?
    @ObservationIgnored var scanContentsForRefresh: @Sendable (String, ScanProgress, Int, FileKind?) -> ScanResult = {
        StorageScanner.scan(path: $0, progress: $1, workers: $2, inheritedKind: $3)
    }
    var refreshing: Bool { scanning || !rescanning.isEmpty || refreshingContents != nil }
    var refreshTitle: String {
        if currentFolderFocus != nil { return String(localized: "Refresh Current Folder") }
        if selection.count == 1, selection.first.flatMap(footprint) != nil { return String(localized: "Refresh Current Project") }
        return String(localized: "Scan All Projects")
    }
    private var currentFolderFocus: FolderFocus? {
        guard selection.count == 1, let focus = folderFocus, selection.contains(focus.project),
              footprint(focus.project)?.items.contains(where: { $0.entries.contains(where: { $0.path == focus.entry }) }) == true,
              focus.path == focus.entry || focus.path.hasPrefix(focus.entry + "/") else { return nil }
        return focus
    }
    var age: Age = .any {
        didSet { if age != oldValue { chosen = [] } }
    }
    /// Paths chosen for the Trash: entries, or folders and files inside them.
    var chosen = Set<String>() {
        didSet {
            choiceIndex = nil
            // Nothing chosen: nothing is left out of anything either.
            if chosen.isEmpty && !excluded.isEmpty { excluded = [] }
        }
    }
    // The choice state below is changed only by ProjectsModel+Choices.swift,
    // which is why it isn't private.

    /// Paths left out of a chosen folder: the folder goes, these stay. One
    /// path stands for everything inside it, however many entries surround
    /// it, and something inside it can be chosen again.
    var excluded = Set<String>() {
        didSet { choiceIndex = nil }
    }
    /// Sizes of chosen parts, noted when they were chosen.
    @ObservationIgnored var partInfo: [String: FootprintEntry] = [:]
    /// Counts part sizes measured after they were chosen, so totals redraw.
    var partSizes = 0
    @ObservationIgnored var choiceIndex: ChoiceIndex?
    /// Folder → its small files, as read when their row was ticked.
    @ObservationIgnored var smallFiles: [String: Set<String>] = [:]
    @ObservationIgnored var readingSmallFiles = Set<String>()
    @ObservationIgnored var readSmallFiles: @Sendable (String) -> [FootprintEntry]? = { SmallFileList.read(in: $0) }
    /// What's inside entries the user opened, measured on demand; the most
    /// recent few are kept.
    var contents: [String: Folder] = [:]
    var contentsRevision = 0
    /// Entries being measured. Not observed: the outline asks for contents
    /// from its data source while SwiftUI updates it, and nothing draws this.
    @ObservationIgnored var loadingContents: [String: UUID] = [:]
    @ObservationIgnored var contentsOrder: [String] = []
    @ObservationIgnored var contentsVersions: [String: Int] = [:]
    @ObservationIgnored var readContents: @Sendable (String, Int) -> Folder = { StorageScanner.scan(path: $0, workers: $1).root }

    private var progress: ScanProgress?
    /// The running scan was started ahead of need, not by the user.
    private var scanInBackground = false
    /// A move that can still be put back, the entries it took, and whether
    /// putting it back needs a scan (items kept in part were around it).
    private struct Run: UndoableRun {
        let id: UUID
        var records: [TrashRecord]
        var entries: [Chosen]
        var needsScan: Bool
    }

    private var shelf = UndoShelf<Run>()
    /// The move an Undo works on: one History asked for, or else the latest.
    private var target: UUID?
    private var undone: Run? { target.flatMap(shelf.run) ?? shelf.latest }
    private var undoRecords: [TrashRecord] {
        get { undone?.records ?? [] }
        set { if let id = undone?.id { shelf.update(id) { $0.records = newValue } } }
    }
    private var undoEntries: [Chosen] {
        get { undone?.entries ?? [] }
        set { if let id = undone?.id { shelf.update(id) { $0.entries = newValue } } }
    }
    private var undoNeedsScan: Bool {
        get { undone?.needsScan ?? false }
        set { if let id = undone?.id { shelf.update(id) { $0.needsScan = newValue } } }
    }
    /// The history record of the move Undo would put back.
    var undoLogID: UUID? { undone?.id }
    /// Something from the last move can still be put back, and nothing else runs.
    var canUndo: Bool { !undoRecords.isEmpty && !trashing }
    /// Whether the move of this history record can still be put back.
    func canUndo(run id: UUID) -> Bool { !(shelf.run(id)?.records.isEmpty ?? true) && !trashing }
    private var scannedThisLaunch = false

    /// Where results, history and rules are saved, the searched folders,
    /// and the cleanup history; tests use their own.
    private let base: URL
    private let defaults: UserDefaults
    private let logURL: URL
    /// Deep Clean's keep list: what it keeps stays here too.
    private let keepList: URL
    /// What Deep Clean keeps, as last read: shown locked and never chosen.
    /// The move reads the list again itself.
    private(set) var keptInDeepClean = CleanKeepList()

    /// Whitelisted here or kept in Deep Clean, including descendants. A folder that
    /// only holds something kept can still be chosen: it goes around it.
    func isKeptElsewhere(_ path: String) -> Bool {
        if rules.protects(path) || keptInDeepClean.paths.contains(where: { path == $0 || path.hasPrefix($0 + "/") }) { return true }
        // A name rule applies inside this entry, never to unrelated ancestors
        // outside the project, such as a similarly named search root.
        guard !rules.keepNames.isEmpty, let top = owner(of: path)?.entry.path else { return false }
        var parent = path
        while parent.count > top.count {
            parent = (parent as NSString).deletingLastPathComponent
            if rules.keepNames.contains((parent as NSString).lastPathComponent) { return true }
        }
        return false
    }

    /// For tests: these footprints and no saved roots or results; rules
    /// are saved in `base`, and Deep Clean's keep list is one of the test's
    /// own there unless given.
    init(footprints: [ProjectFootprint], base: URL, defaults: UserDefaults, logURL: URL, keepList: URL? = nil) {
        self.base = base
        self.defaults = defaults
        pins = PinnedItems(defaults: defaults)
        ruleConfirmations = ConfirmationSettings(defaults: defaults)
        self.logURL = logURL
        self.keepList = keepList ?? base.appending(path: "deep-clean-keep.json")
        roots = []
        self.footprints = footprints
        reloadRules()
    }

    init(
        base: URL = ProjectStore.defaultBase, defaults: UserDefaults = .standard, logURL: URL = CleanupLog.defaultURL,
        keepList: URL = CleanKeepList.defaultURL
    ) {
        self.base = base
        self.defaults = defaults
        pins = PinnedItems(defaults: defaults)
        ruleConfirmations = ConfirmationSettings(defaults: defaults)
        self.logURL = logURL
        self.keepList = keepList
        roots = defaults.stringArray(forKey: "projects.roots") ?? ProjectFinder.defaultRoots()
        // The rules stay read here: nothing may be moved before it's known
        // whether they could be read. They're small; the results aren't.
        reloadRules()
        restored = false
        let roots = roots
        restoreJob = Task { [weak self] in
            let (history, last) = await Task.detached(priority: .userInitiated) {
                (ProjectStore.loadHistory(base: base), ProjectStore.loadLast(roots: roots, base: base))
            }.value
            self?.restore(history: history, last: last)
        }
    }

    /// Reading the saved results off the main actor, so a caller can wait
    /// for them. Nil for the test initializer, which has nothing to read.
    private(set) var restoreJob: Task<Void, Never>?
    private var restored = true
    /// A launch scan asked for before the saved result was read, which
    /// decides whether it's needed.
    private var scanWhenRestored: Bool?

    /// Shows the saved result once read, unless a scan has started first;
    /// then runs the launch scan that waited for it.
    private func restore(history saved: [String: [ProjectStore.Sample]], last: ProjectStore.Saved?) {
        restored = true
        if history.isEmpty { history = saved }
        if let last, !scannedThisLaunch, scannedAt == nil {
            footprints = last.footprints
            scannedAt = last.date
        }
        if let background = scanWhenRestored {
            scanWhenRestored = nil
            scanIfNeeded(background: background)
        }
    }

    // MARK: Scanning

    /// A complete result younger than this is shown as it is, not measured
    /// again at launch or when the pane opens; Rescan always measures.
    static let freshFor: TimeInterval = 10 * 60
    /// How long a result counts as fresh at this responsiveness; nil never.
    @ObservationIgnored var freshWindow: @MainActor (TimeInterval) -> TimeInterval? = { Responsiveness.current().freshWindow($0) }

    /// The running scan, so launch work can wait for it before starting the
    /// next heavy job.
    private(set) var scanJob: Task<Void, Never>?

    /// Once per launch, unless the last complete result is still fresh: the
    /// pane opens on the last result and refreshes. `background` is for a
    /// scan nobody is waiting on yet, which uses fewer threads.
    func scanIfNeeded(background: Bool = false) {
        guard restored else {
            scanWhenRestored = background
            return
        }
        guard !scannedThisLaunch, !refreshing else { return }
        if let window = freshWindow(Self.freshFor), let at = scannedAt, Date().timeIntervalSince(at) < window { return }
        scan(background: background)
    }

    func scan(background: Bool = false) {
        // The tree mustn't change under a move or Undo that's using it;
        // the move scans again itself when it ends.
        guard !trashing else {
            scanAfterTrash = true
            return
        }
        cancelContentsRefresh()
        rescanTasks.values.forEach { $0.cancel() }
        rescanTasks = [:]
        progress?.cancel()
        let p = ScanProgress()
        progress = p
        reloadKeptElsewhere()
        rescanJobs = [:]
        rescanning = []
        scannedThisLaunch = true
        scanning = true
        scanInBackground = background
        measuredCount = 0
        let roots = roots
        let rules = rules
        let level = PerformanceLevel.inEffect()
        let workers = level.workers(background: background)
        // Projects walks every project folder, so even a scan someone waits
        // on stays a step below the other panes.
        let list = listProjects
        scanJob = Task.detached(priority: level.priority(background: true)) { [weak self] in
            // The walk blocks until it's done: on a thread of its own, not one of the shared task threads.
            let all = await ScanBudget.onOwnThread {
                list(
                    roots, rules, p, workers,
                    { found in
                        DispatchQueue.main.async { MainActor.assumeIsolated { self?.found(found, run: p) } }
                    },
                    { done in
                        DispatchQueue.main.async { MainActor.assumeIsolated { self?.measured(done, run: p) } }
                    })
            }
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.finished(all, run: p) } }
        }
    }

    /// Finds and measures every project; tests hold it to keep a scan under
    /// way, on projects of their own.
    @ObservationIgnored var listProjects: @Sendable (
        _ roots: [String], _ rules: ProjectRules, _ progress: ScanProgress, _ workers: Int,
        _ onFound: ([ProjectFootprint]) -> Void, _ onProject: (ProjectFootprint) -> Void
    ) -> ProjectListing = {
        ProjectScanner.list(roots: $0, rules: $1, progress: $2, workers: $3, onFound: $4, onProject: $5)
    }

    /// Memory macOS asked back: a scan started ahead of need stops, and the
    /// pane scans again when it's opened. The last complete result stays.
    func relieveMemory() {
        guard scanning, scanInBackground else { return }
        stop()
        scannedThisLaunch = false
    }

    func stop() {
        progress?.cancel()
        cancelContentsRefresh()
        rescanTasks.values.forEach { $0.cancel() }
        rescanTasks = [:]
        rescanJobs = [:]
        rescanning = []
    }

    func refreshCurrent() {
        guard !trashing, !refreshing else { return }
        if let focus = currentFolderFocus { refreshFolder(focus) }
        else if selection.count == 1, let id = selection.first, footprint(id) != nil { refreshProject(id) }
        else { scan() }
    }

    func refreshProject(_ id: String) {
        guard !trashing, !refreshing, footprint(id) != nil else { return }
        clearChoice(in: [id])
        rescan(id)
    }

    func refreshFolder(_ focus: FolderFocus) {
        guard !trashing, !refreshing,
              let footprint = footprint(focus.project),
              let entry = footprint.items.flatMap(\.entries).first(where: { $0.path == focus.entry }),
              focus.path == focus.entry || focus.path.hasPrefix(focus.entry + "/") else { return }
        let previous = contents[focus.entry]
        guard focus.path == focus.entry || previous?.find(path: focus.path) != nil else { return }
        let run = UUID()
        let p = ScanProgress()
        loadingContents[focus.entry] = run
        refreshingContents = focus
        contentsRefreshProgress = p
        contentsRefreshOwner = run
        let read = scanContentsForRefresh
        let level = PerformanceLevel.inEffect()
        let workers = level.workers(background: false)
        let kind = previous?.find(path: focus.path)?.inheritedKind
        contentsRefreshJob = Task { [weak self] in
            let measured = await Task.detached(priority: level.priority(background: false)) {
                await ScanBudget.shared.walk(background: false, progress: p) {
                    let result = read(focus.path, p, workers, kind)
                    guard !p.isCancelled, !result.cancelled, !result.root.unreadable, result.deniedPaths.isEmpty else { return nil as Folder? }
                    if focus.path == focus.entry { return result.root }
                    return previous?.replacingSubtree(at: focus.path, with: result.root, stop: { p.isCancelled })
                } ?? nil
            }.value
            guard let self, contentsRefreshOwner == run else {
                if let measured { RetiredValue(measured).releaseLater() }
                return
            }
            contentsRefreshOwner = nil
            refreshingContents = nil
            contentsRefreshProgress = nil
            contentsRefreshJob = nil
            guard loadingContents[focus.entry] == run else {
                if let measured { RetiredValue(measured).releaseLater() }
                return
            }
            loadingContents[focus.entry] = nil
            guard !Task.isCancelled, !p.isCancelled else { return }
            guard let measured else {
                show(Notice(text: String(localized: "This folder couldn't be fully read. Its previous scan stays."), canUndo: false))
                return
            }
            guard let position = footprints.firstIndex(where: { $0.id == focus.project }), footprints[position] == footprint else {
                RetiredValue(measured).releaseLater()
                return
            }
            let old = RetiredValue(contents[focus.entry])
            contents[focus.entry] = measured
            contentsVersions[focus.entry, default: 0] += 1
            contentsOrder.removeAll { $0 == focus.entry }
            contentsOrder.append(focus.entry)
            while contentsOrder.count > Self.keptContents {
                contents.removeValue(forKey: contentsOrder.removeFirst())
            }
            contentsRevision += 1
            let replacement = FootprintEntry(path: entry.path, bytes: measured.size, modified: measured.latestChange, isDirectory: true, reclaim: measured.reclaim)
            let items = footprint.items.map { item in
                FootprintItem(id: item.id, category: item.category, title: item.title, location: item.location,
                              attribution: item.attribution, entries: item.entries.map { $0.path == entry.path ? replacement : $0 })
            }
            footprints[position] = ProjectFootprint(project: footprint.project, items: items,
                                                     measured: footprint.measured, incomplete: footprint.incomplete)
            let touching = { (path: String) in path == focus.path || path.hasPrefix(focus.path + "/") || focus.path.hasPrefix(path + "/") }
            chosen = chosen.filter { !touching($0) }
            partInfo = partInfo.filter { !touching($0.key) }
            partSizes += 1
            prune()
            old.releaseLater()
        }
    }

    private func cancelContentsRefresh() {
        contentsRefreshProgress?.cancel()
        contentsRefreshJob?.cancel()
        if let focus = refreshingContents, loadingContents[focus.entry] == contentsRefreshOwner { loadingContents[focus.entry] = nil }
        contentsRefreshOwner = nil
        contentsRefreshProgress = nil
        contentsRefreshJob = nil
        refreshingContents = nil
    }

    /// The projects are known: keep what the last scan measured inside each
    /// folder until it's measured again, with the outside data fresh.
    private func found(_ found: [ProjectFootprint], run: ScanProgress) {
        guard run === progress else { return }
        let old = Dictionary(footprints.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        footprints = found.map { f in
            guard let o = old[f.id] else { return f }
            return ProjectFootprint(
                project: f.project, items: o.items.filter { $0.attribution == .inside } + f.items, measured: false)
        }
        prune()
    }

    private func measured(_ f: ProjectFootprint, run: ScanProgress) {
        guard run === progress, let i = footprints.firstIndex(where: { $0.id == f.id }) else { return }
        dropContents(touching: footprints[i].items.flatMap(\.entries).map(\.path))
        footprints[i] = f
        measuredCount += 1
        prune()
    }

    /// Only a complete scan is saved, and becomes the base for growth.
    private func finished(_ listing: ProjectListing, run: ScanProgress) {
        guard run === progress else { return }
        scanning = false
        progress = nil
        guard !run.isCancelled else { return }
        footprints = listing.footprints
        scannedAt = Date()
        prune()
        // Saved off the main thread; only the newest complete scan lands.
        incomplete = !listing.isComplete
        unreadablePlaces = listing.unreadable
        let roots = roots
        let base = base
        saveGeneration += 1
        let generation = saveGeneration
        Task {
            let history = await withCheckedContinuation { cont in
                Self.saves.async { cont.resume(returning: ProjectStore.save(listing, roots: roots, base: base)) }
            }
            if generation == saveGeneration { self.history = history }
        }
    }

    private var saveGeneration = 0
    /// The last scan couldn't read a searched folder, a place outside the
    /// projects or part of one, so what it shows may be short of projects
    /// or sizes, and it didn't replace the last complete result.
    private(set) var incomplete = false
    /// The folders the last scan couldn't read even though they're there:
    /// what's in them isn't listed.
    private(set) var unreadablePlaces: [String] = []
    /// Saves run one at a time, in the order the scans finished.
    private static let saves = DispatchQueue(label: "mymole.projects-save", qos: .utility)

    /// Chosen paths and selected rows that no longer exist.
    private func prune() {
        let kept = chosen.filter { owner(of: $0) != nil }
        if kept.count != chosen.count { chosen = kept }
        tidyExcluded()
        selection.formIntersection(Set(footprints.map(\.id)))
    }

    // MARK: Reading

    func footprint(_ id: String) -> ProjectFootprint? { footprints.first { $0.id == id } }

    /// Change of the project's total over about the last day, and since when.
    func growth(_ id: String) -> (bytes: Int64, since: Date)? { ProjectStore.growth(history[id] ?? []) }

    var totalBytes: Int64 { footprints.reduce(0) { $0 + $1.bytes } }
    var freeableBytes: Int64 { footprints.reduce(Reclaim()) { $0 + $1.removableReclaim }.bytes }
    var outsideBytes: Int64 { footprints.reduce(0) { $0 + $1.outsideBytes } }

    func count(_ heat: Heat) -> Int { footprints.filter { Heat($0.lastActivity) == heat }.count }

    /// Every heat's count in one pass over the projects.
    func heatCounts() -> [Heat: Int] {
        var counts: [Heat: Int] = [:]
        for f in footprints { counts[Heat(f.lastActivity), default: 0] += 1 }
        return counts
    }

    func bytes(_ category: FootprintCategory) -> Int64 { footprints.reduce(0) { $0 + $1.bytes(category) } }

    // MARK: Choosing

    /// Every chosen entry, with the item and project it belongs to.
    /// What goes: each chosen path that isn't already inside another
    /// chosen one, sized without what's left out of it.
    var chosenEntries: [Chosen] {
        guard !chosen.isEmpty else { return [] }
        // Asked for several times a redraw: worked out once per choice.
        _ = (partSizes, excluded.isEmpty, footprints.isEmpty)
        if let known = index.entries { return known }
        let ix = index
        let entries: [Chosen] = chosen.sorted().compactMap { p in
            guard let o = owner(of: p), marker(above: p, top: o.entry.path)?.chosen != true else { return nil }
            let base = p == o.entry.path ? o.entry : partInfo[p] ?? FootprintEntry(path: p, bytes: 0, modified: .distantPast)
            let left = ix.leftOut[p] ?? 0
            if left == 0 && p == o.entry.path { return o }
            // What's left out may free less than it takes, so the rest is
            // counted to free at least the difference.
            let reclaim = left == 0 ? base.reclaim : base.reclaim.map { Reclaim(bytes: $0.bytes - left) }
            let entry = FootprintEntry(path: p, bytes: max(0, base.bytes - left), modified: base.modified, isDirectory: base.isDirectory, reclaim: reclaim)
            return Chosen(project: o.project, item: o.item, entry: entry, part: true)
        }
        choiceIndex?.entries = entries
        return entries
    }

    /// Paths left out of `path` when it goes.
    func excluded(inside path: String) -> [String] {
        excluded.filter { $0.hasPrefix(path + "/") }
    }

    var chosenBytes: Int64 { chosenEntries.reduce(0) { $0 + $1.entry.bytes } }
    /// What moving the chosen entries frees: clones of files that stay free nothing.
    var chosenFrees: Int64 { Self.frees(chosenEntries) }

    nonisolated static func frees(_ entries: [Chosen]) -> Int64 {
        min(entries.reduce(0) { $0 + $1.entry.bytes }, entries.reduce(Reclaim()) { $0 + $1.entry.freeing }.bytes)
    }

    /// The item's entries that the age filter lets through.
    func eligible(_ item: FootprintItem) -> [FootprintEntry] {
        item.removable ? item.entries(olderThan: age.cutoff).filter { !isKeptElsewhere($0.path) } : []
    }

    enum Check { case off, mixed, on }

    func check(_ item: FootprintItem) -> Check {
        guard let counts = index.perItem[item.id] else { return .off }
        if counts.whole == 0 && !counts.parts { return .off }
        return !counts.parts && counts.whole >= eligible(item).count ? .on : .mixed
    }

    /// Off or partly chosen: everything the age filter allows goes. Fully
    /// chosen: nothing does.
    func toggle(_ item: FootprintItem) {
        if check(item) == .on {
            clear(item)
        } else {
            clear(item)
            choose(eligible(item).map(\.path))
        }
    }

    /// Chooses whole entries; whatever was chosen or left out inside them
    /// is part of them again.
    private func choose(_ entries: [String]) {
        guard !entries.isEmpty else { return }
        let picked = Set(entries)
        let inside = { (p: String) in picked.contains { p.hasPrefix($0 + "/") } }
        var c = chosen.filter { !inside($0) }
        c.formUnion(picked)
        excluded = excluded.filter { !inside($0) && !picked.contains($0) }
        chosen = c
    }

    private func clear(_ item: FootprintItem) {
        let mine = { (p: String) in self.owner(of: p)?.item.id == item.id }
        excluded = excluded.filter { !mine($0) }
        chosen = chosen.filter { !mine($0) }
    }

    func setListedItems(_ items: [FootprintItem], checked: Bool) {
        guard !trashing, !scanning else { return }
        let items = items.filter(\.removable)
        let ids = Set(items.map(\.id))
        let mine = { (path: String) in self.owner(of: path).map { ids.contains($0.item.id) } == true }
        excluded = excluded.filter { !mine($0) }
        chosen = chosen.filter { !mine($0) }
        if checked { choose(items.flatMap { eligible($0).map(\.path) }) }
    }

    /// Chooses the rebuildable data (dependencies, build output, caches) of
    /// the given projects, and the folders the user added for cleaning,
    /// within the age filter.
    /// Anything changed within this long is likely in use and is never
    /// chosen automatically; it can still be ticked by hand.
    static let recentlyActive: TimeInterval = 7 * 86_400

    func chooseRebuildable(in ids: some Collection<String>, now: Date = Date()) {
        var recent = 0
        var byName = 0
        for id in ids {
            guard let f = footprint(id) else { continue }
            for item in f.items where item.category.rebuildable || item.category == .marked {
                // Tied by a name alone, it may be another project's: ticked by hand only.
                guard item.attribution != .nameMatch else {
                    byName += 1
                    continue
                }
                let entries = eligible(item)
                let old = entries.filter { now.timeIntervalSince($0.modified) > Self.recentlyActive }
                recent += entries.count - old.count
                choose(old.map(\.path))
            }
        }
        var left: [String] = []
        if recent > 0 { left.append(String(localized: "\(recent) items changed in the last week")) }
        if byName > 0 { left.append(String(localized: "\(byName) groups matched by name only")) }
        if !left.isEmpty {
            show(Notice(text: String(localized: "Left unchosen: \(left.formatted(.list(type: .and))); tick them yourself if they can go"), canUndo: false))
        }
    }

    private(set) var choosingUnused = false
    @ObservationIgnored var openedSince: UnusedChoice.Opened = UnusedChoice.spotlightOpened
    /// What Choose Unused found, until the user confirms or cancels.
    var unusedOffer: UnusedOffer?

    /// Every removable entry in the given projects that the age filter allows and
    /// nothing keeps. Entries tied by a name alone may be another project's, so they
    /// are ticked by hand only. What tools rebuild, and what the user blacklisted,
    /// may go from inside a working copy; the rest only from outside one.
    private func unusedCandidates(in ids: some Collection<String>) -> [UnusedChoice.Candidate] {
        ids.compactMap(footprint).flatMap { f in
            f.items.filter { $0.removable && $0.attribution != .nameMatch }.flatMap { item in
                eligible(item).map {
                    UnusedChoice.Candidate(path: $0.path, lastChange: $0.modified, isFolder: $0.isDirectory != false,
                                           rebuildable: item.category.rebuildable || item.category == .marked)
                }
            }
        }
    }

    /// Finds the entries nothing has changed or opened for `days` and offers
    /// them; nothing is ticked until `acceptUnused`.
    func chooseUnused(in ids: some Collection<String>, days: Int = UnusedChoice.days(), now: Date = Date()) async {
        guard !trashing, !choosingUnused else { return }
        let ids = Array(ids)
        let list = unusedCandidates(in: ids)
        let cutoff = UnusedChoice.cutoff(days: days, now: now)
        let openedSince = openedSince
        choosingUnused = true
        defer { choosingUnused = false }
        let found = await Task.detached(priority: .userInitiated) { UnusedChoice.unused(list, since: cutoff, opened: openedSince) }.value
        guard !trashing else { return }
        guard let found else {
            show(Notice(text: UnusedFailure.noAnswer.text, canUndo: false))
            return
        }
        let paths = stillUnused(found, in: ids)
        guard !paths.isEmpty else {
            show(Notice(text: String(localized: "Nothing here has gone unused for \(UnusedChoice.daysText(days))."), canUndo: false))
            return
        }
        let picked = Set(paths)
        let bytes = ids.compactMap(footprint).flatMap { $0.items.flatMap(\.entries) }
            .filter { picked.contains($0.path) }.reduce(Int64(0)) { $0 + $1.bytes }
        unusedOffer = UnusedOffer(paths: paths, bytes: bytes, days: days, scope: ids)
    }

    /// A scan or a rule change since the offer may have replaced or kept some entries.
    private func stillUnused(_ paths: [String], in ids: [String]) -> [String] {
        let still = Set(unusedCandidates(in: ids).map(\.path))
        return paths.filter(still.contains)
    }

    func acceptUnused(_ offer: UnusedOffer) {
        defer { unusedOffer = nil }
        guard !trashing else { return }
        choose(stillUnused(offer.paths, in: offer.scope))
    }

    func clearChoice(in ids: some Collection<String>) {
        for id in ids {
            guard let f = footprint(id) else { continue }
            for item in f.items { clear(item) }
        }
    }

    // MARK: Trash

    /// Why nothing can be moved now, or nil. A running scan replaces the
    /// list when it ends, so a move waits for it, as in the other panes.
    var trashBlocker: String? {
        if rulesError != nil { return String(localized: "Your project rules couldn't be read") }
        if scanning || refreshingContents != nil { return String(localized: "Wait for the scan to finish.") }
        if trashing { return String(localized: "Moving to the Trash…") }
        return nil
    }

    /// Moves the chosen entries to the Trash off the main thread. The rules
    /// are read again from disk first, and a list that can't be read stops
    /// the run. Whatever is kept stays, even inside a chosen folder: the
    /// folder stays and everything around the kept items goes.
    func trashChosen() {
        let picked = chosenEntries
        guard !picked.isEmpty, !trashing else { return }
        // A scan that started after the move was asked for would put back
        // in the list what the move takes out of it.
        guard !scanning, refreshingContents == nil else {
            show(Notice(text: String(localized: "Nothing was moved: a scan is running. Try again when it's done."), canUndo: false))
            return
        }
        trashing = true
        let base = base
        let keepList = keepList
        let current = rules
        // What the user left out of a chosen folder stays, like a kept path.
        let picks = picked.map {
            (path: $0.entry.path, project: $0.project, worktree: $0.item.category == .worktrees,
             file: $0.entry.isDirectory == false, leftOut: excluded.isEmpty ? [] : excluded(inside: $0.entry.path))
        }
        let backend = trashBackend
        let guardPath = guardPath
        let guardFiles = guardFiles
        Task {
            let job = await jobs.begin(.moveToTrash)
            defer { jobs.end(job) }
            let loaded = await Task.detached(priority: .userInitiated) { () -> Result<(ProjectRules, CleanKeepList), Problem> in
                let onDisk: ProjectRules
                do { onDisk = try ProjectStore.loadRules(base: base) }
                catch { return .failure(Problem(.projectRules, error)) }
                do { return .success((onDisk, try CleanKeepList.load(from: keepList))) }
                catch { return .failure(Problem(.keepList, error)) }
            }.value
            guard case .success(let (onDisk, deepKeep)) = loaded else {
                trashing = false
                if case .failure(let why) = loaded {
                    if why.code?.area == .projectRules { rulesError = why }
                    show(Notice(text: why.code?.area == .projectRules
                        ? String(localized: "Nothing was moved: your project rules couldn't be read.")
                        : String(localized: "Nothing was moved: Deep Clean's keep list couldn't be read."), canUndo: false))
                }
                if scanAfterTrash { scanAfterTrash = false; scan() }
                return
            }
            rulesError = nil
            keptInDeepClean = deepKeep
            var merged = current.merging(onDisk)
            merged.keepPaths.formUnion(deepKeep.paths)
            let guarding = merged
            let (plan, held, outcome) = await Task.detached(priority: .userInitiated) {
                // The picks never overlap: one inside another sits in
                // something the outer one leaves out.
                var plan: [String: [String]] = [:]
                var held: [String: String] = [:]
                // Files are checked together, folders one by one.
                for (project, files) in Dictionary(grouping: picks.filter { $0.file && !$0.worktree }, by: \.project) {
                    held.merge(guardFiles(files.map(\.path), project)) { a, _ in a }
                }
                for p in picks {
                    if held[p.path] != nil { continue }
                    if !p.file || p.worktree, let why = guardPath(p.path, p.project, p.worktree) {
                        held[p.path] = why
                    } else {
                        var rules = guarding
                        rules.keepPaths.formUnion(p.leftOut)
                        plan[p.path] = rules.trashPaths(for: p.path)
                    }
                }
                // Each planned path goes only while it's still inside its chosen
                // folder with no link on the way, and the rules as they are now keep none of it.
                let owner = Dictionary(plan.flatMap { top, paths in paths.map { ($0, top) } }, uniquingKeysWith: { a, _ in a })
                let gate = TrashGate(
                    still: { p in
                        owner[p].map { top in (p == top || p.hasPrefix(top + "/")) && Trasher.noLinksBetween(top, and: p) } ?? false
                    },
                    protections: {
                        var read = current.merging(try ProjectStore.loadRules(base: base))
                        read.keepPaths.formUnion(try CleanKeepList.load(from: keepList).paths)
                        read.keepPaths.formUnion(read.keepPaths.compactMap(Trasher.resolvingParent))
                        let now = read
                        return { now.guards($0) }
                    })
                return (plan, held, job.moveToTrash(plan.values.flatMap { $0 }, through: gate, backend: backend))
            }.value
            applyTrash(outcome, plan: plan, held: held, picked: picked)
        }
    }

    private func applyTrash(_ outcome: TrashOutcome, plan: [String: [String]], held: [String: String], picked: [Chosen]) {
        trashing = false
        let moved = Set(outcome.moved.map(\.original.path))
        // Gone whole: moved itself, not just around something kept.
        let whole = Set(plan.filter { top, paths in paths == [top] && moved.contains(top) }.keys)
        let gone = picked.filter { Self.lies($0.entry.path, in: whole) }
        let wholeGone = gone.filter { whole.contains($0.entry.path) }
        let freed = Self.frees(wholeGone)
        let movedBytes = wholeGone.reduce(0) { $0 + $1.entry.bytes }
        let partly = Set(plan.filter { top, paths in paths != [top] }.keys)
        let goneByProject = Dictionary(grouping: gone, by: \.project)
        for i in footprints.indices {
            if let g = goneByProject[footprints[i].id] { footprints[i].remove(paths: Set(g.filter { !$0.part }.map(\.entry.path))) }
        }
        chosen.subtract(gone.map(\.entry.path))
        let stayed = partly.union(held.keys)
        if !stayed.isEmpty { chosen = chosen.filter { !Self.lies($0, in: stayed) } }
        tidyExcluded()
        dropContents(touching: moved)
        // Parts went from inside entries, which are measured again; so is a
        // project whose measuring began before the move and would show
        // what went as still there.
        if partly.isEmpty {
            let stale = Set(gone.map(\.project)).intersection(rescanning)
            for project in Set(gone.filter(\.part).map(\.project)).union(stale) { rescan(project) }
        }
        let record = CleanupRecord(source: CleanupSource.projects.rawValue, items: outcome.moved.count, bytes: freed, failed: outcome.failed.count)
        if !outcome.moved.isEmpty {
            shelf.add(Run(id: record.id, records: outcome.moved, entries: gone, needsScan: !partly.isEmpty))
        }
        CleanupLog.submit(record, to: logURL)
        var text = outcome.moved.isEmpty
            ? nothingMoved(outcome.failed)
            : String(localized: "Moved \(outcome.moved.count) items (\(Freeing.phrase(movedBytes, frees: freed))) to the Trash")
        if !outcome.moved.isEmpty && !outcome.failed.isEmpty { text += String(localized: " · \(outcome.failed.count) couldn't be moved") }
        // More follows on the same line: no full stop before it.
        if !partly.isEmpty || !held.isEmpty, let end = text.last, ".。।".contains(end) { text.removeLast() }
        if !partly.isEmpty { text += String(localized: " · \(partly.count) kept in part") }
        if let why = held.values.sorted().first {
            text += String(localized: " · \(held.count) protected (\(withoutFullStop(why)))")
        }
        show(Notice(text: text, canUndo: !outcome.moved.isEmpty, stays: outcome.moved.isEmpty || !held.isEmpty))
        // Folders emptied around kept items are measured again.
        if !partly.isEmpty || scanAfterTrash { scanAfterTrash = false; scan() }
    }

    /// Whether `path` is one of `folders` or lies inside one.
    nonisolated static func lies(_ path: String, in folders: Set<String>) -> Bool {
        var p = path
        while p.count > 1 {
            if folders.contains(p) { return true }
            p = (p as NSString).deletingLastPathComponent
        }
        return false
    }

    /// Why a path, or any of a folder's files, must stay; tests answer for Git.
    @ObservationIgnored var guardPath: @Sendable (String, String, Bool) -> String? = {
        ProjectGuard.reason(for: $0, project: $1, worktree: $2)
    }
    @ObservationIgnored var guardFiles: @Sendable ([String], String) -> [String: String] = {
        ProjectGuard.reasons(forFiles: $0, project: $1)
    }

    /// Where moved items go; tests use a folder of their own.
    var trashBackend: TrashBackend = .live
    /// Where its moves and Undos wait their turn among every pane's.
    var jobs: TrashJobs = .shared

    /// Puts a move back, off the main thread: the one of history record
    /// `id`, or the latest.
    func undoTrash(run id: UUID? = nil) {
        guard !trashing else { return }
        target = id ?? shelf.latest?.id
        guard target.flatMap(shelf.run) != nil, !undoRecords.isEmpty else {
            target = nil
            return
        }
        let records = undoRecords
        trashing = true
        Task {
            let failedRecords = await jobs.perform(.putBack) { $0.putBack(records) }
            trashing = false
            applyUndo(failedRecords)
            target = nil
        }
    }

    private func applyUndo(_ failedRecords: [TrashRecord]) {
        let failed = Set(failedRecords.map(\.original.path))
        let back = undoEntries.filter { e in !failed.contains { e.entry.path == $0 || e.entry.path.hasPrefix($0 + "/") } }
        for (project, entries) in Dictionary(grouping: back, by: \.project) {
            guard let i = footprints.firstIndex(where: { $0.id == project }) else { continue }
            footprints[i].restore(entries.filter { !$0.part }.map { ($0.item, $0.entry) })
            if entries.contains(where: \.part) { rescan(project) }
        }
        dropContents(touching: back.map(\.entry.path))
        let restored = undoRecords.count - failed.count
        if let id = undoLogID {
            CleanupLog.submitRestore(id, restored: restored, bytes: Self.frees(back), failed: failed.count, in: logURL)
        }
        // What couldn't come back stays ready for another try.
        undoRecords = failedRecords
        undoEntries = undoEntries.filter { e in failed.contains { e.entry.path == $0 || e.entry.path.hasPrefix($0 + "/") } }
        let needsScan = undoNeedsScan
        undoNeedsScan = false
        if failed.isEmpty, let id = undone?.id { shelf.remove(id) }
        // A scan under way may have passed these folders before they came
        // back: it starts over, so its result has them.
        if needsScan || scanAfterTrash || scanning { scan() }
        scanAfterTrash = false
        show(Notice(
            text: failed.isEmpty ? String(localized: "Restored \(restored) items") : String(localized: "Restored \(restored); \(failed.count) couldn't be put back. Undo tries those again."),
            canUndo: !failed.isEmpty))
    }

    /// The last move's notice with its Undo, shown again after a passing
    /// notice while there's still something to put back.
    private var undoNotice: Notice?

    /// A notice with Undo stays until it's used, closed or replaced; any
    /// other passes after a few seconds.
    func show(_ n: Notice) {
        withAnimation(Motion.snappy) { notice = n }
        if n.canUndo {
            undoNotice = n
            return
        }
        if n.stays { return }
        Task {
            try? await Task.sleep(for: .seconds(4))
            guard notice == n else { return }
            withAnimation(Motion.snappy) { notice = undoRecords.isEmpty ? nil : undoNotice }
        }
    }

    func dismissNotice() { withAnimation(Motion.snappy) { notice = nil } }

    /// Changes the rules on disk as they are now, then measures again what
    /// they touch: one project for a path rule, every project for a name
    /// rule (which applies to all). Only a saved change counts: on any
    /// failure the file and the rules in use stay as they were.
    func changeRules(project: String?, _ change: (inout ProjectRules) -> Void) {
        do {
            rules = try ProjectStore.updateRules(base: base, change)
            rulesError = nil
        } catch {
            if (try? ProjectStore.loadRules(base: base)) == nil {
                rulesError = Problem(.projectRules, error)
                show(Notice(text: String(localized: "Not saved: your project rules couldn't be read."), canUndo: false))
            } else {
                show(Notice(text: String(localized: "Couldn't save your project rules: \(Problem(.projectRules, error).description)"), canUndo: false))
            }
            return
        }
        guard let project, !scanning, footprint(project) != nil else {
            scan()
            return
        }
        rescan(project)
    }

    /// Measures one project again: after its rules changed, or after parts
    /// of its entries went.
    func rescan(_ project: String) {
        guard !trashing else {
            scanAfterTrash = true
            return
        }
        guard !scanning, !trashing, let f = footprint(project) else { return }
        if refreshingContents?.project == project { cancelContentsRefresh() }
        rescanCount += 1
        let job = rescanCount
        rescanJobs[project] = job
        rescanning.insert(project)
        let rules = rules
        let all = footprints.map(\.project)
        let measure = measureProject
        rescanTasks[project]?.cancel()
        rescanTasks[project] = Task.detached(priority: .userInitiated) { [weak self] in
            let fresh = await ScanBudget.shared.walk(background: false) { measure(f.project, all, rules) }
            guard !Task.isCancelled, let fresh else { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    // Only the newest measure of the project lands, and only
                    // it ends the project's measuring; a full scan since
                    // owns every project.
                    guard let self, self.rescanJobs[project] == job else { return }
                    self.rescanJobs[project] = nil
                    self.rescanTasks[project] = nil
                    self.rescanning.remove(project)
                    guard let i = self.footprints.firstIndex(where: { $0.id == project }) else { return }
                    self.dropContents(touching: f.items.flatMap(\.entries).map(\.path))
                    self.footprints[i] = fresh
                    self.prune()
                }
            }
        }
    }

    /// Measures one project again; tests hold it to finish runs out of order.
    @ObservationIgnored var measureProject: @Sendable (DevProject, [DevProject], ProjectRules) -> ProjectFootprint = {
        ProjectScanner.rescan($0, among: $1, rules: $2)
    }
    private var rescanCount = 0
    /// A scan asked for while a move or Undo ran; it starts when that ends.
    private var scanAfterTrash = false
    /// The rescan that owns each project being measured again.
    private var rescanJobs: [String: Int] = [:]
    @ObservationIgnored private var rescanTasks: [String: Task<Void, Never>] = [:]

    /// Reads the saved rules again, at launch or after they failed to load.
    func reloadRules() {
        do {
            rules = try ProjectStore.loadRules(base: base)
            rulesError = nil
        } catch {
            rulesError = Problem(.projectRules, error)
        }
        reloadKeptElsewhere()
    }

    /// Reads what Deep Clean keeps, for showing it locked. A list that
    /// can't be read leaves what was known; a move stops on it by itself.
    private func reloadKeptElsewhere() {
        if let kept = try? CleanKeepList.load(from: keepList) { keptInDeepClean = kept }
    }
}
