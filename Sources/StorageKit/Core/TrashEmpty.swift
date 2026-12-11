import Darwin
import Foundation

/// Emptying the Trash: the one place MyMole deletes a user's files for
/// good, and only what already lies in the Trash.
///
/// The Trash is listed first, for the confirmation, and exactly the listed
/// items are removed: one that was replaced since is left, and so is one
/// that arrived since. The folder is opened once, without following a
/// link, and everything goes relative to that open folder, so a folder
/// renamed or a link put in its place mid-way sends nothing elsewhere.
/// Removal never leaves the volume the Trash is on, and never follows a
/// link out of it: a link is removed, not what it points to.
public enum TrashEmptier {
    /// Deeper than anything a tool writes: a tree past this is left.
    static let maxDepth = 256
    /// Finder's own record of where the items came from, which stays.
    static let kept: Set<String> = [".DS_Store"]

    /// One item at the top of the Trash, as it was when listed.
    public struct Entry: Sendable, Hashable {
        public let name: String
        public let bytes: Int64
        let inode: UInt64
        /// Part of it couldn't be opened to measure: `bytes` is a lower bound.
        public var partial = false
        /// What deleting it frees: clones of files outside the Trash free nothing.
        public var reclaim = Reclaim()
    }

    fileprivate struct Child: Sendable, Equatable {
        let name: String
        let inode: ino_t
    }

    public struct Listing: Sendable, Equatable {
        public let folder: String
        public let entries: [Entry]
        fileprivate let root: Trasher.Identity
        /// Only a listing made for confirmation keeps the names under each directory.
        fileprivate var children: [ino_t: [Child]]?

        public var count: Int { entries.count }
        public let bytes: Int64
        /// What deleting all of it frees.
        public let frees: Int64
        /// Some of it couldn't be measured in full: the size is at least `bytes`.
        public let partial: Bool

        /// The measurement a pane can keep after the confirmation closes.
        public var measurement: Listing {
            var value = self
            value.children = nil
            return value
        }
    }

    public struct Outcome: Sendable, Equatable {
        /// Items gone in full, and what they took.
        public var removed = 0
        public var bytes: Int64 = 0
        /// What deleting them freed, as the listing measured it.
        public var frees: Int64 = 0
        /// Items of which something stayed: locked, or not the user's to remove.
        public var failed = 0
        /// Items left alone: replaced since they were listed, or not reached before a stop.
        public var skipped = 0
        /// Items a stop came inside of: part of each went, the rest is still in the Trash.
        public var partly = 0
        /// An item that remains after a failure or a change had some confirmed contents removed.
        public fileprivate(set) var removedContents = false

        public init(removed: Int = 0, bytes: Int64 = 0, frees: Int64 = 0, failed: Int = 0, skipped: Int = 0) {
            self.removed = removed
            self.bytes = bytes
            self.frees = frees
            self.failed = failed
            self.skipped = skipped
        }
    }

    /// What lies in the Trash at `folder`, measured. nil when it can't be
    /// read, isn't a folder of the user's own, or is a link.
    public static func list(_ folder: String, forEmptying: Bool = true) -> Listing? {
        guard let fd = openTrash(folder) else { return nil }
        defer { close(fd.fd) }
        var entries: [Entry] = []
        var linked = Set<UInt64>()
        var children: [ino_t: [Child]]? = forEmptying ? [:] : nil
        guard let names = readNames(fd.fd) else { return nil }
        for name in names where !kept.contains(name) {
            var st = stat()
            guard fstatat(fd.fd, name, &st, AT_SYMLINK_NOFOLLOW) == 0 else {
                if errno == ENOENT { continue }
                return nil
            }
            var whole = true
            var reclaim = Reclaim()
            let bytes = measure(name, in: fd.fd, st, device: fd.identity.device, depth: 0, whole: &whole, reclaim: &reclaim, linked: &linked, contents: &children)
            entries.append(Entry(name: name, bytes: bytes, inode: UInt64(st.st_ino), partial: !whole, reclaim: reclaim))
        }
        let bytes = entries.reduce(0) { $0 + $1.bytes }
        var reclaim = Reclaim()
        for entry in entries { reclaim.add(entry.reclaim) }
        return Listing(folder: folder, entries: entries.sorted { $0.name < $1.name }, root: fd.identity, children: children,
                       bytes: bytes, frees: min(bytes, reclaim.bytes), partial: entries.contains(where: \.partial))
    }

