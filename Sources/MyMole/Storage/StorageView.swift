import MyMoleDesign
import StorageKit
import SwiftUI

/// The Disk Map pane: chart and list side by side, plus Large Files,
/// Changes since the last scan, and the folders that couldn't be read.
struct StorageView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("diskMap.listWidth") private var listWidth = 0.0
    @AppStorage("diskMap.chartHidden") private var chartHidden = false
    @Bindable var model: StorageModel
    /// Without Full Disk Access, on a folder the user chose.
    var limited = false
    /// Opens another pane, where a place in System Data can be cleaned.
    var open: (Pane) -> Void = { _ in }
    @State var places = PlacesModel()
    @State private var opening = true
    // Keep the first layout in sync with the scan started by onAppear.
    private var startingMap: Bool { opening && model.root == nil && !model.trashing }

    var body: some View {
        VStack(spacing: 0) {
            if limited {
                DSNotice(.info, "Without Full Disk Access, folders macOS protects stay closed. They're listed under Skipped, and the map counts them as unread.") {
                    Button("Open System Settings") { FullDiskAccess.openSettings() }
                }
                .padding(.horizontal, DS.Space.lg)
                .padding(.top, DS.Space.sm)
            }
            PathBar(model: model)
            Group {
                switch model.tab {
                case .browse: browse
                case .largeFiles: LargeFilesView(model: model, filters: $model.largeFileFilters)
                case .changes: ChangesView(model: model)
                case .skipped: SkippedView(model: model)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .dsBottom(showing: !model.marked.isEmpty || model.trashing, feedback: model.notice?.text) {
            BasketBar(model: model)
        } toast: {
            NoticeToast(model: model)
        }
        .sheet(isPresented: $model.showReview) { ReviewSheet(model: model) }
        .sheet(isPresented: $model.showReport) { ReportExportSheet(model: model) }
        .sheet(isPresented: $model.showSystemData) {
            SystemDataSheet(space: model.diskSpace, open: open).onAppear { model.loadDiskSnapshots() }
        }
        .task(id: model.removalHintKey) { await model.warmRemovalHints() }
        .liveRefresh(every: .seconds(2), events: [.applications, .protections]) { await model.warmRemovalHints() }
        .onReceive(NotificationCenter.default.publisher(for: KeepChanges.name)) { _ in model.invalidateRemovalHints() }
        .paneToolbar("Disk Map", subtitle: "\(subtitle)") { tools }
        .onAppear {
            places.refresh()
            if model.root == nil && !model.scanning {
                model.scan(path: model.mapsOnOpen)
            }
            opening = false
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didMountNotification)) { _ in places.refresh() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didUnmountNotification)) { _ in places.refresh() }
    }

    private var subtitle: String {
        if let opened = model.opened {
            return String(localized: "Saved scan \(opened.file), made \(opened.date.formatted(date: .abbreviated, time: .shortened)) · only to look at")
        }
        if model.exportingReport { return String(localized: "Saving the report…") }
        if model.scanning || startingMap {
            return String(localized: "Scanning… \(model.liveFiles) files · \(ByteCountFormatter.string(fromByteCount: model.liveBytes, countStyle: .file))")
        }
        guard let r = model.root else { return String(localized: "Where your space went") }
        let size = ByteCountFormatter.string(fromByteCount: r.size, countStyle: .file)
        let files = r.fileCount
        if model.incomplete { return String(localized: "Partial map · \(size) in \(files) files") }
        return model.lastDuration.map { String(localized: "\(size) in \(files) files in \(Int($0.rounded())) s") }
            ?? String(localized: "\(size) in \(files) files")
    }

    @PaneToolsBuilder private var tools: [PaneTool] {
        PaneTool.choice("disk-map.section", "Section", selection: $model.tab, options: [
            (StorageModel.Tab.browse, String(localized: "Browse")),
            (.largeFiles, String(localized: "Large Files")),
            (.changes, String(localized: "Changes")),
        ] + (model.denied.isEmpty ? [] : [(.skipped, String(localized: "Skipped (\(model.denied.count))"))]))
        if model.tab == .browse {
            PaneTool.toggle("disk-map.hide-chart", "Hide Chart", symbol: "sidebar.leading",
                            help: chartHidden ? "Show the chart beside the list" : "Hide the chart and give the list the whole pane",
                            isOn: $chartHidden)
            if !chartHidden {
                PaneTool.menu("disk-map.chart", "\(model.chart.title)", symbol: model.chart.symbol, help: "How to draw the disk map") {
                    Picker("View", selection: $model.chart) {
                        ForEach(StorageModel.Chart.allCases) { c in
                            Label {
                                Text(c.title)
                                Text(c.detail)
                            } icon: {
                                Image(systemName: c.symbol)
                            }
                            .tag(c)
                        }
                    }
                    .pickerStyle(.inline)
                }
                PaneTool.toggle("disk-map.kind-colors", "Color by Kind", symbol: "paintpalette",
                                help: "Color by file kind instead of by folder", isOn: $model.colorByKind)
            }
        }
        if model.scanning || startingMap {
            PaneTool.button("disk-map.stop", "Stop Scan", symbol: "stop.fill", help: "Stop scanning") { model.cancelScan() }
        } else {
            PaneTool.menu("disk-map.refresh", "\(model.refreshTitle)", symbol: "arrow.clockwise",
                          help: "Refresh the open folder (⌘R), or choose Rescan Entire Map",
                          enabled: !model.trashing && model.opened == nil, primary: { model.refreshCurrent() }) {
                Button(model.refreshTitle, action: model.refreshCurrent)
                    .disabled(model.opened != nil)
                Button("Rescan Entire Map", action: model.rescan)
            }
        }
        PaneTool.menu("disk-map.places", "Places", symbol: "externaldrive", help: "Map a common folder or a disk") {
            PlacesMenuItems(model: model, places: places)
        }
        PaneTool.button("disk-map.choose", "Choose Folder", symbol: "folder.badge.plus", help: "Map another folder or disk (⌘O)") {
            model.chooseFolder()
        }
    }

    /// The chart takes what the list leaves. The user drags the divider to
    /// set the list's width, which is kept, or hides the chart for a list as
    /// wide as the pane. Neither ever runs past the window, whatever its size.
    private var browse: some View {
        Group {
            if model.root == nil && !model.scanning && !startingMap {
                ContentUnavailableView {
                    Label("No Mapped Contents", systemImage: "internaldrive")
                } actions: {
                    Button("Scan Again", action: model.refreshCurrent)
                        .disabled(model.trashing)
                }
            } else if chartHidden && model.root == nil {
                DeferredMapActivity(model: model)
            } else if chartHidden {
                InspectorList(model: model)
            } else {
                ListSplit(width: $listWidth) { chart } list: { InspectorList(model: model) }
            }
        }
    }

    private var chart: some View {
        let waiting = startingMap || model.awaitingChart
        return ZStack {
            if waiting {
                DeferredMapActivity(model: model)
            } else {
                mappedChart
            }
        }
    }

    private var mappedChart: some View {
        ZStack {
            if model.currentIsEmpty {
                ContentUnavailableView("No Mapped Contents", systemImage: "folder",
                    description: Text("This folder has no files or folders in the current map."))
                    .transition(.opacity)
            } else {
                DiskChart(model: model)
                    .transition(.opacity)
            }
        }
        .animation(reduceMotion ? nil : Motion.content, value: model.currentIsEmpty)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // Under the chart, never over it: boxes and bars fill their area.
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if model.colorByKind { KindLegend() }
        }
        .contextMenu { ChartMenu(model: model) }
        // The chart is drawn, not built from views: VoiceOver gets its
        // folders here, the same ones the list beside it shows.
        .accessibilityElement(children: .contain)
        .accessibilityLabel(
            model.current.map { String(localized: "\(model.chart.title) of \($0.name)") }
                ?? String(localized: "\(model.chart.title) of the disk"))
        .accessibilityChildren {
            if model.currentIsEmpty {
                Text("No Mapped Contents")
                    .accessibilityValue(Text("This folder has no files or folders in the current map."))
            } else if let current = model.current {
                // Only announce published branches, using the same ranks as the bars.
                let folders = model.barRanks(in: current).shown.compactMap { part -> Folder? in
                    if case .folder(let f) = part { return f }
                    return nil
                }
                ForEach(folders.prefix(30), id: \.path) { f in
                    Text(f.name)
                        .accessibilityValue(Self.share(f, of: model.current))
                        .accessibilityAddTraits(.isButton)
                        .accessibilityAction { model.open(f) }
                }
            }
        }
    }
}

