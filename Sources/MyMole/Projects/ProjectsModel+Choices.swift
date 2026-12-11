import AppKit
import StorageKit
import SwiftUI

// MARK: - Choosing inside entries

extension ProjectsModel {
    /// Where every removable entry sits, and which items and folders hold
    /// something chosen or left out. Rebuilt only after the footprints or
    /// the choice change.
    struct ChoiceIndex {
        var owners: [String: Chosen] = [:]
        /// Item id → entries chosen whole, and whether anything inside one
        /// is chosen or left out.
        var perItem: [String: (whole: Int, parts: Bool)] = [:]
        /// Folders with something chosen or left out inside them.
        var holding = Set<String>()
        /// Chosen path → bytes left out of it.
        var leftOut: [String: Int64] = [:]
        /// Folder → whether the small files read in it go.
        var small: [String: Check] = [:]
        /// What goes, once it's been asked for.
        var entries: [Chosen]?
    }

    var index: ChoiceIndex {
        if let choiceIndex { return choiceIndex }
        var ix = ChoiceIndex()
        for f in footprints {
            for item in f.items where item.removable {
                for e in item.entries { ix.owners[e.path] = Chosen(project: f.id, item: item, entry: e) }
            }
        }
        // Files chosen together share their folder: it's looked up once.
        var ownerOfFolder: [String: Chosen?] = [:]
        func owner(of p: String) -> Chosen? {
            if let hit = ix.owners[p] { return hit }
            let folder = (p as NSString).deletingLastPathComponent
            if let known = ownerOfFolder[folder] { return known }
            let found = Self.owner(of: folder, in: ix.owners)
            ownerOfFolder[folder] = .some(found)
            return found
        }
        for p in chosen.union(excluded) {
            guard let o = owner(of: p) else { continue }
            var counts = ix.perItem[o.item.id] ?? (0, false)
            if p == o.entry.path && chosen.contains(p) { counts.whole += 1 } else { counts.parts = true }
            ix.perItem[o.item.id] = counts
            var up = (p as NSString).deletingLastPathComponent
            // A folder noted already has those above it noted too.
            while up.count >= o.entry.path.count, ix.holding.insert(up).inserted {
                up = (up as NSString).deletingLastPathComponent
            }
        }
        for e in excluded {
            guard let o = owner(of: e), let m = marker(above: e, top: o.entry.path), m.chosen else { continue }
            ix.leftOut[m.path, default: 0] += partInfo[e]?.bytes ?? 0
        }
        for (folder, files) in smallFiles where !files.isEmpty {
            guard let o = owner(of: folder) else { continue }
            let follows = goesWith(folder, top: o.entry.path)
            let going = files.count { follows ? !excluded.contains($0) : chosen.contains($0) }
            ix.small[folder] = going == files.count ? .on : going == 0 ? .off : .mixed
        }
        choiceIndex = ix
        return ix
    }

    /// Whether what's directly in `folder` goes unless it's left out.
    private func goesWith(_ folder: String, top: String) -> Bool {
        chosen.contains(folder) || (!excluded.contains(folder) && marker(above: folder, top: top)?.chosen == true)
    }

    private static func owner(of path: String, in owners: [String: Chosen]) -> Chosen? {
        var p = path
        while true {
            if let hit = owners[p] { return hit }
            let parent = (p as NSString).deletingLastPathComponent
            if parent == p || parent.isEmpty { return nil }
            p = parent
        }
    }

    /// The removable entry `path` is, or lies inside.
    func owner(of path: String) -> Chosen? { Self.owner(of: path, in: index.owners) }

    /// The nearest folder above `path`, up to its entry, that's chosen or
    /// left out.
    func marker(above path: String, top: String) -> (path: String, chosen: Bool)? {
        var up = path
        while up.count > top.count {
            up = (up as NSString).deletingLastPathComponent
            if chosen.contains(up) { return (up, true) }
            if excluded.contains(up) { return (up, false) }
        }
        return nil
    }

