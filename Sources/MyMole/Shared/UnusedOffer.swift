import StorageKit
import SwiftUI

/// What Choose Unused found, waiting for the user's yes before anything is ticked.
struct UnusedOffer: Equatable {
    let paths: [String]
    let bytes: Int64
    let days: Int
    /// The projects it was found in; empty in Disk Map.
    var scope: [String] = []
}

extension View {
    /// Asks before Choose Unused ticks what it found; Cancel ticks nothing.
    func unusedConfirmation(_ offer: Binding<UnusedOffer?>, accept: @escaping (UnusedOffer) -> Void) -> some View {
        let shown = offer.wrappedValue
        return actionConfirmation(
            String(localized: "Choose \(shown?.paths.count ?? 0) unused items?"),
            isPresented: Binding(get: { offer.wrappedValue != nil }, set: { if !$0 { offer.wrappedValue = nil } }),
            always: true, button: String(localized: "Choose"),
            message: String(localized: "Nothing has opened or changed them for \(UnusedChoice.daysText(shown?.days ?? 0)). Together they take \(ByteCountFormatter.string(fromByteCount: shown?.bytes ?? 0, countStyle: .file)). Anything in a Git or other working copy (except what tools rebuild), hidden items, apps and packages, and what you keep are left out. They're only ticked: look them over before you move them to the Trash.")
        ) {
            if let shown { accept(shown) }
        }
    }
}

/// Why Choose Unused offered nothing.
enum UnusedFailure: Error {
    case noAnswer, keepUnreadable

    var text: String {
        switch self {
        case .noAnswer: String(localized: "Spotlight didn't answer in time, so nothing was chosen. Try again.")
        case .keepUnreadable: String(localized: "Your keep list couldn't be read, so nothing was chosen.")
        }
    }
}
