import Foundation

/// A file big enough to be listed on its own.
public struct FileItem: Sendable, Hashable {
    public let name: String
    public let size: Int64
    public let modified: Date
    public let kind: FileKind
    /// Of `size`, the bytes it shares with clones: removing it alone
    /// doesn't free them.
    public internal(set) var shared: Int64 = 0
    /// Whole clone family membership, so choosing every member frees a copy.
    var clones: Reclaim? = nil

    /// What removing this file frees, with the clone family it may complete.
    public var reclaim: Reclaim { clones ?? Reclaim(bytes: size - shared) }

    /// The file number of a hard-linked file, from the family of its names.
    var linkNumber: UInt64? { clones?.open.keys.first { $0.kind == .names }?.id }
}

/// One directory in a scanned tree.
///
/// Memory is bounded on purpose: every folder is a node, but only files of
/// at least `Folder.listedFileSize` are kept individually; smaller ones are
/// summed per folder. A home folder with millions of files stays at a few
/// hundred thousand nodes while every large file stays findable.
///
/// Concurrency: during a scan each folder is written only by the worker that
/// enumerates it, and `finish()` runs once its whole subtree is done, before
/// anyone else reads it. A root handed out mid-scan (`onRoot`) is never
/// written by the scanner again: its owner finishes it. Until a top-level
/// subtree is reported done, readers may touch only its immutable fields
/// (`name`, `parent`, `path`, `inheritedKind`, `rebuildable`). After that a
/// tree changes only on the main actor, when trashed items are pruned. That
/// single-writer discipline is why the class can be `@unchecked Sendable`.
/// A retired walk may retain unpublished branches; `partialPresentation`
/// transfers only published branches to the presentation actor's new root.
public final class Folder: Identifiable, @unchecked Sendable {
    public static let listedFileSize: Int64 = 1_048_576

    public let name: String
    public private(set) weak var parent: Folder?
    /// What only a few folders hold: an ordinary folder keeps one nil
    /// reference instead of room for both. Each folder has its own, never
    /// one it shares with a copy, since moves change `ownLinks` in place.
    private final class Rare {
        let rootPath: String?
        var ownLinks: [UInt64]?

        init(rootPath: String?, ownLinks: [UInt64]? = nil) {
            self.rootPath = rootPath
            self.ownLinks = ownLinks
        }
    }

    private var rare: Rare?
    /// Absolute path; stored on the root only, derived for everyone else.
    private var rootPath: String? { rare?.rootPath }
    /// Kind imposed on everything inside (from this folder or an ancestor).
    public let inheritedKind: FileKind?
    public let rebuildable: Rebuildable?
    /// Set when the folder couldn't be read (permissions).
    public internal(set) var unreadable = false
    /// A placeholder retained when a live reader is retired before this branch
    /// was published. Its contents are unknown, rather than an empty directory.
    public internal(set) var wasNotScanned = false

    /// Largest first once the folder is finished, and kept so through
    /// removals, undo and branches measured again.
    public internal(set) var subfolders: [Folder] = []
    public internal(set) var listedFiles: [FileItem] = []
    public internal(set) var smallFileCount = 0
    public internal(set) var smallFileBytes: Int64 = 0
    /// Bytes of the files directly in this folder, by kind.
    public internal(set) var ownBytes = KindBytes()
    /// Of `ownBytes`, what those files share with clones, and the clone
    /// families they belong to that aren't whole among them.
    var ownShared: Int64 = 0
    var ownClones: [CloneFamily: CloneMembers] = [:]
    /// File numbers of the hard-linked files whose blocks `ownBytes` holds,
    /// nil when there are none, as in most folders: a walk of other folders
    /// of the map skips them (`countedLinks(outside:)`). Not saved. A folder
    /// without a root path lets go of its `Rare` when they're gone.
    var ownLinks: [UInt64]? {
        get { rare?.ownLinks }
        set {
            let links = newValue?.isEmpty == false ? newValue : nil
            if let rare {
                if links == nil, rare.rootPath == nil { self.rare = nil } else { rare.ownLinks = links }
            } else if let links {
                rare = Rare(rootPath: nil, ownLinks: links)
            }
        }
    }

