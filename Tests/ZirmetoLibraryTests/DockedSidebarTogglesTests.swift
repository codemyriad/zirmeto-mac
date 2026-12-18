// SPDX-License-Identifier: GPL-3.0-or-later
import Testing
import ZirmetoLibrary

@Suite struct DockedSidebarTogglesTests {
    @Test(arguments: [false, true], [false, true])
    func secondShortcutReversesOnlyOnceTheFirstTransitionFinishes(
        initiallyVisible: Bool, intermediateVisibility: Bool
    ) throws {
        var toggles = DockedSidebarToggles()
        let firstRequest = toggles.toggle(isVisible: initiallyVisible)
        let first = try #require(firstRequest)
        #expect(first.show == !initiallyVisible)
        let whileMoving = toggles.toggle(isVisible: intermediateVisibility)
        #expect(whileMoving == nil)
        let secondRequest = toggles.finished(first)
        let second = try #require(secondRequest)
        #expect(second.show == initiallyVisible)
        #expect(toggles.finished(first) == nil)
        #expect(toggles.current == second)
        #expect(toggles.finished(second) == nil)
        #expect(toggles.current == nil)
    }

    @Test func threeShortcutsCollapseWithNoExtraAnimation() throws {
        var toggles = DockedSidebarToggles()
        let collapseRequest = toggles.toggle(isVisible: true)
        let collapse = try #require(collapseRequest)
        #expect(!collapse.show)
        #expect(toggles.toggle(isVisible: false) == nil)
        #expect(toggles.toggle(isVisible: true) == nil)
        #expect(toggles.finished(collapse) == nil)
        #expect(toggles.current == nil)
    }

    @Test func crossingTheFloatingThresholdCannotReopenAnUnrelatedSplitView() throws {
        var toggles = DockedSidebarToggles()
        let oldRequest = toggles.toggle(isVisible: true)
        let old = try #require(oldRequest)
        #expect(toggles.toggle(isVisible: false) == nil)
        toggles.cancel()
        let freshRequest = toggles.toggle(isVisible: true)
        let fresh = try #require(freshRequest)
        #expect(old != fresh)
        #expect(toggles.finished(old) == nil)
        #expect(toggles.current == fresh)
        #expect(toggles.finished(fresh) == nil)
        #expect(toggles.current == nil)
    }

    @Test func aThirdShortcutDuringReopenClosesAgain() throws {
        var toggles = DockedSidebarToggles()
        let closeRequest = toggles.toggle(isVisible: true)
        let close = try #require(closeRequest)
        #expect(toggles.toggle(isVisible: false) == nil)
        let reopenRequest = toggles.finished(close)
        let reopen = try #require(reopenRequest)
        #expect(toggles.toggle(isVisible: false) == nil)
        let finalRequest = toggles.finished(reopen)
        let final = try #require(finalRequest)
        #expect(!final.show)
        #expect(toggles.finished(final) == nil)
    }
}
