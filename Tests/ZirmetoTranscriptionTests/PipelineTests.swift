// SPDX-License-Identifier: GPL-3.0-or-later
import XCTest
import Foundation
import CryptoKit
import ZirmetoWhistle
@testable import ZirmetoTranscription

final class PipelineTests: XCTestCase {
    private var root: URL { Bundle.module.url(forResource: "Goldens", withExtension: nil)! }
    func testSharedGoldenChecksums() throws {
        let manifest = try String(contentsOf: root.appendingPathComponent("SHA256SUMS"), encoding: .utf8)
        for line in manifest.split(separator: "\n") {
            let fields = line.split(whereSeparator: \.isWhitespace)
            XCTAssertEqual(fields.count,2)
            let bytes = try Data(contentsOf: root.appendingPathComponent(String(fields[1])))
            let actual = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            XCTAssertEqual(actual,String(fields[0]),String(fields[1]))
        }
    }
    func testStreamingFIRMatchesGoldenAndBatchBoundaries() throws {
        var input: [Float] = []
        try MeetingAudioDecoder.decode(root.appendingPathComponent("pipeline-input-48k.wav")) { pcm, rate in XCTAssertEqual(rate, 48000); input += pcm }
        let data = try Data(contentsOf: root.appendingPathComponent("pipeline-resampled-16k.f32"))
        let golden: [Float] = data.withUnsafeBytes { b in (0..<b.count / 4).map { b.loadUnaligned(fromByteOffset: $0 * 4, as: Float.self) } }
        var filter = try MeetingResampler(rate: 48000), output: [Float] = []
        for at in stride(from: 0, to: input.count, by: 997) { output += filter.feed(Array(input[at..<min(input.count, at + 997)])) }
        output += filter.feed([], final: true)
        XCTAssertEqual(output.count, golden.count)
        XCTAssertLessThanOrEqual(zip(output, golden).map { abs($0 - $1) }.max()!, 1e-6)
        var single = try MeetingResampler(rate: 48000)
        XCTAssertEqual(output, single.feed(input, final: true))
    }
    func testGateVotesPreRollDurationAndFlush() throws {
        var gate = SpeechGate()
        let silent = [Float](repeating: 0, count: 512), voice = [Float](repeating: 1, count: 512)
        XCTAssertTrue(gate.feed(silent) { $0[0] }.isEmpty)
        XCTAssertTrue(gate.feed(voice) { $0[0] }.isEmpty)
        XCTAssertTrue(gate.feed(voice) { $0[0] }.isEmpty)
        var ends: [SpeechSegment] = []
        for _ in 0..<19 { ends += gate.feed(silent) { $0[0] } }
        XCTAssertEqual(ends, [.init(startSample: 0, endSample: 11264, reason: "silence")])
        XCTAssertEqual(ends.first?.speechEndSample, 1536)
        XCTAssertTrue(gate.flush().isEmpty)
        gate = SpeechGate()
        ends = gate.feed([Float](repeating: 1, count: 16000 * 16)) { $0[0] }
        XCTAssertEqual(ends.first?.endSample, 240128)
        XCTAssertEqual(ends.first?.reason, "durationLimit")
        XCTAssertEqual(ends.first?.speechEndSample, 240128)
        XCTAssertEqual(gate.flush().last?.reason, "flush")
    }
    func testTextExceptionRejectsOtherWordsInputsAndGoldens() throws {
        let policy = try WhistleTextExceptions.load(root), rule = try XCTUnwrap(policy.exceptions.first)
        let segment = SpeechSegment(startSample: 318976, endSample: 458240, reason: "silence")
        XCTAssertNotNil(policy.entry(golden: rule.golden, goldenHash: rule.goldenSha256, segmentIndex: 5, segment: segment, actualHash: rule.segmentInputSha256, referenceHash: rule.segmentInputSha256))
        XCTAssertNil(policy.entry(golden: rule.golden, goldenHash: rule.goldenSha256, segmentIndex: 5, segment: segment, actualHash: "wrong", referenceHash: rule.segmentInputSha256))
        XCTAssertNil(policy.entry(golden: "pipeline-golden.json", goldenHash: rule.goldenSha256, segmentIndex: 5, segment: segment, actualHash: rule.segmentInputSha256, referenceHash: rule.segmentInputSha256))
        XCTAssertNil(policy.entry(golden: rule.golden, goldenHash: "wrong", segmentIndex: 5, segment: segment, actualHash: rule.segmentInputSha256, referenceHash: rule.segmentInputSha256))
        var segments = Array(repeating: segment, count: 8), hashes = Array(repeating: ["actual":rule.segmentInputSha256,"expected":rule.segmentInputSha256], count: 8)
        func permits(_ index: Int, _ text: String = "ask") -> Bool {
            policy.permitsWord(golden: rule.golden, goldenHash: rule.goldenSha256, index: index, actual: text, expected: "as", segments: segments, hashes: hashes)
        }
        XCTAssertTrue(permits(37)); XCTAssertTrue(permits(37,"as")); XCTAssertFalse(permits(36)); XCTAssertFalse(permits(38)); XCTAssertFalse(permits(37,"another"))
        hashes[5] = [:]; XCTAssertFalse(permits(37))
        hashes[5] = ["actual":rule.segmentInputSha256,"expected":rule.segmentInputSha256]
        segments[5] = .init(startSample: 318975,endSample: 458240,reason:"silence"); XCTAssertFalse(permits(37))
    }
    func testSharedTextExceptionManifestIsHashBound() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:false)
        defer { try? FileManager.default.removeItem(at:directory) }
        let name = "whistle-text-exceptions.json"
        var bytes = try Data(contentsOf:root.appendingPathComponent(name)); bytes.append(32)
        try bytes.write(to:directory.appendingPathComponent(name))
        XCTAssertThrowsError(try WhistleTextExceptions.load(directory))
    }

    func testX86_64TimingExceptionsStayStrictAndPinned() throws {
        let timing = WhistleTimingExceptions.pinned
        let entry = try XCTUnwrap(timing.entries.first)
        let matchingSegment = SpeechSegment(startSample: entry.startSample, endSample: entry.endSample, reason: entry.reason)
        var segments = Array(repeating: SpeechSegment(startSample: 0, endSample: 512, reason: "silence"), count: entry.segmentCount)
        segments[entry.segmentIndex] = matchingSegment
        var hashes = Array(repeating: ["actual": "deadbeef", "expected": "deadbeef"], count: entry.segmentCount)
        hashes[entry.segmentIndex] = ["actual": entry.segmentInputSha256, "expected": entry.segmentInputSha256]

        func limit(
            arch: WhistleTimingExceptions.Architecture = .x86_64,
            pins: [String: String] = WhistleAssets.sourcePins,
            golden: String = entry.golden,
            goldenHash: String = entry.goldenSha256,
            wordCount: Int = entry.wordCount,
            wordIndex: Int = 30,
            actualWord: String = "your",
            expectedWord: String = "your",
            boundary: WhistleTimingExceptions.Boundary = .end,
            segs: [SpeechSegment]? = nil,
            segHashes: [[String: String]]? = nil
        ) -> Int64 {
            timing.maxDeltaMs(
                architecture: arch,
                pins: pins,
                golden: golden,
                goldenHash: goldenHash,
                wordCount: wordCount,
                wordIndex: wordIndex,
                actualWord: actualWord,
                expectedWord: expectedWord,
                boundary: boundary,
                segments: segs ?? segments,
                hashes: segHashes ?? hashes
            )
        }

        // Exact pinned x86_64 boundary shifts are permitted at 160 ms.
        XCTAssertEqual(limit(wordIndex: 30, actualWord: "your", expectedWord: "your", boundary: .end), 160)
        XCTAssertEqual(limit(wordIndex: 31, actualWord: "country", expectedWord: "country", boundary: .start), 160)

        // arm64 never weakens the D11.3 80 ms gate.
        XCTAssertEqual(limit(arch: .arm64, wordIndex: 30, actualWord: "your", expectedWord: "your", boundary: .end), 80)
        XCTAssertEqual(limit(arch: .arm64, wordIndex: 31, actualWord: "country", expectedWord: "country", boundary: .start), 80)

        // Opposite boundary, adjacent indices, wrong word text, or wrong word count stay at 80 ms.
        XCTAssertEqual(limit(wordIndex: 30, actualWord: "your", expectedWord: "your", boundary: .start), 80)
        XCTAssertEqual(limit(wordIndex: 31, actualWord: "country", expectedWord: "country", boundary: .end), 80)
        XCTAssertEqual(limit(wordIndex: 29, actualWord: "your", expectedWord: "your", boundary: .end), 80)
        XCTAssertEqual(limit(wordIndex: 30, actualWord: "our", expectedWord: "your", boundary: .end), 80)
        XCTAssertEqual(limit(wordIndex: 30, actualWord: "our", expectedWord: "our", boundary: .end), 80)
        XCTAssertEqual(limit(wordCount: 65), 80)

        // Wrong golden name or SHA stays at 80 ms.
        XCTAssertEqual(limit(golden: "whistle-golden.json"), 80)
        XCTAssertEqual(limit(goldenHash: "wrong"), 80)

        // Mismatched segment input hash (on target or any other segment) stays at 80 ms.
        var badTargetHash = hashes
        badTargetHash[entry.segmentIndex] = ["actual": "wrong", "expected": entry.segmentInputSha256]
        XCTAssertEqual(limit(segHashes: badTargetHash), 80)

        var badOtherHash = hashes
        badOtherHash[0] = ["actual": "aaa", "expected": "bbb"]
        XCTAssertEqual(limit(segHashes: badOtherHash), 80)

        // Wrong segment bounds or reason stays at 80 ms.
        var badSegment = segments
        badSegment[entry.segmentIndex] = SpeechSegment(startSample: entry.startSample + 1, endSample: entry.endSample, reason: entry.reason)
        XCTAssertEqual(limit(segs: badSegment), 80)

        // Wrong engine/model/x86_64 library pin stays at 80 ms.
        var badPins = WhistleAssets.sourcePins
        badPins["x86_64LibrarySha256"] = "wrong"
        XCTAssertEqual(limit(pins: badPins), 80)
    }

    func testBothPinnedModelGoldens() throws {
        guard let directory = ProcessInfo.processInfo.environment["ZIRMETO_PIPELINE_ASSETS"] else { throw XCTSkip("Pinned offline assets supplied by pipeline CI") }
        let policy = try WhistleTextExceptions.load(root)
        let arguments = ["--assets", directory]
        let assets = try VADAssets.forWorker(arguments: arguments)
        let detector = try SpeechDetector(assets: assets)
        let engine = try WhistleEngine(assets: WhistleAssets.forWorker(arguments: arguments))
        struct Golden: Decodable {
            struct Segment: Decodable { let startSample: Int; let endSample: Int; let reason: String; let text: String }
            struct Word: Codable, Equatable { let startMs: Int64; let endMs: Int64; let text: String }
            let input: String; let segments: [Segment]; let words: [Word]
        }
        for name in ["whistle-golden", "pipeline-golden"] {
            let goldenBytes = try Data(contentsOf: root.appendingPathComponent(name + ".json"))
            let golden = try JSONDecoder().decode(Golden.self, from: goldenBytes)
            let goldenHash = SHA256.hash(data: goldenBytes).map { String(format: "%02x", $0) }.joined()
            let audio = try SegmentedAudio(url: root.appendingPathComponent(golden.input), detector: detector)
            XCTAssertEqual(audio.segments, golden.segments.map { .init(startSample: $0.startSample, endSample: $0.endSample, reason: $0.reason) }, name)
            var reference: [Float] = []
            if name == "pipeline-golden" {
                let bytes = try Data(contentsOf: root.appendingPathComponent("pipeline-resampled-16k.f32"))
                reference = bytes.withUnsafeBytes { b in (0..<b.count / 4).map { b.loadUnaligned(fromByteOffset: $0 * 4, as: Float.self) } }
            } else { try MeetingAudioDecoder.decode(root.appendingPathComponent(golden.input)) { pcm, _ in reference += pcm } }
            var hashes: [[String:String]] = []
            var words: [Golden.Word] = []
            for (index, segment) in audio.segments.enumerated() {
                let samples = try audio.samples(segment)
                func sha(_ values: [Float]) -> String { values.withUnsafeBytes { SHA256.hash(data: $0).map { String(format: "%02x", $0) }.joined() } }
                let actualHash = sha(samples), expectedHash = sha(Array(reference[segment.startSample..<segment.endSample]))
                XCTAssertEqual(actualHash, expectedHash, name + " segment input \(index), required by D11.3")
                hashes.append(["actual":actualHash,"expected":expectedHash])
                let transcript = try engine.transcribe(samples: samples)
                let scoped = policy.entry(golden: name + ".json", goldenHash: goldenHash, segmentIndex: index, segment: segment, actualHash: actualHash, referenceHash: expectedHash)
                let allowed = scoped.map { $0.expectedSegmentText == golden.segments[index].text && $0.actualSegmentText == transcript.text } ?? false
                if !allowed { XCTAssertEqual(transcript.text, golden.segments[index].text, name + " segment \(index)") }
                let start = Int64(segment.startSample * 1000 / 16000)
                for word in transcript.words ?? [] {
                    let beginMs = Int64((word.start * 1000).rounded(.toNearestOrEven))
                    let endMs = Int64((word.end * 1000).rounded(.toNearestOrEven))
                    words.append(Golden.Word(startMs: start + beginMs, endMs: start + endMs, text: word.word))
                }
            }
            if let path = ProcessInfo.processInfo.environment["ZIRMETO_PIPELINE_REPORT_DIR"] {
                let folder = URL(fileURLWithPath: path)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try JSONEncoder().encode(hashes).write(to: folder.appendingPathComponent(name + "-segment-hashes.json"))
                try JSONEncoder().encode(words).write(to: folder.appendingPathComponent(name + "-actual-words.json"))
                try JSONEncoder().encode(audio.segments).write(to: folder.appendingPathComponent(name + "-actual-segments.json"))
            }
            XCTAssertEqual(words.count, golden.words.count, name)
            let timing = WhistleTimingExceptions.pinned
            for (index, pair) in zip(words, golden.words).enumerated() {
                let allowed = policy.permitsWord(golden: name + ".json", goldenHash: goldenHash, index: index, actual: pair.0.text, expected: pair.1.text, segments: audio.segments, hashes: hashes)
                if !allowed { XCTAssertEqual(pair.0.text, pair.1.text, name + " word \(index)") }
                let startLimit = timing.maxDeltaMs(golden: name + ".json", goldenHash: goldenHash, wordCount: words.count, wordIndex: index, actualWord: pair.0.text, expectedWord: pair.1.text, boundary: .start, segments: audio.segments, hashes: hashes)
                let endLimit = timing.maxDeltaMs(golden: name + ".json", goldenHash: goldenHash, wordCount: words.count, wordIndex: index, actualWord: pair.0.text, expectedWord: pair.1.text, boundary: .end, segments: audio.segments, hashes: hashes)
                XCTAssertLessThanOrEqual(abs(pair.0.startMs - pair.1.startMs), startLimit, name + " word \(index) start")
                XCTAssertLessThanOrEqual(abs(pair.0.endMs - pair.1.endMs), endLimit, name + " word \(index) end")
            }
        }
    }
}
