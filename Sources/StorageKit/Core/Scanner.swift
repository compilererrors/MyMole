import Darwin
import Foundation
import Synchronization

/// Live counters, readable from any thread while a scan runs.
public final class ScanProgress: Sendable {
    let filesCounter = Atomic<Int>(0)
    let foldersCounter = Atomic<Int>(0)
    let bytesCounter = Atomic<Int64>(0)
    let deniedCounter = Atomic<Int>(0)
    let cancelled = Atomic<Bool>(false)
    private let cancellationObservers = Mutex<[UUID: @Sendable () -> Void]>([:])
    /// Large files found since the last `drainFound()`, at most
    /// `keepsFound`: past that only the largest are kept. Collected only
    /// when someone drains them (`collectsFound`).
    let found = Mutex<[FoundFile]>([])
    let collectsFound: Bool
    public let keepsFound: Int
    /// What a scan keeps between drains at the standard result size.
    public static let foundLimit = 10_000

    /// `collectsFound`: large files are handed out while the scan runs.
    public init(collectsFound: Bool = false, keepsFound: Int = ScanProgress.foundLimit) {
        self.collectsFound = collectsFound
        self.keepsFound = max(keepsFound, 1)
    }

    func add(_ files: [FoundFile]) {
        guard collectsFound, !files.isEmpty else { return }
        found.withLock { f in
            f.append(contentsOf: files)
            if f.count > keepsFound {
                f.sort { $0.size > $1.size }
                f.removeLast(f.count - keepsFound)
            }
        }
    }

    /// Takes the large files found since the last call, so a list can fill
    /// in while the scan is still running.
    public func drainFound() -> [FoundFile] {
        found.withLock { f in
            defer { f = [] }
            return f
        }
    }

    public var files: Int { filesCounter.load(ordering: .relaxed) }
    public var folders: Int { foldersCounter.load(ordering: .relaxed) }
    public var bytes: Int64 { bytesCounter.load(ordering: .relaxed) }
    public var denied: Int { deniedCounter.load(ordering: .relaxed) }

    /// Stops the scan at the next directory entry; the result is partial.
    public func cancel() {
        guard !cancelled.exchange(true, ordering: .relaxed) else { return }
        let callbacks = cancellationObservers.withLock { observers in
            let callbacks = Array(observers.values)
            observers.removeAll()
            return callbacks
        }
        // A callback may need another lock, or unregister itself.
        for callback in callbacks { callback() }
    }
    public var isCancelled: Bool { cancelled.load(ordering: .relaxed) }

    /// Registration and cancellation cannot miss one another. Already stopped
    /// progress calls back at once, outside the observer lock.
    package func onCancel(_ callback: @escaping @Sendable () -> Void) -> UUID? {
        let id = UUID()
        let registered = cancellationObservers.withLock { observers in
            guard !isCancelled else { return false }
            observers[id] = callback
            return true
        }
        if !registered { callback() }
        return registered ? id : nil
    }

    package func removeCancellationObserver(_ id: UUID?) {
        guard let id else { return }
        cancellationObservers.withLock { _ = $0.removeValue(forKey: id) }
    }
}

/// A file of at least `Folder.listedFileSize`, reported as soon as it's seen.
public struct FoundFile: Sendable {
    public let name: String
    public let folder: String
    public let size: Int64
    public let modified: Date
    public let kind: FileKind
    /// What removing it frees, with the clone family it may complete.
    public var reclaim: Reclaim? = nil
    public var path: String { folder == "/" ? "/" + name : folder + "/" + name }
}

public struct ScanResult: Sendable {
    public let root: Folder
    /// Folders the scan couldn't open (first 500), so gaps are never silent.
    public let deniedPaths: [String]
    public let duration: TimeInterval
    public let cancelled: Bool
    /// Folders a file server showed inside themselves, through a link it
    /// followed: listed, but neither walked nor counted again (first 500).
    public var loops: [String] = []
    /// The counted files' lengths, as Finder adds them up: more than the
    /// root's size when files are stored compressed.
    public var logicalBytes: Int64 = 0
}

/// File numbers of hard-linked files whose blocks are counted: a walk
/// counts a file at the first of its names it meets and skips the rest.
/// Several scans given one set count each file once among them, and a
/// scan given the files counted elsewhere in a map counts none of them.
public final class CountedLinks: Sendable {
    private let ids: Mutex<Set<UInt64>>

    public init(_ counted: Set<UInt64> = []) { ids = Mutex(counted) }

    /// True when the file wasn't counted yet; it is from now on.
    func insert(_ id: UInt64) -> Bool { ids.withLock { $0.insert(id).inserted } }
}

