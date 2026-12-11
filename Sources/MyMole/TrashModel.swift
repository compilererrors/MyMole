import MyMoleDesign
import Foundation
import StorageKit
import SwiftUI

/// The Trash on the startup disk: what it holds, and emptying it. Emptying
/// is the one removal in MyMole that can't be undone, so it always goes
/// through a confirmation that shows exactly what was listed, and only that
/// is removed.
@MainActor
@Observable
final class TrashModel {
    /// The history's name for an emptying of the Trash.
    static let source = CleanupSource.trash.rawValue
    /// The Trash is measured again at most this often.
    static let freshFor: TimeInterval = 60

    /// What the Trash held when last measured; nil when it wasn't measured
    /// or can't be read (no Full Disk Access).
    private(set) var listing: TrashEmptier.Listing?
    private(set) var measuring = false
    private(set) var emptying = false
    /// The listing a confirmation is asking about.
    var confirming: TrashEmptier.Listing?
    /// What the last emptying did, or why it didn't start.
    var notice: String?

    @ObservationIgnored private var measuredAt: Date?
    @ObservationIgnored private var measureJob: Task<TrashEmptier.Listing?, Never>?
    private let edition: Edition
    private let folder: String
    private let jobs: TrashJobs
    private let logURL: URL

    init(folder: String = Home.path + "/.Trash", jobs: TrashJobs = .shared, logURL: URL = CleanupLog.defaultURL, edition: Edition = .current) {
        self.edition = edition
        self.folder = folder
        self.jobs = jobs
        self.logURL = logURL
    }

    var bytes: Int64? { listing?.bytes }
    /// What emptying it frees: clones of files kept elsewhere free nothing.
    var frees: Int64? { listing?.frees }
    var count: Int { listing?.count ?? 0 }
    /// Something lies in the Trash and nothing is working on it.
    var canEmpty: Bool { count > 0 && !emptying }

    /// The emptying under way, for its Stop.
    private var activeEmpty: TrashJob?
    private(set) var emptyStopping = false
    /// Items deleted or left of those confirmed, while it empties.
    private(set) var emptyProgress: (done: Int, total: Int)?
    var canStopEmpty: Bool { emptying && activeEmpty != nil && !emptyStopping }

    /// Ends the emptying before its next item. What was deleted is gone;
    /// what wasn't reached stays in the Trash, and the notice says which.
    func stopEmpty() {
        guard canStopEmpty else { return }
        emptyStopping = true
        activeEmpty?.stop()
    }

    /// Measures the Trash off the main thread, unless it was measured within the last minute.
    func refresh(force: Bool = false) async {
        guard !measuring, !emptying else { return }
        // A clock set back makes the age negative; that isn't fresh, or the Trash would go unread until the clock caught up.
        if !force, let measuredAt, case let age = Date().timeIntervalSince(measuredAt), age >= 0, age < Self.freshFor { return }
        _ = await measure()
    }

    /// The same, without waiting for it: a live reading's turn isn't held
    /// up by the walk of a full Trash, which would freeze the meters beside it.
    func refreshSoon() {
        guard !measuring, !emptying else { return }
        Task { await refresh() }
    }

    /// Only History shows the Trash on other volumes, which can be slow to read.
    func refreshOtherVolumes() async {
        #if !SMOKE
        guard edition.readsOtherVolumesTrash else { return }
        let found = await otherTrashReading.value(maxAge: Self.freshFor)
        if !Task.isCancelled, otherTrashes != found { otherTrashes = found }
        #endif
    }

    @ObservationIgnored private let otherTrashReading = SharedReading {
        TrashEmptier.otherTrashes(on: Volumes.mounted().map { (path: $0.path, name: $0.name) })
    }

    /// Your Trash on other disks, only measured: Finder empties those.
    private(set) var otherTrashes: [TrashEmptier.VolumeTrash] = []

    /// One listing at a time. A caller that comes while one runs waits for
    /// it and then lists again, so what it gets is the Trash as it is now.
    private func measure(forEmptying: Bool = false) async -> TrashEmptier.Listing? {
        while let running = measureJob {
            _ = await running.value
            if measureJob == running { break }
        }
        let folder = folder
        let job = Task.detached(priority: .utility) { TrashEmptier.list(folder, forEmptying: forEmptying) }
        measureJob = job
        measuring = true
        let found = await job.value
        if measureJob == job {
            listing = found?.measurement
            measuredAt = Date()
            measureJob = nil
            measuring = false
        }
        return found
    }

