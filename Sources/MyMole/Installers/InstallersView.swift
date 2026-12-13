import MyMoleDesign
import StorageKit
import SwiftUI

/// The Installers pane: disk images, packages, Xcode archives and device
/// software left in Downloads, Desktop, Documents, Homebrew's download cache
/// and Finder's device updates, and macOS installers in Applications. Nothing is
/// chosen for you; what you tick goes to the Trash, with Undo.
struct InstallersView: View {
    @Bindable var model: InstallersModel
    @State private var confirming = false
    @State private var opening = true
    private var showsScan: Bool { model.scanning || (opening && !model.trashing && model.needsScan) }
    /// Kept between panes and launches.
    @AppStorage("installers.filter") private var query = ""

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
        .paneToolbar("Installers", subtitle: "Disk images and packages left after installing") { tools }
        .actionConfirmation(
            String(localized: "Move \(model.chosen.count) installers to the Trash?"),
            isPresented: $confirming, action: .installers,
            big: ConfirmationSettings.isBig(bytes: model.chosenBytes, count: model.chosen.count),
            message: String(localized: "\(fmt(model.chosenBytes)). You can undo right after, or put them back from the Trash later.")
        ) { model.trashChosen() }
        .onAppear {
            model.scanIfNeeded()
            opening = false
        }
        .alert(model.problem ?? "", isPresented: Binding(get: { model.problem != nil }, set: { if !$0 { model.problem = nil } })) {
            Button("OK", role: .cancel) {}
        }
        .confirmationKeyboard(isPresented: Binding(get: { model.problem != nil }, set: { if !$0 { model.problem = nil } }))
    }

    @PaneToolsBuilder private var tools: [PaneTool] {
            PaneTool.menu("installers.folders", "Searched Folders", symbol: "folder", help: "The folders searched for installers") {
                Section("Looking in") {
                    ForEach(model.locations, id: \.path) { loc in
                        Menu(String(localized: "\(Breakable.path(loc.path).replacingOccurrences(of: "\u{200B}", with: "")) · \(loc.depth) levels deep")) {
                            FileMenuItems(paths: [loc.path], canOpen: false)
                        }
                    }
                }
                if let at = model.scannedAt {
                    Text("Last read \(at.formatted(.relative(presentation: .named)))")
                }
                Divider()
                Button("Add Folder…") { model.addFolder() }
                if !model.addedFolders.isEmpty {
                    Menu("Stop Looking In") {
                        ForEach(model.addedFolders.sorted(), id: \.self) { p in
                            Button((p as NSString).abbreviatingWithTildeInPath) { model.removeFolder(p) }
                        }
                    }
                }
            }
            if showsScan {
                PaneTool.button("installers.scan", "Stop", symbol: "stop.fill", help: "Stop looking; the last complete result stays") { model.stop() }
            } else {
                PaneTool.button("installers.scan", "Rescan", symbol: "arrow.clockwise", help: "Look for installers again") { model.scan() }
            }
    }

    // MARK: Header

    private var header: some View {
        DSPaneHeader {
            DSMetric(fmt(model.totalBytes), "in \(model.files.count) installers")
        } actions: {
            DSControlField("Filter installers", kind: .search) {
                DSFilterField(String(localized: "Filter by name or folder"), text: $query, conditions: true)
                    .frame(minWidth: 180, idealWidth: 280, maxWidth: .infinity)
                    .disabled(model.files.isEmpty)
            }
            DSControlField("Choose for removal", kind: .selfLabelled) {
                Button("Check All Results") { model.chooseAll() }
                    .disabled(model.files.isEmpty)
                    .fixedSize()
            }
        } strip: {
            if showsScan {
                DSRunningCapsule(
                    text: model.files.isEmpty ? String(localized: "Looking") : String(localized: "Looking again"), since: model.startedAt)
                if model.isStale, let ago {
                    DSCapsule("Showing results from \(ago)", symbol: "clock")
                }
                DSStripButton("Stop", symbol: "stop.fill") { model.stop() }
            } else if model.canStopMove || model.moveStopping {
                TrashMoveStatus(progress: model.moveProgress, stopping: model.moveStopping, canStop: model.canStopMove,
                                id: "installers", stop: model.stopMove)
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
            if model.hasIncomplete {
                DSCapsule("Some folders couldn't be read; sizes are at least this", symbol: "exclamationmark.triangle.fill", tint: .orange)
                    .help("Part of a package folder couldn't be read. The result isn't saved as complete.")
            }
            if !model.unreadableFolders.isEmpty {
                DSCapsule(
                    "\(model.unreadableFolders.count) folders couldn't be read",
                    symbol: "exclamationmark.triangle.fill", tint: .orange
                )
                .help(
                    "Installers in \(model.unreadableFolders.map { ($0 as NSString).abbreviatingWithTildeInPath }.joined(separator: ", ")) aren't shown. The result isn't saved as complete."
                )
            }
            Spacer(minLength: 0)
        }
        .contextualControls(
            "Review installers", detail: "Check All Results includes installers hidden by the filter. The checkbox above the list checks only listed results. Nothing moves until you confirm.")
    }

    private var ago: String? {
        model.scannedAt.map { $0.formatted(.relative(presentation: .named)) }
    }

    // MARK: Table

    struct Listed: Sendable {
        var rows: [FileRow] = []
        var paths = Set<String>()
    }

    private struct FilterKey: Hashable {
        let revision: UInt64
        let query: String
    }
    private var filterKey: FilterKey { FilterKey(revision: model.dashboardRevision, query: query) }

    nonisolated static func listed(_ files: [InstallerFile], query: String, keep: SharedKeep) -> Listed {
        let search = TextQuery(query).query
        var list = Listed()
        guard search.problems.isEmpty else { return list }
        if search.isEmpty {
            list.rows.reserveCapacity(files.count)
            list.paths.reserveCapacity(files.count)
        }
        let needsKind = search.terms.contains { if case .kind = $0.condition { return true }; return false }
        let needsHidden = search.terms.contains { if case .hidden = $0.condition { return true }; return false }
        var titles: [InstallerFile.Kind: String] = [:]
        for file in files {
            let (name, folder) = file.listParts
            guard search.text.isEmpty || search.text.matches(name, file.path) else { continue }
            if search.hasConditions {
                let kind = needsKind ? (file.isFolder ? Classifier.kind(ofFolder: name) : Classifier.kind(ofFile: name)) : nil
                let facts = SearchQuery.Facts(name: name, size: file.bytes, modified: file.modified, kind: kind,
                                              isFolder: file.isFolder, hidden: needsHidden && SearchQuery.isHidden(name: name, folder: folder))
                guard search.passes(facts) else { continue }
            }
            if titles[file.kind] == nil { titles[file.kind] = file.kind.title }
            var row = FileRow(id: file.path, name: name, size: file.bytes, modified: file.modified,
                              kind: titles[file.kind], location: folder, symbol: file.kind.symbol)
            keep.mark(&row)
            list.rows.append(row)
            list.paths.insert(file.path)
        }
        return list
    }

    private var table: some View {
        let key = filterKey
        let filtered = model.filtered
        return FileTable(
            rows: filtered.value.rows,
            columns: [.name, .size, .modified, .kind, .location],
            autosave: "installers.list",
            selection: $model.selection,
            marks: model.chosen,
            onToggleMark: { model.toggle($0) },
            onOpen: { FileActions.reveal($0) },
            onMark: { model.choose($0) },
            onSetMarks: { paths, checked in
                guard !model.trashing else { return }
                if checked { model.choose(paths) } else { model.chosen.subtract(paths) }
            },
            bulkChoicesEnabled: !model.trashing && filtered.matches(key),
            menu: { ids in menu(ids.compactMap { model.file(at: $0) }) })
        .task(id: key) {
            guard key == filterKey else { return }
            let (files, keep) = (model.files, model.keep)
            await filtered.update(count: files.count, inlineLimit: 64, key: key) {
                Self.listed(files, query: key.query, keep: keep)
            }
        }
        .dsEmptyOverlay(showing: filtered.value.rows.isEmpty) {
            if !model.files.isEmpty {
                if filtered.matches(key) { ContentUnavailableView.search(text: query) }
                else { DSLoading("Preparing the list…") }
            } else {
                if showsScan {
                    DSLoading("Looking for installers…")
                } else if model.scannedAt != nil, !model.unreadableFolders.isEmpty {
                    DSIncompleteEmpty(what: String(localized: "Installers"), unreadable: model.unreadableFolders) { model.scan() }
                } else if model.scannedAt != nil {
                    ContentUnavailableView(
                        String(localized: "No Installers"), systemImage: "opticaldisc",
                        description: Text("No disk images or installer packages in the searched folders."))
                } else {
                    CenterCard(symbol: "opticaldisc", title: "Installers", subtitle: "Finds .dmg, .iso, .pkg, .xip and .ipsw files, and macOS installers, left after installing.") {
                        Button("Start Scan") { model.scan() }.primaryAction()
                    }
                }
            }
        }
    }

    private func menu(_ picked: [InstallerFile]) -> [TableMenuEntry] {
        guard !picked.isEmpty else { return [] }
        var out: [TableMenuEntry] = [.quickLook, .divider]
        let unchosen = picked.filter { !model.chosen.contains($0.path) && !model.keep.protects($0.path) }
        if !unchosen.isEmpty {
            out.append(.action(unchosen.count == 1 ? String(localized: "Choose for Trash") : String(localized: "Choose \(unchosen.count) for Trash")) {
                model.choose(unchosen.map(\.path))
            })
        }
        if picked.contains(where: { model.chosen.contains($0.path) }) {
            out.append(.action(String(localized: "Unchoose")) { model.chosen.subtract(picked.map(\.path)) })
        }
        out.append(model.keep.menuEntry(picked.map(\.path), keep: model.keepAlways, stop: model.stopKeeping))
        if picked.count == 1 {
            let d = picked[0].modified
            out.append(.action(String(localized: "Choose All Changed On or Before \(d.listText)")) {
                model.choose(model.files.filter { $0.modified <= d }.map(\.path))
            })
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
                        + DSFilterField.hiddenNote(chosen: model.chosen, shown: model.filtered.value.paths), .lead)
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
                .disabled(model.trashBlocker != nil)
                .help(model.trashBlocker ?? "")
        }
    }
}

