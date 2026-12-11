import Foundation
import Synchronization
import Testing

import StorageKit
@testable import StorageCore
@testable import StorageCleanup

/// Developer tools' own inventories, from synthetic tool output and files in
/// a home folder of the test's own. What is recommended, offered or only
/// shown, and the exact command that removes each, run by a fake runner.
@Suite struct DevToolsTests {
    final class Fake: Sendable {
        let calls = Mutex<[[String]]>([])
        let outputs: [String: (Int32, String)]
        let present: Set<String>
        init(_ outputs: [String: (Int32, String)] = [:], present: Set<String>) {
            self.outputs = outputs
            self.present = present
        }
        var runner: CommandRunner {
            CommandRunner(run: { exe, args in
                self.calls.withLock { $0.append([exe] + args) }
                return self.outputs[([exe] + args).joined(separator: " ")] ?? (0, "")
            }, exists: { self.present.contains($0) })
        }
    }

    static let dockerDF = """
    {"Images":[\
    {"Containers":"0","ID":"sha256:aaa1","Repository":"<none>","Tag":"<none>","Size":"120MB","SharedSize":"0B","UniqueSize":"120MB"},\
    {"Containers":"0","ID":"sha256:bbb2","Repository":"web","Tag":"1.0","Size":"1.5GB","SharedSize":"0B","UniqueSize":"1.5GB"},\
    {"Containers":"2","ID":"sha256:ccc3","Repository":"db","Tag":"16","Size":"400MB","SharedSize":"0B","UniqueSize":"400MB"}],\
    "Containers":[\
    {"ID":"c1","Image":"db:16","Names":"db-main","Size":"20MB","State":"running","Status":"Up 3 hours"},\
    {"ID":"c2","Image":"db:16","Names":"db-old","Size":"5.5kB","State":"exited","Status":"Exited (0) 2 days ago"}],\
    "Volumes":[\
    {"Name":"pgdata","Labels":"","Links":"1","Size":"2GB"},\
    {"Name":"cachevol","Labels":"","Links":"0","Size":"300MB"},\
    {"Name":"0c71ab","Labels":"com.docker.volume.anonymous=","Links":"0","Size":"10MB"},\
    {"Name":"9f00cd","Labels":"com.docker.volume.anonymous=","Links":"1","Size":"1MB"}],\
    "BuildCache":[\
    {"ID":"b1","InUse":"false","Shared":"false","Size":"700MB"},\
    {"ID":"b2","InUse":"true","Shared":"false","Size":"50MB"},\
    {"ID":"b3","InUse":"false","Shared":"true","Size":"30MB"}]}
    """

    @Test func readsDockerSizes() {
        #expect(DevTools.dockerBytes("120MB") == 120_000_000)
        #expect(DevTools.dockerBytes("1.5GB") == 1_500_000_000)
        #expect(DevTools.dockerBytes("5.5kB") == 5_500)
        #expect(DevTools.dockerBytes("0B") == 0)
        #expect(DevTools.dockerBytes("N/A") == nil)
    }

