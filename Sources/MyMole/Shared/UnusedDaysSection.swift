import MyMoleDesign
import StorageKit
import SwiftUI

/// How long nothing may change or open an item before Choose Unused picks it.
struct UnusedDaysSection: View {
    @AppStorage(UnusedChoice.daysKey) private var days = UnusedChoice.daysStandard

    var body: some View {
        let shown = UnusedChoice.days(saved: days)
        DSSection("Choose Unused", footer: "Choose Unused in Disk Map and Projects ticks what nothing has opened or changed for this long. Opening counts where Spotlight indexes the files. Kept items are left out, and nothing moves until you review and confirm.", rows: false) {
            DSFormGrid {
                DSFormRow("Unused for") {
                    Stepper {
                        Text(UnusedChoice.daysText(shown)).monospacedDigit()
                    } onIncrement: {
                        days = UnusedChoice.step(shown, up: true)
                    } onDecrement: {
                        days = UnusedChoice.step(shown, up: false)
                    }
                    .accessibilityIdentifier("settings.unused-days")
                    .fixedSize()
                }
            }
        }
    }
}

