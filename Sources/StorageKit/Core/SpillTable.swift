import CryptoKit
import Foundation
import Synchronization

/// A large list of files kept on disk instead of in memory, the way Inkline
/// opens a document it can't keep resident and QuikZip keeps only its hot
/// pages: fixed-size records in one file, their paths in another, read back
/// a page at a time through a small least-recently-used set of pages.
/// Sorting and filtering read the records off the main thread and return an
/// order of row numbers, four bytes a row, so the rows themselves stay on
/// disk.
///
/// It's a cache of one result: it lives in its own folder under `base`,
/// holds only the rows it was written with, and is deleted by `remove()`,
/// when the last reference goes, or during cleanup after the owning process
/// exits. A failed write throws so the caller keeps its rows in memory.
public final class SpillTable: @unchecked Sendable {
    public struct Row: Sendable, Hashable {
        public let path: String
        public let size: Int64
        public let modified: Date
        public let kind: FileKind
        public let isFolder: Bool

        public init(path: String, size: Int64, modified: Date, kind: FileKind, isFolder: Bool = false) {
            self.path = path
            self.size = size
            self.modified = modified
            self.kind = kind
            self.isFolder = isFolder
        }

        public var name: String { (path as NSString).lastPathComponent }
        public var folder: String { (path as NSString).deletingLastPathComponent }
    }

    public enum Order: Sendable { case size, modified, name, kind, folder }

    public enum Failure: Error { case write, damaged }

    /// size Int64, modified Double, path offset UInt64, path length UInt32, kind UInt8, folder UInt8, padding.
    static let recordSize = 32
    public static let pageRows = 256

    public let count: Int
    public let folder: URL
    private let base: URL
    private let lease: FileHandle
    private static let leaseName = "owner-v1"
    private struct WeakTable: @unchecked Sendable { weak var value: SpillTable? }
    private static let live = Mutex<[URL: WeakTable]>([:])
    private let records: FileHandle
    private let strings: FileHandle
    /// One offset per page plus the end. Corrupted cache records never set
    /// the size of an allocation or the offset of a read.
    private let pageOffsets: [UInt64]
    /// Held only by the writer's process. Even a same-length substitution
    /// in a path or a valid-looking replacement record invalidates the page.
    private let pageDigests: [SHA256.Digest]

    private static func digest(_ records: Data, _ paths: Data) -> SHA256.Digest {
        var hash = SHA256()
        hash.update(data: records)
        hash.update(data: paths)
        return hash.finalize()
    }

    private let pageLimit: Int
    /// A page as it is on disk, its records and their paths' bytes, checked
    /// when read. A row is made from it when asked for: scrolling to a row
    /// makes that one, not the page's 256.
    private struct Page: Sendable {
        let records: Data
        let text: Data
        let start: UInt64
        let count: Int
    }
    private struct Pages {
        var rows: [Int: Page] = [:]
        var order: [Int] = []
    }
    private let pages = Mutex(Pages())
    private let removed = Atomic<Bool>(false)

    /// Where spilled results live: the app's caches folder.
    private static let cacheDirectory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
    public static var defaultBase: URL { cacheDirectory.appending(path: "MyMole/Spill") }

