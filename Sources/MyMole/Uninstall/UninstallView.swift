import MyMoleDesign
import AppKit
import PrivilegedKit
import StorageKit
import SwiftUI

/// The apps on the Mac, as cards. Click one to uninstall it; ⌘-click,
/// or click once some are chosen, to choose several and uninstall them
/// together. Apps dropped on the pane or on MyMole's icon open the same
/// way, wherever they are; one on a mounted disk image offers its image.
/// macOS's own apps, shown when asked for, can only be reset.
struct UninstallView: View {
    @FocusState private var focusedApp: String?
    /// Tiles per row, not the grid's width: a width kept here changed on
    /// every frame of a resize and evaluated the pane again.
    @State private var gridColumns = 5
    @Environment(\.palette) private var palette
    @Bindable var model: AppsModel
    let orphans: OrphansModel
    var selfRemoval: SelfRemovalModel?
    /// Kept between panes and launches.
    @AppStorage("uninstall.filter") private var query = ""
    @State private var selected: AppBundle?
    @State private var showOrphans = false
    @State private var showCopies = false
    @State private var showPackages = false
    /// Apps chosen to uninstall together.
    @State private var picked = Set<String>()
    @State private var batch: BatchRequest?
    @State private var dropTargeted = false
    /// Apps running now, by path, for the "Open" mark.
    @State private var runningPaths = Set<String>()
    @AppStorage("uninstall.sort") private var sort: Sort = .size
    @AppStorage(Self.showMacOSKey) private var showMacOS = false
    /// A table instead of icons, to compare many apps and choose them with the keyboard.
    @AppStorage("uninstall.asList") private var asList = false
    @State private var tableSelection = Set<String>()
    @State private var projected = OffMain<AppPresentation>(AppPresentation())
    @State private var pins = PinnedItems.shared
    @State private var presentedFilter: FilterKey?
    /// Tall enough for the panel to repeat the toolbar's two searches.
    @State private var roomy = true

    /// Below this pane height the panel leaves Left by Removed Apps and App
    /// Copies & Integrations to the toolbar, so the grid keeps its rows.
    static let roomyHeight: CGFloat = 700

    static let showMacOSKey = "uninstall.showMacOS"

    struct BatchRequest: Identifiable {
        let id = UUID()
        let apps: [AppBundle]
    }

    enum Sort: String, CaseIterable, Identifiable, Sendable {
        case size, name
        var id: String { rawValue }
        var title: String { self == .size ? String(localized: "Size") : String(localized: "Name") }
    }

    private struct FilterKey: Equatable {
        let revision: UInt64
        let running: Set<String>
        let asList: Bool
        let query: String
        let sort: Sort
        let showMacOS: Bool
        let pinned: Set<String>
    }

    private var filterKey: FilterKey {
        FilterKey(revision: model.appListRevision, running: runningPaths, asList: asList, query: query, sort: sort, showMacOS: showMacOS, pinned: pins.paths)
    }
    private var hiddenMacOS: Int { projected.value.hiddenMacOS }
    private var filtered: [AppBundle] { projected.value.apps }

    nonisolated static func project(_ apps: [AppBundle], query: String, sort: Sort, showMacOS: Bool) -> [AppBundle] {
        let search = TextQuery(query)
        let matching = apps.filter { (showMacOS || !$0.isProtected) && search.matches($0.name) }
        return switch sort {
        case .size: matching.sorted {
            if $0.sizePending != $1.sizePending { return !$0.sizePending }
            if $0.bytes != $1.bytes { return $0.bytes > $1.bytes }
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.path < $1.path : order == .orderedAscending
        }
        case .name: matching.sorted {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.path < $1.path : order == .orderedAscending
        }
        }
    }

    private var pickedApps: [AppBundle] { picked.compactMap { projected.value.byPath[$0] }.sorted { $0.path < $1.path } }

    /// Selection and dialogs reuse the prepared list until its inputs change.
    var body: some View { page(filtered) }

