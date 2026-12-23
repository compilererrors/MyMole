import Foundation

/// A name in the form macOS compares: `localizedStandardCompare`, the
/// Finder's order, reads UTF-16, and a Swift string is converted again in
/// every comparison. Converted once, sorting mixed names takes half the time.
/// It's the same system method, so the order is the same in every language;
/// CFStringCompare with the options documented for it isn't quite.
///
/// Sorting names on several threads gains nothing: the system's comparison
/// takes a lock, and six threads compare no more names a second than one.
package struct StandardName {
    private let text: NSString

    package init(_ name: String) {
        let units = Array(name.utf16)
        text = CFStringCreateWithCharacters(nil, units, units.count) as NSString
    }

    package func compare(_ other: StandardName) -> ComparisonResult {
        text.localizedStandardCompare(other.text as String)
    }

    /// Each text's place among the different ones, equal for texts macOS
    /// orders the same. Rows share few folders, so each folder is compared
    /// once with others rather than for every pair of rows. Nil once `stop`
    /// says so.
    package static func ranks(_ texts: [String], stop: () -> Bool = { false }) -> [Int]? {
        var known: [String: Int] = [:]
        var different: [StandardName] = []
        let which = texts.map { text in
            if let at = known[text] { return at }
            known[text] = different.count
            different.append(StandardName(text))
            return different.count - 1
        }
        var order = Array(different.indices)
        guard (try? order.sortStopping(stop) { different[$0].compare(different[$1]) == .orderedAscending }) != nil else { return nil }
        var rank = Array(repeating: 0, count: different.count)
        for i in order.indices.dropFirst() {
            let (last, this) = (order[i - 1], order[i])
            rank[this] = rank[last] + (different[last].compare(different[this]) == .orderedSame ? 0 : 1)
        }
        return which.map { rank[$0] }
    }
}

extension Array {
    /// A sort that asks now and then whether to go on, and throws when not.
    package mutating func sortStopping(_ stop: () -> Bool, by before: (Element, Element) -> Bool) throws(CancellationError) {
        var comparisons = 0
        do {
            try sort { a, b in
                comparisons &+= 1
                if comparisons.isMultiple(of: 4_096), stop() { throw CancellationError() }
                return before(a, b)
            }
        } catch { throw CancellationError() }
    }
}
