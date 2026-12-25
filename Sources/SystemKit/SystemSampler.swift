import Foundation
import Synchronization

/// One core's tick counters since boot.
public struct CoreTicks: Sendable, Equatable {
    public var user: UInt32
    public var system: UInt32
    public var idle: UInt32
    public var nice: UInt32

    public init(user: UInt32, system: UInt32, idle: UInt32, nice: UInt32) {
        self.user = user
        self.system = system
        self.idle = idle
        self.nice = nice
    }

    /// Busy share between two readings, 0–100. The counters are 32-bit and
    /// wrap, so the differences use wrapping arithmetic.
    public static func usage(from a: CoreTicks, to b: CoreTicks) -> Double {
        let busy = Double((b.user &- a.user) &+ (b.system &- a.system) &+ (b.nice &- a.nice))
        let total = busy + Double(b.idle &- a.idle)
        return total > 0 ? busy / total * 100 : 0
    }
}

/// Bytes read and written by every disk since boot.
public struct DiskCounters: Sendable, Equatable {
    public var read: UInt64
    public var written: UInt64

    public init(read: UInt64, written: UInt64) {
        self.read = read
        self.written = written
    }
}

/// A network interface's counters and address at one moment.
public struct InterfaceReading: Sendable, Equatable {
    public var name: String
    public var address: String?
    /// Received and sent; macOS keeps them as 32-bit counters per interface.
    public var received: UInt32
    public var sent: UInt32

    public init(name: String, address: String?, received: UInt32, sent: UInt32) {
        self.name = name
        self.address = address
        self.received = received
        self.sent = sent
    }
}

/// Where each part of a reading comes from. `live` asks macOS; tests pass
/// fixed values.
public struct SystemReaders: Sendable {
    public var hardware: @Sendable () -> SystemSnapshot.Hardware
    public var uptime: @Sendable () -> TimeInterval?
    public var cores: @Sendable () -> [CoreTicks]?
    public var load: @Sendable () -> (one: Double, five: Double, fifteen: Double)?
    public var coreSplit: @Sendable () -> (performance: Int?, efficiency: Int?)
    public var memory: @Sendable () -> SystemSnapshot.Memory?
    public var volumes: @Sendable () -> [SystemSnapshot.Volume]
    public var startupVolume: @Sendable () -> SystemSnapshot.Volume?
    public var disk: @Sendable () -> DiskCounters?
    public var interfaces: @Sendable () -> [InterfaceReading]
    public var battery: @Sendable () -> SystemSnapshot.Battery?
    public var processes: @Sendable () -> [SystemSnapshot.Process]

    public init(
        hardware: @escaping @Sendable () -> SystemSnapshot.Hardware,
        uptime: @escaping @Sendable () -> TimeInterval?,
        cores: @escaping @Sendable () -> [CoreTicks]?,
        load: @escaping @Sendable () -> (one: Double, five: Double, fifteen: Double)?,
        coreSplit: @escaping @Sendable () -> (performance: Int?, efficiency: Int?),
        memory: @escaping @Sendable () -> SystemSnapshot.Memory?,
        volumes: @escaping @Sendable () -> [SystemSnapshot.Volume],
        disk: @escaping @Sendable () -> DiskCounters?,
        interfaces: @escaping @Sendable () -> [InterfaceReading],
        battery: @escaping @Sendable () -> SystemSnapshot.Battery?,
        processes: @escaping @Sendable () -> [SystemSnapshot.Process],
        startupVolume: (@Sendable () -> SystemSnapshot.Volume?)? = nil
    ) {
        self.hardware = hardware
        self.uptime = uptime
        self.cores = cores
        self.load = load
        self.coreSplit = coreSplit
        self.memory = memory
        self.volumes = volumes
        self.startupVolume = startupVolume ?? { volumes().first { $0.mount == "/" } }
        self.disk = disk
        self.interfaces = interfaces
        self.battery = battery
        self.processes = processes
    }
}

/// Takes readings of the Mac. Rates need two readings, so the sampler keeps
/// the previous counters; the very first call takes a short baseline first.
/// Calls are serialized, so two panes asking at once don't mix counters.
public final class SystemSampler: Sendable {
    public struct Overview: Sendable, Equatable {
        public let cpu: SystemSnapshot.CPU?
        public let memory: SystemSnapshot.Memory?
        public let battery: SystemSnapshot.Battery?
    }

    private struct Previous {
        var at: Date
        var cores: [CoreTicks]
        var disk: DiskCounters?
        var interfaces: [String: InterfaceReading]
    }

    private struct State {
        var previous: Previous?
        var hardware: SystemSnapshot.Hardware?
        var hardwareAt: Date = .distantPast
    }

    /// The model and chip don't change, but the disk's own health can: it's
    /// read again this often.
    public static let hardwareFor: TimeInterval = 3_600

