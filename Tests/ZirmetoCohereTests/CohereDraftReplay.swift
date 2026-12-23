// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
@testable import ZirmetoTranscription

/// Offline only. One frame becomes readable every 32 ms. Observing an open gate never closes,
/// resets or feeds it again. The replay has no cache, speaker, language, file or UI callbacks.
enum DraftReplay {
    enum Policy: String, CaseIterable {
        case closed, one, two, guarded, budgeted
        var targets: [Int] {
            switch self {
            case .closed: []
            case .one: [38_400]
            default: [38_400, 102_400]
            }
        }
    }

    struct Demand {
        var visible = true
        var pressure = false
        var behind = false
        var muted = false
        var source = 0
        var generation = 0
    }

    struct ID: Hashable {
        let track: Int
        let start: Int
    }

    struct Request: Equatable {
        let id: ID
        let end: Int
        let draft: Bool
        var range: Range<Int> { id.start..<end }
    }

    struct Timed: Equatable {
        let text: String
        let startMs: Int64
        let endMs: Int64
    }

    struct Response {
        let text: String
        var words: [Timed] = []
        let wallMs: Double
        var cpuMs = 0.0
    }

    struct Closed: Equatable {
        let request: Request
        let text: String
        let words: [Timed]
    }

    struct Open {
        let id: ID
        let samples: Int
        let quiet: Int

        /// Conservative time to the earliest of silence, durationPause and durationLimit.
        /// Only use state observable at this tick, never the future probability trace.
        var earliestCloseMs: Double {
            let pause = max(4 - quiet, (224_000 - samples + 511) / 512)
            let limit = (240_000 - samples + 511) / 512
            return Double(min(19 - quiet, pause, limit)) * 32
        }
    }

    struct Tick {
        let at: Double
        var ready: [Request] = []
        var open: [Open] = []
        var controls: [Demand] = []
    }

    /// Input must already be readable, permission-masked, mono 16 kHz PCM. A track's last tick
    /// is Stop, including a sub-frame tail. Tracks are visited together so closed work wins ties.
    static func trace(_ pcm: [[Float]], probability: (Int, [Float]) throws -> Float,
                      demand: (Int, Int) -> Demand = { _, _ in Demand() }) rethrows -> [Tick] {
        var gates = pcm.map { _ in SpeechGate() }
        var ticks: [Tick] = []
        let stop = pcm.map(\.count).max() ?? 0
        for offset in stride(from: 0, to: stop, by: 512) {
            let through = min(stop, offset + 512)
            var tick = Tick(at: Double(through) / 16)
            for track in pcm.indices {
                tick.controls.append(demand(track, through))
                let end = min(pcm[track].count, through)
                guard end > offset else { continue }
                var segments = try gates[track].feed(Array(pcm[track][offset..<end])) { try probability(track, $0) }
                if end == pcm[track].count { segments += gates[track].flush() }
                for segment in segments {
                    tick.ready.append(Request(id: ID(track: track, start: segment.startSample),
                                              end: segment.endSample, draft: false))
                }
                if let span = gates[track].openSpan {
                    tick.open.append(Open(id: ID(track: track, start: span.start), samples: span.samples, quiet: span.quietFrames))
                }
            }
            ticks.append(tick)
        }
        return ticks
    }

    struct Metrics {
        var closed: [Closed] = []
        var attempted = 0, skipped = 0, discarded = 0, revisions = 0
        var cpuMs = 0.0, callMs = 0.0, worstWaitMs = 0.0, extraWaitMs = 0.0
        var firstUsefulMs: [Double] = [], stableDelayMs: [Double] = []
    }

    private struct Reading {
        let at: Double
        let tokens: [String]
    }

    private struct Pending {
        let id: ID
        let reading: Reading
    }

    private static func tokens(_ text: String) -> [String] {
        text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }

