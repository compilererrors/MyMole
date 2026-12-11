import MyMoleDesign
import AppKit
import StorageKit
import SwiftUI

/// Files in iCloud Drive that are downloaded to this Mac. Removing a
/// download keeps the file in iCloud Drive and in Finder; opening it
/// downloads it again. Nothing starts chosen, and a file that isn't
/// uploaded in full can't be chosen.
struct CloudDownloadsSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var items: [CloudDownloads.Item]?
    /// The table's rows, made when the list is, not each time the sheet is drawn.
    @State private var rows: [FileRow] = []
    @State private var chosen = Set<String>()
    @State private var selection = Set<String>()
    @State private var confirming = false
    @State private var working = false
    /// Removals done of those asked for, while they run.
    @State private var removalProgress: (done: Int, total: Int)?
    /// The running removal's Stop: the file being removed now finishes, no other begins.
    @State private var removalStop: ScanProgress?
    @State private var stopping = false
    @State private var result: String?
    private let list: @Sendable (ScanProgress) -> [CloudDownloads.Item]

    init(list: @escaping @Sendable (ScanProgress) -> [CloudDownloads.Item] = { CloudDownloads.list(progress: $0) }) { self.list = list }

    private var chosenItems: [CloudDownloads.Item] { (items ?? []).filter { chosen.contains($0.path) && $0.uploaded } }

    var body: some View {
        DSDialog(
            "iCloud Downloads",
            message: "Files in iCloud Drive that are also downloaded to this Mac. Removing a download keeps the file in iCloud Drive and in Finder, with a cloud icon; opening it downloads it again. Nothing goes to the Trash.",
            symbol: "icloud", canClose: !working
        ) {
            DSDialogWell(height: 380) {
                if let items {
                    if items.isEmpty {
                        DSDialogEmpty("No Downloaded iCloud Files", symbol: "icloud",
                                      detail: "Nothing in iCloud Drive of 1 MB or more is downloaded to this Mac.")
                    } else {
                        FileTable(
                            rows: rows, columns: [.name, .size, .modified, .location],
                            titles: [.modified: String(localized: "Last Opened")],
                            autosave: "clouddownloads.list", selection: $selection, marks: chosen,
                            onToggleMark: toggle,
                            onOpen: { FileActions.reveal($0) },
                            onSetMarks: { ids, checked in
                                guard !working else { return }
                                chosen = Self.marks(chosen, setting: ids, to: checked, in: items)
                            },
                            bulkChoicesEnabled: !working)
                            .disabled(working)
                    }
                } else {
                    DSLoading("Looking in iCloud Drive…")
                }
            }
        } actions: {
            let empty = items?.isEmpty ?? true
            Button("Done") { dismiss() }
                .disabled(working)
                .keyboardShortcut(.cancelAction)
                .primaryAction(when: empty)
            if !empty {
                Button("Remove Downloads…") { confirming = true }
                    .primaryAction()
                    .disabled(chosenItems.isEmpty || working)
            }
        }
        .accessory {
            if working, let stop = removalStop {
                Button(stopping ? "Stopping…" : "Stop") {
                    stopping = true
                    stop.cancel()
                }
                    .disabled(stopping)
                    .accessibilityIdentifier("clouddownloads.stop")
                    .fixedSize()
            }
        }
        .status {
            if working {
                HStack(spacing: DS.Space.md) {
                    Label { DSText(stopping ? "Stopping…" : "Removing…", .lead, lines: 1) } icon: { PulseDot() }
                    if let progress = removalProgress {
                        DSItemProgress(done: progress.done, total: progress.total)
                    }
                }
            } else if let result {
                DSText(result, .lead)
            } else if !chosenItems.isEmpty {
                DSText(String(localized: "\(chosenItems.count) chosen · \(ByteSize.format(chosenItems.reduce(0) { $0 + $1.bytes }))"), .lead)
            }
        }
        .actionConfirmation(
            chosenItems.count == 1 ? String(localized: "Remove 1 download from this Mac?") : String(localized: "Remove \(chosenItems.count) downloads from this Mac?"),
            isPresented: $confirming, action: .cloudDownloads, button: String(localized: "Remove Downloads"),
            message: String(localized: "They stay in iCloud Drive and in Finder. Opening one downloads it again, which needs the internet then. Each is checked again first: one that changed or isn't uploaded in full stays.")
        ) { Task { await remove() } }
        .task { await load() }
    }

    private func toggle(_ id: String) {
        guard let item = items?.first(where: { $0.path == id }), item.uploaded, !working else { return }
        if chosen.contains(id) { chosen.remove(id) } else { chosen.insert(id) }
    }

    /// The choices after ticking or unticking `ids` together: only a file
    /// uploaded in full can be chosen. One pass, however many rows.
    static func marks(_ chosen: Set<String>, setting ids: [String], to checked: Bool, in items: [CloudDownloads.Item]) -> Set<String> {
        guard checked else { return chosen.subtracting(ids) }
        let uploaded = Set(items.lazy.filter(\.uploaded).map(\.path))
        return chosen.union(ids.filter(uploaded.contains))
    }

    private static func row(_ item: CloudDownloads.Item) -> FileRow {
        var r = FileRow(id: item.path, name: item.name, size: item.bytes)
        r.modified = item.lastOpened
        r.location = PrivacySection.shown((item.path as NSString).deletingLastPathComponent)
        r.symbol = "icloud.and.arrow.down"
        r.canChoose = item.uploaded
        r.choiceHelp = item.uploaded ? nil : String(localized: "Not uploaded in full yet, so it stays on this Mac.")
        if !item.uploaded { r.badge = String(localized: "Uploading") }
        return r
    }

    private func show(_ found: [CloudDownloads.Item]) {
        items = found
        rows = found.map(Self.row)
    }

    /// Walks iCloud Drive off the main thread. The walk ends when the sheet
    /// closes, so closing never leaves one running beside the next.
    private func load() async {
        let list = list
        let progress = ScanProgress()
        let found = await withTaskCancellationHandler {
            await Task.detached(priority: .userInitiated) { list(progress) }.value
        } onCancel: { progress.cancel() }
        guard !Task.isCancelled else { return }
        show(found)
    }

    private func remove() async {
        let paths = chosenItems.map(\.path)
        guard !working, !paths.isEmpty else { return }
        working = true
        let stop = ScanProgress()
        removalStop = stop
        stopping = false
        removalProgress = (0, paths.count)
        defer {
            working = false
            removalStop = nil
            removalProgress = nil
            stopping = false
        }
        // In parts of about one repaint each, so the count moves at the scan
        // clock and Stop is heard between files.
        let interval = Responsiveness.current().publishInterval
        var r: (removed: [String], failed: [String: String]) = ([], [:])
        var next = 0
        while next < paths.count, !stop.isCancelled {
            let start = next
            let part = await Task.detached(priority: .userInitiated) { () -> (next: Int, removed: [String], failed: [String: String]) in
                let clock = ContinuousClock(), began = clock.now
                var i = start, removed: [String] = [], failed: [String: String] = [:]
                while i < paths.count, !stop.isCancelled {
                    let one = CloudDownloads.remove([paths[i]])
                    removed += one.removed
                    failed.merge(one.failed) { first, _ in first }
                    i += 1
                    if clock.now - began >= interval { break }
                }
                return (i, removed, failed)
            }.value
            next = part.next
            r.removed += part.removed
            r.failed.merge(part.failed) { first, _ in first }
            removalProgress = (next, paths.count)
        }
        chosen.subtract(r.removed)
        let freed = (items ?? []).filter { r.removed.contains($0.path) }.reduce(0) { $0 + $1.bytes }
        var text = r.removed.count == 1
            ? String(localized: "Removed 1 download · \(ByteSize.format(freed)) free on this Mac")
            : String(localized: "Removed \(r.removed.count) downloads · \(ByteSize.format(freed)) free on this Mac")
        if !r.failed.isEmpty { text += " · " + String(localized: "\(r.failed.count) stayed: \(r.failed.values.sorted().first ?? "")") }
        // Stopped: those not begun are still downloaded, chosen and listed.
        if next < paths.count { text += String(localized: " · \(paths.count - next) stayed") }
        result = text
        // A removed download is no longer on this Mac: it leaves the list
        // without iCloud Drive being walked again while the sheet waits.
        let gone = Set(r.removed)
        show((items ?? []).filter { !gone.contains($0.path) })
    }
}
