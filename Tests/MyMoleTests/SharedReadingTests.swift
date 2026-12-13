import Foundation
import StorageKit
import Synchronization
import Testing

@testable import MyMole

@MainActor
@Suite struct SharedReadingTests {
    @Test func openingDashboardJoinsFirstSampleAndRespectsFreshness() async {
        let reads = Atomic<Int>(0)
        // Host layout in another test can occupy the main actor for longer
        // than the cache lifetime. Advance sample time independently.
        let clock = Mutex(Date(timeIntervalSince1970: 1_000))
        let shared = SharedReading<Int>(now: { clock.withLock { $0 } }) {
            #expect(!Thread.isMainThread)
            return reads.add(1, ordering: .relaxed).newValue
        }
        shared.prepareFirstReading()
        shared.prepareFirstReading()
        #expect(await shared.value(maxAge: 1) == 1)
        clock.withLock { $0 += 0.75 }
        shared.prepareFirstReading()
        #expect(await shared.value(maxAge: 1) == 1)
        clock.withLock { $0 += 0.25 }
        #expect(await shared.value(maxAge: 1) == 2)
        #expect(await shared.value(maxAge: 0) == 3)
        #expect(shared.count == 3)
    }

    @Test func historyKeepsLastReadAndCoalescesRefreshesAfterUndo() async throws {
        let reads = Mutex(0)
        let gate = DispatchSemaphore(value: 0)
        let row = CleanupRecord(source: "Test", items: 1, bytes: 42, failed: 0)
        let history = CleanupHistory {
            let count = reads.withLock { $0 += 1; return $0 }
            if count == 2 { _ = gate.wait(timeout: .now() + 5); return [] }
            var result = row
            if count > 2 { result.restored = 1; result.restoredBytes = 42 }
            return [result]
        }
        #expect(history.records == nil)
        await history.refresh()
        let stale = Task { await history.refresh() }
        for _ in 0..<200 where reads.withLock({ $0 }) < 2 { try await Task.sleep(for: .milliseconds(5)) }
        #expect(history.records == [row])
        var started = 0
        let refreshes = (0..<10).map { _ in Task { started += 1; await history.refresh() } }
        while started < refreshes.count { await Task.yield() }
        gate.signal()
        await stale.value
        for refresh in refreshes { await refresh.value }
        #expect(reads.withLock { $0 } == 3)
        #expect(history.records?.first?.undone == true)
    }

    @Test func requestsAtOnceShareOneReading() async {
        let reads = Atomic<Int>(0)
        let shared = SharedReading<Int> {
            Thread.sleep(forTimeInterval: 0.05)
            return reads.add(1, ordering: .relaxed).newValue
        }
        async let a = shared.value(maxAge: 0)
        async let b = shared.value(maxAge: 0)
        async let c = shared.value(maxAge: 0)
        let values = await [a, b, c]
        #expect(Set(values) == [1] && shared.count == 1)
    }

    @Test func aRecentReadingIsUsedAndAnOlderOneIsTakenAgain() async {
        let reads = Atomic<Int>(0)
        let clock = Mutex(Date(timeIntervalSince1970: 1_000))
        let shared = SharedReading<Int>(now: { clock.withLock { $0 } }) { reads.add(1, ordering: .relaxed).newValue }
        #expect(await shared.value(maxAge: 1) == 1)
        clock.withLock { $0 += 0.5 }
        #expect(await shared.value(maxAge: 1) == 1)
        clock.withLock { $0 += 1 }
        #expect(await shared.value(maxAge: 1) == 2)
        // Asked for now, it's always read.
        #expect(await shared.value(maxAge: 0) == 3)
    }
}
