// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Testing
@testable import ZirmetoLibrary

struct TranscribingPresentationTests {
    private func presentation(_ state: MeetingState, readOnly: Bool = false,
                              language: ZirmetoLanguage = .en) -> TranscribingPresentation {
        .init(state:state, readOnly:readOnly, wordCount:1234, durationMs:120_000,
              language:language, locale:Locale(identifier:"en_GB"))
    }
    @Test func activeStatesAndReadOnlyControlsRespectLifecycle() {
        for transcript in [TranscriptStatus.queued, .running] {
            let state = MeetingState(transcript:transcript)
            #expect(presentation(state).isActive)
            #expect(presentation(state).canStop)
            #expect(!presentation(state,readOnly:true).canStop)
            for lifecycle in [MeetingLifecycle.recording, .saving] {
                #expect(!presentation(.init(lifecycle:lifecycle,transcript:transcript)).isActive)
            }
        }
        for transcript in [TranscriptStatus.none, .done, .failed, .damaged] {
            #expect(!presentation(.init(transcript:transcript)).isActive)
            #expect(!presentation(.init(transcript:transcript)).canStop)
        }
    }
    @Test func etaUsesStatusLineCopyAndKeepsProvisionalFallbacks() {
        #expect(presentation(.init(transcript:.running,etaMinutes:4)).status == "Transcribing · about 4 min left")
        #expect(presentation(.init(transcript:.running,etaMinutes:1)).timeLeft == "About 1 min")
        #expect(presentation(.init(transcript:.running,etaMinutes:0)).status == "Transcribing, less than a minute left")
        for eta: Int64? in [nil, -1] {
            let value = presentation(.init(transcript:.running,etaMinutes:eta))
            #expect(value.status == "Transcribing…")
            #expect(value.timeLeft == "—")
        }
    }
    @Test func missingTelemetryDoesNotInventPercentagesOrBatteryEstimates() {
        let value = presentation(.init(transcript:.running))
        #expect(value.wordsSoFar == "1,234")
        #expect(value.audioDone == "— of 00:02:00")
        #expect(value.batteryAtFinish == "—")
        let unknown = TranscribingPresentation(state:.init(transcript:.queued),readOnly:false,
                                               wordCount:0,durationMs:nil)
        #expect(unknown.audioDone == "—")
    }
    @Test func statusAndDetailsUseEveryCatalogLanguage() {
        for language in ZirmetoLanguage.allCases {
            let value = presentation(.init(transcript:.running,etaMinutes:4),language:language)
            #expect(!value.status.contains("{"))
            #expect(!value.timeLeft.contains("{"))
            if language != .en { #expect(value.status != "Transcribing · about 4 min left") }
            let finalMinute = presentation(.init(transcript:.running,etaMinutes:0),language:language)
            #expect(finalMinute.timeLeft == LibraryLocalization.shared.text(
                "transcribing.stat.timeLeftValue",["n":"1"],language:language,locale:Locale(identifier:"en_GB")))
            #expect(finalMinute.timeLeft != finalMinute.status)
            for step in TranscribingPresentation.steps {
                let key = step
                #expect(LibraryLocalization.shared.text(key,language:language) != key)
            }
        }
    }
    @Test func batteryProjectionRequiresRealSystemInputsAndClampsAtEmpty() {
        #expect(TranscribingPresentation.batteryAtFinish(etaMinutes:15,chargePercent:80,secondsRemaining:3600) == 60)
        #expect(TranscribingPresentation.batteryAtFinish(etaMinutes:90,chargePercent:80,secondsRemaining:3600) == 0)
        #expect(TranscribingPresentation.batteryAtFinish(etaMinutes:Int64.max,chargePercent:80,secondsRemaining:1) == 0)
        #expect(TranscribingPresentation.batteryAtFinish(etaMinutes:nil,chargePercent:80,secondsRemaining:3600) == nil)
        #expect(TranscribingPresentation.batteryAtFinish(etaMinutes:1,chargePercent:nil,secondsRemaining:3600) == nil)
        for remaining in [-1.0, 0, .infinity, .nan] {
            #expect(TranscribingPresentation.batteryAtFinish(etaMinutes:1,chargePercent:80,secondsRemaining:remaining) == nil)
        }
        let value = TranscribingPresentation(state:.init(transcript:.running),readOnly:false,wordCount:0,
                                            durationMs:nil,batteryPercentAtFinish:60,language:.en)
        #expect(value.batteryAtFinish == "About 60%")
    }

    @Test func dynamicStepsAndStageStatesReflectStructuredProgress() {
        let withSpeakers = TranscriptionStageProgress(
            stage: .words,
            hasSpeakerStage: true,
            resuming: false,
            fraction: 0.45,
            audioDoneMs: 60_000
        )
        let pWith = TranscribingPresentation(
            state: .init(transcript: .running, etaMinutes: 3),
            readOnly: false,
            wordCount: 400,
            durationMs: 120_000,
            progress: withSpeakers,
            language: .en,
            locale: Locale(identifier: "en_GB")
        )
        #expect(pWith.progressFraction == 0.45)
        #expect(pWith.primaryStatLabelKey == "transcribing.stat.audioDone")
        #expect(pWith.primaryStatValue == "00:01:00 of 00:02:00")
        #expect(pWith.visibleSteps == [
            .init(stage: .reading, state: .done),
            .init(stage: .preparing, state: .done),
            .init(stage: .words, state: .active),
            .init(stage: .speakers, state: .upcoming),
            .init(stage: .saving, state: .upcoming),
        ])

        let withoutSpeakers = TranscriptionStageProgress(
            stage: .words,
            hasSpeakerStage: false,
            resuming: false,
            fraction: 0.50,
            audioDoneMs: 60_000
        )
        let pWithout = TranscribingPresentation(
            state: .init(transcript: .running, etaMinutes: 2),
            readOnly: false,
            wordCount: 400,
            durationMs: 120_000,
            progress: withoutSpeakers,
            language: .en,
            locale: Locale(identifier: "en_GB")
        )
        #expect(pWithout.visibleSteps.map(\.stage) == [.reading, .preparing, .words, .saving])
        #expect(!pWithout.visibleSteps.contains { $0.stage == .speakers })

        let finished = TranscriptionStageProgress(
            stage: .saving,
            hasSpeakerStage: false,
            resuming: false,
            fraction: 1.0,
            audioDoneMs: 120_000
        )
        let pDone = TranscribingPresentation(
            state: .init(transcript: .running),
            readOnly: false,
            wordCount: 900,
            durationMs: 120_000,
            progress: finished,
            language: .en,
            locale: Locale(identifier: "en_GB")
        )
        #expect(pDone.visibleSteps.allSatisfy { $0.state == .done })
    }

    @Test func speakersStageSwitchesPrimaryStatAndInterpolatesBar() {
        let speakersProgress = TranscriptionStageProgress(
            stage: .speakers,
            hasSpeakerStage: true,
            resuming: false,
            fraction: 0.945,
            audioDoneMs: 3_847_000,
            speakersDoneMs: 1_923_000,
            speakersTotalMs: 3_847_000
        )
        let value = TranscribingPresentation(
            state: .init(transcript: .running, etaMinutes: 2),
            readOnly: false,
            wordCount: 11_442,
            durationMs: 3_847_000,
            progress: speakersProgress,
            language: .en,
            locale: Locale(identifier: "en_GB")
        )
        #expect(value.primaryStatLabelKey == "transcribing.stat.speakersChecked")
        #expect(value.primaryStatValue == "00:32:03 of 01:04:07")
        #expect(value.progressFraction == 0.945)
        #expect(value.visibleSteps == [
            .init(stage: .reading, state: .done),
            .init(stage: .preparing, state: .done),
            .init(stage: .words, state: .done),
            .init(stage: .speakers, state: .active),
            .init(stage: .saving, state: .upcoming),
        ])
    }

    @Test func warmResumeUsesResumingCopyAndMonotonicAudioDoneAcrossAllLanguages() {
        let preparingProgress = TranscriptionStageProgress(
            stage: .preparing,
            hasSpeakerStage: false,
            resuming: true,
            fraction: 0.05,
            audioDoneMs: 0
        )
        let withRetained = TranscribingPresentation(
            state: .init(transcript: .running, etaMinutes: 4),
            readOnly: false,
            wordCount: 11_442,
            durationMs: 3_847_000,
            progress: preparingProgress,
            hasPartialProgress: true,
            retainedAudioDoneMs: 1_800_000,
            language: .en,
            locale: Locale(identifier: "en_GB")
        )
        #expect(withRetained.isResuming)
        #expect(withRetained.heading == "Resuming")
        #expect(withRetained.status == "Resuming · about 4 min left")
        #expect(withRetained.audioDone == "00:30:00 of 01:04:07")
        #expect(withRetained.primaryStatValue == "00:30:00 of 01:04:07")

        let cacheOnlyWithoutRetainedMs = TranscribingPresentation(
            state: .init(transcript: .running, etaMinutes: nil),
            readOnly: false,
            wordCount: 0,
            durationMs: 3_847_000,
            progress: preparingProgress,
            hasPartialProgress: true,
            retainedAudioDoneMs: nil,
            language: .en,
            locale: Locale(identifier: "en_GB")
        )
        #expect(cacheOnlyWithoutRetainedMs.status == "Resuming…")
        #expect(cacheOnlyWithoutRetainedMs.audioDone == "— of 01:04:07")

        let underMinute = TranscribingPresentation(
            state: .init(transcript: .queued, etaMinutes: 0),
            readOnly: false,
            wordCount: 500,
            durationMs: 120_000,
            hasPartialProgress: true,
            retainedAudioDoneMs: 90_000,
            language: .en,
            locale: Locale(identifier: "en_GB")
        )
        #expect(underMinute.status == "Resuming, less than a minute left")
        #expect(underMinute.audioDone == "00:01:30 of 00:02:00")

        // A normal mid-flight run that has already published words (progress.resuming == false)
        // stays "Transcribing", not "Resuming".
        let normalMidFlight = TranscribingPresentation(
            state: .init(transcript: .running, etaMinutes: 4),
            readOnly: false,
            wordCount: 500,
            durationMs: 120_000,
            progress: TranscriptionStageProgress(stage: .words, hasSpeakerStage: false, resuming: false, fraction: 0.4, audioDoneMs: 48_000),
            hasPartialProgress: true,
            retainedAudioDoneMs: 45_000,
            attemptResuming: false,
            language: .en,
            locale: Locale(identifier: "en_GB")
        )
        #expect(!normalMidFlight.isResuming)
        #expect(normalMidFlight.status == "Transcribing · about 4 min left")

        // A tracked warm-resume attempt whose worker persisted `.running` before emitting its
        // first progress event preserves "Resuming" and retained Audio done.
        let warmResumeStartupGap = TranscribingPresentation(
            state: .init(transcript: .running, etaMinutes: 4),
            readOnly: false,
            wordCount: 500,
            durationMs: 120_000,
            progress: nil,
            hasPartialProgress: true,
            retainedAudioDoneMs: 45_000,
            attemptResuming: true,
            language: .en,
            locale: Locale(identifier: "en_GB")
        )
        #expect(warmResumeStartupGap.isResuming)
        #expect(warmResumeStartupGap.heading == "Resuming")
        #expect(warmResumeStartupGap.status == "Resuming · about 4 min left")
        #expect(warmResumeStartupGap.audioDone == "00:00:45 of 00:02:00")

        // An untracked static running fixture (no resuming attempt) stays "Transcribing".
        let untrackedRunningFixture = TranscribingPresentation(
            state: .init(transcript: .running, etaMinutes: 4),
            readOnly: false,
            wordCount: 500,
            durationMs: 120_000,
            progress: nil,
            hasPartialProgress: true,
            retainedAudioDoneMs: 45_000,
            attemptResuming: false,
            language: .en,
            locale: Locale(identifier: "en_GB")
        )
        #expect(!untrackedRunningFixture.isResuming)
        #expect(untrackedRunningFixture.status == "Transcribing · about 4 min left")

        for language in ZirmetoLanguage.allCases {
            for eta: Int64? in [4, 0, nil] {
                let p = TranscribingPresentation(
                    state: .init(transcript: .running, etaMinutes: eta),
                    readOnly: false,
                    wordCount: 100,
                    durationMs: 60_000,
                    progress: preparingProgress,
                    hasPartialProgress: true,
                    language: language,
                    locale: Locale(identifier: "en_GB")
                )
                #expect(!p.status.contains("{"))
                #expect(!p.heading.contains("{"))
                #expect(p.isResuming)
            }
        }
    }

    @Test func recognitionCacheAndStoppedPartialStateDistinguishUntouchedFromResumable() throws {
        let tempRoot = FileManager.default.temporaryDirectory.appendingPathComponent("zirmeto-d1413-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        #expect(!LibraryScanner.hasValidRecognitionCache(in: tempRoot))

        // Invalid format or empty segments must not count as valid cache.
        let cacheURL = tempRoot.appendingPathComponent(".recognition-cache.json")
        try Data(#"{"format":"cassini.recognition-cache.v1","model":"w","segments":{"\#(String(repeating: "a", count: 64))":{}}}"#.utf8).write(to: cacheURL)
        #expect(!LibraryScanner.hasValidRecognitionCache(in: tempRoot))

        try Data(#"{"format":"cassini.recognition-cache.v2","model":"whistle-v1","segments":{}}"#.utf8).write(to: cacheURL)
        #expect(!LibraryScanner.hasValidRecognitionCache(in: tempRoot))

        let validKey = String(repeating: "a", count: 64)
        try Data(#"{"format":"cassini.recognition-cache.v2","model":"whistle-v1","segments":{"\#(validKey)":{"sampleCount":16000,"text":"hello","language":"en","relativeWords":[]}}}"#.utf8).write(to: cacheURL)
        #expect(LibraryScanner.hasValidRecognitionCache(in: tempRoot))

        var meeting = LibraryMeeting(
            id: UUID(),
            folder: tempRoot,
            state: .init(lifecycle: .saved, origin: .own, transcript: .none, audioAvailable: true),
            title: "Test",
            start: nil,
            durationMs: 60_000,
            speakers: [],
            quote: nil,
            notes: [],
            audioFiles: [tempRoot.appendingPathComponent("a.wav")],
            issues: []
        )
        #expect(!meeting.hasPartialTranscriptProgress)
        #expect(!meeting.isStoppedPartialTranscript)

        meeting.hasRecognitionCache = true
        #expect(meeting.hasPartialTranscriptProgress)
        #expect(meeting.isStoppedPartialTranscript)

        meeting.hasRecognitionCache = false
        meeting.transcriptItems = [.init(speaker: "me", startMs: 0, endMs: 1200, text: "Hello")]
        #expect(meeting.hasPartialTranscriptProgress)
        #expect(meeting.isStoppedPartialTranscript)

        meeting.state.transcript = .done
        #expect(!meeting.isStoppedPartialTranscript)
    }

    @Test func warmResumePreservesIdentityAndProgressAcrossStartupAndCompletionGaps() {
        let folder = "/tmp/meetings/Recording-warm-resume"
        let durationMs: Int64 = 3_847_000
        let retainedMs: Int64 = 1_800_000
        var tracker = TranscriptionAttemptTracker()

        func render(_ transcript: TranscriptStatus, eta: Int64? = 4) -> TranscribingPresentation {
            let snap = tracker.snapshot(for: folder)
            return TranscribingPresentation(
                state: .init(transcript: transcript, etaMinutes: eta),
                readOnly: false,
                wordCount: 11_442,
                durationMs: durationMs,
                progress: snap?.progress,
                hasPartialProgress: true,
                retainedAudioDoneMs: retainedMs,
                attemptResuming: snap?.resuming ?? false,
                language: .en,
                locale: Locale(identifier: "en_GB")
            )
        }

        // 1. Queued warm resume displays "Resuming" and retained Audio done.
        tracker.enqueue(path: folder, hasPartialProgress: true)
        let queued = render(.queued)
        #expect(queued.isResuming)
        #expect(queued.heading == "Resuming")
        #expect(queued.status == "Resuming · about 4 min left")
        #expect(queued.audioDone == "00:30:00 of 01:04:07")
        #expect(queued.progressFraction == nil)

        // 2. Startup gap: worker persists `.running` before emitting its first progress event.
        tracker.beginAttempt(path: folder, hasPartialProgress: true)
        let startupGap = render(.running)
        #expect(startupGap.isResuming)
        #expect(startupGap.heading == "Resuming")
        #expect(startupGap.status == "Resuming · about 4 min left")
        #expect(startupGap.audioDone == "00:30:00 of 01:04:07")
        #expect(startupGap.progressFraction == nil)

        // 3. First worker progress event arrives in `.preparing` with monotonic Audio done.
        tracker.ingestProgress(
            TranscriptionStageProgress(stage: .preparing, hasSpeakerStage: true, resuming: true, fraction: 0.05, audioDoneMs: 0),
            for: folder
        )
        let preparing = render(.running)
        #expect(preparing.isResuming)
        #expect(preparing.progressFraction == 0.05)
        #expect(preparing.audioDone == "00:30:00 of 01:04:07")
        #expect(preparing.visibleSteps == [
            .init(stage: .reading, state: .done),
            .init(stage: .preparing, state: .active),
            .init(stage: .words, state: .upcoming),
            .init(stage: .speakers, state: .upcoming),
            .init(stage: .saving, state: .upcoming),
        ])

        // 4. Worker reaches `.saving` at 100%.
        tracker.ingestProgress(
            TranscriptionStageProgress(stage: .saving, hasSpeakerStage: true, resuming: true, fraction: 1.0, audioDoneMs: durationMs),
            for: folder
        )
        let savingDone = render(.running, eta: 0)
        #expect(savingDone.isResuming)
        #expect(savingDone.progressFraction == 1.0)
        #expect(savingDone.audioDone == "01:04:07 of 01:04:07")
        #expect(savingDone.visibleSteps.allSatisfy { $0.state == .done })

        // 5. Completion gap: queue finishes attempt before async Library refresh delivers `.done`.
        tracker.finishAttempt(path: folder, preserveUntilTerminalMetadata: true)
        // A stale refresh where metadata is still `.running` must keep the preserved snapshot.
        tracker.reconcile(activePaths: [folder])
        let completionGap = render(.running, eta: 0)
        #expect(completionGap.isResuming)
        #expect(completionGap.heading == "Resuming")
        #expect(completionGap.progressFraction == 1.0)
        #expect(completionGap.audioDone == "01:04:07 of 01:04:07")
        #expect(completionGap.visibleSteps.allSatisfy { $0.state == .done })

        // 6. Terminal metadata arrives (`.done` is not active): preserved snapshot is pruned.
        tracker.reconcile(activePaths: [])
        #expect(tracker.snapshot(for: folder) == nil)
    }

    @Test func freshRunCompletionGapEarlyStopAndReEnqueueTransitions() {
        let folder = "/tmp/meetings/Recording-fresh"
        var tracker = TranscriptionAttemptTracker()

        // Fresh run stays "Transcribing" across startup gap and preserves 100% across completion gap.
        tracker.enqueue(path: folder, hasPartialProgress: false)
        tracker.beginAttempt(path: folder, hasPartialProgress: false)
        let freshStartup = TranscribingPresentation(
            state: .init(transcript: .running, etaMinutes: 3),
            readOnly: false,
            wordCount: 0,
            durationMs: 120_000,
            progress: tracker.snapshot(for: folder)?.progress,
            hasPartialProgress: false,
            attemptResuming: tracker.snapshot(for: folder)?.resuming ?? false,
            language: .en,
            locale: Locale(identifier: "en_GB")
        )
        #expect(!freshStartup.isResuming)
        #expect(freshStartup.heading == "Transcribing")

        tracker.ingestProgress(
            TranscriptionStageProgress(stage: .saving, hasSpeakerStage: false, resuming: false, fraction: 1.0, audioDoneMs: 120_000),
            for: folder
        )
        tracker.finishAttempt(path: folder, preserveUntilTerminalMetadata: true)
        let freshCompletionGap = TranscribingPresentation(
            state: .init(transcript: .running, etaMinutes: 0),
            readOnly: false,
            wordCount: 400,
            durationMs: 120_000,
            progress: tracker.snapshot(for: folder)?.progress,
            hasPartialProgress: true,
            retainedAudioDoneMs: 120_000,
            attemptResuming: tracker.snapshot(for: folder)?.resuming ?? false,
            language: .en,
            locale: Locale(identifier: "en_GB")
        )
        #expect(!freshCompletionGap.isResuming)
        #expect(freshCompletionGap.progressFraction == 1.0)
        #expect(freshCompletionGap.audioDone == "00:02:00 of 00:02:00")
        #expect(freshCompletionGap.visibleSteps.allSatisfy { $0.state == .done })

        // Re-enqueuing before terminal reconcile replaces stale progress with a clean warm-resume attempt.
        tracker.enqueue(path: folder, hasPartialProgress: true)
        let reEnqueued = tracker.snapshot(for: folder)
        #expect(reEnqueued == TranscriptionAttemptSnapshot(resuming: true, progress: nil, awaitingTerminalMetadata: false))

        // Early stop before first worker event preserves warm-resume identity until terminal `.none`.
        tracker.beginAttempt(path: folder, hasPartialProgress: true)
        tracker.finishAttempt(path: folder, preserveUntilTerminalMetadata: true)
        let earlyStopGap = TranscribingPresentation(
            state: .init(transcript: .running, etaMinutes: nil),
            readOnly: false,
            wordCount: 250,
            durationMs: 120_000,
            progress: tracker.snapshot(for: folder)?.progress,
            hasPartialProgress: true,
            retainedAudioDoneMs: 45_000,
            attemptResuming: tracker.snapshot(for: folder)?.resuming ?? false,
            language: .en,
            locale: Locale(identifier: "en_GB")
        )
        #expect(earlyStopGap.isResuming)
        #expect(earlyStopGap.heading == "Resuming")
        #expect(earlyStopGap.audioDone == "00:00:45 of 00:02:00")

        tracker.reconcile(activePaths: [])
        #expect(tracker.snapshot(for: folder) == nil)
    }
}
