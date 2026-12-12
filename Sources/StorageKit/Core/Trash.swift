import Darwin
import Foundation

/// Where an item went, so it can be put back.
public struct TrashRecord: Sendable, Hashable, Codable {
    public let original: URL
    public let trashed: URL
    /// It was locked in Finder and unlocked to move; Undo locks it again.
    /// Nil in records saved before this was kept.
    public var locked: Bool?
    /// Finder's Date Added before the move, in nanoseconds since 1970, which
    /// Undo puts back. Nil when the disk doesn't keep it, and in older records.
    public var added: Int64?
    /// The entry that was moved. Older receipts can lack its identity.
    public var trashedIdentity: Trasher.Identity?

    public init(original: URL, trashed: URL, locked: Bool? = nil, added: Int64? = nil, trashedIdentity: Trasher.Identity? = nil) {
        self.original = original
        self.trashed = trashed
        self.locked = locked
        self.added = added
        self.trashedIdentity = trashedIdentity
    }
}

/// The checks every move to the Trash passes, whichever flow asks. Beyond
/// the protected places every move refuses, a flow brings its own rule, run
/// again right before the move, and the user's protections (keep lists,
/// project rules), read at that moment; a list that can't be read stops
/// the whole move.
public struct TrashGate: Sendable {
    /// Whether `path` still meets the flow's rule.
    public var still: @Sendable (String) -> Bool
    /// Reads the user's protections and returns what they keep. Kept items
    /// cover what's inside them and the folders holding them.
    public var protections: @Sendable () throws -> @Sendable (String) -> Bool

    /// The protections are always given, so a flow that moves things can't
    /// leave out the user's keep lists by omission; one that has none to
    /// apply says so with `keepsNothing`.
    public init(
        still: @escaping @Sendable (String) -> Bool,
        protections: @escaping @Sendable () throws -> @Sendable (String) -> Bool
    ) {
        self.still = still
        self.protections = protections
    }

    /// For a flow the user's keep lists don't apply to, such as one only
    /// tests use.
    public static let keepsNothing: @Sendable () throws -> @Sendable (String) -> Bool = { { _ in false } }
}

/// Where moved items go: the system Trash in the app, and a folder of their
/// own in tests, so a test never touches the user's Trash. Putting items back
/// works the same for both (`Trasher.restore`).
public struct TrashBackend: Sendable {
    /// Moves one item; returns where it went, or why it didn't.
    public var moveOne: @Sendable (String) -> (trashed: URL?, error: String?)

    public init(moveOne: @escaping @Sendable (String) -> (trashed: URL?, error: String?)) {
        self.moveOne = moveOne
    }

    public static let system = TrashBackend { path in
        #if SMOKE
        return (nil, "System Trash is disabled in synthetic test builds.")
        #else
        switch SystemTrash.live.move(URL(fileURLWithPath: path)) {
        case .success(let trashed): return (trashed, nil)
        case .failure(let failure): return (nil, failure.reason)
        }
        #endif
    }

    /// The coordinator supplies a checked URL, retaining any Powerbox grant.
    /// This backend uses ordinary permissions and never deletes permanently.
    public static func systemOutcome(for source: URL, area: ErrorCode.Area, trash: SystemTrash = .live) -> TrashOutcome {
        #if SMOKE
        return TrashOutcome(moved: [], failed: [(source.path, "System Trash is disabled in synthetic test builds.")])
        #else
        let added = DateAdded.read(source.path)
        let identity = Trasher.identity(of: source.path)
        switch trash.move(source) {
        case .success(let trashed):
            let movedIdentity = Trasher.identity(of: trashed.path) ?? identity
            return TrashOutcome(moved: [TrashRecord(original: source, trashed: trashed, added: added, trashedIdentity: movedIdentity)], failed: [])
        case .failure(let failure):
            return TrashOutcome(moved: [], failed: [(source.path, failure.reason)],
                                failureInfo: failure.error.map { [source.path: .init($0, area: area)] } ?? [:])
        }
        #endif
    }

