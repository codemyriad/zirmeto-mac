// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import ZirmetoLibrary

/// Wire envelope emitted by speech workers on stdout during `transcribeMeeting` (D121 / D-1412).
public struct TranscriptionProgressEvent: Codable, Equatable, Sendable {
    public static let eventName = "transcriptionProgress"

    public let event: String
    public let progress: TranscriptionStageProgress

    public init(progress: TranscriptionStageProgress) {
        self.event = Self.eventName
        self.progress = progress
    }

    public static func decode(_ data: Data) -> TranscriptionStageProgress? {
        guard let envelope = try? JSONDecoder().decode(TranscriptionProgressEvent.self, from: data),
              envelope.event == Self.eventName else { return nil }
        return envelope.progress
    }
}

/// Computes monotonic, stage-aware `TranscriptionStageProgress` snapshots for `MeetingTranscriber.run`.
struct TranscriptionProgressTracker {
    private(set) var stage: TranscriptionStage = .reading
    private(set) var hasSpeakerStage: Bool
    private(set) var resuming: Bool
    private(set) var meetingDurationMs: Int64
    private(set) var audioDoneMs: Int64
    private(set) var speakersDoneMs: Int64 = 0
    private(set) var speakersTotalMs: Int64 = 0
    private(set) var fraction: Double = 0.02

    init(
        hasSpeakerStage: Bool,
        resuming: Bool,
        meetingDurationMs: Int64,
        retainedAudioDoneMs: Int64
    ) {
        self.hasSpeakerStage = hasSpeakerStage
        self.resuming = resuming
        let total = max(0, meetingDurationMs)
        self.meetingDurationMs = total
        self.audioDoneMs = total > 0 ? min(total, max(0, retainedAudioDoneMs)) : max(0, retainedAudioDoneMs)
    }

    func snapshot() -> TranscriptionStageProgress {
        TranscriptionStageProgress(
            stage: stage,
            hasSpeakerStage: hasSpeakerStage,
            resuming: resuming,
            fraction: fraction,
            audioDoneMs: audioDoneMs,
            speakersDoneMs: speakersDoneMs,
            speakersTotalMs: speakersTotalMs
        )
    }

    mutating func markResuming() {
        resuming = true
    }

    mutating func updatePreparing(completedTracks: Int, totalTracks: Int) -> TranscriptionStageProgress {
        stage = .preparing
        let ratio = totalTracks > 0 ? min(1.0, max(0.0, Double(completedTracks) / Double(totalTracks))) : 1.0
        fraction = max(fraction, 0.02 + 0.06 * ratio)
        return snapshot()
    }

    mutating func configureAfterPlanning(
        meetingDurationMs: Int64,
        hasSpeakerStage: Bool,
        speakersTotalMs: Int64
    ) {
        self.meetingDurationMs = max(self.meetingDurationMs, max(0, meetingDurationMs))
        self.hasSpeakerStage = hasSpeakerStage
        self.speakersTotalMs = max(0, speakersTotalMs)
        if self.meetingDurationMs > 0 {
            self.audioDoneMs = min(self.meetingDurationMs, self.audioDoneMs)
        }
    }

    mutating func updateWords(processedSeconds: Double, totalSpeechSeconds: Double) -> TranscriptionStageProgress {
        stage = .words
        let wordsRatio: Double
        if totalSpeechSeconds > 0 {
            wordsRatio = min(1.0, max(0.0, processedSeconds / totalSpeechSeconds))
        } else {
            wordsRatio = 1.0
        }
        if meetingDurationMs > 0 {
            let computed = Int64((wordsRatio * Double(meetingDurationMs)).rounded())
            audioDoneMs = min(meetingDurationMs, max(audioDoneMs, computed))
        }
        let wordsEnd = hasSpeakerStage ? 0.90 : 0.96
        let wordsFraction = 0.08 + (wordsEnd - 0.08) * wordsRatio
        fraction = max(fraction, min(wordsEnd, wordsFraction))
        return snapshot()
    }

    mutating func updateSpeakers(doneMs: Int64) -> TranscriptionStageProgress {
        stage = .speakers
        if meetingDurationMs > 0 {
            audioDoneMs = meetingDurationMs
        }
        let clampedDone = speakersTotalMs > 0 ? min(speakersTotalMs, max(speakersDoneMs, doneMs)) : max(speakersDoneMs, doneMs)
        speakersDoneMs = clampedDone
        let speakerRatio = speakersTotalMs > 0 ? min(1.0, max(0.0, Double(speakersDoneMs) / Double(speakersTotalMs))) : 1.0
        // D121 / COMPONENTS.md §13: interpolate the bar (90% -> 99%) from diarizer progress.
        let speakerFraction = 0.90 + 0.09 * speakerRatio
        fraction = max(fraction, min(0.99, speakerFraction))
        return snapshot()
    }

    mutating func enterSaving() -> TranscriptionStageProgress {
        stage = .saving
        if meetingDurationMs > 0 {
            audioDoneMs = meetingDurationMs
        }
        if hasSpeakerStage, speakersTotalMs > 0 {
            speakersDoneMs = speakersTotalMs
        }
        fraction = max(fraction, 0.99)
        return snapshot()
    }

    mutating func finish() -> TranscriptionStageProgress {
        stage = .saving
        if meetingDurationMs > 0 {
            audioDoneMs = meetingDurationMs
        }
        if hasSpeakerStage, speakersTotalMs > 0 {
            speakersDoneMs = speakersTotalMs
        }
        fraction = 1.0
        return snapshot()
    }
}

/// A transcript has speaker IDs, not source-track IDs. On resume, replace a
/// speaker's saved prefix only as far as every one of its tracks has reached.
/// Both halves use word starts, so a word crossing the frontier belongs to
/// exactly one half even when recognition ends beyond its segment boundary.
struct TranscriptProgress {
    struct Item { let word: LibraryTranscriptItem; let track: Int; let ordinal: Int }
    let previous: [LibraryTranscriptItem]
    let speakers: [String]
    private var through: [Int64]
    init(previous: [LibraryTranscriptItem], speakers: [String]) {
        self.previous = previous; self.speakers = speakers
        through = Array(repeating:Int64.min,count:speakers.count)
    }
    mutating func advance(track: Int, to time: Int64) { through[track] = max(through[track],time) }
    mutating func finish(track: Int) { through[track] = .max }
    func published(_ items: [Item], complete: Bool = false) -> [LibraryTranscriptItem] {
        var frontier: [String:Int64] = [:]
        for (index,speaker) in speakers.enumerated() { frontier[speaker] = min(frontier[speaker,default:.max],through[index]) }
        let oldSpeakers = Set(previous.map(\.speaker))
        let fresh = complete ? items : items.filter {
            !oldSpeakers.contains($0.word.speaker) || $0.word.startMs < frontier[$0.word.speaker,default:.min]
        }
        let tail: [Item] = complete ? [] : previous.enumerated().compactMap { index,word in
            guard word.startMs >= frontier[word.speaker,default:.min] else { return nil }
            return Item(word:word,track:speakers.firstIndex(of:word.speaker) ?? Int.max,ordinal:items.count + index)
        }
        return (fresh + tail).sorted {
            if $0.word.startMs != $1.word.startMs { return $0.word.startMs < $1.word.startMs }
            if $0.word.endMs != $1.word.endMs { return $0.word.endMs < $1.word.endMs }
            if $0.track != $1.track { return $0.track < $1.track }
            return $0.ordinal < $1.ordinal
        }.map(\.word)
    }
}
