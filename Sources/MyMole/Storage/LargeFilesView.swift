import MyMoleDesign
import StorageKit
import SwiftUI

/// Every file of 1 MB or more in the scan, in one Finder-style table
/// (`FileTable`): filter by kind, place, date or name, sort by any column, tick as
/// many as you like. Files appear while the scan is still running.
struct LargeFilesView: View {
    @Bindable var model: StorageModel
    /// Kept between panes and launches.
    @AppStorage("largeFiles.filter") private var query = ""
    struct Filters {
        var kind: FileKind?
        var date = DateFilter()
        var place: Place = .anywhere
    }

    @Binding var filters: Filters
    private var kind: FileKind? { filters.kind }
    private var date: DateFilter { filters.date }
    private var place: Place { filters.place }
    @State private var reviewingDownloads = false
    @State private var selection = Set<String>()
    /// The rows a list kept on disk shows now, in order.
    @State private var spilledOrder: [UInt32] = []
    @State private var orderedKey: SpillKey?
    @State private var failedKey: SpillKey?
    @State private var choiceJob: Task<Void, Never>?

    /// Where the files are: anywhere in the map, or in one of the folders
    /// downloads and old work pile up in. With "Older than" it finds old downloads.
    enum Place: String, CaseIterable, Identifiable {
        case anywhere, downloads, desktop, documents
        var id: String { rawValue }

        var title: String {
            switch self {
            case .anywhere: String(localized: "Anywhere")
            case .downloads: String(localized: "In Downloads")
            case .desktop: String(localized: "On the Desktop")
            case .documents: String(localized: "In Documents")
            }
        }

        nonisolated func folder(home: String) -> String? {
            switch self {
            case .anywhere: nil
            case .downloads: home + "/Downloads"
            case .desktop: home + "/Desktop"
            case .documents: home + "/Documents"
            }
        }

        nonisolated func contains(_ f: LargeFile, home: String = Home.path) -> Bool {
            contains(folder: f.folder, home: home)
        }

        nonisolated func contains(folder path: String, home: String = Home.path) -> Bool {
            folder(home: home).map { path == $0 || path.hasPrefix($0 + "/") } ?? true
        }
    }

    /// The files the filters let through with their table rows and totals,
    /// worked out off the main thread once per change of the list or the
    /// filters. The body reads them as they are: a selection change or a tick
    /// builds nothing per file, and the table is handed the rows it already shows.
    struct Listed: Sendable {
        var files: [LargeFile] = []
        var rows: [FileRow] = []
        // Limit one reusable presentation per map, including the sorted order.
        static let cacheLimit = 10_000
        private(set) var sortCache = FileTable.SortCache()

        // Each published list owns its order. A menu can outlive that list,
        // even if the user has since returned to the same filter.
        @MainActor func isCurrent(in cache: OffMain<Listed>, key: AnyHashable) -> Bool {
            cache.matches(key) && cache.value.sortCache === sortCache
        }

        fileprivate nonisolated mutating func prepareOrder(_ order: (column: FileColumn, ascending: Bool)) {
            guard !rows.isEmpty, rows.count <= Self.cacheLimit else { return }
            sortCache = FileTable.SortCache(rows: rows, column: order.column, ascending: order.ascending)
        }

        /// Where a row's file is in `files`.
        var index: [String: Int] = [:]
        var bytes: Int64 = 0
        /// What moving them all frees, when any of them shares blocks with a clone.
        var frees: Int64?

        func file(_ id: String) -> LargeFile? { index[id].map { files[$0] } }
    }

    /// How a kind's files look in the list: read once per kind, not once per file.
    struct Look: Sendable {
        let title: String
        let symbol: String
        let tint: NSColor
    }

    private var filtered: OffMain<Listed> { model.largeFileRows }
    private var listed: Listed { model.largeFiles.isEmpty ? Listed() : filtered.value }
    private var rows: [LargeFile] { listed.files }

    static func looks() -> [FileKind: Look] {
        Dictionary(uniqueKeysWithValues: FileKind.allCases.map {
            ($0, Look(title: $0.title, symbol: $0.symbol, tint: NSColor(ChartColors.kind($0))))
        })
    }