    /// Moves items into `dir`, which must be on the same volume, each under
    /// a name of its own.
    /// Where the app's moves go: the Trash. The UI smoke test's own build
    /// can point it at a folder of the run, since the real Trash is closed
    /// to that copy.
    public static var live: TrashBackend {
        #if SMOKE
        guard let scope = try? SyntheticRun.current() else { return TrashBackend { _ in (nil, "Synthetic run ownership is missing or invalid.") } }
        return .synthetic(scope)
        #else
        return .system
        #endif
    }

    #if DEBUG || SMOKE
    public static func synthetic(_ scope: SyntheticRun) -> TrashBackend {
        TrashBackend { path in
            do {
                return try scope.moving(path) { source, name, destination, target in
                    guard renameatx_np(source, name, destination, target, UInt32(RENAME_EXCL)) == 0 else {
                        return (nil, String(cString: strerror(errno)))
                    }
                    return (URL(fileURLWithPath: scope.trash + "/" + target), nil)
                }
            } catch { return (nil, "Outside the verified synthetic scope, or the scope changed.") }
        }
    }
    #endif

    public static func folder(_ dir: String) -> TrashBackend {
        TrashBackend { path in
            let to = dir + "/" + UUID().uuidString + "-" + (path as NSString).lastPathComponent
            guard renamex_np(path, to, UInt32(RENAME_EXCL)) == 0 else { return (nil, String(cString: strerror(errno))) }
            return (URL(fileURLWithPath: to), nil)
        }
    }
}

/// The system's Trash as a move uses it: `FileManager.trashItem`, which
/// puts an item in its own disk's Trash or fails, and whether the disk is
/// local. A disk without a Trash (a network share, some removable disks)
/// keeps the item where it is; nothing is ever deleted in its place.
public struct SystemTrash: Sendable {
    public struct Failure: Error, Sendable {
        public let reason: String
        public let error: (any Error)?
    }

    public var trashItem: @Sendable (URL) throws -> URL?
    /// nil when the disk doesn't say.
    public var isLocal: @Sendable (URL) -> Bool?

    public init(trashItem: @escaping @Sendable (URL) throws -> URL?, isLocal: @escaping @Sendable (URL) -> Bool?) {
        self.trashItem = trashItem
        self.isLocal = isLocal
    }

    public static let live = SystemTrash(
        trashItem: { url in
            var result: NSURL?
            try FileManager.default.trashItem(at: url, resultingItemURL: &result)
            return result as URL?
        },
        isLocal: { url in
            (try? url.deletingLastPathComponent().resourceValues(forKeys: [.volumeIsLocalKey]))?.volumeIsLocal
        })

    public static let noTrash = String(localized: "This location has no Trash; MyMole doesn't delete permanently.")

    /// One move, tried once: a failure is reported, never retried another way.
    public func move(_ url: URL) -> Result<URL, Failure> {
        do {
            guard let trashed = try trashItem(url) else {
                return .failure(Failure(reason: String(localized: "The Trash didn't say where it went."), error: nil))
            }
            return .success(trashed)
        } catch {
            let ns = error as NSError
            let unsupported = ns.domain == NSCocoaErrorDomain && ns.code == NSFeatureUnsupportedError
            return .failure(Failure(reason: unsupported || isLocal(url) == false ? Self.noTrash : error.localizedDescription, error: error))
        }
    }
}

public struct TrashOutcome: Sendable {
    public struct FailureInfo: Sendable, Equatable {
        public let code: ErrorCode
        public let permissionDenied: Bool

        public init(_ error: any Error, area: ErrorCode.Area) {
            code = ErrorCode(area, error)
            var current: NSError? = error as NSError
            var denied = false
            for _ in 0..<8 {
                guard let error = current else { break }
                if error.domain == NSCocoaErrorDomain {
                    denied = denied || error.code == NSFileWriteNoPermissionError || error.code == NSFileReadNoPermissionError
                } else if error.domain == NSPOSIXErrorDomain {
                    denied = denied || error.code == Int(EACCES) || error.code == Int(EPERM)
                } else if error.domain == NSOSStatusErrorDomain {
                    // permErr and afpAccessDenied can be returned by native
                    // recycling without a wrapping Cocoa/POSIX error.
                    denied = denied || error.code == -54 || error.code == -5000
                }
                current = error.userInfo[NSUnderlyingErrorKey] as? NSError
            }
            permissionDenied = denied
        }
    }

