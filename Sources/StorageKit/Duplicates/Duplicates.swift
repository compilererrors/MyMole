import StorageCore
import CryptoKit
import Darwin
import Foundation
import Synchronization
import UniformTypeIdentifiers

struct DuplicateVersion: Sendable, Hashable {
    let modifiedSeconds: Int
    let modifiedNanoseconds: Int
    let changedSeconds: Int
    let changedNanoseconds: Int

    init(_ st: stat) {
        modifiedSeconds = st.st_mtimespec.tv_sec
        modifiedNanoseconds = st.st_mtimespec.tv_nsec
        changedSeconds = st.st_ctimespec.tv_sec
        changedNanoseconds = st.st_ctimespec.tv_nsec
    }
}

/// One copy of a file that has others.
public struct DuplicateFile: Sendable, Hashable, Identifiable {
    public let path: String
    /// When it last changed, to the nanosecond the disk keeps.
    public let modified: Date
    let inode: UInt64
    /// The volume it's on: an inode number names a file only within one.
    var device: Int32 = 0
    /// Its APFS clone family; nil where the volume can't say, which counts
    /// as a family of its own.
    public var cloneID: UInt64? = nil
    /// How many files on the volume hold the family's blocks, outside the
    /// group too; nil or 0 where the volume doesn't count them.
    public var cloneCount: UInt32? = nil
    /// What the copy holds that no other file shares; nil where the volume
    /// doesn't say it shares any.
    public var privateBytes: Int64? = nil
    /// Of the copy its whole clone family shares, what clones rewritten
    /// since still hold: those blocks stay when the whole family goes.
    public var heldElsewhere: Int64 = 0
    var version: DuplicateVersion? = nil
    /// The disk's name when the copy is on one that can be disconnected:
    /// removable, ejectable or reached over the network.
    public var detachable: String? = nil
    /// Its Finder tags, sorted.
    public var tags: [String] = []

    public var id: String { path }
    public var name: String { (path as NSString).lastPathComponent }
    public var folder: String { (path as NSString).deletingLastPathComponent }
}

/// Files with the same content, byte for byte.
public struct DuplicateGroup: Sendable, Hashable, Identifiable {
    /// The files' length, the same for all of them.
    public let length: Int64
    /// What one copy takes on disk.
    public let bytes: Int64
    public let digest: String
    /// Two or more, oldest first.
    public var files: [DuplicateFile]

    public var id: String { digest }
    /// What goes when all but one copy do, the one that stays being from
    /// the family that frees least. Clones of one another share their
    /// blocks, so each clone family takes the space of one copy, and a
    /// family that shares with files outside the group frees only what its
    /// copies hold alone.
    public var spare: Int64 {
        let each = families.map(familyFrees)
        return each.reduce(0, +) - (each.min() ?? 0)
    }

    private struct CloneFamily: Hashable {
        let device: Int32
        let id: UInt64
    }

    /// The copies by clone family; a copy the volume can't place is alone.
    var families: [[DuplicateFile]] {
        var byID: [CloneFamily: [DuplicateFile]] = [:]
        var alone: [[DuplicateFile]] = []
        for f in files {
            if let id = f.cloneID {
                byID[CloneFamily(device: f.device, id: id), default: []].append(f)
            } else { alone.append([f]) }
        }
        return Array(byID.values) + alone
    }

    /// Every file holding the family's blocks is in the group, as far as
    /// the volume counts them.
    func isWhole(_ family: [DuplicateFile]) -> Bool {
        guard let count = family.compactMap(\.cloneCount).max(), count > 0 else { return true }
        return family.count >= Int(count)
    }

    /// What one copy frees by itself: a clone among others here frees
    /// nothing until they all go, unless the volume says otherwise.
    private func own(_ file: DuplicateFile, among family: Int) -> Int64 {
        min(file.privateBytes ?? (family > 1 ? 0 : bytes), bytes)
    }

    /// What a whole family frees once all of it goes: its copy, less what
    /// clones rewritten since still hold of it.
    private func wholeFrees(_ family: [DuplicateFile]) -> Int64 {
        max(0, bytes - (family.map(\.heldElsewhere).max() ?? 0))
    }