    // Subtree totals, valid after `finish()`.
    public internal(set) var size: Int64 = 0
    /// Of `size`, the bytes shared with clones outside the folder, or with
    /// clones inside it that some file outside still holds.
    public internal(set) var sharedBytes: Int64 = 0
    /// Clone families with members inside and the rest elsewhere.
    var openClones: [CloneFamily: CloneMembers] = [:]
    public internal(set) var fileCount = 0
    public internal(set) var totalBytes = KindBytes()
    public internal(set) var latestChange = Date.distantPast
    /// Newest change among the files directly in this folder (not below).
    public internal(set) var ownLatestChange = Date.distantPast
    public internal(set) var isFinished = false
    var ownRiskCode: Int8 = -1
    var riskCode: Int8 = -1
    var riskListed = false
    var hasRepositoryMarker = false
    private var containsRepository = false
    public private(set) var riskComplete = false
    /// Computed during the existing walk, including names of small files.
    /// Reading this never lists directories or performs another disk walk.
    public var scannedRisk: PathRisk? { PathRisk.decoded(riskCode) }

    public var hasIrreplaceableContents: Bool {
        guard riskCode >= 0 else { return false }
        return PathRisk.rules[Int(riskCode)].risk.isIrreplaceable
    }

    /// The scan saw the entire tree. Age cannot select a folder enclosing
    /// working copies or irreplaceable files just because its own name is ordinary.
    public var canChooseByAge: Bool {
        riskComplete && !hasIrreplaceableContents && (!containsRepository || rebuildable != nil)
    }

    public var id: ObjectIdentifier { ObjectIdentifier(self) }

    init(name: String, parent: Folder?, rootPath: String? = nil, rebuildable: Rebuildable? = nil, inheritedKind: FileKind? = nil) {
        self.name = name
        self.parent = parent
        self.rare = rootPath.map { Rare(rootPath: $0) }
        self.rebuildable = rebuildable
        self.inheritedKind = Classifier.kind(ofFolder: name) ?? inheritedKind ?? parent?.inheritedKind
    }

    /// A folder let go of hands its contents to `Folder.releases` to be
    /// freed there: whoever drops a map frees only its top folder, so a map
    /// of hundreds of thousands of folders replaced by a rescan, or dropped
    /// with a chart's layouts, never holds up the thread that drops it.
    deinit {
        guard !subfolders.isEmpty || listedFiles.count > 64 else { return }
        let contents = Contents(subfolders: subfolders, files: listedFiles)
        Self.releases.async { withExtendedLifetime(contents) {} }
    }

    private struct Contents: @unchecked Sendable {
        let subfolders: [Folder]
        let files: [FileItem]
    }

    /// Where let-go contents are freed, one after another, out of the way.
    static let releases = DispatchQueue(label: "mymole.folder-release", qos: .utility)

    /// Put together from the names up to the root, without recursion, so a
    /// deep tree can't overflow the stack.
    public var path: String {
        if let rootPath { return rootPath }
        guard parent != nil else { return name }
        var names: [String] = []
        names.reserveCapacity(16)
        var top = self
        while top.rootPath == nil, let up = top.parent {
            names.append(top.name)
            top = up
        }
        var out = top.rootPath ?? top.name
        out.reserveCapacity(names.reduce(out.utf8.count) { $0 + 1 + $1.utf8.count })
        for name in names.reversed() {
            if out != "/" { out.append("/") }
            out.append(name)
        }
        return out
    }

    /// Bytes of files directly inside (listed and small).
    public var looseBytes: Int64 { ownBytes.total }

    /// What moving the whole folder frees: `size` less the blocks clones
    /// elsewhere keep, with the families it would complete. Valid after
    /// `finish()`; after pruning, an estimate until the place is read again.
    /// Blocks clones rewritten since share go with the last file holding
    /// them, in this folder or in what it's chosen with (`CloneOverlaps`).
    public var reclaim: Reclaim {
        let raw = rawReclaim
        guard !CloneOverlaps.isEmpty else { return raw }
        let found = CloneOverlaps.within(path)
        guard !found.open.isEmpty || found.freed > 0 || !found.completed.isEmpty else { return raw }
        return Reclaim(bytes: raw.counted + found.freed, open: raw.open.merging(found.open) { a, _ in a }, completed: found.completed)
    }

    /// As the volume counts it, to add up into the folders above.
    var rawReclaim: Reclaim { Reclaim(bytes: size - sharedBytes, open: openClones) }

    /// What moving only the files directly inside frees.
    public var looseReclaim: Reclaim { Reclaim(bytes: looseBytes - ownShared, open: ownClones) }