    public let moved: [TrashRecord]
    public let failed: [(path: String, reason: String)]
    /// Optional platform diagnostics, restricted to entries that actually failed.
    public let failureInfo: [String: FailureInfo]

    public init(moved: [TrashRecord], failed: [(path: String, reason: String)], failureInfo: [String: FailureInfo] = [:]) {
        self.moved = moved
        self.failed = failed
        guard !failureInfo.isEmpty else {
            self.failureInfo = [:]
            return
        }
        let failedPaths = Set(failed.map(\.path))
        let movedPaths = Set(moved.map(\.original.path))
        self.failureInfo = failureInfo.filter { failedPaths.contains($0.key) && !movedPaths.contains($0.key) }
    }
}

/// Moves items to the Trash (never deletes outright) and can undo it.
public enum Trasher {
    /// Swaps what two names on one volume hold, in one step: neither name is
    /// ever missing. Sharing storage puts a clone in a copy's place this way.
    /// Returns 0, or the error number.
    package static func swapNames(_ a: String, _ b: String) -> Int32 {
        renamex_np(a, b, UInt32(RENAME_SWAP)) == 0 ? 0 : errno
    }

    /// Renames only if nothing has the new name yet.
    package static func renameIfFree(_ from: String, to: String) -> Bool {
        renamex_np(from, to, UInt32(RENAME_EXCL)) == 0
    }

    /// A full path with no empty, "." or ".." parts, written exactly as
    /// it's checked. Unlike `standardizingPath`, which drops a leading
    /// "/private" and so changes paths under /private/var, nothing is
    /// rewritten: a path is plain or it's refused.
    public static func isPlainPath(_ path: String) -> Bool {
        // POSIX stops at NUL; the checked string must name the same item.
        guard path.hasPrefix("/"), !path.utf8.contains(0) else { return false }
        if path == "/" { return true }
        return path.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
            .allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }

    /// `path` with empty, "." and ".." parts worked out on the text alone:
    /// no link is followed and no "/private" dropped.
    public static func lexical(_ path: String) -> String {
        var parts: [Substring] = []
        for part in path.split(separator: "/") {
            switch part {
            case ".": continue
            case "..": _ = parts.popLast()
            default: parts.append(part)
            }
        }
        return "/" + parts.joined(separator: "/")
    }

    private static let volumeFolders: Set<Substring> = [
        "Backups.backupdb", ".MobileBackups", ".timemachine", "com.apple.TimeMachine.localsnapshots",
        ".Spotlight-V100", ".fseventsd", ".DocumentRevisions-V100", ".Trashes",
    ]
    private static let fixedLocations: Set<String> = [
        "/", "/System", "/Library", "/Applications", "/Users", "/private", "/usr", "/bin", "/sbin",
        "/opt", "/Volumes", "/Users/Shared",
    ]
    private static let homeLocations: Set<Substring> = [
        "/Library", "/Desktop", "/Documents", "/Downloads", "/Pictures", "/Movies", "/Music",
        "/Library/Mobile Documents", "/Library/CloudStorage",
    ]

    /// Paths that are never touched, however they were selected: the
    /// volume, system locations, the home folder and its top-level folders,
    /// anywhere inside keychains, SSH and GPG keys, the privacy database
    /// and Time Machine backups, and any folder holding one of those; the
    /// folders every disk keeps for the system (Spotlight, file events,
    /// versions, its Trash) and other users' home folders.
    public static func isProtected(_ path: String, home: String = Home.path) -> Bool {
        protectedLocation(lexical(path), home: home)
    }