    /// Removes the listed items for good. `stop` is asked before each item;
    /// the ones not reached stay. `progress` counts each listed item once
    /// it's settled, whatever became of it; one a stop reached isn't counted.
    public static func empty(_ listing: Listing, stop: () -> Bool = { false }, progress: TrashProgress? = nil) -> Outcome {
        var out = Outcome()
        guard let fd = openTrash(listing.folder) else {
            out.failed = listing.count
            progress?.add(listing.count)
            return out
        }
        defer { close(fd.fd) }
        guard let children = listing.children, fd.identity == listing.root else {
            out.skipped = listing.count
            progress?.add(listing.count)
            return out
        }
        var freed = Reclaim()
        for (i, entry) in listing.entries.enumerated() {
            if stop() {
                out.skipped += listing.count - i
                break
            }
            guard !entry.partial else {
                out.failed += 1
                progress?.add(1)
                continue
            }
            var removedContents = false
            let result = remove(Child(name: entry.name, inode: entry.inode), in: fd.fd, device: fd.identity.device,
                                children: children, stop: stop, removed: &removedContents)
            switch result {
            case .done:
                out.removed += 1
                out.bytes += entry.bytes
                freed.add(entry.reclaim)
            case .changed:
                out.skipped += 1
                out.removedContents = out.removedContents || removedContents
            case .failed:
                out.failed += 1
                out.removedContents = out.removedContents || removedContents
            case .stopped:
                if removedContents { out.partly += 1 } else { out.skipped += 1 }
                out.skipped += listing.count - i - 1
                out.frees = min(out.bytes, freed.bytes)
                return out
            }
            progress?.add(1)
        }
        out.frees = min(out.bytes, freed.bytes)
        return out
    }

    /// The Trash folder, opened without following a link: a real folder that
    /// belongs to the user.
    private static func openTrash(_ folder: String) -> (fd: Int32, identity: Trasher.Identity)? {
        guard let fd = Trasher.openFolder(folder, creating: false) else { return nil }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFDIR, st.st_uid == getuid() else {
            close(fd)
            return nil
        }
        return (fd, Trasher.Identity(type: S_IFDIR, device: st.st_dev, inode: st.st_ino))
    }

    /// What `name` takes; `whole` turns false when part of it couldn't be
    /// opened or read, so the size is a lower bound. `reclaim` gathers
    /// what deleting it frees. A file with several names takes its blocks
    /// once, at the first name met (`linked`), like a scan counts it.
    private static func measure(
        _ name: String, in dir: Int32, _ st: stat, device: dev_t, depth: Int, whole: inout Bool, reclaim: inout Reclaim,
        linked: inout Set<UInt64>, contents: inout [ino_t: [Child]]?
    ) -> Int64 {
        guard st.st_dev == device else {
            whole = false
            return 0
        }
        let own = Int64(st.st_blocks) * 512
        if st.st_mode & S_IFMT == S_IFREG {
            reclaim.add(.file(allocated: own, device: st.st_dev, sharing: FileSpace.sharing(at: dir, name), inode: UInt64(st.st_ino), links: UInt32(st.st_nlink)))
            return st.st_nlink > 1 && st.st_dev == device && !linked.insert(UInt64(st.st_ino)).inserted ? 0 : own
        }
        guard st.st_mode & S_IFMT == S_IFDIR, st.st_dev == device else {
            reclaim.add(Reclaim(bytes: own))
            return own
        }
        reclaim.add(Reclaim(bytes: own))
        guard depth < maxDepth else {
            whole = false
            return own
        }
        let fd = openat(dir, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            whole = false
            return own
        }
        defer { close(fd) }
        var total = own
        var opened = stat()
        guard fstat(fd, &opened) == 0, opened.st_dev == device, opened.st_ino == st.st_ino,
              let children = readNames(fd) else {
            whole = false
            return own
        }
        var listed: [Child]? = contents == nil ? nil : []
        listed?.reserveCapacity(children.count)
        for child in children {
            var c = stat()
            if fstatat(fd, child, &c, AT_SYMLINK_NOFOLLOW) == 0 {
                listed?.append(Child(name: child, inode: c.st_ino))
                total += measure(child, in: fd, c, device: device, depth: depth + 1, whole: &whole, reclaim: &reclaim,
                                 linked: &linked, contents: &contents)
            } else if errno != ENOENT {
                whole = false
            }
        }
        if let listed { contents?[st.st_ino] = listed }
        return total
    }

