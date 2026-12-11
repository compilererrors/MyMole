import MyMoleDesign
import StorageKit
import SwiftUI
import SystemKit

/// The start page: how full the disk is, what Smart Scan checks, how the
/// Mac is doing and what the scans found. Every card that shows something a
/// pane has more of opens that pane; the tools themselves are in the sidebar.
struct DashboardView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.palette) private var palette
    let app: AppModel

    /// A light reading every few seconds keeps the tiles live.
    static let interval: Duration = .seconds(5)
    static let ring: CGFloat = 150
    static let ringLine: CGFloat = 14
    /// Smart Scan's button and what's under it.
    static let scanWidth: CGFloat = 200
    /// One Smart Scan module tile: room for its name and "99,99 GB".
    static let moduleMinimum: CGFloat = 170
    /// The narrowest a metric tile gets: four fit a row in the smallest
    /// window, each with room for "99,99 GB" at the tiles' tighter padding.
    static let statMinimum: CGFloat = 160
    static let listMinimum: CGFloat = 320
    /// Rows a list card shows at least, and at most in a tall window.
    static let listRows = 4
    static let listRowsMost = 12

    /// The window's height, the top's height and one list row's height, as
    /// last laid out: the lists take as many rows as there is room for.
    @State private var viewport: CGFloat = 0
    @State private var topHeight: CGFloat = 0
    @State private var rowHeight: CGFloat = 0

    private var greeting: LocalizedStringResource {
        let h = Calendar.current.component(.hour, from: .now)
        return h < 12 ? "Good morning" : h < 18 ? "Good afternoon" : "Good evening"
    }

    /// Below this the Trash isn't worth a word on the Dashboard.
    static let trashNoteMinimum: Int64 = 50 * 1_048_576

    /// What moved to the Trash still takes its room on the disk: disk use
    /// stays the same until the Trash is emptied, and the Dashboard says so.
    static func trashNote(frees: Int64?) -> String? {
        guard let frees, frees >= trashNoteMinimum else { return nil }
        return String(localized: "\(ByteSize.format(frees)) is in the Trash. Disk use goes down once it's emptied.")
    }

    /// As many list rows as fit below the top, so a tall window is filled
    /// rather than left empty; a short one keeps `listRows` and scrolls.
    /// `chrome` is what the lists take besides their rows.
    static func listRows(viewport: CGFloat, top: CGFloat, row: CGFloat, chrome: CGFloat) -> Int {
        guard viewport > 0, top > 0, row > 0 else { return listRows }
        let room = viewport - top - chrome
        return min(listRowsMost, max(listRows, Int((room / row).rounded(.down))))
    }

    /// The page's insets, the gap above the lists and a list's heading.
    @MainActor private var listChrome: CGFloat {
        2 * DS.Space.lg + DS.Space.section + DS.Space.sm + 22
    }

    private var shownRows: Int {
        Self.listRows(viewport: viewport, top: topHeight, row: rowHeight, chrome: listChrome)
    }

    var body: some View {
        DSPage(width: .full) {
            top
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { topHeight = $0 }
            DSTiles(minimum: Self.listMinimum, spacing: Theme.gap) {
                recent
                DashboardFindsView(app: app, limit: shownRows) { rowHeight = $0 }
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { viewport = $0 }
        .paneToolbar(greeting, subtitle: "Here's how your Mac is doing")
        .task {
            await app.refreshHistory()
            // Read afresh on arrival: files trashed in another pane a moment
            // ago are in the note at once, not after the Trash's next reading.
            if !Task.isCancelled, app.fullDiskAccess { await app.trash.refresh(force: true) }
        }
        .liveRefresh(every: AppModel.paced(Self.interval), events: .volumes) {
            await app.refreshOverview()
            if !Task.isCancelled, app.fullDiskAccess { app.trash.refreshSoon() }
        }
    }

    // MARK: Top

    /// Most important first: the disk with the one action, Smart Scan's
    /// modules, then the live readings, each group under its own heading.
    private var top: some View {
        VStack(alignment: .leading, spacing: DS.Space.section) {
            if !app.canScan { accessNotice }
            if let note = Self.trashNote(frees: app.trash.frees) {
                DSNotice(.info, note) {
                    Button("Empty Trash…") { Task { await app.trash.askToEmpty() } }
                        .disabled(!app.trash.canEmpty)
                }
            }
            hero
            VStack(alignment: .leading, spacing: DS.Space.sm) {
                VStack(alignment: .leading, spacing: DS.Space.xxs) {
                    DSSectionHeader("Smart Scan")
                    Text(app.smartScanScope)
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, DS.Space.xs)
                }
                DSTiles(minimum: Self.moduleMinimum, spacing: Theme.gap) {
                    ForEach(app.smartScanModules) { pane in
                        let state = app.moduleState(pane)
                        DashboardModuleTile(pane: pane, state: state, value: moduleValue(pane, state)) {
                            if pane == .duplicates { app.duplicatesShow = .identical }
                            app.pane = pane
                        }
                    }
                }
            }
            VStack(alignment: .leading, spacing: DS.Space.sm) {
                DSSectionHeader(Pane.status.title)
                stats
            }
        }
    }

    private var accessNotice: some View {
        DSNotice(
            .warning,
            app.edition.isSandboxed
                ? "MyMole needs access to your home folder before it can scan. What's shown is from earlier scans."
                : "MyMole needs Full Disk Access before it can scan. What's shown is from earlier scans."
        ) {
            Button("Set Up…") { app.pane = .clean }
        }
    }

    /// The startup disk and the page's one action. The disk side opens the
    /// Disk Map; narrow windows put the action under it.
    private var hero: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: DS.Space.xl) {
                disk
                Spacer(minLength: DS.Space.lg)
                scanAction
            }
            VStack(alignment: .leading, spacing: DS.Space.lg) {
                disk
                scanAction
            }
        }
        .padding(DS.Space.sm)
        .card()
    }

    private var disk: some View {
        let volume = app.startupVolume
        let fraction = (volume?.usedPercent ?? 0) / 100
        return Button {
            app.pane = .diskMap
        } label: {
            HStack(spacing: DS.Space.xl) {
                ZStack {
                    Circle().stroke(.quaternary, lineWidth: Self.ringLine)
                    Circle()
                        .trim(from: 0, to: fraction)
                        .stroke(Theme.load(fraction * 100), style: StrokeStyle(lineWidth: Self.ringLine, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.8), value: fraction)
                    VStack(spacing: 2) {
                        Metric(volume.map { "\(Int($0.usedPercent))%" } ?? "—")
                            .accessibilityLabel(volume.map { String(localized: "\(Int($0.usedPercent)) percent of the disk used") } ?? String(localized: "Disk use not read yet"))
                        Text("disk used").font(.caption).foregroundStyle(.secondary)
                    }
                }
                .frame(width: Self.ring, height: Self.ring)
                VStack(alignment: .leading, spacing: DS.Space.xs) {
                    HStack(spacing: DS.Space.xs) {
                        Text(verbatim: volume?.name ?? "")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                            .accessibilityHidden(true)
                    }
                    Text(volume.map { String(localized: "\(ByteSize.format($0.available)) free") } ?? "—")
                        .font(DS.MetricRole.hero.font)
                        .monospacedDigit()
                        .dsNumericTransition()
                        .lineLimit(1)
                    if let volume {
                        Text("\(ByteSize.format(volume.used)) of \(ByteSize.format(volume.total))")
                            .font(.callout.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                .fixedSize()
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .help("Open \(Pane.diskMap.title)")
    }

    /// Smart Scan's button, always in one place and one width so Stop Scan
    /// doesn't move it; under it how far the scan has come, or when it last ran.
    private var scanAction: some View {
        let modules = app.smartScanModules
        let done = modules.filter { let s = app.moduleState($0); return s != .waiting && s != .running }.count
        let last = modules.compactMap { app.smartScanFinishedAt($0) }.max()
        return VStack(spacing: DS.Space.sm) {
            Button {
                if app.smartScanning { app.stopSmartScan() }
                else { app.scanAll() }
            } label: {
                Label(app.smartScanning ? String(localized: "Stop Scan") : String(localized: "Scan"),
                      systemImage: app.smartScanning ? "stop.fill" : "sparkles")
                    .frame(minWidth: Self.scanWidth - 40)
            }
            .primaryAction()
            .controlSize(.extraLarge)
            .help(app.smartScanScope)
            Group {
                if app.smartScanning {
                    DSItemProgress(done: done, total: modules.count,
                                   text: Phrase(verbatim: String(localized: "\(done.formatted()) of \(modules.count.formatted())")))
                } else if let last {
                    Text("Scanned \(last.formatted(.relative(presentation: .named)))")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Text(verbatim: " ").font(.caption)
                }
            }
            .frame(height: 16)
        }
        .frame(width: Self.scanWidth)
    }

    /// What a module tile leads with: what it found, Optimize's count of
    /// tasks that would change something, or a dash before its first scan.
    private func moduleValue(_ pane: Pane, _ state: ModuleState) -> String {
        let scanned = state == .done || state == .partial || state == .earlier
        if pane == .optimize { return scanned || app.maintenance.willChange > 0 ? app.maintenance.willChange.formatted() : "—" }
        let bytes = app.found(pane)
        return bytes > 0 || scanned ? ByteSize.format(bytes) : "—"
    }

    private var stats: some View {
        DSTiles(minimum: Self.statMinimum, spacing: Theme.gap) {
            stat("Health", opens: .status) {
                let health = app.overviewHealth
                Metric(health?.scoreText ?? "—")
                DSText(health?.summary ?? " ", .metadata)
            }
            stat("CPU", opens: .status) {
                let cpu = app.overview?.cpu
                Metric(cpu.map { "\(Int($0.usage.rounded()))%" } ?? "—")
                UsageBar(fraction: (cpu?.usage ?? 0) / 100)
            }
            stat("Memory", opens: .status) {
                let memory = app.overview?.memory
                Metric(memory.map { "\(Int($0.usedPercent))%" } ?? "—")
                UsageBar(fraction: (memory?.usedPercent ?? 0) / 100)
            }
            stat("Last cleanup", opens: .history) {
                if let last = app.lastCleanup {
                    Metric(ByteSize.format(last.freedBytes))
                    // Moved, not yet free: the Trash holds it until it's emptied.
                    Text(last.kind == .trash || last.deleted > 0
                        ? last.date.formatted(.relative(presentation: .named))
                        : String(localized: "\(last.date.formatted(.relative(presentation: .named))) · in the Trash until it's emptied"))
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Metric(String(localized: "Never"))
                    Text("Nothing cleaned yet").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func stat(_ caption: LocalizedStringResource, opens pane: Pane, @ViewBuilder content: () -> some View) -> some View {
        Button {
            app.pane = pane
        } label: {
            StatTile(caption: caption, linked: true, padding: DS.Space.md, content: content)
        }
        .buttonStyle(DSTileButtonStyle())
        .help("Open \(pane.title)")
    }

    // MARK: Lists

    private var recent: some View {
        // The runs that removed something, as the Last cleanup tile counts them.
        let runs = app.cleanups.filter { $0.freedSomething && $0.freedBytes > 0 }.prefix(shownRows)
        return DSSection("Recent cleanups") {
            if runs.isEmpty { DashboardEmpty(symbol: "clock.arrow.circlepath", text: "Cleanups you run show up here.") }
            ForEach(Array(runs)) { run in
                DashboardResultLink(
                    symbol: run.symbol, name: run.title, detail: run.date.formatted(.relative(presentation: .named)),
                    bytes: run.freedBytes, help: "Open \(Pane.history.title)", measured: { rowHeight = $0 }
                ) {
                    app.pane = .history
                }
            }
        }
        .filling()
    }
}

/// One Smart Scan module on the Dashboard, a tile like the live readings:
/// what it found as the big number, its state under it. Opens its pane.
private struct DashboardModuleTile: View {
    @Environment(\.palette) private var palette
    let pane: Pane
    let state: ModuleState
    let value: String
    let action: () -> Void

    private var tint: Color {
        switch state {
        case .running: palette.accentText.color
        case .partial, .earlier: palette.warning
        case .failed: palette.critical
        default: .secondary
        }
    }

    /// The state on a line of its own starts like a sentence.
    private var stateText: String {
        let text = state.text
        return text.prefix(1).localizedUppercase + text.dropFirst()
    }

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: DS.Space.sm) {
                HStack(spacing: DS.Space.xs) {
                    Image(systemName: pane.symbol)
                        .font(.body.weight(.medium))
                        .foregroundStyle(palette.accentText.color)
                        .frame(width: 20, alignment: .leading)
                    Text(verbatim: pane.title)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                }
                Metric(value)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                HStack(spacing: DS.Space.xs) {
                    if state == .running {
                        PulseDot(tint: tint, size: 6)
                    } else if state == .partial || state == .failed || state == .earlier {
                        Image(systemName: "exclamationmark.triangle.fill").font(.caption2).foregroundStyle(tint)
                    }
                    Text(stateText).font(.caption).foregroundStyle(tint).lineLimit(1)
                }
            }
            .frame(maxHeight: .infinity, alignment: .topLeading)
            .card(padding: DS.Space.md)
        }
        .buttonStyle(DSTileButtonStyle())
        // One line for VoiceOver, as the tile reads: name, state and what it found.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: "\(pane.title): \(state.text), \(value)"))
        .accessibilityAddTraits(.isButton)
        .help("Open \(pane.title)")
    }
}

/// An empty list card says why it's empty in its middle, not in a corner.
private struct DashboardEmpty: View {
    let symbol: String
    let text: LocalizedStringResource

    var body: some View {
        VStack(spacing: DS.Space.sm) {
            Image(systemName: symbol).font(.title2).foregroundStyle(.tertiary)
                .accessibilityHidden(true)
            DSText(text, .lead)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, minHeight: 120, maxHeight: .infinity)
    }
}

/// Holds the last ranking while a replacement is prepared. Unrelated live
/// dashboard readings leave the source revisions and the worker alone.
private struct DashboardFindsView: View {
    let app: AppModel
    /// Rows shown now; the ranking keeps the most a tall window shows, so
    /// resizing the window never ranks again.
    let limit: Int
    let measured: (CGFloat) -> Void
    @State private var ranked = OffMain<[Find]>([])

    /// Where a find is, which pane found it and how old that scan is, apart
    /// from the Mac's own readings above, which are live.
    private func findDetail(_ find: Find) -> String {
        guard let at = app.scannedAt(of: find.pane) else { return find.location + " · " + find.pane.title }
        return find.location + " · " + String(localized: "\(find.pane.title) · scanned \(at.formatted(.relative(presentation: .named)))")
    }

    var body: some View {
        let sources = Pane.dashboardFindPanes.compactMap { $0.descriptor.dashboardFinds?(app) }
        DSSection("Biggest finds") {
            if ranked.value.isEmpty {
                DashboardEmpty(
                    symbol: "sparkle.magnifyingglass",
                    text: app.anyScanRunning ? "Scanning…"
                        : ranked.working ? "Loading…"
                        : Pane.dashboardFindPanes.allSatisfy { app.scannedAt(of: $0) == nil }
                            ? "Nothing scanned yet. Smart Scan looks for what could go."
                            : "Nothing to clean in what was scanned.")
            }
            ForEach(ranked.value.prefix(limit)) { find in
                DashboardResultLink(
                    symbol: find.pane.symbol, name: find.name, detail: findDetail(find), bytes: find.bytes,
                    help: "Show in \(find.pane.title)", measured: measured
                ) {
                    app.show(find)
                }
            }
        }
        .filling()
        .task(id: sources.map(\.revision)) {
            await ranked.update(count: sources.reduce(0) { $0 + $1.count }, inlineLimit: 0) {
                Find.biggest(sources.flatMap { $0.finds() }, limit: DashboardView.listRowsMost)
            }
        }
    }
}

private struct DashboardResultLink: View {
    @Environment(\.palette) private var palette
    let symbol: String
    let name: String
    let detail: String
    let bytes: Int64
    let help: LocalizedStringKey
    /// A row's full height as its list draws it, padding and hairline included.
    let measured: (CGFloat) -> Void
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: DS.Space.sm) {
                DSIcon(symbol: symbol, tint: palette.accentText.color)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: DS.Space.xxs) {
                    DSName(name, .body, lines: 1)
                    DSText(detail, .metadata, lines: 1)
                }
                .layoutPriority(1)
                Spacer(minLength: DS.Space.sm)
                DSValue(bytes: bytes)
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .help(help)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { measured($0 + 2 * DS.Space.md + 1) }
    }
}

struct DashboardFindSource: Sendable {
    let revision: UInt64
    let count: Int
    let finds: @Sendable () -> [Find]
}

/// One of the biggest things the last scans found that could go.
struct Find: Identifiable, Equatable, Sendable {
    let pane: Pane
    /// The item's path: what its pane selects it by.
    let path: String
    let name: String
    let bytes: Int64

    var id: String { pane.rawValue + ":" + path }

    /// The folder it's in, so two finds of one name can be told apart.
    var location: String { location(home: Home.path) }

    func location(home: String) -> String {
        let folder = (path as NSString).deletingLastPathComponent
        return folder == home ? "~" : folder.hasPrefix(home + "/") ? "~" + folder.dropFirst(home.count) : folder
    }

    /// Picks each visible rank from the full reports, without sorting all
    /// candidates. A parent and its descendants account for the same space.
    static func biggest(_ finds: [Find], limit: Int) -> [Find] {
        guard limit > 0 else { return [] }
        var listed: [String] = []
        var out: [Find] = []
        for _ in 0..<limit {
            var best: Find?
            for find in finds where find.bytes > 0 {
                if let best, find.bytes < best.bytes || (find.bytes == best.bytes && find.id >= best.id) { continue }
                if listed.contains(where: {
                    $0 == find.path || find.path.hasPrefix($0 + "/") || $0.hasPrefix(find.path + "/")
                }) { continue }
                best = find
            }
            guard let best else { break }
            listed.append(best.path)
            out.append(best)
        }
        return out
    }
}

extension AppModel {
    /// Opens a find's pane with it selected. Selecting only highlights the
    /// row: nothing is chosen for removal.
    func show(_ find: Find) {
        find.pane.descriptor.selectFind(self, find.path)
        pane = find.pane
    }
}

extension PaneDescriptor {
    static let dashboard = Self(
        title: { String(localized: "Dashboard") }, symbol: "gauge.with.dots.needle.67percent", shortcut: "1",
        refresh: { app, _ in
            (String(localized: "Scan All"), app.canScan ? nil : String(localized: "MyMole needs access first."), { @MainActor in app.scanAll() })
        },
        view: { AnyView(DashboardView(app: $0)) }
    )
}
