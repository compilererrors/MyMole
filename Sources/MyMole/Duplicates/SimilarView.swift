import MyMoleDesign
import ImageIO
import StorageKit
import SwiftUI
import Synchronization

/// Identical files or pictures that look alike: the Duplicates pane shows
/// one or the other, switched in its toolbar.
enum DuplicatesShow: String, CaseIterable, Identifiable {
    case identical, similar
    static let key = "duplicates.show"
    var id: String { rawValue }
    var title: String { self == .identical ? String(localized: "Identical Files") : String(localized: "Similar Photos") }
}

struct DuplicatesPane: View {
    let duplicates: DuplicatesModel
    let similar: SimilarModel
    @Binding var show: DuplicatesShow

    var body: some View {
        switch show {
        case .identical: DuplicatesView(model: duplicates, show: $show).task { duplicates.scanIfNeeded() }
        case .similar: SimilarView(model: similar, show: $show)
        }
    }
}

/// The switch between the two, in the toolbar of either.
extension DuplicatesShow {
    /// Identical Files or Similar Photos, centred in the toolbar of both;
    /// the commands and the pane follow the same choice.
    static func picker(_ selection: Binding<Self>) -> PaneTool {
        PaneTool.choice("duplicates.show", "Show", selection: selection, options: allCases.map { ($0, $0.title) })
    }

    @MainActor func undoAction(identical: DuplicatesModel, similar: SimilarModel) -> (@MainActor @Sendable () -> Void)? {
        switch self {
        case .identical:
            guard identical.canUndo else { return nil }
            return { _ = identical.undoTrash() }
        case .similar:
            guard similar.canUndo else { return nil }
            return { _ = similar.undoTrash() }
        }
    }
}

/// Pictures that look alike: groups on the left, the pictures of the
/// selected groups on the right. The best of each group, the one with the
/// most pixels, is listed first, and one picture always stays.
struct SimilarView: View {
    @Bindable var model: SimilarModel
    @Binding var show: DuplicatesShow
    @State private var confirming = false
    @AppStorage("similar.filter") private var query = ""
    private var filtered: OffMain<Listed> { model.filtered }

    /// The groups matching the filter with their table rows and the paths
    /// of their pictures, worked out off the main thread once per change of
    /// the groups or the filter. The body reads them as they are: a
    /// selection change or a tick builds no row, and the table is handed
    /// the rows it already shows.
    struct Listed: Sendable {
        var groups: [SimilarGroup] = []
        var rows: [FileRow] = []
        var paths = Set<String>()
    }

    private var listed: Listed { model.groups.isEmpty ? Listed() : filtered.value }

    private var filterKey: FilterKey { FilterKey(revision: model.groupsRevision, query: query) }

    private struct FilterKey: Hashable {
        let revision: UInt64
        let query: String
    }

    nonisolated static func listed(_ groups: [SimilarGroup]) -> Listed {
        Listed(
            groups: groups,
            rows: groups.map { g in
                FileRow(
                    id: g.id, name: g.best?.name ?? "", size: g.best?.bytes ?? 0, freeable: g.spare, items: g.images.count, symbol: "photo.on.rectangle",
                    subtitle: String(localized: "\(g.images.count) pictures"))
            },
            paths: Set(groups.flatMap { $0.images.map(\.path) }))
    }

