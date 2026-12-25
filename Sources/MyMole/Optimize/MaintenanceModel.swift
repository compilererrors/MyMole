import AppKit
import Foundation
import PrivilegedKit
import StorageKit
import SwiftUI

/// State of the Optimize pane: which tasks are on, what a check found and
/// what the last run did. Root tasks go through the privileged tool; the rest run in
/// the app.
@MainActor
@Observable
final class MaintenanceModel {
    enum Phase: Equatable {
        case idle, checking, running
    }

    private(set) var reports: [MaintenanceTask: TaskReport] = [:]
    private(set) var phase = Phase.idle
    private(set) var checkedAt: Date?
    private(set) var lastRun: Date?
    private(set) var current: MaintenanceTask?
    var off: Set<MaintenanceTask> {
        didSet { defaults.set(off.map(\.rawValue).sorted(), forKey: Self.offKey) }
    }

    let privileged: PrivilegedClient
    private let engine: MaintenanceEngine
    private let edition: Edition
    private let defaults: UserDefaults
    private let logURL: URL
    private static let offKey = "maintenance.off"

    init(
        privileged: PrivilegedClient, engine: MaintenanceEngine = MaintenanceEngine(
            role: .user, running: { Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier)) },
            protections: { try UserProtections.live.read() }), defaults: UserDefaults = .standard,
        logURL: URL = CleanupLog.defaultURL, edition: Edition = .current
    ) {
        self.privileged = privileged
        self.edition = edition
        self.engine = engine
        self.defaults = defaults
        self.logURL = logURL
        if let saved = defaults.stringArray(forKey: Self.offKey) {
            off = Set(saved.compactMap(MaintenanceTask.init(rawValue:)))
        } else {
            off = Set(MaintenanceTask.allCases.filter { !$0.onByDefault })
        }
    }

    /// The tasks this edition offers. The App Store edition runs in the
    /// sandbox: no root tasks, and none that drive macOS's own tools, which
    /// the sandbox stops; what's left works on files in the user's Library.
    var offered: [MaintenanceTask] {
        edition.isSandboxed ? MaintenanceTask.allCases.filter(\.worksInSandbox) : MaintenanceTask.allCases
    }

    var enabled: [MaintenanceTask] { offered.filter { !off.contains($0) } }

    /// On, and something this Mac can do: a task the last check found
    /// unavailable here reads as off and can't be switched.
    func isOn(_ t: MaintenanceTask) -> Bool { !off.contains(t) && !isUnavailable(t) }

    /// The last check found that this Mac can't run the task, as when the
    /// program it drives isn't part of this version of macOS.
    func isUnavailable(_ t: MaintenanceTask) -> Bool { reports[t]?.status == .unavailable }

    func setOn(_ t: MaintenanceTask, _ on: Bool) {
        if on { off.remove(t) } else { off.insert(t) }
    }

    /// Tasks that would run now: on, and possible in this edition.
    var runnable: [MaintenanceTask] {
        enabled.filter { (!$0.needsRoot || privileged.isAvailable) && !isUnavailable($0) }
    }

    var willChange: Int { enabled.filter { reports[$0]?.status == .willRun }.count }

    // MARK: Check and run

    @ObservationIgnored private(set) var checkJob: Task<Void, Never>?

    func check() {
        guard phase == .idle else { return }
        phase = .checking
        checkJob = Task { await performCheck() }
    }

    func stopCheck() { checkJob?.cancel() }

    private func performCheck() async {
        let earlier = reports
        defer {
            if Task.isCancelled { reports = earlier }
            current = nil
            phase = .idle
            checkJob = nil
        }
        guard !Task.isCancelled else { return }
        let user = offered.filter { !$0.needsRoot }
        let engine = engine
        current = user.first
        await withTaskGroup(of: TaskReport?.self) { group in
            for task in user {
                group.addTask(priority: .userInitiated) {
                    guard !Task.isCancelled else { return nil }
                    return await PrivilegedClient.waiting { engine.check(task) }
                }
            }
            for await report in group {
                if !Task.isCancelled, let report { reports[report.task] = report }
            }
        }
        guard !Task.isCancelled else { return }
        let root = offered.filter(\.needsRoot)
        if !root.isEmpty {
            current = root.first
            let checked = await privileged.checkMaintenance(root)
            guard !Task.isCancelled else { return }
            for r in checked { reports[r.task] = r }
        }
        checkedAt = .now
    }

    /// How many of the run's tasks are done, of how many, while it runs.
    private(set) var runProgress: (done: Int, total: Int)?
    private(set) var runStopping = false
    @ObservationIgnored var jobs = TrashJobs.shared
    @ObservationIgnored private(set) var runJob: Task<Void, Never>?
    var canStopRun: Bool { phase == .running && !runStopping }

    func run() {
        guard phase == .idle, !runnable.isEmpty else { return }
        phase = .running
        runJob = Task { await performRun() }
    }

    /// Ends the run before its next task. A task under way finishes, and so
    /// does the administrator batch once it's sent; tasks after it don't start.
    func stopRun() {
        guard canStopRun else { return }
        runStopping = true
    }

    private func performRun() async {
        let all = runnable
        let user = all.filter { !$0.needsRoot }
        let root = all.filter(\.needsRoot)
        let engine = engine
        runProgress = (0, all.count)
        // Quitting stops the run before its next task and waits for the one
        // under way. It takes a turn only for a task that moves files, so a
        // long check of the disk holds up no other move.
        let job = jobs.prepare(.moveToTrash)
        defer {
            jobs.end(job)
            runProgress = nil
            runStopping = false
            runJob = nil
        }
        var ran: [MaintenanceTask] = []
        for t in user {
            if runStopping || job.isStopped { break }
            current = t
            let turn = t.movesFiles ? await jobs.begin(.moveToTrash) : nil
            defer { if let turn { jobs.end(turn) } }
            if runStopping || job.isStopped { break }
            let r = await PrivilegedClient.waiting { engine.run(t) }
            reports[t] = r
            ran.append(t)
            runProgress?.done += 1
        }
        if !root.isEmpty, !runStopping, !job.isStopped {
            ran += root
            current = root.first
            do {
                for r in try await privileged.runMaintenance(root) { reports[r.task] = r }
            } catch {
                for t in root { reports[t] = TaskReport(t, .failed, Problem(.maintenance, error).description) }
            }
            runProgress?.done += root.count
        }
        current = nil
        // Stopped before any task began: nothing ran, so nothing is recorded.
        guard !ran.isEmpty else {
            phase = .idle
            return
        }
        lastRun = .now
        // Only what this run did; a task Stop kept from starting still shows an earlier report.
        let done = ran.filter { reports[$0]?.status == .done }.count
        let failed = ran.filter { reports[$0]?.status == .failed }.count
        let record = CleanupRecord(source: CleanupSource.optimize.rawValue, items: done, bytes: 0, failed: failed)
        CleanupLog.submit(record, to: logURL)
        phase = .idle
    }
}
