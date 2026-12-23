import Testing

@testable import MyMole

/// Settings' tabs: every section is on one, and search looks in all of them.
@Suite struct SettingsGroupTests {
    @Test(arguments: [(true, false), (false, true)])
    func theTabsTogetherShowEverySectionOnce(sandboxed: Bool, systemTasks: Bool) {
        let all = SettingsSection.matching("", sandboxed: sandboxed, systemTasks: systemTasks)
        let tabs = SettingsGroup.allCases.map { SettingsSection.shown("", in: $0, sandboxed: sandboxed, systemTasks: systemTasks) }
        #expect(tabs.allSatisfy { !$0.isEmpty })
        #expect(tabs.flatMap(\.self).count == all.count)
        #expect(Set(tabs.flatMap(\.self)) == Set(all))
    }

    @Test func aSearchShowsMatchesFromEveryTab() {
        let shown = SettingsSection.shown("network", in: .general, sandboxed: false, systemTasks: true)
        #expect(shown == [.privacy])
        // Spaces alone aren't a search.
        #expect(SettingsSection.shown("  ", in: .about, sandboxed: false, systemTasks: true) == [.about, .uninstall])
    }
}
