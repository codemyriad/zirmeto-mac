// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Testing
import CryptoKit
@testable import ZirmetoTranscription
import ZirmetoLibrary
import ZirmetoModels
import ZirmetoParakeet
@testable import ZirmetoRecording
import ZirmetoWhistle

struct LiveSpeakerDiarizationTests {
    private static let gib: UInt64 = 1024 * 1024 * 1024
    private static let mib: UInt64 = 1024 * 1024

    // MARK: - Helpers

    private final class MockDiarizerBackend: LiveDiarizerBackend, @unchecked Sendable {
        let modelIdentity: String
        private let lock = NSLock()
        private let handler: ([Float]) throws -> [LiveDiarizationSpan]
        private let bufferHandler: ((UnsafeBufferPointer<Float>) throws -> [LiveDiarizationSpan])?
        private(set) var callCount = 0
        private(set) var arrayCallCount = 0
        private(set) var bufferCallCount = 0

        init(
            modelIdentity: String = "nemotron-3-diarization-int8@test",
            handler: @escaping ([Float]) throws -> [LiveDiarizationSpan],
            bufferHandler: ((UnsafeBufferPointer<Float>) throws -> [LiveDiarizationSpan])? = nil
        ) {
            self.modelIdentity = modelIdentity
            self.handler = handler
            self.bufferHandler = bufferHandler
        }

        func diarize(samples: [Float]) throws -> [LiveDiarizationSpan] {
            lock.lock()
            callCount += 1
            arrayCallCount += 1
            lock.unlock()
            return try handler(samples)
        }

        func diarize(samples: UnsafeBufferPointer<Float>) throws -> [LiveDiarizationSpan] {
            if let bufferHandler {
                lock.lock()
                callCount += 1
                bufferCallCount += 1
                lock.unlock()
                return try bufferHandler(samples)
            }
            return try diarize(samples: Array(samples))
        }
    }

    private final class MockVoiceEmbeddingBackend: LiveVoiceEmbeddingBackend, @unchecked Sendable {
        private let lock = NSLock()
        private let handler: ([Float]) throws -> [Float]
        private(set) var callCount = 0

        init(handler: @escaping ([Float]) throws -> [Float]) {
            self.handler = handler
        }

        func computeEmbedding(samples: [Float]) throws -> [Float] {
            lock.lock()
            callCount += 1
            lock.unlock()
            return try handler(samples)
        }
    }

    private final class ConstantSpeechDetector: SpeechProbabilityProvider, @unchecked Sendable {
        func reset() {}
        func probability(_ frame: [Float]) throws -> Float {
            let energy = frame.reduce(0.0) { $0 + abs($1) } / Float(max(1, frame.count))
            return energy > 0.05 ? 0.95 : 0.01
        }
    }

    private static func unitVector(axis: Int) -> [Float] {
        var v = [Float](repeating: 0, count: 512)
        v[axis % 512] = 1.0
        return v
    }

    private static func savedVoice(id: String, name: String, axis: Int, slot: Int) -> SavedVoice {
        SavedVoice(
            id: id,
            name: name,
            model: Voiceprint.model,
            dim: 512,
            mean: unitVector(axis: axis),
            count: 1,
            seconds: 8.0,
            meetings: [],
            createdAt: 0,
            updatedAt: 0,
            colourSlot: slot
        )
    }

    private static func writeWAV(url: URL, samples: [Float], sampleRate: Int = 16_000) throws {
        var pcm = Data(capacity: samples.count * 2)
        for sample in samples {
            let clamped = max(-1.0, min(1.0, sample))
            let i16 = Int16((clamped * 32767.0).rounded()).littleEndian
            withUnsafeBytes(of: i16) { pcm.append(contentsOf: $0) }
        }
        var header = Data()
        header.append(contentsOf: "RIFF".utf8)
        let chunkSize = UInt32(36 + pcm.count).littleEndian
        withUnsafeBytes(of: chunkSize) { header.append(contentsOf: $0) }
        header.append(contentsOf: "WAVEfmt ".utf8)
        let subchunk1 = UInt32(16).littleEndian
        withUnsafeBytes(of: subchunk1) { header.append(contentsOf: $0) }
        let audioFormat = UInt16(1).littleEndian
        withUnsafeBytes(of: audioFormat) { header.append(contentsOf: $0) }
        let channels = UInt16(1).littleEndian
        withUnsafeBytes(of: channels) { header.append(contentsOf: $0) }
        let sr = UInt32(sampleRate).littleEndian
        withUnsafeBytes(of: sr) { header.append(contentsOf: $0) }
        let byteRate = UInt32(sampleRate * 2).littleEndian
        withUnsafeBytes(of: byteRate) { header.append(contentsOf: $0) }
        let blockAlign = UInt16(2).littleEndian
        withUnsafeBytes(of: blockAlign) { header.append(contentsOf: $0) }
        let bitsPerSample = UInt16(16).littleEndian
        withUnsafeBytes(of: bitsPerSample) { header.append(contentsOf: $0) }
        header.append(contentsOf: "data".utf8)
        let dataSize = UInt32(pcm.count).littleEndian
        withUnsafeBytes(of: dataSize) { header.append(contentsOf: $0) }
        try (header + pcm).write(to: url, options: .atomic)
    }

    private static func writeSessionJSON(directory: URL, id: UUID, tracks: [RecordingTrack]) throws {
        let manifest = RecordingManifest(
            version: 1,
            id: id,
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            title: "Test Call",
            source: "chromium",
            state: "recording",
            problem: nil,
            tracks: tracks
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(manifest)
        try data.write(to: directory.appendingPathComponent("session.json"), options: .atomic)
    }

    // MARK: - Tier 1 Zero-ML Track Resolution

    @Test func tier1ResolvesYouCompanionParticipantAndOthersAndClassifiesMixedTracks() {
        let mic = RecordingTrack(id: "mic", label: "MacBook Pro Mic", kind: "microphone", file: "track-mic.wav", sampleRate: 16_000, channels: 1, startOffsetMs: 0, frames: 16_000, labelSource: "device")
        let alex = RecordingTrack(id: "r1", label: "Alex Rivera", kind: "remote", file: "track-r1.wav", sampleRate: 16_000, channels: 1, startOffsetMs: 0, frames: 16_000, labelSource: "dom", sourceTrackId: "remote-alex")
        let wholeTabMedia = RecordingTrack(id: "r2", label: "tab-audio-2", kind: "media", file: "track-r2.wav", sampleRate: 16_000, channels: 1, startOffsetMs: 0, frames: 16_000, labelSource: "browser", sourceTrackId: "remote-2")
        let system = RecordingTrack(id: "sys", label: "System Audio", kind: "system", file: "track-sys.wav", sampleRate: 16_000, channels: 1, startOffsetMs: 0, frames: 16_000, labelSource: "device")

        let multiTrackManifest = RecordingManifest(
            version: 1, id: UUID(), createdAt: Date(), title: "Call", source: "chromium", state: "recording", problem: nil,
            tracks: [mic, alex, wholeTabMedia, system]
        )
        let roomMicManifest = RecordingManifest(
            version: 1, id: UUID(), createdAt: Date(), title: "Room", source: "native", state: "recording", problem: nil,
            tracks: [mic]
        )

        let youInfo = LiveSpeakerTrackResolver.resolveTrackSpeaker(track: mic, youLabel: "You", othersLabel: "Others", colourIndex: 0)
        #expect(youInfo.id == "me")
        #expect(youInfo.name == "You")
        #expect(youInfo.provenance == .track)

        let alexInfo = LiveSpeakerTrackResolver.resolveTrackSpeaker(track: alex, youLabel: "You", othersLabel: "Others", colourIndex: 1)
        #expect(alexInfo.id == "track-remote-alex")
        #expect(alexInfo.name == "Alex Rivera")
        #expect(alexInfo.provenance == .track)

        let unnamedInfo = LiveSpeakerTrackResolver.resolveTrackSpeaker(track: wholeTabMedia, youLabel: "You", othersLabel: "Others", colourIndex: 2)
        #expect(unnamedInfo.id == "track-remote-2")
        #expect(unnamedInfo.name == "Others")

        let sysInfo = LiveSpeakerTrackResolver.resolveTrackSpeaker(track: system, youLabel: "You", othersLabel: "Others", colourIndex: 3)
        #expect(sysInfo.id == "others")
        #expect(sysInfo.name == "Others")

        // Mixed-track eligibility: system and whole-tab media are mixed; per-participant DOM remote track is NOT mixed.
        #expect(!LiveSpeakerTrackResolver.isMixedAudioTrack(mic, in: multiTrackManifest))
        #expect(!LiveSpeakerTrackResolver.isMixedAudioTrack(alex, in: multiTrackManifest))
        #expect(LiveSpeakerTrackResolver.isMixedAudioTrack(wholeTabMedia, in: multiTrackManifest))
        #expect(LiveSpeakerTrackResolver.isMixedAudioTrack(system, in: multiTrackManifest))
        // Single-track room-mic IS eligible for Tier 2 mixed-audio diarization.
        #expect(LiveSpeakerTrackResolver.isMixedAudioTrack(mic, in: roomMicManifest))
    }

    // MARK: - Canonical Shedding Ladder (D118 / HARMONY §3.1)

    @Test func sheddingLadderDropsCAMPlusThenSortformerThenLiveASRStrictlyInOrder() {
        var gate = LiveTranscriptionGate()
        let fullHeadroom = SystemResourceSample(thermal: .nominal, processorCount: 8, freeCPUs: 5.0, availableMemoryBytes: 4 * Self.gib)
        let mildPressure = SystemResourceSample(thermal: .fair, processorCount: 8, freeCPUs: 3.7, availableMemoryBytes: 2200 * Self.mib)
        let moderatePressure = SystemResourceSample(thermal: .fair, processorCount: 8, freeCPUs: 2.5, availableMemoryBytes: 1600 * Self.mib)
        let heavyPressure = SystemResourceSample(thermal: .fair, processorCount: 8, freeCPUs: 1.0, availableMemoryBytes: 1600 * Self.mib)

        // Roomy start enters `.full` (ASR + Sortformer + CAM++).
        #expect(gate.evaluateLevel(fullHeadroom) == .full)
        #expect(gate.sheddingLevel.allowsASR && gate.sheddingLevel.allowsDiarization && gate.sheddingLevel.allowsVoiceMatching)

        // Step 1: shed live CAM++ first (keep Sortformer + ASR).
        #expect(gate.evaluateLevel(mildPressure) == .noVoiceMatch)
        #expect(gate.sheddingLevel.allowsASR && gate.sheddingLevel.allowsDiarization && !gate.sheddingLevel.allowsVoiceMatching)

        // Step 2: shed live Sortformer second (keep live ASR + Tier 1 track labels).
        #expect(gate.evaluateLevel(moderatePressure) == .asrOnly)
        #expect(gate.sheddingLevel.allowsASR && !gate.sheddingLevel.allowsDiarization && !gate.sheddingLevel.allowsVoiceMatching)

        // Step 3: heavy CPU pressure pauses live ASR after busySamplesToPause (2) samples.
        #expect(gate.evaluateLevel(heavyPressure) == .asrOnly)
        #expect(gate.evaluateLevel(heavyPressure) == .paused)
        #expect(!gate.sheddingLevel.allowsASR)

        // Recovery requires roomySamplesToResume (2) consecutive roomy samples.
        #expect(gate.evaluateLevel(fullHeadroom) == .paused)
        #expect(gate.evaluateLevel(fullHeadroom) == .full)

        // Even under sudden moderate pressure from `.full`, ladder steps strictly one rung at a time:
        // full -> noVoiceMatch -> asrOnly (never skips CAM++ before Sortformer).
        #expect(gate.evaluateLevel(moderatePressure) == .noVoiceMatch)
        #expect(gate.evaluateLevel(moderatePressure) == .asrOnly)

        // Thermal serious sheds everything immediately on a single sample.
        let hot = SystemResourceSample(thermal: .serious, processorCount: 8, freeCPUs: 6.0, availableMemoryBytes: 4 * Self.gib)
        #expect(gate.evaluateLevel(hot) == .paused)
    }

    // MARK: - Tier 2 Streaming Sortformer + Opportunistic Live CAM++ Relabeling

    @Test func streamingSortformerAndLiveCAMPlusRelabelsProvisionalSpeakerInPlace() {
        let alex = Self.savedVoice(id: "v-alex", name: "Alex", axis: 3, slot: 0)
        let marta = Self.savedVoice(id: "v-marta", name: "Marta", axis: 7, slot: 1)

        // Small deterministic window (2 s window, 1 s step, 4 s clean speech threshold) for fast offline testing.
        let config = LiveDiarizationConfig(
            sampleRate: 16_000,
            windowSamples: 2 * 16_000,
            stepSamples: 1 * 16_000,
            minCleanSpeechSamplesForVoiceMatch: 4 * 16_000,
            maxVoiceClipSamples: 10 * 16_000
        )

        // Audio amplitude encodes which speaker is talking: +0.4 -> cluster 0 (Alex), -0.4 -> cluster 1 (Marta).
        let diarizer = MockDiarizerBackend { samples in
            var spans: [LiveDiarizationSpan] = []
            let chunk = 16_000 // 1 second
            var pos = 0
            while pos < samples.count {
                let end = min(samples.count, pos + chunk)
                let avg = samples[pos..<end].reduce(0.0, +) / Float(end - pos)
                let cluster: Int32 = avg >= 0 ? 0 : 1
                spans.append(LiveDiarizationSpan(startSample: pos, endSample: end, speakerCluster: cluster))
                pos = end
            }
            return spans
        }
        let voiceBackend = MockVoiceEmbeddingBackend { samples in
            let avg = samples.reduce(0.0, +) / Float(max(1, samples.count))
            return avg >= 0 ? Self.unitVector(axis: 3) : Self.unitVector(axis: 7)
        }

        let coordinator = LiveDiarizationCoordinator(
            config: config,
            diarizer: diarizer,
            voiceBackend: voiceBackend,
            savedVoices: [alex, marta],
            uiLanguage: .en
        )

        let store = LiveTranscriptStore()
        let folder = "/tmp/live-tier2-relabel"

        // Feed 2 seconds of Speaker 1 (Alex) -> provisional Speaker 1 appears, CAM++ NOT yet triggered (< 4 s).
        let twoSecAlex = [Float](repeating: 0.4, count: 2 * 16_000)
        let updates1 = coordinator.appendSamples(twoSecAlex, for: "sys", sheddingLevel: .full)
        #expect(updates1.count == 1)
        #expect(updates1[0].name == "Speaker 1")
        #expect(updates1[0].isProvisional)
        #expect(voiceBackend.callCount == 0)

        let provisionalSpk = coordinator.speakerForSegment(trackId: "sys", startSample: 0, endSample: 16_000)
        #expect(provisionalSpk?.name == "Speaker 1")
        #expect(provisionalSpk?.isProvisional == true)

        // Append an early live transcript segment under provisional Speaker 1.
        let earlySeg = LiveTranscriptSegment(key: "k1", trackId: "sys", startMs: 0, endMs: 2_000, text: "Hello everyone", speaker: provisionalSpk)
        store.append(earlySeg, for: folder)
        #expect(store.resolvedSpeaker(for: earlySeg, in: folder)?.name == "Speaker 1")

        // Feed 2 more seconds of Alex (now 4 s clean speech total) -> CAM++ matches Alex and relabels retroactively!
        let updates2 = coordinator.appendSamples(twoSecAlex, for: "sys", sheddingLevel: .full)
        #expect(voiceBackend.callCount == 1)
        #expect(updates2.contains { $0.id == updates1[0].id && $0.name == "Alex" && $0.isAutoRecognised && $0.voiceId == "v-alex" })

        for update in updates2 {
            store.updateSpeaker(update, for: folder)
        }

        // Retroactive in-place relabeling: segment ID is unchanged, but resolved speaker is now Alex (`auto`).
        let snap = store.snapshot(for: folder)
        #expect(snap.count == 1)
        #expect(snap[0].id == earlySeg.id)
        let resolved = store.resolvedSpeaker(for: snap[0], in: folder)
        #expect(resolved?.name == "Alex")
        #expect(resolved?.isAutoRecognised == true)
        #expect(resolved?.isProvisional == false)
    }

    @Test func sheddingToNoVoiceMatchKeepsSortformerAndDropsCAMPlusWhileASROnlyDropsSortformer() {
        let alex = Self.savedVoice(id: "v-alex", name: "Alex", axis: 3, slot: 0)
        let config = LiveDiarizationConfig(
            sampleRate: 16_000,
            windowSamples: 2 * 16_000,
            stepSamples: 1 * 16_000,
            minCleanSpeechSamplesForVoiceMatch: 2 * 16_000
        )
        let diarizer = MockDiarizerBackend { samples in
            [LiveDiarizationSpan(startSample: 0, endSample: samples.count, speakerCluster: 0)]
        }
        let voiceBackend = MockVoiceEmbeddingBackend { _ in Self.unitVector(axis: 3) }
        let coordinator = LiveDiarizationCoordinator(
            config: config,
            diarizer: diarizer,
            voiceBackend: voiceBackend,
            savedVoices: [alex],
            uiLanguage: .en
        )

        // At `.noVoiceMatch`, Sortformer runs (provisional Speaker 1), CAM++ is skipped.
        let updates = coordinator.appendSamples([Float](repeating: 0.3, count: 2 * 16_000), for: "sys", sheddingLevel: .noVoiceMatch)
        #expect(diarizer.callCount == 1)
        #expect(voiceBackend.callCount == 0)
        #expect(updates.first?.isProvisional == true)

        // At `.asrOnly`, Sortformer is skipped and snapshot records `wasShed == true`.
        let shedUpdates = coordinator.appendSamples([Float](repeating: 0.3, count: 2 * 16_000), for: "sys", sheddingLevel: .asrOnly)
        #expect(diarizer.callCount == 1)
        #expect(voiceBackend.callCount == 0)
        #expect(shedUpdates.isEmpty)
        let snap = coordinator.snapshot(for: "sys")
        #expect(snap?.wasShed == true)
    }

    // MARK: - Stop-Time Batch-Equivalence Gate & Cold-vs-Live Parity

    @Test func stopTimeBatchEquivalenceGateReusesValidatedStateAndFallsBackDeterministically() throws {
        let config = LiveDiarizationConfig(
            sampleRate: 16_000,
            windowSamples: 2 * 16_000,
            stepSamples: 1 * 16_000,
            minCleanSpeechSamplesForVoiceMatch: 4 * 16_000
        )
        let diarizer = MockDiarizerBackend { samples in
            [LiveDiarizationSpan(startSample: 0, endSample: samples.count, speakerCluster: 0)]
        }
        let coordinator = LiveDiarizationCoordinator(config: config, diarizer: diarizer, uiLanguage: .en)
        let fullAudio = [Float](repeating: 0.25, count: 3 * 16_000)

        _ = coordinator.appendSamples(fullAudio, for: "sys", sheddingLevel: .noVoiceMatch)
        let rollingSnapshot = try #require(coordinator.snapshot(for: "sys"))
        #expect(!rollingSnapshot.wasShed)
        #expect(!rollingSnapshot.wasInterrupted)
        #expect(!rollingSnapshot.isBatchEquivalent)

        // 0. Rolling-window snapshots are NEVER reused until true batch equivalence is demonstrated.
        var offlineCalls = 0
        let rollingFallback = try LiveDiarizationBatchEquivalenceGate.resolveFinalSpans(
            snapshot: rollingSnapshot,
            expectedModelIdentity: diarizer.modelIdentity,
            expectedConfig: config,
            groupedPCM: fullAudio,
            runOffline: { pcm in
                offlineCalls += 1
                return [LiveDiarizationSpan(startSample: 0, endSample: pcm.count, speakerCluster: 1)]
            }
        )
        #expect(!rollingFallback.reusedLive)
        #expect(rollingFallback.fallbackReason == .batchEquivalenceUnverified)
        #expect(offlineCalls == 1)

        // Construct an explicitly batch-equivalent snapshot to test every gate check branch.
        let verifiedSnapshot = LiveDiarizationSnapshot(
            trackId: rollingSnapshot.trackId,
            modelIdentity: rollingSnapshot.modelIdentity,
            config: rollingSnapshot.config,
            groupedPCMSha256: rollingSnapshot.groupedPCMSha256,
            groupedPCMSampleCount: rollingSnapshot.groupedPCMSampleCount,
            wasShed: false,
            wasInterrupted: false,
            isBatchEquivalent: true,
            spans: rollingSnapshot.spans,
            speakerEmbeddings: rollingSnapshot.speakerEmbeddings
        )

        // 1. Exact match on a batch-equivalent snapshot -> reuses live spans without invoking offline diarizer.
        let reused = try LiveDiarizationBatchEquivalenceGate.resolveFinalSpans(
            snapshot: verifiedSnapshot,
            expectedModelIdentity: diarizer.modelIdentity,
            expectedConfig: config,
            groupedPCM: fullAudio,
            runOffline: { pcm in
                offlineCalls += 1
                return [LiveDiarizationSpan(startSample: 0, endSample: pcm.count, speakerCluster: 1)]
            }
        )
        #expect(reused.reusedLive)
        #expect(reused.fallbackReason == nil)
        #expect(offlineCalls == 1)
        #expect(reused.spans == [LiveDiarizationSpan(startSample: 0, endSample: fullAudio.count, speakerCluster: 1)])

        // 2. Tail PCM appended after live snapshot -> deterministic fallback to offline (`.pcmMismatch`).
        let extendedAudio = fullAudio + [Float](repeating: 0.25, count: 16_000)
        let pcmMiss = try LiveDiarizationBatchEquivalenceGate.resolveFinalSpans(
            snapshot: verifiedSnapshot,
            expectedModelIdentity: diarizer.modelIdentity,
            expectedConfig: config,
            groupedPCM: extendedAudio,
            runOffline: { pcm in
                offlineCalls += 1
                return [LiveDiarizationSpan(startSample: 0, endSample: pcm.count, speakerCluster: 1)]
            }
        )
        #expect(!pcmMiss.reusedLive)
        #expect(pcmMiss.fallbackReason == .pcmMismatch)
        #expect(offlineCalls == 2)

        // 3. Model identity mismatch -> `.modelMismatch`.
        let modelMiss = LiveDiarizationBatchEquivalenceGate.validate(
            snapshot: verifiedSnapshot,
            expectedModelIdentity: "other-model@sha",
            expectedConfig: config,
            groupedPCMSha256: verifiedSnapshot.groupedPCMSha256,
            groupedPCMSampleCount: verifiedSnapshot.groupedPCMSampleCount
        )
        #expect(modelMiss == .fallbackToOffline(.modelMismatch))

        // 4. Config mismatch -> `.configMismatch`.
        var differentConfig = config
        differentConfig.minDurationOnSeconds = 0.25
        let configMiss = LiveDiarizationBatchEquivalenceGate.validate(
            snapshot: verifiedSnapshot,
            expectedModelIdentity: diarizer.modelIdentity,
            expectedConfig: differentConfig,
            groupedPCMSha256: verifiedSnapshot.groupedPCMSha256,
            groupedPCMSampleCount: verifiedSnapshot.groupedPCMSampleCount
        )
        #expect(configMiss == .fallbackToOffline(.configMismatch))

        // 5. Tampered checksum (or tampered isBatchEquivalent) -> `.checksumMismatch`.
        let tampered = LiveDiarizationSnapshot(
            schemaVersion: verifiedSnapshot.schemaVersion,
            trackId: verifiedSnapshot.trackId,
            modelIdentity: verifiedSnapshot.modelIdentity,
            config: verifiedSnapshot.config,
            groupedPCMSha256: verifiedSnapshot.groupedPCMSha256,
            groupedPCMSampleCount: verifiedSnapshot.groupedPCMSampleCount,
            wasShed: false,
            wasInterrupted: false,
            isBatchEquivalent: true,
            spans: verifiedSnapshot.spans,
            speakerEmbeddings: [:],
            stateChecksum: rollingSnapshot.stateChecksum
        )
        let checksumMiss = LiveDiarizationBatchEquivalenceGate.validate(
            snapshot: tampered,
            expectedModelIdentity: diarizer.modelIdentity,
            expectedConfig: config,
            groupedPCMSha256: verifiedSnapshot.groupedPCMSha256,
            groupedPCMSampleCount: verifiedSnapshot.groupedPCMSampleCount
        )
        #expect(checksumMiss == .fallbackToOffline(.checksumMismatch))

        // 6. Shed during recording -> `.shedDuringRecording`.
        let shedSnap = LiveDiarizationSnapshot(
            trackId: "sys",
            modelIdentity: diarizer.modelIdentity,
            config: config,
            groupedPCMSha256: verifiedSnapshot.groupedPCMSha256,
            groupedPCMSampleCount: verifiedSnapshot.groupedPCMSampleCount,
            wasShed: true,
            wasInterrupted: false,
            isBatchEquivalent: true,
            spans: verifiedSnapshot.spans,
            speakerEmbeddings: [:]
        )
        #expect(
            LiveDiarizationBatchEquivalenceGate.validate(
                snapshot: shedSnap,
                expectedModelIdentity: diarizer.modelIdentity,
                expectedConfig: config,
                groupedPCMSha256: verifiedSnapshot.groupedPCMSha256,
                groupedPCMSampleCount: verifiedSnapshot.groupedPCMSampleCount
            ) == .fallbackToOffline(.shedDuringRecording)
        )
    }

