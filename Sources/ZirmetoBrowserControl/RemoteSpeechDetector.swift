// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// Detects remote speech on others-audio tracks per `calls-v2` (SPEC-CONTROL.md):
/// at least 1 second in total of 20 ms frames at or above -50 dBFS RMS.
public struct RemoteSpeechDetector: Sendable, Equatable {
    public static let thresholdDBFS: Double = -50.0
    public static let thresholdRMS: Double = pow(10.0, thresholdDBFS / 20.0) // ~0.00316227766
    public static let frameDurationMs: Int = 20
    public static let requiredSpeechMs: Int = 1000

    private let windowSamples: Int
    private var accumulatedSamples: Int = 0
    private var sumSquares: Double = 0
    public private(set) var speechMs: Int = 0

    public var hasSpeech: Bool { speechMs >= Self.requiredSpeechMs }

    public init(sampleRate: Int, channels: Int) {
        let rate = max(1, sampleRate)
        let ch = max(1, channels)
        self.windowSamples = max(1, (rate * ch * Self.frameDurationMs) / 1000)
    }

    /// Feeds little-endian Int16 PCM bytes and returns the number of newly detected speech milliseconds.
    @discardableResult
    public mutating func feed(pcm16LE data: Data) -> Int {
        guard !data.isEmpty else { return 0 }
        var addedMs = 0
        let sampleCount = data.count / 2
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            for i in 0..<sampleCount {
                let lo = UInt16(base[i * 2])
                let hi = UInt16(base[i * 2 + 1]) << 8
                let sample = Int16(bitPattern: lo | hi)
                let normalized = Double(sample) / 32768.0
                sumSquares += normalized * normalized
                accumulatedSamples += 1
                if accumulatedSamples >= windowSamples {
                    let rms = sqrt(sumSquares / Double(accumulatedSamples))
                    if rms >= Self.thresholdRMS {
                        speechMs += Self.frameDurationMs
                        addedMs += Self.frameDurationMs
                    }
                    accumulatedSamples = 0
                    sumSquares = 0
                }
            }
        }
        return addedMs
    }
}
