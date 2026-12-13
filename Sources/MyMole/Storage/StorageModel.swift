import MyMoleDesign
import AppKit
import StorageKit
import Observation

/// A file from anywhere in the tree, for the Large Files table.
struct LargeFile: Identifiable, Hashable, Sendable {
    let path: String
    let name: String
    let folder: String
    let size: Int64
    let modified: Date
    let kind: FileKind
    /// What moving it frees, where the scan saw it share blocks with clones.
    var reclaim: Reclaim? = nil
    var id: String { path }
    var marked: Marked { Marked(path: path, name: name, size: size, isFolder: false) }
}

/// The Browse list's filter: name, kind and when things last changed.
struct BrowseFilter: Hashable, Codable {
    var query = ""
    var kind: FileKind?
    var date = DateFilter()
    /// Look through the whole scan, not only the open folder.
    var wholeScan = false

    var isActive: Bool { !query.isEmpty || kind != nil || date.isActive }
    var criteriaCount: Int { (query.isEmpty ? 0 : 1) + (kind == nil ? 0 : 1) + (date.isActive ? 1 : 0) }
    mutating func clearCriteria() {
        query = ""
        kind = nil
        date = DateFilter()
    }

    func matches(_ e: DiskEntry) -> Bool { matcher()(e) }

    /// The filter with its text and dates prepared once, for every row of a folder.
    func matcher() -> @Sendable (DiskEntry) -> Bool {
        guard isActive else { return { _ in true } }
        let (search, kind, date) = (TextQuery(query), kind, date.prepared())
        return { e in
            guard !e.pending else { return false }
            return (kind == nil || e.kind == kind) && date.matches(e.modified)
                && search.matches(texts: [e.name], facts: SearchQuery.Facts(
                    name: e.name, size: e.size, modified: e.modified, kind: e.kind, isFolder: e.folder != nil,
                    hidden: SearchQuery.isHidden(name: e.name, folder: (e.path as NSString).deletingLastPathComponent)))
        }
    }
}

/// Something marked for removal.
struct Marked: Hashable, Sendable {
    let path: String
    let name: String
    let size: Int64
    let isFolder: Bool
    var needsRefresh = false
    var proof: FolderContents.Item?

    static func parent(of path: String, in paths: Set<String>) -> String? {
        var parent = (path as NSString).deletingLastPathComponent
        while !parent.isEmpty {
            if paths.contains(parent) { return parent }
            let next = (parent as NSString).deletingLastPathComponent
            if next == parent { break }
            parent = next
        }
        return nil
    }
}

/// State of the disk map: the scanned tree, where the user is in it, what's
/// marked, and what the last Trash move can undo.
@MainActor
@Observable
final class StorageModel {
    private let edition: Edition

    init(edition: Edition = .current) { self.edition = edition }


    typealias Scan = @Sendable (String, ScanProgress, Int, @escaping @Sendable (Folder) -> Void, @Sendable (Folder) -> Void, Set<String>) -> ScanResult
    @ObservationIgnored var scanFolder: Scan = { path, progress, workers, root, subtree, skip in
        StorageScanner.scan(path: path, progress: progress, workers: workers, onRoot: root, onSubtree: subtree, skip: skip)
    }
    @ObservationIgnored var scanBudget = ScanBudget.shared
    @ObservationIgnored private var scanSession: DiskScanSession?
    /// Reads a folder of the map again, leaving out the hard-linked files
    /// counted in the rest of the map or by the folders read before it.
    @ObservationIgnored var scanSubfolderCounting: @Sendable (String, ScanProgress, Int, Set<String>, FileKind?, CountedLinks) -> ScanResult = {
        StorageScanner.scan(path: $0, progress: $1, workers: $2, skip: $3, inheritedKind: $4, counted: $5)
    }
    /// The same for tests, whose walks count every hard-linked file they meet.
    var scanSubfolder: @Sendable (String, ScanProgress, Int, Set<String>, FileKind?) -> ScanResult {
        get {
            let read = scanSubfolderCounting
            return { read($0, $1, $2, $3, $4, CountedLinks()) }
        }
        set { scanSubfolderCounting = { path, progress, workers, skips, kind, _ in newValue(path, progress, workers, skips, kind) } }
    }
    @ObservationIgnored private var mapReader: (owner: UUID, job: Task<Void, Never>)?
    @ObservationIgnored var collectFiles: @Sendable (Folder, @Sendable () -> Bool) -> [LargeFile] = {
        StorageModel.collectLargeFiles($0, limit: .max, stop: $1)
    }
    /// The ways the disk map can be drawn, picked from the toolbar menu.
    enum Chart: String, CaseIterable, Identifiable {
        case rings, wheel, pie, boxes, columns, bars
        var id: String { rawValue }

        var title: String {
            switch self {
            case .rings: String(localized: "Rings")
            case .wheel: String(localized: "Wheel")
            case .pie: String(localized: "Pie")
            case .boxes: String(localized: "Boxes")
            case .columns: String(localized: "Columns")
            case .bars: String(localized: "Bars")
            }
        }

        var detail: String {
            switch self {
            case .rings: String(localized: "Sunburst, four levels deep")
            case .wheel: String(localized: "One ring, total in the middle")
            case .pie: String(localized: "Classic pie with labels")
            case .boxes: String(localized: "Treemap, two levels")
            case .columns: String(localized: "Icicle, levels left to right")
            case .bars: String(localized: "Ranked bars")
            }
        }

        var symbol: String {
            switch self {
            case .rings: "circle.circle"
            case .wheel: "circle.dashed.inset.filled"
            case .pie: "chart.pie"
            case .boxes: "square.grid.3x3.square"
            case .columns: "rectangle.split.3x1"
            case .bars: "chart.bar.xaxis"
            }
        }
    }
    enum Tab: Hashable { case browse, largeFiles, changes, skipped }

    /// Folders inside the mapped one the user had skipped, for this scan.
    private(set) var skipped: [String] = []

    /// A scan opened from a file, only to look at: where it came from and
    /// when it was made. Nothing can be chosen or moved while it's shown.
    private(set) var opened: (file: String, date: Date)?
    private(set) var exportProblem: String?
    /// The sheet that chooses what a report of the map holds.
    var showReport = false
    /// The sheet that shows what macOS counts as System Data.
    var showSystemData = false

    /// Writes the finished scan to a file the user picks.
    func exportScan() {
        guard let root, !scanning, !trashing, opened == nil else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(root.name) \(Date.now.formatted(date: .numeric, time: .omitted)).mymolescan"
            .replacingOccurrences(of: "/", with: "-")
        panel.message = String(localized: "Save this scan to look at later, on this Mac or another")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task {
            // Every folder and listed file of the map: put together and written off the
            // main thread, as a reader of the map that a move waits for.
            let saved = await readMap { root -> String? in
                do {
                    try ScanExport(of: root).data().write(to: url, options: .atomic)
                    return nil
                } catch {
                    return error.localizedDescription
                }
            }
            guard let failed = saved else { return }
            exportProblem = failed.map { String(localized: "The scan couldn't be saved: \($0)") }
            showNotice(Notice(text: failed == nil ? String(localized: "Saved the scan to \(url.lastPathComponent)") : exportProblem ?? "", canUndo: false))
        }
    }

    /// Opens a saved scan to look at.
    func openExportedScan() {
        guard !scanning, !trashing else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.message = String(localized: "Open a scan saved from MyMole, to look at")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { await open(exported: url) }
    }

    func open(exported url: URL) async {
        let read = await Task.detached(priority: .userInitiated) { () -> Result<(ScanExport, Folder, ScanIndex, [LargeFile]), ScanExport.Failure> in
            guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= ScanExport.byteLimit,
                let data = try? Data(contentsOf: url)
            else { return .failure(.tooLarge) }
            do {
                let export = try ScanExport.read(data)
                let tree = export.tree()
                return .success((export, tree, ScanIndex(tree, limit: .max), Self.collectLargeFiles(tree, limit: .max)))
            } catch let f as ScanExport.Failure {
                return .failure(f)
            } catch {
                return .failure(.damaged)
            }
        }.value
        switch read {
        case .failure(let f):
            let why: String = switch f {
            case .tooLarge: String(localized: "It's larger than a saved scan can be.")
            case .notAScan: String(localized: "It isn't a scan saved from MyMole.")
            case .newerVersion: String(localized: "It was saved by a newer MyMole.")
            case .damaged: String(localized: "It's damaged.")
            }
            showNotice(Notice(text: String(localized: "\(url.lastPathComponent) couldn't be opened: \(why)"), canUndo: false))
        case .success(let (export, tree, index, large)):
            present(tree, rootPath: export.rootPath, index: index, large: large, opened: (url.lastPathComponent, export.date))
        }
    }

    /// Shows a finished map that didn't come from a scan here: a saved scan
    /// being opened (`opened`), to look at.
    func present(_ tree: Folder, rootPath: String, index: ScanIndex, large: [LargeFile], opened: (file: String, date: Date)?) {
        guard !trashing else { return }
        progress?.cancel()
        epoch += 1
        refreshing = false
        scanning = false
        marked.removeAll()
        allContentsChoice = nil
        denied = []
        skipped = []
        history = []
        compare(from: nil, to: nil)
        diskCapacity = nil
        self.rootPath = rootPath
        root = tree
        current = tree
        self.index = index
        installLargeFiles(large, spill: nil)
        liveFiles = tree.fileCount
        liveBytes = tree.size
        self.opened = opened
        revision += 1
    }

    /// Leaves `path` out of every scan from now on, and maps again without it.
    func skipFromNowOn(_ path: String) {
        DiskMapSkips.add(path)
        // What a map leaves out changed, not what's on the disk: the whole map is read.
        scan(path: rootPath)
    }

    /// Every folder and listed file of the finished scan, for searching it whole.
    private(set) var index: ScanIndex? {
        didSet {
            movedSinceIndex = []
            movedFolders = []
        }
    }
    /// What moves took out of the map since its index was made. A search of
    /// the whole scan leaves these out by their paths, so its worker never
    /// reads a map that a move or an Undo is changing on the main thread.
    private(set) var movedSinceIndex = Set<String>()
    private var movedFolders = Set<String>()

    /// Both the index and the spilled list are snapshots of the same scan.
    /// A file-only move needs just one lookup, regardless of the batch size.
    var isRemoved: @Sendable (String) -> Bool {
        let paths = movedSinceIndex, folders = movedFolders
        return { path in
            paths.contains(path) || (!folders.isEmpty && Marked.parent(of: path, in: folders) != nil)
        }
    }

    /// Work off the main thread that reads the map on screen, such as a
    /// report being counted or put together. A move and an Undo change the
    /// map in place, so they wait for these first.
    @ObservationIgnored private var mapReaders: [UUID: Task<Void, Never>] = [:]

    /// Reads the map on screen off the main thread. Nil without a map, and
    /// while a move or an Undo runs; one that starts later waits for this.
    func readMap<T: Sendable>(_ read: @escaping @Sendable (Folder) -> T) async -> T? {
        guard let root, !trashing else { return nil }
        let id = UUID()
        let work = Task.detached(priority: .userInitiated) { read(root) }
        mapReaders[id] = Task { _ = await work.value }
        let value = await work.value
        mapReaders[id] = nil
        return value
    }

