import CoreServices
import Foundation

/// What Choose Unused picks: listed items that nothing has changed or
/// opened for a while.
///
/// A change is the newest modification the scan already read: a file's
/// own, a folder's newest file anywhere inside it. It costs nothing more
/// and is there for every scanned item, in both editions.
///
/// Opening is what Spotlight records as `kMDItemLastUsedDate`, which macOS
/// sets when an app opens a document. Spotlight is asked once per choice,
/// only for the items that look unused by their changes. Where it doesn't
/// index (a volume with indexing off, an excluded folder, a file opened only
/// by a command-line tool) opening is unknown and the change alone counts.
/// If it doesn't answer in time, nothing is chosen.
///
/// Access time isn't used: APFS updates it only on the first read after a
/// change, so a file read every day can look untouched for years.
///
/// Age alone never makes a candidate of what is part of something else:
/// anything in a working copy (a folder with `.git` or another repository
/// at or above it) unless tools rebuild it, hidden items, apps, bundles and
/// document packages, and what the protection and risk rules hold.
public enum UnusedChoice {
    public static let daysKey = "choose.unusedDays"
    public static let daysRange = 1...3_650
    public static let daysStandard = 180
    /// The stepper's stops; a saved value between them steps to the next.
    public static let steps = [7, 14, 30, 60, 90, 180, 270, 365, 545, 730, 1_095, 1_825, 3_650]

    public static func days(in defaults: UserDefaults = .standard) -> Int {
        days(saved: defaults.object(forKey: daysKey) as? Int)
    }

    public static func days(saved: Int?) -> Int {
        saved.map { min(max($0, daysRange.lowerBound), daysRange.upperBound) } ?? daysStandard
    }

    public static func step(_ days: Int, up: Bool) -> Int {
        (up ? steps.first { $0 > days } : steps.last { $0 < days }) ?? days
    }

    public static func daysText(_ days: Int) -> String {
        days == 1 ? String(localized: "1 day") : String(localized: "\(days) days")
    }

    /// What Choose Unused does, with the time set in Settings.
    public static func help(days: Int = days()) -> String {
        String(localized: "Choose what nothing has opened or changed for \(daysText(days)). Change how long in Settings. Nothing moves until you review and confirm.")
    }

    public static func cutoff(days: Int, now: Date = Date()) -> Date {
        now.addingTimeInterval(-TimeInterval(days) * 86_400)
    }

    public struct Candidate: Sendable, Hashable {
        public let path: String
        /// The newest change of the item or anything inside it; distant
        /// past where nothing inside was read.
        public let lastChange: Date
        public let isFolder: Bool
        /// Recreated by tools (`node_modules`, `.build`, DerivedData):
        /// it may go even inside a working copy.
        public let rebuildable: Bool

        public init(path: String, lastChange: Date, isFolder: Bool = true, rebuildable: Bool = false) {
            self.path = path
            self.lastChange = lastChange
            self.isFolder = isFolder
            self.rebuildable = rebuildable
        }
    }

    /// What a folder holds when it's the top of a working copy.
    static let repositories: Set<String> = [".git", ".hg", ".svn", ".bzr", "_darcs", ".fslckout"]
    /// Apps, plug-ins and installers: what macOS shows as one item.
    static let bundles: Set<String> = [
        "app", "appex", "bundle", "framework", "plugin", "kext", "xpc", "prefpane", "qlgenerator", "mdimporter",
        "saver", "pkg", "mpkg",
    ]

    /// Working-copy tops found so far, by folder, for one choice.
    final class Repositories {
        private var known: [String: Bool] = [:]

        /// The folder or one above it is the top of a working copy.
        func contain(_ folder: String) -> Bool {
            var dir = folder
            while !dir.isEmpty {
                if holds(dir) { return true }
                if dir == "/" { break }
                dir = (dir as NSString).deletingLastPathComponent
            }
            return false
        }

        private func holds(_ dir: String) -> Bool {
            if let k = known[dir] { return k }
            var st = stat()
            let found = UnusedChoice.repositories.contains { lstat(dir == "/" ? "/" + $0 : dir + "/" + $0, &st) == 0 }
            known[dir] = found
            return found
        }
    }

