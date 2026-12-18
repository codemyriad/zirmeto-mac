// SPDX-License-Identifier: GPL-3.0-or-later

/// A split view can finish the first animation after a second shortcut
/// has already asked for its reverse. Start only one transition at a time.
public struct DockedSidebarToggles: Sendable {
    public enum Completion: Sendable { case swiftUI, splitView }

    public struct Transition: Equatable, Sendable {
        public let show: Bool
        fileprivate let sequence: UInt64
    }

    public private(set) var current: Transition?
    private var sequence: UInt64 = 0
    private var reverseOnCompletion = false
    private var firstCompletion: Completion?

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

    /// AppKit can echo the previous destination while SwiftUI is applying
    /// the reversal. Outside our transitions, the native toolbar owns its writes.
    public func acceptsNativeVisibility(_ visible: Bool) -> Bool {
        current == nil || current?.show == visible
    }

    /// SwiftUI can call its animation completion before the native split has
    /// actually moved. Neither signal can finish a transition on its own.
    public mutating func finished(_ transition: Transition, source: Completion) -> Transition? {
        guard current == transition else { return nil }
        guard let firstCompletion else {
            firstCompletion = source
            return nil
        }
        guard firstCompletion != source else { return nil }
        self.firstCompletion = nil
        current = nil
        guard reverseOnCompletion else { return nil }
        reverseOnCompletion = false
        return start(show: !transition.show)
    }

    /// An explicit layout change or a request to show Search supersedes
    /// earlier shortcuts. The corresponding completions can still arrive.
    public mutating func cancel() {
        firstCompletion = nil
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
