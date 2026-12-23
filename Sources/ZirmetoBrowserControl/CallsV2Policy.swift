// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import ZirmetoLibrary

/// `calls-v2` (D-1441) automatic and manual recording policy for macOS.
///
/// Simple, linear, and deterministic:
/// - Starts on `callStarted` (or a `meetings` snapshot row naming an unrecorded `callId`)
///   when `autoRecord` is on and the user has not stopped that `(tabId, callId)`.
/// - Ends only on `callEnded` (`peersClosed` -> `callEnded`, `navigated` -> `pageGone`,
///   `tabClosed` -> `tabClosed`), reload hold expiry (`pageGone`), `meetings` snapshot
///   reconciliation after reconnect, or user Stop/Discard.
/// - `reloaded` holds the recording for `reloadGraceMs` (30 s) so the same tab's next
///   `callStarted` continues it in the same folder.
/// - Mute and remote silence never end a recording.
/// - An automatic recording ended by a signal (not the user) within `falseStartMs` (60 s)
///   with no remote speech is discarded to Trash automatically.
public struct CallsV2Policy: Sendable {
    public static let reloadGraceMs: Int64 = 30_000
    public static let falseStartMs: Int64 = 60_000

    public enum EndReason: String, Sendable, Equatable {
        case peersClosed
        case navigated
        case reloaded
        case tabClosed

        public var stopReason: StopReason? {
            switch self {
            case .peersClosed: return .callEnded
            case .navigated: return .pageGone
            case .tabClosed: return .tabClosed
            case .reloaded: return nil
            }
        }
    }

    public enum StopReason: String, Sendable, Equatable {
        case callEnded
        case pageGone
        case tabClosed
        case user
    }

    public enum Action: Equatable, Sendable {
        case start(tabId: Int, callId: String?, automatic: Bool, atMs: Int64)
        case stop(tabId: Int, reason: StopReason, atMs: Int64)
        case discard(tabId: Int, atMs: Int64)
        case hold(tabId: Int, atMs: Int64)
        case continueCall(tabId: Int, callId: String, atMs: Int64)
    }

    public struct MeetingRow: Equatable, Sendable {
        public let tabId: Int
        public let callId: String?
        public init(tabId: Int, callId: String?) {
            self.tabId = tabId
            self.callId = callId
        }
    }

    public struct RecordingState: Equatable, Sendable {
        public var callId: String?
        public var sinceMs: Int64
        public var automatic: Bool
        public var remoteSpeech: Bool
        public var holdDeadlineMs: Int64?
    }

    private struct SuppressedCall: Hashable, Sendable {
        let tabId: Int
        let callId: String
    }

    public var autoRecord: Bool
    public private(set) var recordings: [Int: RecordingState] = [:]
    private var suppressed: Set<SuppressedCall> = []

    public init(autoRecord: Bool = true) {
        self.autoRecord = autoRecord
    }

    public func isSuppressed(tabId: Int, callId: String) -> Bool {
        suppressed.contains(.init(tabId: tabId, callId: callId))
    }

    public mutating func suppress(tabId: Int, callId: String) {
        suppressed.insert(.init(tabId: tabId, callId: callId))
    }

    /// Adopts retained recording and suppression state from a replaced policy scope
    /// (for example, after an extension reload/update changes `extensionInstance`).
    public mutating func adopt(from previous: CallsV2Policy) {
        for (tabId, rec) in previous.recordings where recordings[tabId] == nil {
            recordings[tabId] = rec
        }
        suppressed.formUnion(previous.suppressed)
    }

    public func nextDeadlineMs() -> Int64? {
        recordings.values.compactMap(\.holdDeadlineMs).min()
    }

    /// Advances all due reload-hold timers up to `atMs`.
    public mutating func advance(atMs now: Int64) -> [Action] {
        var actions: [Action] = []
        while let due = nextDueHold(atMs: now) {
            stop(tabId: due.tabId, reason: .pageGone, atMs: due.atMs, into: &actions)
        }
        return actions
    }

    public mutating func callStarted(tabId: Int, callId: String, atMs now: Int64) -> [Action] {
        var actions = advance(atMs: now)
        applyCallStarted(tabId: tabId, callId: callId, atMs: now, into: &actions)
        return actions
    }

