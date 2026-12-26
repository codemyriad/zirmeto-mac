// SPDX-License-Identifier: GPL-3.0-or-later
import ZirmetoLibrary
import ZirmetoTranscription
import Foundation
import Observation

@MainActor @Observable final class MeetingFindModel {
    enum NavigationTarget: Equatable {
        case turn(Int)
        case liveSegment(String)
    }

    var visible = false
    var query = ""
    var focused = false
    private(set) var matches: [TranscriptFind.Match] = []
    private(set) var selected: TranscriptFind.Match?
    private(set) var ranges: [Int: [NSRange]] = [:]
    private(set) var liveMatches: [LiveTranscriptFind.Match] = []
    private(set) var selectedLiveMatch: LiveTranscriptFind.Match?
    private(set) var liveRanges: [String: [NSRange]] = [:]
    private(set) var selectedIndex: Int?
    private(set) var navigationTarget: NavigationTarget?
    private(set) var navigationRequestID = 0
    private(set) var focusRequest = 0
    private(set) var handledFocusRequest = 0
    private(set) var searching = false
    private(set) var completedQuery: String?
    private(set) var completedRevision = 0
    @ObservationIgnored private var revision = 0
    @ObservationIgnored private var selectionGeneration = 0

    var hasMatches: Bool {
        !matches.isEmpty || !liveMatches.isEmpty
    }

    var hasAnySelection: Bool {
        selected != nil || selectedLiveMatch != nil
    }

    func requestFocus() { visible = true; focusRequest &+= 1 }
    func close() {
        revision &+= 1
        visible = false
        query = ""
        focused = false
        matches = []
        selected = nil
        ranges = [:]
        liveMatches = []
        selectedLiveMatch = nil
        liveRanges = [:]
        selectedIndex = nil
        navigationTarget = nil
        searching = false
        completedQuery = nil
    }
    func consumeFocusRequest() -> Bool {
        guard handledFocusRequest != focusRequest else { return false }
        handledFocusRequest = focusRequest
        return true
    }
    func step(_ direction: TranscriptFind.Direction) {
        selectionGeneration &+= 1
        if !liveMatches.isEmpty {
            if let next = LiveTranscriptFind.adjacent(to: selectedLiveMatch, direction: direction, in: liveMatches) {
                selectedLiveMatch = next.match
                selectedIndex = next.index
                navigationTarget = .liveSegment(next.match.segmentID)
                navigationRequestID &+= 1
            }
            return
        }
        selected = TranscriptFind.adjacent(to: selected, direction: direction, in: matches)
        selectedIndex = selected.flatMap { matches.firstIndex(of: $0) }
        if let selected {
            navigationTarget = .turn(selected.paragraph)
            navigationRequestID &+= 1
        }
    }
    var status: String {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let total = !liveMatches.isEmpty ? liveMatches.count : matches.count
        if total == 0 {
            return UXText.text("mac.legacy.match.none", ["query": trimmed])
        }
        return UXText.text("meeting.find.position", [
            "index": ((selectedIndex ?? 0) + 1).formatted(.number.locale(UXText.locale)),
            "count": total.formatted(.number.locale(UXText.locale)),
        ])
    }

    func search(
        turns: [MeetingPresentation.Turn],
        liveSegments: [LiveTranscriptSegment] = [],
        usePublishedTurns: Bool = true,
        meeting: LibraryMeeting,
        language: ZirmetoLanguage,
        locale: Locale
    ) async {
        revision &+= 1
        let requestedRevision = revision
        let requestedQuery = query
        let trimmed = requestedQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let isSameQueryRefresh = (completedQuery == requestedQuery) && !trimmed.isEmpty
        let initialSelectionGeneration = selectionGeneration
        let previousTurnSelection = selected
        let previousLiveSelection = selectedLiveMatch

        // Keep existing results visible during a same-query refresh so publication is atomic
        // and never drops highlights or triggers a spurious scroll-back (D130 review).
        if !isSameQueryRefresh {
            matches = []
            selected = nil
            ranges = [:]
            liveMatches = []
            selectedLiveMatch = nil
            liveRanges = [:]
            selectedIndex = nil
            navigationTarget = nil
        }
        searching = true
        defer { if requestedRevision == revision { searching = false } }

        guard !trimmed.isEmpty else {
            matches = []
            selected = nil
            ranges = [:]
            liveMatches = []
            selectedLiveMatch = nil
            liveRanges = [:]
            selectedIndex = nil
            navigationTarget = nil
            completedQuery = requestedQuery
            completedRevision &+= 1
            return
        }

        let effectiveTurns = usePublishedTurns ? turns : []
        if LiveTranscriptFind.searchSource(
            publishedTurnsReady: usePublishedTurns,
            hasPublishedTurns: !turns.isEmpty,
            hasLiveSegments: !liveSegments.isEmpty
        ) == .live {
            let task = Task.detached {
                try LiveTranscriptFind.search(
                    segments: liveSegments,
                    query: requestedQuery,
                    locale: locale,
                    previousSelection: previousLiveSelection,
                    isSameQueryRefresh: isSameQueryRefresh
                )
            }
            do {
                let result = try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: { task.cancel() })
                guard !Task.isCancelled, requestedRevision == revision, requestedQuery == query else { return }
                // Reconcile against the latest live selection at publication time so Next/Previous
                // steps taken while this refresh was suspended are never overwritten (D130 review).
                let reconciled = LiveTranscriptFind.reconcileSelection(
                    in: result.matches,
                    preferredSelection: isSameQueryRefresh ? selectedLiveMatch : nil,
                    isSameQueryRefresh: isSameQueryRefresh
                )
                // Atomic publication of live search results.
                matches = []
                selected = nil
                ranges = [:]
                liveMatches = result.matches
                liveRanges = result.rangesBySegmentID
                selectedLiveMatch = reconciled.selected
                selectedIndex = reconciled.selectedIndex
                if reconciled.shouldNavigate, let target = reconciled.selected {
                    navigationTarget = .liveSegment(target.segmentID)
                    navigationRequestID &+= 1
                }
                completedQuery = requestedQuery
                completedRevision &+= 1
            } catch is CancellationError { }
            catch { assertionFailure("Unexpected live transcript find failure: \(error)") }
            return
        }

