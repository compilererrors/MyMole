import MyMoleDesign
import StorageKit
import SwiftUI

/// The Duplicates pane: files with the same content in the user's own
/// folders. The groups are on the left, the copies of the selected groups
/// on the right; what's ticked goes to the Trash, with Undo, and one copy
/// of every group always stays.
struct DuplicatesView: View {
    @Bindable var model: DuplicatesModel
    @Binding var show: DuplicatesShow
    @State private var confirming = false
    /// What the question before a move says, put together as it's asked.
    @State private var confirmation = ""
    @State private var sharing = false
    /// Kept between panes and launches.
    @AppStorage("duplicates.filter") private var query = ""

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    if !model.displayGroups.isEmpty {
                        DSListHeading("Duplicate groups", detail: "Names can differ; the full contents must match. Select a group to compare its copies.")
                    }
                    groups
                }.frame(minWidth: 300, maxWidth: .infinity)
                if !model.displayGroups.isEmpty {
                    Divider()
                    VStack(spacing: 0) {
                        DSListHeading("Copies in selected groups", detail: "Tick copies for removal. One copy always stays.")
                        copies
                    }.frame(minWidth: 320, maxWidth: .infinity)
                }
            }
            .animation(Motion.content, value: model.displayGroups.isEmpty)
        }
        .dsBottom(showing: !model.chosen.isEmpty, feedback: model.notice?.text) {
            DSActionBar {
                DSText(
                    String(localized: "\(model.chosen.count.formatted()) chosen · \(fmt(model.chosenBytes))")
                        + (filtered.settled ? DSFilterField.hiddenNote(chosen: model.chosen, shown: filtered.value.paths) : ""),
                    .lead)
            } trailing: {
                Button("Unchoose All") { model.chosen = [] }
                Button("Share Storage…") { sharing = true }
                    .disabled(model.trashBlocker != nil)
                    .help(model.trashBlocker ?? String(localized: "Keep every file, and let the chosen copies take no space of their own: each becomes a clone of the copy that stays"))
                Button("Move to Trash…") {
                    confirmation = confirmationMessage
                    confirming = true
                }
                .primaryAction()
                .disabled(model.trashBlocker != nil)
                .help(model.trashBlocker ?? String(localized: "Move the chosen copies to the Trash"))
            }
        } toast: {
            if let n = model.notice {
                DSUndoToast(text: n.text, canUndo: n.canUndo, undo: { model.undoTrash(run: n.undoRunID) }, dismiss: { model.dismissNotice() })
            }
        }
        .paneToolbar("Duplicates", subtitle: "Files with the same content in your own folders") { tools }
        .actionConfirmation(
            String(localized: "Move \(model.chosen.count) copies to the Trash?"),
            isPresented: $confirming, action: .duplicates,
            big: ConfirmationSettings.isBig(bytes: model.chosenBytes, count: model.chosen.count),
            message: confirmation
        ) { model.trashChosen() }
        .sheet(isPresented: $sharing) { ShareStorageSheet(model: model) }
    }

    private var confirmationMessage: String {
        var text = String(
            localized:
                "\(fmt(model.chosenBytes)). One copy of each file stays where it is. You can undo right after, or put them back from the Trash later."
        )
        let disks = model.keptOnDetachable
        if !disks.isEmpty {
            text += "\n\n" + String(localized: "The copy you keep is on \(disks.formatted(.list(type: .and))), which can be disconnected.")
        }
        let tags = model.tagsGoing
        if !tags.isEmpty {
            text += "\n\n" + String(localized: "Tags only the chosen copies have go with them: \(tags.formatted(.list(type: .and))).")
        }
        return text
    }

    @PaneToolsBuilder private var tools: [PaneTool] {
        DuplicatesShow.picker($show)
        PaneTool.menu("duplicates.folders", "Searched Folders", symbol: "folder", help: "The folders searched for duplicates") {
            Section("Looking in") {
                ForEach(model.roots, id: \.self) { root in
                    Menu(Breakable.path(root).replacingOccurrences(of: "\u{200B}", with: "")) {
                        FileMenuItems(paths: [root], canOpen: false)
                    }
                }
            }
        }
        if model.scanning {
            PaneTool.button("duplicates.scan", "Stop", symbol: "stop.fill", help: "Stop searching; the last complete result stays") { model.stop() }
        } else {
            PaneTool.button("duplicates.scan", "Search Again", symbol: "arrow.clockwise", help: "Search for duplicates again") { model.scan() }
        }
    }

    private var header: some View {
        DSPaneHeader {
            DSMetric(
                fmt(model.spareBytes), "in spare copies of \(model.displayGroups.count) files")
        } actions: {
            DSControlField("Filter duplicate groups", kind: .search) {
                DSFilterField(String(localized: "Filter by name or folder"), text: $query, conditions: true)
                    .frame(minWidth: 180, idealWidth: 280, maxWidth: .infinity)
                    .disabled(model.displayGroups.isEmpty)
            }
            DSControlField("Choose copies for removal", kind: .selfLabelled) {
                Menu("Choose Copies") {
                    Button("All but the Newest") { model.chooseAll(keeping: .newest) }
                    Button("All but the Oldest") { model.chooseAll(keeping: .oldest) }
                    Button("All but the Copy in a Folder…") { model.chooseKeepingCopiesIn() }
                }
                .disabled(model.groups.isEmpty || model.scanning)
                .help("In the selected files, or in all when none is selected")
                .fixedSize()
            }
        } strip: {
            if model.scanning {
                DSRunningCapsule(text: stepText, since: model.startedAt)
                if let s = model.step, s.phase == .comparing, s.total > 0 { DSScanProgress(fraction: Double(s.done) / Double(s.total)) }
                DSStripButton("Stop", symbol: "stop.fill") { model.stop() }
                if model.groups.isEmpty, !model.preview.isEmpty {
                    DSCapsule("Results so far · choosing is available when the search finishes", symbol: "eye")
                }
            } else if model.canStopMove || model.moveStopping {
                TrashMoveStatus(progress: model.moveProgress, stopping: model.moveStopping, canStop: model.canStopMove,
                                id: "duplicates", stop: model.stopMove)
            } else if let at = model.scannedAt {
                DSCapsule("Searched \(at.formatted(.relative(presentation: .named)))", symbol: "clock")
            }
            Menu {
                Section("Searched folders") {
                    ForEach(model.roots, id: \.self) { r in
                        Menu((r as NSString).abbreviatingWithTildeInPath) {
                            FileMenuItems(paths: [r], canOpen: false)
                            if model.addedRoots.contains(r) {
                                Divider()
                                Button(String(localized: "Stop Searching \((r as NSString).abbreviatingWithTildeInPath)")) {
                                    model.removeRoot(r)
                                }
                            }
                        }
                    }
                }
                Button("Add Folder…") { model.addRoot() }
                Section("Smallest file") {
                    ForEach(DuplicatesModel.minimums, id: \.self) { m in
                        Toggle(fmt(m), isOn: Binding(get: { model.minimum == m }, set: { if $0 { model.setMinimum(m) } }))
                    }
                }
            } label: {
                Label("\(model.roots.count) folders · files of \(fmt(model.minimum)) and more", systemImage: "ruler")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .disabled(model.scanning || model.trashing)
            .help(
                "Smaller files, hidden files, apps and libraries (Photos, Music), Git repositories and dependency folders are left out, and so are cloud files that aren't downloaded. A folder inside another is searched once."
            )
            if model.uncompared > 0 {
                DSCapsule(
                    "\(model.uncompared) files couldn't be compared",
                    symbol: "exclamationmark.triangle.fill", tint: .orange
                )
                .help(
                    "They couldn't be read through, or changed while they were read, so whether they have copies isn't known. Search again to try them."
                )
            }
            if !model.excludedRoots.isEmpty {
                DSCapsule("\(model.excludedRoots.count) search folders excluded for safety", symbol: "shield", tint: .orange)
                    .help(model.excludedRoots.map { ($0 as NSString).abbreviatingWithTildeInPath }.joined(separator: "\n"))
            }
            if !model.unreadable.isEmpty {
                DSCapsule(
                    "\(model.unreadable.count) folders couldn't be read",
                    symbol: "exclamationmark.triangle.fill", tint: .orange
                )
                .help(model.unreadable.map { ($0 as NSString).abbreviatingWithTildeInPath }.joined(separator: ", "))
            }
        }
        .contextualControls(
            "Review duplicate copies",
            detail:
                "Filter by name or folder. Choose Copies applies to selected groups, or all groups when none is selected; one copy always stays."
        )
    }

    private var stepText: String {
        switch model.step?.phase {
        case .waiting: String(localized: "Waiting for a scan slot")
        case .comparing:
            String(localized: "Comparing files: \((model.step?.done ?? 0).formatted()) of \((model.step?.total ?? 0).formatted())")
        case .listing: String(localized: "Listing files: \((model.step?.done ?? 0).formatted())")
        case nil: String(localized: "Preparing search")
        }
    }

    // MARK: Lists

    /// The groups matching the filter with their table rows, worked out off
    /// the main thread once per change of the groups or the filter. The body
    /// reads them as they are: a selection change or a tick builds no row,
    /// and the table is handed the rows it already shows.
    struct Listed: Sendable {
        var groups: [DuplicateGroup] = []
        var rows: [FileRow] = []
        /// Every copy in them.
        var paths = Set<String>()
    }

    private var filtered: OffMain<Listed> { model.filtered }
    private var listed: Listed { model.displayGroups.isEmpty ? Listed() : filtered.value }
    private var shown: [DuplicateGroup] { listed.groups }

    private var filterKey: FilterKey { FilterKey(revision: model.groupsRevision, query: query) }

    private struct FilterKey: Hashable {
        let revision: UInt64
        let query: String
    }

    nonisolated static func listed(_ groups: [DuplicateGroup]) -> Listed {
        Listed(groups: groups, rows: groups.map { g in
            FileRow(
                id: g.id, name: g.files[0].name, size: g.bytes, freeable: g.spare, items: g.files.count, symbol: "doc.on.doc",
                subtitle: String(localized: "\(g.files.count) copies · \(folders(g))"))
        }, paths: Set(groups.flatMap { $0.files.map(\.path) }))
    }

    private var groups: some View {
        FileTable(
            rows: listed.rows,
            columns: [.name, .freeable, .items, .size],
            hiddenByDefault: [.size],
            titles: [.items: String(localized: "Copies"), .size: String(localized: "Each")],
            autosave: "duplicates.groups",
            defaultSort: .freeable,
            selection: $model.selection,
            marks: nil,
            onOpen: { ids in FileActions.reveal(pathsInGroups(ids)) },
            menu: { ids in FileActions.menu(pathsInGroups(ids), canOpen: false) },
            filePaths: pathsInGroups)
        .task(id: filterKey) {
            let key = filterKey
            let (groups, query) = (model.displayGroups, query)
            let search = TextQuery(query)
            await filtered.update(count: groups.count, inlineLimit: 0, key: key) {
                Self.listed(search.isEmpty ? groups : groups.filter { g in
                    g.files.contains {
                        search.matches(texts: [$0.name, $0.path], facts: SearchQuery.facts(path: $0.path, size: g.length, modified: $0.modified, isFolder: false))
                    }
                })
            }
        }
        .dsEmptyOverlay(showing: shown.isEmpty || model.displayGroups.isEmpty) {
            if !model.displayGroups.isEmpty {
                if filtered.matches(filterKey) { ContentUnavailableView.search(text: query) }
                else { DSLoading("Preparing the list…") }
            } else {
                if model.scanning {
                    DSLoading("Searching for duplicates…")
                } else if model.scannedAt != nil, !model.unreadable.isEmpty {
                    DSIncompleteEmpty(what: String(localized: "Duplicates"), unreadable: model.unreadable) { model.scan() }
                } else if model.scannedAt != nil, model.uncompared > 0 {
                    CenterCard(symbol: "exclamationmark.triangle", title: "Search Incomplete", subtitle: "Some files couldn't be compared, so this search can't confirm that there are no duplicates.") {
                        Button("Search Again") { model.scan() }.primaryAction()
                    }
                } else if model.scannedAt != nil, !model.excludedRoots.isEmpty {
                    CenterCard(symbol: "shield", title: "Search Areas Excluded", subtitle: "App libraries, dependency folders, hidden folders and Git repositories are excluded. Add a folder of personal files to search there.") {
                        Button("Add Folder…") { model.addRoot() }.primaryAction()
                    }
                } else if model.scannedAt != nil {
                    ContentUnavailableView(
                        String(localized: "No Duplicates"), systemImage: Pane.duplicates.symbol,
                        description: Text("No two files of \(fmt(model.minimum)) or more in the searched folders have the same content."))
                } else {
                    CenterCard(symbol: Pane.duplicates.symbol, title: model.attempted ? "Search Stopped" : "Duplicates", subtitle: "Finds files with the same content in Desktop, Documents, Downloads, Movies, Music and Pictures. Files are only read.") {
                        Button(model.attempted ? String(localized: "Search Again") : String(localized: "Start Search")) { model.scan() }.primaryAction()
                    }
                }
            }
        }
    }

    private var copies: some View {
        let byPath = Dictionary(model.shownGroups.flatMap { g in g.files.map { ($0.path, g) } }, uniquingKeysWith: { a, _ in a })
        return FileTable(
            rows: model.shownGroups.flatMap { g in
                g.files.map { f in
                    var r = FileRow(id: f.path, name: f.name, size: g.bytes, modified: f.modified, location: f.folder, symbol: "doc")
                    let clones = g.clones(of: f.path)
                    if g.tagsDiffer {
                        r.badge = String(localized: "Tags differ")
                        r.badgeTint = .systemOrange
                        r.badgeHelp = f.tags.isEmpty
                            ? String(localized: "This copy has no tags; other copies do. Choose which one stays.")
                            : String(localized: "Tagged \(f.tags.formatted(.list(type: .and))); other copies are tagged differently. Choose which one stays.")
                    } else if let frees = g.sharedOutside(f.path) {
                        r.badge = String(localized: "Shared")
                        r.badgeTint = .systemGray
                        r.badgeHelp = String(localized: "Shares its space with a file outside this list: moving it frees about \(fmt(frees)).")
                    } else if clones > 0 {
                        r.badge = String(localized: "Clone")
                        r.badgeTint = .systemGray
                        r.badgeHelp = String(localized: "Shares its space with \(clones) other copies here: moving it frees space only when they all go.")
                    }
                    model.keep.mark(&r)
                    r.bulkCheckable = f.path != g.files.last?.path
                    if model.scanning {
                        r.canChoose = false
                        r.choiceHelp = String(localized: "Wait for the search to finish before choosing copies.")
                    }
                    return r
                }
            },
            columns: [.name, .location, .modified, .size],
            hiddenByDefault: [.size],
            autosave: "duplicates.copies",
            defaultSort: .name,
            selection: $model.fileSelection,
            marks: model.scanning ? nil : model.chosen,
            onToggleMark: { model.toggle($0) },
            onOpen: { FileActions.reveal($0) },
            onMark: { model.choose($0) },
            onSetMarks: { model.setListedCopies($0, checked: $1) },
            bulkChoiceHelp: String(localized: "Check extra copies in this list. The newest copy in each group stays unchecked, and protected copies stay. Unchecking clears this list only; nothing is moved."),
            menu: { ids in
                let paths = ids.filter { byPath[$0] != nil }
                return [
                    .quickLook,
                    .divider,
                    paths.contains(where: { !model.chosen.contains($0) })
                        ? .action(String(localized: "Choose for Removal")) { model.choose(paths) }
                        : .action(String(localized: "Unchoose")) { model.chosen.subtract(paths) },
                    model.keep.menuEntry(paths, keep: model.keepAlways, stop: model.stopKeeping),
                    .divider,
                ] + FileActions.menu(paths)
            })
        .overlay {
            if model.shownGroups.isEmpty, !model.displayGroups.isEmpty {
                ContentUnavailableView(
                    String(localized: "No File Selected"), systemImage: "doc.on.doc",
                    description: Text("Select a file on the left to see its copies."))
            }
        }
    }

    private func pathsInGroups(_ ids: [String]) -> [String] {
        let selected = Set(ids)
        return model.displayGroups.filter { selected.contains($0.id) }.flatMap { $0.files.map(\.path) }
    }

    /// "Documents, Downloads": the folders a group's copies are in, by name.
    nonisolated private static func folders(_ g: DuplicateGroup) -> String {
        var seen: [String] = []
        for f in g.files {
            let name = (f.folder as NSString).lastPathComponent
            if !seen.contains(name) { seen.append(name) }
        }
        return seen.prefix(3).joined(separator: ", ") + (seen.count > 3 ? "…" : "")
    }
}

