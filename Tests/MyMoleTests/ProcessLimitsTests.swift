import Darwin
import Testing

@testable import MyMole

/// The limit on open files is raised as far as allowed and never lowered.
@Suite struct ProcessLimitsTests {
    /// What macOS reports as "no limit" (`RLIM_INFINITY`).
    private let unlimited: rlim_t = (1 << 63) - 1

    @Test func theLimitOnOpenFilesIsRaisedNeverLowered() {
        // As macOS starts an app: room for 256, no upper bound of its own.
        #expect(ProcessLimits.openFiles(current: 256, most: unlimited) == 10_240)
        // A lower ceiling is respected.
        #expect(ProcessLimits.openFiles(current: 256, most: 4_096) == 4_096)
        // Already as high or higher: left alone.
        #expect(ProcessLimits.openFiles(current: 10_240, most: unlimited) == nil)
        #expect(ProcessLimits.openFiles(current: 1_048_576, most: unlimited) == nil)
        #expect(ProcessLimits.openFiles(current: 256, most: 256) == nil)
    }
}
