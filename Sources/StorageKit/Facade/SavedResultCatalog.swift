import Foundation

/// The results supplied by the app's stores, in Settings display order.
extension SavedResults {
    public static func files(
        deepClean: URL = CleanStore.defaultBase, installers: URL = InstallerStore.defaultBase,
        apps: URL = AppStore.defaultBase, projects: URL = ProjectStore.defaultBase
    ) -> [URL] {
        [CleanStore.savedResult(in: deepClean).urls, InstallerStore.savedResult(in: installers).urls,
         AppStore.savedResult(in: apps).urls, ProjectStore.savedResult(in: projects).urls].flatMap { $0 }
    }

    public static func bytes(files: [URL] = files(), snapshots: URL = SnapshotStore.defaultBase) -> Int64 {
        totalBytes(files: files, snapshots: snapshots)
    }

    public static func clear(files: [URL] = files(), snapshots: URL = SnapshotStore.defaultBase) {
        clearFiles(files, snapshots: snapshots)
    }

    public static func parts(
        deepClean: URL = CleanStore.defaultBase, installers: URL = InstallerStore.defaultBase,
        apps: URL = AppStore.defaultBase, projects: URL = ProjectStore.defaultBase,
        snapshots: URL = SnapshotStore.defaultBase, fingerprints: URL = FingerprintCache.defaultURL
    ) -> [Part] {
        let locations = [
            CleanStore.savedResult(in: deepClean),
            InstallerStore.savedResult(in: installers),
            AppStore.savedResult(in: apps),
            ProjectStore.savedResult(in: projects),
            SnapshotStore.savedResult(in: snapshots),
            FingerprintCache.savedResult(in: fingerprints),
        ]
        return parts(in: locations)
    }
}
