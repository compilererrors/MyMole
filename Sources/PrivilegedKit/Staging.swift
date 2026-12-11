import Darwin
import Foundation
import StorageCore

/// Where one removal job parks entries before deleting them. Each job gets
/// its own folder inside a root's `.mymole-removing`, only this user may
/// enter it, and an entry's original place is written down before the
/// entry moves. A job only ever deletes what it staged itself: anything an
/// earlier job left behind stays, with its note, for a person to look at.
///
/// Staging happens only in a folder nobody else can change, reached from
/// `/` through folders nobody else can change either: otherwise another
/// user could rename the container or a folder above it, put a link in its
/// place, and send what root moves and deletes somewhere else. The folder,
/// the container and the job's folder are held open, so what was checked
/// is what entries move through.
struct Staging {
    /// One removal at a time in this process: System Clean and system
    /// uninstall share the staging folders.
    static let lock = NSLock()

    static let containerName = ".mymole-removing"
    static let noteSuffix = ".origin"

    let job = UUID().uuidString
    private var folders: [String: Folder] = [:]

    /// A folder entries are staged from, its container and this job's
    /// folder in it, each open.
    private struct Folder {
        let dir: String
        let root: Int32
        let container: Int32
        let job: Int32
    }

    /// This job's folder in `root`, created on first use. Nil when `root`
    /// or a folder above it could be changed by someone else, or the
    /// container isn't a private folder of this user's, so nothing is moved
    /// where others could reach it.
    mutating func folder(in root: String) -> String? {
        if let f = folders[root] { return f.dir }
        guard let rootFD = Self.openUnchangeable(root) else { return nil }
        guard mkdirat(rootFD, Self.containerName, 0o700) == 0 || errno == EEXIST,
              let container = Self.openPrivate(Self.containerName, in: rootFD) else {
            close(rootFD)
            return nil
        }
        guard mkdirat(container, job, 0o700) == 0, let mine = Self.openPrivate(job, in: container) else {
            close(container)
            close(rootFD)
            return nil
        }
        let dir = root + "/" + Self.containerName + "/" + job
        folders[root] = Folder(dir: dir, root: rootFD, container: container, job: mine)
        return dir
    }

    static func isPrivateFolder(_ path: String) -> Bool {
        var st = stat()
        return lstat(path, &st) == 0 && st.st_mode & S_IFMT == S_IFDIR && st.st_uid == geteuid() && st.st_mode & 0o077 == 0
    }

