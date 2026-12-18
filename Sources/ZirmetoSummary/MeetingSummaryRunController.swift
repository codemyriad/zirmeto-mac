// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Observation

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
    private struct ActiveRun {
        let runID: UUID
        let task: Task<Void, Never>
        let existingSummary: PersistedMeetingSummary?
    }

    public private(set) var phases: [UUID: MeetingSummaryPhase] = [:]
    @ObservationIgnored private var activeRuns: [UUID: ActiveRun] = [:]
    @ObservationIgnored private let onPhaseChange: ((UUID, MeetingSummaryPhase) -> Void)?

    public init(onPhaseChange: ((UUID, MeetingSummaryPhase) -> Void)? = nil) {
        self.onPhaseChange = onPhaseChange
    }

    public func phase(
        for meetingID: UUID,
        persisted: PersistedMeetingSummary?,
        currentDigest: String? = nil
    ) -> MeetingSummaryPhase {
        if let active = phases[meetingID] {
            if let currentDigest, case .ready(let cached) = active {
                if !cached.transcriptDigest.isEmpty {
                    if !currentDigest.isEmpty, cached.transcriptDigest == currentDigest {
                        return .ready(cached)
                    }
                    // Cached local summary is stale for the current resolved transcript.
                    return persisted.map { .ready($0) } ?? .idle
                }
                return persisted.map { .ready($0) } ?? .ready(cached)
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

    private func setPhase(_ phase: MeetingSummaryPhase, for meetingID: UUID) {
        phases[meetingID] = phase
        onPhaseChange?(meetingID, phase)
    }

    /// Update the phase only if `runID` is still the active run for `meetingID`.
    public func updatePhase(_ phase: MeetingSummaryPhase, for meetingID: UUID, runID: UUID) {
        guard activeRuns[meetingID]?.runID == runID else { return }
        setPhase(phase, for: meetingID)
    }

    /// Cancel the active run for `meetingID`, immediately restoring any existing summary
    /// (or `.cancelled` if no summary existed). The cancelled task's `runID` is invalidated
    /// immediately so its unwinding cannot overwrite the restored phase or a replacement run.
    public func cancel(meetingID: UUID, restoreExisting existing: PersistedMeetingSummary? = nil) {
        let removed = activeRuns.removeValue(forKey: meetingID)
        removed?.task.cancel()
        if let preserved = existing ?? removed?.existingSummary {
            setPhase(.ready(preserved), for: meetingID)
        } else {
            setPhase(.cancelled, for: meetingID)
        }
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
        let runID = UUID()
        setPhase(initialPhase, for: meetingID)

        let task = Task { @MainActor [weak self] in
            await work(runID)
            if let self, self.activeRuns[meetingID]?.runID == runID {
                self.activeRuns.removeValue(forKey: meetingID)
            }
        }
        activeRuns[meetingID] = ActiveRun(
            runID: runID,
            task: task,
            existingSummary: existingSummary
        )
        return task
    }

    /// Handle `CancellationError` from within a running task (e.g., lifecycle preemption).
    /// Restores the existing summary if one existed, gated on `runID`.
    public func handleCancellation(meetingID: UUID, runID: UUID) {
        guard let active = activeRuns[meetingID], active.runID == runID else { return }
        if let preserved = active.existingSummary {
            setPhase(.ready(preserved), for: meetingID)
        } else {
            setPhase(.cancelled, for: meetingID)
        }
    }

    /// Handle failure or stale transcript from within a running task.
    /// When an existing summary was present, restores `.ready(existing)` so regenerating
    /// never wipes out a valid displayed summary; otherwise transitions to `.failed` or `.idle`.
    public func handleFailure(_ message: String?, for meetingID: UUID, runID: UUID) {
        guard let active = activeRuns[meetingID], active.runID == runID else { return }
        if let preserved = active.existingSummary {
            setPhase(.ready(preserved), for: meetingID)
        } else if let message {
            setPhase(.failed(message), for: meetingID)
        } else {
            setPhase(.idle, for: meetingID)
        }
    }
}