/// The chart the model has chosen. The one being left stays in place and
/// fades out while the next is laid out and fades in, so the pane never
/// shows an empty frame between them.
struct DiskChart: View {
    let model: StorageModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            Group {
                switch model.chart {
                case .rings: SunburstChart(model: model)
                case .wheel: SliceChart(model: model, style: .wheel)
                case .pie: SliceChart(model: model, style: .pie)
                case .boxes: TreemapChart(model: model)
                case .columns: ColumnsChart(model: model)
                case .bars: BarsChart(model: model)
                }
            }
            .id(model.chart)
            .transition(.opacity)
        }
        .animation(reduceMotion ? nil : Motion.content, value: model.chart)
    }
}

/// Keep the same split while the first bytes arrive. A quick scan never
/// builds the rings or fades the new map in from a blank background.
struct DeferredMapActivity: View {
    let model: StorageModel
    @State private var visible = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Color.clear.overlay {
            if visible { DiskMapLoading(files: model.liveFiles).transition(.opacity) }
        }
        .allowsHitTesting(false)
        .task {
            guard !visible else { return }
            do { try await Task.sleep(for: DSLoading.delay) } catch { return }
            guard !Task.isCancelled, model.awaitingChart else { return }
            withAnimation(reduceMotion ? nil : Motion.content) { visible = true }
        }
    }
}

