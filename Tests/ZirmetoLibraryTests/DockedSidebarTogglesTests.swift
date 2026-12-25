// SPDX-License-Identifier: GPL-3.0-or-later
import Testing
import ZirmetoLibrary

private extension DockedSidebarToggles {
    mutating func settle(_ transition: Transition) -> Transition? {
        #expect(finished(transition, source: .swiftUI) == nil)
        return finished(transition, source: .splitView)
    }
}

@Suite struct DockedSidebarTogglesTests {
    @Test(arguments: [DockedSidebarToggles.Completion.swiftUI, .splitView])
    func earlyCompletionAndLateCollapseCannotSwallowTheReopen(
        first: DockedSidebarToggles.Completion
    ) throws {
        var toggles = DockedSidebarToggles()
        let closeRequest = toggles.toggle(isVisible: true)
        let close = try #require(closeRequest)
        #expect(toggles.finished(close, source: first) == nil)
        #expect(toggles.toggle(isVisible: false) == nil)
        #expect(toggles.finished(close, source: first) == nil)
        #expect(toggles.current == close)
        let second: DockedSidebarToggles.Completion = first == .swiftUI ? .splitView : .swiftUI
        let reopenRequest = toggles.finished(close, source: second)
        let reopen = try #require(reopenRequest)
        #expect(reopen.show)
        #expect(!toggles.acceptsNativeVisibility(false))
        #expect(toggles.acceptsNativeVisibility(true))
        #expect(toggles.finished(close, source: second) == nil)
        #expect(toggles.finished(reopen, source: first) == nil)
        #expect(!toggles.acceptsNativeVisibility(false))
        #expect(toggles.finished(reopen, source: second) == nil)
        #expect(toggles.acceptsNativeVisibility(false))
        #expect(toggles.current == nil)
    }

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
        let secondRequest = toggles.settle(first)
        let second = try #require(secondRequest)
        #expect(second.show == initiallyVisible)
        #expect(toggles.settle(first) == nil)
        #expect(toggles.current == second)
        #expect(toggles.settle(second) == nil)
        #expect(toggles.current == nil)
    }

    @Test func threeShortcutsCollapseWithNoExtraAnimation() throws {
        var toggles = DockedSidebarToggles()
        let collapseRequest = toggles.toggle(isVisible: true)
        let collapse = try #require(collapseRequest)
        #expect(!collapse.show)
        #expect(toggles.toggle(isVisible: false) == nil)
        #expect(toggles.toggle(isVisible: true) == nil)
        #expect(toggles.settle(collapse) == nil)
        #expect(toggles.current == nil)
    }

    @Test func crossingTheFloatingThresholdCannotReopenAnUnrelatedSplitView() throws {
        var toggles = DockedSidebarToggles()
        let oldRequest = toggles.toggle(isVisible: true)
        let old = try #require(oldRequest)
        #expect(toggles.finished(old, source: .splitView) == nil)
        #expect(toggles.toggle(isVisible: false) == nil)
        toggles.cancel()
        let freshRequest = toggles.toggle(isVisible: true)
        let fresh = try #require(freshRequest)
        #expect(old != fresh)
        #expect(toggles.settle(old) == nil)
        #expect(toggles.current == fresh)
        #expect(toggles.settle(fresh) == nil)
        #expect(toggles.current == nil)
    }

    @Test func aThirdShortcutDuringReopenClosesAgain() throws {
        var toggles = DockedSidebarToggles()
        let closeRequest = toggles.toggle(isVisible: true)
        let close = try #require(closeRequest)
        #expect(toggles.toggle(isVisible: false) == nil)
        let reopenRequest = toggles.settle(close)
        let reopen = try #require(reopenRequest)
        #expect(toggles.toggle(isVisible: false) == nil)
        let finalRequest = toggles.settle(reopen)
        let final = try #require(finalRequest)
        #expect(!final.show)
        #expect(toggles.settle(final) == nil)
    }
}