    @Test func dockerRecommendsOnlyWhatRebuildsAndNeverTouchesWhatIsInUse() throws {
        let items = try #require(DevTools.docker(json: Self.dockerDF))
        func item(_ name: String) throws -> DevTools.Item { try #require(items.first { $0.name == name }) }
        #expect(try item("Untagged image aaa1").handling == .recommend)
        #expect(try item("web:1.0").handling == .offer)
        #expect(try item("db:16").handling == .show)
        #expect(try item("db-main").handling == .show)
        #expect(try item("db-old").handling == .offer)
        // Named volumes hold databases: only shown, used or not.
        #expect(try item("pgdata").handling == .show)
        #expect(try item("cachevol").handling == .show)
        #expect(try item("Anonymous volume 0c71ab").handling == .offer)
        #expect(try item("Anonymous volume 9f00cd").handling == .show)
        let cache = try item("Unused build cache")
        #expect(cache.handling == .recommend && cache.bytes == 700_000_000)
        #expect(items.allSatisfy { $0.handling == .show || !$0.reason.isEmpty })

        #expect(try item("Untagged image aaa1").removal == .command(["image", "rm", "sha256:aaa1"]))
        #expect(try item("db-old").removal == .command(["container", "rm", "c2"]))
        #expect(try item("Anonymous volume 0c71ab").removal == .command(["volume", "rm", "0c71ab"]))
        #expect(cache.removal == .command(["builder", "prune", "--force"]))
        #expect(try item("db:16").removal == nil)
        // Nothing prunes everything.
        #expect(!items.contains { $0.removal.map { "\($0)".contains("system") || "\($0)".contains("--all") || "\($0)".contains("-a") } ?? false })
    }

    @Test func dockerDesktopsDiskIsShownOnlyWhileItsContentsCantBeListed() throws {
        let box = try Sandbox()
        let disk = "Library/Containers/com.docker.docker/Data/vms/0/data/Docker.raw"
        try box.file(disk, bytes: 40_000)
        let docker = "/usr/local/bin/docker"
        let key = ([docker] + DevTools.dockerList).joined(separator: " ")
        let tools = DevTools.Tools(docker: docker)

        let stopped = DevTools.inventory(home: box.path, tools: tools, runner: Fake([key: (1, "")], present: []).runner, running: [])
        let shown = try #require(stopped.items.first { $0.id == "docker.disk" })
        #expect(shown.handling == .show && shown.removal == nil && !shown.canRemove)
        #expect((shown.bytes ?? 0) > 0 && shown.path == box.path + "/" + disk)
        #expect(stopped.notes.count == 1)

        let noTool = DevTools.inventory(home: box.path, tools: DevTools.Tools(), runner: Fake(present: []).runner, running: [])
        #expect(noTool.items.contains { $0.id == "docker.disk" } && noTool.notes.isEmpty)

        let listed = DevTools.inventory(home: box.path, tools: tools, runner: Fake([key: (0, Self.dockerDF)], present: []).runner, running: [])
        #expect(!listed.items.contains { $0.id == "docker.disk" } && listed.items.contains { $0.source == .docker })
    }

    @Test func malformedDockerOutputIsUnknown() {
        #expect(DevTools.docker(json: "not json") == nil)
        #expect(DevTools.docker(json: #"{"Images":[{"ID":"x;rm","Containers":"0","Repository":"<none>","Tag":"<none>","Size":"1MB"}]}"#)?.isEmpty == true)
    }

    static let devices = """
    {"devices":{\
    "com.apple.CoreSimulator.SimRuntime.iOS-26-4":[{"udid":"11111111-2222-3333-4444-555555555555","name":"Phone A","state":"Shutdown","isAvailable":true,"dataPathSize":1000}],\
    "com.apple.CoreSimulator.SimRuntime.iOS-17-5":[\
    {"udid":"AAAAAAAA-2222-3333-4444-555555555555","name":"Old Phone","state":"Shutdown","isAvailable":false,"availabilityError":"runtime profile not found","dataPathSize":5000000},\
    {"udid":"BBBBBBBB-2222-3333-4444-555555555555","name":"Old Booted","state":"Booted","isAvailable":false,"dataPathSize":7000}]}}
    """
    static let runtimes = """
    {"R1":{"identifier":"11111111-AAAA-4000-8000-000000000001","runtimeIdentifier":"com.apple.CoreSimulator.SimRuntime.iOS-26-4","version":"26.4","sizeBytes":8000000000,"deletable":true,"state":"Ready","lastUsedAt":"2026-05-11T06:34:14Z"},\
    "R2":{"identifier":"11111111-AAAA-4000-8000-000000000002","runtimeIdentifier":"com.apple.CoreSimulator.SimRuntime.iOS-26-5","version":"26.5","sizeBytes":9000000000,"deletable":true,"state":"Ready"},\
    "R3":{"identifier":"11111111-AAAA-4000-8000-000000000003","runtimeIdentifier":"com.apple.CoreSimulator.SimRuntime.watchOS-11-0","version":"11.0","sizeBytes":3000000000,"deletable":false,"state":"Ready"}}
    """

    @Test func simulatorRuntimesAndUnavailableDevicesAreOfferedThroughSimctl() throws {
        let items = try #require(DevTools.simulators(devices: Self.devices, runtimes: Self.runtimes))
        func item(_ name: String) throws -> DevTools.Item { try #require(items.first { $0.name == name }) }
        let assigned = try item("iOS 26.4 runtime")
        #expect(assigned.handling == .offer && assigned.hasDependentSimulators)
        let unused = try item("iOS 26.5 runtime")
        #expect(unused.handling == .offer && unused.bytes == 9_000_000_000)
        #expect(unused.removal == .xcrun(["simctl", "runtime", "delete", "11111111-AAAA-4000-8000-000000000002"]))
        #expect(try item("watchOS 11.0 runtime").handling == .show)
        // A simulator whose runtime is gone, shut down: offered, never recommended.
        let old = try item("Old Phone")
        #expect(old.handling == .offer && old.bytes == 5_000_000)
        #expect(old.removal == .xcrun(["simctl", "delete", "AAAAAAAA-2222-3333-4444-555555555555"]))
        #expect(try item("Old Booted").handling == .show)
        // Available simulators are Deep Clean's.
        #expect(!items.contains { $0.name == "Phone A" })
    }

    @Test func simulatorRuntimeRemovalRechecksTheReviewedDevices() throws {
        let items = try #require(DevTools.simulators(devices: Self.devices, runtimes: Self.runtimes))
        let item = try #require(items.first { $0.hasDependentSimulators })
        let command = try #require(item.removal)
        let xcrun = DevTools.xcrunPath
        let tools = DevTools.Tools(xcrun: xcrun)
        let currentRuntimes = [xcrun] + DevTools.simctlRuntimes
        let currentDevices = [xcrun] + DevTools.simctlDevices
        func remove(devices: String) -> (DevTools.Report, [[String]]) {
            let fake = Fake([currentRuntimes.joined(separator: " "): (0, Self.runtimes),
                             currentDevices.joined(separator: " "): (0, devices)], present: [xcrun])
            let result = DevTools.remove([item], tools: tools, home: "/var/empty", runner: fake.runner)
            return (result, fake.calls.withLock { $0 })
        }

        let (done, calls) = remove(devices: Self.devices)
        #expect(done.removed == [item.id])
        guard case .xcrun(let arguments) = command else { Issue.record("Expected an Xcode command"); return }
        #expect(calls == [currentRuntimes, currentDevices, [xcrun] + arguments])

        let booted = Self.devices.replacingOccurrences(of: #""Phone A","state":"Shutdown""#, with: #""Phone A","state":"Booted""#)
        let unknown = Self.devices.replacingOccurrences(of: #""Phone A","state":"Shutdown""#, with: #""Phone A""#)
        let replaced = Self.devices.replacingOccurrences(of: "11111111-2222-3333-4444-555555555555", with: "11111111-2222-3333-4444-AAAAAAAAAAAA")
        for devices in [booted, unknown, replaced] {
            let (refused, calls) = remove(devices: devices)
            #expect(refused.refused == [item.id] && refused.removed.isEmpty)
            #expect(calls == [currentRuntimes, currentDevices])
        }
    }

    private func write(_ box: Sandbox, _ rel: String, _ text: String) throws {
        let url = box.url.appending(path: rel)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    @Test func androidDevicesAndImagesGoOnlyThroughTheirTools() throws {
        let box = try Sandbox()
        let sdk = box.path + "/Library/Android/sdk"
        try write(box, ".android/avd/Pixel_8.ini", "path=\(box.path)/.android/avd/Pixel_8.avd\ntarget=android-35\n")
        try write(box, ".android/avd/Pixel_8.avd/config.ini", "avd.ini.displayname=Pixel 8\nimage.sysdir.1=system-images/android-35/google_apis/arm64-v8a/\n")
        try box.file(".android/avd/Pixel_8.avd/userdata-qemu.img", bytes: 40_000)
        try write(box, ".android/avd/Tablet.ini", "path=\(box.path)/.android/avd/Tablet.avd\n")
        try write(box, ".android/avd/Tablet.avd/config.ini", "image.sysdir.1=\(sdk)/system-images/android-34/google_apis/arm64-v8a/\n")
        try box.file(".android/avd/Tablet.avd/multiinstance.lock", bytes: 10)
        try box.file("Library/Android/sdk/system-images/android-35/google_apis/arm64-v8a/system.img", bytes: 50_000)
        try box.file("Library/Android/sdk/system-images/android-34/google_apis/arm64-v8a/system.img", bytes: 50_000)
        try box.file("Library/Android/sdk/system-images/android-33/default/x86_64/system.img", bytes: 50_000)
        let avdmanager = sdk + "/cmdline-tools/latest/bin/avdmanager"
        let sdkmanager = sdk + "/cmdline-tools/latest/bin/sdkmanager"

        let withTools = DevTools.android(home: box.path, toolExists: { [avdmanager, sdkmanager].contains($0) })
        func item(_ name: String) throws -> DevTools.Item { try #require(withTools.first { $0.name == name }) }
        let pixel = try item("Pixel 8")
        #expect(pixel.handling == .offer && (pixel.bytes ?? 0) > 0)
        #expect(pixel.removal == .tool(avdmanager, ["delete", "avd", "-n", "Pixel_8"]))
        // Running: the emulator holds a lock in its folder.
        #expect(try item("Tablet").handling == .show)
        // Images a device uses stay; an unused one goes through sdkmanager.
        #expect(try item("android-35 · google_apis · arm64-v8a").handling == .show)
        #expect(try item("android-34 · google_apis · arm64-v8a").handling == .show)
        let unused = try item("android-33 · default · x86_64")
        #expect(unused.handling == .offer)
        #expect(unused.removal == .tool(sdkmanager, ["--uninstall", "system-images;android-33;default;x86_64"]))

        // Without the tools, everything is only shown.
        let without = DevTools.android(home: box.path, toolExists: { _ in false })
        #expect(without.allSatisfy { $0.handling == .show && $0.removal == nil })
    }

    @Test func androidFindsNumberedToolsAndChecksTheRegisteredDeviceFolder() throws {
        let box = try Sandbox()
        let avd = ".android/avd"
        let sdk = "Library/Android/sdk/cmdline-tools"
        for version in ["9.0", "12.0"] {
            try box.file("\(sdk)/\(version)/bin/avdmanager", bytes: 1)
        }
        try write(box, "\(avd)/Example.ini", "path.rel=avd/Example.avd\n")
        try write(box, "\(avd)/Example.avd/config.ini", "avd.ini.displayname=Example\n")
        let tools = Set(["9.0", "12.0"].map { "\(box.path)/\(sdk)/\($0)/bin/avdmanager" })
        let available = try #require(DevTools.android(home: box.path, toolExists: tools.contains).first)
        #expect(available.removal == .tool("\(box.path)/\(sdk)/12.0/bin/avdmanager", ["delete", "avd", "-n", "Example"]))

        try write(box, "\(avd)/Example.ini", "path=\(box.path)/another-device.avd\npath.rel=avd/Example.avd\n")
        let changed = try #require(DevTools.android(home: box.path, toolExists: tools.contains).first)
        #expect(changed.handling == .show && changed.removal == nil)
    }

    @Test func registeredAndroidDeviceUsesTrashWithoutCommandLineTools() throws {
        let box = try Sandbox()
        let entry = ".android/avd/Example.ini"
        let data = ".android/avd/Example.avd"
        try write(box, entry, "path.rel=avd/Example.avd\n")
        try box.file(data + "/userdata.img", bytes: 10_000)
        let image = try box.file("Library/Android/sdk/system-images/android-35/default/arm64-v8a/system.img", bytes: 10_000)
        try box.folder("Trash")
        let fake = Fake(present: [])
        let item = try #require(DevTools.android(home: box.path, toolExists: fake.runner.exists, trash: true)
            .first { $0.id == "android.avd.Example" })
        #expect(item.canRemove && item.removal?.movesToTrash == true)

        let kept = DevTools.remove([item], tools: .init(), home: box.path, runner: fake.runner, trash: true,
                                   backend: .folder(box.path + "/Trash"), protections: { { $0.hasSuffix("/userdata.img") || $0.hasSuffix(".avd") } })
        #expect(kept.removed.isEmpty)
        #expect(FileManager.default.fileExists(atPath: box.path + "/" + entry))

        let trash = TrashBackend.folder(box.path + "/Trash")
        let failsOnData = TrashBackend { path in
            if path.hasSuffix(".avd") { return (nil, "Synthetic move failure") }
            return trash.moveOne(path)
        }
        let failed = DevTools.remove([item], tools: .init(), home: box.path, runner: fake.runner, trash: true,
                                     backend: failsOnData, protections: TrashGate.keepsNothing)
        #expect(failed.failed[item.id] == "Synthetic move failure")
        #expect(FileManager.default.fileExists(atPath: box.path + "/" + entry))

        let removed = DevTools.remove([item], tools: .init(), home: box.path, runner: fake.runner, trash: true,
                                      backend: trash, protections: TrashGate.keepsNothing)
        #expect(removed.removed == [item.id])
        #expect(!FileManager.default.fileExists(atPath: box.path + "/" + entry))
        #expect(!FileManager.default.fileExists(atPath: box.path + "/" + data))
        #expect(FileManager.default.fileExists(atPath: image.path))
        #expect(fake.calls.withLock { $0 }.isEmpty)
    }

    @Test func anAndroidDeviceThatStartedAfterReviewStaysInPlace() throws {
        let box = try Sandbox()
        try write(box, ".android/avd/Example.ini", "path.rel=avd/Example.avd\n")
        try box.folder(".android/avd/Example.avd")
        let fake = Fake(present: [])
        let item = try #require(DevTools.android(home: box.path, toolExists: fake.runner.exists, trash: true).first)
        #expect(item.canRemove)
        try box.file(".android/avd/Example.avd/multiinstance.lock", bytes: 1)
        try box.folder("Trash")
        let result = DevTools.remove([item], tools: .init(), home: box.path, runner: fake.runner, trash: true,
                                     backend: .folder(box.path + "/Trash"), protections: TrashGate.keepsNothing)
        #expect(result.refused == [item.id])
        #expect(try FileManager.default.contentsOfDirectory(atPath: box.path + "/Trash").isEmpty)
    }

    @Test func virtualMachinesAreOnlyShownWithTheirSizes() throws {
        let box = try Sandbox()
        try box.file("Library/Containers/com.utmapp.UTM/Data/Documents/Linux.utm/Data/disk.qcow2", bytes: 30_000)
        try box.file("Parallels/Windows 11.pvm/harddisk.hdd/data", bytes: 30_000)
        try box.file("Virtual Machines.localized/Ubuntu.vmwarevm/disk.vmdk", bytes: 30_000)
        try box.file("VirtualBox VMs/Debian/Debian.vbox", bytes: 3_000)
        try box.file(".tart/vms/builder/disk.img", bytes: 30_000)
        let vms = DevTools.virtualMachines(home: box.path, running: ["prl_client_app"])
        #expect(Set(vms.map(\.name)) == ["Linux", "Windows 11", "Ubuntu", "Debian", "builder"])
        #expect(vms.allSatisfy { $0.handling == .show && $0.removal == nil && ($0.bytes ?? 0) > 0 })
        #expect(vms.first { $0.name == "Windows 11" }?.detail.contains("running") == true)
    }

    /// Several items of one tool go after one reading of its list. When a
    /// command fails the list is read again: an item still on it failed,
    /// and with a list that can't be read nothing more is offered.
    @Test func aToolsListIsReadOncePerRunAndAgainAfterAFailure() throws {
        let docker = "/usr/local/bin/docker"
        let list = [docker, "system", "df", "-v", "--format", "json"]
        let df = list.joined(separator: " ")
        let items = try #require(DevTools.docker(json: Self.dockerDF))
        let chosen = items.filter { $0.canRemove && $0.removal != nil }
        try #require(chosen.count >= 2)
        let (first, second) = (chosen[0], chosen[1])
        func command(_ item: DevTools.Item) -> [String] {
            if case .command(let arguments) = item.removal { return [docker] + arguments }
            return []
        }
        let tools = DevTools.Tools(docker: docker)

        let fake = Fake([df: (0, Self.dockerDF)], present: [docker])
        let done = DevTools.remove([first, second], tools: tools, home: "/var/empty", runner: fake.runner)
        #expect(done.removed == [first.id, second.id])
        #expect(fake.calls.withLock { $0 } == [list, command(first), command(second)])

        // The first command fails and the item is still listed afterwards: it failed, and the next one goes.
        let stillThere = Fake([df: (0, Self.dockerDF), command(first).joined(separator: " "): (1, "Error: in use")], present: [docker])
        let kept = DevTools.remove([first, second], tools: tools, home: "/var/empty", runner: stillThere.runner)
        #expect(kept.failed[first.id] == "Error: in use" && kept.removed == [second.id] && kept.refused.isEmpty)
        #expect(stillThere.calls.withLock { $0 } == [list, command(first), list, command(second)])

        // The list can't be read after the failure: nothing is known to be offered any more.
        let reads = Mutex(0)
        let log = Mutex<[[String]]>([])
        let failedCommand = Array(command(first).dropFirst())
        let unreadable = CommandRunner(run: { exe, arguments in
            log.withLock { $0.append([exe] + arguments) }
            if arguments.first == "system" {
                let read = reads.withLock { count -> Int in
                    count += 1
                    return count
                }
                return read == 1 ? (0, Self.dockerDF) : (1, "")
            }
            return arguments == failedCommand ? (1, "Error: no such object") : (0, "")
        }, exists: { $0 == docker })
        let report = DevTools.remove([first, second], tools: tools, home: "/var/empty", runner: unreadable)
        #expect(report.removed.isEmpty && report.failed.isEmpty && report.refused == [first.id, second.id])
        #expect(log.withLock { $0 } == [list, command(first), list])
    }

    @Test func aRemovalRunsOnlyIfTheFreshInventoryStillOffersIt() throws {
        let docker = "/usr/local/bin/docker"
        let df = "\(docker) system df -v --format json"
        var running = Self.dockerDF.replacingOccurrences(of: #""Names":"db-old","Size":"5.5kB","State":"exited""#,
                                                         with: #""Names":"db-old","Size":"5.5kB","State":"running""#)
        let fake = Fake([df: (0, running)], present: [docker])
        let items = try #require(DevTools.docker(json: Self.dockerDF))
        let old = try #require(items.first { $0.name == "db-old" })
        let tools = DevTools.Tools(docker: docker)
        // Started since the list was made: refused, nothing run but the listing.
        let refused = DevTools.remove([old], tools: tools, home: "/var/empty", runner: fake.runner)
        #expect(refused.removed.isEmpty && refused.refused == [old.id])
        #expect(fake.calls.withLock { $0 } == [[docker, "system", "df", "-v", "--format", "json"]])

        running = Self.dockerDF
        let ok = Fake([df: (0, running)], present: [docker])
        let done = DevTools.remove([old], tools: tools, home: "/var/empty", runner: ok.runner)
        #expect(done.removed == [old.id])
        #expect(ok.calls.withLock { $0 }.last == [docker, "container", "rm", "c2"])
        // A shown item is never removed, whatever is asked.
        let shown = try #require(items.first { $0.name == "pgdata" })
        #expect(DevTools.remove([shown], tools: tools, home: "/var/empty", runner: ok.runner).refused == [shown.id])
    }

    /// Stop between items: what was removed stays removed, the rest isn't
    /// begun, and the count reaches every item it handled.
    @Test func stoppingBetweenItemsLeavesTheLaterItemsUntouched() throws {
        let docker = "/usr/local/bin/docker"
        let df = "\(docker) system df -v --format json"
        let items = try #require(DevTools.docker(json: Self.dockerDF)).filter(\.canRemove)
        try #require(items.count >= 3)
        let tools = DevTools.Tools(docker: docker)

        let whole = DevTools.RemovalProgress(total: items.count)
        let fake = Fake([df: (0, Self.dockerDF)], present: [docker])
        let done = DevTools.remove(items, tools: tools, home: "/var/empty", runner: fake.runner, progress: whole)
        #expect(done.removed == items.map(\.id) && !done.wasStopped)
        #expect(whole.done == whole.total)

        let progress = DevTools.RemovalProgress(total: items.count)
        let calls = Mutex<[[String]]>([])
        let stopsAfterFirst = CommandRunner(run: { exe, args in
            calls.withLock { $0.append([exe] + args) }
            if args.first == "system" { return (0, Self.dockerDF) }
            progress.cancel()
            return (0, "")
        }, exists: { $0 == docker })
        let report = DevTools.remove(items, tools: tools, home: "/var/empty", runner: stopsAfterFirst, progress: progress)
        #expect(report.removed == [items[0].id])
        #expect(report.stopped == items.dropFirst().map(\.id) && report.interrupted.isEmpty && report.refused.isEmpty)
        #expect(calls.withLock { $0 }.count == 2)
        #expect(progress.done == 1)
    }

    /// Stop while a tool's command runs: the command is ended, the item is
    /// interrupted, never removed, and no other item begins.
    @Test func stoppingEndsTheRunningCommand() throws {
        let docker = "/usr/local/bin/docker"
        let items = try #require(DevTools.docker(json: Self.dockerDF)).filter(\.canRemove)
        try #require(items.count >= 2)
        let started = DispatchSemaphore(value: 0)
        let ended = Mutex(false)
        let runner = CommandRunner(run: { _, args in
            args.first == "system" ? (0, Self.dockerDF) : (0, "")
        }, exists: { $0 == docker }, runStoppable: { _, args, stop in
            if args.first == "system" { return (0, Self.dockerDF) }
            started.signal()
            // Held a fixed short time at most: a command that isn't ended finishes.
            for _ in 0..<500 where !stop.isStopped { usleep(10_000) }
            guard stop.isStopped else { return (0, "") }
            ended.withLock { $0 = true }
            return (CommandRunner.stopped, "")
        })
        let progress = DevTools.RemovalProgress(total: items.count)
        let result = Mutex<DevTools.Report?>(nil)
        let replied = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            let r = DevTools.remove(items, tools: DevTools.Tools(docker: docker), home: "/var/empty", runner: runner, progress: progress)
            result.withLock { $0 = r }
            replied.signal()
        }
        try #require(started.wait(timeout: .now() + 5) == .success)
        progress.cancel()
        try #require(replied.wait(timeout: .now() + 10) == .success)
        let report = try #require(result.withLock { $0 })
        #expect(ended.withLock { $0 })
        #expect(report.removed.isEmpty && report.interrupted == [items[0].id])
        #expect(report.stopped == items.dropFirst().map(\.id) && report.failed.isEmpty)
    }
}
