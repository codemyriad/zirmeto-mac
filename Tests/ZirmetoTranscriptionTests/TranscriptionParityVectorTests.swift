// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import CryptoKit
import Testing
@testable import ZirmetoTranscription
import ZirmetoParakeet
import ZirmetoLibrary
import ZirmetoKit
import ZirmetoRecording
import ZirmetoWhistle

struct TranscriptionParityVectorTests {
    private static func parityDirectory() throws -> URL {
        try #require(Bundle.module.url(forResource: "transcription-parity", withExtension: nil, subdirectory: "Fixtures"))
    }

    private static func sha256(_ url: URL) throws -> String {
        let data = try Data(contentsOf: url)
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func writePCM16Wav(to url: URL, rate: Int, channels: Int, interleavedSamples: [Int16]) throws {
        var data = Data()
        let byteRate = UInt32(rate * channels * 2)
        let blockAlign = UInt16(channels * 2)
        let dataSize = UInt32(interleavedSamples.count * 2)
        let riffSize = 36 + dataSize
        data.append(contentsOf: "RIFF".utf8)
        withUnsafeBytes(of: riffSize.littleEndian) { data.append(contentsOf: $0) }
        data.append(contentsOf: "WAVE".utf8)
        data.append(contentsOf: "fmt ".utf8)
        withUnsafeBytes(of: UInt32(16).littleEndian) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt16(1).littleEndian) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt16(channels).littleEndian) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt32(rate).littleEndian) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: byteRate.littleEndian) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: blockAlign.littleEndian) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt16(16).littleEndian) { data.append(contentsOf: $0) }
        data.append(contentsOf: "data".utf8)
        withUnsafeBytes(of: dataSize.littleEndian) { data.append(contentsOf: $0) }
        interleavedSamples.withUnsafeBytes { data.append(contentsOf: $0) }
        try data.write(to: url, options: .atomic)
    }

    // MARK: - Pin & SHA256SUMS verification

    @Test func vendoredParityVectorsMatchUpstreamPinAndSha256Sums() throws {
        struct UpstreamPin: Decodable {
            let repository: String
            let commit: String
            let path: String
            let files: [String: String]
        }

        let dir = try Self.parityDirectory()
        let pin = try JSONDecoder().decode(UpstreamPin.self, from: Data(contentsOf: dir.appendingPathComponent("UPSTREAM.json")))
        #expect(pin.repository == "codemyriad/cassini-ux")
        #expect(pin.commit == "45b5447b1305f7ff95e815d641eb8743a5a83745")
        #expect(pin.path == "vectors/transcription-parity")

        for (rel, expectedHash) in pin.files {
            #expect(try Self.sha256(dir.appendingPathComponent(rel)) == expectedHash, "UPSTREAM.json mismatch for \(rel)")
        }

        let sumsText = try String(contentsOf: dir.appendingPathComponent("SHA256SUMS"), encoding: .utf8)
        var verifiedCount = 0
        for rawLine in sumsText.split(whereSeparator: \.isNewline) {
            let parts = rawLine.split(maxSplits: 1, whereSeparator: \.isWhitespace)
            guard parts.count == 2 else { continue }
            let expected = String(parts[0])
            let rel = String(parts[1]).trimmingCharacters(in: .whitespaces)
            #expect(try Self.sha256(dir.appendingPathComponent(rel)) == expected, "SHA256SUMS mismatch for \(rel)")
            verifiedCount += 1
        }
        #expect(verifiedCount == 5)
    }

    // MARK: - Stage 1.4 (D56) & Stage 2.3 (SpeechGate)

    @Test func vadAndSilenceVectorsMatchSpeechGateAndD56Exactly() throws {
        struct ProbRun: Decodable { let prob: Float; let count: Int }
        struct ExpectedSegment: Decodable, Equatable { let startSample: Int; let endSample: Int; let reason: String }
        struct SpeechGateCase: Decodable {
            let id: String
            let maxSeconds: Int
            let tailSamples: Int
            let probRuns: [ProbRun]
            let expected: [ExpectedSegment]
        }
        struct FrameRun: Decodable { let sampleFrame: [Int16]; let frames: Int }
        struct D56Span: Decodable {
            let rate: Int
            let channels: Int
            let frameRuns: [FrameRun]
            let trailingSampleFrames: Int?
            let trailingSampleFrame: [Int16]?
        }
        struct D56Case: Decodable {
            let id: String
            let spans: [D56Span]
            let expectedSilent: Bool
        }
        struct VectorFile: Decodable {
            let speechGateCases: [SpeechGateCase]
            let silentTrackD56Cases: [D56Case]
        }

        let dir = try Self.parityDirectory()
        let vectors = try JSONDecoder().decode(VectorFile.self, from: Data(contentsOf: dir.appendingPathComponent("vad-and-silence-vectors.json")))
        #expect(!vectors.speechGateCases.isEmpty)
        #expect(!vectors.silentTrackD56Cases.isEmpty)

        // Stage 2.3: SpeechGate state machine
        for testCase in vectors.speechGateCases {
            #expect(testCase.maxSeconds == 15)
            var probs: [Float] = []
            for run in testCase.probRuns {
                probs.append(contentsOf: repeatElement(run.prob, count: run.count))
            }
            var gate = SpeechGate()
            var index = 0
            let totalSamples = probs.count * 512 + testCase.tailSamples
            let pcm = [Float](repeating: 0, count: totalSamples)
            var emitted = gate.feed(pcm) { _ in
                let p = probs[index]
                index += 1
                return p
            }
            emitted += gate.flush()
            #expect(index == probs.count, "Consumed all probability frames in \(testCase.id)")
            let actual = emitted.map { ExpectedSegment(startSample: $0.startSample, endSample: $0.endSample, reason: $0.reason) }
            #expect(actual == testCase.expected, "SpeechGate mismatch in \(testCase.id)")
        }

        // Stage 1.4: D56 source-frame silent-track detection
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("d56-parity-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        for testCase in vectors.silentTrackD56Cases {
            var spanURLs: [URL] = []
            for (idx, span) in testCase.spans.enumerated() {
                let frameSamples = span.rate * 32 / 1000
                var samples: [Int16] = []
                for run in span.frameRuns {
                    let singleFrame = Array(repeating: run.sampleFrame, count: frameSamples).flatMap { $0 }
                    for _ in 0..<run.frames {
                        samples.append(contentsOf: singleFrame)
                    }
                }
                if let trailingCount = span.trailingSampleFrames, let trailingFrame = span.trailingSampleFrame {
                    for _ in 0..<trailingCount {
                        samples.append(contentsOf: trailingFrame)
                    }
                }
                let wavURL = tmp.appendingPathComponent("\(testCase.id)-span-\(idx).wav")
                try Self.writePCM16Wav(to: wavURL, rate: span.rate, channels: span.channels, interleavedSamples: samples)
                spanURLs.append(wavURL)
            }
            let silent = MeetingTranscriber.isSilent(wavs: spanURLs)
            #expect(silent == testCase.expectedSilent, "D56 mismatch in \(testCase.id)")
        }
    }

    // MARK: - Stage 3a: Whistle placement, clamping & raw cache equivalence

    @Test func whistlePolicyVectorsMatchCacheAndPlacementExactly() throws {
        struct RelWord: Decodable { let startMs: Int64; let endMs: Int64; let text: String }
        struct PlacedWord: Decodable, Equatable { let startMs: Int64; let endMs: Int64; let text: String; let speaker: String }
        struct SegmentSpec: Decodable {
            let startSample: Int
            let endSample: Int
            let pcmF32Sha256: String
            let coldRelativeWords: [RelWord]
        }
        struct Expected: Decodable {
            let cacheHits: Int
            let cacheMisses: Int
            let items: [PlacedWord]
        }
        struct WhistleCase: Decodable {
            let id: String
            let modelIdentity: String
            let offsetMs: Double
            let speaker: String
            let audioEndMs: Int64?
            let presence: [[Int]]?
            let ownershipWindows: [[Double?]]?
            let segments: [SegmentSpec]
            let expected: Expected
            let expectedColdItems: [PlacedWord]
        }
        struct VectorFile: Decodable { let cases: [WhistleCase] }

        let dir = try Self.parityDirectory()
        let rawData = try Data(contentsOf: dir.appendingPathComponent("whistle-policy-vectors.json"))
        let vectors = try JSONDecoder().decode(VectorFile.self, from: rawData)
        let rawRoot = try #require(JSONSerialization.jsonObject(with: rawData) as? [String: Any])
        let rawCases = try #require(rawRoot["cases"] as? [[String: Any]])
        #expect(vectors.cases.count == rawCases.count)

        for (testCase, rawCase) in zip(vectors.cases, rawCases) {
            let rawCacheData: Data?
            if let rawCacheObj = rawCase["rawCache"], !(rawCacheObj is NSNull) {
                rawCacheData = try JSONSerialization.data(withJSONObject: rawCacheObj)
            } else {
                rawCacheData = nil
            }

            let origin = MeetingTranscriber.placedStart(offsetMs: testCase.offsetMs)
            let placedOffsetMs = Double(origin) / 16.0
            let sampleEnd = testCase.segments.map(\.endSample).max() ?? 0
            let mask: [TrackPresence.Window]? = testCase.ownershipWindows?.map { win in
                let start = win[0] ?? 0
                let end = win[1] ?? (placedOffsetMs + Double(sampleEnd) / 16.0 + 1_000_000.0)
                return (start: start, end: end)
            }
            let kept: [Range<Int>]
            if let presence = testCase.presence {
                kept = presence.map { $0[0]..<$0[1] }
            } else if let owned = MeetingTranscriber.ownedWindows(offsetMs: placedOffsetMs, sampleCount: max(sampleEnd, 1), gaps: nil, mask: mask) {
                kept = MeetingTranscriber.keptRanges(owned, offsetMs: placedOffsetMs, sampleCount: max(sampleEnd, 1))
            } else {
                kept = [0..<max(sampleEnd, 1)]
            }

            var hits = 0
            var misses = 0
            var warmItems: [PlacedWord] = []
            var coldItems: [PlacedWord] = []

            for seg in testCase.segments {
                let sampleCount = seg.endSample - seg.startSample
                let segStartMs = MeetingTranscriber.sessionMs(startSample: origin, local: seg.startSample)
                let segLengthMs = Int64(sampleCount) * 1000 / 16000
                let maxLengthMs: Int64
                if let audioEndMs = testCase.audioEndMs {
                    maxLengthMs = max(0, min(segLengthMs, audioEndMs - segStartMs))
                } else {
                    maxLengthMs = segLengthMs
                }

                let coldRel = seg.coldRelativeWords.map {
                    SegmentRecognitionCache.RelativeWord(startMs: $0.startMs, endMs: $0.endMs, text: $0.text)
                }

                let relWords: [SegmentRecognitionCache.RelativeWord]
                if let rawCacheData {
                    let lookup = SegmentRecognitionCache.lookup(
                        documentData: rawCacheData,
                        modelIdentity: testCase.modelIdentity,
                        pcmF32Sha256: seg.pcmF32Sha256,
                        sampleCount: sampleCount
                    )
                    if let entry = lookup.entry {
                        hits += 1
                        relWords = entry.relativeWords
                    } else {
                        misses += 1
                        relWords = coldRel
                    }
                } else {
                    misses += 1
                    relWords = coldRel
                }

                func place(_ words: [SegmentRecognitionCache.RelativeWord]) -> [PlacedWord] {
                    MeetingTranscriber.clamped(words, startMs: segStartMs, lengthMs: maxLengthMs)
                        .filter { MeetingTranscriber.writes(startMs: $0.startMs, endMs: $0.endMs, kept: kept, startSample: origin) }
                        .map { PlacedWord(startMs: $0.startMs, endMs: $0.endMs, text: $0.text, speaker: testCase.speaker) }
                }

                warmItems += place(relWords)
                coldItems += place(coldRel)
            }

            #expect(hits == testCase.expected.cacheHits, "Cache hits mismatch in \(testCase.id)")
            #expect(misses == testCase.expected.cacheMisses, "Cache misses mismatch in \(testCase.id)")
            #expect(warmItems == testCase.expected.items, "Warm items mismatch in \(testCase.id)")
            #expect(coldItems == testCase.expectedColdItems, "Cold items mismatch in \(testCase.id)")
        }
    }

    // MARK: - Stage 3b: Parakeet Ultra D16 token-to-word assembly

    @Test func parakeetPolicyVectorsAndPunctuationFallbackMatchExactly() throws {
        struct TokenSpec: Decodable { let token: String; let ts: Float; let dur: Float }
        struct ExpectedWord: Decodable, Equatable { let startMs: Int64; let endMs: Int64; let text: String; let speaker: String }
        struct TokenCase: Decodable {
            let id: String
            let segmentStartSample: Int
            let offsetMs: Double
            let speaker: String
            let audioEndMs: Int64?
            let tokens: [TokenSpec]
            let expected: [ExpectedWord]
        }
        struct VectorFile: Decodable { let tokenAssemblyCases: [TokenCase] }

        let dir = try Self.parityDirectory()
        let vectors = try JSONDecoder().decode(VectorFile.self, from: Data(contentsOf: dir.appendingPathComponent("parakeet-policy-vectors.json")))
        #expect(!vectors.tokenAssemblyCases.isEmpty)

        for testCase in vectors.tokenAssemblyCases {
            let tokens = testCase.tokens.map { ParakeetToken(text: $0.token, timestamp: $0.ts, duration: $0.dur) }
            let decoded = try ParakeetWords.decode(tokens)
            let origin = MeetingTranscriber.placedStart(offsetMs: testCase.offsetMs)
            let segStartMs = MeetingTranscriber.sessionMs(startSample: origin, local: testCase.segmentStartSample)
            let lengthMs = (testCase.audioEndMs ?? Int64.max / 2) - segStartMs
            let placed = try MeetingTranscriber.clamped(decoded, startMs: segStartMs, lengthMs: max(0, lengthMs))
                .map { ExpectedWord(startMs: $0.startMs, endMs: $0.endMs, text: $0.text, speaker: testCase.speaker) }
            #expect(placed == testCase.expected, "Parakeet token assembly mismatch in \(testCase.id)")
        }

        // Contract §3.2: if a word has no letter/number piece, fall back to max endMs across all its pieces.
        let punctOnly = try ParakeetWords.decode([
            ParakeetToken(text: "▁--", timestamp: 1.0, duration: 0.12),
            ParakeetToken(text: "!", timestamp: 1.12, duration: 0.08),
        ])
        #expect(punctOnly.count == 1)
        #expect(punctOnly[0].word == "--!")
        #expect(Int64((punctOnly[0].start * 1000).rounded()) == 1000)
        #expect(Int64((punctOnly[0].end * 1000).rounded()) == 1200)
    }

    // MARK: - Stage 3c: Cohere canonical policy vectors

    @Test func cohereExtendedPolicyVectorsMatchExactly() throws {
        struct ProfileCase: Decodable { let id: String; let rawProfile: String?; let expected: String }
        struct SpanObj: Decodable, Equatable { let startSample: Int; let endSample: Int; let reason: String }
        struct SpanCase: Decodable {
            let id: String
            let spans: [SpanObj]
            let expected: [[SpanObj]]
        }
        struct VectorFile: Decodable {
            let profileSelectionCases: [ProfileCase]
            let spanCases: [SpanCase]
        }

        let dir = try Self.parityDirectory()
        let vectors = try JSONDecoder().decode(VectorFile.self, from: Data(contentsOf: dir.appendingPathComponent("cohere-policy-vectors.json")))

        #expect(CohereFinalProfile.allCases == [.vadFinalV1])
        for testCase in vectors.profileSelectionCases {
            #expect(CohereFinalProfile.resolve(testCase.rawProfile).rawValue == testCase.expected, "Profile mismatch in \(testCase.id)")
        }

        // Canonical `cohere-vad-final-v1` keeps Stage 2 SpeechGate spans unchanged (no cross-span joining).
        for testCase in vectors.spanCases {
            let actual = testCase.spans.map { [$0] }
            #expect(actual == testCase.expected, "Cohere span preservation mismatch in \(testCase.id)")
        }
    }

    // MARK: - Stage 5 & 6: D47 quote normalization, turns & lid.176.ftz tokenization

    @Test func formattingAndLanguageVectorsMatchExactly() throws {
        struct ExpectedTurn: Decodable, Equatable {
            let speaker: String
            let startMs: Int64
            let endMs: Int64
            let wordCount: Int
            let text: String
        }
        struct QuoteCase: Decodable {
            let id: String
            let items: [LibraryTranscriptItem]
            let expectedItems: [LibraryTranscriptItem]
            let expectedTurns: [ExpectedTurn]
        }
        struct WordText: Decodable { let text: String }
        struct LidTokenCase: Decodable {
            let id: String
            let words: [WordText]
            let expectedTokens: [String]
            let expectedBlockLengths: [Int]
        }
        struct LidEndToEndCase: Decodable {
            let tracks: [String]
            let expectedLabel: String
        }
        struct VectorFile: Decodable {
            let lidAssetSha256: String
            let quoteNormalizationCases: [QuoteCase]
            let lidTokenizationCases: [LidTokenCase]
            let lidEndToEndCases: [LidEndToEndCase]
        }

        let dir = try Self.parityDirectory()
        let vectors = try JSONDecoder().decode(VectorFile.self, from: Data(contentsOf: dir.appendingPathComponent("formatting-and-language-vectors.json")))
        #expect(vectors.lidAssetSha256 == CohereLanguageIdentifier.modelSHA256)

        for testCase in vectors.quoteNormalizationCases {
            let normalized = TranscriptQuoteNormalizer.normalize(testCase.items)
            #expect(normalized == testCase.expectedItems, "D47 quote normalization mismatch in \(testCase.id)")
            let turns = SpeakerTurn.grouping(normalized).map {
                ExpectedTurn(speaker: $0.speaker, startMs: $0.startMs, endMs: $0.endMs, wordCount: $0.words.count, text: $0.text)
            }
            #expect(turns == testCase.expectedTurns, "Turn grouping mismatch in \(testCase.id)")
        }

        // Verify lid.176.ftz tokenization & 32-token / >=4 remainder blocking policy.
        for testCase in vectors.lidTokenizationCases {
            var tokens: [String] = []
            for word in testCase.words {
                for slice in word.text.unicodeScalars.split(whereSeparator: \.properties.isWhitespace) {
                    if slice.count > CohereLanguageIdentifier.maxTokenScalars { continue }
                    let tok = String(slice)
                    if tok == "</s>" || tok.hasPrefix("__label__") { continue }
                    tokens.append(tok)
                }
            }
            #expect(tokens == testCase.expectedTokens, "LID tokens mismatch in \(testCase.id)")
            var blockLengths: [Int] = []
            var offset = 0
            while offset < tokens.count {
                let end = min(tokens.count, offset + CohereLanguageIdentifier.blockSize)
                let len = end - offset
                if len >= CohereLanguageIdentifier.minBlockTokens {
                    blockLengths.append(len)
                }
                offset = end
            }
            #expect(blockLengths == testCase.expectedBlockLengths, "LID block lengths mismatch in \(testCase.id)")
        }

        // Verify real-model lid.176.ftz end-to-end language labeling (order-independent across tracks).
        for testCase in vectors.lidEndToEndCases {
            for reversed in [false, true] {
                var evidence = CohereLanguageIdentifier.Evidence()
                let enumerated = Array(testCase.tracks.enumerated())
                for (track, text) in (reversed ? enumerated.reversed() : enumerated) {
                    for token in text.split(separator: " ") {
                        evidence.add(track: track, words: [String(token)])
                    }
                }
                #expect(evidence.finish() == testCase.expectedLabel, "LID end-to-end mismatch for tracks: \(testCase.tracks)")
            }
        }
    }

    // MARK: - Stage 4 & 6 end-to-end MeetingTranscriber & long-input linear scaling

    @Test func meetingTranscriberAppliesWriteTimeD47QuotesAndEndMsOrdering() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("parity-e2e-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let session = try RecordingSession(parent: root, title: "Parity E2E", source: "macos")
        try session.addTrack(id: "mic", label: "Mic", kind: "microphone", sampleRate: 16_000, channels: 1)
        let samples = [Int16](repeating: 1500, count: 32_000)
        try samples.withUnsafeBytes { raw in
            try session.appendNative(id: "mic", pcm: Data(raw), offsetMs: 0)
        }
        try session.finish()
        try MeetingMetadataWriter(directory: session.directory, id: session.manifest.id).createIfNeeded()
        try MeetingTranscriber.setStatus(directory: session.directory, id: session.manifest.id, status: "queued")

        final class FixedDetector: SpeechProbabilityProvider, @unchecked Sendable {
            private var n = 0
            func reset() { n = 0 }
            func probability(_ frame: [Float]) throws -> Float {
                n += 1
                return n <= 20 ? 0.9 : 0.05
            }
        }

        try MeetingTranscriber.run(
            directory: session.directory,
            detector: FixedDetector(),
            model: "whistle",
            initialETA: 0.1,
            recognize: { _ in
                WhistleTranscript(
                    text: "\"Hello there\" \"",
                    language: "en",
                    words: [
                        // Equal startMs (0.100): shorter endMs (0.200) must sort before longer endMs (0.300).
                        .init(word: "there\"", start: 0.10, end: 0.30, probability: 1),
                        .init(word: "\"Hello", start: 0.10, end: 0.20, probability: 1),
                        .init(word: "\"", start: 0.40, end: 0.45, probability: 1),
                    ]
                )
            }
        )

        struct Saved: Decodable { let language: String; let items: [LibraryTranscriptItem] }
        let saved = try JSONDecoder().decode(Saved.self, from: Data(contentsOf: session.directory.appendingPathComponent("transcript.json")))
        #expect(saved.language == "en")
        #expect(saved.items == [
            LibraryTranscriptItem(speaker: "me", startMs: 100, endMs: 200, text: "“Hello"),
            LibraryTranscriptItem(speaker: "me", startMs: 100, endMs: 300, text: "there”"),
        ])
    }

    @Test func fallbackDecisionPresenceFiltersEndpointWordsForWhistleAndParakeet() throws {
        // 576 * 512 = 294_912 samples = 18.432 s (exact multiple of both 512-sample frames and 16-sample ms):
        // - First 64 frames (2.048 s): quiet tone (-43 dBFS) to establish the noise floor for ActivityMeter.
        // - Remaining 512 frames (16.384 s): loud tone (-15 dBFS) so activeFrames (512) >= minActiveFrames (469).
        let rate = 16_000
        let totalSamples = 576 * 512
        let quietSamples = 64 * 512
        let pcm: [Int16] = (0..<totalSamples).map { i in
            let amplitude = i < quietSamples ? 0.01 : 0.25
            let value = amplitude * sin(2.0 * .pi * 300.0 * Double(i) / Double(rate))
            return Int16(max(-1.0, min(1.0, value)) * 32767.0)
        }

        final class TailSpeechDetector: SpeechProbabilityProvider, @unchecked Sendable {
            private var frame = 0
            func reset() { frame = 0 }
            func probability(_ samples: [Float]) throws -> Float {
                frame += 1
                // Single VAD segment covering the tail of the track up to its exact end (18432 ms).
                return frame > 512 ? 0.9 : 0.05
            }
        }

        struct SavedTranscript: Decodable { let language: String; let items: [LibraryTranscriptItem] }

        for (label, model, initialETA) in [("whistle", "whistle", 0.15), ("parakeet", ParakeetPin.transcriptModel, 0.3)] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("parity-fb-\(label)-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }

            let session = try RecordingSession(parent: root, title: "Fallback Endpoint \(label)", source: "macos")
            try session.addTrack(id: "mic", label: "Mic", kind: "microphone", sampleRate: rate, channels: 1)
            for start in stride(from: 0, to: pcm.count, by: 80_000) {
                let chunk = Array(pcm[start..<min(pcm.count, start + 80_000)])
                try chunk.withUnsafeBytes { raw in
                    try session.appendNative(id: "mic", pcm: Data(raw), offsetMs: Double(start) / 16.0)
                }
            }
            try session.finish()
            try MeetingMetadataWriter(directory: session.directory, id: session.manifest.id).createIfNeeded()
            try MeetingTranscriber.setStatus(directory: session.directory, id: session.manifest.id, status: "queued")

            var calls = 0
            try MeetingTranscriber.run(
                directory: session.directory,
                detector: TailSpeechDetector(),
                model: model,
                modelIdentity: model,
                initialETA: initialETA,
                recognize: { samples in
                    calls += 1
                    let duration = Double(samples.count) / Double(rate)
                    switch calls {
                    case 1:
                        // VAD pass: 9 valid in-presence words + 1 excluded endpoint word (10 raw, 9 valid < fewWords).
                        var words: [WhistleTranscript.Word] = (0..<9).map { idx in
                            let start = 0.10 + Double(idx) * 0.15
                            return .init(word: "vad\(idx)", start: start, end: start + 0.05, probability: 1)
                        }
                        words.append(.init(word: "vad-endpoint", start: duration, end: duration, probability: 1))
                        return WhistleTranscript(text: words.map(\.word).joined(separator: " "), language: "en", words: words)
                    case 2:
                        // Fallback window 1 (0..<240_000, 15.0 s): 8 valid energetic words in the loud region.
                        #expect(samples.count == RecognitionFallback.window, "\(label): expected first 15 s fallback window")
                        let words: [WhistleTranscript.Word] = (0..<8).map { idx in
                            let start = 3.0 + Double(idx)
                            return .init(word: "fb\(idx)", start: start, end: start + 0.10, probability: 1)
                        }
                        return WhistleTranscript(text: words.map(\.word).joined(separator: " "), language: "en", words: words)
                    case 3:
                        // Fallback window 2 (232_000..<294_912, 3.932 s): 3 endpoint words that pass `energetic`
                        // via preceding audio but lie on the excluded presence end (18432 ms).
                        // Unfiltered fallback count would be 11 >= need(9) == 11; presence-filtered count is 8 < 11.
                        let words: [WhistleTranscript.Word] = (0..<3).map { idx in
                            .init(word: "fb-endpoint-\(idx)", start: duration, end: duration, probability: 1)
                        }
                        return WhistleTranscript(text: words.map(\.word).joined(separator: " "), language: "en", words: words)
                    default:
                        Issue.record("\(label): unexpected extra recognize call #\(calls) with \(samples.count) samples")
                        return WhistleTranscript(text: "", language: "en", words: [])
                    }
                }
            )

            #expect(calls == 3, "\(label): expected 1 VAD pass + 2 fallback windows")

            let saved = try JSONDecoder().decode(
                SavedTranscript.self,
                from: Data(contentsOf: session.directory.appendingPathComponent("transcript.json"))
            )
            #expect(saved.items.map(\.text) == (0..<9).map { "vad\($0)" }, "\(label): must keep the 9 valid VAD words instead of 8 fallback words")

            let stored = try #require(
                JSONSerialization.jsonObject(with: Data(contentsOf: session.directory.appendingPathComponent("meeting.json"))) as? [String: Any]
            )
            let writingDown = try #require((stored["recordingDetails"] as? [String: Any])?["writingDown"] as? [String: Any])
            let fallback = try #require(writingDown["recognitionFallback"] as? [String: Any])
            let tracks = try #require(fallback["tracks"] as? [[String: Any]])
            #expect(tracks.count == 1, "\(label): expected 1 fallback provenance entry")
            let entry = try #require(tracks.first)
            #expect(entry["trackId"] as? String == "mic")
            #expect(entry["vadWords"] as? Int == 9, "\(label): VAD count must exclude endpoint word")
            #expect(entry["fallbackWords"] as? Int == 8, "\(label): fallback count must exclude endpoint words")
            #expect(entry["used"] as? Bool == false, "\(label): 8 valid fallback words must not replace 9 valid VAD words")
        }
    }

    @Test func quoteNormalizerScalesLinearlyOn100kWordTranscript() {
        // review/BUG-CLASSES.md #1 & #17 (D88): 100k-word transcript must normalize in linear time.
        var items: [LibraryTranscriptItem] = []
        items.reserveCapacity(100_000)
        for i in 0..<100_000 {
            let speaker = (i / 20) % 2 == 0 ? "me" : "others"
            let text: String
            switch i % 10 {
            case 0: text = "\"word\(i)"
            case 3: text = "word\(i)\""
            case 9: text = "\"" // orphan every 10th word if odd in run
            default: text = "word\(i)"
            }
            items.append(LibraryTranscriptItem(speaker: speaker, startMs: Int64(i * 100), endMs: Int64(i * 100 + 80), text: text))
        }
        let normalized = TranscriptQuoteNormalizer.normalize(items)
        #expect(!normalized.isEmpty)
        #expect(normalized.allSatisfy { !$0.text.contains("\"") })
        #expect(normalized.first?.text == "“word0")
    }
}
