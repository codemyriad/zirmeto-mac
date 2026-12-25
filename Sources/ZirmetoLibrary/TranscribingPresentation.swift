// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// Active pipeline step reported by a transcription worker (D121 / D-1412).
public enum TranscriptionStage: String, Codable, Equatable, Sendable, CaseIterable {
    case reading
    case preparing
    case words
    case speakers
    case saving

    public var stepKey: String {
        "transcribing.step.\(rawValue)"
    }
}

/// Structured progress snapshot emitted by a transcription worker onto `TranscriptionQueue`
/// for `TranscribingStatusView` and `TranscribingPresentation` (D121 / D-1412).
public struct TranscriptionStageProgress: Codable, Equatable, Sendable {
    public let stage: TranscriptionStage
    public let hasSpeakerStage: Bool
    public let resuming: Bool
    public let fraction: Double
    public let audioDoneMs: Int64
    public let speakersDoneMs: Int64
    public let speakersTotalMs: Int64

    public init(
        stage: TranscriptionStage,
        hasSpeakerStage: Bool,
        resuming: Bool,
        fraction: Double,
        audioDoneMs: Int64,
        speakersDoneMs: Int64 = 0,
        speakersTotalMs: Int64 = 0
    ) {
        self.stage = stage
        self.hasSpeakerStage = hasSpeakerStage
        self.resuming = resuming
        self.fraction = fraction.isFinite ? min(1.0, max(0.0, fraction)) : 0.0
        self.audioDoneMs = max(0, audioDoneMs)
        self.speakersDoneMs = max(0, speakersDoneMs)
        self.speakersTotalMs = max(0, speakersTotalMs)
    }
}

/// Attempt-level warm-resume identity and last progress snapshot preserved across
/// startup (`.queued` -> `.running` before the first worker event) and completion
/// (worker exit before asynchronous terminal `LibraryStore` metadata refresh).
public struct TranscriptionAttemptSnapshot: Equatable, Sendable {
    public var resuming: Bool
    public var progress: TranscriptionStageProgress?
    public var awaitingTerminalMetadata: Bool

    public init(
        resuming: Bool,
        progress: TranscriptionStageProgress? = nil,
        awaitingTerminalMetadata: Bool = false
    ) {
        self.resuming = resuming
        self.progress = progress
        self.awaitingTerminalMetadata = awaitingTerminalMetadata
    }
}

/// Pure per-meeting attempt state machine used by `TranscriptionQueue` so startup
/// and completion transitions never regress progress or warm-resume identity.
public struct TranscriptionAttemptTracker: Equatable, Sendable {
    private var snapshots: [String: TranscriptionAttemptSnapshot] = [:]

    public init() {}

    public func snapshot(for path: String) -> TranscriptionAttemptSnapshot? {
        snapshots[path]
    }

    public mutating func enqueue(path: String, hasPartialProgress: Bool) {
        if let existing = snapshots[path], !existing.awaitingTerminalMetadata {
            snapshots[path] = TranscriptionAttemptSnapshot(
                resuming: existing.resuming || hasPartialProgress,
                progress: existing.progress,
                awaitingTerminalMetadata: false
            )
        } else {
            snapshots[path] = TranscriptionAttemptSnapshot(
                resuming: hasPartialProgress,
                progress: nil,
                awaitingTerminalMetadata: false
            )
        }
    }

    public mutating func beginAttempt(path: String, hasPartialProgress: Bool) {
        let resuming: Bool
        if let existing = snapshots[path], !existing.awaitingTerminalMetadata {
            resuming = existing.resuming || hasPartialProgress
        } else {
            resuming = hasPartialProgress
        }
        snapshots[path] = TranscriptionAttemptSnapshot(
            resuming: resuming,
            progress: nil,
            awaitingTerminalMetadata: false
        )
    }

    public mutating func ingestProgress(_ progress: TranscriptionStageProgress, for path: String) {
        snapshots[path] = TranscriptionAttemptSnapshot(
            resuming: progress.resuming,
            progress: progress,
            awaitingTerminalMetadata: false
        )
    }