    private enum Removal { case done, changed, failed, stopped }

    /// Visits only children seen at confirmation. A newly arrived name keeps
    /// its folder from being removed. A new listing can then report what stayed.
    private static func remove(_ item: Child, in dir: Int32, device: dev_t, children: [ino_t: [Child]],
                               stop: () -> Bool, removed: inout Bool) -> Removal {
        var st = stat()
        guard fstatat(dir, item.name, &st, AT_SYMLINK_NOFOLLOW) == 0 else { return errno == ENOENT ? .changed : .failed }
        guard st.st_dev == device, st.st_ino == item.inode else { return .changed }
        if st.st_mode & S_IFMT == S_IFDIR {
            guard let listed = children[item.inode] else { return .failed }
            let fd = openat(dir, item.name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { return .failed }
            defer { close(fd) }
            var opened = stat()
            guard fstat(fd, &opened) == 0, opened.st_dev == device, opened.st_ino == item.inode else { return .changed }
            let originalMode = opened.st_mode & 0o7777
            let changesMode = !listed.isEmpty && opened.st_uid == getuid() && originalMode & S_IRWXU != S_IRWXU
            if changesMode {
                guard fchmod(fd, originalMode | S_IRWXU) == 0 else { return .failed }
            }
            var result: Removal = .done
            contents: for child in listed {
                if stop() {
                    result = .stopped
                    break
                }
                switch remove(child, in: fd, device: device, children: children, stop: stop, removed: &removed) {
                case .done: break
                case .changed: if result == .done { result = .changed }
                case .failed: result = .failed
                case .stopped:
                    result = .stopped
                    break contents
                }
            }
            // Removing the directory entry needs access to its parent. Its
            // own temporary permissions can end here, even if a new child stays.
            if changesMode, fchmod(fd, originalMode) != 0 { return .failed }
            guard result == .done else { return result }
            guard fstatat(dir, item.name, &st, AT_SYMLINK_NOFOLLOW) == 0, st.st_dev == device,
                  st.st_ino == item.inode else { return .changed }
            guard unlinkat(dir, item.name, AT_REMOVEDIR) == 0 else {
                return errno == ENOTEMPTY || errno == ENOENT ? .changed : .failed
            }
        } else {
            guard unlinkat(dir, item.name, 0) == 0 else { return errno == ENOENT ? .changed : .failed }
        }
        removed = true
        return .done
    }

    /// The names in an open folder; nil when it can't be listed.
    private static func readNames(_ fd: Int32) -> [String]? {
        let own = dup(fd)
        guard own >= 0, let dir = fdopendir(own) else {
            if own >= 0 { close(own) }
            return nil
        }
        defer { closedir(dir) }
        var out: [String] = []
        while true {
            errno = 0
            guard let e = readdir(dir) else { return errno == 0 ? out : nil }
            let name = withUnsafePointer(to: &e.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
            }
            if name != "." && name != ".." { out.append(name) }
        }
    }
}

extension TrashEmptier {
    /// The user's Trash on another disk: `<disk>/.Trashes/<user ID>`.
    public struct VolumeTrash: Sendable, Equatable {
        public let volume: String
        public let name: String
        public let count: Int
        public let bytes: Int64
        public let partial: Bool
    }

    /// What's in the user's Trash on each of `volumes` (other than the
    /// startup disk), measured only. Emptying them is left to Finder: each
    /// disk has its own owners and mounts, which MyMole doesn't decide on.
    public static func otherTrashes(on volumes: [(path: String, name: String)], uid: uid_t = getuid()) -> [VolumeTrash] {
        volumes.compactMap { v in
            guard v.path != "/", let l = list(v.path + "/.Trashes/\(uid)", forEmptying: false), l.count > 0 else { return nil }
            return VolumeTrash(volume: v.path, name: v.name, count: l.count, bytes: l.bytes, partial: l.partial)
        }
    }
}
