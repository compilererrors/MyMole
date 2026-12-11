import StorageCore
import Foundation

extension ProjectRules {
    /// Splits outside items into what stays offered and what the user kept.
    func applied(toOutside items: [FootprintItem], home: String) -> [FootprintItem] {
        var out: [FootprintItem] = []
        var kept: [FootprintEntry] = []
        for var item in items {
            let (k, rest) = (item.entries.filter { keeps($0.path) }, item.entries.filter { !keeps($0.path) })
            kept += k
            item.entries = rest
            if !rest.isEmpty { out.append(item) }
        }
        if !kept.isEmpty {
            out.append(
                FootprintItem(
                    id: "outside:kept", category: .kept, title: String(localized: "Kept by you"), location: home,
                    attribution: .user, entries: kept))
        }
        return out
    }
}
