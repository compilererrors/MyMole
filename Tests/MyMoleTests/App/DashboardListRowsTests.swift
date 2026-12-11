import MyMoleDesign
import Testing

@testable import MyMole

/// The Dashboard's lists fill a tall window and keep their minimum in a short one.
@Suite struct DashboardListRowsTests {
    @Test func beforeAnythingIsLaidOutTheListsShowTheirMinimum() {
        #expect(DashboardView.listRows(viewport: 0, top: 400, row: 60, chrome: 100) == DashboardView.listRows)
        #expect(DashboardView.listRows(viewport: 1000, top: 0, row: 60, chrome: 100) == DashboardView.listRows)
        #expect(DashboardView.listRows(viewport: 1000, top: 400, row: 0, chrome: 100) == DashboardView.listRows)
    }

    @Test func aTallWindowTakesTheRowsThatFitAndNoMore() {
        // 1000 − 400 − 100 leaves 500: eight rows of 60.
        #expect(DashboardView.listRows(viewport: 1000, top: 400, row: 60, chrome: 100) == 8)
        #expect(DashboardView.listRows(viewport: 10_000, top: 400, row: 60, chrome: 100) == DashboardView.listRowsMost)
    }

    @Test func aShortWindowKeepsTheMinimumAndScrolls() {
        #expect(DashboardView.listRows(viewport: 600, top: 500, row: 60, chrome: 100) == DashboardView.listRows)
    }
}

/// The sidebar opens at the width it was left at, within its limits.
@Suite struct SidebarWidthTests {
    @Test func theSavedWidthIsKeptWithinTheSidebarsLimits() {
        #expect(MainSplitMetrics.opening(saved: 0) == MainSplitMetrics.sidebarIdeal)
        #expect(MainSplitMetrics.opening(saved: 260) == 260)
        #expect(MainSplitMetrics.opening(saved: 100) == MainSplitMetrics.sidebarMin)
        #expect(MainSplitMetrics.opening(saved: 900) == MainSplitMetrics.sidebarMax)
    }
}