    /// What moving all of a family frees.
    private func familyFrees(_ family: [DuplicateFile]) -> Int64 {
        if family.count > 1 && isWhole(family) { return wholeFrees(family) }
        return family.reduce(0) { $0 + own($1, among: family.count) }
    }

    /// Some copies carry Finder tags the others don't.
    public var tagsDiffer: Bool { Set(files.map(\.tags)).count > 1 }

    /// Tags on the copies in `going` that no copy staying has: they'd go
    /// with them.
    public func tagsLost(going: Set<String>) -> [String] {
        let staying = Set(files.filter { !going.contains($0.path) }.flatMap(\.tags))
        return Set(files.filter { going.contains($0.path) }.flatMap(\.tags)).subtracting(staying).sorted()
    }

    /// The disk the copies staying are on, when every one of them is on a
    /// disk that can be disconnected; nil when one stays on an internal disk
    /// or none stays.
    public func keptOnlyOnDetachable(going: Set<String>) -> String? {
        let staying = files.filter { !going.contains($0.path) }
        guard !staying.isEmpty, staying.allSatisfy({ $0.detachable != nil }) else { return nil }
        return staying.compactMap(\.detachable).sorted().first
    }

    /// The other copies that share `path`'s blocks.
    public func clones(of path: String) -> Int {
        guard let file = files.first(where: { $0.path == path }), let id = file.cloneID else { return 0 }
        return files.filter { $0.device == file.device && $0.cloneID == id && $0.path != path }.count
    }

    /// What moving `path` with the copies here that share its blocks frees,
    /// when files outside the group keep some of those blocks; nil when it
    /// frees a whole copy.
    public func sharedOutside(_ path: String) -> Int64? {
        guard let family = families.first(where: { $0.contains { $0.path == path } }) else { return nil }
        let frees = familyFrees(family)
        return frees < bytes ? frees : nil
    }

    /// What moving the copies in `going` frees, by path: a family's space is
    /// freed once all of it goes, and counted on its last copy in `going`.
    /// A copy that shares blocks with files outside the group frees only
    /// what it holds alone.
    public func freed(going: Set<String>) -> [String: Int64] {
        var out: [String: Int64] = [:]
        for family in families {
            let leaving = family.filter { going.contains($0.path) }.sorted { $0.path < $1.path }
            guard let last = leaving.last else { continue }
            if leaving.count == family.count && family.count > 1 && isWhole(family) {
                for f in leaving { out[f.path] = 0 }
                out[last.path] = wholeFrees(family)
            } else {
                for f in leaving { out[f.path] = own(f, among: family.count) }
            }
        }
        return out
    }
}

public struct DuplicateListing: Sendable {
    public var groups: [DuplicateGroup]
    /// Folders that are there but couldn't be read.
    public var unreadable: [String]
    /// Files that couldn't be read through, or changed while they were
    /// compared: whether they have copies isn't known.
    public var uncompared: Int
    /// Explicitly requested roots excluded by the library/project safety policy.
    public var excluded: [String]

    public init(groups: [DuplicateGroup], unreadable: [String] = [], uncompared: Int = 0, excluded: [String] = []) {
        self.groups = groups
        self.unreadable = unreadable
        self.uncompared = uncompared
        self.excluded = excluded
    }
}

/// How far a search for duplicates has come.
public struct DuplicateStep: Sendable, Equatable {
    public enum Phase: Sendable { case waiting, listing, comparing }

    public let phase: Phase
    /// Files looked at while listing; files compared of all to compare after.
    public let done: Int
    public let total: Int

    public init(phase: Phase, done: Int, total: Int) {
        self.phase = phase
        self.done = done
        self.total = total
    }
}

/// Finds files with the same content in the user's own folders. Files are
/// only read; nothing is changed.
///
/// A file can only equal another of the same length, so lengths are
/// compared first, then the start and end of each file, and only what still
/// matches is read whole, hashed by SHA-256 and verified byte for byte.
///
/// Left out on purpose: links (never followed), hidden files and folders,
/// packages such as apps and photo libraries, Git repositories and
/// dependency folders (their copies are meant to be there), cloud files
/// that aren't downloaded (reading them would fetch them), and files below
/// the minimum size, and other disks mounted inside a searched folder.
/// Several names of one file (hard links) count as one, and a copy with
/// another name outside the search frees nothing.
public enum DuplicateFinder {
    public static let standardMinimum: Int64 = 1_048_576
    /// How much of each end is compared before a file is read whole.
    static let sample = 64 * 1024
    static let chunk = 1 << 20