    public mutating func finishAttempt(path: String, preserveUntilTerminalMetadata: Bool) {
        guard preserveUntilTerminalMetadata else {
            snapshots.removeValue(forKey: path)
            return
        }
        if var existing = snapshots[path] {
            existing.awaitingTerminalMetadata = true
            snapshots[path] = existing
        }
    }

    public mutating func reconcile(activePaths: Set<String>) {
        snapshots = snapshots.filter { path, snapshot in
            !snapshot.awaitingTerminalMetadata || activePaths.contains(path)
        }
    }

    public mutating func clear(path: String) {
        snapshots.removeValue(forKey: path)
    }

    public mutating func clearInactive(keepingActivePath activePath: String?) {
        snapshots = snapshots.filter { path, _ in
            path == activePath
        }
    }

    public mutating func clearAll() {
        snapshots.removeAll()
    }
}

/// L-45 / D121: desktop engines publish retained words, not a live draft for reading.
/// Stage, progress fraction, audio processed, and speaker-checking metrics come strictly
/// from `TranscriptionStageProgress` emitted by the worker (never invented from ETA or words).
public struct TranscribingPresentation: Sendable {
    public enum StepState: Equatable, Sendable {
        case done
        case active
        case upcoming
    }

    public struct Step: Equatable, Sendable, Identifiable {
        public let stage: TranscriptionStage
        public let key: String
        public let state: StepState
        public var id: String { key }

        public init(stage: TranscriptionStage, state: StepState) {
            self.stage = stage
            self.key = stage.stepKey
            self.state = state
        }
    }

    public let isActive: Bool
    public let canStop: Bool
    public let isResuming: Bool
    public let headingKey: String
    public let heading: String
    public let etaSubtitle: String?
    public let status: String
    public let timeLeft: String
    public let wordsSoFar: String
    public let audioDone: String
    public let primaryStatLabelKey: String
    public let primaryStatValue: String
    public let batteryAtFinish: String
    public let progressFraction: Double?
    public let visibleSteps: [Step]

    public static let steps = ["transcribing.step.reading", "transcribing.step.preparing", "transcribing.step.words", "transcribing.step.speakers", "transcribing.step.saving"]

    public static func isActive(_ state: MeetingState) -> Bool {
        state.lifecycle == .saved && [.queued, .running].contains(state.transcript)
    }

    /// Speaker-only listening is unavailable while transcription is active (the listening bar
    /// and speaker timeline are hidden during transcription), while speaker renaming remains
    /// available for published speakers (D130 review).
    public static func canListenToSpeakers(
        state: MeetingState,
        canPlay: Bool,
        isQueuedOrActive: Bool
    ) -> Bool {
        canPlay && !(state.lifecycle == .saved && (isActive(state) || isQueuedOrActive))
    }

    /// Project the system's discharge estimate across the worker's remaining ETA.
    /// Unknown estimates, AC power and absent batteries are supplied as nil.
    public static func batteryAtFinish(etaMinutes: Int64?, chargePercent: Double?, secondsRemaining: Double?) -> Int? {
        guard let etaMinutes, etaMinutes >= 0, let chargePercent,
              chargePercent.isFinite, (0...100).contains(chargePercent),
              let secondsRemaining, secondsRemaining.isFinite, secondsRemaining > 0 else { return nil }
        let fraction = max(0, 1 - Double(etaMinutes) * 60 / secondsRemaining)
        return Int((chargePercent * fraction).rounded())
    }

