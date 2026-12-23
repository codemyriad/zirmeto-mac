// SPDX-License-Identifier: GPL-3.0-or-later
import CryptoKit
import Foundation
import MachO
import Testing
@testable import ZirmetoCohere

private final class StubDeviceBenchmarkBackend: CohereRuntimeBackend, @unchecked Sendable {
    let selectedBackend: String
    let runtimeIdentity: String
    private let lock = NSLock()
    private let handler: @Sendable (Int, [Float], String?) throws -> CohereRawOutput
    private var callCount = 0
    private(set) var languages: [String?] = []

    init(
        selectedBackend: String,
        runtimeIdentity: String = "0.6.0@" + String(repeating: "a", count: 64),
        handler: @escaping @Sendable (Int, [Float], String?) throws -> CohereRawOutput
    ) {
        self.selectedBackend = selectedBackend
        self.runtimeIdentity = runtimeIdentity
        self.handler = handler
    }

    func decode(samples: [Float], language: String?) throws -> CohereRawOutput {
        lock.lock()
        callCount += 1
        let index = callCount
        languages.append(language)
        lock.unlock()
        return try handler(index, samples, language)
    }
}

private final class SequenceClock: @unchecked Sendable {
    private var timestampsNs: [UInt64]
    private var index = 0

    init(milliseconds: [Double]) {
        self.timestampsNs = milliseconds.map { UInt64(($0 * 1_000_000.0).rounded()) }
    }

    func next() -> UInt64 {
        let value = timestampsNs[min(index, timestampsNs.count - 1)]
        index += 1
        return value
    }
}

