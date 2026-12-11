import Foundation

/// Folders and disks the user chose in a folder panel for a pane to search
/// (Duplicates, Installers, App Copies), kept open across launches. In the
/// App Sandbox a folder outside the home folder can only be read when chosen
/// there, so each is kept as a security-scoped bookmark, renewed when macOS
/// says it's stale, and closed when no pane uses it any more. Outside the
/// sandbox nothing needs keeping.
@MainActor
final class ChosenFolders {
    /// The panes that keep chosen folders open. One folder can be searched by
    /// several; it stays open while any of them still uses it.
    enum Owner: Hashable, CaseIterable, Sendable {
        case installers, duplicates, appCopies

        /// The pane's own saved list of the folders it searches, which says
        /// at launch who uses a saved folder. App Copies keeps no list: its
        /// folders last only while its sheet is open.
        @MainActor var savedListKey: String? {
            switch self {
            case .installers: InstallersModel.extraKey
            case .duplicates: DuplicatesModel.extraRootsKey
            case .appCopies: nil
            }
        }
    }

    static let shared = ChosenFolders()

    private let key = "access.chosenFolders"
    private let defaults: UserDefaults
    private let sandboxed: Bool
    private let bookmarks: FolderAccess.Bookmarks
    private var opened: [String: URL] = [:]
    private var owners: [String: Set<Owner>] = [:]
    private var restoring: Task<Void, Never>?

    init(defaults: UserDefaults = .standard, sandboxed: Bool = Edition.current.isSandboxed, bookmarks: FolderAccess.Bookmarks? = nil) {
        self.defaults = defaults
        self.sandboxed = sandboxed
        self.bookmarks = bookmarks ?? .live
    }

    private var saved: [String: Data] {
        get { (defaults.dictionary(forKey: key) as? [String: Data]) ?? [:] }
        set { defaults.set(newValue, forKey: key) }
    }

    /// The folders kept open now.
    var paths: [String] { opened.keys.sorted() }

    /// The panes whose saved lists name `path`.
    private func listedOwners(of path: String) -> Set<Owner> {
        Set(Owner.allCases.filter { owner in
            owner.savedListKey.map { defaults.stringArray(forKey: $0)?.contains(path) ?? false } ?? false
        })
    }

    /// Opens every kept folder again, once per launch. The bookmarks are
    /// resolved off the main actor, so a slow disk or share never holds the
    /// window; scans that read these folders wait for the returned task.
    /// One on a disk or share that isn't mounted keeps its bookmark for the
    /// next launch; one that's invalid, or that no pane lists any more, is
    /// dropped, so a pane never takes it for readable.
    @discardableResult
    func restore() -> Task<Void, Never> {
        if let restoring { return restoring }
        let job = Task { [weak self] in
            guard let self else { return }
            await reopen()
        }
        restoring = job
        return job
    }

    private func reopen() async {
        guard sandboxed else { return }
        let pending = saved
        guard !pending.isEmpty else { return }
        let resolve = bookmarks.resolveSaved
        let results = await Task.detached(priority: .userInitiated) {
            pending.map { path, data in (path, data, resolve(data, path)) }
        }.value
        var kept = saved
        for (path, data, result) in results {
            let users = listedOwners(of: path)
            // Kept again or released while this ran: that choice stands.
            if opened[path] != nil { owners[path, default: []].formUnion(users) }
            guard kept[path] == data, opened[path] == nil else { continue }
            guard !users.isEmpty else {
                kept[path] = nil
                continue
            }
            switch result {
            case .volumeAbsent:
                owners[path] = users
            case .invalid:
                kept[path] = nil
            case let .found(url, stale):
                guard url.standardizedFileURL.path == path, bookmarks.startAccessing(url) else {
                    kept[path] = nil
                    continue
                }
                opened[path] = url
                owners[path] = users
                if stale, let fresh = try? bookmarks.make(url) { kept[path] = fresh }
            }
        }
        saved = kept
    }

    /// Keeps `url`, chosen in a folder panel, open for `owner` from now on.
    /// A folder already open gains the owner and isn't opened twice. False
    /// when it can't be kept.
    @discardableResult
    func keep(_ url: URL, for owner: Owner) -> Bool {
        guard sandboxed else { return true }
        let path = url.standardizedFileURL.path
        if opened[path] != nil {
            owners[path, default: []].insert(owner)
            return true
        }
        // The panel's choice is readable now; the bookmark, opened again,
        // is what makes it readable after the next launch.
        guard let data = try? bookmarks.make(url), let (scoped, _) = bookmarks.resolve(data), bookmarks.startAccessing(scoped) else {
            return false
        }
        opened[path] = scoped
        owners[path, default: []].insert(owner)
        var s = saved
        s[path] = data
        saved = s
        return true
    }

    /// Stops keeping `path` open for `owner`; it's closed and forgotten once
    /// no pane uses it. Before the launch's restore has said who uses it,
    /// the panes' saved lists do.
    func release(_ path: String, for owner: Owner) {
        var users = owners[path] ?? listedOwners(of: path)
        users.remove(owner)
        guard users.isEmpty else {
            owners[path] = users
            return
        }
        owners[path] = nil
        if let url = opened.removeValue(forKey: path) { bookmarks.stopAccessing(url) }
        var s = saved
        s[path] = nil
        saved = s
    }
}
