// SPDX-License-Identifier: GPL-3.0-or-later

/// A split view can finish the first animation after a second shortcut
/// has already asked for its reverse. Start only one transition at a time.
public struct DockedSidebarToggles: Sendable {
    public struct Transition: Equatable, Sendable {
        public let show: Bool
        fileprivate let sequence: UInt64
    }

    public private(set) var current: Transition?
    private var sequence: UInt64 = 0
    private var reverseOnCompletion = false

    public init() {}

    /// While a transition runs, pairs of additional toggles cancel each
    /// other. The intermediate split-view binding may still show either state.
    public mutating func toggle(isVisible: Bool) -> Transition? {
        guard current == nil else {
            reverseOnCompletion.toggle()
            return nil
        }
        return start(show: !isVisible)
    }

    public mutating func finished(_ transition: Transition) -> Transition? {
        guard current == transition else { return nil }
        current = nil
        guard reverseOnCompletion else { return nil }
        reverseOnCompletion = false
        return start(show: !transition.show)
    }

    /// An explicit layout change or a request to show Search supersedes
    /// earlier shortcuts. The corresponding completions can still arrive.
    public mutating func cancel() {
        current = nil
        reverseOnCompletion = false
    }

    private mutating func start(show: Bool) -> Transition {
        sequence &+= 1
        let transition = Transition(show: show, sequence: sequence)
        current = transition
        return transition
    }
}