    private func header(_ filtered: [AppBundle]) -> some View {
        DSPaneHeader {
            if model.apps.isEmpty && model.loading {
                DSMetric("—", "apps · finding the first results…")
            } else if projected.value.measuring {
                DSMetric(filtered.count.formatted(), "\(filtered.count) apps · measuring sizes…")
            } else {
                DSMetric(filtered.count.formatted(), "\(filtered.count) apps · \(ByteSize.format(projected.value.totalBytes)) on disk")
            }
        } actions: {
            DSControlField("Filter apps", kind: .search) {
                DSFilterField(String(localized: "Filter by app name"), text: $query).frame(minWidth: 180, idealWidth: 280, maxWidth: .infinity)
            }
            DSControlField("Sort apps by", kind: .labelled) {
                Picker("Sort By", selection: $sort) {
                    ForEach(Sort.allCases) { Text($0.title).tag($0) }
                }
                .labelsHidden()
                .fixedSize()
            }
            DSControlField("Show apps as", kind: .selfLabelled) {
                Picker("Show As", selection: $asList) {
                    Text("Icons").tag(false)
                    Text("List").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
            }
            DSControlField("App scope", kind: .selfLabelled) {
                Toggle("Include macOS apps", isOn: $showMacOS)
                    .toggleStyle(.checkbox)
                    .fixedSize()
                    .help("macOS apps stay installed; only resetting their caches and settings is offered.")
            }
            if roomy {
                DSControlField("Removed apps", kind: .selfLabelled) {
                    Button("Left by Removed Apps…", systemImage: "folder.badge.questionmark") { showOrphans = true }
                        .help("Find caches, settings and data left after an app was deleted in Finder")
                }
                DSControlField("Copies and test builds", kind: .selfLabelled) {
                    Button("App Copies & Integrations…", systemImage: "square.on.square") { showCopies = true }
                        .help("Find other versions, test builds and apps that declare menu integrations")
                }
            }
        } strip: {
            if model.loading {
                DSRunningCapsule(text: "Updating the list", since: nil)
                DSStripButton("Stop", symbol: "stop.fill") { model.stop() }
            } else if projected.working {
                DSRunningCapsule(text: "Preparing the list…", since: nil)
            } else if model.isStale {
                DSCapsule("From an earlier listing", symbol: "clock", tint: .orange)
            } else if let measured = model.scannedAt {
                DSStatusFact("Sizes measured \(measured.formatted(.relative(presentation: .named)))", symbol: "clock")
                    .help("Sizes come from the last scan. Running status updates live; Reload measures sizes again.")
            }
            if hiddenMacOS > 0 {
                DSStatusFact("\(hiddenMacOS) apps of macOS hidden", symbol: "eye.slash")
            }
            if !model.unreadableFolders.isEmpty {
                DSCapsule(
                    "\(model.unreadableFolders.count) folders couldn't be read",
                    symbol: "exclamationmark.triangle.fill", tint: .orange
                )
                .help(
                    "Apps in \(model.unreadableFolders.map { ($0 as NSString).abbreviatingWithTildeInPath }.joined(separator: ", ")) aren't listed."
                )
            }
        } detail: {
            if let problem = model.undoProblem {
                DSNotice(.warning, problem.text) {
                    if model.undoNeedsAutomation {
                        Button("Automation Settings…") { FinderAppTrash.openSettings() }
                    }
                    CopyErrorCodeButton(problem.code)
                    Button("Dismiss") { model.dismissNotice() }
                }
            }
            if !model.systemProblems.isEmpty {
                let problems = model.systemProblems.map { (path: $0.path, reason: $0.reason) }
                DSNotice(.warning, problemText(problems)) {
                    Button("Copy") { copyProblems(problems) }
                    Button("Dismiss") { model.dismissSystemProblems() }
                        .accessibilityLabel("Dismiss these problems")
                }
            }
        }
        .contextualControls(
            "Find an app",
            detail:
                "Click an app to review it. ⌘-click starts a batch choice; further clicks add or remove apps. Apps and the leftovers you review go to the Trash."
        )
    }

    private func page(_ filtered: [AppBundle]) -> some View {
        VStack(spacing: 0) {
            header(filtered)
            Divider()
            Group {
                if model.apps.isEmpty && model.loading {
                    DSLoading("Finding your apps…")
                } else if filtered.isEmpty && presentedFilter != filterKey {
                    DSLoading("Preparing the list…")
                } else if filtered.isEmpty {
                    if query.isEmpty, !model.unreadableFolders.isEmpty {
                        DSIncompleteEmpty(what: String(localized: "Apps"), unreadable: model.unreadableFolders) { model.load() }
                    } else if query.isEmpty {
                        ContentUnavailableView(
                            "No Apps Found", systemImage: "app.dashed", description: Text("Drop an app here to uninstall it."))
                    } else {
                        ContentUnavailableView.search(text: query)
                    }
                } else if asList && projected.value.rows.isEmpty {
                    DSLoading("Preparing the list…")
                } else if asList {
                    appTable()
                } else {
                    appGrid(filtered)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onGeometryChange(for: Bool.self) { [tall = Self.roomyHeight] in $0.size.height >= tall } action: { roomy = $0 }
        .overlay {
            if dropTargeted {
                RoundedRectangle(cornerRadius: Theme.radius, style: .continuous)
                    .strokeBorder(palette.accent.color, style: StrokeStyle(lineWidth: 3, dash: [8, 6]))
                    .padding(DS.Space.sm)
                    .allowsHitTesting(false)
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            model.open(urls)
            return true
        } isTargeted: {
            dropTargeted = $0
        }
        .paneToolbar("Uninstall", subtitle: "\(filtered.count) apps · leftovers go to the Trash too") {
            PaneTool.button("uninstall.orphans", "Left by Removed Apps…", symbol: "folder.badge.questionmark",
                            help: "Caches, settings and data of apps that aren't on this Mac any more") { showOrphans = true }
            PaneTool.button("uninstall.copies", "App Copies & Integrations…", symbol: "square.on.square",
                            help: "Find other versions, test builds and apps that declare menu integrations") { showCopies = true }
            PaneTool.button("uninstall.packages", "Installed Packages…", symbol: "shippingbox",
                            help: "What Homebrew and installer packages put on the Mac, to look at") { showPackages = true }
            PaneTool.button("uninstall.reload", "Reload", symbol: "arrow.clockwise", help: "Reload the app list",
                            enabled: !model.loading) { model.load() }
        }
        .dsBottom(showing: !picked.isEmpty, feedback: model.notice?.text) {
            DSActionBar {
                DSText(
                    "\(pickedApps.count) apps chosen · \(ByteSize.format(pickedApps.reduce(0) { $0 + $1.bytes }))",
                    .lead)
            } trailing: {
                Button("Unchoose All") { picked = [] }
                Button("Uninstall \(pickedApps.count.formatted())…") { batch = BatchRequest(apps: pickedApps) }
                    .primaryAction()
                    .disabled(pickedApps.isEmpty || model.uninstalling)
            }
        } toast: {
            if let n = model.notice {
                DSUndoToast(text: n.text, canUndo: model.canUndo(n), undo: { model.undoLatest(target: n.undoTarget) }, dismiss: { model.dismissNotice() })
            }
        }
        .onAppear { pins.refresh(); model.loadIfNeeded() }
        .task(id: filterKey) {
            let key = filterKey
            let apps = model.apps
            let ownPath = apps.first(where: model.isSelf)?.path
            await projected.update(count: apps.count, inlineLimit: 128) {
                AppPresentation(apps, query: key.query, sort: key.sort, showMacOS: key.showMacOS,
                                asList: key.asList, running: key.running, ownPath: ownPath, pinned: key.pinned)
            }
            if !Task.isCancelled { presentedFilter = key }
        }
        .sheet(item: $selected) { item in
            if model.isSelf(item), let selfRemoval {
                SelfRemovalSheet(model: selfRemoval)
            } else {
                UninstallSheet(model: model, app: item)
            }
        }
        .sheet(item: $batch) { request in
            BatchUninstallSheet(model: model, apps: request.apps) { picked = [] }
        }
        .sheet(item: $model.droppedImage) { item in
            DiskImageSheet(model: model, item: item)
        }
        .sheet(isPresented: $showPackages) { PackagesSheet() }
        .sheet(isPresented: $showCopies) { AppCopiesSheet(apps: model) }
        .sheet(isPresented: $showOrphans) {
            OrphansSheet(model: orphans, apps: model)
        }
        .onChange(of: orphans.requested, initial: true) { _, asked in
            guard asked else { return }
            orphans.requested = false
            showOrphans = true
        }
        .onChange(of: model.dropped, initial: true) { _, apps in
            guard !apps.isEmpty else { return }
            model.dropped = []
            if apps.count == 1, let app = apps.first {
                selected = app
            } else {
                batch = BatchRequest(apps: apps.filter { !$0.isProtected })
            }
        }
        .onChange(of: model.appListRevision) {
            if !picked.isEmpty { picked.formIntersection(Set(model.apps.map(\.path))) }
        }
        .liveRefresh { readRunning() }
        .liveRefresh(every: .seconds(20), events: .volumes) { await model.refreshInventoryIfChanged() }
    }

    /// The apps as a table: name, size, version, where it is and whether
    /// it's open. Ticks choose apps to uninstall together; opening a row
    /// opens the same sheet a card does.
    private func appTable() -> some View {
        let byPath = projected.value.byPath
        return FileTable(
            rows: projected.value.rows,
            columns: [.name, .size, .kind, .location],
            titles: [.kind: String(localized: "Version")],
            autosave: "uninstall.table",
            selection: $tableSelection,
            marks: picked,
            onToggleMark: { id in byPath[id].map(toggle) },
            onOpen: { ids in
                let chosen = ids.compactMap { byPath[$0] }.filter { !$0.sizePending }
                if chosen.count == 1 { selected = chosen[0] } else if !chosen.isEmpty { batch = BatchRequest(apps: chosen.filter { !$0.isProtected }) }
            },
            onMark: { ids in for a in ids.compactMap({ byPath[$0] }) where !picked.contains(a.path) { toggle(a) } },
            onSetMarks: { ids, checked in
                let eligible = ids.compactMap { byPath[$0] }.filter { !$0.isProtected && !$0.sizePending }.map(\.path)
                if checked { picked.formUnion(eligible) } else { picked.subtract(eligible) }
            },
            menu: { ids in
                let chosen = ids.compactMap { byPath[$0] }.filter { !$0.sizePending }
                guard let first = chosen.first else { return [] }
                return [
                    .action(chosen.allSatisfy { pins.contains($0.path) } ? String(localized: "Unpin") : String(localized: "Pin")) {
                        let paths = chosen.map(\.path)
                        pins.set(paths, pinned: !paths.allSatisfy(pins.contains))
                    },
                    .action(chosen.count == 1 ? (first.isProtected ? String(localized: "Reset…") : String(localized: "Uninstall…")) : String(localized: "Uninstall \(chosen.count)…")) {
                        if chosen.count == 1 { selected = first } else { batch = BatchRequest(apps: chosen.filter { !$0.isProtected }) }
                    },
                    .divider,
                ] + FileActions.menu(chosen.map(\.path), canOpen: false)
            })
    }

    private func appGrid(_ filtered: [AppBundle]) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: DS.Size.appTileMinimum), spacing: Theme.gap)], spacing: Theme.gap) {
                    ForEach(filtered) { item in
                        Button {
                            click(item)
                        } label: {
                            card(item)
                        }
                        .buttonStyle(.plain)
                        .simultaneousGesture(DragGesture(minimumDistance: 0).onChanged { _ in
                            model.prepareReview(item)
                        })
                        .focused($focusedApp, equals: item.path)
                        .id(item.path)
                        .disabled(item.sizePending)
                        .help(cardHelp(item))
                        .contextMenu {
                            Button(pins.contains(item.path) ? "Unpin" : "Pin") {
                                pins.set([item.path], pinned: !pins.contains(item.path))
                            }
                            Button(item.isProtected ? "Reset…" : "Uninstall…") { selected = item }
                                .disabled(item.sizePending)
                            if !item.isProtected {
                                Button(picked.contains(item.path) ? "Unchoose" : "Choose to Uninstall Together") { toggle(item) }
                                    .disabled(item.sizePending)
                            }
                            Divider()
                            FileMenuItems(paths: [item.path])
                        }
                    }
                }
                .frame(maxWidth: .infinity)
                .onGeometryChange(for: Int.self) { [gap = Theme.gap, tile = DS.Size.appTileMinimum] proxy in max(1, Int((proxy.size.width + gap) / (tile + gap))) } action: { gridColumns = $0 }
                .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow]) { key in
                    guard key.modifiers.isEmpty, let current = filtered.firstIndex(where: { $0.path == focusedApp }) else { return .ignored }
                    let columns = gridColumns
                    let direction: GridKeyboard.Direction = key.key == .leftArrow ? .left : key.key == .rightArrow ? .right : key.key == .upArrow ? .up : .down
                    let next = GridKeyboard.next(from: current, count: filtered.count, columns: columns, direction: direction)
                    guard !filtered[next].sizePending else { return .handled }
                    proxy.scrollTo(filtered[next].path)
                    focusedApp = filtered[next].path
                    return .handled
                }
                .onKeyPress(keys: [.return]) { key in
                    guard key.modifiers.isEmpty, let item = filtered.first(where: { $0.path == focusedApp }), !item.sizePending else { return .ignored }
                    click(item)
                    return .handled
                }
                .padding(.horizontal, DS.Space.page)
                .padding(.vertical, DS.Space.lg)
                .frame(maxWidth: .infinity)
            }
        }
    }

    /// A click opens the app, or chooses it once some are chosen or with ⌘ or ⇧ held.
    private func click(_ app: AppBundle) {
        guard !app.sizePending else { return }
        let choosing = !picked.isEmpty || !NSEvent.modifierFlags.intersection([.command, .shift]).isEmpty
        if choosing, !app.isProtected { toggle(app) }
        else { model.prepareReview(app); selected = app }
    }

    private func toggle(_ app: AppBundle) {
        guard !app.isProtected, !app.sizePending else { return }
        if picked.contains(app.path) { picked.remove(app.path) } else { picked.insert(app.path) }
    }

    private func readRunning() {
        let current = Set(NSWorkspace.shared.runningApplications.filter { !$0.isTerminated }.compactMap { $0.bundleURL?.standardizedFileURL.path })
        if current != runningPaths { runningPaths = current }
    }

    private func cardHelp(_ app: AppBundle) -> String {
        let version = app.version.map { String(localized: "version \($0)") }
        let line = [app.name, version, (app.path as NSString).abbreviatingWithTildeInPath].compactMap { $0 }.joined(separator: " · ")
        return app.finderBytes.map { line + "\n" + compressedNote(app, finderBytes: $0) } ?? line
    }

    private func card(_ app: AppBundle) -> some View {
        let isPicked = picked.contains(app.path)
        return VStack(spacing: DS.Space.sm) {
            InstalledAppIcon(path: app.path, side: DS.Size.appTileIcon)
            DSName(app.name, .lead, lines: 2, reservesSpace: true)
                .multilineTextAlignment(.center)
            if app.isProtected {
                DSValue(String(localized: "Part of macOS"), .metadata)
            } else if app.sizePending {
                DSValue(String(localized: "Measuring…"), .metadata)
            } else if app.bytes > 0 {
                DSValue(bytes: app.bytes, .metadata)
            } else {
                DSValue(" ", .metadata)
            }
        }
        .frame(maxWidth: .infinity)
        .card(padding: DS.Size.appTilePadding)
        .overlay(alignment: .bottomLeading) {
            if pins.contains(app.path) {
                Image(systemName: "pin.fill").font(.caption).foregroundStyle(.secondary).padding(DS.Space.sm)
                    .help("Pinning keeps this app at the top. It doesn't protect the app from uninstalling.")
                    .accessibilityLabel("Pinned")
            }
        }
        .overlay {
            if isPicked {
                RoundedRectangle(cornerRadius: Theme.radius, style: .continuous).strokeBorder(palette.accent.color, lineWidth: 2)
            }
        }
        .overlay(alignment: .topTrailing) {
            if isPicked {
                Image(systemName: "checkmark.circle.fill")
                    .font(.title3)
                    .foregroundStyle(.white, palette.accent.color)
                    .padding(6)
                    .accessibilityLabel("Chosen")
            }
        }
        .overlay(alignment: .topLeading) {
            if runningPaths.contains(app.path), !model.isSelf(app) {
                Image(systemName: "lock.fill")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(8)
                    .help("Open: quit it before uninstalling")
                    .accessibilityLabel(AppPresentation.openMark)
            }
        }
        .opacity(app.isProtected ? 0.6 : 1)
        .contentShape(.rect(cornerRadius: Theme.radius))
    }
}

