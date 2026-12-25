import Foundation
import StorageKit
import Testing
@testable import MyMole

/// The Dashboard's one figure for what the scans found together.
struct FoundTotalTests {
    private func item(_ path: String, _ bytes: Int64) -> FoundTotal.Item { .init(path: path, bytes: bytes) }

    private func group(_ bytes: Int64, _ paths: [String]) -> FoundTotal.Copies {
        .init(spare: bytes * Int64(paths.count - 1), each: bytes, paths: paths)
    }

    @Test func separateFindsAddUp() {
        let total = FoundTotal.of([[item("/s/cache", 100)], [item("/s/a.dmg", 40)], []], copies: [group(10, ["/s/1", "/s/2", "/s/3"])])
        #expect(total == FoundTotal(bytes: 160, places: 3))
        #expect(FoundTotal.of([[], []]) == FoundTotal())
        #expect(FoundTotal.of([[item("/s/empty", 0)]]).places == 0)
    }

    @Test func aFileTwoScansFoundIsCountedOnce() {
        // The same path, and one inside a folder the other lists, in either order.
        #expect(FoundTotal.of([[item("/s/a.dmg", 40)], [item("/s/a.dmg", 40)]]) == FoundTotal(bytes: 40, places: 2))
        #expect(FoundTotal.of([[item("/s/cache", 100)], [item("/s/cache/deep/a.dmg", 40)]]).bytes == 100)
        #expect(FoundTotal.of([[item("/s/cache/deep/a.dmg", 40)], [item("/s/cache", 100)]]).bytes == 100)
        // A name that only begins the same is another folder.
        #expect(FoundTotal.of([[item("/s/cache", 100)], [item("/s/cache2/a.dmg", 40)]]).bytes == 140)
    }

    @Test func spareCopiesAnotherScanListsAreTakenOff() {
        let copies = group(40, ["/s/a.dmg", "/s/b.dmg", "/s/c.dmg"])
        #expect(FoundTotal.of([[item("/s/a.dmg", 40)]], copies: [copies]).bytes == 80)
        // Every copy is listed already: the duplicates add nothing.
        let all = ["/s/a.dmg", "/s/b.dmg", "/s/c.dmg"].map { item($0, 40) }
        #expect(FoundTotal.of([all], copies: [copies]) == FoundTotal(bytes: 120, places: 2))
        #expect(FoundTotal.of([[item("/s", 500)]], copies: [copies]).bytes == 500)
    }

    @Test func aTileSaysInWordsWhenNothingWasFound() {
        #expect(DashboardView.moduleValue(.clean, scanned: false, bytes: 0, count: 0).text == "—")
        #expect(DashboardView.moduleValue(.clean, scanned: true, bytes: 0, count: 0) == (String(localized: "Nothing found"), true))
        #expect(DashboardView.moduleValue(.clean, scanned: true, bytes: 5_000_000, count: 0) == (ByteSize.format(5_000_000), false))
        #expect(DashboardView.moduleValue(.optimize, scanned: true, bytes: 0, count: 0).text == String(localized: "Nothing to do"))
        // Uninstall's scan lists apps and measures no bytes to free.
        #expect(DashboardView.moduleValue(.uninstall, scanned: true, bytes: 0, count: 12) == (String(localized: "\(12) apps"), false))
    }
}
