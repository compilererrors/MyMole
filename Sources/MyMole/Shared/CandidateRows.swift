import MyMoleDesign

/// Immutable presentation of a cleanup list. A preview has no actionable items.
struct CandidateRows<Item: Sendable>: Sendable {
    var rows: [FileRow] = []
    var byPath: [String: Item] = [:]

    init() {}

    init(_ items: [Item], preview: Bool = false, row: (Item) -> FileRow?) {
        rows.reserveCapacity(items.count)
        if !preview { byPath.reserveCapacity(items.count) }
        for item in items {
            guard let display = row(item) else { continue }
            rows.append(display)
            if !preview, byPath[display.id] == nil { byPath[display.id] = item }
        }
    }
}