    /// Folders from the root down to this one.
    public var lineage: [Folder] {
        var out: [Folder] = []
        var cur: Folder? = self
        while let c = cur {
            out.append(c)
            cur = c.parent
        }
        return out.reversed()
    }

    /// Computes subtree totals bottom-up and sorts contents largest first.
    /// Iterative, so a pathologically deep tree can't overflow the stack.
    /// Subtrees finished earlier (as they completed mid-scan) are reused,
    /// not walked again. Call it on the root of a scan that published it
    /// through `onRoot`, from the thread that reads it.
    public func finish() {
        var order: [Folder] = []
        var stack = [self]
        while let f = stack.popLast() {
            order.append(f)
            if f === self || !f.isFinished { stack.append(contentsOf: f.subfolders) }
        }
        for f in order.reversed() where f === self || !f.isFinished {
            var total = f.ownBytes
            var reclaim = f.looseReclaim
            var count = f.listedFiles.count + f.smallFileCount
            var latest = f.latestChange
            var risk = f.ownRiskCode
            var complete = f.riskListed && !f.unreadable && !f.wasNotScanned
            var hasRepository = f.hasRepositoryMarker
            for s in f.subfolders {
                total.add(s.totalBytes)
                reclaim.add(s.rawReclaim)
                count += s.fileCount
                latest = max(latest, s.latestChange)
                risk = PathRisk.merging(risk, s.riskCode)
                complete = complete && s.riskComplete
                hasRepository = hasRepository || s.containsRepository
            }
            f.totalBytes = total
            f.size = total.total
            f.sharedBytes = reclaim.shared(of: f.size)
            f.openClones = reclaim.open
            f.fileCount = count
            f.latestChange = latest
            f.riskCode = risk
            f.riskComplete = complete
            f.containsRepository = hasRepository
            f.subfolders.sort { $0.size > $1.size }
            f.listedFiles.sort { $0.size > $1.size }
            f.isFinished = true
        }
    }

    /// Transfers only already published, finished branches to a new presentation.
    /// The old walker owns every unfinished branch and never touches a published
    /// branch again. Both roots have the same path, so descendants keep theirs.
    /// Call only from the presentation's owning actor after retiring its reader.
    public func partialPresentation(published: Set<ObjectIdentifier>) -> Folder {
        let copy = Folder(name: name, parent: nil, rootPath: path, rebuildable: rebuildable)
        copy.unreadable = unreadable
        copy.listedFiles = listedFiles
        copy.smallFileCount = smallFileCount
        copy.smallFileBytes = smallFileBytes
        copy.ownBytes = ownBytes
        copy.ownShared = ownShared
        copy.ownClones = ownClones
        copy.ownLinks = ownLinks
        copy.ownLatestChange = ownLatestChange
        copy.latestChange = ownLatestChange
        copy.ownRiskCode = ownRiskCode
        copy.riskListed = riskListed
        copy.hasRepositoryMarker = hasRepositoryMarker
        for child in subfolders {
            if published.contains(child.id) {
                child.parent = copy
                copy.subfolders.append(child)
            } else {
                let unknown = Folder(name: child.name, parent: copy, rebuildable: child.rebuildable)
                unknown.wasNotScanned = true
                unknown.finish()
                copy.subfolders.append(unknown)
            }
        }
        copy.finish()
        return copy
    }

    /// Makes an independent map with one freshly measured branch. No node is
    /// shared with either input, so later pruning cannot race a retired reader.
    /// The caller must keep the inputs immutable until this returns.
    public func replacingSubtree(at target: String, with replacement: Folder, stop: () -> Bool = { false }) -> Folder? {
        replacingSubtrees([(target: target, replacement: replacement)], stop: stop)
    }

