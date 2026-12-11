import Foundation
import PrivilegedKit
import Security
import StorageKit

/// System tasks: what's safe to do as the user runs here, and what needs
/// root runs in MyMole's optional, approved service, or in a one-shot tool
/// after macOS asks for administrator approval. The App Store edition has neither.
@MainActor
@Observable
final class PrivilegedClient {
    enum Failure: LocalizedError, Equatable {
        case unavailable
        case cancelled
        case refused(String)
        case failed(String)
        /// Another system task of this app is under way.
        case busy
        /// MyMole stopped waiting, but the tool may still be running as
        /// root, so what it did isn't known.
        case outcomeUnknown

        var errorDescription: String? {
            switch self {
            case .unavailable: String(localized: "System tasks aren't part of this edition of MyMole.")
            case .cancelled: String(localized: "Administrator access was cancelled, so nothing was changed.")
            case .refused(let why): why
            case .failed(let why): why
            case .busy: String(localized: "Another system task is still running. Wait for it to finish.")
            case .outcomeUnknown: Self.unknownText
            }
        }

        static let unknownText = String(localized: "MyMole stopped waiting for the administrator task, which may still be running. What it changed isn't known yet, so no other system task runs until its completion can be verified.")
    }

    /// A system task is under way: the administrator prompt or the tool.
    /// One at a time, so System Clean, Optimize and uninstall never overlap.
    private(set) var busy = false
    /// Set after MyMole stopped waiting without knowing the task ended.
    /// Cleared only after the service verifies idle, or a one-shot tool exits.
    private(set) var outcomeUnknown = false

    /// The tool's path inside this app, set only where system tasks exist.
    let toolPath: String?
    /// Runs the tool as root; injected so tests never ask for a password.
    private let elevate: @Sendable (_ tool: String, _ argument: String, _ prompt: String) -> (code: Int32, output: String)
    /// Whether a copy of the tool is running; nil when that can't be told.
    private let toolRunning: @Sendable () -> Bool?
    /// How often an unknown outcome is looked at again.
    private let recheckEvery: Duration
    private var watch: Task<Void, Never>?
    #if !APPSTORE
    let helper: HelperServiceController?
    #endif

    init(
        toolPath: String? = PrivilegedClient.bundledTool(),
        elevate: (@Sendable (String, String, String) -> (code: Int32, output: String))? = nil,
        toolRunning: @escaping @Sendable () -> Bool? = { RunningTools.anyNamed(PrivilegedTool.name) },
        recheckEvery: Duration = .seconds(5)
    ) {
        self.toolPath = Edition.current.hasSystemTasks ? toolPath : nil
        self.elevate = elevate ?? Self.adminPrompt
        #if !APPSTORE
        self.helper = elevate == nil ? HelperServiceController.live() : nil
        #endif
        self.toolRunning = toolRunning
        self.recheckEvery = recheckEvery
    }

    var isAvailable: Bool { toolPath != nil }
    var usesApprovedHelper: Bool {
        #if !APPSTORE
        helper?.status == .enabled
        #else
        false
        #endif
    }

    #if !APPSTORE
    /// Injected service and prompt: tests never register a daemon or ask for root.
    init(helper: HelperServiceController, toolPath: String,
         elevate: @escaping @Sendable (String, String, String) -> (code: Int32, output: String),
         toolRunning: @escaping @Sendable () -> Bool? = { false }, recheckEvery: Duration = .seconds(5)) {
        self.helper = helper; self.toolPath = toolPath; self.elevate = elevate
        self.toolRunning = toolRunning; self.recheckEvery = recheckEvery
    }
    #endif

    /// Why no system task may start now, or nil.
    var blocker: String? {
        if outcomeUnknown { return String(localized: "An earlier system task may still be running.") }
        if busy { return String(localized: "Another system task is running.") }
        return nil
    }

    /// Keeps looking until the tool MyMole stopped waiting on has ended, so
    /// the hold lifts by itself instead of waiting for a run it blocks.
    private func watchOutcome() {
        watch?.cancel()
        let every = recheckEvery
        watch = Task { [weak self] in
            while !Task.isCancelled, self?.outcomeUnknown == true {
                try? await Task.sleep(for: every)
                await self?.recheckOutcome()
            }
        }
    }