/// Lists the app and everything it left in the Library and system-wide,
/// then moves what's chosen to the Trash on confirmation; the privileged
/// tool deletes explicitly chosen system-wide items. What is certainly the
/// app's starts chosen (`Leftover.review`); name matches, what the maker's
/// apps share, temporary data and what looks like the user's own work need
/// an explicit choice.
/// A running app is refused until it's quit.
struct UninstallSheet: View {
    let model: AppsModel
    @State private var app: AppBundle
    @State private var removed: RemovedApp?
    @State private var moveSource: RemovedApp.Source?
    @State private var resetChoicesOnLoad = false
    @Environment(\.dismiss) private var dismiss
    @State private var leftovers: [Leftover]?
    @State private var preview: [Leftover] = []
    @State private var earlyPaths: [LeftoverPreview] = []
    @State private var related = RelatedComponents.Report()
    @State private var shown: [RelatedComponents.Shown] = []
    @State private var shownSelection: Set<String> = []
    @State private var relatedSelection = Set<String>()
    @State private var chosen = Set<String>()
    @State private var selection = Set<String>()
    @State private var pendingUninstall: UninstallIntent?
    @State private var pendingMessage = ""
    @State private var choiceCommitted = false
    @State private var submitted = false
    @State private var confirm = false
    @State private var confirmReset = false
    @State private var manualReview: ManualLeftoverReview?
    @State private var problem: String?
    @State private var runState: AppRunState
    @State private var needsMetadataRefresh = false
    @State private var reviewUnavailable = false
    @State private var uninstaller: String?
    @State private var mentions: [AppMention] = []
    @State private var unchecked = false
    @State private var searchUnreadable = 0
    @State private var searchLimited = false
    @State private var checking: UUID?
    @State private var searchRequest = UUID()
    @State private var system: [SystemLeftover] = []
    @State private var systemChosen = Set<String>()
    @State private var systemSelection = Set<String>()
    /// What the user's keep lists protect among the app and its leftovers:
    /// shown, never chosen.
    @State private var kept = Set<String>()
    /// The keep lists couldn't be read: nothing is uninstalled until they can be.
    @State private var keepsUnreadable = false
    /// Locked in Finder among the app and its leftovers: unlocked to move.
    @State private var locked = Set<String>()
    /// Part of macOS: it stays, and only a reset of its caches and settings is offered.
    private var macOS: Bool { app.isProtected }
    private var running: Bool { runState.isRunning }