        let task = Task.detached {
            let fallback = LibraryLocalization.shared.text("common.speaker.unnamed", ["n": "1"], language: language, locale: locale)
            let names = Dictionary(uniqueKeysWithValues: Set(effectiveTurns.map(\.speaker)).map { id in
                (id, meeting.speaker(for: id)?.displayName(language: language, locale: locale) ?? fallback)
            })
            let backgroundIDs = meeting.backgroundSpeakerIDs
            let paragraphs = try TranscriptFind.paragraphs(in: effectiveTurns, names: names, background: backgroundIDs, locale: locale, language: language)
            let found = try TranscriptFind.matches(in: paragraphs, query: requestedQuery, locale: locale)
            try Task.checkCancellation()
            let transition = LiveTranscriptFind.resolvePublishedSelection(
                matches: found,
                paragraphs: paragraphs,
                turns: effectiveTurns,
                previousTurnSelection: previousTurnSelection,
                previousLiveSelection: previousLiveSelection,
                isSameQueryRefresh: isSameQueryRefresh,
                locale: locale
            )
            return (
                matches: found,
                paragraphs: paragraphs,
                ranges: Dictionary(grouping: found, by: \.paragraph).mapValues { $0.map(\.range) },
                transition: transition
            )
        }
        do {
            let found = try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: { task.cancel() })
            guard !Task.isCancelled, requestedRevision == revision, requestedQuery == query else { return }
            var resolvedTransition = found.transition
            var resolvedGeneration = initialSelectionGeneration
            // If the user stepped Next/Previous while the detached search was in flight,
            // re-resolve off-main against the latest selection and validate generation before
            // publishing (navigating to the published match when stepping during finalization).
            while isSameQueryRefresh && selectionGeneration != resolvedGeneration {
                let targetGeneration = selectionGeneration
                let latestTurn = selected
                let latestLive = selectedLiveMatch
                let steppedDuringRefresh = targetGeneration != initialSelectionGeneration
                let matchesSnapshot = found.matches
                let paragraphsSnapshot = found.paragraphs
                let reconcileTask = Task.detached {
                    LiveTranscriptFind.resolvePublishedSelection(
                        matches: matchesSnapshot,
                        paragraphs: paragraphsSnapshot,
                        turns: effectiveTurns,
                        previousTurnSelection: latestTurn,
                        previousLiveSelection: latestLive,
                        isSameQueryRefresh: isSameQueryRefresh,
                        userSteppedDuringTransition: steppedDuringRefresh,
                        locale: locale
                    )
                }
                resolvedTransition = await withTaskCancellationHandler(
                    operation: { await reconcileTask.value },
                    onCancel: { reconcileTask.cancel() }
                )
                guard !Task.isCancelled, requestedRevision == revision, requestedQuery == query else { return }
                resolvedGeneration = targetGeneration
            }
            // Atomic publication of published-turn search results.
            liveMatches = []
            selectedLiveMatch = nil
            liveRanges = [:]
            matches = found.matches
            ranges = found.ranges
            selected = resolvedTransition.selected
            selectedIndex = resolvedTransition.selectedIndex
            if resolvedTransition.shouldNavigate, let nextSelected = resolvedTransition.selected {
                navigationTarget = .turn(nextSelected.paragraph)
                navigationRequestID &+= 1
            }
            completedQuery = requestedQuery
            completedRevision &+= 1
        } catch is CancellationError { }
        catch { assertionFailure("Unexpected transcript find failure: \(error)") }
    }
    func waitForCompletion(of query: String, after previousRevision: Int) async {
        while searching || completedQuery != query || completedRevision == previousRevision {
            let (events, signal) = AsyncStream<Void>.makeStream()
            withObservationTracking {
                _ = searching
                _ = completedQuery
                _ = completedRevision
            } onChange: {
                signal.yield()
                signal.finish()
            }
            var iterator = events.makeAsyncIterator()
            _ = await iterator.next()
        }
    }
}
