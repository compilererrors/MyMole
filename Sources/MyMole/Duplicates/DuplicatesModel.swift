import MyMoleDesign
import AppKit
import Foundation
import StorageKit
import Observation
import Synchronization

/// State of the Duplicates pane: the groups of identical files found, which
/// copies are chosen for the Trash, and what the last move can undo. One
/// copy of every group always stays.
@MainActor
@Observable
final class DuplicatesModel {
    static let source = CleanupSource.duplicates.rawValue

    typealias Notice = TrashNotice

    enum Keep: Equatable {
        case newest, oldest
        /// The copy in this folder stays; of a group with none there, nothing is chosen.
        case inFolder(String)
    }

    let filtered = OffMain<DuplicatesView.Listed>(.init())
    private(set) var groupsRevision: UInt64 = 0
    private(set) var groups: [DuplicateGroup] = [] { didSet { groupsChanged() } }
    private(set) var unreadable: [String] = []
    /// Files the last search couldn't read through.
    private(set) var uncompared = 0
    private(set) var excludedRoots: [String] = []
    private(set) var scanning = false
    private(set) var startedAt: Date?
    /// When the shown result was complete; nil before the first full search.
    private(set) var scannedAt: Date?
    private(set) var step: DuplicateStep?
    private(set) var attempted = false
    /// Verified groups arriving during the first search, for read-only preview.
    private(set) var preview: [DuplicateGroup] = [] {
        // The preview only grows, or starts again empty.
        didSet {
            if groups.isEmpty {
                groupsRevision &+= 1
                if preview.isEmpty { filtered.reset(to: .init()) }
            }
            previewSpare = preview.count >= oldValue.count
                ? previewSpare + preview[oldValue.count...].reduce(0) { $0 + $1.spare }
                : preview.reduce(0) { $0 + $1.spare }
        }
    }
    var displayGroups: [DuplicateGroup] { groups.isEmpty && scanning ? preview : groups }
    private let removal = TrashFlow<Run>()
    var moveStopping: Bool { removal.moveStopping }
    var moveProgress: (done: Int, total: Int)? { removal.moveProgress }
    var canStopMove: Bool { trashing && removal.canStopMove }
    /// Ends the move before its next item. What already moved can be undone.
    func stopMove() { removal.stopMove() }
    var notice: Notice? { removal.notice }
    /// Paths of the copies chosen for the Trash.
    var chosen = Set<String>() { didSet { chosenChanged(from: oldValue) } }
    /// The groups selected in the list, whose copies show beside it.
    var selection = Set<String>()
    var fileSelection = Set<String>()
    /// What the user keeps elsewhere: Deep Clean's keep list and the paths
    /// kept in Projects. A kept copy is never chosen. Tests use lists of their own.
    var protections: UserProtections = .live { didSet { keep = SharedKeep(protections: protections) } }
    private(set) var keep = SharedKeep(protections: .live)

    private typealias Run = FileTrashRun<MovedCopy>

    private(set) var trashing: Bool {
        get { removal.isRunning }
        set { removal.isRunning = newValue }
    }
    let fileScans = FileScanJobs()
    private(set) var scanJob: Task<Void, Never>? {
        didSet { fileScans.track(scanJob) }
    }
    private(set) var trashJob: Task<Void, Never>? {
        get { removal.job }
        set { removal.job = newValue }
    }
    private var progress: ScanProgress?
    private var scanAfterTrash = false
    private var searchClock: ContinuousClock.Instant?
    private var firstResultClock: ContinuousClock.Instant?

    private(set) var roots: [String]
    private let home: String
    private(set) var minimum: Int64

    /// Folders the user added, and the smallest file they search for; kept
    /// between launches. The model's own roots and minimum come first.
    static let extraRootsKey = "duplicates.extraRoots"
    static let minimumKey = "duplicates.minimum"
    static let minimums: [Int64] = [100_000, DuplicateFinder.standardMinimum, 10 * 1_048_576, 100 * 1_048_576]
    var addedRoots: [String] { (UserDefaults.standard.stringArray(forKey: Self.extraRootsKey) ?? []).filter { $0.hasPrefix("/") } }