    init(model: AppsModel, app: AppBundle, removed: RemovedApp? = nil) {
        self.model = model
        _removed = State(initialValue: removed)
        _app = State(initialValue: app)
        _runState = State(initialValue: AppRunState { model.running(app) })
    }

    var body: some View {
        DSDialog(
            phrase: Phrase(verbatim: app.name),
            message: Phrase(verbatim: [
                app.bundleID, app.version.map { String(localized: "version \($0)") },
                app.fromAppStore ? String(localized: "App Store") : nil,
            ].compactMap { $0 }.joined(separator: " · ")),
            scrollHeight: 560, canClose: !model.uninstalling
        ) {
            DSPath(app.path, .mono)
            if macOS {
                DSNotice(
                    .info,
                    "\(app.name) is part of macOS, so it stays. Its caches and settings can be reset; its data is never offered."
                )
            }
            if removed != nil {
                DSNotice(.info, "This app is already in the Trash. Only the chosen leftovers move; shared identities still used by installed apps stay. What certainly belongs to the app starts chosen.")
            }
            if running {
                DSNotice(
                    .warning, macOS ? "\(app.name) is open. Quit it before resetting." : "\(app.name) is open. Quit it before uninstalling."
                ) {
                    Button("Quit App") {
                        model.quit(app)
                        runState.refresh()
                    }
                    .help("Quit \(app.name) before continuing")
                }
            }
            if let uninstaller {
                DSNotice(.warning, "\(app.name) comes with its own uninstaller, which also removes parts MyMole can't see. Use it instead.")
                {
                    Button("Show Uninstaller") { FileActions.reveal([uninstaller]) }
                }
            }
            if !mentions.isEmpty {
                DSNotice(.info, mentionText) {
                    Button("Show") { FileActions.reveal(Array(Set(mentions.map(\.file))).sorted()) }
                }
            }
            if model.authorizingApp == app.path {
                Label("Waiting for macOS approval…", systemImage: "lock")
                    .font(.callout).foregroundStyle(.secondary)
            }
            if let problem {
                if model.appMoveNeedsAutomation.contains(app.path) {
                    DSNotice(.warning, problem) {
                        Button("Automation…") { FinderAppTrash.openSettings() }
                        CopyErrorCodeButton(model.appMoveFailures[app.path]?.code)
                    }
                } else if let info = model.appMoveFailures[app.path], info.permissionDenied {
                    AppMoveAccessNotice(paths: [app.path], code: info.code,
                                        administratorMayBeNeeded: model.appMoveNeedsAdministrator.contains(app.path))
                } else {
                    DSNotice(.critical, problem) {
                        CopyErrorCodeButton(model.appMoveFailures[app.path]?.code)
                    }
                }
            }
            if searchUnreadable > 0 {
                DSNotice(.warning, "\(searchUnreadable) app-data locations couldn't be fully inspected or were linked. Their contents aren't offered; this isn't a complete search.")
            }
            if searchLimited {
                DSNotice(.warning, "The search reached its time or entry limit. Results are incomplete; only completely measured candidates are offered.")
            }
            if keepsUnreadable {
                DSNotice(
                    .critical,
                    "Your keep lists couldn't be read, so nothing is uninstalled until they can be. Look at the lists in Settings and your rules in Projects."
                )
            } else if kept.contains(app.path) {
                DSNotice(.warning, "\(app.name) is on one of your keep lists, or holds something that is, so it stays.")
            }
            do {
                let listed = leftovers ?? preview
                if checking != nil || leftovers == nil {
                    HStack(spacing: DS.Space.sm) {
                        ProgressView().controlSize(.small)
                        Text("Finding related files…").font(.caption).foregroundStyle(.secondary)
                    }
                    if !macOS, removed == nil, chosen.isEmpty {
                        DSText("Uninstall now moves only the app. Related files can be chosen when the search finishes.", .metadata)
                    }
                }
                DSText("Each folder row includes its contents.", .metadata)
                if RelatedComponents.isChrome(app) {
                    DSText("Chrome profile folders can contain bookmarks, history and extensions. Custom profile locations outside the searched folders aren't discovered automatically.", .metadata)
                }
                if !unchecked, leftovers != nil {
                    DSText(
                        listed.isEmpty
                            ? String(localized: "No verified leftovers in the inspected locations.")
                            : String(
                                localized:
                                    "Each leftover shows how it's tied to the app. What certainly belongs to it starts chosen. Name matches, what the maker's other apps may use, temporary data and folders that look like documents or projects are marked Review and stay unless you choose them."
                            ), .metadata)
                }
                FileTable(
                    rows: displayRows(listed),
                    columns: [.name, .size, .kind, .location],
                    titles: [.kind: String(localized: "What")],
                    autosave: "uninstall.leftovers",
                    selection: $selection,
                    marks: macOS || removed != nil ? chosen : chosen.union([app.path]),
                    onToggleMark: { id in
                        guard id != app.path, checking == nil, !model.uninstalling, !reviewUnavailable,
                              let item = leftovers?.first(where: { $0.path == id }) else { return }
                        guard canChoose(item) else { return }
                        if chosen.contains(id) { chosen.remove(id) } else { chosen.insert(id) }
                        if !item.canRemove { selection = [id] }
                        if hasManualSelection { systemChosen = [] }
                    },
                    onOpen: { FileActions.reveal($0) },
                    onSetMarks: { ids, checked in
                        guard checking == nil, !model.uninstalling, !reviewUnavailable else { return }
                        let paths = Set(ids)
                        let eligible = (leftovers ?? []).filter { paths.contains($0.path) && canChoose($0) }.map(\.path)
                        choiceCommitted = true
                        if checked { chosen.formUnion(eligible) } else { chosen.subtract(eligible) }
                        if hasManualSelection { systemChosen = [] }
                    }
                )
                .dialogWell(height: system.isEmpty ? 260 : 190)
                UninstallRowDetails(item: inspectedLeftover, canChoose: inspectedLeftover.map(canChoose) ?? false)
                DisclosureGroup("Search details") {
                    DSText("Hidden settings and deeper name matches are searched automatically. The direct edition also checks exact app IDs in per-user temporary/cache folders. Name matches and temporary data start unchosen; temporary data may contain unsaved work.", .metadata)
                }.font(.caption).foregroundStyle(.secondary)
                if !system.isEmpty { systemSection }
                relatedSection
            }
        } actions: {
            Button("Cancel") { dismiss() }
                .keyboardShortcut(.cancelAction)
                .disabled(model.uninstalling)
            if removed != nil {
                Button("Move to Trash…") { confirmReset = true }
                    .primaryAction()
                    .disabled(leftovers == nil || checking != nil || chosen.isEmpty || running || model.uninstalling || keepsUnreadable || reviewUnavailable || (unchecked && !hasManualSelection))
            } else if macOS {
                Button("Reset…") { confirmReset = true }
                    .primaryAction()
                    .help("Move the chosen caches and settings of \(app.name) to the Trash, so it starts over with them")
                    .disabled(leftovers == nil || checking != nil || chosen.isEmpty || running || model.uninstalling || keepsUnreadable || reviewUnavailable)
            } else {
                Button("Reset…") { confirmReset = true }
                    .help("Keep \(app.name) and move only the chosen leftovers to the Trash, so it starts over as on its first launch")
                    .disabled(leftovers == nil || checking != nil || chosen.isEmpty || running || model.uninstalling || keepsUnreadable || reviewUnavailable)
                Button(model.uninstalling || submitted ? String(localized: "Uninstalling…") : String(localized: "Uninstall"), role: .destructive) {
                    choiceCommitted = true
                    pendingUninstall = UninstallIntent(app: app, leftovers: (leftovers ?? []).filter { chosen.contains($0.path) },
                                                      system: system.filter { systemChosen.contains($0.path) }, manualReview: hasManualSelection ? manualReview : nil)
                    pendingMessage = confirmText
                    confirm = true
                }
                .primaryAction()
                .tint(.red)
                .accessibilityIdentifier("uninstall.submit")
                .disabled(
                    running || uninstaller != nil || model.uninstalling || submitted || keepsUnreadable || reviewUnavailable
                        || kept.contains(app.path))
            }
        }
        .icon { InstalledAppIcon(path: app.path, side: DSDialogSymbol.side) }
        .accessory {
            Button { refreshReview() } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                .keyboardShortcut("r", modifiers: .command)
                .disabled(checking != nil || model.uninstalling)
                .help("Refresh running status, app details and leftovers")
                .fixedSize()
        }
        .status {
            DSFlow(spacing: DS.Space.md) {
                DSText(
                    String(localized: "\(fmt(total)) to the Trash")
                        + (systemBytes > 0 ? String(localized: " · \(fmt(systemBytes)) deleted for good") : ""), .lead)
                AppManagementButton()
            }
        }
        .contentID("uninstall.review")
        .liveRefresh { runState.refresh() }
        .liveRefresh(every: .seconds(3), events: []) { await followFinderMove() }
        .onChange(of: running) { _, running in
            if running { confirm = false; confirmReset = false }
        }
        .onDisappear { model.cancelReviewHints(for: app) }
        .liveRefresh(every: .seconds(10), events: .protections) { await refreshProtections() }
        .onChange(of: model.inventoryRevision) { _, _ in
            if checking == nil, !model.uninstalling { refreshReview(automatic: true) }
        }
        .onReceive(NotificationCenter.default.publisher(for: KeepChanges.name)) { _ in refreshReview(automatic: true) }
        .task(id: searchRequest) {
            guard !submitted else { return }
            let run = searchRequest
            checking = run
            manualReview = nil
            preview = []
            earlyPaths = []
            runState.refresh()
            defer { if checking == run { checking = nil } }
            if needsMetadataRefresh, removed == nil {
                guard let fresh = await model.refreshedForReview(app), !Task.isCancelled, checking == run else {
                    if !Task.isCancelled, checking == run {
                        reviewUnavailable = true
                        problem = String(localized: "The app is missing, unreadable or has been replaced. Close this review and reload the app list.")
                    }
                    return
                }
                app = fresh
                needsMetadataRefresh = false
                reviewUnavailable = false
            }
            let before = chosen
            async let hints: Void = loadHints(run: run)
            async let paths: Void = loadEarlyPaths(run: run)
            async let integrations: Void = loadRelated(run: run)
            let updates = LatestOnly<[Leftover]> { items in
                guard checking == run, !Task.isCancelled else { return }
                preview = items
            }
            let report: LeftoverListing?
            let foundSystem: [SystemLeftover]
            if let removed {
                report = await model.leftoverReport(for: removed)
                foundSystem = []
            } else {
                let discovery = await model.reviewReport(for: app, onStep: { updates.send($0) })
                report = discovery.leftovers
                foundSystem = discovery.system
            }
            let found = report?.items
            // What a keep list protects is shown as kept and starts unchosen.
            let keptHere = await model.kept(among: [app.path] + (found ?? []).map(\.path))
            let keptSystem = await model.kept(among: foundSystem.map(\.path), system: true)
            let knownPaths = [app.path] + (found ?? []).map(\.path)
            let foundLocked = await Task.detached(priority: .userInitiated) { Set(knownPaths.filter(Locks.isLocked)) }.value
            guard !Task.isCancelled, checking == run else { return }
            runState.refresh()
            manualReview = report?.manualReview
            unchecked = report?.ownershipVerified != true
            searchUnreadable = report?.unreadable.count ?? 0
            searchLimited = report?.limited ?? false
            system = foundSystem
            keepsUnreadable = keptHere == nil || keptSystem == nil
            kept = (keptHere ?? []).union(keptSystem ?? [])
            if !choiceCommitted {
                systemChosen = model.canRemoveSystemLeftovers ? Set(system.filter(\.kind.chosenByDefault).map(\.path)).subtracting(kept) : []
            }
            locked = foundLocked
            leftovers = found ?? []
            let present = Set((found ?? []).filter(\.canRemove).map(\.path))
            if !choiceCommitted {
                chosen = Set((found ?? []).filter(\.chosenByDefault).map(\.path)).union(before.intersection(present)).subtracting(kept)
            } else {
                chosen.formIntersection(present)
                chosen.subtract(kept)
                systemChosen.subtract(kept)
            }
            if resetChoicesOnLoad { chosen = []; systemChosen = []; resetChoicesOnLoad = false }
            preview = []
            earlyPaths = []
            await hints
            guard !Task.isCancelled, checking == run else { return }
            checking = nil
            _ = await (integrations, paths)
        }
        .actionConfirmation(
            String(localized: "Uninstall \(app.name)?"), isPresented: $confirm,
            action: pendingUninstall?.needsExplicitConfirmation == true ? .uninstallSystem : .uninstall,
            big: ConfirmationSettings.isBig(bytes: app.bytes + chosenLeftoverBytes, count: 1 + chosen.count),
            warning: pendingUninstall?.leftovers.contains { !$0.canRemove } == true ? .unverifiedMatches : nil, message: pendingMessage
        ) { uninstall() }
        .actionConfirmation(
            removed == nil ? String(localized: "Reset \(app.name)?") : String(localized: "Move leftovers of \(app.name) to the Trash?"), isPresented: $confirmReset,
            action: removed == nil ? .reset : .orphans,
            big: ConfirmationSettings.isBig(bytes: chosenLeftoverBytes, count: chosen.count),
            warning: hasManualSelection ? .unverifiedMatches : nil, button: removed == nil ? String(localized: "Reset") : String(localized: "Move to Trash"),
            message: (removed == nil ? String(
                localized:
                    "\(app.name) stays. The \(chosen.count) chosen leftovers (\(fmt(chosenLeftoverBytes))) go to the Trash, so it starts over as on its first launch. You can undo right after."
            ) : String(localized: "The \(chosen.count) chosen leftovers (\(fmt(chosenLeftoverBytes))) go to the Trash. The app already there stays untouched. Ownership and keep rules are checked again. You can undo right after.")) + lockedText(among: chosen) + manualSelectionMessage
        ) { reset() }
    }