    /// Writes `rows` to a new table under `base`; `hotBytes` is what its
    /// cached pages may take in memory. `stop` abandons the write.
    public init(writing rows: some Collection<Row>, in base: URL = SpillTable.defaultBase, hotBytes: Int = 8 << 20,
                stop: () -> Bool = { false }) throws {
        let folder = base.appending(path: UUID().uuidString)
        let fm = FileManager.default
        let lease = try Self.createLease(for: folder, in: base)
        do {
            let recordsURL = folder.appending(path: "records"), stringsURL = folder.appending(path: "strings")
            guard fm.createFile(atPath: recordsURL.path, contents: nil), fm.createFile(atPath: stringsURL.path, contents: nil),
                  let recordOut = FileHandle(forWritingAtPath: recordsURL.path), let stringOut = FileHandle(forWritingAtPath: stringsURL.path)
            else { throw Failure.write }
            defer { try? recordOut.close(); try? stringOut.close() }
            var recordChunk = Data(capacity: Self.recordSize * Self.pageRows)
            var stringChunk = Data(capacity: 64 << 10)
            var offset: UInt64 = 0
            var written = 0
            var offsets: [UInt64] = []
            var digests: [SHA256.Digest] = []
            func flushPage() throws {
                guard !recordChunk.isEmpty else { return }
                digests.append(Self.digest(recordChunk, stringChunk))
                try recordOut.write(contentsOf: recordChunk)
                try stringOut.write(contentsOf: stringChunk)
                recordChunk.removeAll(keepingCapacity: true)
                stringChunk.removeAll(keepingCapacity: true)
            }
            for row in rows {
                if written % Self.pageRows == 0 {
                    guard !stop() else { throw Failure.write }
                    offsets.append(offset)
                }
                let bytes = Array(row.path.utf8)
                var record = [UInt8](repeating: 0, count: Self.recordSize)
                Self.put(row.size, at: 0, in: &record)
                Self.put(row.modified.timeIntervalSinceReferenceDate.bitPattern, at: 8, in: &record)
                Self.put(offset, at: 16, in: &record)
                Self.put(UInt32(bytes.count), at: 24, in: &record)
                record[28] = UInt8(row.kind.rawValue)
                record[29] = row.isFolder ? 1 : 0
                recordChunk.append(contentsOf: record)
                stringChunk.append(contentsOf: bytes)
                offset += UInt64(bytes.count)
                written += 1
                if written % Self.pageRows == 0 { try flushPage() }
            }
            try flushPage()
            pageDigests = digests
            try recordOut.synchronize()
            try stringOut.synchronize()
            guard let recordIn = FileHandle(forReadingAtPath: recordsURL.path), let stringIn = FileHandle(forReadingAtPath: stringsURL.path)
            else { throw Failure.write }
            records = recordIn
            strings = stringIn
            offsets.append(offset)
            pageOffsets = offsets
            count = written
        } catch {
            Self.removeOwned(folder, in: base, lease: lease.fileDescriptor)
            throw Failure.write
        }
        self.folder = folder
        self.base = base
        self.lease = lease
        pageLimit = max(1, hotBytes / (Self.pageRows * 160))
        Self.live.withLock { $0[folder] = WeakTable(value: self) }
    }

    /// O_EXLOCK publishes the marker already locked. A concurrent sweep can
    /// see either no marker or a live writer, including before its first row.
    private static func createLease(for folder: URL, in base: URL) throws -> FileHandle {
        guard let parent = Trasher.openFolder(base.path, creating: true, home: cacheDirectory.path) else { throw Failure.write }
        defer { close(parent) }
        let name = folder.lastPathComponent
        guard mkdirat(parent, name, 0o700) == 0 else { throw Failure.write }
        let directory = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw Failure.write }
        defer { close(directory) }
        let fd = openat(directory, leaseName, O_RDWR | O_CREAT | O_EXCL | O_EXLOCK | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            unlinkat(parent, name, AT_REMOVEDIR)
            throw Failure.write
        }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    /// A table nobody holds any more takes its files with it.
    deinit {
        try? records.close()
        try? strings.close()
        if !removed.load(ordering: .relaxed) {
            Self.live.withLock { $0[folder] = nil }
            Self.removeOwned(folder, in: base, lease: lease.fileDescriptor)
        }
    }

    /// The bytes the table takes on disk.
    public var diskBytes: Int64 {
        let size = { (name: String) in
            Int64((try? FileManager.default.attributesOfItem(atPath: self.folder.appending(path: name).path)[.size] as? NSNumber)?.int64Value ?? 0)
        }
        return size("records") + size("strings")
    }

    /// The row at `index`, through the page that holds it; nil past the end,
    /// once removed, or if the files no longer read back as written.
    public func row(at index: Int) -> Row? {
        guard index >= 0, index < count, !removed.load(ordering: .relaxed) else { return nil }
        let page = index / Self.pageRows
        if let held = pages.withLock({ p -> Page? in
            guard let held = p.rows[page] else { return nil }
            if p.order.last != page {
                p.order.removeAll { $0 == page }
                p.order.append(page)
            }
            return held
        }) {
            return Self.row(index % Self.pageRows, of: held)
        }
        guard let loaded = try? load(page: page) else { return nil }
        pages.withLock { p in
            p.rows[page] = loaded
            p.order.removeAll { $0 == page }
            p.order.append(page)
            while p.order.count > pageLimit { p.rows[p.order.removeFirst()] = nil }
        }
        return Self.row(index % Self.pageRows, of: loaded)
    }

