import MyMoleDesign
import StorageKit
import SwiftUI

/// Header facts describe the whole result even when a query hides rows.
struct DeepCleanRows: Sendable {
    var table = CandidateRows<CleanCandidate>()
    var rows: [FileRow] { table.rows }
    var byPath: [String: CleanCandidate] { table.byPath }
    var runningCount = 0
    var busyCount = 0
    var sortCache: FileTable.SortCache?
}

/// The Deep Clean pane: caches, logs and tool downloads found by MyMole's
/// own rules, in one table. Safe items of apps that aren't running start
/// chosen; Review items, running apps' caches and kept items don't.
/// Everything chosen goes to the Trash, with Undo.
struct DeepCleanView: View {
    @Bindable var model: DeepCleanModel
    var openSystemClean: () -> Void = {}
    @State private var confirming = false
    @State private var showDevTools = false
    @State private var showCloud = false
    @State private var explaining: CleanCandidate?
    @State private var opening = true
    // The toolbar, status strip and empty state must agree even on the
    // layout pass before onAppear starts the automatic scan.
    private var showsScan: Bool { model.scanning || (opening && !model.trashing && model.needsScan) }
    /// Kept between panes and launches.
    @AppStorage("deepClean.filter") private var query = ""

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            table
        }
        .dsBottom(showing: !model.chosen.isEmpty, feedback: model.notice?.text) {
            actionBar
        } toast: {
            if let n = model.notice {
                DSUndoToast(text: n.text, canUndo: n.canUndo, undo: { model.undoTrash(run: n.undoRunID) }, dismiss: { model.dismissNotice() })
            }
        }
        .paneToolbar("Deep Clean", subtitle: "Caches, logs and tool downloads that rebuild themselves") { tools }
        .alert(
            explaining?.name ?? "", isPresented: Binding(get: { explaining != nil }, set: { if !$0 { explaining = nil } }),
            presenting: explaining
        ) { _ in
            Button("OK", role: .cancel) {}
        } message: { c in
            Text([
                String(localized: "Found by: \(c.reason)"), model.choiceReason(c), String(localized: "If it goes: \(c.consequence)"),
            ].joined(separator: "\n\n"))
        }
        .confirmationKeyboard(isPresented: Binding(get: { explaining != nil }, set: { if !$0 { explaining = nil } }))
        .actionConfirmation(
            String(localized: "Move \(fmt(model.chosenBytes)) to the Trash?"),
            isPresented: $confirming, action: .deepClean,
            big: confirming && ConfirmationSettings.isBig(bytes: model.chosenBytes, count: model.chosenCandidates.count),
            message: confirming ? confirmationText : ""
        ) { model.trashChosen() }
        .onAppear {
            model.scanIfNeeded()
            opening = false
            // A removal goes on when its pane is left; its count and Stop return with the pane.
            showDevTools = model.developerTools.removing
            showCloud = model.cloudDownloads.working
        }
        .liveRefresh(every: .seconds(5)) { await model.refreshActivity() }
        .onChange(of: model.chosen) { _, _ in confirming = false }
        .sheet(isPresented: $showDevTools) { DevToolsSheet(model: model.developerTools) }
        .sheet(isPresented: $showCloud) { CloudDownloadsSheet(model: model.cloudDownloads) }
    }

    private var confirmationText: String {
        let costs = Array(Set(model.chosenCandidates.map(\.consequence))).sorted()
        return String(localized: "\(model.chosen.count) items. You can undo right after, and the space is freed when you empty the Trash.")
            + "\n\n" + costs.joined(separator: "\n")
    }

    @PaneToolsBuilder private var tools: [PaneTool] {
        // System Clean exists only where MyMole may ask for root.
        if Edition.current.hasSystemTasks {
            PaneTool.button("deep-clean.system", "System Items", symbol: "lock.shield",
                            help: "System-wide caches need administrator rights; System Clean handles them") { openSystemClean() }
        }
        PaneTool.button("deep-clean.devtools", "Developer Tools…", symbol: "hammer",
                        help: "Docker, simulator runtimes, Android devices and virtual machines, as each tool lists them") { showDevTools = true }
        PaneTool.button("deep-clean.icloud", "iCloud Downloads…", symbol: "icloud.and.arrow.down",
                        help: "Files in iCloud Drive that are also downloaded to this Mac; removing a download keeps the file in iCloud") { showCloud = true }
        if showsScan {
            PaneTool.button("deep-clean.scan", "Stop", symbol: "stop.fill", help: "Stop scanning; the last complete result stays") { model.stop() }
        } else {
            PaneTool.button("deep-clean.scan", "Rescan", symbol: "arrow.clockwise", help: "Scan again") { model.scan() }
        }
    }

    // MARK: Header

    private var header: some View {
        DSPaneHeader {
            if showsPreview {
                DSMetric(fmt(model.previewBytes), "found so far in \(model.preview.count) items")
            } else {
                DSMetric(fmt(model.totalBytes), "found in \(model.candidates.count) items")
            }
        } actions: {
            DSControlField("Filter results", kind: .search) {
                DSFilterField(String(localized: "Filter by name or folder"), text: $query, conditions: true)
                    .frame(minWidth: 180, idealWidth: 280, maxWidth: .infinity)
                    .disabled(listed.isEmpty)
            }
            DSControlField("Choose for removal", kind: .selfLabelled) {
                Menu("Choose Items…") {
                    Button("Choose Safe Items") { model.chooseSafe() }
                    Button("Choose Everything") { model.choose(model.candidates.map(\.path)) }
                    Divider()
                    ForEach(CleanCategory.allCases.filter { model.bytes($0) > 0 }, id: \.self) { c in
                        Button("\(c.title) · \(fmt(model.bytes(c)))") { model.choose(category: c) }
                    }
                    Divider()
                    Button("Unchoose All") { model.chosen = [] }
                }
                .fixedSize()
                .disabled(model.candidates.isEmpty || !model.filtered.settled)
            }
        } strip: {
            if showsScan {
                DSRunningCapsule(
                    text: model.candidates.isEmpty ? String(localized: "Scanning") : String(localized: "Scanning again"),
                    since: model.scanning ? model.startedAt : nil)
                DSScanProgress(fraction: model.scanFraction)
                if model.isStale, let ago {
                    DSCapsule("Showing results from \(ago)", symbol: "clock")
                }
                DSStripButton("Stop", symbol: "stop.fill") { model.stop() }
            } else if model.trashing {
                TrashMoveStatus(progress: model.moveProgress, stopping: model.moveStopping, canStop: model.canStopMove,
                                id: "deep-clean", stop: model.stopMove)
            } else if model.lookingInTemporary {
                DSRunningCapsule(text: "Updating the list", since: nil)
                DSStripButton("Stop", symbol: "stop.fill") { model.stop() }
            } else if model.isStale {
                if let ago {
                    DSCapsule("From an earlier scan, \(ago)", symbol: "clock", tint: .orange)
                } else {
                    DSCapsule("From an earlier scan", symbol: "clock", tint: .orange)
                }
                DSStripButton("Scan Again", symbol: "arrow.clockwise") { model.scan() }
            } else if let ago {
                DSCapsule("Scanned \(ago)", symbol: "clock")
            }
            if !showsScan, model.temporaryInUse >= 100 << 20 {
                DSCapsule("\(fmt(model.temporaryInUse)) in temporary folders is in use", symbol: "hourglass")
                    .help(CleanRules.temporaryDays() == 0 ? "A running program is at work there. It's offered here once the program has left it alone."
                        : "Changed within the last \(CleanRules.temporaryDaysText()), or a running program is at work there. It's offered here once it has been left alone.")
            }
            let runningCount = model.filtered.value.runningCount
            if runningCount > 0 {
                DSStatusFact("\(runningCount) in use by running apps or tools", symbol: "app.badge")
                    .help("Not chosen automatically. Quit the app first for a clean result.")
            }
            let busy = model.filtered.value.busyCount
            if busy > 0 {
                DSStatusFact("\(busy) recently written", symbol: "clock")
                    .help("Not chosen automatically because something may still be using them.")
            }
            if !model.keep.paths.isEmpty {
                DSStatusFact("\(model.keep.paths.count) kept", symbol: "lock")
            }
            if model.hasIncomplete {
                DSCapsule("Some folders couldn't be read; sizes are at least this", symbol: "exclamationmark.triangle.fill", tint: .orange)
                    .help(
                        "Part of a cache couldn't be read. The result isn't saved as complete; give MyMole Full Disk Access or scan again.")
            }
            if !model.unreadablePlaces.isEmpty {
                DSCapsule(
                    "\(model.unreadablePlaces.count) places couldn't be read",
                    symbol: "exclamationmark.triangle.fill", tint: .orange
                )
                .help(
                    "What's in \(model.unreadablePlaces.map { ($0 as NSString).abbreviatingWithTildeInPath }.joined(separator: ", ")) isn't listed. The result isn't saved as complete; give MyMole Full Disk Access or scan again."
                )
            }
            Spacer(minLength: 0)
        } detail: {
            if let error = model.keepError {
                DSNotice(.critical, "Your keep list couldn't be read (\(error.description)). Nothing is moved until it can be.") {
                    Button("Try Again") { model.reloadKeepList() }
                    CopyErrorCodeButton(error.code)
                }
            }
            if let error = model.keepSaveError {
                DSNotice(
                    .critical,
                    "Your change to the keep list couldn't be saved (\(error.description)). Nothing is moved until it is saved or given up."
                ) {
                    Button("Try Again") { model.reloadKeepList() }
                    Button("Discard Change") { model.discardKeepChange() }
                    CopyErrorCodeButton(error.code)
                }
            }
        }
        .contextualControls(
            "Review cleanup results",
            detail: "Filtering only changes this list. Choose Items works across all scan results. Review ticked items before pressing Move to Trash.")
    }

    private var ago: String? {
        model.scannedAt.map { $0.formatted(.relative(presentation: .named)) }
    }

    // MARK: Table

    /// The first scan's finds while it runs, before anything else is listed.
    private var showsPreview: Bool { model.candidates.isEmpty && model.scanning && !model.preview.isEmpty }
    private var listed: [CleanCandidate] { showsPreview ? model.preview : model.candidates }

    private struct FilterKey: Hashable {
        let revision: UInt64
        let query: String
        let preview: Bool
    }

    private struct RowKind: Hashable {
        let category: CleanCategory
        let safety: CleanSafety
    }

    private static let tableID = "deepClean.list"
    nonisolated static let warmLimit = 10_000

    /// Only prepare an existing in-memory result. This never starts a scan,
    /// creates a hidden view, reads running apps or changes choices.
    static func prewarm(_ model: DeepCleanModel, query: String) async {
        guard !Task.isCancelled, !model.scanning, !model.trashing, !model.lookingInTemporary,
              (1...warmLimit).contains(model.candidates.count), !model.filtered.working else { return }
        let key = FilterKey(revision: model.rowsRevision, query: query, preview: false)
        guard !model.filtered.matches(key) else { return }
        await prepare(model, key: key, warming: true)
        guard !Task.isCancelled, model.rowsRevision == key.revision, model.filtered.matches(key) else { return }
        await model.filtered.value.sortCache?.warmVisibleResources()
    }

    private static func prepare(_ model: DeepCleanModel, key: FilterKey, warming: Bool) async {
        guard !Task.isCancelled, key.revision == model.rowsRevision else { return }
        let filtered = model.filtered
        guard filtered.working || !filtered.matches(key) else { return }
        let items = key.preview ? model.preview : model.candidates
        let (keep, projects) = (model.keep, model.keptInProjects)
        let (home, apps, tools) = (model.home, model.running, model.tools)
        let (at, quiet) = (model.scannedAt ?? .now, model.quiet)
        let order = FileTable.savedSort(for: tableID) ?? (column: .size, ascending: false)
        // On first entry, sort in the same worker as the projection. For
        // updates the coordinator needs the old rows to compute a diff.
        let prepareOrder = warming || (filtered.value.rows.isEmpty && items.count > 32)
        await filtered.update(count: items.count, inlineLimit: warming ? 0 : 32, key: key,
                              priority: warming ? .utility : .userInitiated) {
            let search = TextQuery(key.query)
            var result = DeepCleanRows()
            var labels: [RowKind: (title: String, consequence: String)] = [:]
            let review = String(localized: "Review")
            let table = CandidateRows(items, preview: key.preview) { item in
                let running = DeepCleanModel.inUse(item, home: home, apps: apps, tools: tools)
                let busy = at.timeIntervalSince(item.modified) < quiet
                if !key.preview {
                    if running { result.runningCount += 1 }
                    else if busy { result.busyCount += 1 }
                }
                guard search.isEmpty || search.matches(
                    texts: [item.name, item.path],
                    facts: SearchQuery.facts(path: item.path, size: item.bytes, modified: item.modified, isFolder: nil)
                ) else { return nil }
                let kind = RowKind(category: item.category, safety: item.safety)
                let text = labels[kind] ?? (title: item.category.title, consequence: item.consequence)
                if labels[kind] == nil { labels[kind] = text }
                return Self.row(item, keep: keep, projects: projects, running: running, justWritten: busy,
                                title: text.title, consequence: text.consequence, review: review)
            }
            result.table = table
            if !key.preview, !table.rows.isEmpty, table.rows.count <= warmLimit {
                result.sortCache = prepareOrder
                    ? FileTable.SortCache(rows: table.rows, column: order.column, ascending: order.ascending)
                    : FileTable.SortCache()
            }
            return result
        }
    }

    private var table: some View {
        let key = FilterKey(revision: model.rowsRevision, query: query, preview: showsPreview)
        let filtered = model.filtered
        let ready = filtered.matches(key)
        return FileTable(
            rows: filtered.value.rows,
            columns: [.name, .size, .modified, .kind, .location],
            titles: [.kind: String(localized: "Category")],
            autosave: Self.tableID,
            sortCache: filtered.value.sortCache,
            selection: $model.selection,
            // Found so far isn't offered for choosing: the list is complete first.
            marks: showsPreview ? nil : model.chosen,
            onToggleMark: { id in
                guard filtered.matches(key), filtered.value.byPath[id] != nil else { return }
                model.toggle(id)
            },
            onOpen: { if filtered.matches(key) { FileActions.reveal($0) } },
            onMark: showsPreview ? nil : { ids in
                guard filtered.matches(key) else { return }
                model.choose(ids.filter { filtered.value.byPath[$0] != nil })
            },
            onSetMarks: { paths, checked in
                guard !model.trashing, filtered.matches(key) else { return }
                if checked { model.choose(paths) } else { model.chosen.subtract(paths) }
            },
            bulkChoicesEnabled: !showsPreview && !model.trashing && ready,
            menu: { ids in
                guard filtered.matches(key) else { return [] }
                return menu(ids.compactMap { filtered.value.byPath[$0] })
            })
        .disabled(!filtered.settled)
        .task(id: key) { await Self.prepare(model, key: key, warming: false) }
        .dsEmptyOverlay(showing: filtered.value.rows.isEmpty) {
            if !listed.isEmpty && ready {
                ContentUnavailableView.search(text: query)
            } else if showsScan || !listed.isEmpty {
                DSLoading(showsScan ? String(localized: "Looking through caches and logs…") : String(localized: "Preparing the list…"))
            } else {
                if model.scannedAt != nil, !model.unreadablePlaces.isEmpty {
                    DSIncompleteEmpty(what: String(localized: "Caches or Logs"), unreadable: model.unreadablePlaces) { model.scan() }
                } else if model.scannedAt != nil {
                    ContentUnavailableView(
                        String(localized: "Nothing to Clean"), systemImage: "bubbles.and.sparkles",
                        description: Text("Your caches and logs are already tidy."))
                } else {
                    CenterCard(symbol: "sparkles", title: "Deep Clean", subtitle: "Finds caches, logs and tool downloads that apps rebuild by themselves.") {
                        Button("Start Scan") { model.scan() }.primaryAction()
                            .accessibilityIdentifier("deep-clean.start")
                    }
                }
            }
        }
    }

    nonisolated private static func row(_ c: CleanCandidate, keep: CleanKeepList, projects: CleanKeepList,
                                        running: Bool, justWritten: Bool, title: String, consequence: String, review: String) -> FileRow {
        let path = c.path as NSString
        var r = FileRow(
            id: c.path, name: c.title ?? path.lastPathComponent, size: c.bytes, modified: c.modified > .distantPast ? c.modified : nil,
            kind: title, location: path.deletingLastPathComponent, symbol: c.category.symbol,
            subtitle: consequence,
            tint: c.safety == .safe ? .systemGreen : .systemOrange)
        if keep.protects(c.path) {
            r.badge = String(localized: "Kept")
            r.badgeHelp = String(localized: "On your keep list; never cleaned")
            r.useSecondaryBadgeTint()
            r.canChoose = false
            r.choiceHelp = r.badgeHelp
        } else if projects.protects(c.path) {
            r.badge = String(localized: "Kept")
            r.badgeHelp = String(localized: "Kept in Projects, or holds something that is; never cleaned from here")
            r.useSecondaryBadgeTint()
            r.canChoose = false
            r.choiceHelp = r.badgeHelp
        } else if running {
            r.badge = String(localized: "Running")
            r.badgeHelp = String(localized: "The app is open. Quit it first for a clean result.")
            r.badgeTint = .systemOrange
        } else if justWritten {
            r.badge = String(localized: "In use")
            r.badgeHelp = String(
                localized:
                    "Written in the last few minutes, probably by something running in the background. Left unticked; tick it yourself if it can go."
            )
            r.badgeTint = .systemOrange
        } else if c.safety == .review {
            r.badge = review
            r.badgeHelp = c.reason
            r.badgeTint = .systemOrange
        }
        return r
    }

    private func menu(_ picked: [CleanCandidate]) -> [TableMenuEntry] {
        guard !picked.isEmpty else { return [] }
        var out: [TableMenuEntry] = [.quickLook]
        if picked.count == 1 { out.append(.action(String(localized: "Why This Was Found…")) { explaining = picked[0] }) }
        out.append(.divider)
        let unchosen = picked.filter { !model.chosen.contains($0.path) && !model.isKept($0.path) }
        if !unchosen.isEmpty {
            out.append(.action(unchosen.count == 1 ? String(localized: "Choose") : String(localized: "Choose \(unchosen.count)")) { model.choose(unchosen.map(\.path)) })
        }
        if picked.contains(where: { model.chosen.contains($0.path) }) {
            out.append(.action(String(localized: "Unchoose")) { model.chosen.subtract(picked.map(\.path)) })
        }
        let kept = picked.filter { model.keep.paths.contains($0.path) }
        if kept.isEmpty {
            out.append(.action(String(localized: "Always Keep")) { model.keepAlways(picked.map(\.path)) })
        } else {
            out.append(.action(String(localized: "Stop Keeping")) { model.stopKeeping(kept.map(\.path)) })
        }
        out.append(.divider)
        out += FileActions.menu(picked.map(\.path))
        return out
    }

    // MARK: Action bar

    private var actionBar: some View {
        DSActionBar {
            VStack(alignment: .leading, spacing: DS.Space.xxs) {
                HStack(spacing: DS.Space.sm) {
                    DSText(String(localized: "\(model.chosen.count.formatted()) chosen · \(fmt(model.chosenBytes))")
                        + (model.filtered.settled ? DSFilterField.hiddenNote(chosen: model.chosen, shown: model.filtered.value.byPath.keys) : ""), .lead)
                        .keepWhole()
                    Button(DS.clearChoice) { model.chosen = [] }
                        .accessibilityLabel("Clear the choice")
                }
                Label("Chosen items go to the Trash, and you can undo.", systemImage: "trash")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .labelStyle(.titleAndIcon)
            }
        } trailing: {
            Button("Move to Trash…") { confirming = true }
                .primaryAction()
                .disabled(!model.filtered.settled || model.trashBlocker != nil || model.keepError != nil)
                .help(model.keepError != nil ? String(localized: "The keep list couldn't be read") : model.trashBlocker ?? "")
        }
    }
}

