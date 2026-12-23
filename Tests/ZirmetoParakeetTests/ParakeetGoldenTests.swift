// SPDX-License-Identifier: GPL-3.0-or-later
import XCTest
import Foundation
import CryptoKit
import ZirmetoWhistle
import ZirmetoParakeet
@testable import ZirmetoTranscription

final class ParakeetGoldenTests: XCTestCase {
    struct Golden: Decodable {
        struct Segment: Decodable { let startSample: Int; let endSample: Int; let reason: String; let text: String; let inputSha256: String }
        struct Word: Decodable { let text: String; let startMs: Int64; let endMs: Int64 }
        let input: String; let inputSha256: String; let segments: [Segment]; let words: [Word]
    }
    private enum Failure: Error { case segmentInputMismatch }
    func testX86_64TimingExceptionsStayStrictAndPinned() throws {
        let timing = ParakeetTimingExceptions.pinned
        XCTAssertEqual(timing.entries.count, 3)

        for entry in timing.entries {
            var segments = Array(repeating: SpeechSegment(startSample: 0, endSample: 512, reason: "silence"), count: entry.segmentCount)
            segments[entry.segmentIndex] = SpeechSegment(startSample: entry.startSample, endSample: entry.endSample, reason: entry.reason)
            var hashes = Array(repeating: (actual: "deadbeef", expected: "deadbeef"), count: entry.segmentCount)
            hashes[entry.segmentIndex] = (actual: entry.segmentInputSha256, expected: entry.segmentInputSha256)

            func limit(
                arch: ParakeetTimingExceptions.Architecture = .x86_64,
                runtimePins: ParakeetTimingExceptions.Pins = .current,
                golden: String = entry.golden,
                goldenHash: String = entry.goldenSha256,
                wordCount: Int = entry.wordCount,
                wordIndex: Int = entry.wordIndex,
                actualWord: String = entry.comparableWord,
                expectedWord: String = entry.comparableWord,
                boundary: ParakeetTimingExceptions.Boundary = entry.boundary,
                segs: [SpeechSegment]? = nil,
                segHashes: [(actual: String, expected: String)]? = nil
            ) -> Int64 {
                timing.maxDeltaMs(
                    architecture: arch,
                    runtimePins: runtimePins,
                    golden: golden,
                    goldenHash: goldenHash,
                    wordCount: wordCount,
                    wordIndex: wordIndex,
                    actualComparableWord: actualWord,
                    expectedComparableWord: expectedWord,
                    boundary: boundary,
                    segments: segs ?? segments,
                    hashes: segHashes ?? hashes
                )
            }

            // Exact pinned x86_64 boundary shift is permitted at 160 ms.
            XCTAssertEqual(limit(), 160, entry.golden)
            // arm64 never weakens the D11.3 80 ms gate.
            XCTAssertEqual(limit(arch: .arm64), 80, entry.golden)
            // Opposite boundary, wrong word index, wrong word count, wrong word text stay at 80 ms.
            XCTAssertEqual(limit(boundary: .start), 80)
            XCTAssertEqual(limit(wordIndex: entry.wordIndex - 1), 80)
            XCTAssertEqual(limit(wordCount: 65), 80)
            XCTAssertEqual(limit(actualWord: "other", expectedWord: entry.comparableWord), 80)
            XCTAssertEqual(limit(actualWord: "other", expectedWord: "other"), 80)
            // Wrong golden name or SHA stays at 80 ms.
            XCTAssertEqual(limit(golden: "other.json"), 80)
            XCTAssertEqual(limit(goldenHash: "wrong"), 80)
            // Mismatched segment input hash (on target or any other segment) stays at 80 ms.
            var badTarget = hashes
            badTarget[entry.segmentIndex] = (actual: "wrong", expected: entry.segmentInputSha256)
            XCTAssertEqual(limit(segHashes: badTarget), 80)
            var badOther = hashes
            badOther[0] = (actual: "aaa", expected: "bbb")
            XCTAssertEqual(limit(segHashes: badOther), 80)
            // Wrong segment bounds stays at 80 ms.
            var badSeg = segments
            badSeg[entry.segmentIndex] = SpeechSegment(startSample: entry.startSample + 1, endSample: entry.endSample, reason: entry.reason)
            XCTAssertEqual(limit(segs: badSeg), 80)
            // Wrong runtime/model pin stays at 80 ms.
            XCTAssertEqual(limit(runtimePins: .init(modelSha256: "wrong", sherpaX86_64Sha256: timing.pins.sherpaX86_64Sha256, ortX86_64Sha256: timing.pins.ortX86_64Sha256)), 80)
            XCTAssertEqual(limit(runtimePins: .init(modelSha256: timing.pins.modelSha256, sherpaX86_64Sha256: "wrong", ortX86_64Sha256: timing.pins.ortX86_64Sha256)), 80)
            XCTAssertEqual(limit(runtimePins: .init(modelSha256: timing.pins.modelSha256, sherpaX86_64Sha256: timing.pins.sherpaX86_64Sha256, ortX86_64Sha256: "wrong")), 80)
        }
    }