    public mutating func callEnded(tabId: Int, callId: String, reason: EndReason, atMs now: Int64) -> [Action] {
        var actions = advance(atMs: now)
        guard var rec = recordings[tabId] else { return actions }
        if rec.callId == callId && rec.holdDeadlineMs == nil {
            if reason == .reloaded {
                rec.holdDeadlineMs = now + Self.reloadGraceMs
                recordings[tabId] = rec
                actions.append(.hold(tabId: tabId, atMs: now))
            } else if let stopReason = reason.stopReason {
                stop(tabId: tabId, reason: stopReason, atMs: now, into: &actions)
            }
        } else if rec.holdDeadlineMs != nil && reason == .tabClosed {
            stop(tabId: tabId, reason: .tabClosed, atMs: now, into: &actions)
        }
        return actions
    }

    /// Replacement `meetings` snapshot reconciliation (initial, reconnect, or update).
    public mutating func reconcile(meetings: [MeetingRow], atMs now: Int64) -> [Action] {
        var actions = advance(atMs: now)
        var rowsByTab: [Int: String?] = [:]
        var orderedTabs: [Int] = []
        for row in meetings {
            if rowsByTab[row.tabId] == nil { orderedTabs.append(row.tabId) }
            rowsByTab[row.tabId] = row.callId
        }
        for tabId in recordings.keys.sorted() {
            guard let rec = recordings[tabId] else { continue }
            if rowsByTab[tabId] == nil {
                if rec.holdDeadlineMs == nil {
                    stop(tabId: tabId, reason: .pageGone, atMs: now, into: &actions)
                }
            } else if let currentCallId = rowsByTab[tabId], currentCallId != rec.callId,
                      rec.callId != nil, rec.holdDeadlineMs == nil {
                stop(tabId: tabId, reason: .callEnded, atMs: now, into: &actions)
            }
        }
        for tabId in orderedTabs {
            if let callId = rowsByTab[tabId] ?? nil {
                applyCallStarted(tabId: tabId, callId: callId, atMs: now, into: &actions)
            }
        }
        return actions
    }

    /// Losing the control link never stops a recording; only due reload holds fire.
    public mutating func disconnected(atMs now: Int64) -> [Action] {
        advance(atMs: now)
    }

    public mutating func userRecord(tabId: Int, callId: String?, atMs now: Int64) -> [Action] {
        var actions = advance(atMs: now)
        if recordings[tabId] == nil {
            start(tabId: tabId, callId: callId, automatic: false, atMs: now, into: &actions)
        }
        return actions
    }

    public mutating func userStop(tabId: Int, atMs now: Int64) -> [Action] {
        var actions = advance(atMs: now)
        guard let rec = recordings[tabId] else { return actions }
        if let callId = rec.callId {
            suppressed.insert(.init(tabId: tabId, callId: callId))
        }
        stop(tabId: tabId, reason: .user, atMs: now, into: &actions)
        return actions
    }

    public mutating func userDiscard(tabId: Int, atMs now: Int64) -> [Action] {
        var actions = advance(atMs: now)
        guard let rec = recordings[tabId] else { return actions }
        if let callId = rec.callId {
            suppressed.insert(.init(tabId: tabId, callId: callId))
        }
        stop(tabId: tabId, reason: .user, atMs: now, into: &actions)
        actions.append(.discard(tabId: tabId, atMs: now))
        return actions
    }

    public mutating func remoteSpeech(tabId: Int, atMs now: Int64) -> [Action] {
        let actions = advance(atMs: now)
        if var rec = recordings[tabId] {
            rec.remoteSpeech = true
            recordings[tabId] = rec
        }
        return actions
    }

    /// Removes a recording that ended outside the policy (e.g. disk full or error).
    public mutating func clearRecording(tabId: Int) {
        recordings.removeValue(forKey: tabId)
    }

    private func nextDueHold(atMs now: Int64) -> (atMs: Int64, tabId: Int)? {
        var best: (atMs: Int64, tabId: Int)?
        for (tabId, rec) in recordings {
            guard let deadline = rec.holdDeadlineMs, deadline <= now else { continue }
            if let current = best {
                if deadline < current.atMs || (deadline == current.atMs && tabId < current.tabId) {
                    best = (deadline, tabId)
                }
            } else {
                best = (deadline, tabId)
            }
        }
        return best
    }