/// Parallel directory walk into a `Folder` tree.
///
/// Workers pull folders from one shared LIFO stack, so a single enormous
/// subtree (a `node_modules`, `~/Library`) is shared out instead of pinning
/// one thread. Each top-level subfolder is tracked by a pending counter; the
/// moment its last folder is read, its totals are finalized and it's handed
/// to `onSubtree`, which lets the UI fill in while the walk continues.
public enum StorageScanner {
    /// Walkers for a scan someone is waiting on: one per core, which is as
    /// many as `concurrentPerform` runs at once. The app picks its own
    /// through `PerformanceLevel`; these are the library's defaults.
    public static let defaultWorkers = max(ProcessInfo.processInfo.activeProcessorCount, 1)
    /// Walkers for a scan started ahead of need, so it leaves room for the
    /// app and for other scans running at the same time.
    public static let backgroundWorkers = min(max(ProcessInfo.processInfo.activeProcessorCount / 2, 2), defaultWorkers)

    /// Runs on the calling thread until done; call from a background task.
    ///
    /// With `onRoot`, the root is shared from that moment on, so the scanner
    /// leaves its totals to the receiver: call `result.root.finish()` on the
    /// thread that reads the tree. Without it, the result comes back finished.
    /// The hard-linked files in `counted` are left uncounted, and those the
    /// walk counts are added to it.
    public static func scan(
        path: String,
        progress: ScanProgress = ScanProgress(),
        workers: Int = defaultWorkers,
        onRoot: (@Sendable (Folder) -> Void)? = nil,
        onSubtree: @Sendable (Folder) -> Void = { _ in },
        skip: Set<String> = [],
        inheritedKind: FileKind? = nil,
        counted: CountedLinks = CountedLinks()
    ) -> ScanResult {
        let start = Date()
        let root = Folder(name: (path as NSString).lastPathComponent, parent: nil, rootPath: path, inheritedKind: inheritedKind)
        let walk = Walk(rootDevice: DirectoryReader.device(of: path) ?? 0, progress: progress, skip: skip,
                        loops: FolderLoops.apply(to: path) ? FolderLoops.Seen() : nil, readers: max(workers, 1),
                        hardLinks: counted)

        // The root goes first, on this thread, so its top-level folders exist
        // (and can be shown as placeholders) before the parallel walk starts.
        let tops = walk.read(root, path: path)
        walk.tracker.start(count: tops.count)
        for (i, t) in tops.enumerated() { walk.topIndex[ObjectIdentifier(t)] = i }
        onRoot?(root)

        walk.queue.push(tops.map { ($0, $0.path, walk.topIndex[ObjectIdentifier($0)]!) })
        DispatchQueue.concurrentPerform(iterations: max(workers, 1)) { _ in
            while let (folder, folderPath, top) = walk.queue.pop(cancelled: progress) {
                let subs = walk.read(folder, path: folderPath)
                // Counted before they're queued: once queued, another worker
                // can finish one and, with them uncounted, see the subtree
                // as done while most of it is still unread.
                let done = walk.tracker.finished(top: top, added: subs.count)
                walk.queue.push(subs.map { ($0, folderPath + "/" + $0.name, top) })
                if done {
                    tops[top].finish()
                    onSubtree(tops[top])
                }
                walk.queue.done()
            }
        }
        // A cancelled walk leaves some subtrees unfinished. Nobody reads
        // their totals until the result is in, so they're finished here.
        for t in tops where !t.isFinished { t.finish() }
        if !progress.isCancelled { walk.clones.record(scanOf: path, stop: { progress.isCancelled }) }
        if onRoot == nil { root.finish() }
        return ScanResult(
            root: root, deniedPaths: walk.denied.withLock { $0 }, duration: Date().timeIntervalSince(start),
            cancelled: progress.isCancelled, loops: walk.loops?.found ?? [],
            logicalBytes: walk.logicalBytes.load(ordering: .relaxed))
    }

    /// What the item at `path` takes on disk: a folder's whole tree, walked
    /// with `workers`, or a file's allocated blocks. The walk alone can't
    /// measure a file: it opens the path as a folder and reports nothing.
    /// Nil when there's nothing there. Links aren't followed.
    public static func sizeOnDisk(_ path: String, workers: Int = 1) -> Int64? {
        var st = stat()
        guard lstat(path, &st) == 0 else { return nil }
        if st.st_mode & S_IFMT == S_IFDIR { return scan(path: path, workers: workers).root.size }
        return Int64(st.st_blocks) * 512
    }
}

/// Shared state of one scan.
private final class Walk: @unchecked Sendable {
    let rootDevice: Int32
    let progress: ScanProgress
    let queue = WorkQueue()
    let tracker = SubtreeCounter()
    let hardLinks: CountedLinks
    let logicalBytes = Atomic<Int64>(0)
    let clones = CloneSightings()
    let denied = Mutex([String]())
    /// Written once on the starting thread before workers exist; read-only after.
    var topIndex: [ObjectIdentifier: Int] = [:]

