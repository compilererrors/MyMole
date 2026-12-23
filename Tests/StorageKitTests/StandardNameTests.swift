import Foundation
@testable import StorageCore
import Testing

/// Names prepared for sorting keep the Finder's order, whatever they hold.
@Suite struct StandardNameTests {
    /// The same numbers in every run, so a failure can be run again.
    private struct Numbers: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return state ^ (state >> 29)
        }
    }

    @Test func aNameIsComparedAsTheFinderDoes() {
        let parts = ["a", "A", "b", "Z", "å", "Ä", "ö", "é", "e\u{301}", "ß", "SS", "ı", "İ", "ch", "aa", "ａ", "１", "1", "01", "10", "2", "²",
                     "-", "_", " ", ".", "(", "'", "😀", "👩‍👩‍👧", "日", "ア", "ｱ", "가", "\u{200B}", "ﬁ", "Ω", "я", "\t"]
        var numbers = Numbers(state: 11)
        func name() -> String { (0..<Int.random(in: 0...6, using: &numbers)).map { _ in parts.randomElement(using: &numbers)! }.joined() }
        for _ in 0..<20_000 {
            let (a, b) = (name(), name())
            #expect(StandardName(a).compare(StandardName(b)) == a.localizedStandardCompare(b), "\(a.debugDescription) and \(b.debugDescription)")
        }
    }

    @Test func ranksFollowTheOrderAndAreSharedByEqualTexts() {
        let ranks = StandardName.ranks(["/b", "/a 10", "/a 2", "/b", ""])
        #expect(ranks == [3, 2, 1, 3, 0])
        #expect(StandardName.ranks([]) == [])
        #expect(StandardName.ranks((0..<20_000).map { "/folder \($0 &* 7_919 % 20_011)" }, stop: { true }) == nil)
    }
}
