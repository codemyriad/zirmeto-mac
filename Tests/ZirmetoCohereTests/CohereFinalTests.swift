// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import CryptoKit
import Testing
@testable import ZirmetoCohere
@testable import ZirmetoTranscription
import ZirmetoLibrary
import ZirmetoRecording
import ZirmetoWhistle

/// Deterministic frame-indexed probability provider so SegmentedAudio produces exact VAD spans without ONNX.
private final class IndexedSpeechDetector: SpeechProbabilityProvider, @unchecked Sendable {
    private let speechRanges: [Range<Int>]
    private var frameIndex = 0

    init(speechRanges: [Range<Int>]) {
        self.speechRanges = speechRanges
    }

    func reset() {
        frameIndex = 0
    }

    func probability(_ frame: [Float]) throws -> Float {
        let start = frameIndex * 512
        let mid = start + 256
        frameIndex += 1
        return speechRanges.contains(where: { $0.contains(mid) }) ? 0.95 : 0.01
    }
}

/// Answers by passage length, so each passage of a meeting can have its own result.
private struct LengthBackend: CohereRuntimeBackend {
    let selectedBackend: String
    let outputs: [Int: CohereRawOutput]

    func decode(samples: [Float], language: String?) throws -> CohereRawOutput {
        outputs[samples.count] ?? .init(text: "", words: [])
    }
}

private struct SavedTranscript: Decodable, Equatable {
    let language: String
    let items: [LibraryTranscriptItem]
}