    private func mapReadersDone() -> Task<Void, Never>? {
        let readers = Array(mapReaders.values)
        return readers.isEmpty ? nil : Task { for reader in readers { await reader.value } }
    }
    /// Where saved scans are kept; tests use a folder of their own.
    var snapshotBase: URL = SnapshotStore.defaultBase
    private(set) var root: Folder? {
        didSet {
            guard root !== oldValue else { return }
            mapPresentation = nil
            forgetPrunedNodes()
            if let oldValue { ChartLayouts.forget(map: ObjectIdentifier(oldValue)) }
        }
    }
    /// What a view put together from the map on screen and keeps between
    /// drawings, such as the Browse list's rows. It goes with the map, so
    /// it never keeps the folders of a map that was replaced.
    @ObservationIgnored var mapPresentation: AnyObject?
    private(set) var current: Folder?
    private(set) var rootPath = Home.path {
        didSet { if rootPath != oldValue { largeFileFilters = .init() } }
    }
    private(set) var scanning = false
    /// A scan of the folder already mapped is running: the earlier map
    /// stays on screen, with its folder and selection, until the new one is
    /// complete, and stays if the scan is stopped.
    private(set) var refreshing = false
    /// The tree on screen is the one a running scan is still writing.
    var showingLive: Bool { scanning && !refreshing }
    // The root may already list folders while every branch is still
    // pending. Track the first drawable result at publication time.
    private var hasLiveBytes = false
    var awaitingChart: Bool {
        showingLive && (root == nil || (current === root && !hasLiveBytes))
    }
    var currentIsEmpty: Bool {
        guard let current, isReady(current), !current.unreadable, !showingLive || current.isFinished else { return false }
        return current.subfolders.isEmpty && current.listedFiles.isEmpty && current.smallFileCount == 0
    }
    private(set) var liveFiles = 0
    private(set) var liveBytes: Int64 = 0
    private(set) var denied: [String] = [] {
        didSet {
            // The optional section can disappear on a new or refreshed scan.
            if denied.isEmpty, tab == .skipped { tab = .browse }
        }
    }
    /// Saved scans of the mapped folder, newest first.
    private(set) var history: [SnapshotRef] = []
    /// The two scans being compared (older → newer).
    private(set) var compareFrom: SnapshotRef?
    private(set) var compareTo: SnapshotRef?
    private(set) var changes: [Change] = []
    /// Net change of the whole folder between the two scans; nil when a scan
    /// was incomplete or couldn't be read, so the total isn't known.
    private(set) var overallDelta: Int64? = 0
    /// Why the comparison is partial or failed, or nil.
    private(set) var compareProblem: String?
    private(set) var comparing = false
    // Keep filters with the cached projection across pane changes.
    var largeFileFilters = LargeFilesView.Filters()
    let largeFileRows = OffMain<LargeFilesView.Listed>(.init())
    private(set) var largeFiles: [LargeFile] = [] {
        didSet {
            largeFilesRevision &+= 1
            // Streaming additions keep the visible table until the next
            // projection. Replacements must never show an older scan's rows.
            if !scanning || largeFiles.isEmpty || tab != .largeFiles {
                if largeFileRows.settled || largeFileRows.working { largeFileRows.reset(to: .init()) }
            }
        }
    }
    private(set) var largeFilesRevision: UInt64 = 0
    /// The large files on disk instead, once they're past the memory budget
    /// of Large results; `largeFiles` is empty then.
    private(set) var largeFilesSpill: SpillTable?
    /// What a large file list may take in memory; tests set their own.
    @ObservationIgnored var largeResultBudget: @Sendable () -> Int64? = { ResultSize.current().memoryBudget() }
    @ObservationIgnored var spillBase = SpillTable.defaultBase

    /// The spilled rows still in the map.
    var spillKeep: @Sendable (SpillTable.Row) -> Bool {
        let removed = isRemoved
        return { !removed($0.path) }
    }

    /// Puts a new large file list in place, in memory or on disk, and lets
    /// the previous table go: a spill never outlives the result it holds.
    private func installLargeFiles(_ files: [LargeFile], spill: SpillTable?) {
        let old = largeFilesSpill
        largeFilesSpill = spill
        largeFiles = spill == nil ? files : []
        if let old, old !== spill { Task.detached(priority: .utility) { old.remove() } }
    }

    /// Writes `files` to disk when they'd take more memory than `budget`;
    /// nil keeps them in memory, also when the write fails or is stopped.
    nonisolated static func spillIfLarge(_ files: [LargeFile], budget: Int64?, base: URL, stop: () -> Bool) -> SpillTable? {
        guard let budget, !files.isEmpty else { return nil }
        let cost = ResultSize.memoryCost(pathBytes: files.reduce(0) { $0 + $1.path.utf8.count }, rows: files.count)
        guard cost > budget else { return nil }
        return try? SpillTable(writing: files.lazy.map { SpillTable.Row(path: $0.path, size: $0.size, modified: $0.modified, kind: $0.kind) },
                               in: base, stop: stop)
    }
    private(set) var lastDuration: TimeInterval?
    private(set) var incomplete = false
    /// Bumped whenever the tree's shape changes (streamed subtree, prune,
    /// undo) so charts re-lay out exactly then and not on every hover.
    private(set) var revision = 0 { didSet { cachedBars = nil } }
    @ObservationIgnored private var cachedBars: (folder: Folder, live: Bool, parts: RankedChartParts)?
    /// Top-level subtrees finished so far in a running scan.
    private var completed = Set<ObjectIdentifier>()

