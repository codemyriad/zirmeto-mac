// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Observation
import ZirmetoLibrary

/// Off-main cache for `MeetingSummaryStore.transcriptDigest(for:)` keyed by all resolved
/// transcript inputs (transcript status, origin, word-end bounding, speakers including names/
/// labels/background/order, speaker merges, audio track timings, and resolved words).
///
/// Ensures SwiftUI summary phase lookups never synchronously rebuild turns or hash transcripts
/// on `@MainActor`, while automatically invalidating on any speaker, merge, background, timing,
/// or transcript change.
@MainActor
@Observable
public final class MeetingTranscriptDigestCache {
    public struct InputKey: Equatable, Sendable {
        public let transcriptStatus: TranscriptStatus
        public let origin: MeetingOrigin
        public let wordEndsBoundedByAudio: Bool
        public let speakers: [MeetingSpeaker]
        public let mergedInto: [String: String]
        public let audioTracks: [LibraryAudioTrack]
        public let transcriptItems: [LibraryTranscriptItem]

        public init(meeting: LibraryMeeting) {
            self.transcriptStatus = meeting.state.transcript
            self.origin = meeting.state.origin
            self.wordEndsBoundedByAudio = meeting.wordEndsBoundedByAudio
            self.speakers = meeting.speakers
            self.mergedInto = meeting.mergedInto
            self.audioTracks = meeting.audioTracks
            self.transcriptItems = meeting.transcriptItems
        }
    }

    public enum LookupResult: Equatable, Sendable {
        case resolved(String?)
        case pending
    }

    private struct CacheEntry {
        let key: InputKey
        let digest: String?
    }

    private struct InFlightEntry {
        let key: InputKey
        let task: Task<Void, Never>
    }

    private var entries: [UUID: CacheEntry] = [:]
    @ObservationIgnored private var inFlight: [UUID: InFlightEntry] = [:]
    @ObservationIgnored private let compute: @Sendable (LibraryMeeting) -> String?

    public init(
        compute: @escaping @Sendable (LibraryMeeting) -> String? = { MeetingSummaryStore.transcriptDigest(for: $0) }
    ) {
        self.compute = compute
    }

    /// Synchronous read-only lookup; never blocks `@MainActor` or schedules background work.
    public func cachedDigest(for meeting: LibraryMeeting) -> LookupResult {
        if meeting.state.transcript != .done || meeting.transcriptItems.isEmpty {
            return .resolved(nil)
        }
        if let precomputed = meeting.resolvedTranscriptDigest {
            return .resolved(precomputed)
        }
        let key = InputKey(meeting: meeting)
        if let entry = entries[meeting.id], entry.key == key {
            return .resolved(entry.digest)
        }
        return .pending
    }

    /// Returns the cached digest when inputs match; otherwise schedules a single deduplicated
    /// off-thread computation and returns `.pending` without blocking `@MainActor`.
    public func digest(for meeting: LibraryMeeting) -> LookupResult {
        if meeting.state.transcript != .done || meeting.transcriptItems.isEmpty {
            cancelInFlight(for: meeting.id)
            return .resolved(nil)
        }
        if let precomputed = meeting.resolvedTranscriptDigest {
            cancelInFlight(for: meeting.id)
            return .resolved(precomputed)
        }
        let key = InputKey(meeting: meeting)
        if let entry = entries[meeting.id], entry.key == key {
            return .resolved(entry.digest)
        }
        if let existing = inFlight[meeting.id], existing.key == key {
            return .pending
        }
        inFlight[meeting.id]?.task.cancel()
        let meetingID = meeting.id
        let compute = self.compute
        let task = Task { @MainActor [weak self] in
            let computed = await Task.detached(priority: .userInitiated) {
                compute(meeting)
            }.value
            guard let self, !Task.isCancelled else { return }
            guard self.inFlight[meetingID]?.key == key else { return }
            self.inFlight.removeValue(forKey: meetingID)
            self.entries[meetingID] = CacheEntry(key: key, digest: computed)
        }
        inFlight[meetingID] = InFlightEntry(key: key, task: task)
        return .pending
    }

    public func invalidate(meetingID: UUID) {
        cancelInFlight(for: meetingID)
        entries.removeValue(forKey: meetingID)
    }

    /// Await any currently scheduled off-thread digest computation for `meetingID`.
    public func waitForPending(meetingID: UUID) async {
        await inFlight[meetingID]?.task.value
    }

    private func cancelInFlight(for meetingID: UUID) {
        inFlight.removeValue(forKey: meetingID)?.task.cancel()
    }

    /// Resolve the displayed `MeetingSummaryPhase` without synchronously hashing on `@MainActor`.
    /// Skips digest computation completely for active runs and public-only summaries.
    public func resolvePhase(
        for meeting: LibraryMeeting,
        runController: MeetingSummaryRunController
    ) -> MeetingSummaryPhase {
        let activePhase = runController.phases[meeting.id]
        if let activePhase, activePhase.isRunning {
            return activePhase
        }
        let hasCachedLocalReady: Bool
        if case .ready(let cached)? = activePhase, !cached.transcriptDigest.isEmpty {
            hasCachedLocalReady = true
        } else {
            hasCachedLocalReady = false
        }
        let needsDigest = meeting.summaryRecord != nil || hasCachedLocalReady
        guard needsDigest else {
            return runController.phase(
                for: meeting.id,
                persisted: Self.publicFallbackSummary(for: meeting),
                currentDigest: nil
            )
        }
        switch digest(for: meeting) {
        case .resolved(let currentDigest):
            let persisted = Self.existingSummary(for: meeting, currentDigest: currentDigest)
            return runController.phase(
                for: meeting.id,
                persisted: persisted,
                currentDigest: currentDigest ?? ""
            )
        case .pending:
            return Self.publicFallbackSummary(for: meeting).map { .ready($0) } ?? .idle
        }
    }

    public static func publicFallbackSummary(for meeting: LibraryMeeting) -> PersistedMeetingSummary? {
        guard let publicMarkdown = meeting.publicSummaryMarkdown, !publicMarkdown.isEmpty else {
            return nil
        }
        return PersistedMeetingSummary(
            markdown: publicMarkdown,
            modelId: "portable",
            promptVersion: PersistedMeetingSummary.currentPromptVersion,
            generatedAtUtc: "",
            transcriptDigest: ""
        )
    }

    /// D123: Check `transcriptDigest` before displaying or reusing any local summary.
    /// Falls back to the public `summary.md` attachment when absent, stale, or unverifiable.
    public static func existingSummary(
        for meeting: LibraryMeeting,
        currentDigest: String?
    ) -> PersistedMeetingSummary? {
        if let record = meeting.summaryRecord,
           record.isValid,
           let currentDigest,
           record.transcriptDigest == currentDigest {
            return PersistedMeetingSummary(
                markdown: record.markdown,
                modelId: record.modelId,
                promptVersion: record.promptVersion,
                generatedAtUtc: record.generatedAtUtc,
                transcriptDigest: record.transcriptDigest
            )
        }
        return publicFallbackSummary(for: meeting)
    }
}