    nonisolated static func matching(_ groups: [SimilarGroup], query: String) -> [SimilarGroup] {
        let search = TextQuery(query)
        return search.isEmpty ? groups : groups.filter { group in
            group.images.contains {
                search.matches(texts: [$0.name, $0.folder], facts: SearchQuery.facts(path: $0.path, size: $0.bytes, modified: $0.modified, kind: .media, isFolder: false))
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    if !model.groups.isEmpty {
                        DSListHeading("Photo groups", detail: "Select a group to compare its pictures.")
                    }
                    groups
                }.frame(minWidth: 300, maxWidth: .infinity)
                if !model.groups.isEmpty {
                    Divider()
                    VStack(spacing: 0) {
                        DSListHeading("Pictures in selected groups", detail: "Inspect the pictures before choosing any for removal.")
                        pictures
                    }.frame(minWidth: 320, maxWidth: .infinity)
                }
            }
            .animation(Motion.content, value: model.groups.isEmpty)
        }
        .dsBottom(showing: !model.chosen.isEmpty, feedback: model.notice?.text) {
            DSActionBar {
                DSText(
                    String(localized: "\(model.chosen.count.formatted()) chosen · \(ByteSize.format(model.chosenBytes))")
                        + DSFilterField.hiddenNote(chosen: model.chosen, shown: filtered.value.paths),
                    .lead)
            } trailing: {
                Button("Unchoose All") { model.chosen = [] }
                Button("Move to Trash…") { confirming = true }
                    .primaryAction()
                    .disabled(model.trashBlocker != nil)
                    .help(model.trashBlocker ?? String(localized: "Move the chosen pictures to the Trash"))
            }
        } toast: {
            if let n = model.notice {
                DSUndoToast(text: n.text, canUndo: n.canUndo, undo: { model.undoTrash(run: n.undoRunID) }, dismiss: { model.dismissNotice() })
            }
        }
        .paneToolbar("Duplicates", subtitle: "Pictures that look alike in your own folders") {
            DuplicatesShow.picker($show)
            if model.scanning {
                PaneTool.button("similar.scan", "Stop", symbol: "stop.fill", help: "Stop searching; the last complete result stays") { model.stop() }
            } else {
                PaneTool.button("similar.scan", "Search Again", symbol: "arrow.clockwise",
                                help: "Look for pictures that look alike again") { model.scan() }
            }
        }
        .actionConfirmation(
            String(localized: "Move \(model.chosen.count) pictures to the Trash?"),
            isPresented: $confirming, action: .similar,
            big: ConfirmationSettings.isBig(bytes: model.chosenBytes, count: model.chosen.count),
            message: String(
                localized:
                    "\(ByteSize.format(model.chosenBytes)). One picture of each group stays where it is. Look at them first: pictures that look alike aren't always copies. You can undo right after."
            )
        ) { model.trashChosen() }
        .task(id: filterKey) {
            let key = filterKey
            let (groups, query) = (model.groups, query)
            await filtered.update(count: groups.count, inlineLimit: 0, key: key) {
                Self.listed(Self.matching(groups, query: query))
            }
        }
    }

    private var header: some View {
        DSPaneHeader {
            DSMetric(
                ByteSize.format(model.spareBytes),
                "in \(model.groups.count) groups of pictures that look alike")
        } actions: {
            DSControlField("Filter photo groups", kind: .search) {
                DSFilterField(String(localized: "Filter by name or folder"), text: $query, conditions: true).frame(minWidth: 180, idealWidth: 280, maxWidth: .infinity)
            }
            DSControlField("Choose pictures for removal", kind: .selfLabelled) {
                Button("Choose All but the Best") {
                    let shown = Set(filtered.value.groups.map(\.id))
                    let selected = model.selection.intersection(shown)
                    model.chooseAllButBest(in: selected.isEmpty ? shown : selected)
                }
                .disabled(filtered.value.groups.isEmpty || !filtered.matches(filterKey))
                .help(
                    "In the selected visible groups, or all visible groups when none is selected: every picture but the one with the most pixels"
                )
                .fixedSize()
            }
        } strip: {
            if model.scanning {
                DSRunningCapsule(text: String(localized: "Looking at pictures"), since: model.startedAt)
                if let s = model.step, s.total > 0 { DSScanProgress(fraction: Double(s.done) / Double(s.total)) }
                DSStripButton("Stop", symbol: "stop.fill") { model.stop() }
            } else if model.canStopMove || model.moveStopping {
                TrashMoveStatus(progress: model.moveProgress, stopping: model.moveStopping, canStop: model.canStopMove,
                                id: "similar", stop: model.stopMove)
            } else if let at = model.scannedAt {
                DSCapsule("Searched \(at.formatted(.relative(presentation: .named)))", symbol: "clock")
            }
            DSCapsule("Pictures in Pictures, Desktop, Documents and Downloads", symbol: "photo")
                .help(
                    "The Photos library is left alone: remove pictures there in Photos. Nothing leaves the Mac; pictures are compared by a small fingerprint made here."
                )
            if model.truncated, let limit = model.pictureLimit {
                DSCapsule(
                    "Only the first \(limit.formatted()) pictures were looked at", symbol: "exclamationmark.triangle.fill",
                    tint: .orange)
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
            "Review similar photos",
            detail:
                "Choosing keeps the picture with the most pixels in each selected visible group, or all visible groups if none is selected. Review the pictures before removal."
        )
    }

    private var groups: some View {
        FileTable(
            rows: listed.rows,
            columns: [.name, .freeable, .items],
            titles: [.items: String(localized: "Pictures")],
            autosave: "similar.groups",
            defaultSort: .freeable,
            selection: $model.selection,
            marks: nil,
            onOpen: { ids in FileActions.reveal(pathsInGroups(ids)) },
            menu: { ids in FileActions.menu(pathsInGroups(ids), canOpen: false) },
            filePaths: pathsInGroups)
        .dsEmptyOverlay(showing: filtered.value.groups.isEmpty || model.groups.isEmpty) {
            if !model.groups.isEmpty {
                if filtered.matches(filterKey) { ContentUnavailableView.search(text: query) }
                else { DSLoading("Preparing the list…") }
            } else {
                if model.scanning {
                    DSLoading("Looking at pictures…")
                } else if model.scannedAt != nil, !model.unreadable.isEmpty {
                    DSIncompleteEmpty(what: String(localized: "Similar photos"), unreadable: model.unreadable) { model.scan() }
                } else if model.scannedAt != nil {
                    ContentUnavailableView(
                        String(localized: "No Pictures Look Alike"), systemImage: "photo.on.rectangle",
                        description: Text("No two pictures of 50 KB or more in the searched folders look the same."))
                } else {
                    CenterCard(symbol: "photo.on.rectangle", title: "Similar Photos", subtitle: "Finds bursts, resized and re-saved copies of the same picture in Pictures, Desktop, Documents and Downloads. Pictures are only read.") {
                        Button("Start Search") { model.scan() }.primaryAction()
                    }
                }
            }
        }
    }

    /// The format and how close the picture is to the best one of its group.
    static func likeness(_ i: SimilarImage, in g: SimilarGroup) -> String {
        let format = (i.name as NSString).pathExtension.uppercased()
        let d = g.difference(i)
        let close: String = if i.path == g.best?.path {
            String(localized: "the best of \(g.images.count)")
        } else if d == 0 {
            String(localized: "looks the same as the best")
        } else if d <= SimilarImages.threshold {
            String(localized: "\(d) of 64 points differ from the best")
        } else {
            String(localized: "alike another picture here, not the best itself")
        }
        return format.isEmpty ? close : format + " · " + close
    }

    private func pathsInGroups(_ ids: [String]) -> [String] {
        let selected = Set(ids)
        return model.groups.filter { selected.contains($0.id) }.flatMap { $0.images.map(\.path) }
    }

    private var pictures: some View {
        VStack(spacing: 0) {
            if let g = model.shownGroups.first {
                SimilarStrip(group: g)
                Divider()
            }
            pictureTable
        }
    }

    private var pictureTable: some View {
        FileTable(
            rows: model.shownGroups.flatMap { g in
                g.images.map { i in
                    var r = FileRow(
                        id: i.path, name: i.name, size: i.bytes, modified: i.modified, kind: "\(i.width) × \(i.height)",
                        location: i.folder, symbol: "photo", subtitle: Self.likeness(i, in: g))
                    if i.path == g.best?.path {
                        r.badge = String(localized: "Best")
                        r.badgeTint = .systemGreen
                        r.badgeHelp = String(localized: "Kept as the best: the most pixels, then the biggest file, then the newest")
                    } else if g.isLinkedOnly(i) {
                        r.badge = String(localized: "Linked")
                        r.badgeTint = .systemOrange
                        r.badgeHelp = String(localized: "Not alike the best picture itself, only alike another picture of the group. Look at it closely.")
                    }
                    model.keep.mark(&r)
                    r.bulkCheckable = i.path != g.best?.path && !g.isLinkedOnly(i)
                    return r
                }
            },
            columns: [.name, .kind, .size, .modified, .location],
            titles: [.kind: String(localized: "Pixels")],
            autosave: "similar.pictures",
            defaultSort: .name,
            selection: $model.fileSelection,
            marks: model.scanning ? nil : model.chosen,
            onToggleMark: { model.toggle($0) },
            onOpen: { FileActions.reveal($0) },
            onMark: { model.choose($0) },
            onSetMarks: { model.setListedCopies($0, checked: $1) },
            bulkChoiceHelp: String(localized: "Check extra pictures in this list. The best picture in each group stays unchecked, and protected pictures stay. Unchecking clears this list only; nothing is moved."),
            menu: { ids in
                [
                    .quickLook,
                    .divider,
                    ids.contains(where: { !model.chosen.contains($0) })
                        ? .action(String(localized: "Choose for Removal")) { model.choose(ids) }
                        : .action(String(localized: "Unchoose")) { model.chosen.subtract(ids) },
                    model.keep.menuEntry(ids, keep: model.keepAlways, stop: model.stopKeeping),
                    .divider,
                ] + FileActions.menu(ids)
            })
        .overlay {
            if model.shownGroups.isEmpty, !model.groups.isEmpty {
                ContentUnavailableView(
                    String(localized: "No Group Selected"), systemImage: "photo.on.rectangle",
                    description: Text("Select a group on the left to see its pictures."))
            }
        }
    }
}