    /// Whether `path` goes: chosen itself or inside something chosen and
    /// not left out; partly when something inside it differs.
    func state(of path: String) -> Check {
        guard !isKeptElsewhere(path), let o = owner(of: path) else { return .off }
        let goes = chosen.contains(path) || (!excluded.contains(path) && marker(above: path, top: o.entry.path)?.chosen == true)
        if index.holding.contains(path) { return .mixed }
        return goes ? .on : .off
    }

    /// Chooses or unchooses one entry, folder or file; partly chosen, it's
    /// chosen whole. Inside a chosen folder, unchoosing leaves it out: the
    /// folder still goes, it stays.
    func toggle(path: String) {
        // What Deep Clean keeps is never chosen here.
        guard !isKeptElsewhere(path), let o = owner(of: path) else { return }
        let top = o.entry.path
        let wasOff = state(of: path) != .on
        // Only what's above the path decides; what was inside it starts over.
        let above = marker(above: path, top: top)
        var c = chosen.filter { !$0.hasPrefix(path + "/") }
        var x = excluded.filter { !$0.hasPrefix(path + "/") }
        if wasOff {
            x.remove(path)
            if above?.chosen != true { c.insert(path) }
        } else {
            c.remove(path)
            if above?.chosen == true { x.insert(path) }
        }
        note(path, in: top)
        excluded = x
        chosen = c
    }

    /// The same as `toggle(path:)` for each of `paths`, with the choices
    /// read and written once however many there are: a selection of
    /// thousands of rows is ticked in one pass, not one pass per row.
    ///
    /// Only for paths that don't depend on each other: none inside another,
    /// and all going the same way. Then each ends as it would one at a time,
    /// since a path's state hangs on itself, what's above it and what's
    /// inside it, and none of that is another of the paths. False, with
    /// nothing changed, when they do depend on each other; the caller takes
    /// them one at a time, in order.
    @discardableResult
    func toggle(paths: [String]) -> Bool {
        let all = Set(paths)
        guard all.count == paths.count else { return false }
        var plans: [(path: String, top: String, wasOff: Bool, aboveChosen: Bool)] = []
        plans.reserveCapacity(paths.count)
        for path in paths {
            // What Deep Clean keeps is never chosen here.
            guard !isKeptElsewhere(path), let o = owner(of: path) else { continue }
            let top = o.entry.path
            // Up to the root, not only to its own entry: an entry can lie inside another entry.
            var up = path
            while true {
                let parent = (up as NSString).deletingLastPathComponent
                if parent == up || parent.isEmpty { break }
                if all.contains(parent) { return false }
                up = parent
            }
            plans.append((path, top, state(of: path) != .on, marker(above: path, top: top)?.chosen == true))
        }
        guard let first = plans.first, plans.allSatisfy({ $0.wasOff == first.wasOff }) else { return plans.isEmpty }
        // Only what's above a path decides; what was inside it starts over.
        let toggled = Set(plans.map(\.path))
        func isInside(_ p: String) -> Bool {
            var up = p
            while true {
                let parent = (up as NSString).deletingLastPathComponent
                if parent == up || parent.isEmpty { return false }
                if toggled.contains(parent) { return true }
                up = parent
            }
        }
        var c = chosen.filter { !isInside($0) }
        var x = excluded.filter { !isInside($0) }
        for plan in plans {
            if plan.wasOff {
                x.remove(plan.path)
                if !plan.aboveChosen { c.insert(plan.path) }
            } else {
                c.remove(plan.path)
                if plan.aboveChosen { x.insert(plan.path) }
            }
            note(plan.path, in: plan.top)
        }
        excluded = x
        chosen = c
        return true
    }

    /// Whether the small files of `folder`, counted together in the list, go.
    func smallFilesState(in folder: String) -> Check {
        guard !isKeptElsewhere(folder), let o = owner(of: folder) else { return .off }
        return index.small[folder] ?? (goesWith(folder, top: o.entry.path) ? .on : .off)
    }

