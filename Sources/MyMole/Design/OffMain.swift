import Foundation
import Observation
import Synchronization

/// One projection worker, one replaceable pending request. Earlier visible
/// results remain available while the newest input is being prepared.
@MainActor @Observable
package final class OffMain<Value: Sendable> {
    package private(set) var value: Value
    package private(set) var working = false
    /// A first result has been published. Before it, an empty `value` says
    /// nothing about the input: "No Results" must wait for it.
    package private(set) var settled = false
    // Keys stay on the main actor. Only the newest generation may publish.
    private var publishedKey: AnyHashable?
    @ObservationIgnored private var requestedKey: AnyHashable?
    package static var inline: Int { 2_000 }

    private final class Cancellation: Sendable {
        private let state = Mutex(false)
        func cancel() { state.withLock { $0 = true } }
        var stopped: Bool { state.withLock { $0 } }
    }
    private struct Request: Sendable {
        let id: UInt64
        let count: Int
        let step: Timings.Step
        let priority: TaskPriority
        let cancellation: Cancellation
        let work: @Sendable () -> Value
    }
    @ObservationIgnored private var valueWasLarge = false
    @ObservationIgnored private var generation: UInt64 = 0
    @ObservationIgnored private var pending: Request?
    @ObservationIgnored private var worker: Task<Void, Never>?
    @ObservationIgnored private var waiters: [UInt64: CheckedContinuation<Void, Never>] = [:]

    package init(_ initial: Value) { value = initial }

    package func matches(_ key: AnyHashable) -> Bool { settled && publishedKey == key }

    private func supersede() {
        generation &+= 1
        if let old = pending {
            pending = nil
            finish(old.id)
            RetiredValue(old).releaseLater()
        }
    }

    /// Drop the one cached result and prevent an older worker from refilling it.
    package func reset(to empty: Value) {
        invalidateKeepingValue()
        publish(empty, retire: false, complete: false)
    }

    /// Cancel publication but keep the last snapshot for read-only display
    /// until a replacement is ready. It no longer matches any request.
    package func invalidateKeepingValue() {
        supersede()
        requestedKey = nil
        publishedKey = nil
        settled = false
        working = false
    }

    package func update(count: Int, inlineLimit: Int? = nil, step: Timings.Step = .filter, key: AnyHashable? = nil,
                        priority: TaskPriority = .userInitiated,
                        _ work: @escaping @Sendable () -> Value) async {
        guard !Task.isCancelled else { return }
        supersede()
        let id = generation
        requestedKey = key
        if let key, matches(key) {
            working = false
            return
        }
        guard count > (inlineLimit ?? Self.inline) else {
            publish(Timings.measure(step, rows: count, work), retire: false)
            working = false
            return
        }
        let cancellation = Cancellation()
        working = true
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !cancellation.stopped else { continuation.resume(); working = false; return }
                waiters[id] = continuation
                pending = Request(id: id, count: count, step: step, priority: priority, cancellation: cancellation, work: work)
                startWorker()
            }
        } onCancel: {
            cancellation.cancel()
            Task { @MainActor [weak self] in self?.cancel(id) }
        }
    }

    private func startWorker() {
        guard worker == nil else { return }
        worker = Task { [weak self] in
            while let request = self?.takeRequest() {
                let result = await Task.detached(priority: request.priority) {
                    Timings.measure(request.step, rows: request.count, request.work)
                }.value
                guard let self else { RetiredValue(result).releaseLater(); RetiredValue(request).releaseLater(); return }
                if request.id == generation, !request.cancellation.stopped {
                    publish(result, retire: true)
                    working = false
                } else { RetiredValue(result).releaseLater() }
                finish(request.id)
                RetiredValue(request).releaseLater()
            }
            self?.worker = nil
        }
    }

    private func takeRequest() -> Request? {
        defer { pending = nil }
        return pending
    }

    private func cancel(_ id: UInt64) {
        if let old = pending, old.id == id {
            pending = nil
            RetiredValue(old).releaseLater()
        }
        if generation == id { generation &+= 1; working = false }
        finish(id)
    }

    private func finish(_ id: UInt64) { waiters.removeValue(forKey: id)?.resume() }

    private func publish(_ result: Value, retire: Bool, complete: Bool = true) {
        let previous = retire || valueWasLarge ? RetiredValue(value) : nil
        publishedKey = requestedKey
        value = result
        if settled != complete { settled = complete }
        valueWasLarge = retire
        previous?.releaseLater()
    }
}

/// Release the last references to large immutable presentations away from UI
/// callbacks. The box owns the old value before its main-actor slot is replaced.
package final class RetiredValue<Value: Sendable>: Sendable {
    private let value: Mutex<Value?>
    package init(_ value: Value) { self.value = Mutex(value) }
    @MainActor package func releaseLater() {
        DispatchQueue.main.async {
            PresentationRetirement.queue.async { self.value.withLock { $0 = nil } }
        }
    }
}

private enum PresentationRetirement {
    static let queue = DispatchQueue(label: "mymole.presentation-retirement", qos: .utility)
}