/// The pictures of one group side by side, the best first, small enough
/// to compare at a glance; each with its pixels, size and how close it is.
private struct SimilarStrip: View {
    let group: SimilarGroup

    var body: some View {
        ScrollView(.horizontal) {
            HStack(alignment: .top, spacing: DS.Space.md) {
                ForEach(group.images.prefix(12)) { i in
                    VStack(alignment: .leading, spacing: 2) {
                        Thumbnail(path: i.path)
                            .frame(width: 150, height: 110)
                            .overlay(alignment: .topLeading) {
                                if i.path == group.best?.path {
                                    Text("Best").font(.caption2.bold()).padding(3).background(.green, in: .rect(cornerRadius: 3)).foregroundStyle(.white).padding(4)
                                }
                            }
                        DSName(i.name, .metadata, lines: 1)
                        DSText("\(i.width) × \(i.height) · \(ByteSize.format(i.bytes))", .metadata, lines: 1)
                        DSText(SimilarView.likeness(i, in: group), .metadata, lines: 2)
                    }
                    .frame(width: 150)
                    .onTapGesture(count: 2) { FileActions.reveal([i.path]) }
                }
            }
            .padding(DS.Space.md)
        }
        .frame(height: 200)
    }
}

/// Reads small pictures of files, a few at a time on threads of their own,
/// so paging through groups never fills the threads other work shares. One
/// no longer wanted is passed over, and a cloud file that isn't downloaded
/// stays that way.
final class ThumbnailReader: Sendable {
    static let shared = ThumbnailReader()