    /// Chooses or unchooses the small files of `folder`: the ones there now,
    /// read off the main thread. A file made later isn't one of them.
    @discardableResult
    func toggleSmallFiles(in folder: String) -> Task<Void, Never>? {
        guard !trashing, !isKeptElsewhere(folder), let o = owner(of: folder), !readingSmallFiles.contains(folder) else { return nil }
        let on = smallFilesState(in: folder) != .on
        let top = o.entry.path
        let version = contentsVersions[top, default: 0]
        let read = readSmallFiles
        readingSmallFiles.insert(folder)
        let job = Task { [weak self] in
            let found = await Task.detached(priority: .userInitiated) { read(folder) }.value
            guard let self else { return }
            readingSmallFiles.remove(folder)
            // The folder was measured again, or a move began, meanwhile.
            guard contentsVersions[top, default: 0] == version, !trashing, owner(of: folder)?.entry.path == top else { return }
            setSmallFiles(found ?? [], in: folder, top: top, on: on)
        }
        fileScans.track(job)
        return job
    }

    private func setSmallFiles(_ found: [FootprintEntry], in folder: String, top: String, on: Bool) {
        let files = found.filter { !isKeptElsewhere($0.path) }
        guard !files.isEmpty else {
            // Gone or unreadable: the folder is measured again.
            dropContents(touching: [folder])
            return
        }
        for e in files { partInfo[e.path] = e }
        let paths = Set(files.map(\.path))
        // Chosen or left out before, and no longer one of them.
        let gone = smallFiles[folder, default: []].subtracting(paths)
        smallFiles[folder] = paths
        let follows = goesWith(folder, top: top)
        var c = chosen.subtracting(gone)
        var x = excluded.subtracting(gone)
        if on {
            x.subtract(paths)
            if !follows { c.formUnion(paths) }
        } else {
            c.subtract(paths)
            if follows { x.formUnion(paths) }
        }
        excluded = x
        chosen = c
        choiceIndex = nil
    }

    /// Left-out paths only mean something inside a chosen one.
    func tidyExcluded() {
        let kept = excluded.filter { e in
            guard let o = owner(of: e) else { return false }
            var up = e
            while up.count > o.entry.path.count {
                up = (up as NSString).deletingLastPathComponent
                if chosen.contains(up) { return true }
            }
            return false
        }
        if kept.count != excluded.count { excluded = kept }
    }