    private static func protectedLocation(_ p: String, home: String) -> Bool {
        if fixedLocations.contains(p) || p == home { return true }
        let inHome = p.hasPrefix(home + "/")
        if inHome && homeLocations.contains(p.dropFirst(home.count)) { return true }
        let sealed = [
            home + "/Library/Keychains", home + "/.ssh", home + "/.gnupg",
            home + "/Library/Application Support/com.apple.TCC", "/Library/Keychains",
        ]
        // Sealed itself, inside, or holding one: moving a parent folder
        // would take the sealed one with it.
        if sealed.contains(where: { p == $0 || p.hasPrefix($0 + "/") || $0.hasPrefix(p + "/") }) { return true }
        let parts = p.split(separator: "/")
        if parts.contains(where: { volumeFolders.contains($0) || $0.hasSuffix(".backupbundle") }) { return true }
        // Someone else's home folder: only theirs to clean.
        if parts.count >= 2, parts[0] == "Users", parts[1] != "Shared", !inHome, "/Users/" + parts[1] != home {
            return true
        }
        // Nothing under the read-only system volume.
        return p.hasPrefix("/System/") || p.hasPrefix("/usr/") || p.hasPrefix("/bin/") || p.hasPrefix("/sbin/")
    }

    /// `path` with every folder above it resolved and the item itself left
    /// as it is, since a link is moved, not what it points to. Nil when a
    /// folder on the way doesn't resolve.
    public static func resolvingParent(_ path: String) -> String? {
        resolvedEntry(lexical(path))
    }

    private static func resolvedEntry(_ p: String) -> String? {
        guard let parent = realPath((p as NSString).deletingLastPathComponent) else { return nil }
        // On a disk that ignores case, "library" names Library: the name as
        // the disk keeps it is the one checked.
        let written = (p as NSString).lastPathComponent
        // A disk's root answers with the disk's name, which can differ from
        // the folder it's mounted on; only a difference of case is taken.
        let stored = storedName(parent == "/" ? "/" + written : parent + "/" + written)
        let name = stored.flatMap { $0 == written || $0.caseInsensitiveCompare(written) == .orderedSame ? $0 : nil } ?? written
        return parent == "/" ? "/" + name : parent + "/" + name
    }

    /// The item's name as its folder keeps it, without following a link;
    /// nil when there's nothing there.
    static func storedName(_ path: String) -> String? {
        var request = attrlist()
        request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        request.commonattr = attrgroup_t(ATTR_CMN_NAME)
        var buffer = [UInt8](repeating: 0, count: 4 + MemoryLayout<attrreference_t>.size + Int(NAME_MAX) * 3 + 1)
        let ok = buffer.withUnsafeMutableBytes { raw in
            getattrlist(path, &request, raw.baseAddress, raw.count, UInt32(FSOPT_NOFOLLOW)) == 0
        }
        guard ok else { return nil }
        return buffer.withUnsafeBytes { raw -> String? in
            let ref = raw.loadUnaligned(fromByteOffset: 4, as: attrreference_t.self)
            let start = 4 + Int(ref.attr_dataoffset)
            guard ref.attr_length > 1, start + Int(ref.attr_length) <= raw.count else { return nil }
            let bytes = raw[start..<(start + Int(ref.attr_length) - 1)]
            let name = String(decoding: bytes, as: UTF8.self)
            return name.isEmpty || name.contains("/") ? nil : name
        }
    }

    /// Whether `path` is `base` or lies under it with no link on the way, so
    /// a folder swapped for a link can't lead a move somewhere else. For
    /// `base` itself, the folders holding it must be free of links too.
    /// With `/` as the base, no folder on the whole way may be a link.
    public static func noLinksBetween(_ base: String, and path: String) -> Bool {
        if path == base {
            guard let dir = openFolder((base as NSString).deletingLastPathComponent, creating: false) else { return false }
            close(dir)
            return true
        }
        guard path.hasPrefix(base == "/" ? "/" : base + "/"), let real = resolvingParent(path), let realBase = realPath(base) else { return false }
        return real == realBase + path.dropFirst(base.count)
    }

    package static func realPath(_ path: String) -> String? {
        guard let r = realpath(path, nil) else { return nil }
        defer { free(r) }
        return String(cString: r)
    }

    /// Protected as written, or once the folders above it are resolved:
    /// a link can only take a path out of reach, never into it.
    package static func isProtectedResolved(_ path: String, home: String = Home.path) -> Bool {
        let p = lexical(path)
        return protectedLocation(p, home: home) || permittedResolution(p, home: home) == nil
    }