struct CohereDeviceBenchmarkTests {
    private static func makeWAV(
        samples: [Int16],
        sampleRate: UInt32 = 16_000,
        channels: UInt16 = 1,
        audioFormat: UInt16 = 1,
        bitsPerSample: UInt16 = 16,
        includeListChunk: Bool = false
    ) -> Data {
        var data = Data()
        let pcmSize = UInt32(samples.count * 2)
        let listBody = Data("INFOINAM\u{04}\u{00}\u{00}\u{00}test".utf8)
        let listTotal: UInt32 = includeListChunk ? UInt32(8 + listBody.count) : 0
        let riffSize: UInt32 = 4 + (8 + 16) + listTotal + (8 + pcmSize)

        data.append(contentsOf: "RIFF".utf8)
        withUnsafeBytes(of: riffSize.littleEndian) { data.append(contentsOf: $0) }
        data.append(contentsOf: "WAVE".utf8)
        data.append(contentsOf: "fmt ".utf8)
        withUnsafeBytes(of: UInt32(16).littleEndian) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: audioFormat.littleEndian) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: channels.littleEndian) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: sampleRate.littleEndian) { data.append(contentsOf: $0) }
        let byteRate = sampleRate * UInt32(channels) * UInt32(bitsPerSample / 8)
        withUnsafeBytes(of: byteRate.littleEndian) { data.append(contentsOf: $0) }
        let blockAlign = channels * (bitsPerSample / 8)
        withUnsafeBytes(of: blockAlign.littleEndian) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: bitsPerSample.littleEndian) { data.append(contentsOf: $0) }
        if includeListChunk {
            data.append(contentsOf: "LIST".utf8)
            withUnsafeBytes(of: UInt32(listBody.count).littleEndian) { data.append(contentsOf: $0) }
            data.append(listBody)
        }
        data.append(contentsOf: "data".utf8)
        withUnsafeBytes(of: pcmSize.littleEndian) { data.append(contentsOf: $0) }
        samples.withUnsafeBytes { raw in
            for sample in samples {
                withUnsafeBytes(of: sample.littleEndian) { data.append(contentsOf: $0) }
            }
            _ = raw
        }
        return data
    }

    @Test func medianAndThroughputArithmeticAreExact() throws {
        #expect(try CohereDeviceBenchmark.median([300.0, 100.0, 200.0]) == 200.0)
        #expect(try CohereDeviceBenchmark.median([400.0, 100.0, 200.0, 300.0]) == 250.0)
        let throughput = try CohereDeviceBenchmark.throughput(
            totalAudioDurationMs: 21_560.0,
            sumClipMedianMs: 250.0 + 250.0
        )
        #expect(abs(throughput - 43.12) < 1e-9)

        #expect(throws: CohereBenchmarkError.invalidMetrics) {
            _ = try CohereDeviceBenchmark.median([])
        }
        #expect(throws: CohereBenchmarkError.invalidMetrics) {
            _ = try CohereDeviceBenchmark.median([10.0, 0.0, 20.0])
        }
        #expect(throws: CohereBenchmarkError.invalidMetrics) {
            _ = try CohereDeviceBenchmark.throughput(totalAudioDurationMs: 1000, sumClipMedianMs: 0)
        }
    }

    @Test func machOSliceClassificationMatchesAppleSiliconAndIntel() {
        #expect(CohereMachOSlice.sliceName(magic: MH_MAGIC_64, cpuType: CPU_TYPE_ARM64, cpuSubtype: CPU_SUBTYPE_ARM64_ALL) == "arm64")
        #expect(CohereMachOSlice.sliceName(magic: MH_MAGIC_64, cpuType: CPU_TYPE_ARM64, cpuSubtype: CPU_SUBTYPE_ARM64E | cpu_subtype_t(bitPattern: 0x8000_0000)) == "arm64e")
        #expect(CohereMachOSlice.sliceName(magic: MH_MAGIC_64, cpuType: CPU_TYPE_X86_64, cpuSubtype: CPU_SUBTYPE_X86_64_ALL) == "x86_64")
        #expect(CohereMachOSlice.sliceName(magic: MH_MAGIC_64, cpuType: CPU_TYPE_X86_64, cpuSubtype: CPU_SUBTYPE_X86_64_H) == "x86_64h")
        #expect(CohereMachOSlice.sliceName(magic: MH_MAGIC, cpuType: CPU_TYPE_ARM64, cpuSubtype: CPU_SUBTYPE_ARM64_ALL) == nil)
        #expect(CohereMachOSlice.sliceName(magic: MH_MAGIC_64, cpuType: CPU_TYPE_X86_64, cpuSubtype: 99) == nil)
    }

    @Test func wavDecoderReadsMono16kPCMAndRejectsInvalidFormats() throws {
        let wav = Self.makeWAV(samples: [0, 16_384, -16_384, -32_768], includeListChunk: true)
        let samples = try CohereBenchmarkWAV.decodePCM16Mono16k(wav)
        #expect(samples == [0.0, 0.5, -0.5, -1.0])

        let stereo = Self.makeWAV(samples: [0, 0], channels: 2)
        #expect(throws: CohereBenchmarkError.self) {
            _ = try CohereBenchmarkWAV.decodePCM16Mono16k(stereo)
        }
        let wrongRate = Self.makeWAV(samples: [0, 0], sampleRate: 44_100)
        #expect(throws: CohereBenchmarkError.self) {
            _ = try CohereBenchmarkWAV.decodePCM16Mono16k(wrongRate)
        }
        let floatFmt = Self.makeWAV(samples: [0, 0], audioFormat: 3)
        #expect(throws: CohereBenchmarkError.self) {
            _ = try CohereBenchmarkWAV.decodePCM16Mono16k(floatFmt)
        }
    }

    @Test func offlineReportComputesMediansThroughputAndOmitsTranscripts() throws {
        let fleursSamples = [Float](repeating: 0.01, count: 168_960) // 10,560 ms
        let jfkSamples = [Float](repeating: 0.02, count: 176_000)    // 11,000 ms
        let clips = [
            CohereBenchmarkClipInput(name: "fleurs-en.wav", fixtureSha256: "fleurs-sha", samples: fleursSamples),
            CohereBenchmarkClipInput(name: "jfk.wav", fixtureSha256: "jfk-sha", samples: jfkSamples),
        ]

        let secretFleurs = "SECRET_FLEURS_TRANSCRIPT_DO_NOT_LOG"
        let secretJFK = "SECRET_JFK_TRANSCRIPT_DO_NOT_LOG"
        let stub = StubDeviceBenchmarkBackend(selectedBackend: "metal") { _, samples, _ in
            if samples.count == fleursSamples.count {
                return CohereRawOutput(
                    text: secretFleurs,
                    words: [.init(text: "SECRET_WORD_A", t0Ms: 100, t1Ms: 500)]
                )
            }
            return CohereRawOutput(
                text: secretJFK,
                words: [
                    .init(text: "SECRET_WORD_B", t0Ms: 200, t1Ms: 600),
                    .init(text: "SECRET_WORD_C", t0Ms: 650, t1Ms: 900),
                ]
            )
        }

        // Clock ticks (ms):
        // Load: 0 -> 125.5 (125.5 ms)
        // Clip 1 passes (after 1 untimed warm-up):
        //   pass 1: 200 -> 260 (60 ms)
        //   pass 2: 300 -> 340 (40 ms)
        //   pass 3: 400 -> 450 (50 ms)  => median = 50 ms
        // Clip 2 passes (after 1 untimed warm-up):
        //   pass 1: 500 -> 570 (70 ms)
        //   pass 2: 600 -> 650 (50 ms)
        //   pass 3: 700 -> 760 (60 ms)  => median = 60 ms
        let clock = SequenceClock(milliseconds: [
            0, 125.5,
            200, 260, 300, 340, 400, 450,
            500, 570, 600, 650, 700, 760,
        ])

        let result = try CohereDeviceBenchmark.measureBackend(
            requestedBackend: .metal,
            requestedThreads: 4,
            clips: clips,
            warmupPasses: 1,
            measuredPasses: 3,
            requireRequestedBackend: true,
            clock: clock.next
        ) { _, threads in
            .init(backend: stub, actualThreads: threads, loadedSlice: "arm64")
        }

        #expect(result.requestedBackend == .metal)
        #expect(result.actualBackend == "metal")
        #expect(result.backendMatchedRequest)
        #expect(result.loadedSlice == "arm64")
        #expect(result.requestedThreads == 4)
        #expect(result.actualThreads == 4)
        #expect(abs(result.loadMs - 125.5) < 1e-6)
        #expect(result.clips.count == 2)
        #expect(result.clips[0].medianMs == 50.0)
        #expect(result.clips[0].audioDurationMs == 10_560.0)
        #expect(result.clips[0].wordCount == 1)
        #expect(result.clips[0].stableAcrossPasses)
        #expect(result.clips[1].medianMs == 60.0)
        #expect(result.clips[1].audioDurationMs == 11_000.0)
        #expect(result.clips[1].wordCount == 2)
        #expect(result.clips[1].stableAcrossPasses)
        #expect(result.totalAudioDurationMs == 21_560.0)
        #expect(result.sumClipMedianMs == 110.0)
        #expect(abs(result.throughputX - (21_560.0 / 110.0)) < 1e-9)
        // Every call used auto language (nil): 2 clips * (1 warm-up + 3 measured) = 8 calls.
        #expect(stub.languages.count == 8)
        #expect(stub.languages.allSatisfy { $0 == nil })

        let report = CohereBenchmarkReport(
            recordedAtUtc: "2026-12-21T20:00:00Z",
            hardware: CohereBenchmarkHardware(
                chip: "Apple M4",
                machine: "arm64",
                modelIdentifier: "Mac16,10",
                osVersion: "27.0.1",
                osBuild: "26A434",
                physicalCores: 10,
                logicalCores: 10,
                physicalMemoryBytes: 17_179_869_184,
                rosettaTranslated: false
            ),
            runtime: CohereBenchmarkRuntimeInfo(
                engineVersion: "0.6.0",
                engineRevision: "fcdf11ce393741db1bf7a84c9d3b6d74c6684866",
                patches: [.init(name: "transcribe-metal.patch", sha256: "abc")],
                librarySha256: "libsha",
                runtimeIdentity: "0.6.0@libsha"
            ),
            backends: [result]
        )

        let jsonData = try CohereDeviceBenchmark.encodeReport(report)
        let jsonString = try #require(String(data: jsonData, encoding: .utf8))
        #expect(!jsonString.contains(secretFleurs))
        #expect(!jsonString.contains(secretJFK))
        #expect(!jsonString.contains("SECRET_WORD_"))

        let decoded = try JSONDecoder().decode(CohereBenchmarkReport.self, from: jsonData)
        #expect(decoded == report)
    }

    @Test func unstableWordTimingAcrossPassesFailsVerification() {
        let clip = CohereBenchmarkClipInput(name: "clip.wav", samples: [Float](repeating: 0.01, count: 16_000))
        let stub = StubDeviceBenchmarkBackend(selectedBackend: "cpu") { call, _, _ in
            // Pass 2 (3rd call after warm-up + pass 1) shifts word end timestamp by 10 ms.
            let t1: Int64 = call == 3 ? 510 : 500
            return CohereRawOutput(text: "hello", words: [.init(text: "hello", t0Ms: 100, t1Ms: t1)])
        }
        let clock = SequenceClock(milliseconds: [0, 10, 20, 30, 40, 50, 60, 70])
        #expect(throws: CohereBenchmarkError.unstableOutput(clip: "clip.wav", pass: 2)) {
            _ = try CohereDeviceBenchmark.measureBackend(
                requestedBackend: .cpu,
                requestedThreads: 4,
                clips: [clip],
                clock: clock.next
            ) { _, threads in
                .init(backend: stub, actualThreads: threads, loadedSlice: "x86_64h")
            }
        }
    }

    @Test func backendMismatchAndInvalidParametersAreRejected() throws {
        let clip = CohereBenchmarkClipInput(name: "clip.wav", samples: [Float](repeating: 0.01, count: 16_000))
        let metalStub = StubDeviceBenchmarkBackend(selectedBackend: "mtl0") { _, _, _ in
            CohereRawOutput(text: "ok", words: [.init(text: "ok", t0Ms: 0, t1Ms: 100)])
        }
        let cpuStub = StubDeviceBenchmarkBackend(selectedBackend: "cpu") { _, _, _ in
            CohereRawOutput(text: "ok", words: [.init(text: "ok", t0Ms: 0, t1Ms: 100)])
        }

        // ggml Metal device names like "mtl0" satisfy a Metal request.
        #expect(CohereBenchmarkBackendRequest.metal.matches(actualBackend: "mtl0"))
        #expect(CohereBenchmarkBackendRequest.metal.matches(actualBackend: "metal"))
        #expect(!CohereBenchmarkBackendRequest.metal.matches(actualBackend: "cpu"))
        #expect(CohereBenchmarkBackendRequest.cpu.matches(actualBackend: "cpu"))
        #expect(!CohereBenchmarkBackendRequest.cpu.matches(actualBackend: "mtl0"))

        // Forced CPU must never accept Metal.
        #expect(throws: CohereBenchmarkError.unexpectedBackend(requested: .cpu, actual: "mtl0")) {
            _ = try CohereDeviceBenchmark.measureBackend(
                requestedBackend: .cpu,
                clips: [clip],
                clock: SequenceClock(milliseconds: [0, 10]).next
            ) { _, threads in
                .init(backend: metalStub, actualThreads: threads, loadedSlice: "arm64")
            }
        }

        // Metal fallback to CPU is rejected when requireRequestedBackend is true, recorded when false.
        #expect(throws: CohereBenchmarkError.unexpectedBackend(requested: .metal, actual: "cpu")) {
            _ = try CohereDeviceBenchmark.measureBackend(
                requestedBackend: .metal,
                clips: [clip],
                requireRequestedBackend: true,
                clock: SequenceClock(milliseconds: [0, 10]).next
            ) { _, threads in
                .init(backend: cpuStub, actualThreads: threads, loadedSlice: "arm64")
            }
        }

        let fallback = try CohereDeviceBenchmark.measureBackend(
            requestedBackend: .metal,
            clips: [clip],
            requireRequestedBackend: false,
            clock: SequenceClock(milliseconds: [0, 10, 20, 30, 40, 50, 60, 70]).next
        ) { _, threads in
            .init(backend: cpuStub, actualThreads: threads, loadedSlice: "arm64")
        }
        #expect(!fallback.backendMatchedRequest)
        #expect(fallback.actualBackend == "cpu")

        // Fewer than 3 measured passes or 0 warm-ups are rejected.
        #expect(throws: CohereBenchmarkError.invalidMeasuredPasses(2)) {
            _ = try CohereDeviceBenchmark.measureBackend(
                requestedBackend: .cpu,
                clips: [clip],
                measuredPasses: 2
            ) { _, threads in
                .init(backend: cpuStub, actualThreads: threads, loadedSlice: "arm64")
            }
        }
        #expect(throws: CohereBenchmarkError.invalidWarmupPasses(0)) {
            _ = try CohereDeviceBenchmark.measureBackend(
                requestedBackend: .cpu,
                clips: [clip],
                warmupPasses: 0
            ) { _, threads in
                .init(backend: cpuStub, actualThreads: threads, loadedSlice: "arm64")
            }
        }
    }

    @Test func outputDigestReflectsTextWordsTimingsAndStatus() {
        let base = CohereRawOutput(text: "hello world", words: [
            .init(text: "hello", t0Ms: 0, t1Ms: 200),
            .init(text: "world", t0Ms: 210, t1Ms: 500),
        ], status: 0)
        let same = CohereRawOutput(text: "  hello world  ", words: base.words, status: 0)
        let shifted = CohereRawOutput(text: "hello world", words: [
            .init(text: "hello", t0Ms: 0, t1Ms: 210),
            .init(text: "world", t0Ms: 210, t1Ms: 500),
        ], status: 0)
        let truncated = CohereRawOutput(text: "hello world", words: base.words, status: 18)

        #expect(CohereDeviceBenchmark.outputDigest(base) == CohereDeviceBenchmark.outputDigest(same))
        #expect(CohereDeviceBenchmark.outputDigest(base) != CohereDeviceBenchmark.outputDigest(shifted))
        #expect(CohereDeviceBenchmark.outputDigest(base) != CohereDeviceBenchmark.outputDigest(truncated))
    }

    @Test func sliceInspectionRunsAfterLoadTimerStops() throws {
        final class EventLog: @unchecked Sendable {
            var events: [String] = []
        }
        let log = EventLog()
        let clip = CohereBenchmarkClipInput(name: "clip.wav", samples: [Float](repeating: 0.01, count: 16_000))
        let stub = StubDeviceBenchmarkBackend(selectedBackend: "cpu") { _, _, _ in
            CohereRawOutput(text: "ok", words: [.init(text: "ok", t0Ms: 0, t1Ms: 100)])
        }
        let clock = SequenceClock(milliseconds: [10, 35, 100, 120, 200, 220, 300, 320])
        let result = try CohereDeviceBenchmark.measureBackend(
            requestedBackend: .cpu,
            requestedThreads: 4,
            clips: [clip],
            clock: {
                log.events.append("clock")
                return clock.next()
            }
        ) { _, threads in
            log.events.append("load")
            return .init(backend: stub, actualThreads: threads) {
                log.events.append("slice")
                return "arm64"
            }
        }
        #expect(result.loadedSlice == "arm64")
        #expect(abs(result.loadMs - 25.0) < 1e-6)
        #expect(Array(log.events.prefix(4)) == ["clock", "load", "clock", "slice"])
    }

    @Test func runtimeVerificationRejectsPreviousSinglePatchSetAndDigestMismatches() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let currentPinsData = try Data(contentsOf: root.appendingPathComponent("Cohere/pins.json"))
        let currentPins = try #require(JSONSerialization.jsonObject(with: currentPinsData) as? [String: Any])
        let currentPatches = try #require(currentPins["patches"] as? [[String: String]])
        // The stale fixture below must omit at least one pinned patch.
        try #require(currentPatches.count > 1)
        let expectedPatches = try currentPatches.map { patch in
            let name = try #require(patch["name"])
            let digest = try #require(patch["sha256"])
            return CohereBenchmarkPatch(name: name, sha256: digest)
        }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cohere-bench-runtime-verify-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let libSHA = String(repeating: "a", count: 64)
        let pinsURL = tempDir.appendingPathComponent("pins.json")
        let hashesURL = tempDir.appendingPathComponent("unsigned-sha256.json")

        // Missing metadata is rejected.
        #expect(throws: CohereBenchmarkError.self) {
            _ = try CohereDeviceBenchmark.verifyRuntime(
                at: tempDir,
                librarySHA256: libSHA,
                expectedPinsData: currentPinsData
            )
        }

        // Matching pins.json and unsigned-sha256.json succeed.
        try currentPinsData.write(to: pinsURL)
        let validHashes = try JSONSerialization.data(withJSONObject: ["libtranscribe.dylib": libSHA])
        try validHashes.write(to: hashesURL)
        let verified = try CohereDeviceBenchmark.verifyRuntime(
            at: tempDir,
            librarySHA256: libSHA,
            expectedPinsData: currentPinsData
        )
        #expect(verified.engineVersion == "0.6.0")
        #expect(verified.patches == expectedPatches)

        // Mismatched library SHA-256 against unsigned-sha256.json is rejected.
        let wrongSHA = String(repeating: "b", count: 64)
        #expect(throws: CohereBenchmarkError.runtimeDigestMismatch(expected: libSHA, actual: wrongSHA)) {
            _ = try CohereDeviceBenchmark.verifyRuntime(
                at: tempDir,
                librarySHA256: wrongSHA,
                expectedPinsData: currentPinsData
            )
        }

        // Reject both the single-patch runtime and one missing just the last patch.
        for stalePatches in [[currentPatches[0]], Array(currentPatches.dropLast())] {
            var previousPins = currentPins
            previousPins["patches"] = stalePatches
            let previousPinsData = try JSONSerialization.data(withJSONObject: previousPins)
            try previousPinsData.write(to: pinsURL)
            #expect(throws: CohereBenchmarkError.self) {
                _ = try CohereDeviceBenchmark.verifyRuntime(
                    at: tempDir,
                    librarySHA256: libSHA,
                    expectedPinsData: currentPinsData
                )
            }
        }
    }

    @Test func loadClipRejectsSubstitutedValidWAVBeforeDecoding() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cohere-bench-fixture-verify-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let validSubstituted = Self.makeWAV(samples: [0, 1000, -1000, 0])
        let expectedSHA = try #require(CohereBenchmarkWAV.pinnedPublicFixtures["fleurs-en.wav"])
        let actualSHA = SHA256.hash(data: validSubstituted).map { String(format: "%02x", $0) }.joined()
        let fleursURL = tempDir.appendingPathComponent("fleurs-en.wav")
        try validSubstituted.write(to: fleursURL)

        #expect(throws: CohereBenchmarkError.fixtureDigestMismatch(
            clip: "fleurs-en.wav",
            expected: expectedSHA,
            actual: actualSHA
        )) {
            _ = try CohereBenchmarkWAV.loadClip(
                at: fleursURL,
                name: "fleurs-en.wav",
                expectedSHA256: expectedSHA
            )
        }

        // Digest check runs before WAV decoding (invalid WAV bytes still report fixtureDigestMismatch).
        let garbage = Data("not-a-wav".utf8)
        let garbageSHA = SHA256.hash(data: garbage).map { String(format: "%02x", $0) }.joined()
        let jfkURL = tempDir.appendingPathComponent("jfk.wav")
        try garbage.write(to: jfkURL)
        let jfkExpected = try #require(CohereBenchmarkWAV.pinnedPublicFixtures["jfk.wav"])
        #expect(throws: CohereBenchmarkError.fixtureDigestMismatch(
            clip: "jfk.wav",
            expected: jfkExpected,
            actual: garbageSHA
        )) {
            _ = try CohereBenchmarkWAV.loadClip(
                at: jfkURL,
                name: "jfk.wav",
                expectedSHA256: jfkExpected
            )
        }
    }

    /// Opt-in real device benchmark invoked by `scripts/benchmark-cohere-device.py`.
    /// Never runs or downloads models during routine CI.
    @Test func nativeCohereDeviceBenchmark() throws {
        let env = ProcessInfo.processInfo.environment
        guard let fixturesPath = env["ZIRMETO_COHERE_DEVICE_BENCH_FIXTURES"], !fixturesPath.isEmpty else {
            return
        }
        let runtimePath = try #require(env["ZIRMETO_COHERE_DEVICE_BENCH_RUNTIME"])
        let modelPath = try #require(env["ZIRMETO_COHERE_DEVICE_BENCH_MODEL"])
        let runtimeURL = URL(fileURLWithPath: runtimePath, isDirectory: true)
        let assets = try CohereAssets.standalone(
            runtime: runtimeURL,
            model: URL(fileURLWithPath: modelPath)
        )

        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let pinsData = try Data(contentsOf: root.appendingPathComponent("Cohere/pins.json"))
        let verifiedPins = try CohereDeviceBenchmark.verifyRuntime(
            at: runtimeURL,
            librarySHA256: assets.librarySHA256,
            expectedPinsData: pinsData
        )

        let fixturesDir = URL(fileURLWithPath: fixturesPath, isDirectory: true)
        let clipNames = ["fleurs-en.wav", "jfk.wav"]
        let clips = try clipNames.map { name in
            let expectedSHA = try #require(CohereBenchmarkWAV.pinnedPublicFixtures[name])
            return try CohereBenchmarkWAV.loadClip(
                at: fixturesDir.appendingPathComponent(name),
                name: name,
                expectedSHA256: expectedSHA
            )
        }

        let defaultBackends = CohereEngine.defaultUseMetal ? "metal,cpu" : "cpu"
        let backendTokens = (env["ZIRMETO_COHERE_DEVICE_BENCH_BACKENDS"] ?? defaultBackends)
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
        let requestedBackends = try backendTokens.map { token -> CohereBenchmarkBackendRequest in
            try #require(CohereBenchmarkBackendRequest(rawValue: token))
        }
        #expect(!requestedBackends.isEmpty)

        let measuredPasses = try #require(Int(env["ZIRMETO_COHERE_DEVICE_BENCH_PASSES"] ?? "3"))
        let requestedThreads = try #require(Int(env["ZIRMETO_COHERE_DEVICE_BENCH_THREADS"] ?? "4"))
        let requireRequestedBackend = env["ZIRMETO_COHERE_DEVICE_BENCH_REQUIRE_BACKEND"] == "1"

        var runtimeIdentity = "\(verifiedPins.engineVersion)@\(assets.librarySHA256)"
        var backendResults: [CohereBenchmarkBackendResult] = []
        backendResults.reserveCapacity(requestedBackends.count)

        for requested in requestedBackends {
            let result = try CohereDeviceBenchmark.measureBackend(
                requestedBackend: requested,
                requestedThreads: requestedThreads,
                clips: clips,
                warmupPasses: 1,
                measuredPasses: measuredPasses,
                requireRequestedBackend: requireRequestedBackend
            ) { useMetal, threads in
                let session = try CohereDeviceBenchmark.openNative(
                    assets: assets,
                    threads: threads,
                    useMetal: useMetal
                )
                runtimeIdentity = session.backend.runtimeIdentity
                return session
            }
            backendResults.append(result)
        }

        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        let report = CohereBenchmarkReport(
            recordedAtUtc: formatter.string(from: Date()),
            hardware: CohereBenchmarkHardware.current(),
            runtime: CohereBenchmarkRuntimeInfo(
                engineVersion: verifiedPins.engineVersion,
                engineRevision: verifiedPins.engineRevision,
                patches: verifiedPins.patches,
                librarySha256: assets.librarySHA256,
                runtimeIdentity: runtimeIdentity
            ),
            backends: backendResults
        )

        let jsonData = try CohereDeviceBenchmark.encodeReport(report)
        if let outPath = env["ZIRMETO_COHERE_DEVICE_BENCH_OUT"], !outPath.isEmpty {
            let outURL = URL(fileURLWithPath: outPath)
            try FileManager.default.createDirectory(
                at: outURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try jsonData.write(to: outURL, options: .atomic)
        }

        let jsonText = try #require(String(data: jsonData, encoding: .utf8))
        print("COHERE_DEVICE_BENCH_BEGIN")
        print(jsonText)
        print("COHERE_DEVICE_BENCH_END")
    }
}
