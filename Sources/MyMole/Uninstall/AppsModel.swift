import MyMoleDesign
import AppKit
import PrivilegedKit
import StorageKit
import Observation

/// State of the Uninstall pane: installed apps, and the last uninstall that
/// can be undone. Lives on `AppModel`, so a slow first listing isn't lost
/// when the user switches panes.
@MainActor
@Observable
final class AppsModel {
    typealias Notice = TrashNotice

    /// What an app left system-wide: where it's looked for (empty: the real
    /// system), and the privileged tool that removes it.
    struct SystemSide {
        var base: String
        var isReady: @MainActor () -> Bool
        var remove: @MainActor (_ paths: [String], _ appID: String, _ ids: [String], _ appPath: String) async throws -> RemovalReport
        /// Why the tool can't be asked now, such as another system task.
        var blocker: @MainActor () -> String? = { nil }
        var trashApp: (@MainActor (AppBundle, RemovedApp.Source) async throws -> ApplicationTrash.Receipt?)? = nil
        var restoreApp: (@MainActor (ApplicationTrash.Receipt) async throws -> Bool)? = nil

        static func live(_ privileged: PrivilegedClient) -> SystemSide {
            SystemSide(
                base: "", isReady: { privileged.isAvailable },
                remove: { try await privileged.removeLeftovers($0, appID: $1, ids: $2, appPath: $3) },
                blocker: { privileged.blocker },
                trashApp: { try await privileged.trashApplication($0, source: $1) },
                restoreApp: { try await privileged.restoreApplication($0) })
        }

        /// Looked for in the real system, never removed.
        static let unavailable = SystemSide(base: "", isReady: { false }, remove: { _, _, _, _ in RemovalReport() })
    }

    let projected = OffMain<AppPresentation>(AppPresentation())
    var runningPaths = Set<String>()

    private(set) var apps: [AppBundle] = [] {
        didSet {
            appListRevision &+= 1
            totalBytes = apps.reduce(0) { $0 + $1.bytes }
            let metadata = Self.inventoryMetadata(apps)
            if metadata != lastMetadata {
                lastMetadata = metadata
                inventoryRevision &+= 1
                projected.reset(to: AppPresentation())
            }
        }
    }
    /// Changes with every step of a listing, sizes included: what the grid draws from.
    private(set) var appListRevision: UInt64 = 0
    /// Changes only when an app comes, goes or changes its name, ID, version
    /// or source. An open review or search starts over for this, never for
    /// the sizes that arrive many times a second while the list is measured.
    private(set) var inventoryRevision: UInt64 = 0
    private(set) var loading = false
    private(set) var scannedAt: Date?
    private(set) var isStale = false
    private(set) var uninstalling: Bool {
        get { removal.isRunning }
        set { removal.isRunning = newValue }
    }
    private(set) var authorizingApp: String?
    private let removal = TrashFlow<Run>()
    var notice: Notice? { removal.notice }
    private(set) var undoProblem: Problem?
    private(set) var undoNeedsAutomation = false
    /// System-wide items the last uninstall couldn't delete, and why.
    private(set) var systemProblems: [SystemProblem] = []

    struct SystemProblem: Hashable {
        let path: String
        let reason: String
    }

    func dismissSystemProblems() { systemProblems = [] }

    let home: String
    let folders: [String]
    let ownAppPath: String?
    private let ownAppID: String?
    /// Only the app coordinator can prepare removal of this running copy.
    var prepareSelfRemoval: (@MainActor () async -> String?)?
    var selfRemovalSource: RemovedApp.Source?
    var selfRemovalIdentity: Trasher.Identity?
    private(set) var leftoverProblems: [SystemProblem] = []
    private(set) var appMoveFailures: [String: TrashOutcome.FailureInfo] = [:]
    private(set) var appMoveNeedsAdministrator = Set<String>()
    private(set) var appMoveNeedsAutomation = Set<String>()

    static var ownBundlePath: String? {
        let url = Bundle.main.bundleURL
        return url.pathExtension == "app" ? url.standardizedFileURL.path : nil
    }

    func isSelf(_ app: AppBundle) -> Bool { ownAppPath == app.path && ownAppID != nil && ownAppID == app.bundleID }
    func sharesOwnIdentity(_ app: AppBundle) -> Bool { ownAppPath != nil && ownAppID != nil && ownAppID == app.bundleID }
    private let base: URL
    private let logURL: URL
    /// Uses macOS's Trash operation; authorization UI is at AppKit's discretion.
    private let recycle: @MainActor (URL) async -> TrashOutcome
    private let fallbackRecycle: (@MainActor (URL) async -> TrashOutcome)?
    private let finderTrash: FinderAppTrash?
    /// Owned by the dedicated self-removal coordinator until it resumes or quits.
    var selfRemovalURL: URL?
    private let isRunning: @MainActor (AppBundle) -> Bool
    private let runningSet: @MainActor ([AppBundle]) -> Set<String>
    /// Other copies and editions of the app, wherever they are, so data a
    /// copy outside the Applications folders uses is never offered. Nil when
    /// they couldn't be looked up.
    private let otherCopies: @Sendable (AppBundle) -> [AppBundle]?
    private let system: SystemSide
    private let scanBudget: ScanBudget
    private let identityReaders: AppIdentity.Readers
    private let runtimeRoots: [RuntimeLeftovers.Root]
    /// App copies discovered outside the usual folders. Paths are evidence to
    /// re-read, never cached ownership approval. Missing copies are ignored;
    /// unreadable or redirected copies stop attribution.
    let knownCopies: KnownAppCopies
    @ObservationIgnored private var warmup: ReviewWarmup?
    @ObservationIgnored private let reviewBudget = ScanBudget(slots: 1)
    private var reviewWarmup: ReviewWarmup {
        if let warmup { return warmup }
        let prepared = ReviewWarmup { [weak self] app in
            guard let self else { return ReviewWarmup.Value() }
            return await self.readReviewHints(app)
        }
        warmup = prepared
        return prepared
    }

    private func readReviewHints(_ app: AppBundle) async -> ReviewWarmup.Value {
        async let uninstaller = ownUninstaller(of: app)
        async let mentions = mentions(of: app)
        let result = await (uninstaller, mentions)
        return ReviewWarmup.Value(uninstaller: result.0, mentions: result.1)
    }

    func prepareReview(_ app: AppBundle) {
        guard !app.sizePending, !uninstalling else { return }
        reviewWarmup.prepare(.init(app: app, revision: inventoryRevision))
    }

    func reviewHints(for app: AppBundle) async -> ReviewWarmup.Value {
        await reviewWarmup.value(for: .init(app: app, revision: inventoryRevision))
    }

    func cancelReviewHints(for app: AppBundle) {
        reviewWarmup.cancel(.init(app: app, revision: inventoryRevision))
    }

    func reviewPreview(for app: AppBundle) async -> [LeftoverPreview] {
        let home = home
        let progress = ScanProgress()
        return await withTaskCancellationHandler {
            await Task.detached(priority: .userInitiated) { AppLeftovers.preview(for: app, home: home, progress: progress) }.value
        } onCancel: { progress.cancel() }
    }

    func appMoveSource(for app: AppBundle) async -> RemovedApp.Source? {
        await Task.detached(priority: .userInitiated) { RemovedApp.Source.capture(app) }.value
    }

    func movedInFinder(_ source: RemovedApp.Source) async -> RemovedApp? {
        let home = home
        return await Task.detached(priority: .utility) { source.movedToTrash(home: home) }.value
    }

    func rememberOtherCopies(_ copies: [AppBundle], unreadable: [String] = []) {
        knownCopies.remember(copies)
        knownCopies.rememberUnreadable(unreadable)
    }
    /// The mounted disk image a path is on, if any.
    private let imageOf: @Sendable (String) -> MountedImage?
    /// Ejects the volume mounted at a path; why it didn't, or nil.
    private let eject: @Sendable (String) -> String?
    private var progress: ScanProgress?
    private var listingStarted: ContinuousClock.Instant?
    private var firstAppsRecorded = false
    private var measuredCount = -1
    /// An uninstall that can still be put back: what moved, the app, how
    /// many system items went for good (no Undo brings them back), and the
    /// size of each moved item, by where it was.
    private struct Run: UndoableRun {
        let id: UUID
        var records: [TrashRecord]
        var app: AppBundle?
        var deleted: Int
        var sizes: [String: Int64]
        var administratorMove: ApplicationTrash.Receipt? = nil
        var finderMove: FinderMove? = nil
        var batchID: UUID? = nil
    }

    private struct FinderMove {
        let record: TrashRecord
        let source: RemovedApp.Source
        var location: URL
        var reference: Data? = nil
    }

    /// The history record of the move Undo would put back.
    var undoLogID: UUID? { removal.latestID }
    /// Something from the last move can still be put back, and nothing else runs.
    var canUndo: Bool { removal.canUndo() }
    func canUndo(_ notice: Notice) -> Bool { !uninstalling && removal.canRestore(notice) }
    /// Whether the uninstall of this history record can still be put back.
    func canUndo(run id: UUID) -> Bool { removal.canUndo(id) }
    private let trash: TrashBackend
    /// What the user keeps in other panes: Deep Clean's keep list and the
    /// paths kept in Projects for what goes to the Trash, System Clean's
    /// list for what's deleted system-wide.
    private let protections: UserProtections
    /// Where its uninstalls and Undos wait their turn among every pane's.
    var jobs: TrashJobs {
        get { removal.jobs }
        set { removal.jobs = newValue }
    }
    /// The running Undo, so a caller can wait for it.
    private(set) var undoJob: Task<Void, Never>? {
        get { removal.job }
        set { removal.job = newValue }
    }

