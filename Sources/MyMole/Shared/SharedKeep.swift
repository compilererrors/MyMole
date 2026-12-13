import MyMoleDesign
import AppKit
import Foundation
import StorageKit

/// What the user keeps, for a pane without a keep list of its own: Deep
/// Clean's keep list and the paths kept in Projects (`UserProtections`).
/// It's read when the pane's list loads and again before a move, and the
/// move's gate reads it once more as it runs; a list that can't be read
/// stops the move. Always Keep adds to Deep Clean's list, the one Deep
/// Clean and Settings show.
struct SharedKeep: Sendable {
    var protections: UserProtections
    private(set) var kept = CleanKeepList()
    // Only the presentation snapshot uses this index. The move gate reads
    // fresh protections and resolves links independently.
    private var containers: Set<String>?
    /// The paths on Deep Clean's own list, which Stop Keeping can take off.
    /// The rest is kept in Projects and is changed there.
    private(set) var ownPaths = Set<String>()
    private(set) var problem: Problem?
    // A readable older list is not proof that the latest edit was saved.
    private var pendingKeep = Set<String>()
    private var pendingStop = Set<String>()
    private(set) var saveProblem: Problem?

    init(protections: UserProtections) { self.protections = protections }

    /// Kept itself, inside something kept, or holding something kept.
    func protects(_ path: String) -> Bool {
        guard let containers else { return kept.protects(path) }
        if kept.paths.contains(path) || containers.contains(path) { return true }
        return Self.anyParent(of: path) { kept.paths.contains($0) }
    }

    // Use the same literal slash boundaries as CleanKeepList, without
    // standardizing paths, resolving links or touching the filesystem.
    private static func anyParent(of path: String, matches: (String) -> Bool) -> Bool {
        var rest = path.utf8[...]
        while let slash = rest.lastIndex(of: UInt8(ascii: "/")) {
            rest = rest[..<slash]
            let parent = String(decoding: rest, as: UTF8.self)
            if path.hasPrefix(parent + "/"), matches(parent) { return true }
        }
        return false
    }

    private mutating func indexContainers() {
        guard kept.paths.count > 8 else { containers = nil; return }
        var parents = Set<String>()
        for path in kept.paths {
            _ = Self.anyParent(of: path) { parent in
                // Once a parent is known, its ancestors were indexed too.
                !parents.insert(parent).inserted
            }
        }
        containers = parents
    }

    func isOnOwnList(_ path: String) -> Bool { ownPaths.contains(path) }

    /// Why nothing may move now, or nil.
    var blocker: String? {
        if let saveProblem { return String(localized: "Couldn't save the keep list: \(saveProblem.description)") }
        return problem.map { String(localized: "The keep lists couldn't be read, so nothing is moved: \($0.description)") }
    }

    mutating func reload() {
        do {
            let (own, combined) = try protections.lists()
            ownPaths = own.paths
            kept = combined
            pendingKeep.subtract(own.paths)
            pendingStop.formIntersection(own.paths)
            kept.paths.formUnion(pendingKeep)
            indexContainers()
            if pendingKeep.isEmpty && pendingStop.isEmpty { saveProblem = nil }
            problem = nil
        } catch {
            problem = Problem(.keepList, error)
        }
    }

    /// The lists read again off the main thread, for a pane to take in
    /// place of its own: a slow disk never holds up the window.
    func reloaded() async -> SharedKeep {
        var copy = self
        return await Task.detached(priority: .userInitiated) {
            copy.reload()
            return copy
        }.value
    }

    /// Keeps `add` and stops keeping `remove` on Deep Clean's list, saved
    /// onto the file as it is now. Returns why it couldn't, or nil.
    mutating func change(keep add: [String], stop remove: [String]) -> String? {
        pendingKeep.formUnion(add)
        pendingKeep.subtract(remove)
        // A later unrelated edit must never replay a failed request to
        // drop protection. Only retry additions automatically.
        pendingStop = Set(remove).subtracting(add)
        do {
            _ = try CleanKeepList.update(at: protections.keepList) { list in
                list.paths.formUnion(pendingKeep)
                list.paths.subtract(pendingStop)
            }
            pendingKeep = []
            pendingStop = []
            saveProblem = nil
            reload()
            return blocker
        } catch {
            saveProblem = Problem(.keepList, error)
            reload()
            return blocker ?? String(localized: "Couldn't save the keep list: \(Problem(.keepList, error).description)")
        }
    }

    /// What a move's gate reads as it runs.
    var gate: @Sendable () throws -> @Sendable (String) -> Bool {
        let p = protections, failure = saveProblem
        return {
            if let failure { throw failure }
            return try p.read()
        }
    }
}

extension SharedKeep {
    /// Marks a row that's kept, as Deep Clean does.
    func mark(_ row: inout FileRow) {
        guard protects(row.id) else { return }
        row.badge = String(localized: "Kept")
        row.useSecondaryBadgeTint()
        row.canChoose = false
        row.badgeHelp =
            isOnOwnList(row.id)
            ? String(localized: "On your keep list; never moved from here")
            : String(localized: "Kept in Projects or on your keep list, or holds something that is; never moved from here")
        row.choiceHelp = row.badgeHelp
    }

    /// "Always Keep", or "Stop Keeping" for what's on Deep Clean's list.
    /// What only Projects keeps is changed in Projects.
    func menuEntry(_ paths: [String], keep: @escaping ([String]) -> Void, stop: @escaping ([String]) -> Void) -> TableMenuEntry {
        let own = paths.filter(isOnOwnList)
        return own.isEmpty
            ? .action(String(localized: "Always Keep")) { keep(paths) }
            : .action(String(localized: "Stop Keeping")) { stop(own) }
    }
}
