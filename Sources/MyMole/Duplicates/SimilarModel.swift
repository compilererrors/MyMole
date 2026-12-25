import MyMoleDesign
import Foundation
import StorageKit
import Observation

/// Pictures that look alike in the user's own folders: which are chosen
/// for the Trash, and what the last move can undo. Nothing is chosen until
/// the user asks, and one picture of every group always stays.
@MainActor
@Observable
final class SimilarModel {
    static let source = CleanupSource.similar.rawValue

    typealias Notice = TrashNotice

    let filtered = OffMain<SimilarView.Listed>(.init())
    private(set) var groupsRevision: UInt64 = 0
    private(set) var groups: [SimilarGroup] = [] { didSet { groupsChanged() } }
    private(set) var unreadable: [String] = []
    private(set) var truncated = false
    /// The most pictures the shown search looked at; nil when it had no limit.
    private(set) var pictureLimit: Int?
    private(set) var scanning = false
    private(set) var startedAt: Date?
    private(set) var scannedAt: Date?
    private(set) var step: DuplicateStep?
    private let removal = TrashFlow<Run>()
    var moveStopping: Bool { removal.moveStopping }
    var moveProgress: (done: Int, total: Int)? { removal.moveProgress }
    var canStopMove: Bool { trashing && removal.canStopMove }
    /// Ends the move before its next item. What already moved can be undone.
    func stopMove() { removal.stopMove() }
    var notice: Notice? { removal.notice }
    var chosen = Set<String>() { didSet { chosenChanged(from: oldValue) } }
    var selection = Set<String>()
    var fileSelection = Set<String>()
    /// What the user keeps elsewhere: Deep Clean's keep list and the paths
    /// kept in Projects. Tests use lists of their own.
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

    let roots: [String]
    private let home: String
    private let minimum: Int64
    private let logURL: URL
    private let trash: TrashBackend
    /// Where fingerprints of pictures read before are kept; nil keeps none.
    private let cacheURL: URL?
    /// Roots, smallest file, workers, the most pictures to look at (nil for
    /// all), saved fingerprints and progress. Tests give groups of their own.
    typealias Search = @Sendable ([String], Int64, ScanProgress, Int, Int?, SharedFingerprints?, @escaping @Sendable (DuplicateStep) -> Void) -> DuplicateListing.Similar
    private let search: Search
    nonisolated static let liveSearch: Search = { roots, minimum, progress, workers, limit, cache, step in
        SimilarImages.find(in: roots, minimum: minimum, progress: progress, workers: workers, limit: limit, cache: cache, onStep: step)
    }
    /// Hears when a keep list is saved anywhere, to mark what's kept at once.
    @ObservationIgnored private var keepWatch: NSObjectProtocol?
    var jobs: TrashJobs {
        get { removal.jobs }
        set { removal.jobs = newValue }
    }

