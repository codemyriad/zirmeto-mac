// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
@testable import ZirmetoParakeet
@testable import ZirmetoTranscription

/// Narrowly scoped, pin- and hash-bound x86_64 (Rosetta / Intel) word-boundary
/// timing exceptions for Silero VAD v6.3 Parakeet goldens (D11.3 / D11.6 / D-1236).
///
/// arm64 always keeps the exact D11.3 80 ms gate with zero exceptions. On
/// x86_64, only the exact measured 2-frame (160 ms) boundary shifts are
/// permitted, and only when model/runtime pins, golden SHA-256, all segment
/// input hashes, word count, and comparable word texts match identically.
struct ParakeetTimingExceptions {
    enum Architecture: String, Equatable {
        case arm64
        case x86_64

        static var current: Self {
            #if arch(x86_64)
            return .x86_64
            #else
            return .arm64
            #endif
        }
    }

    enum Boundary: Equatable {
        case start
        case end
    }

    struct Pins: Equatable {
        let modelSha256: String
        let sherpaX86_64Sha256: String
        let ortX86_64Sha256: String

        static var current: Self {
            Pins(
                modelSha256: ParakeetPin.sourceSHA256,
                sherpaX86_64Sha256: ParakeetPin.runtimes["libsherpa-onnx-c-api.dylib"]?[0x01000007] ?? "",
                ortX86_64Sha256: ParakeetPin.runtimes["libonnxruntime.dylib"]?[0x01000007] ?? ""
            )
        }
    }

    struct Entry: Equatable {
        let golden: String
        let goldenSha256: String
        let segmentCount: Int
        let segmentIndex: Int
        let startSample: Int
        let endSample: Int
        let reason: String
        let segmentInputSha256: String
        let wordCount: Int
        let wordIndex: Int
        let comparableWord: String
        let boundary: Boundary
        let maxDeltaMs: Int64
    }

    static let defaultToleranceMs: Int64 = 80

    let pins: Pins
    let entries: [Entry]

    static let pinned = ParakeetTimingExceptions(
        pins: Pins(
            modelSha256: "50c15b94ea9cb1c2f8dbcdcbc0f15b450169154deeb206923cb5388f60892366",
            sherpaX86_64Sha256: "4bc86777a9ef6ecc2bff91eafb6e5192e2aeca396a11104651a8cfe26267e616",
            ortX86_64Sha256: "8dc3d87827183d659f65fc526bd9ea06ad7e9bd906b16bdae26338d3ef26863e"
        ),
        entries: [
            Entry(
                golden: "parakeet-golden.json",
                goldenSha256: "1d92c24e18591c0648925679161218c1fc546d5093c0d443128f505f59e42c84",
                segmentCount: 12,
                segmentIndex: 10,
                startSample: 495616,
                endSample: 543744,
                reason: "silence",
                segmentInputSha256: "77bbd003feab35c2297296eea899661320e654efe79752ed3bd370bdc5bf60fb",
                wordCount: 66,
                wordIndex: 53,
                comparableWord: "country",
                boundary: .end,
                maxDeltaMs: 160
            ),
            Entry(
                golden: "parakeet-pipeline-golden.json",
                goldenSha256: "b1dcab6aac4fa4b92c5fa113a62aba5106040ef6a80c1e0b169cf6d7bda659de",
                segmentCount: 12,
                segmentIndex: 3,
                startSample: 143872,
                endSample: 198656,
                reason: "silence",
                segmentInputSha256: "99e9a5b0da8c70ee47368eace41050f3a738dfc5c14f4a702e49432e00abcff2",
                wordCount: 66,
                wordIndex: 21,
                comparableWord: "country",
                boundary: .end,
                maxDeltaMs: 160
            ),
            Entry(
                golden: "parakeet-pipeline-golden.json",
                goldenSha256: "b1dcab6aac4fa4b92c5fa113a62aba5106040ef6a80c1e0b169cf6d7bda659de",
                segmentCount: 12,
                segmentIndex: 6,
                startSample: 319488,
                endSample: 368128,
                reason: "silence",
                segmentInputSha256: "a1b39921b19f7f4cdc467da059d8eb43cf102c04005db137cd3eb93a58fddcd3",
                wordCount: 66,
                wordIndex: 31,
                comparableWord: "country",
                boundary: .end,
                maxDeltaMs: 160
            )
        ]
    )

    func maxDeltaMs(
        architecture: Architecture = .current,
        runtimePins: Pins = .current,
        golden: String,
        goldenHash: String,
        wordCount: Int,
        wordIndex: Int,
        actualComparableWord: String,
        expectedComparableWord: String,
        boundary: Boundary,
        segments: [SpeechSegment],
        hashes: [(actual: String, expected: String)]
    ) -> Int64 {
        guard architecture == .x86_64,
              runtimePins == pins,
              actualComparableWord == expectedComparableWord,
              segments.count == hashes.count,
              hashes.allSatisfy({ !$0.actual.isEmpty && $0.actual == $0.expected }) else {
            return Self.defaultToleranceMs
        }
        for entry in entries {
            guard entry.golden == golden,
                  entry.goldenSha256 == goldenHash,
                  entry.segmentCount == segments.count,
                  entry.wordCount == wordCount,
                  entry.wordIndex == wordIndex,
                  entry.comparableWord == expectedComparableWord,
                  entry.boundary == boundary,
                  segments.indices.contains(entry.segmentIndex) else {
                continue
            }
            let expectedSegment = SpeechSegment(startSample: entry.startSample, endSample: entry.endSample, reason: entry.reason)
            if segments[entry.segmentIndex] == expectedSegment && hashes[entry.segmentIndex].actual == entry.segmentInputSha256 {
                return entry.maxDeltaMs
            }
        }
        return Self.defaultToleranceMs
    }
}
