import Foundation

/// A replacement scan can start while its predecessor is still inside a
/// filesystem call. Keep both handles until their workers actually return.
@MainActor
final class FileScanJobs {
    private(set) var active = Set<Task<Void, Never>>()

    func track(_ job: Task<Void, Never>?) {
        guard let job else { return }
        active.insert(job)
        // Bookkeeping alone should never raise a background scan's priority.
        Task(priority: .background) {
            await job.value
            active.remove(job)
        }
    }
}

/// File panes participate in access changes and route History back to the
/// model that owns the move.
@MainActor
protocol FilePaneWork: AnyObject {
    var hasActiveScan: Bool { get }
    var fileScans: FileScanJobs { get }
    func stop()
    var trashing: Bool { get }
    var canUndo: Bool { get }
    func canUndo(run id: UUID) -> Bool
    func undoTrash(run id: UUID?) -> Task<Void, Never>?
}

extension InstallersModel: FilePaneWork {
    var hasActiveScan: Bool { scanning }
}

extension DuplicatesModel: FilePaneWork {
    var hasActiveScan: Bool { scanning }
}

extension SimilarModel: FilePaneWork {
    var hasActiveScan: Bool { scanning }
}

extension DeepCleanModel: FilePaneWork {
    var hasActiveScan: Bool { scanning || lookingInTemporary }
}

extension StorageModel: FilePaneWork {
    var hasActiveScan: Bool { scanning }
}

extension ProjectsModel: FilePaneWork {
    var hasActiveScan: Bool { refreshing }
}

extension AppsModel: FilePaneWork {
    var hasActiveScan: Bool { loading }
    var trashing: Bool { uninstalling }
    func undoTrash(run id: UUID?) -> Task<Void, Never>? { undoUninstall(run: id) }
}

extension OrphansModel: FilePaneWork {
    var hasActiveScan: Bool { loading }
}

extension StartupModel: FilePaneWork {
    var hasActiveScan: Bool { loading }
}