    /// Looks again whether the tool from a run MyMole stopped waiting on has
    /// ended. It stays unknown while the tool runs or the process list
    /// can't be read.
    func recheckOutcome() async {
        guard outcomeUnknown else { return }
        #if !APPSTORE
        if usedService, let helper {
            if await helper.isIdle() == true { outcomeUnknown = false }
            return
        }
        #endif
        let toolRunning = toolRunning
        if await Task.detached(priority: .utility, operation: { toolRunning() }).value == false { outcomeUnknown = false }
    }

    // MARK: As the user

    /// What the root tasks would do. A check only looks for the programs, so
    /// it needs no password.
    func checkMaintenance(_ tasks: [MaintenanceTask]) async -> [TaskReport] {
        guard isAvailable else { return tasks.map { TaskReport($0, .needsHelper, String(localized: "Not part of this edition.")) } }
        #if SMOKE
        return tasks.filter(\.needsRoot).map { TaskReport($0, .needsHelper, "Administrator operations are simulated in this test build.") }
        #else
        return await Task.detached(priority: .userInitiated) {
            let engine = MaintenanceEngine(role: .root, home: "/var/root")
            return tasks.filter(\.needsRoot).map { engine.check($0) }
        }.value
        #endif
    }

    /// System caches and logs as far as the user can read them; what can't
    /// be read is marked, and measured for real only when removed.
    func scanSystem(progress: ScanProgress = ScanProgress()) async throws -> SystemCleanListing {
        guard isAvailable else { throw Failure.unavailable }
        #if SMOKE
        throw Failure.unavailable
        #else
        return await Self.waiting { SystemCleanRules.list(progress: progress) }
        #endif
    }

    // MARK: As root

    func runMaintenance(_ tasks: [MaintenanceTask]) async throws -> [TaskReport] {
        let reply = try await run(
            .maintenance(tasks: tasks.filter(\.needsRoot).map(\.rawValue), dryRun: false),
            prompt: String(localized: "MyMole needs administrator rights to run system maintenance."))
        guard case .reports(let r) = reply else { throw Failure.failed(String(localized: "The privileged tool gave an unexpected answer.")) }
        return r
    }

    /// Removes `paths`; the tool itself refuses any `keep` protects.
    func removeSystem(_ paths: [String], keep: CleanKeepList = CleanKeepList()) async throws -> RemovalReport {
        let reply = try await run(.removeSystem(paths: paths, keep: keep.paths.sorted()), prompt: String(localized: "MyMole needs administrator rights to delete system caches and logs."))
        guard case .removal(let r) = reply else { throw Failure.failed(String(localized: "The privileged tool gave an unexpected answer.")) }
        return r
    }

    func removeLeftovers(_ paths: [String], appID: String, ids: [String], appPath: String? = nil) async throws -> RemovalReport {
        let reply = try await run(
            .removeLeftovers(paths: paths, appID: appID, ids: ids, appPath: appPath),
            prompt: String(localized: "MyMole needs administrator rights to delete what the app left outside your Library."))
        guard case .removal(let r) = reply else { throw Failure.failed(String(localized: "The privileged tool gave an unexpected answer.")) }
        return r
    }

    func trashApplication(_ app: AppBundle, source: RemovedApp.Source) async throws -> ApplicationTrash.Receipt? {
        #if !APPSTORE
        guard let request = await Task.detached(priority: .userInitiated, operation: {
            ApplicationTrash.Request.capture(app, source: source)
        }).value else { return nil }
        let reply = try await run(.applicationTrash(request, restoring: false),
            prompt: String(localized: "MyMole needs administrator approval to stop \(app.name)'s bundled background agents and move the app to your Trash."))
        guard case .applicationTrash(let receipt) = reply, receipt.request == request,
              receipt.record.original.path == app.path else {
            throw Failure.failed(String(localized: "The app move could not be verified."))
        }
        return receipt
        #else
        return nil
        #endif
    }

