import MyMoleDesign
import Foundation
import Testing

@testable import MyMole

@Suite struct DateFilterTests {
    private let cal = Calendar.current
    private func day(_ y: Int, _ m: Int, _ d: Int, _ h: Int = 12) -> Date {
        cal.date(from: DateComponents(year: y, month: m, day: d, hour: h))!
    }

    @Test func anyTimeMatchesEverything() {
        #expect(DateFilter().matches(.distantPast))
        #expect(DateFilter().matches(.now))
    }

    @Test func customDatesAreVisibleAndSavedFiltersWithDifferentDatesKeepDifferentNames() {
        let date = day(2026, 3, 10)
        let first = DateFilter(preset: .before, start: date)
        let second = DateFilter(preset: .before, start: day(2026, 4, 12))
        #expect(first.summary.contains(date.formatted(date: .abbreviated, time: .omitted)))
        #expect(SavedFilter.name(for: BrowseFilter(date: first)) != SavedFilter.name(for: BrowseFilter(date: second)))
        #expect(DateFilter(preset: .between, start: date, end: second.start).summary
            == DateFilter(preset: .between, start: second.start, end: date).summary)
        var filter = BrowseFilter(query: "notes", date: first, wholeScan: true)
        #expect(filter.criteriaCount == 2)
        filter.clearCriteria()
        #expect(!filter.isActive && filter.criteriaCount == 0 && filter.wholeScan)
    }

    @Test func beforeAndAfterSplitAtStartOfDay() {
        var f = DateFilter(preset: .before, start: day(2026, 3, 10))
        #expect(f.matches(day(2026, 3, 9, 23)))
        #expect(!f.matches(day(2026, 3, 10, 0)))
        f.preset = .after
        #expect(f.matches(day(2026, 3, 10, 0)))
        #expect(!f.matches(day(2026, 3, 9, 23)))
    }

    @Test func betweenIncludesBothDaysInEitherOrder() {
        let f = DateFilter(preset: .between, start: day(2026, 3, 20), end: day(2026, 3, 10))
        #expect(f.matches(day(2026, 3, 10, 0)))
        #expect(f.matches(day(2026, 3, 20, 23)))
        #expect(!f.matches(day(2026, 3, 21, 0)))
        #expect(!f.matches(day(2026, 3, 9, 23)))
    }

    @Test func olderThanAndRecentPresets() {
        let old = cal.date(byAdding: .month, value: -8, to: .now)!
        #expect(DateFilter(preset: .olderHalfYear).matches(old))
        #expect(!DateFilter(preset: .olderYear).matches(old))
        #expect(!DateFilter(preset: .month).matches(old))
        #expect(DateFilter(preset: .today).matches(.now))
        // A folder with nothing in it (no date) only counts as old.
        #expect(DateFilter(preset: .olderTwoYears).matches(.distantPast))
        #expect(!DateFilter(preset: .week).matches(.distantPast))
    }
}

/// The prepared filter a list tests each row with answers as `matches`
/// does, at its boundaries and around them.
@Suite struct DateFilterPreparedTests {
    private let cal = Calendar.current

    private func filters() -> [DateFilter] {
        let start = cal.date(from: DateComponents(year: 2026, month: 3, day: 20, hour: 15))!
        let end = cal.date(from: DateComponents(year: 2026, month: 3, day: 10, hour: 9))!
        return DateFilter.Preset.allCases.map { DateFilter(preset: $0, start: start, end: end) }
    }

    @Test func everyPresetAnswersAsMatchesAroundEachBoundary() {
        for filter in filters() {
            let prepared = filter.prepared()
            let bounds = [prepared.from, prepared.until].compactMap { $0 }
            #expect(bounds.isEmpty == (filter.preset == .any))
            // A second or more from a boundary: `matches` reads the clock again, so it may have moved a little.
            for bound in bounds {
                for offset: TimeInterval in [-86_400 * 400, -86_400, -1, 1, 86_400, 86_400 * 400] {
                    let date = bound.addingTimeInterval(offset)
                    #expect(prepared.matches(date) == filter.matches(date), "\(filter.preset) at \(offset) s from \(bound)")
                }
            }
            #expect(prepared.matches(.distantPast) == filter.matches(.distantPast))
            #expect(prepared.matches(.distantFuture) == filter.matches(.distantFuture))
        }
    }

    @Test func aBoundaryIsInclusiveFromAndExclusiveUntil() {
        let now = Date.now
        for filter in filters() {
            let prepared = filter.prepared(now: now)
            if let from = prepared.from {
                #expect(prepared.matches(from) && !prepared.matches(from.addingTimeInterval(-0.001)), "\(filter.preset)")
            }
            if let until = prepared.until {
                #expect(!prepared.matches(until) && prepared.matches(until.addingTimeInterval(-0.001)), "\(filter.preset)")
            }
        }
    }

    /// A chosen date doesn't move with the clock, so there both agree exactly at the boundary too.
    @Test func chosenDatesAgreeExactlyAtTheirBoundaries() {
        for filter in filters() where filter.isCustom {
            let prepared = filter.prepared()
            for bound in [prepared.from, prepared.until].compactMap({ $0 }) {
                for offset: TimeInterval in [-0.001, 0, 0.001] {
                    let date = bound.addingTimeInterval(offset)
                    #expect(prepared.matches(date) == filter.matches(date), "\(filter.preset) at \(offset) s")
                }
            }
        }
    }

    @Test func theBoundsAreWorkedOutFromTheMomentGiven() {
        let now = cal.date(from: DateComponents(year: 2026, month: 6, day: 15, hour: 10))!
        #expect(DateFilter(preset: .today).prepared(now: now).from == cal.startOfDay(for: now))
        #expect(DateFilter(preset: .week).prepared(now: now).from == cal.date(byAdding: .day, value: -7, to: now))
        #expect(DateFilter(preset: .olderHalfYear).prepared(now: now).until == cal.date(byAdding: .month, value: -6, to: now))
        #expect(DateFilter(preset: .olderTwoYears).prepared(now: now).until == cal.date(byAdding: .year, value: -2, to: now))
    }
}
