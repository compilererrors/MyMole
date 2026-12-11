import MyMoleDesign
import AppKit
import SwiftUI

/// report about slowness can include. Nothing is sent anywhere.
struct TimingsSection: View {
    @AppStorage(Timings.key) private var keeping = false
    @State private var summary: [Timings.Summary] = []

    var body: some View {
        DSSection("Timings", rows: false) {
            DSFormGrid {
                DSFormRow("Interface", checkbox: true, help: "How long lists, table menus, app listings and Disk Map scans take, including the first content. Kept in memory until you quit; no file names or paths.") {
                    Toggle("Keep timings of the interface", isOn: $keeping)
                }
                if keeping {
                    DSFormRow("Measured") {
                        if summary.isEmpty {
                            Text("Nothing measured yet.").foregroundStyle(.secondary)
                        } else {
                            VStack(alignment: .leading, spacing: DS.Space.xs) {
                                ForEach(summary, id: \.step) { s in
                                    LabeledContent(s.step.title) {
                                        Text("median \(Self.ms(s.median)) · p95 \(Self.ms(s.p95)) · longest \(Self.ms(s.longest)) · \(s.count)×")
                                            .monospacedDigit()
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                    }
                    DSFormRow(nil) {
                        HStack {
                            Button("Copy Timings") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(Timings.text(), forType: .string)
                            }
                            .disabled(summary.isEmpty)
                            Button("Clear") {
                                Timings.clear()
                                summary = []
                            }
                            .disabled(summary.isEmpty)
                        }
                    }
                }
            }
        }
        .task(id: keeping) {
            while keeping, !Task.isCancelled {
                summary = Timings.summary()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    private static func ms(_ seconds: Double) -> String {
        (seconds * 1_000).formatted(.number.precision(.fractionLength(seconds < 0.01 ? 1 : 0))) + " ms"
    }
}

