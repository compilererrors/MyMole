import Dispatch
import Foundation
import StorageKit

/// Whether MyMole gives memory back when macOS runs short, in Settings →
/// Performance. Until the user chooses, it follows Large results: on at the
/// steps that keep little in memory (Gentle to Fast), off at Maximum, the
/// default, and at Hyperspeed, which keeps everything in memory.
enum MemoryRelief {
    static let defaultsKey = "performance.memoryRelief"

    static func isOn(in defaults: UserDefaults = .standard) -> Bool {
        (defaults.object(forKey: defaultsKey) as? Bool) ?? byDefault(ResultSize.current(in: defaults))
    }

    static func byDefault(_ size: ResultSize) -> Bool { size <= .fast }

    /// What the user chose for `size`: a choice equal to what the step gives
    /// is no choice, so relief follows the step again.
    static func saved(_ on: Bool, for size: ResultSize) -> Bool? {
        on == byDefault(size) ? nil : on
    }
}

/// Tells the app when macOS runs short of memory; what's let go then is
/// up to `MemoryRelief`.
@MainActor
final class MemoryPressureWatch {
    enum Level { case warning, critical }

    private let source: DispatchSourceMemoryPressure

    init(_ handle: @escaping @MainActor (Level) -> Void) {
        source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        source.setEventHandler { [source] in
            let level: Level = source.data.contains(.critical) ? .critical : .warning
            MainActor.assumeIsolated { handle(level) }
        }
        source.resume()
    }

    deinit { source.cancel() }
}

extension AppModel {
    /// What MyMole lets go of when macOS asks for memory. A warning stops
    /// scans started ahead of need and empties caches that fill again on
    /// demand. Critical pressure also lets go of a finished disk map that
    /// isn't on screen. Nothing the user is looking at, has chosen, is
    /// moving or can still undo is touched.
    func relieveMemory(_ level: MemoryPressureWatch.Level) {
        guard MemoryRelief.isOn() else { return }
        if pane != .uninstall { apps.projected.reset(to: AppPresentation()) }
        if pane != .clean { deepClean.filtered.reset(to: .init()) }
        if pane != .systemClean { systemClean.filtered.reset(to: .init()) }
        if pane != .installer { installers.filtered.reset(to: .init()) }
        if pane != .duplicates {
            duplicates.filtered.reset(to: .init())
            similar.filtered.reset(to: .init())
        }
        MemoryRelief.relieve(level, enabled: true, storage: storage, projects: projects,
                             diskMapOnScreen: pane == .diskMap)
    }
}

extension MemoryRelief {
    /// Lets go of what `AppModel.relieveMemory` describes, only when the
    /// setting is on; off, a pressure event changes nothing.
    @MainActor static func relieve(_ level: MemoryPressureWatch.Level, enabled: Bool, storage: StorageModel,
                                   projects: ProjectsModel, diskMapOnScreen: Bool) {
        guard enabled else { return }
        storage.relieveMemory(critical: level == .critical, onScreen: diskMapOnScreen)
        projects.relieveMemory()
        AppIcons.release()
        ChartLayouts.removeAll()
    }
}
