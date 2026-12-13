import MyMoleDesign
import StorageKit
import SwiftUI

/// Scan speed as a form row: the slider on the control line, the level,
/// Reset and what the level does under it.
struct ScanSpeedControl: View {
    @Binding var performance: Int
    private var level: PerformanceLevel { PerformanceLevel(saved: performance) }
    /// Low Power Mode or heat holds scans at Balanced; read again when either changes.
    @State private var strained = PerformanceLevel.isStrained()

    var body: some View {
        DSFormRow("Scan speed") {
            Slider(value: Binding(get: { Double(level.rawValue) }, set: { performance = Int($0.rounded()) }),
                   in: 1...Double(PerformanceLevel.allCases.count), step: 1) {
                Text("Scan speed")
            } minimumValueLabel: {
                Image(systemName: "tortoise").help("Gentle")
            } maximumValueLabel: {
                Image(systemName: "hare").help("Hyperspeed: no limits")
            }
            .labelsHidden()
            .frame(maxWidth: 360)
            .accessibilityIdentifier("settings.scan-speed")
            .accessibilityValue("\(level.title), level \(level.rawValue) of \(PerformanceLevel.allCases.count)")
        } help: {
            VStack(alignment: .leading, spacing: DS.Space.xxs) {
                HStack(spacing: 6) {
                    Text("\(level.title) · level \(level.rawValue) of \(PerformanceLevel.allCases.count)")
                        .fontWeight(.medium).foregroundStyle(.primary)
                    if level == .standard {
                        Text("Default")
                    } else {
                        Button("Reset") { performance = PerformanceLevel.standard.rawValue }
                            .buttonStyle(.link)
                            .accessibilityIdentifier("settings.scan-speed.reset")
                    }
                }
                Text(level.detail)
                Text(PerformanceSummary.scans(level))
                if strained, level.isHeldWhenStrained {
                    Text("Held at Balanced while this Mac is in Low Power Mode or running hot.")
                        .accessibilityIdentifier("settings.scan-speed.held")
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange).receive(on: RunLoop.main)) { _ in
            strained = PerformanceLevel.isStrained()
        }
        .onReceive(NotificationCenter.default.publisher(for: ProcessInfo.thermalStateDidChangeNotification).receive(on: RunLoop.main)) { _ in
            strained = PerformanceLevel.isStrained()
        }
    }
}

/// Changing an individual control leaves the preset automatically. No
/// separate mode flag can disagree with the values used by the workers.
struct MaximumPerformanceControl: View {
    @AppStorage(PerformanceLevel.defaultsKey) private var scan = PerformanceLevel.standard.rawValue
    @AppStorage(ResultSize.defaultsKey) private var results = ResultSize.byDefault.rawValue
    @AppStorage(Responsiveness.defaultsKey) private var responsiveness = Responsiveness.byDefault.rawValue
    @AppStorage(PerformancePreset.preparationKey) private var prepare = true
    @AppStorage(PerformancePreset.returnKey) private var previous: Data?

    private var current: PerformancePreset {
        PerformancePreset(scan: scan, results: results, responsiveness: responsiveness, prepare: prepare)
    }

    var body: some View {
        DSFormRow(nil, checkbox: true) {
            Toggle("Maximum performance", isOn: Binding(get: { current == .maximum }, set: { setMaximum($0) }))
                .accessibilityIdentifier("settings.maximum-performance")
        } help: {
            Text("Sets all three controls to Maximum and prepares Deep Clean. Turn off to restore your choices, or use Balanced the first time.")
            if current == .maximum, PerformancePreset.restore(previous).hasUnlimitedLevel {
                Text("Turning this off restores a Hyperspeed setting with no limits.")
            }
        }
        .onChange(of: current == .maximum) { _, active in
            if !active { previous = nil }
        }
    }

    private func setMaximum(_ enabled: Bool) {
        guard enabled != (current == .maximum) else { return }
        let next: PerformancePreset
        if enabled {
            guard let saved = try? JSONEncoder().encode(current) else { return }
            previous = saved
            next = .maximum
        } else {
            next = .restore(previous)
            previous = nil
        }
        scan = next.scan
        results = next.results
        responsiveness = next.responsiveness
        prepare = next.prepare
        Responsiveness.apply(Responsiveness(rawValue: next.responsiveness) ?? .byDefault)
    }
}

struct ListPreparationControl: View {
    @AppStorage(PerformancePreset.preparationKey) private var prepare = true

    var body: some View {
        DSFormRow("Dashboard", checkbox: true, help: "Uses existing results without starting a scan. Pauses at Gentle and in Low Power Mode.") {
            Toggle("Prepare Deep Clean in advance", isOn: $prepare)
                .accessibilityIdentifier("settings.prepare-deep-clean")
        }
    }
}