struct CohereFinalTests {
    private static func sha256(_ url: URL) throws -> String {
        let data = try Data(contentsOf: url)
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func writePCM16Wav(to url: URL, sampleCount: Int, sampleRate: Int = 16_000, amplitude: Int16 = 2000) throws {
        var data = Data()
        let dataSize = UInt32(sampleCount * 2)
        let riffSize = 36 + dataSize
        data.append(contentsOf: "RIFF".utf8)
        withUnsafeBytes(of: riffSize.littleEndian) { data.append(contentsOf: $0) }
        data.append(contentsOf: "WAVE".utf8)
        data.append(contentsOf: "fmt ".utf8)
        withUnsafeBytes(of: UInt32(16).littleEndian) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt16(1).littleEndian) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt16(1).littleEndian) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt32(sampleRate).littleEndian) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt32(sampleRate * 2).littleEndian) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt16(2).littleEndian) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt16(16).littleEndian) { data.append(contentsOf: $0) }
        data.append(contentsOf: "data".utf8)
        withUnsafeBytes(of: dataSize.littleEndian) { data.append(contentsOf: $0) }
        var samples = [Int16](repeating: 0, count: sampleCount)
        for i in 0..<sampleCount {
            let phase = Double(i) * 2.0 * .pi * 440.0 / Double(sampleRate)
            samples[i] = Int16(Double(amplitude) * sin(phase))
        }
        samples.withUnsafeBytes { data.append(contentsOf: $0) }
        try data.write(to: url, options: .atomic)
    }

    /// Reads raw PCM16LE bytes from a RIFF/WAVE file's `data` chunk (skipping LIST/INFO metadata chunks).
    private static func readWAVPCM16Data(_ url: URL) throws -> Data {
        let raw = try Data(contentsOf: url)
        func u32(_ at: Int) -> Int { raw.withUnsafeBytes { Int(UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: at, as: UInt32.self))) } }
        var offset = 12
        while offset + 8 <= raw.count {
            let tag = raw[offset..<(offset + 4)]
            let size = u32(offset + 4)
            let body = offset + 8
            if tag == Data("data".utf8) {
                return Data(raw[body..<min(raw.count, body + size)])
            }
            offset = body + size + (size & 1)
        }
        throw TranscriptionFailure.audioFormat
    }

    private static func makeRecordedWAVMeeting(root: URL, audioURL: URL, frameCount: Int) throws -> URL {
        let pcm = try readWAVPCM16Data(audioURL)
        #expect(pcm.count == frameCount * 2)
        let session = try RecordingSession(parent: root, title: "Cohere Canonical", source: "macos")
        try session.addTrack(id: "source", label: "Source", kind: "media", sampleRate: 16_000, channels: 1)
        let chunkFrames = 4_000 // 250 ms
        var offset = 0
        while offset < frameCount {
            let count = min(chunkFrames, frameCount - offset)
            let chunk = Data(pcm[(offset * 2)..<((offset + count) * 2)])
            try session.appendNative(id: "source", pcm: chunk, offsetMs: Double(offset) * 1000.0 / 16_000.0)
            offset += count
        }
        try session.finish()
        try MeetingMetadataWriter(directory: session.directory, id: session.manifest.id).createIfNeeded()
        try MeetingTranscriber.setStatus(directory: session.directory, id: session.manifest.id, status: "queued")
        return session.directory
    }

    private static func readTranscript(_ meetingDir: URL) throws -> SavedTranscript {
        let data = try Data(contentsOf: meetingDir.appendingPathComponent("transcript.json"))
        return try JSONDecoder().decode(SavedTranscript.self, from: data)
    }

    private static func readRecognitionProfile(_ meetingDir: URL) throws -> String? {
        let data = try Data(contentsOf: meetingDir.appendingPathComponent("meeting.json"))
        let obj = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let details = obj["recordingDetails"] as? [String: Any]
        let writing = details?["writingDown"] as? [String: Any]
        return writing?["recognitionProfile"] as? String
    }

    @Test func canonicalProfileResolvesMissingUnknownAndRetiredValuesAndLanguageModelChecksumMatches() throws {
        #expect(CohereFinalProfile.allCases == [.vadFinalV1])
        #expect(CohereFinalProfile.resolve(nil) == .vadFinalV1)
        #expect(CohereFinalProfile.resolve("") == .vadFinalV1)
        #expect(CohereFinalProfile.resolve("  ") == .vadFinalV1)
        #expect(CohereFinalProfile.resolve("cohere-vad-final-v1") == .vadFinalV1)
        #expect(CohereFinalProfile.resolve("cohere-final-v1") == .vadFinalV1)
        #expect(CohereFinalProfile.resolve("cohere-future-v9") == .vadFinalV1)

        let lidURL = try #require(CohereLanguageIdentifier.defaultModelURL())
        #expect(try Self.sha256(lidURL) == CohereLanguageIdentifier.modelSHA256)
    }

    @Test func damagedLanguageModelFallsBackToUndWithoutThrowing() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("cohere-corrupt-lid-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        try Data("not a valid fasttext model".utf8).write(to: tmp)
        var corruptEvidence = CohereLanguageIdentifier.Evidence(modelURL: tmp)
        corruptEvidence.add(track: 0, words: ["Buongiorno", "a", "tutti", "oggi", "parliamo", "della", "nostra", "prossima", "riunione"])
        #expect(corruptEvidence.finish() == "und")

        #expect(throws: CohereLanguageIdentifier.Failure.checksumMismatch) {
            _ = try CohereLanguageIdentifier.Classifier(data: Data("corrupt".utf8))
        }
    }

    /// One passage whose text cannot be timed must not take the rest of the meeting with it.
    @Test(arguments: ["cpu only", "low memory", "cpu cannot time it", "cpu hears nothing"])
    func meetingFinishesWithoutThePassageThatCannotBeTimed(_ situation: String) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cohere-untimed-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let wavURL = root.appendingPathComponent("three-spans.wav")
        try Self.writePCM16Wav(to: wavURL, sampleCount: 160_000)
        let spans = [0..<16_000, 44_800..<76_800, 108_800..<156_800]
        let audio = try SegmentedAudio(url: wavURL, detector: IndexedSpeechDetector(speechRanges: spans))
        #expect(audio.segments.count == 3)
        let counts = try audio.segments.map { try audio.samples($0).count }
        #expect(Set(counts).count == 3)

        func passage(_ words: [String]) -> CohereRawOutput {
            .init(text: words.joined(separator: " "), words: words.enumerated().map {
                .init(text: $1, t0Ms: Int64($0 * 100), t1Ms: Int64($0 * 100 + 90))
            })
        }
        let first = ["We", "start", "with", "the", "budget"], last = ["Then", "we", "agree", "on", "a", "date"]
        let untimed = CohereRawOutput(text: "missing", words: [])
        let outputs = [counts[0]: passage(first), counts[1]: untimed, counts[2]: passage(last)]
        let engine = CohereEngine(backend: LengthBackend(selectedBackend: situation == "cpu only" ? "cpu" : "metal", outputs: outputs))
        let cpu = LengthBackend(selectedBackend: "cpu", outputs: situation == "cpu hears nothing" ? [:] : outputs)
        let meeting = try Self.makeRecordedWAVMeeting(root: root, audioURL: wavURL, frameCount: 160_000)
        try MeetingTranscriber.run(
            directory: meeting,
            detector: IndexedSpeechDetector(speechRanges: spans),
            model: CoherePin.transcriptModel,
            modelIdentity: CoherePin.transcriptModel,
            initialETA: 0.25,
            initialLanguage: "und",
            cohereProfile: .vadFinalV1,
            recognize: { samples in
                try engine.transcribeSegment(
                    samples: samples, language: nil,
                    memory: { situation == "low memory" ? 0 : .max }, openCPU: { cpu })
            }
        )
        #expect(try Self.readTranscript(meeting).items.map(\.text) == first + last)
        let stored = try #require(JSONSerialization.jsonObject(
            with: Data(contentsOf: meeting.appendingPathComponent("meeting.json"))) as? [String: Any])
        #expect((stored["transcript"] as? [String: Any])?["status"] as? String == "done")
        let writing = (stored["recordingDetails"] as? [String: Any])?["writingDown"] as? [String: Any]
        let lost = writing?["untimedPassages"] as? [[String: Any]] ?? []
        #expect(lost.count == (situation == "cpu hears nothing" ? 0 : 1))
        if let passage = lost.first {
            #expect(passage["startMs"] as? Int == audio.segments[1].startSample / 16)
            #expect(passage["durationMs"] as? Int == counts[1] / 16)
        }
    }

    @Test func canonicalProfilePersistenceAndCacheEquivalenceAcrossCacheModes() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cohere-vad-final-e2e-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        // 6.0 s audio with two short speech spans separated by a short gap that must remain separate under cohere-vad-final-v1.
        let wavURL = root.appendingPathComponent("two-spans.wav")
        try Self.writePCM16Wav(to: wavURL, sampleCount: 96_000)
        let span1 = 0..<16_000        // 0.0 s .. 1.0 s
        let span2 = 44_800..<76_800   // 2.8 s .. 4.8 s

        let probeDetector = IndexedSpeechDetector(speechRanges: [span1, span2])
        let probeAudio = try SegmentedAudio(url: wavURL, detector: probeDetector)
        #expect(probeAudio.segments.count == 2)
        let seg0 = probeAudio.segments[0]
        let seg1 = probeAudio.segments[1]
        #expect(seg1.startSample > seg0.endSample)
        let seg0Samples = try probeAudio.samples(seg0)
        let seg1Samples = try probeAudio.samples(seg1)

        func makeRecognizer(decodeLog: UnsafeMutablePointer<[Int]>?) -> ([Float]) throws -> WhistleTranscript {
            return { samples in
                decodeLog?.pointee.append(samples.count)
                if samples.count == seg0Samples.count {
                    return WhistleTranscript(
                        text: "Buongiorno a tutti.",
                        language: "und",
                        words: [
                            .init(word: "Buongiorno", start: 0.05, end: 0.45, probability: 1),
                            .init(word: "a", start: 0.45, end: 0.55, probability: 1),
                            .init(word: "tutti.", start: 0.55, end: 0.95, probability: 1)
                        ]
                    )
                }
                return WhistleTranscript(
                    text: "Oggi parliamo della nostra prossima riunione.",
                    language: "und",
                    words: [
                        .init(word: "Oggi", start: 0.05, end: 0.35, probability: 1),
                        .init(word: "parliamo", start: 0.35, end: 0.80, probability: 1),
                        .init(word: "della", start: 0.80, end: 1.10, probability: 1),
                        .init(word: "nostra", start: 1.10, end: 1.50, probability: 1),
                        .init(word: "prossima", start: 1.50, end: 1.90, probability: 1),
                        .init(word: "riunione.", start: 1.90, end: 2.10, probability: 1)
                    ]
                )
            }
        }

        // Canonical profile (`cohere-vad-final-v1`): keeps both VAD spans separate, persists profile, labels offline as "it".
        var coldDecodeCounts: [Int] = []
        let coldMeeting = try Self.makeRecordedWAVMeeting(root: root, audioURL: wavURL, frameCount: 96_000)
        try MeetingTranscriber.run(
            directory: coldMeeting,
            detector: IndexedSpeechDetector(speechRanges: [span1, span2]),
            model: CoherePin.transcriptModel,
            modelIdentity: CoherePin.transcriptModel,
            initialETA: 0.25,
            initialLanguage: "und",
            cohereProfile: .vadFinalV1,
            recognize: makeRecognizer(decodeLog: &coldDecodeCounts)
        )
        #expect(coldDecodeCounts == [seg0Samples.count, seg1Samples.count])
        #expect(try Self.readRecognitionProfile(coldMeeting) == "cohere-vad-final-v1")
        let coldTranscript = try Self.readTranscript(coldMeeting)
        #expect(coldTranscript.language == "it")
        #expect(coldTranscript.items.count == 9)

        let rawRecognizer = makeRecognizer(decodeLog: nil)
        let entry0 = try #require(SegmentRecognitionCache.entry(from: try rawRecognizer(seg0Samples), sampleCount: seg0Samples.count))
        let entry1 = try #require(SegmentRecognitionCache.entry(from: try rawRecognizer(seg1Samples), sampleCount: seg1Samples.count))
        let key0 = try #require(SegmentRecognitionCache.deriveKey(modelIdentity: CoherePin.transcriptModel, samples: seg0Samples))
        let key1 = try #require(SegmentRecognitionCache.deriveKey(modelIdentity: CoherePin.transcriptModel, samples: seg1Samples))

        enum CacheMode { case partial, warm, staleWrongModel, corruptJSON }
        for mode in [CacheMode.partial, .warm, .staleWrongModel, .corruptJSON] {
            let dir = try Self.makeRecordedWAVMeeting(root: root, audioURL: wavURL, frameCount: 96_000)
            switch mode {
            case .partial:
                var cache = SegmentRecognitionCache.Store(modelIdentity: CoherePin.transcriptModel)
                cache.insert(key: key0, entry: entry0)
                try cache.saveAtomically(to: dir)
            case .warm:
                var cache = SegmentRecognitionCache.Store(modelIdentity: CoherePin.transcriptModel)
                cache.insert(key: key0, entry: entry0)
                cache.insert(key: key1, entry: entry1)
                try cache.saveAtomically(to: dir)
            case .staleWrongModel:
                var cache = SegmentRecognitionCache.Store(modelIdentity: "cohere-transcribe-2-nano-q4km-v1@0000000000000000000000000000000000000000000000000000000000000000")
                cache.insert(key: key0, entry: entry0)
                try cache.saveAtomically(to: dir)
            case .corruptJSON:
                try Data("{not valid json".utf8).write(to: dir.appendingPathComponent(SegmentRecognitionCache.filename))
            }

            var modeDecodeCounts: [Int] = []
            try MeetingTranscriber.run(
                directory: dir,
                detector: IndexedSpeechDetector(speechRanges: [span1, span2]),
                model: CoherePin.transcriptModel,
                modelIdentity: CoherePin.transcriptModel,
                initialETA: 0.25,
                initialLanguage: "und",
                cohereProfile: .vadFinalV1,
                recognize: makeRecognizer(decodeLog: &modeDecodeCounts)
            )
            switch mode {
            case .partial:
                #expect(modeDecodeCounts == [seg1Samples.count])
            case .warm:
                #expect(modeDecodeCounts.isEmpty)
            case .staleWrongModel, .corruptJSON:
                #expect(modeDecodeCounts == [seg0Samples.count, seg1Samples.count])
            }
            let actual = try Self.readTranscript(dir)
            #expect(actual == coldTranscript, "Cache mode \(mode) diverged from cold output")
            #expect(try Self.readRecognitionProfile(dir) == "cohere-vad-final-v1")
        }
    }

    @Test func afterStopAndLiveFollowerProduceIdenticalFinals() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cohere-live-vs-afterstop-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let wavURL = root.appendingPathComponent("live.wav")
        try Self.writePCM16Wav(to: wavURL, sampleCount: 96_000)
        let pcm = try Self.readWAVPCM16Data(wavURL)
        let span1 = 0..<16_000
        let span2 = 44_800..<76_800

        // Pure PCM-keyed recognizer (depends strictly on input samples, never on live state or order).
        let recognize: @Sendable ([Float]) throws -> WhistleTranscript = { samples in
            let dur = Double(samples.count) / 16_000.0
            return WhistleTranscript(
                text: "Oggi parliamo della nostra prossima riunione.",
                language: "und",
                words: [
                    .init(word: "Oggi", start: 0.05, end: min(dur, 0.30), probability: 1),
                    .init(word: "parliamo", start: min(dur, 0.30), end: min(dur, 0.60), probability: 1),
                    .init(word: "della", start: min(dur, 0.60), end: min(dur, 0.85), probability: 1),
                    .init(word: "nostra", start: min(dur, 0.85), end: min(dur, 1.15), probability: 1),
                    .init(word: "prossima", start: min(dur, 1.15), end: min(dur, 1.45), probability: 1),
                    .init(word: "riunione.", start: min(dur, 1.45), end: min(dur, 1.80), probability: 1)
                ]
            )
        }

        let liveCacheIdentity = CoherePin.cacheModelIdentity(
            runtimeIdentity: "0.6.0@" + String(repeating: "a", count: 64),
            architecture: "arm64",
            backend: "metal"
        )

        // Path A: cold afterStop (no follower, empty cache).
        let coldDir = try Self.makeRecordedWAVMeeting(root: root, audioURL: wavURL, frameCount: 96_000)
        try MeetingTranscriber.run(
            directory: coldDir,
            detector: IndexedSpeechDetector(speechRanges: [span1, span2]),
            model: CoherePin.transcriptModel,
            modelIdentity: liveCacheIdentity,
            initialETA: 0.25,
            initialLanguage: "und",
            cohereProfile: .vadFinalV1,
            recognize: recognize
        )
        let coldTranscript = try Self.readTranscript(coldDir)
        #expect(try Self.readRecognitionProfile(coldDir) == CohereFinalProfile.vadFinalV1.rawValue)

        // Path B: transcribeWhileRecording (SessionFollower incrementally grows WAV, populates live cache + prefixes, then finalizes).
        let liveSession = try RecordingSession(parent: root, title: "Cohere Live", source: "macos")
        try liveSession.addTrack(id: "source", label: "Source", kind: "media", sampleRate: 16_000, channels: 1)
        try MeetingMetadataWriter(directory: liveSession.directory, id: liveSession.manifest.id).createIfNeeded()
        let follower = try SessionFollower(
            directory: liveSession.directory,
            modelIdentity: liveCacheIdentity,
            makeDetector: { IndexedSpeechDetector(speechRanges: [span1, span2]) },
            recognize: recognize
        )
        let chunkFrames = 4_000
        var offset = 0
        while offset < 96_000 {
            let count = min(chunkFrames, 96_000 - offset)
            let chunk = Data(pcm[(offset * 2)..<((offset + count) * 2)])
            try liveSession.appendNative(id: "source", pcm: chunk, offsetMs: Double(offset) * 1000.0 / 16_000.0)
            if offset % 16_000 == 0 {
                while try follower.step() {}
            }
            offset += count
        }
        try liveSession.finish()
        follower.cancel()
        let prefixes = follower.takeVerifiedPrefixes()
        try MeetingTranscriber.setStatus(directory: liveSession.directory, id: liveSession.manifest.id, status: "queued")
        try MeetingTranscriber.run(
            directory: liveSession.directory,
            detector: IndexedSpeechDetector(speechRanges: [span1, span2]),
            model: CoherePin.transcriptModel,
            modelIdentity: liveCacheIdentity,
            initialETA: 0.25,
            initialLanguage: "und",
            precomputedPrefixes: prefixes,
            cohereProfile: .vadFinalV1,
            recognize: recognize
        )
        let liveTranscript = try Self.readTranscript(liveSession.directory)
        #expect(try Self.readRecognitionProfile(liveSession.directory) == CohereFinalProfile.vadFinalV1.rawValue)
        #expect(liveTranscript == coldTranscript)
    }

    @Test func cacheIdentityMismatchForcesDecodingWhileMatchingIdentityReusesComponentSpans() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cohere-cache-identity-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let wavURL = root.appendingPathComponent("meeting.wav")
        try Self.writePCM16Wav(to: wavURL, sampleCount: 96_000)

        let span1 = 0..<16_000
        let span2 = 44_800..<76_800

        let probeAudio = try SegmentedAudio(url: wavURL, detector: IndexedSpeechDetector(speechRanges: [span1, span2]))
        #expect(probeAudio.segments.count == 2)
        let seg0 = probeAudio.segments[0]
        let seg1 = probeAudio.segments[1]
        #expect(seg1.startSample > seg0.endSample)
        let seg0Samples = try probeAudio.samples(seg0)
        let seg1Samples = try probeAudio.samples(seg1)

        let runtimeA = "0.6.0@" + String(repeating: "a", count: 64)
        let runtimeB = "0.6.0@" + String(repeating: "b", count: 64)
        let cachedIdentity = CoherePin.cacheModelIdentity(runtimeIdentity: runtimeA, architecture: "arm64", backend: "metal")

        // Cached component spans represent prior arm64/metal follower output (distinct timestamps from fresh decode).
        let cachedSeg0 = WhistleTranscript(
            text: "Buongiorno a tutti.",
            language: "und",
            words: [
                .init(word: "Buongiorno", start: 0.10, end: 0.40, probability: 1),
                .init(word: "a", start: 0.40, end: 0.50, probability: 1),
                .init(word: "tutti.", start: 0.50, end: 0.90, probability: 1)
            ]
        )
        let cachedSeg1 = WhistleTranscript(
            text: "Oggi parliamo della riunione.",
            language: "und",
            words: [
                .init(word: "Oggi", start: 0.10, end: 0.40, probability: 1),
                .init(word: "parliamo", start: 0.40, end: 0.90, probability: 1),
                .init(word: "della", start: 0.90, end: 1.30, probability: 1),
                .init(word: "riunione.", start: 1.30, end: 1.90, probability: 1)
            ]
        )
        let entry0 = try #require(SegmentRecognitionCache.entry(from: cachedSeg0, sampleCount: seg0Samples.count))
        let entry1 = try #require(SegmentRecognitionCache.entry(from: cachedSeg1, sampleCount: seg1Samples.count))
        let key0 = try #require(SegmentRecognitionCache.deriveKey(modelIdentity: cachedIdentity, samples: seg0Samples))
        let key1 = try #require(SegmentRecognitionCache.deriveKey(modelIdentity: cachedIdentity, samples: seg1Samples))

        func seedComponentCache(in dir: URL) throws {
            var cache = SegmentRecognitionCache.Store(modelIdentity: cachedIdentity)
            cache.insert(key: key0, entry: entry0)
            cache.insert(key: key1, entry: entry1)
            try cache.saveAtomically(to: dir)
        }

        final class DecodeLog: @unchecked Sendable {
            private let lock = NSLock()
            private var storage: [Int] = []
            func append(_ count: Int) {
                lock.lock()
                storage.append(count)
                lock.unlock()
            }
            var counts: [Int] {
                lock.lock()
                defer { lock.unlock() }
                return storage
            }
        }

        // Fresh recognizer simulates shifted timestamps (e.g. CPU vs Metal).
        func makeCountingRecognizer(log: DecodeLog) -> @Sendable ([Float]) throws -> WhistleTranscript {
            return { samples in
                log.append(samples.count)
                if samples.count == seg0Samples.count {
                    return WhistleTranscript(
                        text: "Buongiorno a tutti.",
                        language: "und",
                        words: [
                            .init(word: "Buongiorno", start: 0.14, end: 0.44, probability: 1),
                            .init(word: "a", start: 0.44, end: 0.54, probability: 1),
                            .init(word: "tutti.", start: 0.54, end: 0.94, probability: 1)
                        ]
                    )
                }
                return WhistleTranscript(
                    text: "Oggi parliamo della riunione.",
                    language: "und",
                    words: [
                        .init(word: "Oggi", start: 0.14, end: 0.44, probability: 1),
                        .init(word: "parliamo", start: 0.44, end: 0.94, probability: 1),
                        .init(word: "della", start: 0.94, end: 1.34, probability: 1),
                        .init(word: "riunione.", start: 1.34, end: 1.94, probability: 1)
                    ]
                )
            }
        }

        // 1. Matching identity reuses cached component spans with 0 decodes.
        do {
            let vadDir = try Self.makeRecordedWAVMeeting(root: root, audioURL: wavURL, frameCount: 96_000)
            try seedComponentCache(in: vadDir)
            let vadLog = DecodeLog()
            try MeetingTranscriber.run(
                directory: vadDir,
                detector: IndexedSpeechDetector(speechRanges: [span1, span2]),
                model: CoherePin.transcriptModel,
                modelIdentity: cachedIdentity,
                initialETA: 0.25,
                initialLanguage: "und",
                cohereProfile: .vadFinalV1,
                recognize: makeCountingRecognizer(log: vadLog)
            )
            #expect(vadLog.counts.isEmpty)
            let vadTranscript = try Self.readTranscript(vadDir)
            #expect(vadTranscript.items.first?.startMs == 100)
        }

        // 2. Mismatched identities (backend, architecture, runtime replacement, or checkpoint-only)
        //    must invalidate the cached component spans and force fresh decoding.
        let mismatchedIdentities: [(label: String, identity: String)] = [
            ("backend-cpu-vs-metal", CoherePin.cacheModelIdentity(runtimeIdentity: runtimeA, architecture: "arm64", backend: "cpu")),
            ("arch-x86_64-vs-arm64", CoherePin.cacheModelIdentity(runtimeIdentity: runtimeA, architecture: "x86_64", backend: "metal")),
            ("runtime-replaced", CoherePin.cacheModelIdentity(runtimeIdentity: runtimeB, architecture: "arm64", backend: "metal")),
            ("checkpoint-only", CoherePin.transcriptModel)
        ]

        for (label, identity) in mismatchedIdentities {
            let vadDir = try Self.makeRecordedWAVMeeting(root: root, audioURL: wavURL, frameCount: 96_000)
            try seedComponentCache(in: vadDir)
            let vadLog = DecodeLog()
            try MeetingTranscriber.run(
                directory: vadDir,
                detector: IndexedSpeechDetector(speechRanges: [span1, span2]),
                model: CoherePin.transcriptModel,
                modelIdentity: identity,
                initialETA: 0.25,
                initialLanguage: "und",
                cohereProfile: .vadFinalV1,
                recognize: makeCountingRecognizer(log: vadLog)
            )
            #expect(vadLog.counts == [seg0Samples.count, seg1Samples.count], "Expected fresh component decodes for \(label) in vadFinalV1")
            let vadTranscript = try Self.readTranscript(vadDir)
            #expect(vadTranscript.items.first?.startMs == 140, "Expected fresh timestamps for \(label) in vadFinalV1")
        }
    }
}