    /// The matching prefix must include the complete word and survive every later displayed read
    /// through the final result. A corrected word does not get credit for an earlier lucky guess.
    private static func score(_ final: Closed, at: Double, readings: [Reading], into result: inout Metrics) {
        let start = Double(final.request.id.start) / 16
        var finalTokens: [String] = []
        var boundaries: [(count: Int, endMs: Int64)] = []
        for word in final.words {
            let parts = tokens(word.text)
            guard !parts.isEmpty else { continue }
            finalTokens += parts
            boundaries.append((finalTokens.count, word.endMs))
        }
        // Compute each common prefix once, including for very dense turns.
        let matches = readings.map { reading in
            zip(finalTokens, reading.tokens).prefix { $0 == $1 }.count
        }
        for (index, word) in boundaries.enumerated() {
            var stable = at
            for position in readings.indices.reversed() {
                guard matches[position] >= word.count else { break }
                stable = readings[position].at
            }
            if index == 0 { result.firstUsefulMs.append(stable - start) }
            result.stableDelayMs.append(max(0, stable - start - Double(word.endMs)))
        }
        var previous: [String] = []
        for current in readings.map(\.tokens) + [finalTokens] {
            if !current.starts(with: previous) { result.revisions += 1 }
            previous = current
        }
    }

    /// A single, non-preemptible recognizer. Use actual measured calls or injected costs. The shadow
    /// clock pays the exact same closed costs without drafts to isolate extra wait from timing noise.
    static func run(_ ticks: [Tick], policy: Policy, slowdown: Double = 1,
                    decode: (Request) throws -> Response) rethrows -> Metrics {
        var result = Metrics()
        var free = 0.0, closedOnlyFree = 0.0
        var pending: Pending?
        var visible: [ID: [Reading]] = [:]
        var previous: [Demand] = []
        var suppressed = Set<ID>()
        var recentCosts: [Double] = []
        for tick in ticks {
            if let call = pending, call.reading.at < tick.at {
                if !call.reading.tokens.isEmpty { visible[call.id, default: []].append(call.reading) }
                pending = nil
            }
            // A generation, source or permission transition also invalidates the historical prefix.
            // Do not decode a later target spanning the old input. A new gate can try again.
            for (track, control) in tick.controls.enumerated() {
                let old = previous.indices.contains(track) ? previous[track] : control
                let changed = old.source != control.source || old.generation != control.generation || control.muted
                if changed, let active = tick.open.first(where: { $0.id.track == track }) {
                    suppressed.insert(active.id)
                }
                if changed || !control.visible {
                    visible = visible.filter { $0.key.track != track }
                    if pending?.id.track == track { pending = nil; result.discarded += 1 }
                }
            }
            previous = tick.controls
            for request in tick.ready {
                if pending?.id == request.id { pending = nil; result.discarded += 1 }
                suppressed.remove(request.id)
                let begin = max(free, tick.at)
                let withoutDraft = max(closedOnlyFree, tick.at)
                let response = try decode(request)
                result.cpuMs += response.cpuMs
                result.callMs += response.wallMs
                let cost = response.wallMs * slowdown
                free = begin + cost
                closedOnlyFree = withoutDraft + cost
                result.worstWaitMs = max(result.worstWaitMs, begin - tick.at)
                result.extraWaitMs = max(result.extraWaitMs, begin - withoutDraft)
                let final = Closed(request: request, text: response.text, words: response.words)
                result.closed.append(final)
                score(final, at: free, readings: visible.removeValue(forKey: request.id) ?? [], into: &result)
            }
            for span in tick.open {
                guard policy.targets.contains(where: { $0 <= span.samples && span.samples < $0 + 512 }) else { continue }
                let control = tick.controls[span.id.track]
                guard control.visible, !control.muted, !control.pressure, !control.behind,
                      !suppressed.contains(span.id), span.quiet == 0, tick.ready.isEmpty,
                      pending == nil, free <= tick.at else { result.skipped += 1; continue }
                if policy == .guarded || policy == .budgeted {
                    if tick.open.contains(where: { $0.id != span.id && ($0.quiet > 0 || $0.samples >= 208_000) }) {
                        result.skipped += 1
                        continue
                    }
                }
                if policy == .budgeted {
                    let estimate = (recentCosts.max() ?? 300) + 96
                    if tick.open.contains(where: { $0.earliestCloseMs <= estimate }) { result.skipped += 1; continue }
                }
                let request = Request(id: span.id, end: span.id.start + span.samples, draft: true)
                let response = try decode(request)
                result.attempted += 1
                result.cpuMs += response.cpuMs
                result.callMs += response.wallMs
                let cost = response.wallMs * slowdown
                recentCosts.append(cost)
                if recentCosts.count > 8 { recentCosts.removeFirst() }
                free = tick.at + cost
                pending = Pending(id: span.id, reading: Reading(at: free, tokens: tokens(response.text)))
            }
        }
        return result
    }
}
