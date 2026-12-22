// SPDX-License-Identifier: GPL-3.0-or-later
import ZirmetoLibrary
import ZirmetoTranscription
import Foundation
import Observation

@MainActor @Observable final class MeetingFindModel {
    var visible = false
    var query = ""
    var focused = false
    private(set) var matches: [TranscriptFind.Match] = []
    private(set) var selected: TranscriptFind.Match?
    private(set) var ranges: [Int:[NSRange]] = [:]
    private(set) var selectedIndex: Int?
    private(set) var focusRequest = 0
    private(set) var handledFocusRequest = 0
    private(set) var searching = false
    private(set) var completedQuery: String?
    private(set) var completedRevision = 0
    @ObservationIgnored private var revision = 0

    func requestFocus() { visible = true; focusRequest &+= 1 }
    func close() {
        revision &+= 1
        visible = false
        query = ""
        focused = false
        matches = []
        selected = nil
        ranges = [:]
        selectedIndex = nil
        searching = false
        completedQuery = nil
    }
    func consumeFocusRequest() -> Bool {
        guard handledFocusRequest != focusRequest else { return false }
        handledFocusRequest = focusRequest
        return true
    }
    func step(_ direction: TranscriptFind.Direction) {
        selected = TranscriptFind.adjacent(to: selected, direction: direction, in: matches)
        selectedIndex = selected.flatMap { matches.firstIndex(of: $0) }
    }
    var status: String {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if matches.isEmpty {
            return UXText.text("mac.legacy.match.none", ["query": trimmed])
        }
        return UXText.text("meeting.find.position", [
            "index": ((selectedIndex ?? 0) + 1).formatted(.number.locale(UXText.locale)),
            "count": matches.count.formatted(.number.locale(UXText.locale)),
        ])
    }
    /// Stable negative paragraph ID for live transcript segment at `index` so find matches
    /// never collide with published turn IDs (`0, 1, ...`).
    nonisolated static func liveParagraphID(for index: Int) -> Int { -(index + 1) }

    func search(
        turns: [MeetingPresentation.Turn],
        liveSegments: [LiveTranscriptSegment] = [],
        meeting: LibraryMeeting,
        language: ZirmetoLanguage,
        locale: Locale
    ) async {
        revision &+= 1
        let requestedRevision = revision
        let requestedQuery = query
        let previous = selected
        matches = []; selected = nil; ranges = [:]; selectedIndex = nil; searching = true
        defer { if requestedRevision == revision { searching = false } }
        guard !requestedQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            completedQuery = requestedQuery
            completedRevision &+= 1
            return
        }
        let task = Task.detached {
            let paragraphs: [TranscriptFind.Paragraph]
            if turns.isEmpty && !liveSegments.isEmpty {
                paragraphs = liveSegments.enumerated().map { index, segment in
                    TranscriptFind.Paragraph(id: Self.liveParagraphID(for: index), text: segment.text)
                }
            } else {
                let fallback = LibraryLocalization.shared.text("common.speaker.unnamed", ["n":"1"], language:language, locale:locale)
                let names = Dictionary(uniqueKeysWithValues: Set(turns.map(\.speaker)).map { id in
                    (id, meeting.speaker(for:id)?.displayName(language:language,locale:locale) ?? fallback)
                })
                let backgroundIDs = meeting.backgroundSpeakerIDs
                paragraphs = try TranscriptFind.paragraphs(in: turns, names: names, background: backgroundIDs, locale: locale, language: language)
            }
            let found = try TranscriptFind.matches(in: paragraphs, query: requestedQuery, locale: locale)
            try Task.checkCancellation()
            return (matches: found, ranges: Dictionary(grouping: found, by: \.paragraph).mapValues { $0.map(\.range) })
        }
        do {
            let found = try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: { task.cancel() })
            guard !Task.isCancelled, requestedRevision == revision, requestedQuery == query else { return }
            matches = found.matches; ranges = found.ranges
            selected = previous.flatMap { found.matches.contains($0) ? $0 : nil } ?? found.matches.first
            selectedIndex = selected.flatMap { found.matches.firstIndex(of: $0) }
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