    /// Remembers the size of a part as it's chosen or left out: from the
    /// measured tree, or from the file or folder itself.
    private func note(_ p: String, in entry: String) {
        guard p != entry, partInfo[p] == nil else { return }
        if let f = contents[entry]?.find(path: p) {
            partInfo[p] = FootprintEntry(path: p, bytes: f.size, modified: f.latestChange, isDirectory: true, reclaim: f.reclaim)
            return
        }
        let name = (p as NSString).lastPathComponent
        let listed = contents[entry]?.find(path: (p as NSString).deletingLastPathComponent)?.listedFiles.first { $0.name == name }
        let listedSize = listed?.size
        let listedReclaim = listed?.reclaim.holding(blocksOf: p)
        // Its entry wasn't opened: read and measured off the main thread,
        // where a disk that stops answering can't hold up the window, and
        // the totals catch up when it's done. Until then it counts nothing.
        // A folder is walked as the other walks are, in a slot of the scan
        // budget on a thread of its own, and a change to its entry or Stop
        // ends the walk.
        partInfo[p] = FootprintEntry(path: p, bytes: 0, modified: .distantPast)
        let progress = ScanProgress()
        partProgress[p]?.cancel()
        partProgress[p] = progress
        let job = Task.detached(priority: .userInitiated) { [weak self] in
            var st = stat()
            guard lstat(p, &st) == 0 else {
                await self?.measuredPart(p, nil, run: progress)
                return
            }
            let measured: FootprintEntry?
            if st.st_mode & S_IFMT == S_IFDIR {
                let r = await ScanBudget.shared.walk(background: false, progress: progress) {
                    StorageScanner.scan(path: p, progress: progress, workers: 2)
                }
                measured = r.flatMap { r in
                    r.cancelled ? nil : FootprintEntry(path: p, bytes: r.root.size, modified: r.root.latestChange, isDirectory: true, reclaim: r.root.reclaim)
                }
            } else {
                measured = FootprintEntry(path: p, bytes: listedSize ?? Int64(st.st_blocks) * 512,
                                          modified: Date(timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec)),
                                          isDirectory: false, reclaim: listedReclaim ?? Reclaim.file(at: p))
            }
            // Stopped: the size isn't known, and the part is measured again when it's next chosen.
            await self?.measuredPart(p, progress.isCancelled ? nil : measured, run: progress)
        }
        fileScans.track(job)
    }

    /// Only the newest measure of a part lands.
    private func measuredPart(_ path: String, _ e: FootprintEntry?, run: ScanProgress) {
        guard partProgress[path] === run else { return }
        partProgress[path] = nil
        partInfo[path] = e
        choiceIndex = nil
        partSizes += 1
    }

    /// Measures what's inside an entry, once, for opening it in the list.
    func loadContents(_ path: String) {
        guard contents[path] == nil, loadingContents[path] == nil else { return }
        let run = UUID()
        loadingContents[path] = run
        contentsVersions[path] = contentsVersions[path, default: 0]
        let level = PerformanceLevel.inEffect()
        let workers = level.workers(background: false)
        let read = readContentsStopping
        // In a slot of the scan budget, on a thread of its own; a change to
        // the entry or Stop ends the walk.
        let progress = ScanProgress()
        contentsProgress[path]?.cancel()
        contentsProgress[path] = progress
        let job = Task.detached(priority: level.priority(background: false)) { [weak self] in
            let tree = await ScanBudget.shared.walk(background: false, progress: progress) { read(path, workers, progress) } ?? nil
            await self?.contentsLoaded(path, progress.isCancelled ? nil : tree, run: run)
        }
        fileScans.track(job)
    }

    /// A stopped measure leaves the entry unmeasured: opening it again measures it.
    private func contentsLoaded(_ path: String, _ tree: Folder?, run: UUID) {
        guard loadingContents[path] == run else { return }
        loadingContents[path] = nil
        contentsProgress[path] = nil
        guard let tree else { return }
        keepContents(tree, at: path)
    }

    /// Ends every walk measuring an opened entry or a chosen part.
    func stopReadingContents() {
        for p in contentsProgress.values { p.cancel() }
        for p in partProgress.values { p.cancel() }
    }

    /// An open native branch can retain its tree after cache eviction. Bring
    /// that same measured tree back before refreshing one of its subfolders.
    func keepContents(_ tree: Folder, at path: String) {
        guard tree.path == path else { return }
        contents[path] = tree
        contentsRevision += 1
        contentsOrder.removeAll { $0 == path }
        contentsOrder.append(path)
        while contentsOrder.count > Self.keptContents {
            contents.removeValue(forKey: contentsOrder.removeFirst())
        }
    }

    /// Opened entries kept measured at once.
    static let keptContents = 12

    /// Forgets measured contents that changed, so they're measured again.
    func dropContents(touching paths: some Collection<String>) {
        let touches = { (e: String) in paths.contains { $0 == e || $0.hasPrefix(e + "/") || e.hasPrefix($0 + "/") } }
        // A part that changed and is no longer chosen or left out needs no size.
        for (part, progress) in partProgress where touches(part) && !chosen.contains(part) && !excluded.contains(part) {
            progress.cancel()
        }
        let stale = Set(contents.keys).union(loadingContents.keys).union(contentsVersions.keys).filter(touches)
        for folder in smallFiles.keys where stale.contains(where: { folder == $0 || folder.hasPrefix($0 + "/") }) {
            smallFiles[folder] = nil
        }
        for e in stale {
            contents.removeValue(forKey: e)
            contentsProgress.removeValue(forKey: e)?.cancel()
            loadingContents[e] = nil
            contentsVersions[e, default: 0] += 1
        }
        contentsOrder.removeAll { stale.contains($0) }
        if !stale.isEmpty { contentsRevision += 1 }
    }
}
