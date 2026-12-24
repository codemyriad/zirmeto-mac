// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import ZirmetoLibrary

/// Retains the last non-empty live transcript snapshot across finalization (when the live feed
/// is cleared or transcription finishes before published `displayEntries` finish preparing) and
/// resolves a timestamp anchor to restore scroll position once published turns arrive (D130).
public struct LiveTranscriptTransition: Equatable, Sendable {
    public private(set) var meetingKey: String?
    public private(set) var retainedSnapshot: LiveTranscriptSnapshot?
    public private(set) var anchorTimestampMs: Int64?
    public private(set) var wasFollowingLive: Bool = true

    public init() {}

    /// Resets retained state when navigating to a different meeting.
    public mutating func reset(for meetingKey: String) {
        self.meetingKey = meetingKey
        retainedSnapshot = nil
        anchorTimestampMs = nil
        wasFollowingLive = true
    }

    /// Updates retained live state from the current feed snapshot and reader visibility.
    /// - Parameters:
    ///   - meetingKey: Stable identity of the currently displayed meeting.
    ///   - liveSnapshot: Current snapshot from `LiveTranscriptFeed` (may be empty once cleared).
    ///   - hasPublishedEntries: Whether `model.displayEntries` is non-empty.
    ///   - isLiveOrPreparing: Whether recording/saving/transcribing/turn-preparation is active,
    ///     or completed transcript items are still waiting for display entries.
    ///   - followingLive: Whether the reader is currently following the bottom of the live stream.
    ///   - topVisibleTimestampMs: Earliest visible live segment's `startMs` when scrolled up.
    public mutating func update(
        meetingKey: String,
        liveSnapshot: LiveTranscriptSnapshot,
        hasPublishedEntries: Bool,
        isLiveOrPreparing: Bool,
        followingLive: Bool,
        topVisibleTimestampMs: Int64?
    ) {
        if self.meetingKey != meetingKey {
            reset(for: meetingKey)
        }
        guard !hasPublishedEntries else { return }

        if !liveSnapshot.isEmpty {
            retainedSnapshot = liveSnapshot
            wasFollowingLive = followingLive
            if followingLive {
                anchorTimestampMs = liveSnapshot.segments.last?.startMs
            } else if let topVisibleTimestampMs {
                anchorTimestampMs = topVisibleTimestampMs
            } else if anchorTimestampMs == nil {
                anchorTimestampMs = liveSnapshot.segments.first?.startMs
            }
        } else if !isLiveOrPreparing {
            // Terminal non-speech / failed / empty state with no pending turn preparation:
            // release any stale retained snapshot so the terminal state renders normally.
            retainedSnapshot = nil
            anchorTimestampMs = nil
        }
    }

    /// The live snapshot to render while `displayEntries` is still empty.
    public func effectiveSnapshot(
        current: LiveTranscriptSnapshot,
        hasPublishedEntries: Bool
    ) -> LiveTranscriptSnapshot {
        guard !hasPublishedEntries else { return .empty }
        if !current.isEmpty { return current }
        return retainedSnapshot ?? .empty
    }

    /// Whether the live transcript section should stay mounted (avoiding empty collapse
    /// while published turns are still being prepared).
    public func shouldShowLiveTranscript(
        current: LiveTranscriptSnapshot,
        hasPublishedEntries: Bool,
        isRecordingOrSaving: Bool,
        isTranscribing: Bool
    ) -> Bool {
        guard !hasPublishedEntries else { return false }
        if isRecordingOrSaving || isTranscribing { return true }
        return !effectiveSnapshot(current: current, hasPublishedEntries: false).isEmpty
    }

