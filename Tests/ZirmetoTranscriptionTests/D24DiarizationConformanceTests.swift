// SPDX-License-Identifier: GPL-3.0-or-later
import CryptoKit
import Foundation
import Testing
@testable import ZirmetoLibrary
@testable import ZirmetoModels
@testable import ZirmetoParakeet
@testable import ZirmetoRecording
@testable import ZirmetoTranscription
@testable import ZirmetoWhistle

/// Shared D24 / D121 diarization conformance vectors (`cassini-ux/vectors/diarization/assign-vectors.json`)
/// plus end-to-end tests for grouped finalization, inconclusive single-speaker preservation,
/// chronological tie-breaking / unrestricted nearest-turn fallback, and mid-recording saved-voice updates.
@Suite struct D24DiarizationConformanceTests {

    private final class StubDiarizer: LiveDiarizerBackend, @unchecked Sendable {
        let modelIdentity: String
        private let handler: ([Float]) -> [LiveDiarizationSpan]
        private let lock = NSLock()
        private var recordedSampleCounts: [Int] = []

        init(
            modelIdentity: String = "\(NemotronDiarizationPin.id)@\(NemotronDiarizationPin.sourceSHA256)",
            handler: @escaping ([Float]) -> [LiveDiarizationSpan]
        ) {
            self.modelIdentity = modelIdentity
            self.handler = handler
        }

        var invocationSampleCounts: [Int] {
            lock.lock()
            defer { lock.unlock() }
            return recordedSampleCounts
        }

        func diarize(samples: [Float]) throws -> [LiveDiarizationSpan] {
            lock.lock()
            recordedSampleCounts.append(samples.count)
            lock.unlock()
            return handler(samples)
        }
    }

    private final class StubVoiceBackend: LiveVoiceEmbeddingBackend, @unchecked Sendable {
        let handler: ([Float]) -> [Float]
        init(_ handler: @escaping ([Float]) -> [Float]) { self.handler = handler }
        func computeEmbedding(samples: [Float]) throws -> [Float] { handler(samples) }
    }

    private final class FixedSpeechDetector: SpeechProbabilityProvider, @unchecked Sendable {
        func reset() {}
        func probability(_ frame: [Float]) throws -> Float {
            let energy = frame.reduce(Float(0)) { $0 + abs($1) } / Float(max(1, frame.count))
            return energy > 0.05 ? 0.95 : 0.01
        }
    }

    private static func unitVector(axis: Int) -> [Float] {
        var v = [Float](repeating: 0, count: 512)
        v[axis % 512] = 1.0
        return v
    }