    func restoreApplication(_ receipt: ApplicationTrash.Receipt) async throws -> Bool {
        #if !APPSTORE
        let reply = try await run(.applicationTrash(receipt.request, restoring: true),
            prompt: String(localized: "MyMole needs administrator approval to restore the app from your Trash."))
        guard case .applicationTrash(let restored) = reply, restored == receipt else {
            throw Failure.failed(String(localized: "The app restore could not be verified."))
        }
        return true
        #else
        return false
        #endif
    }

    private func run(_ request: PrivilegedRequest, prompt: String) async throws -> PrivilegedReply {
        guard let tool = toolPath else { throw Failure.unavailable }
        guard !busy else { throw Failure.busy }
        busy = true
        defer { busy = false }
        await recheckOutcome()
        guard !outcomeUnknown else { throw Failure.outcomeUnknown }
        let argument = PrivilegedTool.argument(for: PrivilegedEnvelope(request: request))
        let elevate = elevate
        let r: (code: Int32, output: String)
        #if !APPSTORE
        usedService = try await helper?.prepare() == true
        if usedService, let helper {
            r = await helper.perform(argument)
        } else {
            r = await Self.waiting { elevate(tool, argument, prompt) }
        }
        #else
        r = await Self.waiting { elevate(tool, argument, prompt) }
        #endif
        do {
            return try Self.interpret(code: r.code, output: r.output)
        } catch Failure.outcomeUnknown {
            outcomeUnknown = true
            watchOutcome()
            throw Failure.outcomeUnknown
        }
    }

    #if !APPSTORE
    private var usedService = false
    #endif

