import Testing

@testable import StorageCore

@Suite struct DateAddedTests {
    @Test func aDiskTimeBecomesNanoseconds() {
        #expect(DateAdded.nanoseconds(seconds: 978_307_200, nanoseconds: 7) == 978_307_200_000_000_007)
        #expect(DateAdded.nanoseconds(seconds: -1, nanoseconds: 999_999_999) == -1)
        #expect(DateAdded.nanoseconds(seconds: 0, nanoseconds: 0) == 0)
    }

    /// Past the year 2262, or damaged, a time reads as no time.
    @Test func aTimeNanosecondsCannotHoldIsNone() {
        #expect(DateAdded.nanoseconds(seconds: 9_223_372_037, nanoseconds: 0) == nil)
        #expect(DateAdded.nanoseconds(seconds: 9_223_372_036, nanoseconds: 854_775_808) == nil)
        #expect(DateAdded.nanoseconds(seconds: 9_223_372_036, nanoseconds: 854_775_807) == .max)
        #expect(DateAdded.nanoseconds(seconds: .min, nanoseconds: 0) == nil)
        #expect(DateAdded.nanoseconds(seconds: 0, nanoseconds: 1_000_000_000) == nil)
        #expect(DateAdded.nanoseconds(seconds: 0, nanoseconds: -1) == nil)
    }
}
