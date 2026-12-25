import MyMoleDesign
import AppKit
import StorageKit
import SwiftUI

/// Docker, Xcode's simulators, Android and virtual machines as their own
/// tools list them, with sizes. What rebuilds by itself starts chosen,
/// what may hold work is chosen only by the user, and what is in use or
/// holds data is only shown. Removal uses the tool's command or the Trash.
struct DevToolsSheet: View {
    private enum Review: Identifiable {
        case details(DevTools.Item)
        case confirmRemoval(RemovalReview)

        var id: String {
            switch self {
            case .details(let item): item.id
            case .confirmRemoval: "confirm-removal"
            }
        }
    }

    @Environment(\.dismiss) private var dismiss
    @State private var model: DevToolsModel
    @State private var selection = Set<String>()
    @State private var removal: RemovalReview?
    @State private var review: Review?

    init(model: DevToolsModel) { _model = State(initialValue: model) }

    var body: some View {
        let chosen = model.chosenItems
        let size = chosen.compactMap(\.bytes).reduce(0, +)
        let pendingRemoval = removal
        DSDialog("Developer Tools", symbol: "hammer", canClose: !model.removing) {
            notes
            DSDialogWell(height: 340) {
                FileTable(
                    rows: model.rows, columns: [.name, .size, .kind],
                    titles: [.kind: String(localized: "Tool")],
                    autosave: "devtools.list.v2", selection: $selection, marks: model.chosen,
                    onToggleMark: model.toggle,
                    onOpen: open,
                    onSetMarks: model.setChosen,
                    bulkChoicesEnabled: model.canChangeChoices,
                    menu: menu,
                    filePaths: paths)
                    .disabled(!model.canChangeChoices)
                    .overlay {
                        if model.listing == nil {
                            DSLoading("Asking each tool what it keeps…")
                                .background(.background.secondary)
                        } else if model.rows.isEmpty {
                            DSDialogEmpty("No Items", symbol: "hammer", detail: "The developer tools on this Mac keep nothing to list here.")
                                .background(.background.secondary)
                        }
                    }
            }
            // Its place is kept, so the sheet doesn't change height when a list is in.
            details(chosen: chosen)
                .opacity(model.rows.isEmpty ? 0 : 1)
                .accessibilityHidden(model.rows.isEmpty)
        } actions: {
            Button("Close") { dismiss() }
                .disabled(model.removing)
                .keyboardShortcut(.cancelAction)
                .accessibilityIdentifier("devtools.close")
            Button("Remove…") {
                let request = RemovalReview(items: chosen, bytes: size)
                if request.requiresExplicitReview {
                    review = .confirmRemoval(request)
                } else {
                    removal = request
                }
            }
                .primaryAction()
                .disabled(chosen.isEmpty || !model.canChangeChoices)
                .accessibilityIdentifier("devtools.remove")
        }
        .accessory {
            HStack(spacing: DS.Space.sm) {
                if model.removing {
                    // Close stays off while a removal runs; Stop ends it instead.
                    Button(model.stopping ? "Stopping…" : "Stop") { model.stop() }
                        .disabled(!model.canStop)
                        .accessibilityIdentifier("devtools.stop")
                } else {
                    Button("Refresh") { Task { await model.load() } }
                        .disabled(!model.canChangeChoices)
                        .accessibilityIdentifier("devtools.refresh")
                    Button(model.allRemovableChosen ? String(localized: "Uncheck All Listed") : String(localized: "Check All Listed")) {
                        model.toggleAllChoices()
                    }
                    .disabled(!model.canChangeChoices || !model.hasRemovableItems)
                    .accessibilityIdentifier("devtools.checkAll")
                }
            }
            .fixedSize()
        }
        .status { footerStatus(chosen: chosen, size: size) }
        .sheet(item: $review) { review in
            switch review {
            case .details(let item): detailSheet(item)
            case .confirmRemoval(let request): removalSheet(request)
            }
        }
        .actionConfirmation(
            pendingRemoval?.title ?? "",
            isPresented: Binding(get: { removal != nil }, set: { if !$0 { removal = nil } }),
            action: .devTools,
            big: pendingRemoval?.isBig ?? false,
            button: String(localized: "Remove"),
            message: pendingRemoval?.message ?? ""
        ) {
            if let pendingRemoval { Task { await model.remove(pendingRemoval.items) } }
        }
        .task { await model.load() }
        .onChange(of: model.chosen) { _, _ in removal = nil }
    }