    /// Runs `work` on a thread of its own. The prompt stays up until it's
    /// answered and the tool runs for as long as its task takes, up to the
    /// time limit: waited for on one of Swift's shared task threads, that
    /// thread would be lost to every other task meanwhile.
    nonisolated static func waiting<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await ScanBudget.onOwnThread(work)
    }

    /// What a run of the tool came to: its reply, or why there's none.
    nonisolated static func interpret(code: Int32, output: String) throws -> PrivilegedReply {
        // Only the prompt is stopped at the time limit; the tool runs as
        // root apart from it and may still be at work.
        if code == CommandRunner.timedOut || code == CommandRunner.stopUnverified { throw Failure.outcomeUnknown }
        // A completed reply can contain the cancellation code in a path.
        if code != 0, output.contains("(-128)") { throw Failure.cancelled }
        guard code == 0, let reply = PrivilegedTool.reply(from: output) else {
            throw Failure.failed(String(localized: "The privileged tool didn't finish (code \(code))."))
        }
        if case .refused(let why) = reply { throw Failure.refused(why) }
        if case .applicationTrashRefusal(let failure) = reply { throw failure }
        return reply
    }

    // MARK: Live

    /// The tool next to the app's own program: a real file, not a link.
    nonisolated static func bundledTool() -> String? {
        guard let dir = Bundle.main.executableURL?.deletingLastPathComponent().path else { return nil }
        let path = dir + "/" + PrivilegedTool.name
        var st = stat()
        guard lstat(path, &st) == 0, st.st_mode & S_IFMT == S_IFREG, Darwin.access(path, X_OK) == 0 else { return nil }
        return path
    }

    #if !APPSTORE
    /// Text as an AppleScript string literal.
    nonisolated static func appleScriptString(_ s: String) -> String {
        "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    /// Authenticated by the signature of the app that is making the request.
    /// A universal tool has one digest covering all its slices.
    struct ApprovedFiles {
        let tool: String
        let language: String
        let strings: String
        let plurals: String

        init?(digests: [String: String], language: String) {
            func digest(_ key: String) -> String? {
                guard let value = digests[key], value.utf8.count == 64,
                      value.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
                return value
            }
            guard let tool = digest(PrivilegedTool.name), !language.isEmpty, language.utf8.count <= 32,
                  language.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || (48...57).contains($0) })
            else { return nil }
            self.tool = tool
            self.language = language
            let table = language + ".lproj/Localizable."
            for key in [table + "strings", table + "stringsdict"] where digests[key] != nil {
                guard digest(key) != nil else { return nil }
            }
            strings = digest(table + "strings") ?? ""
            plurals = digest(table + "stringsdict") ?? ""
        }
    }

    /// The app can change while the administrator prompt is open. Copy only
    /// regular files, bounded in size and time, and authenticate the exact
    /// bytes in the private folder before executing or formatting anything.
    nonisolated static let approvedCommand = """
        set -eu
        umask 077
        dir=$(/usr/bin/mktemp -d /private/tmp/mymole-helper-XXXXXXXX)
        contents="$dir/MyMole.app/Contents"
        tool="$contents/MacOS/MyMoleHelper"
        lang="$contents/Resources/$4.lproj"
        trap '/bin/unlink "$tool" 2>/dev/null || true
              /bin/unlink "$lang/Localizable.strings" 2>/dev/null || true
              /bin/unlink "$lang/Localizable.stringsdict" 2>/dev/null || true
              /bin/unlink "$contents/Info.plist" 2>/dev/null || true
              /bin/rmdir "$lang" "$contents/Resources" "$contents/MacOS" "$contents" "$dir/MyMole.app" "$dir" 2>/dev/null || true' EXIT
        copy_checked() {
            /usr/bin/perl -T -e '
                BEGIN { @INC = grep { m{^/System/Library/Perl/} } @INC; }
                use Fcntl qw(O_RDONLY O_NONBLOCK O_NOFOLLOW);
                use Digest::SHA;
                alarm 30;
                sysopen(my $input, $ARGV[0], O_RDONLY | O_NONBLOCK | O_NOFOLLOW) or exit 1;
                my @info = stat($input);
                exit 1 unless -f $input && $info[7] > 0 && $info[7] <= $ARGV[2];
                my $hash = Digest::SHA->new(256);
                my $total = 0;
                while (1) {
                    my $n = sysread($input, my $chunk, 65536);
                    exit 1 unless defined $n;
                    last unless $n;
                    $total += $n;
                    exit 1 if $total > $info[7];
                    $hash->add($chunk);
                    print STDOUT $chunk or exit 1;
                }
                exit 1 unless close(STDOUT) && $total == $info[7] && $hash->hexdigest eq $ARGV[1];
            ' -- "$1" "$2" "$3" > "$4"
        }
        /bin/mkdir -p "$contents/MacOS" "$lang"
        copy_checked "$1" "$3" 67108864 "$tool"
        source="${1%/MacOS/MyMoleHelper}/Resources/$4.lproj/Localizable"
        if [ -n "$5" ]; then copy_checked "$source.strings" "$5" 8388608 "$lang/Localizable.strings"; fi
        if [ -n "$6" ]; then copy_checked "$source.stringsdict" "$6" 8388608 "$lang/Localizable.stringsdict"; fi
        /bin/chmod 0500 "$tool"
        /usr/bin/codesign --verify --strict --all-architectures "$tool"
        /usr/bin/plutil -create xml1 "$contents/Info.plist"
        /usr/bin/plutil -insert CFBundleExecutable -string MyMoleHelper "$contents/Info.plist"
        /usr/bin/plutil -insert CFBundleDevelopmentRegion -string en "$contents/Info.plist"
        "$tool" "$2"
        """

    nonisolated static func script(tool: String, argument: String, files: ApprovedFiles, prompt: String) -> String {
        let words = ["/bin/sh", "-c", approvedCommand, "MyMole", tool, argument, files.tool, files.language, files.strings, files.plurals]
        let command = words.map { "(quoted form of " + appleScriptString($0) + ")" }.joined(separator: " & \" \" & ")
        return "do shell script " + command + " with prompt " + appleScriptString(prompt)
            + " with administrator privileges without altering line endings"
    }

    nonisolated static func approvedFiles(for path: String) -> ApprovedFiles? {
        guard path == Bundle.main.bundlePath + "/Contents/MacOS/" + PrivilegedTool.name else { return nil }
        var running: SecCode?
        var app: SecStaticCode?
        var info: CFDictionary?
        let strict = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckNestedCode)
        var required: SecRequirement?
        guard SecCodeCopySelf([], &running) == errSecSuccess, let running,
              SecCodeCopyStaticCode(running, [], &app) == errSecSuccess, let app,
              SecStaticCodeCheckValidity(app, strict, nil) == errSecSuccess,
              SecCodeCopySigningInformation(app, [], &info) == errSecSuccess,
              let values = info as? [String: Any],
              let hash = values[kSecCodeInfoUnique as String] as? Data, hash.count == 20,
              let signed = values[kSecCodeInfoPList as String] as? [String: Any],
              let digests = signed["MyMoleHelperDigests"] as? [String: String] else { return nil }
        // Bind the static signature that supplied the manifest to this running process.
        let pin = "cdhash H\"" + hash.map { String(format: "%02x", $0) }.joined() + "\""
        guard SecRequirementCreateWithString(pin as CFString, [], &required) == errSecSuccess, let required,
              SecCodeCheckValidity(running, [], required) == errSecSuccess else { return nil }
        return ApprovedFiles(digests: digests, language: Bundle.main.preferredLocalizations.first ?? "en")
    }

    nonisolated static let adminPrompt: @Sendable (String, String, String) -> (code: Int32, output: String) = { tool, argument, prompt in
        #if SMOKE
        return smokeAnswer(to: argument) ?? (-1, "Administrator execution is disabled in synthetic test builds.")
        #else
        guard let files = approvedFiles(for: tool) else {
            return (0, PrivilegedTool.output(.refused(String(localized: "The privileged tool didn't pass its signature check, so nothing was run. Install MyMole again."))))
        }
        // Removal of a large cache can take a while; a stuck run is stopped.
        return CommandRunner.processes(timeLimit: 30 * 60).run(
            "/usr/bin/osascript", ["-e", script(tool: tool, argument: argument, files: files, prompt: prompt)])
        #endif
    }
    #else
    /// The App Store edition never asks for root: no prompt, no tool.
    nonisolated static let adminPrompt: @Sendable (String, String, String) -> (code: Int32, output: String) = { _, _, _ in (-1, "") }
    #endif
}