    private let state = Mutex(State())
    private let overviewCores = Mutex<[CoreTicks]?>(nil)
    private let readers: SystemReaders
    private let warmup: Duration

    public init(readers: SystemReaders = .live, warmup: Duration = .milliseconds(400)) {
        self.readers = readers
        self.warmup = warmup
    }

    /// A capacity reading of the startup volume alone, independent of the counters' warm-up.
    public func startupVolume() -> SystemSnapshot.Volume? { readers.startupVolume() }

    public func processes() -> [SystemSnapshot.Process] { readers.processes() }

    /// What the startup disk says about its own health, without waiting for a full sample.
    public func diskHealth() -> String? { readers.hardware().diskHealth }

    /// The readings used by the dashboard and menu. Its own CPU baseline lets
    /// the overview update even if a detailed reading is waiting for a disk.
    public func overview() -> Overview {
        let cpu = overviewCores.withLock { previous in
            if previous == nil {
                previous = readers.cores() ?? []
                pauseForBaseline()
            }
            let next = readers.cores() ?? []
            let reading = cpuReading(from: previous ?? [], to: next, includeTopology: false)
            previous = next
            return reading
        }
        return Overview(cpu: cpu, memory: readers.memory(), battery: readers.battery())
    }

    /// Blocks for the warm-up on the first call; run it off the main thread.
    public func sample(clock: @Sendable () -> Date = { Date() }) -> SystemSnapshot {
        state.withLock { s in
            // The first hardware read can take much of the interval needed
            // between counter samples. Do it inside that interval.
            let initialHardware: SystemSnapshot.Hardware?
            if s.previous == nil {
                s.previous = counters(at: clock())
                let start = ContinuousClock.now
                initialHardware = readers.hardware()
                pauseForBaseline(elapsed: start.duration(to: .now))
            } else {
                initialHardware = nil
            }
            let now = counters(at: clock())
            // The time of this reading, not a second look at the clock.
            let at = now.at
            let hardwareAge = at.timeIntervalSince(s.hardwareAt)
            let hardware: SystemSnapshot.Hardware
            if let cached = s.hardware, hardwareAge >= 0, hardwareAge < Self.hardwareFor {
                hardware = cached
            } else {
                hardware = initialHardware ?? readers.hardware()
                s.hardware = hardware
                s.hardwareAt = at
            }
            let prev = s.previous!
            s.previous = now
            let seconds = now.at.timeIntervalSince(prev.at)
            func rate<T: BinaryInteger>(_ bytes: T) -> Double {
                seconds > 0 ? Double(bytes) / max(0.001, seconds) : 0
            }

            let cpu = cpuReading(from: prev.cores, to: now.cores, includeTopology: true)

            var disk: SystemSnapshot.Throughput?
            if let a = prev.disk, let b = now.disk {
                // A disk detached in between can make a total go down.
                disk = SystemSnapshot.Throughput(
                    read: b.read >= a.read ? rate(b.read - a.read) : 0,
                    write: b.written >= a.written ? rate(b.written - a.written) : 0)
            }

            let network = now.interfaces.values
                .filter { $0.address != nil }
                .sorted { $0.name < $1.name }
                .map { i in
                    let old = prev.interfaces[i.name]
                    return SystemSnapshot.Interface(
                        name: i.name, address: i.address,
                        received: old.map { rate(i.received &- $0.received) } ?? 0,
                        sent: old.map { rate(i.sent &- $0.sent) } ?? 0)
                }

            return SystemSnapshot(
                date: now.at, hardware: hardware, uptime: readers.uptime(), cpu: cpu, memory: readers.memory(),
                volumes: readers.volumes(), disk: disk, network: network, battery: readers.battery(),
                topProcesses: processes())
        }
    }

    private func pauseForBaseline(elapsed: Duration = .zero) {
        let remaining = warmup - elapsed
        if remaining > .zero { Thread.sleep(forTimeInterval: remaining / .seconds(1)) }
    }

    private func cpuReading(from previous: [CoreTicks], to current: [CoreTicks], includeTopology: Bool) -> SystemSnapshot.CPU? {
        guard !current.isEmpty else { return nil }
        let perCore = current.count == previous.count
            ? zip(previous, current).map { CoreTicks.usage(from: $0, to: $1) }
            : current.map { CoreTicks.usage(from: CoreTicks(user: 0, system: 0, idle: 0, nice: 0), to: $0) }
        let split = includeTopology ? readers.coreSplit() : (performance: nil, efficiency: nil)
        return SystemSnapshot.CPU(
            usage: perCore.reduce(0, +) / Double(perCore.count), perCore: perCore, load: readers.load(),
            performanceCores: split.performance, efficiencyCores: split.efficiency)
    }

    private func counters(at date: Date) -> Previous {
        Previous(
            at: date, cores: readers.cores() ?? [], disk: readers.disk(),
            interfaces: Dictionary(readers.interfaces().map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a }))
    }
}