    // MARK: - SessionFollower Tier 1 Emission & Retroactive DOM Rename

    @Test func sessionFollowerEmitsTier1SpeakersAndPropagatesLateCompanionParticipantName() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("zirmeto-live-tier1-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let sessionId = UUID()
        // 1 s silence + 1 s speech + 1 s silence at 16 kHz (48_000 samples) so SpeechGate closes a segment
        // AND a 2 s diarization window completes before the late DOM participant name arrives.
        let speechWave = [Float](repeating: 0.0, count: 16_000)
            + [Float](repeating: 0.3, count: 16_000)
            + [Float](repeating: 0.0, count: 16_000)
        try Self.writeWAV(url: dir.appendingPathComponent("track-mic.wav"), samples: speechWave)
        try Self.writeWAV(url: dir.appendingPathComponent("track-remote.wav"), samples: speechWave)

        let micTrack = RecordingTrack(id: "mic", label: "Mic", kind: "microphone", file: "track-mic.wav", sampleRate: 16_000, channels: 1, startOffsetMs: 0, frames: UInt64(speechWave.count), labelSource: "device")
        let remoteBefore = RecordingTrack(id: "remote", label: "track-1", kind: "remote", file: "track-remote.wav", sampleRate: 16_000, channels: 1, startOffsetMs: 100, frames: UInt64(speechWave.count), labelSource: "browser", sourceTrackId: "remote-1")
        try Self.writeSessionJSON(directory: dir, id: sessionId, tracks: [micTrack, remoteBefore])

        // Enable Tier 2 diarization with a 2 s window so the remote track receives a `live-remote-spk-1`
        // assignment (and even an automatic voiceprint match) BEFORE the DOM name arrives.
        let fakeDiarizer = MockDiarizerBackend { samples in
            [LiveDiarizationSpan(startSample: 0, endSample: samples.count, speakerCluster: 0)]
        }
        let aliceVoice = Self.savedVoice(id: "voice-alice", name: "Alice", axis: 0, slot: 0)
        let fakeVoiceBackend = MockVoiceEmbeddingBackend { _ in Self.unitVector(axis: 0) }
        let diarizationConfig = LiveDiarizationConfig(
            windowSamples: 32_000,
            stepSamples: 16_000,
            minCleanSpeechSamplesForVoiceMatch: 16_000,
            maxVoiceClipSamples: 64_000
        )
        let coordinator = LiveDiarizationCoordinator(
            config: diarizationConfig,
            diarizer: fakeDiarizer,
            voiceBackend: fakeVoiceBackend,
            savedVoices: [aliceVoice],
            uiLanguage: .en
        )

        let store = LiveTranscriptStore()
        let folderKey = dir.path
        let follower = try SessionFollower(
            directory: dir,
            modelIdentity: "test-asr@v1",
            youLabel: "You",
            othersLabel: "Others",
            diarizationCoordinator: coordinator,
            makeDetector: { ConstantSpeechDetector() },
            recognize: { _ in WhistleTranscript(text: "Hello from track", language: "en", words: []) },
            onSegment: { seg in store.append(seg, for: folderKey) },
            onSpeakerUpdate: { info in store.updateSpeaker(info, for: folderKey) },
            onSegmentSpeakerReassignment: { assignments in store.reassignSegmentSpeakers(assignments, for: folderKey) }
        )

        while try follower.step() {}

        let initialSnap = store.snapshot(for: folderKey)
        #expect(initialSnap.count == 2)
        let micSeg = try #require(initialSnap.first { $0.trackId == "mic" })
        let remoteSeg = try #require(initialSnap.first { $0.trackId == "remote" })
        #expect(store.resolvedSpeaker(for: micSeg, in: folderKey)?.name == "You")
        let preRenameSpeaker = try #require(store.resolvedSpeaker(for: remoteSeg, in: folderKey))
        #expect(preRenameSpeaker.id == "live-remote-spk-1")
        #expect(preRenameSpeaker.name == "Alice")
        #expect(preRenameSpeaker.provenance == .auto)

        // Browser Companion discovers authoritative DOM participant name "Chris" mid-recording.
        let remoteAfter = RecordingTrack(id: "remote", label: "Chris", kind: "remote", file: "track-remote.wav", sampleRate: 16_000, channels: 1, startOffsetMs: 100, frames: UInt64(speechWave.count), labelSource: "dom", sourceTrackId: "remote-1")
        try Self.writeSessionJSON(directory: dir, id: sessionId, tracks: [micTrack, remoteAfter])
        _ = try follower.step()

        // Existing diarized segment's ID is unchanged, and its speaker is reassigned in-place
        // from `live-remote-spk-1` ("Alice") to authoritative `track-remote-1` ("Chris").
        let postRenameSnap = store.snapshot(for: folderKey)
        #expect(postRenameSnap.map(\.id) == initialSnap.map(\.id))
        let postRenameRemoteSeg = try #require(postRenameSnap.first { $0.trackId == "remote" })
        let postRenameSpeaker = try #require(store.resolvedSpeaker(for: postRenameRemoteSeg, in: folderKey))
        #expect(postRenameSpeaker.id == "track-remote-1")
        #expect(postRenameSpeaker.name == "Chris")
        #expect(postRenameSpeaker.provenance == .track)

        // Discarded live diarization state must not leak a stale snapshot for the now-named track.
        let snapshots = follower.takeLiveDiarizationSnapshots()
        #expect(snapshots["remote"] == nil)
    }

    @Test func stopTimeRetainsValidASRCacheWhenLiveDiarizationFallsBackAfterShedding() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("zirmeto-stop-parity-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let sessionId = UUID()
        // 1 s silence + 1 s speech + 1 s silence at 16 kHz.
        let speechWave = [Float](repeating: 0.0, count: 16_000)
            + [Float](repeating: 0.3, count: 16_000)
            + [Float](repeating: 0.0, count: 16_000)
        try Self.writeWAV(url: dir.appendingPathComponent("track-sys.wav"), samples: speechWave)
        let sysTrack = RecordingTrack(id: "sys", label: "System Audio", kind: "system", file: "track-sys.wav", sampleRate: 16_000, channels: 1, startOffsetMs: 0, frames: UInt64(speechWave.count), labelSource: "device")
        try Self.writeSessionJSON(directory: dir, id: sessionId, tracks: [sysTrack])

        let config = LiveDiarizationConfig(sampleRate: 16_000, windowSamples: 2 * 16_000, stepSamples: 1 * 16_000)
        let diarizer = MockDiarizerBackend { samples in
            [LiveDiarizationSpan(startSample: 0, endSample: samples.count, speakerCluster: 0)]
        }
        let coordinator = LiveDiarizationCoordinator(config: config, diarizer: diarizer, uiLanguage: .en)
        let asrModel = "test-asr@parity-v1"

        var liveRecognizeCalls = 0
        let follower = try SessionFollower(
            directory: dir,
            modelIdentity: asrModel,
            youLabel: "You",
            othersLabel: "Others",
            diarizationCoordinator: coordinator,
            makeDetector: { ConstantSpeechDetector() },
            recognize: { _ in
                liveRecognizeCalls += 1
                return WhistleTranscript(text: "Cached live turn", language: "en", words: [
                    .init(word: "Cached", start: 0.0, end: 0.3, probability: 1.0),
                    .init(word: "live", start: 0.3, end: 0.6, probability: 1.0),
                    .init(word: "turn", start: 0.6, end: 0.9, probability: 1.0),
                ])
            }
        )

        // Shed Tier 2 diarization to `.asrOnly` while live ASR stays active.
        follower.setSheddingLevel(.asrOnly)
        while try follower.step() {}
        #expect(liveRecognizeCalls == 1)

        // At Stop: live diarization snapshot was shed -> batch-equivalence gate falls back to offline diarization.
        let snapshots = follower.takeLiveDiarizationSnapshots()
        var offlineDiarCalls = 0
        let finalDiar = try LiveDiarizationBatchEquivalenceGate.resolveFinalSpans(
            snapshot: snapshots["sys"],
            expectedModelIdentity: diarizer.modelIdentity,
            expectedConfig: config,
            groupedPCM: speechWave,
            runOffline: { pcm in
                offlineDiarCalls += 1
                return [LiveDiarizationSpan(startSample: 0, endSample: pcm.count, speakerCluster: 1)]
            }
        )
        #expect(!finalDiar.reusedLive)
        #expect(finalDiar.fallbackReason == .shedDuringRecording)
        #expect(offlineDiarCalls == 1)

        // Meanwhile, `cassini.recognition-cache.v2` retained the live ASR cache entry on disk!
        let persistedCache = SegmentRecognitionCache.Store.load(directory: dir, modelIdentity: asrModel)
        #expect(persistedCache.count == 1)
    }

