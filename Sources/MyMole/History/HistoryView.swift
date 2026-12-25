import MyMoleDesign
import StorageKit
import SwiftUI

/// Dashboard and History share the last complete read. A burst of
/// requests during a read needs one follow-up, e.g. after Undo wrote the log.
@MainActor @Observable final class CleanupHistory {
    private(set) var records: [CleanupRecord]?
    @ObservationIgnored private var worker: Task<Void, Never>?
    @ObservationIgnored private var pending = false
    private let read: @Sendable () -> [CleanupRecord]

    init(read: @escaping @Sendable () -> [CleanupRecord] = { CleanupLog.load() }) {
        self.read = read
    }

    func refresh() async {
        guard !Task.isCancelled else { return }
        if let worker {
            pending = true
            await worker.value
            return
        }
        let job = Task { [read] in
            repeat {
                pending = false
                let result = await Task.detached(priority: .userInitiated, operation: read).value
                if !pending, records != result { records = result }
            } while pending
            worker = nil
        }
        worker = job
        await job.value
    }
}

struct HistoryView: View {
    let app: AppModel

    /// What the runs moved to the Trash or deleted, less what was put back.
    /// Not space won back: what sits in the Trash takes space until it's emptied.
    private var removed: Int64 {
        // An emptied Trash isn't added: what MyMole moved there was counted when it moved.
        app.cleanups.filter { $0.freedSomething && $0.kind != .trash }.reduce(0) { $0 + $1.freedBytes }
    }

    var body: some View {
        Group {
            if app.cleanupHistory.records == nil {
                DSLoading("Reading the history…")
            } else if app.cleanups.isEmpty {
                ContentUnavailableView("No History Yet", systemImage: "clock.arrow.circlepath", description: Text("Cleanups you run show up here."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(spacing: 0) {
                    DSPaneHeader {
                        DSMetric(
                            ByteSize.format(removed), "moved or deleted in \(app.cleanups.count) runs")
                    } actions: {
                        EmptyView()
                    } strip: {
                        if let last = app.cleanups.first?.date {
                            DSCapsule("Last run \(last.formatted(.relative(presentation: .named)))", symbol: "clock")
                        }
                        ForEach(app.trash.otherTrashes, id: \.volume) { t in
                            DSCapsule(
                                t.partial
                                    ? "Trash on \(t.name): at least \(ByteSize.format(t.bytes))"
                                    : "Trash on \(t.name): \(ByteSize.format(t.bytes))",
                                symbol: "externaldrive"
                            )
                            .help(
                                "\(t.count) items you moved to the Trash from \(t.name). MyMole only shows it; Finder's Empty Trash empties it with the rest."
                            )
                        }
                        if app.trash.emptying {
                            DSRunningCapsule(text: "Emptying the Trash", since: nil)
                            if let progress = app.trash.emptyProgress {
                                DSItemProgress(done: progress.done, total: progress.total)
                                    .accessibilityIdentifier("history.emptyTrash.progress")
                            }
                            DSStripButton(app.trash.emptyStopping ? "Stopping…" : "Stop", symbol: "stop.fill") { app.trash.stopEmpty() }
                                .disabled(!app.trash.canStopEmpty)
                                .accessibilityIdentifier("history.emptyTrash.stop")
                        }
                        if app.trash.canEmpty, let bytes = app.trash.frees {
                            DSStripButton("Empty Trash (\(ByteSize.format(bytes)))…", symbol: "trash") {
                                Task { await app.trash.askToEmpty() }
                            }
                            .help("Delete what's in the Trash for good, after a confirmation")
                        }
                    }
                    Divider()
                    DSPage {
                        DSSection("Runs", footer: "Undo puts back the last \(UndoLimit.runs) moves of each pane until you quit; after that, Finder's Put Back still works for what is in the Trash. Items moved to the Trash take space until it's emptied. History keeps only counts and sizes, never file names.", lazyRows: true) {
                            ForEach(app.cleanups) { row($0) }
                        }
                    }
                }
            }
        }
        .environment(\.dsPageWidth, .readable)
        .paneToolbar("History", subtitle: "Every cleanup run on this Mac") {
            PaneTool.button("history.refresh", "Refresh", symbol: "arrow.clockwise", help: "Reload history") {
                Task { await app.refreshHistory() }
            }
        }
        .task {
            await app.refreshHistory()
            if !Task.isCancelled, app.fullDiskAccess {
                app.trash.refreshSoon()
                await app.trash.refreshOtherVolumes()
            }
        }
    }

    private func row(_ r: CleanupRecord) -> some View {
        HStack(spacing: DS.Space.md) {
            DSIcon(symbol: r.symbol, large: true)
            VStack(alignment: .leading, spacing: DS.Space.xxs) {
                DSText(r.title, .heading)
                DSText(([r.date.formatted(date: .abbreviated, time: .shortened)] + details(r)).joined(separator: " · "), .metadata)
            }
            Spacer(minLength: DS.Space.md)
            VStack(alignment: .trailing, spacing: DS.Space.xxs) {
                DSValue(r.undone ? "—" : ByteSize.format(r.freedBytes), .heading)
                DSValue(counts(r), .metadata)
            }
            if let undo = app.undo(for: r) {
                Button("Undo") { Task { await undo() } }
                    .compactControls()
                    .fixedSize()
                    .help("Put back what this run moved to the Trash")
            }
        }
    }

    /// What happened besides the main count: failures, permanent
    /// deletions, and how much of an Undo worked.
    private func details(_ r: CleanupRecord) -> [String] {
        var out: [String] = []
        if r.failed > 0 { out.append(String(localized: "\(r.failed) couldn't be removed")) }
        if r.undone {
            out.append(String(localized: "undone"))
        } else if r.restored > 0 {
            out.append(String(localized: "\(r.restored) of \(r.items) put back"))
        }
        if r.restoreFailed > 0 { out.append(String(localized: "\(r.restoreFailed) couldn't be put back")) }
        if Self.inTrashWithoutUndo(r, undoable: app.undo(for: r) != nil) {
            out.append(Self.trashEmptied(after: r, in: app.cleanups)
                ? String(localized: "the Trash was emptied since")
                : String(localized: "Put Back from the Trash in Finder"))
        }
        return out
    }

    private func counts(_ r: CleanupRecord) -> String {
        var parts: [String] = []
        if r.items > 0 {
            parts.append(r.kind == .optimize ? String(localized: "\(r.items) tasks") : String(localized: "\(r.items) items"))
        }
        if r.deleted > 0 { parts.append(String(localized: "\(r.deleted) deleted for good")) }
        return parts.isEmpty ? "—" : parts.joined(separator: " · ")
    }

    /// Moved to the Trash, not all put back, and no longer undoable here:
    /// from an earlier session, or one of more than ten moves ago.
    /// The Trash was emptied by MyMole after `r`, so nothing of it is there to put back.
    static func trashEmptied(after r: CleanupRecord, in all: [CleanupRecord]) -> Bool {
        all.contains { $0.kind == .trash && $0.date > r.date && $0.deleted > 0 }
    }

    static func inTrashWithoutUndo(_ r: CleanupRecord, undoable: Bool) -> Bool {
        !undoable && r.items > r.restored && r.kind?.movesToTrash != false
    }
}

extension PaneDescriptor {
    static let history = Self(
        title: { String(localized: "History") }, symbol: "clock.arrow.circlepath", group: .insight,
        refresh: { app, _ in (String(localized: "Refresh"), nil, { @MainActor in Task { await app.refreshHistory() } }) },
        view: { AnyView(HistoryView(app: $0)) }
    )
}
