// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import ZirmetoWhistle
@testable import ZirmetoTranscription

/// Narrowly scoped, pin- and hash-bound x86_64 (Rosetta / Intel) word-boundary
/// timing exceptions for Silero VAD v6.3 goldens (D11.3 / D11.6 / D-1236).
///
/// arm64 always keeps the exact D11.3 80 ms gate with zero exceptions. On
/// x86_64, only the exact measured 2-frame (160 ms) boundary shifts are
/// permitted, and only when engine/model/library pins, golden SHA-256, all
/// segment input hashes, word count, and word texts match identically.
struct WhistleTimingExceptions {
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
        let word: String
        let boundary: Boundary
        let maxDeltaMs: Int64
    }

    static let defaultToleranceMs: Int64 = 80

    let engineVersion: String
    let modelSha256: String
    let x86_64LibrarySha256: String
    let entries: [Entry]

    static let pinned = WhistleTimingExceptions(
        engineVersion: "3.3.0",
        modelSha256: "b6e02f048568ac5d01a2042556c658061e699acbc0aa2a1439f52f3d461dffeb",
        x86_64LibrarySha256: "0ea5cf58a46145ce146b7e6d9f9d945132a13c1e6eeb0401ce27182e6e2a846a",
        entries: [
            Entry(
                golden: "pipeline-golden.json",
                goldenSha256: "972a254da82b2e80bcb60586a3d4412597d66520ac2cdbb8692bac4ca39009b9",
                segmentCount: 12,
                segmentIndex: 6,
                startSample: 319488,
                endSample: 368128,
                reason: "silence",
                segmentInputSha256: "a1b39921b19f7f4cdc467da059d8eb43cf102c04005db137cd3eb93a58fddcd3",
                wordCount: 66,
                wordIndex: 30,
                word: "your",
                boundary: .end,
                maxDeltaMs: 160
            ),
            Entry(
                golden: "pipeline-golden.json",
                goldenSha256: "972a254da82b2e80bcb60586a3d4412597d66520ac2cdbb8692bac4ca39009b9",
                segmentCount: 12,
                segmentIndex: 6,
                startSample: 319488,
                endSample: 368128,
                reason: "silence",
                segmentInputSha256: "a1b39921b19f7f4cdc467da059d8eb43cf102c04005db137cd3eb93a58fddcd3",
                wordCount: 66,
                wordIndex: 31,
                word: "country",
                boundary: .start,
                maxDeltaMs: 160
            )
        ]
    )

    func maxDeltaMs(
        architecture: Architecture = .current,
        pins: [String: String] = WhistleAssets.sourcePins,
        golden: String,
        goldenHash: String,
        wordCount: Int,
        wordIndex: Int,
        actualWord: String,
        expectedWord: String,
        boundary: Boundary,
        segments: [SpeechSegment],
        hashes: [[String: String]]
    ) -> Int64 {
        guard architecture == .x86_64,
              pins["engineVersion"] == engineVersion,
              pins["modelSha256"] == modelSha256,
              pins["x86_64LibrarySha256"] == x86_64LibrarySha256,
              actualWord == expectedWord,
              segments.count == hashes.count,
              hashes.allSatisfy({ pair in
                  guard let actual = pair["actual"], let expected = pair["expected"] else { return false }
                  return !actual.isEmpty && actual == expected
              }) else {
            return Self.defaultToleranceMs
        }
        for entry in entries {
            guard entry.golden == golden,
                  entry.goldenSha256 == goldenHash,
                  entry.segmentCount == segments.count,
                  entry.wordCount == wordCount,
                  entry.wordIndex == wordIndex,
                  entry.word == expectedWord,
                  entry.boundary == boundary,
                  segments.indices.contains(entry.segmentIndex) else {
                continue
            }
            let expectedSegment = SpeechSegment(startSample: entry.startSample, endSample: entry.endSample, reason: entry.reason)
            if segments[entry.segmentIndex] == expectedSegment && hashes[entry.segmentIndex]["actual"] == entry.segmentInputSha256 {
                return entry.maxDeltaMs
            }
        }
        return Self.defaultToleranceMs
    }
}