    public static func isPackage(_ path: String) -> Bool { FilePackage.isPackage(path) }
    static func holdsContent(_ st: stat) -> Bool { FileContent.isResident(st) }

    /// Folders tools fill with copies on purpose.
    static let toolFolders: Set<String> = ["node_modules", "pods", "deriveddata", "bower_components", "__pycache__", "venv", "site-packages", "vendor"]

    /// Requested document folders, resolved without disk reads. Access may
    /// be granted after model initialization; missing folders are skipped by the walk.
    public static func standardRoots(home: String) -> [String] {
        ["Desktop", "Documents", "Downloads", "Movies", "Music", "Pictures"].map { home + "/" + $0 }
    }

    struct Found {
        let path: String
        let length: Int64
        let bytes: Int64
        let modified: Date
        let inode: UInt64
        var device: Int32 = 0
        var version: DuplicateVersion? = nil
        /// Names the file has on its volume. One name going frees nothing
        /// while another stays, and only one of them is ever listed.
        var links: UInt16 = 1
    }

    /// A file's last change with the nanoseconds the disk keeps, so a file
    /// rewritten within the same second doesn't pass for unchanged.
    static func changed(_ st: stat) -> Date {
        Date(timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec) + TimeInterval(st.st_mtimespec.tv_nsec) / 1_000_000_000)
    }

    public static func find(
        in roots: [String], minimum: Int64 = standardMinimum, progress: ScanProgress = ScanProgress(), workers: Int = 4,
        onStep: (@Sendable (DuplicateStep) -> Void)? = nil
    ) -> DuplicateListing {
        find(in: roots, minimum: minimum, progress: progress, workers: workers, onGroup: nil, onStep: onStep)
    }

    public static func find(
        in roots: [String], minimum: Int64 = standardMinimum, progress: ScanProgress = ScanProgress(), workers: Int = 4,
        onGroup: (@Sendable (DuplicateGroup) -> Void)?, onStep: (@Sendable (DuplicateStep) -> Void)?
    ) -> DuplicateListing {
        // An empty file holds nothing to win back, and every one would match.
        let minimum = max(minimum, 1)
        var unreadable: [String] = []
        var excluded: [String] = []
        var seen = Set<FileID>()
        var bySize: [Int64: [Found]] = [:]
        var looked = 0
        onStep?(DuplicateStep(phase: .listing, done: 0, total: 0))
        // A root inside another is walked once, as part of it.
        let outer = Trasher.outermost(roots.filter(Trasher.isPlainPath))
        for root in outer where !progress.isCancelled {
            guard !excludedRoot(root) else { excluded.append(root); continue }
            walk(root, minimum: minimum, progress: progress, seen: &seen, unreadable: &unreadable) { f in
                bySize[f.length, default: []].append(f)
                looked += 1
                if looked % 2_000 == 0 { onStep?(DuplicateStep(phase: .listing, done: looked, total: 0)) }
            }
            onStep?(DuplicateStep(phase: .listing, done: looked, total: 0))
        }
        guard !progress.isCancelled else { return DuplicateListing(groups: [], unreadable: unreadable.sorted(), excluded: excluded.sorted()) }
        let sameLength = bySize.values.filter { $0.count > 1 }
        let total = sameLength.reduce(0) { $0 + $1.count }
        onStep?(DuplicateStep(phase: .comparing, done: 0, total: total))
        let counter = Atomic<Int>(0)
        let missed = Atomic<Int>(0)
        let groups = Mutex<[DuplicateGroup]>([])
        let next = Atomic<Int>(0)
        DispatchQueue.concurrentPerform(iterations: max(1, min(workers, 8))) { _ in
            FileSpace.withoutDownloading {
                while !progress.isCancelled {
                    let i = next.add(1, ordering: .relaxed).oldValue
                    guard i < sameLength.count else { return }
                    let made = compare(sameLength[i], progress: progress, missed: { missed.add(1, ordering: .relaxed) }, onGroup: onGroup) {
                        let done = counter.add(1, ordering: .relaxed).newValue
                        onStep?(DuplicateStep(phase: .comparing, done: min(done, total), total: total))
                    }
                    if !made.isEmpty { groups.withLock { $0 += made } }
                }
            }
        }
        let found = groups.withLock { $0 }
        let checked = progress.isCancelled ? found : withBlocksHeldElsewhere(found, among: bySize.values.flatMap { $0 }, progress: progress)
        let sorted = checked.sorted { $0.spare != $1.spare ? $0.spare > $1.spare : $0.digest < $1.digest }
        return DuplicateListing(groups: sorted, unreadable: unreadable.sorted(), uncompared: missed.load(ordering: .relaxed), excluded: excluded.sorted())
    }

    /// Whole clone families among the copies, with what clones rewritten
    /// since hold of each one's copy. APFS no longer counts a clone rewritten
    /// in part in its family, yet it keeps the blocks it didn't rewrite; it
    /// differs from the copies, so it isn't one of them. Where the blocks of
    /// each family and of the files searched that share some of theirs are
    /// on the device (`F_LOG2PHYS_EXT`) tells how much, as do the groups
    /// Disk Map scans recorded (`CloneOverlaps`), and a rewritten clone
    /// outside both is found by its length (`SameSizeFiles`).
    static func withBlocksHeldElsewhere(_ groups: [DuplicateGroup], among candidates: [Found], progress: ScanProgress) -> [DuplicateGroup] {
        var wholes: [CloneFamily: String] = [:]
        for g in groups where g.bytes >= Reclaim.checkedCopy {
            for family in g.families where family.count > 1 && g.isWhole(family) {
                guard let first = family.min(by: { $0.path < $1.path }), let id = first.cloneID else { continue }
                wholes[CloneFamily(device: first.device, id: id)] = first.path
            }
        }
        guard !wholes.isEmpty else { return groups }
        var held: [CloneFamily: Int64] = [:]
        for key in wholes.keys { held[key] = CloneOverlaps.sharedOutside(completing: [key: .max]) }
        let devices = Set(wholes.keys.map(\.device))
        var holders: [Int32: [String]] = [:]
        var budget = CloneOverlaps.extentLimit
        FileSpace.withoutDownloading {
            var count = 0
            for f in candidates where devices.contains(f.device) && f.bytes >= Reclaim.checkedCopy && f.links <= 1 {
                guard !progress.isCancelled, count < CloneOverlaps.compareLimit else { break }
                guard let sharing = FileSpace.sharing(f.path), sharing.privateBytes != nil, !sharing.sharesAllBlocks else { continue }
                holders[f.device, default: []].append(f.path)
                count += 1
            }
        }
        // Clones rewritten outside the search, found by the families' length.
        var lengths: [Int64: Set<Int32>] = [:]
        for (key, path) in wholes {
            var st = stat()
            if lstat(path, &st) == 0 { lengths[Int64(st.st_size), default: []].insert(key.device) }
        }
        let searched = Set(candidates.map(\.path))
        let room = CloneOverlaps.compareLimit - holders.values.reduce(0) { $0 + $1.count }
        for h in SameSizeFiles.holders(lengths: lengths, skip: searched.contains, limit: room, stop: { progress.isCancelled }) where !progress.isCancelled {
            holders[h.device, default: []].append(h.path)
        }
        for (device, paths) in holders where !progress.isCancelled {
            var ranges: [Range<Int64>] = []
            for path in paths {
                guard let r = FileSpace.extents(path, limit: budget) else { continue }
                budget -= r.count
                ranges += r
            }
            let theirs = merged(ranges)
            for (key, path) in wholes where key.device == device {
                guard let r = FileSpace.extents(path, limit: budget) else { continue }
                budget -= r.count
                held[key] = max(held[key] ?? 0, overlap(merged(r), theirs))
            }
        }
        return groups.map { g in
            var g = g
            g.files = g.files.map { f in
                var f = f
                if let id = f.cloneID, let h = held[CloneFamily(device: f.device, id: id)] { f.heldElsewhere = min(h, g.bytes) }
                return f
            }
            return g
        }
    }

    /// Ranges sorted and joined where they touch.
    static func merged(_ ranges: [Range<Int64>]) -> [Range<Int64>] {
        var out: [Range<Int64>] = []
        for r in ranges.sorted(by: { $0.lowerBound < $1.lowerBound }) where !r.isEmpty {
            if let last = out.last, r.lowerBound <= last.upperBound {
                out[out.count - 1] = last.lowerBound..<max(last.upperBound, r.upperBound)
            } else {
                out.append(r)
            }
        }
        return out
    }

    /// Bytes two sorted, joined lists of ranges have in common.
    static func overlap(_ a: [Range<Int64>], _ b: [Range<Int64>]) -> Int64 {
        var i = 0, j = 0, total: Int64 = 0
        while i < a.count && j < b.count {
            let lo = max(a[i].lowerBound, b[j].lowerBound), hi = min(a[i].upperBound, b[j].upperBound)
            if hi > lo { total += hi - lo }
            if a[i].upperBound < b[j].upperBound { i += 1 } else { j += 1 }
        }
        return total
    }

    struct FileID: Hashable {
        let device: Int32
        let inode: UInt64
    }

    /// Names in one folder that a disk ignoring case takes for the same
    /// name: differing only by case or by how an accent is composed. A
    /// case-sensitive server reached over SMB can hold one file under each,
    /// while this Mac opens the same one by either name, so neither name
    /// says which file's content was read.
    static func caseTwins(_ names: [String]) -> Set<String> {
        var byFolded: [String: [String]] = [:]
        for name in names {
            byFolded[name.precomposedStringWithCanonicalMapping.folding(options: .caseInsensitive, locale: nil), default: []].append(name)
        }
        return Set(byFolded.values.filter { $0.count > 1 }.joined())
    }

    /// An explicitly chosen root must obey the same exclusions as a child.
    /// Choosing a subfolder mustn't bypass a library, dependency or repository boundary.
    private static func excludedRoot(_ path: String) -> Bool {
        let components = path.split(separator: "/").map(String.init)
        if components.contains(where: { $0.hasPrefix(".") || toolFolders.contains($0.lowercased()) }) { return true }
        var directory = path
        while directory != "/", !directory.isEmpty {
            var st = stat()
            if lstat(directory + "/.git", &st) == 0 || isPackage(directory) { return true }
            directory = (directory as NSString).deletingLastPathComponent
        }
        return false
    }

    /// Every file worth comparing under `root`, depth first, without
    /// following a link. `seen` holds the files met so far, so a second
    /// name of the same file is passed over.
    static func walk(
        _ root: String, minimum: Int64, progress: ScanProgress, seen: inout Set<FileID>, unreadable: inout [String],
        holdsContent: (stat) -> Bool = holdsContent, _ found: (Found) -> Void
    ) {
        var stack = [root]
        // A disk mounted inside a root isn't searched: a copy there can go
        // with the disk, and a network share may not keep a Trash.
        var rootStat = stat()
        let rootDevice: dev_t? = lstat(root, &rootStat) == 0 ? rootStat.st_dev : nil
        // A link back up that a file server follows itself shows a folder
        // inside itself; its files are the ones already met above.
        let loops = FolderLoops.apply(to: root) ? FolderLoops.Seen() : nil
        while let dir = stack.popLast(), !progress.isCancelled {
            var st = stat()
            guard lstat(dir, &st) == 0 else {
                if errno != ENOENT && errno != ENOTDIR { unreadable.append(dir) }
                continue
            }
            guard st.st_mode & S_IFMT == S_IFDIR else { unreadable.append(dir); continue }
            guard let opened = Trasher.openFolder(dir, creating: false) else {
                unreadable.append(dir)
                continue
            }
            guard let d = fdopendir(opened) else {
                close(opened)
                unreadable.append(dir)
                continue
            }
            defer { closedir(d) }
            let fd = dirfd(d)
            // A folder that's a Git repository holds copies that belong there.
            if fstatat(fd, ".git", &st, AT_SYMLINK_NOFOLLOW) == 0 { continue }
            var names: [String] = []
            while !progress.isCancelled {
                errno = 0
                guard let e = readdir(d) else {
                    if errno != 0 { unreadable.append(dir) }
                    break
                }
                let name = withUnsafePointer(to: &e.pointee.d_name) {
                    $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
                }
                if !name.hasPrefix(".") { names.append(name) }
            }
            if let loops, loops.isLoop(dir, below: root, names: names) { continue }
            // Where this Mac ignores case, a twin's name may open the other
            // twin, and a copy found for it would be a copy of something else.
            let twins = fpathconf(fd, _PC_CASE_SENSITIVE) == 0 ? caseTwins(names) : []
            for name in names where !progress.isCancelled {
                guard !twins.contains(name) else {
                    unreadable.append(dir + "/" + name)
                    continue
                }
                guard fstatat(fd, name, &st, AT_SYMLINK_NOFOLLOW) == 0 else {
                    unreadable.append(dir + "/" + name)
                    continue
                }
                switch st.st_mode & S_IFMT {
                case S_IFDIR:
                    if !toolFolders.contains(name.lowercased()), st.st_dev == rootDevice, !isPackage(dir + "/" + name) {
                        stack.append(dir + "/" + name)
                    }
                case S_IFREG:
                    // Not downloaded: its content is in the cloud, and reading it would fetch it.
                    guard st.st_size >= minimum, holdsContent(st),
                        seen.insert(FileID(device: st.st_dev, inode: UInt64(st.st_ino))).inserted
                    else { continue }
                    found(Found(
                        path: dir + "/" + name, length: Int64(st.st_size), bytes: Int64(st.st_blocks) * 512,
                        modified: changed(st), inode: UInt64(st.st_ino), device: st.st_dev, version: DuplicateVersion(st),
                        links: st.st_nlink))
                default: continue
                }
            }
        }
    }

    /// The groups of identical files among files of one length. Files are
    /// first told apart by a 32-byte fingerprint of their two ends, so
    /// memory stays at that much a file however many share a length; the
    /// full SHA-256 narrows the candidates for exact comparison. `counted` is called once a file is settled:
    /// unlike every other, or read whole.
    static func compare(
        _ files: [Found], progress: ScanProgress, missed: () -> Void = {}, onGroup: ((DuplicateGroup) -> Void)? = nil, counted: () -> Void
    ) -> [DuplicateGroup] {
        var bySample: [SHA256.Digest: [Found]] = [:]
        var buffer = [UInt8](repeating: 0, count: sample)
        for f in files {
            guard !progress.isCancelled else { return [] }
            guard let s = fingerprint(f, buffer: &buffer) else {
                missed()
                counted()
                continue
            }
            bySample[s, default: []].append(f)
        }
        for candidates in bySample.values where candidates.count == 1 { counted() }
        var out: [DuplicateGroup] = []
        // One bounded scratch buffer for the whole size group, allocated
        // only if full comparison is needed. Small files don't need 1 MiB each.
        var contents: [UInt8] = []
        for candidates in bySample.values where candidates.count > 1 {
            var byDigest: [String: [Found]] = [:]
            for f in candidates {
                guard !progress.isCancelled else { return [] }
                if contents.isEmpty { contents = readBuffer(for: f) }
                guard let d = digest(f, progress: progress, buffer: &contents) else {
                    if !progress.isCancelled { missed() }
                    counted()
                    continue
                }
                byDigest[d, default: []].append(f)
            }
            for unique in byDigest.values where unique.count == 1 { counted() }
            for (d, same) in byDigest where same.count > 1 {
                defer { for _ in same { counted() } }
                let ordered = same.sorted { $0.modified != $1.modified ? $0.modified < $1.modified : $0.path < $1.path }
                // A hash is a filter, never permission to discard a file.
                // An unreadable, changing or unequal bucket is left unclaimed.
                guard let first = ordered.first,
                      ordered.dropFirst().allSatisfy({ identical(first, $0, digest: d, stop: { progress.isCancelled }) }),
                      ordered.allSatisfy(isCurrent)
                else {
                    if !progress.isCancelled { for _ in ordered { missed() } }
                    continue
                }
                let group = DuplicateGroup(
                    length: ordered[0].length, bytes: ordered.map(\.bytes).min() ?? 0, digest: d,
                    files: ordered.map {
                        let sharing = FileSpace.sharing($0.path)
                        return DuplicateFile(path: $0.path, modified: $0.modified, inode: $0.inode, device: $0.device,
                                             cloneID: sharing?.cloneID, cloneCount: sharing?.cloneCount,
                                             privateBytes: $0.links > 1 ? 0 : sharing?.privateBytes, version: $0.version,
                                             detachable: Volumes.detachableName(of: $0.path), tags: FileSpace.tags($0.path))
                    })
                out.append(group)
                onGroup?(group)
            }
        }
        return out
    }

    /// Opens a file to read, never through a link, and only while it is
    /// still the file that was listed: the same volume, file number, length
    /// and last change.
    private static func open(_ f: Found) -> Int32? {
        guard let parent = Trasher.openFolder((f.path as NSString).deletingLastPathComponent, creating: false) else { return nil }
        let fd = openat(parent, (f.path as NSString).lastPathComponent, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        close(parent)
        guard fd >= 0 else { return nil }
        guard isListed(fd, f), hasNoResourceFork(fd) else {
            close(fd)
            return nil
        }
        // Read once, front to back: no need to keep it in the file cache.
        _ = fcntl(fd, F_NOCACHE, 1)
        return fd
    }

    /// The open file is the one listed as `f`, as it was then.
    private static func isListed(_ fd: Int32, _ f: Found) -> Bool {
        var st = stat()
        return fstat(fd, &st) == 0 && matches(st, f)
    }

    private static func matches(_ st: stat, _ f: Found) -> Bool {
        st.st_mode & S_IFMT == S_IFREG && Int64(st.st_size) == f.length
            && UInt64(st.st_ino) == f.inode && st.st_dev == f.device && changed(st) == f.modified
            && FileContent.isResident(st) && (f.version == nil || f.version == DuplicateVersion(st))
    }

    private static func isCurrent(_ f: Found) -> Bool {
        var st = stat()
        return lstat(f.path, &st) == 0 && matches(st, f)
    }

    /// The data fork alone cannot establish equality for a file carrying
    /// additional resource-fork contents. Unknown attribute access also fails closed.
    private static func hasNoResourceFork(_ fd: Int32) -> Bool {
        let bytes = fgetxattr(fd, "com.apple.ResourceFork", nil, 0, 0, 0)
        return bytes == 0 || (bytes < 0 && errno == ENOATTR)
    }

    /// Bounded reads from two checked descriptors. Both versions and paths
    /// must still match afterwards; equal hashes alone never pass this check.
    static func identical(_ a: Found, _ b: Found, digest expected: String, stop: () -> Bool = { false }) -> Bool {
        guard !stop(), a.length == b.length, let left = open(a) else { return false }
        defer { close(left) }
        guard let right = open(b) else { return false }
        defer { close(right) }
        var leftBuffer = readBuffer(for: a)
        var rightBuffer = readBuffer(for: b)
        var hash = SHA256()
        var offset: Int64 = 0
        while offset < a.length {
            let count = Int(min(Int64(leftBuffer.count), a.length - offset))
            guard readExactly(left, into: &leftBuffer, count: count, offset: offset, stop: stop),
                  readExactly(right, into: &rightBuffer, count: count, offset: offset, stop: stop)
            else { return false }
            let equal = leftBuffer.withUnsafeBytes { lhs in
                rightBuffer.withUnsafeBytes { rhs in memcmp(lhs.baseAddress!, rhs.baseAddress!, count) == 0 }
            }
            guard equal else { return false }
            leftBuffer.withUnsafeBytes { hash.update(bufferPointer: UnsafeRawBufferPointer(rebasing: $0[..<count])) }
            offset += Int64(count)
        }
        return !stop() && hash.finalize().map { String(format: "%02x", $0) }.joined() == expected
            && isListed(left, a) && isListed(right, b) && isCurrent(a) && isCurrent(b)
            && hasNoResourceFork(left) && hasNoResourceFork(right)
    }

    private static func readExactly(_ fd: Int32, into buffer: inout [UInt8], count: Int, offset: Int64, stop: () -> Bool) -> Bool {
        buffer.withUnsafeMutableBytes { bytes in
            var done = 0
            while done < count {
                guard !stop() else { return false }
                let n = pread(fd, bytes.baseAddress!.advanced(by: done), count - done, off_t(offset + Int64(done)))
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { return false }
                done += n
            }
            return true
        }
    }

    /// A fingerprint of the first and last `sample` bytes; nil when the
    /// file can't be read or isn't the one listed any more.
    static func fingerprint(_ f: Found, buffer: inout [UInt8]) -> SHA256.Digest? {
        guard let fd = open(f) else { return nil }
        defer { close(fd) }
        var hash = SHA256()
        for offset in Set([0, max(0, f.length - Int64(sample))]).sorted() {
            let n = pread(fd, &buffer, sample, off_t(offset))
            guard n >= 0 else { return nil }
            buffer.withUnsafeBytes { hash.update(bufferPointer: UnsafeRawBufferPointer(rebasing: $0[..<n])) }
        }
        return isListed(fd, f) ? hash.finalize() : nil
    }

    /// SHA-256 of the whole file; nil when it can't be read to its end,
    /// changed while it was read, or the search was stopped.
    static func digest(_ f: Found, progress: ScanProgress = ScanProgress()) -> String? {
        var buffer = readBuffer(for: f)
        return digest(f, progress: progress, buffer: &buffer)
    }

    private static func readBuffer(for file: Found) -> [UInt8] {
        [UInt8](repeating: 0, count: Int(max(1, min(Int64(chunk), file.length))))
    }

    private static func digest(_ f: Found, progress: ScanProgress, buffer: inout [UInt8]) -> String? {
        guard let fd = open(f) else { return nil }
        defer { close(fd) }
        var hash = SHA256()
        var read: Int64 = 0
        while read < f.length {
            guard !progress.isCancelled else { return nil }
            let n = Darwin.read(fd, &buffer, buffer.count)
            guard n > 0 else { return nil }
            buffer.withUnsafeBytes { hash.update(bufferPointer: UnsafeRawBufferPointer(rebasing: $0[..<n])) }
            read += Int64(n)
        }
        // Rewritten while it was read: what was hashed isn't what's there.
        guard isListed(fd, f) else { return nil }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Whether the file at `path` is still the one that was compared: the
    /// same plain file, of that length, last changed when it was.
    public static func isUnchanged(_ file: DuplicateFile, length: Int64) -> Bool {
        isUnchanged(file, length: length, holdsContent: holdsContent)
    }

    static func isUnchanged(_ file: DuplicateFile, length: Int64, holdsContent: (stat) -> Bool) -> Bool {
        var st = stat()
        return lstat(file.path, &st) == 0 && st.st_mode & S_IFMT == S_IFREG && Int64(st.st_size) == length
            && UInt64(st.st_ino) == file.inode && (file.device == 0 || st.st_dev == file.device) && changed(st) == file.modified
            && holdsContent(st) && (file.version == nil || file.version == DuplicateVersion(st))
    }

    /// Checked again right before a copy goes to the Trash: it's unchanged,
    /// has no link on its way, and at least one copy that isn't going is
    /// still there and unchanged. Their full contents are compared again,
    /// including a check against the scanned digest. A group never loses its last copy.
    /// A copy in a folder added outside the home folder, as on another
    /// disk, has no link on its way when it can be opened to compare:
    /// that opens each folder on the way without following a link.
    public static func mayGo(_ path: String, of group: DuplicateGroup, going: Set<String>, home: String = Home.path,
                             stop: () -> Bool = { false }) -> Bool {
        func noLinks(_ p: String) -> Bool { !p.hasPrefix(home + "/") || Trasher.noLinksBetween(home, and: p) }
        guard !stop(), going.contains(path), Trasher.isPlainPath(path), !Trasher.isProtected(path, home: home), noLinks(path),
            let file = group.files.first(where: { $0.path == path }), isUnchanged(file, length: group.length)
        else { return false }
        // The copy that stays must be reached the same way: no link on its way either.
        func found(_ file: DuplicateFile) -> Found {
            Found(path: file.path, length: group.length, bytes: group.bytes, modified: file.modified,
                  inode: file.inode, device: file.device, version: file.version)
        }
        return FileSpace.withoutDownloading { group.files.contains { keeper in
            !going.contains(keeper.path) && (file.device != keeper.device || file.inode != keeper.inode)
                && isUnchanged(keeper, length: group.length) && noLinks(keeper.path)
                && identical(found(file), found(keeper), digest: group.digest, stop: stop)
                && noLinks(path) && noLinks(keeper.path)
        } }
    }
}
