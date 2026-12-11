import SwiftUI

/// A Finder-style date criterion: recent, older than, or a custom range.
/// Every list that filters by date uses this one type and control.
package struct DateFilter: Hashable, Codable {
    package enum Preset: String, CaseIterable, Identifiable, Codable {
        case any, today, week, month, year
        case olderMonth, olderHalfYear, olderYear, olderTwoYears
        case before, after, between
        package var id: String { rawValue }

        package var title: String {
            switch self {
            case .any: String(localized: "Any Time")
            case .today: String(localized: "Today")
            case .week: String(localized: "Last 7 Days")
            case .month: String(localized: "Last 30 Days")
            case .year: String(localized: "Last 12 Months")
            case .olderMonth: String(localized: "Older than 1 Month")
            case .olderHalfYear: String(localized: "Older than 6 Months")
            case .olderYear: String(localized: "Older than 1 Year")
            case .olderTwoYears: String(localized: "Older than 2 Years")
            case .before: String(localized: "Before a Date…")
            case .after: String(localized: "On or After a Date…")
            case .between: String(localized: "Between Dates…")
            }
        }

        package static let groups: [[Preset]] = [
            [.any],
            [.today, .week, .month, .year],
            [.olderMonth, .olderHalfYear, .olderYear, .olderTwoYears],
            [.before, .after, .between],
        ]
    }

    package var preset: Preset = .any
    /// The date for Before/After, and the first day for Between.
    package var start = Calendar.current.date(byAdding: .year, value: -1, to: .now) ?? .now
    /// The last day (inclusive) for Between.
    package var end = Date.now

    package init(
        preset: Preset = .any,
        start: Date = Calendar.current.date(byAdding: .year, value: -1, to: .now) ?? .now,
        end: Date = Date.now
    ) {
        self.preset = preset
        self.start = start
        self.end = end
    }

    package var isActive: Bool { preset != .any }
    package var isCustom: Bool { [.before, .after, .between].contains(preset) }

    package var summary: String {
        let first = start.formatted(date: .abbreviated, time: .omitted)
        switch preset {
        case .before: return String(localized: "Before \(first)")
        case .after: return String(localized: "On or after \(first)")
        case .between:
            let lo = min(start, end).formatted(date: .abbreviated, time: .omitted)
            let hi = max(start, end).formatted(date: .abbreviated, time: .omitted)
            return String(localized: "\(lo) – \(hi)")
        default: return preset.title
        }
    }

    package nonisolated func matches(_ date: Date) -> Bool { prepared().matches(date) }

    /// The filter's bounds worked out once, at `now`, for every row of a list.
    package nonisolated func prepared(now: Date = .now) -> Prepared {
        let cal = Calendar.current
        func ago(_ c: Calendar.Component, _ n: Int) -> Date { cal.date(byAdding: c, value: -n, to: now) ?? now }
        switch preset {
        case .any: return Prepared(from: nil, until: nil)
        case .today: return Prepared(from: cal.startOfDay(for: now), until: nil)
        case .week: return Prepared(from: ago(.day, 7), until: nil)
        case .month: return Prepared(from: ago(.day, 30), until: nil)
        case .year: return Prepared(from: ago(.year, 1), until: nil)
        case .olderMonth: return Prepared(from: nil, until: ago(.month, 1))
        case .olderHalfYear: return Prepared(from: nil, until: ago(.month, 6))
        case .olderYear: return Prepared(from: nil, until: ago(.year, 1))
        case .olderTwoYears: return Prepared(from: nil, until: ago(.year, 2))
        case .before: return Prepared(from: nil, until: cal.startOfDay(for: start))
        case .after: return Prepared(from: cal.startOfDay(for: start), until: nil)
        case .between:
            let lo = cal.startOfDay(for: min(start, end))
            let hi = cal.date(byAdding: .day, value: 1, to: cal.startOfDay(for: max(start, end))) ?? now
            return Prepared(from: lo, until: hi)
        }
    }

    /// A date filter ready to test rows: on or after `from` and before
    /// `until`, where each is given.
    package struct Prepared: Hashable, Sendable {
        package let from: Date?
        package let until: Date?

        package nonisolated func matches(_ date: Date) -> Bool {
            (from.map { date >= $0 } ?? true) && (until.map { date < $0 } ?? true)
        }
    }
}

/// The date filter as a menu, with labelled date fields below for a custom range.
package struct DateFilterControl: View {
    @Binding package var filter: DateFilter
    package var label = String(localized: "Modified")
    package var showsLabel = true

    package init(
        filter: Binding<DateFilter>,
        label: String = String(localized: "Modified"),
        showsLabel: Bool = true
    ) {
        _filter = filter
        self.label = label
        self.showsLabel = showsLabel
    }

    package var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.xs) {
            Menu {
                Picker(label, selection: $filter.preset) {
                    ForEach(Array(DateFilter.Preset.groups.enumerated()), id: \.offset) { i, group in
                        if i > 0 { Divider() }
                        ForEach(group) { Text($0.title).tag($0) }
                    }
                }
                .pickerStyle(.inline)
            } label: {
                Label(
                    showsLabel ? (filter.isActive ? "\(label): \(value)" : label) : value,
                    systemImage: "calendar")
            }
            .fixedSize()
            .accessibilityIdentifier("date.filter.preset")
            .help("Show only items by the date they last changed")
            if filter.isCustom {
                DSFlow(spacing: DS.Space.sm) {
                    DatePicker(
                        filter.preset == .between ? String(localized: "From") : String(localized: "Date"), selection: $filter.start,
                        displayedComponents: .date
                    )
                    .datePickerStyle(.field)
                    .fixedSize()
                    if filter.preset == .between {
                        DatePicker(String(localized: "To"), selection: $filter.end, displayedComponents: .date)
                            .datePickerStyle(.field)
                            .fixedSize()
                    }
                }
                .frame(width: 260, alignment: .leading)
            }
        }
    }

    private var value: String { filter.summary }
}

extension Date {
    /// Finder's list style: "Today 08:42", "Yesterday 17:03", else the date.
    package var listText: String {
        guard self > .distantPast else { return "—" }
        let cal = Calendar.current
        let time = formatted(date: .omitted, time: .shortened)
        if cal.isDateInToday(self) { return String(localized: "Today \(time)") }
        if cal.isDateInYesterday(self) { return String(localized: "Yesterday \(time)") }
        return formatted(date: .abbreviated, time: .omitted)
    }
}