    nonisolated static func listed(_ files: [LargeFile], looks: [FileKind: Look],
                                    firstOrder: (column: FileColumn, ascending: Bool)? = nil) -> Listed {
        var out = Listed(files: files)
        out.rows.reserveCapacity(files.count)
        out.index.reserveCapacity(files.count)
        for (i, f) in files.enumerated() {
            let look = looks[f.kind]
            out.rows.append(FileRow(
                id: f.path, name: f.name, size: f.size, modified: f.modified, kind: look?.title,
                location: f.folder, symbol: look?.symbol ?? "doc", tint: look?.tint))
            // The first of two rows with one path answers for it, as the table shows it.
            if let first = out.index.updateValue(i, forKey: f.path) { out.index[f.path] = first }
            out.bytes += f.size
        }
        if files.contains(where: { $0.reclaim != nil }) {
            out.frees = files.reduce(into: Reclaim()) { $0.add($1.reclaim ?? Reclaim(bytes: $1.size)) }.bytes
        }
        if let firstOrder { out.prepareOrder(firstOrder) }
        return out
    }

    private func isCurrent(_ list: Listed) -> Bool {
        model.largeFilesSpill == nil && list.isCurrent(in: filtered, key: filterKey)
    }

    private var filterKey: FilterKey {
        FilterKey(revision: model.largeFilesRevision, kind: kind, place: place, date: date, query: query)
    }

    private struct FilterKey: Hashable {
        let revision: UInt64
        let kind: FileKind?
        let place: Place
        let date: DateFilter
        let query: String
    }

    private func refilter(_ key: FilterKey) async {
        guard key == filterKey, !Task.isCancelled, model.largeFilesSpill == nil else { return }
        guard filtered.working || !filtered.matches(key) else { return }
        let (files, kind, place, date, query) = (model.largeFiles, kind, place, date.prepared(), query)
        let search = TextQuery(query)
        let looks = Self.looks()
        let unfiltered = kind == nil && place == .anywhere && !self.date.isActive && search.isEmpty
        let home = Home.path
        // Combine the first order with filtering in the same worker. Later
        // changes need the table's previous rows for incremental updates.
        let first = files.count > 64 && filtered.value.rows.isEmpty && !model.scanning
        let order = first ? (FileTable.savedSort(for: "diskMap.largeFiles") ?? (column: .size, ascending: false)) : nil
        await filtered.update(count: files.count, inlineLimit: 64, key: key) {
            if unfiltered { return Self.listed(files, looks: looks, firstOrder: order) }
            return Self.listed(files.filter { f in
                (kind == nil || f.kind == kind)
                    && (place == .anywhere || place.contains(f, home: home))
                    && date.matches(f.modified)
                    && (search.isEmpty || search.matches(texts: [f.name, f.folder], facts: Self.facts(name: f.name, folder: f.folder, size: f.size, modified: f.modified, kind: f.kind)))
            }, looks: looks, firstOrder: order)
        }
    }

    var body: some View {
        let listed = listed
        let key = filterKey
        let ready = filtered.matches(key)
        let shown = listed.files
        let picked = selection.compactMap { listed.file($0) }
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: DS.Space.sm) {
                HStack(spacing: DS.Space.sm) {
                    DSFilterField(String(localized: "Filter by name or folder"), text: $query, conditions: true)
                        .frame(minWidth: 140, maxWidth: .infinity)
                    DSFilterButton("Filter large files", detail: "Narrow this list of files of 1 MB or more. The disk map and your removal choices stay the same.",
                                   count: filterCount, clear: clearFilters) { criteria }
                    TableColumnsButton(scope: "diskMap.largeFiles").fixedSize()
                }
                DSFlow(spacing: DS.Space.xs) {
                    if let kind { DSFilterChip(title: String(localized: "Kind: \(kind.title)")) { filters.kind = nil } }
                    if place != .anywhere { DSFilterChip(title: place.title) { filters.place = .anywhere } }
                    if date.isActive { DSFilterChip(title: String(localized: "Modified: \(date.summary)")) { filters.date = DateFilter() } }
                    if place == .downloads, model.opened == nil {
                        Button("Review All Downloads…") { reviewingDownloads = true }
                            .help("Includes small downloads too. Opens a separate review; nothing is chosen for you.")
                    }
                }
            }
            .padding(.horizontal, DS.Space.page)
            .padding(.vertical, DS.Space.md)
            Divider()