    // MARK: - Long-Input Retroactive Relabeling (BUG-CLASSES #1, #17)

    @Test func retroactiveSpeakerUpdateOnTenThousandSegmentsPreservesIDsAndBoundedSnapshot() {
        let store = LiveTranscriptStore()
        let folder = "/tmp/long-live-speakers"
        let provisional = LiveSpeakerInfo(id: "live-sys-spk-1", name: "Speaker 1", provenance: .provisional, colourIndex: 0)
        for i in 0..<10_000 {
            let startMs = Int64(i * 4_000)
            store.append(
                LiveTranscriptSegment(key: "k\(i)", trackId: "sys", startMs: startMs, endMs: startMs + 3_000, text: "Turn \(i)", speaker: provisional),
                for: folder
            )
        }
        let beforeIDs = store.snapshot(for: folder, limit: 300).map(\.id)

        let named = LiveSpeakerInfo(id: "live-sys-spk-1", name: "Alex", provenance: .auto, colourIndex: 1, voiceId: "v-alex")
        #expect(store.updateSpeaker(named, for: folder))

        let after = store.snapshot(for: folder, limit: 300)
        #expect(after.count == 300)
        #expect(after.map(\.id) == beforeIDs)
        #expect(store.resolvedSpeaker(for: after[0], in: folder)?.name == "Alex")
        #expect(store.resolvedSpeaker(for: after[299], in: folder)?.isAutoRecognised == true)
    }

    // MARK: - Finding 6: Abrupt CPU Pressure Walks Complete Ladder

    @Test func abruptCPUPressureFromFullWalksCompleteLadderIncludingASROnlyBeforePausing() {
        var gate = LiveTranscriptionGate()
        let full = SystemResourceSample(thermal: .nominal, processorCount: 8, freeCPUs: 5.0, availableMemoryBytes: 4 * Self.gib)
        let busy = SystemResourceSample(thermal: .nominal, processorCount: 8, freeCPUs: 1.0, availableMemoryBytes: 4 * Self.gib)

        #expect(gate.evaluateLevel(full) == .full)
        // Non-emergency CPU pressure must shed strictly through the complete ladder:
        // full -> noVoiceMatch -> asrOnly -> (hysteresis) -> paused, never skipping asrOnly.
        #expect(gate.evaluateLevel(busy) == .noVoiceMatch)
        #expect(gate.evaluateLevel(busy) == .asrOnly)
        #expect(gate.evaluateLevel(busy) == .asrOnly)
        #expect(gate.evaluateLevel(busy) == .paused)
    }

    // MARK: - Finding 5: Shed-and-Recover Exceeding One Full Window

    @Test func diarizationRecoversAfterSustainedSheddingExceedingOneWindowWhilePreservingInterruptionFlag() throws {
        let config = LiveDiarizationConfig(
            sampleRate: 16_000,
            windowSamples: 4 * 16_000,
            stepSamples: 2 * 16_000,
            minCleanSpeechSamplesForVoiceMatch: 2 * 16_000
        )
        let diarizer = MockDiarizerBackend { samples in
            [LiveDiarizationSpan(startSample: 0, endSample: samples.count, speakerCluster: 0)]
        }
        let coordinator = LiveDiarizationCoordinator(config: config, diarizer: diarizer, uiLanguage: .en)

        // Window 1 at `.full` (4 s): processes [0, 4s).
        _ = coordinator.appendSamples([Float](repeating: 0.2, count: 4 * 16_000), for: "sys", sheddingLevel: .full)
        #expect(diarizer.callCount == 1)

        // Sustained shedding at `.asrOnly` for 10 s (> 2 full windows): buffer trims well past nextWindowEndSample.
        _ = coordinator.appendSamples([Float](repeating: 0.2, count: 10 * 16_000), for: "sys", sheddingLevel: .asrOnly)
        #expect(diarizer.callCount == 1)

        // Recover to `.full` and feed 4 s more audio: diarization MUST recover and run on available windows!
        _ = coordinator.appendSamples([Float](repeating: 0.2, count: 4 * 16_000), for: "sys", sheddingLevel: .full)
        #expect(diarizer.callCount >= 2)
        // Post-recovery segment in [14s, 18s) resolves to a diarized speaker.
        #expect(coordinator.speakerForSegment(trackId: "sys", startSample: 14 * 16_000, endSample: 18 * 16_000) != nil)

        // Both shedding and interruption flags are preserved so Stop-time falls back to offline diarization.
        let snap = try #require(coordinator.snapshot(for: "sys"))
        #expect(snap.wasShed == true)
        #expect(snap.wasInterrupted == true)
    }

    // MARK: - Finding 3: Early Short Utterances Receive Retroactive Diarized Speaker Reassignment