/// Fixed bounds keep the sweep steady as the file count changes. There
/// is no estimated percentage until the disk has actually been measured.
struct DiskMapLoading: View {
    @Environment(\.palette) private var palette
    let files: Int

    var body: some View {
        GeometryReader { geo in
            let side = min(360, geo.size.width, geo.size.height)
            ZStack {
                PulseRings()
                VStack(spacing: DS.Space.sm) {
                    if side >= 270 {
                        Image(systemName: "internaldrive.fill")
                            .font(.title)
                            .foregroundStyle(palette.accentText.color)
                            .accessibilityHidden(true)
                    }
                    Text("Scanning…")
                        .font(.headline)
                    Text("\(files) files so far")
                        .font(.callout.monospacedDigit())
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                        .foregroundStyle(.secondary)
                }
                .multilineTextAlignment(.center)
                .frame(width: side * 0.6)
                .accessibilityElement(children: .combine)
            }
            .frame(width: side, height: side)
            .position(x: geo.size.width / 2, y: geo.size.height / 2)
        }
        .padding(DS.Space.lg)
    }
}

extension StorageView {
    /// "1,2 GB, 14 % of Library", for VoiceOver.
    static func share(_ f: Folder, of parent: Folder?) -> String {
        let size = ByteCountFormatter.string(fromByteCount: f.size, countStyle: .file)
        guard let parent, parent.size > 0 else { return size }
        return String(localized: "\(size), \(Int((Double(f.size) / Double(parent.size) * 100).rounded())) % of \(parent.name)")
    }
}

/// Right-click on the chart: acts on the segment under the pointer.
struct ChartMenu: View {
    let model: StorageModel

