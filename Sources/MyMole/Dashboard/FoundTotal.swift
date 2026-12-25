import Foundation
import StorageKit

/// What the last scans found together, for the Dashboard. A file more than
/// one scan found, or one inside a folder another scan lists, is counted once.
struct FoundTotal: Equatable, Sendable {
    var bytes: Int64 = 0
    /// How many modules found something.
    var places = 0

    struct Item: Sendable {
        let path: String
        let bytes: Int64
    }

    /// Files with the same content: what the spare ones take together, and
    /// what one copy takes.
    struct Copies: Sendable {
        let spare: Int64
        let each: Int64
        let paths: [String]
    }

    /// `lists` are the modules that list files and folders. Of `copies`,
    /// what `lists` already hold is taken off, so the total may come out
    /// lower than what can go but never higher.
    static func of(_ lists: [[Item]], copies: [Copies] = []) -> FoundTotal {
        var total = FoundTotal()
        var listed = Set<String>()
        for list in lists {
            for item in list { listed.insert(item.path) }
        }
        var counted = Set<String>()
        for list in lists where !list.isEmpty {
            var found: Int64 = 0
            for item in list {
                found += item.bytes
                guard !isInside(item.path, listed), counted.insert(item.path).inserted else { continue }
                total.bytes += item.bytes
            }
            if found > 0 { total.places += 1 }
        }
        var spare: Int64 = 0
        for group in copies {
            spare += group.spare
            let already = listed.isEmpty ? 0 : group.paths.count { listed.contains($0) || isInside($0, listed) }
            total.bytes += max(0, group.spare - Int64(already) * group.each)
        }
        if spare > 0 { total.places += 1 }
        return total
    }

    /// A folder above `path` is in `folders`.
    private static func isInside(_ path: String, _ folders: Set<String>) -> Bool {
        var rest = path[...]
        while let slash = rest.lastIndex(of: "/"), slash > rest.startIndex {
            rest = rest[..<slash]
            if folders.contains(String(rest)) { return true }
        }
        return false
    }
}

extension AppModel {
    /// Changes when a list behind the total does. The total waits while a
    /// Smart Scan runs, so it moves once instead of with every module.
    struct FoundRequest: Hashable {
        let revisions: [UInt64]
        let ready: Bool
    }

    var foundRequest: FoundRequest {
        FoundRequest(
            revisions: [deepClean.dashboardRevision, installers.dashboardRevision, duplicates.groupsRevision, systemClean.rowsRevision],
            ready: !smartScanning && !deepClean.scanning && !installers.scanning && !duplicates.scanning && !systemClean.scanning)
    }

    func updateFoundTotal(_ request: FoundRequest) async {
        guard request.ready else { return }
        let (clean, files, groups) = (deepClean.candidates, installers.files, duplicates.groups)
        let system = smartScanModules.contains(.systemClean) ? systemClean.candidates : []
        await foundTotal.update(count: clean.count + files.count + groups.count + system.count, inlineLimit: 0, key: request.revisions) {
            FoundTotal.of([
                clean.map { .init(path: $0.path, bytes: $0.bytes) },
                files.map { .init(path: $0.path, bytes: $0.bytes) },
                system.map { .init(path: $0.path, bytes: $0.bytes) },
            ], copies: groups.map { .init(spare: $0.spare, each: $0.bytes, paths: $0.files.map(\.path)) })
        }
    }

    /// The module with the most to go through: where Review starts.
    var largestFind: Pane? {
        smartScanModules.map { (pane: $0, bytes: found($0)) }.filter { $0.bytes > 0 }.max { $0.bytes < $1.bytes }?.pane
    }

    /// Opens a Smart Scan module's pane. Nothing is chosen there for it.
    func openModule(_ pane: Pane) {
        if pane == .duplicates { duplicatesShow = .identical }
        self.pane = pane
    }
}