    /// The same for several branches, as replacing them one after another
    /// would give, but with the map copied once however many there are: a
    /// rescan that read a thousand changed folders makes one copy, not a
    /// thousand. Nil when a branch isn't in the map or the copy was stopped.
    public func replacingSubtrees(_ branches: [(target: String, replacement: Folder)], stop: () -> Bool = { false }) -> Folder? {
        // Found once each: a folder's path is put together from its ancestors' names.
        var replacements: [ObjectIdentifier: Folder] = [:]
        var apart = true
        for (target, replacement) in branches {
            guard replacement.path == target else { return nil }
            guard let replaced = find(path: target) else {
                // Not in this map; only an earlier branch could bring it.
                if branches.count == 1 { return nil }
                apart = false
                continue
            }
            if replacements.updateValue(replacement, forKey: ObjectIdentifier(replaced)) != nil { apart = false }
        }
        // A branch inside another, or named twice, depends on the order they
        // are taken in; those keep the order, one copy each.
        if apart, branches.count > 1 {
            for (target, _) in branches {
                var above = find(path: target)?.parent
                while let folder = above, apart {
                    if replacements[ObjectIdentifier(folder)] != nil { apart = false }
                    above = folder.parent
                }
            }
        }
        guard apart else {
            var patched: Folder? = self
            for branch in branches where patched != nil {
                if stop() { return nil }
                patched = patched?.replacingSubtrees([branch], stop: stop)
            }
            return patched
        }
        var result: Folder?
        var changed: [Folder] = []
        var pending: [(Folder, Folder?)] = [(self, nil)]
        while let (original, parent) = pending.popLast() {
            if stop() { return nil }
            let replacement = replacements.isEmpty ? nil : replacements[ObjectIdentifier(original)]
            let source = replacement ?? original
            let copy = Folder(name: original.name, parent: parent, rootPath: parent == nil ? path : nil,
                              rebuildable: original.rebuildable, inheritedKind: original.inheritedKind)
            copy.unreadable = source.unreadable
            copy.wasNotScanned = source.wasNotScanned
            copy.listedFiles = source.listedFiles
            copy.smallFileCount = source.smallFileCount
            copy.smallFileBytes = source.smallFileBytes
            copy.ownBytes = source.ownBytes
            copy.ownShared = source.ownShared
            copy.ownClones = source.ownClones
            copy.ownLinks = source.ownLinks
            copy.ownLatestChange = source.ownLatestChange
            copy.latestChange = source.latestChange
            copy.ownRiskCode = source.ownRiskCode
            copy.riskListed = source.riskListed
            copy.hasRepositoryMarker = source.hasRepositoryMarker
            copy.containsRepository = source.containsRepository
            copy.totalBytes = source.totalBytes
            copy.size = source.size
            copy.sharedBytes = source.sharedBytes
            copy.openClones = source.openClones
            copy.fileCount = source.fileCount
            copy.riskCode = source.riskCode
            copy.riskComplete = source.riskComplete
            copy.isFinished = source.isFinished
            if replacement != nil { changed.append(copy) }
            if let parent { parent.subfolders.append(copy) } else { result = copy }
            // Taken first child first, so every copy keeps its folders' order.
            pending.append(contentsOf: source.subfolders.reversed().map { ($0, copy) })
        }
        guard !stop() else { return nil }
        // Every folder above a fresh branch is added up again, once.
        for branch in changed {
            var ancestor = branch.parent
            while let folder = ancestor {
                folder.isFinished = false
                folder.latestChange = folder.ownLatestChange
                ancestor = folder.parent
            }
        }
        result?.finish()
        return result
    }

    /// The hard-linked files whose blocks are counted in this tree outside
    /// the folders at `paths`, which are about to be read again: their walks
    /// skip these, so a file counted at a name outside isn't counted inside
    /// once more. One pass over the tree; nil when stopped.
    public func countedLinks(outside paths: [String], stop: () -> Bool = { false }) -> Set<UInt64>? {
        let skipped = Set(paths.compactMap { find(path: $0).map(ObjectIdentifier.init) })
        var counted = Set<UInt64>()
        var stack = [self]
        var seen = 0
        while let folder = stack.popLast() {
            guard !skipped.contains(ObjectIdentifier(folder)) else { continue }
            seen += 1
            if seen & 4095 == 0, stop() { return nil }
            if let links = folder.ownLinks { counted.formUnion(links) }
            stack.append(contentsOf: folder.subfolders)
        }
        return stop() ? nil : counted
    }

    // MARK: Pruning after items are moved to the Trash (main actor)

    /// Removes a subfolder and subtracts it from every ancestor.
    public func remove(_ child: Folder) {
        guard let i = subfolders.firstIndex(where: { $0 === child }) else { return }
        subfolders.remove(at: i)
        propagate(removing: child.totalBytes, shared: child.sharedBytes, clones: child.openClones, files: child.fileCount)
    }

    /// Compact each sibling list once, retaining the actual nodes for Undo.
    package func removeFolders(named names: Set<String>) -> [Folder] {
        guard !names.isEmpty else { return [] }
        var remaining = names
        var removed: [Folder] = []
        subfolders.removeAll { child in
            guard remaining.remove(child.name) != nil else { return false }
            removed.append(child)
            return true
        }
        for child in removed {
            propagate(removing: child.totalBytes, shared: child.sharedBytes, clones: child.openClones, files: child.fileCount)
        }
        return removed
    }