private extension InstallerFile {
    /// Split a scanner path once for matching, conditions and display.
    var listParts: (name: String, folder: String) {
        let bytes = path.utf8
        let separator = UInt8(ascii: "/")
        guard bytes.first == separator, bytes.last != separator,
              let slash = bytes.lastIndex(of: separator), slash != bytes.startIndex,
              bytes[bytes.index(before: slash)] != separator else { return (name, folder) }
        return (String(decoding: bytes[bytes.index(after: slash)...], as: UTF8.self),
                String(decoding: bytes[..<slash], as: UTF8.self))
    }
}

extension InstallerFile.Kind {
    var symbol: String {
        switch self {
        case .diskImage: "opticaldisc"
        case .package: "shippingbox"
        case .archive: "doc.zipper"
        case .firmware: "iphone"
        case .macOSInstaller: "macwindow"
        }
    }
}

private func fmt(_ b: Int64) -> String { ByteCountFormatter.string(fromByteCount: b, countStyle: .file) }

extension PaneDescriptor {
    static let installer = Self(
        title: { String(localized: "Installers") }, symbol: "opticaldisc", shortcut: "7", needsDiskAccess: true, hasSearch: true,
        fileModels: { [$0.installers] },
        busy: { $0.installers.scanning }, scannedAt: { $0.installers.scannedAt },
        scanState: { app in
            resultState(running: app.installers.scanning, scannedAt: app.installers.scannedAt, partial: !app.installers.unreadableFolders.isEmpty)
        },
        found: { $0.installers.totalBytes }, notificationOrder: 2, menuBarOrder: 2,
        dashboardFinds: { app in
            let model = app.installers
            let (files, keep) = (model.files, model.keep.kept)
            return DashboardFindSource(revision: model.dashboardRevision, count: files.count) {
                files.compactMap { file in
                    guard !keep.protects(file.path) else { return nil }
                    return Find(pane: .installer, path: file.path, name: file.name, bytes: file.bytes)
                }
            }
        },
        selectFind: { $0.installers.selection = [$1] },
        smartScan: .init(order: 1, job: { app, background, _ in
            let model = app.installers
            return .init(start: {
                if !model.scanning { model.scan(background: background) }
            }, wait: { await model.scanJob?.value })
        }, stop: { $0.installers.stop() }),
        refresh: { app, access in
            (String(localized: "Scan Again"), scanBlocker(access, busy: app.installers.scanning), { @MainActor in app.installers.scan() })
        },
        undo: { trashUndo($0.installers) },
        view: { AnyView(InstallersView(model: $0.installers)) }
    )
}
