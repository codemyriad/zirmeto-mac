// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Testing
@testable import ZirmetoLibrary
import ZirmetoModels
@testable import ZirmetoRecording
@testable import ZirmetoTranscription
@testable import ZirmetoWhistle

/// D-1662 / D-1666 end-to-end recording-to-recognition integration test:
/// 1. Records a two-speaker meeting offline, transcribes it through `MeetingTranscriber.run`
///    with speaker separation (`FinalDiarizationContext`), producing `Speaker 1` & `Speaker 2`.
/// 2. Enrolls Speaker 1 as "Alice" into `SavedVoicesStore`.
/// 3. Simulates restart (no in-memory voice cache; `MeetingTranscriber.run` reads directly from
///    `voicesDirectory` on disk) and transcribes a second recording containing Alice + an unknown
///    speaker -> Alice is automatically named while the unknown speaker stays unnamed and is NOT
///    silently enrolled.
/// 4. Forgets Alice in `SavedVoicesStore`, simulates restart again, and transcribes a third
///    recording -> Alice is never restored by later matching.
struct D1666RecordingRecognitionTests {
    private final class AlwaysSpeechVAD: SpeechProbabilityProvider, @unchecked Sendable {
        func probability(_ frame: [Float]) throws -> Float { 0.9 }
        func reset() {}
    }

    private final class TwoSpeakerDiarizer: LiveDiarizerBackend, @unchecked Sendable {
        var modelIdentity: String { "nemotron-3-diarization-int8@test" }
        func diarize(samples: [Float]) throws -> [LiveDiarizationSpan] {
            let total = samples.count
            let mid = total / 2
            let duration = Double(total) / 16_000.0
            let midSec = Double(mid) / 16_000.0
            return [
                .init(startSample: 0, endSample: mid, speakerCluster: 0, startSeconds: 0.0, endSeconds: midSec),
                .init(startSample: mid, endSample: total, speakerCluster: 1, startSeconds: midSec, endSeconds: duration),
            ]
        }
    }

    /// Deterministic synthetic CAM++ extractor: 300 Hz tone -> Alice's vector (axis 7),
    /// 900 Hz tone -> unknown speaker's vector (axis 42). Uses zero-crossing rate so both
    /// signals pass cleanly through the pipeline's 100 Hz high-pass filter.
    private final class SyntheticVoiceBackend: LiveVoiceEmbeddingBackend, @unchecked Sendable {
        static func unitVector(axis: Int, dim: Int = 512) -> [Float] {
            var v = [Float](repeating: 0, count: dim)
            v[axis] = 1.0
            return v
        }

        func computeEmbedding(samples: [Float]) throws -> [Float] {
            guard samples.count > 1 else { return Self.unitVector(axis: 42) }
            var crossings = 0
            for i in 1..<samples.count {
                if (samples[i - 1] >= 0 && samples[i] < 0) || (samples[i - 1] < 0 && samples[i] >= 0) {
                    crossings += 1
                }
            }
            let rate = Double(crossings) * 16_000.0 / Double(samples.count)
            return Self.unitVector(axis: rate < 1200.0 ? 7 : 42)
        }
    }

    private func makeTonePCM(frequencyHz: Double, seconds: Int) -> Data {
        let count = 16_000 * seconds
        var samples = [Int16](repeating: 0, count: count)
        for i in 0..<count {
            let phase = 2.0 * Double.pi * frequencyHz * Double(i) / 16_000.0
            samples[i] = Int16(sin(phase) * 12_000.0)
        }
        return samples.withUnsafeBytes { Data($0) }
    }

    private func makeTwoSpeakerMeeting(in libraryRoot: URL, title: String) throws -> URL {
        let session = try RecordingSession(parent: libraryRoot, title: title, source: "macos")
        try session.addTrack(id: "others", label: "The others", kind: "system", sampleRate: 16000, channels: 1)
        // 16 seconds total: first 8s 300 Hz (Alice), second 8s 900 Hz (unknown speaker).
        try session.appendNative(id: "others", pcm: makeTonePCM(frequencyHz: 300.0, seconds: 8), offsetMs: 0)
        try session.appendNative(id: "others", pcm: makeTonePCM(frequencyHz: 900.0, seconds: 8), offsetMs: 8000)
        try session.finish()
        try MeetingMetadataWriter(directory: session.directory, id: session.manifest.id).createIfNeeded()
        return session.directory
    }