    public func removeFile(named name: String) {
        _ = removeFiles(named: [name])
    }

    package func removeFiles(named names: Set<String>) -> [FileItem] {
        guard !names.isEmpty else { return [] }
        var remaining = names
        var removed: [FileItem] = []
        listedFiles.removeAll { file in
            guard remaining.remove(file.name) != nil else { return false }
            removed.append(file)
            return true
        }
        accountForFiles(removed, adding: false)
        return removed
    }

    /// Ordinary files change the ancestors' totals once per directory. Shared
    /// families still need each membership change in order to reopen or close.
    private func accountForFiles(_ files: [FileItem], adding: Bool) {
        guard !files.isEmpty else { return }
        var bytes = KindBytes()
        var count = 0
        var links: [UInt64] = []
        for file in files {
            if let number = file.linkNumber { links.append(number) }
            if file.shared == 0 && file.clones == nil {
                bytes[file.kind] += file.size
                count += 1
                continue
            }
            var part = KindBytes()
            part[file.kind] = file.size
            let clones = file.clones?.open ?? [:]
            if adding {
                ownBytes.add(part)
                ownShared += file.shared
                Self.count(clones, by: 1, in: &ownClones, shared: &ownShared)
                propagate(adding: part, shared: file.shared, clones: clones, files: 1)
            } else {
                ownBytes.subtract(part)
                ownShared = max(0, ownShared - file.shared)
                Self.count(clones, by: -1, in: &ownClones, shared: &ownShared)
                propagate(removing: part, shared: file.shared, clones: clones, files: 1)
            }
        }
        if !links.isEmpty {
            if adding { ownLinks = (ownLinks ?? []) + links }
            else {
                let gone = Set(links)
                ownLinks = ownLinks?.filter { !gone.contains($0) }
            }
        }
        guard count > 0 else { return }
        if adding {
            ownBytes.add(bytes)
            propagate(adding: bytes, shared: 0, clones: [:], files: count)
        } else {
            ownBytes.subtract(bytes)
            propagate(removing: bytes, shared: 0, clones: [:], files: count)
        }
    }

    /// The small files `removeSmallFiles()` took out, to put back on Undo.
    public struct SmallFiles: Sendable {
        public let bytes: KindBytes
        public let files: Int
        let shared: Int64
        let ownClones: [CloneFamily: CloneMembers]
        let clones: [CloneFamily: CloneMembers]
        let ownLinks: [UInt64]?
    }

    /// Presentation update after every entry in a complete directory choice
    /// has moved. Individual small files have no nodes in the scanned tree.
    public func removeSmallFiles() -> SmallFiles {
        var bytes = ownBytes
        for file in listedFiles { bytes[file.kind] = max(0, bytes[file.kind] - file.size) }
        let listed = listedFiles.reduce(Reclaim()) { $0 + $1.reclaim }
        let left = listed.shared(of: listedFiles.reduce(0) { $0 + $1.size })
        // Members of open families that weren't listed files were small ones.
        var listedCounts: [CloneFamily: Int] = [:]
        for file in listedFiles { for (family, m) in file.clones?.open ?? [:] { listedCounts[family, default: 0] += m.count } }
        var small: [CloneFamily: CloneMembers] = [:]
        for (family, held) in ownClones {
            var m = held
            m.count -= listedCounts[family] ?? 0
            if m.count > 0 { small[family] = m }
        }
        let removed = SmallFiles(bytes: bytes, files: smallFileCount, shared: max(0, ownShared - left), ownClones: ownClones, clones: small,
                                 ownLinks: ownLinks)
        smallFileCount = 0
        smallFileBytes = 0
        ownBytes.subtract(bytes)
        ownShared = left
        ownClones = listed.open
        if let links = ownLinks {
            let listedLinks = Set(listedFiles.compactMap(\.linkNumber))
            let kept = links.filter { listedLinks.contains($0) }
            ownLinks = kept.isEmpty ? nil : kept
        }
        propagate(removing: bytes, shared: removed.shared, clones: small, files: removed.files)
        return removed
    }

    public func restoreSmallFiles(_ removed: SmallFiles) {
        smallFileCount += removed.files
        smallFileBytes += removed.bytes.total
        ownBytes.add(removed.bytes)
        ownShared += removed.shared
        ownClones = removed.ownClones
        ownLinks = removed.ownLinks
        propagate(adding: removed.bytes, shared: removed.shared, clones: removed.clones, files: removed.files)
    }