    /// The caller has checked the written path. Resolve again for each item
    /// and each phase, sharing this one answer with the Keep check.
    private static func permittedResolution(_ path: String, home: String) -> String? {
        guard let real = resolvedEntry(path) else { return nil }
        let actualHome = realPath(home) ?? home
        if (real != path || actualHome != home) && protectedLocation(real, home: actualHome) { return nil }
        return volumeRefuses(real) ? nil : real
    }

    static func locationRefusal(_ path: String, keeps: (String) -> Bool) -> Refusal? {
        guard !protectedLocation(path, home: Home.path),
              let real = permittedResolution(path, home: Home.path) else { return .protectedLocation }
        return keeps(path) || (real != path && keeps(real)) ? .kept : nil
    }

    /// The disk holding `real` (folders above it resolved) can't take the
    /// move: it's the disk's own root, or the disk is read-only, as a
    /// mounted disk image, a snapshot or a backup is. A link is judged by
    /// the folder holding it, never by where it points.
    static func volumeRefuses(_ real: String) -> Bool {
        func mount(_ path: String) -> (on: String, flags: UInt32)? {
            var fs = statfs()
            guard statfs(path, &fs) == 0 else { return nil }
            let on = withUnsafeBytes(of: fs.f_mntonname) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
            return (on, fs.f_flags)
        }
        var st = stat()
        if lstat(real, &st) == 0, st.st_mode & S_IFMT == S_IFDIR, let own = mount(real), own.on == real { return true }
        guard let holder = mount((real as NSString).deletingLastPathComponent) else { return true }
        return holder.flags & UInt32(MNT_RDONLY) != 0 || holder.flags & UInt32(MNT_SNAPSHOT) != 0
    }

    /// `paths` without any that sit inside another one in the list. Moving
    /// a child and then its parent would make undo recreate the parent's
    /// folder before the parent itself comes back, so that restore fails.
    public static func outermost(_ paths: some Collection<String>) -> [String] {
        let all = Set(paths)
        return all.filter { p in
            var cur = (p as NSString).deletingLastPathComponent
            while cur.count > 1 {
                if all.contains(cur) { return false }
                cur = (cur as NSString).deletingLastPathComponent
            }
            return true
        }
        .sorted()
    }

    /// The paths the gate lets through, and why each of the others stays.
    /// Protections that can't be read stop everything.
    public static func clear(_ paths: [String], through gate: TrashGate) -> (allowed: [String], refused: [(path: String, reason: Refusal)]) {
        var allowed: [String] = []
        var refused: [(path: String, reason: Refusal)] = []
        checkPaths(paths, through: gate, stop: { false }) { i, check in
            switch check {
            case .allowed: allowed.append(paths[i])
            case .refused(let why): refused.append((paths[i], why))
            }
        }
        return (allowed, refused)
    }

    enum PathCheck {
        case allowed(Identity, parent: Identity)
        case refused(Refusal)
    }

    /// Keep each decision tied to its input position, including repeated
    /// paths. Capture both identities before the flow's potentially slow check.
    static func checkPaths(_ paths: [String], through gate: TrashGate, stop: () -> Bool, checked: (Int, PathCheck) -> Void) {
        guard !stop() else { return }
        let keeps: @Sendable (String) -> Bool
        do {
            keeps = try gate.protections()
        } catch {
            for i in paths.indices { checked(i, .refused(.protectionsUnreadable)) }
            return
        }
        let home = Home.path
        for (i, path) in paths.enumerated() {
            if stop() { return }
            guard isPlainPath(path) else { checked(i, .refused(.notPlainPath)); continue }
            guard !protectedLocation(path, home: home) else { checked(i, .refused(.protectedLocation)); continue }
            guard let item = identity(of: path) else { checked(i, .refused(.gone)); continue }
            guard let parent = identity(of: (path as NSString).deletingLastPathComponent), parent.type == S_IFDIR else {
                checked(i, .refused(.changed))
                continue
            }
            guard let real = permittedResolution(path, home: home) else { checked(i, .refused(.protectedLocation)); continue }
            if keeps(path) || (real != path && keeps(real)) {
                checked(i, .refused(.kept))
            } else if !gate.still(path) {
                checked(i, .refused(.changed))
            } else {
                checked(i, .allowed(item, parent: parent))
            }
        }
    }