private func fmt(_ b: Int64) -> String { ByteCountFormatter.string(fromByteCount: b, countStyle: .file) }

extension PaneDescriptor {
    static let duplicates = Self(
        title: { String(localized: "Duplicates") }, symbol: "doc.on.doc", needsDiskAccess: true, hasSearch: true,
        fileModels: { [$0.duplicates, $0.similar] },
        busy: { $0.duplicates.scanning || $0.duplicates.trashing || $0.similar.scanning || $0.similar.trashing },
        scannedAt: { $0.duplicates.scannedAt },
        scanState: { app in
            let model = app.duplicates
            return resultState(running: model.scanning, scannedAt: model.scannedAt,
                               partial: !model.unreadable.isEmpty || model.uncompared > 0 || !model.excludedRoots.isEmpty)
        },
        found: { $0.duplicates.spareBytes }, notificationOrder: 3,
        smartScan: .init(order: 2, job: { app, background, requestedAt in
            let model = app.duplicates
            return .init(start: {
                if !model.scanning, model.scannedAt.map({ $0 < requestedAt }) ?? true {
                    model.scan(background: background)
                }
            }, wait: { await model.scanJob?.value })
        }, stop: { $0.duplicates.stop() }),
        refresh: { app, access in
            if app.duplicatesShow == .similar {
                return (String(localized: "Search Again"), scanBlocker(access, busy: app.similar.scanning), { @MainActor in app.similar.scan() })
            }
            return (String(localized: "Search Again"), scanBlocker(access, busy: app.duplicates.scanning), { @MainActor in app.duplicates.scan() })
        },
        undo: { app in
            app.duplicatesShow.undoAction(identical: app.duplicates, similar: app.similar)
                .map { (String(localized: "Undo Move to Trash"), $0) }
        },
        view: { model in
            @Bindable var app = model
            return AnyView(DuplicatesPane(duplicates: app.duplicates, similar: app.similar, show: $app.duplicatesShow))
        }
    )
}