    private mutating func applyCallStarted(tabId: Int, callId: String, atMs now: Int64, into actions: inout [Action]) {
        if var rec = recordings[tabId] {
            if rec.holdDeadlineMs != nil {
                rec.callId = callId
                rec.holdDeadlineMs = nil
                recordings[tabId] = rec
                actions.append(.continueCall(tabId: tabId, callId: callId, atMs: now))
                return
            }
            if rec.callId == nil {
                rec.callId = callId
                recordings[tabId] = rec
                return
            }
            if rec.callId == callId {
                return
            }
            stop(tabId: tabId, reason: .callEnded, atMs: now, into: &actions)
        }
        guard autoRecord, !suppressed.contains(.init(tabId: tabId, callId: callId)) else { return }
        start(tabId: tabId, callId: callId, automatic: true, atMs: now, into: &actions)
    }

    private mutating func start(tabId: Int, callId: String?, automatic: Bool, atMs now: Int64, into actions: inout [Action]) {
        recordings[tabId] = RecordingState(
            callId: callId,
            sinceMs: now,
            automatic: automatic,
            remoteSpeech: false,
            holdDeadlineMs: nil
        )
        actions.append(.start(tabId: tabId, callId: callId, automatic: automatic, atMs: now))
    }

    private mutating func stop(tabId: Int, reason: StopReason, atMs now: Int64, into actions: inout [Action]) {
        guard let rec = recordings.removeValue(forKey: tabId) else { return }
        actions.append(.stop(tabId: tabId, reason: reason, atMs: now))
        if reason != .user && rec.automatic && !rec.remoteSpeech && (now - rec.sinceMs) < Self.falseStartMs {
            actions.append(.discard(tabId: tabId, atMs: now))
        }
    }
}

/// Tracks automatic false-start discard vs. explicit user Stop/Discard during capture drain.
///
/// Rechecks final remote speech and user-stop intent before automatic trashing, while
/// preserving explicit user Discard unconditionally.
public struct CallsV2DiscardState: Equatable, Sendable {
    public private(set) var automaticDiscardRequested = false
    public private(set) var userDiscardRequested = false
    public private(set) var userStopRequested = false

    public init() {}

    public mutating func markAutomaticDiscard(hasRemoteSpeech: Bool) {
        guard !hasRemoteSpeech, !userStopRequested else { return }
        automaticDiscardRequested = true
    }

    public mutating func markUserDiscard() {
        userDiscardRequested = true
    }

    public mutating func markUserStop() {
        userStopRequested = true
        if !userDiscardRequested {
            automaticDiscardRequested = false
        }
    }

    public func shouldTrashOnSave(finalHasRemoteSpeech: Bool, stoppingUserInitiated: Bool = false) -> Bool {
        if userDiscardRequested { return true }
        guard automaticDiscardRequested else { return false }
        return !finalHasRemoteSpeech && !userStopRequested && !stoppingUserInitiated
    }
}

/// Visible failure state when moving a discarded capture folder to Trash fails.
public struct CallsV2DiscardFailure: Equatable, Sendable, Identifiable {
    public let id: UUID
    public let folder: URL
    public let title: String
    public let unsupported: Bool
    public let userInitiated: Bool

    public init(id: UUID, folder: URL, title: String, unsupported: Bool, userInitiated: Bool) {
        self.id = id
        self.folder = folder
        self.title = title
        self.unsupported = unsupported
        self.userInitiated = userInitiated
    }
}

public enum CallsV2DiscardResult: Equatable, Sendable {
    case trashed(URL?)
    case failed(CallsV2DiscardFailure)
}

public enum CallsV2DiscardTrashing {
    /// Coordinates pending writers before moving a discarded capture to Trash,
    /// releases writer reservations afterward, and classifies errors without swallowing them.
    public static func perform(
        id: UUID,
        folder: URL,
        title: String,
        userInitiated: Bool,
        prepareWriters: () async -> Void,
        moveToTrash: () async throws -> URL?,
        releaseWriters: () -> Void
    ) async -> CallsV2DiscardResult {
        await prepareWriters()
        defer { releaseWriters() }
        do {
            return .trashed(try await moveToTrash())
        } catch {
            return .failed(CallsV2DiscardFailure(
                id: id,
                folder: folder,
                title: title,
                unsupported: LibraryTrash.unsupported(error),
                userInitiated: userInitiated
            ))
        }
    }
}
