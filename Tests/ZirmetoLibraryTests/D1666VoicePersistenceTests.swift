// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Testing
@testable import ZirmetoLibrary
@testable import ZirmetoRecording

/// D-1662 / D-1666 Mac integration coverage:
/// - Offline recording before setup preserves audio and metadata (`transcript == .none`).
/// - Naming a speaker with default-on voice saving enrolls them in `SavedVoicesStore`.
/// - After app restart (new store instance), the same speaker is automatically recognized in a
///   different recording without another setup step.
/// - Unknown speakers are not silently enrolled, explicit opt-outs are respected, and Forget
///   permanently prevents later matching from restoring a forgotten identity.
struct D1666VoicePersistenceTests {
    private static func unitVector(axis: Int, dim: Int = 512) -> [Float] {
        var v = [Float](repeating: 0, count: dim)
        v[axis] = 1.0
        return v
    }

    @Test func offlineRecordingSavedVoiceRecognitionAfterRestartOptOutAndForget() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ZirmetoD1666Voices-\(UUID().uuidString)", isDirectory: true)
        let libraryRoot = root.appendingPathComponent("Library", isDirectory: true)
        let appData = root.appendingPathComponent("AppData", isDirectory: true)
        try FileManager.default.createDirectory(at: libraryRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: appData, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        // 1. Offline recording saved before speech model setup: audio is preserved and playable.
        let session = try RecordingSession(parent: libraryRoot, title: "Offline Two Speakers", source: "macos")
        try session.addTrack(id: "mic", label: "Mic", kind: "microphone", sampleRate: 16000, channels: 1)
        try session.appendNative(id: "mic", pcm: Data(repeating: 0x01, count: 6400), offsetMs: 0)
        try session.finish()
        try MeetingMetadataWriter(directory: session.directory, id: session.manifest.id).createIfNeeded()

        let scanned = try LibraryScanner(root: libraryRoot).scan().meetings
        let offlineMeeting = try #require(scanned.first(where: { $0.id == session.manifest.id }))
        #expect(offlineMeeting.state.lifecycle == .saved)
        #expect(offlineMeeting.state.transcript == .none)
        #expect(!offlineMeeting.audioFiles.isEmpty)

        // 2. Default-on voice saving (no second opt-in) enrolls Alice when named.
        let defaultChoice = SpeakerVoiceChoice(existing: false, enabled: true)
        #expect(defaultChoice.remember)
        #expect(defaultChoice.update(prepared: true) == .enroll)

        let aliceVec = Self.unitVector(axis: 7)
        let unknownVec = Self.unitVector(axis: 42)
        let storeBeforeRestart = SavedVoicesStore(appData: appData, migrationHome: nil)
        let enrolled = try await storeBeforeRestart.enroll(
            name: "Alice",
            embedding: aliceVec,
            seconds: 12.0,
            generation: try await storeBeforeRestart.snapshot().generation,
            into: nil
        )

        // 3. Explicit opt-out (enabled: false) prevents enrolling a newly named speaker.
        let optedOutChoice = SpeakerVoiceChoice(existing: false, enabled: false)
        #expect(!optedOutChoice.remember)
        #expect(optedOutChoice.update(prepared: true) == .preserve)

        // 4. Simulate app restart: fresh SavedVoicesStore reads persisted voiceprints.
        let storeAfterRestart = SavedVoicesStore(appData: appData, migrationHome: nil)
        let restartedSnapshot = try await storeAfterRestart.snapshot()
        #expect(restartedSnapshot.voices.count == 1)
        #expect(restartedSnapshot.voices.first?.name == "Alice")

        // 5. Second recording with Alice + an unknown speaker: Alice matches automatically;
        //    unknown speaker is NOT matched and NOT silently enrolled.
        let matches = VoiceMatcher.assign(
            [
                .init(speaker: "speaker_1", embedding: aliceVec),
                .init(speaker: "speaker_2", embedding: unknownVec),
            ],
            voices: restartedSnapshot.voices
        )
        #expect(matches.count == 1)
        #expect(matches[0].speaker == "speaker_1")
        #expect(matches[0].voiceID == enrolled)
        #expect(matches[0].automatic)
        #expect(try await storeAfterRestart.snapshot().voices.count == 1)

        // 6. Forget Alice; after another restart, matching never restores the forgotten identity.
        try await storeAfterRestart.forget(enrolled)
        let storeAfterForget = SavedVoicesStore(appData: appData, migrationHome: nil)
        let forgottenSnapshot = try await storeAfterForget.snapshot()
        #expect(forgottenSnapshot.voices.isEmpty)

        let afterForgetMatches = VoiceMatcher.assign(
            [.init(speaker: "speaker_1", embedding: aliceVec)],
            voices: forgottenSnapshot.voices
        )
        #expect(afterForgetMatches.isEmpty)
    }
}
