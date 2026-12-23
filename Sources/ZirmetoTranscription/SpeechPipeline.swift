// SPDX-License-Identifier: GPL-3.0-or-later
import AVFoundation
import Foundation
import ZirmetoWhistle
import ZirmetoVAD

public enum TranscriptionFailure: Error { case audioFormat, invalidMeeting, runtime(String) }

/// D11's centred FIR for 48 kHz -> 16 kHz, bounded to a decoder batch plus its 96-sample overlap.
/// Other valid sample rates (e.g. 44.1, 24, 32, 96 kHz) stream through Core Audio's AVAudioConverter.
public struct MeetingResampler {
    private final class GeneralResampler {
        let inputFormat: AVAudioFormat
        let outputFormat: AVAudioFormat
        let converter: AVAudioConverter
        let rate: Int

        init(rate: Int) throws {
            guard let inputFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(rate), channels: 1, interleaved: false),
                  let outputFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false),
                  let converter = AVAudioConverter(from: inputFormat, to: outputFormat) else {
                throw TranscriptionFailure.audioFormat
            }
            converter.sampleRateConverterQuality = AVAudioQuality.max.rawValue
            self.inputFormat = inputFormat
            self.outputFormat = outputFormat
            self.converter = converter
            self.rate = rate
        }

        func feed(_ input: [Float], final: Bool) -> [Float] {
            var remaining = input
            var result: [Float] = []
            let expectedFrames = Int(ceil(Double(input.count) * 16000.0 / Double(rate)))
            result.reserveCapacity(expectedFrames + (final ? 128 : 16))
            let chunkCapacity = AVAudioFrameCount(max(expectedFrames + 256, 1024))
            guard let outBuffer = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: chunkCapacity) else {
                return []
            }
            var inputConsumed = remaining.isEmpty
            while true {
                outBuffer.frameLength = 0
                var error: NSError?
                let status = converter.convert(to: outBuffer, error: &error) { _, outStatus in
                    if !inputConsumed {
                        inputConsumed = true
                        guard let inBuffer = AVAudioPCMBuffer(pcmFormat: self.inputFormat, frameCapacity: AVAudioFrameCount(remaining.count)),
                              let dst = inBuffer.floatChannelData else {
                            outStatus.pointee = final ? .endOfStream : .noDataNow
                            return nil
                        }
                        inBuffer.frameLength = AVAudioFrameCount(remaining.count)
                        remaining.withUnsafeBufferPointer { src in
                            if let base = src.baseAddress {
                                dst[0].update(from: base, count: remaining.count)
                            }
                        }
                        remaining = []
                        outStatus.pointee = .haveData
                        return inBuffer
                    }
                    outStatus.pointee = final ? .endOfStream : .noDataNow
                    return nil
                }
                if outBuffer.frameLength > 0, let channel = outBuffer.floatChannelData?[0] {
                    result.append(contentsOf: UnsafeBufferPointer(start: channel, count: Int(outBuffer.frameLength)))
                }
                if error != nil || status == .error || status == .endOfStream || status == .inputRanDry || outBuffer.frameLength == 0 {
                    break
                }
            }
            return result
        }
    }

    private let coefficients: [Float]
    private let rate: Int
    private let general: GeneralResampler?
    private var samples: [Float] = []
    private var base = 0, count = 0, next = 0
    public init(rate: Int) throws {
        guard (8_000...192_000).contains(rate) else { throw TranscriptionFailure.audioFormat }
        self.rate = rate
        if rate == 16000 {
            coefficients = []
            general = nil
        } else if rate == 48000 {
            struct Filter: Decodable { let coefficients: [Float] }
            coefficients = try JSONDecoder().decode(Filter.self, from: Data(contentsOf: Bundle.module.url(forResource: "fir-48k-16k", withExtension: "json", subdirectory: "Resources")!)).coefficients
            guard coefficients.count == 97 else { throw TranscriptionFailure.audioFormat }
            general = nil
        } else {
            coefficients = []
            general = try GeneralResampler(rate: rate)
        }
    }
    public mutating func feed(_ input: [Float], final: Bool = false) -> [Float] {
        if rate == 16000 { return input }
        if let general { return general.feed(input, final: final) }
        samples.append(contentsOf: input); count += input.count
        var output: [Float] = []
        let limit = final ? (count + 2) / 3 : max(0, (count - 49) / 3 + 1)
        // Keep the exact scalar binary64 operation order without paying Swift's
        // unoptimized generic collection/indexing cost for every one of 97 taps.
        let first = next, retainedBase = base, total = count
        output = [Float](repeating:0,count:max(0,limit-first))
        if !output.isEmpty {
            coefficients.withUnsafeBufferPointer { taps in
                samples.withUnsafeBufferPointer { input in
                    output.withUnsafeMutableBufferPointer { result in
                        zirmeto_fir_48k_16k(taps.baseAddress,input.baseAddress,Int64(retainedBase),Int64(total),Int64(first),result.baseAddress,result.count)
                    }
                }
            }
        }
        next = first+output.count
        let remove = min(samples.count, max(0, next * 3 - 48 - base))
        samples.removeFirst(remove); base += remove
        return output
    }
}