    /// `name` in the open folder `dir`, opened without following a link,
    /// when it's a folder of this user's that no one else may enter.
    static func openPrivate(_ name: String, in dir: Int32) -> Int32? {
        let fd = openat(dir, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFDIR, st.st_uid == geteuid(), st.st_mode & 0o077 == 0 else {
            close(fd)
            return nil
        }
        return fd
    }

    /// The folder at `path`, opened one part at a time from `/` without
    /// following a link, when every folder on the way, `path` included,
    /// is one only root can change. Nil otherwise. The links macOS puts at
    /// the top (/var, /tmp, /etc) are taken as the /private folders they
    /// lead to.
    static func openUnchangeable(_ path: String) -> Int32? {
        guard Trasher.isPlainPath(path) else { return nil }
        let p = Trasher.systemLinks.contains(where: { path == $0 || path.hasPrefix($0 + "/") }) ? "/private" + path : path
        var fd = open("/", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        guard isUnchangeable(fd) else {
            close(fd)
            return nil
        }
        for part in p.split(separator: "/") {
            let next = openat(fd, String(part), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            close(fd)
            guard next >= 0 else { return nil }
            fd = next
            guard isUnchangeable(fd) else {
                close(fd)
                return nil
            }
        }
        return fd
    }

    /// An open folder only root can change: owned by root (or by this
    /// process's user, which is root in the helper) and writable by no one
    /// else, or sticky, where others may add entries but never rename or
    /// remove root's. Group write counts as someone else's even for the
    /// admin group: another administrator is still another user. An access
    /// list that lets anyone add or remove entries rules a folder out.
    static func isUnchangeable(_ fd: Int32) -> Bool {
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFDIR, st.st_uid == 0 || st.st_uid == geteuid() else { return false }
        guard st.st_mode & S_ISVTX != 0 || st.st_mode & 0o022 == 0 else { return false }
        return !accessListAllowsChanges(fd)
    }

    /// Whether the folder's access list lets anyone add, remove or rename
    /// entries in it, or change who may. Unknown counts as yes.
    static func accessListAllowsChanges(_ fd: Int32) -> Bool {
        guard let acl = acl_get_fd_np(fd, ACL_TYPE_EXTENDED) else { return errno != ENOENT }
        defer { acl_free(UnsafeMutableRawPointer(acl)) }
        let changes = [ACL_ADD_FILE, ACL_ADD_SUBDIRECTORY, ACL_DELETE_CHILD, ACL_DELETE, ACL_WRITE_SECURITY, ACL_CHANGE_OWNER]
        var entry: acl_entry_t?
        var which = ACL_FIRST_ENTRY.rawValue
        while acl_get_entry(acl, which, &entry) == 0 {
            which = ACL_NEXT_ENTRY.rawValue
            var tag = ACL_UNDEFINED_TAG
            var permissions: acl_permset_t?
            guard acl_get_tag_type(entry, &tag) == 0, acl_get_permset(entry, &permissions) == 0 else { return true }
            if tag == ACL_EXTENDED_ALLOW, changes.contains(where: { acl_get_perm_np(permissions, $0) != 0 }) { return true }
        }
        return false
    }

    /// Moves `path` into `dir` after noting where it came from. Both moves
    /// go through the folders `folder(in:)` opened.
    func stage(_ path: String, in dir: String) -> Result<String, StagingError> {
        let parent = (path as NSString).deletingLastPathComponent
        let entry = (path as NSString).lastPathComponent
        guard let f = folders[parent], f.dir == dir else { return .failure(.message(String(localized: "No safe place to remove it from.", bundle: ToolLanguage.bundle))) }
        let name = UUID().uuidString
        let fd = openat(f.job, name + Self.noteSuffix, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        let note = Array(path.utf8)
        let written = fd >= 0 ? note.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) } : -1
        if fd >= 0 { close(fd) }
        guard written == note.count else {
            if fd >= 0 { unlinkat(f.job, name + Self.noteSuffix, 0) }
            return .failure(.message(String(localized: "Its removal couldn't be recorded, so it wasn't moved.", bundle: ToolLanguage.bundle)))
        }
        guard renameatx_np(f.root, entry, f.job, name, UInt32(RENAME_EXCL)) == 0 else {
            let why = String(cString: strerror(errno))
            unlinkat(f.job, name + Self.noteSuffix, 0)
            return .failure(.message(why))
        }
        return .success(dir + "/" + name)
    }

    /// This job's open folder that `staged` was moved into.
    private func holding(_ staged: String) -> Folder? {
        let dir = (staged as NSString).deletingLastPathComponent
        return folders.values.first { $0.dir == dir }
    }

    /// The entry is gone; its note goes too.
    func done(_ staged: String) {
        guard let f = holding(staged) else { return }
        unlinkat(f.job, (staged as NSString).lastPathComponent + Self.noteSuffix, 0)
    }

    /// After a removal stopped part-way: what's left goes back where it
    /// came from, unless something new is there already, which is never
    /// overwritten. Returns where the remainder is now.
    func putBack(_ staged: String, to original: String) -> String {
        guard let f = holding(staged), let from = folders[(original as NSString).deletingLastPathComponent], from.root == f.root
        else { return staged }
        if renameatx_np(f.job, (staged as NSString).lastPathComponent, f.root, (original as NSString).lastPathComponent, UInt32(RENAME_EXCL)) == 0 {
            done(staged)
            return original
        }
        return staged
    }

    /// Removes this job's folders that ended up empty. A folder still
    /// holding something (a remainder and its note) stays.
    mutating func finish() {
        for f in folders.values {
            unlinkat(f.container, job, AT_REMOVEDIR)
            unlinkat(f.root, Self.containerName, AT_REMOVEDIR)
            close(f.job)
            close(f.container)
            close(f.root)
        }
        folders = [:]
    }
}

extension Staging {
    /// Takes away files the tool made for itself in a folder of its own,
    /// and then the folders, innermost first, if nothing else is in them:
    /// each path as given, never what a path might hold.
    static func removeOwn(files: [String], emptyFolders: [String]) {
        files.forEach { unlink($0) }
        emptyFolders.forEach { rmdir($0) }
    }
}

enum StagingError: Error {
    case message(String)

    var text: String {
        switch self {
        case .message(let s): s
        }
    }
}

/// Runs one staged, permanent removal of `path`: moved aside first, checked
/// again where it landed, deleted there. On a partial failure the remainder
/// is put back, or its place is reported so it can be found.
func removeStaged(
    _ path: String, staging: inout Staging, recheck: (String) -> Bool, size: (String) -> Int64,
    beforeDelete: (String) -> Void = { _ in }, report: inout RemovalReport
) {
    let parent = (path as NSString).deletingLastPathComponent
    guard let dir = staging.folder(in: parent) else {
        report.failed[path] = String(localized: "No safe place to remove it from.", bundle: ToolLanguage.bundle)
        return
    }
    let staged: String
    switch staging.stage(path, in: dir) {
    case .success(let s): staged = s
    case .failure(let e):
        report.failed[path] = e.text
        return
    }
    // What was moved is what gets checked and removed.
    guard recheck(staged) else {
        if staging.putBack(staged, to: path) == path {
            report.refused.append(path)
        } else {
            report.failed[path] = String(localized: "It changed while being removed and is kept at \(staged).", bundle: ToolLanguage.bundle)
        }
        return
    }
    beforeDelete(staged)
    let bytes = size(staged)
    if SecureRemove.removeTree(staged) {
        staging.done(staged)
        report.removed.append(path)
        report.bytes += bytes
    } else {
        let left = staging.putBack(staged, to: path)
        report.failed[path] = left == path
            ? String(localized: "Part of it couldn't be removed; what was left is back in place.", bundle: ToolLanguage.bundle)
            : String(localized: "Part of it couldn't be removed; what was left is kept at \(left).", bundle: ToolLanguage.bundle)
    }
}