    func testBothSharedGoldensWithThePinnedForkAndUnmodifiedModel() throws {
        let env = ProcessInfo.processInfo.environment
        guard let runtime = env["ZIRMETO_PARAKEET_RUNTIME"], let model = env["ZIRMETO_PARAKEET_MODEL"], let pipeline = env["ZIRMETO_PIPELINE_ASSETS"] else {
            throw XCTSkip("Pinned D16 runtime/model and D11 Silero assets supplied by Parakeet CI")
        }
        let assets = try ParakeetAssets.pinned(runtime:URL(fileURLWithPath:runtime),model:URL(fileURLWithPath:model))
        let engine = try ParakeetEngine(assets:assets)
        let detector = try SpeechDetector(assets:VADAssets.forWorker(arguments:["--assets",pipeline]))
        let root = Bundle.module.url(forResource:"Goldens",withExtension:nil)!
        let fixtures = URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("ZirmetoTranscriptionTests/Goldens")
        let punctuation = Set<Character>([",",".","?","!"])
        func comparable(_ text: String) -> String { String(text.reversed().drop(while:{ punctuation.contains($0) }).reversed()) }
        func comparableText(_ text: String) -> [String] { text.split(separator:" ",omittingEmptySubsequences:false).map { comparable(String($0)) } }
        let timing = ParakeetTimingExceptions.pinned
        for name in ["parakeet-golden","parakeet-pipeline-golden"] {
            let goldenBytes = try Data(contentsOf:root.appendingPathComponent(name + ".json"))
            let goldenHash = SHA256.hash(data:goldenBytes).map { String(format:"%02x",$0) }.joined()
            let golden = try JSONDecoder().decode(Golden.self,from:goldenBytes)
            let input = fixtures.appendingPathComponent(golden.input)
            let inputHash = SHA256.hash(data:try Data(contentsOf:input)).map { String(format:"%02x",$0) }.joined()
            XCTAssertEqual(inputHash,golden.inputSha256,name)
            let audio = try SegmentedAudio(url:input,detector:detector)
            let expectedSegments: [SpeechSegment] = golden.segments.map { SpeechSegment(startSample:$0.startSample,endSample:$0.endSample,reason:$0.reason) }
            XCTAssertEqual(audio.segments,expectedSegments,name)
            guard audio.segments.count == golden.segments.count else { throw Failure.segmentInputMismatch }
            var segmentHashes: [(actual:String,expected:String)] = []
            var words: [(text:String,start:Int64,end:Int64)] = []
            for (segment,expected) in zip(audio.segments,golden.segments) {
                let samples = try audio.samples(segment)
                let data = samples.withUnsafeBytes { Data($0) }
                let hash = SHA256.hash(data:data).map { String(format:"%02x",$0) }.joined()
                // No time/text tolerance applies if the actual recognizer input
                // differs. Compare before invoking the native decoder.
                XCTAssertEqual(hash,expected.inputSha256,"\(name) segment \(segment.startSample)")
                guard hash == expected.inputSha256 else { throw Failure.segmentInputMismatch }
                segmentHashes.append((actual:hash,expected:expected.inputSha256))
                let result = try engine.transcribe(samples:samples)
                XCTAssertEqual(result.language,"und")
                XCTAssertEqual(comparableText(result.text),comparableText(expected.text),name)
                let base = Int64(segment.startSample * 1000 / 16000)
                for word in result.words ?? [] {
                    let start = base + Int64((word.start * 1000).rounded(.toNearestOrAwayFromZero))
                    let end = base + Int64((word.end * 1000).rounded(.toNearestOrAwayFromZero))
                    words.append((word.word,start,end))
                }
                print("D16 \(name) segment \(segment.startSample) input \(hash): \(result.text)")
            }
            XCTAssertEqual(words.count,golden.words.count,name)
            for (index,pair) in zip(words,golden.words).enumerated() {
                let actualWord = comparable(pair.0.text)
                let expectedWord = comparable(pair.1.text)
                XCTAssertEqual(actualWord,expectedWord,"\(name) word \(index)")
                let startLimit = timing.maxDeltaMs(golden:name + ".json",goldenHash:goldenHash,wordCount:words.count,wordIndex:index,actualComparableWord:actualWord,expectedComparableWord:expectedWord,boundary:.start,segments:audio.segments,hashes:segmentHashes)
                let endLimit = timing.maxDeltaMs(golden:name + ".json",goldenHash:goldenHash,wordCount:words.count,wordIndex:index,actualComparableWord:actualWord,expectedComparableWord:expectedWord,boundary:.end,segments:audio.segments,hashes:segmentHashes)
                XCTAssertLessThanOrEqual(abs(pair.0.start - pair.1.startMs),startLimit,"\(name) word \(index) start")
                XCTAssertLessThanOrEqual(abs(pair.0.end - pair.1.endMs),endLimit,"\(name) word \(index) end")
            }
            print("D16 \(name): \(audio.segments.count) exact input segments, \(words.count) words, 80ms/punctuation policy")
        }
    }
}