    /// Related shared components are informational, outside the choice set.
    @ViewBuilder private var relatedSection: some View {
        let covered = (leftovers ?? []).map(\.path) + system.map(\.path)
        let components = related.components.filter { item in
            !covered.contains { item.path == $0 || item.path.hasPrefix($0 + "/") }
        }
        if !components.isEmpty {
            DisclosureGroup("Shared updater components (\(components.count))") {
                VStack(alignment: .leading, spacing: DS.Space.sm) {
                    DSText("These components may serve other Google products or installations. They aren't attributed exclusively to this app and aren't separate removal choices here.", .metadata)
                    FileTable(
                        rows: components.map {
                            FileRow(id: $0.path, name: ($0.path as NSString).lastPathComponent,
                                    kind: $0.scope == .user ? String(localized: "Shared · your Library") : String(localized: "Shared · system Library"),
                                    location: ($0.path as NSString).deletingLastPathComponent,
                                    symbol: $0.kind == .updater ? "arrow.triangle.2.circlepath" : "gearshape")
                        }, columns: [.name, .kind, .location], autosave: "uninstall.related",
                        selection: $relatedSelection, marks: nil, onOpen: { FileActions.reveal($0) },
                        menu: { paths in FileActions.menu(paths, canOpen: false) })
                        .frame(height: 150)
                }.padding(.top, DS.Space.sm)
            }
        }
        if !related.unreadable.isEmpty {
            DSText("Some known shared-component locations couldn't be inspected. This isn't a complete installation manifest.", .metadata)
        }
        if !shown.isEmpty {
            DisclosureGroup("Shown only (\(shown.count))") {
                VStack(alignment: .leading, spacing: DS.Space.sm) {
                    DSText("macOS protects these, or every user of this Mac shares them, so MyMole only shows them. Each says what to do instead.", .metadata)
                    FileTable(
                        rows: shown.map {
                            FileRow(id: $0.id, name: $0.name, size: $0.bytes, kind: $0.note,
                                    location: $0.path.map { ($0 as NSString).deletingLastPathComponent } ?? String(localized: "Listed by macOS"),
                                    symbol: $0.path == nil ? "puzzlepiece.extension" : "lock")
                        }, columns: [.name, .size, .kind, .location], titles: [.kind: String(localized: "What to do")],
                        autosave: "uninstall.shown", selection: $shownSelection, marks: nil,
                        onOpen: { FileActions.reveal($0.filter { $0.hasPrefix("/") }) },
                        menu: { paths in FileActions.menu(paths.filter { $0.hasPrefix("/") }, canOpen: false) })
                        .frame(height: 130)
                }.padding(.top, DS.Space.sm)
            }
        }
    }