    var body: some View {
        switch model.hovered {
        case .folder(let f)?:
            let path = f.path
            Button("Open") { model.open(f) }
            Button("Select in List") { model.selection = [path] }
            Divider()
            Button(model.isMarked(path) ? String(localized: "Unchoose") : String(localized: "Choose for Removal")) {
                model.toggle(Marked(path: path, name: f.name, size: f.size, isFolder: true))
            }
            Divider()
            FileMenuItems(paths: [path])
        case .files(let f)?:
            if f !== model.current {
                Button("Open \(f.name)") { model.open(f) }
                Divider()
            }
            FileMenuItems(paths: [f.path], canOpen: false)
        case nil:
            if let cur = model.current {
                if cur.parent != nil { Button("Enclosing Folder") { model.back() } }
                FileMenuItems(paths: [cur.path], canOpen: false)
            }
        }
    }
}

/// Finder-style path bar: one line, scrolls sideways when deep, every
/// level clickable, the current folder emphasized.
struct PathBar: View {
    let model: StorageModel

    var body: some View {
        HStack(spacing: DS.Space.sm) {
            if model.tab == .browse {
                breadcrumbs
            } else {
                // These sections describe the entire scan, even when Browse
                // is several folders deep. Don't offer unrelated navigation.
                Image(systemName: "internaldrive").foregroundStyle(.secondary)
                DSPath(model.rootPath, .body, lines: 1)
                    .help(model.rootPath)
                    .contextMenu { FileMenuItems(paths: [model.rootPath], canOpen: false) }
                Spacer(minLength: DS.Space.sm)
                if model.tab == .largeFiles {
                    DSText("Every file of 1 MB or more from the current scan", .metadata)
                }
            }
            if model.scanning && (model.tab != .browse || !model.awaitingChart) {
                HStack(spacing: DS.Space.sm) {
                    PulseDot().accessibilityHidden(true)
                    Text("Scanning…").font(.callout).foregroundStyle(.secondary)
                }
                .fixedSize()
            } else if model.tab == .browse, let space = model.diskSpace, let root = model.root, !model.scanning {
                OutsideTheMap(space: space, mapped: root.size, showDetails: model.loadDiskSnapshots) { model.showSystemData = true }
                    .fixedSize()
            }
        }
        .padding(.horizontal, DS.Space.page)
        .frame(minHeight: 40)
        .background(.bar)
        .overlay(alignment: .bottom) { Divider() }
    }

    @ViewBuilder private var breadcrumbs: some View {
        Button(action: model.back) {
            Label("Back", systemImage: "chevron.backward")
                .labelStyle(.titleAndIcon).fixedSize()
        }
        .disabled(model.current?.parent == nil)
        .help(model.current?.parent.map { String(localized: "Back to \($0.name) (⌘↑)") } ?? String(localized: "You're at the top"))
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    let lineage = model.lineage
                    ForEach(Array(lineage.enumerated()), id: \.offset) { i, f in
                        if i > 0 {
                            Image(systemName: "chevron.right").font(.caption2.weight(.semibold)).foregroundStyle(.tertiary)
                        }
                        let last = i == lineage.count - 1
                        Group {
                            if last { segment(f, first: i == 0, current: true) }
                            else { Button { model.open(f) } label: { segment(f, first: i == 0, current: false) } }
                        }
                        .buttonStyle(.plain)
                        .contextMenu { FileMenuItems(paths: [f.path], canOpen: false) }
                        .help(f.path)
                        .id(i)
                    }
                }
            }
            .accessibilityIdentifier("diskMap.breadcrumbs")
            .onChange(of: model.lineage.count) { _, n in
                if n > 1 { proxy.scrollTo(n - 1, anchor: .trailing) }
            }
        }
    }

    private func segment(_ folder: Folder, first: Bool, current: Bool) -> some View {
        Label(first ? displayRoot(folder) : folder.name, systemImage: first ? "internaldrive" : "folder")
            .lineLimit(1).fixedSize()
            .font(.callout.weight(current ? .semibold : .regular))
            .foregroundStyle(current ? .primary : .secondary)
    }

    private func displayRoot(_ f: Folder) -> String {
        f.path == Home.path ? String(localized: "Home") : f.path
    }
}

/// What's used on the disk but isn't in the map, and why: the system, apps
/// and other users outside the mapped folder, and space macOS frees by itself.
struct OutsideTheMap: View {
    let space: DiskSpace
    let mapped: Int64
    var showDetails: () -> Void = {}
    var showSystemData: () -> Void = {}
    @State private var open = false