extension CleanCategory {
    var symbol: String {
        switch self {
        case .appCaches: "archivebox"
        case .containerCaches: "shippingbox"
        case .logs: "doc.text"
        case .developerCaches: "hammer"
        case .downloads: "paperclip"
        case .devices: "iphone"
        case .archives: "archivebox.fill"
        case .temporary: "hourglass"
        }
    }
}

private func fmt(_ b: Int64) -> String { ByteCountFormatter.string(fromByteCount: b, countStyle: .file) }

extension PaneDescriptor {
    static let clean = Self(
        title: { String(localized: "Deep Clean") }, symbol: "sparkles", shortcut: "2", needsDiskAccess: true, hasSearch: true,
        fileModels: { [$0.deepClean] },
        busy: { $0.deepClean.scanning || $0.deepClean.trashing },
        scannedAt: { $0.deepClean.scannedAt },
        scanState: { app in
            let model = app.deepClean
            return resultState(running: model.scanning, scannedAt: model.scannedAt,
                               partial: !model.unreadablePlaces.isEmpty || model.hasIncomplete)
        },
        found: { $0.deepClean.totalBytes }, notificationOrder: 1, menuBarOrder: 0,
        dashboardFinds: { app in
            let model = app.deepClean
            let (candidates, keep, keptInProjects) = (model.candidates, model.keep, model.keptInProjects)
            return DashboardFindSource(revision: model.dashboardRevision, count: candidates.count) {
                candidates.compactMap { candidate in
                    guard !keep.protects(candidate.path), !keptInProjects.protects(candidate.path) else { return nil }
                    return Find(pane: .clean, path: candidate.path, name: candidate.name, bytes: candidate.bytes)
                }
            }
        },
        selectFind: { $0.deepClean.selection = [$1] },
        smartScan: .init(order: 0, job: { app, background, _ in
            let model = app.deepClean
            return .init(start: {
                if !model.scanning { model.scan(background: background) }
            }, wait: { await model.scanJob?.value })
        }, stop: { $0.deepClean.stop() }),
        refresh: { app, access in
            (String(localized: "Scan Again"), scanBlocker(access, busy: app.deepClean.scanning), { @MainActor in app.deepClean.scan() })
        },
        undo: { trashUndo($0.deepClean) },
        view: { app in AnyView(DeepCleanView(model: app.deepClean, openSystemClean: { app.pane = .systemClean })) }
    )
}