    /// What the confirmation says goes where: to the Trash, and for good.
    private var confirmText: String {
        let trash = String(localized: "The app and \(chosen.count) leftovers are moved to the Trash. You can undo right after.")
            + lockedText(among: chosen.union([app.path])) + manualSelectionMessage
            + (worry(leftovers ?? []).map { "\n\n" + $0 } ?? "")
        guard !systemChosen.isEmpty else { return trash }
        let forGood = systemChosen.count == 1
            ? String(localized: "1 system-wide item is deleted for good and can't be undone.")
            : String(localized: "\(systemChosen.count) system-wide items are deleted for good and can't be undone.")
        return trash + " " + forGood
    }

    /// Said when items locked in Finder are among those going.
    private func lockedText(among paths: Set<String>) -> String {
        let n = locked.intersection(paths).count
        return n == 0 ? "" : " " + String(localized: "\(n) of them are locked in Finder and unlocked to move.")
    }

    /// What the app left outside your Library, for the privileged tool to delete.
    @ViewBuilder private var systemSection: some View {
        if model.canRemoveSystemLeftovers {
            DSText("Outside your Library, deleted for good after administrator approval. Nothing here starts chosen: explicitly review each system item you want removed.", .metadata)
            if system.contains(where: { systemChosen.contains($0.path) && !$0.kind.chosenByDefault }) {
                DSNotice(.warning, "System-wide settings or data are chosen. They're deleted for good, not moved to the Trash.")
            }
        } else {
            DSNotice(.info, "\(system.count) items outside your Library, such as launch jobs or a privileged helper, need administrator rights to remove, which App Store apps may not ask for. The direct edition of MyMole removes them, or you can remove them yourself.")
        }
        FileTable(
            rows: system.map {
                keptBadge(FileRow(id: $0.path, name: $0.name, size: $0.bytes, kind: "\($0.kind.title) · \($0.place)",
                                  location: ($0.path as NSString).deletingLastPathComponent, symbol: "lock.shield", subtitle: $0.why?.title,
                                  canChoose: model.canRemoveSystemLeftovers && !hasManualSelection,
                                  choiceHelp: hasManualSelection ? String(localized: "System-wide deletion cannot be combined with unverified manual matches.") : nil))
            },
            columns: [.name, .size, .kind, .location],
            titles: [.kind: String(localized: "What")],
            autosave: "uninstall.system",
            selection: $systemSelection,
            marks: systemChosen,
            onToggleMark: { id in
                guard model.canRemoveSystemLeftovers, !hasManualSelection, !kept.contains(id) else { return }
                if systemChosen.contains(id) { systemChosen.remove(id) } else { systemChosen.insert(id) }
            },
            onOpen: { FileActions.reveal($0) },
            onSetMarks: { ids, checked in
                guard model.canRemoveSystemLeftovers, !hasManualSelection, !model.uninstalling else { return }
                let eligible = ids.filter { !kept.contains($0) }
                if checked { systemChosen.formUnion(eligible) } else { systemChosen.subtract(eligible) }
            })
        .frame(height: 120)
    }

