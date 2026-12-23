// SPDX-License-Identifier: GPL-3.0-or-later
import CohereDraftTestBridge
import Darwin
import Foundation
import Testing
import ZirmetoCohere
import ZirmetoCohereBridge
import ZirmetoTranscription
import ZirmetoWhistle

/// Opt in with scripts/benchmark-cohere-drafts.py. No asset discovery, downloads or
/// private audio in CI. One resident session serves both text-only and aligned calls.
private final class DraftBackend {
    let handle: OpaquePointer

    init(assets: CohereAssets, metal: Bool) throws {
        var error = [CChar](repeating: 0, count: 4096)
        guard let instance = zirmeto_cohere_create(assets.library.path, assets.modelFile.path,
                                                   4, metal ? 1 : 0, &error, error.count) else {
            throw CohereFailure.runtime(String(decoding: error.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) },
                                               as: UTF8.self))
        }
        handle = instance
        let backend = zirmeto_cohere_backend(instance).flatMap { String(validatingCString: $0) } ?? "unknown"
        let version = zirmeto_cohere_version(instance).flatMap { String(validatingCString: $0) } ?? "unknown"
        print("DRAFT backend=\(backend) runtime=\(version) threads=4 sha256=\(assets.librarySHA256)")
    }

    deinit { zirmeto_cohere_destroy(handle) }

    private func aligned(_ pcm: UnsafeBufferPointer<Float>) throws -> (String, [DraftReplay.Timed]) {
        var error = [CChar](repeating: 0, count: 4096)
        guard let raw = zirmeto_cohere_decode(handle, pcm.baseAddress, Int32(pcm.count), nil, &error, error.count) else {
            throw CohereFailure.runtime("Aligned decode failed")
        }
        defer { zirmeto_cohere_result_destroy(raw) }
        let result = raw.pointee
        guard result.status == 0, result.count >= 0, result.count == 0 || result.words != nil,
              let text = result.text.flatMap({ String(validatingCString: $0) }) else { throw CohereFailure.invalidWords }
        let words = try (0..<Int(result.count)).map { index -> DraftReplay.Timed in
            let row = result.words[index]
            guard let word = row.text.flatMap({ String(validatingCString: $0) }),
                  row.t0_ms >= 0, row.t1_ms >= row.t0_ms else { throw CohereFailure.invalidWords }
            return DraftReplay.Timed(text: word, startMs: row.t0_ms, endMs: row.t1_ms)
        }
        return (text, words)
    }

    func decode(_ request: DraftReplay.Request, in tracks: [[Float]]) throws -> DraftReplay.Response {
        let start = DispatchTime.now().uptimeNanoseconds
        let cpu = try usage().cpuMs
        let (text, words) = try tracks[request.id.track][request.range].withUnsafeBufferPointer {
            pcm -> (String, [DraftReplay.Timed]) in
            if !request.draft { return try aligned(pcm) }
            guard let ptr = zirmeto_test_draft(handle, pcm.baseAddress, Int32(pcm.count)),
                  let text = String(validatingCString: ptr) else { throw CohereFailure.runtime("Draft failed") }
            return (text, [])
        }
        let cpuMs = try usage().cpuMs - cpu
        return .init(text: text, words: words,
                     wallMs: Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6, cpuMs: cpuMs)
    }
}

private func usage() throws -> (cpuMs: Double, peakMiB: Int) {
    var u = rusage()
    guard getrusage(RUSAGE_SELF, &u) == 0 else { throw POSIXError(.EIO) }
    let cpuMs = Double(u.ru_utime.tv_sec + u.ru_stime.tv_sec) * 1000
        + Double(u.ru_utime.tv_usec + u.ru_stime.tv_usec) / 1000
    return (cpuMs, Int(u.ru_maxrss) / 1_048_576)
}

private struct DraftCorpus: Decodable {
    struct Pair: Decodable {
        let names: [String]
        let offsets: [Int]
    }
    let single: [Pair]
    let overlap: [Pair]
    let challenge: [Pair]
}

private func readPCM(_ file: URL, offset: Int) throws -> [Float] {
    let bytes = try Data(contentsOf: file)
    guard !bytes.isEmpty, bytes.count.isMultiple(of: 4), bytes.count <= 4_000_000,
          (0...240_000).contains(offset) else { throw CohereFailure.invalidWords }
    var samples = Array(repeating: Float(0), count: offset + bytes.count / 4)
    _ = samples.withUnsafeMutableBytes { bytes.copyBytes(to: UnsafeMutableRawBufferPointer(rebasing: $0[(offset * 4)...])) }
    // Let natural silence close the last turn. The injected tests also cover an abrupt Stop.
    samples.append(contentsOf: repeatElement(0, count: 19_200))
    samples.append(contentsOf: repeatElement(0, count: (512 - samples.count % 512) % 512))
    return samples
}

