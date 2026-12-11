import StorageCore
import Foundation

// MARK: - History

/// Each project's total over time, so the list can show what grew in the
/// last day, and the last result itself, so the pane shows something at once
/// while it rescans.
///
/// Samples are kept at least `sampleInterval` apart; only the newest one
/// moves with every scan. Relaunching ten times in an hour leaves one fixed
/// sample and one current one, not ten that push a day's history out.
public enum ProjectStore {
    public static let keep = 30
    public static let sampleInterval: TimeInterval = 6 * 3_600
    public static let growthWindow: TimeInterval = 24 * 3_600

    public struct Sample: Sendable, Codable, Hashable {
        public let date: Date
        public let bytes: Int64
        /// Part of the project couldn't be read or measured, so `bytes` is a
        /// lower bound: never a base or an end point for growth.
        public let incomplete: Bool

        public init(date: Date, bytes: Int64, incomplete: Bool = false) {
            self.date = date
            self.bytes = bytes
            self.incomplete = incomplete
        }

        enum CodingKeys: String, CodingKey { case date, bytes, incomplete }

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            date = try c.decode(Date.self, forKey: .date)
            bytes = try c.decode(Int64.self, forKey: .bytes)
            // Saved before samples said so: taken as complete, as they were shown.
            incomplete = try c.decodeIfPresent(Bool.self, forKey: .incomplete) ?? false
        }
    }

    /// 2: tied to the folders searched, footprints say when they're incomplete.
    static let formatVersion = 2

    public struct Saved: Sendable, Codable {
        public let version: Int
        public let roots: [String]
        public let date: Date
        public let footprints: [ProjectFootprint]
    }

    public static var defaultBase: URL { ProjectRuleStore.defaultBase }

    /// The last complete result for these `roots`; one from other folders
    /// or an older format is ignored.
    public static func loadLast(roots: [String], base: URL = defaultBase) -> Saved? {
        guard let d = try? Data(contentsOf: lastResult(in: base)),
            let saved = try? JSONDecoder().decode(Saved.self, from: d),
            saved.version == formatVersion, saved.roots == roots
        else { return nil }
        return saved
    }

    public static func loadRules(base: URL = defaultBase) throws -> ProjectRules {
        try ProjectRuleStore.load(base: base)
    }

    public static func saveRules(_ rules: ProjectRules, base: URL = defaultBase) throws {
        try ProjectRuleStore.save(rules, base: base)
    }

    public static func updateRules(base: URL = defaultBase, _ change: (inout ProjectRules) -> Void) throws -> ProjectRules {
        try ProjectRuleStore.update(base: base, change)
    }

    public static func loadHistory(base: URL = defaultBase) -> [String: [Sample]] {
        guard let d = try? Data(contentsOf: historyFile(in: base)) else { return [:] }
        return (try? JSONDecoder().decode([String: [Sample]].self, from: d)) ?? [:]
    }

    /// Saves a scan of `roots`: each project's total joins its history, and
    /// the result replaces the last complete one only when the scan read
    /// everything. A scan that couldn't read a searched folder, a place
    /// outside or part of a project leaves the last complete result as it
    /// is, and its samples are marked so growth never measures against them.
    @discardableResult
    public static func save(_ listing: ProjectListing, roots: [String], date: Date = Date(), base: URL = defaultBase)
        -> [String: [Sample]]
    {
        save(listing.footprints, roots: roots, date: date, base: base, complete: listing.isComplete)
    }

    /// The same for footprints alone: complete when none of them is incomplete.
    @discardableResult
    public static func save(_ footprints: [ProjectFootprint], roots: [String], date: Date = Date(), base: URL = defaultBase)
        -> [String: [Sample]]
    {
        save(footprints, roots: roots, date: date, base: base, complete: !footprints.contains(where: \.incomplete))
    }

    private static func save(_ footprints: [ProjectFootprint], roots: [String], date: Date, base: URL, complete: Bool)
        -> [String: [Sample]]
    {
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        var history = loadHistory(base: base)
        for f in footprints {
            let sample = Sample(date: date, bytes: f.bytes, incomplete: f.incomplete || !f.measured)
            history[f.id] = adding(sample, to: history[f.id, default: []])
        }
        let enc = JSONEncoder()
        if complete, let d = try? enc.encode(Saved(version: formatVersion, roots: roots, date: date, footprints: footprints)) {
            try? d.write(to: lastResult(in: base), options: .atomic)
        }
        if let d = try? enc.encode(history) { try? d.write(to: historyFile(in: base), options: .atomic) }
        return history
    }

    /// Leaves the last complete result unreadable, so `loadLast` finds none
    /// and the next launch scans again instead of showing it: after a move,
    /// an Undo or a measure of part of the list, it no longer matches the
    /// disk. The history stays. Nothing is written where no result is saved,
    /// so this never brings back a folder or a result that was cleared.
    public static func forgetLast(base: URL = defaultBase) {
        let url = lastResult(in: base)
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        try? Data().write(to: url, options: .atomic)
    }

    /// Adds a scan's total. The newest sample moves with every scan; it's
    /// kept for good only once it's `sampleInterval` after the last kept one,
    /// so kept samples are always at least that far apart.
    /// At Hyperspeed every scan is kept and none is dropped
    /// (`ResultSize.historyInterval`, `projectSamplesKept`).
    static func adding(_ sample: Sample, to samples: [Sample],
                       interval: TimeInterval = ResultSize.current().historyInterval,
                       keep: Int = ResultSize.current().projectSamplesKept) -> [Sample] {
        var out = samples
        if let moving = out.last, out.count >= 2,
            moving.date.timeIntervalSince(out[out.count - 2].date) < interval
        {
            out[out.count - 1] = sample
        } else {
            out.append(sample)
        }
        return out.count > keep ? Array(out.suffix(keep)) : out
    }

    /// Change of a project's total against the newest complete sample at
    /// least `window` older than the current one, and when that sample was
    /// taken. Unknown while the current sample is incomplete: a read error
    /// is neither a shrink nor, once access is back, growth.
    public static func growth(_ samples: [Sample], window: TimeInterval = growthWindow)
        -> (bytes: Int64, since: Date)?
    {
        guard let now = samples.last, !now.incomplete,
            let base = samples.last(where: { !$0.incomplete && now.date.timeIntervalSince($0.date) >= window })
        else { return nil }
        return (now.bytes - base.bytes, base.date)
    }
}

extension ProjectStore {
    private static func lastResult(in base: URL) -> URL { base.appending(path: "last.json") }
    private static func historyFile(in base: URL) -> URL { base.appending(path: "history.json") }
    package static func savedResult(in base: URL) -> SavedResultLocation {
        .init(id: "projects", title: String(localized: "Projects' last scan and growth"), urls: [lastResult(in: base), historyFile(in: base)])
    }
}

public extension ResultSize {
    /// Points kept of a project's growth history. Hourly points still reach
    /// a day back within them.
    var projectSamplesKept: Int { self == .hyperspeed ? .max : ProjectStore.keep }
}
