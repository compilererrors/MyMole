import Foundation

/// The user's own "never clean this" list for Deep Clean.
public struct CleanKeepList: Sendable, Codable, Equatable {
    public var paths: Set<String> = []

    public init(paths: Set<String> = []) { self.paths = paths }

    /// Kept itself, inside something kept, or holding something kept: a
    /// parent folder can't go to the Trash with a kept item inside it.
    public func protects(_ path: String) -> Bool {
        paths.contains { k in path == k || path.hasPrefix(k + "/") || k.hasPrefix(path + "/") }
    }

    /// The list with each kept path also as it is with the folders above
    /// it resolved, so an item kept through a link is kept where it is.
    public var resolved: CleanKeepList {
        CleanKeepList(paths: paths.union(paths.compactMap(Trasher.resolvingParent)))
    }

    public static var defaultURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appending(path: "MyMole/DeepClean/keep.json")
    }

    /// System Clean's own list: system items the user never wants removed.
    public static var systemURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appending(path: "MyMole/SystemClean/keep.json")
    }

    /// A missing file is an empty list; a file that can't be read or parsed
    /// throws, so nothing is cleaned against a list that didn't load.
    public static func load(from url: URL = defaultURL) throws -> CleanKeepList {
        guard let data = try readIfPresent(url) else { return CleanKeepList() }
        return try JSONDecoder().decode(CleanKeepList.self, from: data)
    }

    public func save(to url: URL = defaultURL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(self).write(to: url, options: .atomic)
    }

    /// Changes the list as it is on disk now, under the file's lock, and
    /// returns what was saved. A list that can't be read is never written
    /// over, and nothing counts as changed unless it was saved.
    public static func update(at url: URL, _ change: (inout CleanKeepList) -> Void) throws -> CleanKeepList {
        let saved = try FileLock.around(url) {
            var list = try load(from: url)
            change(&list)
            try list.save(to: url)
            return list
        }
        KeepChanges.post(url)
        return saved
    }
}

/// The file's contents, or nil only when it doesn't exist. A folder on the
/// way that can't be searched throws instead of passing for a missing file.
func readIfPresent(_ url: URL) throws -> Data? {
    do {
        return try Data(contentsOf: url)
    } catch CocoaError.fileReadNoSuchFile {
        return nil
    }
}