    /// Puts back a subfolder removed with `remove(_:)` (undo).
    public func restore(_ child: Folder) {
        restoreFolders([child])
    }

    package func restoreFolders(_ children: [Folder]) {
        guard !children.isEmpty else { return }
        var present = Set(subfolders.map(\.id))
        for child in children where present.insert(child.id).inserted {
            subfolders.append(child)
            propagate(adding: child.totalBytes, shared: child.sharedBytes, clones: child.openClones, files: child.fileCount)
        }
        subfolders.sort { $0.size > $1.size }
    }

    public func restoreFile(_ file: FileItem) {
        restoreFiles([file])
    }

    package func restoreFiles(_ files: [FileItem]) {
        guard !files.isEmpty else { return }
        var present = Set(listedFiles.map(\.name))
        let added = files.filter { present.insert($0.name).inserted }
        guard !added.isEmpty else { return }
        listedFiles.append(contentsOf: added)
        listedFiles.sort { $0.size > $1.size }
        accountForFiles(added, adding: true)
    }

    /// Moves the folder to where its size now puts it among its parent's
    /// folders, which stay largest first.
    private func keepPlaceAmongSiblings() {
        guard let parent, var i = parent.subfolders.firstIndex(where: { $0 === self }) else { return }
        while i > 0, parent.subfolders[i - 1].size < size { parent.subfolders.swapAt(i, i - 1); i -= 1 }
        while i + 1 < parent.subfolders.count, parent.subfolders[i + 1].size > size { parent.subfolders.swapAt(i, i + 1); i += 1 }
    }

    /// A pruned item still holds its blocks in the Trash, so a clone family
    /// it completed is open again in every folder that held it.
    private func propagate(removing bytes: KindBytes, shared: Int64, clones: [CloneFamily: CloneMembers], files: Int) {
        var cur: Folder? = self
        while let c = cur {
            c.totalBytes.subtract(bytes)
            c.size = c.totalBytes.total
            c.sharedBytes = max(0, c.sharedBytes - shared)
            Self.count(clones, by: -1, in: &c.openClones, shared: &c.sharedBytes)
            c.sharedBytes = min(c.size, c.sharedBytes)
            c.fileCount = max(0, c.fileCount - files)
            c.keepPlaceAmongSiblings()
            cur = c.parent
        }
    }

    private func propagate(adding bytes: KindBytes, shared: Int64, clones: [CloneFamily: CloneMembers], files: Int) {
        var cur: Folder? = self
        while let c = cur {
            c.totalBytes.add(bytes)
            c.size = c.totalBytes.total
            c.sharedBytes += shared
            Self.count(clones, by: 1, in: &c.openClones, shared: &c.sharedBytes)
            c.sharedBytes = min(c.size, c.sharedBytes)
            c.fileCount += files
            c.keepPlaceAmongSiblings()
            cur = c.parent
        }
    }

    /// Takes members of an item's open families out of (`by: -1`) or back
    /// into (`by: 1`) a folder's count. A family missing from `open` was
    /// complete there: losing members reopens it and its copy is shared
    /// again; regaining them all completes it once more.
    private static func count(_ members: [CloneFamily: CloneMembers], by sign: Int, in open: inout [CloneFamily: CloneMembers], shared: inout Int64) {
        for (family, item) in members {
            if var held = open[family] {
                held.count += sign * item.count
                if held.count >= held.total {
                    open[family] = nil
                    shared = max(0, shared - held.bytes)
                } else if held.count <= 0 {
                    open[family] = nil
                } else {
                    open[family] = held
                }
            } else if sign < 0 {
                var rest = item
                rest.count = item.total - item.count
                guard rest.count > 0 else { continue }
                open[family] = rest
                shared += item.bytes
            }
        }
    }

    /// The descendant at `path`, if it's inside this tree.
    public func find(path target: String) -> Folder? {
        let base = path
        guard target == base || target.hasPrefix(base == "/" ? "/" : base + "/") else { return nil }
        if target == base { return self }
        var cur = self
        let rest = target.dropFirst(base == "/" ? 1 : base.count + 1)
        for comp in rest.split(separator: "/") {
            guard let next = cur.subfolders.first(where: { $0.name == comp }) else { return nil }
            cur = next
        }
        return cur
    }
}