    /// Moves what the gate lets through to the Trash. Every flow moves
    /// through here or through a `TrashJob`, which does the same as one step
    /// of a job, so none can skip a check. The whole batch is cleared first
    /// and planned (`Trasher.plan`), and each item is checked again right
    /// before it moves (`Trasher.run`).
    public static func moveToTrash(_ paths: [String], through gate: TrashGate, backend: TrashBackend = .system) -> TrashOutcome {
        var plan = plan(paths, through: gate)
        run(&plan, through: gate, backend: backend)
        return plan.outcome
    }

    /// Protections that also hold for `path` with the folders above it
    /// resolved: a kept item reached through a link to a folder above it
    /// is the same item, and so is a folder holding it.
    static func resolving(_ keeps: @escaping @Sendable (String) -> Bool) -> @Sendable (String) -> Bool {
        { path in keeps(path) || resolvingParent(path).map { $0 != path && keeps($0) } == true }
    }

    /// Why a path stays out of a move. Callers match on the case and show
    /// its `text`.
    public enum Refusal: Sendable, Equatable {
        case notPlainPath, protectedLocation, gone, kept, changed
        /// The user's protections didn't load, so nothing moves.
        case protectionsUnreadable

        public var text: String {
            switch self {
            case .notPlainPath: String(localized: "Not a plain full path")
            case .protectedLocation: String(localized: "Protected location")
            case .gone: String(localized: "No longer there")
            case .kept: String(localized: "Kept")
            case .changed: String(localized: "Changed since it was checked")
            case .protectionsUnreadable: String(localized: "Your protections couldn't be read, so nothing was moved.")
            }
        }
    }

    /// Why a move that failed without a reason of its own failed.
    public static var notMoved: String { String(localized: "Not moved") }

    /// The entry at `path` as the file system names it: kind, volume and
    /// file number. Nil when there's nothing there.
    public struct Identity: Hashable, Sendable, Codable {
        public let type: mode_t
        public let device: dev_t
        public let inode: ino_t

        public init(type: mode_t, device: dev_t, inode: ino_t) {
            self.type = type; self.device = device; self.inode = inode
        }
    }

    public static func identity(of path: String) -> Identity? {
        entryIdentity(path, in: AT_FDCWD)
    }

    private static func entryIdentity(_ name: String, in directory: Int32) -> Identity? {
        var st = stat()
        guard fstatat(directory, name, &st, AT_SYMLINK_NOFOLLOW) == 0 else { return nil }
        return Identity(type: st.st_mode & S_IFMT, device: st.st_dev, inode: st.st_ino)
    }

    static func move(_ paths: [String], backend: TrashBackend = .system) -> TrashOutcome {
        var moved: [TrashRecord] = []
        var failed: [(String, String)] = []
        for path in paths {
            if isProtectedResolved(path) {
                failed.append((path, Refusal.protectedLocation.text))
                continue
            }
            let locked = Locks.isLocked(path)
            let added = DateAdded.read(path)
            let originalIdentity = identity(of: path)
            let r = backend.moveOne(path)
            if let to = r.trashed {
                // A lock cleared for the move is said, so Undo puts it back.
                moved.append(TrashRecord(original: URL(fileURLWithPath: path), trashed: to,
                                         locked: locked && !Locks.isLocked(to.path) ? true : nil, added: added,
                                         trashedIdentity: identity(of: to.path) ?? originalIdentity))
            } else {
                failed.append((path, r.error ?? notMoved))
            }
        }
        return TrashOutcome(moved: moved, failed: failed)
    }

    /// Puts trashed items back where they were. Returns those that couldn't
    /// be restored, so they can be tried again: an emptied Trash, something
    /// new in the old spot (never overwritten), a protected place, or a
    /// folder on the way that's now a link, which would lead elsewhere.
    public static func restore(_ records: [TrashRecord]) -> [TrashRecord] {
        // Last moved, first back: the reverse of how they left.
        records.reversed().filter { !restore($0) }
    }

