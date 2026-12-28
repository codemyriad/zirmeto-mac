// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Observation
import ZirmetoLibrary

/// Per-meeting summary run state machine with per-run identity gating.
///
/// Ensures that:
/// - Cancelling a regeneration preserves any existing summary (`.ready(existing)`) instead of
///   clobbering it with `.cancelled`.
/// - Stale callbacks, error handlers, and `defer` task cleanup from a cancelled or superseded
///   run can never overwrite a replacement run's phase or clear its active-run entry.
@MainActor
@Observable
public final class MeetingSummaryRunController {
    private final class RunOwnershipTable: @unchecked Sendable {
        private let lock = NSLock()
        private var currentRunByMeeting: [UUID: UUID] = [:]

        func set(_ runID: UUID, for meetingID: UUID) {
            lock.lock()
            currentRunByMeeting[meetingID] = runID
            lock.unlock()
        }

        func clear(for meetingID: UUID, matching runID: UUID? = nil) {
            lock.lock()
            if let runID {
                if currentRunByMeeting[meetingID] == runID {
                    currentRunByMeeting.removeValue(forKey: meetingID)
                }
            } else {
                currentRunByMeeting.removeValue(forKey: meetingID)
            }
            lock.unlock()
        }

        func isCurrent(meetingID: UUID, runID: UUID) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return currentRunByMeeting[meetingID] == runID
        }
    }

    private struct ActiveRun {
        let runID: UUID
        let task: Task<Void, Never>
        let existingSummary: PersistedMeetingSummary?
        var committedSummary: PersistedMeetingSummary?
    }

    private struct ReadyCacheState {
        let summary: PersistedMeetingSummary
        let replacedSummary: PersistedMeetingSummary?
    }

    public private(set) var phases: [UUID: MeetingSummaryPhase] = [:]
    @ObservationIgnored private var activeRuns: [UUID: ActiveRun] = [:]
    @ObservationIgnored private var readyCacheByMeeting: [UUID: ReadyCacheState] = [:]
    @ObservationIgnored private let ownership = RunOwnershipTable()
    @ObservationIgnored private let onPhaseChange: ((UUID, MeetingSummaryPhase) -> Void)?
    @ObservationIgnored private let powerGuard: PowerActivityGuard

    public init(
        onPhaseChange: ((UUID, MeetingSummaryPhase) -> Void)? = nil,
        powerGuard: PowerActivityGuard = .shared
    ) {
        self.onPhaseChange = onPhaseChange
        self.powerGuard = powerGuard
    }

    public func phase(
        for meetingID: UUID,
        persisted: PersistedMeetingSummary?,
        currentDigest: String? = nil
    ) -> MeetingSummaryPhase {
        if let active = phases[meetingID] {
            if case .ready(let cached) = active {
                if let currentDigest,
                   !cached.transcriptDigest.isEmpty,
                   (currentDigest.isEmpty || cached.transcriptDigest != currentDigest) {
                    // Cached local summary is stale for the current resolved transcript.
                    readyCacheByMeeting.removeValue(forKey: meetingID)
                    return persisted.map { .ready($0) } ?? .idle
                }
                if let pending = readyCacheByMeeting[meetingID], pending.summary == cached {
                    if persisted == cached {
                        // Scanner caught up; disk is now authoritative.
                        readyCacheByMeeting.removeValue(forKey: meetingID)
                        return .ready(cached)
                    }
                    if persisted == pending.replacedSummary {
                        // Newly committed summary is still propagating through the scanner.
                        return .ready(cached)
                    }
                    // Disk moved to a different summary or deletion; drop the obsolete cache.
                    readyCacheByMeeting.removeValue(forKey: meetingID)
                }
                return persisted.map { .ready($0) } ?? .idle
            }
            return active
        }
        if let persisted {
            return .ready(persisted)
        }
        return .idle
    }

    public func isRunning(for meetingID: UUID) -> Bool {
        let phaseRunning = phases[meetingID]?.isRunning ?? false
        return phaseRunning || activeRuns[meetingID] != nil
    }

    public func isCurrentRun(meetingID: UUID, runID: UUID) -> Bool {
        activeRuns[meetingID]?.runID == runID
    }

    /// Thread-safe synchronous ownership check usable inside writer locks without hopping to `@MainActor`.
    public nonisolated func isCurrentRunSync(meetingID: UUID, runID: UUID) -> Bool {
        ownership.isCurrent(meetingID: meetingID, runID: runID)
    }

    /// Record that `runID` has durably committed `summary` to disk so subsequent cancellation
    /// or failure during title refinement preserves the newly committed summary.
    public func markCommittedSummary(_ summary: PersistedMeetingSummary, for meetingID: UUID, runID: UUID) {
        guard var active = activeRuns[meetingID], active.runID == runID else { return }
        active.committedSummary = summary
        activeRuns[meetingID] = active
        if !summary.transcriptDigest.isEmpty {
            readyCacheByMeeting[meetingID] = ReadyCacheState(
                summary: summary,
                replacedSummary: active.existingSummary
            )
        } else {
            readyCacheByMeeting.removeValue(forKey: meetingID)
        }
    }

    private func setPhase(_ phase: MeetingSummaryPhase, for meetingID: UUID) {
        phases[meetingID] = phase
        onPhaseChange?(meetingID, phase)
    }

    /// Update the phase only if `runID` is still the active run for `meetingID`.
    public func updatePhase(_ phase: MeetingSummaryPhase, for meetingID: UUID, runID: UUID) {
        guard var active = activeRuns[meetingID], active.runID == runID else { return }
        if case .ready(let summary) = phase {
            if summary != active.existingSummary, !summary.transcriptDigest.isEmpty {
                active.committedSummary = summary
                activeRuns[meetingID] = active
                if readyCacheByMeeting[meetingID]?.summary != summary {
                    readyCacheByMeeting[meetingID] = ReadyCacheState(
                        summary: summary,
                        replacedSummary: active.existingSummary
                    )
                }
            } else if active.committedSummary == nil {
                readyCacheByMeeting.removeValue(forKey: meetingID)
            }
        } else if !phase.isRunning, active.committedSummary == nil {
            readyCacheByMeeting.removeValue(forKey: meetingID)
        }
        setPhase(phase, for: meetingID)
    }

    /// Cancel the active run for `meetingID`, immediately restoring any newly committed or
    /// existing summary (or `.cancelled` if none existed). The cancelled task's `runID` is
    /// invalidated immediately (including for off-main writer locks) so its unwinding cannot
    /// overwrite the restored phase, disk metadata, or a replacement run.
    public func cancel(meetingID: UUID, restoreExisting existing: PersistedMeetingSummary? = nil) {
        ownership.clear(for: meetingID)
        let removed = activeRuns.removeValue(forKey: meetingID)
        removed?.task.cancel()
        if let preserved = removed?.committedSummary ?? existing ?? removed?.existingSummary {
            if readyCacheByMeeting[meetingID]?.summary != preserved {
                readyCacheByMeeting.removeValue(forKey: meetingID)
            }
            setPhase(.ready(preserved), for: meetingID)
        } else {
            readyCacheByMeeting.removeValue(forKey: meetingID)
            setPhase(.cancelled, for: meetingID)
        }
    }

    /// Cancel any active run and discard cached phase state for a removed meeting.
    public func clear(meetingID: UUID) {
        ownership.clear(for: meetingID)
        let removed = activeRuns.removeValue(forKey: meetingID)
        removed?.task.cancel()
        readyCacheByMeeting.removeValue(forKey: meetingID)
        phases.removeValue(forKey: meetingID)
    }

    /// Start a new summary run gated by a fresh `runID`.
    /// Returns the created `Task` if started, or `nil` if rejected (e.g., already running,
    /// or `regenerate == false` when an existing summary is already present).
    @discardableResult
    public func startRun(
        meetingID: UUID,
        existingSummary: PersistedMeetingSummary?,
        regenerate: Bool,
        initialPhase: MeetingSummaryPhase = .summarizing,
        work: @escaping @MainActor (_ runID: UUID) async -> Void
    ) -> Task<Void, Never>? {
        guard !isRunning(for: meetingID) else { return nil }
        if !regenerate, existingSummary != nil {
            return nil
        }
        if readyCacheByMeeting[meetingID]?.summary != existingSummary {
            readyCacheByMeeting.removeValue(forKey: meetingID)
        }
        let runID = UUID()
        ownership.set(runID, for: meetingID)
        setPhase(initialPhase, for: meetingID)
        let powerLease = powerGuard.acquire(reason: "Zirmeto local summarization")

        let task = Task { @MainActor [weak self] in
            defer { powerLease.release() }
            await work(runID)
            if let self, self.activeRuns[meetingID]?.runID == runID {
                self.ownership.clear(for: meetingID, matching: runID)
                self.activeRuns.removeValue(forKey: meetingID)
            }
        }
        activeRuns[meetingID] = ActiveRun(
            runID: runID,
            task: task,
            existingSummary: existingSummary,
            committedSummary: nil
        )
        return task
    }

    /// Handle `CancellationError` from within a running task (e.g., lifecycle preemption).
    /// Restores the newly committed summary (or prior existing summary) if one exists, gated on `runID`.
    public func handleCancellation(meetingID: UUID, runID: UUID) {
        guard let active = activeRuns[meetingID], active.runID == runID else { return }
        if let preserved = active.committedSummary ?? active.existingSummary {
            if readyCacheByMeeting[meetingID]?.summary != preserved {
                readyCacheByMeeting.removeValue(forKey: meetingID)
            }
            setPhase(.ready(preserved), for: meetingID)
        } else {
            readyCacheByMeeting.removeValue(forKey: meetingID)
            setPhase(.cancelled, for: meetingID)
        }
    }

    /// Handle failure or stale transcript from within a running task.
    /// When a committed or existing summary is present, restores `.ready(preserved)` so regenerating
    /// or post-commit title failure never wipes out a valid displayed summary.
    public func handleFailure(_ message: String?, for meetingID: UUID, runID: UUID) {
        guard let active = activeRuns[meetingID], active.runID == runID else { return }
        if let preserved = active.committedSummary ?? active.existingSummary {
            if readyCacheByMeeting[meetingID]?.summary != preserved {
                readyCacheByMeeting.removeValue(forKey: meetingID)
            }
            setPhase(.ready(preserved), for: meetingID)
        } else if let message {
            readyCacheByMeeting.removeValue(forKey: meetingID)
            setPhase(.failed(message), for: meetingID)
        } else {
            readyCacheByMeeting.removeValue(forKey: meetingID)
            setPhase(.idle, for: meetingID)
        }
    }
}