    @Test func growingTracksDeliverClosedWordsBeforeAnotherSpeakerCall() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let id = UUID()
        func grow(_ count: Int) throws {
            let tracks = try ["sys", "mic"].enumerated().map { index, name in
                let voiced = min(count, 20_000)
                let wave = [Float](repeating: index == 0 ? 0.25 : -0.5, count: voiced)
                    + [Float](repeating: 0, count: count - voiced)
                let file = "track-\(name).wav"
                try Self.writeWAV(url: dir.appendingPathComponent(file), samples: wave)
                return RecordingTrack(id: name, label: name, kind: index == 0 ? "system" : "microphone",
                                      file: file, sampleRate: 16_000, channels: 1, startOffsetMs: 0,
                                      frames: UInt64(count), labelSource: "device")
            }
            try Self.writeSessionJSON(directory: dir, id: id, tracks: tracks)
        }
        try grow(4_000)
        var now = 0
        var calls: [String] = []
        var speechStarts: [Int] = []
        let diarizer = MockDiarizerBackend { samples in
            calls.append("window")
            now += 350
            return [.init(startSample: 0, endSample: samples.count, speakerCluster: 0)]
        }
        let voices = MockVoiceEmbeddingBackend { _ in
            calls.append("voice")
            now += 200
            return Self.unitVector(axis: 0)
        }
        let coordinator = LiveDiarizationCoordinator(
            config: LiveDiarizationConfig(windowSamples: 16_000, stepSamples: 8_000,
                                          minCleanSpeechSamplesForVoiceMatch: 16_000),
            diarizer: diarizer, voiceBackend: voices, uiLanguage: .en
        )
        let follower = try SessionFollower(
            directory: dir, modelIdentity: "backlog", maxBlockFrames: 40_000,
            diarizationCoordinator: coordinator,
            clock: { Double(now) / 1_000 },
            makeDetector: { ConstantSpeechDetector() },
            recognize: { samples in
                speechStarts.append(now)
                calls.append(samples[0] > 0 ? "sys" : "mic")
                now += 80
                return WhistleTranscript(text: "Hi", language: "en", words: [
                    .init(word: "Hi", start: 0, end: 0.5, probability: 1)
                ])
            }
        )
        while try follower.step() {}
        #expect(calls.isEmpty)
        try grow(36_000)
        for _ in 0..<20 {
            let before = diarizer.callCount + voices.callCount
            if try !follower.step() { break }
            #expect(diarizer.callCount + voices.callCount - before <= 1)
        }
        #expect(Array(calls.prefix(2)) == ["sys", "mic"])
        #expect(speechStarts == [0, 80])
        #expect(follower.speechDiagnostics.worstClosedWait == 0)
        #expect(follower.speechDiagnostics.level == .full)
        #expect(diarizer.callCount > 0)
        #expect(voices.callCount > 0)
        #expect(follower.stats.segmentsRecognized == 2)
    }

    @Test(arguments: [false, true])
    func thermalPauseDuringCatchUpStartsNoFurtherCallsEvenAtStop(resume: Bool) throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = "track-sys.wav"
        let wave = [Float](repeating: 0.3, count: 40_000) + [Float](repeating: 0, count: 16_000)
        try Self.writeWAV(url: dir.appendingPathComponent(file), samples: wave)
        let track = RecordingTrack(id: "sys", label: "System", kind: "system", file: file,
                                   sampleRate: 16_000, channels: 1, startOffsetMs: 0, frames: UInt64(wave.count))
        try Self.writeSessionJSON(directory: dir, id: UUID(), tracks: [track])
        weak var active: SessionFollower?
        let diarizer = MockDiarizerBackend { samples in
            // This callback runs while the coordinator owns its model lock.
            active?.setSheddingLevel(.paused)
            return [.init(startSample: 0, endSample: samples.count, speakerCluster: 0)]
        }
        let voice = MockVoiceEmbeddingBackend { _ in
            Issue.record("pressure arrived during the preceding Sortformer call")
            return Self.unitVector(axis: 0)
        }
        let config = LiveDiarizationConfig(windowSamples: 16_000, stepSamples: 8_000,
                                            minCleanSpeechSamplesForVoiceMatch: 16_000)
        let coordinator = LiveDiarizationCoordinator(config: config, diarizer: diarizer, voiceBackend: voice)
        let follower = try SessionFollower(
            directory: dir, modelIdentity: "thermal", maxBlockFrames: 56_000,
            diarizationCoordinator: coordinator, makeDetector: { ConstantSpeechDetector() },
            recognize: { _ in WhistleTranscript(text: "Hi", language: "en", words: []) }
        )
        active = follower
        #expect(try follower.step())
        #expect(follower.stats.segmentsRecognized == 1)
        #expect(diarizer.callCount == 0)
        #expect(try follower.step())
        #expect(follower.isPaused)
        #expect(try !follower.step())
        if resume {
            follower.setSheddingLevel(.asrOnly)
            #expect(try follower.step()) // deliver the already completed speaker call once
            #expect(try !follower.step())
        }
        follower.cancel()
        let snap = try #require(follower.takeLiveDiarizationSnapshots()["sys"])
        #expect(snap.wasShed)
        #expect(snap.wasInterrupted)
        #expect(diarizer.callCount == 1)
        #expect(voice.callCount == 0)
        #expect(follower.takeVerifiedPrefixes().values.flatMap(\.segments).count == 1)
    }

    @Test(arguments: ["window", "rename", "forget"])
    func resumeAppliesCompletedWorkToTheOriginalLineWithCurrentNames(during: String) async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("sys.wav")
        var wave = [Float](repeating: 0, count: 8_000)
        wave += [Float](repeating: 0.3, count: 16_000)
        wave += [Float](repeating: 0, count: 16_000)
        try Self.writeWAV(url: url, samples: wave)
        let track = RecordingTrack(id: "sys", label: "System", kind: "system", file: "sys.wav",
                                   sampleRate: 16_000, channels: 1, startOffsetMs: 0, frames: UInt64(wave.count))
        try Self.writeSessionJSON(directory: dir, id: UUID(), tracks: [track])
        let voicesDirectory = dir.appendingPathComponent("voices", isDirectory: true)
        try FileManager.default.createDirectory(at: voicesDirectory, withIntermediateDirectories: true)
        let voices = SavedVoicesStore(directory: voicesDirectory)
        let initial = try await voices.snapshot()
        let embedding = Self.unitVector(axis: 0)
        let id = try await voices.enroll(
            name: "Alex", embedding: embedding, seconds: 5, generation: initial.generation,
            clip: VoiceClip(meeting: UUID().uuidString, speaker: "others~1", startMs: 0, endMs: 5000)
        )
        let saved = try await voices.snapshot()
        weak var active: SessionFollower?
        let diarizer = MockDiarizerBackend { samples in
            if during == "window" { active?.pause() }
            return [.init(startSample: 0, endSample: samples.count, speakerCluster: 0)]
        }
        let voice = MockVoiceEmbeddingBackend { _ in
            if during != "window" { active?.pause() }
            return embedding
        }
        let coordinator = LiveDiarizationCoordinator(
            config: LiveDiarizationConfig(windowSamples: 32_000, stepSamples: 16_000,
                                          minCleanSpeechSamplesForVoiceMatch: 16_000),
            diarizer: diarizer, voiceBackend: voice, savedVoices: saved.voices,
            voicesDirectory: voicesDirectory, uiLanguage: .en
        )
        let store = LiveTranscriptStore()
        let key = dir.path
        let follower = try SessionFollower(
            directory: dir, modelIdentity: "paused-speakers", maxBlockFrames: 128_000,
            diarizationCoordinator: coordinator, clock: { 0 },
            makeDetector: { ConstantSpeechDetector() },
            recognize: { _ in WhistleTranscript(text: "Hello", language: "en", words: []) },
            onSegment: { store.append($0, for: key) },
            onSpeakerUpdate: { speaker in
                #expect(speaker.name != "Alex")
                store.updateSpeaker(speaker, for: key)
            },
            onSegmentSpeakerReassignment: { store.reassignSegmentSpeakers($0, for: key) }
        )
        active = follower
        for _ in 0..<6 where !follower.isPaused { _ = try follower.step() }
        try #require(follower.isPaused)
        let first = try #require(store.snapshot(for: key).first)
        #expect(diarizer.callCount == 1)
        if during == "window" {
            #expect(first.speakerId == "others")
        } else {
            #expect(voice.callCount == 1)
            if during == "rename" { try await voices.rename(id, to: "Sam") }
            else { try await voices.forget(id) }
        }

        // Grow past the retained speaker window, with a second closed line.
        wave += [Float](repeating: 0, count: 64_000)
        wave += [Float](repeating: 0.4, count: 16_000)
        wave += [Float](repeating: 0, count: 16_000)
        try Self.writeWAV(url: url, samples: wave)
        #expect(try !follower.step())
        follower.setSheddingLevel(.asrOnly)
        #expect(try follower.step())
        #expect(follower.stats.segmentsRecognized == 1)
        for _ in 0..<8 { if try !follower.step() { break } }
        let lines = store.snapshot(for: key)
        #expect(lines.count == 2)
        let original = try #require(lines.first)
        #expect(original.id == first.id)
        #expect(original.speakerId == "live-sys-spk-1")
        let current = try #require(store.resolvedSpeaker(for: original, in: key))
        if during == "rename" {
            #expect(current.name == "Sam")
            #expect(current.voiceId == id)
        } else {
            #expect(current.provenance == .provisional)
            #expect(current.voiceId == nil)
        }
        #expect(diarizer.callCount == 1)
        #expect(voice.callCount == (during == "window" ? 0 : 1))
    }

    @Test func waitForTheWholeLineBeforeChoosingItsSpeaker() throws {
        var call = 0
        let diarizer = MockDiarizerBackend { _ in
            call += 1
            let change = call == 1 ? 24_000 : 8_000
            return [
                .init(startSample: 0, endSample: change, speakerCluster: 0),
                .init(startSample: change, endSample: 32_000, speakerCluster: 1),
            ]
        }
        let coordinator = LiveDiarizationCoordinator(
            config: LiveDiarizationConfig(windowSamples: 32_000, stepSamples: 16_000), diarizer: diarizer
        )
        coordinator.stageSamples([Float](repeating: 0.2, count: 48_000), for: "sys", resource: .full)
        _ = coordinator.serviceOneCall(for: "sys", level: .full)
        let first = try #require(coordinator.speakerForSegment(trackId: "sys", startSample: 8_000, endSample: 24_000))
        #expect(coordinator.speakerForSegment(trackId: "sys", startSample: 8_000, endSample: 48_000) == nil)
        _ = coordinator.serviceOneCall(for: "sys", level: .full)
        let second = try #require(coordinator.speakerForSegment(trackId: "sys", startSample: 32_000, endSample: 48_000))
        #expect(first.id != second.id)
        #expect(coordinator.speakerForSegment(trackId: "sys", startSample: 8_000, endSample: 48_000) == second)
        #expect(diarizer.callCount == 2)
    }

    // Two windows hold 64,000 samples. One more sample drops the pending window.
    @Test(arguments: [64_000, 64_001])
    func aShortCatchUpKeepsTheStartOfItsFirstLine(count: Int) throws {
        let diarizer = MockDiarizerBackend { samples in
            [LiveDiarizationSpan(startSample: 0, endSample: samples.count, speakerCluster: 0)]
        }
        let coordinator = LiveDiarizationCoordinator(
            config: LiveDiarizationConfig(windowSamples: 32_000, stepSamples: 16_000), diarizer: diarizer
        )
        coordinator.stageSamples([Float](repeating: 0.2, count: count), for: "sys", resource: .full)
        let keptWhole = count == 64_000
        #expect(coordinator.earliestRetainedSample(for: "sys") == (keptWhole ? 0 : 16_001))
        while coordinator.serviceOneCall(for: "sys", level: .full) != nil {}
        let speaker = coordinator.speakerForSegment(trackId: "sys", startSample: 4_000, endSample: 40_000)
        #expect((speaker != nil) == keptWhole)
        let snapshot = try #require(coordinator.snapshot(for: "sys"))
        #expect(snapshot.wasShed != keptWhole)
        #expect(snapshot.wasInterrupted != keptWhole)
    }

    @Test func aDeferredWindowIsUsableUntilItsSamplesAreEvicted() throws {
        let diarizer = MockDiarizerBackend { samples in
            [LiveDiarizationSpan(startSample: 0, endSample: samples.count, speakerCluster: 0)]
        }
        let coordinator = LiveDiarizationCoordinator(
            config: LiveDiarizationConfig(windowSamples: 16_000, stepSamples: 8_000), diarizer: diarizer
        )
        coordinator.stageSamples([Float](repeating: 0.2, count: 24_000), for: "sys", resource: .full)
        #expect(coordinator.serviceOneCall(for: "sys", level: .asrOnly) == nil)
        #expect(diarizer.callCount == 0)
        _ = coordinator.serviceOneCall(for: "sys", level: .full)
        let incomplete = try #require(coordinator.snapshot(for: "sys"))
        #expect(!incomplete.wasShed)
        #expect(incomplete.wasInterrupted)
        _ = coordinator.serviceOneCall(for: "sys", level: .full)
        let complete = try #require(coordinator.snapshot(for: "sys"))
        #expect(!complete.wasShed)
        #expect(!complete.wasInterrupted)
        #expect(diarizer.callCount == 2)
        coordinator.stageSamples([Float](repeating: 0.3, count: 80 * 8_000), for: "sys", resource: .full)
        _ = coordinator.serviceOneCall(for: "sys", level: .full)
        // Skip all expired windows in a single poll and run just one call.
        #expect(diarizer.callCount == 3)
        let interrupted = try #require(coordinator.snapshot(for: "sys"))
        #expect(interrupted.wasShed && interrupted.wasInterrupted)
        // The recovered window begins at 640,000. A line crossing the gap
        // must keep its track label even if the visible tail has a speaker.
        #expect(coordinator.speakerForSegment(trackId: "sys", startSample: 636_000, endSample: 655_000) == nil)
        #expect(coordinator.speakerForSegment(trackId: "sys", startSample: 640_000, endSample: 655_000) != nil)
    }

    @Test func delayedSingleVoiceMatchingUsesABoundedClip() throws {
        let voice = MockVoiceEmbeddingBackend { clip in
            #expect(clip.count == 32_000)
            return Self.unitVector(axis: 1)
        }
        let coordinator = LiveDiarizationCoordinator(
            config: LiveDiarizationConfig(minCleanSpeechSamplesForVoiceMatch: 16_000, maxVoiceClipSamples: 32_000),
            voiceBackend: voice, savedVoices: [Self.savedVoice(id: "v-alex", name: "Alex", axis: 1, slot: 1)]
        )
        let speaker = LiveSpeakerInfo(id: "remote", name: "Others", provenance: .track, colourIndex: 0)
        for _ in 0..<10 {
            _ = coordinator.appendSingleSpeakerVoiceSamples(
                [Float](repeating: 0.3, count: 16_000), for: "remote", speaker: speaker,
                sheddingLevel: .noVoiceMatch
            )
        }
        #expect(voice.callCount == 0)
        let changes = try #require(coordinator.serviceOneCall(for: "remote", level: .full))
        #expect(changes.contains { $0.name == "Alex" })
        #expect(coordinator.serviceOneCall(for: "remote", level: .full) == nil)
        #expect(voice.callCount == 1)
    }

    @Test func earlyShortUtterancesReceiveRetroactiveDiarizedSpeakerReassignmentPreservingSegmentIDs() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("zirmeto-early-relabel-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let sessionId = UUID()
        // Short utterance 1 at 0.5s..1.5s, silence until 2.5s (closes utterance 1 before 4s window!).
        var wave = [Float](repeating: 0.0, count: 8_000)
        wave += [Float](repeating: 0.3, count: 16_000)
        wave += [Float](repeating: 0.0, count: 16_000)

        let wavURL = dir.appendingPathComponent("track-sys.wav")
        try Self.writeWAV(url: wavURL, samples: wave)
        let sysTrack = RecordingTrack(id: "sys", label: "System Audio", kind: "system", file: "track-sys.wav", sampleRate: 16_000, channels: 1, startOffsetMs: 0, frames: UInt64(wave.count), labelSource: "device")
        try Self.writeSessionJSON(directory: dir, id: sessionId, tracks: [sysTrack])

        let alexVec = Self.unitVector(axis: 3)
        let savedVoices = [Self.savedVoice(id: "voice-alex", name: "Alex", axis: 3, slot: 1)]
        let config = LiveDiarizationConfig(
            sampleRate: 16_000,
            windowSamples: 4 * 16_000,
            stepSamples: 2 * 16_000,
            minCleanSpeechSamplesForVoiceMatch: 2 * 16_000
        )
        let diarizer = MockDiarizerBackend { samples in
            [LiveDiarizationSpan(startSample: 0, endSample: samples.count, speakerCluster: 0)]
        }
        let voiceBackend = MockVoiceEmbeddingBackend { _ in alexVec }
        let coordinator = LiveDiarizationCoordinator(
            config: config,
            diarizer: diarizer,
            voiceBackend: voiceBackend,
            savedVoices: savedVoices,
            uiLanguage: .en
        )

        let store = LiveTranscriptStore()
        let folderKey = dir.path
        let follower = try SessionFollower(
            directory: dir,
            modelIdentity: "test-asr@early-v1",
            youLabel: "You",
            othersLabel: "Others",
            diarizationCoordinator: coordinator,
            makeDetector: { ConstantSpeechDetector() },
            recognize: { _ in WhistleTranscript(text: "Short early utterance", language: "en", words: []) },
            onSegment: { seg in store.append(seg, for: folderKey) },
            onSpeakerUpdate: { info in store.updateSpeaker(info, for: folderKey) },
            onSegmentSpeakerReassignment: { assignments in store.reassignSegmentSpeakers(assignments, for: folderKey) }
        )

        // Process the first 2.5s: utterance 1 closes BEFORE the 4s Sortformer window!
        while try follower.step() {}
        let earlySnap = store.snapshot(for: folderKey)
        #expect(earlySnap.count == 1)
        let earlyID = earlySnap[0].id
        #expect(earlySnap[0].speakerId == "others")
        #expect(store.resolvedSpeaker(for: earlySnap[0], in: folderKey)?.name == "Others")

        // Now append audio up to 4.5s so the first 4s Sortformer window + CAM++ fire.
        wave += [Float](repeating: 0.0, count: 32_000)
        try Self.writeWAV(url: wavURL, samples: wave)
        while try follower.step() {}

        let updatedSnap = store.snapshot(for: folderKey)
        #expect(updatedSnap.count == 1)
        // Exact same segment ID preserved, retroactively reassigned from "others" to diarized + CAM++ "Alex"!
        #expect(updatedSnap[0].id == earlyID)
        #expect(updatedSnap[0].speakerId == "live-sys-spk-1")
        let resolved = try #require(store.resolvedSpeaker(for: updatedSnap[0], in: folderKey))
        #expect(resolved.name == "Alex")
        #expect(resolved.provenance == .auto)
    }

    // MARK: - Finding 4: Real Stop-to-Publication Path (Reuse + Offline Fallback + ASR Cache)

    private static func makePCM16Speech(seconds: Double, freqHz: Double?) -> Data {
        let count = Int((seconds * 16_000.0).rounded())
        var data = Data(count: count * 2)
        data.withUnsafeMutableBytes { raw in
            let out = raw.bindMemory(to: Int16.self)
            for i in 0..<count {
                if let freqHz {
                    let v = sin(2.0 * .pi * freqHz * Double(i) / 16_000.0) * 0.35
                    out[i] = Int16(max(-32767, min(32767, Int((v * 32767.0).rounded()))))
                } else {
                    out[i] = 0
                }
            }
        }
        return data
    }

    @Test func stopToPublicationMatchesOfflineOutputAcrossMultipleWindowsWhileRetainingASRCache() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("zirmeto-stop-offline-eq-\(UUID().uuidString)", isDirectory: true)
        let liveParent = root.appendingPathComponent("live-then-stop", isDirectory: true)
        let coldParent = root.appendingPathComponent("cold-offline", isDirectory: true)
        try FileManager.default.createDirectory(at: liveParent, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: coldParent, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        // 13 s audio spanning multiple rolling windows (6 s window, 3 s step + trailing flush).
        // First half is 200 Hz (Alex, 5 s clean speech >= D25 4 s after edge trims),
        // second half is 1200 Hz (unnamed speaker, 5 s clean speech).
        let audio = Self.makePCM16Speech(seconds: 0.5, freqHz: nil)
            + Self.makePCM16Speech(seconds: 5.0, freqHz: 200)
            + Self.makePCM16Speech(seconds: 1.0, freqHz: nil)
            + Self.makePCM16Speech(seconds: 5.0, freqHz: 1200)
            + Self.makePCM16Speech(seconds: 1.5, freqHz: nil)

        func appendChunked(_ session: RecordingSession, _ data: Data) throws {
            let maxBytes = 128 * 1024
            var off = 0
            var ms = 0.0
            while off < data.count {
                let end = min(data.count, off + maxBytes)
                try session.appendNative(id: "sys", pcm: data.subdata(in: off..<end), offsetMs: ms)
                ms += Double((end - off) / 2) / 16.0
                off = end
            }
        }

        let liveSession = try RecordingSession(parent: liveParent, title: "Mixed Call", source: "macos")
        try liveSession.addTrack(id: "sys", label: "System Audio", kind: "system", sampleRate: 16_000, channels: 1)
        try appendChunked(liveSession, audio)
        try liveSession.finish()
        let liveDir = liveSession.directory

        let coldSession = try RecordingSession(parent: coldParent, title: "Mixed Call", source: "macos")
        try coldSession.addTrack(id: "sys", label: "System Audio", kind: "system", sampleRate: 16_000, channels: 1)
        try appendChunked(coldSession, audio)
        try coldSession.finish()
        let coldDir = coldSession.directory

        let alexVec = Self.unitVector(axis: 7)
        let savedVoices = [Self.savedVoice(id: "voice-alex", name: "Alex", axis: 7, slot: 0)]
        let config = LiveDiarizationConfig(
            sampleRate: 16_000,
            windowSamples: 6 * 16_000,
            stepSamples: 3 * 16_000,
            minCleanSpeechSamplesForVoiceMatch: 4 * 16_000
        )

        // Midpoint diarizer: rolling windows diverge (3 live clusters) while offline produces exact 2 clusters.
        let makeDiarizer: () -> MockDiarizerBackend = {
            MockDiarizerBackend(modelIdentity: NemotronDiarizationPin.modelIdentity, handler: { samples in
                let mid = samples.count / 2
                return [
                    LiveDiarizationSpan(startSample: 0, endSample: mid, speakerCluster: 0),
                    LiveDiarizationSpan(startSample: mid, endSample: samples.count, speakerCluster: 1),
                ]
            }, bufferHandler: { buffer in
                let mid = buffer.count / 2
                return [
                    LiveDiarizationSpan(startSample: 0, endSample: mid, speakerCluster: 0),
                    LiveDiarizationSpan(startSample: mid, endSample: buffer.count, speakerCluster: 1),
                ]
            })
        }
        // Deterministic frequency-based embedding: 200 Hz -> Alex, 1200 Hz -> unknown voice.
        let makeVoiceBackend: () -> MockVoiceEmbeddingBackend = {
            MockVoiceEmbeddingBackend { samples in
                var zeroCrossings = 0
                for i in 1..<samples.count where (samples[i - 1] < 0 && samples[i] >= 0) {
                    zeroCrossings += 1
                }
                let estFreq = Double(zeroCrossings) * 16_000.0 / Double(max(1, samples.count))
                return estFreq < 400.0 ? alexVec : Self.unitVector(axis: 99)
            }
        }

        let liveDiarizer = makeDiarizer()
        let liveVoiceBackend = makeVoiceBackend()
        let coordinator = LiveDiarizationCoordinator(
            config: config,
            diarizer: liveDiarizer,
            voiceBackend: liveVoiceBackend,
            savedVoices: savedVoices,
            uiLanguage: .en
        )

        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func increment() { lock.lock(); value += 1; lock.unlock() }
            var count: Int { lock.lock(); defer { lock.unlock() }; return value }
        }
        let liveAsrCalls = Counter()
        let asrModel = "test-asr@stop-offline-eq-v1"
        let recognize: @Sendable ([Float]) -> WhistleTranscript = { samples in
            liveAsrCalls.increment()
            let dur = Double(samples.count) / 16_000.0
            return WhistleTranscript(
                text: "Hello world",
                language: "en",
                words: [
                    .init(word: "Hello", start: 0.1, end: min(0.4, dur * 0.4), probability: 0.99),
                    .init(word: "world", start: min(0.5, dur * 0.5), end: min(dur, max(0.6, dur * 0.85)), probability: 0.99),
                ]
            )
        }

        let follower = try SessionFollower(
            directory: liveDir,
            modelIdentity: asrModel,
            youLabel: "You",
            othersLabel: "Others",
            diarizationCoordinator: coordinator,
            makeDetector: { ConstantSpeechDetector() },
            recognize: recognize
        )
        while try follower.step() {}
        let asrCallsBeforeStop = liveAsrCalls.count
        #expect(asrCallsBeforeStop >= 1)

        follower.cancel()
        // Rolling live snapshot marks isBatchEquivalent == false so Stop still runs offline
        // diarization to guarantee exact batch parity.
        let snapshots = follower.takeLiveDiarizationSnapshots()
        let liveSnap = try #require(snapshots["sys"])
        #expect(liveSnap.wasShed)
        #expect(liveSnap.wasInterrupted)
        #expect(!liveSnap.isBatchEquivalent)
        let liveClusters = Set(liveSnap.spans.map(\.speakerCluster))
        #expect(liveClusters.count >= 2)

        let prefixes = follower.takeVerifiedPrefixes()
        let diarizeCallsBeforeStop = liveDiarizer.callCount

        // 1. Run Stop-to-publication with live snapshots + verified prefixes.
        try MeetingTranscriber.run(
            directory: liveDir,
            detector: ConstantSpeechDetector(),
            model: asrModel,
            modelIdentity: asrModel,
            initialETA: 0.2,
            me: "Me",
            others: "The others",
            uiLanguage: .en,
            precomputedPrefixes: prefixes,
            diarization: MeetingTranscriber.FinalDiarizationContext(
                diarizer: liveDiarizer,
                config: config,
                voiceBackend: liveVoiceBackend,
                savedVoices: savedVoices,
                liveSnapshots: snapshots
            ),
            recognize: recognize
        )

        // Live rolling state was NOT reused: offline diarizer ran once via zero-copy buffer,
        // while the live ASR cache was retained (0 extra ASR calls)!
        #expect(liveDiarizer.callCount == diarizeCallsBeforeStop + 1)
        #expect(liveDiarizer.bufferCallCount == 1)
        #expect(liveAsrCalls.count == asrCallsBeforeStop)

        // 2. Run cold offline MeetingTranscriber on the identical audio without live snapshots.
        let coldDiarizer = makeDiarizer()
        let coldVoiceBackend = makeVoiceBackend()
        try MeetingTranscriber.run(
            directory: coldDir,
            detector: ConstantSpeechDetector(),
            model: asrModel,
            modelIdentity: asrModel,
            initialETA: 0.2,
            me: "Me",
            others: "The others",
            uiLanguage: .en,
            precomputedPrefixes: [:],
            diarization: MeetingTranscriber.FinalDiarizationContext(
                diarizer: coldDiarizer,
                config: config,
                voiceBackend: coldVoiceBackend,
                savedVoices: savedVoices,
                liveSnapshots: [:]
            ),
            recognize: { samples in
                let dur = Double(samples.count) / 16_000.0
                return WhistleTranscript(
                    text: "Hello world",
                    language: "en",
                    words: [
                        .init(word: "Hello", start: 0.1, end: min(0.4, dur * 0.4), probability: 0.99),
                        .init(word: "world", start: min(0.5, dur * 0.5), end: min(dur, max(0.6, dur * 0.85)), probability: 0.99),
                    ]
                )
            }
        )

        // 3. Compare published transcript.json items (spans, timestamps, text, speaker IDs) bit-for-bit!
        let liveTranscriptData = try Data(contentsOf: liveDir.appendingPathComponent("transcript.json"))
        let coldTranscriptData = try Data(contentsOf: coldDir.appendingPathComponent("transcript.json"))
        #expect(liveTranscriptData == coldTranscriptData)

        let transcriptJSON = try #require(JSONSerialization.jsonObject(with: liveTranscriptData) as? [String: Any])
        let items = try #require(transcriptJSON["items"] as? [[String: Any]])
        #expect(!items.isEmpty)
        let speakersInTranscript = Set(items.compactMap { $0["speaker"] as? String })
        #expect(speakersInTranscript == Set(["others~1", "others~2"]))

        // Canonical D24 `speaker-turns.json` is persisted for both live-assisted and cold runs.
        let liveTurnsDoc = try #require(D24Diarization.SpeakerTurnsDocument.load(from: liveDir))
        let coldTurnsDoc = try #require(D24Diarization.SpeakerTurnsDocument.load(from: coldDir))
        #expect(liveTurnsDoc == coldTurnsDoc)
        #expect(liveTurnsDoc.groups.map(\.id) == ["others"])
        #expect(!liveTurnsDoc.groups[0].turns.isEmpty)

        // 4. Compare published meeting.json speakers (IDs, names, provenances) & speakerSeparation!
        let liveMeta = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: liveDir.appendingPathComponent("meeting.json"))) as? [String: Any])
        let coldMeta = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: coldDir.appendingPathComponent("meeting.json"))) as? [String: Any])
        let liveSpeakers = try #require(liveMeta["speakers"] as? [[String: Any]])
        let coldSpeakers = try #require(coldMeta["speakers"] as? [[String: Any]])
        let liveSpeakersData = try JSONSerialization.data(withJSONObject: liveSpeakers, options: [.sortedKeys])
        let coldSpeakersData = try JSONSerialization.data(withJSONObject: coldSpeakers, options: [.sortedKeys])
        #expect(liveSpeakersData == coldSpeakersData)

        let alexEntry = try #require(liveSpeakers.first { ($0["name"] as? String) == "Alex" })
        #expect(alexEntry["id"] as? String == "others~1")
        #expect(alexEntry["provenance"] as? String == "recognised")

        let details = try #require(liveMeta["recordingDetails"] as? [String: Any])
        let writing = try #require(details["writingDown"] as? [String: Any])
        let sep = try #require(writing["speakerSeparation"] as? [String: Any])
        #expect(sep["status"] as? String == "completed")
        #expect(sep["reused"] as? Bool == false)
        #expect(sep["modelId"] as? String == NemotronDiarizationPin.id)
        #expect(sep["modelRevision"] as? String == NemotronDiarizationPin.sourceSHA256)
        #expect(sep["speakersFound"] as? Int == 2)
    }

    // MARK: - Bounded Memory Finalization on Long Recordings (BUG-CLASSES #1, #17)

    private static func isReadOnlyMappedRegion(_ pointer: UnsafeRawPointer) -> Bool {
        var address = vm_address_t(UInt(bitPattern: pointer))
        var size: vm_size_t = 0
        var info = vm_region_basic_info_data_64_t()
        var infoCount = mach_msg_type_number_t(MemoryLayout<vm_region_basic_info_data_64_t>.size / MemoryLayout<natural_t>.size)
        var objectName: mach_port_t = 0
        let kr = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(infoCount)) {
                vm_region_64(mach_task_self_, &address, &size, VM_REGION_BASIC_INFO_64, $0, &infoCount, &objectName)
            }
        }
        guard kr == KERN_SUCCESS else { return false }
        return (info.protection & VM_PROT_READ) != 0 && (info.protection & VM_PROT_WRITE) == 0
    }

    @Test func finalizationUsesFileBackedPCMStreamingHashAndBoundedVoiceClipsOnLongRecording() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("zirmeto-long-final-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        // 16-minute 16 kHz mono WAV (~30.7 MiB on disk -> ~61.4 MiB mono.f32 file).
        // Loading fullPCM + hashing copy would require >= 122.8 MiB of anonymous heap RAM.
        let totalMinutes = 16
        let totalSamples = totalMinutes * 60 * 16_000
        let session = try RecordingSession(parent: root, title: "Long Recording", source: "macos")
        try session.addTrack(id: "sys", label: "System Audio", kind: "system", sampleRate: 16_000, channels: 1)

        // Write in <= 128 KiB chunks (4 s PCM16 each) with a 10 s speech burst at the start and end
        // so D25 VoiceSelection.windows legitimately selects bounded clips (> 4 s, capped at maxClipSamples).
        let tenSecondTone = Self.makePCM16Speech(seconds: 10.0, freqHz: 440)
        let fourSecondsSilence = Data(count: 4 * 16_000 * 2) // 128 KiB <= 256 KiB appendNative limit
        func appendChunked(_ data: Data, startingAtMs: Double) throws {
            let maxBytes = 128 * 1024
            var offset = 0
            var ms = startingAtMs
            while offset < data.count {
                let end = min(data.count, offset + maxBytes)
                try session.appendNative(id: "sys", pcm: data.subdata(in: offset..<end), offsetMs: ms)
                ms += Double((end - offset) / 2) / 16.0
                offset = end
            }
        }
        try appendChunked(Self.makePCM16Speech(seconds: 0.5, freqHz: nil), startingAtMs: 0)
        try appendChunked(tenSecondTone, startingAtMs: 500)
        try appendChunked(Self.makePCM16Speech(seconds: 49.5, freqHz: nil), startingAtMs: 10_500)
        for minute in 1..<(totalMinutes - 1) {
            for block in 0..<15 {
                try session.appendNative(id: "sys", pcm: fourSecondsSilence, offsetMs: Double(minute * 60_000 + block * 4_000))
            }
        }
        try appendChunked(Self.makePCM16Speech(seconds: 48.0, freqHz: nil), startingAtMs: Double((totalMinutes - 1) * 60_000))
        try appendChunked(tenSecondTone, startingAtMs: Double((totalMinutes - 1) * 60_000 + 48_000))
        try appendChunked(Self.makePCM16Speech(seconds: 2.0, freqHz: nil), startingAtMs: Double((totalMinutes - 1) * 60_000 + 58_000))
        try session.finish()
        let meetingDir = session.directory

        // Verify streaming pcmSha256() works cleanly on the 61.4 MiB mono.f32 file and that
        // unbounded full-track reads via readSamples(in:) are rejected by construction.
        let wavURL = try #require(
            FileManager.default.contentsOfDirectory(at: meetingDir, includingPropertiesForKeys: nil)
                .first { $0.pathExtension == "wav" }
        )
        let segmented = try SegmentedAudio(url: wavURL)
        #expect(segmented.sampleCount == totalSamples)
        let fileHash = try segmented.pcmSha256()
        #expect(fileHash.count == 64)
        #expect(throws: TranscriptionFailure.self) {
            _ = try segmented.readSamples(in: 0..<totalSamples)
        }

        // Verify streaming pcmSha256() matches canonical in-memory SHA-256 across multiple 256 KiB chunks.
        let multiChunkSamples = (0..<140_000).map { Float(sin(Double($0) * 0.01)) * 0.25 }
        let multiChunkWAV = root.appendingPathComponent("multi-chunk.wav")
        try Self.writeWAV(url: multiChunkWAV, samples: multiChunkSamples)
        let multiChunkSeg = try SegmentedAudio(url: multiChunkWAV)
        let quantizedSamples = try multiChunkSeg.readSamples(in: 0..<multiChunkSeg.sampleCount)
        #expect(try multiChunkSeg.pcmSha256() == LiveDiarizationSnapshot.pcmSha256(quantizedSamples))

        let maxClipSamples = 8 * 16_000 // 8 s cap
        let config = LiveDiarizationConfig(
            sampleRate: 16_000,
            windowSamples: 28 * 16_000,
            stepSamples: 14 * 16_000,
            minCleanSpeechSamplesForVoiceMatch: 16_000,
            maxVoiceClipSamples: maxClipSamples
        )
        let diarizer = MockDiarizerBackend(
            modelIdentity: NemotronDiarizationPin.modelIdentity,
            handler: { _ in
                Issue.record("Offline finalization must use zero-copy UnsafeBufferPointer<Float>, not [Float]")
                return []
            },
            bufferHandler: { buffer in
                #expect(buffer.count == totalSamples)
                if let base = buffer.baseAddress {
                    // Proves the 61.4 MiB buffer is a read-only file-backed mmap, not a writable heap [Float].
                    #expect(Self.isReadOnlyMappedRegion(UnsafeRawPointer(base)))
                }
                // Emit 2 speakers across the entire 16-minute track (each > maxClipSamples).
                let mid = buffer.count / 2
                return [
                    LiveDiarizationSpan(startSample: 0, endSample: mid, speakerCluster: 0),
                    LiveDiarizationSpan(startSample: mid, endSample: buffer.count, speakerCluster: 1),
                ]
            }
        )
        final class ClipRecorder: @unchecked Sendable {
            private let lock = NSLock()
            private var sizes: [Int] = []
            func record(_ count: Int) { lock.lock(); sizes.append(count); lock.unlock() }
            var recorded: [Int] { lock.lock(); defer { lock.unlock() }; return sizes }
        }
        let clipRecorder = ClipRecorder()
        let voiceBackend = MockVoiceEmbeddingBackend { clip in
            clipRecorder.record(clip.count)
            return Self.unitVector(axis: 5)
        }
        let savedVoices = [Self.savedVoice(id: "v-bounded", name: "Sam", axis: 5, slot: 0)]

        try MeetingTranscriber.run(
            directory: meetingDir,
            detector: ConstantSpeechDetector(),
            model: "test-asr@long-v1",
            modelIdentity: "test-asr@long-v1",
            initialETA: 0.2,
            me: "Me",
            others: "The others",
            uiLanguage: .en,
            diarization: MeetingTranscriber.FinalDiarizationContext(
                diarizer: diarizer,
                config: config,
                voiceBackend: voiceBackend,
                savedVoices: savedVoices,
                liveSnapshots: [:]
            ),
            recognize: { samples in
                let dur = max(0.5, Double(samples.count) / 16_000.0)
                return WhistleTranscript(
                    text: "Spoken phrase",
                    language: "en",
                    words: [.init(word: "Spoken", start: 0.0, end: dur, probability: 0.99)]
                )
            }
        )

        // Zero-copy mmap path was invoked; [Float] path was never called.
        #expect(diarizer.bufferCallCount == 1)
        #expect(diarizer.arrayCallCount == 0)
        // Every voice clip read from disk was strictly bounded to maxVoiceClipSamples.
        #expect(clipRecorder.recorded.count == 2)
        for clipSize in clipRecorder.recorded {
            #expect(clipSize <= maxClipSamples)
            #expect(clipSize >= config.minCleanSpeechSamplesForVoiceMatch)
        }

        // Verify 11-hour scale (633.6M samples, 10,000 spans) O(log S) span index lookup.
        let elevenHoursSamples = 11 * 3600 * 16_000
        let spanCount = 10_000
        let step = elevenHoursSamples / spanCount
        var spans: [LiveDiarizationSpan] = []
        spans.reserveCapacity(spanCount)
        for i in 0..<spanCount {
            let s = i * step
            spans.append(LiveDiarizationSpan(startSample: s, endSample: s + step - 1_600, speakerCluster: Int32(i % 4)))
        }
        let spanIndex = MeetingTranscriber.DiarizationSpanIndex(sortedSpans: spans)
        let clusterMap: [Int32: String] = [0: "s0", 1: "s1", 2: "s2", 3: "s3"]
        for i in stride(from: 0, to: spanCount, by: 5) {
            let mid = i * step + 8_000
            let resolved = spanIndex.resolveSpeakerID(range: mid..<(mid + 1_600), clusterMap: clusterMap, fallback: "others")
            #expect(resolved == "s\(i % 4)")
        }
    }

    @Test func stopToPublicationFallsBackToOfflineDiarizationAfterSheddingWhileRetainingASRCache() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("zirmeto-stop-fallback-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let session = try RecordingSession(parent: root, title: "Shed Mixed Call", source: "macos")
        try session.addTrack(id: "sys", label: "System Audio", kind: "system", sampleRate: 16_000, channels: 1)
        let audio = Self.makePCM16Speech(seconds: 0.5, freqHz: nil)
            + Self.makePCM16Speech(seconds: 2.0, freqHz: 440)
            + Self.makePCM16Speech(seconds: 1.0, freqHz: nil)
        try session.appendNative(id: "sys", pcm: audio, offsetMs: 0)
        try session.finish()
        let meetingDir = session.directory

        let config = LiveDiarizationConfig(sampleRate: 16_000, windowSamples: 2 * 16_000, stepSamples: 1 * 16_000)
        let diarizer = MockDiarizerBackend(modelIdentity: NemotronDiarizationPin.modelIdentity) { samples in
            [LiveDiarizationSpan(startSample: 0, endSample: samples.count, speakerCluster: 0)]
        }
        let coordinator = LiveDiarizationCoordinator(config: config, diarizer: diarizer, uiLanguage: .en)
        let asrModel = "test-asr@stop-fallback-v1"

        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func increment() { lock.lock(); value += 1; lock.unlock() }
            var count: Int { lock.lock(); defer { lock.unlock() }; return value }
        }
        let asrCalls = Counter()
        let recognize: @Sendable ([Float]) -> WhistleTranscript = { samples in
            asrCalls.increment()
            let dur = Double(samples.count) / 16_000.0
            return WhistleTranscript(
                text: "Fallback test",
                language: "en",
                words: [.init(word: "Fallback", start: 0.1, end: min(0.5, dur * 0.5), probability: 0.99)]
            )
        }

        let follower = try SessionFollower(
            directory: meetingDir,
            modelIdentity: asrModel,
            youLabel: "You",
            othersLabel: "Others",
            diarizationCoordinator: coordinator,
            makeDetector: { ConstantSpeechDetector() },
            recognize: recognize
        )
        follower.setSheddingLevel(.asrOnly)
        while try follower.step() {}
        let liveASRCalls = asrCalls.count
        #expect(liveASRCalls == 1)
        #expect(diarizer.callCount == 0)

        let snapshots = follower.takeLiveDiarizationSnapshots()
        let prefixes = follower.takeVerifiedPrefixes()

        try MeetingTranscriber.run(
            directory: meetingDir,
            detector: ConstantSpeechDetector(),
            model: asrModel,
            modelIdentity: asrModel,
            initialETA: 0.2,
            me: "Me",
            others: "The others",
            uiLanguage: .en,
            precomputedPrefixes: prefixes,
            diarization: MeetingTranscriber.FinalDiarizationContext(
                diarizer: diarizer,
                config: config,
                liveSnapshots: snapshots
            ),
            recognize: recognize
        )

        // Offline diarization ran once on fallback, while ASR cache was retained (0 extra ASR calls)!
        #expect(diarizer.callCount == 1)
        #expect(asrCalls.count == liveASRCalls)

        let metaData = try Data(contentsOf: meetingDir.appendingPathComponent("meeting.json"))
        let metaJSON = try #require(JSONSerialization.jsonObject(with: metaData) as? [String: Any])
        let details = try #require(metaJSON["recordingDetails"] as? [String: Any])
        let writing = try #require(details["writingDown"] as? [String: Any])
        let sep = try #require(writing["speakerSeparation"] as? [String: Any])
        #expect(sep["status"] as? String == "completed")
        #expect(sep["reused"] as? Bool == false)
    }

    // MARK: - Finding 1 & Finding 2: Verified Model Install/Lease + All Three ASR Worker Paths

    @Test func nemotronDiarizationManifestPlanLeaseAndFollowerStartupAcrossAllASRPaths() throws {
        // 1. Verify bundled voice-model-manifest.json resolves ModelPin.nemotronDiarization cleanly.
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let manifestURL = repoRoot.appendingPathComponent("Zirmeto/Resources/UX/voice-model-manifest.json")
        let manifestData = try Data(contentsOf: manifestURL)
        let plan = try ModelManifest.plan(manifestData, pin: .nemotronDiarization)
        #expect(plan.files.count == 1)
        #expect(plan.files[0].path == NemotronDiarizationPin.fileName)
        #expect(plan.files[0].rawBytes == NemotronDiarizationPin.fileBytes)
        #expect(plan.files[0].rawSHA256 == NemotronDiarizationPin.fileSHA256)

        // 2. Verify NemotronDiarizationModelLease hard-links the installed file and survives removal.
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("zirmeto-diar-lease-\(UUID().uuidString)", isDirectory: true)
        let installDir = root.appendingPathComponent("models/\(ModelPin.nemotronDiarization.id)/\(ModelPin.nemotronDiarization.sourceSHA256)", isDirectory: true)
        let jobsDir = root.appendingPathComponent("speech-jobs", isDirectory: true)
        try FileManager.default.createDirectory(at: installDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: jobsDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let payload = Data("verified-nemotron-fixture-weights".utf8)
        let installedFile = installDir.appendingPathComponent(NemotronDiarizationPin.fileName)
        try payload.write(to: installedFile, options: .atomic)

        let lease = try NemotronDiarizationModelLease(
            model: installDir,
            temporaryRoot: jobsDir,
            fileName: NemotronDiarizationPin.fileName,
            expectedBytes: UInt64(payload.count)
        )
        // Simulate user clicking Remove while follower is active: leased hard-link must survive!
        try FileManager.default.removeItem(at: installDir)
        let leasedFile = lease.directory.appendingPathComponent(NemotronDiarizationPin.fileName)
        #expect(try Data(contentsOf: leasedFile) == payload)

        // 3. Start SessionFollower using WorkerDiarizationSupport across all three ASR engine paths
        //    (Whistle, Parakeet, Cohere Nano) independently of ASR selection.
        let engineIdentities = [
            WhistleAssets.modelIdentity,
            ParakeetPin.transcriptModel,
            "cohere-transcribe-2-nano-q4km-v1@test",
        ]
        for (idx, asrIdentity) in engineIdentities.enumerated() {
            let meetingParent = root.appendingPathComponent("engine-\(idx)", isDirectory: true)
            try FileManager.default.createDirectory(at: meetingParent, withIntermediateDirectories: true)
            let session = try RecordingSession(parent: meetingParent, title: "Engine \(idx)", source: "macos")
            try session.addTrack(id: "sys", label: "System Audio", kind: "system", sampleRate: 16_000, channels: 1)
            let audio = Self.makePCM16Speech(seconds: 0.5, freqHz: nil)
                + Self.makePCM16Speech(seconds: 2.0, freqHz: 440)
                + Self.makePCM16Speech(seconds: 1.0, freqHz: nil)
            try session.appendNative(id: "sys", pcm: audio, offsetMs: 0)
            try session.finish()

            let config = LiveDiarizationConfig(sampleRate: 16_000, windowSamples: 2 * 16_000, stepSamples: 1 * 16_000)
            let diarizer = MockDiarizerBackend(modelIdentity: NemotronDiarizationPin.modelIdentity) { samples in
                [LiveDiarizationSpan(startSample: 0, endSample: samples.count, speakerCluster: 0)]
            }
            let loaded = WorkerDiarizationSupport.Loaded(diarizer: diarizer, voiceBackend: nil, savedVoices: [], config: config)
            let coordinator = loaded.makeCoordinator(uiLanguage: .en)
            let store = LiveTranscriptStore()
            let folderKey = session.directory.path

            let follower = try SessionFollower(
                directory: session.directory,
                modelIdentity: asrIdentity,
                youLabel: "You",
                othersLabel: "Others",
                diarizationCoordinator: coordinator,
                makeDetector: { ConstantSpeechDetector() },
                recognize: { _ in WhistleTranscript(text: "Hello from \(idx)", language: "en", words: [.init(word: "Hello", start: 0.1, end: 0.4, probability: 0.99)]) },
                onSegment: { seg in store.append(seg, for: folderKey) },
                onSpeakerUpdate: { info in store.updateSpeaker(info, for: folderKey) },
                onSegmentSpeakerReassignment: { assignments in store.reassignSegmentSpeakers(assignments, for: folderKey) }
            )
            while try follower.step() {}
            let snapshots = follower.takeLiveDiarizationSnapshots()
            #expect(snapshots["sys"] != nil)
            #expect(diarizer.callCount >= 1)
            let snap = store.snapshot(for: folderKey)
            #expect(snap.count == 1)
            #expect(snap[0].speakerId == "live-sys-spk-1")
        }
    }

    // MARK: - Finding 4: D121 Session-Wide Remote-Group Eligibility & Mid-Recording Changes

    @Test func liveEligibilityMatchesD121AcrossMultipleRemoteGroupsSilentTracksAndSourceTrackId() {
        let mic = RecordingTrack(id: "mic", label: "Mic", kind: "microphone", file: "track-mic.wav", sampleRate: 16_000, channels: 1, startOffsetMs: 0, frames: 16_000, labelSource: "device")
        let remoteA = RecordingTrack(id: "r1", label: "Remote 1", kind: "remote", file: "track-r1.wav", sampleRate: 16_000, channels: 1, startOffsetMs: 0, frames: 16_000, labelSource: "browser", sourceTrackId: "wire-1")
        let remoteB = RecordingTrack(id: "r2", label: "Remote 2", kind: "remote", file: "track-r2.wav", sampleRate: 16_000, channels: 1, startOffsetMs: 0, frames: 0, labelSource: "browser", sourceTrackId: "wire-2")
        let remoteASpan2 = RecordingTrack(id: "r1b", label: "Remote 1", kind: "remote", file: "track-r1b.wav", sampleRate: 16_000, channels: 1, startOffsetMs: 5_000, frames: 16_000, labelSource: "browser", sourceTrackId: "wire-1")
        let remoteASpan2Named = RecordingTrack(id: "r1b", label: "Alice", kind: "remote", file: "track-r1b.wav", sampleRate: 16_000, channels: 1, startOffsetMs: 5_000, frames: 16_000, labelSource: "dom", sourceTrackId: "wire-1")
        let system = RecordingTrack(id: "sys", label: "System", kind: "system", file: "track-sys.wav", sampleRate: 16_000, channels: 1, startOffsetMs: 0, frames: 16_000, labelSource: "device")

        // 1. Multiple unnamed remote groups (even when one is silent / 0 frames) -> BOTH ineligible (D121);
        //    system track remains eligible.
        let multiRemote = RecordingManifest(
            version: 1, id: UUID(), createdAt: Date(), title: "SFU", source: "chromium", state: "recording", problem: nil,
            tracks: [mic, remoteA, remoteB, system]
        )
        #expect(!LiveSpeakerTrackResolver.isMixedAudioTrack(mic, in: multiRemote))
        #expect(!LiveSpeakerTrackResolver.isMixedAudioTrack(remoteA, in: multiRemote))
        #expect(!LiveSpeakerTrackResolver.isMixedAudioTrack(remoteB, in: multiRemote))
        #expect(LiveSpeakerTrackResolver.isMixedAudioTrack(system, in: multiRemote))

        // 2. Two spans sharing the same `sourceTrackId` form ONE remote group -> eligible while unnamed.
        let singleGrouped = RecordingManifest(
            version: 1, id: UUID(), createdAt: Date(), title: "Single Remote", source: "chromium", state: "recording", problem: nil,
            tracks: [mic, remoteA, remoteASpan2]
        )
        #expect(LiveSpeakerTrackResolver.isMixedAudioTrack(remoteA, in: singleGrouped))
        #expect(LiveSpeakerTrackResolver.isMixedAudioTrack(remoteASpan2, in: singleGrouped))

        // 3. Once any span in that `sourceTrackId` group has a DOM name, the whole group becomes ineligible.
        let namedGrouped = RecordingManifest(
            version: 1, id: UUID(), createdAt: Date(), title: "Named Remote", source: "chromium", state: "recording", problem: nil,
            tracks: [mic, remoteA, remoteASpan2Named]
        )
        #expect(!LiveSpeakerTrackResolver.isMixedAudioTrack(remoteA, in: namedGrouped))
        #expect(!LiveSpeakerTrackResolver.isMixedAudioTrack(remoteASpan2Named, in: namedGrouped))
    }

    @Test func midRecordingSecondRemoteTrackInvalidatesLiveDiarizationAndReassignsSegments() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("zirmeto-d121-live-change-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let sessionId = UUID()
        let speechWave = [Float](repeating: 0.0, count: 16_000)
            + [Float](repeating: 0.35, count: 16_000)
            + [Float](repeating: 0.0, count: 16_000)
        try Self.writeWAV(url: dir.appendingPathComponent("track-mic.wav"), samples: [Float](repeating: 0.0, count: 16_000))
        try Self.writeWAV(url: dir.appendingPathComponent("track-r1.wav"), samples: speechWave)

        let mic = RecordingTrack(id: "mic", label: "Mic", kind: "microphone", file: "track-mic.wav", sampleRate: 16_000, channels: 1, startOffsetMs: 0, frames: 16_000, labelSource: "device")
        let remote1 = RecordingTrack(id: "r1", label: "Remote 1", kind: "remote", file: "track-r1.wav", sampleRate: 16_000, channels: 1, startOffsetMs: 0, frames: UInt64(speechWave.count), labelSource: "browser", sourceTrackId: "wire-1")
        try Self.writeSessionJSON(directory: dir, id: sessionId, tracks: [mic, remote1])

        let diarizer = MockDiarizerBackend { samples in
            [LiveDiarizationSpan(startSample: 0, endSample: samples.count, speakerCluster: 0)]
        }
        let coordinator = LiveDiarizationCoordinator(
            config: LiveDiarizationConfig(sampleRate: 16_000, windowSamples: 2 * 16_000, stepSamples: 1 * 16_000),
            diarizer: diarizer,
            uiLanguage: .en
        )
        let store = LiveTranscriptStore()
        let folderKey = dir.path
        let follower = try SessionFollower(
            directory: dir,
            modelIdentity: "test-asr@d121",
            youLabel: "You",
            othersLabel: "Others",
            diarizationCoordinator: coordinator,
            makeDetector: { ConstantSpeechDetector() },
            recognize: { _ in WhistleTranscript(text: "Hello from remote", language: "en", words: []) },
            onSegment: { seg in store.append(seg, for: folderKey) },
            onSpeakerUpdate: { info in store.updateSpeaker(info, for: folderKey) },
            onSegmentSpeakerReassignment: { assignments in store.reassignSegmentSpeakers(assignments, for: folderKey) }
        )

        // Initially lone unnamed remote track -> eligible -> diarizer runs and emits provisional cluster.
        while try follower.step() {}
        let initialSnap = store.snapshot(for: folderKey)
        let remoteSeg = try #require(initialSnap.first { $0.trackId == "r1" })
        #expect(store.resolvedSpeaker(for: remoteSeg, in: folderKey)?.id == "live-r1-spk-1")
        let callsBeforeSecondRemote = diarizer.callCount
        #expect(callsBeforeSecondRemote >= 1)

        // Second unnamed (even silent / 0-frame) remote track appears in session.json ->
        // remote-group count becomes 2 -> D121 disables diarization on r1 and reassigns its segment
        // back to the authoritative track speaker `track-wire-1`.
        let silentRemote2 = RecordingTrack(id: "r2", label: "Remote 2", kind: "remote", file: "track-r2.wav", sampleRate: 16_000, channels: 1, startOffsetMs: 3_000, frames: 0, labelSource: "browser", sourceTrackId: "wire-2")
        try Self.writeSessionJSON(directory: dir, id: sessionId, tracks: [mic, remote1, silentRemote2])
        _ = try follower.step()

        let resolvedAfter = try #require(store.resolvedSpeaker(for: remoteSeg, in: folderKey))
        #expect(resolvedAfter.id == "track-wire-1")
        #expect(resolvedAfter.provenance == .track)
        #expect(follower.takeLiveDiarizationSnapshots()["r1"] == nil)
        #expect(diarizer.callCount == callsBeforeSecondRemote)
    }

    // MARK: - Finding 5: Coordinator -> LiveTranscriptStore Voice Invalidation

    @Test func liveTranscriptStoreAppliesAuthoritativeVoiceForgetWhileBlockingStaleSegmentDowngrade() async throws {
        let voicesDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("zirmeto-live-forget-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: voicesDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: voicesDir) }

        let aliceEmb = Self.unitVector(axis: 0)
        let voiceStore = SavedVoicesStore(directory: voicesDir)
        let snap0 = try await voiceStore.snapshot()
        let voiceId = try await voiceStore.enroll(
            name: "Alice",
            embedding: aliceEmb,
            seconds: 5.0,
            generation: snap0.generation,
            clip: VoiceClip(meeting: UUID().uuidString, speaker: "others~1", startMs: 0, endMs: 5000)
        )
        let snap1 = try await voiceStore.snapshot()
        let initialVoices = snap1.voices

        let store = LiveTranscriptStore()
        let folder = "/tmp/live-forget-e2e"

        let diarizer = MockDiarizerBackend { samples in
            [LiveDiarizationSpan(startSample: 0, endSample: samples.count, speakerCluster: 0)]
        }
        let voiceBackend = MockVoiceEmbeddingBackend { _ in aliceEmb }
        let coordinator = LiveDiarizationCoordinator(
            config: LiveDiarizationConfig(
                sampleRate: 16_000,
                windowSamples: 2 * 16_000,
                stepSamples: 1 * 16_000,
                minCleanSpeechSamplesForVoiceMatch: 1 * 16_000,
                maxVoiceClipSamples: 4 * 16_000
            ),
            diarizer: diarizer,
            voiceBackend: voiceBackend,
            savedVoices: initialVoices,
            voicesDirectory: voicesDir,
            uiLanguage: .en
        )

        // 1. Coordinator matches Alice and updates the store; existing segment resolves to Alice (.auto).
        let matchUpdates = coordinator.appendSamples([Float](repeating: 0.3, count: 2 * 16_000), for: "sys", sheddingLevel: .full)
        for u in matchUpdates { store.updateSpeaker(u, for: folder) }
        let matchedSpeaker = try #require(coordinator.speakerForSegment(trackId: "sys", startSample: 0, endSample: 16_000))
        #expect(matchedSpeaker.provenance == .auto)
        #expect(matchedSpeaker.name == "Alice")

        let seg1 = LiveTranscriptSegment(key: "seg-1", trackId: "sys", startMs: 0, endMs: 1_000, text: "Hello", speaker: matchedSpeaker)
        #expect(store.append(seg1, for: folder))
        #expect(store.resolvedSpeaker(for: seg1, in: folder)?.name == "Alice")
        #expect(store.resolvedSpeaker(for: seg1, in: folder)?.provenance == .auto)

        // 2. Stale segment arriving with old provisional speaker MUST NOT downgrade `.auto`.
        let staleProvisional = LiveSpeakerInfo(id: matchedSpeaker.id, name: "Speaker 1", provenance: .provisional, colourIndex: 0)
        let staleSeg = LiveTranscriptSegment(key: "seg-2", trackId: "sys", startMs: 500, endMs: 1_500, text: "Late", speaker: staleProvisional)
        #expect(store.append(staleSeg, for: folder))
        #expect(store.resolvedSpeaker(for: seg1, in: folder)?.name == "Alice")
        #expect(store.resolvedSpeaker(for: seg1, in: folder)?.provenance == .auto)

        // 3. Saved voice is forgotten -> coordinator emits provisional replacement -> store MUST apply it!
        try await voiceStore.forget(voiceId)
        let forgetUpdates = coordinator.refreshSavedVoices()
        #expect(!forgetUpdates.isEmpty)
        for u in forgetUpdates {
            #expect(store.updateSpeaker(u, for: folder))
        }
        let afterForget1 = try #require(store.resolvedSpeaker(for: seg1, in: folder))
        #expect(afterForget1.provenance == .provisional)
        #expect(afterForget1.name == "Speaker 1")
        #expect(afterForget1.voiceId == nil)
        #expect(!afterForget1.isAutoRecognised)

        // Subsequent segment also displays the provisional label (not stale Alice).
        let afterForget2 = try #require(store.resolvedSpeaker(for: staleSeg, in: folder))
        #expect(afterForget2.provenance == .provisional)
        #expect(afterForget2.name == "Speaker 1")
    }

    // MARK: - Review round regressions (returning speakers, rivalry margin, SFU CAM++, D25 short turns)

    @Test func returningSpeakerAcrossMultipleWindowsReconcilesToOriginalIdentity() throws {
        // Timeline (16 kHz):
        //   0..10 s:  Speaker A (amplitude +0.25 -> axis 0)
        //  10..40 s:  Speaker B (amplitude -0.25 -> axis 1)
        //  40..50 s:  Speaker A returns (amplitude +0.25 -> axis 0)
        //  50..80 s:  Speaker B (amplitude -0.25 -> axis 1)
        //  80..90 s:  Speaker A returns again (amplitude +0.25 -> axis 0)
        // Must preserve Speaker A's identity across all three modes:
        //   1. Full mode with CAM++ backend (savedVoices empty)
        //   2. Missing optional CAM++ voice backend (voiceBackend == nil)
        //   3. Shedding level `.noVoiceMatch` (CAM++ disabled while Sortformer continues)
        let sr = 16_000
        let config = LiveDiarizationConfig(
            sampleRate: sr,
            windowSamples: 28 * sr,
            stepSamples: 14 * sr,
            minCleanSpeechSamplesForVoiceMatch: 4 * sr,
            maxVoiceClipSamples: 45 * sr
        )

        var timeline: [Float] = []
        timeline.append(contentsOf: [Float](repeating: 0.25, count: 10 * sr))  // 0..10 A
        timeline.append(contentsOf: [Float](repeating: -0.25, count: 30 * sr)) // 10..40 B
        timeline.append(contentsOf: [Float](repeating: 0.25, count: 10 * sr))  // 40..50 A
        timeline.append(contentsOf: [Float](repeating: -0.25, count: 30 * sr)) // 50..80 B
        timeline.append(contentsOf: [Float](repeating: 0.25, count: 10 * sr))  // 80..90 A

        struct Mode {
            let label: String
            let withVoiceBackend: Bool
            let sheddingLevel: LiveSheddingLevel
        }
        let modes: [Mode] = [
            Mode(label: "full-with-campp", withVoiceBackend: true, sheddingLevel: .full),
            Mode(label: "missing-voice-backend", withVoiceBackend: false, sheddingLevel: .full),
            Mode(label: "shed-no-voice-match", withVoiceBackend: true, sheddingLevel: .noVoiceMatch),
        ]

        for mode in modes {
            // Independent stateless window diarizer: assigns local cluster IDs per invocation
            // based on the sign of samples (0 for first-seen speaker in input, 1 for second).
            let diarizer = MockDiarizerBackend { slice in
                var spans: [LiveDiarizationSpan] = []
                var localMap: [Int: Int32] = [:]
                var nextLocal: Int32 = 0
                let chunk = sr // 1 s resolution
                var offset = 0
                while offset < slice.count {
                    let end = min(slice.count, offset + chunk)
                    let avg = slice[offset..<end].reduce(Float(0), +) / Float(end - offset)
                    let key = avg >= 0 ? 1 : -1
                    let cluster: Int32
                    if let existing = localMap[key] {
                        cluster = existing
                    } else {
                        cluster = nextLocal
                        nextLocal += 1
                        localMap[key] = cluster
                    }
                    if let last = spans.last, last.speakerCluster == cluster, last.endSample == offset {
                        spans[spans.count - 1] = LiveDiarizationSpan(startSample: last.startSample, endSample: end, speakerCluster: cluster)
                    } else {
                        spans.append(LiveDiarizationSpan(startSample: offset, endSample: end, speakerCluster: cluster))
                    }
                    offset = end
                }
                return spans
            }
            let voiceBackend: MockVoiceEmbeddingBackend? = mode.withVoiceBackend ? MockVoiceEmbeddingBackend { samples in
                if mode.sheddingLevel == .noVoiceMatch {
                    Issue.record("CAM++ must not run at .noVoiceMatch")
                }
                let avg = samples.reduce(Float(0), +) / Float(max(1, samples.count))
                return avg >= 0 ? Self.unitVector(axis: 0) : Self.unitVector(axis: 1)
            } : nil

            let coordinator = LiveDiarizationCoordinator(
                config: config,
                diarizer: diarizer,
                voiceBackend: voiceBackend,
                savedVoices: [],
                uiLanguage: .en
            )

            // Feed in 14 s increments so each rolling window triggers sequentially.
            var offset = 0
            while offset < timeline.count {
                let end = min(timeline.count, offset + 14 * sr)
                _ = coordinator.appendSamples(Array(timeline[offset..<end]), for: "sys", sheddingLevel: mode.sheddingLevel)
                _ = coordinator.drainSpeakerMerges(for: "sys")
                offset = end
            }
            _ = coordinator.flushTrack("sys", sheddingLevel: mode.sheddingLevel)
            _ = coordinator.drainSpeakerMerges(for: "sys")

            let spkAFirst = try #require(coordinator.speakerForSegment(trackId: "sys", startSample: 2 * sr, endSample: 6 * sr))
            let spkB = try #require(coordinator.speakerForSegment(trackId: "sys", startSample: 20 * sr, endSample: 24 * sr))
            let spkAReturn1 = try #require(coordinator.speakerForSegment(trackId: "sys", startSample: 42 * sr, endSample: 48 * sr))
            let spkAReturn2 = try #require(coordinator.speakerForSegment(trackId: "sys", startSample: 82 * sr, endSample: 88 * sr))

            #expect(spkAFirst.id == "live-sys-spk-1", "mode=\(mode.label)")
            #expect(spkAFirst.name == "Speaker 1", "mode=\(mode.label)")
            #expect(spkB.id == "live-sys-spk-2", "mode=\(mode.label)")
            #expect(spkB.name == "Speaker 2", "mode=\(mode.label)")
            #expect(spkAReturn1.id == spkAFirst.id, "mode=\(mode.label)")
            #expect(spkAReturn1.name == "Speaker 1", "mode=\(mode.label)")
            #expect(spkAReturn2.id == spkAFirst.id, "mode=\(mode.label)")
            #expect(spkAReturn2.name == "Speaker 1", "mode=\(mode.label)")

            // Snapshot must retain only the 2 distinct speakers (no duplicate Speaker 3/4 caches).
            let snap = try #require(coordinator.snapshot(for: "sys"))
            #expect(Set(snap.spans.map(\.speakerCluster)) == [1, 2], "mode=\(mode.label)")
            if mode.withVoiceBackend && mode.sheddingLevel.allowsVoiceMatching {
                #expect(Set(snap.speakerEmbeddings.keys) == [1, 2], "mode=\(mode.label)")
            } else {
                #expect(snap.speakerEmbeddings.isEmpty, "mode=\(mode.label)")
            }
        }
    }

    @Test func staggeredArrivalsRecomputeGlobalRivalMarginAndRetractAmbiguousAutoLabel() throws {
        // Speaker 1 reaches 4 s first with cosine 0.80 to Alice -> automatic "Alice".
        // Later, Speaker 2 reaches 4 s with cosine 0.79 to Alice -> margin 0.01 < 0.08.
        // Neither speaker may hold automatic "Alice"; Speaker 1 must be retracted to "Speaker 1".
        let sr = 16_000
        let config = LiveDiarizationConfig(
            sampleRate: sr,
            windowSamples: 6 * sr,
            stepSamples: 4 * sr,
            minCleanSpeechSamplesForVoiceMatch: 4 * sr,
            maxVoiceClipSamples: 16 * sr
        )

        func vectorWithCosine(_ c: Float, orthogonalAxis: Int) -> [Float] {
            var v = [Float](repeating: 0, count: 512)
            v[0] = c
            v[orthogonalAxis] = sqrt(max(0, 1 - c * c))
            return v
        }
        let alice = Self.savedVoice(id: "v-alice", name: "Alice", axis: 0, slot: 0)

        let diarizer = MockDiarizerBackend { slice in
            // Positive samples = cluster 0 (Speaker 1), negative = cluster 1 (Speaker 2).
            var spans: [LiveDiarizationSpan] = []
            let chunk = sr
            var off = 0
            while off < slice.count {
                let end = min(slice.count, off + chunk)
                let avg = slice[off..<end].reduce(Float(0), +) / Float(end - off)
                let cluster: Int32 = avg >= 0 ? 0 : 1
                if let last = spans.last, last.speakerCluster == cluster, last.endSample == off {
                    spans[spans.count - 1] = LiveDiarizationSpan(startSample: last.startSample, endSample: end, speakerCluster: cluster)
                } else {
                    spans.append(LiveDiarizationSpan(startSample: off, endSample: end, speakerCluster: cluster))
                }
                off = end
            }
            return spans
        }
        let voiceBackend = MockVoiceEmbeddingBackend { samples in
            let avg = samples.reduce(Float(0), +) / Float(max(1, samples.count))
            // Speaker 1: cosine 0.80 to Alice; Speaker 2: cosine 0.79 to Alice (distinct orthogonal axes so they aren't merged as the same speaker).
            return avg >= 0 ? vectorWithCosine(0.80, orthogonalAxis: 1) : vectorWithCosine(0.79, orthogonalAxis: 2)
        }
        let coordinator = LiveDiarizationCoordinator(
            config: config,
            diarizer: diarizer,
            voiceBackend: voiceBackend,
            savedVoices: [alice],
            uiLanguage: .en
        )

        let store = LiveTranscriptStore()
        let folder = "/tmp/staggered-rival-\(UUID().uuidString)"

        // Window 1 [0..6 s]: Speaker 1 speaks 5 s (>= 4 s), Speaker 2 speaks 1 s (< 4 s).
        var w1: [Float] = []
        w1.append(contentsOf: [Float](repeating: 0.3, count: 5 * sr))
        w1.append(contentsOf: [Float](repeating: -0.3, count: 1 * sr))
        let updates1 = coordinator.appendSamples(w1, for: "sys", sheddingLevel: .full)
        for u in updates1 { store.updateSpeaker(u, for: folder) }

        let spk1AfterW1 = try #require(coordinator.speakerForSegment(trackId: "sys", startSample: 0, endSample: 4 * sr))
        let spk2AfterW1 = try #require(coordinator.speakerForSegment(trackId: "sys", startSample: 5 * sr, endSample: 6 * sr))
        #expect(spk1AfterW1.provenance == .auto)
        #expect(spk1AfterW1.name == "Alice")
        #expect(spk2AfterW1.provenance == .provisional)
        #expect(spk2AfterW1.name == "Speaker 2")

        let seg1 = LiveTranscriptSegment(key: "s1", trackId: "sys", startMs: 0, endMs: 4_000, text: "First", speaker: spk1AfterW1)
        #expect(store.append(seg1, for: folder))
        #expect(store.resolvedSpeaker(for: seg1, in: folder)?.name == "Alice")

        // Window 2 [4..10 s]: Speaker 2 speaks 4 more seconds (total 5 s >= 4 s) with cosine 0.79 to Alice.
        let w2 = [Float](repeating: -0.3, count: 4 * sr)
        let updates2 = coordinator.appendSamples(w2, for: "sys", sheddingLevel: .full)
        for u in updates2 { store.updateSpeaker(u, for: folder) }

        let spk1AfterW2 = try #require(coordinator.speakerForSegment(trackId: "sys", startSample: 0, endSample: 4 * sr))
        let spk2AfterW2 = try #require(coordinator.speakerForSegment(trackId: "sys", startSample: 6 * sr, endSample: 10 * sr))
        #expect(spk1AfterW2.provenance == .provisional)
        #expect(spk1AfterW2.name == "Speaker 1")
        #expect(spk1AfterW2.voiceId == nil)
        #expect(spk2AfterW2.provenance == .provisional)
        #expect(spk2AfterW2.name == "Speaker 2")
        #expect(spk2AfterW2.voiceId == nil)

        // Retraction must propagate into LiveTranscriptStore for already-emitted segments.
        #expect(updates2.contains { $0.id == spk1AfterW1.id && $0.provenance == .provisional && $0.name == "Speaker 1" })
        let resolvedInStore = try #require(store.resolvedSpeaker(for: seg1, in: folder))
        #expect(resolvedInStore.provenance == .provisional)
        #expect(resolvedInStore.name == "Speaker 1")
    }

    @Test func multiRemoteUnnamedTracksRunLiveCAMPlusWithoutSortformer() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("zirmeto-sfu-campp-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let sr = 16_000
        // 5 s of speech (distinct DC bias per track so mock CAM++ distinguishes them) + 1 s silence so VAD closes cleanly.
        var r1Samples = [Float](repeating: 0.25, count: 5 * sr)
        r1Samples.append(contentsOf: [Float](repeating: 0, count: sr))
        var r2Samples = [Float](repeating: -0.25, count: 5 * sr)
        r2Samples.append(contentsOf: [Float](repeating: 0, count: sr))
        var micSamples = [Float](repeating: 0.5, count: 5 * sr)
        micSamples.append(contentsOf: [Float](repeating: 0, count: sr))

        try Self.writeWAV(url: dir.appendingPathComponent("track-mic.wav"), samples: micSamples, sampleRate: sr)
        try Self.writeWAV(url: dir.appendingPathComponent("track-r1.wav"), samples: r1Samples, sampleRate: sr)
        try Self.writeWAV(url: dir.appendingPathComponent("track-r2.wav"), samples: r2Samples, sampleRate: sr)

        let id = UUID()
        let tracks: [RecordingTrack] = [
            RecordingTrack(id: "mic", label: "Microphone", kind: "microphone", file: "track-mic.wav", sampleRate: sr, channels: 1, frames: UInt64(micSamples.count)),
            RecordingTrack(id: "r1", label: "Remote 1", kind: "remote", file: "track-r1.wav", sampleRate: sr, channels: 1, frames: UInt64(r1Samples.count), sourceTrackId: "sfu-1"),
            RecordingTrack(id: "r2", label: "Remote 2", kind: "remote", file: "track-r2.wav", sampleRate: sr, channels: 1, frames: UInt64(r2Samples.count), sourceTrackId: "sfu-2"),
        ]
        try Self.writeSessionJSON(directory: dir, id: id, tracks: tracks)

        // Sortformer must NEVER be invoked on multi-remote SFU tracks.
        let diarizer = MockDiarizerBackend { _ in
            Issue.record("Sortformer must be skipped on multi-remote SFU tracks")
            return []
        }
        let alice = Self.savedVoice(id: "v-alice", name: "Alice", axis: 0, slot: 0)
        let bob = Self.savedVoice(id: "v-bob", name: "Bob", axis: 1, slot: 1)
        let voiceBackend = MockVoiceEmbeddingBackend { samples in
            let avg = samples.reduce(Float(0), +) / Float(max(1, samples.count))
            // Mic samples (avg ~0.5) must never reach CAM++.
            #expect(abs(avg) < 0.4)
            return avg >= 0 ? Self.unitVector(axis: 0) : Self.unitVector(axis: 1)
        }
        let coordinator = LiveDiarizationCoordinator(
            config: LiveDiarizationConfig(
                sampleRate: sr,
                windowSamples: 6 * sr,
                stepSamples: 3 * sr,
                minCleanSpeechSamplesForVoiceMatch: 4 * sr,
                maxVoiceClipSamples: 16 * sr
            ),
            diarizer: diarizer,
            voiceBackend: voiceBackend,
            savedVoices: [alice, bob],
            uiLanguage: .en
        )

        let store = LiveTranscriptStore()
        let folderKey = dir.path

        let follower = try SessionFollower(
            directory: dir,
            modelIdentity: "test-asr@sfu",
            youLabel: "You",
            othersLabel: "Others",
            diarizationCoordinator: coordinator,
            makeDetector: { ConstantSpeechDetector() },
            recognize: { samples in
                let dur = Double(samples.count) / Double(sr)
                return WhistleTranscript(text: "Hello", language: "en", words: [.init(word: "Hello", start: 0, end: dur, probability: 0.99)])
            },
            onSegment: { store.append($0, for: folderKey) },
            onSpeakerUpdate: { store.updateSpeaker($0, for: folderKey) }
        )
        while store.count(for: folderKey) < 3, try follower.step() {}
        let initial = store.snapshot(for: folderKey)
        #expect(initial.count == 3)
        #expect(voiceBackend.callCount == 0)
        #expect(initial.allSatisfy { $0.speaker?.provenance == .track })
        while try follower.step() {}

        #expect(diarizer.callCount == 0)
        #expect(voiceBackend.callCount == 2)
        #expect(store.snapshot(for: folderKey).map(\.id) == initial.map(\.id))
        let r1Seg = try #require(initial.first { $0.trackId == "r1" })
        let r2Seg = try #require(initial.first { $0.trackId == "r2" })
        let micSeg = try #require(initial.first { $0.trackId == "mic" })

        #expect(store.resolvedSpeaker(for: r1Seg, in: folderKey)?.provenance == .auto)
        #expect(store.resolvedSpeaker(for: r1Seg, in: folderKey)?.name == "Alice")
        #expect(store.resolvedSpeaker(for: r2Seg, in: folderKey)?.provenance == .auto)
        #expect(store.resolvedSpeaker(for: r2Seg, in: folderKey)?.name == "Bob")
        #expect(micSeg.speaker?.id == "me")
        #expect(micSeg.speaker?.name == "You")
        #expect(micSeg.speaker?.provenance == .track)
    }

    @Test func multiRemoteResumedSpansSharingSourceTrackIdPoolVoiceprintWithoutSelfRivalry() throws {
        // Two disjoint Browser Companion spans (`r1a` at 0 s and `r1b` at 10 s) share
        // `sourceTrackId == "sfu-1"` (logical speaker `track-sfu-1`), alongside a second
        // remote participant (`r2`, `sourceTrackId == "sfu-2"`).
        // `r1a` and `r1b` must pool clips under `track-sfu-1` and submit ONE voiceprint to
        // `VoiceMatcher.assign` so Alice's saved name is never retracted to "Others" by
        // zero-margin self-rivalry.
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("zirmeto-sfu-resumed-span-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let sr = 16_000
        var r1aSamples = [Float](repeating: 0.25, count: 5 * sr)
        r1aSamples.append(contentsOf: [Float](repeating: 0, count: sr))
        var r1bSamples = [Float](repeating: 0.25, count: 5 * sr)
        r1bSamples.append(contentsOf: [Float](repeating: 0, count: sr))
        var r2Samples = [Float](repeating: -0.25, count: 5 * sr)
        r2Samples.append(contentsOf: [Float](repeating: 0, count: sr))
        var micSamples = [Float](repeating: 0.5, count: 2 * sr)
        micSamples.append(contentsOf: [Float](repeating: 0, count: sr))

        try Self.writeWAV(url: dir.appendingPathComponent("track-mic.wav"), samples: micSamples, sampleRate: sr)
        try Self.writeWAV(url: dir.appendingPathComponent("track-r1a.wav"), samples: r1aSamples, sampleRate: sr)
        try Self.writeWAV(url: dir.appendingPathComponent("track-r1b.wav"), samples: r1bSamples, sampleRate: sr)
        try Self.writeWAV(url: dir.appendingPathComponent("track-r2.wav"), samples: r2Samples, sampleRate: sr)

        let id = UUID()
        let tracks: [RecordingTrack] = [
            RecordingTrack(id: "mic", label: "Microphone", kind: "microphone", file: "track-mic.wav", sampleRate: sr, channels: 1, startOffsetMs: 0, frames: UInt64(micSamples.count)),
            RecordingTrack(id: "r1a", label: "Remote 1", kind: "remote", file: "track-r1a.wav", sampleRate: sr, channels: 1, startOffsetMs: 0, frames: UInt64(r1aSamples.count), sourceTrackId: "sfu-1"),
            RecordingTrack(id: "r1b", label: "Remote 1", kind: "remote", file: "track-r1b.wav", sampleRate: sr, channels: 1, startOffsetMs: 10_000, frames: UInt64(r1bSamples.count), sourceTrackId: "sfu-1"),
            RecordingTrack(id: "r2", label: "Remote 2", kind: "remote", file: "track-r2.wav", sampleRate: sr, channels: 1, startOffsetMs: 0, frames: UInt64(r2Samples.count), sourceTrackId: "sfu-2"),
        ]
        try Self.writeSessionJSON(directory: dir, id: id, tracks: tracks)

        let diarizer = MockDiarizerBackend { _ in
            Issue.record("Sortformer must be skipped on multi-remote SFU tracks")
            return []
        }
        let alice = Self.savedVoice(id: "v-alice", name: "Alice", axis: 0, slot: 0)
        let bob = Self.savedVoice(id: "v-bob", name: "Bob", axis: 1, slot: 1)
        let voiceBackend = MockVoiceEmbeddingBackend { samples in
            let avg = samples.reduce(Float(0), +) / Float(max(1, samples.count))
            return avg >= 0 ? Self.unitVector(axis: 0) : Self.unitVector(axis: 1)
        }
        let coordinator = LiveDiarizationCoordinator(
            config: LiveDiarizationConfig(
                sampleRate: sr,
                windowSamples: 6 * sr,
                stepSamples: 3 * sr,
                minCleanSpeechSamplesForVoiceMatch: 4 * sr,
                maxVoiceClipSamples: 16 * sr
            ),
            diarizer: diarizer,
            voiceBackend: voiceBackend,
            savedVoices: [alice, bob],
            uiLanguage: .en
        )

        let store = LiveTranscriptStore()
        let folderKey = dir.path
        let follower = try SessionFollower(
            directory: dir,
            modelIdentity: "test-asr@sfu-resumed",
            youLabel: "You",
            othersLabel: "Others",
            diarizationCoordinator: coordinator,
            makeDetector: { ConstantSpeechDetector() },
            recognize: { samples in
                let dur = Double(samples.count) / Double(sr)
                return WhistleTranscript(text: "Hello", language: "en", words: [.init(word: "Hello", start: 0, end: dur, probability: 0.99)])
            },
            onSegment: { seg in store.append(seg, for: folderKey) },
            onSpeakerUpdate: { info in store.updateSpeaker(info, for: folderKey) }
        )
        while try follower.step() {}

        #expect(diarizer.callCount == 0)
        let snap = store.snapshot(for: folderKey)
        let r1aSeg = try #require(snap.first { $0.trackId == "r1a" })
        let r1bSeg = try #require(snap.first { $0.trackId == "r1b" })
        let r2Seg = try #require(snap.first { $0.trackId == "r2" })

        let r1aResolved = try #require(store.resolvedSpeaker(for: r1aSeg, in: folderKey))
        let r1bResolved = try #require(store.resolvedSpeaker(for: r1bSeg, in: folderKey))
        let r2Resolved = try #require(store.resolvedSpeaker(for: r2Seg, in: folderKey))

        #expect(r1aResolved.id == "track-sfu-1")
        #expect(r1aResolved.provenance == .auto)
        #expect(r1aResolved.name == "Alice")
        #expect(r1bResolved.id == "track-sfu-1")
        #expect(r1bResolved.provenance == .auto)
        #expect(r1bResolved.name == "Alice")
        #expect(r2Resolved.id == "track-sfu-2")
        #expect(r2Resolved.provenance == .auto)
        #expect(r2Resolved.name == "Bob")
    }

    @Test func finalAutomaticNamingUsesCanonicalD25VoiceSelectionAndRejectsShortTurns() throws {
        // Speaker A has 5 isolated 1-second turns (total 5 s of speech, each trimmed by 200 ms
        // on both ends -> 600 ms < 1500 ms D25 minimum part) -> MUST NOT receive automatic name.
        // Speaker B has one clean 6-second turn (trimmed -> 5.6 s >= 4.0 s) -> MUST receive "Bob".
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("zirmeto-d25-short-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let sr = 16_000
        let session = try RecordingSession(parent: root, title: "Short Turns", source: "macos")
        try session.addTrack(id: "sys", label: "System Audio", kind: "system", sampleRate: sr, channels: 1)

        var cursorMs = 0.0
        func append(_ data: Data) throws {
            let maxBytes = 128 * 1024
            var off = 0
            while off < data.count {
                let end = min(data.count, off + maxBytes)
                try session.appendNative(id: "sys", pcm: data.subdata(in: off..<end), offsetMs: cursorMs)
                cursorMs += Double((end - off) / 2) / 16.0
                off = end
            }
        }

        // Interleave 5 isolated 1.0 s turns for Speaker A with 4 clean 2.5 s turns for Speaker B
        // so SpeakerTurn.grouping sees 5 separate 1.0 s turns for A (each trimmed by 200 ms on
        // both ends -> 600 ms < 1500 ms D25 minimum part) and 4 clean 2.5 s turns for B (~8.4 s).
        var spkATurns: [(startSample: Int, endSample: Int)] = []
        var spkBTurns: [(startSample: Int, endSample: Int)] = []
        for idx in 0..<5 {
            try append(Self.makePCM16Speech(seconds: 0.5, freqHz: nil))
            let aStart = Int((cursorMs * 16.0).rounded())
            try append(Self.makePCM16Speech(seconds: 1.0, freqHz: 440))
            let aEnd = Int((cursorMs * 16.0).rounded())
            spkATurns.append((aStart, aEnd))
            try append(Self.makePCM16Speech(seconds: 0.5, freqHz: nil))

            if idx < 4 {
                let bStart = Int((cursorMs * 16.0).rounded())
                try append(Self.makePCM16Speech(seconds: 2.5, freqHz: 660))
                let bEnd = Int((cursorMs * 16.0).rounded())
                spkBTurns.append((bStart, bEnd))
                try append(Self.makePCM16Speech(seconds: 0.5, freqHz: nil))
            }
        }
        try session.finish()

        let diarizer = MockDiarizerBackend(
            modelIdentity: NemotronDiarizationPin.modelIdentity,
            handler: { _ in [] },
            bufferHandler: { _ in
                var spans = spkATurns.map {
                    LiveDiarizationSpan(startSample: $0.startSample, endSample: $0.endSample, speakerCluster: 0)
                }
                spans.append(contentsOf: spkBTurns.map {
                    LiveDiarizationSpan(startSample: $0.startSample, endSample: $0.endSample, speakerCluster: 1)
                })
                return spans.sorted { $0.startSample < $1.startSample }
            }
        )

        let alice = Self.savedVoice(id: "v-alice", name: "Alice", axis: 0, slot: 0)
        let bob = Self.savedVoice(id: "v-bob", name: "Bob", axis: 1, slot: 1)
        // Return Bob's embedding for any clip; if Speaker A ever produced a print, it would match Bob
        // or trigger a rival collision, so checking that only 1 clip (Speaker B's) is embedded proves
        // Speaker A's five 1-second turns were rejected by D25 VoiceSelection.windows.
        final class EmbedCounter: @unchecked Sendable {
            private let lock = NSLock()
            private var n = 0
            func inc() { lock.lock(); n += 1; lock.unlock() }
            var count: Int { lock.lock(); defer { lock.unlock() }; return n }
        }
        let embedCounter = EmbedCounter()
        let voiceBackend = MockVoiceEmbeddingBackend { _ in
            embedCounter.inc()
            return Self.unitVector(axis: 1)
        }

        try MeetingTranscriber.run(
            directory: session.directory,
            detector: ConstantSpeechDetector(),
            model: "test-asr@d25-short",
            modelIdentity: "test-asr@d25-short",
            initialETA: 0.2,
            me: "Me",
            others: "The others",
            uiLanguage: .en,
            diarization: MeetingTranscriber.FinalDiarizationContext(
                diarizer: diarizer,
                config: LiveDiarizationConfig(),
                voiceBackend: voiceBackend,
                savedVoices: [alice, bob],
                liveSnapshots: [:]
            ),
            recognize: { samples in
                let dur = Double(samples.count) / Double(sr)
                return WhistleTranscript(
                    text: "Turn",
                    language: "en",
                    words: [.init(word: "Turn", start: 0.0, end: dur, probability: 0.99)]
                )
            }
        )

        // Only Speaker B's 6 s turn passed D25 selection; Speaker A's five 1 s turns produced no print.
        #expect(embedCounter.count == 1)
        let meetingData = try Data(contentsOf: session.directory.appendingPathComponent("meeting.json"))
        let meetingJSON = try JSONSerialization.jsonObject(with: meetingData) as! [String: Any]
        let speakers = meetingJSON["speakers"] as! [[String: Any]]
        let spkA = try #require(speakers.first { ($0["id"] as? String) == "others~1" })
        let spkB = try #require(speakers.first { ($0["id"] as? String) == "others~2" })
        #expect(spkA["provenance"] as? String == "unnamed")
        #expect(spkA["name"] == nil || spkA["name"] is NSNull)
        #expect(spkB["provenance"] as? String == "recognised")
        #expect(spkB["name"] as? String == "Bob")
    }

    @Test func liveDiarizationCapsWindowAndPrependedAnchorsToSingleSortformerChunk() {
        // Default and oversized windowSamples are both capped to <= 27.19 s (435_040 samples).
        let defaultConfig = LiveDiarizationConfig()
        #expect(defaultConfig.windowSamples <= LiveDiarizationConfig.maxSingleChunkSamples)
        let oversized = LiveDiarizationConfig(windowSamples: 30 * 16_000, stepSamples: 14 * 16_000)
        #expect(oversized.windowSamples == LiveDiarizationConfig.maxSingleChunkSamples)

        // Verify that even when prepending returning-speaker anchors on full-size windows,
        // every diarizer invocation stays <= 435_040 samples (1 Sortformer model chunk).
        let sr = 16_000
        var timeline: [Float] = []
        timeline.append(contentsOf: [Float](repeating: 0.25, count: 10 * sr))  // 0..10 A
        timeline.append(contentsOf: [Float](repeating: -0.25, count: 30 * sr)) // 10..40 B
        timeline.append(contentsOf: [Float](repeating: 0.25, count: 10 * sr))  // 40..50 A returns

        final class InputSizeRecorder: @unchecked Sendable {
            private let lock = NSLock()
            private var sizes: [Int] = []
            func record(_ count: Int) { lock.lock(); sizes.append(count); lock.unlock() }
            var recorded: [Int] { lock.lock(); defer { lock.unlock() }; return sizes }
        }
        let recorder = InputSizeRecorder()
        let diarizer = MockDiarizerBackend { slice in
            recorder.record(slice.count)
            var spans: [LiveDiarizationSpan] = []
            var localMap: [Int: Int32] = [:]
            var nextLocal: Int32 = 0
            let chunk = sr
            var offset = 0
            while offset < slice.count {
                let end = min(slice.count, offset + chunk)
                let avg = slice[offset..<end].reduce(Float(0), +) / Float(end - offset)
                let key = avg >= 0 ? 1 : -1
                let cluster: Int32
                if let existing = localMap[key] {
                    cluster = existing
                } else {
                    cluster = nextLocal
                    nextLocal += 1
                    localMap[key] = cluster
                }
                if let last = spans.last, last.speakerCluster == cluster, last.endSample == offset {
                    spans[spans.count - 1] = LiveDiarizationSpan(startSample: last.startSample, endSample: end, speakerCluster: cluster)
                } else {
                    spans.append(LiveDiarizationSpan(startSample: offset, endSample: end, speakerCluster: cluster))
                }
                offset = end
            }
            return spans
        }

        let coordinator = LiveDiarizationCoordinator(
            config: oversized,
            diarizer: diarizer,
            voiceBackend: nil,
            uiLanguage: .en
        )
        _ = coordinator.appendSamples(timeline, for: "sys", sheddingLevel: .full)
        _ = coordinator.flushTrack("sys", sheddingLevel: .full)

        let sizes = recorder.recorded
        #expect(!sizes.isEmpty)
        for size in sizes {
            #expect(size <= LiveDiarizationConfig.maxSingleChunkSamples)
        }
        // Returning speaker A at 40..50 s must still resolve to Speaker 1 via prepended anchor.
        let firstA = coordinator.speakerForSegment(trackId: "sys", startSample: 2 * sr, endSample: 6 * sr)
        let returnedA = coordinator.speakerForSegment(trackId: "sys", startSample: 42 * sr, endSample: 46 * sr)
        #expect(firstA != nil)
        #expect(returnedA?.id == firstA?.id)
    }

    @Test func threeSpeakerTrimRebalancesAnchorsWithoutVoiceMatching() {
        // Regression for R1 finding: C at 0..10 s, A at 10..16 s, B at 16..30 s, A returns at 30..42 s.
        // Without recomputing presence against the retained overlap, C's 4 s anchor trims the second
        // window's start from 14 s to 18 s, evicting A from overlap without giving A an anchor.
        let sr = 16_000
        let config = LiveDiarizationConfig(
            sampleRate: sr,
            windowSamples: LiveDiarizationConfig.maxSingleChunkSamples,
            stepSamples: 14 * sr
        )

        var timeline: [Float] = []
        timeline.append(contentsOf: [Float](repeating: 0.80, count: 10 * sr))  // 0..10 C
        timeline.append(contentsOf: [Float](repeating: 0.25, count: 6 * sr))   // 10..16 A
        timeline.append(contentsOf: [Float](repeating: -0.25, count: 14 * sr)) // 16..30 B
        timeline.append(contentsOf: [Float](repeating: 0.25, count: 12 * sr))  // 30..42 A returns

        final class InputSizeRecorder: @unchecked Sendable {
            private let lock = NSLock()
            private var sizes: [Int] = []
            func record(_ count: Int) { lock.lock(); sizes.append(count); lock.unlock() }
            var recorded: [Int] { lock.lock(); defer { lock.unlock() }; return sizes }
        }
        let recorder = InputSizeRecorder()
        let diarizer = MockDiarizerBackend { slice in
            recorder.record(slice.count)
            var spans: [LiveDiarizationSpan] = []
            var localMap: [Int: Int32] = [:]
            var nextLocal: Int32 = 0
            let chunk = sr
            var offset = 0
            while offset < slice.count {
                let end = min(slice.count, offset + chunk)
                let avg = slice[offset..<end].reduce(Float(0), +) / Float(end - offset)
                let key: Int
                if avg >= 0.5 {
                    key = 2 // C
                } else if avg >= 0.0 {
                    key = 1 // A
                } else {
                    key = -1 // B
                }
                let cluster: Int32
                if let existing = localMap[key] {
                    cluster = existing
                } else {
                    cluster = nextLocal
                    nextLocal += 1
                    localMap[key] = cluster
                }
                if let last = spans.last, last.speakerCluster == cluster, last.endSample == offset {
                    spans[spans.count - 1] = LiveDiarizationSpan(startSample: last.startSample, endSample: end, speakerCluster: cluster)
                } else {
                    spans.append(LiveDiarizationSpan(startSample: offset, endSample: end, speakerCluster: cluster))
                }
                offset = end
            }
            return spans
        }

        let coordinator = LiveDiarizationCoordinator(
            config: config,
            diarizer: diarizer,
            voiceBackend: nil,
            uiLanguage: .en
        )
        _ = coordinator.appendSamples(timeline, for: "sys", sheddingLevel: .noVoiceMatch)
        _ = coordinator.flushTrack("sys", sheddingLevel: .noVoiceMatch)

        let sizes = recorder.recorded
        #expect(sizes.count >= 2)
        for size in sizes {
            #expect(size <= LiveDiarizationConfig.maxSingleChunkSamples)
        }

        let spkC = coordinator.speakerForSegment(trackId: "sys", startSample: 2 * sr, endSample: 8 * sr)
        let spkAFirst = coordinator.speakerForSegment(trackId: "sys", startSample: 11 * sr, endSample: 15 * sr)
        let spkB = coordinator.speakerForSegment(trackId: "sys", startSample: 18 * sr, endSample: 26 * sr)
        let spkAReturn = coordinator.speakerForSegment(trackId: "sys", startSample: 32 * sr, endSample: 38 * sr)
        #expect(spkC != nil)
        #expect(spkAFirst != nil)
        #expect(spkB != nil)
        #expect(spkAReturn != nil)
        #expect(spkC?.id != spkAFirst?.id)
        #expect(spkC?.id != spkB?.id)
        #expect(spkAFirst?.id != spkB?.id)
        #expect(spkAReturn?.id == spkAFirst?.id)
    }
}