    /// Folders the user asked not to scan, by full path: not walked, not counted.
    let skip: Set<String>

    /// On a network disk, the folders read so far, to tell a link back up
    /// that the server follows itself; nil on a local disk.
    let loops: FolderLoops.Seen?

    /// Threads one large, slow folder may be read with: the scan's own
    /// walkers, so the performance level sets it as it sets the walk.
    let readers: Int

    init(rootDevice: Int32, progress: ScanProgress, skip: Set<String> = [], loops: FolderLoops.Seen? = nil, readers: Int = 1,
         hardLinks: CountedLinks = CountedLinks()) {
        self.rootDevice = rootDevice
        self.hardLinks = hardLinks
        self.progress = progress
        self.skip = skip
        self.loops = loops
        self.readers = readers
    }

    /// Reads one folder: tallies its files, creates (and returns) its subfolders.
    func read(_ folder: Folder, path: String) -> [Folder] {
        var entries: [Entry] = []
        let outcome = DirectoryReader.read(path, readers: readers, isCancelled: { progress.isCancelled }) { entries.append($0) }
        if outcome == .cancelled { return [] }
        folder.riskListed = outcome == .ok
        folder.ownRiskCode = PathRisk.folderCode(of: path)
        if outcome != .ok {
            folder.unreadable = true
            progress.deniedCounter.add(1, ordering: .relaxed)
            denied.withLock { if $0.count < 500 { $0.append(path) } }
        }
        // The same folder again, through a link the server followed: what's
        // in it is counted where it really is.
        if outcome == .ok, let loops, loops.isLoop(folder, path: path, names: entries.map(\.name)) {
            folder.riskListed = false
            return []
        }

        let siblings = Set(entries.lazy.map(\.name))
        folder.hasRepositoryMarker = !UnusedChoice.repositories.isDisjoint(with: siblings)
        var subs: [Folder] = []
        var found: [FoundFile] = []
        var files = 0
        var bytes: Int64 = 0
        var lengths: Int64 = 0
        var reclaim = Reclaim()
        var links: [UInt64] = []
        for e in entries {
            guard !progress.isCancelled else { folder.riskListed = false; break }
            folder.ownRiskCode = PathRisk.merging(folder.ownRiskCode, PathRisk.childCode(e.name, in: path))
            switch e.kind {
            case .folder:
                // Stay on one volume: mount points and other disks are skipped.
                guard e.device == rootDevice, !e.isMountPoint else { folder.riskListed = false; continue }
                if !skip.isEmpty, skip.contains(path == "/" ? "/" + e.name : path + "/" + e.name) { folder.riskListed = false; continue }
                subs.append(
                    Folder(
                        name: e.name, parent: folder,
                        rebuildable: Classifier.rebuildable(folder: e.name, siblings: siblings)))
            case .file:
                // A hard-linked file costs its blocks once, like `du`, and
                // frees them with the last of its names. The folder notes
                // the ones it counts, so a walk of other folders can skip them.
                if e.linkCount > 1 {
                    guard hardLinks.insert(e.fileID) else {
                        reclaim.add(e.reclaim)
                        continue
                    }
                    links.append(e.fileID)
                }
                let kind = folder.inheritedKind ?? Classifier.kind(ofFile: e.name)
                folder.ownBytes[kind] += e.allocated
                let own = e.reclaim
                reclaim.add(own)
                if let sharing = e.sharing, e.linkCount <= 1 { clones.note(sharing, allocated: e.allocated, device: e.device, path: path == "/" ? "/" + e.name : path + "/" + e.name) }
                let modified = Date(timeIntervalSince1970: e.modified)
                folder.latestChange = max(folder.latestChange, modified)
                folder.ownLatestChange = folder.latestChange
                if e.allocated >= Folder.listedFileSize {
                    var item = FileItem(name: e.name, size: e.allocated, modified: modified, kind: kind)
                    item.shared = own.shared(of: e.allocated)
                    if !own.open.isEmpty { item.clones = own }
                    folder.listedFiles.append(item)
                    found.append(FoundFile(name: e.name, folder: path, size: e.allocated, modified: modified, kind: kind, reclaim: own))
                } else {
                    folder.smallFileCount += 1
                    folder.smallFileBytes += e.allocated
                }
                files += 1
                bytes += e.allocated
                lengths = lengths.addingSaturated(e.length)
            case .symlink, .other:
                continue  // never followed, never counted
            }
        }
        folder.subfolders = subs
        folder.ownShared = reclaim.shared(of: folder.ownBytes.total)
        folder.ownClones = reclaim.open
        if !links.isEmpty { folder.ownLinks = links }
        progress.add(found)
        progress.filesCounter.add(files, ordering: .relaxed)
        progress.foldersCounter.add(1, ordering: .relaxed)
        progress.bytesCounter.add(bytes, ordering: .relaxed)
        if lengths != 0 { logicalBytes.addSaturated(lengths) }
        return subs
    }
}