    private var systemBytes: Int64 { system.filter { systemChosen.contains($0.path) }.reduce(0) { $0 + $1.bytes } }

    private var total: Int64 {
        (macOS || removed != nil ? 0 : app.bytes) + (leftovers ?? []).filter { chosen.contains($0.path) }.reduce(0) { $0 + $1.bytes }
    }

    private var mentionText: String {
        let home = model.home
        var places = mentions.prefix(4).map { m in
            (m.file.hasPrefix(home + "/") ? "~" + m.file.dropFirst(home.count) : m.file) + ":\(m.line)"
        }
        if mentions.count > 4 { places.append(String(localized: "\(mentions.count - 4) more")) }
        return String(localized: "Named in your settings at \(places.formatted(.list(type: .and))). MyMole doesn't change these files; edit them yourself if needed.")
    }

    /// What a chosen leftover would cost, when it's more than a cache.
    private func worry(_ leftovers: [Leftover]) -> String? {
        let picked = leftovers.filter { chosen.contains($0.path) }
        if picked.contains(where: { $0.kind == .shared }) {
            return String(localized: "Shared data is chosen. The developer's other apps may use it too.")
        }
        if picked.contains(where: { $0.kind == .data }) {
            return String(localized: "Your data is chosen: documents and databases the app made go with it.")
        }
        if picked.contains(where: { $0.kind == .settings }) {
            return String(localized: "Settings are chosen. A reinstall would start from defaults.")
        }
        return nil
    }

    private func canChoose(_ item: Leftover) -> Bool {
        !reviewUnavailable && UninstallChoicePolicy.canChoose(verified: item.canRemove,
            eligibleForReview: manualReview?.includes(item.path) == true, kept: kept.contains(item.path))
    }

    /// Searches again. Asked for by the user, the choices start over from the
    /// defaults. When the app list or a keep list changed instead
    /// (`automatic`), what the user left chosen stays as it is: a box
    /// unticked by hand is never ticked again behind the user's back, and
    /// what the last attempt said stays on screen.
    private func refreshReview(automatic: Bool = false) {
        guard !model.uninstalling, !submitted else { return }
        choiceCommitted = automatic && (choiceCommitted || leftovers != nil)
        pendingUninstall = nil
        confirm = false
        confirmReset = false
        runState.refresh()
        model.cancelReviewHints(for: app)
        if !automatic || reviewUnavailable { problem = nil }
        needsMetadataRefresh = removed == nil
        checking = UUID()
        searchRequest = UUID()
    }

    private func refreshProtections() async {
        guard let leftovers, checking == nil, !model.uninstalling else { return }
        let request = searchRequest
        let user = await model.kept(among: [app.path] + leftovers.map(\.path))
        let shared = await model.kept(among: system.map(\.path), system: true)
        let paths = [app.path] + leftovers.map(\.path)
        let currentLocks = await Task.detached(priority: .utility) { Set(paths.filter(Locks.isLocked)) }.value
        guard !Task.isCancelled, request == searchRequest, checking == nil, !model.uninstalling else { return }
        let unreadable = user == nil || shared == nil
        let current = (user ?? []).union(shared ?? [])
        guard current != kept || unreadable != keepsUnreadable || currentLocks != locked else { return }
        confirm = false
        confirmReset = false
        keepsUnreadable = unreadable
        kept = current
        locked = currentLocks
        chosen.subtract(current)
        systemChosen.subtract(current)
    }

    private var hasManualSelection: Bool {
        (leftovers ?? []).contains { !$0.canRemove && chosen.contains($0.path) }
    }

    private var inspectedLeftover: Leftover? {
        guard selection.count == 1, let path = selection.first else { return nil }
        return leftovers?.first { $0.path == path }
    }

    private func loadHints(run: UUID) async {
        guard removed == nil else { return }
        let hints = await model.reviewHints(for: app)
        guard !Task.isCancelled, checking == run else { return }
        uninstaller = hints.uninstaller
        mentions = hints.mentions
    }

    private func loadEarlyPaths(run: UUID) async {
        if removed == nil {
            let source = await model.appMoveSource(for: app)
            guard !Task.isCancelled, searchRequest == run else { return }
            moveSource = source
        }
        let found = await model.reviewPreview(for: app)
        guard !Task.isCancelled, checking == run, leftovers == nil else { return }
        earlyPaths = found
    }

    private func followFinderMove() async {
        guard removed == nil, !model.uninstalling, let moveSource,
              model.appMoveFailures[app.path] != nil else { return }
        let path = app.path
        guard let moved = await model.movedInFinder(moveSource), !Task.isCancelled,
              removed == nil, !model.uninstalling, app.path == path else { return }
        model.cancelReviewHints(for: app)
        removed = moved
        app = moved.app
        chosen = []
        systemChosen = []
        selection = []
        resetChoicesOnLoad = true
        reviewUnavailable = false
        refreshReview()
    }

