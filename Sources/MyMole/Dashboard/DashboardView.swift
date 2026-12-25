import MyMoleDesign
import StorageKit
import SwiftUI
import SystemKit

/// The start page: how full the disk is, what Smart Scan checks, how the
/// Mac is doing and what the scans found. Every card that shows something a
/// pane has more of opens that pane; the tools themselves are in the sidebar.
struct DashboardView: View {
    @Environment(\.palette) private var palette
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    let app: AppModel

    /// A light reading every few seconds keeps the tiles live.
    static let interval: Duration = .seconds(5)
    /// Smart Scan's button and what's under it.
    static let scanWidth: CGFloat = 200
    /// One Smart Scan module tile: room for its name and "99,99 GB".
    static let moduleMinimum: CGFloat = 170
    static let listMinimum: CGFloat = 320
    /// Rows a list card shows at least, and at most in a tall window.
    nonisolated static let listRows = 4
    nonisolated static let listRowsMost = 12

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
    nonisolated static let trashNoteMinimum: Int64 = 50 * 1_048_576

    /// What moved to the Trash still takes its room on the disk: disk use
    /// stays the same until the Trash is emptied, and the Dashboard says so.
    nonisolated static func trashNote(frees: Int64?) -> String? {
        guard let frees, frees >= trashNoteMinimum else { return nil }
        return String(localized: "\(ByteSize.format(frees)) is in the Trash. Disk use goes down once it's emptied.")
    }

    /// As many list rows as fit below the top, so a tall window is filled
    /// rather than left empty; a short one keeps `listRows` and scrolls.
    /// `chrome` is what the lists take besides their rows.
    nonisolated static func listRows(viewport: CGFloat, top: CGFloat, row: CGFloat, chrome: CGFloat) -> Int {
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
        DSPage(width: .readable) {
            top
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { topHeight = $0 }
            DSTiles(minimum: Self.listMinimum, spacing: Theme.gap) {
                recent
                DashboardFindsView(app: app, limit: shownRows) { rowHeight = $0 }
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { viewport = $0 }
        .modifier(DashboardPreparation(app: app))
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
            if !app.canScan && !app.diskAccess.awaitingFirstResult { accessNotice }
            hero
            if let note = Self.trashNote(frees: app.trash.frees) {
                DSNotice(.info, note) {
                    Button("Empty Trash…") { Task { await app.trash.askToEmpty() } }
                        .disabled(!app.trash.canEmpty)
                }
            }
            VStack(alignment: .leading, spacing: DS.Space.sm) {
                HStack(spacing: DS.Space.xxs) {
                    DSSectionHeader("Smart Scan")
                    DSInfoButton(title: String(localized: "Smart Scan"), detail: app.smartScanScope)
                }
                DSTiles(minimum: Self.moduleMinimum, spacing: Theme.gap) {
                    ForEach(app.smartScanModules) { pane in
                        let state = app.moduleState(pane)
                        let value = moduleValue(pane, state)
                        DashboardModuleTile(pane: pane, state: state, value: value.text, quiet: value.quiet) { app.openModule(pane) }
                    }
                }
            }
            VStack(alignment: .leading, spacing: DS.Space.sm) {
                DSSectionHeader(Pane.status.title)
                DashboardReadings(health: app.overviewHealth, cpu: app.overview?.cpu,
                                  memory: app.overview?.memory, lastCleanup: app.lastCleanup) { app.pane = $0 }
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

    /// The startup disk, what the scans found and the page's one action. The
    /// disk side opens the Disk Map; narrower windows put what was found
    /// over the action, and the narrowest put both under the disk.
    private var hero: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: DS.Space.xl) {
                disk
                Spacer(minLength: DS.Space.lg)
                if hasFinds {
                    foundSummary(alignment: .leading)
                    Spacer(minLength: DS.Space.lg)
                }
                scanAction
            }
            HStack(spacing: DS.Space.xl) {
                disk
                Spacer(minLength: DS.Space.lg)
                VStack(spacing: DS.Space.md) {
                    if hasFinds { foundSummary(alignment: .center) }
                    scanAction
                }
            }
            VStack(alignment: .leading, spacing: DS.Space.lg) {
                disk
                if hasFinds { foundSummary(alignment: .leading) }
                scanAction
            }
        }
        .task(id: app.foundRequest) { await app.updateFoundTotal(app.foundRequest) }
        .padding(.horizontal, DS.Space.xl)
        .padding(.vertical, DS.Space.lg)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            if !reduceTransparency {
                RoundedRectangle(cornerRadius: DS.Radius.card, style: .continuous)
                    .fill(LinearGradient(colors: [palette.accentText.color.opacity(0.09), .clear, palette.accentText.color.opacity(0.025)],
                                         startPoint: .topLeading, endPoint: .bottomTrailing))
                    .allowsHitTesting(false)
            }
        }
        .dsCard()
    }