    /// Consumes the retained live snapshot once published turns arrive and returns the
    /// published turn ID that best matches the reader's timestamp anchor (if any).
    public mutating func consumeAnchorForPublishedTurns(
        turns: [MeetingPresentation.Turn],
        visibleTurns: [MeetingPresentation.Turn],
        background: Set<String>
    ) -> Int? {
        guard retainedSnapshot != nil else { return nil }
        let anchor = anchorTimestampMs
        let followed = wasFollowingLive
        retainedSnapshot = nil
        anchorTimestampMs = nil
        wasFollowingLive = true

        guard !visibleTurns.isEmpty else { return nil }
        if followed {
            return visibleTurns.last?.id
        }
        guard let anchor else { return nil }
        if let exact = MeetingPresentation.readingTurn(at: anchor, in: turns, background: background),
           visibleTurns.contains(where: { $0.id == exact }) {
            return exact
        }
        // Fallback: nearest visible turn by startMs.
        return visibleTurns.min(by: { abs($0.startMs - anchor) < abs($1.startMs - anchor) })?.id
    }
}

/// Pure Find-in-live-transcript engine using stable `LiveTranscriptSegment.id` identity so
/// out-of-order arrivals never shift selection to different speech and same-query refreshes
/// do not pull readers back to a previous match (D130, BUG-CLASSES #1, #9).
public enum LiveTranscriptFind {
    public struct Match: Equatable, Hashable, Sendable {
        public let segmentID: String
        public let range: NSRange

        public init(segmentID: String, range: NSRange) {
            self.segmentID = segmentID
            self.range = range
        }
    }

    public struct SearchResult: Equatable, Sendable {
        public let matches: [Match]
        public let rangesBySegmentID: [String: [NSRange]]
        public let selected: Match?
        public let selectedIndex: Int?
        /// True only when the UI should scroll to `selected` (new query or selection had to move).
        public let shouldNavigate: Bool

        public static let empty = SearchResult(
            matches: [],
            rangesBySegmentID: [:],
            selected: nil,
            selectedIndex: nil,
            shouldNavigate: false
        )
    }

    public static func search(
        segments: [LiveTranscriptSegment],
        query: String,
        locale: Locale,
        previousSelection: Match?,
        isSameQueryRefresh: Bool
    ) throws -> SearchResult {
        try Task.checkCancellation()
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !segments.isEmpty else { return .empty }

        let paragraphs = segments.enumerated().map { index, segment in
            TranscriptFind.Paragraph(id: index, text: segment.text)
        }
        let rawMatches = try TranscriptFind.matches(in: paragraphs, query: trimmed, locale: locale)
        try Task.checkCancellation()

        var matches: [Match] = []
        matches.reserveCapacity(rawMatches.count)
        var ranges: [String: [NSRange]] = [:]
        for raw in rawMatches {
            guard segments.indices.contains(raw.paragraph) else { continue }
            let segID = segments[raw.paragraph].id
            let match = Match(segmentID: segID, range: raw.range)
            matches.append(match)
            ranges[segID, default: []].append(raw.range)
        }

        let preservedIndex = previousSelection.flatMap { matches.firstIndex(of: $0) }
        let selectedIndex: Int?
        let selected: Match?
        let shouldNavigate: Bool
        if let preservedIndex {
            selectedIndex = preservedIndex
            selected = matches[preservedIndex]
            shouldNavigate = !isSameQueryRefresh
        } else if !matches.isEmpty {
            selectedIndex = 0
            selected = matches[0]
            shouldNavigate = true
        } else {
            selectedIndex = nil
            selected = nil
            shouldNavigate = false
        }

        return SearchResult(
            matches: matches,
            rangesBySegmentID: ranges,
            selected: selected,
            selectedIndex: selectedIndex,
            shouldNavigate: shouldNavigate
        )
    }

    public static func adjacent(
        to selected: Match?,
        direction: TranscriptFind.Direction,
        in matches: [Match]
    ) -> (match: Match, index: Int)? {
        guard !matches.isEmpty else { return nil }
        guard let selected, let index = matches.firstIndex(of: selected) else {
            let targetIndex = direction == .next ? 0 : matches.count - 1
            return (matches[targetIndex], targetIndex)
        }
        let nextIndex = (index + (direction == .next ? 1 : matches.count - 1)) % matches.count
        return (matches[nextIndex], nextIndex)
    }
}