    /// Lists the Trash as it is now and asks to confirm exactly that. A
    /// listing under way is waited for, so the ask is never dropped.
    func askToEmpty() async {
        guard !emptying else { return }
        notice = nil
        guard let listing = await measure(forEmptying: true) else {
            notice = String(localized: "MyMole couldn't read the Trash.")
            return
        }
        guard listing.count > 0 else {
            notice = String(localized: "The Trash is already empty.")
            return
        }
        confirming = listing
    }

    /// Deletes what the confirmation showed, for good. Runs in the turn of
    /// destructive jobs, so it never overlaps a move to the Trash or an
    /// Undo, and a quit stops it before its next item.
    func empty(_ confirmed: TrashEmptier.Listing) async {
        guard !emptying else { return }
        confirming = nil
        emptying = true
        let jobs = jobs
        let job = jobs.prepare(.deleteForGood)
        activeEmpty = job
        let progress = TrashProgress()
        emptyProgress = (0, confirmed.count)
        let interval = Responsiveness.current().publishInterval
        let poller = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, let shown = self.emptyProgress else { return }
                if shown.done != progress.done { self.emptyProgress = (min(progress.done, shown.total), shown.total) }
                try? await Task.sleep(for: interval)
            }
        }
        _ = await jobs.begin(job)
        let out = await Task.detached(priority: .userInitiated) {
            TrashEmptier.empty(confirmed, stop: { job.isStopped }, progress: progress)
        }.value
        poller.cancel()
        jobs.end(job)
        activeEmpty = nil
        emptyStopping = false
        emptyProgress = nil
        CleanupLog.submit(
            CleanupRecord(source: Self.source, items: 0, bytes: out.frees, failed: out.failed, deleted: out.removed), to: logURL)
        emptying = false
        notice = Self.report(out)
        _ = await measure()
    }

    static func report(_ out: TrashEmptier.Outcome) -> String {
        var parts: [String] = []
        if out.removed > 0 {
            parts.append(String(localized: "Deleted \(out.removed) items (\(Freeing.phrase(out.bytes, frees: out.frees))) for good"))
        } else if out.partly == 0 && !out.removedContents {
            parts.append(String(localized: "Nothing was deleted"))
        }
        if out.failed > 0 { parts.append(String(localized: "\(out.failed) couldn't be removed (locked, or not yours to remove)")) }
        if out.partly > 0 { parts.append(String(localized: "\(out.partly) partly deleted when you stopped; the rest is still in the Trash")) }
        if out.skipped > 0 { parts.append(String(localized: "\(out.skipped) left: changed since you confirmed, or stopped")) }
        return parts.joined(separator: " · ")
    }
}

extension View {
    /// The confirmation before the Trash is emptied, and what came of it,
    /// wherever in the window the user asked.
    func emptyTrashFlow(_ trash: TrashModel) -> some View {
        let settings = ConfirmationSettings.shared
        func big(_ l: TrashEmptier.Listing) -> Bool { ConfirmationSettings.isBig(bytes: l.bytes, count: l.count) }
        func asks(_ l: TrashEmptier.Listing?) -> Bool { l.map { settings.shouldAsk(.emptyTrash, big: big($0)) } ?? false }
        let shown = Binding(get: { asks(trash.confirming) }, set: { if !$0 { trash.confirming = nil } })
        return confirmationDialog(
            String(localized: "Empty the Trash?"), isPresented: shown, presenting: trash.confirming
        ) { listing in
            Button("Delete \(listing.count) Items for Good", role: .destructive) {
                Task { await trash.empty(listing) }
            }
            if !settings.asksOnlyBecauseBig(.emptyTrash, always: false, big: big(listing)) {
                Button(String(localized: "\(String(localized: "Delete \(listing.count) Items for Good")) and Don't Ask Again"), role: .destructive) {
                    settings.setAsking(false, for: .emptyTrash)
                    settings.notice = .emptyTrash
                    Task { await trash.empty(listing) }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { listing in
            Text(listing.partial
                ? String(localized: "\(listing.count) items, at least \(Freeing.phrase(listing.bytes, frees: listing.frees)) (part couldn't be measured), will be deleted for good. This can't be undone. Anything you move to the Trash after this stays there.")
                : String(localized: "\(listing.count) items, \(Freeing.phrase(listing.bytes, frees: listing.frees)), will be deleted for good. This can't be undone. Anything you move to the Trash after this stays there."))
        }
        .confirmationKeyboard(isPresented: shown)
        // With the question turned off, what was just listed is emptied.
        .onChange(of: trash.confirming, initial: true) { _, listing in
            if let listing, !asks(listing) { Task { await trash.empty(listing) } }
        }
    }
}
