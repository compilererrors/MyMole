import Darwin
import Foundation
import Synchronization

/// What a destructive job does to its items.
public enum TrashAction: String, Sendable {
    /// To the Trash; Undo or Finder's Put Back brings it back.
    case moveToTrash
    /// Back from the Trash to where it was.
    case putBack
    /// Gone for good, as the privileged tool removes system items.
    case deleteForGood

    public var isReversible: Bool { self != .deleteForGood }
}

/// One step of a destructive job, as approved and as carried out: the paths
/// that were handed over, each with the identity of the item and of the
/// folder holding it at that moment, the version of the rules it was
/// checked under, and what became of each. What a pane reports after a run
/// is read from this plan, so it says what was really done.
public struct TrashPlan: Sendable, Identifiable {
    /// Raised when the checks a plan relies on change meaning, so a plan
    /// made under other rules is never carried out.
    public static let policyVersion = 2

    public struct Item: Sendable, Equatable {
        public enum Status: Sendable, Equatable {
            case waiting
            /// Done; for a move, where the item went.
            case done(URL?)
            /// The checks kept it, before or during the run.
            case refused(String)
            case failed(String)
            /// The job was stopped before this item's turn.
            case cancelled
        }

        public let path: String
        let identity: Trasher.Identity?
        let parent: Trasher.Identity?
        public internal(set) var status: Status
        /// Locked in Finder, and unlocked to move: Undo locks it again.
        var unlocked = false
        /// Finder's Date Added before the move, which Undo puts back.
        var added: Int64?
        var movedIdentity: Trasher.Identity?
    }

    public let id: UUID
    /// The job this step belongs to.
    public let job: UUID
    public let action: TrashAction
    public let policyVersion: Int
    public internal(set) var items: [Item]
    /// Items in the order they reached their status, so a report lists the
    /// refusals of the check first and then the run as it went.
    var order: [Int] = []

    init(job: UUID, action: TrashAction, paths: [String], policyVersion: Int = TrashPlan.policyVersion) {
        id = UUID()
        self.job = job
        self.action = action
        self.policyVersion = policyVersion
        items = paths.map { Item(path: $0, identity: nil, parent: nil, status: .waiting) }
    }

    mutating func set(_ i: Int, _ status: Item.Status) {
        guard items[i].status == .waiting else { return }
        items[i].status = status
        order.append(i)
    }

    public var isFinished: Bool { !items.contains { $0.status == .waiting } }
    public var waiting: [String] { items.filter { $0.status == .waiting }.map(\.path) }

    /// Reason given for an item stopped before its turn.
    public static let stoppedReason = String(localized: "Stopped before it was moved.")

    /// The plan as the flows have always read a move: what went where, and
    /// why each of the others stayed.
    public var outcome: TrashOutcome {
        var moved: [TrashRecord] = []
        var failed: [(path: String, reason: String)] = []
        for i in order {
            let item = items[i]
            switch item.status {
            case .done(let to):
                if let to {
                    moved.append(TrashRecord(original: URL(fileURLWithPath: item.path), trashed: to,
                                             locked: item.unlocked ? true : nil, added: item.added,
                                             trashedIdentity: item.movedIdentity))
                }
            case .refused(let why), .failed(let why): failed.append((item.path, why))
            case .cancelled: failed.append((item.path, Self.stoppedReason))
            case .waiting: break
            }
        }
        return TrashOutcome(moved: moved, failed: failed)
    }
}

extension Trasher {
    /// The plan for moving `paths`: each cleared through the gate, and the
    /// identity of each item allowed and of its folder taken now, so the run
    /// can tell when either was swapped since.
    static func plan(_ paths: [String], through gate: TrashGate, job: UUID = UUID(), policyVersion: Int = TrashPlan.policyVersion) -> TrashPlan {
        var plan = TrashPlan(job: job, action: .moveToTrash, paths: paths, policyVersion: policyVersion)
        let (allowed, refused) = clear(paths, through: gate)
        let refusedWhy = Dictionary(refused.map { ($0.path, $0.reason.text) }, uniquingKeysWith: { a, _ in a })
        let allowedSet = Set(allowed)
        for i in plan.items.indices {
            let path = plan.items[i].path
            if let why = refusedWhy[path], !allowedSet.contains(path) {
                plan.set(i, .refused(why))
            } else {
                plan.items[i] = TrashPlan.Item(
                    path: path, identity: identity(of: path),
                    parent: identity(of: (path as NSString).deletingLastPathComponent), status: .waiting)
            }
        }
        return plan
    }