    init(
        home: String = Home.path, folders: [String]? = nil, base: URL = AppStore.defaultBase,
        logURL: URL = CleanupLog.defaultURL,
        recycle: (@MainActor ([String]) async -> TrashOutcome)? = nil,
        recycleURL: (@MainActor (URL) async -> TrashOutcome)? = nil,
        fallbackRecycle: (@MainActor (URL) async -> TrashOutcome)? = nil,
        finderTrash: FinderAppTrash? = nil,
        isRunning: (@MainActor (AppBundle) -> Bool)? = nil,
        otherCopies: @escaping @Sendable (AppBundle) -> [AppBundle]? = AppsModel.liveOtherCopies,
        system: SystemSide = .unavailable,
        trash: TrashBackend = .live,
        protections: UserProtections = .live,
        imageOf: @escaping @Sendable (String) -> MountedImage? = { DiskImages.image(holding: $0) },
        eject: @escaping @Sendable (String) -> String? = AppsModel.liveEject,
        scanBudget: ScanBudget = .shared,
        ownAppPath: String? = AppsModel.ownBundlePath,
        ownAppID: String? = Bundle.main.bundleIdentifier,
        identityReaders: AppIdentity.Readers = .live,
        knownCopies: KnownAppCopies = KnownAppCopies(), runtimeRoots: [RuntimeLeftovers.Root] = [], edition: Edition = .current
    ) {
        self.runtimeRoots = runtimeRoots
        self.knownCopies = knownCopies
        self.identityReaders = identityReaders
        self.imageOf = imageOf
        self.eject = eject
        self.trash = trash
        self.protections = protections
        self.home = home
        self.folders = folders ?? AppFinder.defaultFolders(home: home)
        self.base = base
        self.logURL = logURL
        if let recycleURL { self.recycle = recycleURL }
        else if let recycle { self.recycle = { await recycle([$0.path]) } }
        else { self.recycle = { await Self.finderRecycleURLs([$0]) } }
        self.fallbackRecycle = fallbackRecycle ?? (recycle == nil && recycleURL == nil ? Self.foundationRecycle : nil)
        #if SMOKE
        self.finderTrash = finderTrash
        #else
        self.finderTrash = finderTrash ?? (recycle == nil && recycleURL == nil && edition.usesFinderForProtectedApps ? .live : nil)
        #endif
        self.isRunning = isRunning ?? AppsModel.liveIsRunning
        if let isRunning {
            runningSet = { apps in Set(apps.filter(isRunning).map(\.path)) }
        } else {
            runningSet = { RunningAppSnapshot.read().matchingPaths(in: $0) }
        }
        self.otherCopies = otherCopies
        self.system = system
        self.scanBudget = scanBudget
        self.ownAppPath = ownAppPath
        self.ownAppID = ownAppID
        let folders = self.folders
        restoreJob = Task { [weak self] in
            let saved = await Task.detached(priority: .userInitiated) { AppStore.load(folders: folders, base: base) }.value
            self?.restore(saved)
        }
    }

    /// Reading the saved result off the main actor, so a caller can wait for it.
    private(set) var restoreJob: Task<Void, Never>?

    /// Shows the saved list once read, unless a listing has started first.
    private func restore(_ saved: AppStore.Saved?) {
        guard let saved, !loading, scannedAt == nil else { return }
        apps = saved.apps
        scannedAt = saved.date
        isStale = true
    }

    // MARK: Listing

    let fileScans = FileScanJobs()
    private(set) var loadJob: Task<Void, Never>? {
        didSet { fileScans.track(loadJob) }
    }
    private var listingStopped = false

    /// Stops the listing under way; what's listed now stays. With none under
    /// way nothing is stopped, so a Stop meant for other panes' scans leaves
    /// the list following what is installed and removed.
    func stop() {
        if loading { listingStopped = true }
        progress?.cancel()
    }

    /// Live inventory is metadata-only. Existing scans remain timestamped snapshots;
    /// a real install, removal or version change requests one bounded background load.
    func refreshInventoryIfChanged() async {
        guard !loading, !uninstalling, !listingStopped, scannedAt != nil else { return }
        let revision = appListRevision
        let folders = folders
        let previous = apps
        let unreadable = unreadableFolders
        let p = ScanProgress()
        let changed = await withTaskCancellationHandler {
            await Task.detached(priority: .utility) { () -> Bool in
                let current = AppFinder.inventory(in: folders, progress: p)
                guard !p.isCancelled, !current.cancelled else { return false }
                return Self.inventoryMetadata(previous) != Self.inventoryMetadata(current.apps) || current.unreadable != unreadable
            }.value
        } onCancel: { p.cancel() }
        guard !Task.isCancelled, !p.isCancelled, revision == appListRevision,
              !loading, !uninstalling, !listingStopped else { return }
        if changed {
            isStale = true
            load(background: true)
        }
    }

    @ObservationIgnored private var lastMetadata: [InventoryMetadata: Int] = [:]
    private struct InventoryMetadata: Hashable, Sendable {
        let path: String
        let name: String
        let id: String?
        let version: String?
        let store: Bool
    }

    /// Size updates reorder the list. Compare its contents without sorting it
    /// on the main actor or dropping repeated entries.
    nonisolated private static func inventoryMetadata(_ apps: [AppBundle]) -> [InventoryMetadata: Int] {
        var result: [InventoryMetadata: Int] = [:]
        result.reserveCapacity(apps.count)
        for app in apps {
            let item = InventoryMetadata(path: app.path, name: app.name, id: app.bundleID, version: app.version, store: app.fromAppStore)
            result[item, default: 0] += 1
        }
        return result
    }

    func loadIfNeeded() {
        guard !loading, apps.isEmpty || isStale else { return }
        load()
    }

    func load(background: Bool = false) {
        // The list mustn't change under an uninstall or Undo; it's read after.
        guard !uninstalling else {
            loadAfterUninstall = true
            return
        }
        progress?.cancel()
        listingStopped = false
        let p = ScanProgress()
        progress = p
        loading = true
        listingStarted = .now
        firstAppsRecorded = !apps.isEmpty
        measuredCount = -1
        let folders = folders
        let level = PerformanceLevel.inEffect()
        let workers = level.appWorkers(background: background)
        let budget = scanBudget
        let steps = LatestOnly<AppListingStep> { [weak self] step in self?.stepped(step, run: p) }
        loadJob = Task.detached(priority: level.priority(background: background)) { [weak self] in
            let inventory = AppFinder.inventory(in: folders, progress: p)
            steps.send(AppListingStep(apps: inventory.apps, measured: 0))
            guard !p.isCancelled else {
                await self?.loaded(inventory, run: p)
                return
            }
            let found = await budget.walk(background: background, progress: p) {
                AppFinder.measure(inventory, progress: p, workers: workers, onStep: { steps.send($0) })
            }
            await self?.loaded(found, run: p)
        }
    }

    private func recordFirstApps() {
        guard !firstAppsRecorded, !apps.isEmpty, let start = listingStarted else { return }
        firstAppsRecorded = true
        Timings.record(.firstApps, since: start)
    }

    private func stepped(_ step: AppListingStep, run: ScanProgress) {
        guard run === progress, !run.isCancelled, loading, !uninstalling, step.measured >= measuredCount else { return }
        measuredCount = step.measured
        // Saved sizes stay usable while refreshed; a first listing fills in.
        guard scannedAt == nil else { return }
        apps = step.apps
        isStale = true
        recordFirstApps()
    }

    private func loaded(_ found: AppListing?, run: ScanProgress) {
        guard run === progress else { return }
        loading = false
        progress = nil
        guard !uninstalling else {
            loadAfterUninstall = true
            return
        }
        guard !run.isCancelled, let found else { return }
        apps = found.apps
        recordFirstApps()
        if let start = listingStarted { Timings.record(.appListing, since: start) }
        listingStarted = nil
        scannedAt = .now
        isStale = false
        unreadableFolders = found.unreadable
        let folders = folders
        let base = base
        // In the order the listings finished, so an older one never lands last.
        StoreWrites.submit { AppStore.save(found, folders: folders, base: base) }
    }

    /// Folders the last listing couldn't read: apps there aren't shown.
    private(set) var unreadableFolders: [String] = []

    private(set) var totalBytes: Int64 = 0

    // MARK: Uninstalling

    /// A listing started before a removal must never bring its old inventory back.
    private func beginUninstall() {
        undoProblem = nil
        undoNeedsAutomation = false
        if loading {
            progress?.cancel()
            progress = nil
            loading = false
            loadAfterUninstall = true
        }
        self.uninstalling = true
    }

    /// Every installed app that counts when deciding what's `app`'s, or nil
    /// when the other copies couldn't be looked up.
    private func installed(besides app: AppBundle) async -> [AppBundle]? {
        let otherCopies = otherCopies
        let folders = folders
        let discovered = knownCopies
        return await Task.detached(priority: .userInitiated) { () -> [AppBundle]? in
            guard let foundCopies = otherCopies(app) else { return nil }
            let target = URL(fileURLWithPath: app.path).resolvingSymlinksInPath().path
            let copies = foundCopies.filter { URL(fileURLWithPath: $0.path).resolvingSymlinksInPath().path != target }
            // Preserve positive evidence even if another inventory source fails.
            discovered.remember(copies)
            // Metadata only, never sizes. A cached inventory cannot authorize removal.
            guard let fresh = AppFinder.installedNow(in: folders) else { return nil }
            // Foundation and POSIX can spell the same app's parent path
            // differently. Identity comparisons must not invent a second copy.
            var listed = fresh.map { URL(fileURLWithPath: $0.path).resolvingSymlinksInPath().path == target ? app : $0 }
            for copy in copies where !listed.contains(where: { $0.path == copy.path }) {
                // As an owner, by the same reading as the apps in the Applications folders.
                guard let owner = AppFinder.owner(copy.path) else { return nil }
                listed.append(owner)
            }
            return discovered.adding(to: listed)
        }.value
    }

    private struct Ownership: Sendable {
        let installed: [AppBundle]
        let identity: AppIdentity
        let systemIDs: [String]
        let verified: Bool
    }

    private func ownership(of app: AppBundle, discovery: Bool = false, manual: Bool = false) async -> Ownership? {
        let installed = await installed(besides: app)
        guard installed != nil || discovery else { return nil }
        let readers = identityReaders
        let folders = folders
        let discovered = knownCopies
        return await Task.detached(priority: .userInitiated) {
            guard Self.isSameApp(app.path, as: app), !Task.isCancelled else { return nil as Ownership? }
            if let installed, var identity = AppIdentity.owned(for: app, installed: installed, readers: readers) {
                if manual {
                    identity.otherGroupIDs = AppIdentity.possible(for: app, installed: installed, readers: readers).otherGroupIDs
                }
                let ids = Self.systemIDs(of: app, installed: installed, identity: identity)
                return Ownership(installed: installed, identity: identity, systemIDs: ids, verified: true)
            }
            guard discovery else { return nil }
            let listed = installed ?? {
                let target = URL(fileURLWithPath: app.path).resolvingSymlinksInPath().path
                let partial = AppFinder.inventory(in: folders).apps.map {
                    URL(fileURLWithPath: $0.path).resolvingSymlinksInPath().path == target ? app : $0
                }
                return discovered.listing(alongside: partial).apps
            }()
            return Ownership(installed: listed, identity: AppIdentity.possible(for: app, installed: listed, readers: readers),
                             systemIDs: [], verified: false)
        }.value
    }

