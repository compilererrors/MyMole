import Foundation
import SystemKit
import Testing

@testable import MyMole

@Suite struct StatusHistoryTests {
    @Test func onlyTheLatestReadingsAreKeptAndAMissingOneEndsTheLine() {
        var h = StatusHistory()
        let cpu = SystemSnapshot.CPU(usage: 40, perCore: [40], load: nil)
        for i in 0..<(StatusHistory.kept + 10) {
            h.add(SystemSnapshot(date: Date(timeIntervalSince1970: Double(i)), hardware: .init(model: nil, chip: nil, memoryBytes: nil, osVersion: "26"), uptime: nil, cpu: cpu, memory: nil, volumes: [], disk: nil, network: [], battery: nil, topProcesses: []))
        }
        #expect(h.cpu.count == StatusHistory.kept)
        #expect(h.memory.isEmpty && h.battery.isEmpty)
        h.add(SystemSnapshot(date: Date(), hardware: .init(model: nil, chip: nil, memoryBytes: nil, osVersion: "26"), uptime: nil, cpu: nil, memory: nil, volumes: [], disk: nil, network: [], battery: nil, topProcesses: []))
        #expect(h.cpu.isEmpty)
    }

    @Test func aPauseOrAClockSetBackStartsANewLine() {
        func reading(_ at: Double) -> SystemSnapshot {
            SystemSnapshot(date: Date(timeIntervalSince1970: at), hardware: .init(model: nil, chip: nil, memoryBytes: nil, osVersion: "26"), uptime: nil,
                           cpu: .init(usage: 40, perCore: [40], load: nil), memory: nil, volumes: [], disk: nil, network: [], battery: nil, topProcesses: [])
        }
        var h = StatusHistory()
        for at in [1_000.0, 1_002, 1_004] { h.add(reading(at)) }
        #expect(h.cpu.count == 3)
        h.add(reading(9_000))
        #expect(h.cpu.count == 1)
        h.add(reading(9_002))
        #expect(h.cpu.count == 2)
        h.add(reading(8_000))
        #expect(h.cpu.count == 1)
    }
}
