// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import CryptoKit
import CohereDraftTestBridge
import Testing
@testable import ZirmetoCohere
import ZirmetoModels
import ZirmetoLibrary
import ZirmetoTranscription
import ZirmetoWhistle

private final class StubCohereBackend: CohereRuntimeBackend, @unchecked Sendable {
    private let lock = NSLock()
    let selectedBackend: String
    let runtimeIdentity: String
    var lastLanguage: String?
    var lastSampleCount: Int = 0
    var output: CohereRawOutput

    init(
        output: CohereRawOutput,
        selectedBackend: String = CohereEngine.defaultUseMetal ? "metal" : "cpu",
        runtimeIdentity: String = "0.6.0@" + String(repeating: "a", count: 64)
    ) {
        self.output = output
        self.selectedBackend = selectedBackend
        self.runtimeIdentity = runtimeIdentity
    }

    func decode(samples: [Float], language: String?) throws -> CohereRawOutput {
        lock.lock()
        lastLanguage = language
        lastSampleCount = samples.count
        let result = output
        lock.unlock()
        return result
    }
}

struct CohereTests {
    @Test func leasedModelUsesExactSizeWhileStandaloneRequiresPinnedContent() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent(CoherePin.modelFilename)
        try Data().write(to: file)
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.truncate(atOffset: CoherePin.modelBytes)
        try CohereAssets.verifyModel(file, leased: true)
        #expect(throws: CohereFailure.invalidModel) { try CohereAssets.verifyModel(file, leased: false) }
        let link = root.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        #expect(throws: CohereFailure.invalidModel) { try CohereAssets.verifyModel(link, leased: true) }
        try handle.truncate(atOffset: CoherePin.modelBytes - 1)
        #expect(throws: CohereFailure.invalidModel) { try CohereAssets.verifyModel(file, leased: true) }
    }

    @Test func pinnedManifestMatchesLiveDistArtifact() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let manifestURL = root.appendingPathComponent("Cohere/model-manifest.json")
        let data = try Data(contentsOf: manifestURL)
        let plan = try ModelManifest.plan(data, pin: .cohereNano)

        #expect(plan.pin.id == "cohere-transcribe-2-nano-q4km-v1")
        #expect(plan.pin.sourceSHA256 == "96685bb54510d43e6cd7c729d02931a232466721cc4de3cec5d5d4f3438bcf81")
        #expect(plan.files.count == 1)
        let asset = try #require(plan.files.first)
        #expect(asset.path == CoherePin.modelFilename)
        #expect(asset.compressedBytes == 297_453_684)
        #expect(asset.compressedSHA256 == "6cd765b832c189f93eedbc28c309ec7e38c057d359ca43e955660237a2848ef7")
        #expect(asset.rawBytes == 334_728_224)
        #expect(asset.rawSHA256 == "96685bb54510d43e6cd7c729d02931a232466721cc4de3cec5d5d4f3438bcf81")
        #expect(asset.url.absoluteString == "https://dist.gocassini.com/models/files/6cd765b832c189f93eedbc28c309ec7e38c057d359ca43e955660237a2848ef7/cohere-transcribe-2.0-nano-Q4_K_M.gguf.zst")
    }

    @Test func cpuThreadsAreCappedToMinFourAndPhysicalCores() {
        #expect(CoherePin.recommendedThreads(physicalCores: 0) == 1)
        #expect(CoherePin.recommendedThreads(physicalCores: 1) == 1)
        #expect(CoherePin.recommendedThreads(physicalCores: 2) == 2)
        #expect(CoherePin.recommendedThreads(physicalCores: 4) == 4)
        #expect(CoherePin.recommendedThreads(physicalCores: 6) == 4)
        #expect(CoherePin.recommendedThreads(physicalCores: 10) == 4)
    }

    @Test func languageNormalizationMatchesFourteenSupportedLanguages() {
        for code in ["ar", "de", "el", "en", "es", "fr", "it", "ja", "ko", "nl", "pl", "pt", "vi", "zh"] {
            #expect(CoherePin.resolvedLanguage(code) == code)
        }
        #expect(CoherePin.resolvedLanguage("en-US") == "en")
        #expect(CoherePin.resolvedLanguage("pt_BR") == "pt")
        #expect(CoherePin.resolvedLanguage("ZH-Hans") == "zh")
        #expect(CoherePin.resolvedLanguage("und") == nil)
        #expect(CoherePin.resolvedLanguage("sv") == nil)
        #expect(CoherePin.resolvedLanguage("") == nil)
        #expect(CoherePin.resolvedLanguage(nil) == nil)
    }

    @Test func wordTimestampsDecodeTenMillisecondPrecisionAndRejectInvalidBounds() throws {
        let decoded = try CohereWords.decode([
            .init(text: "Hello,", t0Ms: 120, t1Ms: 410),
            .init(text: "   ", t0Ms: 410, t1Ms: 420),
            .init(text: "world!", t0Ms: 430, t1Ms: 890)
        ])
        #expect(decoded.count == 2)
        #expect(decoded[0].word == "Hello,")
        #expect(decoded[0].start == 0.12)
        #expect(decoded[0].end == 0.41)
        #expect(decoded[1].word == "world!")
        #expect(decoded[1].start == 0.43)
        #expect(decoded[1].end == 0.89)

        #expect(throws: CohereFailure.invalidWords) {
            _ = try CohereWords.decode([.init(text: "bad", t0Ms: -10, t1Ms: 50)])
        }
        #expect(throws: CohereFailure.invalidWords) {
            _ = try CohereWords.decode([.init(text: "inverted", t0Ms: 500, t1Ms: 400)])
        }
        #expect(throws: CohereFailure.invalidWords) {
            _ = try CohereWords.decode([.init(text: "overflow", t0Ms: 0, t1Ms: 40_000)])
        }
    }

    @Test func stubbedEngineValidatesAudioNormalizesLanguageAndReturnsTranscript() throws {
        let backend = StubCohereBackend(output: .init(
            text: "  Good morning, team.  ",
            words: [
                .init(text: "Good", t0Ms: 0, t1Ms: 220),
                .init(text: "morning,", t0Ms: 240, t1Ms: 610),
                .init(text: "team.", t0Ms: 650, t1Ms: 980)
            ],
            status: 18 // TRANSCRIBE_ERR_OUTPUT_TRUNCATED is result-bearing
        ))
        let engine = CohereEngine(backend: backend, threads: 12, useMetal: false, defaultLanguage: "en-GB")
        #expect(engine.threads == 4)
        #expect(!engine.usesMetal)

        let pcm = [Float](repeating: 0.01, count: 16_000)
        let transcript = try engine.transcribe(samples: pcm)
        #expect(backend.lastLanguage == "en")
        #expect(backend.lastSampleCount == 16_000)
        #expect(transcript.text == "Good morning, team.")
        #expect(SegmentRecognitionCache.entry(from: transcript, sampleCount: pcm.count) == nil)
        #expect(transcript.language == "en")
        let words = try #require(transcript.words)
        #expect(words.count == 3)
        #expect(words[1].word == "morning,")
        #expect(words[1].start == 0.24)
        #expect(words[1].end == 0.61)

        #expect(throws: CohereFailure.invalidAudio) { _ = try engine.transcribe(samples: []) }
        #expect(throws: CohereFailure.invalidAudio) { _ = try engine.transcribe(samples: [Float.nan]) }
        #expect(throws: CohereFailure.invalidAudio) { _ = try engine.transcribe(samples: [Float](repeating: 0, count: 480_001)) }
    }

    @Test func unreadableWordRejectsEntireNativeResult() {
        #expect(zirmeto_test_missing_word() == 1)
    }

    @Test func metalRetriesOnlyThePassageThatLostItsTimings() throws {
        let complete = CohereRawOutput(text: "good", words: [.init(text: "good", t0Ms: 120, t1Ms: 430)])
        let metal = StubCohereBackend(output: complete, selectedBackend: "mtl0")
        let engine = CohereEngine(backend: metal)
        let cpu = StubCohereBackend(output: complete, selectedBackend: "cpu")
        let pcm = [Float](repeating: 0.2, count: 16_000)
        var opens = 0
        func decode() throws -> WhistleTranscript {
            try engine.transcribeSegment(samples: pcm, language: "fr", memory: { .max }, openCPU: {
                opens += 1
                return cpu
            })
        }
        let first = try decode()
        #expect(SegmentRecognitionCache.entry(from: first, sampleCount: pcm.count) != nil)
        #expect(opens == 0)
        let invalid: [CohereRawOutput] = [
            .init(text: "missing", words: [], status: 18),
            .init(text: "missing", words: [], status: 19),
            .init(text: "missing", words: []),
            .init(text: "missing", words: [.init(text: " ", t0Ms: 20, t1Ms: 90)]),
            .init(text: "bad", words: [.init(text: "bad", t0Ms: 420, t1Ms: 300)]),
        ]
        for value in invalid {
            metal.output = value
            let repaired = try decode()
            #expect(repaired.text == "good")
            #expect(repaired.words?.first?.start == 0.12)
            #expect(repaired.words?.first?.end == 0.43)
            #expect(cpu.lastSampleCount == pcm.count)
            #expect(cpu.lastLanguage == "fr")
            #expect(SegmentRecognitionCache.entry(from: repaired, sampleCount: pcm.count) == nil)
            let data = try JSONEncoder().encode(repaired)
            let decoded = try JSONDecoder().decode(WhistleTranscript.self, from: data)
            #expect(SegmentRecognitionCache.entry(from: decoded, sampleCount: pcm.count) == nil)
        }
        metal.output = .init(text: "", words: [])
        let quiet = try decode()
        #expect(quiet.words?.isEmpty == true)
        #expect(SegmentRecognitionCache.entry(from: quiet, sampleCount: pcm.count) != nil)
        // Punctuation alone has no word to time, so it must not open the CPU model.
        for text in ["...", " \u{2026} ", "\u{3002}", "?!"] {
            metal.output = .init(text: text, words: [])
            let mark = try decode()
            #expect(mark.words?.isEmpty == true)
            #expect(SegmentRecognitionCache.entry(from: mark, sampleCount: pcm.count) != nil)
        }
        #expect(opens == invalid.count)
        for text in ["7", "\u{4F60}\u{597D}", "\u{645}\u{631}\u{62D}\u{628}\u{627}"] {
            metal.output = .init(text: text, words: [])
            #expect(try decode().text == "good")
        }
        #expect(opens == invalid.count + 3)
        #expect(engine.selectedBackend == "mtl0")
    }

    @Test func cpuRetryRespectsMemoryAndCannotRecurse() throws {
        let untimed = CohereRawOutput(text: "missing", words: [], status: 18)
        let empty = CohereRawOutput(text: "", words: [])
        let cpu = StubCohereBackend(output: empty, selectedBackend: "cpu")
        let metal = StubCohereBackend(output: untimed, selectedBackend: "metal")
        let engine = CohereEngine(backend: metal)
        let pcm = [Float](repeating: 0.2, count: 16_000)
        let limits = LiveTranscriptionGate.Config()
        var opens = 0
        func decode(_ engine: CohereEngine, _ bytes: [UInt64]) throws -> WhistleTranscript {
            var free = bytes
            return try engine.transcribeSegment(samples: pcm, language: nil, memory: {
                free.isEmpty ? 0 : free.removeFirst()
            }, openCPU: {
                opens += 1
                return cpu
            })
        }
        let direct = CohereEngine(backend: StubCohereBackend(output: untimed, selectedBackend: "cpu"))
        // Text that cannot be timed keeps the meeting going without words, and is tried again later.
        func expectUntimed(_ result: WhistleTranscript, _ text: String = "missing") {
            #expect(result.text == text)
            #expect(result.words?.isEmpty == true)
            #expect(result.lostEveryWord == !text.isEmpty)
            #expect(SegmentRecognitionCache.entry(from: result, sampleCount: pcm.count) == nil)
        }
        expectUntimed(try decode(direct, [.max, .max]))
        expectUntimed(try decode(engine, [limits.startAvailableMemoryBytes - 1]))
        #expect(opens == 0)
        expectUntimed(try decode(engine, [.max, limits.pauseAvailableMemoryBytes - 1]))
        #expect(opens == 1)
        #expect(cpu.lastSampleCount == 0)
        // The CPU heard nothing: the text was invented, so nothing is missing.
        expectUntimed(try decode(engine, [.max, .max]), "")
        #expect(cpu.lastSampleCount == pcm.count)
        #expect(opens == 2)
        // Damaged word rows are an engine error, not a passage that cannot be timed.
        let damaged = CohereRawOutput(text: "bad", words: [.init(text: "bad", t0Ms: 420, t1Ms: 300)])
        let broken = CohereEngine(backend: StubCohereBackend(output: damaged, selectedBackend: "cpu"))
        #expect(throws: CohereFailure.invalidWords) { try decode(broken, []) }
        metal.output = damaged
        cpu.output = damaged
        #expect(throws: CohereFailure.invalidWords) { try decode(engine, [.max, .max]) }
        metal.output = untimed
        expectUntimed(try decode(engine, [.max, .max]))
        #expect(opens == 4)
        cpu.output = .init(text: "again", words: [.init(text: "again", t0Ms: 0, t1Ms: 100)], status: 19)
        let prefix = try engine.transcribeSegment(samples: pcm, language: nil, memory: { .max }, openCPU: {
            opens += 1
            return cpu
        })
        #expect(prefix.text == "again")
        #expect(prefix.words?.first?.end == 0.1)
        #expect(SegmentRecognitionCache.entry(from: prefix, sampleCount: pcm.count) == nil)
        #expect(opens == 5)
    }

    @Test func cohereNanoIsRecommendedDefaultAndPreservesExplicitParakeetChoice() {
        var adoption = SpeechModelAdoption()
        #expect(adoption.choice == .cohereNano)
        #expect(!adoption.hasReadySpeechModel)

        // Verification makes Cohere Nano ready and active.
        adoption.cohereVerified(CoherePin.sourceSHA256)
        #expect(adoption.choice == .cohereNano)
        #expect(adoption.hasReadySpeechModel)

        // Survives Parakeet unavailability.
        adoption.unavailable()
        #expect(adoption.choice == .cohereNano)
        #expect(adoption.hasReadySpeechModel)

        // Removing/invalidating Cohere leaves choice on Cohere (unavailable, no silent switch).
        adoption.cohereUnavailable()
        #expect(adoption.choice == .cohereNano)
        #expect(!adoption.hasReadySpeechModel)

        // Explicit Parakeet choice is preserved when installed alongside Cohere.
        adoption.cohereVerified(CoherePin.sourceSHA256)
        adoption.verified("parakeet-rev", adoptAsChoice: true)
        #expect(adoption.choice == .parakeet)
        adoption.cohereUnavailable()
        #expect(adoption.choice == .parakeet)
        #expect(adoption.hasReadySpeechModel)
    }

    @Test func recordingDetailsRendersCohereNanoParakeetAndWhistleFromSharedCatalog() {
        let locale = Locale(identifier: "en_GB")
        let cohere = RecordingDetailsReport(.init(lifecycle: .saved, title: "Sync", session: nil, transcriptModel: CoherePin.transcriptModel))
        #expect(cohere.transcriptModel?.render(language: .en, locale: locale) == "Cohere Transcribe 2 Nano")

        let parakeet = RecordingDetailsReport(.init(lifecycle: .saved, title: "Sync", session: nil, transcriptModel: "parakeet-ultra-0.6b-int8-v2@50c15b94ea9cb1c2f8dbcdcbc0f15b450169154deeb206923cb5388f60892366"))
        #expect(parakeet.transcriptModel?.render(language: .en, locale: locale) == "Parakeet Ultra")

        let whistle = RecordingDetailsReport(.init(lifecycle: .saved, title: "Sync", session: nil, transcriptModel: "whistle"))
        #expect(whistle.transcriptModel?.render(language: .en, locale: locale) == "Whistle")

        let none = RecordingDetailsReport(.init(lifecycle: .saved, title: "Sync", session: nil, transcriptModel: nil))
        #expect(none.transcriptModel == nil)
    }

    @Test func cacheModelIdentityBindsCheckpointRuntimeArchitectureAndActualBackend() throws {
        let runtimeA = "0.6.0@" + String(repeating: "a", count: 64)
        let runtimeB = "0.6.0@" + String(repeating: "b", count: 64)

        let arm64Metal = CoherePin.cacheModelIdentity(runtimeIdentity: runtimeA, architecture: "arm64", backend: "metal")
        let arm64CPU = CoherePin.cacheModelIdentity(runtimeIdentity: runtimeA, architecture: "arm64", backend: "cpu")
        let x86CPU = CoherePin.cacheModelIdentity(runtimeIdentity: runtimeA, architecture: "x86_64", backend: "cpu")
        let replacedRuntime = CoherePin.cacheModelIdentity(runtimeIdentity: runtimeB, architecture: "arm64", backend: "metal")

        for identity in [arm64Metal, arm64CPU, x86CPU, replacedRuntime] {
            #expect(SegmentRecognitionCache.isValidModelIdentity(identity))
            #expect(identity.utf8.count <= SegmentRecognitionCache.maxModelIdentityBytes)
            #expect(identity.hasPrefix(CoherePin.transcriptModel + ";"))
        }

        #expect(Set([arm64Metal, arm64CPU, x86CPU, replacedRuntime, CoherePin.transcriptModel]).count == 5)

        let samples = [Float](repeating: 0.05, count: 1_600)
        let keys = try [arm64Metal, arm64CPU, x86CPU, replacedRuntime, CoherePin.transcriptModel].map {
            try #require(SegmentRecognitionCache.deriveKey(modelIdentity: $0, samples: samples))
        }
        #expect(Set(keys).count == 5)

        // Engine reflects the actual backend reported by its runtime (e.g. CPU fallback on arm64).
        let fallbackBackend = StubCohereBackend(
            output: .init(text: "ok", words: [.init(text: "ok", t0Ms: 0, t1Ms: 100)]),
            selectedBackend: "cpu",
            runtimeIdentity: runtimeA
        )
        let engine = CohereEngine(backend: fallbackBackend, architecture: "arm64")
        #expect(engine.selectedBackend == "cpu")
        #expect(!engine.usesMetal)
        #expect(engine.runtimeIdentity == runtimeA)
        #expect(engine.cacheModelIdentity == arm64CPU)
        let previous = "\(CoherePin.transcriptModel);runtime=\(runtimeA);arch=arm64;backend=cpu"
        #expect(previous != arm64CPU)
    }

    @Test func reportsMetalWithoutCollapsingDeviceCacheIdentities() {
        let backend = StubCohereBackend(output: .init(text: "", words: []))
        for name in ["metal", "MTL0", "mtl1", "mtl12"] {
            let engine = CohereEngine(backend: backend, selectedBackend: name)
            #expect(engine.usesMetal)
            #expect(engine.selectedBackend == name.lowercased())
            #expect(engine.cacheModelIdentity == CoherePin.cacheModelIdentity(
                runtimeIdentity: backend.runtimeIdentity, architecture: engine.architecture, backend: name
            ))
        }
        for name in ["cpu", "mtl", "mtl0-other", "other"] {
            #expect(!CohereEngine(backend: backend, selectedBackend: name).usesMetal)
        }
    }

    @Test func pinnedCoherePatchDigestsMatchPinsJson() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let pinsData = try Data(contentsOf: root.appendingPathComponent("Cohere/pins.json"))
        let pins = try #require(JSONSerialization.jsonObject(with: pinsData) as? [String: Any])
        let architectures = try #require(pins["architectures"] as? [String])
        #expect(Set(architectures) == Set(["arm64", "x86_64", "x86_64h"]))
        let patches = try #require(pins["patches"] as? [[String: String]])
        #expect(patches.compactMap { $0["name"] } == [
            "transcribe-auto-cjk.patch",
            "transcribe-metal.patch",
            "transcribe-cpu-pool.patch",
            "transcribe-arm64.patch",
            "transcribe-x86_64.patch",
        ])
        for patch in patches {
            let name = try #require(patch["name"])
            let patchData = try Data(contentsOf: root.appendingPathComponent("Cohere").appendingPathComponent(name))
            let actualSHA = SHA256.hash(data: patchData).map { String(format: "%02x", $0) }.joined()
            #expect(actualSHA == patch["sha256"])
        }
    }

    @Test func mixedEnglishMandarinWordsPreserveOrderAndPrecision() throws {
        // Segment-local timestamps stay within the 30 s VAD segment window.
        let backend = StubCohereBackend(output: .init(
            text: "lunch. 越南一碗面。鸡肉 co-working",
            words: [
                .init(text: "lunch.", t0Ms: 1_408, t1Ms: 1_888),
                .init(text: "越", t0Ms: 5_136, t1Ms: 5_280),
                .init(text: "南", t0Ms: 5_280, t1Ms: 5_456),
                .init(text: "一", t0Ms: 6_576, t1Ms: 6_720),
                .init(text: "碗", t0Ms: 6_720, t1Ms: 6_880),
                .init(text: "面。", t0Ms: 6_880, t1Ms: 7_136),
                .init(text: "鸡", t0Ms: 15_526, t1Ms: 15_780),
                .init(text: "肉", t0Ms: 15_780, t1Ms: 16_336),
                .init(text: "co-working", t0Ms: 16_500, t1Ms: 17_100),
            ]
        ))
        let engine = CohereEngine(backend: backend, threads: 4, useMetal: false, defaultLanguage: nil)
        let transcript = try engine.transcribe(samples: [Float](repeating: 0.01, count: 16_000))
        #expect(transcript.language == "und")
        let words = try #require(transcript.words)
        #expect(words.map(\.word) == ["lunch.", "越", "南", "一", "碗", "面。", "鸡", "肉", "co-working"])
        #expect(words.map(\.start) == [1.408, 5.136, 5.280, 6.576, 6.720, 6.880, 15.526, 15.780, 16.500])
        #expect(words.map(\.end) == [1.888, 5.280, 5.456, 6.720, 6.880, 7.136, 15.780, 16.336, 17.100])
    }
}