    /// The uninstaller `app` ships, if any: it should do the uninstalling.
    /// Looked for off the main thread: it lists folders on disk.
    func ownUninstaller(of app: AppBundle) async -> String? {
        let folders = folders
        let support = [home + "/Library/Application Support", system.base + "/Library/Application Support"]
        let roots = (home: home, base: system.base)
        return await Task.detached(priority: .userInitiated) {
            AppFinder.ownUninstaller(of: app, folders: folders, supportFolders: support, vendorRoots: roots)
        }.value
    }

    /// Where the user's shell or tool settings name the app.
    func mentions(of app: AppBundle) async -> [AppMention] {
        let home = home
        return await Task.detached(priority: .userInitiated) { AppMentions.find(for: app, home: home) }.value
    }

    /// What `app` left in the Library, or nil when other copies of it
    /// couldn't be looked up: then nothing is offered.
    func leftovers(for app: AppBundle, deep: Bool = true) async -> [Leftover]? {
        guard let report = await leftoverReport(for: app, deep: deep), report.ownershipVerified else { return nil }
        return report.items
    }

    func leftoverReport(for app: AppBundle, deep: Bool = true) async -> LeftoverListing? {
        guard let ownership = await ownership(of: app, discovery: true) else { return nil }
        return await scanLeftovers(for: app, ownership: ownership, deep: deep)
    }

    struct ReviewReport: Sendable {
        let leftovers: LeftoverListing?
        let system: [SystemLeftover]
    }

    /// User and system discovery share one fresh ownership inventory.
    func reviewReport(for app: AppBundle, onStep: (@Sendable ([Leftover]) -> Void)? = nil) async -> ReviewReport {
        let progress = ScanProgress()
        let budget = reviewBudget
        return await withTaskCancellationHandler {
            let result = await Task.detached(priority: .userInitiated) {
                await budget.run(background: false, progress: progress) {
                    await self.runReviewReport(for: app, progress: progress, onStep: onStep)
                }
            }.value
            return progress.isCancelled ? ReviewReport(leftovers: nil, system: []) : result ?? ReviewReport(leftovers: nil, system: [])
        } onCancel: { progress.cancel() }
    }

    private func runReviewReport(for app: AppBundle, progress: ScanProgress,
                                 onStep: (@Sendable ([Leftover]) -> Void)?) async -> ReviewReport {
        guard !progress.isCancelled, let owner = await ownership(of: app, discovery: true),
              !Task.isCancelled, !progress.isCancelled else {
            return ReviewReport(leftovers: nil, system: [])
        }
        async let shared = owner.verified ? findSystemLeftovers(for: app, ownership: owner) : []
        let report = await scanLeftovers(for: app, ownership: owner, deep: true, parent: progress, onStep: onStep)
        return await ReviewReport(leftovers: report, system: shared)
    }

    private func scanLeftovers(for app: AppBundle, ownership: Ownership, deep: Bool, parent: ScanProgress? = nil,
                              onStep: (@Sendable ([Leftover]) -> Void)? = nil) async -> LeftoverListing? {
        let home = home
        let identityReaders = identityReaders
        guard !Task.isCancelled else { return nil }
        let progress = parent ?? ScanProgress()
        let budget = scanBudget
        let runtimeRoots = runtimeRoots
        return await withTaskCancellationHandler {
            let result = await Task.detached(priority: .userInitiated) {
                await budget.walk(background: false, progress: progress) {
                    var report = AppLeftovers.list(for: app, home: home, installed: ownership.installed, identity: ownership.identity, deep: deep, progress: progress, runtimeRoots: runtimeRoots, onStep: { items in
                        let display = ownership.verified ? items : items.map { item in
                            var item = item; item.evidence = .unverified; return item
                        }
                        onStep?(display)
                    })
                    if !ownership.verified {
                        report = LeftoverListing(items: report.items.map { item in
                            var item = item
                            item.evidence = .unverified
                            return item
                        }, unreadable: report.unreadable, limited: report.limited, cancelled: report.cancelled, ownershipVerified: false)
                    }
                    if !progress.isCancelled, report.items.contains(where: { !$0.canRemove }) {
                        let partial = ownership.verified
                            ? AppIdentity.possible(for: app, installed: ownership.installed, readers: identityReaders)
                            : ownership.identity
                        report.manualReview = ManualLeftoverReview.capture(for: app, home: home, leftovers: report.items,
                            installed: ownership.installed, identity: partial, runtimeRoots: runtimeRoots, stop: { progress.isCancelled })
                    }
                    return report
                }
            }.value
            return progress.isCancelled || Task.isCancelled ? nil : result
        } onCancel: { progress.cancel() }
    }

    func leftovers(for removed: RemovedApp, deep: Bool = true) async -> [Leftover]? {
        guard let report = await leftoverReport(for: removed, deep: deep), report.ownershipVerified else { return nil }
        return report.items
    }

    func leftoverReport(for removed: RemovedApp, deep: Bool = true) async -> LeftoverListing? {
        let home = home
        guard await Task.detached(operation: { removed.isCurrent(home: home) }).value else { return nil }
        return await leftoverReport(for: removed.app, deep: deep)
    }

    /// Bounded metadata discovery; these paths never enter a removal request.
    func relatedComponents(for app: AppBundle) async -> RelatedComponents.Report {
        let home = home
        let base = system.base
        return await Task.detached(priority: .userInitiated) {
            RelatedComponents.find(for: app, home: home, systemBase: base)
        }.value
    }

    /// What's only shown for the app: parts macOS protects or every user
    /// shares, with what to do instead. The App Store edition doesn't ask
    /// macOS for its system extensions.
    func shownComponents(for app: AppBundle) async -> [RelatedComponents.Shown] {
        let home = home
        let base = system.base
        #if APPSTORE
        let runner = CommandRunner(run: { _, _ in (1, "") }, exists: { _ in false })
        #else
        let runner = CommandRunner.processes(timeLimit: 10)
        #endif
        return await Task.detached(priority: .userInitiated) {
            RelatedComponents.shown(for: app, home: home, systemBase: base, runner: runner)
        }.value
    }

    /// Whether system-wide leftovers can be removed now.
    var canRemoveSystemLeftovers: Bool { system.isReady() }

    /// Which of `paths` the user's keep lists protect: Deep Clean's and the
    /// paths kept in Projects, or System Clean's for system-wide items. Nil
    /// when the lists can't be read: nothing is uninstalled then.
    func kept(among paths: [String], system: Bool = false) async -> Set<String>? {
        let protections = protections
        return await Task.detached(priority: .userInitiated) {
            guard let keeps = try? (system ? protections.readSystem() : protections.read()) else { return nil }
            return Set(paths.filter(keeps))
        }.value
    }

    /// What `app` left outside your Library, or none when other copies
    /// couldn't be looked up.
    func systemLeftovers(for app: AppBundle) async -> [SystemLeftover] {
        // macOS's own parts outside the Library are the system's.
        guard !app.isProtected, let ownership = await ownership(of: app) else { return [] }
        return await findSystemLeftovers(for: app, ownership: ownership)
    }

    private func findSystemLeftovers(for app: AppBundle, ownership: Ownership) async -> [SystemLeftover] {
        guard !app.isProtected, !Task.isCancelled else { return [] }
        let base = system.base
        return await Task.detached(priority: .userInitiated) {
            let others = ownership.identity.otherOwnerIDs
            // What another installed app's longer ID names is that app's.
            let origin = app.bundleID.map { SystemLeftovers.Origin(id: $0, path: Self.systemPath(of: app, base: base)) }
            return SystemLeftovers.find(ids: ownership.systemIDs, base: base, app: origin)
                .filter { l in !others.contains { l.name.lowercased() == $0.lowercased() || l.name.lowercased().hasPrefix($0.lowercased() + ".") } }
        }.value
    }

    /// Where the app is on the system volume, as the installer's record names it.
    nonisolated static func systemPath(of app: AppBundle, base: String) -> String {
        let real = URL(fileURLWithPath: app.path).resolvingSymlinksInPath().path
        return !base.isEmpty && real.hasPrefix(base + "/") ? String(real.dropFirst(base.count)) : real
    }

    /// The app's own ID and its helpers', unless another copy is installed
    /// or a helper's ID is an installed app's own.
    nonisolated private static func systemIDs(of app: AppBundle, installed: [AppBundle], identity: AppIdentity) -> [String] {
        guard let id = app.bundleID, !identity.otherOwnerIDs.contains(where: { $0.caseInsensitiveCompare(id) == .orderedSame }) else { return [] }
        let taken = Set(installed.filter { $0.path != app.path }.compactMap(\.bundleID))
        return [id] + identity.helperIDs.filter { !taken.contains($0) }
    }

    /// Manual consent is scoped to the discovery snapshot. Refresh all known
    /// owners after the queue wait too; it never authorizes system deletion.
    private func selectionApproval(of app: AppBundle, leftovers: [Leftover], hasSystem: Bool,
                                   manualReview: ManualLeftoverReview?, identityAt movedApp: AppBundle? = nil) async -> Ownership? {
        let uncertain = leftovers.filter { !$0.canRemove }
        let manual = !uncertain.isEmpty
        guard !manual || (manualReview != nil && !hasSystem && !app.isProtected && !isSelf(app)) else { return nil }
        guard let approved = await ownership(of: movedApp ?? app, discovery: manual, manual: manual),
              approved.verified || (leftovers.allSatisfy { !$0.canRemove } && !hasSystem) else { return nil }
        guard manual else { return approved }
        let home = home
        let roots = runtimeRoots
        let relocated = movedApp?.path
        let valid = await Task.detached(priority: .userInitiated) {
            guard let manualReview, manualReview.matches(app: app, home: home, relocatedTo: relocated) else { return false }
            return uncertain.allSatisfy {
                manualReview.containsUnchanged($0.path)
                    && ManualLeftoverReview.isReviewable($0.path, of: app, home: home, installed: approved.installed, identity: approved.identity, runtimeRoots: roots)
            }
        }.value
        return valid ? approved : nil
    }

    func running(_ app: AppBundle) -> Bool { isRunning(app) }
    func runningPaths(in apps: [AppBundle]) -> Set<String> { runningSet(apps) }