    /// Whether age alone may make `c` a candidate.
    static func mayChoose(_ c: Candidate, in repositories: Repositories) -> Bool {
        let name = (c.path as NSString).lastPathComponent
        let ext = (name as NSString).pathExtension
        if name.hasPrefix(".") && !c.rebuildable { return false }
        if bundles.contains(ext) || (c.isFolder && UserWork.packages.contains(ext)) { return false }
        if c.isFolder, !ext.isEmpty, (try? URL(fileURLWithPath: c.path).resourceValues(forKeys: [.isPackageKey]))?.isPackage == true {
            return false
        }
        if Trasher.isProtected(c.path) || PathRisk.isIrreplaceable(c.path) { return false }
        if !c.rebuildable, repositories.contain(c.isFolder ? c.path : (c.path as NSString).deletingLastPathComponent) { return false }
        return true
    }

    /// Paths opened since a date, within the given folders and files; nil
    /// when the answer didn't come.
    public typealias Opened = @Sendable (_ scopes: [String], _ since: Date) -> [String]?

    /// The candidates nothing changed or opened since `cutoff`, in their
    /// order, or nil when `opened` gave no answer. An item with no known
    /// change (an empty or unread folder), or one `mayChoose` rules out, is
    /// never chosen. Reads the disk: call it off the main thread.
    public static func unused(_ candidates: [Candidate], since cutoff: Date, opened: Opened = spotlightOpened) -> [String]? {
        let repositories = Repositories()
        let stale = candidates.filter { $0.lastChange > .distantPast && $0.lastChange < cutoff && mayChoose($0, in: repositories) }
        guard !stale.isEmpty else { return [] }
        let paths = Set(stale.map(\.path))
        guard let recent = opened(Trasher.outermost(paths).sorted(), cutoff) else { return nil }
        var used = Set<String>()
        for path in recent {
            var p = path
            while !p.isEmpty, p != "/" {
                if paths.contains(p) { used.insert(p) }
                p = (p as NSString).deletingLastPathComponent
            }
        }
        var seen = Set<String>()
        return stale.map(\.path).filter { !used.contains($0) && seen.insert($0).inserted }
    }

    /// Guarded test runs ask Spotlight nothing, as `SameSizeFiles` explains.
    static let asksSpotlight = ProcessInfo.processInfo.environment["MYMOLE_GUARDED_TEST"] != "1"
    /// Most scopes in one query.
    static let scopesPerQuery = 256

    /// What Spotlight says was opened since `since` inside `scopes`.
    public static let spotlightOpened: Opened = { scopes, since in
        guard asksSpotlight, !scopes.isEmpty else { return [] }
        return SameSizeFiles.answer(within: SameSizeFiles.answerLimit) {
            var out: [String] = []
            for start in stride(from: 0, to: scopes.count, by: scopesPerQuery) {
                let chunk = Array(scopes[start..<min(start + scopesPerQuery, scopes.count)])
                guard let found = query(chunk, since: since) else { return nil }
                out += found
            }
            return out
        } ?? nil
    }

    private static func query(_ scopes: [String], since: Date) -> [String]? {
        let date = ISO8601DateFormatter().string(from: since)
        let text = "kMDItemLastUsedDate >= $time.iso(\(date))"
        guard let query = MDQueryCreate(kCFAllocatorDefault, text as CFString, nil, nil) else { return nil }
        MDQuerySetSearchScope(query, scopes as CFArray, 0)
        guard MDQueryExecute(query, CFOptionFlags(kMDQuerySynchronous.rawValue)) else { return nil }
        var out: [String] = []
        for i in 0..<MDQueryGetResultCount(query) {
            guard let raw = MDQueryGetResultAtIndex(query, i) else { continue }
            let item = Unmanaged<MDItem>.fromOpaque(raw).takeUnretainedValue()
            if let path = MDItemCopyAttribute(item, kMDItemPath) as? String { out.append(path) }
        }
        return out
    }
}