    static let chartKey = "diskMap.chart"
    /// Where the chart choice is kept; tests give their own.
    @ObservationIgnored var settings: UserDefaults = .standard
    @ObservationIgnored private var chartSave: Task<Void, Never>?
    /// Saved only when it changes, and a moment after: a write to the
    /// defaults draws every view that reads a setting again, and the switch
    /// itself is drawn first. Quick switches are saved once.
    var chart: Chart = Chart(rawValue: UserDefaults.standard.string(forKey: StorageModel.chartKey) ?? "") ?? .rings {
        didSet {
            guard chart != oldValue else { return }
            chartSave?.cancel()
            let value = chart.rawValue, settings = settings
            chartSave = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(300))
                guard !Task.isCancelled else { return }
                settings.set(value, forKey: StorageModel.chartKey)
            }
        }
    }
    var colorByKind = false
    var tab: Tab = .browse
    var hovered: Segment?
    /// Rows selected in Browse (including opened descendants in the tree);
    /// selected folders light up in the chart too.
    var selection = Set<String>()
    var browseFilter = BrowseFilter()
    /// Open branches survive pane changes and replacement of a completed map.
    var treeExpanded = Set<String>()
    var marked: [String: Marked] = [:] { didSet { markRevision &+= 1 } }
    private(set) var markRevision: UInt64 = 0
    var markedPaths: Set<String> {
        if let top = markedTop, top.revision == markRevision, top.paths.count == marked.count { return top.paths }
        return Set(marked.keys)
    }
    private var protectionRevision: UInt64 = 0
    let removalHints = RemovalHints()
    var removalHintKey: RemovalHints.Key { .init(selection: markRevision, scope: epoch, protections: protectionRevision, busy: trashing) }
    var currentRemovalHints: RemovalHints.Value? { removalHints.value(for: removalHintKey) }
    func invalidateRemovalHints() { protectionRevision &+= 1 }
    @ObservationIgnored private var hintLookup: Task<Void, Never>?
    private struct HintRequest: Sendable {
        let key: RemovalHints.Key
        let revision: Int
        let items: [Marked]
        let known: [String: Reclaim]
    }
    @ObservationIgnored private var lastHintRequest: HintRequest?

    func warmRemovalHints() async {
        guard !marked.isEmpty, !trashing, opened == nil else { return }
        let key = removalHintKey
        // The live refresh and selection changes can overlap. Only one
        // lookup reads the map, and only the current choice can use it.
        while let lookup = hintLookup {
            await lookup.value
            guard !Task.isCancelled, key == removalHintKey else { return }
        }
        let shown = revision
        if lastHintRequest?.key != key || lastHintRequest?.revision != shown {
            let selected = marked
            if !showingLive, root != nil {
                let lookup = Task {
                    defer { hintLookup = nil }
                    guard key == removalHintKey, shown == revision, !showingLive else { return }
                    let request = await readMap { root in
                        let items = Array(selected.values)
                        return HintRequest(key: key, revision: shown, items: items,
                                           known: Self.knownReclaims(items, parentAt: root.find))
                    }
                    guard key == removalHintKey, shown == revision else { return }
                    lastHintRequest = request
                }
                hintLookup = lookup
                await lookup.value
            } else {
                let items = Array(selected.values)
                lastHintRequest = HintRequest(key: key, revision: shown, items: items, known: liveReclaims(items))
            }
        }
        guard !Task.isCancelled, key == removalHintKey, shown == revision,
              let request = lastHintRequest, request.key == key, request.revision == shown else { return }
        await removalHints.update(.init(key: key, items: request.items, protections: protections,
                                       inspectOpenFiles: edition.inspectsOpenFiles, known: request.known))
    }

    /// During a walk only the presentation actor can tell which branches are published.
    private func liveReclaims(_ items: [Marked]) -> [String: Reclaim] {
        guard root != nil else { return [:] }
        return Self.knownReclaims(items, parentAt: accessibleFolder, ready: isReady)
    }

    /// Index the chosen names, so checking one file doesn't build dictionaries
    /// for all its siblings. A file-only choice never touches subfolders.
    private nonisolated static func knownReclaims(
        _ items: [Marked], parentAt: (String) -> Folder?, ready: (Folder) -> Bool = { !$0.wasNotScanned }
    ) -> [String: Reclaim] {
        var out: [String: Reclaim] = [:]
        for (parentPath, children) in Dictionary(grouping: items, by: { ($0.path as NSString).deletingLastPathComponent }) {
            guard let parent = parentAt(parentPath), ready(parent) else { continue }
            var files: [String: Marked] = [:], folders: [String: Marked] = [:]
            for item in children {
                let name = (item.path as NSString).lastPathComponent
                if item.isFolder { folders[name] = item } else { files[name] = item }
            }
            if !folders.isEmpty {
                for f in parent.subfolders {
                    guard let item = folders.removeValue(forKey: f.name) else { continue }
                    if ready(f), f.isFinished, f.size == item.size { out[item.path] = f.reclaim }
                    if folders.isEmpty { break }
                }
            }
            if !files.isEmpty {
                for f in parent.listedFiles {
                    guard let item = files.removeValue(forKey: f.name) else { continue }
                    if f.size == item.size { out[item.path] = f.reclaim.holding(blocksOf: item.path) }
                    if files.isEmpty { break }
                }
            }
        }
        return out
    }

    /// What moving each outermost item frees: from the tree where it was
    /// read, else the file as it is now. A folder the tree doesn't hold
    /// counts its size.
    nonisolated static func reclaims(of items: [Marked], known: [String: Reclaim], stop: () -> Bool = { false }) -> [String: Reclaim] {
        let top = Set(Trasher.outermost(items.map(\.path)))
        return topReclaims(items.filter { top.contains($0.path) }, known: known, stop: stop)
    }

    private nonisolated static func topReclaims(_ items: [Marked], known: [String: Reclaim], stop: () -> Bool) -> [String: Reclaim] {
        var out: [String: Reclaim] = [:]
        for item in items {
            guard !stop() else { break }
            if let reclaim = known[item.path] {
                out[item.path] = reclaim
            } else if !item.isFolder, let reclaim = Reclaim.file(at: item.path) {
                out[item.path] = reclaim
            } else {
                out[item.path] = Reclaim(bytes: item.size)
            }
        }
        return out
    }

    /// What moving the chosen items frees, once worked out off the main thread.
    var markedFrees: Int64? { currentRemovalHints?.frees }
    var showReview = false {
        didSet { if !showReview { reviewScan = nil } }
    }
    private var reviewScan: Int?
    var browseSort: FileSortRequest?
    private let removal = TrashFlow<Run>()
    var notice: Notice? { removal.notice }

    typealias Notice = TrashNotice

    private enum Pruned {
        case folder(parent: Folder, child: Folder, path: String)
        case file(parent: Folder, item: FileItem, path: String)
        case smallFiles(parent: Folder, Folder.SmallFiles)
        /// Taken from a map that has been replaced since: what an Undo
        /// counts is kept, the folders of that map are not. No path stands
        /// for a folder's smaller files, which come back only all together.
        case gone(path: String?, bytes: Int64)

        var holdsNodes: Bool { if case .gone = self { false } else { true } }

        var withoutNodes: Pruned {
            switch self {
            case .folder(_, let child, let path): .gone(path: path, bytes: child.size)
            case .file(_, let item, let path): .gone(path: path, bytes: item.size)
            case .smallFiles(_, let small): .gone(path: nil, bytes: small.bytes.total)
            case .gone: self
            }
        }
    }

    private var progress: ScanProgress?
    private var poller: Task<Void, Never>?
    private var epoch = 0
    /// The running scan was started ahead of need, not by the user.
    private var scanInBackground = false
    /// Memory pressure stopped a scan started ahead of need; its partial
    /// map goes once the scan has ended.
    private var releaseAfterStop = false
    /// What the pane maps when it opens without a map; only a map of this
    /// is let go under memory pressure, since opening brings it back.
    @ObservationIgnored var mapsOnOpen = Home.path
    /// A move that can still be put back, and where in the tree its
    /// entries were taken from.
    private struct Run: UndoableRun {
        let id: UUID
        var records: [TrashRecord]
        var pruned: [Pruned]
        var removedFiles: [LargeFile] = []
        var refreshAfterUndo = false
        /// What each moved item freed, by its original path, so what comes
        /// back is taken off the history's total in the same measure.
        var reclaims: [String: Reclaim] = [:]
    }

    /// The history record of the move Undo would put back.
    var undoLogID: UUID? { removal.latestID }
    /// Something from the last move can still be put back, and nothing else runs.
    var canUndo: Bool { removal.canUndo() }
    /// Whether the move of this history record can still be put back.
    func canUndo(run id: UUID) -> Bool { removal.canUndo(id) }

    // MARK: Scanning

    /// A saved scan younger than this makes launch skip the walk; opening
    /// the pane still scans.
    static let freshFor: TimeInterval = 30 * 60
    /// How long a saved scan makes launch skip the walk at this responsiveness; nil never.
    @ObservationIgnored var freshWindow: @MainActor (TimeInterval) -> TimeInterval? = { Responsiveness.current().freshWindow($0) }

    /// At launch: walks `path` with fewer threads and low priority, unless a
    /// recent scan is saved or the map is already loaded.
    func prewarm(path: String) async {
        guard root == nil, !scanning else { return }
        let run = epoch
        // The saved scans are read off the main actor; reading may also
        // migrate an older format. History is not a restorable browse tree.
        if let window = freshWindow(Self.freshFor) {
            let (base, keyOf) = (snapshotBase, historyKeyOf)
            let excluded = DiskMapSkips.under(path).relative
            let fresh = await Task.detached(priority: .utility) {
                // A disk without a history has no saved scan to trust.
                guard let key = keyOf(path), let last = SnapshotStore.history(for: key, base: base).first else { return false }
                let age = Date().timeIntervalSince(last.date)
                guard age >= 0, age < window, let saved = SnapshotStore.load(last) else { return false }
                return saved.rootPath == path && !saved.incomplete && saved.excluded == excluded
            }.value
            if fresh { return }
        }
        guard !Task.isCancelled, run == epoch, root == nil, !scanning else { return }
        scan(path: path, background: true)
    }

    func scan(path: String, background: Bool = false) {
        cancelPendingRescan()
        #if SMOKE
        guard let scope = try? SyntheticRun.current(), path == scope.home || path.hasPrefix(scope.home + "/") else { return }
        #endif
        // The tree mustn't be swapped while a move or Undo works on it; the
        // scan starts once that's done.
        guard !trashing else {
            scanAfterTrash = (path, background)
            return
        }
        showReview = false
        allContentsChoice = nil
        scanSession?.retire()
        progress?.cancel()
        epoch += 1
        let run = epoch
        // On this Mac's own disks, what changes from now on is collected, so a rescan can read only that.
        pendingWatcher?.stop()
        pendingWatcher = Volumes.detachableName(of: path) == nil ? changeWatch.watch(path, changeWatch.now()) : nil
        watcherRun = run
        let session = DiskScanSession()
        scanSession = session
        scanInBackground = background
        releaseAfterStop = false
        // Every result is complete: nothing a scan finds is left out of a list or a search.
        let indexLimit = Int.max
        let p = ScanProgress(collectsFound: true, keepsFound: .max)
        progress = p
        // The same folder again, with a complete map in place: that map stays.
        // A saved scan opened from a file is never that map: its rows are read-only
        // and from another moment, so scanning its folder starts a map of its own.
        let keepsMap = opened == nil && path == rootPath && root != nil && (!scanning || refreshing)
        refreshing = keepsMap
        opened = nil
        rootPath = path
        if !keepsMap {
            incomplete = false
            diskCapacity = nil
            index = nil
            root = nil
            current = nil
            hovered = nil
            marked.removeAll()
            denied = []
            installLargeFiles([], spill: nil)
        }
        completed = []
        hasLiveBytes = false
        scanning = true
        scanStarted = .now
        stopAsked = nil
        liveFiles = 0
        liveBytes = 0
        // Earlier scans of this folder can be compared while the new one
        // runs, once they're read off the main actor.
        if !keepsMap {
            history = []
            compare(from: nil, to: nil)
        }
        let base = snapshotBase
        // The disk is asked once, off the main thread, which history is its own; the scan saves under the same answer.
        mapHistoryKey = nil
        let keyAsked = self.historyKey(for: path)
        Task { [weak self] in
            let found = await Task.detached(priority: .userInitiated) { () -> [SnapshotRef] in
                guard let key = await keyAsked.value else { return [] }
                return SnapshotStore.history(for: key, base: base)
            }.value
            // A scan that already finished has read the newer history itself.
            guard let self, run == epoch, scanning else { return }
            showHistory(found)
        }

        poller?.cancel()
        let interval = Responsiveness.current().publishInterval
        // Large files trickle into their list about twice a second, whatever the counts' pace.
        let foundEvery = max(1, Int((Duration.milliseconds(600) / interval).rounded()))
        poller = Task { [weak self] in
            var tick = 0
            while !Task.isCancelled {
                self?.liveFiles = p.files
                self?.liveBytes = p.bytes
                tick += 1
                if tick % foundEvery == 0 { self?.addFound(p.drainFound(), run: run) }
                try? await Task.sleep(for: interval)
            }
        }

        let level = PerformanceLevel.inEffect()
        let workers = level.workers(background: background)
        let (budget, scanFolder, collectFiles) = (scanBudget, scanFolder, collectFiles)
        let (memoryBudget, spillBase) = (largeResultBudget(), spillBase)
        let skips = DiskMapSkips.under(path)
        skipped = skips.full.sorted()
        scanJob = Task.detached(priority: level.priority(background: background)) { [weak self] in
            defer { session.finish() }
            let result = await budget.walk(background: background, progress: p) {
                scanFolder(path, p, workers,
                           { r in Task { @MainActor in self?.installRoot(r, run: run) } },
                           { f in Task { @MainActor in self?.subtreeDone(f, run: run) } }, skips.full)
            }
            guard session.beginFinalization() else { return }
            guard let result else {
                await self?.finish(nil, large: [], snapshot: nil, index: nil, run: run)
                return
            }
            // A cancelled refresh never replaces the visible completed map.
            // Its large-file list, search index and history are also discarded.
            if (result.cancelled || p.isCancelled) && keepsMap {
                await self?.finish(result, large: nil, snapshot: nil, index: nil, run: run, stopped: true)
                return
            }
            // The root was on screen all along, so its totals are summed on
            // the main actor, where it's read; the walk never writes it.
            await MainActor.run { result.root.finish() }
            if result.cancelled || p.isCancelled {
                await self?.addFound(p.drainFound(), run: run)
                await self?.finish(result, large: nil, snapshot: nil, index: nil, run: run, stopped: true)
                return
            }
            let large = collectFiles(result.root, { p.isCancelled })
            let spill = p.isCancelled ? nil : Self.spillIfLarge(large, budget: memoryBudget, base: spillBase, stop: { p.isCancelled })
            // For searching the whole scan; the tree doesn't change until it's handed over.
            let index = p.isCancelled ? nil : ScanIndex(result.root, limit: indexLimit, stop: { p.isCancelled })
            // Kept for comparing even when part couldn't be read, marked so
            // what was missed never shows as having shrunk or vanished.
            let snapshot = p.isCancelled
                ? nil
                : Snapshot(
                    of: result.root, incomplete: !result.deniedPaths.isEmpty || result.root.unreadable, excluded: skips.relative, stop: { p.isCancelled })
            // Read once: a stop between two reads mustn't both install the table and delete it.
            let stopped = p.isCancelled
            if stopped { spill?.remove() }
            await self?.finish(result, large: stopped ? nil : (spill == nil ? large : []), snapshot: stopped ? nil : snapshot,
                               historyKey: keyAsked, index: stopped ? nil : index, run: run, stopped: stopped, spill: stopped ? nil : spill)
        }
    }

    /// The whole map again. On this Mac's own disks, after a complete scan,
    /// only the folders the file system's event history says changed are
    /// read again; when it can't say for sure, the whole map is.
    func rescan() {
        cancelPendingRescan()
        guard let root, let watcher, watcher.root == rootPath, root.path == rootPath, opened == nil, !incomplete,
              !scanning, !trashing
        else { scan(path: rootPath); return }
        // The watcher that takes over starts before this one is asked, so a
        // change made in between is in at least one of them; one in both is
        // only read twice.
        let next = changeWatch.watch(rootPath, changeWatch.now())
        guard let changed = changeWatch.flush(watcher) else {
            next?.stop()
            scan(path: rootPath)
            return
        }
        let toRead = ChangedFolders.toRead(changed, in: root)
        if toRead.isEmpty {
            // Nothing is read, so the watcher that has seen everything since the map was made stays.
            next?.stop()
            let flush = changeWatch.flush
            // A change made a moment ago may not have reached the history yet: it's asked once more.
            // A rescan from there starts its own next watcher before it asks.
            rescanJob = Task { [weak self] in
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let self else { return }
                self.rescanJob = nil
                guard self.root === root, !self.scanning, !self.trashing else { return }
                guard let again = flush(watcher), again.isEmpty else { self.rescan(); return }
                self.showNotice(Notice(text: String(localized: "Nothing has changed since the last scan."), canUndo: false))
            }
            return
        }
        if toRead.contains(rootPath) {
            next?.stop()
            scan(path: rootPath)
            return
        }
        refreshFolders(toRead, in: root, whole: .some(next))
    }

    /// How changes under a map are watched: the event history's clock, a
    /// watcher from a moment on, and what a watcher has collected so far.
    /// Tests give their own.
    struct ChangeWatch: Sendable {
        var now: @Sendable () -> ChangedFolders.EventID = { ChangedFolders.now() }
        var watch: @Sendable (String, ChangedFolders.EventID) -> ChangedFolders.Watcher? = { ChangedFolders.Watcher(root: $0, since: $1) }
        var flush: @Sendable (ChangedFolders.Watcher) -> [String]? = { $0.flush() }
    }
    @ObservationIgnored var changeWatch = ChangeWatch()

    /// The key a folder's saved scans are kept under (`Volumes.historyKey`),
    /// nil for a disk that keeps none. It may ask the disk, so it's asked
    /// off the main thread. Tests give their own.
    @ObservationIgnored var historyKeyOf: @Sendable (String) -> String? = { Volumes.historyKey(for: $0) }
    /// The mapped folder's history key, as asked when its scan started.
    @ObservationIgnored private var mapHistoryKey: (path: String, key: Task<String?, Never>)?

    /// The history key of `path`: the one its scan asked for, else asked now.
    private func historyKey(for path: String) -> Task<String?, Never> {
        if let known = mapHistoryKey, known.path == path { return known.key }
        let keyOf = historyKeyOf
        let key = Task.detached(priority: .userInitiated) { keyOf(path) }
        mapHistoryKey = (path, key)
        return key
    }

    /// What has changed under the map since its scan started, on this Mac's own disks.
    @ObservationIgnored private var watcher: ChangedFolders.Watcher?
    /// The running scan's, until it ends with a complete map.
    @ObservationIgnored private var pendingWatcher: ChangedFolders.Watcher?
    @ObservationIgnored private var watcherRun = 0
    /// The second look when the first found nothing changed.
    @ObservationIgnored private(set) var rescanJob: Task<Void, Never>?

    private func cancelPendingRescan() {
        rescanJob?.cancel()
        rescanJob = nil
    }

    var refreshTitle: String {
        tab == .browse ? String(localized: "Refresh Current Folder") : String(localized: "Rescan Entire Map")
    }

    /// Refresh only the open folder. The enclosing map and its history keep
    /// their existing measurements; only an explicit Rescan walks the root.
    func refreshCurrent() {
        guard opened == nil, !scanning, !trashing else { return }
        guard tab == .browse else { rescan(); return }
        guard let root, let current, current !== root else { rescan(); return }
        guard isReady(current) else { return }
        refreshFolders([current.path], in: root, whole: nil)
    }

    /// Reads `paths` again, one after another, and puts them in the map in
    /// one go. `whole` is set when this stands in for a whole-map rescan:
    /// then a folder that can't be fully read means the whole map is read.
    private func refreshFolders(_ paths: [String], in root: Folder, whole: ChangedFolders.Watcher??) {
        cancelPendingRescan()
        showReview = false
        allContentsChoice = nil
        progress?.cancel()
        scanSession?.retire()
        epoch += 1
        let run = epoch
        let session = DiskScanSession()
        scanSession = session
        let p = ScanProgress()
        progress = p
        refreshing = true
        scanning = true
        scanStarted = .now
        stopAsked = nil
        liveFiles = 0
        liveBytes = 0
        let parts = paths.map { ($0, root.find(path: $0)?.inheritedKind, DiskMapSkips.under($0).full) }
        let level = PerformanceLevel.inEffect()
        let workers = level.workers(background: false)
        // The hard-linked files the map counts outside these folders stay
        // counted where they are. Collected off the main thread, as a reader
        // of the map that a move waits for.
        let predecessor = mapReader?.job
        let owner = UUID()
        let counting = Task.detached(priority: level.priority(background: false)) {
            await predecessor?.value
            return root.countedLinks(outside: paths, stop: { p.isCancelled })
        }
        let barrier = Task { _ = await counting.value }
        mapReader = (owner, barrier)
        Task { [weak self] in
            await barrier.value
            if self?.mapReader?.owner == owner { self?.mapReader = nil }
        }
        let read = scanSubfolderCounting
        let budget = scanBudget
        poller?.cancel()
        let interval = Responsiveness.current().publishInterval
        poller = Task { [weak self] in
            while !Task.isCancelled {
                self?.liveFiles = p.files
                self?.liveBytes = p.bytes
                try? await Task.sleep(for: interval)
            }
        }
        scanJob = Task.detached(priority: level.priority(background: false)) { [weak self] in
            defer { session.finish() }
            // One set for every folder read, so a file with names in two of them is counted in one.
            let counted = CountedLinks(await counting.value ?? [])
            var results: [(String, ScanResult)] = []
            for (path, kind, skips) in parts {
                guard !p.isCancelled, let r = await budget.walk(background: false, progress: p, { read(path, p, workers, skips, kind, counted) }) else { break }
                results.append((path, r))
            }
            await self?.finishFolderRefresh(results.count == parts.count ? results : nil, map: root, progress: p, session: session, run: run, whole: whole)
        }
    }

    private func finishFolderRefresh(_ results: [(String, ScanResult)]?, map: Folder,
                                     progress: ScanProgress, session: DiskScanSession, run: Int,
                                     whole: ChangedFolders.Watcher??) async {
        guard run == epoch else { return }
        guard let results, !results.contains(where: { $0.1.cancelled }), !progress.isCancelled, session.beginFinalization() else {
            finish(nil, large: nil, snapshot: nil, index: nil, run: run)
            return
        }
        guard results.allSatisfy({ !$0.1.root.unreadable && $0.1.deniedPaths.isEmpty }) else {
            finish(nil, large: nil, snapshot: nil, index: nil, run: run)
            if whole != nil { scan(path: rootPath); return }
            showNotice(Notice(text: String(localized: "This folder couldn't be fully read. Its previous scan stays."), canUndo: false))
            return
        }
        let paths = results.map(\.0)
        // A copy briefly reads the presented map. Serialize such readers and
        // let removal join them even if another scan has since superseded us.
        let predecessor = mapReader?.job
        let owner = UUID()
        let collect = collectFiles
        let indexLimit = Int.max
        let (memoryBudget, spillBase) = (largeResultBudget(), spillBase)
        let keyAsked = whole == nil ? nil : self.historyKey(for: map.path)
        let worker = Task.detached(priority: .userInitiated) {
            await predecessor?.value
            // Every folder read again goes into one copy of the map, not a copy each.
            let patched = results.isEmpty ? map
                : map.replacingSubtrees(results.map { (target: $0.0, replacement: $0.1.root) }, stop: { progress.isCancelled })
            guard !progress.isCancelled, let updated = patched else { return nil as (Folder, [LargeFile], ScanIndex, SpillTable?, Snapshot?, String?)? }
            let files = collect(updated, { progress.isCancelled })
            guard !progress.isCancelled else { return nil }
            let index = ScanIndex(updated, limit: indexLimit, stop: { progress.isCancelled })
            let spill = progress.isCancelled ? nil : Self.spillIfLarge(files, budget: memoryBudget, base: spillBase, stop: { progress.isCancelled })
            guard !progress.isCancelled else { spill?.remove(); return nil }
            // Standing in for a whole-map rescan, it adds to the history the same way.
            let snapshot = whole == nil ? nil : Snapshot(of: updated, incomplete: false, excluded: DiskMapSkips.under(updated.path).relative, stop: { progress.isCancelled })
            // Known before the save is handed over, so the queue every pane's saves share never waits for a disk.
            let key = snapshot == nil ? nil : await keyAsked?.value
            return (updated, files, index, spill, snapshot, key)
        }
        let barrier = Task { _ = await worker.value }
        mapReader = (owner, barrier)
        let prepared = await worker.value
        if mapReader?.owner == owner { mapReader = nil }
        guard run == epoch, !progress.isCancelled, let (updated, files, index, spill, snapshot, historyKey) = prepared else {
            prepared?.3?.remove()
            if let prepared { RetiredValue(prepared).releaseLater() }
            if run == epoch { finish(nil, large: nil, snapshot: nil, index: nil, run: run) }
            return
        }
        let previous = RetiredValue((root, current, self.index, largeFiles))
        let location = current?.lineage.reversed().map(\.path) ?? []
        root = updated
        current = location.lazy.compactMap { updated.find(path: $0) }.first ?? updated
        self.index = index
        installLargeFiles(files, spill: spill)
        selection = Self.held(selection, in: updated)
        marked = marked.filter { key, _ in !paths.contains { path in key == path || key.hasPrefix(path + "/") || path.hasPrefix(key + "/") } }
        denied.removeAll { d in paths.contains { d == $0 || d.hasPrefix($0 + "/") } }
        if let whole {
            watcher?.stop()
            watcher = whole
            watcherRun = run
        }
        if let snapshot, let key = historyKey {
            let base = snapshotBase
            StoreWrites.submit { [weak self] in
                SnapshotStore.save(snapshot, key: key, base: base)
                let found = SnapshotStore.history(for: key, base: base)
                Task { @MainActor in
                    guard let self, run == self.epoch else { return }
                    self.showHistory(found)
                }
            }
        }
        hovered = nil
        lastDuration = nil
        finish(nil, large: nil, snapshot: nil, index: nil, run: run)
        previous.releaseLater()
        readDiskSpace(of: rootPath, run: run)
    }

    func cancelScan() {
        cancelPendingRescan()
        if scanning, stopAsked == nil { stopAsked = .now }
        progress?.cancel()
        guard scanning else { return }
        let run = epoch, wait = stopWait
        stopWatch?.cancel()
        stopWatch = Task { [weak self] in
            try? await Task.sleep(for: wait)
            guard !Task.isCancelled, let self, run == self.epoch, self.scanning, self.stopAsked != nil else { return }
            self.letGo(run: run)
        }
    }

    /// Dropping folder access also ends observation of the completed map.
    func stop() {
        cancelScan()
        watcher?.stop()
        watcher = nil
        pendingWatcher?.stop()
        pendingWatcher = nil
    }

    /// How long Stop waits for the disk before it stops waiting.
    @ObservationIgnored var stopWait: Duration = .seconds(2)
    @ObservationIgnored private var stopWatch: Task<Void, Never>?

    /// A slow or vanished network disk can take minutes to answer one read,
    /// which nothing can interrupt. Stop doesn't wait for it: the read is
    /// left to end on its own, its result is never shown, and a map it was
    /// still writing goes; a complete map being refreshed stays.
    private func letGo(run: Int) {
        let partial = !refreshing
        finish(nil, large: nil, snapshot: nil, index: nil, run: run)
        epoch += 1
        if partial {
            root = nil
            current = nil
            hovered = nil
            index = nil
            marked.removeAll()
            installLargeFiles([], spill: nil)
        }
        showNotice(Notice(text: String(localized: "The disk is slow to answer, so MyMole stopped waiting. Its last read ends on its own when the disk answers."),
                          canUndo: false))
    }

    /// When the running scan started, and when it was asked to stop.
    @ObservationIgnored private var scanStarted: ContinuousClock.Instant?
    @ObservationIgnored private var stopAsked: ContinuousClock.Instant?

    /// The running walk, so a caller can wait for it to end.
    let fileScans = FileScanJobs()
    private(set) var scanJob: Task<Void, Never>? {
        didSet { fileScans.track(scanJob) }
    }

    /// Maps `path`. In the App Sandbox a place outside the home folder is
    /// opened through the folder panel, which is what gives access to it.
    func map(place path: String) {
        if edition.isSandboxed, !path.hasPrefix(Home.path + "/"), path != Home.path {
            let panel = NSOpenPanel()
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            panel.directoryURL = URL(fileURLWithPath: path)
            panel.message = String(localized: "Choose the folder or disk to map, so MyMole may read it")
            if panel.runModal() == .OK, let url = panel.url { scan(path: url.path) }
            return
        }
        scan(path: path)
    }

    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.directoryURL = URL(fileURLWithPath: rootPath)
        panel.message = String(localized: "Choose a folder or disk to map")
        if panel.runModal() == .OK, let url = panel.url { scan(path: url.path) }
    }

    /// Merges large files found mid-scan into the list, keeping the biggest.
    /// The finished scan replaces the list with the complete one.
    private func addFound(_ found: [FoundFile], run: Int) {
        // While the earlier map stays, so does its list.
        guard run == epoch, scanning, !refreshing, !found.isEmpty else { return }
        // Added in place: a copy of the whole list for every batch would grow with the scan.
        largeFiles.append(contentsOf: found.map { f in
            LargeFile(path: f.path, name: f.name, folder: f.folder, size: f.size, modified: f.modified, kind: f.kind,
                      reclaim: f.reclaim.flatMap { $0.bytes < f.size ? $0 : nil })
        })
    }

    /// The largest files listed at the standard result size.
    nonisolated static let standardLargeFiles = 5000

    /// Whether `folder` has a folder or a listed file at `path`.
    nonisolated static func holds(_ folder: Folder, _ path: String) -> Bool {
        if folder.find(path: path) != nil { return true }
        let name = (path as NSString).lastPathComponent
        return folder.find(path: (path as NSString).deletingLastPathComponent)?.listedFiles.contains { $0.name == name } ?? false
    }

    /// Which of `paths` `folder` has as a folder or a listed file, as
    /// `holds` answers for each. Each parent folder is found once and its
    /// entries' names are put in a set, so carrying over the selection of a
    /// whole folder takes one pass over it.
    nonisolated static func held(_ paths: Set<String>, in folder: Folder) -> Set<String> {
        let base = folder.path
        var out = Set<String>()
        for (parentPath, group) in Dictionary(grouping: paths, by: { ($0 as NSString).deletingLastPathComponent }) {
            var names = Set<String>()
            if let parent = folder.find(path: parentPath) {
                names.reserveCapacity(parent.subfolders.count + parent.listedFiles.count)
                for f in parent.subfolders { names.insert(f.name) }
                for f in parent.listedFiles { names.insert(f.name) }
            }
            for path in group where path == base || names.contains((path as NSString).lastPathComponent) { out.insert(path) }
        }
        return out
    }

    private func installRoot(_ r: Folder, run: Int) {
        guard run == epoch, root == nil, !refreshing else { return }
        if let scanStarted { Timings.record(.firstMap, since: scanStarted) }
        root = r
        current = r
        if r.looseBytes > 0 { hasLiveBytes = true }
        revision += 1
    }

    private func subtreeDone(_ f: Folder, run: Int) {
        guard run == epoch, scanning, !refreshing else { return }
        completed.insert(f.id)
        if !hasLiveBytes && f.size > 0 { hasLiveBytes = true }
        revision += 1
    }

    private func finish(_ r: ScanResult?, large: [LargeFile]?, snapshot: Snapshot?, historyKey: Task<String?, Never>? = nil, index: ScanIndex?, run: Int,
                        stopped: Bool = false, spill: SpillTable? = nil) {
        // A table that didn't become the list on screen goes at once.
        defer { if let spill, spill !== largeFilesSpill { spill.remove() } }
        guard run == epoch else { return }
        scanSession = nil
        poller?.cancel()
        if let stopAsked, stopped || r?.cancelled != false { Timings.record(.stop, since: stopAsked) }
        stopAsked = nil
        // A scan that doesn't replace the map leaves its watcher as it was.
        if watcherRun == run, r == nil || refreshing && (r?.cancelled == true || stopped) {
            pendingWatcher?.stop()
            pendingWatcher = nil
        }
        guard let r else {
            refreshing = false
            scanning = false
            liveFiles = root?.fileCount ?? 0
            liveBytes = root?.size ?? 0
            revision += 1
            return
        }
        // A stopped rescan leaves the earlier, complete map as it was.
        if refreshing && (r.cancelled || stopped) {
            refreshing = false
            scanning = false
            liveFiles = root?.fileCount ?? 0
            liveBytes = root?.size ?? 0
            revision += 1
            return
        }
        refreshing = false
        let previous = RetiredValue((root, current, self.index, largeFiles))
        defer { previous.releaseLater() }
        self.index = index
        // Keep the folder the user drilled into, and what's selected there
        // as far as the new map still has it. Marks were made against the
        // earlier sizes, so they start over.
        let keep = current.map(\.path)
        let selected = selection
        root = r.root
        current = keep.flatMap { r.root.find(path: $0) } ?? r.root
        hovered = nil
        if !trashing && (!showReview || reviewScan != run) { marked.removeAll() }
        if let current { selection = Self.held(selected, in: current) }
        denied = r.deniedPaths
        incomplete = stopped || r.cancelled || !r.deniedPaths.isEmpty || r.root.unreadable
        // A complete map knows the moment it was read from, so a rescan can ask what changed since.
        // The new map's watcher takes over; a partial map has none, so its rescan reads it all.
        if watcherRun == run {
            watcher?.stop()
            watcher = incomplete ? nil : pendingWatcher
            if incomplete { pendingWatcher?.stop() }
            pendingWatcher = nil
        }
        if let large { installLargeFiles(large, spill: spill) }
        lastDuration = r.duration
        liveFiles = r.root.fileCount
        liveBytes = r.root.size
        // On another disk, the history is that disk's own; a disk that
        // can't say which it is keeps none.
        if let snapshot, let historyKey {
            // A scan started ahead of need adds to the history only every
            // few hours, so relaunches don't push older scans out of it.
            // Saved and read back off the main actor, in order with the
            // other saved results.
            let background = scanInBackground
            let base = snapshotBase
            // The key was asked of the disk as the scan started. The save is
            // handed over once it's known, so neither the map nor the queue
            // every pane's saves go through waits for a disk that stops answering.
            Task { [weak self] in
                guard let key = await historyKey.value else { return }
                StoreWrites.submit { [weak self] in
                    if !background || SnapshotStore.isDue(for: key, base: base) { SnapshotStore.save(snapshot, key: key, base: base) }
                    let found = SnapshotStore.history(for: key, base: base)
                    Task { @MainActor in
                        guard let self, run == self.epoch else { return }
                        self.showHistory(found)
                    }
                }
            }
        }
        scanning = false
        revision += 1
        if releaseAfterStop {
            releaseAfterStop = false
            releaseMap()
            return
        }
        readDiskSpace(of: r.root.path, run: run)
    }

    /// Memory macOS asked back. A scan started ahead of need stops, and the
    /// partial map it leaves goes. Under critical pressure a finished map of
    /// the home folder goes too while the pane isn't on screen; opening the
    /// pane maps again, and saved scans and Changes stay.
    func relieveMemory(critical: Bool, onScreen: Bool) {
        if !onScreen || tab != .largeFiles { largeFileRows.reset(to: .init()) }
        if scanning, scanInBackground, !refreshing {
            releaseAfterStop = !onScreen
            cancelScan()
            return
        }
        if critical, !onScreen { releaseMap() }
    }

    /// A lean setting doesn't keep the map while you're elsewhere; opening
    /// the pane maps again. The same guards as under memory pressure apply.
    func releaseIdleMap() { releaseMap() }

    /// Lets go of the map, unless anything depends on it: marks, a move or
    /// its Undo, a scan, or a map opened from a file.
    private func releaseMap() {
        guard root != nil, !scanning, !trashing, marked.isEmpty, !canUndo, opened == nil, rootPath == mapsOnOpen else { return }
        let previous = RetiredValue((root, current, index, largeFiles))
        defer { previous.releaseLater() }
        ChartLayouts.removeAll()
        root = nil
        current = nil
        diskCapacity = nil
        hovered = nil
        index = nil
        installLargeFiles([], spill: nil)
        selection = []
        revision += 1
    }

    /// How the disk the map was made of is used beyond the map, read off the
    /// main thread once a scan is in.
    var diskSpace: DiskSpace? {
        guard let diskCapacity else { return nil }
        guard let diskSnapshots, diskSnapshots.run == epoch else { return diskCapacity }
        return DiskSpace(total: diskCapacity.total, used: diskCapacity.used, purgeable: diskCapacity.purgeable, snapshots: diskSnapshots.names)
    }
    private var diskCapacity: DiskSpace?
    private var diskSnapshots: (run: Int, names: [String]?)?
    @ObservationIgnored var readSpace: @Sendable (String) -> DiskSpace? = { DiskSpace.capacity(volumeOf: $0) }
    @ObservationIgnored private var pendingDiskRead: (path: String, run: Int)?
    @ObservationIgnored private var diskReadRunning = false
    private static let diskReads = DispatchQueue(label: "mymole.disk-space", qos: .utility)

    private func readDiskSpace(of path: String, run: Int) {
        pendingDiskRead = (path, run)
        startDiskRead()
    }

    private func startDiskRead() {
        guard !diskReadRunning, let request = pendingDiskRead else { return }
        pendingDiskRead = nil
        guard request.run == epoch else { return }
        diskReadRunning = true
        let read = readSpace
        // An external volume may be slow. Keep only the latest pending request.
        Self.diskReads.async { [weak self] in
            let space = read(request.path)
            Task { @MainActor [weak self] in
                guard let self else { return }
                diskReadRunning = false
                if request.run == epoch, root?.path == request.path, diskCapacity != space { diskCapacity = space }
                startDiskRead()
            }
        }
    }

    @ObservationIgnored var readSnapshots: @Sendable (String) -> [String]? = { DiskSpace.snapshots(of: $0) }
    @ObservationIgnored private var snapshotReadRequested: Int?
    @ObservationIgnored private var snapshotReadRunning = false

    /// Only the popover and System Data ask for snapshot names. They share
    /// the answer for this scan, even when the disk cannot list them.
    func loadDiskSnapshots() {
        guard !scanning, opened == nil, root != nil, snapshotReadRequested != epoch else { return }
        snapshotReadRequested = epoch
        startSnapshotRead()
    }

    private func startSnapshotRead() {
        guard !snapshotReadRunning, snapshotReadRequested == epoch, !scanning, let root else { return }
        snapshotReadRunning = true
        let (run, path, read) = (epoch, root.path, readSnapshots)
        Task { [weak self] in
            let names = await ScanBudget.onOwnThread { read(path) }
            guard let self else { return }
            snapshotReadRunning = false
            if run == epoch, self.root?.path == path {
                diskSnapshots = (run, names)
            } else {
                startSnapshotRead()
            }
        }
    }

    /// The saved scans of the folder, newest first, and by default the newest
    /// against the one before it.
    private func showHistory(_ found: [SnapshotRef]) {
        history = found
        compare(from: found.dropFirst().first, to: found.first)
    }

    /// Compares two saved scans. Loading and diffing run off the main actor;
    /// a newer request supersedes one still in flight.
    func compare(from: SnapshotRef?, to: SnapshotRef?) {
        compareFrom = from
        compareTo = to
        compareEpoch += 1
        let run = compareEpoch
        guard let from, let to, from != to else {
            // A comparison still running is superseded by this one.
            changes = []
            overallDelta = 0
            compareProblem = nil
            comparing = false
            return
        }
        // Always diff older → newer, whichever order they were picked in.
        let (a, b) = from.date <= to.date ? (from, to) : (to, from)
        comparing = true
        let threshold = Self.changeThreshold
        Task.detached(priority: .userInitiated) { [weak self] in
            let result = StorageModel.comparison(SnapshotStore.load(a), SnapshotStore.load(b), threshold: threshold)
            await self?.applyComparison(result, run: run)
        }
    }

    struct Comparison: Equatable {
        var changes: [Change]
        var delta: Int64?
        var problem: String?
    }

    /// The changes from `old` to `new`. The total is only known when both
    /// scans were read and complete; the changes listed are only those an
    /// incomplete scan can't fake (see `Snapshot.changes`).
    /// The smallest change Changes lists, as chosen there.
    nonisolated static let thresholdKey = "diskMap.changeThreshold"
    nonisolated static let thresholds: [Int64] = [10 * 1_048_576, 50 * 1_048_576, 200 * 1_048_576]
    nonisolated static var changeThreshold: Int64 {
        let v = Int64(UserDefaults.standard.integer(forKey: thresholdKey))
        return thresholds.contains(v) ? v : 50 * 1_048_576
    }

    nonisolated static func comparison(_ old: Snapshot?, _ new: Snapshot?, threshold: Int64 = 50 * 1_048_576) -> Comparison {
        guard let old, let new else {
            return Comparison(changes: [], delta: nil, problem: String(localized: "One of these scans couldn't be read, so they can't be compared."))
        }
        let diff = old.changes(to: new, threshold: threshold)
        guard !old.incomplete && !new.incomplete else {
            let problem = old.incomplete && new.incomplete
                ? String(localized: "Part of both scans couldn't be read, so the overall change isn't known. Only changes the readable parts show are listed.")
                : old.incomplete
                    ? String(localized: "Part of the older scan couldn't be read, so the overall change isn't known. Only changes the readable parts show are listed.")
                    : String(localized: "Part of the newer scan couldn't be read, so the overall change isn't known. Only changes the readable parts show are listed.")
            return Comparison(changes: diff, delta: nil, problem: problem)
        }
        return Comparison(changes: diff, delta: new.totalSize - old.totalSize, problem: nil)
    }

    private(set) var compareEpoch = 0

    private func applyComparison(_ result: Comparison, run: Int) {
        guard run == compareEpoch else { return }
        changes = result.changes
        overallDelta = result.delta
        compareProblem = result.problem
        comparing = false
    }

    nonisolated static func collectLargeFiles(_ root: Folder, limit: Int = StorageModel.standardLargeFiles, stop: () -> Bool = { false }) -> [LargeFile] {
        guard limit > 0, !stop() else { return [] }
        // Trimmed back to `limit` whenever twice as many are held; without a
        // limit nothing is trimmed and the list grows as needed.
        let batch = limit > Int.max / 2 ? Int.max : limit * 2
        var out: [LargeFile] = []
        out.reserveCapacity(min(batch, 16_384))
        var cutoff = Int64.min
        func largestFirst(_ a: LargeFile, _ b: LargeFile) -> Bool { a.size == b.size ? a.path < b.path : a.size > b.size }
        var stack = [root]
        while let f = stack.popLast() {
            if stop() { return [] }
            var path: String?
            for item in f.listedFiles where item.size >= cutoff {
                if stop() { return [] }
                if path == nil { path = f.path }
                let path = path!
                out.append(
                    LargeFile(
                        path: path + "/" + item.name, name: item.name, folder: path, size: item.size,
                        modified: item.modified, kind: item.kind,
                        reclaim: item.shared > 0 ? item.reclaim.holding(blocksOf: path + "/" + item.name) : nil))
                if out.count >= batch {
                    out.sort(by: largestFirst)
                    out.removeLast(out.count - limit)
                    cutoff = out.last?.size ?? Int64.min
                }
            }
            stack.append(contentsOf: f.subfolders)
        }
        out.sort(by: largestFirst)
        return out.count <= limit ? out : Array(out.prefix(limit))
    }

    /// While scanning, only top-level subtrees that have finished are shown;
    /// the rest are still being written by the scanner.
    var isReady: (Folder) -> Bool {
        let live = showingLive
        let done = completed
        let r = root
        return { f in
            guard !f.wasNotScanned else { return false }
            guard live else { return true }
            if f === r { return true }
            var top = f
            while let parent = top.parent {
                if parent === r { return done.contains(top.id) }
                top = parent
            }
            return false
        }
    }

    /// What the charts leave out: while scanning, the subtrees not yet
    /// finished; otherwise nothing with bytes, so the charts can follow the
    /// map's own order (folders not scanned are empty).
    var hiding: ((Folder) -> Bool)? { showingLive ? isReady : nil }

    /// Hovering and resizing keep the same ranks until navigation or a tree update.
    func barRanks(in folder: Folder) -> RankedChartParts {
        if let cachedBars, cachedBars.folder === folder, cachedBars.live == showingLive { return cachedBars.parts }
        let parts = RankedChartParts(of: folder, limit: 40, include: hiding)
        cachedBars = (folder, showingLive, parts)
        return parts
    }

    func isPending(_ f: Folder) -> Bool { !isReady(f) }

    /// A folder's size as far as it's known: its own total once finished,
    /// else the sum of the parts that are (the root, mid-scan).
    func chartedSize(_ f: Folder) -> Int64 {
        guard showingLive, f.parent == nil else { return f.size }
        return barRanks(in: f).bytes
    }

    // MARK: Navigation

    func open(_ f: Folder) {
        guard isReady(f) else { return }
        current = f
        hovered = nil
        selection = []
        revision += 1
    }

    /// Hovered, or selected in the list.
    func isHighlighted(_ s: Segment) -> Bool {
        if hovered == s { return true }
        // Asked for every segment on every frame a chart draws.
        if case .folder(let f) = s, !selection.isEmpty { return selection.contains(f.path) }
        return false
    }

    /// Opens the folder at `path` in Browse, selecting `select` inside it.
    func show(folder path: String, select: String? = nil) {
        guard let f = accessibleFolder(path) else { return }
        open(f)
        if let select { selection = [select] }
        tab = .browse
    }

    func back() {
        guard let p = current?.parent else { return }
        open(p)
    }

    var lineage: [Folder] { current?.lineage ?? [] }

    private func accessibleFolder(_ path: String) -> Folder? {
        guard let root else { return nil }
        if showingLive, path != root.path {
            let base = root.path == "/" ? "/" : root.path + "/"
            guard path.hasPrefix(base), let first = path.dropFirst(base.count).split(separator: "/").first,
                  let top = root.subfolders.first(where: { $0.name == first }), completed.contains(top.id) else { return nil }
        }
        return root.find(path: path)
    }

    func reveal(_ path: String) {
        NSWorkspace.shared.selectFile(path, inFileViewerRootedAtPath: "")
    }

    // MARK: Marking

    func isMarked(_ path: String) -> Bool { marked[path] != nil }

    func toggle(_ m: Marked) {
        guard opened == nil, !trashing else { return }
        // A complete outermost set has no hidden children to uncover on removal.
        // Overlapping or externally replaced choices take the normal rebuild path.
        let complete = hasCompleteMarks
        if let prior = marked[m.path] {
            marked[m.path] = nil
            if complete {
                markedTop?.paths.remove(m.path)
                markedTop?.bytes -= prior.size
                markedTop?.revision = markRevision
            }
        } else if complete, let top = markedTop, !Self.hasFolder(above: m.path, in: top.paths),
                  !Self.containsChild(of: m.path, in: top.paths) {
            marked[m.path] = m
            markedTop?.paths.insert(m.path)
            markedTop?.bytes += m.size
            markedTop?.revision = markRevision
        } else {
            mark([m])
        }
    }

    private static func containsChild(of path: String, in choices: Set<String>) -> Bool {
        guard path.count > 1 else { return false }
        let prefix = path + "/"
        return choices.contains { $0.hasPrefix(prefix) }
    }

    func mark(_ items: [Marked]) {
        guard opened == nil, !trashing else { return }
        // What was chosen is already outermost, so only the new items are
        // looked up: each among the folders above it, and what they hold
        // among what was chosen before.
        let before = chosenTop().paths
        var incoming: [String: Marked] = [:]
        incoming.reserveCapacity(items.count)
        for m in items { incoming[m.path] = m }
        let all = before.union(incoming.keys)
        let added = Set(incoming.keys.filter { !Self.hasFolder(above: $0, in: all) })
        if before.isEmpty {
            if added.count != incoming.count { incoming = incoming.filter { added.contains($0.key) } }
            marked = incoming
            markedTop = (markRevision, added, incoming.values.reduce(0) { $0 + $1.size })
            return
        }
        let holders = added.count <= 16 ? added.filter { $0.count > 1 }.map { $0 + "/" } : []
        let inside: (String) -> Bool = added.count <= 16
            ? { path in holders.contains { path.hasPrefix($0) } }
            : { path in Self.hasFolder(above: path, in: added) }
        let top = before.filter { !inside($0) }.union(added)
        var chosen: [String: Marked] = [:]
        chosen.reserveCapacity(top.count)
        for path in top {
            if let prior = marked[path], prior.proof != nil { chosen[path] = prior }
            else { chosen[path] = incoming[path] ?? marked[path] }
        }
        marked = chosen
        markedTop = (markRevision, top, chosen.values.reduce(0) { $0 + $1.size })
    }

    /// A disk-backed choice belongs to the exact map, presentation and
    /// selection that requested it. Read and merge outside the UI callback.
    func chooseSpilled(_ table: SpillTable, order: [UInt32]?, paths: Set<String>?,
                       replacing previous: Task<Void, Never>?, current: @escaping @MainActor () -> Bool) -> Task<Void, Never> {
        previous?.cancel()
        let key = removalHintKey, shown = revision, existing = marked, removed = isRemoved
        return Task {
            await previous?.value
            guard !Task.isCancelled, !key.busy, opened == nil, !showReview, key == removalHintKey,
                  shown == revision, current() else { return }
            let work = Task.detached(priority: .userInitiated) { () -> ([String: Marked], Set<String>, Int64)? in
                var chosen = existing
                let numbers = order ?? Array(0..<UInt32(table.count))
                let complete = table.visitRows(numbers, stop: { Task.isCancelled }) { row in
                    guard paths?.contains(row.path) ?? true, !removed(row.path), chosen[row.path] == nil else { return }
                    chosen[row.path] = Marked(path: row.path, name: row.name, size: row.size, isFolder: row.isFolder)
                }
                guard complete else { return nil }
                let all = Set(chosen.keys)
                if chosen.values.contains(where: \.isFolder) {
                    for path in all {
                        guard !Task.isCancelled else { return nil }
                        if Self.hasFolder(above: path, in: all) { chosen[path] = nil }
                    }
                }
                return (chosen, all.count == chosen.count ? all : Set(chosen.keys), chosen.values.reduce(0) { $0 + $1.size })
            }
            let choice = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            guard !Task.isCancelled, key == removalHintKey, shown == revision, opened == nil,
                  !showReview, current() else { return }
            guard let (items, top, bytes) = choice else { reportUnreadableList(); return }
            marked = items
            markedTop = (markRevision, top, bytes)
        }
    }

    func reportUnreadableList() {
        showNotice(Notice(text: String(localized: "The file list couldn't be read. Scan again to refresh it."), canUndo: false))
    }

    /// Slash is a single ASCII byte, never part of a multibyte scalar.
    /// Avoid a Foundation substring search for every path in a bulk choice.
    private nonisolated static func hasRepeatedSeparator(_ path: String) -> Bool {
        var slash = false
        for byte in path.utf8 {
            if byte == 47 {
                if slash { return true }
                slash = true
            } else { slash = false }
        }
        return false
    }

    /// Outermost choices ignore the root. Clearing listed folders includes it.
    private nonisolated static func hasFolder(above path: String, in paths: Set<String>, includingRoot: Bool = false) -> Bool {
        guard !paths.isEmpty else { return false }
        // Scan absolute paths once, without bridging every ancestor to NSString.
        // Keep Foundation's handling of relative paths and redundant separators.
        if path.utf8.first == 47, path.utf8.last != 47, !hasRepeatedSeparator(path) {
            var rest = path.utf8[...]
            while let slash = rest.lastIndex(of: 47), slash != rest.startIndex {
                rest = rest[..<slash]
                if paths.contains(String(decoding: rest, as: UTF8.self)) { return true }
            }
            return includingRoot && paths.contains("/")
        }
        if includingRoot { return Marked.parent(of: path, in: paths) != nil }
        var cur = (path as NSString).deletingLastPathComponent
        while cur.count > 1 {
            if paths.contains(cur) { return true }
            cur = (cur as NSString).deletingLastPathComponent
        }
        return false
    }

    func unmark(_ paths: some Sequence<String>) {
        guard !trashing else { return }
        let paths = Set(paths)
        removeMarks { paths.contains($0) }
    }

    private var hasCompleteMarks: Bool {
        markedTop?.revision == markRevision && markedTop?.paths.count == marked.count
    }

    private func removeMarks(where remove: (String) -> Bool) {
        let complete = hasCompleteMarks
        let remaining = marked.filter { !remove($0.key) }
        // Even a clear that finds no current marks supersedes pending disk-backed choices.
        marked = remaining
        // A subset of disjoint choices stays disjoint. A partial cache must
        // instead be rebuilt because removing a folder can expose children.
        if complete {
            markedTop = (markRevision, Set(remaining.keys), remaining.values.reduce(0) { $0 + $1.size })
        }
    }

    /// Clearing a listed folder clears separate choices inside it, while
    /// preserving choices elsewhere and any containing folder outside the list.
    func setListedMarks(_ items: [Marked], checked: Bool) {
        guard opened == nil, !trashing else { return }
        if checked { mark(items); return }
        let paths = Set(items.map(\.path))
        removeMarks { paths.contains($0) || Self.hasFolder(above: $0, in: paths, includingRoot: true) }
    }

    func mark(_ s: Segment) -> Marked? {
        guard case .folder(let f) = s else { return nil }
        return Marked(path: f.path, name: f.name, size: f.size, isFolder: true)
    }

    /// Counted once when a folder and something inside it are both marked.
    var markedBytes: Int64 { chosenTop().bytes }

    /// The outermost chosen paths and what they come to, for the choice as
    /// it is: worked out once for each change of `marked`, not on every redraw.
    @ObservationIgnored private var markedTop: (revision: UInt64, paths: Set<String>, bytes: Int64)?

    private func chosenTop() -> (paths: Set<String>, bytes: Int64) {
        if let markedTop, markedTop.revision == markRevision { return (markedTop.paths, markedTop.bytes) }
        let top = Set(Trasher.outermost(marked.keys))
        let bytes = marked.values.reduce(0) { top.contains($1.path) ? $0 + $1.size : $0 }
        markedTop = (markRevision, top, bytes)
        return (top, bytes)
    }

    /// Marks every rebuildable folder directly inside the current one.
    func markRebuildable() {
        guard opened == nil, !trashing else { return }
        mark((current?.subfolders ?? []).filter { $0.rebuildable != nil && isReady($0) }
            .map { Marked(path: $0.path, name: $0.name, size: $0.size, isFolder: true) })
    }

    private(set) var choosingContents = false
    @ObservationIgnored private var contentsChoice: UUID?
    @ObservationIgnored private var allContentsChoice: (folder: String, paths: Set<String>)?

    func chooseAllContents() async {
        guard let current, opened == nil, !trashing, !choosingContents else { return }
        let run = epoch
        let path = current.path
        let id = UUID()
        contentsChoice = id
        choosingContents = true
        defer {
            if contentsChoice == id { choosingContents = false; contentsChoice = nil }
        }
        let files = current.listedFiles
        let sizes = Dictionary(current.subfolders.filter { !isPending($0) }.map { ($0.path, $0.size) }, uniquingKeysWith: { a, _ in a })
        let progress = ScanProgress()
        let choice = await withTaskCancellationHandler {
            await Task.detached(priority: .userInitiated) { () -> (items: [String: Marked], paths: Set<String>, bytes: Int64)? in
                guard let listed = FolderContents.read(path, progress: progress, limit: .max) else { return nil }
                let base = path == "/" ? "" : path
                let knownFiles = Set(files.map { base + "/" + $0.name })
                var items: [String: Marked] = [:]
                items.reserveCapacity(listed.count)
                for item in listed {
                    if progress.isCancelled { return nil }
                    items[item.path] = Marked(path: item.path, name: (item.path as NSString).lastPathComponent,
                                              size: item.isFolder ? (sizes[item.path] ?? 0) : item.bytes, isFolder: item.isFolder,
                                              needsRefresh: !item.isFolder && !knownFiles.contains(item.path), proof: item)
                }
                return (items, Set(items.keys), items.values.reduce(0) { $0 + $1.size })
            }.value
        } onCancel: { progress.cancel() }
        guard !Task.isCancelled, run == epoch, self.current === current, opened == nil, !trashing else { return }
        guard let choice else {
            showNotice(Notice(text: String(localized: "The complete folder contents couldn't be selected. Nothing was added. Check access or choose smaller groups."), canUndo: false))
            return
        }
        // Direct siblings cannot contain one another. Only a merge with
        // earlier choices needs to check for overlapping paths.
        if marked.isEmpty {
            marked = choice.items
            markedTop = (markRevision, choice.paths, choice.bytes)
        } else {
            mark(Array(choice.items.values))
        }
        allContentsChoice = (path, choice.paths)
    }

    private(set) var choosingUnused = false
    @ObservationIgnored var openedSince: UnusedChoice.Opened = UnusedChoice.spotlightOpened
    /// What Choose Unused found, until the user confirms or cancels.
    var unusedOffer: UnusedOffer?
    @ObservationIgnored private var unusedMarks: (scope: (run: Int, revision: Int, folder: ObjectIdentifier), marks: [String: Marked])?

    /// Finds the listed rows nothing has changed or opened for `days` and
    /// offers them; nothing is ticked until `acceptUnused`. What's kept,
    /// still being scanned, unreadable or ruled out by `UnusedChoice` stays
    /// out, and a keep list that can't be read offers nothing.
    func chooseUnused(_ rows: [DiskEntry], days: Int = UnusedChoice.days(), now: Date = Date()) async {
        guard let current, opened == nil, !trashing, !choosingUnused else { return }
        let run = epoch
        let shown = revision
        let candidates = rows.filter { e in
            !e.pending && e.folder?.canChooseByAge != false
        }
        let byPath = Dictionary(candidates.map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a })
        let list = candidates.map {
            UnusedChoice.Candidate(path: $0.path, lastChange: $0.modified, isFolder: $0.folder != nil, rebuildable: $0.folder?.rebuildable != nil)
        }
        let cutoff = UnusedChoice.cutoff(days: days, now: now)
        let protections = protections
        let openedSince = openedSince
        choosingUnused = true
        defer { choosingUnused = false }
        let found = await Task.detached(priority: .userInitiated) { () -> Result<[String], UnusedFailure> in
            guard let kept = try? protections.read() else { return .failure(.keepUnreadable) }
            guard let paths = UnusedChoice.unused(list, since: cutoff, opened: openedSince) else { return .failure(.noAnswer) }
            return .success(paths.filter { !kept($0) })
        }.value
        guard run == epoch, shown == revision, self.current === current, opened == nil, !trashing else { return }
        switch found {
        case .failure(let why): showNotice(Notice(text: why.text, canUndo: false))
        case .success(let paths) where paths.isEmpty:
            showNotice(Notice(text: String(localized: "Nothing here has gone unused for \(UnusedChoice.daysText(days))."), canUndo: false))
        case .success(let paths):
            let marks = paths.compactMap { byPath[$0]?.marked }
            let top = Set(Trasher.outermost(marks.map(\.path)))
            unusedMarks = ((run, shown, ObjectIdentifier(current)), Dictionary(marks.map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a }))
            unusedOffer = UnusedOffer(paths: marks.map(\.path), bytes: marks.filter { top.contains($0.path) }.reduce(0) { $0 + $1.size }, days: days)
        }
    }

    /// Ticks what the confirmed offer named, if the map is still the one it was found in.
    func acceptUnused(_ offer: UnusedOffer) {
        defer { unusedOffer = nil; unusedMarks = nil }
        guard let saved = unusedMarks, let current, saved.scope.run == epoch, saved.scope.revision == revision,
              saved.scope.folder == ObjectIdentifier(current) else { return }
        mark(offer.paths.compactMap { saved.marks[$0] })
    }

    // MARK: Trash

    func beginTrashReview() {
        guard opened == nil, !trashing, !marked.isEmpty else { return }
        reviewScan = epoch
        showReview = true
        confirmationStarted = .now
    }

    @ObservationIgnored private var confirmationStarted: ContinuousClock.Instant?
    func confirmationPresented() {
        if let started = confirmationStarted { Timings.record(.confirmation, since: started) }
        confirmationStarted = nil
    }

    func scannedRisk(for item: Marked) -> PathRisk? {
        let direct = PathRisk.of(item.path)
        guard item.isFolder else { return direct }
        guard let folder = accessibleFolder(item.path), !isPending(folder), !(showingLive && folder === root) else { return direct ?? .incomplete }
        if folder.hasIrreplaceableContents && direct?.isIrreplaceable != true { return folder.scannedRisk }
        return direct ?? folder.scannedRisk ?? (folder.riskComplete ? nil : .incomplete)
    }

    /// Confirmation never waits for a directory reader.
    var canTrash: Bool { !trashing && !marked.isEmpty && opened == nil }
    private(set) var trashing: Bool {
        get { removal.isRunning }
        set { removal.isRunning = newValue }
    }
    enum RemovalPhase { case preparing, stoppingScan, waiting, moving, restoring }
    private(set) var removalPhase: RemovalPhase?
    private(set) var trashJob: Task<Void, Never>? {
        get { removal.job }
        set { removal.job = newValue }
    }
    @ObservationIgnored private var activeRemoval: TrashJob?
    private(set) var removalStopping = false
    /// A report being built and written after its sheet closed.
    var exportingReport = false
    /// How many of the outermost chosen items the move has settled, while it moves.
    var moveProgress: (done: Int, total: Int)? { removal.moveProgress }
    var canStopRemoval: Bool { trashing && activeRemoval != nil && !removalStopping && removalPhase != .restoring }

    func stopRemoval() {
        guard canStopRemoval else { return }
        removalStopping = true
        activeRemoval?.stop()
        cancelScan()
    }
    /// Where moved items go; tests use a folder of their own.
    var trashBackend: TrashBackend = .live
    /// Where its moves and Undos wait their turn among every pane's.
    var jobs: TrashJobs {
        get { removal.jobs }
        set { removal.jobs = newValue }
    }
    /// What the user keeps in other panes: Deep Clean's keep list and the
    /// paths kept in Projects. Tests use lists of their own.
    var protections: UserProtections = .live {
        didSet {
            keep = SharedKeep(protections: protections)
            invalidateRemovalHints()
        }
    }
    /// Deep Clean's keep list and what Projects keeps, for the row menu's Always Keep.
    private(set) var keep = SharedKeep(protections: .live)

    @ObservationIgnored private var keepRead: UUID?

    func reloadKeep() async {
        let id = UUID(), version = protectionRevision
        keepRead = id
        let result = await keep.reloaded()
        guard !Task.isCancelled, keepRead == id, version == protectionRevision else { return }
        keep = result
    }

    /// Keeps the paths, and everything in them, from every removal; what was
    /// chosen of them is no longer chosen.
    func keepAlways(_ paths: [String]) {
        if let why = keep.change(keep: paths, stop: []) {
            stopRemoval()
            showNotice(Notice(text: why, canUndo: false))
        }
        let protected = Set(paths)
        let chosen = markedPaths
        let parents = Set(paths.compactMap { Marked.parent(of: $0, in: chosen) })
        unmark(chosen.filter { parents.contains($0) || protected.contains($0) || Marked.parent(of: $0, in: protected) != nil })
        invalidateRemovalHints()
    }

    func stopKeeping(_ paths: [String]) {
        if let why = keep.change(keep: [], stop: paths) {
            stopRemoval()
            showNotice(Notice(text: why, canUndo: false))
        }
        invalidateRemovalHints()
    }
    /// Where its moves and Undos are written to the history.
    var logURL: URL = CleanupLog.defaultURL

    /// The checks a move from the disk map passes: each item is still the
    /// kind of item that was marked, and nothing the user keeps in another
    /// pane is it, is inside it or holds it. The lists are read again as the
    /// move runs; one that can't be read stops it.
    nonisolated static func gate(folders: Set<String>, protections: UserProtections, proofs: [String: FolderContents.Item] = [:], requireProof: Bool = false) -> TrashGate {
        TrashGate(
            still: { p in
                if let proof = proofs[p] {
                    return proof.path == p && proof.isFolder == folders.contains(p) && proof.isCurrent
                }
                guard !requireProof else { return false }
                var st = stat()
                guard lstat(p, &st) == 0 else { return false }
                return (st.st_mode & S_IFMT == S_IFDIR) == folders.contains(p)
            },
            protections: { try protections.read() })
    }

    /// Moves the marked items to the Trash off the main thread, then prunes
    /// the tree here.
    func trashMarked() {
        // A scan opened from a file names paths it gives no right to.
        guard canTrash, opened == nil else { return }
        if keep.saveProblem != nil, let why = keep.blocker {
            showNotice(Notice(text: why, canUndo: false))
            return
        }
        trashing = true
        removalPhase = .preparing
        let selected = marked
        let chosen = markedTop.flatMap { $0.revision == markRevision ? $0.paths : nil }
        let settled = showingLive ? nil : root
        let cached: [String: Reclaim]?
        if let last = lastHintRequest, last.key.selection == markRevision, last.key.scope == epoch, last.revision == revision {
            cached = last.known
        } else {
            cached = showingLive ? liveReclaims(Array(selected.values)) : nil
        }
        let wasScanning = scanning
        cancelScan()
        let stoppedAt = ContinuousClock.now
        let scanner = readerToJoinBeforePruning()
        let run = epoch
        let backend = trashBackend
        let protections = protections
        let job = jobs.prepare(.moveToTrash)
        activeRemoval = job
        trashJob = Task {
            defer {
                jobs.end(job)
                if activeRemoval === job { activeRemoval = nil }
                removalStopping = false
                trashing = false
                removalPhase = nil
                startScanAfterTrash()
            }
            let preparing = Task.detached(priority: .userInitiated) {
                let top = chosen ?? Set(Trasher.outermost(selected.keys))
                let items = selected.values.filter { top.contains($0.path) }
                var proofs: [String: FolderContents.Item] = [:]
                proofs.reserveCapacity(items.count)
                for item in items {
                    if job.isStopped { break }
                    // Never replace a reviewed identity with a later occupant.
                    if let proof = item.proof {
                        if proof.path == item.path && proof.isCurrent { proofs[item.path] = proof }
                    } else {
                        proofs[item.path] = FolderContents.capture(item.path)
                    }
                }
                // Read before the move, while the files are where they were chosen.
                let gate = Self.gate(folders: Set(items.lazy.filter(\.isFolder).map(\.path)), protections: protections, proofs: proofs, requireProof: true)
                let known = job.isStopped ? [:] : (cached ?? settled.map { Self.knownReclaims(items, parentAt: $0.find) } ?? [:])
                return (items, gate, Self.topReclaims(items, known: known, stop: { job.isStopped }))
            }
            if wasScanning { removalPhase = .stoppingScan }
            await scanner?.value
            Timings.record(.removalScanWait, since: stoppedAt)
            removalPhase = .preparing
            let prepared = await preparing.value
            guard !Task.isCancelled, !job.isStopped, run == epoch, opened == nil else { return }
            removalPhase = .waiting
            let queuedAt = ContinuousClock.now
            _ = await jobs.begin(job)
            Timings.record(.removalQueue, since: queuedAt)
            guard !Task.isCancelled, !job.isStopped, run == epoch, opened == nil else { return }
            let items = prepared.0
            let gate = prepared.1
            removalPhase = .moving
            let movedAt = ContinuousClock.now
            let progress = removal.beginMove(job, total: items.count)
            defer { removal.endMove(job) }
            let files = largeFiles
            let change = await Task.detached(priority: .userInitiated) {
                let outcome = job.moveToTrash(items.map(\.path), through: gate, backend: backend, progress: progress)
                return MapRemoval(outcome, items: items, reclaims: prepared.2, files: files)
            }.value
            Timings.record(.removalMove, since: movedAt)
            trashing = false
            removalPhase = nil
            Timings.measure(.removalApply, rows: items.count) { applyTrash(change) }
            RetiredValue((change, prepared, files)).releaseLater()
        }
    }

    /// A blocked directory read writes only unpublished branches. Retire its
    /// epoch and transfer the published ones instead of waiting for kernel I/O.
    /// Finalization readers of the visible tree are cooperative and must join.
    private func readerToJoinBeforePruning() -> Task<Void, Never>? {
        let shared = mapReader?.job
        let reading = mapReadersDone()
        let active = retireReaderBeforePruning()
        guard shared != nil || reading != nil else { return active }
        return Task { await shared?.value; await reading?.value; await active?.value }
    }

    private func retireReaderBeforePruning() -> Task<Void, Never>? {
        guard scanning, let session = scanSession else { return nil }
        let finalizing = session.retire()
        if !refreshing && finalizing { return scanJob }
        let previous = RetiredValue((root, current, index))
        if !refreshing, let old = root {
            let currentPath = current?.path
            let copy = old.partialPresentation(published: completed)
            root = copy
            current = currentPath.flatMap { copy.find(path: $0) } ?? copy
            index = nil
            incomplete = true
        }
        epoch += 1
        poller?.cancel()
        poller = nil
        scanJob = nil
        scanSession = nil
        progress = nil
        refreshing = false
        scanning = false
        liveFiles = root?.fileCount ?? 0
        liveBytes = root?.size ?? 0
        completed = []
        revision += 1
        previous.releaseLater()
        return nil
    }

    /// The map was replaced: moves that can still be put back let go of its
    /// folders. A kept move then never holds an earlier map in memory, and an
    /// Undo never puts entries back into a map that is no longer shown.
    private func forgetPrunedNodes() {
        for run in removal.shelf.runs where !run.removedFiles.isEmpty || run.pruned.contains(where: \.holdsNodes) {
            removal.shelf.update(run.id) {
                $0.pruned = $0.pruned.map(\.withoutNodes)
                $0.removedFiles = []
            }
        }
    }

    /// A scan asked for while a move or Undo ran.
    private var scanAfterTrash: (path: String, background: Bool)?

    private func startScanAfterTrash() {
        guard let next = scanAfterTrash else { return }
        scanAfterTrash = nil
        scan(path: next.path, background: next.background)
    }

    /// Prepare the immutable parts of the update on the move worker. Only
    /// the presentation actor may actually edit the visible folder tree.
    private struct MapRemoval: Sendable {
        struct Children: Sendable {
            var files: [String: String] = [:]
            var folders: [String: String] = [:]
        }

        let outcome: TrashOutcome
        let paths: Set<String>
        var folders = Set<String>()
        var parents: [String: Children] = [:]
        var bytes: Int64 = 0
        let freed: Int64
        let reclaims: [String: Reclaim]
        var needsRefresh = false
        var remaining: [LargeFile] = []
        var removed: [LargeFile] = []

        init(_ outcome: TrashOutcome, items: [Marked], reclaims: [String: Reclaim], files: [LargeFile]) {
            self.outcome = outcome
            let moved = Set(outcome.moved.map(\.original.path))
            paths = moved
            self.reclaims = reclaims.filter { moved.contains($0.key) }
            for item in items where moved.contains(item.path) {
                bytes += item.size
                needsRefresh = needsRefresh || item.needsRefresh
                let parent = (item.path as NSString).deletingLastPathComponent
                let name = (item.path as NSString).lastPathComponent
                if item.isFolder {
                    folders.insert(item.path)
                    parents[parent, default: Children()].folders[name] = item.path
                } else {
                    parents[parent, default: Children()].files[name] = item.path
                }
            }
            freed = min(bytes, self.reclaims.values.reduce(into: Reclaim()) { $0.add($1) }.bytes)
            guard !moved.isEmpty else { return }
            var folderGone: [String: Bool] = [:]
            remaining = files.filter { file in
                var gone = moved.contains(file.path)
                if !gone && !folders.isEmpty {
                    if let cached = folderGone[file.folder] { gone = cached }
                    else {
                        gone = folders.contains(file.folder) || Marked.parent(of: file.folder, in: folders) != nil
                        folderGone[file.folder] = gone
                    }
                }
                if gone { removed.append(file) }
                return !gone
            }
        }
    }

    private func applyTrash(_ change: MapRemoval) {
        let oldLineage = current?.lineage ?? []
        var pruned: [Pruned] = []
        let (outcome, movedPaths, movedBytes, freed) = (change.outcome, change.paths, change.bytes, change.freed)
        movedSinceIndex.formUnion(movedPaths)
        movedFolders.formUnion(change.folders)
        for (path, entries) in change.parents {
            guard let parent = root?.find(path: path) else { continue }
            for child in parent.removeFolders(named: Set(entries.folders.keys)) {
                if let path = entries.folders[child.name] { pruned.append(.folder(parent: parent, child: child, path: path)) }
            }
            for file in parent.removeFiles(named: Set(entries.files.keys)) {
                if let path = entries.files[file.name] { pruned.append(.file(parent: parent, item: file, path: path)) }
            }
        }
        if let choice = allContentsChoice, !choice.paths.isEmpty, choice.paths.isSubset(of: movedPaths),
           let folder = root?.find(path: choice.folder), folder.smallFileCount > 0 {
            pruned.append(.smallFiles(parent: folder, folder.removeSmallFiles()))
        }
        allContentsChoice = nil
        // Inner marks went along with their folder.
        let removed = { (path: String) in
            movedPaths.contains(path) || (!change.folders.isEmpty && Marked.parent(of: path, in: change.folders) != nil)
        }
        marked = marked.filter { !removed($0.key) }
        selection = selection.filter { !removed($0) }
        hovered = nil
        treeExpanded = treeExpanded.filter { !removed($0) }
        if !change.removed.isEmpty { largeFiles = change.remaining }
        let record = CleanupRecord(source: CleanupSource.diskMap.rawValue, items: outcome.moved.count, bytes: freed, failed: outcome.failed.count)
        let needsRefresh = change.needsRefresh
        if !outcome.moved.isEmpty {
            removal.shelf.add(Run(id: record.id, records: outcome.moved, pruned: pruned, removedFiles: change.removed,
                                  refreshAfterUndo: needsRefresh, reclaims: change.reclaims))
        }
        if needsRefresh, scanAfterTrash == nil { scanAfterTrash = (rootPath, false) }
        CleanupLog.submit(record, to: logURL)
        // If the open folder went to the Trash, step out to its parent.
        if let c = current, removed(c.path) {
            current = oldLineage.reversed().first { !removed($0.path) && root?.find(path: $0.path) === $0 } ?? root
        }
        revision += 1
        var text = outcome.moved.isEmpty && !outcome.failed.isEmpty
            ? nothingMoved(outcome.failed)
            : String(localized: "Moved \(outcome.moved.count) items (\(Freeing.phrase(movedBytes, frees: freed))) to the Trash")
        if !outcome.moved.isEmpty && !outcome.failed.isEmpty { text += String(localized: " · \(outcome.failed.count) skipped") }
        showNotice(Notice(text: text, canUndo: !outcome.moved.isEmpty))
    }

    /// Puts a move back, off the main thread: the one of history record
    /// `id`, or the latest.
    @discardableResult
    func undoTrash(run id: UUID? = nil) -> Task<Void, Never>? {
        guard !trashing, let run = removal.runToRestore(id) else { return nil }
        trashing = true
        removalPhase = .restoring
        cancelScan()
        let scanningJob = scanJob
        let sharedReader = mapReader?.job
        let reading = mapReadersDone()
        trashJob = Task {
            await sharedReader?.value
            await reading?.value
            await scanningJob?.value
            let result = await removal.restore(run)
            var remaining = run
            if !run.removedFiles.isEmpty && !result.restoredPaths.isEmpty {
                let files = largeFiles, removed = run.removedFiles, failed = result.failedPaths
                let (updated, stillOut) = await Task.detached(priority: .userInitiated) {
                    var updated = files
                    var stillOut: [LargeFile] = []
                    for file in removed {
                        if !failed.isEmpty && (failed.contains(file.path) || Marked.parent(of: file.path, in: failed) != nil) {
                            stillOut.append(file)
                        } else {
                            updated.append(file)
                        }
                    }
                    updated.sort { $0.size == $1.size ? $0.path < $1.path : $0.size > $1.size }
                    return (updated, stillOut)
                }.value
                largeFiles = updated
                remaining.removedFiles = stillOut
                RetiredValue((files, removed)).releaseLater()
            }
            trashing = false
            removalPhase = nil
            applyUndo(result, to: remaining)
            if run.refreshAfterUndo, scanAfterTrash == nil { scanAfterTrash = (rootPath, false) }
            startScanAfterTrash()
        }
        return trashJob
    }

    private func applyUndo(_ result: TrashRestoration, to run: Run) {
        let failed = result.failedPaths
        var bytes: Int64 = 0
        var stillOut: [Pruned] = []
        struct Restored {
            let parent: Folder
            var children: [Folder] = []
            var files: [FileItem] = []
        }
        var restored: [ObjectIdentifier: Restored] = [:]
        // Back on disk, but taken from a map that was replaced since: the one on screen is read again.
        var mapIsBehind = false
        for p in run.pruned {
            switch p {
            case .folder(let parent, let child, let path) where !failed.contains(path):
                restored[parent.id, default: Restored(parent: parent)].children.append(child)
                bytes += child.size
            case .file(let parent, let item, let path) where !failed.contains(path):
                restored[parent.id, default: Restored(parent: parent)].files.append(item)
                bytes += item.size
            case .smallFiles(let parent, let small) where failed.isEmpty:
                parent.restoreSmallFiles(small)
                bytes += small.bytes.total
            case .gone(let path, let size) where path.map({ !failed.contains($0) }) ?? failed.isEmpty:
                mapIsBehind = true
                bytes += size
            default:
                stillOut.append(p)
            }
        }
        for group in restored.values {
            group.parent.restoreFolders(group.children)
            group.parent.restoreFiles(group.files)
        }
        if mapIsBehind, root != nil, opened == nil, scanAfterTrash == nil { scanAfterTrash = (rootPath, false) }
        movedSinceIndex.subtract(result.restoredPaths)
        movedFolders.subtract(result.restoredPaths)
        // Counted as the move was: what those items freed.
        if !run.reclaims.isEmpty { bytes = result.restoredPaths.lazy.compactMap { run.reclaims[$0] }.reduce(into: Reclaim()) { $0.add($1) }.bytes }
        result.record(bytes: bytes, in: logURL)
        // What couldn't come back stays ready for another try.
        var remaining = run
        remaining.records = result.failed
        remaining.pruned = stillOut
        removal.shelf.keepRemainder(remaining)
        revision += 1
        showNotice(result.notice)
    }

    func showReportNotice(_ text: String) { showNotice(Notice(text: text, canUndo: false)) }

    private func showNotice(_ notice: Notice) {
        removal.show(notice, resumeUndo: true)
    }

    func dismissNotice() { removal.dismissNotice() }
}
