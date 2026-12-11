import MyMoleDesign
import StorageKit
import SwiftUI

/// The folders the Disk Map doesn't scan.
struct DiskMapSkipsSection: View {
    @State private var paths = DiskMapSkips.paths()

    var body: some View {
        DSSection("Disk Map", footer: "A folder left out isn't read or counted, and isn't compared in Changes, so it never looks deleted. It's apart from Keep, which only stops moves, and from Browse's filter, which only hides rows.") {
            if paths.isEmpty {
                Text("Every folder is scanned. To leave one out, choose Don't Scan This Folder from its menu in Browse.")
                    .foregroundStyle(.secondary)
            } else {
                ForEach(paths, id: \.self) { p in
                    HStack {
                        DSPath(p, .mono)
                        Spacer()
                        Button("Scan Again") {
                            DiskMapSkips.remove(p)
                            paths = DiskMapSkips.paths()
                        }
                        .help("Include this folder in the next scan")
                    }
                }
            }
        }
    }
}

