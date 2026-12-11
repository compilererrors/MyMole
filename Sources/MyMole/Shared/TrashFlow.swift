import Foundation
import MyMoleDesign
import Observation
import StorageKit
import SwiftUI

/// Session state shared by panes that move files to the Trash.
@MainActor @Observable
final class TrashFlow<Run: UndoableRun> {
    var jobs: TrashJobs = .shared
    var shelf = UndoShelf<Run>()
    var isRunning = false
    var job: Task<Void, Never>?
    private let notices = TrashNotices()

    var notice: TrashNotice? { notices.current }
    var latestID: UUID? { shelf.latest?.id }

    func canUndo(_ id: UUID? = nil) -> Bool {
        !isRunning && runToRestore(id) != nil
    }

    func runToRestore(_ id: UUID?) -> Run? {
        guard let run = shelf.run(id), !run.records.isEmpty else { return nil }
        return run
    }

    func move(_ paths: [String], gate: TrashGate, backend: TrashBackend) async -> TrashOutcome {
        await performMove(total: paths.count) { job, progress in
            job.moveToTrash(paths, through: gate, backend: backend, progress: progress)
        }
    }

    /// Runs a move of `total` items in a turn of its own, off the main
    /// thread, with its Stop and its count from before it waits for the turn.
    func performMove<T: Sendable>(total: Int, _ body: @escaping @Sendable (TrashJob, TrashProgress) -> T) async -> T {
        let job = jobs.prepare(.moveToTrash)
        let progress = beginMove(job, total: total)
        defer { endMove(job) }
        let jobs = jobs
        _ = await jobs.begin(job)
        defer { jobs.end(job) }
        return await Task.detached(priority: .userInitiated) { body(job, progress) }.value
    }

    // MARK: The move under way

    /// The move under way, for its Stop. An Undo is never stopped half-way, so it has none.
    private(set) var activeMove: TrashJob?
    private(set) var moveStopping = false
    /// Items the move has settled, of how many, published on the scan clock.
    private(set) var moveProgress: (done: Int, total: Int)?
    @ObservationIgnored private var counter: TrashProgress?
    @ObservationIgnored private var poller: Task<Void, Never>?

    var canStopMove: Bool { activeMove != nil && !moveStopping }

    /// Ends the move before its next item. What already moved stays, and can be undone.
    func stopMove() {
        guard canStopMove else { return }
        moveStopping = true
        activeMove?.stop()
    }

    /// Makes `job` the move Stop reaches, from before it waits for its turn,
    /// and counts its `total` items. The counter goes to the job's moves.
    func beginMove(_ job: TrashJob, total: Int) -> TrashProgress {
        let progress = TrashProgress()
        activeMove = job
        moveStopping = false
        counter = progress
        moveProgress = total > 0 ? (0, total) : nil
        poller?.cancel()
        let interval = Responsiveness.current().publishInterval
        poller = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.counter === progress else { return }
                if let shown = self.moveProgress, shown.done != progress.done {
                    self.moveProgress = (min(progress.done, shown.total), shown.total)
                }
                try? await Task.sleep(for: interval)
            }
        }
        return progress
    }

    /// The number of items `job` moves, once the move knows it.
    func setMoveTotal(_ job: TrashJob, _ total: Int) {
        guard activeMove === job, total > 0 else { return }
        moveProgress = (min(counter?.done ?? 0, total), total)
    }

    /// The move of `job` is over; a newer move's state stays.
    func endMove(_ job: TrashJob) {
        guard activeMove === job else { return }
        activeMove = nil
        moveStopping = false
        moveProgress = nil
        counter = nil
        poller?.cancel()
        poller = nil
    }

    func restore(_ run: Run) async -> TrashRestoration {
        let records = run.records
        let failed = await jobs.perform(.putBack) { $0.putBack(records) }
        return TrashRestoration(run, failed: failed)
    }

    func show(_ notice: TrashNotice, duration: Duration = .seconds(4), resumeUndo: Bool = false) {
        notices.show(notice, duration: duration) { [weak self] previous in
            guard resumeUndo, let self else { return false }
            return canRestore(previous)
        }
    }

    func canRestore(_ notice: TrashNotice) -> Bool {
        guard notice.canUndo else { return false }
        guard let target = notice.undoTarget else { return runToRestore(nil) != nil }
        return target.ids.contains { runToRestore($0) != nil }
    }

    func dismissNotice() { notices.dismiss() }
}

/// The paths and history counts for a put back. Panes interpret these
/// paths in terms of their own rows and calculate the bytes restored.
struct TrashRestoration {
    let id: UUID
    let failed: [TrashRecord]
    let failedPaths: Set<String>
    let restoredPaths: [String]

    init(_ run: some UndoableRun, failed: [TrashRecord]) {
        id = run.id
        self.failed = failed
        let failedPaths = Set(failed.map(\.original.path))
        self.failedPaths = failedPaths
        restoredPaths = run.records.map(\.original.path).filter { !failedPaths.contains($0) }
    }

    func record(bytes: Int64, in logURL: URL) {
        CleanupLog.submitRestore(id, restored: restoredPaths.count, bytes: bytes, failed: failed.count, in: logURL)
    }

    var notice: TrashNotice {
        let count = restoredPaths.count
        return TrashNotice(
            text: failed.isEmpty
                ? String(localized: "Restored \(count) items")
                : TrashNotice.partialRestore(restored: count, failed: failed.count),
            canUndo: !failed.isEmpty,
            undoTarget: failed.isEmpty ? nil : .run(id))
    }
}

/// A move to the Trash in a pane's status strip: what runs, how many items
/// are settled of how many, and its Stop, which ends it before the next item.
struct TrashMoveStatus: View {
    let progress: (done: Int, total: Int)?
    let stopping: Bool
    let canStop: Bool
    /// The pane's identifier prefix, as in "deep-clean".
    let id: String
    let stop: () -> Void

    var body: some View {
        DSRunningCapsule(text: "Moving to the Trash", since: nil)
        if let progress {
            DSItemProgress(done: progress.done, total: progress.total)
                .accessibilityIdentifier("\(id).move.progress")
        }
        if canStop || stopping {
            DSStripButton(stopping ? "Stopping…" : "Stop", symbol: "stop.fill", action: stop)
                .disabled(!canStop)
                .help("Stops before the next item. Anything already moved can be undone.")
                .accessibilityIdentifier("\(id).move.stop")
        }
    }
}