    func refreshedForReview(_ app: AppBundle) async -> AppBundle? {
        let progress = ScanProgress()
        return await withTaskCancellationHandler {
            await Task.detached(priority: .userInitiated) { () -> AppBundle? in
                guard !progress.isCancelled, Self.isSameApp(app.path, as: app),
                      let metadata = AppFinder.metadata(app.path), metadata.bundleID == app.bundleID else { return nil }
                var fresh = AppBundle(path: metadata.path, name: metadata.name, bundleID: metadata.bundleID,
                                      version: metadata.version, bytes: app.bytes, fromAppStore: metadata.fromAppStore)
                fresh.incomplete = app.incomplete
                fresh.sizePending = app.sizePending
                fresh.logicalBytes = app.logicalBytes
                return progress.isCancelled ? nil : fresh
            }.value
        } onCancel: { progress.cancel() }
    }

    func quit(_ app: AppBundle) {
        guard let id = app.bundleID else { return }
        for r in NSRunningApplication.runningApplications(withBundleIdentifier: id) {
            #if SMOKE
            guard let scope = try? SyntheticRun.current(), r.bundleURL?.path.hasPrefix(scope.home + "/Applications/") == true else { continue }
            #endif
            r.terminate()
        }
    }

    enum Result: Equatable {
        case done
        case refused(String)
        case failed(String)
    }

    /// Moves the app, then the chosen leftovers, to the Trash, and has the
    /// privileged tool delete the chosen system-wide ones. A running app is refused;
    /// leftovers only go once the app itself has, and each is checked again
    /// first, the system-wide ones by the tool itself.
    func uninstall(_ app: AppBundle, leftovers: [Leftover], system chosenSystem: [SystemLeftover] = [], manualReview: ManualLeftoverReview? = nil) async -> Result {
        guard !uninstalling else { return .refused(String(localized: "Another uninstall is running.")) }
        beginUninstall()
        defer { finishUninstall() }
        return await performUninstall(app, leftovers: leftovers, system: chosenSystem, manualReview: manualReview)
    }

    /// The caller holds the uninstall across all of its work, including a Finder batch.
    private func performUninstall(
        _ app: AppBundle, leftovers: [Leftover], system chosenSystem: [SystemLeftover] = [],
        manualReview: ManualLeftoverReview? = nil, preMoved: PreMoved? = nil
    ) async -> Result {
        appMoveFailures.removeValue(forKey: app.path)
        appMoveNeedsAdministrator.remove(app.path)
        appMoveNeedsAutomation.remove(app.path)
        guard leftovers.allSatisfy(\.canRemove) || manualReview != nil else { return .refused(String(localized: "Unverified matches are for inspection only. Search again before choosing data to remove.")) }
        let itself = isSelf(app)
        if itself, prepareSelfRemoval == nil || !chosenSystem.isEmpty {
            return .refused(String(localized: "Use Uninstall MyMole in Settings to remove this running copy."))
        }
        leftoverProblems = []
        // Moved by Finder with the rest of its batch, under one approval:
        // checked as every app is before it went, verified in the Trash now.
        // It's in the Trash already, so nothing may refuse before it's recorded.
        if let pre = preMoved {
            let jobs = jobs
            let job = await jobs.begin(.moveToTrash)
            defer { jobs.end(job) }
            guard let moved = await movedInFinder(pre.source), moved.app.path == pre.record.trashed.path else {
                return .failed(String(localized: "\(app.name) was moved by Finder, but couldn't be found in the Trash as the same app. Its data stayed."))
            }
            job.record(.moveToTrash, done: [app.path], failed: [:], refused: [])
            var named = Set<String>()
            let leftovers = leftovers.filter { named.insert($0.path).inserted }
            let approved = leftovers.isEmpty ? nil
                : await selectionApproval(of: app, leftovers: leftovers, hasSystem: false, manualReview: manualReview, identityAt: moved.app)
            return await completeUninstall(app, leftovers: leftovers, system: [], manualReview: manualReview, approved: approved,
                                           appRecord: pre.record, administratorMove: nil,
                                           finderMove: FinderMove(record: pre.record, source: pre.source, location: pre.record.trashed),
                                           itself: false, job: job)
        }
        if app.isProtected { return .refused(String(localized: "\(app.name) is part of macOS.")) }
        if !itself, isRunning(app) { return .refused(String(localized: "\(app.name) is open. Quit it first.")) }
        if await ownUninstaller(of: app) != nil { return .refused(String(localized: "\(app.name) comes with its own uninstaller. Use that instead.")) }
        // A leftover named twice goes once.
        var named = Set<String>()
        let leftovers = leftovers.filter { named.insert($0.path).inserted }
        // The app goes to Finder's Trash, so it's cleared through the gate
        // first: still the same app, and not kept in another pane.
        if let why = await refusal(for: app) { return .refused(why) }
        let needsOwnership = !leftovers.isEmpty || !chosenSystem.isEmpty
        if needsOwnership, await selectionApproval(of: app, leftovers: leftovers, hasSystem: !chosenSystem.isEmpty, manualReview: manualReview) == nil {
            return .refused(String(localized: "Ownership of \(app.name)'s leftovers couldn't be verified. Untick them to move only the app."))
        }
        if !chosenSystem.isEmpty && !system.isReady() {
            return .refused(String(localized: "System-wide leftovers can't be removed in this edition. Untick them to go on."))
        }
        if !chosenSystem.isEmpty, let why = system.blocker() {
            return .refused(String(localized: "\(why) Try again once it's done, or untick the system-wide leftovers."))
        }
        // The lookups take a while: it must still be closed.
        if !itself, isRunning(app) { return .refused(String(localized: "\(app.name) is open. Quit it first.")) }
        if itself, let why = await prepareSelfRemoval?() { return .refused(why) }

        // From here on one job: the app, its leftovers and the system part,
        // after any move or Undo of another pane and before the next.
        let jobs = jobs
        let job = await jobs.begin(.moveToTrash)
        defer { jobs.end(job) }
        if job.isStopped { return .refused(String(localized: "Stopped before anything was moved.")) }
        // Its turn may have come much later, after another pane's move or
        // Undo: cleared again right before Finder recycles it.
        if let why = await refusal(for: app) { return .refused(why) }
        if !itself, isRunning(app) { return .refused(String(localized: "\(app.name) is open. Quit it first.")) }
        // Read identities while the app is still present, after the queue wait.
        var approved = needsOwnership ? await selectionApproval(of: app, leftovers: leftovers, hasSystem: !chosenSystem.isEmpty, manualReview: manualReview) : nil
        if needsOwnership, approved == nil {
            return .refused(String(localized: "Ownership changed or couldn't be verified while waiting. Nothing was uninstalled."))
        }
        if needsOwnership, let why = await refusal(for: app) { return .refused(why) }
        if job.isStopped { return .refused(String(localized: "Stopped before anything was moved.")) }
        if !itself, isRunning(app) { return .refused(String(localized: "\(app.name) is open. Quit it first.")) }
        let sourceProof = itself && selfRemovalSource != nil ? selfRemovalSource : await appMoveSource(for: app)
        if itself, let frozen = selfRemovalIdentity, sourceProof?.originalIdentity != frozen {
            return .refused(String(localized: "The app changed after the review. Nothing was moved."))
        }
        if let sourceProof, !(await sourceIsCurrent(sourceProof)) {
            return .refused(String(localized: "The app changed after the review. Nothing was moved."))
        }
        if let why = await refusal(for: app) { return .refused(why) }
        if job.isStopped || (!itself && isRunning(app)) { return .refused(String(localized: "The move was stopped or the app started. Nothing was moved.")) }
        // Locked in Finder: unlocked to move, locked again if it stays.
        let appLocked = Locks.isLocked(app.path)
        if appLocked, sourceProof == nil { return .refused(String(localized: "The app changed before it could be unlocked. Refresh the review.")) }
        if appLocked, !Locks.unlock(app.path) {
            return .failed(String(localized: "\(app.name) is locked, and MyMole couldn't unlock it."))
        }
        let source = itself ? selfRemovalURL : nil
        let sourceURL = source ?? URL(fileURLWithPath: app.path)
        var appOutcome = await recycle(sourceURL)
        var administratorMove: ApplicationTrash.Receipt?
        var finderMove: FinderMove?
        // Both APIs use the user's Trash and normal permissions. An AppKit
        // denial can be retried through Foundation only for the same object,
        // after fresh protections, ownership, running-state and stop checks.
        if let fallbackRecycle, appOutcome.moved.isEmpty,
           appOutcome.failureInfo[app.path]?.permissionDenied == true, let sourceProof,
           await sourceIsCurrent(sourceProof), await refusal(for: app) == nil {
            let refreshed = needsOwnership ? await selectionApproval(of: app, leftovers: leftovers, hasSystem: !chosenSystem.isEmpty, manualReview: manualReview) : nil
            if (!needsOwnership || refreshed != nil), !job.isStopped,
               (itself || !isRunning(app)), await refusal(for: app) == nil,
               await sourceIsCurrent(sourceProof), !job.isStopped, (itself || !isRunning(app)) {
                approved = refreshed
                appOutcome = await fallbackRecycle(sourceURL)
            }
        }
        // Offer the optional helper before Finder can show a second, unrelated
        // authorization prompt. Ineligible apps return nil and can still use Finder.
        if !itself, appOutcome.moved.isEmpty, appOutcome.failureInfo[app.path]?.permissionDenied == true,
           let sourceProof, let trashApp = system.trashApp, system.isReady(), system.blocker() == nil,
           await sourceIsCurrent(sourceProof), await refusal(for: app) == nil {
            let refreshed = needsOwnership ? await selectionApproval(of: app, leftovers: leftovers, hasSystem: !chosenSystem.isEmpty, manualReview: manualReview) : nil
            if (!needsOwnership || refreshed != nil), !job.isStopped, !isRunning(app),
               await refusal(for: app) == nil, await sourceIsCurrent(sourceProof), !job.isStopped, !isRunning(app) {
                authorizingApp = app.path
                defer { authorizingApp = nil }
                do {
                    administratorMove = try await trashApp(app, sourceProof)
                    authorizingApp = nil
                    if let receipt = administratorMove {
                        guard receipt.request.path == app.path, receipt.request.bundleID == app.bundleID,
                              receipt.request.identity == sourceProof.originalIdentity,
                              receipt.record.original.path == app.path,
                              receipt.record.trashed.path == home + "/.Trash/" + receipt.request.trashName,
                              await Task.detached(priority: .userInitiated, operation: { [home] in receipt.isInTrash(home: home) }).value else {
                            return .failed(String(localized: "The administrator move could not be verified. No app data was moved."))
                        }
                        appOutcome = TrashOutcome(moved: [receipt.record], failed: [])
                        if needsOwnership {
                            let movedApp = AppBundle(path: receipt.record.trashed.path, name: app.name,
                                bundleID: app.bundleID, version: app.version, bytes: app.bytes, fromAppStore: app.fromAppStore)
                            approved = await selectionApproval(of: app, leftovers: leftovers, hasSystem: !chosenSystem.isEmpty,
                                                               manualReview: manualReview, identityAt: movedApp)
                        }
                    }
                } catch {
                    job.record(.moveToTrash, done: [], failed: [app.path: error.localizedDescription], refused: [])
                    appMoveFailures[app.path] = .init(error, area: .uninstall)
                    return .failed(error.localizedDescription)
                }
            }
        }
        if let finderTrash, appOutcome.moved.isEmpty,
           appOutcome.failureInfo[app.path]?.permissionDenied == true, let sourceProof,
           !job.isStopped, (itself || !isRunning(app)), await sourceIsCurrent(sourceProof), await refusal(for: app) == nil {
            authorizingApp = app.path
            defer { authorizingApp = nil }
            let permission = await finderTrash.authorize()
            if permission == noErr {
                let refreshed = needsOwnership ? await selectionApproval(of: app, leftovers: leftovers, hasSystem: !chosenSystem.isEmpty, manualReview: manualReview) : nil
                if (!needsOwnership || refreshed != nil), !job.isStopped, (itself || !isRunning(app)),
                   await refusal(for: app) == nil, await sourceIsCurrent(sourceProof), !job.isStopped, (itself || !isRunning(app)) {
                    approved = refreshed
                    let protections = protections
                    let status = await finderTrash.move(.init(source: sourceURL, stillCurrent: {
                        guard !job.isStopped, sourceProof.isAtOriginalPath,
                              let kept = try? protections.read() else { return false }
                        return !kept(app.path)
                    }))
                    let moved = await movedInFinder(sourceProof)
                    if let moved {
                        let record = TrashRecord(original: sourceURL, trashed: URL(fileURLWithPath: moved.app.path))
                        appOutcome = TrashOutcome(moved: [record], failed: [])
                        finderMove = FinderMove(record: record, source: sourceProof, location: record.trashed)
                        if needsOwnership {
                            approved = await selectionApproval(of: app, leftovers: leftovers, hasSystem: !chosenSystem.isEmpty,
                                                               manualReview: manualReview, identityAt: moved.app)
                        }
                    } else {
                        let error = FinderAppTrash.failure(status == noErr ? FinderAppTrash.unverified : status)
                        appOutcome = TrashOutcome(moved: [], failed: [(app.path, error.localizedDescription)],
                                                  failureInfo: [app.path: .init(error, area: .uninstall)])
                        if status == FinderAppTrash.automationDenied || status == FinderAppTrash.consentRequired {
                            appMoveNeedsAutomation.insert(app.path)
                        }
                    }
                }
            } else {
                let error = FinderAppTrash.failure(permission)
                appOutcome = TrashOutcome(moved: [], failed: [(app.path, error.localizedDescription)],
                                          failureInfo: [app.path: .init(error, area: .uninstall)])
                if permission == FinderAppTrash.automationDenied || permission == FinderAppTrash.consentRequired {
                    appMoveNeedsAutomation.insert(app.path)
                }
            }
        }
        if appLocked, appOutcome.moved.isEmpty, let sourceProof, await sourceIsCurrent(sourceProof) { Locks.lock(app.path) }
        job.record(.moveToTrash, done: appOutcome.moved.map(\.original.path),
                   failed: Dictionary(appOutcome.failed.map { ($0.path, $0.reason) }, uniquingKeysWith: { a, _ in a }), refused: [])
        guard var appRecord = appOutcome.moved.first else {
            appMoveFailures[app.path] = appOutcome.failureInfo[app.path]
            if appOutcome.failureInfo[app.path]?.permissionDenied == true, let sourceProof,
               await Task.detached(priority: .userInitiated, operation: { ApplicationTrash.Request.isEligible(app, source: sourceProof) }).value {
                appMoveNeedsAdministrator.insert(app.path)
            }
            return .failed(
                appOutcome.failed.first.map { String(localized: "\(app.name) wasn't moved: \($0.reason)") }
                    ?? String(localized: "\(app.name) wasn't moved."))
        }
        if administratorMove == nil, finderMove == nil, appRecord.trashedIdentity == nil, let sourceProof {
            appRecord.trashedIdentity = sourceProof.originalIdentity
        }
        return await completeUninstall(app, leftovers: leftovers, system: chosenSystem, manualReview: manualReview, approved: approved,
                                       appRecord: appRecord, administratorMove: administratorMove, finderMove: finderMove, itself: itself, job: job)
    }