    private var disk: some View {
        Button { app.pane = .diskMap } label: {
            DashboardDisk(volume: app.startupVolume)
        }
        .buttonStyle(.plain)
        .help("Open \(Pane.diskMap.title)")
    }

    private var hasFinds: Bool { app.foundTotal.value.bytes > 0 }

    private func foundSummary(alignment: HorizontalAlignment) -> some View {
        let total = app.foundTotal.value
        return VStack(alignment: alignment, spacing: DS.Space.xs) {
            Text(ByteSize.format(total.bytes))
                .font(DS.MetricRole.pane.font)
                .monospacedDigit()
                .dsNumericTransition()
            Text("found in \(total.places) places")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .lineLimit(1)
        .fixedSize()
        .accessibilityElement(children: .combine)
        .help("Files that more than one scan found are counted once.")
    }

    /// The page's action: Scan, or Review once there's something to go
    /// through, with the scan under it. Scan and Stop Scan share one place
    /// and one width; under them how far the scan has come, or when it last ran.
    private var scanAction: some View {
        let modules = app.smartScanModules
        let done = modules.filter { let s = app.moduleState($0); return s != .waiting && s != .running }.count
        let last = modules.compactMap { app.smartScanFinishedAt($0) }.max()
        return VStack(spacing: DS.Space.sm) {
            if hasFinds {
                Button {
                    if let pane = app.largestFind { app.openModule(pane) }
                } label: {
                    Text("Review").frame(maxWidth: .infinity)
                }
                .primaryAction()
                .controlSize(.extraLarge)
                .disabled(app.largestFind == nil)
                .help(app.largestFind.map { String(localized: "Open \($0.title)") } ?? "")
                scanButton(title: String(localized: "Scan Again")).controlSize(.large)
            } else {
                scanButton(title: String(localized: "Scan")).primaryAction().controlSize(.extraLarge)
            }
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

    private func scanButton(title: String) -> some View {
        Button {
            if app.smartScanning { app.stopSmartScan() }
            else { app.scanAll() }
        } label: {
            Label(app.smartScanning ? String(localized: "Stop Scan") : title,
                  systemImage: app.smartScanning ? "stop.fill" : "sparkles")
                .frame(maxWidth: .infinity)
        }
        .help(app.smartScanScope)
    }

    /// What a module tile leads with.
    private func moduleValue(_ pane: Pane, _ state: ModuleState) -> (text: String, quiet: Bool) {
        let scanned = state == .done || state == .partial || state == .earlier
        let count = pane == .optimize ? app.maintenance.willChange : pane == .uninstall ? app.apps.apps.count : 0
        return Self.moduleValue(pane, scanned: scanned, bytes: app.found(pane), count: count)
    }

    /// What was found, Optimize's tasks that would change something, the
    /// apps Uninstall lists, words when a scan found nothing, or a dash
    /// before the first scan. Words and the dash are `quiet`: no figure.
    nonisolated static func moduleValue(_ pane: Pane, scanned: Bool, bytes: Int64, count: Int) -> (text: String, quiet: Bool) {
        if count > 0 {
            return (pane == .optimize ? String(localized: "\(count) tasks") : String(localized: "\(count) apps"), false)
        }
        if bytes > 0 { return (ByteSize.format(bytes), false) }
        guard scanned else { return ("—", true) }
        return (pane == .optimize ? String(localized: "Nothing to do") : String(localized: "Nothing found"), true)
    }

    // MARK: Lists

    private var recent: some View {
        // The runs that removed something, as the Last cleanup tile counts them.
        let runs = app.cleanups.filter { $0.freedSomething && $0.freedBytes > 0 }.prefix(shownRows)
        return DSSection("Recent cleanups") {
            if app.cleanupHistory.records == nil {
                DSLoading("Reading the history…")
            } else if runs.isEmpty {
                DashboardEmpty(symbol: "clock.arrow.circlepath", text: "Cleanups you run show up here.")
            }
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

/// Wait for the Dashboard's first paint. Only a settled result is worth
/// preparing, and leaving the Dashboard cancels its speculative task.
private struct DashboardPreparation: ViewModifier {
    let app: AppModel
    @AppStorage("deepClean.filter") private var query = ""
    @AppStorage(PerformancePreset.preparationKey) private var prepare = true
    @AppStorage(Responsiveness.defaultsKey) private var level = Responsiveness.byDefault.rawValue

    private struct Request: Equatable {
        let revision: UInt64
        let query: String
    }

    private var request: Request? {
        let model = app.deepClean
        guard prepare, app.pane == .dashboard, app.canScan, !model.scanning, !model.trashing, !model.lookingInTemporary,
              (1...DeepCleanView.warmLimit).contains(model.candidates.count),
              Responsiveness(rawValue: level)?.resolved() != .gentle else { return nil }
        return Request(revision: model.rowsRevision, query: query)
    }

    func body(content: Content) -> some View {
        let pending = request
        content.task(id: pending, priority: .utility) {
            guard let pending else { return }
            do { try await Task.sleep(for: .milliseconds(240)) } catch { return }
            guard !Task.isCancelled, NSApp.isActive, !ProcessInfo.processInfo.isLowPowerModeEnabled,
                  pending == request else { return }
            await DeepCleanView.prewarm(app.deepClean, query: pending.query)
        }
    }
}

/// One adaptive group of readings, using the existing overview sample.
struct DashboardReadings: View {
    @Environment(\.palette) private var palette
    let health: Health?
    let cpu: SystemSnapshot.CPU?
    let memory: SystemSnapshot.Memory?
    let lastCleanup: CleanupRecord?
    let open: (Pane) -> Void

    /// The narrowest a metric tile gets: four fit a row in the smallest
    /// window, each with room for "99,99 GB" at the tiles' tighter padding.
    static let statMinimum: CGFloat = 160

    var body: some View {
        DSTiles(minimum: Self.statMinimum, spacing: 0) {
            stat("Health", symbol: "heart.text.square", opens: .status) {
                Metric(health?.scoreText ?? "—")
                DSText(health?.summary ?? " ", .metadata)
            }
            stat("CPU", symbol: "cpu", opens: .status) {
                HStack(spacing: DS.Space.sm) {
                    Metric(cpu.map { "\(Int($0.usage.rounded()))%" } ?? "—")
                    if let cpu, !cpu.perCore.isEmpty {
                        CoreActivity(values: cpu.perCore)
                    }
                }
                if let cpu, !cpu.perCore.isEmpty {
                    Text("\(cpu.perCore.count) cores").font(.caption).foregroundStyle(.secondary)
                } else if cpu != nil {
                    Text("Core detail unavailable").font(.caption).foregroundStyle(.secondary)
                } else {
                    Text(verbatim: "—").font(.caption).foregroundStyle(.secondary)
                }
            }
            stat("Memory", symbol: "memorychip", opens: .status) {
                HStack(spacing: DS.Space.sm) {
                    Metric(memory.map { "\(Int($0.usedPercent))%" } ?? "—")
                    if let memory {
                        UsageBar(fraction: memory.usedPercent / 100,
                                 tint: memory.pressure == .normal ? palette.accent.color :
                                    memory.pressure == .critical ? palette.critical : palette.warning)
                    }
                }
                Text(memory.map { String(localized: "\(ByteSize.format($0.used)) of \(ByteSize.format($0.total))") } ?? "—")
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            stat("Last cleanup", symbol: "clock.arrow.circlepath", opens: .history) {
                if let last = lastCleanup {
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
        .background {
            // Use the layout's own row breaks so a narrow two-by-two
            // group has no dangling rules along the card's edges.
            let inset = DS.Space.md
            let minimum = Self.statMinimum
            let color = palette.separator.color
            Canvas { context, size in
                let rows = DSTiles.rows(count: 4, width: size.width, minimum: minimum, spacing: 0)
                let height = size.height / CGFloat(rows.count)
                var lines = Path()
                for (row, columns) in rows.enumerated() {
                    let y = CGFloat(row) * height
                    if row > 0 {
                        lines.move(to: CGPoint(x: inset, y: y))
                        lines.addLine(to: CGPoint(x: size.width - inset, y: y))
                    }
                    for column in 1..<columns {
                        let x = size.width * CGFloat(column) / CGFloat(columns)
                        lines.move(to: CGPoint(x: x, y: y + inset))
                        lines.addLine(to: CGPoint(x: x, y: y + height - inset))
                    }
                }
                context.stroke(lines, with: .color(color), lineWidth: 1)
            }
        }
        .dsCard()
    }

    private func stat(_ caption: LocalizedStringResource, symbol: String, opens pane: Pane, @ViewBuilder content: () -> some View) -> some View {
        Button {
            open(pane)
        } label: {
            StatTile(caption: Phrase(caption), symbol: symbol, content: content)
        }
        .buttonStyle(DSTileButtonStyle())
        .help("Open \(pane.title)")
    }
}

/// One bar per core from the current overview sample. The bars are
/// simultaneous readings, so no additional sampling or history is needed.
private struct CoreActivity: View {
    @Environment(\.palette) private var palette
    let values: [Double]

    var body: some View {
        let tint = palette.accentText.color
        Canvas { context, size in
            guard !values.isEmpty else { return }
            let step = size.width / CGFloat(values.count)
            let width = min(5, step * 0.72)
            for (index, load) in values.enumerated() {
                let height = size.height * min(100, max(0, load)) / 100
                let x = step * (CGFloat(index) + 0.5) - width / 2
                let track = CGRect(x: x, y: 0, width: width, height: size.height)
                let bar = CGRect(x: x, y: size.height - height, width: width, height: height)
                context.fill(Path(roundedRect: track, cornerRadius: width / 2), with: .color(tint.opacity(0.13)))
                context.fill(Path(roundedRect: bar, cornerRadius: width / 2), with: .color(tint))
            }
        }
        .frame(height: 24)
        .frame(maxWidth: 96)
        .accessibilityLabel("CPU use by core")
        .help("CPU use by core")
    }
}

/// Keep all four lines in place while the volume metadata arrives.
struct DashboardDisk: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.palette) private var palette
    let volume: SystemSnapshot.Volume?

    var body: some View {
        HStack(spacing: DS.Space.xl) {
            gauge
            VStack(alignment: .leading, spacing: DS.Space.xs) {
                Label(volume?.name ?? "—", systemImage: "internaldrive.fill")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)
                    .truncationMode(.middle)
                    .frame(maxWidth: 320, alignment: .leading)
                Text(volume.map { String(localized: "\(ByteSize.format($0.available)) free") } ?? "—")
                    .font(DS.MetricRole.hero.font)
                    .monospacedDigit()
                    .dsNumericTransition()
                    .minimumScaleFactor(0.7)
                Text(volume.map { String(localized: "\(ByteSize.format($0.used)) of \(ByteSize.format($0.total))") } ?? "—")
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
                HStack(spacing: DS.Space.xs) {
                    Label(Pane.diskMap.title, systemImage: Pane.diskMap.symbol)
                    Image(systemName: "chevron.forward").font(.caption2.weight(.bold)).accessibilityHidden(true)
                }
                .font(.callout.weight(.semibold))
                .foregroundStyle(palette.accentText.color)
                .padding(.top, DS.Space.xs)
            }
            .lineLimit(1)
        }
        .contentShape(.rect)
    }

    private var gauge: some View {
        let percent = min(100, max(0, volume?.usedPercent ?? 0))
        let tint = percent < 60 ? palette.accentText.color : Theme.load(percent)
        let diameter: CGFloat = 132
        let line: CGFloat = 14
        let step = (diameter - line) * .pi / 60
        let ticks = StrokeStyle(lineWidth: line, dash: [step * 0.72, step * 0.28])
        return ZStack {
            Circle().inset(by: line / 2).stroke(.quaternary, style: ticks)
                .rotationEffect(.degrees(-90))
            Circle().inset(by: line / 2)
                .trim(from: 0, to: percent / 100)
                .stroke(AngularGradient(colors: [tint.opacity(0.55), tint, tint], center: .center), style: ticks)
                .rotationEffect(.degrees(-90))
                .animation(reduceMotion ? nil : .easeOut(duration: 0.55), value: percent)
            VStack(spacing: DS.Space.xxs) {
                Metric(volume == nil ? "—" : "\(Int(percent))%")
                    .accessibilityLabel(volume == nil ? String(localized: "Disk use not read yet")
                        : String(localized: "\(Int(percent)) percent of the disk used"))
                Text("disk used").font(.caption).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .frame(width: 94)
        }
        .frame(width: diameter, height: diameter)
    }
}

/// One Smart Scan module on the Dashboard, a tile like the live readings:
/// what it found as the big number, its state under it. Opens its pane.
private struct DashboardModuleTile: View {
    @Environment(\.palette) private var palette
    let pane: Pane
    let state: ModuleState
    let value: String
    /// No figure: set smaller and in grey.
    let quiet: Bool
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
            StatTile(caption: Phrase(verbatim: pane.title), symbol: pane.symbol) {
                // The figure keeps the line's height, so tiles line up.
                Metric(quiet ? "0" : value)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .opacity(quiet ? 0 : 1)
                    .frame(maxWidth: quiet ? .infinity : nil, alignment: .leading)
                    .overlay(alignment: .leading) {
                        if quiet {
                            Text(value).font(.title3.weight(.medium)).foregroundStyle(.secondary)
                                .lineLimit(1).minimumScaleFactor(0.7)
                        }
                    }
                HStack(spacing: DS.Space.xs) {
                    switch state {
                    case .notYet: EmptyView()
                    case .waiting, .earlier: Image(systemName: "clock").foregroundStyle(tint)
                    case .running: PulseDot(tint: tint, size: 6)
                    case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(palette.success)
                    case .partial, .failed: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(tint)
                    }
                    Text(stateText).foregroundStyle(tint).lineLimit(1)
                }
                .font(.caption)
            }
            .dsCard()
            .overlay {
                if state == .running {
                    RoundedRectangle(cornerRadius: DS.Radius.card, style: .continuous)
                        .strokeBorder(tint.opacity(0.5), lineWidth: 1)
                }
            }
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
    private var ranked: OffMain<[Find]> { app.rankedFinds }

    /// Where a find is, which pane found it and how old that scan is, apart
    /// from the Mac's own readings above, which are live.
    private func findDetail(_ find: Find) -> String {
        guard let at = app.scannedAt(of: find.pane) else { return find.location + " · " + find.pane.title }
        return find.location + " · " + String(localized: "\(find.pane.title) · scanned \(at.formatted(.relative(presentation: .named)))")
    }

    var body: some View {
        let sources = Pane.dashboardFindPanes.compactMap { $0.descriptor.dashboardFinds?(app) }
        let revisions = sources.map(\.revision)
        DSSection("Biggest finds") {
            if ranked.value.isEmpty {
                DashboardEmpty(
                    symbol: "sparkle.magnifyingglass",
                    text: app.anyScanRunning ? "Scanning…"
                        : !ranked.matches(revisions) ? "Loading…"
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
        .task(id: revisions) {
            await ranked.update(count: sources.reduce(0) { $0 + $1.count }, inlineLimit: 0, key: revisions) {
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
            (String(localized: "Scan All"), scanBlocker(app.canScan ? nil : String(localized: "MyMole needs access first."), busy: app.smartScanning), { @MainActor in app.scanAll() })
        },
        view: { AnyView(DashboardView(app: $0)) }
    )
}