    private let queue: OperationQueue
    private let decode: @Sendable (String) -> CGImage?

    init(atOnce: Int = 3, decode: @escaping @Sendable (String) -> CGImage? = ThumbnailReader.thumbnail) {
        self.decode = decode
        queue = OperationQueue()
        queue.maxConcurrentOperationCount = atOnce
        queue.qualityOfService = .utility
    }

    /// Nil when the picture can't be read, or its task was cancelled first.
    func read(_ path: String) async -> CGImage? {
        let decode = decode
        let result = Reading()
        let work = BlockOperation { result.image.withLock { $0 = FileSpace.withoutDownloading { decode(path) } } }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { waiting in
                // Runs for a cancelled operation too, which never ran its block.
                work.completionBlock = { waiting.resume(returning: result.image.withLock { $0 }) }
                queue.addOperation(work)
            }
        } onCancel: {
            work.cancel()
        }
    }

    private final class Reading: Sendable {
        let image = Mutex<CGImage?>(nil)
    }

    static func thumbnail(_ path: String) -> CGImage? {
        guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 320,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(src, 0, options as CFDictionary)
    }
}

/// A small picture of the file, drawn off the main thread.
private struct Thumbnail: View {
    let path: String
    @State private var image: CGImage?
    @State private var unreadable = false

    var body: some View {
        ZStack {
            Rectangle().fill(.quaternary)
            if let image {
                Image(decorative: image, scale: 1).resizable().scaledToFit()
            } else if unreadable {
                Image(systemName: "photo").font(.title2).foregroundStyle(.secondary)
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .clipShape(.rect(cornerRadius: 6))
        .task(id: path) {
            let read = await ThumbnailReader.shared.read(path)
            guard !Task.isCancelled else { return }
            image = read
            unreadable = read == nil
        }
    }
}
