import StorageAppRules
import StorageCore
import Foundation

extension DevTools {
    static let simctlDevices = ["simctl", "list", "-j", "devices"]
    static let simctlRuntimes = ["simctl", "runtime", "list", "-j"]

    private static func isUUID(_ s: String) -> Bool {
        s.count == 36 && s.allSatisfy { $0.isHexDigit || $0 == "-" }
    }

    /// "iOS" of "com.apple.CoreSimulator.SimRuntime.iOS-26-4".
    private static func platform(_ runtime: String) -> String {
        let last = runtime.split(separator: ".").last.map(String.init) ?? runtime
        return String(last.prefix { $0 != "-" })
    }

    static func simulators(devices: String, runtimes: String) -> [Item]? {
        guard let d = ((try? JSONSerialization.jsonObject(with: Data(devices.utf8))) as? [String: Any])?["devices"] as? [String: [[String: Any]]],
              let r = (try? JSONSerialization.jsonObject(with: Data(runtimes.utf8))) as? [String: [String: Any]] else { return nil }
        var assignedDevices: [String: Set<UUID>] = [:]
        var blockedRuntimes = Set<String>()
        var out: [Item] = []
        for (runtime, list) in d {
            let key = runtime.lowercased()
            for dev in list {
                let shutDown = dev["state"] as? String == "Shutdown"
                let udid = dev["udid"] as? String
                if shutDown, let id = udid.flatMap(UUID.init(uuidString:)) {
                    assignedDevices[key, default: []].insert(id)
                } else {
                    blockedRuntimes.insert(key)
                }
                let available = dev["isAvailable"] as? Bool ?? true
                guard !available, let udid, isUUID(udid) else { continue }
                out.append(Item(id: "simulator.device." + udid, source: .simulator, name: dev["name"] as? String ?? udid,
                                detail: String(localized: "Simulator · \(platform(runtime)) runtime not installed"),
                                bytes: (dev["dataPathSize"] as? NSNumber)?.int64Value, handling: shutDown ? .offer : .show,
                                reason: shutDown ? String(localized: "Its runtime is gone, so it can't start. Its apps and data go with it.")
                                    : String(localized: "Still running. Shut it down first."),
                                removal: shutDown ? .xcrun(["simctl", "delete", udid]) : nil, path: nil))
            }
        }
        for (_, rt) in r {
            guard let identifier = rt["identifier"] as? String, isUUID(identifier), let runtime = rt["runtimeIdentifier"] as? String else { continue }
            let version = rt["version"] as? String ?? ""
            let deletable = rt["deletable"] as? Bool ?? false
            let key = runtime.lowercased()
            let blocked = blockedRuntimes.contains(key)
            let devices = assignedDevices[key, default: []]
            let handling: Handling = deletable && !blocked ? .offer : .show
            let reason: String
            if !deletable {
                reason = String(localized: "macOS keeps this runtime; remove it in Xcode's Components settings.")
            } else if blocked {
                reason = String(localized: "Shut down the simulators using this runtime, then refresh.")
            } else if !devices.isEmpty {
                reason = String(localized: "Simulator devices use this runtime. They won't start until you reinstall it in Xcode.")
            } else {
                reason = String(localized: "No simulator uses it. Xcode downloads it again when one needs it.")
            }
            out.append(Item(id: "simulator.runtime." + identifier, source: .simulator, name: String(localized: "\(platform(runtime)) \(version) runtime"),
                            detail: String(localized: "Simulator runtime"), bytes: (rt["sizeBytes"] as? NSNumber)?.int64Value, handling: handling,
                            reason: reason, removal: handling == .offer ? .xcrun(["simctl", "runtime", "delete", identifier]) : nil,
                            path: nil, dependentSimulatorIDs: devices))
        }
        return out
    }
}