extension Int64 {
    /// The sum, held at the largest or smallest value instead of trapping:
    /// a sparse file's length can be exabytes, and a few of them in one
    /// tree pass what an `Int64` holds.
    func addingSaturated(_ other: Int64) -> Int64 {
        let (sum, over) = addingReportingOverflow(other)
        return over ? (other > 0 ? .max : .min) : sum
    }
}

extension Atomic where Value == Int64 {
    /// Adds `value` the way `addingSaturated` does, from any thread.
    func addSaturated(_ value: Int64) {
        var current = load(ordering: .relaxed)
        while true {
            let (exchanged, original) = compareExchange(
                expected: current, desired: current.addingSaturated(value), ordering: .relaxed)
            if exchanged { return }
            current = original
        }
    }
}

/// LIFO work stack with a count of folders not yet fully processed, so idle
/// workers can tell "empty for now" from "walk finished".
private final class WorkQueue: @unchecked Sendable {
    typealias Item = (Folder, String, Int)
    // Guarded by `condition`.
    private var stack: [Item] = []
    private var outstanding = 0
    /// Workers with nothing to do; waking none costs a system call per folder.
    private var waiting = 0
    private let condition = NSCondition()

    func push(_ items: [Item]) {
        guard !items.isEmpty else { return }
        condition.lock()
        stack.append(contentsOf: items)
        outstanding += items.count
        if waiting > 0 { condition.broadcast() }
        condition.unlock()
    }

    func pop(cancelled: ScanProgress) -> Item? {
        condition.lock()
        defer { condition.unlock() }
        while stack.isEmpty {
            if outstanding == 0 || cancelled.isCancelled { return nil }
            waiting += 1
            condition.wait(until: Date().addingTimeInterval(0.2))
            waiting -= 1
        }
        if cancelled.isCancelled {
            outstanding -= stack.count
            stack.removeAll()
            return nil
        }
        return stack.removeLast()
    }

    func done() {
        condition.lock()
        outstanding -= 1
        if outstanding == 0 { condition.broadcast() }
        condition.unlock()
    }
}

/// Pending folder count per top-level subtree.
private final class SubtreeCounter: Sendable {
    private let pending = Mutex([Int]())

    func start(count: Int) {
        pending.withLock { $0 = Array(repeating: 1, count: count) }
    }

    /// Records that a folder in `top` finished and queued `added` more.
    /// True exactly once: when that subtree has nothing left.
    func finished(top: Int, added: Int) -> Bool {
        pending.withLock {
            $0[top] += added - 1
            return $0[top] == 0
        }
    }
}

/// The clones one scan reads that `CloneOverlaps` compares once the walk is
/// done: the members of whole families, and the files sharing blocks with
/// files the volume doesn't name.
final class CloneSightings: Sendable {
    private struct Seen {
        var members: [CloneOverlaps.Member] = []
        var holders: [CloneOverlaps.Holder] = []
        var overflow = false
    }

    private let seen = Mutex(Seen())

    func note(_ sharing: FileSpace.Sharing, allocated: Int64, device: Int32, path: String) {
        guard let privateBytes = sharing.privateBytes else { return }
        let copy = allocated - min(privateBytes, allocated)
        guard copy >= Reclaim.checkedCopy else { return }
        if sharing.sharesAllBlocks, let id = sharing.cloneID, let count = sharing.cloneCount, count > 0 {
            let member = CloneOverlaps.Member(family: CloneFamily(device: device, id: id), path: path, total: Int(count), copy: copy)
            seen.withLock { s in
                if s.members.count < CloneOverlaps.compareLimit * 4 { s.members.append(member) } else { s.overflow = true }
            }
        } else if !sharing.sharesAllBlocks {
            seen.withLock { s in
                if s.holders.count < CloneOverlaps.compareLimit { s.holders.append(.init(device: device, path: path, privateBytes: privateBytes)) } else { s.overflow = true }
            }
        }
    }

    func record(scanOf root: String, stop: () -> Bool) {
        let s = seen.withLock { $0 }
        // A scan that read no clones still clears what earlier ones recorded here.
        guard !s.overflow, !s.members.isEmpty || !s.holders.isEmpty || !CloneOverlaps.isEmpty else { return }
        CloneOverlaps.record(scanOf: root, members: s.members, holders: s.holders, stop: stop)
    }
}
