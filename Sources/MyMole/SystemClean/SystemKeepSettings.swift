import MyMoleDesign
import SwiftUI

extension SettingsView {
    var systemKeepSection: some View {
        DSSection("System Clean Keep List", footer: "Kept system items, and anything inside them, are never chosen or removed.") {
            keepProblem(
                read: app.systemClean.keepError, save: app.systemClean.keepSaveError,
                retry: app.systemClean.reloadKeepList, discard: app.systemClean.discardKeepChange)
            if app.systemClean.keep.paths.isEmpty {
                Text("Nothing kept yet. Right-click an item in System Clean and choose Always Keep.")
                    .foregroundStyle(.secondary)
            } else {
                ForEach(app.systemClean.keep.paths.sorted(), id: \.self) { path in
                    keptRow(path) { app.systemClean.stopKeeping([path]) }
                }
            }
        }
    }
}
