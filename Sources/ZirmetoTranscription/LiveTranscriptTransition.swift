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
        } else if !isLiveOrPreparing {
            // Terminal non-speech / failed / empty state with no pending turn preparation:
            // release any stale retained snapshot so the terminal state renders normally.
            retainedSnapshot = nil
            anchorTimestampMs = nil
            wasFollowingLive = true
            return
        }

        // Keep updating the reading anchor from the retained snapshot even after the live
        // feed clears, so scrolling up or selecting a Find result during final preparation
        // is respected when published turns arrive (D130 review).
        if let activeSnapshot = retainedSnapshot, !activeSnapshot.isEmpty {
            wasFollowingLive = followingLive
            if followingLive {
                anchorTimestampMs = activeSnapshot.segments.last?.startMs
            } else if let topVisibleTimestampMs {
                anchorTimestampMs = topVisibleTimestampMs
            } else if anchorTimestampMs == nil {
                anchorTimestampMs = activeSnapshot.segments.first?.startMs
            }
        }
    }

    /// Explicitly records a reading anchor (e.g. when jumping to a live Find result or
    /// marked moment while the retained live snapshot is still displayed).
    public mutating func recordReadingAnchor(timestampMs: Int64) {
        guard retainedSnapshot != nil else { return }
        wasFollowingLive = false
        anchorTimestampMs = timestampMs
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

    /// Hashable identity of the effective live snapshot rendered by the UI, so tasks
    /// (Find, moment previews) rerun whenever a retained snapshot is released on terminal
    /// failure or empty completion even if the live feed revision did not change (D130 review).
    public struct SnapshotIdentity: Hashable, Sendable {
        public let hasContent: Bool
        public let revision: UInt64
        public let segmentCount: Int
        public let lastSegmentID: String?

        public static let empty = SnapshotIdentity(hasContent: false, revision: 0, segmentCount: 0, lastSegmentID: nil)

        public init(snapshot: LiveTranscriptSnapshot) {
            self.hasContent = !snapshot.isEmpty
            self.revision = snapshot.revision
            self.segmentCount = snapshot.segments.count
            self.lastSegmentID = snapshot.segments.last?.id
        }

        public init(hasContent: Bool, revision: UInt64, segmentCount: Int, lastSegmentID: String?) {
            self.hasContent = hasContent
            self.revision = revision
            self.segmentCount = segmentCount
            self.lastSegmentID = lastSegmentID
        }
    }

    /// Returns the hashable identity of the effective snapshot currently shown for this meeting.
    public func effectiveSnapshotIdentity(
        current: LiveTranscriptSnapshot,
        hasPublishedEntries: Bool
    ) -> SnapshotIdentity {
        SnapshotIdentity(snapshot: effectiveSnapshot(current: current, hasPublishedEntries: hasPublishedEntries))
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

    /// Earliest published timestamp required before replacing the retained live snapshot while
    /// transcription is still running: covers both the reader's current anchor and the tail of
    /// the retained live transcript so scrolling back to the published prefix (or Marked Moments
    /// card) never truncates later live content or later bookmarks (D130 review).
    private var requiredCoverageTimestampMs: Int64? {
        let tailMs = retainedSnapshot?.segments.last?.startMs
        switch (anchorTimestampMs, tailMs) {
        case let (anchor?, tail?): return max(anchor, tail)
        case let (anchor?, nil): return anchor
        case let (nil, tail?): return tail
        case (nil, nil): return nil
        }
    }

    /// Returns `true` when `turns` are ready to replace any retained live snapshot:
    /// - If no live snapshot is retained, published entries are immediately ready.
    /// - While final turns are still preparing asynchronously (`preparingTurns`), defer terminal
    ///   handover so stale partial turns do not consume the reader's anchor (D130 review).
    /// - If transcription has finished (`!isTranscribing`) and turns are no longer preparing,
    ///   hand over (falling back to nearest turn).
    /// - While `isTranscribing`, defer handover until published turns cover both the reader's
    ///   `anchorTimestampMs` and the retained live snapshot's tail (D130 review).
    public func publishedTurnsReadyForHandover(
        turns: [MeetingPresentation.Turn],
        hasPublishedEntries: Bool,
        isTranscribing: Bool,
        preparingTurns: Bool = false
    ) -> Bool {
        guard hasPublishedEntries else { return false }
        guard retainedSnapshot != nil else { return true }
        if !isTranscribing {
            return !preparingTurns
        }
        guard let requiredMs = requiredCoverageTimestampMs else { return true }
        let maxPublishedEndMs = turns.reduce(Int64.min) { currentMax, turn in
            max(currentMax, turn.items.last?.endMs ?? turn.startMs)
        }
        return maxPublishedEndMs >= requiredMs
    }

    /// Consumes the retained live snapshot once published turns cover the retained live tail
    /// and reader anchor (or on terminal completion when `!isTranscribing && !preparingTurns`)
    /// and returns the published turn ID that best matches the reader's timestamp anchor (if any).
    public mutating func consumeAnchorForPublishedTurns(
        turns: [MeetingPresentation.Turn],
        visibleTurns: [MeetingPresentation.Turn],
        background: Set<String>,
        isTranscribing: Bool = false,
        preparingTurns: Bool = false
    ) -> Int? {
        guard retainedSnapshot != nil, !visibleTurns.isEmpty else { return nil }
        if !isTranscribing {
            guard !preparingTurns else { return nil }
        } else if let requiredMs = requiredCoverageTimestampMs {
            let maxPublishedEndMs = turns.reduce(Int64.min) { currentMax, turn in
                max(currentMax, turn.items.last?.endMs ?? turn.startMs)
            }
            guard maxPublishedEndMs >= requiredMs else { return nil }
        }
        let anchor = anchorTimestampMs
        let followed = wasFollowingLive
        retainedSnapshot = nil
        anchorTimestampMs = nil
        wasFollowingLive = true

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

    /// Atomically updates the retained live snapshot & reading anchor and, if published turns
    /// are now eligible for handover (e.g., because the reader scrolled backward into the
    /// already-published prefix), consumes the anchor and returns the target turn ID (D130 review).
    public mutating func updateAndAttemptHandover(
        meetingKey: String,
        liveSnapshot: LiveTranscriptSnapshot,
        turns: [MeetingPresentation.Turn],
        visibleTurns: [MeetingPresentation.Turn],
        hasPublishedEntries: Bool,
        background: Set<String>,
        isLiveOrPreparing: Bool,
        isTranscribing: Bool,
        preparingTurns: Bool,
        followingLive: Bool,
        topVisibleTimestampMs: Int64?
    ) -> Int? {
        let readyBeforeUpdate = publishedTurnsReadyForHandover(
            turns: turns,
            hasPublishedEntries: hasPublishedEntries,
            isTranscribing: isTranscribing,
            preparingTurns: preparingTurns
        )
        update(
            meetingKey: meetingKey,
            liveSnapshot: liveSnapshot,
            hasPublishedEntries: readyBeforeUpdate,
            isLiveOrPreparing: isLiveOrPreparing,
            followingLive: followingLive,
            topVisibleTimestampMs: topVisibleTimestampMs
        )
        guard hasPublishedEntries else { return nil }
        return consumeAnchorForPublishedTurns(
            turns: turns,
            visibleTurns: visibleTurns,
            background: background,
            isTranscribing: isTranscribing,
            preparingTurns: preparingTurns
        )
    }
}

/// Tail target of a growing transcript across both live segments (Recording/Saving/early
/// Transcribing) and partial published display entries while transcription is still running (D130).
/// Including `revision` on `.publishedEntry` ensures partial updates that extend the existing
/// final paragraph still trigger auto-scroll even when the entry ID itself is unchanged.
public enum ActiveTranscriptTail: Equatable, Hashable, Sendable {
    case liveSegment(String)
    case publishedEntry(String, revision: Int)

    public static func current(
        hasLiveTranscriptContent: Bool,
        lastLiveRowID: String?,
        isTranscribing: Bool,
        lastPublishedEntryID: String?,
        turnsRevision: Int = 0
    ) -> ActiveTranscriptTail? {
        if hasLiveTranscriptContent, let lastLiveRowID {
            return .liveSegment(lastLiveRowID)
        }
        if isTranscribing, let lastPublishedEntryID {
            return .publishedEntry(lastPublishedEntryID, revision: turnsRevision)
        }
        return nil
    }

    public static func shouldShowFollowPill(
        tail: ActiveTranscriptTail?,
        followingLive: Bool
    ) -> Bool {
        tail != nil && !followingLive
    }

    /// Whether live tail updates should auto-scroll to the newest transcript content.
    /// Starting playback or seeking disengages `followingLive`, so when `followingLive` is `true`
    /// during playback it reflects an explicit Follow live activation that takes precedence over
    /// playback scrolling until the user seeks or changes following mode (D130 review).
    public static func shouldAutoScroll(
        from previous: ActiveTranscriptTail?,
        to current: ActiveTranscriptTail?,
        followingLive: Bool,
        findVisible: Bool
    ) -> Bool {
        guard let current, current != previous else { return false }
        return followingLive && !findVisible
    }

    /// Whether playback-driven turn changes should auto-scroll the transcript.
    /// Suppressed while an active live/transcribing tail is being explicitly followed.
    public static func shouldFollowPlayback(
        tail: ActiveTranscriptTail?,
        followingLive: Bool
    ) -> Bool {
        !(tail != nil && followingLive)
    }

    /// Whether an already-populated transcript tail should scroll to the bottom on initial mount
    /// (e.g., reopening an ongoing recording with cached live segments before another segment arrives).
    public static func shouldScrollOnInitialMount(
        tail: ActiveTranscriptTail?,
        followingLive: Bool,
        findVisible: Bool,
        hasPendingReveal: Bool
    ) -> Bool {
        guard tail != nil else { return false }
        return followingLive && !findVisible && !hasPendingReveal
    }

    /// Explicit Follow live activation closes Find (if open) so subsequent live updates are
    /// not suppressed by Find visibility, and re-enables live following (D130 review).
    public static func activateFollowLive(
        findVisible: inout Bool,
        followingLive: inout Bool
    ) {
        if findVisible {
            findVisible = false
        }
        followingLive = true
    }
}

/// Pure Find-in-live-transcript engine using stable `LiveTranscriptSegment.id` identity so
/// out-of-order arrivals never shift selection to different speech and same-query refreshes
/// do not pull readers back to a previous match (D130, BUG-CLASSES #1, #9).
public enum LiveTranscriptFind {
    public enum SearchSource: Equatable, Sendable {
        case live
        case published
    }

    /// Selects whether Find should search live segments or published turns so Find always
    /// targets the transcript currently displayed on screen, including while handover is
    /// deferred across partial publications (D130 review).
    public static func searchSource(
        publishedTurnsReady: Bool,
        hasPublishedTurns: Bool,
        hasLiveSegments: Bool
    ) -> SearchSource {
        if (!publishedTurnsReady || !hasPublishedTurns) && hasLiveSegments {
            return .live
        }
        return .published
    }

    public struct Match: Equatable, Hashable, Sendable {
        public let segmentID: String
        public let range: NSRange
        public let startMs: Int64
        public let endMs: Int64
        public let matchedText: String

        public init(
            segmentID: String,
            range: NSRange,
            startMs: Int64 = 0,
            endMs: Int64 = 0,
            matchedText: String = ""
        ) {
            self.segmentID = segmentID
            self.range = range
            self.startMs = startMs
            self.endMs = endMs
            self.matchedText = matchedText
        }
    }

    public struct PublishedTransitionResult: Equatable, Sendable {
        public let selected: TranscriptFind.Match?
        public let selectedIndex: Int?
        public let shouldNavigate: Bool

        public init(selected: TranscriptFind.Match?, selectedIndex: Int?, shouldNavigate: Bool) {
            self.selected = selected
            self.selectedIndex = selectedIndex
            self.shouldNavigate = shouldNavigate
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
            let segment = segments[raw.paragraph]
            let native = segment.text as NSString
            let text = NSMaxRange(raw.range) <= native.length ? native.substring(with: raw.range) : ""
            let match = Match(
                segmentID: segment.id,
                range: raw.range,
                startMs: segment.startMs,
                endMs: segment.endMs,
                matchedText: text
            )
            matches.append(match)
            ranges[segment.id, default: []].append(raw.range)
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

    /// Reconciles freshly computed live matches against the latest selection at publication
    /// time so user Next/Previous steps performed while a same-query refresh was suspended
    /// are never overwritten (D130 review).
    public static func reconcileSelection(
        in matches: [Match],
        preferredSelection: Match?,
        isSameQueryRefresh: Bool
    ) -> (selected: Match?, selectedIndex: Int?, shouldNavigate: Bool) {
        if let preferredSelection, let preservedIndex = matches.firstIndex(of: preferredSelection) {
            return (matches[preservedIndex], preservedIndex, !isSameQueryRefresh)
        }
        if !matches.isEmpty {
            return (matches[0], 0, true)
        }
        return (nil, nil, false)
    }

    /// Resolves the published-turn Find selection across same-query refreshes and
    /// live-to-published finalization. When transitioning from a live match, maps it to the
    /// published match closest in timestamp with matching text; suppresses automatic
    /// navigation so the reader's restored reading position survives unless the user
    /// explicitly stepped during the transition (`userSteppedDuringTransition == true`) (D130).
    public static func resolvePublishedSelection(
        matches: [TranscriptFind.Match],
        paragraphs: [TranscriptFind.Paragraph],
        turns: [MeetingPresentation.Turn],
        previousTurnSelection: TranscriptFind.Match?,
        previousLiveSelection: Match?,
        isSameQueryRefresh: Bool,
        userSteppedDuringTransition: Bool = false,
        locale: Locale
    ) -> PublishedTransitionResult {
        guard !matches.isEmpty else {
            return PublishedTransitionResult(selected: nil, selectedIndex: nil, shouldNavigate: false)
        }

        if let previousTurnSelection, let preservedIndex = matches.firstIndex(of: previousTurnSelection) {
            return PublishedTransitionResult(
                selected: matches[preservedIndex],
                selectedIndex: preservedIndex,
                shouldNavigate: !isSameQueryRefresh
            )
        }

        if isSameQueryRefresh, previousTurnSelection == nil, let live = previousLiveSelection {
            let paragraphByID = Dictionary(uniqueKeysWithValues: paragraphs.map { ($0.id, $0) })
            let turnByID = Dictionary(uniqueKeysWithValues: turns.map { ($0.id, $0) })
            let liveMid = live.startMs + (live.endMs - live.startMs) / 2

            var bestIndex = 0
            var bestScore: (textMismatch: Int, gapMs: Int64, midDistanceMs: Int64) = (2, Int64.max, Int64.max)

            for (index, candidate) in matches.enumerated() {
                let textMismatch: Int
                if !live.matchedText.isEmpty,
                   let paragraph = paragraphByID[candidate.paragraph] {
                    let native = paragraph.text as NSString
                    if NSMaxRange(candidate.range) <= native.length {
                        let snippet = native.substring(with: candidate.range)
                        let equal = snippet.compare(
                            live.matchedText,
                            options: [.caseInsensitive, .diacriticInsensitive],
                            range: nil,
                            locale: locale
                        ) == .orderedSame
                        textMismatch = equal ? 0 : 1
                    } else {
                        textMismatch = 1
                    }
                } else {
                    textMismatch = 0
                }

                let gapMs: Int64
                let midDistanceMs: Int64
                if let turn = turnByID[candidate.paragraph] {
                    let turnStart = turn.startMs
                    let turnEnd = turn.items.last?.endMs ?? turn.startMs
                    if turnStart <= live.endMs && live.startMs <= turnEnd {
                        gapMs = 0
                    } else if turnEnd < live.startMs {
                        gapMs = live.startMs - turnEnd
                    } else {
                        gapMs = turnStart - live.endMs
                    }
                    let turnMid = turnStart + max(0, turnEnd - turnStart) / 2
                    midDistanceMs = abs(turnMid - liveMid)
                } else {
                    gapMs = Int64.max
                    midDistanceMs = Int64.max
                }

                let score = (textMismatch, gapMs, midDistanceMs)
                if score < bestScore {
                    bestScore = score
                    bestIndex = index
                }
            }

            return PublishedTransitionResult(
                selected: matches[bestIndex],
                selectedIndex: bestIndex,
                shouldNavigate: userSteppedDuringTransition
            )
        }

        return PublishedTransitionResult(
            selected: matches[0],
            selectedIndex: 0,
            shouldNavigate: true
        )
    }
}