    /// Pages held in memory now, for tests and measurements.
    public var hotPages: Int { pages.withLock { $0.rows.count } }

    /// A page's records and the bytes of their paths, each record checked
    /// against them: a table that doesn't read back as written is damaged.
    private func load(page: Int) throws -> Page {
        let first = page * Self.pageRows
        let n = min(Self.pageRows, count - first)
        let data = try pread(records, offset: UInt64(first * Self.recordSize), length: n * Self.recordSize)
        guard data.count == n * Self.recordSize, n > 0 else { throw Failure.damaged }
        let start = pageOffsets[page], end = pageOffsets[page + 1]
        let valid = data.withUnsafeBytes { raw in
            var next = start
            for i in 0..<n {
                let base = i * Self.recordSize
                let offset = raw.loadUnaligned(fromByteOffset: base + 16, as: UInt64.self)
                let length = UInt64(raw.loadUnaligned(fromByteOffset: base + 24, as: UInt32.self))
                guard offset == next, length <= end - next,
                      FileKind(rawValue: Int(raw[base + 28])) != nil, raw[base + 29] <= 1 else { return false }
                next += length
            }
            return next == end
        }
        guard valid else { throw Failure.damaged }
        let text = try pread(strings, offset: start, length: Int(end - start))
        guard Self.digest(data, text) == pageDigests[page] else { throw Failure.damaged }
        return Page(records: data, text: text, start: start, count: n)
    }

    /// Row `i` of a page, made from its bytes.
    private static func row(_ i: Int, of page: Page) -> Row? {
        guard i >= 0, i < page.count else { return nil }
        return page.records.withUnsafeBytes { raw in
            page.text.withUnsafeBytes { text in decode(i, records: raw, paths: text, start: page.start) }
        }
    }

    private static func decode(_ i: Int, records raw: UnsafeRawBufferPointer, paths: UnsafeRawBufferPointer, start: UInt64) -> Row? {
        let base = i * recordSize
        let from = Int(raw.loadUnaligned(fromByteOffset: base + 16, as: UInt64.self) - start)
        let length = Int(raw.loadUnaligned(fromByteOffset: base + 24, as: UInt32.self))
        guard let kind = FileKind(rawValue: Int(raw[base + 28])) else { return nil }
        let path = String(decoding: paths[from ..< from + length], as: UTF8.self)
        return Row(path: path, size: raw.loadUnaligned(fromByteOffset: base, as: Int64.self),
                   modified: Date(timeIntervalSinceReferenceDate: Double(bitPattern: raw.loadUnaligned(fromByteOffset: base + 8, as: UInt64.self))),
                   kind: kind, isFolder: raw[base + 29] == 1)
    }

    /// Read a choice in storage order, once per page. Callers discard the
    /// entire choice on failure instead of silently choosing a partial list.
    package func visitRows(_ numbers: [UInt32], stop: () -> Bool, visit: (Row) -> Void) -> Bool {
        guard !stop(), !removed.load(ordering: .relaxed) else { return false }
        var previous = -1
        var loaded: Page?
        for number in numbers.sorted() {
            if stop() { return false }
            let index = Int(number)
            guard index < count else { return false }
            let page = index / Self.pageRows
            if page != previous {
                guard !removed.load(ordering: .relaxed) else { return false }
                loaded = try? load(page: page)
                previous = page
            }
            guard let loaded, let row = Self.row(index % Self.pageRows, of: loaded) else { return false }
            visit(row)
        }
        return !stop() && !removed.load(ordering: .relaxed)
    }

    private func pread(_ handle: FileHandle, offset: UInt64, length: Int) throws -> Data {
        guard length > 0 else { return Data() }
        var data = Data(count: length)
        let read = data.withUnsafeMutableBytes { Darwin.pread(handle.fileDescriptor, $0.baseAddress, length, off_t(offset)) }
        guard read == length else { throw Failure.damaged }
        return data
    }