private func report(group: String, policy: DraftReplay.Policy, runs: [DraftReplay.Metrics]) throws {
    func quantile(_ data: [Double], _ q: Double) -> Int {
        if data.isEmpty { return 0 }
        return Int(data.sorted()[Int(ceil(q * Double(data.count))) - 1].rounded())
    }
    func sum(_ key: KeyPath<DraftReplay.Metrics, Int>) -> Int { runs.reduce(0) { $0 + $1[keyPath: key] } }
    let first = runs.flatMap(\.firstUsefulMs), stable = runs.flatMap(\.stableDelayMs)
    let wait = Int(ceil(runs.map(\.extraWaitMs).max() ?? 0))
    let cpu = Int(runs.reduce(0) { $0 + $1.cpuMs }.rounded())
    let call = Int(runs.reduce(0) { $0 + $1.callMs }.rounded())
    let peak = try usage().peakMiB
    print("DRAFT \(group) \(policy.rawValue) spans=\(first.count) words=\(stable.count) first=\(quantile(first, 0.5))"
          + " p50=\(quantile(stable, 0.5)) p95=\(quantile(stable, 0.95)) edits=\(sum(\.revisions))"
          + " extra=\(wait) calls=\(sum(\.attempted)) skipped=\(sum(\.skipped)) discarded=\(sum(\.discarded))"
          + " call=\(call) cpu=\(cpu) peak=\(peak)")
}

@Test func nativeCohereDraftBenchmark() throws {
    let env = ProcessInfo.processInfo.environment
    guard let path = env["ZIRMETO_DRAFT_FIXTURES"] else { return }
    try WhistleEnvironment.validateLive()
    let base = URL(fileURLWithPath: path, isDirectory: true)
    let corpus = try JSONDecoder().decode(DraftCorpus.self, from: Data(contentsOf: base.appendingPathComponent("cases.json")))
    let slowdown = try #require(Double(env["ZIRMETO_DRAFT_SLOWDOWN"] ?? "1"))
    let runtime = try #require(env["ZIRMETO_DRAFT_RUNTIME"])
    let model = try #require(env["ZIRMETO_DRAFT_MODEL"])
    let vad = try #require(env["ZIRMETO_DRAFT_VAD"])
    let assets = try CohereAssets.standalone(runtime: URL(fileURLWithPath: runtime), model: URL(fileURLWithPath: model))
    let detector = try VADAssets.pinned(directory: URL(fileURLWithPath: vad))
    let backend = try DraftBackend(assets: assets, metal: env["ZIRMETO_DRAFT_CPU"] != "1")
    var warm = false
    let groups = [("single", corpus.single), ("overlap", corpus.overlap), ("challenge", corpus.challenge)]
    for (name, fixtures) in groups where !fixtures.isEmpty {
        var results: [DraftReplay.Policy: [DraftReplay.Metrics]] = [:]
        for fixture in fixtures {
            let tracks = try zip(fixture.names, fixture.offsets).map { file, offset in
                try readPCM(base.appendingPathComponent(file + ".f32"), offset: offset)
            }
            let detectors = try tracks.map { _ in try SpeechDetector(assets: detector) }
            let ticks = try DraftReplay.trace(tracks, probability: { try detectors[$0].probability($1) })
            let first = try #require(ticks.lazy.flatMap(\.ready).first)
            if !warm { _ = try backend.decode(first, in: tracks); warm = true }
            var baseline: [DraftReplay.Closed] = []
            for policy in DraftReplay.Policy.allCases {
                let run = try DraftReplay.run(ticks, policy: policy, slowdown: slowdown) {
                    try backend.decode($0, in: tracks)
                }
                if policy == .closed { baseline = run.closed }
                // Every timed token, transcript, speaker track and sample range must match.
                // Never log a transcript or use a draft in the comparison itself.
                let identical = run.closed == baseline
                try #require(identical)
                results[policy, default: []].append(run)
            }
        }
        for policy in DraftReplay.Policy.allCases {
            try report(group: name, policy: policy, runs: results[policy] ?? [])
        }
    }
}
