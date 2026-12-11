import Foundation
import StorageKit

/// One reading shared by every place that asks for it: a request while a
/// reading runs waits for that one, and one within `maxAge` of the last
/// reading gets it, so the readings don't multiply with the views showing
/// them.
@MainActor
final class SharedReading<Value: Sendable> {
    private(set) var last: (value: Value, at: Date)?
    private var running: Task<Value, Never>?
    /// Readings taken.
    private(set) var count = 0
    private let read: @Sendable () -> Value
    private let now: () -> Date

    init(now: @escaping () -> Date = { Date() }, read: @escaping @Sendable () -> Value) {
        self.read = read
        self.now = now
    }

    @discardableResult func value(maxAge: TimeInterval) async -> Value {
        if let running { return await running.value }
        if let last {
            let age = now().timeIntervalSince(last.at)
            if age >= 0, age < maxAge { return last.value }
        }
        let read = read
        let job = Task(priority: .utility) { [self] in
            let value = await ScanBudget.onOwnThread(read)
            last = (value, now())
            count += 1
            running = nil
            return value
        }
        running = job
        return await job.value
    }
}