    init(
        home: String = Home.path, roots: [String]? = nil, minimum: Int64 = SimilarImages.standardMinimum,
        logURL: URL = CleanupLog.defaultURL, trash: TrashBackend = .live, cacheURL: URL? = FingerprintCache.defaultURL,
        search: @escaping Search = SimilarModel.liveSearch
    ) {
        self.cacheURL = cacheURL
        self.search = search
        self.home = home
        self.roots = roots ?? SimilarImages.standardRoots(home: home)
        self.minimum = minimum
        self.logURL = logURL
        self.trash = trash
        keepWatch = NotificationCenter.default.addObserver(forName: KeepChanges.name, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.keep = await self.keep.reloaded()
                self.chosen = self.chosen.filter { !self.keep.protects($0) }
            }
        }
    }

    // MARK: Searching

    func scan(background: Bool = false) {
        guard !trashing else { return }
        progress?.cancel()
        let p = ScanProgress()
        progress = p
        scanning = true
        startedAt = .now
        step = nil
        let (roots, minimum, cacheURL) = (roots, minimum, cacheURL)
        let level = PerformanceLevel.inEffect()
        let limit = level.similarPictureLimit
        let updates = DuplicateScanUpdates()
        let search = search
        scanJob = Task { [self] in
            // Progress arrives from the search's threads; the views get the
            // newest a few times a second. Cancelled once the search ends.
            let publisher = Task { [self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: DuplicatesModel.publishEvery)
                    guard progress === p else { return }
                    step = updates.take().step
                }
            }
            let found = await Task.detached(priority: level.priority(background: background)) {
                await ScanBudget.shared.walk(background: background, progress: p) {
                    let cache = cacheURL.map { SharedFingerprints(FingerprintCache.load(from: $0)) }
                    let found = search(roots, minimum, p, level.workers(background: background), limit, cache) { s in
                        updates.update(s)
                    }
                    // Only a search that ran to its end adds to what's kept.
                    if !p.isCancelled, let cacheURL, let cache { cache.current.save(to: cacheURL) }
                    return found
                }
            }.value
            publisher.cancel()
            await finished(found, run: p)
        }
    }

    func stop() { progress?.cancel() }

    /// Only a complete search replaces the list.
    private func finished(_ found: DuplicateListing.Similar?, run: ScanProgress) async {
        guard run === progress else { return }
        scanning = false
        progress = nil
        step = nil
        guard !run.isCancelled, let found else { return }
        let before = chosen.reduce(into: [String: SimilarGroup]()) { $0[$1] = group(of: $1) }
        groups = found.groups
        unreadable = found.unreadable
        truncated = found.truncated
        pictureLimit = found.limit
        scannedAt = .now
        let paths = Set(found.groups.flatMap { $0.images.map(\.path) })
        chosen = Set(chosen.filter { p in
            guard let old = before[p], let new = group(of: p) else { return false }
            return Self.stillStands(p, from: old, in: new)
        })
        fileSelection.formIntersection(paths)
        selection.formIntersection(Set(found.groups.map(\.id)))
        if selection.isEmpty, let first = found.groups.first { selection = [first.id] }
        keep = await keep.reloaded()
        chosen = chosen.filter { !keep.protects($0) }
    }

    /// A picture was chosen because a better one stays. That holds in the
    /// new group while its best was in the old one too, isn't the picture
    /// itself, and is alike it, or is the best the user chose it beside.
    private static func stillStands(_ path: String, from old: SimilarGroup, in new: SimilarGroup) -> Bool {
        guard let best = new.best, best.path != path, old.images.contains(where: { $0.path == best.path }),
              let image = new.images.first(where: { $0.path == path }) else { return false }
        if !new.isLinkedOnly(image) { return true }
        return old.best?.path == best.path && old.images.contains { $0.path == path && old.isLinkedOnly($0) }
    }

    // MARK: Reading

    private(set) var spareBytes: Int64 = 0
    private(set) var chosenBytes: Int64 = 0
    var shownGroups: [SimilarGroup] { groups.filter { selection.contains($0.id) } }
    private func group(of path: String) -> SimilarGroup? { groupOfPath[path].map { groups[$0] } }

    // The totals above are kept with the groups and brought up to date for
    // the groups whose pictures were chosen or unchosen, so a drawing reads
    // them for nothing.
    /// Where each picture's group is in `groups`; the first group holding a
    /// path answers for it, as a search through them would.
    @ObservationIgnored private var groupOfPath: [String: Int] = [:]
    @ObservationIgnored private var chosenByGroup: [Int64] = []

    private func groupsChanged() {
        groupsRevision &+= 1
        filtered.reset(to: .init())
        groupOfPath = [:]
        groupOfPath.reserveCapacity(groups.reduce(0) { $0 + $1.images.count })
        for (i, g) in groups.enumerated() {
            for image in g.images where groupOfPath[image.path] == nil { groupOfPath[image.path] = i }
        }
        let spare = groups.reduce(0) { $0 + $1.spare }
        if spare != spareBytes { spareBytes = spare }
        chosenByGroup = Array(repeating: 0, count: groups.count)
        recount(groups.indices, all: true)
    }

    private func chosenChanged(from old: Set<String>) {
        guard !groups.isEmpty else { return }
        let changed = chosen.symmetricDifference(old)
        guard !changed.isEmpty else { return }
        recount(Set(changed.compactMap { groupOfPath[$0] }))
    }

    /// Works out again what the groups at `indices` add to the chosen
    /// bytes, or the total from nothing when they're `all` of them.
    private func recount(_ indices: some Sequence<Int>, all: Bool = false) {
        var bytes = all ? 0 : chosenBytes
        for i in indices {
            let sum = groups[i].images.reduce(0) { $0 + (chosen.contains($1.path) ? $1.bytes : 0) }
            bytes += sum - chosenByGroup[i]
            chosenByGroup[i] = sum
        }
        if bytes != chosenBytes { chosenBytes = bytes }
    }

    // MARK: Choosing

    /// The last picture of a group that isn't chosen can't be: one always stays.
    func toggle(_ path: String) {
        if chosen.contains(path) {
            chosen.remove(path)
            return
        }
        guard !keep.protects(path) else {
            show(Notice(text: String(localized: "This picture is kept, so it stays."), canUndo: false))
            return
        }
        guard let g = group(of: path), g.images.contains(where: { $0.path != path && !chosen.contains($0.path) }) else {
            show(Notice(text: String(localized: "One picture always stays. Unchoose another first."), canUndo: false))
            return
        }
        chosen.insert(path)
    }

    /// Why a picture wasn't chosen: it's kept, or it's the last of its group not chosen.
    private enum Refusal { case kept, last }

    /// Chooses `paths` as choosing them one at a time in this order would:
    /// a kept picture, and the last picture of a group not chosen, are
    /// passed over, and only the last notice shows. Each group's pictures
    /// not chosen are counted once, so many pictures take one pass.
    func choose(_ paths: some Sequence<String>) {
        var next = chosen
        var left: [Int: Int] = [:]
        var refused: Refusal?
        for p in paths where !next.contains(p) {
            guard !keep.protects(p) else {
                refused = .kept
                continue
            }
            guard let i = groupOfPath[p] else {
                refused = .last
                continue
            }
            // Pictures of the group not chosen, this one among them.
            let unchosen = left[i] ?? groups[i].images.reduce(0) { $0 + (next.contains($1.path) ? 0 : 1) }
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
        case .kept: show(Notice(text: String(localized: "This picture is kept, so it stays."), canUndo: false))
        case .last: show(Notice(text: String(localized: "One picture always stays. Unchoose another first."), canUndo: false))
        case nil: break
        }
    }

    func setListedCopies(_ paths: [String], checked: Bool) {
        guard !scanning, !trashing else { return }
        let listed = Set(paths)
        if !checked { chosen.subtract(listed); return }
        var next = chosen
        var linked = 0
        for group in groups where group.images.contains(where: { listed.contains($0.path) }) {
            guard let retained = group.best else { continue }
            next.remove(retained.path)
            next.formUnion(group.images.filter { listed.contains($0.path) && isExtra($0, in: group) }.map(\.path))
            linked += group.images.count { group.isLinkedOnly($0) && !next.contains($0.path) }
        }
        chosen = next
        sayLeft(linked)
    }

    /// Whether a choice of many takes the picture: not the best one, nothing
    /// kept, and nothing that's only alike another picture of the group,
    /// which may be the only one of what it shows.
    private func isExtra(_ image: SimilarImage, in group: SimilarGroup) -> Bool {
        image.path != group.best?.path && !group.isLinkedOnly(image) && !keep.protects(image.path)
    }

    private func sayLeft(_ linked: Int) {
        guard linked > 0 else { return }
        show(Notice(text: String(localized: "Left unchosen: \(String(localized: "\(linked) pictures")); tick them yourself if they can go"), canUndo: false))
    }

    /// In the selected groups, or in all when none is selected: every picture
    /// but the best one, the one with the most pixels. Pictures not alike the
    /// best one itself are left for the user to choose.
    func chooseAllButBest(in groupIDs: Set<String>? = nil) {
        let targets = groupIDs.map { ids in groups.filter { ids.contains($0.id) } } ?? (selection.isEmpty ? groups : shownGroups)
        var next = chosen
        var linked = 0
        for g in targets {
            next.subtract(g.images.map(\.path))
            next.formUnion(g.images.filter { isExtra($0, in: g) }.map(\.path))
            linked += g.images.count(where: g.isLinkedOnly)
        }
        chosen = next
        sayLeft(linked)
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
        if chosen.isEmpty { return String(localized: "Choose at least one picture.") }
        if let why = keep.blocker { return why }
        if scanning { return String(localized: "Wait for the search to finish.") }
        if trashing { return String(localized: "Moving to the Trash…") }
        return nil
    }

    var canUndo: Bool { removal.canUndo() }
    func canUndo(run id: UUID) -> Bool { removal.canUndo(id) }

    /// Moves the chosen pictures to the Trash. Each is checked again right
    /// before it moves: unchanged, and with a picture of its group that isn't
    /// going still in place.
    func trashChosen() {
        keep.reload()
        chosen = chosen.filter { !keep.protects($0) }
        if let why = keep.blocker { show(Notice(text: why, canUndo: false)) }
        guard trashBlocker == nil else { return }
        let going = chosen
        let byPath = Dictionary(groups.flatMap { g in g.images.map { ($0.path, g) } }, uniquingKeysWith: { a, _ in a })
        let sizes = Dictionary(groups.flatMap(\.images).map { ($0.path, $0.bytes) }, uniquingKeysWith: { a, _ in a })
        let picked = going.filter { byPath[$0] != nil }.sorted()
        let (home, backend, kept) = (home, trash, keep.gate)
        trashing = true
        trashJob = Task {
            let outcome = await removal.performMove(total: picked.count) { job, progress in
                job.moveToTrash(picked, through: TrashGate(still: { p in
                    byPath[p].map { SimilarImages.mayGo(p, of: $0, going: going, home: home) } ?? false
                }, protections: kept), backend: backend, progress: progress)
            }
            trashing = false
            let moved = Set(outcome.moved.map(\.original.path))
            let bytes = sizes.filter { moved.contains($0.key) }
            groups = groups.compactMap { g in
                var g = g
                g.images.removeAll { moved.contains($0.path) }
                return g.images.count > 1 ? g : nil
            }
            chosen.subtract(picked)
            selection.formIntersection(Set(groups.map(\.id)))
            let total = bytes.values.reduce(0, +)
            let record = CleanupRecord(source: Self.source, items: moved.count, bytes: total, failed: outcome.failed.count)
            if !outcome.moved.isEmpty { removal.shelf.add(Run(id: record.id, records: outcome.moved, sizes: bytes)) }
            CleanupLog.submit(record, to: logURL)
            var text = moved.isEmpty
                ? String(localized: "Nothing was moved")
                : String(localized: "Moved \(moved.count) pictures (\(ByteSize.format(total))) to the Trash")
            if picked.count > moved.count { text += String(localized: " · \(picked.count - moved.count) left alone") }
            show(Notice(text: text, canUndo: !moved.isEmpty))
        }
    }

    /// Puts a move back: the one of history record `id`, or the latest. The
    /// folders are searched again after, so the groups are as on disk.
    @discardableResult
    func undoTrash(run id: UUID? = nil) -> Task<Void, Never>? {
        guard !trashing, let run = removal.runToRestore(id) else { return nil }
        trashing = true
        trashJob = Task {
            let result = await removal.restoreFiles(run, path: \.path, bytes: \.bytes, logURL: logURL)
            trashing = false
            show(Notice(
                text: result.failedCount == 0
                    ? String(localized: "Restored \(result.restored.count) pictures")
                    : TrashNotice.partialRestore(restored: result.restored.count, failed: result.failedCount),
                canUndo: result.failedCount > 0,
                undoTarget: result.failedCount > 0 ? .run(run.id) : nil))
            scan()
        }
        return trashJob
    }

    private func show(_ notice: Notice) {
        removal.show(notice)
    }

    func dismissNotice() { removal.dismissNotice() }
}
