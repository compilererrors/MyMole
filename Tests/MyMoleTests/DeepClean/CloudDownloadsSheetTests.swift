import Foundation
import StorageKit
import Testing

@testable import MyMole

/// Choosing iCloud downloads many at a time: the same as one at a time.
@MainActor @Suite struct CloudDownloadsSheetTests {
    private func item(_ name: String, uploaded: Bool = true) -> CloudDownloads.Item {
        CloudDownloads.Item(path: "/Users/synthetic/Library/Mobile Documents/com~apple~CloudDocs/" + name, bytes: 2_000_000, lastOpened: nil, uploaded: uploaded)
    }

    @Test func tickingManyRowsChoosesOnlyWhatIsUploadedInFull() {
        let items = [item("a.mov"), item("b.mov", uploaded: false), item("c.mov"), item("d.mov")]
        let paths = items.map(\.path)
        let all = CloudDownloadsSheet.marks([], setting: paths, to: true, in: items)
        #expect(all == [paths[0], paths[2], paths[3]])
        // A row that is no longer listed isn't chosen either.
        #expect(CloudDownloadsSheet.marks([], setting: [paths[0], "/elsewhere/x.mov"], to: true, in: items) == [paths[0]])
        // Unticking takes only the rows named, and leaves the others chosen.
        #expect(CloudDownloadsSheet.marks(all, setting: [paths[2], paths[1]], to: false, in: items) == [paths[0], paths[3]])
        #expect(CloudDownloadsSheet.marks(all, setting: [], to: true, in: items) == all)
    }
}
