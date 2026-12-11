import MyMoleDesign
import SwiftUI

extension SettingsView {
    var keepSection: some View {
        DSSection("Deep Clean Keep List", footer: "Kept items, and anything inside them, are never offered or moved.") {
            keepProblem(
                read: app.deepClean.keepError, save: app.deepClean.keepSaveError,
                retry: app.deepClean.reloadKeepList, discard: app.deepClean.discardKeepChange)
            if app.deepClean.keep.paths.isEmpty {
                Text("Nothing kept yet. Right-click an item in Deep Clean and choose Always Keep.")
                    .foregroundStyle(.secondary)
            } else {
                ForEach(app.deepClean.keep.paths.sorted(), id: \.self) { path in
                    keptRow(path) { app.deepClean.stopKeeping([path]) }
                }
            }
        }
    }
}