    /// The app has gone to the Trash: its leftovers follow, each checked
    /// again, then the system part, the history record and the notice.
    private func completeUninstall(
        _ app: AppBundle, leftovers: [Leftover], system chosenSystem: [SystemLeftover], manualReview: ManualLeftoverReview?,
        approved: Ownership?, appRecord: TrashRecord, administratorMove: ApplicationTrash.Receipt?, finderMove: FinderMove?,
        itself: Bool, job: TrashJob
    ) async -> Result {
        let home = home
        let backend = trash.unlockingLocked()
        let runtimeRoots = runtimeRoots
        let protections = protections
        // What the deeper search found is checked again by its own rules; the rest by the usual ones.
        let loose = Set(leftovers.filter { $0.evidence == .loose }.map(\.path))
        let uncertain = Set(leftovers.filter { !$0.canRemove }.map(\.path))
        let movingApproval = approved
        let rest = await Task.detached(priority: .userInitiated) {
            // A leftover kept in Deep Clean or in Projects stays, as it would there.
            job.moveToTrash(leftovers.map(\.path), through: TrashGate(still: { path in
                guard let approved = movingApproval else { return false }
                if uncertain.contains(path) {
                    return manualReview?.containsUnchanged(path) == true
                        && ManualLeftoverReview.isReviewable(path, of: app, home: home, installed: approved.installed, identity: approved.identity, runtimeRoots: runtimeRoots)
                }
                return AppLeftovers.isStillLeftover(path, of: app, home: home, installed: approved.installed, identity: approved.identity, deep: loose.contains(path), runtimeRoots: runtimeRoots)
            }, protections: { try protections.read() }), backend: backend)
        }.value

        leftoverProblems = rest.failed.map { SystemProblem(path: $0.path, reason: $0.reason) }

        var systemReport = RemovalReport()
        var systemError: String?
        var systemKept: [String] = []
        if !chosenSystem.isEmpty, approved == nil {
            systemError = String(localized: "App ownership could not be revalidated after the move. System files stayed in place.")
        } else if !chosenSystem.isEmpty, let id = app.bundleID {
            // What System Clean's keep list protects is never sent to the
            // tool; a list that can't be read stops the system part whole.
            let keeps = await Task.detached(priority: .userInitiated) { try? protections.readSystem() }.value
            if let keeps {
                let paths = chosenSystem.map(\.path)
                systemKept = paths.filter(keeps)
                let going = paths.filter { !keeps($0) }
                if !going.isEmpty, job.isStopped {
                    // A quit stopped the job: the part that can't be undone isn't begun.
                    systemError = String(localized: "Stopped before anything was moved.")
                } else if !going.isEmpty {
                    do {
                        systemReport = try await system.remove(going, id, approved?.systemIDs ?? [], Self.systemPath(of: app, base: system.base))
                        job.record(.deleteForGood, done: systemReport.removed, failed: systemReport.failed, refused: systemReport.refused)
                    } catch {
                        systemError = Problem(.uninstall, error).description
                    }
                }
            } else {
                systemError = String(localized: "System Clean's keep list couldn't be read, so nothing system-wide was removed.")
            }
        }
        let systemFailed = systemError == nil
            ? systemReport.failed.count + systemReport.refused.count + systemKept.count : chosenSystem.count
        // Each one that stayed, with why and, when removal stopped part-way, where what's left is now.
        systemProblems = systemError.map { e in chosenSystem.map { SystemProblem(path: $0.path, reason: e) } }
            ?? (systemReport.failed.sorted { $0.key < $1.key }.map { SystemProblem(path: $0.key, reason: $0.value) }
                + systemReport.refused.map { SystemProblem(path: $0, reason: String(localized: "Refused by the rules.")) }
                + systemKept.map { SystemProblem(path: $0, reason: String(localized: "On System Clean's keep list.")) })

        apps.removeAll { $0.path == app.path }
        let moved = Set(rest.moved.map(\.original.path))
        let bytes = app.bytes + leftovers.filter { moved.contains($0.path) }.reduce(0) { $0 + $1.bytes } + systemReport.bytes
        // System parts are deleted for good and kept apart: no Undo brings them back.
        let record = CleanupRecord(
            source: CleanupSource.uninstall.rawValue, items: 1 + rest.moved.count, bytes: bytes,
            failed: rest.failed.count + systemFailed, deleted: systemReport.removed.count)
        // Writing our own history after its folder moved would recreate it.
        if !itself { CleanupLog.submit(record, to: logURL) }
        if itself { loadAfterUninstall = false }
        removal.shelf.add(Run(
            id: record.id, records: [appRecord] + rest.moved, app: app, deleted: systemReport.removed.count,
            sizes: Dictionary(
                [(app.path, app.bytes)] + leftovers.filter { moved.contains($0.path) }.map { ($0.path, $0.bytes) },
                uniquingKeysWith: { a, _ in a }), administratorMove: administratorMove, finderMove: finderMove, batchID: activeBatchID))
        if activeBatchID != nil { return .done }
        var text = rest.moved.isEmpty
            ? String(localized: "Moved \(app.name) (\(fmt(bytes))) to the Trash")
            : String(localized: "Moved \(app.name) and \(rest.moved.count) leftovers (\(fmt(bytes))) to the Trash")
        if !rest.failed.isEmpty { text += String(localized: " · \(rest.failed.count) couldn't be moved") }
        let deleted = systemReport.removed.count
        if deleted > 0 { text += String(localized: " · \(deleted) system items deleted for good") }
        if systemFailed > 0 { text += String(localized: " · \(systemFailed) system items stayed") }
        show(Notice(text: text, canUndo: true, undoTarget: .run(record.id)))
        return .done
    }

    /// Resets `app`: the chosen leftovers (settings, caches, data) go to the
    /// Trash and the app stays, so it starts over as on its first launch.
    /// Refused while it runs; each leftover is checked again first, as for
    /// an uninstall, and Undo puts them back.
    func reset(_ app: AppBundle, leftovers: [Leftover], manualReview: ManualLeftoverReview? = nil) async -> Result {
        appMoveFailures.removeValue(forKey: app.path)
        appMoveNeedsAutomation.remove(app.path)
        return await moveLeftovers(of: app, leftovers: leftovers, removed: nil, manualReview: manualReview)
    }