    var body: some View {
        Button {
            open = true
            showDetails()
        } label: {
            Label("\(ByteSize.format(space.outside(mapped: mapped))) not in the map", systemImage: "questionmark.circle")
                .labelStyle(.titleAndIcon)
                .fixedSize()
        }
        .help("What's on the disk but isn't in this map")
        .popover(isPresented: $open, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: DS.Space.sm) {
                Text("Not in the Map").font(.headline)
                row(String(localized: "Used on the disk"), space.used)
                row(String(localized: "In this map"), mapped)
                row(String(localized: "Not in the map"), space.outside(mapped: mapped))
                DSText("macOS itself, apps and other users' folders outside the mapped folder, and folders MyMole couldn't read.", .metadata)
                Divider()
                row(String(localized: "Purgeable"), space.purgeable)
                DSText(purgeableText, .metadata)
                Divider()
                Button("What's in System Data…") {
                    open = false
                    showSystemData()
                }
            }
            .padding(DS.Space.lg)
            .frame(width: 340)
            .dialogKeyboard(windowControls: false)
        }
    }

    private var purgeableText: String {
        let count = space.snapshots?.count ?? 0
        let snapshots = count == 0 ? "" : String(localized: " \(count) local Time Machine snapshots are on this disk.")
        return String(localized: "Counted as free, as Finder does: macOS frees it by itself when space is needed, mostly caches it manages and local Time Machine snapshots.") + snapshots
    }

    private func row(_ title: String, _ bytes: Int64) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text(ByteSize.format(bytes)).monospacedDigit().foregroundStyle(.secondary)
        }
        .font(.callout)
    }
}