    /// The rows' order for a column, filtered to those whose path holds
    /// every word of `query` (lower-cased, as the app's filters match) and
    /// that pass `keep`. Reads the table through once, a page at a time,
    /// without filling the hot pages; nil if stopped or damaged.
    public func ordered(by order: Order, ascending: Bool, query: String = "", home: String? = Home.path, keep: (Row) -> Bool = { _ in true },
                        stop: () -> Bool = { false }) -> [UInt32]? {
        ordering(by: order, ascending: ascending, selected: [], query: query, home: home, keep: keep, stop: stop)?.order
    }

    /// Check selection while the path is already decoded for filtering.
    /// The sort permutation maps these flags straight to display positions.
    package func ordering(by order: Order, ascending: Bool, selected: Set<String>, query: String = "", home: String? = Home.path,
                          keep: (Row) -> Bool = { _ in true }, stop: () -> Bool = { false }) -> (order: [UInt32], selection: IndexSet, paths: [String])? {
        let search = WordSearch(query, home: home)
        var matches: [Bool] = []
        var pathsInTableOrder: [String] = []
        var scratch: [UInt8] = []
        var picked: [UInt32] = []
        var numbers: [Double] = []
        var texts: [String] = []
        for page in 0..<((count + Self.pageRows - 1) / Self.pageRows) {
            guard !stop(), !removed.load(ordering: .relaxed), let loaded = try? load(page: page) else { return nil }
            let complete = loaded.records.withUnsafeBytes { raw in
                loaded.text.withUnsafeBytes { paths in
                    for i in 0..<loaded.count {
                        guard let row = Self.decode(i, records: raw, paths: paths, start: loaded.start) else { return false }
                        guard search.isEmpty || search.matches(row.path, scratch: &scratch), keep(row) else { continue }
                        if !selected.isEmpty {
                            let index = selected.firstIndex(of: row.path)
                            matches.append(index != nil)
                            // Share the strings already owned by the selection.
                            if let index { pathsInTableOrder.append(selected[index]) }
                        }
                        picked.append(UInt32(page * Self.pageRows + i))
                        switch order {
                        case .size: numbers.append(Double(row.size))
                        case .modified: numbers.append(row.modified.timeIntervalSinceReferenceDate)
                        case .kind: numbers.append(Double(row.kind.rawValue))
                        case .name: texts.append(row.name)
                        case .folder: texts.append(row.folder)
                        }
                    }
                    return true
                }
            }
            guard complete else { return nil }
        }
        if stop() { return nil }
        var positions = Array(picked.indices)
        var comparisons = 0
        do {
            if texts.isEmpty {
                try positions.sort { a, b in
                    comparisons &+= 1
                    if comparisons.isMultiple(of: 4096), stop() { throw CancellationError() }
                    return numbers[a] == numbers[b] ? picked[a] < picked[b] : (ascending ? numbers[a] < numbers[b] : numbers[a] > numbers[b])
                }
            } else {
                try positions.sort { a, b in
                    comparisons &+= 1
                    if comparisons.isMultiple(of: 4096), stop() { throw CancellationError() }
                    let r = texts[a].localizedStandardCompare(texts[b])
                    return r == .orderedSame ? picked[a] < picked[b] : (ascending ? r == .orderedAscending : r == .orderedDescending)
                }
            }
        } catch { return nil }
        guard !stop(), !removed.load(ordering: .relaxed) else { return nil }
        var selection = IndexSet()
        if !matches.isEmpty {
            for i in positions.indices where matches[positions[i]] { selection.insert(i) }
        }
        return (positions.map { picked[$0] }, selection, pathsInTableOrder)
    }

    /// Deletes the table's files; reading afterwards returns nothing.
    public func remove() {
        guard !removed.exchange(true, ordering: .relaxed) else { return }
        pages.withLock { $0 = Pages() }
        Self.live.withLock { $0[folder] = nil }
        Self.removeOwned(folder, in: base, lease: lease.fileDescriptor)
    }

    /// What every table under `base` takes on disk now.
    public static func bytes(in base: URL = SpillTable.defaultBase) -> Int64 {
        let fm = FileManager.default
        var total: Int64 = 0
        for child in (try? fm.contentsOfDirectory(at: base, includingPropertiesForKeys: nil)) ?? [] {
            for name in ["records", "strings"] {
                total += (try? fm.attributesOfItem(atPath: child.appending(path: name).path)[.size] as? NSNumber)?.int64Value ?? 0
            }
        }
        return total
    }

