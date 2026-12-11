import CoreServices
import Foundation

/// The folders under a map's root that changed since a moment, as the
/// file system's own event history (FSEvents) records them. A map can then
/// read those again instead of the whole disk. When the history can't say
/// for sure, the answer is nil and the whole map is read again: events
/// dropped, the root itself changed, a disk mounted or unmounted inside,
/// event numbers that started over, or a disk that isn't this Mac's own.
public enum ChangedFolders {
    public typealias EventID = UInt64

    /// The moment, as the event history counts it.
    public static func now() -> EventID { FSEventsGetCurrentEventId() }

    package static func realPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// Collects the folders that change under a map's root from a moment
    /// on, for as long as the map is shown. `flush` hands over every event
    /// the system holds first, so a change made a moment ago is in it.
    public final class Watcher: @unchecked Sendable {
        public let root: String

        /// What the events fill in. The stream holds it for as long as it
        /// can call back, and the callback touches nothing else, so an event
        /// delivered while the watcher is let go never reaches freed memory.
        private final class Changes: @unchecked Sendable {
            let root: String
            let real: String
            private let lock = NSLock()
            private var paths = Set<String>()
            private var unsure = false

            init(root: String, real: String) {
                self.root = root
                self.real = real
            }

            func take(_ names: [String], _ flags: [Int]) {
                let notSure = kFSEventStreamEventFlagUserDropped | kFSEventStreamEventFlagKernelDropped | kFSEventStreamEventFlagEventIdsWrapped
                    | kFSEventStreamEventFlagRootChanged | kFSEventStreamEventFlagMount | kFSEventStreamEventFlagUnmount
                lock.lock()
                defer { lock.unlock() }
                for (i, f) in flags.enumerated() {
                    if f & kFSEventStreamEventFlagHistoryDone != 0 { continue }
                    if f & notSure != 0 { unsure = true }
                    guard i < names.count else { continue }
                    let raw = names[i]
                    let p = raw.hasSuffix("/") && raw.count > 1 ? String(raw.dropLast()) : raw
                    if p == real { paths.insert(root) } else if p.hasPrefix(real + "/") { paths.insert(root + p.dropFirst(real.count)) }
                    else if p == root || p.hasPrefix(root + "/") { paths.insert(p) }
                }
            }

            /// The folders changed so far, outermost first; nil when the system can't say for sure.
            func found() -> [String]? {
                lock.lock()
                defer { lock.unlock() }
                return unsure ? nil : ChangedFolders.outermost(Array(paths))
            }
        }

        private let changes: Changes
        private let lock = NSLock()
        private var stream: FSEventStreamRef?
        private let queue = DispatchQueue(label: "mymole.changed-folders.watch")
        private static let onQueue = DispatchSpecificKey<Bool>()

        /// Watching `root` from `since`; nil when the system won't watch it.
        public init?(root: String, since: EventID) {
            let base = root.hasSuffix("/") && root.count > 1 ? String(root.dropLast()) : root
            self.root = base
            let changes = Changes(root: base, real: ChangedFolders.realPath(base) ?? base)
            self.changes = changes
            queue.setSpecific(key: Self.onQueue, value: true)
            // Held for the stream, and let go only once it can no longer call back.
            let held = Unmanaged.passRetained(changes)
            var context = FSEventStreamContext(version: 0, info: held.toOpaque(), retain: nil, release: nil, copyDescription: nil)
            let callback: FSEventStreamCallback = { _, info, count, paths, flags, _ in
                guard let info else { return }
                let changes = Unmanaged<Changes>.fromOpaque(info).takeUnretainedValue()
                let names = Unmanaged<CFArray>.fromOpaque(paths).takeUnretainedValue() as? [String] ?? []
                changes.take(names, (0..<count).map { Int(flags[$0]) })
            }
            let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagWatchRoot | kFSEventStreamCreateFlagNoDefer)
            guard since > 0, let s = FSEventStreamCreate(nil, callback, &context, [base] as CFArray, since, 0.5, flags) else {
                held.release()
                return nil
            }
            FSEventStreamSetDispatchQueue(s, queue)
            guard FSEventStreamStart(s) else {
                FSEventStreamInvalidate(s)
                FSEventStreamRelease(s)
                held.release()
                return nil
            }
            stream = s
        }

        deinit { stop() }

        public func stop() {
            lock.lock()
            let s = stream
            stream = nil
            lock.unlock()
            guard let s else { return }
            let held = Unmanaged.passUnretained(changes)
            // Ended on the queue the events arrive on. When this returns no
            // callback is running and none will start, so what the stream
            // held for them can go.
            let end = {
                FSEventStreamStop(s)
                FSEventStreamInvalidate(s)
                FSEventStreamRelease(s)
                held.release()
            }
            if DispatchQueue.getSpecific(key: Self.onQueue) == true { end() } else { queue.sync(execute: end) }
        }

        /// The folders changed so far, outermost first; nil when the
        /// system can't say for sure, or stopped watching.
        public func flush() -> [String]? {
            lock.lock()
            let s = stream
            lock.unlock()
            guard let s else { return nil }
            FSEventStreamFlushSync(s)
            // The flushed events are delivered on the watcher's queue; this waits for them.
            queue.sync {}
            return changes.found()
        }
    }

    /// Each path once, and none inside another. Each path's folders above
    /// it are looked up, so it takes time by the number of paths and their depth.
    public static func outermost(_ paths: [String]) -> [String] {
        let all = Set(paths)
        return all.filter { p in
            var above = Substring(p)
            while let slash = above.lastIndex(of: "/"), slash > above.startIndex {
                above = above[..<slash]
                if all.contains(String(above)) { return false }
            }
            return true
        }.sorted()
    }

    /// The folders of `map` to read again for `changed`: each changed
    /// folder if the map has it, or else the nearest folder above it that
    /// it has (a folder made or removed since changes its parent).
    public static func toRead(_ changed: [String], in map: Folder) -> [String] {
        let rootPath = map.path
        let prefix = rootPath == "/" ? "/" : rootPath + "/"
        var out: [String] = []
        for p in changed {
            guard p == rootPath || p.hasPrefix(prefix) else { continue }
            // One walk down from the root, as far as the map goes; the path is the part walked.
            var folder = map, end = p.endIndex
            let rest = p[p.index(p.startIndex, offsetBy: min(p.count, prefix.count))...]
            var walked = rest.startIndex
            for name in rest.split(separator: "/", omittingEmptySubsequences: true) {
                guard let child = folder.subfolders.first(where: { $0.name == name }) else { break }
                folder = child
                walked = name.endIndex
            }
            end = walked
            out.append(folder === map ? rootPath : String(p[..<end]))
        }
        return outermost(out)
    }
}