    private func transcribe(meetingDir: URL, voicesDir: URL, duringRecognition: () throws -> Void = {}) throws {
        let context = MeetingTranscriber.FinalDiarizationContext(
            diarizer: TwoSpeakerDiarizer(),
            voiceBackend: SyntheticVoiceBackend(),
            voicesDirectory: voicesDir
        )
        try MeetingTranscriber.run(
            directory: meetingDir,
            detector: AlwaysSpeechVAD(),
            model: "cohere-transcribe-2-nano-q4km-v1@test",
            initialETA: 0.1,
            diarization: context,
            recognize: { samples in
                try duringRecognition()
                let dur = Double(samples.count) / 16_000.0
                return WhistleTranscript(
                    text: "hello there",
                    language: "en",
                    words: [
                        .init(word: "hello", start: 0.2, end: min(7.2, dur * 0.45), probability: 0.99),
                        .init(word: "there", start: min(8.8, dur * 0.55), end: min(15.8, dur - 0.1), probability: 0.99),
                    ]
                )
            }
        )
    }

    @Test(arguments: [false, true])
    func useTheLatestSavedVoiceWhenTranscriptionFinishes(forget: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let library = root.appendingPathComponent("Library")
        let voices = root.appendingPathComponent("voices")
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: voices, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        // Prepare real store snapshots. Replace the worker's copy during recognition
        // to reproduce an edit from the app without depending on thread timing.
        let source = root.appendingPathComponent("source")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        let store = SavedVoicesStore(directory: source)
        let voiceID = try await store.enroll(
            name: "Alice", embedding: SyntheticVoiceBackend.unitVector(axis: 7), seconds: 5.0,
            generation: try await store.snapshot().generation, into: nil
        )
        let stored = source.appendingPathComponent("people.json")
        let active = voices.appendingPathComponent("people.json")
        try FileManager.default.copyItem(at: stored, to: active)
        if forget {
            try await store.forget(voiceID)
        } else {
            try await store.rename(voiceID, to: "Alice Smith")
        }
        let updated = try Data(contentsOf: stored)
        #expect(SavedVoicesStore.readVoicesReadOnly(directory: voices).map(\.name) == ["Alice"])
        let meeting = try makeTwoSpeakerMeeting(in: library, title: "During transcription")
        var changed = false
        try transcribe(meetingDir: meeting, voicesDir: voices) {
            guard !changed else { return }
            try updated.write(to: active, options: .atomic)
            changed = true
        }
        #expect(changed)
        let finished = try #require(LibraryScanner(root: library).scan().meetings.first)
        #expect(finished.state.transcript == .done)
        #expect(finished.speakers.count == 2)
        #expect(finished.speakers.compactMap(\.name) == (forget ? [] : ["Alice Smith"]))
        #expect(finished.speakers.filter { $0.provenance == .recognised }.count == (forget ? 0 : 1))
    }

    @Test func twoSpeakerRecordingEnrollsRecognizesAfterRestartAndRespectsForget() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ZirmetoD1666EndToEnd-\(UUID().uuidString)", isDirectory: true)
        let libraryRoot = root.appendingPathComponent("Library", isDirectory: true)
        let appData = root.appendingPathComponent("AppData", isDirectory: true)
        let voicesDir = appData.appendingPathComponent("voices", isDirectory: true)
        try FileManager.default.createDirectory(at: libraryRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: appData, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        // 1. Record Meeting 1 offline before any saved voices exist, then transcribe.
        let meeting1 = try makeTwoSpeakerMeeting(in: libraryRoot, title: "Meeting 1")
        try transcribe(meetingDir: meeting1, voicesDir: voicesDir)

        let scanned1 = try #require(LibraryScanner(root: libraryRoot).scan().meetings.first { $0.folder.lastPathComponent == meeting1.lastPathComponent })
        #expect(scanned1.state.transcript == .done)
        #expect(scanned1.speakers.count == 2)
        #expect(scanned1.speakers.allSatisfy { $0.provenance != .recognised && $0.name == nil })

        // 2. User names Speaker 1 as "Alice" with default-on voice saving -> enroll in SavedVoicesStore.
        let store1 = SavedVoicesStore(appData: appData, migrationHome: nil)
        let aliceID = try await store1.enroll(
            name: "Alice",
            embedding: SyntheticVoiceBackend.unitVector(axis: 7),
            seconds: 5.0,
            generation: try await store1.snapshot().generation,
            into: nil
        )

        // 3. Simulate restart (transcribe reads persisted voicesDir from disk, no in-memory cache).
        let meeting2 = try makeTwoSpeakerMeeting(in: libraryRoot, title: "Meeting 2")
        try transcribe(meetingDir: meeting2, voicesDir: voicesDir)

        let scanned2 = try #require(LibraryScanner(root: libraryRoot).scan().meetings.first { $0.folder.lastPathComponent == meeting2.lastPathComponent })
        #expect(scanned2.state.transcript == .done)
        let recognizedAlice = scanned2.speakers.first { $0.name == "Alice" }
        #expect(recognizedAlice != nil)
        #expect(recognizedAlice?.provenance == .recognised)
        let unknownSpeaker = scanned2.speakers.first { $0.name == nil }
        #expect(unknownSpeaker != nil)
        #expect(unknownSpeaker?.provenance != .recognised)

        // Unknown speaker was NOT silently enrolled into SavedVoicesStore.
        let store2 = SavedVoicesStore(appData: appData, migrationHome: nil)
        #expect(try await store2.snapshot().voices.count == 1)

        // 4. Forget Alice, simulate restart again, and transcribe Meeting 3:
        //    forgotten identity must NOT be restored by later matching.
        try await store2.forget(aliceID)
        let meeting3 = try makeTwoSpeakerMeeting(in: libraryRoot, title: "Meeting 3")
        try transcribe(meetingDir: meeting3, voicesDir: voicesDir)

        let scanned3 = try #require(LibraryScanner(root: libraryRoot).scan().meetings.first { $0.folder.lastPathComponent == meeting3.lastPathComponent })
        #expect(scanned3.state.transcript == .done)
        #expect(scanned3.speakers.allSatisfy { $0.provenance != .recognised && $0.name != "Alice" })
    }

