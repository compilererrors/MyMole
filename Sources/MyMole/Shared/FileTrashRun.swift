import Foundation
import StorageKit

/// A move whose rows can be reconstructed from their original paths.
struct FileTrashRun<Item: Sendable>: Sendable, UndoableRun {
    let id: UUID
    var records: [TrashRecord]
    var items: [Item]
}

extension TrashFlow {
    func restoreFiles<Item>(
        _ run: FileTrashRun<Item>, path: KeyPath<Item, String>, bytes: KeyPath<Item, Int64>, logURL: URL
    ) async -> (restored: [Item], failedCount: Int) where Run == FileTrashRun<Item> {
        let result = await restore(run)
        let failed = result.failedPaths
        let restored = run.items.filter { !failed.contains($0[keyPath: path]) }
        CleanupLog.submitRestore(run.id, restored: restored.count, bytes: restored.reduce(0) { $0 + $1[keyPath: bytes] },
                                 failed: failed.count, in: logURL)
        shelf.keepRemainder(Run(id: run.id, records: result.failed, items: run.items.filter { failed.contains($0[keyPath: path]) }))
        return (restored, failed.count)
    }
}

struct MovedCopy: Sendable {
    let path: String
    let bytes: Int64
}

extension FileTrashRun where Item == MovedCopy {
    init(id: UUID, records: [TrashRecord], sizes: [String: Int64]) {
        self.init(id: id, records: records, items: records.map {
            let path = $0.original.path
            return MovedCopy(path: path, bytes: sizes[path] ?? 0)
        })
    }
}