    /// Searches one more folder of the user's choice. In the App Sandbox
    /// only folders in the home folder can be read; a library (Photos, Music)
    /// is passed over by the search however it's reached.
    func addRoot() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.message = String(localized: "Choose a folder to search for duplicates in")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let path = url.standardizedFileURL.path
        // Outside the home folder the sandbox needs the folder kept open.
        if !path.hasPrefix(home + "/"), !ChosenFolders.shared.keep(url, for: .duplicates) {
            show(Notice(text: String(localized: "MyMole couldn't keep access to that folder."), canUndo: false))
            return
        }
        guard !roots.contains(path) else { return }
        UserDefaults.standard.set(Array(Set(addedRoots + [path])).sorted(), forKey: Self.extraRootsKey)
        roots.append(path)
        scan()
    }

    func removeRoot(_ path: String) {
        ChosenFolders.shared.release(path, for: .duplicates)
        UserDefaults.standard.set(addedRoots.filter { $0 != path }, forKey: Self.extraRootsKey)
        roots.removeAll { $0 == path }
        scan()
    }

    func setMinimum(_ bytes: Int64) {
        guard bytes != minimum else { return }
        UserDefaults.standard.set(Int(bytes), forKey: Self.minimumKey)
        minimum = bytes
        scan()
    }

    /// Chooses every copy outside a folder of the user's choice, so the copy there stays.
    func chooseKeepingCopiesIn() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.message = String(localized: "Choose the folder whose copies stay")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        chooseAll(keeping: .inFolder(url.standardizedFileURL.path))
    }
    private let logURL: URL
    private let trash: TrashBackend
    private let scanBudget: ScanBudget
    typealias Search = @Sendable ([String], Int64, ScanProgress, Int, @escaping @Sendable (DuplicateStep) -> Void, @escaping @Sendable (DuplicateGroup) -> Void) -> DuplicateListing
    private let search: Search
    nonisolated static let liveSearch: Search = { roots, minimum, progress, workers, step, group in
        DuplicateFinder.find(in: roots, minimum: minimum, progress: progress, workers: workers, onGroup: group, onStep: step)
    }
    /// Hears when a keep list is saved anywhere, to mark what's kept at once.
    @ObservationIgnored private var keepWatch: NSObjectProtocol?
    var jobs: TrashJobs {
        get { removal.jobs }
        set { removal.jobs = newValue }
    }

    init(
        home: String = Home.path, roots: [String]? = nil, minimum: Int64 = DuplicateFinder.standardMinimum,
        logURL: URL = CleanupLog.defaultURL, trash: TrashBackend = .live,
        scanBudget: ScanBudget = .shared, search: @escaping Search = DuplicatesModel.liveSearch
    ) {
        self.home = home
        // The user's own folders and minimum, unless a caller gave its own.
        let stored = Int64(UserDefaults.standard.integer(forKey: Self.minimumKey))
        self.roots = roots ?? (DuplicateFinder.standardRoots(home: home)
            + (UserDefaults.standard.stringArray(forKey: Self.extraRootsKey) ?? []).filter { $0.hasPrefix("/") })
        self.minimum = roots == nil && Self.minimums.contains(stored) ? stored : minimum
        self.logURL = logURL
        self.trash = trash
        self.scanBudget = scanBudget
        self.search = search
        keepWatch = NotificationCenter.default.addObserver(forName: KeepChanges.name, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in await self?.reloadKept() }
        }
    }

    // MARK: Searching

    /// How often a running search's progress reaches the views.
    static let publishEvery: Duration = .milliseconds(200)

    /// First opening joins a search already requested by Smart Scan. A Stop
    /// is remembered; merely opening the pane again mustn't restart it.
    func scanIfNeeded() {
        guard !attempted, !scanning, !trashing else { return }
        scan()
    }

    func scan(background: Bool = false) {
        // The list mustn't change under a move or Undo; it's searched after.
        guard !trashing else {
            scanAfterTrash = true
            return
        }
        progress?.cancel()
        let p = ScanProgress()
        progress = p
        scanning = true
        attempted = true
        startedAt = .now
        step = DuplicateStep(phase: .waiting, done: 0, total: 0)
        preview = []
        let requestedAt = ContinuousClock.now
        searchClock = requestedAt
        firstResultClock = groups.isEmpty ? requestedAt : nil
        let (roots, minimum) = (roots, minimum)
        let level = PerformanceLevel.inEffect()
        let updates = DuplicateScanUpdates()
        let (budget, search) = (scanBudget, search)
        scanJob = Task { [self] in
            // Progress arrives from the search's threads; the views get the
            // newest a few times a second. Cancelled once the search ends.
            let publisher = Task { [self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: Self.publishEvery)
                    guard progress === p, !Task.isCancelled, !p.isCancelled else { return }
                    let batch = updates.take()
                    if let value = batch.step { step = value }
                    let added = batch.groups
                    if !added.isEmpty, groups.isEmpty {
                        preview.append(contentsOf: added)
                        if let clock = firstResultClock { Timings.record(.firstDuplicates, since: clock); firstResultClock = nil }
                        if selection.isEmpty, let first = preview.first { selection = [first.id] }
                    }
                }
            }
            let found = await Task.detached(priority: level.priority(background: background)) {
                await budget.walk(background: background, progress: p) {
                    Timings.record(.duplicateQueue, since: requestedAt)
                    let listedAt = ContinuousClock.now
                    let listingDone = Mutex(false)
                    return search(roots, minimum, p, level.workers(background: background), { s in
                        if s.phase == .comparing, listingDone.withLock({ done in
                            guard !done else { return false }; done = true; return true
                        }) { Timings.record(.duplicateListing, since: listedAt) }
                        updates.update(s)
                    }, { g in updates.append(g) })
                }
            }.value
            publisher.cancel()
            await finished(found, run: p)
        }
    }

    func stop() { progress?.cancel() }

    /// Only a complete search replaces the list.
    private func finished(_ found: DuplicateListing?, run: ScanProgress) async {
        guard run === progress else { return }
        let completedClock = searchClock
        searchClock = nil
        scanning = false
        progress = nil
        step = nil
        preview = []
        guard !run.isCancelled, let found else {
            firstResultClock = nil
            selection.formIntersection(Set(groups.map(\.id)))
            fileSelection.formIntersection(Set(groups.flatMap { $0.files.map(\.path) }))
            return
        }
        if let clock = completedClock { Timings.record(.duplicateSearch, since: clock) }
        groups = found.groups
        if !groups.isEmpty, let clock = firstResultClock { Timings.record(.firstDuplicates, since: clock) }
        firstResultClock = nil
        unreadable = found.unreadable
        uncompared = found.uncompared
        excludedRoots = found.excluded
        scannedAt = .now
        let paths = Set(found.groups.flatMap { $0.files.map(\.path) })
        var kept = chosen.intersection(paths)
        for group in groups where group.files.allSatisfy({ kept.contains($0.path) }) {
            if let stays = group.files.first { kept.remove(stays.path) }
        }
        chosen = kept
        fileSelection.formIntersection(paths)
        selection.formIntersection(Set(found.groups.map(\.id)))
        if selection.isEmpty, let first = found.groups.first { selection = [first.id] }
        await reloadKept()
    }

    /// `refreshKept`, with the lists read off the main thread.
    func reloadKept() async {
        keep = await keep.reloaded()
        chosen = chosen.filter { !keep.protects($0) }
    }

    // MARK: Reading

    /// What goes when every group keeps one copy.
    var spareBytes: Int64 { groups.isEmpty && scanning ? previewSpare : groupsSpare }
    /// What moving the chosen copies frees: clones count once all of their family goes.
    private(set) var chosenBytes: Int64 = 0
    /// The disks the copies staying are only on, when they can be disconnected.
    private(set) var keptOnDetachable: [String] = []
    /// Tags only the chosen copies carry: they'd go with them.
    private(set) var tagsGoing: [String] = []
    /// The groups whose copies show: the selected ones, in the list's order.
    var shownGroups: [DuplicateGroup] { displayGroups.filter { selection.contains($0.id) } }

    private func group(of path: String) -> DuplicateGroup? { groupOfPath[path].map { groups[$0] } }

    // The totals above are kept with the groups and brought up to date for
    // the groups whose copies were chosen or unchosen, so a drawing reads
    // them for nothing.
    private var groupsSpare: Int64 = 0
    private var previewSpare: Int64 = 0
    /// Where each copy's group is in `groups`; the first group holding a
    /// path answers for it, as a search through them would.
    @ObservationIgnored private var groupOfPath: [String: Int] = [:]
    @ObservationIgnored private var freedByGroup: [Int64] = []
    @ObservationIgnored private var tagsByGroup: [Int: [String]] = [:]
    @ObservationIgnored private var detachableByGroup: [Int: String] = [:]

    private func groupsChanged() {
        groupsRevision &+= 1
        filtered.reset(to: .init())
        groupOfPath = [:]
        groupOfPath.reserveCapacity(groups.reduce(0) { $0 + $1.files.count })
        for (i, g) in groups.enumerated() {
            for f in g.files where groupOfPath[f.path] == nil { groupOfPath[f.path] = i }
        }
        groupsSpare = groups.reduce(0) { $0 + $1.spare }
        freedByGroup = Array(repeating: 0, count: groups.count)
        tagsByGroup = [:]
        detachableByGroup = [:]
        recount(groups.indices, all: true)
    }

    private func chosenChanged(from old: Set<String>) {
        guard !groups.isEmpty else { return }
        let changed = chosen.symmetricDifference(old)
        guard !changed.isEmpty else { return }
        recount(Set(changed.compactMap { groupOfPath[$0] }))
    }

    /// Works out again what the groups at `indices` add to the totals, or
    /// the totals from nothing when they're `all` of them.
    private func recount(_ indices: some Sequence<Int>, all: Bool = false) {
        var bytes = all ? 0 : chosenBytes
        var lists = all
        for i in indices {
            let g = groups[i]
            let freed = g.freed(going: chosen).values.reduce(0, +)
            bytes += freed - freedByGroup[i]
            freedByGroup[i] = freed
            let tags = g.tagsLost(going: chosen)
            if tags != tagsByGroup[i] ?? [] {
                tagsByGroup[i] = tags.isEmpty ? nil : tags
                lists = true
            }
            let disk = g.files.contains { chosen.contains($0.path) } ? g.keptOnlyOnDetachable(going: chosen) : nil
            if disk != detachableByGroup[i] {
                detachableByGroup[i] = disk
                lists = true
            }
        }
        if bytes != chosenBytes { chosenBytes = bytes }
        guard lists else { return }
        let tags = Set(tagsByGroup.values.joined()).sorted()
        if tags != tagsGoing { tagsGoing = tags }
        let disks = Set(detachableByGroup.values).sorted()
        if disks != keptOnDetachable { keptOnDetachable = disks }
    }

    // MARK: Choosing

    /// Chooses or unchooses a copy. The last copy of a group that isn't
    /// chosen can't be: one always stays.
    func toggle(_ path: String) {
        guard !scanning else { return }
        if chosen.contains(path) {
            chosen.remove(path)
            return
        }
        guard !keep.protects(path) else {
            show(Notice(text: String(localized: "This copy is kept, so it stays."), canUndo: false))
            return
        }
        guard let g = group(of: path) else { return }
        guard g.files.contains(where: { $0.path != path && !chosen.contains($0.path) }) else {
            show(Notice(text: String(localized: "One copy always stays. Unchoose another copy first."), canUndo: false))
            return
        }
        chosen.insert(path)
    }

    /// Why a copy wasn't chosen: it's kept, or it's the last of its group not chosen.
    private enum Refusal { case kept, last }

    /// Chooses `paths` as choosing them one at a time in this order would:
    /// a kept copy, and the last copy of a group not chosen, are passed
    /// over, and only the last notice shows. Each group's copies not chosen
    /// are counted once, so many copies take one pass.
    func choose(_ paths: some Sequence<String>) {
        guard !scanning else { return }
        var next = chosen
        var left: [Int: Int] = [:]
        var refused: Refusal?
        for p in paths where !next.contains(p) {
            guard !keep.protects(p) else {
                refused = .kept
                continue
            }
            guard let i = groupOfPath[p] else { continue }
            // Copies of the group not chosen, this one among them.
            let unchosen = left[i] ?? groups[i].files.reduce(0) { $0 + (next.contains($1.path) ? 0 : 1) }
            guard unchosen > 1 else {
                left[i] = unchosen
                refused = .last
                continue
            }
            next.insert(p)
            left[i] = unchosen - 1
        }
        if next.count != chosen.count { chosen = next }
        switch refused {
        case .kept: show(Notice(text: String(localized: "This copy is kept, so it stays."), canUndo: false))
        case .last: show(Notice(text: String(localized: "One copy always stays. Unchoose another copy first."), canUndo: false))
        case nil: break
        }
    }

    func setListedCopies(_ paths: [String], checked: Bool) {
        guard !scanning, !trashing else { return }
        let listed = Set(paths)
        if !checked { chosen.subtract(listed); return }
        var next = chosen
        for group in groups where group.files.contains(where: { listed.contains($0.path) }) {
            guard let retained = Self.preferredKeeper(group.files, newest: true) else { continue }
            next.remove(retained.path)
            next.formUnion(group.files.filter { listed.contains($0.path) && $0.path != retained.path && !keep.protects($0.path) }.map(\.path))
        }
        chosen = next
    }

    /// In the selected groups, or in all when none is selected: every copy but the newest or the oldest.
    /// A copy whose tags differ from the others' is left for the user to
    /// choose, so no tag goes unnoticed.
    func chooseAll(keeping keep: Keep) {
        guard !scanning else { return }
        var without = 0
        var tagged = 0
        var next = chosen
        for g in selection.isEmpty ? groups : shownGroups {
            if g.tagsDiffer {
                tagged += 1
                continue
            }
            let stays: DuplicateFile?
            switch keep {
            case .oldest: stays = Self.preferredKeeper(g.files, newest: false)
            case .newest: stays = Self.preferredKeeper(g.files, newest: true)
            case .inFolder(let folder):
                stays = g.files.first { $0.path.hasPrefix(folder + "/") }
                if stays == nil {
                    without += 1
                    next.subtract(g.files.map(\.path))
                }
            }
            guard let kept = stays else { continue }
            next.subtract(g.files.map(\.path))
            next.formUnion(g.files.filter { $0.path != kept.path && !self.keep.protects($0.path) }.map(\.path))
        }
        chosen = next
        if without > 0 {
            show(Notice(text: String(localized: "\(without) files have no copy in that folder, so nothing of them is chosen."), canUndo: false))
        } else if tagged > 0 {
            show(Notice(text: String(localized: "The copies of \(tagged) files have different tags, so they're left for you to choose."), canUndo: false))
        }
    }

    /// The copy that stays by default: the newest or the oldest of those on
    /// an internal disk, and only when none is, of all. Files are oldest first.
    nonisolated static func preferredKeeper(_ files: [DuplicateFile], newest: Bool) -> DuplicateFile? {
        let onInternal = files.filter { $0.detachable == nil }
        let pool = onInternal.isEmpty ? files : onInternal
        return newest ? pool.last : pool.first
    }

    // MARK: Keep

    /// Reads the keep lists again and lets go of what they now keep.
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
        if chosen.isEmpty { return String(localized: "Choose at least one copy.") }
        if let why = keep.blocker { return why }
        if scanning { return String(localized: "Wait for the search to finish.") }
        if trashing { return String(localized: "Moving to the Trash…") }
        return nil
    }

    var canUndo: Bool { removal.canUndo() }
    func canUndo(run id: UUID) -> Bool { removal.canUndo(id) }

    /// Moves the chosen copies to the Trash. Each is checked again right
    /// before it moves: unchanged since it was compared, and with a copy
    /// that isn't going still in place.
    func trashChosen() {
        // The keep lists as they are now: what they keep stays, and a list
        // that can't be read stops the move.
        refreshKept()
        if let why = keep.blocker { show(Notice(text: why, canUndo: false)) }
        guard trashBlocker == nil else { return }
        let going = chosen
        let kept = keep.gate
        let byPath = Dictionary(groups.flatMap { g in g.files.map { ($0.path, g) } }, uniquingKeysWith: { a, _ in a })
        let picked = going.filter { byPath[$0] != nil }.sorted()
        let (home, backend) = (home, trash)
        trashing = true
        trashJob = Task {
            let outcome = await removal.performMove(total: picked.count) { job, progress in
                job.moveToTrash(picked, through: TrashGate(still: { p in
                    byPath[p].map { DuplicateFinder.mayGo(p, of: $0, going: going, home: home, stop: { job.isStopped }) } ?? false
                }, protections: kept), backend: backend, progress: progress)
            }
            trashing = false
            let moved = Set(outcome.moved.map(\.original.path))
            // What really went: clones whose family partly stays freed nothing.
            var bytes: [String: Int64] = [:]
            for g in Set(moved.compactMap { byPath[$0] }) { bytes.merge(g.freed(going: moved)) { a, _ in a } }
            // A group left with one copy isn't one any more.
            groups = groups.compactMap { g in
                var g = g
                g.files.removeAll { moved.contains($0.path) }
                return g.files.count > 1 ? g : nil
            }
            chosen.subtract(picked)
            selection.formIntersection(Set(groups.map(\.id)))
            let total = bytes.values.reduce(0, +)
            let record = CleanupRecord(source: Self.source, items: moved.count, bytes: total, failed: outcome.failed.count)
            if !outcome.moved.isEmpty { removal.shelf.add(Run(id: record.id, records: outcome.moved, sizes: bytes)) }
            CleanupLog.submit(record, to: logURL)
            var text = moved.isEmpty
                ? String(localized: "Nothing was moved")
                : String(localized: "Moved \(moved.count) copies (\(ByteSize.format(total))) to the Trash")
            if picked.count > moved.count { text += String(localized: " · \(picked.count - moved.count) left alone") }
            show(Notice(text: text, canUndo: !moved.isEmpty))
            startScanAfterTrash()
        }
    }

    // MARK: Sharing storage

    /// What sharing the chosen copies' storage would do, read off the main thread.
    func sharePlan() async -> CloneSharing.Plan {
        let (groups, chosen) = (groups, chosen)
        return await Task.detached(priority: .userInitiated) { CloneSharing.plan(groups, chosen: chosen) }.value
    }

    /// Makes each planned copy a clone of the copy that stays, and moves
    /// the copies they replace to the Trash. The folders are searched again
    /// after, so the groups show what they share now.
    func share(_ plan: CloneSharing.Plan) {
        refreshKept()
        if let why = keep.blocker { show(Notice(text: why, canUndo: false)) }
        guard trashBlocker == nil, !plan.shares.isEmpty else { return }
        let (groups, home, backend, kept) = (groups, home, trash, keep.gate)
        trashing = true
        trashJob = Task {
            // One copy at a time, so the count moves and Stop is heard between copies.
            let out = await removal.performMove(total: plan.shares.count) { job, progress in
                let groupOf = Dictionary(groups.flatMap { g in g.files.map { ($0.path, g) } }, uniquingKeysWith: { a, _ in a })
                var out = (shared: [String](), bytes: Int64(0), leftBeside: [String: String]())
                for share in plan.shares {
                    if job.isStopped { break }
                    var one = plan
                    one.shares = [share]
                    one.skipped = [:]
                    let mine = [groupOf[share.copy], groupOf[share.source]].compactMap { $0 }
                    let done = CloneSharing.share(one, groups: mine, home: home, backend: backend, protections: kept, stop: { job.isStopped })
                    out.shared += done.shared
                    out.bytes += done.bytes
                    out.leftBeside.merge(done.leftBeside) { a, _ in a }
                    progress.add(1)
                }
                return out
            }
            trashing = false
            chosen.subtract(out.shared)
            let record = CleanupRecord(source: Self.source, items: out.shared.count, bytes: out.bytes, failed: plan.shares.count - out.shared.count)
            if !out.shared.isEmpty { CleanupLog.submit(record, to: logURL) }
            var text = out.shared.isEmpty
                ? String(localized: "Nothing was shared")
                : out.shared.count == 1
                ? String(localized: "1 copy now shares its storage · \(ByteSize.format(out.bytes)) is free once the Trash is emptied")
                : String(localized: "\(out.shared.count) copies now share their storage · \(ByteSize.format(out.bytes)) is free once the Trash is emptied")
            let left = plan.shares.count - out.shared.count
            if left > 0 { text += String(localized: " · \(left) left as they were") }
            if !out.leftBeside.isEmpty { text += String(localized: " · \(out.leftBeside.count) replaced copies stayed beside their clones") }
            show(Notice(text: text, canUndo: false))
            scan()
        }
    }

    private func startScanAfterTrash() {
        guard scanAfterTrash else { return }
        scanAfterTrash = false
        scan()
    }

    /// Puts a move back: the one of history record `id`, or the latest.
    /// The folders are searched again after, so the groups are as on disk.
    @discardableResult
    func undoTrash(run id: UUID? = nil) -> Task<Void, Never>? {
        guard !trashing, let run = removal.runToRestore(id) else { return nil }
        trashing = true
        trashJob = Task {
            let result = await removal.restoreFiles(run, path: \.path, bytes: \.bytes, logURL: logURL)
            trashing = false
            show(Notice(
                text: result.failedCount == 0
                    ? String(localized: "Restored \(result.restored.count) copies")
                    : TrashNotice.partialRestore(restored: result.restored.count, failed: result.failedCount),
                canUndo: result.failedCount > 0,
                undoTarget: result.failedCount > 0 ? .run(run.id) : nil))
            scanAfterTrash = false
            scan()
        }
        return trashJob
    }

    private func show(_ notice: Notice) {
        removal.show(notice)
    }

    func dismissNotice() { removal.dismissNotice() }
}
