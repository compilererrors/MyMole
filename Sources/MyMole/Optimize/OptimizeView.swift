import MyMoleDesign
import PrivilegedKit
import SwiftUI

/// The Optimize pane: MyMole's maintenance tasks, each with what it does in
/// plain words. Check shows what a run would do without changing anything;
/// Optimize Now runs the tasks that are on. Tasks that need root run in the
/// privileged tool, after macOS asks for an administrator's password.
struct OptimizeView: View {
    @Environment(\.palette) private var palette
    @Bindable var model: MaintenanceModel
    @State private var confirm = false

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            DSPage {
                ForEach(MaintenanceTask.Group.allCases.filter { g in model.offered.contains { $0.group == g } }, id: \.self) { group in
                    DSSection(group.title) {
                        ForEach(model.offered.filter { $0.group == group }) { row($0) }
                    }
                }
            }
            DSActionBar {
                VStack(alignment: .leading, spacing: DS.Space.xxs) {
                    DSText("\(model.runnable.count) of \(model.offered.count) tasks on", .lead)
                    Label("Settings files and window states go to the Trash; the rest refreshes in place.", systemImage: "info.circle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .labelStyle(.titleAndIcon)
                }
            } trailing: {
                Button("Optimize Now") { confirm = true }
                    .primaryAction()
                    .disabled(model.phase != .idle || model.runnable.isEmpty)
            }
        }
        .environment(\.dsPageWidth, .readable)
        .paneToolbar("Optimize", subtitle: "Refresh caches and databases macOS keeps")
        .actionConfirmation(
            String(localized: "Run \(model.runnable.count) maintenance tasks?"),
            isPresented: $confirm, action: .optimize, button: String(localized: "Optimize Now"),
            message: model.runnable.map { $0.title + ": " + $0.effect }.joined(separator: "\n\n")
        ) { model.run() }
        .onAppear {
            // A check only reads, so it runs each time the pane opens.
            model.check()
        }
    }

    private var header: some View {
        DSPaneHeader {
            DSMetric("\(model.willChange)", "of the tasks that are on would change something")
        } actions: {
            HStack(spacing: DS.Space.sm) {
                DSInfoButton(
                    title: String(localized: "Choose maintenance tasks"),
                    detail: String(localized: "Switch on the tasks you want. Check Tasks previews their effects; Optimize Now runs them after confirmation."))
                Button("Check Tasks") { model.check() }
                    .help("See what a run would do; nothing is changed")
                    .disabled(model.phase != .idle)
                    .fixedSize()
            }
        } strip: {
            switch model.phase {
            case .checking:
                DSRunningCapsule(text: "Checking \(model.current?.title ?? "")", since: nil)
            case .running:
                DSRunningCapsule(text: "Running \(model.current?.title ?? "")", since: nil)
                if let progress = model.runProgress {
                    DSItemProgress(done: progress.done, total: progress.total,
                                   text: Phrase("\(progress.done) of \(progress.total) tasks"))
                        .accessibilityIdentifier("optimize.run.progress")
                }
                DSStripButton(model.runStopping ? "Stopping…" : "Stop", symbol: "stop.fill") { model.stopRun() }
                    .disabled(!model.canStopRun)
                    .accessibilityIdentifier("optimize.run.stop")
            case .idle:
                if let at = model.lastRun {
                    DSCapsule("Ran \(at.formatted(.relative(presentation: .named)))", symbol: "clock")
                } else if let at = model.checkedAt {
                    DSCapsule("Checked \(at.formatted(.relative(presentation: .named)))", symbol: "clock")
                }
            }
            if model.privileged.isAvailable {
                if model.privileged.usesApprovedHelper {
                    DSStatusFact("Helper enabled for administrator tasks", symbol: "checkmark.shield")
                } else {
                    DSStatusFact("macOS approval when administrator access is needed", symbol: "lock.shield")
                }
            } else {
                DSStatusFact("App Store edition: tasks on your own files", symbol: "lock.shield")
            }
        }
    }

    private func row(_ t: MaintenanceTask) -> some View {
        DSRow(title: t.title) {
            DSIcon(symbol: t.symbol)
        } detail: {
            DSText(t.explanation, .metadata)
            DSText(t.effect, .metadata)
            if let r = model.reports[t] {
                Label(statusText(r), systemImage: statusSymbol(r.status))
                    .font(.caption)
                    .foregroundStyle(statusColor(r.status))
            }
        } trailing: {
            HStack(spacing: DS.Space.sm) {
                if model.current == t { PulseDot() }
                if t.needsRoot { DSBadge("Administrator", tint: .orange) }
                Toggle("", isOn: Binding(get: { model.isOn(t) }, set: { model.setOn(t, $0) }))
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .accessibilityLabel(t.title)
                    .disabled(model.phase != .idle || model.isUnavailable(t))
            }
        }
    }

    private func statusText(_ r: TaskReport) -> String {
        let base: String =
            switch r.status {
            case .willRun: String(localized: "Would run")
            case .nothingToDo: String(localized: "Nothing to do")
            case .done: String(localized: "Done")
            case .failed: String(localized: "Failed")
            case .unavailable: String(localized: "Not available")
            case .needsHelper: String(localized: "Needs administrator rights")
            }
        // A detail that already says the state ("Not available on this version of macOS") stands alone.
        if r.detail.isEmpty { return base }
        return r.detail.localizedCaseInsensitiveContains(base) ? r.detail : "\(base) · \(r.detail)"
    }

    private func statusSymbol(_ s: TaskReport.Status) -> String {
        switch s {
        case .willRun: "arrow.triangle.2.circlepath"
        case .nothingToDo, .done: "checkmark.circle"
        case .failed: "exclamationmark.triangle"
        case .unavailable: "minus.circle"
        case .needsHelper: "lock"
        }
    }

    private func statusColor(_ s: TaskReport.Status) -> Color {
        switch s {
        case .willRun: palette.accentText.color
        case .nothingToDo, .done: .green
        case .failed: .red
        case .unavailable, .needsHelper: .secondary
        }
    }
}

extension PaneDescriptor {
    static let optimize = Self(
        title: { String(localized: "Optimize") }, symbol: "bolt", shortcut: "5", needsDiskAccess: true,
        busy: { $0.maintenance.phase != .idle },
        scannedAt: { $0.maintenance.checkedAt },
        scanState: { resultState(running: $0.maintenance.phase != .idle, scannedAt: $0.maintenance.checkedAt) },
        smartScan: .init(order: 4, job: { app, _, _ in
            let model = app.maintenance
            return .init(start: {
                model.check()
            }, wait: { await model.checkJob?.value })
        }, stop: { $0.maintenance.stopCheck() }),
        refresh: { app, access in
            (String(localized: "Check Again"), scanBlocker(access, busy: app.maintenance.phase != .idle), { @MainActor in app.maintenance.check() })
        },
        view: { AnyView(OptimizeView(model: $0.maintenance)) }
    )
}