    /// Carries out a move plan. Each item is checked again right before it
    /// moves: still the same file in the same folder as when the plan was
    /// made, still meeting the flow's rule, and not kept by the protections,
    /// which are read again as the run goes on. Protections that stop
    /// reading stop the rest, and so does `stop`, checked before each item.
    /// `progress` counts each item as it's settled, whatever became of it;
    /// items a stop leaves alone aren't counted.
    static func run(_ plan: inout TrashPlan, through gate: TrashGate, backend: TrashBackend, stop: () -> Bool = { false },
                    progress: TrashProgress? = nil) {
        guard plan.action == .moveToTrash else { return }
        guard plan.policyVersion == TrashPlan.policyVersion else {
            for i in plan.items.indices { plan.set(i, .refused(String(localized: "Checked under other rules; check again."))) }
            progress?.add(plan.items.count)
            return
        }
        var keeps: @Sendable (String) -> Bool
        do {
            keeps = resolving(try gate.protections())
        } catch {
            for i in plan.items.indices { plan.set(i, .refused(Refusal.protectionsUnreadable.text)) }
            progress?.add(plan.items.count)
            return
        }
        // Refused while the plan was made: settled already.
        if let progress { progress.add(plan.items.count { $0.status != .waiting }) }
        var readAt = Date()
        for i in plan.items.indices where plan.items[i].status == .waiting {
            defer { if let progress, plan.items[i].status != .cancelled { progress.add(1) } }
            if stop() {
                for j in plan.items.indices[i...] { plan.set(j, .cancelled) }
                return
            }
            if Date().timeIntervalSince(readAt) > refreshProtections {
                do {
                    keeps = resolving(try gate.protections())
                    readAt = Date()
                } catch {
                    // The item at `i` is counted as the loop leaves it; the later ones still waiting are counted here.
                    if let progress { progress.add(plan.items.indices[(i + 1)...].count { plan.items[$0].status == .waiting }) }
                    for j in plan.items.indices[i...] { plan.set(j, .refused(String(localized: "Your protections couldn't be read, so it wasn't moved."))) }
                    return
                }
            }
            let item = plan.items[i]
            if item.identity == nil || identity(of: item.path) != item.identity
                || identity(of: (item.path as NSString).deletingLastPathComponent) != item.parent {
                plan.set(i, .refused(Trasher.Refusal.changed.text))
            } else if keeps(item.path) {
                plan.set(i, .refused(Trasher.Refusal.kept.text))
            } else if !gate.still(item.path) {
                plan.set(i, .refused(Trasher.Refusal.changed.text))
            } else if isProtectedResolved(item.path) {
                plan.set(i, .refused(Trasher.Refusal.protectedLocation.text))
            } else {
                let locked = Locks.isLocked(item.path)
                plan.items[i].added = DateAdded.read(item.path)
                let r = backend.moveOne(item.path)
                if let to = r.trashed {
                    if locked, !Locks.isLocked(to.path) { plan.items[i].unlocked = true }
                    // Some filesystems give the entry a new number at its new name.
                    plan.items[i].movedIdentity = identity(of: to.path) ?? item.identity
                }
                plan.set(i, r.trashed.map { .done($0) } ?? .failed(r.error ?? Trasher.notMoved))
            }
        }
    }
}

/// How many items a move has settled, moved or left, readable from any
/// thread while it runs. One counter can follow several steps of a job.
public final class TrashProgress: Sendable {
    private let settled = Atomic<Int>(0)

    public init() {}

    public var done: Int { settled.load(ordering: .relaxed) }

    /// Counts items settled outside a move, such as ones refused before it.
    public func add(_ count: Int) {
        guard count > 0 else { return }
        settled.add(count, ordering: .relaxed)
    }
}

/// One destructive job: a single approval of the user's, however many
/// steps it takes. Every file operation of the job goes through it, so each
/// step is recorded as a plan and a stop reaches the next item.
public final class TrashJob: Sendable {
    public let id = UUID()
    public let action: TrashAction
    private let state = Mutex(State())

    private struct State {
        var stopped = false
        var plans: [TrashPlan] = []
    }

    init(action: TrashAction) { self.action = action }

    public var isStopped: Bool { state.withLock { $0.stopped } }
    /// The steps so far, as carried out.
    public var plans: [TrashPlan] { state.withLock { $0.plans } }

    public func stop() { state.withLock { $0.stopped = true } }

    /// Moves `paths` to the Trash through the gate, as one step of the job.
    /// `progress` counts the items settled, for a count while it runs.
    public func moveToTrash(_ paths: [String], through gate: TrashGate, backend: TrashBackend = .system,
                            progress: TrashProgress? = nil) -> TrashOutcome {
        var plan = Trasher.plan(paths, through: gate, job: id)
        if isStopped {
            for i in plan.items.indices { plan.set(i, .cancelled) }
        } else {
            Trasher.run(&plan, through: gate, backend: backend, stop: { self.isStopped }, progress: progress)
        }
        state.withLock { $0.plans.append(plan) }
        return plan.outcome
    }