    public init(state: MeetingState, readOnly: Bool, wordCount: Int, durationMs: Int64?,
                batteryPercentAtFinish: Int? = nil,
                progress: TranscriptionStageProgress? = nil,
                hasPartialProgress: Bool = false,
                retainedAudioDoneMs: Int64? = nil,
                attemptResuming: Bool = false,
                language: ZirmetoLanguage = .system, locale: Locale = .current) {
        isActive = Self.isActive(state)
        canStop = isActive && !readOnly
        if let progress {
            isResuming = progress.resuming
        } else {
            isResuming = attemptResuming || (state.transcript == .queued && hasPartialProgress)
        }
        let catalog = LibraryLocalization.shared
        func text(_ id: String, _ values: [String:String] = [:]) -> String {
            catalog.text(id, values, language:language, locale:locale)
        }

        headingKey = isResuming ? "transcribing.resuming" : "transcribing.heading"
        heading = text(headingKey)

        if let eta = state.etaMinutes, eta > 0 {
            let subtitle = text("transcribing.eta.minutes", ["n":String(eta)])
            etaSubtitle = subtitle
            status = heading + " · " + subtitle
            timeLeft = text("transcribing.stat.timeLeftValue", ["n":String(eta)])
        } else if state.etaMinutes == 0 {
            // Keep the provisional under-minute catalog wording (STATUS-BADGES.md / D121).
            etaSubtitle = nil
            status = text(isResuming ? "states.badge.resuming.underMinute" : "states.badge.transcribing.underMinute")
            timeLeft = text("transcribing.stat.timeLeftValue", ["n":"1"])
        } else {
            etaSubtitle = nil
            status = text(isResuming ? "states.badge.resuming.noEta" : "states.badge.transcribing.noEta")
            timeLeft = "—"
        }

        wordsSoFar = max(0, wordCount).formatted(.number.locale(locale))

        let retainedMs = max(0, retainedAudioDoneMs ?? 0)
        if let durationMs, durationMs > 0 {
            let total = LibraryFormat.position(durationMs)
            let doneText: String
            if let progress {
                let effectiveDoneMs = min(durationMs, max(progress.audioDoneMs, retainedMs))
                if isResuming && effectiveDoneMs == 0 && (progress.stage == .reading || progress.stage == .preparing) {
                    doneText = "—"
                } else {
                    doneText = LibraryFormat.position(effectiveDoneMs)
                }
            } else if isResuming && retainedMs > 0 {
                doneText = LibraryFormat.position(min(durationMs, retainedMs))
            } else {
                doneText = "—"
            }
            audioDone = text("transcribing.stat.audioDoneValue", ["done":doneText, "total":total])
        } else {
            audioDone = "—"
        }

        if let progress, progress.stage == .speakers {
            primaryStatLabelKey = "transcribing.stat.speakersChecked"
            if progress.speakersTotalMs > 0 {
                let clampedDone = min(progress.speakersTotalMs, max(0, progress.speakersDoneMs))
                primaryStatValue = text("transcribing.stat.audioDoneValue", [
                    "done": LibraryFormat.position(clampedDone),
                    "total": LibraryFormat.position(progress.speakersTotalMs)
                ])
            } else {
                primaryStatValue = "—"
            }
        } else {
            primaryStatLabelKey = "transcribing.stat.audioDone"
            primaryStatValue = audioDone
        }

        batteryAtFinish = batteryPercentAtFinish.flatMap { (0...100).contains($0) ? $0 : nil }
            .map { text("transcribing.stat.batteryValue", ["percent":String($0)]) } ?? "—"

        progressFraction = progress?.fraction

        if let progress {
            let stages = TranscriptionStage.allCases.filter { $0 != .speakers || progress.hasSpeakerStage }
            if progress.fraction >= 1.0 {
                visibleSteps = stages.map { Step(stage: $0, state: .done) }
            } else {
                let allStages = TranscriptionStage.allCases
                let activeRank = allStages.firstIndex(of: progress.stage) ?? 0
                visibleSteps = stages.map { stage in
                    let rank = allStages.firstIndex(of: stage) ?? 0
                    let state: StepState
                    if rank < activeRank {
                        state = .done
                    } else if rank == activeRank {
                        state = .active
                    } else {
                        state = .upcoming
                    }
                    return Step(stage: stage, state: state)
                }
            }
        } else {
            visibleSteps = TranscriptionStage.allCases.map { Step(stage: $0, state: .upcoming) }
        }
    }
}