            if let spill = model.largeFilesSpill {
                spilledList(spill)
            } else {
                FileTable(
                    rows: listed.rows,
                    columns: [.name, .size, .modified, .kind, .location],
                    hiddenByDefault: [.kind],
                    autosave: "diskMap.largeFiles",
                    sortCache: listed.rows.count <= Listed.cacheLimit ? listed.sortCache : nil,
                    selection: $selection,
                    marks: model.opened == nil ? model.markedPaths : nil,
                    onToggleMark: { id in
                        guard canChoose, isCurrent(listed), let file = listed.file(id) else { return }
                        model.toggle(file.marked)
                    },
                    onOpen: { ids in if isCurrent(listed) { FileActions.reveal(ids) } },
                    onMark: { ids in
                        guard canChoose, isCurrent(listed) else { return }
                        model.mark(ids.compactMap { listed.file($0) }.map(\.marked))
                    },
                    onSetMarks: { ids, checked in
                        guard canChoose, isCurrent(listed) else { return }
                        if checked { model.mark(ids.compactMap { listed.file($0) }.map(\.marked)) }
                        else { model.unmark(ids) }
                    },
                    bulkChoicesEnabled: ready && canChoose,
                    menu: { ids in
                        guard isCurrent(listed) else { return [] }
                        return menu(ids.compactMap { listed.file($0) }, listed: listed)
                    })
                    .disabled(!ready || model.trashing)
                    .dsEmptyOverlay(showing: shown.isEmpty) { emptyState.allowsHitTesting(false) }
                Divider()
                listFooter(
                    text: !ready && shown.isEmpty ? String(localized: "Preparing the list…") : counts(listed, picked: picked),
                    busy: model.scanning || filtered.working,
                    canCheckAll: ready && !shown.isEmpty && (model.marked.count < shown.count || shown.contains { model.marked[$0.path] == nil }),
                    canCheckSelection: ready && !picked.isEmpty,
                    checkAll: { if canChoose, isCurrent(listed) { model.mark(shown.map(\.marked)) } },
                    checkSelection: { if canChoose, isCurrent(listed) { model.mark(picked.map(\.marked)) } }
                )
            }
        }
        .task(id: key) { await refilter(key) }
        .onDisappear {
            // Only reuse a completed projection of the current filter and scan.
            if date.isActive || model.largeFiles.count > Listed.cacheLimit || model.scanning ||
                model.largeFilesSpill != nil || !filtered.matches(key) {
                filtered.reset(to: .init())
            }
        }
        .sheet(isPresented: $reviewingDownloads) { DownloadsReviewSheet(model: model) }
    }

    private struct SpillKey: Hashable {
        let table: ObjectIdentifier
        let kind: FileKind?
        let place: Place
        let date: DateFilter
        let query: String
        let revision: Int
    }

    private func spillKey(_ spill: SpillTable) -> SpillKey {
        SpillKey(table: ObjectIdentifier(spill), kind: kind, place: place, date: date, query: query, revision: model.revision)
    }

    /// The list kept on disk because it's past the memory budget of Large
    /// results: the same filters and choices, read a page at a time.
    @ViewBuilder private func spilledList(_ spill: SpillTable) -> some View {
        let key = spillKey(spill)
        let (kind, place, prepared, search, inMap) = (kind, place, date.prepared(), TextQuery(query), model.spillKeep)
        let home = Home.path
        let keep: @Sendable (SpillTable.Row) -> Bool = { r in
            inMap(r) && (kind == nil || r.kind == kind) && (place == .anywhere || place.contains(folder: r.folder, home: home))
                && prepared.matches(r.modified)
                && (search.isEmpty || search.matches(texts: [r.name, r.folder], facts: Self.facts(name: r.name, folder: r.folder, size: r.size, modified: r.modified, kind: r.kind)))
        }
        PagedFileTable(
            table: spill, columns: [.name, .size, .modified, .kind, .location], hiddenByDefault: [.kind],
            autosave: "diskMap.largeFiles",
            filterKey: AnyHashable(key),
            keep: keep, selection: $selection,
            marks: model.opened == nil ? model.markedPaths : nil,
            onToggleMark: { r in model.toggle(Marked(path: r.path, name: r.name, size: r.size, isFolder: false)) },
            onOpen: { FileActions.reveal($0) },
            menu: { ids in
                var entries: [TableMenuEntry] = []
                if canChoose, orderedKey == key {
                    entries += [.action(ids.count == 1 ? String(localized: "Choose for Removal") : String(localized: "Choose \(ids.count) for Removal")) {
                        chooseSpilled(Set(ids), from: spill)
                    }, .divider]
                }
                return entries + FileActions.menu(ids)
            },
            onOrdered: { spilledOrder = $0; orderedKey = key; failedKey = nil },
            onReadFailure: { orderedKey = nil; failedKey = key; model.reportUnreadableList() })
        .onDisappear { choiceJob?.cancel() }
        Divider()
        listFooter(
            text: failedKey == key ? String(localized: "The file list couldn't be read. Scan again to refresh it.")
                : orderedKey == key ? String(localized: "\(spilledOrder.count.formatted()) files · kept on disk, past the memory set in Large results")
                : String(localized: "Preparing the list…"),
            busy: model.scanning || (orderedKey != key && failedKey != key),
            canCheckAll: orderedKey == key && !spilledOrder.isEmpty,
            canCheckSelection: orderedKey == key && !selection.isEmpty,
            checkAll: { chooseSpilled(nil, from: spill) },
            checkSelection: { chooseSpilled(selection, from: spill) }
        )
    }

    private var canChoose: Bool { model.opened == nil && !model.trashing }

    private func listFooter(text: String, busy: Bool, canCheckAll: Bool, canCheckSelection: Bool,
                            checkAll: @escaping () -> Void, checkSelection: @escaping () -> Void) -> some View {
        DSActionGroup {
            HStack(spacing: DS.Space.sm) {
                Color.clear.frame(width: 8, height: 8)
                    .overlay { if busy { PulseDot() } }
                DSText(text, .metadata)
            }
        } trailing: {
            if model.opened == nil {
                Button("Check All Listed", action: checkAll)
                    .disabled(!canChoose || !canCheckAll)
                    .help("Choose only the files shown by the current filters. Nothing moves until you confirm.")
                Button("Choose Selected") {
                    if MyMoleApp.sendToTextField(#selector(NSResponder.deleteToBeginningOfLine(_:))) { return }
                    checkSelection()
                }
                .keyboardShortcut(.delete, modifiers: .command)
                .disabled(!canChoose || !canCheckSelection)
            }
        }
        .compactControls()
        .padding(.horizontal, DS.Space.page)
        .padding(.vertical, DS.Space.sm)
        .background(.bar)
    }

    /// Chooses the listed rows whose paths are in `paths` (every listed row
    /// for nil), read from the table off the main thread.
    private func chooseSpilled(_ paths: Set<String>?, from spill: SpillTable) {
        let key = spillKey(spill)
        guard orderedKey == key else { return }
        choiceJob = model.chooseSpilled(spill, order: spilledOrder, paths: paths, replacing: choiceJob) {
            model.largeFilesSpill === spill && spillKey(spill) == key && orderedKey == key
        }
    }

    @ViewBuilder private var emptyState: some View {
            if !model.largeFiles.isEmpty, rows.isEmpty, filtered.matches(filterKey) {
                ContentUnavailableView("No Matching Files", systemImage: "line.3.horizontal.decrease",
                    description: Text("Try another name, kind, date or location, or clear the filters above."))
            } else if !model.largeFiles.isEmpty {
                DSLoading("Preparing the list…")
            } else {
                if model.scanning {
                    DSLoading("Looking for large files…")
                        .accessibilityHint("They appear here as the scan finds them.")
                } else {
                    ContentUnavailableView(
                        "No Large Files", systemImage: "doc.badge.ellipsis",
                        description: Text("Nothing of 1 MB or more in this scan."))
                }
            }
    }

    nonisolated static func facts(name: String, folder: String, size: Int64, modified: Date, kind: FileKind) -> SearchQuery.Facts {
        SearchQuery.Facts(name: name, size: size, modified: modified, kind: kind, isFolder: false,
                          hidden: SearchQuery.isHidden(name: name, folder: folder))
    }

    private var filterCount: Int { (query.isEmpty ? 0 : 1) + (kind == nil ? 0 : 1) + (place == .anywhere ? 0 : 1) + (date.isActive ? 1 : 0) }
    private func clearFilters() { query = ""; filters = Filters() }

    private var criteria: some View {
        VStack(alignment: .leading, spacing: DS.Space.md) {
            DSControlField("File kind") {
                Picker("File kind", selection: $filters.kind) {
                    Text("All Kinds").tag(FileKind?.none)
                    ForEach(FileKind.allCases, id: \.self) { Text($0.title).tag(FileKind?.some($0)) }
                }.labelsHidden().frame(maxWidth: .infinity, alignment: .leading)
            }
            DSControlField("Location within this scan") {
                Picker("Location", selection: $filters.place) {
                    ForEach(Place.allCases) { Text($0.title).tag($0) }
                }.labelsHidden().frame(maxWidth: .infinity, alignment: .leading)
                DSText("Choose a familiar folder to narrow the scanned results.", .metadata)
                if place == .downloads, model.opened == nil {
                    DSText("Review All Downloads above the list also includes smaller files.", .metadata)
                }
            }
            DSControlField("Last modified") {
                DateFilterControl(filter: $filters.date, showsLabel: false)
                DSText("An old modification date doesn't mean a file is safe to remove.", .metadata)
            }
        }
    }

    /// "1,204 files · 38 GB", "so far" while the scan still adds to them,
    /// or how many of them are selected. The whole list's size was added up
    /// with the list; only a selection is added up here.
    private func counts(_ listed: Listed, picked: [LargeFile]) -> String {
        func size(_ files: [LargeFile]) -> String {
            let bytes = files.reduce(0) { $0 + $1.size }
            guard files.contains(where: { $0.reclaim != nil }) else { return ByteSize.format(bytes) }
            return Freeing.phrase(bytes, frees: files.reduce(into: Reclaim()) { $0.add($1.reclaim ?? Reclaim(bytes: $1.size)) }.bytes)
        }
        let count = listed.files.count
        guard picked.isEmpty else {
            return String(localized: "\(picked.count.formatted()) of \(count.formatted()) selected · \(size(picked))")
        }
        let total = listed.frees.map { Freeing.phrase(listed.bytes, frees: $0) } ?? ByteSize.format(listed.bytes)
        return model.scanning
            ? String(localized: "\(count) files · \(total) so far") : String(localized: "\(count) files · \(total)")
    }

    private func menu(_ chosen: [LargeFile], listed: Listed) -> [TableMenuEntry] {
        let rows = listed.files
        guard !chosen.isEmpty else { return [] }
        var out: [TableMenuEntry] = [.quickLook]
        if chosen.count == 1, !model.scanning {
            out.append(.action(String(localized: "Show in Disk Map")) { model.show(folder: chosen[0].folder, select: chosen[0].path) })
        }
        if canChoose { out.append(.divider) }
        let unmarked = chosen.filter { !model.isMarked($0.path) }
        if canChoose, !unmarked.isEmpty {
            out.append(.action(unmarked.count == 1 ? String(localized: "Choose for Removal") : String(localized: "Choose \(unmarked.count) for Removal")) {
                guard canChoose, isCurrent(listed) else { return }
                model.mark(unmarked.map(\.marked))
            })
        }
        if canChoose, unmarked.count < chosen.count {
            out.append(.action(String(localized: "Unchoose")) {
                guard canChoose, isCurrent(listed) else { return }
                model.unmark(chosen.map(\.path))
            })
        }
        if chosen.count == 1 {
            let d = chosen[0].modified
            let folder = chosen[0].folder
            out.append(.divider)
            out.append(.submenu(String(localized: "Select by Date"), [
                .action(String(localized: "Changed On or Before \(d.listText)")) { selection = Set(rows.filter { $0.modified <= d }.map(\.id)) },
                .action(String(localized: "Changed On or After \(d.listText)")) { selection = Set(rows.filter { $0.modified >= d }.map(\.id)) },
                .action(String(localized: "Changed the Same Day")) {
                    selection = Set(rows.filter { Calendar.current.isDate($0.modified, inSameDayAs: d) }.map(\.id))
                },
            ]))
            out.append(.action(String(localized: "Select All in This Folder")) { selection = Set(rows.filter { $0.folder == folder }.map(\.id)) })
        }
        out.append(.divider)
        out += FileActions.menu(chosen.map(\.path))
        return out
    }
}

