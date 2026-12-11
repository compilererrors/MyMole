import StorageAppRules
import StorageCore
import Darwin
import Foundation

extension DevTools {
    private static func isPlainName(_ s: String) -> Bool {
        !s.isEmpty && !s.hasPrefix("-") && !s.hasPrefix(".") && s.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "._-".contains($0)) }
    }

    private static func ini(_ path: String) -> [String: String] {
        guard let data = FileManager.default.contents(atPath: path), data.count <= 1 << 20 else { return [:] }
        var out: [String: String] = [:]
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
            let parts = line.split(separator: "=", maxSplits: 1)
            if parts.count == 2 { out[parts[0].trimmingCharacters(in: .whitespaces)] = parts[1].trimmingCharacters(in: .whitespaces) }
        }
        return out
    }

    static func android(home: String, toolExists: (String) -> Bool, trash: Bool = false) -> [Item] {
        let avd = home + "/.android/avd"
        let sdk = home + "/Library/Android/sdk"
        let commandLineTools = sdk + "/cmdline-tools"
        let versions = (DirectoryListing.names(commandLineTools) ?? []).filter { version in
            version.split(separator: ".", omittingEmptySubsequences: false).allSatisfy {
                !$0.isEmpty && $0.allSatisfy { $0.isASCII && $0.isNumber }
            } && isFolder(commandLineTools + "/" + version)
        }.sorted { $0.compare($1, options: .numeric) == .orderedDescending }
        func installedTool(_ name: String) -> String? {
            (["latest"] + versions).lazy.map { commandLineTools + "/" + $0 + "/bin/" + name }.first(where: toolExists)
        }
        let avdmanager = installedTool("avdmanager")
        let sdkmanager = installedTool("sdkmanager")
        var used = Set<String>()
        var out: [Item] = []
        for file in (DirectoryListing.names(avd) ?? []).sorted() where file.hasSuffix(".ini") {
            let name = String(file.dropLast(4))
            guard isPlainName(name) else { continue }
            let folder = avd + "/" + name + ".avd"
            guard isFolder(folder) else { continue }
            let config = ini(folder + "/config.ini")
            let registrationPath = avd + "/" + file
            let registration = ini(registrationPath)
            let defaultPath = registers(registration, folder: folder, name: name)
            if let sysdir = config["image.sysdir.1"] {
                used.insert(Trasher.lexical(sysdir.hasPrefix("/") ? sysdir : sdk + "/" + sysdir))
            }
            let running = !deviceStopped(folder)
            let removal: Removal?
            if running || !defaultPath {
                removal = nil
            } else if let avdmanager {
                removal = .tool(avdmanager, ["delete", "avd", "-n", name])
            } else if trash, let device = AndroidDevice(base: avd, name: name, registration: registration) {
                removal = .androidDevice(device)
            } else {
                removal = nil
            }
            let handling: Handling = removal == nil ? .show : .offer
            let reason = running ? String(localized: "The emulator is running it. Close the emulator first.")
                : removal == nil ? String(localized: "Delete it in Android Studio's Device Manager.")
                : String(localized: "A virtual device with its apps and data. Android Studio can make a new one.")
            out.append(Item(id: "android.avd." + name, source: .android, name: config["avd.ini.displayname"] ?? name,
                            detail: String(localized: "Virtual device"), bytes: AppLeftovers.measure(folder), handling: handling, reason: reason,
                            removal: removal, path: folder))
        }
        let images = sdk + "/system-images"
        for api in (DirectoryListing.names(images) ?? []).sorted() where isPlainName(api) {
            for tag in (DirectoryListing.names(images + "/" + api) ?? []).sorted() where isPlainName(tag) {
                for abi in (DirectoryListing.names(images + "/" + api + "/" + tag) ?? []).sorted() where isPlainName(abi) {
                    let path = [images, api, tag, abi].joined(separator: "/")
                    guard isFolder(path) else { continue }
                    let inUse = used.contains(Trasher.lexical(path))
                    let handling: Handling = inUse || sdkmanager == nil ? .show : .offer
                    let reason = inUse ? String(localized: "A virtual device uses it.")
                        : sdkmanager == nil ? String(localized: "Remove it in Android Studio's SDK Manager.")
                        : String(localized: "No virtual device uses it. The SDK Manager downloads it again when one needs it.")
                    out.append(Item(id: "android.image.\(api).\(tag).\(abi)", source: .android, name: "\(api) · \(tag) · \(abi)",
                                    detail: String(localized: "System image"), bytes: AppLeftovers.measure(path), handling: handling, reason: reason,
                                    removal: handling == .offer ? .tool(sdkmanager!, ["--uninstall", "system-images;\(api);\(tag);\(abi)"]) : nil,
                                    path: path))
                }
            }
        }
        return out
    }

    private static func registers(_ registration: [String: String], folder: String, name: String) -> Bool {
        registration["path"].map { Trasher.lexical($0) == Trasher.lexical(folder) }
            ?? (registration["path.rel"] == "avd/" + name + ".avd")
    }

    private static func deviceStopped(_ directory: String) -> Bool {
        DirectoryListing.names(directory).map { !$0.contains { $0.hasSuffix(".lock") } } ?? false
    }

    /// One registered AVD in the standard local store. Shared SDK images are outside this pair.
    public struct AndroidDevice: Equatable, Sendable {
        private let base: String
        private let name: String
        private let registration: [String: String]
        private let baseID: Trasher.Identity
        private let registrationID: Trasher.Identity
        private let directoryID: Trasher.Identity
        private var entry: String { base + "/" + name + ".ini" }
        private var directory: String { base + "/" + name + ".avd" }

        fileprivate init?(base: String, name: String, registration: [String: String]) {
            let entry = base + "/" + name + ".ini"
            let directory = base + "/" + name + ".avd"
            guard let baseID = Trasher.identity(of: base), baseID.type == S_IFDIR,
                  let registrationID = Trasher.identity(of: entry), registrationID.type == S_IFREG,
                  let directoryID = Trasher.identity(of: directory), directoryID.type == S_IFDIR,
                  Trasher.noLinksBetween(base, and: base),
                  registers(registration, folder: directory, name: name) else { return nil }
            self.base = base
            self.name = name
            self.registration = registration
            self.baseID = baseID
            self.registrationID = registrationID
            self.directoryID = directoryID
        }

        private var registrationIsCurrent: Bool {
            Trasher.identity(of: entry) == registrationID && ini(entry) == registration
        }

        private var directoryIsStopped: Bool {
            Trasher.noLinksBetween(base, and: base) && Trasher.identity(of: base) == baseID
                && Trasher.identity(of: directory) == directoryID && deviceStopped(directory)
        }

        func isCurrent(in home: String) -> Bool {
            base == home + "/.android/avd" && directoryIsStopped && registrationIsCurrent
        }

        func moveToTrash(backend: TrashBackend, protections: @escaping @Sendable () throws -> @Sendable (String) -> Bool) -> String? {
            let removingRegistration = TrashGate(still: { _ in directoryIsStopped && registrationIsCurrent }, protections: protections)
            let check = Trasher.clear([entry, directory], through: removingRegistration)
            if let refusal = check.refused.first { return refusal.reason.text }
            // Withdraw the registration before moving data. Put it back if the data can't move.
            let removedEntry = Trasher.moveToTrash([entry], through: removingRegistration, backend: backend)
            guard !removedEntry.moved.isEmpty else { return removedEntry.failed.first?.reason ?? Trasher.notMoved }
            let removingDirectory = TrashGate(still: { _ in directoryIsStopped && Trasher.identity(of: entry) == nil }, protections: protections)
            let removedDirectory = Trasher.moveToTrash([directory], through: removingDirectory, backend: backend)
            guard removedDirectory.moved.isEmpty else { return nil }
            if !Trasher.restore(removedEntry.moved).isEmpty {
                return String(localized: "The device registration is in the Trash. Its data stayed in place.")
            }
            return removedDirectory.failed.first?.reason ?? Trasher.notMoved
        }
    }
}