    @Test func revertToWaitingPreservesQueuedStatusForReceivedAndRecordOnlyRecordings() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ZirmetoD1666RevertWaiting-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        // 1. Explicitly queued own recording in record-only mode survives model loss and resumes after setup.
        let ownDir = try makeTwoSpeakerMeeting(in: root, title: "Record-only explicit queue")
        let ownInitial = try #require(LibraryScanner(root: root).scan().meetings.first { $0.folder.lastPathComponent == ownDir.lastPathComponent })
        #expect(ownInitial.state.origin == .own)
        #expect(ownInitial.state.transcript == .none)

        #expect(try MeetingTranscriber.queueIfEligible(directory: ownDir, id: ownInitial.id, automatic: false, explicitRetry: false))
        // Simulate running -> model loss -> defer to waiting.
        try MeetingTranscriber.setStatus(directory: ownDir, id: ownInitial.id, status: "running")
        try MeetingTranscriber.revertToWaitingIfOwnedAndUnsettled(directory: ownDir, id: ownInitial.id)

        let ownAfterRevert = try #require(LibraryScanner(root: root).scan().meetings.first { $0.id == ownInitial.id })
        #expect(ownAfterRevert.state.transcript == .queued)
        #expect(!ownAfterRevert.transcriptPaused)
        #expect(ownAfterRevert.canQueueAutomatically)
        #expect(SpeechTranscriptionGate.automaticDecision(status: .queued, recordOnly: true, speechReady: false) == .waitForSpeechModel)
        #expect(SpeechTranscriptionGate.automaticDecision(status: .queued, recordOnly: true, speechReady: true) == .enqueue)

        // 2. Received recording explicitly queued survives model loss and remains auto-queueable after setup.
        let receivedID = UUID()
        let receivedDir = root.appendingPathComponent("Received-\(receivedID.uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: receivedDir, withIntermediateDirectories: true)
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let sampleOpus = repoRoot.appendingPathComponent("Tests/ZirmetoKitTests/Conformance/opus/002-plain-audio.opus")
        try FileManager.default.copyItem(at: sampleOpus, to: receivedDir.appendingPathComponent("original.opus"))
        try MeetingMetadataWriter(directory: receivedDir, id: receivedID).transaction { metadata in
            metadata["received"] = [
                "originalName": "original.opus",
                "sha256": String(repeating: "a", count: 64),
                "importedAtMs": Int64(1_700_000_000_000),
            ] as [String: Any]
            metadata["title"] = "Received explicit queue"
        }

        let receivedInitial = try #require(LibraryScanner(root: root).scan().meetings.first { $0.id == receivedID })
        #expect(receivedInitial.state.origin == .received)
        #expect(receivedInitial.state.transcript == .none)
        #expect(!receivedInitial.canQueueAutomatically)

        #expect(try MeetingTranscriber.queueIfEligible(directory: receivedDir, id: receivedInitial.id, automatic: false, explicitRetry: false))
        try MeetingTranscriber.revertToWaitingIfOwnedAndUnsettled(directory: receivedDir, id: receivedInitial.id)

        let receivedAfterRevert = try #require(LibraryScanner(root: root).scan().meetings.first { $0.id == receivedInitial.id })
        #expect(receivedAfterRevert.state.origin == .received)
        #expect(receivedAfterRevert.state.transcript == .queued)
        #expect(!receivedAfterRevert.transcriptPaused)
        #expect(receivedAfterRevert.canQueueAutomatically)
        #expect(SpeechTranscriptionGate.automaticDecision(status: .queued, recordOnly: false, speechReady: false) == .waitForSpeechModel)
        #expect(SpeechTranscriptionGate.automaticDecision(status: .queued, recordOnly: false, speechReady: true) == .enqueue)
    }
}