    /// Only this process's finished tables. Partly written tables still hold
    /// their leases and can be reclaimed after the process has exited.
    public static func removeLiveTables(in base: URL = SpillTable.defaultBase) {
        // Picked by their folders, which lie directly in their base: a table
        // of another base is never held here, even for a moment, so letting
        // go of it elsewhere still takes its files with it at once.
        let wanted = base.standardizedFileURL
        let tables = live.withLock { live in
            live.compactMap { folder, table in folder.deletingLastPathComponent().standardizedFileURL == wanted ? table.value : nil }
        }
        for table in tables { table.remove() }
    }

    /// At launch, reclaim tables whose owners have exited. Older formats have
    /// no lifetime lock, so their own version of the app manages them.
    public static func removeAbandoned(in base: URL = SpillTable.defaultBase) {
        for child in tableFolders(in: base, stop: { Task.isCancelled }) {
            if Task.isCancelled { return }
            guard let directory = Trasher.openFolder(child.path, creating: false, home: cacheDirectory.path) else { continue }
            defer { close(directory) }
            var marker = stat()
            guard fstatat(directory, leaseName, &marker, AT_SYMLINK_NOFOLLOW) == 0, marker.st_mode & S_IFMT == S_IFREG else { continue }
            let fd = openat(directory, leaseName, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { continue }
            defer { close(fd) }
            guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { continue }
            removeOwned(child, in: base, lease: fd)
        }
    }

    /// Explicitly remove every recognized table in the caller's cache.
    public static func removeAll(in base: URL = SpillTable.defaultBase) {
        for child in tableFolders(in: base, stop: { false }) { removeOwned(child, in: base) }
    }

    private static func tableFolders(in base: URL, stop: () -> Bool) -> [URL] {
        guard let parent = Trasher.openFolder(base.path, creating: false, home: cacheDirectory.path) else { return [] }
        defer { close(parent) }
        guard let listing = ParallelRead.names(parent, isCancelled: stop), listing.complete else { return [] }
        return listing.names.compactMap { UUID(uuidString: $0.name) == nil ? nil : base.appending(path: $0.name) }
    }

    /// Removes a table's own folder and nothing else: a real folder (never
    /// a link) directly inside `base`, named by the UUID it was made with,
    /// holding only the table's files. For an owned removal its current marker
    /// must still identify the very same locked file.
    private static func removeOwned(_ folder: URL, in base: URL, lease: Int32? = nil) {
        let target = folder.standardizedFileURL, root = base.standardizedFileURL
        let name = target.lastPathComponent
        guard target.deletingLastPathComponent().path == root.path, UUID(uuidString: name) != nil,
              let parent = Trasher.openFolder(root.path, creating: false, home: cacheDirectory.path) else { return }
        defer { close(parent) }
        let directory = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { return }
        defer { close(directory) }
        guard let listing = ParallelRead.names(directory, isCancelled: { false }), listing.complete else { return }
        let names = listing.names.map(\.name)
        guard Set(names).isSubset(of: ["records", "strings", leaseName]) else { return }
        if let lease {
            var held = stat(), marker = stat()
            guard fstat(lease, &held) == 0, fstatat(directory, leaseName, &marker, AT_SYMLINK_NOFOLLOW) == 0,
                  held.st_mode & S_IFMT == S_IFREG, held.st_dev == marker.st_dev, held.st_ino == marker.st_ino else { return }
        }
        // Unlink only regular cache files; never recursively delete a folder
        // that appeared under one of these names.
        for name in names {
            var file = stat()
            guard fstatat(directory, name, &file, AT_SYMLINK_NOFOLLOW) == 0, file.st_mode & S_IFMT == S_IFREG else { return }
        }
        for name in names { guard unlinkat(directory, name, 0) == 0 else { return } }
        var opened = stat(), current = stat()
        guard fstat(directory, &opened) == 0, fstatat(parent, name, &current, AT_SYMLINK_NOFOLLOW) == 0,
              opened.st_dev == current.st_dev, opened.st_ino == current.st_ino else { return }
        unlinkat(parent, name, AT_REMOVEDIR)
    }

    private static func put<T: FixedWidthInteger>(_ value: T, at offset: Int, in record: inout [UInt8]) {
        withUnsafeBytes(of: value.littleEndian) { bytes in
            for (i, b) in bytes.enumerated() { record[offset + i] = b }
        }
    }
}
