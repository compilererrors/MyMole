import Foundation
import Observation

enum TrashUndoTarget: Equatable {
    case run(UUID)
    case batch([UUID])

    var ids: [UUID] {
        switch self {
        case .run(let id): [id]
        case .batch(let ids): ids
        }
    }
}

struct TrashNotice: Equatable {
    let text: String
    let canUndo: Bool
    var stays = false
    // A retry can belong to an older move opened from History.
    var undoTarget: TrashUndoTarget?

    var undoRunID: UUID? {
        guard case .run(let id) = undoTarget else { return nil }
        return id
    }

    static func partialRestore(restored: Int, failed: Int) -> String {
        String(localized: "Restored \(restored); \(failed) couldn't be put back. Undo tries those again.")
    }
}

@MainActor @Observable
final class TrashNotices {
    private(set) var current: TrashNotice?
    @ObservationIgnored private var undoNotice: TrashNotice?
    @ObservationIgnored private var expiry: Task<Void, Never>?

    func show(_ notice: TrashNotice, duration: Duration, restoreUndo: @escaping @MainActor (TrashNotice) -> Bool) {
        expiry?.cancel()
        current = notice
        if notice.canUndo {
            undoNotice = notice
            return
        }
        guard !notice.stays else { return }
        expiry = Task { [weak self] in
            do { try await Task.sleep(for: duration) } catch { return }
            guard let self, !Task.isCancelled else { return }
            current = undoNotice.flatMap { restoreUndo($0) ? $0 : nil }
            expiry = nil
        }
    }

    func dismiss() {
        expiry?.cancel()
        expiry = nil
        current = nil
    }
}