    func cleanRemovedApp(_ removed: RemovedApp, leftovers: [Leftover], manualReview: ManualLeftoverReview? = nil) async -> Result {
        await moveLeftovers(of: removed.app, leftovers: leftovers, removed: removed, manualReview: manualReview)
    }

    private func moveLeftovers(of app: AppBundle, leftovers: [Leftover], removed: RemovedApp?, manualReview: ManualLeftoverReview?) async -> Result {
        guard leftovers.allSatisfy(\.canRemove) || manualReview != nil else { return .refused(String(localized: "Unverified matches are for inspection only. Search again before choosing data to remove.")) }
        guard !uninstalling else { return .refused(String(localized: "Another uninstall is running.")) }
        beginUninstall()
        defer {
            uninstalling = false
            startLoadAfterUninstall()
        }
        // An app that's part of macOS may be reset too: only its caches,
        // parts and settings are found and allowed (`AppLeftovers.mayOffer`).
        if isRunning(app) { return .refused(String(localized: "\(app.name) is open. Quit it first.")) }
        var named = Set<String>()
        let leftovers = leftovers.filter { named.insert($0.path).inserted }
        guard !leftovers.isEmpty else {
            return .refused(removed == nil ? String(localized: "Choose what to reset.") : String(localized: "Choose at least one leftover."))
        }
        let jobs = jobs
        let job = await jobs.begin(.moveToTrash)
        defer { jobs.end(job) }
        if job.isStopped { return .refused(String(localized: "Stopped before anything was moved.")) }
        // Its turn may have come later: it must still be closed.
        if isRunning(app) { return .refused(String(localized: "\(app.name) is open. Quit it first.")) }
        let home = home
        if let removed {
            let current = await Task.detached(priority: .userInitiated) { removed.isCurrent(home: home) }.value
            guard current else {
                return .refused(String(localized: "The app in the Trash changed or was restored. Choose it again before cleaning its leftovers."))
            }
        }
        guard let approved = await selectionApproval(of: app, leftovers: leftovers, hasSystem: false, manualReview: manualReview) else {
            return .refused(removed == nil
                ? String(localized: "Ownership of \(app.name)'s leftovers couldn't be verified, so nothing was reset.")
                : String(localized: "Ownership of \(app.name)'s leftovers couldn't be verified, so nothing was moved."))
        }
        if job.isStopped { return .refused(String(localized: "Stopped before anything was moved.")) }
        guard await Task.detached(priority: .userInitiated, operation: { Self.isSameApp(app.path, as: app) }).value else {
            return .refused(String(localized: "\(app.name) changed since the list was made. Reload and try again."))
        }
        if job.isStopped { return .refused(String(localized: "Stopped before anything was moved.")) }
        if isRunning(app) { return .refused(String(localized: "\(app.name) is open. Quit it first.")) }
        let (backend, protections) = (trash.unlockingLocked(), protections)
        let runtimeRoots = runtimeRoots
        let loose = Set(leftovers.filter { $0.evidence == .loose }.map(\.path))
        let uncertain = Set(leftovers.filter { !$0.canRemove }.map(\.path))
        let rest = await Task.detached(priority: .userInitiated) {
            job.moveToTrash(leftovers.map(\.path), through: TrashGate(still: { path in
                guard removed?.isCurrent(home: home) ?? true else { return false }
                if uncertain.contains(path) {
                    return manualReview?.containsUnchanged(path) == true
                        && ManualLeftoverReview.isReviewable(path, of: app, home: home, installed: approved.installed, identity: approved.identity, runtimeRoots: runtimeRoots)
                }
                return AppLeftovers.isStillLeftover(path, of: app, home: home, installed: approved.installed, identity: approved.identity, deep: loose.contains(path), runtimeRoots: runtimeRoots)
            }, protections: { try protections.read() }), backend: backend)
        }.value
        let moved = Set(rest.moved.map(\.original.path))
        let gone = leftovers.filter { moved.contains($0.path) }
        let bytes = gone.reduce(0) { $0 + $1.bytes }
        let record = CleanupRecord(source: removed == nil ? Self.resetSource : OrphansModel.source, items: gone.count, bytes: bytes, failed: rest.failed.count)
        CleanupLog.submit(record, to: logURL)
        guard !rest.moved.isEmpty else {
            let reason = rest.failed.first?.reason
            return .failed(removed == nil
                ? reason.map { String(localized: "Nothing was reset: \($0)") } ?? String(localized: "Nothing was reset.")
                : reason.map { String(localized: "Nothing was moved: \($0)") } ?? String(localized: "Nothing was moved."))
        }
        removal.shelf.add(Run(
            id: record.id, records: rest.moved, app: nil, deleted: 0,
            sizes: Dictionary(gone.map { ($0.path, $0.bytes) }, uniquingKeysWith: { a, _ in a })))
        var text = removed == nil
            ? String(localized: "Reset \(app.name): moved \(gone.count) items (\(fmt(bytes))) to the Trash")
            : String(localized: "Moved \(gone.count) leftovers of \(app.name) (\(fmt(bytes))) to the Trash")
        if !rest.failed.isEmpty { text += String(localized: " · \(rest.failed.count) couldn't be moved") }
        show(Notice(text: text, canUndo: true, undoTarget: .run(record.id)))
        return .done
    }

    /// The history's name for a reset.
    static let resetSource = CleanupSource.reset.rawValue

    /// Why `app` can't go to the Trash as it is now, or nil: it must still
    /// be the app that was listed, outside the protected locations, and not
    /// kept in another pane, with the keep lists readable.
    private func refusal(for app: AppBundle) async -> String? {
        let protections = protections
        let cleared = await Task.detached(priority: .userInitiated) {
            Trasher.clear([app.path], through: TrashGate(still: { Self.isSameApp($0, as: app) }, protections: { try protections.read() }))
        }.value
        guard let why = cleared.refused.first?.reason else { return nil }
        switch why {
        case .protectedLocation: return String(localized: "\(app.name) is in a protected location.")
        case .kept: return String(localized: "\(app.name) is on one of your keep lists, or holds something that is, so it stays.")
        case .protectionsUnreadable: return String(localized: "Your keep lists couldn't be read, so nothing was moved.")
        default: return String(localized: "\(app.name) changed since the list was made. Reload and try again.")
        }
    }

    /// Puts an uninstall back, off the main thread: the one of history
    /// record `id`, or the latest.
    @discardableResult
    func undoUninstall(run id: UUID? = nil) -> Task<Void, Never>? {
        guard !uninstalling, let run = removal.runToRestore(id) else { return nil }
        beginUninstall()
        undoJob = Task {
            _ = await putBack(run.id, announce: true)
            uninstalling = false
            startLoadAfterUninstall()
        }
        return undoJob
    }

    /// Puts back what's left of run `id`, while `uninstalling` is held;
    /// how many came back and how many didn't.
    private func putBack(_ id: UUID, announce: Bool) async -> (restored: Int, failed: Int) {
        guard let run = removal.runToRestore(id) else { return (0, 0) }
        let records = run.records
        let administratorMove = run.administratorMove
        let finderMove = run.finderMove
        let job = await jobs.begin(.putBack)
        defer { jobs.end(job) }
        // A Finder receipt must be checked before any normal restore: a new
        // item in its old Trash slot must never be restored as the removed app.
        let ordinary = records.filter { $0 != finderMove?.record }
        var failed = await Task.detached(priority: .userInitiated) { job.putBack(ordinary) }.value
        if let finderMove, records.contains(finderMove.record) {
            if await restoreFinderMove(finderMove, run: id, job: job) {
                job.record(.putBack, done: [finderMove.record.original.path], failed: [:], refused: [])
            } else {
                failed.append(finderMove.record)
                job.record(.putBack, done: [], failed: [finderMove.record.original.path: String(localized: "Couldn't be put back")], refused: [])
            }
        }
        if let receipt = administratorMove, failed.contains(receipt.record), let restore = system.restoreApp {
            do {
                if try await restore(receipt) {
                    failed.removeAll { $0 == receipt.record }
                    job.record(.putBack, done: [receipt.record.original.path], failed: [:], refused: [])
                }
            } catch { /* Keep the verified receipt available for another explicit Undo. */ }
        }
        // Finder can have supplied a new location or reference during this attempt.
        let current = removal.shelf.run(id) ?? run
        return applyUndo(TrashRestoration(current, failed: failed), to: current, announce: announce)
    }

    private func restoreFinderMove(_ receipt: FinderMove, run: UUID, job: TrashJob) async -> Bool {
        let home = home
        let alreadyBack = await Task.detached(priority: .userInitiated) { receipt.source.isAtOriginalPath }.value
        if alreadyBack { return true }
        let valid = await Task.detached(priority: .userInitiated) {
            receipt.source.canRestore(receipt.record, from: receipt.location.path, home: home)
        }.value
        var status = FinderAppTrash.changed
        if valid, let finderTrash, let restore = finderTrash.restore {
            authorizingApp = receipt.record.original.path
            defer { authorizingApp = nil }
            status = await finderTrash.authorize()
            if status == noErr {
                guard await Task.detached(priority: .userInitiated, operation: {
                    receipt.source.canRestore(receipt.record, from: receipt.location.path, home: home)
                }).value else {
                    undoProblem = Problem(.uninstall, FinderAppTrash.restoreFailure(FinderAppTrash.changed))
                    return false
                }
                let reply = await restore(.init(source: receipt.location, destination: receipt.record.original, reference: receipt.reference, stillCurrent: { url in
                    receipt.source.canRestore(receipt.record, from: url.path, home: home)
                }))
                status = reply.status == noErr ? FinderAppTrash.unverified : reply.status
                if let location = reply.location,
                   await Task.detached(priority: .userInitiated, operation: {
                       receipt.source.restoreLocationIsCurrent(location.path, record: receipt.record, home: home)
                   }).value {
                    removal.shelf.update(run) {
                        $0.finderMove?.location = location
                        $0.finderMove?.reference = reply.reference
                    }
                }
            }
        } else if valid, receipt.location.path == receipt.record.trashed.path {
            // Injected adapters can omit Finder restoration. The ordinary
            // path still requires this receipt's identity before and after.
            _ = await Task.detached(priority: .userInitiated) { job.putBack([receipt.record]) }.value
            status = FinderAppTrash.unverified
        }
        if await Task.detached(priority: .userInitiated, operation: { receipt.source.isAtOriginalPath }).value { return true }
        undoNeedsAutomation = status == FinderAppTrash.automationDenied || status == FinderAppTrash.consentRequired
        undoProblem = Problem(.uninstall, FinderAppTrash.restoreFailure(status))
        return false
    }

