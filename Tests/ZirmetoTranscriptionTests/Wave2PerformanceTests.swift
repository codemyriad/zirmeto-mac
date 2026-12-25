// SPDX-License-Identifier: GPL-3.0-or-later
import XCTest
import Foundation
import Darwin
import ZirmetoLibrary
import ZirmetoRecording
import ZirmetoWhistle
@testable import ZirmetoTranscription

/// Wave 2 efficiency tests (D-1674):
/// 1. Multi-track one-decode reuse across planning, ASR, fallback, and GroupPCMBuffer mixing.
/// 2. Concurrent CPU speaker diarization alongside Metal GPU ASR (Cohere), with deterministic
///    event-gated overlap verification, identical output vs sequential, and cancellation cleanup.
final class Wave2PerformanceTests: XCTestCase {
    private static func scratchNames() throws -> Set<String> {
        let prefix = "ZirmetoSpeech-\(getpid())-"
        let files = try FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path)
        return Set(files.filter { $0.hasPrefix(prefix) })
    }

    private final class ConstantVAD: SpeechProbabilityProvider {
        private let value: Float
        init(value: Float = 0.99) { self.value = value }
        func reset() {}
        func probability(_ frame: [Float]) throws -> Float { value }
    }

    private final class TwoSpeakerDiarizer: LiveDiarizerBackend, @unchecked Sendable {
        let modelIdentity = "wave2-test-diarizer@\(String(repeating: "a", count: 64))"
        private let lock = NSLock()
        private var _callCount = 0
        var callCount: Int { lock.withLock { _callCount } }

        func diarize(samples: [Float]) throws -> [LiveDiarizationSpan] {
            lock.withLock { _callCount += 1 }
            let half = samples.count / 2
            guard half > 0 else { return [] }
            return [
                LiveDiarizationSpan(startSample: 0, endSample: half, speakerCluster: 0),
                LiveDiarizationSpan(startSample: half, endSample: samples.count, speakerCluster: 1),
            ]
        }

        func diarize(
            samples: UnsafeBufferPointer<Float>,
            onProgress: (@Sendable (_ processedChunks: Int32, _ totalChunks: Int32) -> Void)?
        ) throws -> [LiveDiarizationSpan] {
            onProgress?(1, 2)
            let spans = try diarize(samples: Array(samples))
            onProgress?(2, 2)
            return spans
        }
    }

    private final class EmptyDiarizer: LiveDiarizerBackend, @unchecked Sendable {
        let modelIdentity = "wave2-empty-diarizer@\(String(repeating: "b", count: 64))"
        func diarize(samples: [Float]) throws -> [LiveDiarizationSpan] { [] }
    }

    private final class FailingDiarizer: LiveDiarizerBackend, @unchecked Sendable {
        let modelIdentity = "wave2-failing-diarizer@\(String(repeating: "c", count: 64))"
        func diarize(samples: [Float]) throws -> [LiveDiarizationSpan] {
            throw TranscriptionFailure.runtime("diarizer failed")
        }
    }

    private final class GateDiarizer: LiveDiarizerBackend, @unchecked Sendable {
        let modelIdentity = "wave2-gate-diarizer@\(String(repeating: "d", count: 64))"
        let started = DispatchSemaphore(value: 0)
        let allowFinish = DispatchSemaphore(value: 0)
        private let lock = NSLock()
        private var _finished = false
        var finished: Bool { lock.withLock { _finished } }

        func diarize(samples: [Float]) throws -> [LiveDiarizationSpan] {
            started.signal()
            let waitResult = allowFinish.wait(timeout: .now() + 10)
            XCTAssertEqual(waitResult, .success, "diarizer gate timed out")
            lock.withLock { _finished = true }
            let half = samples.count / 2
            guard half > 0 else { return [] }
            return [
                LiveDiarizationSpan(startSample: 0, endSample: half, speakerCluster: 0),
                LiveDiarizationSpan(startSample: half, endSample: samples.count, speakerCluster: 1),
            ]
        }

        func diarize(
            samples: UnsafeBufferPointer<Float>,
            onProgress: (@Sendable (_ processedChunks: Int32, _ totalChunks: Int32) -> Void)?
        ) throws -> [LiveDiarizationSpan] {
            onProgress?(1, 2)
            let spans = try diarize(samples: Array(samples))
            onProgress?(2, 2)
            return spans
        }
    }

    private static func sinePCM(seconds: Int, freq: Double, amplitude: Double = 8_000) -> Data {
        let count = seconds * 16_000
        let samples = (0..<count).map { Int16(amplitude * sin(Double($0) * (2 * .pi * freq / 16_000))).littleEndian }
        return samples.withUnsafeBytes { Data($0) }
    }

    private static func makeMultiTrackMeeting(
        parent: URL,
        title: String,
        systemOffsetMs: Double = 500
    ) throws -> URL {
        let session = try RecordingSession(parent: parent, title: title, source: "macos")
        try session.addTrack(id: "mic", label: "Mic", kind: "microphone", sampleRate: 16_000, channels: 1)
        try session.addTrack(id: "sys", label: "System", kind: "system", sampleRate: 16_000, channels: 1)
        try session.appendNative(id: "mic", pcm: sinePCM(seconds: 4, freq: 240), offsetMs: 0)
        try session.appendNative(id: "sys", pcm: sinePCM(seconds: 4, freq: 380), offsetMs: systemOffsetMs)
        try session.finish()
        return session.directory
    }

    private static func deterministicRecognize(_ samples: [Float]) -> WhistleTranscript {
        let dur = Double(samples.count) / 16_000.0
        let q1 = min(dur * 0.2, max(0.05, dur - 0.1))
        let q2 = min(dur * 0.7, max(q1 + 0.05, dur - 0.05))
        return WhistleTranscript(
            text: "Alpha Beta",
            language: "en",
            words: [
                .init(word: "Alpha", start: 0.05, end: q1, probability: 0.99),
                .init(word: "Beta", start: q1 + 0.05, end: q2, probability: 0.99),
            ]
        )
    }

    // MARK: - 1. Multi-track one-decode reuse

    func testMultiTrackDecodesEachWAVOnceAndMatchesReferenceOutput() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Wave2OneDecode-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }

        let dirA = try Self.makeMultiTrackMeeting(parent: root.appendingPathComponent("a"), title: "OneDecode", systemOffsetMs: 500)
        let dirB = try Self.makeMultiTrackMeeting(parent: root.appendingPathComponent("b"), title: "Reference", systemOffsetMs: 500)

        let originalScratch = try Self.scratchNames()
        let wavURLs = try FileManager.default.contentsOfDirectory(at: dirA, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension.lowercased() == "wav" }
        XCTAssertEqual(wavURLs.count, 2)

        var lockedWAVs = false
        defer {
            if lockedWAVs {
                for url in wavURLs { _ = chmod(url.path, 0o644) }
            }
        }

        // On the very first `recognize` call (after planning has finished), revoke read permissions
        // on every source WAV. If ASR `vadPass` or `GroupPCMBuffer` tried to re-open or re-decode
        // any WAV, `open(O_RDONLY)` would immediately fail with EACCES -> TranscriptionFailure.audioFormat.
        try MeetingTranscriber.run(
            directory: dirA,
            detector: ConstantVAD(),
            model: "whistle",
            initialETA: 0.15,
            diarization: .init(diarizer: TwoSpeakerDiarizer()),
            diarizationConcurrency: .sequential,
            recognize: { samples in
                if !lockedWAVs {
                    lockedWAVs = true
                    for url in wavURLs {
                        XCTAssertEqual(chmod(url.path, 0o000), 0)
                    }
                }
                return Self.deterministicRecognize(samples)
            }
        )
        XCTAssertTrue(lockedWAVs, "recognize must have run and locked source WAVs")
        XCTAssertEqual(try Self.scratchNames(), originalScratch, "all scratch directories must be released")

        // Restore permissions so LibraryScanner can read dirA if needed, and run reference dirB normally.
        for url in wavURLs { _ = chmod(url.path, 0o644) }
        lockedWAVs = false

        try MeetingTranscriber.run(
            directory: dirB,
            detector: ConstantVAD(),
            model: "whistle",
            initialETA: 0.15,
            diarization: .init(diarizer: TwoSpeakerDiarizer()),
            diarizationConcurrency: .sequential,
            recognize: Self.deterministicRecognize
        )

        let transcriptA = try Data(contentsOf: dirA.appendingPathComponent("transcript.json"))
        let transcriptB = try Data(contentsOf: dirB.appendingPathComponent("transcript.json"))
        XCTAssertEqual(transcriptA, transcriptB, "one-decode run must produce byte-identical transcript.json")

        let turnsA = D24Diarization.SpeakerTurnsDocument.load(from: dirA)
        let turnsB = D24Diarization.SpeakerTurnsDocument.load(from: dirB)
        XCTAssertNotNil(turnsA)
        XCTAssertEqual(turnsA, turnsB, "one-decode run must produce identical speaker-turns.json")
    }

    func testGroupPCMBufferReusesPredecodedAudioWithoutReopeningWAV() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Wave2GroupMix-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }

        let dir = try Self.makeMultiTrackMeeting(parent: root, title: "GroupMix", systemOffsetMs: 250)
        let wavURLs = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension.lowercased() == "wav" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        XCTAssertEqual(wavURLs.count, 2)
        let micURL = wavURLs[0]
        let sysURL = wavURLs[1]
        let audioMic = try SegmentedAudio(url: micURL)
        let audioSys = try SegmentedAudio(url: sysURL)

        let expected = try D24Diarization.GroupPCMBuffer(members: [
            (micURL, 0, audioMic.sampleCount),
            (sysURL, 4_000, audioSys.sampleCount),
        ])
        let reused = try D24Diarization.GroupPCMBuffer(memberSources: [
            .init(url: URL(fileURLWithPath: "/nonexistent/must-not-open-mic.wav"), startSample: 0, sampleCount: audioMic.sampleCount, predecoded: audioMic),
            .init(url: URL(fileURLWithPath: "/nonexistent/must-not-open-sys.wav"), startSample: 4_000, sampleCount: audioSys.sampleCount, predecoded: audioSys),
        ])

        XCTAssertEqual(reused.sampleCount, expected.sampleCount)
        XCTAssertEqual(try reused.pcmSha256(), try expected.pcmSha256())
        XCTAssertEqual(try reused.pcmSha256(), try expected.pcmSha256(), "cached pcmSha256 must remain stable")
        XCTAssertEqual(try reused.readSamples(in: 0..<expected.sampleCount), try expected.readSamples(in: 0..<expected.sampleCount))
    }

    // MARK: - 2. Concurrent diarization alongside ASR

    func testAutomaticConcurrencyPolicy() {
        XCTAssertTrue(MeetingTranscriber.DiarizationConcurrency.automatic.shouldOverlap(model: "cohere-nano", cohereProfile: nil))
        XCTAssertTrue(MeetingTranscriber.DiarizationConcurrency.automatic.shouldOverlap(model: "custom", cohereProfile: .vadFinalV1))
        XCTAssertFalse(MeetingTranscriber.DiarizationConcurrency.automatic.shouldOverlap(model: "parakeet", cohereProfile: nil))
        XCTAssertFalse(MeetingTranscriber.DiarizationConcurrency.automatic.shouldOverlap(model: "whistle", cohereProfile: nil))
        XCTAssertTrue(MeetingTranscriber.DiarizationConcurrency.concurrent.shouldOverlap(model: "whistle", cohereProfile: nil))
        XCTAssertFalse(MeetingTranscriber.DiarizationConcurrency.sequential.shouldOverlap(model: "cohere-nano", cohereProfile: .vadFinalV1))
    }

    func testConcurrentDiarizationOverlapsWithASRAndPreservesMonotonicProgress() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Wave2Concurrent-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let dir = try Self.makeMultiTrackMeeting(parent: root, title: "ConcurrentOverlap", systemOffsetMs: 0)

        final class ProgressLog: @unchecked Sendable {
            private let lock = NSLock()
            private var _stages: [TranscriptionStage] = []
            private var _fractions: [Double] = []
            func record(_ snap: TranscriptionStageProgress) {
                lock.withLock {
                    _stages.append(snap.stage)
                    _fractions.append(snap.fraction)
                }
            }
            var snapshot: (stages: [TranscriptionStage], fractions: [Double]) {
                lock.withLock { (_stages, _fractions) }
            }
        }

        let diarizer = GateDiarizer()
        let originalScratch = try Self.scratchNames()
        let progressLog = ProgressLog()
        var overlapObserved = false

        try MeetingTranscriber.run(
            directory: dir,
            detector: ConstantVAD(),
            model: "cohere-nano",
            initialETA: 0.25,
            diarization: .init(diarizer: diarizer),
            diarizationConcurrency: .automatic,
            onProgress: { snap in
                progressLog.record(snap)
            },
            recognize: { samples in
                if !overlapObserved {
                    // Deterministic event gate: blocks until background diarization has entered `diarize`
                    // WHILE ASR is still executing, proving genuine concurrent overlap without wall-clock sleeps.
                    let waited = diarizer.started.wait(timeout: .now() + 10)
                    XCTAssertEqual(waited, .success, "diarization must start concurrently during Cohere ASR")
                    overlapObserved = true
                    diarizer.allowFinish.signal()
                }
                return Self.deterministicRecognize(samples)
            }
        )

        XCTAssertTrue(overlapObserved)
        XCTAssertTrue(diarizer.finished)
        XCTAssertEqual(try Self.scratchNames(), originalScratch)

        // Verify progress fractions are strictly non-decreasing and stages never regress from `.speakers` back to `.words`.
        let recorded = progressLog.snapshot
        for pair in zip(recorded.fractions, recorded.fractions.dropFirst()) {
            XCTAssertLessThanOrEqual(pair.0, pair.1, "progress fraction must be monotonic")
        }
        if let firstSpeakerIdx = recorded.stages.firstIndex(of: .speakers) {
            let stagesAfterSpeakers = recorded.stages[firstSpeakerIdx...]
            XCTAssertFalse(stagesAfterSpeakers.contains(.words), "stage must never regress from .speakers to .words")
        }
    }

    func testConcurrentDiarizationMatchesSequentialOutputExactly() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Wave2Parity-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }

        let seqDir = try Self.makeMultiTrackMeeting(parent: root.appendingPathComponent("seq"), title: "Parity", systemOffsetMs: 500)
        let concDir = try Self.makeMultiTrackMeeting(parent: root.appendingPathComponent("conc"), title: "Parity", systemOffsetMs: 500)

        try MeetingTranscriber.run(
            directory: seqDir,
            detector: ConstantVAD(),
            model: "cohere-nano",
            initialETA: 0.25,
            diarization: .init(diarizer: TwoSpeakerDiarizer()),
            diarizationConcurrency: .sequential,
            recognize: Self.deterministicRecognize
        )
        try MeetingTranscriber.run(
            directory: concDir,
            detector: ConstantVAD(),
            model: "cohere-nano",
            initialETA: 0.25,
            diarization: .init(diarizer: TwoSpeakerDiarizer()),
            diarizationConcurrency: .concurrent,
            recognize: Self.deterministicRecognize
        )

        let seqTranscript = try Data(contentsOf: seqDir.appendingPathComponent("transcript.json"))
        let concTranscript = try Data(contentsOf: concDir.appendingPathComponent("transcript.json"))
        XCTAssertEqual(concTranscript, seqTranscript, "concurrent and sequential diarization must produce identical transcript.json")

        let seqTurns = D24Diarization.SpeakerTurnsDocument.load(from: seqDir)
        let concTurns = D24Diarization.SpeakerTurnsDocument.load(from: concDir)
        XCTAssertNotNil(seqTurns)
        XCTAssertEqual(concTurns, seqTurns, "concurrent and sequential diarization must produce identical speaker-turns.json")
    }

    func testConcurrentDiarizationJoinsAndReleasesScratchWhenASRThrows() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Wave2Cancel-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let dir = try Self.makeMultiTrackMeeting(parent: root, title: "CancelCleanup", systemOffsetMs: 500)

        let diarizer = GateDiarizer()
        let originalScratch = try Self.scratchNames()

        XCTAssertThrowsError(
            try MeetingTranscriber.run(
                directory: dir,
                detector: ConstantVAD(),
                model: "cohere-nano",
                initialETA: 0.25,
                diarization: .init(diarizer: diarizer),
                diarizationConcurrency: .concurrent,
                recognize: { _ in
                    XCTAssertEqual(diarizer.started.wait(timeout: .now() + 10), .success)
                    // Unblock the in-flight diarizer asynchronously right after ASR throws;
                    // `MeetingTranscriber.run` must wait for it to finish before returning and releasing scratch.
                    DispatchQueue.global(qos: .userInitiated).async {
                        diarizer.allowFinish.signal()
                    }
                    throw TranscriptionFailure.audioFormat
                }
            )
        )

        XCTAssertTrue(diarizer.finished, "MeetingTranscriber.run must join in-flight diarizer before returning on error")
        XCTAssertEqual(try Self.scratchNames(), originalScratch, "all scratch directories must be cleaned up on failure")
    }

    func testConcurrentDiarizationFailurePreservesASROutputAndMarksSeparationFailed() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Wave2DiarFail-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let dir = try Self.makeMultiTrackMeeting(parent: root, title: "DiarFail", systemOffsetMs: 0)

        try MeetingTranscriber.run(
            directory: dir,
            detector: ConstantVAD(),
            model: "cohere-nano",
            initialETA: 0.25,
            diarization: .init(diarizer: FailingDiarizer()),
            diarizationConcurrency: .concurrent,
            recognize: Self.deterministicRecognize
        )

        let metadataData = try Data(contentsOf: dir.appendingPathComponent("meeting.json"))
        let metadata = try XCTUnwrap(JSONSerialization.jsonObject(with: metadataData) as? [String: Any])
        let transcript = try XCTUnwrap(metadata["transcript"] as? [String: Any])
        XCTAssertEqual(transcript["status"] as? String, "done")
        let details = try XCTUnwrap(metadata["recordingDetails"] as? [String: Any])
        let writing = try XCTUnwrap(details["writingDown"] as? [String: Any])
        let separation = try XCTUnwrap(writing["speakerSeparation"] as? [String: Any])
        XCTAssertEqual(separation["status"] as? String, "failed")
        XCTAssertEqual(separation["reason"] as? String, "processingFailed")
    }

    func testEmptyDiarizerCompletesCleanlyWithoutWritingSpeakerTurns() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Wave2EmptyDiar-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let dir = try Self.makeMultiTrackMeeting(parent: root, title: "EmptyDiar", systemOffsetMs: 0)

        try MeetingTranscriber.run(
            directory: dir,
            detector: ConstantVAD(),
            model: "cohere-nano",
            initialETA: 0.25,
            diarization: .init(diarizer: EmptyDiarizer()),
            diarizationConcurrency: .concurrent,
            recognize: Self.deterministicRecognize
        )

        XCTAssertNil(D24Diarization.SpeakerTurnsDocument.load(from: dir))
    }

    // MARK: - 3. Shared scratch budget & serialized speaker stage transition (R1 review)

    func testSmallScratchBudgetDefersOverBudgetGroupToSequentialWithoutExceedingCap() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Wave2Budget-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }

        let budgetedDir = try Self.makeMultiTrackMeeting(parent: root.appendingPathComponent("budgeted"), title: "Budget", systemOffsetMs: 500)
        let unboundedDir = try Self.makeMultiTrackMeeting(parent: root.appendingPathComponent("unbounded"), title: "Budget", systemOffsetMs: 500)

        final class StageCheckedDiarizer: LiveDiarizerBackend, @unchecked Sendable {
            let modelIdentity = "wave2-budget-stage@\(String(repeating: "f", count: 64))"
            private let lock = NSLock()
            private var inSpeakers = false
            private var _diarizedBeforeSpeakers = false
            private var _diarizedCount = 0

            func recordStage(_ stage: TranscriptionStage) {
                if stage == .speakers {
                    lock.withLock { inSpeakers = true }
                }
            }

            var diarizedBeforeSpeakers: Bool { lock.withLock { _diarizedBeforeSpeakers } }
            var diarizedCount: Int { lock.withLock { _diarizedCount } }

            func diarize(samples: [Float]) throws -> [LiveDiarizationSpan] {
                lock.withLock {
                    _diarizedCount += 1
                    if !inSpeakers { _diarizedBeforeSpeakers = true }
                }
                let half = samples.count / 2
                guard half > 0 else { return [] }
                return [
                    LiveDiarizationSpan(startSample: 0, endSample: half, speakerCluster: 0),
                    LiveDiarizationSpan(startSample: half, endSample: samples.count, speakerCluster: 1),
                ]
            }
        }

        let originalScratch = try Self.scratchNames()
        let stageDiarizer = StageCheckedDiarizer()
        // 4s track = 64,000 samples * 4 bytes = 256,000 bytes.
        // Budget of 260,000 bytes fits track 0 (`mic`), excludes track 1 (`sys`),
        // and excludes prebuilding `sys`'s 288,000-byte delayed `group-mono.f32`.
        let smallBudget = 260_000
        var peakScratchDuringASR = 0
        var recognizeCalls = 0

        try MeetingTranscriber.run(
            directory: budgetedDir,
            detector: ConstantVAD(),
            model: "cohere-nano",
            initialETA: 0.25,
            diarization: .init(diarizer: stageDiarizer),
            diarizationConcurrency: .concurrent,
            maxRetainedScratchBytes: smallBudget,
            onProgress: { snap in stageDiarizer.recordStage(snap.stage) },
            recognize: { samples in
                recognizeCalls += 1
                let active = try Self.scratchNames().subtracting(originalScratch).count
                peakScratchDuringASR = max(peakScratchDuringASR, active)
                return Self.deterministicRecognize(samples)
            }
        )

        XCTAssertGreaterThan(recognizeCalls, 0)
        XCTAssertEqual(stageDiarizer.diarizedCount, 1)
        XCTAssertFalse(stageDiarizer.diarizedBeforeSpeakers, "over-budget group must be deferred to sequential Step 3b")
        // Only `mic` was retained during planning (1 scratch) + at most 1 on-demand decode for `sys` -> peak <= 2 (never 3 with prebuilt group buffer).
        XCTAssertLessThanOrEqual(peakScratchDuringASR, 2, "over-budget group must not be materialized concurrently during ASR")
        XCTAssertEqual(try Self.scratchNames(), originalScratch, "all scratch directories must be released")

        // Compare output against unbounded concurrent run.
        try MeetingTranscriber.run(
            directory: unboundedDir,
            detector: ConstantVAD(),
            model: "cohere-nano",
            initialETA: 0.25,
            diarization: .init(diarizer: StageCheckedDiarizer()),
            diarizationConcurrency: .concurrent,
            recognize: Self.deterministicRecognize
        )
        let budgetedTranscript = try Data(contentsOf: budgetedDir.appendingPathComponent("transcript.json"))
        let unboundedTranscript = try Data(contentsOf: unboundedDir.appendingPathComponent("transcript.json"))
        XCTAssertEqual(budgetedTranscript, unboundedTranscript)
        XCTAssertEqual(
            D24Diarization.SpeakerTurnsDocument.load(from: budgetedDir),
            D24Diarization.SpeakerTurnsDocument.load(from: unboundedDir)
        )
    }

    func testSpeakerStageTransitionSerializesCompetingProgressEmissions() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Wave2ProgressRace-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let dir = try Self.makeMultiTrackMeeting(parent: root, title: "ProgressRace", systemOffsetMs: 0)

        final class BoundaryRaceDiarizer: LiveDiarizerBackend, @unchecked Sendable {
            let modelIdentity = "wave2-race-diarizer@\(String(repeating: "9", count: 64))"
            let chunk1Reported = DispatchSemaphore(value: 0)
            let allowChunk2 = DispatchSemaphore(value: 0)
            let chunk2AboutToEmit = DispatchSemaphore(value: 0)

            func diarize(samples: [Float]) throws -> [LiveDiarizationSpan] {
                let half = samples.count / 2
                guard half > 0 else { return [] }
                return [
                    LiveDiarizationSpan(startSample: 0, endSample: half, speakerCluster: 0),
                    LiveDiarizationSpan(startSample: half, endSample: samples.count, speakerCluster: 1),
                ]
            }

            func diarize(
                samples: UnsafeBufferPointer<Float>,
                onProgress: (@Sendable (_ processedChunks: Int32, _ totalChunks: Int32) -> Void)?
            ) throws -> [LiveDiarizationSpan] {
                // Report 25% while ASR is still running, then signal ASR to finish and transition to `.speakers`.
                onProgress?(1, 4)
                chunk1Reported.signal()
                XCTAssertEqual(allowChunk2.wait(timeout: .now() + 10), .success)
                // Signal that the background thread is now actively racing to emit 75% at the exact
                // boundary while the initial 25% `.speakers` delivery is in-flight.
                chunk2AboutToEmit.signal()
                onProgress?(3, 4)
                let spans = try diarize(samples: Array(samples))
                onProgress?(4, 4)
                return spans
            }
        }

        final class SerializedProgressRecorder: @unchecked Sendable {
            private let lock = NSLock()
            private var _snapshots: [TranscriptionStageProgress] = []
            private var triggeredRace = false
            private let diarizer: BoundaryRaceDiarizer

            init(diarizer: BoundaryRaceDiarizer) {
                self.diarizer = diarizer
            }

            func handle(_ snap: TranscriptionStageProgress) {
                let shouldTriggerRace: Bool = lock.withLock {
                    if snap.stage == .speakers, !triggeredRace {
                        triggeredRace = true
                        return true
                    }
                    return false
                }
                if shouldTriggerRace {
                    // Unblock background diarizer to race a higher speaker progress (75%)
                    // while this initial `.speakers` (25%) callback is still executing.
                    diarizer.allowChunk2.signal()
                    XCTAssertEqual(diarizer.chunk2AboutToEmit.wait(timeout: .now() + 10), .success)
                }
                lock.withLock {
                    _snapshots.append(snap)
                }
            }

            var snapshots: [TranscriptionStageProgress] {
                lock.withLock { _snapshots }
            }
        }

        let diarizer = BoundaryRaceDiarizer()
        let recorder = SerializedProgressRecorder(diarizer: diarizer)
        var waitedForChunk1 = false

        try MeetingTranscriber.run(
            directory: dir,
            detector: ConstantVAD(),
            model: "cohere-nano",
            initialETA: 0.25,
            diarization: .init(diarizer: diarizer),
            diarizationConcurrency: .concurrent,
            onProgress: { snap in
                recorder.handle(snap)
            },
            recognize: { samples in
                if !waitedForChunk1 {
                    XCTAssertEqual(diarizer.chunk1Reported.wait(timeout: .now() + 10), .success)
                    waitedForChunk1 = true
                }
                return Self.deterministicRecognize(samples)
            }
        )

        let delivered = recorder.snapshots
        let speakerSnaps = delivered.filter { $0.stage == .speakers }
        XCTAssertGreaterThanOrEqual(speakerSnaps.count, 3, "expected initial 25%, 75%, and 100% speaker snapshots")

        // Every delivered snapshot must have non-decreasing fraction and speakersDoneMs (zero backwards jump).
        for (prev, next) in zip(delivered, delivered.dropFirst()) {
            XCTAssertLessThanOrEqual(prev.fraction, next.fraction, "delivered progress fraction regressed: \(prev.fraction) -> \(next.fraction)")
            XCTAssertLessThanOrEqual(prev.speakersDoneMs, next.speakersDoneMs, "delivered speakersDoneMs regressed: \(prev.speakersDoneMs) -> \(next.speakersDoneMs)")
        }

        // The initial `.speakers` snapshot must carry the 25% progress (~1000 ms for 4000 ms track)
        // strictly BEFORE the competing 75% (~3000 ms) snapshot.
        let firstSpeakerDoneMs = try XCTUnwrap(speakerSnaps.first?.speakersDoneMs)
        let lastSpeakerDoneMs = try XCTUnwrap(speakerSnaps.last?.speakersDoneMs)
        XCTAssertGreaterThan(firstSpeakerDoneMs, Int64(0))
        XCTAssertLessThan(firstSpeakerDoneMs, lastSpeakerDoneMs)
    }
}