    private func loadRelated(run: UUID) async {
        guard removed == nil else { return }
        let found = await model.relatedComponents(for: app)
        let protected = await model.shownComponents(for: app)
        guard !Task.isCancelled, searchRequest == run else { return }
        related = found
        shown = protected
    }

    private var manualSelectionMessage: String {
        let count = (leftovers ?? []).filter { !$0.canRemove && chosen.contains($0.path) }.count
        return count == 0 ? "" : "\n\n" + String(localized: "Unverified — use with caution. You chose \(count) unverified matches. Ownership couldn't be confirmed; other apps may use this data. Continue only if you reviewed the selected paths. They go to the Trash, where you can restore them.")
    }

    private func rows(_ leftovers: [Leftover]) -> [FileRow] {
        (macOS || removed != nil ? [] : [keptBadge(FileRow(
            id: app.path, name: app.name, size: app.bytes, kind: String(localized: "App"),
            location: (app.path as NSString).deletingLastPathComponent, symbol: "macwindow",
            subtitle: app.finderBytes.map { String(localized: "\(fmt($0)) in Finder (stored compressed)") }, canChoose: false,
            choiceHelp: String(localized: "Uninstall includes the app. Reset keeps the app and only moves the chosen data.")))])
            + leftovers.map {
                keptBadge(
                    FileRow(
                        id: $0.path, name: $0.name, size: $0.bytes, kind: "\($0.kind.title) · \($0.place)",
                        location: ($0.path as NSString).deletingLastPathComponent,
                        symbol: "folder", subtitle: $0.canRemove ? $0.evidence.title : String(localized: "Ownership not verified"),
                        badge: $0.canRemove ? ($0.chosenByDefault ? nil : String(localized: "Review"))
                            : (canChoose($0) ? String(localized: "Unverified") : String(localized: "Inspection only")),
                        badgeHelp: $0.canRemove ? $0.review?.title : nil,
                        badgeTint: canChoose($0) && !$0.canRemove ? .systemOrange : .secondaryLabelColor,
                        canChoose: canChoose($0) && self.leftovers != nil && checking == nil && !model.uninstalling,
                        choiceHelp: $0.canRemove ? $0.choiceTitle : (canChoose($0)
                            ? String(localized: "Unverified match. Review its path; removal always asks for confirmation.")
                            : String(localized: "This match couldn't pass the review's ownership, path or protection checks. Refresh the review or inspect it in Finder."))))
            }
    }

    private func displayRows(_ listed: [Leftover]) -> [FileRow] {
        let measured = Set(listed.map(\.path))
        let pending = leftovers == nil ? earlyPaths.filter { !measured.contains($0.path) } : []
        return rows(listed) + pending.map {
            FileRow(id: $0.path, name: ($0.path as NSString).lastPathComponent, size: $0.bytes,
                    kind: $0.place, location: ($0.path as NSString).deletingLastPathComponent,
                    symbol: "folder", subtitle: String(localized: "Checking ownership…"), canChoose: false,
                    choiceHelp: String(localized: "Discovery is still running. This early result cannot be chosen."))
        }
    }

    /// The row marked as kept when a keep list protects it, or as locked in Finder.
    private func keptBadge(_ row: FileRow) -> FileRow {
        var r = row
        if kept.contains(row.id) {
            r.badge = String(localized: "Kept")
            r.badgeTint = .secondaryLabelColor
            r.canChoose = false
            r.badgeHelp = String(localized: "On one of your keep lists, or holds something that is; it stays")
            r.choiceHelp = r.badgeHelp
        } else if locked.contains(row.id) {
            r.badge = String(localized: "Locked")
            r.badgeTint = .systemOrange
            r.badgeHelp = String(localized: "Locked in Finder: unlocked right before it moves, and locked again if it stays")
        }
        return r
    }

    private var chosenLeftoverBytes: Int64 { (leftovers ?? []).filter { chosen.contains($0.path) }.reduce(0) { $0 + $1.bytes } }

    private func reset() {
        let picked = (leftovers ?? []).filter { chosen.contains($0.path) }
        Task {
            let result: AppsModel.Result
            if let removed { result = await model.cleanRemovedApp(removed, leftovers: picked, manualReview: hasManualSelection ? manualReview : nil) }
            else { result = await model.reset(app, leftovers: picked, manualReview: hasManualSelection ? manualReview : nil) }
            switch result {
            case .done: dismiss()
            case .refused(let why), .failed(let why):
                problem = why
                runState.refresh()
            }
        }
    }

    private func uninstall() {
        guard let intent = pendingUninstall, !submitted else { return }
        submitted = true
        searchRequest = UUID()
        Task {
            switch await model.uninstall(intent.app, leftovers: intent.leftovers, system: intent.system, manualReview: intent.manualReview) {
            case .done: dismiss()
            case .refused(let why), .failed(let why):
                submitted = false
                problem = why
                runState.refresh()
                searchRequest = UUID()
            }
        }

    }
}

private func fmt(_ b: Int64) -> String { ByteCountFormatter.string(fromByteCount: b, countStyle: .file) }

/// Why a compressed bundle is smaller here than in Finder, which counts its files uncompressed.
private func compressedNote(_ app: AppBundle, finderBytes: Int64) -> String {
    String(localized: "Stored compressed: \(fmt(app.bytes)) on disk, \(fmt(finderBytes)) in Finder")
}

extension PaneDescriptor {
    static let uninstall = Self(
        title: { String(localized: "Uninstall") }, symbol: "trash", shortcut: "4", needsDiskAccess: true, hasSearch: true,
        fileModels: { [$0.apps, $0.orphans] },
        busy: { $0.apps.loading || $0.apps.uninstalling || $0.orphans.loading || $0.orphans.trashing },
        scannedAt: { $0.apps.scannedAt },
        scanState: { app in
            resultState(running: app.apps.loading, scannedAt: app.apps.scannedAt, partial: !app.apps.unreadableFolders.isEmpty)
        },
        smartScan: .init(order: 3, job: { app, background, _ in
            let model = app.apps
            return .init(start: {
                if !model.loading { model.load(background: background) }
            }, wait: { await model.loadJob?.value })
        }, stop: { $0.apps.stop() }),
        refresh: { app, access in
            (String(localized: "Reload Apps"), scanBlocker(access, busy: app.apps.loading), { @MainActor in app.apps.load() })
        },
        undo: { app in app.apps.canUndo ? (String(localized: "Undo Uninstall"), { @MainActor in app.apps.undoLatest() }) : nil },
        view: { AnyView(UninstallView(model: $0.apps, orphans: $0.orphans, selfRemoval: $0.selfRemoval)) }
    )
}
