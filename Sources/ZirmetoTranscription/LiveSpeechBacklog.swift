// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// Bounded, process-local observations. Tracks are in manifest order. No identifiers,
/// filenames, audio, transcript content or wall times leave the follower.
public struct LiveSpeechDiagnostics: Equatable, Sendable {
    public struct Track: Equatable, Sendable {
        public enum State: Equatable, Sendable {
            case catchingUp, waiting, quiet, stalled, paused, suspended
        }
        public let committedFrames: Int
        public let readableFrames: Int
        public let consumedFrames: Int
        public let sampleRate: Int
        public fileprivate(set) var state: State
        public var lookaheadFrames: Int { max(0, committedFrames - readableFrames) }
        public var lag: TimeInterval {
            state == .stalled ? 0 : Double(max(0, readableFrames - consumedFrames)) / Double(sampleRate)
        }
    }

    public fileprivate(set) var tracks: [Track] = []
    public fileprivate(set) var maximumLag: TimeInterval = 0
    public fileprivate(set) var pendingCount = 0
    public fileprivate(set) var oldestPendingAge: TimeInterval = 0
    public fileprivate(set) var worstClosedWait: TimeInterval = 0
    public fileprivate(set) var currentDecodeAge: TimeInterval?
    public fileprivate(set) var recentDecodeSecondsPerAudioSecond: Double = 0
    public fileprivate(set) var level: LiveSheddingLevel = .full
}

/// The speech clock excludes intentional pauses. Protect only counters and timestamps
/// with this lock. The recorder can inspect an in-flight call without joining the worker.
final class LiveSpeechBacklog: @unchecked Sendable {
    private let lock = NSLock()
    private let clock: () -> TimeInterval
    private var pausedAt: TimeInterval?
    private var pausedDuration: TimeInterval = 0
    private var suspended = false
    private var oldest: TimeInterval?
    private var decoding: TimeInterval?
    private var costs: [(duration: TimeInterval, audio: TimeInterval, end: TimeInterval)] = []
    private var measurements = LiveSpeechDiagnostics()
    private var limit: LiveSheddingLevel = .full

    init(clock: @escaping () -> TimeInterval) { self.clock = clock }

    private var time: TimeInterval { (pausedAt ?? clock()) - pausedDuration }
    var now: TimeInterval { lock.withLock { time } }

    func setPaused(_ value: Bool) {
        lock.withLock {
            if value && pausedAt == nil { pausedAt = clock() }
            if !value, let start = pausedAt {
                pausedDuration += max(0, clock() - start)
                pausedAt = nil
            }
        }
    }

    func setSuspended(_ value: Bool) {
        lock.withLock { suspended = value }
    }

    func pending(count: Int, since: TimeInterval?) {
        lock.withLock {
            measurements.pendingCount = count
            oldest = since
        }
    }

    func decode<T>(samples: Int, _ body: () throws -> T) rethrows -> T {
        let start = lock.withLock {
            let instant = time
            decoding = instant
            if let oldest { measurements.worstClosedWait = max(measurements.worstClosedWait, instant - oldest) }
            return instant
        }
        defer {
            lock.withLock {
                let end = time
                decoding = nil
                if samples > 0 {
                    if costs.count == 8 { costs.removeFirst() }
                    costs.append((max(0, end - start), Double(samples) / 16_000, end))
                }
            }
        }
        return try body()
    }

    private func recentCost(at instant: TimeInterval) -> Double {
        var duration = 0.0, audio = 0.0
        for cost in costs where instant - cost.end <= 5 {
            duration += cost.duration
            audio += cost.audio
        }
        return audio > 0 ? duration / audio : 0
    }

    /// Delay CAM++ first, then Sortformer. Never override an external constraint or
    /// suspend recognition. Recovery has lower thresholds and takes one rung per poll.
    func observe(_ tracks: [LiveSpeechDiagnostics.Track]) {
        lock.withLock {
            let instant = time
            let lag = tracks.map(\.lag).max() ?? 0
            measurements.maximumLag = lag
            measurements.tracks = Array(tracks.prefix(16))
            let age = oldest.map { max(0, instant - $0) } ?? 0
            // Decoding one short reply can take as long as speaking it. Its
            // cost only predicts pressure while there is work to catch up on.
            let cost = lag > 0.25 || age > 0.1 ? recentCost(at: instant) : 0
            if lag >= 2 || age >= 0.75 || cost >= 1 {
                limit = .asrOnly
            } else if limit == .asrOnly {
                if lag <= 0.75 && age <= 0.25 && cost < 0.8 { limit = .noVoiceMatch }
            } else if lag >= 0.75 || age >= 0.25 || cost >= 0.6 {
                limit = .noVoiceMatch
            } else if lag <= 0.25 && age <= 0.1 && cost < 0.45 {
                limit = .full
            }
        }
    }

    func snapshot(resource: LiveSheddingLevel) -> LiveSpeechDiagnostics {
        lock.withLock {
            var result = measurements
            let instant = time
            result.currentDecodeAge = decoding.map { max(0, instant - $0) }
            result.oldestPendingAge = oldest.map { max(0, instant - $0) } ?? 0
            result.recentDecodeSecondsPerAudioSecond = recentCost(at: instant)
            result.level = max(resource, limit)
            if pausedAt != nil || resource == .paused {
                result.level = .paused
                for i in result.tracks.indices { result.tracks[i].state = .paused }
            } else if suspended {
                // Track counts are frozen at the last observation during backoff.
                result.level = max(result.level, .asrOnly)
                for i in result.tracks.indices { result.tracks[i].state = .suspended }
            } else if oldest != nil || decoding != nil {
                result.level = max(result.level, .asrOnly)
            }
            return result
        }
    }
}