    private static func makePCM16Speech(seconds: Double, freqHz: Double?) -> Data {
        let count = Int((seconds * 16_000.0).rounded())
        var data = Data(capacity: count * 2)
        for i in 0..<count {
            let sample: Int16
            if let freqHz {
                let s = sin(2.0 * Double.pi * freqHz * Double(i) / 16_000.0) * 0.45
                sample = Int16(max(-32767, min(32767, Int((s * 32767.0).rounded()))))
            } else {
                sample = 0
            }
            var le = sample.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        return data
    }

    private static func makeSavedMeeting(
        in root: URL,
        tracks: [(id: String, kind: String, sourceTrackId: String?, label: String, labelSource: String?, startOffsetMs: Double, pcm: Data)]
    ) throws -> URL {
        let parent = root.appendingPathComponent("parent-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let session = try RecordingSession(parent: parent, title: "Test", source: "macos")
        for track in tracks {
            try session.transition(starting: [
                RecordingSource(
                    id: track.id,
                    label: track.label,
                    kind: track.kind,
                    sampleRate: 16_000,
                    channels: 1,
                    sourceTrackId: track.sourceTrackId,
                    labelSource: track.labelSource,
                    boundaryMs: track.startOffsetMs
                ),
            ])
            let maxChunkBytes = 128 * 1024
            var offset = 0
            var ms = track.startOffsetMs
            while offset < track.pcm.count {
                let end = min(track.pcm.count, offset + maxChunkBytes)
                try session.appendNative(id: track.id, pcm: track.pcm.subdata(in: offset..<end), offsetMs: ms)
                ms += Double((end - offset) / 2) / 16.0
                offset = end
            }
        }
        try session.finish()
        return session.directory
    }

    // MARK: - Shared D24 Assignment Vectors

    @Test func sharedD24AssignVectors() throws {
        // 1. majority-overlap
        let majority = try #require(D24Diarization.assignWords(
            groupId: "others",
            turns: [
                .init(speaker: 7, startMs: 0, endMs: 1000),
                .init(speaker: 3, startMs: 1000, endMs: 2000),
            ],
            words: [
                .init(startMs: 100, endMs: 400),
                .init(startMs: 900, endMs: 1300),
                .init(startMs: 1100, endMs: 1500),
            ]
        ))
        #expect(majority.nativeSpeakers == [7, 3, 3])
        #expect(majority.candidateWordSpeakerIds == ["others~1", "others~2", "others~2"])

        // 2. nearest-gap (including > 500 ms gap with no cutoff)
        let nearest = try #require(D24Diarization.assignWords(
            groupId: "others",
            turns: [
                .init(speaker: 0, startMs: 0, endMs: 1000),
                .init(speaker: 1, startMs: 2000, endMs: 3000),
            ],
            words: [
                .init(startMs: 1100, endMs: 1200),
                .init(startMs: 1700, endMs: 1800),
            ]
        ))
        #expect(nearest.nativeSpeakers == [0, 1])
        #expect(nearest.candidateWordSpeakerIds == ["others~1", "others~2"])

        // 3. no-turns & invalid-turns
        #expect(D24Diarization.assignWords(groupId: "others", turns: [], words: [.init(startMs: 0, endMs: 10)]) == nil)
        #expect(D24Diarization.assignWords(
            groupId: "others",
            turns: [
                .init(speaker: 0, startMs: -1, endMs: 10),
                .init(speaker: 1, startMs: 10, endMs: 0),
                .init(speaker: 1, startMs: 0, endMs: 0),
                .init(speaker: -1, startMs: 0, endMs: 20),
            ],
            words: [.init(startMs: 0, endMs: 10)]
        ) == nil)

        // 4. sum-disjoint-turns
        let disjoint = try #require(D24Diarization.assignWords(
            groupId: "others",
            turns: [
                .init(speaker: 0, startMs: 0, endMs: 100),
                .init(speaker: 1, startMs: 100, endMs: 200),
                .init(speaker: 0, startMs: 200, endMs: 400),
            ],
            words: [
                .init(startMs: 0, endMs: 50),
                .init(startMs: 110, endMs: 150),
                .init(startMs: 50, endMs: 300),
            ]
        ))
        #expect(disjoint.nativeSpeakers == [0, 1, 0])
        #expect(disjoint.candidateWordSpeakerIds == ["others~1", "others~2", "others~1"])

        // 5. union-overlapping-and-touching
        let unioned = try #require(D24Diarization.assignWords(
            groupId: "others",
            turns: [
                .init(speaker: 0, startMs: 0, endMs: 400),
                .init(speaker: 0, startMs: 200, endMs: 500),
                .init(speaker: 1, startMs: 1000, endMs: 1600),
                .init(speaker: 1, startMs: 1600, endMs: 1700),
            ],
            words: [
                .init(startMs: 0, endMs: 10),
                .init(startMs: 1010, endMs: 1020),
                .init(startMs: 0, endMs: 1700),
            ]
        ))
        #expect(unioned.nativeSpeakers == [0, 1, 1])
        #expect(unioned.candidateWordSpeakerIds == ["others~1", "others~2", "others~2"])

        // 6. ties-ignore-native-order (forward AND reversed turns)
        let tieTurns: [D24Diarization.Turn] = [
            .init(speaker: 1, startMs: 200, endMs: 300),
            .init(speaker: 8, startMs: 0, endMs: 100),
        ]
        let tieWords: [D24Diarization.WordSpan] = [
            .init(startMs: 0, endMs: 10),
            .init(startMs: 200, endMs: 210),
            .init(startMs: 50, endMs: 250),
            .init(startMs: 150, endMs: 150),
        ]
        for turns in [tieTurns, tieTurns.reversed()] {
            let res = try #require(D24Diarization.assignWords(groupId: "others", turns: turns, words: tieWords))
            #expect(res.nativeSpeakers == [8, 1, 8, 8])
            #expect(res.candidateWordSpeakerIds == ["others~1", "others~2", "others~1", "others~1"])
        }

        // 7. zero-length-word
        let zeroLen = try #require(D24Diarization.assignWords(
            groupId: "others",
            turns: [
                .init(speaker: 0, startMs: 0, endMs: 400),
                .init(speaker: 1, startMs: 900, endMs: 1400),
            ],
            words: [
                .init(startMs: 1000, endMs: 1200),
                .init(startMs: 0, endMs: 200),
                .init(startMs: 1200, endMs: 1200),
            ]
        ))
        #expect(zeroLen.nativeSpeakers == [1, 0, 1])
        #expect(zeroLen.candidateWordSpeakerIds == ["others~2", "others~1", "others~2"])
    }

    @Test func overlapTieBreaksByFirstEncounteredOverlappingTurnForReturningSpeaker() throws {
        // Turns: A [0, 1000), B [1000, 2000), A [2000, 3000).
        // A word spanning [1900, 2100) overlaps B by 100 ms (encountered first) and A by 100 ms
        // (encountered second). Equal overlap must pick B (the first overlapping turn encountered),
        // NOT A (the speaker with the earliest turn anywhere in the meeting).
        let turnsForward: [D24Diarization.Turn] = [
            .init(speaker: 0, startMs: 0, endMs: 1000),
            .init(speaker: 1, startMs: 1000, endMs: 2000),
            .init(speaker: 0, startMs: 2000, endMs: 3000),
        ]
        let turnsSwappedNative: [D24Diarization.Turn] = [
            .init(speaker: 9, startMs: 0, endMs: 1000),
            .init(speaker: 2, startMs: 1000, endMs: 2000),
            .init(speaker: 9, startMs: 2000, endMs: 3000),
        ]
        let words: [D24Diarization.WordSpan] = [
            .init(startMs: 100, endMs: 400),   // A
            .init(startMs: 1200, endMs: 1500), // B
            .init(startMs: 1900, endMs: 2100), // equal 100ms overlap with B [1000,2000) and A [2000,3000) -> B
            .init(startMs: 2200, endMs: 2600), // A
        ]

        for turns in [turnsForward, turnsForward.reversed()] {
            let res = try #require(D24Diarization.assignWords(groupId: "others", turns: turns, words: words))
            #expect(res.nativeSpeakers == [0, 1, 1, 0])
            #expect(res.candidateWordSpeakerIds == ["others~1", "others~2", "others~2", "others~1"])
        }
        for turns in [turnsSwappedNative, turnsSwappedNative.reversed()] {
            let res = try #require(D24Diarization.assignWords(groupId: "others", turns: turns, words: words))
            #expect(res.nativeSpeakers == [9, 2, 2, 9])
            #expect(res.candidateWordSpeakerIds == ["others~1", "others~2", "others~2", "others~1"])
        }
    }

    @Test func sharedD24NormalizeAndApplyGroupVectors() {
        // normalize-clamp-and-invalid
        let normalized = D24Diarization.normalizeTurns([
            .init(startSeconds: 1.2, endSeconds: 2.5, speaker: 1),
            .init(startSeconds: -0.5, endSeconds: 0.4, speaker: 0),
            .init(startSeconds: 9.0, endSeconds: 12.0, speaker: 0),
            .init(startSeconds: .nan, endSeconds: 1.0, speaker: 0),
            .init(startSeconds: 3.0, endSeconds: 3.0, speaker: 0),
            .init(startSeconds: 1.0, endSeconds: 2.0, speaker: -1),
            .init(startSeconds: 0.0, endSeconds: .infinity, speaker: 1),
            .init(startSeconds: -.infinity, endSeconds: 1.0, speaker: 1),
        ], durationMs: 10_000)
        #expect(normalized == [
            .init(speaker: 0, startMs: 0, endMs: 400),
            .init(speaker: 1, startMs: 1200, endMs: 2500),
            .init(speaker: 0, startMs: 9000, endMs: 10_000),
        ])

        // float32-truncate-not-round
        let truncated = D24Diarization.normalizeTurns([
            .init(startSeconds: 0.011, endSeconds: 1.01, speaker: 2),
        ], durationMs: 2000)
        #expect(truncated == [.init(speaker: 2, startMs: 10, endMs: 1009)])

        // numbering-from-turns-not-first-word
        let turns52: [D24Diarization.Turn] = [
            .init(speaker: 5, startMs: 0, endMs: 1000),
            .init(speaker: 2, startMs: 2000, endMs: 3000),
            .init(speaker: 5, startMs: 4000, endMs: 5000),
        ]
        let numbered = D24Diarization.applyGroup(
            groupId: "p",
            turns: turns52,
            words: [.init(startMs: 2100, endMs: 2500), .init(startMs: 4100, endMs: 4500)]
        )
        #expect(numbered.conclusive == true)
        #expect(numbered.nativeSpeakers == [2, 5])
        #expect(numbered.candidateWordSpeakerIds == ["p~2", "p~1"])
        #expect(numbered.wordSpeakerIds == ["p~2", "p~1"])
        #expect(numbered.voiceIds == ["p~1", "p~2"])

        // unused-first-voice-keeps-number-but-group-inconclusive
        let unusedFirst = D24Diarization.applyGroup(
            groupId: "p",
            turns: turns52,
            words: [.init(startMs: 2200, endMs: 2600)]
        )
        #expect(unusedFirst.conclusive == false)
        #expect(unusedFirst.nativeSpeakers == [2])
        #expect(unusedFirst.candidateWordSpeakerIds == ["p~2"])
        #expect(unusedFirst.wordSpeakerIds == ["p"])
        #expect(unusedFirst.voiceIds == ["p"])

        // one-voice-inconclusive
        let oneVoice = D24Diarization.applyGroup(
            groupId: "others",
            turns: [.init(speaker: 7, startMs: 0, endMs: 1000)],
            words: [.init(startMs: 0, endMs: 100), .init(startMs: 500, endMs: 600)]
        )
        #expect(oneVoice.conclusive == false)
        #expect(oneVoice.nativeSpeakers == [7, 7])
        #expect(oneVoice.candidateWordSpeakerIds == ["others~1", "others~1"])
        #expect(oneVoice.wordSpeakerIds == ["others", "others"])
        #expect(oneVoice.voiceIds == ["others"])
    }

    @Test func sharedD24GroupTracksAndRejoinVectors() {
        // source-track-id-off-on-group
        let offOn = D24Diarization.groupTracks(origin: "own", tracks: [
            .init(id: "mic", kind: "microphone", startOffsetMs: 0, frames: 240_000, sampleRate: 16_000),
            .init(id: "remote-first", kind: "remote", sourceTrackId: "remote-wire-1", startOffsetMs: 0, frames: 80_000, sampleRate: 16_000),
            .init(id: "remote-second", kind: "remote", sourceTrackId: "remote-wire-1", startOffsetMs: 10_000, frames: 80_000, sampleRate: 16_000),
        ])
        #expect(offOn == [
            .init(id: "me", tracks: ["mic"], eligible: false, durationMs: 15_000),
            .init(id: "track-remote-wire-1", tracks: ["remote-first", "remote-second"], eligible: true, durationMs: 15_000),
        ])

        // multi-remote-sfu-ineligible (D121)
        let multiRemote = D24Diarization.groupTracks(origin: "own", tracks: [
            .init(id: "mic", kind: "microphone", startOffsetMs: 0, frames: 16_000, sampleRate: 16_000),
            .init(id: "remote-a", kind: "remote", sourceTrackId: "remote-wire-1", startOffsetMs: 0, frames: 16_000, sampleRate: 16_000),
            .init(id: "remote-b", kind: "remote", sourceTrackId: "remote-wire-2", startOffsetMs: 0, frames: 16_000, sampleRate: 16_000),
        ])
        #expect(multiRemote.map(\.eligible) == [false, false, false])

        // dom-named-remote-ineligible (D121)
        let domNamed = D24Diarization.groupTracks(origin: "own", tracks: [
            .init(id: "mic", kind: "microphone", startOffsetMs: 0, frames: 16_000, sampleRate: 16_000),
            .init(id: "remote-alice", kind: "remote", sourceTrackId: "remote-wire-1", participantName: "Alice", labelSource: "dom", startOffsetMs: 0, frames: 16_000, sampleRate: 16_000),
        ])
        #expect(domNamed.map(\.eligible) == [false, false])

        // dom-named-later-span-remote-ineligible (D121)
        let domLater = D24Diarization.groupTracks(origin: "own", tracks: [
            .init(id: "mic", kind: "microphone", startOffsetMs: 0, frames: 240_000, sampleRate: 16_000),
            .init(id: "remote-first", kind: "remote", sourceTrackId: "remote-wire-1", startOffsetMs: 0, frames: 80_000, sampleRate: 16_000),
            .init(id: "remote-second", kind: "remote", sourceTrackId: "remote-wire-1", participantName: "Alice", labelSource: "dom", startOffsetMs: 10_000, frames: 80_000, sampleRate: 16_000),
        ])
        #expect(domLater == [
            .init(id: "me", tracks: ["mic"], eligible: false, durationMs: 15_000),
            .init(id: "track-remote-wire-1", tracks: ["remote-first", "remote-second"], eligible: false, durationMs: 15_000),
        ])

        // multi-remote-keeps-system-eligible (D121)
        let multiWithSys = D24Diarization.groupTracks(origin: "own", tracks: [
            .init(id: "mic", kind: "microphone", startOffsetMs: 0, frames: 16_000, sampleRate: 16_000),
            .init(id: "system", kind: "system", startOffsetMs: 0, frames: 16_000, sampleRate: 16_000),
            .init(id: "remote-a", kind: "remote", sourceTrackId: "remote-wire-1", startOffsetMs: 0, frames: 16_000, sampleRate: 16_000),
            .init(id: "remote-b", kind: "remote", sourceTrackId: "remote-wire-2", startOffsetMs: 0, frames: 16_000, sampleRate: 16_000),
        ])
        #expect(multiWithSys.map(\.eligible) == [false, true, false, false])

        // room-microphone-only
        let roomMic = D24Diarization.groupTracks(origin: "own", tracks: [
            .init(id: "mic", kind: "microphone", startOffsetMs: 0, frames: 16_000, sampleRate: 16_000),
        ])
        #expect(roomMic == [.init(id: "me", tracks: ["mic"], eligible: true, durationMs: 1000)])

        // native-system-and-whole-tab-eligible
        let systemAndTab = D24Diarization.groupTracks(origin: "own", tracks: [
            .init(id: "system", kind: "system", startOffsetMs: 0, frames: 16_000, sampleRate: 16_000),
            .init(id: "tab", kind: "tab", startOffsetMs: 0, frames: 16_000, sampleRate: 16_000),
            .init(id: "media", kind: "media", startOffsetMs: 0, frames: 16_000, sampleRate: 16_000),
            .init(id: "application", kind: "application", startOffsetMs: 0, frames: 16_000, sampleRate: 16_000),
        ])
        #expect(systemAndTab.map(\.id) == ["others", "track-tab", "track-media", "track-application"])
        #expect(systemAndTab.allSatisfy { $0.eligible })

        // received-stream-eligible
        let received = D24Diarization.groupTracks(origin: "received", tracks: [
            .init(id: "original", kind: "original", startOffsetMs: 0, frames: 16_000, sampleRate: 16_000),
        ])
        #expect(received == [.init(id: "track-original", tracks: ["original"], eligible: true, durationMs: 1000)])

        // rejoin-leading-silence-sum-and-short-input
        let rejoined = D24Diarization.rejoinPCM([
            .init(startOffsetMs: 1, sampleRate: 16_000, pcm: [32767, -32768, 16384, -16384]),
            .init(startOffsetMs: 1, sampleRate: 16_000, pcm: [1, 0, 16384, 16384]),
        ])
        #expect(rejoined.sampleRate == 16_000)
        #expect(rejoined.samples == [Float](repeating: 0, count: 16) + [1.0, -1.0, 1.0, 0.0])
        #expect(rejoined.durationMs == 1)
        #expect(rejoined.invokeModel == false)
        #expect(rejoined.turns.isEmpty)
    }

    @Test func diarizationSpanIndexFollowsChronologicalTieBreakAndUnrestrictedNearestFallback() {
        // Mirror `ties-ignore-native-order` at 16 kHz (16 samples/ms).
        let spans = [
            LiveDiarizationSpan(startSample: 0, endSample: 1_600, speakerCluster: 8),
            LiveDiarizationSpan(startSample: 3_200, endSample: 4_800, speakerCluster: 1),
        ]
        let index = MeetingTranscriber.DiarizationSpanIndex(sortedSpans: spans)
        let map: [Int32: String] = [8: "others~1", 1: "others~2"]

        // Equal overlap (50..250 ms = 800..4000 samples): speaker 8 appeared chronologically first.
        #expect(index.resolveSpeakerID(range: 800..<4_000, clusterMap: map, fallback: "others") == "others~1")

        // Word far beyond 500 ms after the last turn (e.g. 5 s later) still resolves to nearest turn, not fallback.
        #expect(index.resolveSpeakerID(range: 80_000..<81_600, clusterMap: map, fallback: "others") == "others~2")
    }

    // MARK: - End-to-End Grouped Finalization, Rejoin & Inconclusive Preservation

    @Test func finalDiarizationGroupsBrowserReconnectsAndMultipleSystemTracksAndPersistsCanonicalTurns() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("zirmeto-d24-group-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let speech = Self.makePCM16Speech(seconds: 0.5, freqHz: nil)
            + Self.makePCM16Speech(seconds: 1.5, freqHz: 260)
            + Self.makePCM16Speech(seconds: 0.5, freqHz: nil)

        // Two browser reconnect spans sharing `sourceTrackId: "remote-wire-1"`, plus two system tracks.
        let meetingDir = try Self.makeSavedMeeting(in: root, tracks: [
            (id: "remote-1", kind: "remote", sourceTrackId: "remote-wire-1", label: "track-a", labelSource: "browser", startOffsetMs: 0, pcm: speech),
            (id: "remote-2", kind: "remote", sourceTrackId: "remote-wire-1", label: "track-b", labelSource: "browser", startOffsetMs: 4_000, pcm: speech),
            (id: "sys-1", kind: "system", sourceTrackId: nil, label: "System 1", labelSource: "device", startOffsetMs: 0, pcm: speech),
            (id: "sys-2", kind: "system", sourceTrackId: nil, label: "System 2", labelSource: "device", startOffsetMs: 4_000, pcm: speech),
        ])

        // Each group's timeline-aligned audio spans [0, 6.5 s) = 104_000 samples.
        // Assign cluster 9 to [0, 3.0 s) and cluster 2 to [3.5 s, 6.5 s).
        let diarizer = StubDiarizer { samples in
            guard samples.count >= 64_000 else { return [] }
            return [
                LiveDiarizationSpan(startSample: 0, endSample: 48_000, speakerCluster: 9),
                LiveDiarizationSpan(startSample: 56_000, endSample: samples.count, speakerCluster: 2),
            ]
        }

        try MeetingTranscriber.run(
            directory: meetingDir,
            detector: FixedSpeechDetector(),
            model: "test-model",
            modelIdentity: "test-model@1",
            initialETA: 0.1,
            me: "Me",
            others: "The others",
            uiLanguage: .en,
            diarization: MeetingTranscriber.FinalDiarizationContext(diarizer: diarizer),
            recognize: { samples in
                let dur = Double(samples.count) / 16_000.0
                return WhistleTranscript(
                    text: "hello",
                    language: "en",
                    words: [.init(word: "hello", start: 0.1, end: min(dur, 0.6), probability: 0.99)]
                )
            }
        )

        // Diarizer was invoked ONCE per group (2 groups total: `track-remote-wire-1` and `others`),
        // NOT once per WAV (4 WAVs), with full timeline-aligned 6.5 s group audio (104_000 samples).
        #expect(diarizer.invocationSampleCounts == [104_000, 104_000])

        let transcriptData = try Data(contentsOf: meetingDir.appendingPathComponent("transcript.json"))
        let transcriptJSON = try #require(JSONSerialization.jsonObject(with: transcriptData) as? [String: Any])
        let items = try #require(transcriptJSON["items"] as? [[String: Any]])
        let speakerIDs = Set(items.compactMap { $0["speaker"] as? String })
        #expect(speakerIDs == Set([
            "track-remote-wire-1~1",
            "track-remote-wire-1~2",
            "others~1",
            "others~2",
        ]))

        // Canonical `speaker-turns.json` is persisted with both grouped entries.
        let turnsDoc = try #require(D24Diarization.SpeakerTurnsDocument.load(from: meetingDir))
        #expect(turnsDoc.format == D24Diarization.SpeakerTurnsDocument.formatVersion)
        #expect(turnsDoc.groups.map(\.id) == ["track-remote-wire-1", "others"])
        #expect(turnsDoc.groups.allSatisfy { $0.durationMs == 6500 && $0.turns.count == 2 })
    }

    @Test(arguments: [true, false], [1, 16])
    func importShowsLastWordsBeforeSpeakerWork(hasSpeakers: Bool, batchSize: Int) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let audio = Self.makePCM16Speech(seconds: 1.5, freqHz: 260)
            + Self.makePCM16Speech(seconds: 1.5, freqHz: nil)
            + Self.makePCM16Speech(seconds: 1.5, freqHz: 440)
        let source = try Self.makeSavedMeeting(in: root, tracks: [
            (id: "sys", kind: "system", sourceTrackId: nil, label: "System", labelSource: "device", startOffsetMs: 0, pcm: audio),
        ])
        let files = try FileManager.default.contentsOfDirectory(at: source, includingPropertiesForKeys: nil)
        let wav = try #require(files.first { $0.pathExtension == "wav" })
        let library = root.appendingPathComponent("imports")
        let imported = try ReceivedAudioImport.copy(wav, into: library)
        var beforeSpeakers: [LibraryTranscriptItem] = []
        let diarizer = StubDiarizer { samples in
            let running = try? LibraryScanner(root: library).scan().meetings.first
            beforeSpeakers = running?.transcriptItems ?? []
            #expect(running?.state.transcript == .running)
            #expect(running?.transcriptItems.count == 20)
            #expect(running?.transcriptItems.last?.text == "part2word9")
            return [
                LiveDiarizationSpan(startSample: 0, endSample: samples.count / 2, speakerCluster: 0),
                LiveDiarizationSpan(startSample: samples.count / 2, endSample: samples.count, speakerCluster: 1),
            ]
        }
        let context = MeetingTranscriber.FinalDiarizationContext(diarizer: diarizer)
        var writes = 0
        var part = 0
        try MeetingTranscriber.run(
            directory: imported.folder, detector: FixedSpeechDetector(), model: "parakeet", initialETA: 0.1,
            diarization: hasSpeakers ? context : nil, diarizationConcurrency: .sequential,
            runningPublishThrottle: .init(minIntervalSeconds: .infinity, maxSegments: batchSize),
            sidecarWritten: { writes += 1 },
            recognize: { _ in
                part += 1
                let words = (0..<10).map { index in
                    let start = 0.3 + Double(index) * 0.1
                    return WhistleTranscript.Word(word: "part\(part)word\(index)", start: start, end: start + 0.08, probability: 1)
                }
                return WhistleTranscript(text: words.map(\.word).joined(separator: " "), language: "en", words: words)
            }
        )
        #expect(part == 2)
        // Baseline, first segment, optional final running publish, completion.
        let expectedWrites = (batchSize == 1 || hasSpeakers) ? 4 : 3
        #expect(writes == expectedWrites)
        #expect(diarizer.invocationSampleCounts.count == (hasSpeakers ? 1 : 0))
        let done = try #require(LibraryScanner(root: library).scan().meetings.first)
        #expect(done.state.transcript == .done)
        #expect(done.transcriptItems.count == 20)
        #expect(done.transcriptItems.last?.text == "part2word9")
        if hasSpeakers {
            #expect(beforeSpeakers.map(\.text) == done.transcriptItems.map(\.text))
            #expect(beforeSpeakers.map(\.startMs) == done.transcriptItems.map(\.startMs))
            #expect(beforeSpeakers.map(\.endMs) == done.transcriptItems.map(\.endMs))
        }
        #expect(Set(done.transcriptItems.map(\.speaker)).count == (hasSpeakers ? 2 : 1))
    }

    @Test func soloMicrophoneSingleSpeakerRetainsMeIdentityWhenDiarizationIsInconclusive() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("zirmeto-d24-solo-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let speech = Self.makePCM16Speech(seconds: 0.5, freqHz: nil)
            + Self.makePCM16Speech(seconds: 1.5, freqHz: 240)
            + Self.makePCM16Speech(seconds: 0.5, freqHz: nil)
        let meetingDir = try Self.makeSavedMeeting(in: root, tracks: [
            (id: "mic", kind: "microphone", sourceTrackId: nil, label: "Mic", labelSource: "device", startOffsetMs: 0, pcm: speech),
        ])

        // Diarizer returns a single voice across the solo mic recording -> D24 inconclusive rule must retain `me` / "Me".
        let diarizer = StubDiarizer { samples in
            [LiveDiarizationSpan(startSample: 0, endSample: samples.count, speakerCluster: 0)]
        }

        try MeetingTranscriber.run(
            directory: meetingDir,
            detector: FixedSpeechDetector(),
            model: "test-model",
            modelIdentity: "test-model@1",
            initialETA: 0.1,
            me: "Me",
            others: "The others",
            uiLanguage: .en,
            diarization: MeetingTranscriber.FinalDiarizationContext(diarizer: diarizer),
            recognize: { samples in
                let dur = Double(samples.count) / 16_000.0
                return WhistleTranscript(
                    text: "solo note",
                    language: "en",
                    words: [
                        .init(word: "solo", start: 0.1, end: min(0.4, dur * 0.4), probability: 0.99),
                        .init(word: "note", start: min(0.5, dur * 0.5), end: min(dur, 0.9), probability: 0.99),
                    ]
                )
            }
        )

        let transcriptJSON = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: meetingDir.appendingPathComponent("transcript.json"))) as? [String: Any])
        let items = try #require(transcriptJSON["items"] as? [[String: Any]])
        #expect(!items.isEmpty)
        #expect(Set(items.compactMap { $0["speaker"] as? String }) == Set(["me"]))

        let meta = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: meetingDir.appendingPathComponent("meeting.json"))) as? [String: Any])
        let speakers = try #require(meta["speakers"] as? [[String: Any]])
        let meEntry = try #require(speakers.first { ($0["id"] as? String) == "me" })
        #expect(meEntry["name"] as? String == "Me")
        #expect(meEntry["provenance"] as? String == "source")
        #expect(speakers.contains { ($0["id"] as? String)?.hasPrefix("me~") == true } == false)
    }

    // MARK: - Mid-Recording Saved-Voice Rename & Forget Refresh

    @Test func savedVoiceRenameAndForgetDuringRecordingRefreshesLiveAndFinalPublication() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("zirmeto-d24-voices-\(UUID().uuidString)", isDirectory: true)
        let voicesDir = root.appendingPathComponent("voices", isDirectory: true)
        try FileManager.default.createDirectory(at: voicesDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let store = SavedVoicesStore(directory: voicesDir)
        let snap0 = try await store.snapshot()
        let aliceClip = VoiceClip(meeting: UUID().uuidString, speaker: "others~1", startMs: 0, endMs: 5000)
        let voiceId = try await store.enroll(
            name: "Alice",
            embedding: Self.unitVector(axis: 0),
            seconds: 5.0,
            generation: snap0.generation,
            clip: aliceClip
        )
        let snap1 = try await store.snapshot()
        let aliceVoice = try #require(snap1.voices.first { $0.id == voiceId })

        let diarizer = StubDiarizer { samples in
            let mid = samples.count / 2
            return [
                LiveDiarizationSpan(startSample: 0, endSample: mid, speakerCluster: 0),
                LiveDiarizationSpan(startSample: mid, endSample: samples.count, speakerCluster: 1),
            ]
        }
        // Distinguish speaker 0 (low energy / 250 Hz -> axis 0, matches Alice) from speaker 1 (high energy / 380 Hz -> axis 1, unnamed).
        let voiceBackend = StubVoiceBackend { clip in
            let avgAbs = clip.reduce(Float(0)) { $0 + abs($1) } / Float(max(1, clip.count))
            // For sine waves in finalization, distinguish by zero-crossing rate; for constant test clips, by amplitude.
            var zeroCrossings = 0
            for i in 1..<clip.count {
                if (clip[i - 1] < 0 && clip[i] >= 0) || (clip[i - 1] >= 0 && clip[i] < 0) {
                    zeroCrossings += 1
                }
            }
            if zeroCrossings > 10 {
                let approxFreqHz = Double(zeroCrossings) * 16_000.0 / (2.0 * Double(clip.count))
                return approxFreqHz < 500.0 ? Self.unitVector(axis: 0) : Self.unitVector(axis: 1)
            }
            return avgAbs < 0.4 ? Self.unitVector(axis: 0) : Self.unitVector(axis: 1)
        }
        let config = LiveDiarizationConfig(
            windowSamples: 32_000,
            stepSamples: 16_000,
            minCleanSpeechSamplesForVoiceMatch: 16_000,
            maxVoiceClipSamples: 64_000
        )

        // 1. Live coordinator created via WorkerDiarizationSupport.Loaded matches "Alice" initially.
        let loaded = WorkerDiarizationSupport.Loaded(
            diarizer: diarizer,
            voiceBackend: voiceBackend,
            savedVoices: [aliceVoice],
            voicesDirectory: voicesDir,
            config: config
        )
        let coordinator = loaded.makeCoordinator(uiLanguage: .en)
        let liveSamples = [Float](repeating: 0.2, count: 16_000) + [Float](repeating: 0.6, count: 16_000)
        let initialUpdates = coordinator.appendSamples(liveSamples, for: "sys", sheddingLevel: .full)
        let aliceLive = try #require(initialUpdates.first { $0.provenance == .auto })
        #expect(aliceLive.name == "Alice")
        #expect(aliceLive.voiceId == voiceId)

        // 2. User renames "Alice" -> "Alice Smith" during recording.
        try await store.rename(voiceId, to: "Alice Smith")
        let renameUpdates = coordinator.refreshSavedVoices()
        let renamedLive = try #require(renameUpdates.first { $0.id == aliceLive.id })
        #expect(renamedLive.name == "Alice Smith")
        #expect(renamedLive.provenance == .auto)

        // 3. Finalization context constructed before the rename still reads current store -> publishes "Alice Smith".
        let speech = Self.makePCM16Speech(seconds: 0.5, freqHz: nil)
            + Self.makePCM16Speech(seconds: 5.0, freqHz: 200)
            + Self.makePCM16Speech(seconds: 1.0, freqHz: nil)
            + Self.makePCM16Speech(seconds: 5.0, freqHz: 1200)
            + Self.makePCM16Speech(seconds: 0.5, freqHz: nil)
        let renamedMeetingDir = try Self.makeSavedMeeting(in: root, tracks: [
            (id: "sys", kind: "system", sourceTrackId: nil, label: "System", labelSource: "device", startOffsetMs: 0, pcm: speech),
        ])
        let finalCtxWithStaleInitial = loaded.makeFinalContext(liveSnapshots: [:])
        try MeetingTranscriber.run(
            directory: renamedMeetingDir,
            detector: FixedSpeechDetector(),
            model: "test-model",
            modelIdentity: "test-model@1",
            initialETA: 0.1,
            me: "Me",
            others: "The others",
            uiLanguage: .en,
            diarization: finalCtxWithStaleInitial,
            recognize: { samples in
                let dur = Double(samples.count) / 16_000.0
                return WhistleTranscript(text: "hello", language: "en", words: [.init(word: "hello", start: 0.0, end: dur, probability: 0.99)])
            }
        )
        let renamedMeta = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: renamedMeetingDir.appendingPathComponent("meeting.json"))) as? [String: Any])
        let renamedSpeakers = try #require(renamedMeta["speakers"] as? [[String: Any]])
        #expect(renamedSpeakers.contains { ($0["name"] as? String) == "Alice Smith" && ($0["provenance"] as? String) == "recognised" })
        #expect(renamedSpeakers.contains { ($0["name"] as? String) == "Alice" } == false)

        // 4. User forgets "Alice Smith" during recording -> live speaker reverts to provisional "Speaker 1"
        //    and final publication no longer publishes the forgotten name.
        try await store.forget(voiceId)
        let forgetUpdates = coordinator.refreshSavedVoices()
        let revertedLive = try #require(forgetUpdates.first { $0.id == aliceLive.id })
        #expect(revertedLive.provenance == .provisional)
        #expect(revertedLive.voiceId == nil)
        #expect(revertedLive.name == "Speaker 1")

        let forgottenMeetingDir = try Self.makeSavedMeeting(in: root, tracks: [
            (id: "sys", kind: "system", sourceTrackId: nil, label: "System", labelSource: "device", startOffsetMs: 0, pcm: speech),
        ])
        try MeetingTranscriber.run(
            directory: forgottenMeetingDir,
            detector: FixedSpeechDetector(),
            model: "test-model",
            modelIdentity: "test-model@1",
            initialETA: 0.1,
            me: "Me",
            others: "The others",
            uiLanguage: .en,
            diarization: finalCtxWithStaleInitial,
            recognize: { samples in
                let dur = Double(samples.count) / 16_000.0
                return WhistleTranscript(text: "hello", language: "en", words: [.init(word: "hello", start: 0.0, end: dur, probability: 0.99)])
            }
        )
        let forgottenMeta = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: forgottenMeetingDir.appendingPathComponent("meeting.json"))) as? [String: Any])
        let forgottenSpeakers = try #require(forgottenMeta["speakers"] as? [[String: Any]])
        #expect(forgottenSpeakers.contains { ($0["provenance"] as? String) == "recognised" } == false)
    }

    // MARK: - Finding 1: ParakeetEngine float32 -> D24 Normalization Conformance

    @Test func parakeetBackendConversionPreservesFloat32TruncationForD24WordAttribution() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("zirmeto-d24-f32-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        // Native float32 0.35 is 0.3499999940395355..., so D24 truncation produces 349 ms,
        // NOT 350 ms (which sample rounding `round(0.35 * 16000) = 5600 -> 5600 * 1000 / 16000 = 350` produced).
        let boundary = Double(Float(0.35))
        let rawSherpaSpans = [
            SherpaDiarizationSpan(startSeconds: Double(Float(0.0)), endSeconds: boundary, speakerIndex: 0),
            SherpaDiarizationSpan(startSeconds: boundary, endSeconds: Double(Float(1.0)), speakerIndex: 1),
        ]
        let converted = NemotronDiarizationEngine.convertToLiveSpans(rawSherpaSpans, sampleCount: 16_000)
        let normalized = D24Diarization.normalizeSpans(converted, durationMs: 1_000)
        #expect(normalized == [
            D24Diarization.Turn(speaker: 0, startMs: 0, endMs: 349),
            D24Diarization.Turn(speaker: 1, startMs: 349, endMs: 1_000),
        ])

        // A word spanning 300–400 ms has 49 ms overlap with speaker 0 and 51 ms with speaker 1 -> `others~2`.
        // Sample rounding (350 ms) would produce a 50/50 tie and misattribute it to `others~1`.
        let directApplied = D24Diarization.applyGroup(
            groupId: "others",
            turns: normalized,
            words: [
                .init(startMs: 100, endMs: 200),
                .init(startMs: 300, endMs: 400),
                .init(startMs: 600, endMs: 700),
            ]
        )
        #expect(directApplied.conclusive)
        #expect(directApplied.wordSpeakerIds == ["others~1", "others~2", "others~2"])

        // End-to-end through MeetingTranscriber.run using the exact backend conversion path.
        // Use 1.5 s (> 32 D56 32 ms frames) so the track is not classified as silent.
        let pcm = Self.makePCM16Speech(seconds: 1.5, freqHz: 440)
        let meetingDir = try Self.makeSavedMeeting(in: root, tracks: [
            (id: "sys", kind: "system", sourceTrackId: nil, label: "System", labelSource: "device", startOffsetMs: 0, pcm: pcm),
        ])
        let diarizer = StubDiarizer { samples in
            NemotronDiarizationEngine.convertToLiveSpans(
                [
                    SherpaDiarizationSpan(startSeconds: Double(Float(0.0)), endSeconds: boundary, speakerIndex: 0),
                    SherpaDiarizationSpan(startSeconds: boundary, endSeconds: Double(Float(1.5)), speakerIndex: 1),
                ],
                sampleCount: samples.count
            )
        }
        let ctx = MeetingTranscriber.FinalDiarizationContext(
            diarizer: diarizer,
            config: LiveDiarizationConfig(minDurationOnSeconds: 0.3, minDurationOffSeconds: 0.5)
        )
        try MeetingTranscriber.run(
            directory: meetingDir,
            detector: FixedSpeechDetector(),
            model: "test-model",
            modelIdentity: "test-model@1",
            initialETA: 0.1,
            me: "Me",
            others: "The others",
            uiLanguage: .en,
            diarization: ctx,
            recognize: { _ in
                WhistleTranscript(text: "one boundary two", language: "en", words: [
                    .init(word: "one", start: 0.1, end: 0.2, probability: 0.99),
                    .init(word: "boundary", start: 0.3, end: 0.4, probability: 0.99),
                    .init(word: "two", start: 0.6, end: 0.7, probability: 0.99),
                ])
            }
        )

        let turnsDoc = try #require(D24Diarization.SpeakerTurnsDocument.load(from: meetingDir))
        #expect(turnsDoc.groups.first?.turns == [
            D24Diarization.Turn(speaker: 0, startMs: 0, endMs: 349),
            D24Diarization.Turn(speaker: 1, startMs: 349, endMs: 1_500),
        ])
        struct Sidecar: Decodable { let items: [LibraryTranscriptItem] }
        let sidecar = try JSONDecoder().decode(Sidecar.self, from: Data(contentsOf: meetingDir.appendingPathComponent("transcript.json")))
        let boundaryWord = try #require(sidecar.items.first { $0.text == "boundary" })
        #expect(boundaryWord.speaker == "others~2")
    }

    // MARK: - Finding 2: Stored Turns PCM SHA-256 Validation & Legacy Invalidation

    @Test func storedTurnsValidateGroupedPCMSha256AndInvalidateLegacyEntries() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("zirmeto-d24-pcm-cache-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let audioA = Self.makePCM16Speech(seconds: 2.0, freqHz: 220)
        let audioB = Self.makePCM16Speech(seconds: 2.0, freqHz: 880)
        #expect(audioA.count == audioB.count)
        #expect(audioA != audioB)

        let meetingDir = try Self.makeSavedMeeting(in: root, tracks: [
            (id: "sys", kind: "system", sourceTrackId: nil, label: "System", labelSource: "device", startOffsetMs: 0, pcm: audioA),
        ])

        final class CountingDiarizer: LiveDiarizerBackend, @unchecked Sendable {
            let modelIdentity = "nemotron-3-diarization-int8@cache-test"
            var callCount = 0
            var swapped = false
            func diarize(samples: [Float]) throws -> [LiveDiarizationSpan] {
                callCount += 1
                let mid = samples.count / 2
                if swapped {
                    return [
                        LiveDiarizationSpan(startSample: 0, endSample: mid, speakerCluster: 1),
                        LiveDiarizationSpan(startSample: mid, endSample: samples.count, speakerCluster: 0),
                    ]
                }
                return [
                    LiveDiarizationSpan(startSample: 0, endSample: mid, speakerCluster: 0),
                    LiveDiarizationSpan(startSample: mid, endSample: samples.count, speakerCluster: 1),
                ]
            }
        }

        func resetTranscriptToQueued(_ dir: URL) throws {
            let metaURL = dir.appendingPathComponent("meeting.json")
            let rawData = try Data(contentsOf: metaURL)
            let parsed = try JSONSerialization.jsonObject(with: rawData)
            var obj = try #require(parsed as? [String: Any])
            obj["transcript"] = ["status": "queued", "model": NSNull(), "reference": NSNull()]
            let data = try JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])
            try data.write(to: metaURL, options: .atomic)
        }

        let diarizer = CountingDiarizer()
        let config = LiveDiarizationConfig(minDurationOnSeconds: 0.3, minDurationOffSeconds: 0.5)
        let ctx = MeetingTranscriber.FinalDiarizationContext(diarizer: diarizer, config: config)
        let recognize: ([Float]) -> WhistleTranscript = { _ in
            WhistleTranscript(text: "first second", language: "en", words: [
                .init(word: "first", start: 0.2, end: 0.5, probability: 0.99),
                .init(word: "second", start: 1.2, end: 1.5, probability: 0.99),
            ])
        }

        // 1. Initial run populates `speaker-turns.json` with `inputSHA256`.
        try MeetingTranscriber.run(
            directory: meetingDir, detector: FixedSpeechDetector(), model: "test-model",
            modelIdentity: "test-model@1", initialETA: 0.1, uiLanguage: .en, diarization: ctx, recognize: recognize
        )
        #expect(diarizer.callCount == 1)
        let docA = try #require(D24Diarization.SpeakerTurnsDocument.load(from: meetingDir))
        let shaA = try #require(docA.groups.first?.inputSHA256)
        #expect(shaA.count == 64)

        // 2. Re-run with identical audio hits cache (diarizer NOT called again).
        try resetTranscriptToQueued(meetingDir)
        try MeetingTranscriber.run(
            directory: meetingDir, detector: FixedSpeechDetector(), model: "test-model",
            modelIdentity: "test-model@1", initialETA: 0.1, uiLanguage: .en, diarization: ctx, recognize: recognize
        )
        #expect(diarizer.callCount == 1)

        // 3. Replace WAV payload with DIFFERENT audio of the EXACT same duration -> cache MUST miss!
        let wavURL = try #require(
            FileManager.default.contentsOfDirectory(at: meetingDir, includingPropertiesForKeys: nil)
                .first { $0.pathExtension == "wav" }
        )
        let originalWav = try Data(contentsOf: wavURL)
        var replacedWav = Data(originalWav.prefix(44))
        replacedWav.append(audioB)
        try replacedWav.write(to: wavURL, options: .atomic)
        diarizer.swapped = true
        try resetTranscriptToQueued(meetingDir)
        try MeetingTranscriber.run(
            directory: meetingDir, detector: FixedSpeechDetector(), model: "test-model",
            modelIdentity: "test-model@1", initialETA: 0.1, uiLanguage: .en, diarization: ctx, recognize: recognize
        )
        #expect(diarizer.callCount == 2)
        let docB = try #require(D24Diarization.SpeakerTurnsDocument.load(from: meetingDir))
        let shaB = try #require(docB.groups.first?.inputSHA256)
        #expect(shaB != shaA)
        #expect(docB.groups.first?.turns.first?.speaker == 1)

        // 4. Legacy `speaker-turns.json` without `inputSHA256` MUST be invalidated and re-diarized.
        let legacyDoc = D24Diarization.SpeakerTurnsDocument(
            model: diarizer.modelIdentity,
            params: .init(minDurationOn: 0.3, minDurationOff: 0.5),
            groups: [.init(id: "others", durationMs: 2_000, inputSHA256: nil, turns: docA.groups[0].turns)]
        )
        try legacyDoc.saveAtomically(to: meetingDir)
        try resetTranscriptToQueued(meetingDir)
        try MeetingTranscriber.run(
            directory: meetingDir, detector: FixedSpeechDetector(), model: "test-model",
            modelIdentity: "test-model@1", initialETA: 0.1, uiLanguage: .en, diarization: ctx, recognize: recognize
        )
        #expect(diarizer.callCount == 3)
        let refreshedDoc = try #require(D24Diarization.SpeakerTurnsDocument.load(from: meetingDir))
        #expect(refreshedDoc.groups.first?.inputSHA256 == shaB)
    }

    // MARK: - Finding 3: D56 `voiceSource` Identity Stamp & Re-Diarization Reset

    @Test func rediarizationResetsNamesAndMergesWhenVoicesReorderButPreservesUnchangedIdentities() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("zirmeto-d56-rediarize-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let pcm = Self.makePCM16Speech(seconds: 3.0, freqHz: 330)
        let meetingDir = try Self.makeSavedMeeting(in: root, tracks: [
            (id: "sys", kind: "system", sourceTrackId: nil, label: "System", labelSource: "device", startOffsetMs: 0, pcm: pcm),
        ])

        final class ReorderableDiarizer: LiveDiarizerBackend, @unchecked Sendable {
            let modelIdentity = "nemotron-3-diarization-int8@d56-test"
            var reordered = false
            func diarize(samples: [Float]) throws -> [LiveDiarizationSpan] {
                let s1 = samples.count / 3
                let s2 = (samples.count * 2) / 3
                if !reordered {
                    // Speaker 0 speaks [0, 1s] and [2s, 3s]; Speaker 1 speaks [1s, 2s].
                    // -> others~1 = speaker 0, others~2 = speaker 1.
                    return [
                        LiveDiarizationSpan(startSample: 0, endSample: s1, speakerCluster: 0),
                        LiveDiarizationSpan(startSample: s1, endSample: s2, speakerCluster: 1),
                        LiveDiarizationSpan(startSample: s2, endSample: samples.count, speakerCluster: 0),
                    ]
                } else {
                    // Re-diarization shifts turn boundaries / reorders voices:
                    // -> others~1 now covers [0, 2s] and others~2 covers [2s, 3s].
                    return [
                        LiveDiarizationSpan(startSample: 0, endSample: s2, speakerCluster: 1),
                        LiveDiarizationSpan(startSample: s2, endSample: samples.count, speakerCluster: 0),
                    ]
                }
            }
        }

        let diarizer = ReorderableDiarizer()
        let config = LiveDiarizationConfig(minDurationOnSeconds: 0.3, minDurationOffSeconds: 0.5)
        let ctx = MeetingTranscriber.FinalDiarizationContext(diarizer: diarizer, config: config)
        let recognize: ([Float]) -> WhistleTranscript = { _ in
            WhistleTranscript(text: "one two three", language: "en", words: [
                .init(word: "one", start: 0.2, end: 0.5, probability: 0.99),
                .init(word: "two", start: 1.2, end: 1.5, probability: 0.99),
                .init(word: "three", start: 2.2, end: 2.5, probability: 0.99),
            ])
        }

        // 1. Initial diarization stamps `voiceSource` on `others~1` and `others~2`.
        try MeetingTranscriber.run(
            directory: meetingDir, detector: FixedSpeechDetector(), model: "test-model",
            modelIdentity: "test-model@1", initialETA: 0.1, uiLanguage: .en, diarization: ctx, recognize: recognize
        )
        let metaURL = meetingDir.appendingPathComponent("meeting.json")
        var meta1 = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: metaURL)) as? [String: Any])
        var speakers1 = try #require(meta1["speakers"] as? [[String: Any]])
        let spk1Initial = try #require(speakers1.first { ($0["id"] as? String) == "others~1" })
        let spk2Initial = try #require(speakers1.first { ($0["id"] as? String) == "others~2" })
        let vs1Initial = try #require(D24Diarization.VoiceSource(json: spk1Initial["voiceSource"]))
        let vs2Initial = try #require(D24Diarization.VoiceSource(json: spk2Initial["voiceSource"]))
        // G12/D56: one canonical group-level stamp shared by every `<group>~n` voice in the group.
        #expect(vs1Initial == vs2Initial)
        #expect(vs1Initial.turnsSHA256 == "2c548774aa3780edc876b01d223521be13676c7da28ddaf1d6d4071adec8f443")

        // 2. User names `others~1` -> "Alice", `others~2` -> "Bob", and adds a merge entry.
        for i in speakers1.indices {
            if (speakers1[i]["id"] as? String) == "others~1" {
                speakers1[i]["name"] = "Alice"
                speakers1[i]["provenance"] = "user"
            } else if (speakers1[i]["id"] as? String) == "others~2" {
                speakers1[i]["name"] = "Bob"
                speakers1[i]["provenance"] = "user"
            }
        }
        meta1["speakers"] = speakers1
        meta1["speakerMerges"] = [["from": "others~2", "into": "others~1"]]
        meta1["transcript"] = ["status": "queued", "model": NSNull(), "reference": NSNull()]
        try JSONSerialization.data(withJSONObject: meta1, options: [.sortedKeys]).write(to: metaURL, options: .atomic)

        // 3. Re-run with unchanged turns (even after deleting speaker-turns.json to force re-diarization):
        //    identical `voiceSource` MUST preserve user names and merges!
        let turnsFile = meetingDir.appendingPathComponent("speaker-turns.json")
        #expect(FileManager.default.fileExists(atPath: turnsFile.path))
        try FileManager.default.removeItem(at: turnsFile)
        try MeetingTranscriber.run(
            directory: meetingDir, detector: FixedSpeechDetector(), model: "test-model",
            modelIdentity: "test-model@1", initialETA: 0.1, uiLanguage: .en, diarization: ctx, recognize: recognize
        )
        var meta2 = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: metaURL)) as? [String: Any])
        let speakers2 = try #require(meta2["speakers"] as? [[String: Any]])
        #expect(speakers2.first { ($0["id"] as? String) == "others~1" }?["name"] as? String == "Alice")
        #expect(speakers2.first { ($0["id"] as? String) == "others~2" }?["name"] as? String == "Bob")
        #expect((meta2["speakerMerges"] as? [[String: Any]])?.count == 1)

        // 4. Re-diarize with reordered voices (cache miss): `voiceSource.turnsSHA256` changes ->
        //    existing user names "Alice"/"Bob" and `speakerMerges` MUST be reset, and `voiceSource` updated!
        diarizer.reordered = true
        #expect(FileManager.default.fileExists(atPath: turnsFile.path))
        try FileManager.default.removeItem(at: turnsFile)
        meta2["transcript"] = ["status": "queued", "model": NSNull(), "reference": NSNull()]
        try JSONSerialization.data(withJSONObject: meta2, options: [.sortedKeys]).write(to: metaURL, options: .atomic)

        try MeetingTranscriber.run(
            directory: meetingDir, detector: FixedSpeechDetector(), model: "test-model",
            modelIdentity: "test-model@1", initialETA: 0.1, uiLanguage: .en, diarization: ctx, recognize: recognize
        )
        let meta3 = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: metaURL)) as? [String: Any])
        let speakers3 = try #require(meta3["speakers"] as? [[String: Any]])
        let spk1After = try #require(speakers3.first { ($0["id"] as? String) == "others~1" })
        let spk2After = try #require(speakers3.first { ($0["id"] as? String) == "others~2" })
        #expect(spk1After["name"] is NSNull)
        #expect(spk1After["provenance"] as? String == "unnamed")
        #expect(spk2After["name"] is NSNull)
        #expect(spk2After["provenance"] as? String == "unnamed")
        #expect(meta3["speakerMerges"] == nil)
        let vs1After = try #require(D24Diarization.VoiceSource(json: spk1After["voiceSource"]))
        let vs2After = try #require(D24Diarization.VoiceSource(json: spk2After["voiceSource"]))
        #expect(vs1After == vs2After)
        #expect(vs1After.turnsSHA256 != vs1Initial.turnsSHA256)
    }

    @Test func turnsSha256MatchesGnomeG12CanonicalVectors() {
        // Empty / unusable-only -> SHA-256("[]")
        #expect(
            D24Diarization.turnsSha256([]) ==
            "4f53cda18c2baa0c0354bb5f9a3ecbe5ed12ab4d8e11ba873c2f11161202b945"
        )

        // GNOME test_voice_source.py TURNS_A: [[0,900,1],[1000,2000,2]]
        let turnsA: [D24Diarization.Turn] = [
            .init(speaker: 0, startMs: 0, endMs: 900),
            .init(speaker: 1, startMs: 1000, endMs: 2000),
        ]
        let expectedA = "29de4295c72ea7c225f09a61ecd996434268047e94ed10230888510f9c4c01a0"
        #expect(D24Diarization.turnsSha256(turnsA) == expectedA)

        // Arbitrary native speaker IDs, unsorted input order, and unusable turns must hash identically.
        let turnsARelabeledNoisy: [D24Diarization.Turn] = [
            .init(speaker: 3, startMs: 1000, endMs: 2000),
            .init(speaker: 99, startMs: 0, endMs: 900),
            .init(speaker: 1, startMs: 500, endMs: 500),
            .init(speaker: 1, startMs: 600, endMs: 400),
            .init(speaker: 0, startMs: -5, endMs: 100),
            .init(speaker: -1, startMs: 100, endMs: 200),
        ]
        #expect(D24Diarization.turnsSha256(turnsARelabeledNoisy) == expectedA)

        // Interleaved multi-turn speakers: [[0,1000,1],[1000,2000,2],[2000,3000,1]]
        let interleaved: [D24Diarization.Turn] = [
            .init(speaker: 5, startMs: 0, endMs: 1000),
            .init(speaker: 2, startMs: 1000, endMs: 2000),
            .init(speaker: 5, startMs: 2000, endMs: 3000),
        ]
        #expect(
            D24Diarization.turnsSha256(interleaved) ==
            "2c548774aa3780edc876b01d223521be13676c7da28ddaf1d6d4071adec8f443"
        )
    }

    // MARK: - Final Voice Matching Across Skipped, Inconclusive, and Multi-Group Speakers

    private static func vectorWithCosine(_ score: Float, orthogonalAxis: Int) -> [Float] {
        var v = [Float](repeating: 0, count: 512)
        v[0] = score
        v[orthogonalAxis % 512] = sqrt(max(0, 1.0 - score * score))
        return v
    }

    private static func approxFreqHz(of clip: [Float]) -> Double {
        guard clip.count > 1 else { return 0 }
        var zeroCrossings = 0
        for i in 1..<clip.count {
            if (clip[i - 1] < 0 && clip[i] >= 0) || (clip[i - 1] >= 0 && clip[i] < 0) {
                zeroCrossings += 1
            }
        }
        return Double(zeroCrossings) * 16_000.0 / (2.0 * Double(clip.count))
    }

    @Test func liveToFinalMultiRemotePreservesRecognisedNamesAndExcludesUndividedMe() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("zirmeto-multi-remote-voice-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let voicesDir = root.appendingPathComponent("voices", isDirectory: true)
        try FileManager.default.createDirectory(at: voicesDir, withIntermediateDirectories: true)
        let store = SavedVoicesStore(directory: voicesDir)
        let snap0 = try await store.snapshot()
        _ = try await store.enroll(
            name: "Alice",
            embedding: Self.unitVector(axis: 0),
            seconds: 10.0,
            generation: snap0.generation,
            clip: VoiceClip(meeting: UUID().uuidString, speaker: "track-remote-a", startMs: 0, endMs: 5000)
        )
        let snap1 = try await store.snapshot()
        _ = try await store.enroll(
            name: "Bob",
            embedding: Self.unitVector(axis: 1),
            seconds: 10.0,
            generation: snap1.generation,
            clip: VoiceClip(meeting: UUID().uuidString, speaker: "track-remote-b", startMs: 0, endMs: 5000)
        )
        let snap2 = try await store.snapshot()
        _ = try await store.enroll(
            name: "MeClone",
            embedding: Self.unitVector(axis: 2),
            seconds: 10.0,
            generation: snap2.generation,
            clip: VoiceClip(meeting: UUID().uuidString, speaker: "track-remote-me", startMs: 0, endMs: 5000)
        )
        let savedVoices = try await store.snapshot().voices

        // Distinct frequencies per track:
        // - remote-a: 200 Hz -> axis 0 (Alice)
        // - remote-b: 600 Hz -> axis 1 (Bob)
        // - mic (me): 1200 Hz -> axis 2 (MeClone, MUST NOT be matched because `me` is undivided)
        // - remote-c: 200 Hz -> DOM-named "Carol" (MUST preserve `source` provenance & "Carol")
        let pcmA = Self.makePCM16Speech(seconds: 0.5, freqHz: nil)
            + Self.makePCM16Speech(seconds: 5.5, freqHz: 200)
            + Self.makePCM16Speech(seconds: 0.5, freqHz: nil)
        let pcmB = Self.makePCM16Speech(seconds: 0.5, freqHz: nil)
            + Self.makePCM16Speech(seconds: 5.5, freqHz: 600)
            + Self.makePCM16Speech(seconds: 0.5, freqHz: nil)
        let pcmMic = Self.makePCM16Speech(seconds: 0.5, freqHz: nil)
            + Self.makePCM16Speech(seconds: 5.5, freqHz: 1200)
            + Self.makePCM16Speech(seconds: 0.5, freqHz: nil)
        let pcmC = Self.makePCM16Speech(seconds: 0.5, freqHz: nil)
            + Self.makePCM16Speech(seconds: 5.5, freqHz: 2000)
            + Self.makePCM16Speech(seconds: 0.5, freqHz: nil)

        let voiceBackend = StubVoiceBackend { clip in
            let freq = Self.approxFreqHz(of: clip)
            if freq < 400 { return Self.unitVector(axis: 0) }
            if freq < 900 { return Self.unitVector(axis: 1) }
            if freq < 1600 { return Self.unitVector(axis: 2) }
            return Self.unitVector(axis: 3)
        }
        let diarizer = StubDiarizer { _ in [] }
        let config = LiveDiarizationConfig(
            windowSamples: 32_000,
            stepSamples: 16_000,
            minCleanSpeechSamplesForVoiceMatch: 16_000,
            maxVoiceClipSamples: 64_000
        )

        // 1. Live Tier 2 single-speaker matching recognises Alice and Bob on the unnamed remote tracks.
        let loaded = WorkerDiarizationSupport.Loaded(
            diarizer: diarizer,
            voiceBackend: voiceBackend,
            savedVoices: savedVoices,
            voicesDirectory: voicesDir,
            config: config
        )
        let coordinator = loaded.makeCoordinator(uiLanguage: .en)
        let liveA = (0..<32_000).map { Float(sin(2.0 * Double.pi * 200.0 * Double($0) / 16_000.0) * 0.45) }
        let liveB = (0..<32_000).map { Float(sin(2.0 * Double.pi * 600.0 * Double($0) / 16_000.0) * 0.45) }
        let liveUpdatesA = coordinator.appendSingleSpeakerVoiceSamples(
            liveA,
            for: "r1",
            speaker: LiveSpeakerInfo(id: "track-remote-a", name: "Others", provenance: .track, colourIndex: 1),
            sheddingLevel: .full
        )
        let liveUpdatesB = coordinator.appendSingleSpeakerVoiceSamples(
            liveB,
            for: "r2",
            speaker: LiveSpeakerInfo(id: "track-remote-b", name: "Others", provenance: .track, colourIndex: 2),
            sheddingLevel: .full
        )
        #expect(liveUpdatesA.first(where: { $0.id == "track-remote-a" })?.name == "Alice")
        #expect(liveUpdatesB.first(where: { $0.id == "track-remote-b" })?.name == "Bob")

        // 2. Finalize via MeetingTranscriber.run (Stop path) with both models installed.
        let meetingDir = try Self.makeSavedMeeting(in: root, tracks: [
            (id: "mic", kind: "microphone", sourceTrackId: nil, label: "Mic", labelSource: "device", startOffsetMs: 0, pcm: pcmMic),
            (id: "r1", kind: "remote", sourceTrackId: "remote-a", label: "Remote 1", labelSource: nil, startOffsetMs: 0, pcm: pcmA),
            (id: "r2", kind: "remote", sourceTrackId: "remote-b", label: "Remote 2", labelSource: nil, startOffsetMs: 0, pcm: pcmB),
            (id: "r3", kind: "remote", sourceTrackId: "remote-c", label: "Carol", labelSource: "dom", startOffsetMs: 0, pcm: pcmC),
        ])
        let ctx = MeetingTranscriber.FinalDiarizationContext(
            diarizer: diarizer,
            config: config,
            voiceBackend: voiceBackend,
            savedVoices: savedVoices
        )
        try MeetingTranscriber.run(
            directory: meetingDir,
            detector: FixedSpeechDetector(),
            model: "test-model",
            modelIdentity: "test-model@1",
            initialETA: 0.1,
            me: "Me",
            others: "The others",
            uiLanguage: .en,
            diarization: ctx,
            recognize: { samples in
                let dur = Double(samples.count) / 16_000.0
                return WhistleTranscript(
                    text: "hello",
                    language: "en",
                    words: [.init(word: "hello", start: 0.0, end: dur, probability: 0.99)]
                )
            }
        )

        // Multi-remote SFU skips Sortformer diarization, yet still runs CAM++ saved-voice matching.
        #expect(diarizer.invocationSampleCounts.isEmpty)
        let meta = try #require(
            JSONSerialization.jsonObject(with: Data(contentsOf: meetingDir.appendingPathComponent("meeting.json"))) as? [String: Any]
        )
        let speakers = try #require(meta["speakers"] as? [[String: Any]])
        let spkA = try #require(speakers.first { ($0["id"] as? String) == "track-remote-a" })
        let spkB = try #require(speakers.first { ($0["id"] as? String) == "track-remote-b" })
        let spkC = try #require(speakers.first { ($0["id"] as? String) == "track-remote-c" })
        let spkMe = try #require(speakers.first { ($0["id"] as? String) == "me" })

        #expect(spkA["name"] as? String == "Alice")
        #expect(spkA["provenance"] as? String == "recognised")
        #expect(spkA["label"] as? String == "Alice")
        #expect(spkA["voiceSource"] == nil)

        #expect(spkB["name"] as? String == "Bob")
        #expect(spkB["provenance"] as? String == "recognised")
        #expect(spkB["label"] as? String == "Bob")
        #expect(spkB["voiceSource"] == nil)

        #expect(spkC["name"] as? String == "Carol")
        #expect(spkC["provenance"] as? String == "source")

        #expect(spkMe["name"] as? String == "Me")
        #expect(spkMe["provenance"] as? String == "source")
    }

    @Test func inconclusiveDiarizationGroupStillRunsFinalSavedVoiceMatching() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("zirmeto-inconclusive-voice-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let voicesDir = root.appendingPathComponent("voices", isDirectory: true)
        try FileManager.default.createDirectory(at: voicesDir, withIntermediateDirectories: true)
        let store = SavedVoicesStore(directory: voicesDir)
        let snap0 = try await store.snapshot()
        let clip = VoiceClip(meeting: UUID().uuidString, speaker: "others", startMs: 0, endMs: 5000)
        let aliceId = try await store.enroll(
            name: "Alice",
            embedding: Self.unitVector(axis: 0),
            seconds: 10.0,
            generation: snap0.generation,
            clip: clip
        )
        let alice = try #require(try await store.snapshot().voices.first { $0.id == aliceId })

        let pcm = Self.makePCM16Speech(seconds: 0.5, freqHz: nil)
            + Self.makePCM16Speech(seconds: 5.5, freqHz: 250)
            + Self.makePCM16Speech(seconds: 0.5, freqHz: nil)
        let meetingDir = try Self.makeSavedMeeting(in: root, tracks: [
            (id: "sys", kind: "system", sourceTrackId: nil, label: "System", labelSource: "device", startOffsetMs: 0, pcm: pcm),
        ])

        // Diarizer returns only 1 speaker cluster -> D24 inconclusive rule keeps `others` undivided.
        let diarizer = StubDiarizer { samples in
            [LiveDiarizationSpan(startSample: 0, endSample: samples.count, speakerCluster: 0)]
        }
        let voiceBackend = StubVoiceBackend { _ in Self.unitVector(axis: 0) }
        let config = LiveDiarizationConfig(
            minCleanSpeechSamplesForVoiceMatch: 16_000,
            maxVoiceClipSamples: 64_000
        )
        let ctx = MeetingTranscriber.FinalDiarizationContext(
            diarizer: diarizer,
            config: config,
            voiceBackend: voiceBackend,
            savedVoices: [alice]
        )

        try MeetingTranscriber.run(
            directory: meetingDir,
            detector: FixedSpeechDetector(),
            model: "test-model",
            modelIdentity: "test-model@1",
            initialETA: 0.1,
            me: "Me",
            others: "The others",
            uiLanguage: .en,
            diarization: ctx,
            recognize: { samples in
                let dur = Double(samples.count) / 16_000.0
                return WhistleTranscript(
                    text: "hello",
                    language: "en",
                    words: [.init(word: "hello", start: 0.0, end: dur, probability: 0.99)]
                )
            }
        )

        #expect(diarizer.invocationSampleCounts.count == 1)
        let meta = try #require(
            JSONSerialization.jsonObject(with: Data(contentsOf: meetingDir.appendingPathComponent("meeting.json"))) as? [String: Any]
        )
        let speakers = try #require(meta["speakers"] as? [[String: Any]])
        let othersSpk = try #require(speakers.first { ($0["id"] as? String) == "others" })
        #expect(othersSpk["name"] as? String == "Alice")
        #expect(othersSpk["provenance"] as? String == "recognised")
        #expect(othersSpk["label"] as? String == "Alice")
        #expect(othersSpk["voiceSource"] == nil)
    }

    @Test func meetingWideVoiceMatchingEnforcesRivalryProtectionAcrossGroups() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("zirmeto-rivalry-groups-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let voicesDir = root.appendingPathComponent("voices", isDirectory: true)
        try FileManager.default.createDirectory(at: voicesDir, withIntermediateDirectories: true)
        let store = SavedVoicesStore(directory: voicesDir)
        let snap0 = try await store.snapshot()
        let clip = VoiceClip(meeting: UUID().uuidString, speaker: "others", startMs: 0, endMs: 5000)
        let aliceId = try await store.enroll(
            name: "Alice",
            embedding: Self.unitVector(axis: 0),
            seconds: 10.0,
            generation: snap0.generation,
            clip: clip
        )
        let alice = try #require(try await store.snapshot().voices.first { $0.id == aliceId })

        // Two separate groups (`track-remote-a` at 200 Hz and `track-remote-b` at 800 Hz).
        // Group A scores 0.80 against Alice; Group B scores 0.79 against Alice.
        // Margin is 0.01 < 0.08 -> NEITHER speaker may receive automatic assignment.
        let pcmA = Self.makePCM16Speech(seconds: 0.5, freqHz: nil)
            + Self.makePCM16Speech(seconds: 5.5, freqHz: 200)
            + Self.makePCM16Speech(seconds: 0.5, freqHz: nil)
        let pcmB = Self.makePCM16Speech(seconds: 0.5, freqHz: nil)
            + Self.makePCM16Speech(seconds: 5.5, freqHz: 800)
            + Self.makePCM16Speech(seconds: 0.5, freqHz: nil)
        let meetingDir = try Self.makeSavedMeeting(in: root, tracks: [
            (id: "r1", kind: "remote", sourceTrackId: "remote-a", label: "Remote 1", labelSource: nil, startOffsetMs: 0, pcm: pcmA),
            (id: "r2", kind: "remote", sourceTrackId: "remote-b", label: "Remote 2", labelSource: nil, startOffsetMs: 0, pcm: pcmB),
        ])

        let diarizer = StubDiarizer { _ in [] }
        let rivalVoiceBackend = StubVoiceBackend { clip in
            let freq = Self.approxFreqHz(of: clip)
            return freq < 500
                ? Self.vectorWithCosine(0.80, orthogonalAxis: 1)
                : Self.vectorWithCosine(0.79, orthogonalAxis: 2)
        }
        let config = LiveDiarizationConfig(
            minCleanSpeechSamplesForVoiceMatch: 16_000,
            maxVoiceClipSamples: 64_000
        )
        let ctx = MeetingTranscriber.FinalDiarizationContext(
            diarizer: diarizer,
            config: config,
            voiceBackend: rivalVoiceBackend,
            savedVoices: [alice]
        )

        try MeetingTranscriber.run(
            directory: meetingDir,
            detector: FixedSpeechDetector(),
            model: "test-model",
            modelIdentity: "test-model@1",
            initialETA: 0.1,
            me: "Me",
            others: "The others",
            uiLanguage: .en,
            diarization: ctx,
            recognize: { samples in
                let dur = Double(samples.count) / 16_000.0
                return WhistleTranscript(
                    text: "hello",
                    language: "en",
                    words: [.init(word: "hello", start: 0.0, end: dur, probability: 0.99)]
                )
            }
        )

        let meta = try #require(
            JSONSerialization.jsonObject(with: Data(contentsOf: meetingDir.appendingPathComponent("meeting.json"))) as? [String: Any]
        )
        let speakers = try #require(meta["speakers"] as? [[String: Any]])
        let spkA = try #require(speakers.first { ($0["id"] as? String) == "track-remote-a" })
        let spkB = try #require(speakers.first { ($0["id"] as? String) == "track-remote-b" })
        #expect(spkA["name"] is NSNull)
        #expect(spkA["provenance"] as? String == "unnamed")
        #expect(spkB["name"] is NSNull)
        #expect(spkB["provenance"] as? String == "unnamed")
    }

    // MARK: - Vendored S-11 Diarization Conformance Vectors (D24 / D121 / D-1408)

    @Test func vendoredS11AssignVectorsAndGroupTracksConformance() throws {
        let fixturesDir = try #require(
            Bundle.module.url(forResource: "diarization", withExtension: nil, subdirectory: "Fixtures")
        )
        let sumsURL = fixturesDir.appendingPathComponent("SHA256SUMS")
        let vectorsURL = fixturesDir.appendingPathComponent("assign-vectors.json")
        let sumsText = try String(contentsOf: sumsURL, encoding: .utf8)
        let vectorsData = try Data(contentsOf: vectorsURL)

        // 1. Verify SHA256SUMS pin for assign-vectors.json.
        let expectedHash = try #require(
            sumsText
                .split(whereSeparator: \.isNewline)
                .compactMap { line -> String? in
                    let parts = line.split(whereSeparator: \.isWhitespace)
                    guard parts.count == 2, parts[1] == "assign-vectors.json" else { return nil }
                    return String(parts[0])
                }
                .first
        )
        let actualHash = SHA256.hash(data: vectorsData).map { String(format: "%02x", $0) }.joined()
        #expect(actualHash == expectedHash)

        let root = try #require(try JSONSerialization.jsonObject(with: vectorsData) as? [String: Any])
        let cases = try #require(root["cases"] as? [[String: Any]])
        #expect(cases.count == 26)

        var groupTracksCount = 0
        var assignCount = 0
        var normalizeCount = 0
        var applyGroupCount = 0
        var rejoinCount = 0

        func parseDouble(_ raw: Any?) -> Double {
            if let num = raw as? NSNumber { return num.doubleValue }
            if let str = raw as? String {
                switch str {
                case "NaN": return .nan
                case "Infinity": return .infinity
                case "-Infinity": return -.infinity
                default: return Double(str) ?? .nan
                }
            }
            return .nan
        }

        for vector in cases {
            let id = try #require(vector["id"] as? String)
            let op = try #require(vector["operation"] as? String)
            switch op {
            case "groupTracks":
                groupTracksCount += 1
                let origin = try #require(vector["origin"] as? String)
                let rawTracks = try #require(vector["tracks"] as? [[String: Any]])
                let inputs: [D24Diarization.GroupTrackInput] = try rawTracks.map { t in
                    D24Diarization.GroupTrackInput(
                        id: try #require(t["id"] as? String),
                        kind: try #require(t["kind"] as? String),
                        sourceTrackId: t["sourceTrackId"] as? String,
                        participantName: t["participantName"] as? String,
                        labelSource: t["labelSource"] as? String,
                        startOffsetMs: (try #require(t["startOffsetMs"] as? NSNumber)).int64Value,
                        frames: (try #require(t["frames"] as? NSNumber)).int64Value,
                        sampleRate: (try #require(t["sampleRate"] as? NSNumber)).intValue
                    )
                }
                let actual = D24Diarization.groupTracks(origin: origin, tracks: inputs)
                let expectedRaw = try #require(vector["expected"] as? [[String: Any]])
                let expected: [D24Diarization.TrackGroup] = try expectedRaw.map { g in
                    D24Diarization.TrackGroup(
                        id: try #require(g["id"] as? String),
                        tracks: try #require(g["tracks"] as? [String]),
                        eligible: try #require(g["eligible"] as? Bool),
                        durationMs: (try #require(g["durationMs"] as? NSNumber)).int64Value
                    )
                }
                #expect(actual == expected, "groupTracks mismatch for case \(id)")

            case "assign":
                assignCount += 1
                let groupId = try #require(vector["groupId"] as? String)
                let rawTurns = try #require(vector["turns"] as? [[String: Any]])
                let turns: [D24Diarization.Turn] = try rawTurns.map { t in
                    D24Diarization.Turn(
                        speaker: (try #require(t["speaker"] as? NSNumber)).int32Value,
                        startMs: (try #require(t["startMs"] as? NSNumber)).int64Value,
                        endMs: (try #require(t["endMs"] as? NSNumber)).int64Value
                    )
                }
                let rawWords = try #require(vector["words"] as? [[String: Any]])
                let words: [D24Diarization.WordSpan] = try rawWords.map { w in
                    D24Diarization.WordSpan(
                        startMs: (try #require(w["startMs"] as? NSNumber)).int64Value,
                        endMs: (try #require(w["endMs"] as? NSNumber)).int64Value
                    )
                }
                let expected = try #require(vector["expected"] as? [String: Any])
                let result = D24Diarization.assignWords(groupId: groupId, turns: turns, words: words)
                if expected["nativeSpeakers"] is NSNull {
                    #expect(result == nil, "Expected nil assignWords for case \(id)")
                } else {
                    let unwrapped = try #require(result, "Expected non-nil assignWords for case \(id)")
                    let expNative = (try #require(expected["nativeSpeakers"] as? [NSNumber])).map(\.int32Value)
                    let expCandidates = try #require(expected["candidateWordSpeakerIds"] as? [String])
                    #expect(unwrapped.nativeSpeakers == expNative, "nativeSpeakers mismatch for case \(id)")
                    #expect(unwrapped.candidateWordSpeakerIds == expCandidates, "candidateWordSpeakerIds mismatch for case \(id)")
                }

            case "normalize":
                normalizeCount += 1
                let durationMs = (try #require(vector["durationMs"] as? NSNumber)).int64Value
                let rawTurns = try #require(vector["rawTurns"] as? [[String: Any]])
                let rawInputs: [D24Diarization.RawTurn] = try rawTurns.map { t in
                    D24Diarization.RawTurn(
                        startSeconds: parseDouble(t["start"]),
                        endSeconds: parseDouble(t["end"]),
                        speaker: (try #require(t["speaker"] as? NSNumber)).int32Value
                    )
                }
                let actual = D24Diarization.normalizeTurns(rawInputs, durationMs: durationMs)
                let expectedRaw = try #require(vector["expected"] as? [[String: Any]])
                let expected: [D24Diarization.Turn] = try expectedRaw.map { t in
                    D24Diarization.Turn(
                        speaker: (try #require(t["speaker"] as? NSNumber)).int32Value,
                        startMs: (try #require(t["startMs"] as? NSNumber)).int64Value,
                        endMs: (try #require(t["endMs"] as? NSNumber)).int64Value
                    )
                }
                #expect(actual == expected, "normalize mismatch for case \(id)")

            case "applyGroup":
                applyGroupCount += 1
                let groupId = try #require(vector["groupId"] as? String)
                let rawTurns = try #require(vector["turns"] as? [[String: Any]])
                let turns: [D24Diarization.Turn] = try rawTurns.map { t in
                    D24Diarization.Turn(
                        speaker: (try #require(t["speaker"] as? NSNumber)).int32Value,
                        startMs: (try #require(t["startMs"] as? NSNumber)).int64Value,
                        endMs: (try #require(t["endMs"] as? NSNumber)).int64Value
                    )
                }
                let rawWords = try #require(vector["words"] as? [[String: Any]])
                let words: [D24Diarization.WordSpan] = try rawWords.map { w in
                    D24Diarization.WordSpan(
                        startMs: (try #require(w["startMs"] as? NSNumber)).int64Value,
                        endMs: (try #require(w["endMs"] as? NSNumber)).int64Value
                    )
                }
                let actual = D24Diarization.applyGroup(groupId: groupId, turns: turns, words: words)
                let expected = try #require(vector["expected"] as? [String: Any])
                #expect(actual.wordSpeakerIds == (try #require(expected["wordSpeakerIds"] as? [String])), "wordSpeakerIds mismatch for \(id)")
                #expect(actual.voiceIds == (try #require(expected["voiceIds"] as? [String])), "voiceIds mismatch for \(id)")
                #expect(actual.conclusive == (try #require(expected["conclusive"] as? Bool)), "conclusive mismatch for \(id)")
                if let expCand = expected["candidateWordSpeakerIds"] as? [String] {
                    #expect(actual.candidateWordSpeakerIds == expCand, "candidateWordSpeakerIds mismatch for \(id)")
                }

            case "rejoin":
                rejoinCount += 1
                let rawTracks = try #require(vector["tracks"] as? [[String: Any]])
                let tracks: [D24Diarization.RejoinPCMTrack] = try rawTracks.map { t in
                    let pcmNums = try #require(t["pcm"] as? [NSNumber])
                    return D24Diarization.RejoinPCMTrack(
                        startOffsetMs: (try #require(t["startOffsetMs"] as? NSNumber)).int64Value,
                        sampleRate: (try #require(t["sampleRate"] as? NSNumber)).intValue,
                        pcm: pcmNums.map(\.int16Value)
                    )
                }
                let actual = D24Diarization.rejoinPCM(tracks)
                let expected = try #require(vector["expected"] as? [String: Any])
                #expect(actual.sampleRate == (try #require(expected["sampleRate"] as? NSNumber)).intValue)
                #expect(actual.durationMs == (try #require(expected["durationMs"] as? NSNumber)).int64Value)
                #expect(actual.invokeModel == (try #require(expected["invokeModel"] as? Bool)))
                let expSamples = (try #require(expected["samples"] as? [NSNumber])).map(\.floatValue)
                #expect(actual.samples == expSamples)

            case "split":
                break

            default:
                Issue.record("Unexpected vector operation \(op) in case \(id)")
            }
        }

        #expect(groupTracksCount == 8)
        #expect(assignCount == 8)
        #expect(normalizeCount == 2)
        #expect(applyGroupCount == 3)
        #expect(rejoinCount == 1)
    }

    // MARK: - D-1412 Per-Participant Skip & Structured Stage Progress

    private final class ProgressReportingDiarizer: LiveDiarizerBackend, @unchecked Sendable {
        let modelIdentity = "\(NemotronDiarizationPin.id)@\(NemotronDiarizationPin.sourceSHA256)"
        private let chunks: [(Int32, Int32)]
        private let spans: [LiveDiarizationSpan]
        private let lock = NSLock()
        private var calls = 0

        init(chunks: [(Int32, Int32)], spans: [LiveDiarizationSpan]) {
            self.chunks = chunks
            self.spans = spans
        }

        var callCount: Int {
            lock.lock()
            defer { lock.unlock() }
            return calls
        }

        func diarize(samples: [Float]) throws -> [LiveDiarizationSpan] {
            try samples.withUnsafeBufferPointer { try diarize(samples: $0, onProgress: nil) }
        }

        func diarize(samples: UnsafeBufferPointer<Float>) throws -> [LiveDiarizationSpan] {
            try diarize(samples: samples, onProgress: nil)
        }

        func diarize(
            samples: UnsafeBufferPointer<Float>,
            onProgress: (@Sendable (_ processedChunks: Int32, _ totalChunks: Int32) -> Void)?
        ) throws -> [LiveDiarizationSpan] {
            lock.lock()
            calls += 1
            lock.unlock()
            for (done, total) in chunks {
                onProgress?(done, total)
            }
            return spans
        }
    }

    @Test func multiRemoteSFUAndDomNamedSkipDiarizationAndOmitSpeakerStage() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("zirmeto-d1412-skip-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let pcm = Self.makePCM16Speech(seconds: 0.3, freqHz: nil)
            + Self.makePCM16Speech(seconds: 1.5, freqHz: 320)
            + Self.makePCM16Speech(seconds: 0.3, freqHz: nil)
        let silentPCM = Self.makePCM16Speech(seconds: 2.0, freqHz: nil)

        // Case A: Multi-remote SFU where the second remote track is silent (D56) -> still ineligible.
        let sfuDir = try Self.makeSavedMeeting(in: root, tracks: [
            (id: "mic", kind: "microphone", sourceTrackId: nil, label: "Me", labelSource: "device", startOffsetMs: 0, pcm: pcm),
            (id: "r1", kind: "remote", sourceTrackId: "wire-1", label: "Remote 1", labelSource: "browser", startOffsetMs: 0, pcm: pcm),
            (id: "r2", kind: "remote", sourceTrackId: "wire-2", label: "Remote 2", labelSource: "browser", startOffsetMs: 0, pcm: silentPCM),
        ])
        let diarizer = StubDiarizer { _ in
            [LiveDiarizationSpan(startSample: 0, endSample: 32_000, speakerCluster: 0)]
        }
        final class EventBox: @unchecked Sendable {
            private let lock = NSLock()
            private var items: [TranscriptionStageProgress] = []
            func append(_ p: TranscriptionStageProgress) { lock.lock(); items.append(p); lock.unlock() }
            func all() -> [TranscriptionStageProgress] { lock.lock(); defer { lock.unlock() }; return items }
        }
        let sfuEvents = EventBox()
        try MeetingTranscriber.run(
            directory: sfuDir,
            detector: FixedSpeechDetector(),
            model: "test-model",
            modelIdentity: "test-model@1",
            initialETA: 0.1,
            me: "Me",
            others: "The others",
            uiLanguage: .en,
            diarization: MeetingTranscriber.FinalDiarizationContext(diarizer: diarizer),
            onProgress: { sfuEvents.append($0) },
            recognize: { samples in
                WhistleTranscript(text: "hello", language: "en", words: [.init(word: "hello", start: 0, end: Double(samples.count) / 16_000.0, probability: 0.99)])
            }
        )

        #expect(diarizer.invocationSampleCounts.isEmpty)
        let sfuMeta = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: sfuDir.appendingPathComponent("meeting.json"))) as? [String: Any])
        let sfuSep = try #require(((sfuMeta["recordingDetails"] as? [String: Any])?["writingDown"] as? [String: Any])?["speakerSeparation"] as? [String: Any])
        #expect(sfuSep["status"] as? String == "skipped")
        #expect(sfuSep["reason"] as? String == "notApplicable")

        let snapshots = sfuEvents.all()
        #expect(snapshots.first?.stage == .reading)
        #expect(snapshots.contains { $0.stage == .preparing })
        #expect(snapshots.contains { $0.stage == .words })
        #expect(!snapshots.contains { $0.stage == .speakers })
        #expect(snapshots.last?.stage == .saving)
        #expect(snapshots.last?.fraction == 1.0)
        #expect(snapshots.allSatisfy { !$0.hasSpeakerStage && !$0.resuming })
        // Fractions and audioDoneMs must be monotonic.
        for pair in zip(snapshots, snapshots.dropFirst()) {
            #expect(pair.1.fraction >= pair.0.fraction)
            #expect(pair.1.audioDoneMs >= pair.0.audioDoneMs)
        }

        // Case B: 1:1 DOM-named remote with labelSource == "dom" and whitespace label, even with diarization == nil -> notApplicable.
        let domDir = try Self.makeSavedMeeting(in: root, tracks: [
            (id: "mic", kind: "microphone", sourceTrackId: nil, label: "Me", labelSource: "device", startOffsetMs: 0, pcm: pcm),
            (id: "r1", kind: "remote", sourceTrackId: "wire-1", label: "   ", labelSource: "dom", startOffsetMs: 0, pcm: pcm),
        ])
        try MeetingTranscriber.run(
            directory: domDir,
            detector: FixedSpeechDetector(),
            model: "test-model",
            modelIdentity: "test-model@1",
            initialETA: 0.1,
            me: "Me",
            others: "The others",
            uiLanguage: .en,
            diarization: nil,
            recognize: { samples in
                WhistleTranscript(text: "hi", language: "en", words: [.init(word: "hi", start: 0, end: Double(samples.count) / 16_000.0, probability: 0.99)])
            }
        )
        let domMeta = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: domDir.appendingPathComponent("meeting.json"))) as? [String: Any])
        let domSep = try #require(((domMeta["recordingDetails"] as? [String: Any])?["writingDown"] as? [String: Any])?["speakerSeparation"] as? [String: Any])
        #expect(domSep["status"] as? String == "skipped")
        #expect(domSep["reason"] as? String == "notApplicable")
    }

    @Test func structuredStageProgressEmitsDiarizerChunksAndWarmCacheResume() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("zirmeto-d1412-prog-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let pcm = Self.makePCM16Speech(seconds: 0.3, freqHz: nil)
            + Self.makePCM16Speech(seconds: 2.0, freqHz: 260)
            + Self.makePCM16Speech(seconds: 0.3, freqHz: nil)
        let meetingDir = try Self.makeSavedMeeting(in: root, tracks: [
            (id: "sys", kind: "system", sourceTrackId: nil, label: "System", labelSource: "device", startOffsetMs: 0, pcm: pcm),
        ])

        // 1. Fresh run with eligible system track + chunk-reporting diarizer.
        let diarizer = ProgressReportingDiarizer(
            chunks: [(1, 4), (2, 4), (3, 4), (4, 4)],
            spans: [
                LiveDiarizationSpan(startSample: 0, endSample: 20_000, speakerCluster: 0, startSeconds: 0.0, endSeconds: 1.25),
                LiveDiarizationSpan(startSample: 20_000, endSample: 41_600, speakerCluster: 1, startSeconds: 1.25, endSeconds: 2.6),
            ]
        )
        final class EventBox: @unchecked Sendable {
            private let lock = NSLock()
            private var items: [TranscriptionStageProgress] = []
            func append(_ p: TranscriptionStageProgress) { lock.lock(); items.append(p); lock.unlock() }
            func all() -> [TranscriptionStageProgress] { lock.lock(); defer { lock.unlock() }; return items }
        }
        let freshEvents = EventBox()
        try MeetingTranscriber.run(
            directory: meetingDir,
            detector: FixedSpeechDetector(),
            model: "test-model",
            modelIdentity: "test-model@1",
            initialETA: 0.1,
            me: "Me",
            others: "The others",
            uiLanguage: .en,
            diarization: MeetingTranscriber.FinalDiarizationContext(diarizer: diarizer),
            onProgress: { freshEvents.append($0) },
            recognize: { samples in
                let dur = Double(samples.count) / 16_000.0
                return WhistleTranscript(
                    text: "one two",
                    language: "en",
                    words: [
                        .init(word: "one", start: 0.0, end: dur * 0.4, probability: 0.99),
                        .init(word: "two", start: dur * 0.6, end: dur, probability: 0.99),
                    ]
                )
            }
        )
        #expect(diarizer.callCount == 1)
        let fresh = freshEvents.all()
        let speakerEvents = fresh.filter { $0.stage == .speakers }
        #expect(speakerEvents.count >= 4)
        #expect(speakerEvents.allSatisfy { $0.hasSpeakerStage && $0.speakersTotalMs > 0 })
        #expect(speakerEvents.allSatisfy { $0.fraction >= 0.90 && $0.fraction <= 0.99 })
        #expect(speakerEvents.first?.speakersDoneMs == 0)
        #expect(speakerEvents.last?.speakersDoneMs == speakerEvents.last?.speakersTotalMs)
        #expect(speakerEvents.contains { $0.speakersDoneMs > 0 && $0.speakersDoneMs < $0.speakersTotalMs })
        for pair in zip(fresh, fresh.dropFirst()) {
            #expect(pair.1.fraction >= pair.0.fraction)
            #expect(pair.1.audioDoneMs >= pair.0.audioDoneMs)
        }
        // Wire envelope round-trip check.
        let encoded = try JSONEncoder().encode(TranscriptionProgressEvent(progress: try #require(speakerEvents.last)))
        #expect(TranscriptionProgressEvent.decode(encoded) == speakerEvents.last)

        // 2. Warm-cache resumed run: pre-populate SegmentRecognitionCache and verify resuming == true.
        let resumeDir = try Self.makeSavedMeeting(in: root, tracks: [
            (id: "sys", kind: "system", sourceTrackId: nil, label: "System", labelSource: "device", startOffsetMs: 0, pcm: pcm),
        ])
        let resumeMeeting = try #require(
            LibraryScanner(root: resumeDir.deletingLastPathComponent()).scan().meetings.first
        )
        let trackURL = try #require(resumeMeeting.audioTracks.first?.url)
        let audio = try SegmentedAudio(url: trackURL, detector: FixedSpeechDetector())
        var cache = SegmentRecognitionCache.Store(modelIdentity: "test-model@1")
        for seg in audio.segments {
            let samples = try audio.samples(seg)
            let key = try #require(SegmentRecognitionCache.deriveKey(modelIdentity: "test-model@1", samples: samples))
            let dur = Double(samples.count) / 16_000.0
            let entry = try #require(SegmentRecognitionCache.entry(
                from: WhistleTranscript(text: "cached", language: "en", words: [.init(word: "cached", start: 0, end: dur, probability: 0.99)]),
                sampleCount: samples.count
            ))
            cache.insert(key: key, entry: entry)
        }
        try cache.saveAtomically(to: resumeDir)

        let resumeEvents = EventBox()
        var recognizeCalls = 0
        try MeetingTranscriber.run(
            directory: resumeDir,
            detector: FixedSpeechDetector(),
            model: "test-model",
            modelIdentity: "test-model@1",
            initialETA: 0.1,
            me: "Me",
            others: "The others",
            uiLanguage: .en,
            diarization: nil,
            onProgress: { resumeEvents.append($0) },
            recognize: { _ in
                recognizeCalls += 1
                return WhistleTranscript(text: "", language: "en", words: [])
            }
        )
        #expect(recognizeCalls == 0)
        let resumed = resumeEvents.all()
        #expect(!resumed.isEmpty)
        #expect(resumed.allSatisfy { $0.resuming })
        #expect(resumed.last?.fraction == 1.0)
    }
}
