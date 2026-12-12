import Foundation

/// Everything the user keeps by path, read together, so Keep holds in
/// every pane that moves things: the disk map and Uninstall read both lists
/// through here, and Deep Clean and Projects each read the other's. A path
/// on Deep Clean's keep list, or kept by path in the project rules, is kept
/// wherever its removal starts; System Clean's list does the same for
/// system items. A rule by name ("keep everything named notes in every
/// project") is Projects' own: it says what Projects offers, and isn't
/// applied to what's moved from elsewhere.
///
/// The lists are read from disk when asked, so a gate that reads them as a
/// move runs sees a change made meanwhile. A list that can't be read throws,
/// which stops the move: nothing goes against a list that didn't load.
public struct UserProtections: Sendable {
    /// Deep Clean's keep list.
    public var keepList: URL
    /// Where the project rules are saved.
    public var projectBase: URL
    /// System Clean's keep list.
    public var systemKeepList: URL
    private let loadProjectPaths: @Sendable (URL) throws -> Set<String>

    public init(
        keepList: URL, projectBase: URL, systemKeepList: URL,
        loadProjectPaths: (@Sendable (URL) throws -> Set<String>)? = nil
    ) {
        self.keepList = keepList
        self.projectBase = projectBase
        self.systemKeepList = systemKeepList
        self.loadProjectPaths = loadProjectPaths ?? { try ProjectRuleStore.load(base: $0).keepPaths }
    }

    /// Lists of the caller's own, under one folder.
    public init(root: URL) {
        self.init(
            keepList: root.appending(path: "DeepClean/keep.json"), projectBase: root.appending(path: "Projects"),
            systemKeepList: root.appending(path: "SystemClean/keep.json"))
    }

    /// The app's own lists.
    public static var live: UserProtections {
        UserProtections(
            keepList: CleanKeepList.defaultURL, projectBase: ProjectRuleStore.defaultBase, systemKeepList: CleanKeepList.systemURL)
    }

    /// What's kept among the user's own files: kept itself, inside something
    /// kept, or holding something kept, so a folder never goes with a kept
    /// item inside it.
    public func read() throws -> @Sendable (String) -> Bool {
        let kept = try lists().combined.resolved
        guard !kept.paths.isEmpty else { return { _ in false } }
        return Trasher.resolving { kept.protects($0) }
    }

    public func lists() throws -> (own: CleanKeepList, combined: CleanKeepList) {
        try Self.lists(keepList: keepList) { try loadProjectPaths(projectBase) }
    }

    /// Deep Clean's keep list and the paths kept in the project rules, as
    /// one list. Deep Clean and Projects each read the other's through
    /// here, so what one keeps the other never moves.
    public static func kept(keepList: URL, projectBase: URL) throws -> CleanKeepList {
        try lists(keepList: keepList) { try ProjectRuleStore.load(base: projectBase).keepPaths }.combined
    }

    private static func lists(keepList: URL, projectPaths: () throws -> Set<String>) throws -> (own: CleanKeepList, combined: CleanKeepList) {
        let own = try CleanKeepList.load(from: keepList)
        return (own, try CleanKeepList(paths: own.paths.union(projectPaths())))
    }

    /// What's kept among system items, by the same rule.
    public func readSystem() throws -> @Sendable (String) -> Bool {
        let keep = try CleanKeepList.load(from: systemKeepList).resolved
        return Trasher.resolving { keep.protects($0) }
    }
}