/// D26.1 / WebRTC APM: binary64 Direct Form I, left-to-right, without FMA.
/// Only Silero sees this signal. The recognisers and mono.f32 retain raw PCM.
struct SileroInputHighPass {
    private var x1 = 0.0, x2 = 0.0, y1 = 0.0, y2 = 0.0
    mutating func process(_ frame: [Float]) -> [Float] {
        frame.map { sample in
            let x = Double(sample)
            var y = 0.9726138984998437 * x
            y += -1.9452277969996874 * x1
            y += 0.9726138984998437 * x2
            y -= -1.9444776577670935 * y1
            y -= 0.9459779362322813 * y2
            if y > -1e-25 && y < 1e-25 { y = 0 }
            x2 = x1; x1 = x; y2 = y1; y1 = y
            return Float(y)
        }
    }
}
public protocol SpeechProbabilityProvider: AnyObject {
    func reset()
    func probability(_ frame: [Float]) throws -> Float
}

public final class SpeechDetector: SpeechProbabilityProvider {
    public static let inputFilterVersion = "silero-input-hpf-butter2-100hz-v1"
    private let detector: OpaquePointer
    private var inputFilter = SileroInputHighPass()
    public init(assets: VADAssets) throws {
        try WhistleEnvironment.validateLive()
        var error = [CChar](repeating: 0, count: 2048)
        guard let detector = zirmeto_vad_create(assets.library.path, assets.model.path, &error, error.count) else { throw TranscriptionFailure.runtime(String(cString: error)) }
        self.detector = detector
    }
    deinit { zirmeto_vad_destroy(detector) }
    public func reset() { inputFilter = .init(); zirmeto_vad_reset(detector) }
    public func probability(_ frame: [Float]) throws -> Float {
        guard frame.count == 512 else { throw TranscriptionFailure.audioFormat }
        let filtered = inputFilter.process(frame)
        var value: Float = 0, error = [CChar](repeating: 0, count: 2048)
        guard zirmeto_vad_probability(detector, filtered, &value, &error, error.count) == 1 else { throw TranscriptionFailure.runtime(String(cString: error)) }
        return value
    }
}
public struct SpeechSegment: Codable, Equatable, Sendable {
    public let startSample: Int
    public let endSample: Int
    public let reason: String
    /// The gate closes a line only after hearing enough quiet. Everything from here
    /// to `endSample` was already judged quiet, so it holds no speech to identify.
    var speechEndSample: Int {
        switch reason {
        case "silence": max(startSample, endSample - SpeechGate.closingQuietFrames * 512)
        case "durationPause": max(startSample, endSample - SpeechGate.pauseQuietFrames * 512)
        default: endSample
        }
    }
}
/// Exact zirmeto-live SpeechGate decisions. Live's one-second handoff chunks are
/// aggregated into contiguous ranges; no samples are replayed or resynthesised.
public struct SpeechGate {
    // Whole 512-sample frames of quiet heard before each kind of close.
    static let closingQuietFrames = 19, pauseQuietFrames = 4
    private var tail: [Float] = [], pre: [[Float]] = [], votes: [Bool] = []
    private var active = false, quiet = 0, duration = 0, position = 0, start = 0
    // Read-only observation for the offline replay. Reading the open range never flushes the gate.
    var openSpan: (start: Int, samples: Int, quietFrames: Int)? {
        active ? (start, duration, quiet) : nil
    }
    public init() {}
    public mutating func feed(_ samples: [Float], probability: ([Float]) throws -> Float) rethrows -> [SpeechSegment] {
        tail.append(contentsOf: samples)
        var segments: [SpeechSegment] = [], consumed = 0
        while tail.count - consumed >= 512 {
            let frame = Array(tail[consumed..<consumed + 512]); consumed += 512; position += 512
            let voiced = try probability(frame) >= (active ? 0.35 : 0.5)
            if !active {
                pre.append(frame); if pre.count > 10 { pre.removeFirst() }
                votes.append(voiced); if votes.count > 3 { votes.removeFirst() }
                guard votes.filter({ $0 }).count >= 2 else { continue }
                active = true; duration = pre.count * 512; start = position - duration
                pre.removeAll(keepingCapacity: true); votes.removeAll(keepingCapacity: true)
            } else { duration += 512 }
            quiet = voiced ? 0 : quiet + 1
            let reason: String?
            if quiet >= Self.closingQuietFrames { reason = "silence" }
            else if duration >= 224000 && quiet >= Self.pauseQuietFrames { reason = "durationPause" }
            else if duration >= 240000 { reason = "durationLimit" }
            else { reason = nil }
            if let reason {
                segments.append(.init(startSample: start, endSample: position, reason: reason)); active = false; quiet = 0
            }
        }
        tail.removeFirst(consumed)
        return segments
    }
    public mutating func flush() -> [SpeechSegment] {
        let result: [SpeechSegment] = active ? [.init(startSample: start, endSample: position + tail.count, reason: "flush")] : []
        self = Self(); return result
    }
}