    /// A listing asked for while an uninstall or Undo ran.
    private var loadAfterUninstall = false

    private func finishUninstall() {
        uninstalling = false
        startLoadAfterUninstall()
    }

    private func startLoadAfterUninstall() {
        guard loadAfterUninstall else { return }
        loadAfterUninstall = false
        load()
    }

    @discardableResult
    private func applyUndo(_ result: TrashRestoration, to run: Run, announce: Bool) -> (restored: Int, failed: Int) {
        let failed = result.failed
        let failedPaths = result.failedPaths
        if let app = run.app, !failedPaths.contains(app.path) {
            apps = (apps + [app]).sorted { $0.bytes > $1.bytes }
        }
        let restored = result.restoredPaths.count
        result.record(bytes: result.restoredPaths.reduce(0) { $0 + (run.sizes[$1] ?? 0) }, in: logURL)
        var text = failed.isEmpty
            ? String(localized: "Restored \(restored) items")
            : String(localized: "Restored \(restored); \(failed.count) couldn't be put back. Undo tries those again, or use Put Back in the Trash.")
        if run.deleted > 0 { text += String(localized: " System items deleted for good stay deleted.") }
        // What couldn't come back stays ready for another try.
        var remaining = run
        remaining.records = failed
        if let app = run.app, !failedPaths.contains(app.path) { remaining.app = nil }
        removal.shelf.keepRemainder(remaining)
        if announce {
            show(Notice(text: text, canUndo: !failed.isEmpty, undoTarget: failed.isEmpty ? nil : .run(run.id)))
        }
        return (restored, failed.count)
    }

    private func show(_ notice: Notice) {
        removal.show(notice, duration: .seconds(5), resumeUndo: true)
    }

    func dismissNotice() {
        removal.dismissNotice()
        undoProblem = nil
        undoNeedsAutomation = false
    }

    // MARK: Dropped apps

    /// An app opened from a mounted disk image: it can't be moved off the
    /// image, so the image file goes once ejected. `image` is nil when the
    /// image file couldn't be looked up.
    struct ImageApp: Identifiable, Equatable, Sendable {
        let app: AppBundle
        let mountPoint: String
        let image: MountedImage?
        let fileIdentity: Trasher.Identity?
        let parentIdentity: Trasher.Identity?
        var id: String { app.path }

        init(app: AppBundle, mountPoint: String, image: MountedImage?) {
            self.app = app
            self.mountPoint = mountPoint
            self.image = image
            fileIdentity = image.flatMap { Trasher.identity(of: $0.image) }
            parentIdentity = image.flatMap { Trasher.identity(of: ($0.image as NSString).deletingLastPathComponent) }
        }
    }

    /// Apps dropped on the pane or on MyMole's icon, for the pane to open.
    var dropped: [AppBundle] = []
    /// A dropped app that runs from a disk image, for the pane to open.
    var droppedImage: ImageApp?
    private(set) var dropJob: Task<Void, Never>?

    /// Reads the apps among `urls`; the listed copy is used when the app is
    /// in the list. Apps on a disk image are offered as their image; other
    /// files are left out with a word why.
    func open(_ urls: [URL]) {
        dropJob?.cancel()
        let paths = urls.filter(\.isFileURL).map { $0.standardizedFileURL.path }
        let apps = paths.filter { $0.lowercased().hasSuffix(".app") }
        guard !apps.isEmpty else {
            show(Notice(text: String(localized: "Drop an app here to uninstall it."), canUndo: false))
            return
        }
        let listed = self.apps
        let imageOf = imageOf
        dropJob = Task {
            let work = Task.detached(priority: .userInitiated) {
                apps.compactMap { p -> (app: AppBundle?, image: ImageApp?)? in
                    guard !Task.isCancelled else { return nil }
                    let app = listed.first { $0.path == p } ?? AppFinder.read(p)
                    guard let app, p.hasPrefix("/Volumes/"), let image = imageOf(p) else { return (app, nil) }
                    return (app, ImageApp(app: app, mountPoint: image.mountPoint, image: image))
                }
            }
            let read = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            guard !Task.isCancelled else { return }
            let unread = read.filter { $0.app == nil }.count
            let plain = read.filter { $0.image == nil }.compactMap(\.app)
            if !plain.isEmpty {
                dropped = plain
            } else if let first = read.compactMap(\.image).first {
                droppedImage = first
            }
            if unread > 0 {
                show(Notice(text: String(localized: "\(unread) of the dropped items isn't an app MyMole can read."), canUndo: false))
            }
        }
    }

    /// Ejects the image `item` runs from and moves its file to the Trash,
    /// where Undo can put it back. Within the move's turn, before anything
    /// is ejected, the app must be closed and the image file still one that
    /// may go and isn't kept; the eject runs off the main thread.
    func removeImage(_ item: ImageApp) async -> Result {
        guard !uninstalling else { return .refused(String(localized: "Another uninstall is running.")) }
        guard let image = item.image else { return .refused(String(localized: "The disk image file couldn't be found.")) }
        beginUninstall()
        defer {
            uninstalling = false
            startLoadAfterUninstall()
        }
        let (home, backend, protections, eject, jobs, imageOf) = (home, trash.unlockingLocked(), protections, eject, jobs, imageOf)
        let parent = (image.image as NSString).deletingLastPathComponent
        let gate = TrashGate(still: { path in
            guard let file = item.fileIdentity, let folder = item.parentIdentity,
                  Trasher.identity(of: path) == file, Trasher.identity(of: parent) == folder else { return false }
            return DiskImages.mayGo(path, home: home)
        }, protections: { try protections.read() })
        let job = await jobs.begin(.moveToTrash)
        defer { jobs.end(job) }
        if job.isStopped { return .refused(String(localized: "Stopped before anything was moved.")) }
        if isRunning(item.app) { return .refused(String(localized: "\(item.app.name) is open. Quit it first.")) }
        let cleared = await Task.detached(priority: .userInitiated) { Trasher.clear([image.image], through: gate) }.value
        if let why = cleared.refused.first?.reason {
            let text: String = switch why {
            case .kept: String(localized: "\(image.name) is on one of your keep lists, so it stays.")
            case .protectionsUnreadable: String(localized: "Your keep lists couldn't be read, so nothing was moved.")
            default: String(localized: "\(image.name) isn't a disk image MyMole can move.")
            }
            return .refused(text)
        }
        guard await Task.detached(priority: .userInitiated, operation: { imageOf(item.app.path) == image }).value else {
            return .refused(String(localized: "The mounted disk image changed. Open the app again to review it."))
        }
        if job.isStopped { return .refused(String(localized: "Stopped before anything was moved.")) }
        if isRunning(item.app) { return .refused(String(localized: "\(item.app.name) is open. Quit it first.")) }
        if let why = await Task.detached(priority: .userInitiated, operation: { eject(item.mountPoint) }).value {
            return .failed(String(localized: "\(image.name) couldn't be ejected: \(why)"))
        }
        let (outcome, bytes) = await Task.detached(priority: .userInitiated) {
            let outcome = job.moveToTrash([image.image], through: gate, backend: backend)
            let bytes = outcome.moved.first.flatMap { record -> Int64? in
                guard let identity = record.trashedIdentity, Trasher.identity(of: record.trashed.path) == identity else { return nil }
                return AppLeftovers.measure(record.trashed.path)
            } ?? 0
            return (outcome, bytes)
        }.value
        let record = CleanupRecord(source: CleanupSource.uninstall.rawValue, items: outcome.moved.count, bytes: outcome.moved.isEmpty ? 0 : bytes, failed: outcome.failed.count)
        CleanupLog.submit(record, to: logURL)
        guard !outcome.moved.isEmpty else {
            return .failed(outcome.failed.first.map { String(localized: "\(image.name) was ejected but not moved: \($0.reason)") }
                ?? String(localized: "\(image.name) was ejected but not moved."))
        }
        removal.shelf.add(Run(id: record.id, records: outcome.moved, app: nil, deleted: 0, sizes: [image.image: bytes]))
        show(Notice(text: String(localized: "Ejected \(image.name) and moved it (\(fmt(bytes))) to the Trash"),
                    canUndo: true, undoTarget: .run(record.id)))
        return .done
    }