    /// Puts trashed items back, as one step of the job. A put-back is never
    /// stopped half-way: what was asked back is tried in full.
    public func putBack(_ records: [TrashRecord]) -> [TrashRecord] {
        var plan = TrashPlan(job: id, action: .putBack, paths: records.reversed().map(\.original.path))
        var failed: [TrashRecord] = []
        for (i, r) in records.reversed().enumerated() {
            if Trasher.restore(r) {
                plan.set(i, .done(r.original))
            } else {
                plan.set(i, .failed(String(localized: "Couldn't be put back")))
                failed.append(r)
            }
        }
        state.withLock { $0.plans.append(plan) }
        return failed
    }

    /// Notes what a step done elsewhere, such as by the privileged tool,
    /// did to each path.
    public func record(_ action: TrashAction, done: [String], failed: [String: String], refused: [String]) {
        var plan = TrashPlan(job: id, action: action, paths: done + failed.keys.sorted() + refused)
        for i in plan.items.indices {
            let p = plan.items[i].path
            if i < done.count { plan.set(i, .done(nil)) } else if let why = failed[p] { plan.set(i, .failed(why)) } else { plan.set(i, .refused(String(localized: "Refused by the rules."))) }
        }
        state.withLock { $0.plans.append(plan) }
    }
}

/// Runs ready destructive jobs one at a time, in admission order:
/// a move, an Undo and a system removal never overlap, so no
/// two jobs act on the same files at once and an Undo waits for the move
/// before it. A job holds its turn from `begin` to `end`; `stop` asks the
/// running job and those waiting to leave the rest of their items alone.
/// Preparations remain busy and stoppable without holding the execution turn.
/// Nothing of a job is written to disk: the history keeps counts only.
public final class TrashJobs: Sendable {
    public static let shared = TrashJobs()

    private let state = Mutex(State())

    private struct State {
        var running: TrashJob?
        var preparing: [UUID: TrashJob] = [:]
        var queue: [(job: TrashJob, resume: CheckedContinuation<Void, Never>)] = []
        var stops = 0
    }

    public init() {}

    /// Registers cancellation and quit protection without occupying the move
    /// queue while a caller stops a reader or prepares its selected paths.
    public func prepare(_ action: TrashAction) -> TrashJob {
        let job = TrashJob(action: action)
        state.withLock { $0.preparing[job.id] = job }
        return job
    }

    /// Waits for the job's turn, then holds it until `end`.
    public func begin(_ action: TrashAction) async -> TrashJob {
        await begin(prepare(action))
    }

    /// Admits only this manager's registered preparation, keeping its stop token.
    public func begin(_ job: TrashJob) async -> TrashJob {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            let now = state.withLock { s -> Bool in
                guard s.preparing.removeValue(forKey: job.id) === job else { job.stop(); return true }
                if s.running == nil {
                    s.running = job
                    return true
                }
                s.queue.append((job, c))
                return false
            }
            if now { c.resume() }
        }
        return job
    }

    /// Gives the turn to the next job waiting.
    public func end(_ job: TrashJob) {
        let next = state.withLock { s -> CheckedContinuation<Void, Never>? in
            s.preparing[job.id] = nil
            guard s.running === job else {
                s.queue.removeAll { $0.job === job }
                return nil
            }
            guard !s.queue.isEmpty else {
                s.running = nil
                return nil
            }
            let (j, c) = s.queue.removeFirst()
            s.running = j
            return c
        }
        next?.resume()
    }

    /// Runs `body` in a turn of its own, off the main thread.
    public func perform<T: Sendable>(_ action: TrashAction, _ body: @escaping @Sendable (TrashJob) -> T) async -> T {
        let job = await begin(action)
        defer { end(job) }
        return await Task.detached(priority: .userInitiated) { body(job) }.value
    }

    /// The job holding the turn now.
    public var running: TrashJob? { state.withLock { $0.running } }
    /// Whether a job holds the turn or waits for one.
    public var isBusy: Bool { state.withLock { $0.running != nil || !$0.queue.isEmpty || !$0.preparing.isEmpty } }

    /// How many jobs wait their turn behind the running one.
    public var waiting: Int { state.withLock { $0.queue.count } }

    /// Asks the running job and every waiting one to stop before their next
    /// item. A put-back already asked for still runs in full.
    public func stop() {
        let jobs = state.withLock { s in
            s.stops += 1
            return (s.running.map { [$0] } ?? []) + s.queue.map(\.job) + Array(s.preparing.values)
        }
        for j in jobs { j.stop() }
    }

    /// How many times a stop has been asked for. Work made of several jobs,
    /// such as a batch, reads it before and after each one: a stop reaches
    /// only the jobs that exist when it comes, and the rest must not start.
    public var stops: Int { state.withLock { $0.stops } }

    /// Returns once preparations and admitted jobs have ended, even if this
    /// waiter's task is cancelled. Cancellation never means a move has finished.
    public func idle() async {
        while isBusy {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + .milliseconds(10)) { continuation.resume() }
            }
        }
    }
}
