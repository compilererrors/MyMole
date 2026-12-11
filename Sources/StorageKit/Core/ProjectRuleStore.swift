import Foundation

package enum ProjectRuleStore {
    package static var defaultBase: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appending(path: "MyMole/Projects")
    }

    /// None saved is no rules; a file that can't be read or parsed throws,
    /// so nothing is cleaned against, or saved over, rules that didn't load.
    package static func load(base: URL = defaultBase) throws -> ProjectRules {
        guard let d = try readIfPresent(base.appending(path: "rules.json")) else { return ProjectRules() }
        return try JSONDecoder().decode(ProjectRules.self, from: d)
    }

    package static func save(_ rules: ProjectRules, base: URL = defaultBase) throws {
        defer { KeepChanges.post(base) }
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        try JSONEncoder().encode(rules).write(to: base.appending(path: "rules.json"), options: .atomic)
    }

    /// Changes the rules as they are on disk now, under the file's lock, so
    /// another window's rule isn't lost; returns what was saved. Rules that
    /// can't be read are never written over.
    package static func update(base: URL = defaultBase, _ change: (inout ProjectRules) -> Void) throws -> ProjectRules {
        try FileLock.around(base.appending(path: "rules.json")) {
            var rules = try load(base: base)
            change(&rules)
            try save(rules, base: base)
            return rules
        }
    }
}
