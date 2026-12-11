import Foundation

package struct SavedResultLocation {
    package init(id: String, title: String, urls: [URL]) {
        self.id = id
        self.title = title
        self.urls = urls
    }

    let id: String
    let title: String
    package let urls: [URL]
}

/// The saved scan results and scan history available in Settings.
public enum SavedResults {
    /// Bytes the saved results take on disk.
    package static func totalBytes(files: [URL], snapshots: URL) -> Int64 {
        var total: Int64 = 0
        for var f in files {
            // A URL keeps values it read once; this one reads the disk now.
            f.removeAllCachedResourceValues()
            total += Int64((try? f.resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize) ?? 0)
        }
        if let walk = FileManager.default.enumerator(at: snapshots, includingPropertiesForKeys: [.totalFileAllocatedSizeKey]) {
            for case let u as URL in walk {
                total += Int64((try? u.resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize) ?? 0)
            }
        }
        return total
    }

    /// Removes the saved results; the next launch scans afresh. Pending
    /// writes go first, so none lands after.
    package static func clearFiles(_ files: [URL], snapshots: URL) {
        StoreWrites.flush()
        for f in files { try? FileManager.default.removeItem(at: f) }
        try? FileManager.default.removeItem(at: snapshots)
    }
}

extension SavedResults {
    /// One kind of saved result, for Settings to show and clear on its own.
    public struct Part: Sendable, Identifiable {
        public let id: String
        public let title: String
        public let urls: [URL]
        public let bytes: Int64
        public let modified: Date?
    }

    package static func parts(in locations: [SavedResultLocation]) -> [Part] {
        locations.map { location in
            var bytes: Int64 = 0
            var latest: Date?
            for u in location.urls {
                let (b, d) = measure(u)
                bytes += b
                if let d { latest = max(latest ?? d, d) }
            }
            return Part(id: location.id, title: location.title, urls: location.urls, bytes: bytes, modified: latest)
        }
    }

    private static func measure(_ url: URL) -> (Int64, Date?) {
        var u = url
        u.removeAllCachedResourceValues()
        let keys: Set<URLResourceKey> = [.totalFileAllocatedSizeKey, .contentModificationDateKey, .isDirectoryKey]
        guard let v = try? u.resourceValues(forKeys: keys) else { return (0, nil) }
        guard v.isDirectory == true else { return (Int64(v.totalFileAllocatedSize ?? 0), v.contentModificationDate) }
        var total: Int64 = 0
        var latest = v.contentModificationDate
        for case let f as URL in FileManager.default.enumerator(at: url, includingPropertiesForKeys: Array(keys)) ?? FileManager.DirectoryEnumerator() {
            let fv = try? f.resourceValues(forKeys: keys)
            total += Int64(fv?.totalFileAllocatedSize ?? 0)
            if let d = fv?.contentModificationDate { latest = max(latest ?? d, d) }
        }
        return (total, latest)
    }

    /// Removes one kind of saved result; what couldn't be removed, if anything.
    public static func clear(_ part: Part) -> [String] {
        StoreWrites.flush()
        var failed: [String] = []
        for u in part.urls where FileManager.default.fileExists(atPath: u.path) {
            do { try FileManager.default.removeItem(at: u) } catch { failed.append(u.lastPathComponent) }
        }
        return failed
    }
}