    static func restore(_ r: TrashRecord) -> Bool {
        let original = r.original.path
        let trashed = r.trashed.path
        guard r.original.isFileURL, r.trashed.isFileURL, isPlainPath(original), !isProtected(original),
              isPlainPath(trashed), let sourceDir = openFolder((trashed as NSString).deletingLastPathComponent, creating: false)
        else { return false }
        defer { close(sourceDir) }
        let source = (trashed as NSString).lastPathComponent
        guard let found = entryIdentity(source, in: sourceDir), found == (r.trashedIdentity ?? found) else { return false }
        let name = (original as NSString).lastPathComponent
        guard let dir = openFolder((original as NSString).deletingLastPathComponent, creating: true) else { return false }
        defer { close(dir) }
        guard entryIdentity(source, in: sourceDir) == found else { return false }
        var back = renameatx_np(sourceDir, source, dir, name, UInt32(RENAME_EXCL)) == 0
        // exFAT has no exclusive rename.
        if !back, errno == ENOTSUP || errno == EINVAL { back = renameClaimingName(source, from: sourceDir, into: dir, name) }
        guard back else { return false }
        // Before the lock, which would refuse it.
        if let added = r.added { DateAdded.set(added, on: name, in: dir) }
        if r.locked == true {
            // Opened in the folder already open, never through a link.
            let fd = openat(dir, name, O_RDONLY | O_SYMLINK | O_CLOEXEC)
            if fd >= 0 {
                var st = stat()
                if fstat(fd, &st) == 0 { _ = fchflags(fd, st.st_flags | UInt32(UF_IMMUTABLE)) }
                close(fd)
            }
        }
        return true
    }

    /// Moves `source` to `name` in `dir` on a disk without exclusive
    /// renames: the name is claimed first with an empty placeholder of the
    /// same kind, which only this move replaces, so nothing that appears
    /// there meanwhile is overwritten. The placeholder goes if the move fails.
    static func renameClaimingName(_ source: String, from sourceDir: Int32 = AT_FDCWD, into dir: Int32, _ name: String) -> Bool {
        var st = stat()
        guard fstatat(sourceDir, source, &st, AT_SYMLINK_NOFOLLOW) == 0 else { return false }
        let isFolder = st.st_mode & S_IFMT == S_IFDIR
        if isFolder {
            guard mkdirat(dir, name, 0o700) == 0 else { return false }
        } else {
            let fd = openat(dir, name, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { return false }
            close(fd)
        }
        if renameat(sourceDir, source, dir, name) == 0 { return true }
        _ = unlinkat(dir, name, isFolder ? AT_REMOVEDIR : 0)
        return false
    }

    /// The links macOS itself puts at the top: /var, /tmp and /etc lead
    /// into /private. Any other link on the way is refused.
    package static let systemLinks = ["/var", "/tmp", "/etc"]

    /// Opens the folder at `path` one part at a time, never following a
    /// link, and creates missing parts when asked. Nil when a part is a link,
    /// isn't a folder or can't be opened.
    ///
    /// A path in the home folder is walked from the home folder itself,
    /// which must not be a link: the folders above it belong to root, and
    /// the App Sandbox lets the App Store edition open the home folder the
    /// user granted but not /Users.
    package static func openFolder(_ path: String, creating: Bool, home: String = Home.path) -> Int32? {
        guard isPlainPath(path) else { return nil }
        let p = systemLinks.contains(where: { path == $0 || path.hasPrefix($0 + "/") }) ? "/private" + path : path
        let anchor = home != "/" && isPlainPath(home) && (p == home || p.hasPrefix(home + "/")) ? home : "/"
        var fd = open(anchor, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        for part in p.dropFirst(anchor == "/" ? 0 : anchor.count).split(separator: "/") {
            let name = String(part)
            var next = openat(fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            if next < 0, errno == ENOENT, creating {
                if mkdirat(fd, name, 0o755) != 0 && errno != EEXIST {
                    close(fd)
                    return nil
                }
                next = openat(fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            }
            close(fd)
            guard next >= 0 else { return nil }
            fd = next
        }
        return fd
    }
}