struct KindLegend: View {
    var body: some View {
        DSFlow(spacing: DS.Space.md) {
            ForEach(FileKind.allCases, id: \.self) { k in
                HStack(spacing: 6) {
                    RoundedRectangle(cornerRadius: 2).fill(ChartColors.kind(k)).frame(width: 10, height: 10)
                    Text(k.title).font(.caption)
                }
            }
        }
        .padding(.horizontal, Theme.pad)
        .padding(.vertical, DS.Space.sm)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Folders the scan couldn't open, so a gap in the numbers is never silent.
struct SkippedView: View {
    let model: StorageModel

    var body: some View {
        if model.denied.isEmpty {
            ContentUnavailableView(
                model.scanning ? String(localized: "Scan Still Running") : String(localized: "No Unreadable Folders"),
                systemImage: model.scanning ? "hourglass" : "checkmark.circle",
                description: Text(
                    model.scanning
                        ? "Folders the scan can't read appear here. The result is complete when scanning finishes."
                        : "This scan reported no folders it couldn't read."))
        } else {
            List {
                VStack(alignment: .leading, spacing: 8) {
                    Text("\(model.denied.count) folders couldn't be read").font(.headline)
                    Text(
                        "Their contents aren't counted above. Most are protected by macOS; Full Disk Access lets MyMole see inside the ones that belong to you."
                    )
                    .font(.callout).foregroundStyle(.secondary)
                    Button("Open Full Disk Access Settings") { FullDiskAccess.openSettings() }
                }
                .padding(.vertical, 6)
                .listRowSeparator(.hidden)
                ForEach(model.denied, id: \.self) { p in
                    Label {
                        DSPath(p, .body)
                    } icon: {
                        Image(systemName: "lock.fill")
                    }
                    .contextMenu { FileMenuItems(paths: [p], canOpen: false) }
                }
            }
            .listStyle(.inset)
            .scrollContentBackground(.hidden)
        }
    }
}

/// What's marked, and the way to remove it.
struct BasketBar: View {
    @Bindable var model: StorageModel

    var body: some View {
        DSActionBar {
            if model.trashing {
                PulseDot()
                DSText(activity, .body)
                if model.removalPhase == .moving, let progress = model.moveProgress {
                    DSItemProgress(done: progress.done, total: progress.total)
                        .accessibilityIdentifier("disk-map.move.progress")
                }
            } else {
                DSIcon(symbol: "checklist")
                DSText("\(model.marked.count) chosen · \(Freeing.phrase(model.markedBytes, frees: model.markedFrees))", .body)
            }
        } trailing: {
            if model.trashing {
                if model.removalPhase != .restoring {
                    Button(model.removalStopping ? "Stopping…" : "Stop", action: model.stopRemoval)
                        .disabled(!model.canStopRemoval)
                        .help("Stops before the next item. Anything already moved can be undone.")
                }
            } else {
            Button(DS.clearChoice) { model.marked.removeAll() }
                .accessibilityLabel("Clear the choice")
                .disabled(model.trashing)
            Button("Move to Trash…", action: model.beginTrashReview)
                .primaryAction()
                .disabled(!model.canTrash)
            }
        }
    }

    private var activity: String {
        if model.removalStopping { return String(localized: "Stopping after the current item…") }
        return switch model.removalPhase {
        case .preparing: String(localized: "Preparing to move…")
        case .stoppingScan: String(localized: "Stopping the scan before moving…")
        case .waiting: String(localized: "Waiting for another operation…")
        case .moving: String(localized: "Moving to the Trash…")
        case .restoring: String(localized: "Restoring…")
        case nil: String(localized: "Finishing…")
        }
    }
}

/// The last chance to look before anything moves. Flags protected paths
/// (skipped) and risky ones (your files, backups), and notes rebuildable ones.
/// Uses scan metadata and advisory details warmed while choosing. Fresh
/// protection and identity checks belong to the worker immediately before moving.
struct ReviewSheet: View {
    @Bindable var model: StorageModel
    @Environment(\.dismiss) private var dismiss
    @State private var resultsHeight: CGFloat
    /// Largest first; sorted once, then only shortened, however often the hints refresh.
    @State private var items: [Marked] = []
    private var hints: RemovalHints.Value? { model.currentRemovalHints }
    private var keepsUnreadable: Bool { hints?.keepsUnreadable == true }

    init(model: StorageModel) {
        self.model = model
        _resultsHeight = State(initialValue: min(360, max(148, CGFloat(model.marked.count) * 64)))
    }

    var body: some View {
        DSDialog(
            "Move \(model.marked.count) items to the Trash?",
            message: "\(Freeing.phrase(model.markedBytes, frees: model.markedFrees)). Everything goes to the Trash, so you can undo right after or put things back from the Trash later.",
            symbol: "trash"
        ) {
            if keepsUnreadable {
                DSNotice(
                    .critical,
                    "Your keep lists couldn't be read, so nothing is moved until they can be. Look at Deep Clean's list in Settings and your rules in Projects."
                )
            }
            List(items, id: \.path) { m in
                HStack(spacing: DS.Space.sm) {
                    Image(systemName: m.isFolder ? "folder.fill" : "doc.fill").foregroundStyle(.secondary)
                        .frame(width: DS.Size.iconColumn)
                    VStack(alignment: .leading, spacing: 2) {
                        DSName(m.name)
                        DSPath(m.path)
                        warning(m)
                    }
                    Spacer()
                    Text(Freeing.phrase(m.size, frees: hints?.itemFrees[m.path])).monospacedDigit()
                    Button {
                        model.unmark([m.path])
                    } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.borderless)
                    .help("Remove from the list")
                    .accessibilityLabel("Unchoose \(m.name)")
                }
                .padding(.vertical, DS.Space.xxs)
            }
            .scrollContentBackground(.hidden)
            .dialogWell(height: resultsHeight)
        } actions: {
            Button("Cancel") { dismiss() }
                .keyboardShortcut(.cancelAction)
            Button("Move to Trash") {
                dismiss()
                model.trashMarked()
            }
            .primaryAction()
            .keyboardShortcut(.defaultAction)
            .disabled(!model.canTrash || keepsUnreadable)
        }
        .onAppear {
            model.confirmationPresented()
            sort()
        }
        .onChange(of: model.markRevision) {
            items.removeAll { model.marked[$0.path] == nil }
            if items.count != model.marked.count { sort() }
        }
    }

    private func sort() { items = model.marked.values.sorted { $0.size > $1.size } }

    @ViewBuilder private func warning(_ m: Marked) -> some View {
        if Trasher.isProtected(m.path) {
            Label("Protected location — will be skipped", systemImage: "hand.raised.fill")
                .font(.caption).foregroundStyle(.red)
        } else if hints?.kept.contains(m.path) == true {
            Label("On one of your keep lists, or holds something that is — will be skipped", systemImage: "lock.shield.fill")
                .font(.caption).foregroundStyle(.orange)
        } else if let open = hints?.openIn[m.path], !open.isEmpty {
            Label("Open in \(open.joined(separator: ", ")) — quit it first, or it goes on writing to the file in the Trash", systemImage: "exclamationmark.triangle.fill")
                .font(.caption).foregroundStyle(.orange)
        } else if let risk = PathRisk.of(m.path) {
            riskLabel(risk)
        } else if let n = hints?.links[m.path], n > 0 {
            Label("Has \(n) other names (hard links) — its space stays in use until every name goes", systemImage: "link")
                .font(.caption).foregroundStyle(.secondary)
        } else if let risk = model.scannedRisk(for: m) {
            riskLabel(risk)
        } else if let r = model.root?.find(path: m.path)?.rebuildable {
            Label("\(r.label) — \(r.reason)", systemImage: "arrow.triangle.2.circlepath")
                .font(.caption).foregroundStyle(.green)
        }
    }

    private func riskLabel(_ risk: PathRisk) -> some View {
        Label(risk.reason, systemImage: "exclamationmark.triangle.fill")
            .font(.caption).foregroundStyle(risk.level == .caution ? .red : .orange)
    }
}

/// Result of the last move, with Undo while it's still possible.
struct NoticeToast: View {
    let model: StorageModel