    private var hasNotes: Bool {
        let report = model.report.map { !$0.failed.isEmpty || !$0.refused.isEmpty || $0.wasStopped } ?? false
        return report || Edition.current.isSandboxed || !(model.listing?.notes ?? []).isEmpty
    }

    /// What the tools said about the listing, above it only when there is something to say.
    @ViewBuilder private var notes: some View {
        if hasNotes {
            VStack(alignment: .leading, spacing: DS.Space.xs) {
                if let report = model.report, !report.failed.isEmpty || !report.refused.isEmpty || report.wasStopped {
                    DSNotice(report.failed.isEmpty && report.refused.isEmpty && report.interrupted.isEmpty ? .info : .warning,
                             reportText(report))
                        .accessibilityIdentifier("devtools.report")
                }
                if Edition.current.isSandboxed {
                    DSText("The App Store edition lists items from developer tools. The direct edition can also remove them.", .metadata)
                }
                ForEach(model.listing?.notes ?? [], id: \.self) { note in
                    Label { DSText(note, .metadata) } icon: {
                        Image(systemName: "info.circle").foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    @ViewBuilder private func footerStatus(chosen: [DevTools.Item], size: Int64) -> some View {
        if model.removing {
            HStack(spacing: DS.Space.md) {
                Label { DSText(model.stopping ? "Stopping…" : "Removing…", .lead, lines: 1) } icon: { PulseDot() }
                if let progress = model.removalProgress {
                    DSItemProgress(done: progress.done, total: progress.total)
                        .accessibilityIdentifier("devtools.progress")
                }
            }
        } else if model.loading, model.listing != nil {
            Label { DSText("Asking each tool what it keeps…", .lead) } icon: { PulseDot() }
        } else {
            let summary = chosen.isEmpty || chosen.contains(where: { $0.bytes == nil })
                ? String(localized: "\(chosen.count) chosen")
                : String(localized: "\(chosen.count) chosen · \(ByteSize.format(size))")
            DSText(summary, .lead, lines: 1)
        }
    }

    private func details(chosen: [DevTools.Item]) -> some View {
        let selected = selection.count == 1 ? selection.first.flatMap(model.item) : nil
        let item = selected ?? (selection.isEmpty && chosen.count == 1 ? chosen.first : nil)
        return HStack(alignment: .center, spacing: DS.Space.md) {
            DSReviewScroll(height: 64, shortContentAnchor: .center) {
                if let item {
                    VStack(alignment: .leading, spacing: DS.Space.xs) {
                        Text(verbatim: Breakable.text(item.name))
                            .font(.callout.weight(.medium))
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityLabel(item.name)
                            .accessibilityIdentifier("devtools.rowName")
                        DSText(item.reason, .metadata)
                            .accessibilityIdentifier("devtools.rowReason")
                    }
                } else if model.listing != nil {
                    DSText("Select a row for details. Use its checkbox to choose it for removal.", .metadata)
                }
            }
            if let item {
                Button("Details") { review = .details(item) }
                    .accessibilityIdentifier("devtools.details")
                if item.canRemove {
                    let marked = model.chosen.contains(item.id)
                    Button(marked ? String(localized: "Unchoose") : String(localized: "Choose for Removal")) {
                        model.setChosen([item.id], checked: !marked)
                    }
                    .disabled(!model.canChangeChoices)
                    .accessibilityIdentifier("devtools.rowChoice")
                }
            }
        }
    }

    private func paths(_ ids: [String]) -> [String] { model.items(withIDs: ids).compactMap(\.path) }

    private func open(_ ids: [String]) {
        let paths = paths(ids)
        if paths.isEmpty, ids.count == 1 {
            review = ids.first.flatMap(model.item).map(Review.details)
        } else {
            FileActions.reveal(paths)
        }
    }

    private func detailSheet(_ item: DevTools.Item) -> some View {
        DSDialog(phrase: Phrase(verbatim: item.name),
                 message: Phrase(verbatim: [item.source.title, item.detail, item.bytes.map(ByteSize.format)].compactMap { $0 }.joined(separator: " · ")),
                 symbol: item.canRemove ? "hammer" : "lock", width: 480) {
            DSText(item.canRemove ? item.reason : String(localized: "Only shown: \(item.reason)"), .body)
        } actions: {
            Button("Done") { review = nil }
                .primaryAction()
                .keyboardShortcut(.cancelAction)
        }
        .titleID("devtools.details.name")
    }

    private func removalSheet(_ request: RemovalReview) -> some View {
        DSDialog(phrase: Phrase(verbatim: request.title), symbol: "trash", width: 480) {
            DSText(request.message, .body)
                .accessibilityIdentifier("devtools.confirmation.reason")
        } actions: {
            Button("Cancel") { review = nil }
                .keyboardShortcut(.cancelAction)
                .accessibilityIdentifier("confirmation.cancel")
            Button("Remove", role: .destructive) {
                review = nil
                Task { await model.remove(request.items) }
            }
            .primaryAction()
            .disabled(!model.canChangeChoices)
        }
    }

    private func menu(_ ids: [String]) -> [TableMenuEntry] {
        let items = model.items(withIDs: ids)
        var entries: [TableMenuEntry] = []
        if let item = items.first, items.count == 1 {
            entries.append(.action(String(localized: "Details")) { review = .details(item) })
        }
        if model.canChangeChoices {
            let eligible = items.filter(\.canRemove).map(\.id)
            let unchosen = eligible.filter { !model.chosen.contains($0) }
            let chosen = eligible.filter { model.chosen.contains($0) }
            if !unchosen.isEmpty {
                entries.append(.action(String(localized: "Choose for Removal")) { model.setChosen(unchosen, checked: true) })
            }
            if !chosen.isEmpty {
                entries.append(.action(String(localized: "Unchoose")) { model.setChosen(chosen, checked: false) })
            }
        }
        if !entries.isEmpty { entries.append(.divider) }
        return entries + FileActions.inspectionMenu(items.compactMap(\.path))
    }

    private func reportText(_ r: DevTools.Report) -> String {
        var parts: [String] = []
        if r.wasStopped {
            let total = r.removed.count + r.refused.count + r.failed.count + r.stopped.count + r.interrupted.count
            parts.append(String(localized: "Stopped after removing \(r.removed.count) of \(total) items. The rest stayed."))
            if !r.interrupted.isEmpty { parts.append(String(localized: "The one being removed when you stopped may be partly removed.")) }
        }
        if !r.refused.isEmpty { parts.append(String(localized: "\(r.refused.count) changed since the list was read and stayed.")) }
        if !r.failed.isEmpty { parts.append(String(localized: "\(r.failed.count) couldn't be removed: \(r.failed.values.sorted().prefix(2).joined(separator: "; "))")) }
        return parts.joined(separator: " ")
    }
}

private struct RemovalReview {
    let items: [DevTools.Item]
    let bytes: Int64

    @MainActor var title: String {
        if trashCount == items.count { return String(localized: "Move \(items.count) items to the Trash?") }
        if trashCount == 0 { return String(localized: "Remove \(items.count) items for good?") }
        return String(localized: "Remove \(items.count) items?")
    }
    @MainActor var isBig: Bool { ConfirmationSettings.isBig(bytes: bytes, count: items.count) }
    var requiresExplicitReview: Bool { removesAndroidDevice || requiresRuntimeWarning }
    private var requiresRuntimeWarning: Bool { items.contains(where: \.hasDependentSimulators) }
    private var removesAndroidDevice: Bool {
        items.contains { item in
            if case .androidDevice = item.removal { return true }
            return false
        }
    }

    var message: String {
        let explanation = removalExplanation
        guard requiresRuntimeWarning else { return explanation }
        return explanation + "\n\n" + String(localized: "Simulator devices use this runtime. They won't start until you reinstall it in Xcode.")
    }

    private var trashCount: Int { items.count { $0.removal?.movesToTrash == true } }

    private var removalExplanation: String {
        if removesAndroidDevice {
            return trashCount == items.count
                ? String(localized: "These items go to the Trash and can be restored in Finder. Android devices go with their apps and data. Shared SDK images stay installed.")
                : String(localized: "Items that go to the Trash can be restored in Finder. The others are removed permanently by their tools. Each item is checked again before removal.")
        }
        if trashCount == items.count {
            return String(localized: "AI models go to the Trash, with every file that's only theirs; layers other models use stay. Each list is read again first; anything that started or changed since is left alone.")
        }
        if trashCount == 0 {
            return String(localized: "Each goes through its tool's own command and can't be undone. Each tool's list is read again first; anything that started or changed since is left alone.")
        }
        return String(localized: "AI models go to the Trash; the rest go through each tool's own command and can't be undone. Each list is read again first; anything that started or changed since is left alone.")
    }
}