#if SMOKE && !APPSTORE
extension PrivilegedClient {
    /// The UI smoke test's own build can stand in for the tool, so what a
    /// failed or unfinished system task shows can be looked at without a
    /// password or root: "fail" answers that nothing could be removed and
    /// where each remainder was left, "timeout" that MyMole stopped
    /// waiting. Nothing is run and nothing is removed.
    nonisolated static func smokeAnswer(to argument: String) -> (code: Int32, output: String)? {
        guard let mode = ProcessInfo.processInfo.environment["MYMOLE_SMOKE_ELEVATE"] else { return nil }
        if mode == "timeout" { return (CommandRunner.timedOut, "") }
        guard mode == "fail", let data = Data(base64Encoded: argument),
            let envelope = try? JSONDecoder().decode(PrivilegedEnvelope.self, from: data)
        else { return nil }
        let paths: [String]
        switch envelope.request {
        case .applicationTrash: return (0, PrivilegedTool.output(.refused("The synthetic administrator operation was cancelled.")))
        case .removeSystem(let p, _), .removeLeftovers(let p, _, _, _): paths = p
        case .maintenance(let tasks, _):
            let reports = tasks.compactMap(MaintenanceTask.init(rawValue:)).map { TaskReport($0, .failed, String(localized: "Stood in for by the smoke test.")) }
            return (0, PrivilegedTool.output(.reports(reports)))
        }
        var report = RemovalReport()
        for p in paths {
            let parent = (p as NSString).deletingLastPathComponent
            report.failed[p] = String(localized: "Part of it couldn't be removed; what was left is kept at \(parent)/.mymole-removing/smoke/\((p as NSString).lastPathComponent).")
        }
        return (0, PrivilegedTool.output(.removal(report)))
    }
}
#endif