    nonisolated static func liveEject(_ mountPoint: String) -> String? {
        do {
            try NSWorkspace.shared.unmountAndEjectDevice(at: URL(fileURLWithPath: mountPoint))
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    // MARK: Several apps at once

    /// One app of a batch, with the leftovers chosen for it.
    struct BatchItem {
        let app: AppBundle
        let leftovers: [Leftover]
    }

    struct BatchProgress {
        let total: Int
        var completed = 0

        var fraction: Double { Double(completed) / Double(total) }
    }

    @ObservationIgnored private var activeBatchID: UUID?
    private(set) var batchProgress: BatchProgress?
    /// The batch's Stop: the app being uninstalled finishes, no other begins.
    private(set) var batchStopping = false
    var canStopBatch: Bool { batchProgress != nil && !batchStopping }

    func stopBatch() {
        guard canStopBatch else { return }
        batchStopping = true
    }

    /// Apps of a batch Finder moved together, by where they were, until each one's leftovers follow.
    private struct PreMoved {
        let record: TrashRecord
        let source: RemovedApp.Source
    }
    /// Whether only Finder (or the helper) can move an app; tests decide it themselves.
    var needsApprovalToMove: @Sendable (String) -> Bool = AppsModel.needsApproval(toMove:)

    /// Whether moving `path` needs more than the user's own rights: the
    /// folder holding it, or the app itself, can't be written.
    nonisolated static func needsApproval(toMove path: String) -> Bool {
        Darwin.access((path as NSString).deletingLastPathComponent, W_OK) != 0 || Darwin.access(path, W_OK) != 0
    }

    /// The apps of a batch that only Finder can move, sent to it in one
    /// request so it asks for approval once instead of once per app. Each is
    /// checked first as it would be alone: closed, not kept, no uninstaller
    /// of its own, leftovers it's verified to own, and still the same app.
    /// What Finder doesn't move goes the usual way, one at a time.
    private func moveTogetherInFinder(_ batch: [BatchItem]) async -> [String: PreMoved] {
        guard let finderTrash, let moveAll = finderTrash.moveAll, batch.count > 1 else { return [:] }
        var ready: [(app: AppBundle, source: RemovedApp.Source)] = []
        for item in batch {
            let app = item.app
            guard !isSelf(app), !app.isProtected, !isRunning(app), !Locks.isLocked(app.path),
                  item.leftovers.allSatisfy(\.canRemove),
                  await Task.detached(priority: .userInitiated, operation: { [needs = needsApprovalToMove] in needs(app.path) }).value,
                  await ownUninstaller(of: app) == nil, await refusal(for: app) == nil,
                  let source = await appMoveSource(for: app), await sourceIsCurrent(source)
            else { continue }
            // The helper moves an app it may take without asking; Finder is for the rest.
            if system.trashApp != nil, system.isReady(), system.blocker() == nil,
               await Task.detached(priority: .userInitiated, operation: { ApplicationTrash.Request.isEligible(app, source: source) }).value {
                continue
            }
            if !item.leftovers.isEmpty,
               await selectionApproval(of: app, leftovers: item.leftovers, hasSystem: false, manualReview: nil) == nil { continue }
            ready.append((app, source))
        }
        guard ready.count > 1 else { return [:] }
        let jobs = jobs
        let job = await jobs.begin(.moveToTrash)
        defer { jobs.end(job) }
        guard !job.isStopped else { return [:] }
        authorizingApp = ready[0].app.path
        defer { authorizingApp = nil }
        guard await finderTrash.authorize() == noErr else { return [:] }
        // Its turn may have come later: each is cleared again right before it's sent.
        var going: [(app: AppBundle, source: RemovedApp.Source)] = []
        for r in ready where !job.isStopped && !isRunning(r.app) {
            if await refusal(for: r.app) == nil, await sourceIsCurrent(r.source) { going.append(r) }
        }
        guard !going.isEmpty else { return [:] }
        let protections = protections
        _ = await moveAll(going.map { r in
            FinderAppTrash.Request(source: URL(fileURLWithPath: r.app.path), stillCurrent: {
                guard !job.isStopped, r.source.isAtOriginalPath, let kept = try? protections.read() else { return false }
                return !kept(r.app.path)
            })
        })
        var movedByPath: [String: PreMoved] = [:]
        for r in going {
            guard let moved = await movedInFinder(r.source) else { continue }
            movedByPath[r.app.path] = PreMoved(
                record: TrashRecord(original: URL(fileURLWithPath: r.app.path), trashed: URL(fileURLWithPath: moved.app.path)), source: r.source)
        }
        return movedByPath
    }

    /// Uninstalls each app in turn, as one at a time would, each with its
    /// own history record. What one can't (open, its own uninstaller, kept)
    /// stays, and the reasons are returned by app name.
    func uninstall(batch: [BatchItem]) async -> [(name: String, reason: String)] {
        guard !batch.isEmpty else { return [] }
        guard !uninstalling else {
            return batch.map { ($0.app.name, String(localized: "Another uninstall is running.")) }
        }
        beginUninstall()
        activeBatchID = UUID()
        batchProgress = BatchProgress(total: batch.count)
        defer {
            activeBatchID = nil
            batchProgress = nil
            batchStopping = false
            finishUninstall()
        }
        var problems: [(name: String, reason: String)] = []
        var runs: [UUID] = []
        var apps = 0, items = 0
        var bytes: Int64 = 0
        // A stop reaches the app being uninstalled; the apps after it get jobs of their own, so they are held here.
        let stops = jobs.stops
        var preMoved = await moveTogetherInFinder(batch)
        for item in batch {
            defer { batchProgress?.completed += 1 }
            let movedTogether = preMoved.removeValue(forKey: item.app.path)
            // The batch's own Stop still lets an app Finder already moved take its leftovers along.
            if jobs.stops != stops || (batchStopping && movedTogether == nil) {
                problems.append((item.app.name, String(localized: "Stopped before anything was moved.")))
                continue
            }
            if isSelf(item.app) {
                problems.append((item.app.name, String(localized: "Uninstall MyMole on its own from Settings.")))
                continue
            }
            switch await performUninstall(
                item.app, leftovers: item.leftovers, preMoved: movedTogether
            ) {
            case .done:
                if let run = removal.shelf.latest {
                    runs.append(run.id)
                    apps += 1
                    items += run.records.count - 1
                    bytes += run.sizes.values.reduce(0, +)
                }
            case .refused(let why), .failed(let why):
                problems.append((item.app.name, why))
            }
        }
        guard !runs.isEmpty else { return problems }
        var text = String(localized: "Moved \(apps) apps and \(items) leftovers (\(fmt(bytes))) to the Trash")
        if !problems.isEmpty { text += String(localized: " · \(problems.count) stayed") }
        let undoable = runs.filter { removal.runToRestore($0) != nil }
        if undoable.count < apps { text += " " + Self.batchUndoLimit(undoable.count) }
        show(Notice(text: text, canUndo: !undoable.isEmpty, undoTarget: .batch(undoable)))
        return problems
    }

    static func batchUndoLimit(_ count: Int) -> String {
        String(localized: "MyMole can undo the last \(count) apps. Use Put Back in the Trash for earlier apps.")
    }

    /// The notice owns its exact runs. The menu takes the newest undoable action.
    func undoLatest(target: TrashUndoTarget? = nil) {
        guard !uninstalling else { return }
        let target = target ?? latestUndoTarget
        if case .run(let id) = target {
            undoUninstall(run: id)
            return
        }
        guard case .batch(let ids) = target else { return }
        let batch = ids.filter { removal.runToRestore($0) != nil }
        guard !batch.isEmpty else { return }
        beginUninstall()
        undoJob = Task {
            var restored = 0, failed = 0
            var retry: [UUID] = []
            for id in batch.reversed() {
                let r = await putBack(id, announce: false)
                restored += r.restored
                failed += r.failed
                if r.failed > 0 { retry.append(id) }
            }
            show(Notice(
                text: failed == 0
                    ? String(localized: "Restored \(batch.count) apps and their leftovers (\(restored) items)")
                    : String(localized: "Restored \(restored); \(failed) couldn't be put back. Undo tries those again, or use Put Back in the Trash."),
                canUndo: failed > 0, undoTarget: failed > 0 ? .batch(Array(retry.reversed())) : nil))
            finishUninstall()
        }
    }

    private var latestUndoTarget: TrashUndoTarget? {
        guard let latest = removal.shelf.latest else { return nil }
        guard let batchID = latest.batchID else { return .run(latest.id) }
        return .batch(removal.shelf.runs.filter { $0.batchID == batchID }.map(\.id))
    }

    // MARK: Live system

    /// Still the same app at `path`: a real folder, not a link, with the
    /// bundle ID it was listed with.
    nonisolated static func isSameApp(_ path: String, as app: AppBundle) -> Bool {
        var st = stat()
        guard path == app.path, lstat(path, &st) == 0, st.st_mode & S_IFMT == S_IFDIR else { return false }
        guard let id = AppIdentity.bundleInfo(atPath: path)?["CFBundleIdentifier"] as? String else { return false }
        return id == app.bundleID
    }

    static func liveIsRunning(_ app: AppBundle) -> Bool {
        RunningAppSnapshot.read().contains(app)
    }

    /// Copies Launch Services knows by the exact ID, and copies and
    /// editions Spotlight finds by its start.
    nonisolated static func liveOtherCopies(_ app: AppBundle) -> [AppBundle]? {
        #if SMOKE
        return []
        #else
        guard let id = app.bundleID else { return [] }
        let known = NSWorkspace.shared.urlsForApplications(withBundleIdentifier: id)
            .map { $0.standardizedFileURL.path }
            .filter { $0 != app.path && !$0.contains("/.Trash/") }
            .map { AppBundle(path: $0, name: app.name, bundleID: id, version: nil, bytes: 0, fromAppStore: false) }
        guard let found = AppSiblings.find(for: app, runner: .processes(timeLimit: 10)) else { return nil }
        return known + found.filter { f in !known.contains { $0.path == f.path } }
        #endif
    }

    static func finderRecycle(_ paths: [String]) async -> TrashOutcome {
        await finderRecycleURLs(paths.map { URL(fileURLWithPath: $0) })
    }

    private func sourceIsCurrent(_ source: RemovedApp.Source) async -> Bool {
        await Task.detached(priority: .userInitiated) { source.isAtOriginalPath }.value
    }

    static func foundationRecycle(_ source: URL) async -> TrashOutcome {
        await Task.detached(priority: .userInitiated) {
            TrashBackend.systemOutcome(for: source, area: .uninstall)
        }.value
    }

    static func finderRecycleURLs(_ sources: [URL]) async -> TrashOutcome {
        #if SMOKE
        return await Task.detached(priority: .userInitiated) {
            Trasher.moveToTrash(sources.map(\.path), through: TrashGate(still: { _ in true }, protections: TrashGate.keepsNothing), backend: .live)
        }.value
        #else
        var seen = Set<URL>()
        let urls = sources.filter { seen.insert($0).inserted }
        return await withCheckedContinuation { continuation in
            // AppKit can return successful moves alongside an error. Keep the
            // map instead of losing it through the throwing async overlay.
            NSWorkspace.shared.recycle(urls) { map, error in
                continuation.resume(returning: recycleOutcome(urls: urls, map: map, error: error))
            }
        }
        #endif
    }

    nonisolated static func recycleOutcome(urls: [URL], map: [URL: URL], error: (any Error)?) -> TrashOutcome {
        // A file URL's directory hint can change after a move. Match AppKit's
        // successful originals by exact local path, without resolving links or
        // inferring directory-ness from a source that no longer exists.
        let destinations = Dictionary(grouping: map.filter { $0.key.isFileURL && $0.value.isFileURL }, by: { $0.key.path })
        var moved: [TrashRecord] = []
        var failed: [(path: String, reason: String)] = []
        for url in urls {
            let targets = destinations[url.path] ?? []
            if let target = targets.first?.value, targets.allSatisfy({ $0.value.path == target.path }) {
                moved.append(TrashRecord(original: url, trashed: target))
            } else {
                failed.append((url.path, error?.localizedDescription ?? String(localized: "Not moved")))
            }
        }
        let info = error.map { TrashOutcome.FailureInfo($0, area: .uninstall) }
        return TrashOutcome(moved: moved, failed: failed,
                            failureInfo: Dictionary(failed.compactMap { failure in info.map { (failure.path, $0) } }, uniquingKeysWith: { first, _ in first }))
    }
}

private func fmt(_ b: Int64) -> String { ByteCountFormatter.string(fromByteCount: b, countStyle: .file) }