    var body: some View {
        if let n = model.notice {
            DSUndoToast(text: n.text, canUndo: n.canUndo && model.canUndo, undo: { model.undoTrash(run: n.undoRunID) }, dismiss: { model.dismissNotice() })
        }
    }
}

/// Common folders and the disks mounted now, to map with one choice.
private struct PlacesMenuItems: View {
    let model: StorageModel
    let places: PlacesModel

    private var folders: [(String, String)] {
        let home = Home.path
        return [
            (String(localized: "Home"), home), (String(localized: "Desktop"), home + "/Desktop"),
            (String(localized: "Documents"), home + "/Documents"), (String(localized: "Downloads"), home + "/Downloads"),
            (String(localized: "Applications"), "/Applications"),
        ]
    }

    var body: some View {
        Group {
            Section("Folders") {
                ForEach(folders, id: \.1) { name, path in
                    Button(name) { model.map(place: path) }
                }
            }
            Section("Disks") {
                if places.volumes.isEmpty, places.job != nil { Text("Reading disks…") }
                ForEach(places.volumes) { v in
                    Button(v.available.map { String(localized: "\(v.name) · \(ByteSize.format($0)) free") } ?? v.name) {
                        model.map(place: v.path)
                    }
                }
            }
        }
    }
}

extension PaneDescriptor {
    static let diskMap = Self(
        title: { String(localized: "Disk Map") }, symbol: "chart.pie", group: .insight, shortcut: "8", needsDiskAccess: true, hasSearch: true,
        fileModels: { [$0.storage] }, busy: { $0.storage.scanning },
        refresh: { app, access in
            let model = app.storage
            let readOnly = model.opened != nil ? String(localized: "Saved scans are read-only.") : nil
            return (model.refreshTitle, scanBlocker(access ?? readOnly, busy: model.scanning || model.trashing), { @MainActor in model.refreshCurrent() })
        },
        undo: { trashUndo($0.storage) },
        view: { app in AnyView(StorageView(model: app.storage, limited: app.mapsLimited, open: { app.pane = $0 })) }
    )
}