/// Everything in Downloads, small files too, oldest first, a page at a
/// time. Nothing starts chosen, and age is only shown, never taken as a
/// sign that something can go.
struct DownloadsReviewSheet: View {
    let model: StorageModel
    @Environment(\.dismiss) private var dismiss
    @State private var items: [DownloadsReview.Item]?
    @State private var truncated = false
    @State private var shown = DownloadsReviewSheet.page
    @State private var selection = Set<String>()
    @State private var date = DateFilter()
    static let page = 500

    private var folder: String { Home.path + "/Downloads" }
    /// Chosen items go through the Disk Map's review, so only while it maps Downloads.
    private var canChoose: Bool {
        model.opened == nil && !model.scanning && (folder == model.rootPath || folder.hasPrefix(model.rootPath + "/"))
    }

    var body: some View {
        let all = (items ?? []).filter { date.matches($0.modified) }
        let page = Array(all.prefix(shown))
        let byID = Dictionary(page.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        DSDialog(
            "Every Download",
            message: "Everything in Downloads, oldest first. An old file isn't junk for being old: look at it first. Nothing is chosen for you.",
            symbol: "arrow.down.circle"
        ) {
            DSControlField("Last modified") {
                DateFilterControl(filter: $date, showsLabel: false)
            }
            DSDialogWell(height: 360) {
            if items == nil {
                DSLoading("Reading Downloads…")
            } else {
                FileTable(
                    rows: page.map { i in
                        FileRow(
                            id: i.path, name: i.name, size: i.bytes, modified: i.modified, kind: i.kind.title,
                            location: (i.path as NSString).deletingLastPathComponent, symbol: i.kind.symbol)
                    },
                    columns: [.name, .size, .modified, .kind, .location], hiddenByDefault: [.location],
                    autosave: "downloads.review", defaultSort: .modified, selection: $selection, marks: canChoose ? model.markedPaths : nil,
                    onToggleMark: { id in
                        if canChoose, let i = byID[id] {
                            model.toggle(Marked(path: i.path, name: i.name, size: i.bytes, isFolder: i.isFolder))
                        }
                    },
                    onOpen: { FileActions.reveal($0) },
                    onSetMarks: { ids, checked in
                        guard canChoose else { return }
                        if checked {
                            model.mark(ids.compactMap { byID[$0] }.map {
                                Marked(path: $0.path, name: $0.name, size: $0.bytes, isFolder: $0.isFolder)
                            })
                        } else { model.unmark(ids) }
                    },
                    menu: { ids in
                        var out: [TableMenuEntry] = [.quickLook, .divider] + FileActions.menu(ids)
                        if canChoose {
                            out.append(.divider)
                            out.append(
                                .action(String(localized: "Choose for Removal")) {
                                    model.mark(
                                        ids.compactMap { byID[$0] }.map {
                                            Marked(path: $0.path, name: $0.name, size: $0.bytes, isFolder: $0.isFolder)
                                        })
                                })
                        }
                        return out
                    }
                )
            }
            }
            if !canChoose {
                DSText("Map your home folder in Disk Map to choose from here.", .metadata)
            }
        } actions: {
            if all.count > shown { Button("Show \(min(Self.page, all.count - shown)) More") { shown += Self.page } }
            Button("Done") { dismiss() }.primaryAction().keyboardShortcut(.cancelAction)
        }
        .status {
            DSText(
                String(localized: "\(page.count.formatted()) of \(all.count.formatted())")
                    + (truncated ? String(localized: " · only the first \(DownloadsReview.limit.formatted()) items were read") : ""),
                .lead)
        }
        .task {
            let folder = folder
            // The read ends when the sheet closes; a partial listing is never shown.
            let progress = ScanProgress()
            let read = await withTaskCancellationHandler {
                await Task.detached(priority: .userInitiated) { DownloadsReview.list(folder, progress: progress) }.value
            } onCancel: { progress.cancel() }
            guard !Task.isCancelled else { return }
            items = read.items
            truncated = read.truncated
        }
    }
}
