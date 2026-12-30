// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Testing
@testable import ZirmetoTranscription
import ZirmetoLibrary
import ZirmetoRecording
import ZirmetoWhistle

struct LiveTranscriptionTests {
    private static let gib: UInt64 = 1024 * 1024 * 1024
    private static let mib: UInt64 = 1024 * 1024

    // MARK: - LiveTranscriptionGate

    @Test func gateDefersOnSmallHostAndInitialBaselineSample() {
        var gate = LiveTranscriptionGate()

        // 2-core host never allows live transcription.
        #expect(gate.evaluate(.init(thermal: .nominal, processorCount: 2, freeCPUs: 2.0, availableMemoryBytes: 8 * Self.gib)) == .pause)
        // Baseline sample (freeCPUs == nil) defers until a real CPU delta is observed.
        #expect(gate.evaluate(.init(thermal: .nominal, processorCount: 8, freeCPUs: nil, availableMemoryBytes: 8 * Self.gib)) == .pause)
        // Low memory (< 1.5 GiB) defers start.
        #expect(gate.evaluate(.init(thermal: .nominal, processorCount: 8, freeCPUs: 6.0, availableMemoryBytes: 1200 * Self.mib)) == .pause)
        // Thermal serious defers start.
        #expect(gate.evaluate(.init(thermal: .serious, processorCount: 8, freeCPUs: 6.0, availableMemoryBytes: 8 * Self.gib)) == .pause)
        // Roomy sample allows initial start.
        #expect(gate.evaluate(.init(thermal: .fair, processorCount: 8, freeCPUs: 3.5, availableMemoryBytes: 2 * Self.gib)) == .allow)
    }

    @Test func gateAppliesCPUBusyAndResumeHysteresis() {
        var gate = LiveTranscriptionGate()
        // Start at ASR-only headroom so CPU busy hysteresis pauses live ASR after 2 busy samples.
        let roomy = SystemResourceSample(thermal: .nominal, processorCount: 8, freeCPUs: 3.1, availableMemoryBytes: 1800 * Self.mib)
        let busy = SystemResourceSample(thermal: .nominal, processorCount: 8, freeCPUs: 1.2, availableMemoryBytes: 1800 * Self.mib)

        #expect(gate.evaluate(roomy) == .allow)

        // Single busy sample does not pause (hysteresis = 2).
        #expect(gate.evaluate(busy) == .allow)
        // Recovering resets busy streak.
        #expect(gate.evaluate(roomy) == .allow)
        // Two consecutive busy samples pause.
        #expect(gate.evaluate(busy) == .allow)
        #expect(gate.evaluate(busy) == .pause)

        // Single roomy sample does not resume (roomySamplesToResume = 2).
        #expect(gate.evaluate(roomy) == .pause)
        // Second consecutive roomy sample resumes.
        #expect(gate.evaluate(roomy) == .allow)
    }

    @Test func gatePausesImmediatelyOnThermalOrLowMemory() {
        var gate = LiveTranscriptionGate()
        let roomy = SystemResourceSample(thermal: .nominal, processorCount: 8, freeCPUs: 5.0, availableMemoryBytes: 4 * Self.gib)
        #expect(gate.evaluate(roomy) == .allow)

        // Thermal serious pauses immediately on a single sample.
        #expect(gate.evaluate(.init(thermal: .serious, processorCount: 8, freeCPUs: 5.0, availableMemoryBytes: 4 * Self.gib)) == .pause)
        // Resume requires two roomy samples.
        #expect(gate.evaluate(roomy) == .pause)
        #expect(gate.evaluate(roomy) == .allow)

        // Memory below 768 MiB pauses immediately on a single sample.
        #expect(gate.evaluate(.init(thermal: .nominal, processorCount: 8, freeCPUs: 5.0, availableMemoryBytes: 512 * Self.mib)) == .pause)
        // Still paused between 768 MiB and 1.5 GiB.
        #expect(gate.evaluate(.init(thermal: .nominal, processorCount: 8, freeCPUs: 5.0, availableMemoryBytes: 1024 * Self.mib)) == .pause)
        #expect(gate.evaluate(.init(thermal: .nominal, processorCount: 8, freeCPUs: 5.0, availableMemoryBytes: 1024 * Self.mib)) == .pause)
        // Resumes after two samples >= 1.5 GiB.
        #expect(gate.evaluate(roomy) == .pause)
        #expect(gate.evaluate(roomy) == .allow)
    }

    @Test func freeCPUsExcludesRecognitionChildUsage() {
        // 8-core host at 75% busy (6.0 CPUs busy), child using 4.5 CPUs -> other busy = 1.5 -> 6.5 free.
        let free = LiveTranscriptionGate.computeFreeCPUs(processorCount: 8, hostBusyFraction: 0.75, childCPUs: 4.5)
        #expect(abs(free - 6.5) < 0.001)

        // Child accounting can never push freeCPUs above processorCount.
        let capped = LiveTranscriptionGate.computeFreeCPUs(processorCount: 8, hostBusyFraction: 0.25, childCPUs: 4.0)
        #expect(abs(capped - 8.0) < 0.001)

        // Saturated by other processes (child = 0) -> 0 free CPUs.
        let saturated = LiveTranscriptionGate.computeFreeCPUs(processorCount: 4, hostBusyFraction: 1.0, childCPUs: 0.0)
        #expect(abs(saturated - 0.0) < 0.001)
    }

    @Test func systemResourceProbeProducesValidSamples() {
        let probe = LiveSystemResourceProbe()
        let first = probe.sample(childPID: nil)
        #expect(first.processorCount >= 1)
        #expect(first.freeCPUs == nil)

        // Second probe yields either nil (if ticks did not advance within the microsecond)
        // or a finite value bounded within [0, processorCount].
        let second = probe.sample(childPID: getpid())
        #expect(second.processorCount >= 1)
        if let free = second.freeCPUs {
            #expect(free >= 0.0 && free <= Double(second.processorCount))
        }
    }

    // MARK: - LiveTranscriptStore

    @Test func storeOrdersBySessionTimeDeduplicatesAndCapsRecordings() {
        let store = LiveTranscriptStore(maxRecordings: 4)
        let rec = "/tmp/rec-a"

        // Out-of-order arrivals across two tracks.
        #expect(store.append(.init(key: "k2", trackId: "remote", startMs: 12_000, endMs: 15_000, text: "Second line"), for: rec))
        #expect(store.append(.init(key: "k1", trackId: "mic", startMs: 3_000, endMs: 7_000, text: "  First line  "), for: rec))
        #expect(store.append(.init(key: "k3", trackId: "mic", startMs: 8_000, endMs: 11_000, text: "Middle line"), for: rec))

        // Duplicate (trackId, key) is ignored.
        #expect(!store.append(.init(key: "k1", trackId: "mic", startMs: 3_000, endMs: 7_000, text: "First line"), for: rec))
        // Blank text is ignored.
        #expect(!store.append(.init(key: "k4", trackId: "mic", startMs: 16_000, endMs: 18_000, text: "   \n "), for: rec))

        let snap = store.snapshot(for: rec)
        #expect(snap.map(\.text) == ["First line", "Middle line", "Second line"])
        #expect(snap.map(\.startMs) == [3_000, 8_000, 12_000])

        // Adding 4 more recordings evicts the oldest-touched one (`rec-a`).
        for idx in 1...4 {
            store.append(.init(key: "s", trackId: "mic", startMs: 1000, endMs: 2000, text: "Rec \(idx)"), for: "/tmp/rec-\(idx)")
        }
        #expect(store.recordingCount == 4)
        #expect(store.snapshot(for: rec).isEmpty)
        #expect(store.snapshot(for: "/tmp/rec-4").count == 1)

        // Clear removes only the requested recording.
        store.clear(folderPath: "/tmp/rec-4")
        #expect(store.snapshot(for: "/tmp/rec-4").isEmpty)
        #expect(store.snapshot(for: "/tmp/rec-3").count == 1)
    }

    @Test func storeBoundedSnapshotReturnsNewest300OnTenThousandSegments() {
        let store = LiveTranscriptStore()
        let rec = "/tmp/long-meeting"
        let total = 10_000
        for i in 0..<total {
            let startMs = Int64(i * 4_000)
            store.append(
                .init(key: "k\(i)", trackId: i % 2 == 0 ? "mic" : "remote", startMs: startMs, endMs: startMs + 3_000, text: "Line \(i)"),
                for: rec
            )
        }
        #expect(store.count(for: rec) == total)
        let snap = store.snapshot(for: rec, limit: 300)
        #expect(snap.count == 300)
        #expect(snap.first?.text == "Line 9700")
        #expect(snap.last?.text == "Line 9999")

        // D130 (D-1694): full-page lazy transcript reads all segments without a 300-row cap.
        let all = store.allSegments(for: rec)
        #expect(all.count == total)
        #expect(all.first?.text == "Line 0")
        #expect(all.last?.text == "Line 9999")
    }

    // MARK: - SessionFollower pause/resume, live segment emission, and Stop-to-final reuse/fallback

    private final class SimpleDetector: SpeechProbabilityProvider {
        private var hpf = SileroInputHighPass()
        func reset() { hpf = SileroInputHighPass() }
        func probability(_ frame: [Float]) throws -> Float {
            let filtered = hpf.process(frame)
            var sumSq: Float = 0
            for s in filtered { sumSq += s * s }
            let rms = (sumSq / Float(filtered.count)).squareRoot()
            return rms >= 0.05 ? 0.92 : 0.02
        }
    }

    private static func pcm16Chunk(sampleRate: Int, seconds: Double, frequencyHz: Double?) -> Data {
        let frames = Int((seconds * Double(sampleRate)).rounded())
        var data = Data(count: frames * 2)
        data.withUnsafeMutableBytes { raw in
            let samples = raw.bindMemory(to: Int16.self)
            for f in 0..<frames {
                if let freq = frequencyHz {
                    let s = sin(2.0 * .pi * freq * Double(f) / Double(sampleRate)) * 0.35
                    samples[f] = Int16(max(-32767, min(32767, Int((s * 32767.0).rounded()))))
                } else {
                    samples[f] = 0
                }
            }
        }
        return data
    }

    private static func pureRecognize(tag: String) -> @Sendable ([Float]) -> WhistleTranscript {
        return { samples in
            let hash = SegmentRecognitionCache.pcmF32Sha256(samples) ?? "invalid"
            let token = "\(tag)_\(hash.prefix(8))"
            let dur = Double(samples.count) / 16000.0
            return WhistleTranscript(
                text: "\(token) hello",
                language: "en",
                words: [
                    .init(word: token, start: 0.05, end: min(0.3, dur * 0.4), probability: 0.99),
                    .init(word: "hello", start: min(0.35, dur * 0.5), end: min(dur, max(0.4, dur * 0.85)), probability: 0.99)
                ]
            )
        }
    }

    private final class SegmentCollector: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [LiveTranscriptSegment] = []
        func append(_ segment: LiveTranscriptSegment) {
            lock.lock()
            items.append(segment)
            lock.unlock()
        }
        var snapshot: [LiveTranscriptSegment] {
            lock.lock()
            defer { lock.unlock() }
            return items
        }
    }

    private static func speechSession(in root: URL, mic: [Double], system: [Double] = []) throws -> RecordingSession {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let session = try RecordingSession(parent: root, title: "Live gaps", source: "macos")
        for (id, kind, tones) in [("mic", "microphone", mic), ("sys", "system", system)] where !tones.isEmpty {
            try session.addTrack(id: id, label: id, kind: kind, sampleRate: 16000, channels: 1)
            var audio = pcm16Chunk(sampleRate: 16000, seconds: 0.4, frequencyHz: nil)
            for tone in tones {
                audio += pcm16Chunk(sampleRate: 16000, seconds: 1, frequencyHz: tone)
                audio += pcm16Chunk(sampleRate: 16000, seconds: 1, frequencyHz: nil)
            }
            // Write successive one-second PCM16 chunks within the capture sink's per-append limit.
            let bytesPerSecond = 16_000 * MemoryLayout<Int16>.stride
            for start in stride(from: 0, to: audio.count, by: bytesPerSecond) {
                let end = min(start + bytesPerSecond, audio.count)
                try session.appendNative(
                    id: id, pcm: audio.subdata(in: start..<end),
                    offsetMs: Double(start) * 1000 / Double(bytesPerSecond)
                )
            }
        }
        return session
    }

    private static func drainBounded(_ follower: SessionFollower) throws {
        for _ in 0..<32 {
            if try !follower.step() { return }
        }
        Issue.record("Live follower did not reach the committed frontier in 32 steps")
    }

    @Test func backlogMeasuresSafeFramesAndRecoversOneRungAtATime() throws {
        var now = 0.0
        let progress = LiveSpeechBacklog(clock: { now })
        func observe(_ frames: Int, resource: LiveSheddingLevel = .full) -> LiveSheddingLevel {
            progress.observe([.init(committedFrames: frames + 48, readableFrames: frames,
                                    consumedFrames: 0, sampleRate: 48_000, state: .catchingUp)])
            return progress.snapshot(resource: resource).level
        }
        #expect(observe(36_000) == .noVoiceMatch)
        #expect(observe(31_000) == .noVoiceMatch)
        #expect(observe(96_000) == .asrOnly)
        #expect(observe(42_000) == .asrOnly)
        #expect(observe(0) == .noVoiceMatch)
        #expect(observe(0) == .full)
        #expect(observe(0, resource: .paused) == .paused)
        #expect(observe(0, resource: .asrOnly) == .asrOnly)
        #expect(observe(0, resource: .noVoiceMatch) == .noVoiceMatch)
        progress.pending(count: 2, since: now)
        now += 0.875
        progress.decode(samples: 16_000) { now += 0.625 }
        #expect(progress.snapshot(resource: .full).worstClosedWait == 0.875)
        #expect(observe(0) == .asrOnly)
        progress.pending(count: 0, since: nil)
        #expect(observe(0) == .noVoiceMatch)
        #expect(observe(0) == .full)
        #expect(observe(24_000) == .noVoiceMatch)
        // A single outlier drops out of the eight-call window.
        for _ in 0..<8 { progress.decode(samples: 16_000) { now += 0.125 } }
        #expect(progress.snapshot(resource: .full).recentDecodeSecondsPerAudioSecond == 0.125)
        #expect(observe(0) == .full)
    }

    @Test func anExpensiveShortAnswerOnlySlowsSpeakerWorkWhileThereIsALag() {
        var now = 0.0
        let backlog = LiveSpeechBacklog(clock: { now })
        backlog.decode(samples: 8_000) { now += 0.5 }
        func observe(_ frames: Int) -> LiveSheddingLevel {
            backlog.observe([.init(committedFrames: frames, readableFrames: frames,
                                  consumedFrames: 0, sampleRate: 16_000, state: .catchingUp)])
            return backlog.snapshot(resource: .full).level
        }
        #expect(observe(0) == .full)
        #expect(observe(16_000) == .asrOnly)
        #expect(observe(0) == .noVoiceMatch)
        #expect(observe(0) == .full)
        #expect(backlog.snapshot(resource: .full).recentDecodeSecondsPerAudioSecond == 1)
        now += 6
        #expect(observe(16_000) == .noVoiceMatch)
    }

    @Test func followerSeparatesSilenceStallLookaheadAndIntentionalPause() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let session = try RecordingSession(parent: root, title: "Test", source: "macos")
        try session.addTrack(id: "mic", label: "Mic", kind: "microphone", sampleRate: 48_000, channels: 1)
        let silence = Self.pcm16Chunk(sampleRate: 48_000, seconds: 1, frequencyHz: nil)
        try session.appendNative(id: "mic", pcm: silence, offsetMs: 0)
        var now = 50.0
        let follower = try SessionFollower(
            directory: session.directory, modelIdentity: WhistleAssets.modelIdentity,
            maxBlockFrames: 48_000, clock: { now }, makeDetector: { SimpleDetector() },
            recognize: { _ in Issue.record("silence is not a recognition request"); throw CancellationError() }
        )
        #expect(try follower.step())
        let track = try #require(follower.speechDiagnostics.tracks.first)
        #expect(track.committedFrames == 48_000)
        #expect(track.readableFrames == 47_952)
        #expect(track.consumedFrames == 47_952)
        #expect(track.lookaheadFrames == 48)
        #expect(track.state == .quiet)
        #expect(follower.speechDiagnostics.maximumLag == 0)
        follower.setSheddingLevel(.paused)
        now += 90
        #expect(try !follower.step())
        #expect(follower.speechDiagnostics.tracks.first?.state == .paused)
        follower.setSheddingLevel(.full)
        #expect(try !follower.step())
        #expect(follower.speechDiagnostics.tracks.first?.state == .quiet)
        now += 2
        #expect(try !follower.step())
        #expect(follower.speechDiagnostics.tracks.first?.state == .stalled)
        #expect(follower.speechDiagnostics.level == .full)

        // An unavailable file must not keep throttling every other track
        // with the last observed (and now unreadable) backlog.
        for index in 1...4 {
            try session.appendNative(id: "mic", pcm: silence, offsetMs: Double(index * 1_000))
        }
        #expect(try follower.step())
        #expect(follower.speechDiagnostics.maximumLag == 3)
        let files = try FileManager.default.contentsOfDirectory(at: session.directory, includingPropertiesForKeys: nil)
        let file = try #require(files.first { $0.pathExtension == "wav" })
        let temporary = root.appendingPathComponent("held.wav")
        try FileManager.default.moveItem(at: file, to: temporary)
        #expect(try !follower.step())
        #expect(follower.speechDiagnostics.maximumLag == 0)
        #expect(follower.speechDiagnostics.tracks.first?.state == .stalled)
        #expect(try !follower.step())
        #expect(follower.speechDiagnostics.level == .full)
        try FileManager.default.moveItem(at: temporary, to: file)
        while try follower.step() {}
        #expect(follower.speechDiagnostics.tracks.first?.consumedFrames == 5 * 48_000 - 48)
    }

    @Test func decoderInFlightIncludesWaitWithoutChargingPausedTime() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try Self.speechSession(in: root, mic: [440])
        var now = 0.0
        weak var active: SessionFollower?
        let follower = try SessionFollower(
            directory: session.directory, modelIdentity: WhistleAssets.modelIdentity,
            maxBlockFrames: 40_000, clock: { now }, makeDetector: { SimpleDetector() },
            recognize: { samples in
                now += 3
                let during = try #require(active?.speechDiagnostics)
                #expect(during.pendingCount == 1)
                #expect(during.oldestPendingAge == 3)
                #expect(during.currentDecodeAge == 3)
                #expect(during.level == .asrOnly)
                active?.pause()
                now += 120
                #expect(active?.speechDiagnostics.oldestPendingAge == 3)
                return Self.pureRecognize(tag: "test")(samples)
            }
        )
        active = follower
        #expect(try follower.step())
        #expect(follower.speechDiagnostics.currentDecodeAge == nil)
        #expect(follower.speechDiagnostics.level == .paused)
        #expect(follower.speechDiagnostics.pendingCount == 1)
        follower.resume()
        #expect(try follower.step())
        #expect(follower.stats.cacheHits == 1)
        #expect(follower.speechDiagnostics.pendingCount == 0)
        #expect(follower.speechDiagnostics.recentDecodeSecondsPerAudioSecond > 1)
        #expect(follower.speechDiagnostics.level == .asrOnly)
        now += 6
        #expect(try !follower.step())
        #expect(follower.speechDiagnostics.level == .noVoiceMatch)
        #expect(try !follower.step())
        #expect(follower.speechDiagnostics.level == .full)
    }

    @Test func pauseDuringUncachedRecognitionDeliversOnceWithoutDecodingAgain() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try Self.speechSession(in: root, mic: [440, 660])
        let collector = SegmentCollector()
        var calls = 0
        var attempted: [[Float]] = []
        weak var ref: SessionFollower?
        let follower = try SessionFollower(
            directory: session.directory, modelIdentity: WhistleAssets.modelIdentity,
            maxBlockFrames: 40_000, makeDetector: { SimpleDetector() },
            recognize: { samples in
                calls += 1
                attempted.append(samples)
                var transcript = Self.pureRecognize(tag: "live")(samples)
                transcript.skipRecognitionCache = true
                ref?.pause()
                return transcript
            },
            onSegment: { collector.append($0) }
        )
        ref = follower
        try Self.drainBounded(follower)
        #expect(follower.isPaused && collector.snapshot.isEmpty)
        follower.resume()
        try Self.drainBounded(follower)
        #expect(follower.isPaused && collector.snapshot.count == 1)
        follower.resume()
        try Self.drainBounded(follower)
        #expect(!follower.isPaused)
        #expect(calls == 2)
        #expect(collector.snapshot.count == 2)
        #expect(Set(collector.snapshot.map(\.key)).count == 2)
        #expect(follower.stats.cacheHits == 0)
        let cache = SegmentRecognitionCache.Store.load(directory: session.directory, modelIdentity: WhistleAssets.modelIdentity)
        for samples in attempted {
            #expect(cache.lookup(samples: samples) == nil)
        }
    }

    @Test func transientRecognitionErrorYieldsToPressureThenEmitsOnce() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try Self.speechSession(in: root, mic: [440])
        let collector = SegmentCollector()
        var calls = 0
        let follower = try SessionFollower(
            directory: session.directory, modelIdentity: WhistleAssets.modelIdentity,
            maxBlockFrames: 40_000, makeDetector: { SimpleDetector() },
            recognize: { samples in
                calls += 1
                if calls == 1 { throw TranscriptionFailure.runtime("transient") }
                return Self.pureRecognize(tag: "live")(samples)
            },
            onSegment: { collector.append($0) }
        )
        #expect(try follower.step())
        #expect(calls == 1)
        #expect(follower.nextPollDelay(didWork: true, interval: 0.1) == 0.1)
        #expect(collector.snapshot.isEmpty)
        follower.setSheddingLevel(.paused)
        #expect(try follower.step() == false)
        #expect(calls == 1)
        follower.resume()
        try Self.drainBounded(follower)
        #expect(calls == 2)
        #expect(collector.snapshot.count == 1)
        #expect(follower.stats.segmentsRecognized == 1)
    }

    @Test func permanentLiveGapLeavesAMissAndBothTracksProgress() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try Self.speechSession(in: root, mic: [440, 660], system: [880])
        let collector = SegmentCollector()
        var first: [Float] = []
        var attempts = 0
        let follower = try SessionFollower(
            directory: session.directory, modelIdentity: WhistleAssets.modelIdentity,
            maxBlockFrames: 40_000, makeDetector: { SimpleDetector() },
            recognize: { samples in
                if first.isEmpty { first = samples }
                if first == samples {
                    attempts += 1
                    throw TranscriptionFailure.runtime("one bad span")
                }
                return Self.pureRecognize(tag: "live")(samples)
            },
            onSegment: { collector.append($0) }
        )
        try Self.drainBounded(follower)
        #expect(attempts == 2)
        #expect(collector.snapshot.map(\.trackId).sorted() == ["mic", "sys"])
        #expect(Set(collector.snapshot.map(\.key)).count == 2)
        let cache = SegmentRecognitionCache.Store.load(directory: session.directory, modelIdentity: WhistleAssets.modelIdentity)
        #expect(cache.lookup(samples: first) == nil)
        follower.cancel()
        #expect(try follower.step() == false)
        let prefixes = follower.takeVerifiedPrefixes()
        #expect(prefixes.count == 2)
        #expect(prefixes.values.flatMap(\.segments).count == 3)
    }

    @Test func cancellationDuringRecognitionCannotAppendAnEntryAfterStop() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try Self.speechSession(in: root, mic: [440, 660])
        let collector = SegmentCollector()
        var calls = 0
        weak var ref: SessionFollower?
        let follower = try SessionFollower(
            directory: session.directory, modelIdentity: WhistleAssets.modelIdentity,
            maxBlockFrames: 40_000, makeDetector: { SimpleDetector() },
            recognize: { samples in
                calls += 1
                if calls == 2 { ref?.cancel() }
                return Self.pureRecognize(tag: "live")(samples)
            },
            onSegment: { collector.append($0) }
        )
        ref = follower
        try Self.drainBounded(follower)
        #expect(calls == 2)
        #expect(collector.snapshot.count == 1)
        let saved = SegmentRecognitionCache.Store.load(directory: session.directory, modelIdentity: WhistleAssets.modelIdentity)
        #expect(saved.count == 1)
        let log = session.directory.appendingPathComponent(SegmentRecognitionCache.journalFilename)
        #expect(!FileManager.default.fileExists(atPath: log.path))
    }

    @Test func aHandoffKeepsOnlyACompleteCallAndNeverSendsALateLine() throws {
        enum ResultAtStop: CaseIterable { case complete, invalid, preview, failed, discarded, cancelledFirst }
        for result in ResultAtStop.allCases {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let session = try Self.speechSession(in: root, mic: [440, 660])
            let collector = SegmentCollector()
            weak var control: SessionFollower?
            var inputs: [[Float]] = []
            let follower = try SessionFollower(
                directory: session.directory, modelIdentity: WhistleAssets.modelIdentity,
                maxBlockFrames: 40_000, makeDetector: { SimpleDetector() },
                recognize: { samples in
                    inputs.append(samples)
                    if result == .cancelledFirst { control?.cancel() }
                    control?.stopForHandoff()
                    if result == .discarded { control?.cancel() }
                    if result == .failed { throw TranscriptionFailure.runtime("recognition failed") }
                    if result == .invalid {
                        return WhistleTranscript(
                            text: "bad", language: "en",
                            words: [.init(word: "bad", start: .nan, end: 0.2, probability: 1)]
                        )
                    }
                    var transcript = Self.pureRecognize(tag: "live")(samples)
                    if result == .preview { transcript.skipRecognitionCache = true }
                    return transcript
                },
                onSegment: { collector.append($0) }
            )
            control = follower
            try Self.drainBounded(follower)
            #expect(follower.isCancelled)
            #expect(collector.snapshot.isEmpty)
            #expect(inputs.count == 1)
            let pcm = try #require(inputs.first)
            let cache = SegmentRecognitionCache.Store.load(
                directory: session.directory, modelIdentity: WhistleAssets.modelIdentity
            )
            #expect(cache.count == (result == .complete ? 1 : 0))
            #expect((cache.lookup(samples: pcm) != nil) == (result == .complete))
            #expect(cache.lookup(samples: Array(pcm.dropLast())) == nil)
            let other = SegmentRecognitionCache.Store.load(directory: session.directory, modelIdentity: "different")
            #expect(other.lookup(samples: pcm) == nil)
        }
    }

    @Test func failingLiveRecognizerStopsAfterThreeDistinctSpansAndHandsOff() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try Self.speechSession(in: root, mic: [440, 550, 660, 770, 880])
        var attempts: [String: Int] = [:]
        let follower = try SessionFollower(
            directory: session.directory, modelIdentity: WhistleAssets.modelIdentity,
            maxBlockFrames: 40_000, makeDetector: { SimpleDetector() },
            recognize: { samples in
                let key = SegmentRecognitionCache.pcmF32Sha256(samples) ?? "invalid"
                attempts[key, default: 0] += 1
                throw TranscriptionFailure.runtime("engine unavailable")
            }
        )
        try Self.drainBounded(follower)
        let blocks = follower.stats.blocksDecoded
        follower.resume()
        for _ in 0..<4 { #expect(try follower.step() == false) }
        #expect(attempts.values.sorted() == [2, 2, 2])
        #expect(follower.stats.blocksDecoded == blocks)
        #expect(follower.stats.segmentsRecognized == 0)
        #expect(!FileManager.default.fileExists(atPath: session.directory.appendingPathComponent(SegmentRecognitionCache.filename).path))
        follower.cancel()
        #expect(follower.takeVerifiedPrefixes().values.flatMap(\.segments).count >= 3)
    }

    @Test func anUnavailableEngineBacksOffAndCanRecoverWithoutLosingEarlierSpans() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try Self.speechSession(in: root, mic: (1...10).map { Double($0) * 110 })
        let collector = SegmentCollector()
        var now = 0.0, available = false
        var calls: [String: Int] = [:]
        let follower = try SessionFollower(
            directory: session.directory, modelIdentity: WhistleAssets.modelIdentity,
            maxBlockFrames: 40_000, clock: { now }, makeDetector: { SimpleDetector() },
            recognize: { samples in
                let key = SegmentRecognitionCache.pcmF32Sha256(samples) ?? "invalid"
                calls[key, default: 0] += 1
                guard available else { throw TranscriptionFailure.runtime("temporarily unavailable") }
                return Self.pureRecognize(tag: "live")(samples)
            }, onSegment: { collector.append($0) }
        )
        try Self.drainBounded(follower)
        let delays: [TimeInterval] = [5, 10, 20, 40, 60, 60]
        for (index, delay) in delays.enumerated() {
            #expect(calls.values.sorted() == Array(repeating: 2, count: 3 + index))
            #expect(follower.nextPollDelay(didWork: true, interval: 0.1) == delay)
            #expect(follower.speechDiagnostics.level == .asrOnly)
            #expect(follower.speechDiagnostics.tracks.first?.state == .suspended)
            now += delay - 1
            #expect(try !follower.step())
            now += 1
            available = index == delays.count - 1
            try Self.drainBounded(follower)
        }
        #expect(calls.values.sorted() == [1, 1] + Array(repeating: 2, count: 8))
        #expect(follower.speechDiagnostics.tracks.first?.state != .suspended)
        #expect(follower.nextPollDelay(didWork: true, interval: 0.1) == 0)
        #expect(collector.snapshot.count == 2)
        follower.cancel()
        let prefixes = follower.takeVerifiedPrefixes()
        #expect(prefixes.values.flatMap(\.segments).count == 10)
    }

    @Test func onlyAnActualPauseCanEndAnEngineBackoffEarly() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try Self.speechSession(in: root, mic: [440, 550, 660, 770])
        var calls = 0
        let follower = try SessionFollower(
            directory: session.directory, modelIdentity: WhistleAssets.modelIdentity,
            maxBlockFrames: 40_000, clock: { 0 }, makeDetector: { SimpleDetector() },
            recognize: { samples in
                calls += 1
                if calls <= 6 { throw TranscriptionFailure.runtime("unavailable") }
                return Self.pureRecognize(tag: "live")(samples)
            }
        )
        try Self.drainBounded(follower)
        follower.resume()
        follower.setSheddingLevel(.full)
        #expect(try !follower.step())
        #expect(calls == 6)
        follower.setSheddingLevel(.paused)
        #expect(try !follower.step())
        follower.setSheddingLevel(.noVoiceMatch)
        try Self.drainBounded(follower)
        #expect(calls == 7)
        #expect(follower.stats.segmentsRecognized == 1)
    }

    @Test func stopDuringRecognitionSuppressesDeliveryAndRetainsClosedSpeech() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try Self.speechSession(in: root, mic: [440, 660])
        let collector = SegmentCollector()
        weak var control: SessionFollower?
        var calls = 0
        let follower = try SessionFollower(
            directory: session.directory, modelIdentity: WhistleAssets.modelIdentity,
            maxBlockFrames: 40_000, makeDetector: { SimpleDetector() },
            recognize: { samples in
                calls += 1
                control?.cancel()
                return Self.pureRecognize(tag: "late")(samples)
            },
            onSegment: { collector.append($0) }
        )
        control = follower
        #expect(try follower.step())
        #expect(try follower.step() == false)
        #expect(calls == 1)
        #expect(collector.snapshot.isEmpty)
        #expect(follower.takeVerifiedPrefixes().values.flatMap(\.segments).count == 1)
    }

    @Test func followerPauseStopsWorkUntilResumeAndStopReusesSegmentsWithFallbackOnModelChange() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ZirmetoLiveTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let liveParent = root.appendingPathComponent("live", isDirectory: true)
        let batchParent = root.appendingPathComponent("batch", isDirectory: true)
        try FileManager.default.createDirectory(at: liveParent, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: batchParent, withIntermediateDirectories: true)

        let sessionLive = try RecordingSession(parent: liveParent, title: "Live test", source: "macos")
        let sessionBatch = try RecordingSession(parent: batchParent, title: "Live test", source: "macos")
        try sessionLive.addTrack(id: "mic", label: "Me", kind: "microphone", sampleRate: 16000, channels: 1)
        try sessionBatch.addTrack(id: "mic", label: "Me", kind: "microphone", sampleRate: 16000, channels: 1)

        let dirLive = sessionLive.directory
        let dirBatch = sessionBatch.directory

        let seg1Audio = Self.pcm16Chunk(sampleRate: 16000, seconds: 0.4, frequencyHz: nil)
            + Self.pcm16Chunk(sampleRate: 16000, seconds: 1.0, frequencyHz: 440)
            + Self.pcm16Chunk(sampleRate: 16000, seconds: 1.0, frequencyHz: nil)
        let seg2Audio = Self.pcm16Chunk(sampleRate: 16000, seconds: 1.0, frequencyHz: 660)
            + Self.pcm16Chunk(sampleRate: 16000, seconds: 1.0, frequencyHz: nil)

        try sessionLive.appendNative(id: "mic", pcm: seg1Audio, offsetMs: 500)
        try sessionBatch.appendNative(id: "mic", pcm: seg1Audio, offsetMs: 500)

        let collector = SegmentCollector()
        let recognizeWhistle = Self.pureRecognize(tag: "whistle")

        let follower = try SessionFollower(
            directory: dirLive,
            modelIdentity: WhistleAssets.modelIdentity,
            makeDetector: { SimpleDetector() },
            recognize: recognizeWhistle,
            onSegment: { seg in collector.append(seg) }
        )

        // Drain segment 1 while running.
        while try follower.step() {}
        let collected = collector.snapshot
        #expect(follower.stats.segmentsRecognized == 1)
        #expect(collected.count == 1)
        #expect(collected[0].trackId == "mic")
        #expect(collected[0].startMs >= 0 && collected[0].endMs > collected[0].startMs)
        #expect(collected[0].text.contains("whistle_"))

        // Pause follower: appending segment 2 must NOT be decoded or recognized while paused.
        follower.pause()
        #expect(follower.isPaused)
        try sessionLive.appendNative(id: "mic", pcm: seg2Audio, offsetMs: 2900)
        try sessionBatch.appendNative(id: "mic", pcm: seg2Audio, offsetMs: 2900)
        #expect(try follower.step() == false)
        #expect(follower.stats.segmentsRecognized == 1)

        // Stop while paused -> hand off partial prefix (seg 1 cached, seg 2 unfollowed).
        try sessionLive.finish()
        try sessionBatch.finish()
        try MeetingMetadataWriter(directory: dirLive, id: sessionLive.manifest.id).createIfNeeded()
        try MeetingMetadataWriter(directory: dirBatch, id: sessionBatch.manifest.id).createIfNeeded()
        follower.cancel()
        let prefixes = follower.takeVerifiedPrefixes()
        #expect(!prefixes.isEmpty)

        // Copy batch directory (preserving its `Recording-<uuid>` folder name) before transcribing it
        // so we have a clean unsettled directory for cache-hit and model-change fallback checks.
        let restartParent = root.appendingPathComponent("restart", isDirectory: true)
        try FileManager.default.createDirectory(at: restartParent, withIntermediateDirectories: true)
        let dirRestart = restartParent.appendingPathComponent(dirBatch.lastPathComponent, isDirectory: true)
        try FileManager.default.copyItem(at: dirBatch, to: dirRestart)

        // Finalize live (with warm prefixes + cache) and batch (cold) with Whistle -> exact match!
        try MeetingTranscriber.run(
            directory: dirLive,
            detector: SimpleDetector(),
            model: "whistle",
            modelIdentity: WhistleAssets.modelIdentity,
            initialETA: 0.15,
            initialLanguage: "en",
            me: "Me",
            others: "Others",
            precomputedPrefixes: prefixes,
            recognize: recognizeWhistle
        )
        try MeetingTranscriber.run(
            directory: dirBatch,
            detector: SimpleDetector(),
            model: "whistle",
            modelIdentity: WhistleAssets.modelIdentity,
            initialETA: 0.15,
            initialLanguage: "en",
            me: "Me",
            others: "Others",
            recognize: recognizeWhistle
        )

        let liveTranscript = try Data(contentsOf: dirLive.appendingPathComponent("transcript.json"))
        let batchTranscript = try Data(contentsOf: dirBatch.appendingPathComponent("transcript.json"))
        #expect(liveTranscript == batchTranscript)

        // Restarted follower on a directory that already has `.recognition-cache.json` emits cached segments too.
        let primer = try SessionFollower(
            directory: dirRestart,
            modelIdentity: WhistleAssets.modelIdentity,
            makeDetector: { SimpleDetector() },
            recognize: recognizeWhistle
        )
        while try primer.step() {}
        primer.cancel()

        let cachedCollector = SegmentCollector()
        let restarted = try SessionFollower(
            directory: dirRestart,
            modelIdentity: WhistleAssets.modelIdentity,
            makeDetector: { SimpleDetector() },
            recognize: recognizeWhistle,
            onSegment: { seg in cachedCollector.append(seg) }
        )
        while try restarted.step() {}
        #expect(restarted.stats.cacheHits >= 1)
        #expect(!cachedCollector.snapshot.isEmpty)

        // Fallback on model change: run MeetingTranscriber with a different model identity (Parakeet)
        // on a folder whose cache was written by Whistle -> cleanly re-recognizes with Parakeet.
        let parakeetID = "parakeet-ultra-0.6b-int8-v2@test"
        try MeetingTranscriber.run(
            directory: dirRestart,
            detector: SimpleDetector(),
            model: parakeetID,
            modelIdentity: parakeetID,
            initialETA: 0.3,
            initialLanguage: "en",
            me: "Me",
            others: "Others",
            recognize: Self.pureRecognize(tag: "parakeet")
        )
        let fallbackText = try String(contentsOf: dirRestart.appendingPathComponent("transcript.json"), encoding: .utf8)
        #expect(fallbackText.contains("parakeet_"))
        #expect(!fallbackText.contains("whistle_"))
    }

    // MARK: - FollowerControlCoordinator handoff race & drain stability

    private final class AsyncGate: @unchecked Sendable {
        private let lock = NSLock()
        private var opened = false
        private var continuations: [CheckedContinuation<Void, Never>] = []

        func open() {
            lock.lock()
            opened = true
            let pending = continuations
            continuations.removeAll()
            lock.unlock()
            for continuation in pending {
                continuation.resume()
            }
        }

        func wait() async {
            await withCheckedContinuation { continuation in
                lock.lock()
                if opened {
                    lock.unlock()
                    continuation.resume()
                } else {
                    continuations.append(continuation)
                    lock.unlock()
                }
            }
        }
    }

    @Test @MainActor func handoffInvalidatesQueuedThermalCallbackAndDrainsUntilControlChainStable() async {
        let controls = FollowerControlCoordinator()
        let folderPath = "/tmp/recording-handoff"
        let generation = controls.beginMonitor(folderPath: folderPath)

        let control1Entered = AsyncGate()
        let control1Release = AsyncGate()
        let control2Entered = AsyncGate()
        let control2Release = AsyncGate()
        let thermalDelivered = AsyncGate()

        var events: [String] = []
        var thermalAccepted: Bool?

        // Start an in-flight control command (e.g., followResume) before handoff begins.
        let started = controls.enqueueControl(generation: generation, folderPath: folderPath, pausedByGuard: false) {
            events.append("control-1-start")
            control1Entered.open()
            await control1Release.wait()
            events.append("control-1-end")
        }
        #expect(started)
        await control1Entered.wait()

        // Begin handoff: stops the monitor (bumping monitorGeneration) and awaits the control chain.
        let handoffTask = Task { @MainActor in
            await controls.stopMonitorAndDrain()
            events.append("transcribeMeeting")
        }

        // Deliver a thermal callback that was already queued for the old monitor generation while
        // handoff is suspended awaiting `control-1`.
        let thermalTask = Task { @MainActor in
            thermalAccepted = controls.enqueueControl(generation: generation, folderPath: folderPath, pausedByGuard: true) {
                events.append("stale-thermal-pause")
            }
            thermalDelivered.open()
        }

        await thermalDelivered.wait()
        await thermalTask.value
        #expect(thermalAccepted == false)
        #expect(!events.contains("stale-thermal-pause"))

        // Also verify drain-until-stable: if another control task is chained onto the active
        // sequence before `control-1` finishes, `stopMonitorAndDrain()` must await it too before
        // handoff proceeds to `transcribeMeeting`.
        controls.enqueueSerialized {
            events.append("control-2-start")
            control2Entered.open()
            await control2Release.wait()
            events.append("control-2-end")
        }

        control1Release.open()
        await control2Entered.wait()
        #expect(!events.contains("transcribeMeeting"))

        control2Release.open()
        await handoffTask.value

        #expect(events == [
            "control-1-start",
            "control-1-end",
            "control-2-start",
            "control-2-end",
            "transcribeMeeting"
        ])
        #expect(!controls.hasPendingControl)
        #expect(!controls.isPausedByGuard)
        #expect(controls.monitoredFolderPath == nil)
    }

    // MARK: - SessionFollower pause inside detector callback

    private final class PausingDetector: SpeechProbabilityProvider {
        private let inner = SimpleDetector()
        private let onPause: () -> Void
        private var sawSpeech = false
        private var silenceAfterSpeech = 0
        private var triggered = false

        init(onPause: @escaping () -> Void) {
            self.onPause = onPause
        }

        func reset() {
            inner.reset()
            sawSpeech = false
            silenceAfterSpeech = 0
            triggered = false
        }

        func probability(_ frame: [Float]) throws -> Float {
            let prob = try inner.probability(frame)
            if prob >= 0.5 {
                sawSpeech = true
                silenceAfterSpeech = 0
            } else if sawSpeech && !triggered {
                silenceAfterSpeech += 1
                // Pause inside `gate.feed()` as trailing silence closes segment 1.
                if silenceAfterSpeech >= 15 {
                    triggered = true
                    onPause()
                }
            }
            return prob
        }
    }

    @Test func followerPausingInsideDetectorCallbackRetainsAndEmitsEveryClosedSegmentOnceAfterResume() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ZirmetoLivePauseDetector-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let session = try RecordingSession(parent: root, title: "Detector pause test", source: "macos")
        try session.addTrack(id: "mic", label: "Me", kind: "microphone", sampleRate: 16000, channels: 1)

        let audio = Self.pcm16Chunk(sampleRate: 16000, seconds: 0.4, frequencyHz: nil)
            + Self.pcm16Chunk(sampleRate: 16000, seconds: 1.0, frequencyHz: 440)
            + Self.pcm16Chunk(sampleRate: 16000, seconds: 1.0, frequencyHz: nil)
            + Self.pcm16Chunk(sampleRate: 16000, seconds: 1.0, frequencyHz: 660)
            + Self.pcm16Chunk(sampleRate: 16000, seconds: 1.0, frequencyHz: nil)
        try session.appendNative(id: "mic", pcm: audio, offsetMs: 0)

        let collector = SegmentCollector()
        var followerRef: SessionFollower?
        let follower = try SessionFollower(
            directory: session.directory,
            modelIdentity: WhistleAssets.modelIdentity,
            maxBlockFrames: 40_000,
            makeDetector: {
                PausingDetector {
                    followerRef?.pause()
                }
            },
            recognize: Self.pureRecognize(tag: "whistle"),
            onSegment: { seg in collector.append(seg) }
        )
        followerRef = follower

        // First block contains segment 1 (closed inside `gate.feed()`) and triggers `pause()`
        // from inside the detector callback before recognition runs.
        #expect(try follower.step() == true)
        #expect(follower.isPaused)
        #expect(follower.stats.segmentsClosed >= 1)
        #expect(follower.stats.segmentsRecognized == 0)
        #expect(collector.snapshot.isEmpty)

        // While paused, no further decoding or recognition happens.
        let blocksWhilePaused = follower.stats.blocksDecoded
        #expect(try follower.step() == false)
        #expect(follower.stats.blocksDecoded == blocksWhilePaused)
        #expect(collector.snapshot.isEmpty)

        // Resume: the very first step drains the retained closed segment(s) before consuming more audio.
        follower.resume()
        #expect(try follower.step() == true)
        #expect(follower.stats.blocksDecoded == blocksWhilePaused)
        #expect(follower.stats.segmentsRecognized == follower.stats.segmentsClosed)
        #expect(collector.snapshot.count == follower.stats.segmentsClosed)

        // Drain the rest of the recording.
        while try follower.step() {}

        let emitted = collector.snapshot
        #expect(follower.stats.segmentsClosed == 2)
        #expect(follower.stats.segmentsRecognized == 2)
        #expect(emitted.count == 2)
        #expect(Set(emitted.map(\.key)).count == 2)
        #expect(emitted[0].startMs < emitted[1].startMs)
    }

    // MARK: - D-1694 Review Fixes (Transition, Off-Main Publisher, Stable Find, Interval Coverage)

    @Test @MainActor func transitionRetainsLiveSnapshotDuringDelayedTurnPreparationAndRestoresAnchor() async {
        let liveSegs = [
            LiveTranscriptSegment(key: "s1", trackId: "mic", startMs: 5_000, endMs: 12_000, text: "Opening notes"),
            LiveTranscriptSegment(key: "s2", trackId: "mic", startMs: 25_000, endMs: 32_000, text: "Mid-meeting decision"),
            LiveTranscriptSegment(key: "s3", trackId: "mic", startMs: 60_000, endMs: 68_000, text: "Closing items"),
        ]
        let liveSnapshot = LiveTranscriptSnapshot(revision: 1, segments: liveSegs, speakers: [:])

        var transition = LiveTranscriptTransition()
        // Reader starts following live at the bottom (60s) while transcribing.
        transition.update(
            meetingKey: "meeting-1",
            liveSnapshot: liveSnapshot,
            hasPublishedEntries: false,
            isLiveOrPreparing: true,
            followingLive: true,
            topVisibleTimestampMs: 60_000
        )
        #expect(transition.wasFollowingLive)
        #expect(transition.anchorTimestampMs == 60_000)

        // Start a delayed TurnPreparation (simulating completed transcript arriving while
        // LiveTranscriptFeed was already cleared and isTranscribing became false).
        let gate = DispatchSemaphore(value: 0)
        var deliveredTurns: [MeetingPresentation.Turn] = []
        let prep = TurnPreparation(prepare: { items, gaps in
            gate.wait()
            return MeetingPresentation.turns(items, gaps: gaps, endsBoundedByAudio: false)
        }) { turns in
            deliveredTurns = turns
        }
        let items: [LibraryTranscriptItem] = [
            .init(speaker: "sp1", startMs: 4_800, endMs: 12_200, text: "Opening notes."),
            .init(speaker: "sp2", startMs: 24_500, endMs: 32_500, text: "Mid-meeting decision."),
            .init(speaker: "sp1", startMs: 59_800, endMs: 68_100, text: "Closing items."),
        ]
        prep.request(items)

        // Live feed is cleared while TurnPreparation is still pending.
        transition.update(
            meetingKey: "meeting-1",
            liveSnapshot: .empty,
            hasPublishedEntries: false,
            isLiveOrPreparing: prep.preparing,
            followingLive: true,
            topVisibleTimestampMs: nil
        )
        #expect(prep.preparing)
        #expect(transition.shouldShowLiveTranscript(current: .empty, hasPublishedEntries: false, isRecordingOrSaving: false, isTranscribing: false))
        #expect(transition.effectiveSnapshot(current: .empty, hasPublishedEntries: false).segments.count == 3)

        // After feed clearance (while preparation is still gated), the reader scrolls up
        // to the 25s segment; the transition must update its reading anchor from the retained snapshot.
        transition.update(
            meetingKey: "meeting-1",
            liveSnapshot: .empty,
            hasPublishedEntries: false,
            isLiveOrPreparing: prep.preparing,
            followingLive: false,
            topVisibleTimestampMs: 25_000
        )
        #expect(!transition.wasFollowingLive)
        #expect(transition.anchorTimestampMs == 25_000)

        // Release TurnPreparation and wait deterministically for delivery.
        gate.signal()
        while deliveredTurns.isEmpty {
            await Task.yield()
        }
        let visible = MeetingPresentation.foregroundTurns(in: deliveredTurns, background: [])
        let anchorTurnID = transition.consumeAnchorForPublishedTurns(turns: deliveredTurns, visibleTurns: visible, background: [])
        #expect(anchorTurnID == deliveredTurns[1].id)
        #expect(transition.retainedSnapshot == nil)
        #expect(!transition.shouldShowLiveTranscript(current: .empty, hasPublishedEntries: true, isRecordingOrSaving: false, isTranscribing: false))
    }

    @Test func publisherBuildsTenThousandSegmentSnapshotOffMainWithRetroactiveSpeakerReassignments() async {
        final class DeliveryBox: @unchecked Sendable {
            private let lock = NSLock()
            var latest: LiveTranscriptPublisher.Publication?
            var deliveredOffMain = false
            var continuation: CheckedContinuation<LiveTranscriptPublisher.Publication, Never>?

            func record(_ pubs: [LiveTranscriptPublisher.Publication]) {
                guard let last = pubs.last else { return }
                let offMain = !Thread.isMainThread
                lock.lock()
                latest = last
                deliveredOffMain = offMain
                let cont = continuation
                continuation = nil
                lock.unlock()
                cont?.resume(returning: last)
            }

            func waitForNext() async -> LiveTranscriptPublisher.Publication {
                await withCheckedContinuation { cont in
                    lock.lock()
                    if let existing = latest {
                        latest = nil
                        lock.unlock()
                        cont.resume(returning: existing)
                        return
                    }
                    continuation = cont
                    lock.unlock()
                }
            }
        }

        let box = DeliveryBox()
        let store = LiveTranscriptStore()
        let publisher = LiveTranscriptPublisher(store: store) { pubs in
            box.record(pubs)
        }
        let rec = "/tmp/rec-10k"
        let provisional = LiveSpeakerInfo(id: "live-mic-spk-1", name: "Speaker 1", provenance: .provisional, colourIndex: 0)
        let reassigned = LiveSpeakerInfo(id: "live-mic-spk-2", name: "Alex", provenance: .auto, colourIndex: 2, voiceId: "v-alex")

        for i in 0..<10_000 {
            let start = Int64(i * 1_000)
            _ = store.append(
                LiveTranscriptSegment(key: "seg-\(i)", trackId: "mic", startMs: start, endMs: start + 900, text: "Segment \(i)", speaker: provisional),
                for: rec
            )
        }
        // Trigger off-main publication via retroactive speaker reassignment on a subset of segments.
        let assignments = stride(from: 0, to: 10_000, by: 2).map { i in
            LiveSegmentSpeakerAssignment(segmentId: "mic:seg-\(i)", speaker: reassigned)
        }
        #expect(publisher.reassignSegmentSpeakers(assignments, for: rec))

        let pub = await box.waitForNext()
        #expect(box.deliveredOffMain)
        #expect(publisher.isCurrent(pub))
        #expect(pub.snapshot.segments.count == 10_000)
        #expect(pub.snapshot.rows.count == 10_000)
        #expect(pub.snapshot.rows[0].resolvedSpeaker?.name == "Alex")
        #expect(pub.snapshot.rows[0].showSpeakerHeader)
        #expect(pub.snapshot.rows[1].resolvedSpeaker?.name == "Speaker 1")
        #expect(pub.snapshot.rows[1].showSpeakerHeader)
        #expect(pub.snapshot.rows[9_998].resolvedSpeaker?.name == "Alex")

        // Clearing invalidates previous publication generation.
        publisher.clear(folderPath: rec)
        #expect(!publisher.isCurrent(pub))
    }

    @Test func liveTranscriptFindPreservesSelectionOnAppendedAndOutOfOrderSegments() throws {
        let locale = Locale(identifier: "en_US")
        let seg2 = LiveTranscriptSegment(key: "seg-2", trackId: "mic", startMs: 10_000, endMs: 15_000, text: "We should finalize the budget today.")
        let seg4 = LiveTranscriptSegment(key: "seg-4", trackId: "mic", startMs: 30_000, endMs: 35_000, text: "The budget looks solid.")

        // Initial query selects first match and requests navigation.
        let initial = try LiveTranscriptFind.search(
            segments: [seg2, seg4],
            query: "budget",
            locale: locale,
            previousSelection: nil,
            isSameQueryRefresh: false
        )
        #expect(initial.matches.count == 2)
        #expect(initial.selected?.segmentID == seg2.id)
        #expect(initial.selectedIndex == 0)
        #expect(initial.shouldNavigate)

        // Appending a new matching segment preserves selection without triggering navigation.
        let seg5 = LiveTranscriptSegment(key: "seg-5", trackId: "mic", startMs: 40_000, endMs: 45_000, text: "Budget approved.")
        let afterAppend = try LiveTranscriptFind.search(
            segments: [seg2, seg4, seg5],
            query: "budget",
            locale: locale,
            previousSelection: initial.selected,
            isSameQueryRefresh: true
        )
        #expect(afterAppend.matches.count == 3)
        #expect(afterAppend.selected == initial.selected)
        #expect(afterAppend.selectedIndex == 0)
        #expect(!afterAppend.shouldNavigate)

        // Inserting an out-of-order earlier segment from another track shifts indices,
        // yet preserves the exact selected segment identity and does NOT trigger navigation.
        let seg1 = LiveTranscriptSegment(key: "seg-1", trackId: "remote", startMs: 2_000, endMs: 6_000, text: "Earlier budget comment.")
        let afterOutOfOrder = try LiveTranscriptFind.search(
            segments: [seg1, seg2, seg4, seg5],
            query: "budget",
            locale: locale,
            previousSelection: afterAppend.selected,
            isSameQueryRefresh: true
        )
        #expect(afterOutOfOrder.matches.count == 4)
        #expect(afterOutOfOrder.selected?.segmentID == seg2.id)
        #expect(afterOutOfOrder.selected == initial.selected)
        #expect(afterOutOfOrder.selectedIndex == 1)
        #expect(!afterOutOfOrder.shouldNavigate)

        // Explicit stepping advances cleanly.
        let stepped = LiveTranscriptFind.adjacent(to: afterOutOfOrder.selected, direction: .next, in: afterOutOfOrder.matches)
        #expect(stepped?.match.segmentID == seg4.id)
        #expect(stepped?.index == 2)

        // If the selected segment disappears, refresh moves to the first match and navigates.
        let afterRemoval = try LiveTranscriptFind.search(
            segments: [seg1, seg4, seg5],
            query: "budget",
            locale: locale,
            previousSelection: afterOutOfOrder.selected,
            isSameQueryRefresh: true
        )
        #expect(afterRemoval.selected?.segmentID == seg1.id)
        #expect(afterRemoval.shouldNavigate)
    }

    @Test func coverageIndexRejectsLongGapsTrailingSilenceAndSupportsOverlappingTracks() {
        let gapped = [
            LiveTranscriptSegment(key: "a1", trackId: "mic", startMs: 5_000, endMs: 10_000, text: "First"),
            LiveTranscriptSegment(key: "a2", trackId: "mic", startMs: 90_000, endMs: 100_000, text: "Second"),
        ]
        let gappedIndex = LiveTranscriptCoverageIndex(segments: gapped)

        // Before first segment, inside long gap (80s), and in trailing silence (100.001s / 103s) all return nil.
        for uncovered in [Int64(2_000), 10_001, 50_000, 80_000, 89_999, 100_001, 103_000, 120_000] {
            #expect(gappedIndex.coveringIndex(at: uncovered, in: gapped) == nil)
            #expect(LiveTranscriptCoverageIndex.coveringIndex(at: uncovered, in: gapped) == nil)
        }
        // Covered endpoints and interiors resolve accurately.
        #expect(gappedIndex.coveringIndex(at: 5_000, in: gapped) == 0)
        #expect(gappedIndex.coveringIndex(at: 10_000, in: gapped) == 0)
        #expect(gappedIndex.coveringIndex(at: 90_000, in: gapped) == 1)
        #expect(gappedIndex.coveringIndex(at: 100_000, in: gapped) == 1)

        // Overlapping tracks: long track A [0, 60s] with short interjections B [10s, 12s] and C [15s, 18s].
        let overlapping = [
            LiveTranscriptSegment(key: "long", trackId: "mic", startMs: 0, endMs: 60_000, text: "Long explanation"),
            LiveTranscriptSegment(key: "short1", trackId: "remote", startMs: 10_000, endMs: 12_000, text: "Right"),
            LiveTranscriptSegment(key: "short2", trackId: "remote", startMs: 15_000, endMs: 18_000, text: "Agreed"),
        ]
        let overlapIndex = LiveTranscriptCoverageIndex(segments: overlapping)
        // Mark at 30s falls after short interjections end, but is still covered by long track A!
        #expect(overlapIndex.coveringIndex(at: 30_000, in: overlapping) == 0)
        #expect(LiveTranscriptCoverageIndex.coveringIndex(at: 30_000, in: overlapping) == 0)
        // Mark at 11s hits the overlapping interjection B; at 16s hits C; at 65s is trailing silence (nil).
        #expect(overlapIndex.coveringIndex(at: 11_000, in: overlapping) == 1)
        #expect(overlapIndex.coveringIndex(at: 16_000, in: overlapping) == 2)
        #expect(overlapIndex.coveringIndex(at: 65_000, in: overlapping) == nil)
    }

    @Test @MainActor func findPreservesLaterLiveSelectionAndRestoredScrollAcrossDelayedFinalization() async throws {
        let locale = Locale(identifier: "en_US")
        let liveSegs = [
            LiveTranscriptSegment(key: "s1", trackId: "mic", startMs: 5_000, endMs: 10_000, text: "First budget note"),
            LiveTranscriptSegment(key: "s2", trackId: "mic", startMs: 20_000, endMs: 26_000, text: "Unrelated roadmap discussion"),
            LiveTranscriptSegment(key: "s3", trackId: "mic", startMs: 45_000, endMs: 52_000, text: "Second budget review"),
            LiveTranscriptSegment(key: "s4", trackId: "mic", startMs: 80_000, endMs: 86_000, text: "Final budget signoff"),
        ]
        let liveSnapshot = LiveTranscriptSnapshot(revision: 1, segments: liveSegs, speakers: [:])

        // 1. Reader searches for "budget" and steps to the later live match at 45s (index 1).
        let liveSearch = try LiveTranscriptFind.search(
            segments: liveSegs,
            query: "budget",
            locale: locale,
            previousSelection: nil,
            isSameQueryRefresh: false
        )
        #expect(liveSearch.matches.count == 3)
        let laterLive = try #require(LiveTranscriptFind.adjacent(to: liveSearch.selected, direction: .next, in: liveSearch.matches))
        #expect(laterLive.match.segmentID == "mic:s3")
        #expect(laterLive.match.startMs == 45_000)
        #expect(laterLive.match.matchedText.lowercased() == "budget")
        #expect(laterLive.index == 1)

        // 2. Reader manually scrolls away to 20s while keeping Find open.
        var transition = LiveTranscriptTransition()
        transition.update(
            meetingKey: "meeting-find-finalize",
            liveSnapshot: liveSnapshot,
            hasPublishedEntries: false,
            isLiveOrPreparing: true,
            followingLive: false,
            topVisibleTimestampMs: 20_000
        )

        // 3. Delayed TurnPreparation runs while live feed is already cleared.
        let gate = DispatchSemaphore(value: 0)
        var deliveredTurns: [MeetingPresentation.Turn] = []
        let prep = TurnPreparation(prepare: { items, gaps in
            gate.wait()
            return MeetingPresentation.turns(items, gaps: gaps, endsBoundedByAudio: false)
        }) { turns in
            deliveredTurns = turns
        }
        let publishedItems: [LibraryTranscriptItem] = [
            .init(speaker: "sp1", startMs: 4_800, endMs: 10_200, text: "First budget note."),
            .init(speaker: "sp2", startMs: 19_800, endMs: 26_200, text: "Unrelated roadmap discussion."),
            .init(speaker: "sp1", startMs: 44_900, endMs: 52_100, text: "Second budget review."),
            .init(speaker: "sp2", startMs: 79_800, endMs: 86_200, text: "Final budget signoff."),
        ]
        prep.request(publishedItems)

        transition.update(
            meetingKey: "meeting-find-finalize",
            liveSnapshot: .empty,
            hasPublishedEntries: false,
            isLiveOrPreparing: prep.preparing,
            followingLive: false,
            topVisibleTimestampMs: nil
        )
        #expect(transition.shouldShowLiveTranscript(current: .empty, hasPublishedEntries: false, isRecordingOrSaving: false, isTranscribing: false))

        // 4. Release delayed TurnPreparation and wait for published turns.
        gate.signal()
        while deliveredTurns.isEmpty {
            await Task.yield()
        }
        let visibleTurns = MeetingPresentation.foregroundTurns(in: deliveredTurns, background: [])
        let restoredTurnID = transition.consumeAnchorForPublishedTurns(
            turns: deliveredTurns,
            visibleTurns: visibleTurns,
            background: []
        )
        // Restored reading position is the 20s turn where the reader manually scrolled.
        #expect(restoredTurnID == deliveredTurns[1].id)

        // 5. Same-query Find refresh transitions from live match (45s) to published turns:
        // preserves the 45s match (index 1, NOT resetting to index 0) and suppresses navigation
        // so the restored 20s scroll position is not overridden.
        let paragraphs = try TranscriptFind.paragraphs(
            in: deliveredTurns,
            names: ["sp1": "Speaker 1", "sp2": "Speaker 2"],
            background: [],
            locale: locale,
            language: .en
        )
        let publishedMatches = try TranscriptFind.matches(in: paragraphs, query: "budget", locale: locale)
        #expect(publishedMatches.count == 3)

        let resolved = LiveTranscriptFind.resolvePublishedSelection(
            matches: publishedMatches,
            paragraphs: paragraphs,
            turns: deliveredTurns,
            previousTurnSelection: nil,
            previousLiveSelection: laterLive.match,
            isSameQueryRefresh: true,
            locale: locale
        )
        #expect(resolved.selectedIndex == 1)
        #expect(resolved.selected?.paragraph == deliveredTurns[2].id)
        #expect(!resolved.shouldNavigate)
    }

    @Test func findRefreshPreservesSelectionAdvancedWhileSuspended() async throws {
        let locale = Locale(identifier: "en_US")
        let seg1 = LiveTranscriptSegment(key: "s1", trackId: "mic", startMs: 5_000, endMs: 10_000, text: "First budget item")
        let seg2 = LiveTranscriptSegment(key: "s2", trackId: "mic", startMs: 15_000, endMs: 20_000, text: "Second budget item")
        let seg3 = LiveTranscriptSegment(key: "s3", trackId: "mic", startMs: 25_000, endMs: 30_000, text: "Third budget item")

        let initial = try LiveTranscriptFind.search(
            segments: [seg1, seg2],
            query: "budget",
            locale: locale,
            previousSelection: nil,
            isSameQueryRefresh: false
        )
        #expect(initial.selected?.segmentID == seg1.id)

        // Launch a same-query refresh (adding seg3) gated on an AsyncStream so it suspends
        // with the stale pre-step selection (`seg1`).
        let (startedStream, startedCont) = AsyncStream<Void>.makeStream()
        let (releaseStream, releaseCont) = AsyncStream<Void>.makeStream()
        let staleSelection = initial.selected
        let refreshTask = Task.detached { () throws -> LiveTranscriptFind.SearchResult in
            startedCont.yield()
            startedCont.finish()
            var releaseIter = releaseStream.makeAsyncIterator()
            _ = await releaseIter.next()
            return try LiveTranscriptFind.search(
                segments: [seg1, seg2, seg3],
                query: "budget",
                locale: locale,
                previousSelection: staleSelection,
                isSameQueryRefresh: true
            )
        }

        // Wait until the refresh is in-flight, then advance the user's selection to seg2.
        var startedIter = startedStream.makeAsyncIterator()
        _ = await startedIter.next()
        let stepped = try #require(LiveTranscriptFind.adjacent(to: initial.selected, direction: .next, in: initial.matches))
        #expect(stepped.match.segmentID == seg2.id)
        let latestSelection = stepped.match

        // Release the suspended refresh and reconcile against the latest selection at publication time.
        releaseCont.yield()
        releaseCont.finish()
        let rawResult = try await refreshTask.value
        let reconciled = LiveTranscriptFind.reconcileSelection(
            in: rawResult.matches,
            preferredSelection: latestSelection,
            isSameQueryRefresh: true
        )
        #expect(rawResult.matches.count == 3)
        #expect(reconciled.selected?.segmentID == seg2.id)
        #expect(reconciled.selectedIndex == 1)
        #expect(!reconciled.shouldNavigate)
    }

    @Test func findStepDuringLiveToPublishedFinalizationResolvesOffMainAndNavigates() async throws {
        let locale = Locale(identifier: "en_US")
        let liveSegs = [
            LiveTranscriptSegment(key: "s1", trackId: "mic", startMs: 5_000, endMs: 10_000, text: "First budget note"),
            LiveTranscriptSegment(key: "s2", trackId: "mic", startMs: 20_000, endMs: 26_000, text: "Unrelated roadmap discussion"),
            LiveTranscriptSegment(key: "s3", trackId: "mic", startMs: 45_000, endMs: 52_000, text: "Second budget review"),
            LiveTranscriptSegment(key: "s4", trackId: "mic", startMs: 80_000, endMs: 86_000, text: "Final budget signoff"),
        ]
        let liveSearch = try LiveTranscriptFind.search(
            segments: liveSegs,
            query: "budget",
            locale: locale,
            previousSelection: nil,
            isSameQueryRefresh: false
        )
        #expect(liveSearch.matches.count == 3)
        let staleLiveSelection = try #require(liveSearch.selected)
        #expect(staleLiveSelection.segmentID == "mic:s1")

        let publishedItems: [LibraryTranscriptItem] = [
            .init(speaker: "sp1", startMs: 4_800, endMs: 10_200, text: "First budget note."),
            .init(speaker: "sp2", startMs: 19_800, endMs: 26_200, text: "Unrelated roadmap discussion."),
            .init(speaker: "sp1", startMs: 44_900, endMs: 52_100, text: "Second budget review."),
            .init(speaker: "sp2", startMs: 79_800, endMs: 86_200, text: "Final budget signoff."),
        ]
        let turns = MeetingPresentation.turns(publishedItems, gaps: [:], endsBoundedByAudio: false)
        let paragraphs = try TranscriptFind.paragraphs(
            in: turns,
            names: ["sp1": "Speaker 1", "sp2": "Speaker 2"],
            background: [],
            locale: locale,
            language: .en
        )
        let publishedMatches = try TranscriptFind.matches(in: paragraphs, query: "budget", locale: locale)
        #expect(publishedMatches.count == 3)

        // Gate the initial live-to-published refresh so it suspends with stale selection (match 0).
        let (startedStream, startedCont) = AsyncStream<Void>.makeStream()
        let (releaseStream, releaseCont) = AsyncStream<Void>.makeStream()
        let initialGeneration = 0
        var selectionGeneration = 0
        var currentLiveSelection = staleLiveSelection

        let detachedSearch = Task.detached { () -> LiveTranscriptFind.PublishedTransitionResult in
            startedCont.yield()
            startedCont.finish()
            var iter = releaseStream.makeAsyncIterator()
            _ = await iter.next()
            return LiveTranscriptFind.resolvePublishedSelection(
                matches: publishedMatches,
                paragraphs: paragraphs,
                turns: turns,
                previousTurnSelection: nil,
                previousLiveSelection: staleLiveSelection,
                isSameQueryRefresh: true,
                locale: locale
            )
        }

        // Wait until the finalization refresh is in flight, then step Next twice (to match 2 at 80s).
        var startedIter = startedStream.makeAsyncIterator()
        _ = await startedIter.next()
        let step1 = try #require(LiveTranscriptFind.adjacent(to: currentLiveSelection, direction: .next, in: liveSearch.matches))
        currentLiveSelection = step1.match
        selectionGeneration += 1
        let step2 = try #require(LiveTranscriptFind.adjacent(to: currentLiveSelection, direction: .next, in: liveSearch.matches))
        currentLiveSelection = step2.match
        selectionGeneration += 1
        #expect(currentLiveSelection.segmentID == "mic:s4")

        // Release the initial refresh and re-resolve off-main against the newer generation.
        releaseCont.yield()
        releaseCont.finish()
        var resolved = await detachedSearch.value
        var resolvedGeneration = initialGeneration
        var reconciledOffMain = false
        while selectionGeneration != resolvedGeneration {
            let targetGeneration = selectionGeneration
            let latestLive = currentLiveSelection
            let steppedDuringRefresh = targetGeneration != initialGeneration
            let (nextTransition, wasOffMain) = await Task.detached { () -> (LiveTranscriptFind.PublishedTransitionResult, Bool) in
                func checkOffMain() -> Bool { !Thread.isMainThread }
                let result = LiveTranscriptFind.resolvePublishedSelection(
                    matches: publishedMatches,
                    paragraphs: paragraphs,
                    turns: turns,
                    previousTurnSelection: nil,
                    previousLiveSelection: latestLive,
                    isSameQueryRefresh: true,
                    userSteppedDuringTransition: steppedDuringRefresh,
                    locale: locale
                )
                return (result, checkOffMain())
            }.value
            reconciledOffMain = wasOffMain
            resolved = nextTransition
            resolvedGeneration = targetGeneration
        }

        #expect(reconciledOffMain)
        #expect(resolvedGeneration == selectionGeneration)
        #expect(resolved.selectedIndex == 2)
        #expect(resolved.selected?.paragraph == turns[3].id)
        #expect(resolved.shouldNavigate)
    }

    @Test func activeTranscriptFollowTracksLiveAndMultiplePartialPublishedUpdatesWhileTranscribing() {
        var followingLive = true

        // 1. Live transcript segments arrive while recording/early transcribing.
        let tail1 = ActiveTranscriptTail.current(
            hasLiveTranscriptContent: true,
            lastLiveRowID: "mic:s1",
            isTranscribing: true,
            lastPublishedEntryID: nil
        )
        #expect(tail1 == .liveSegment("mic:s1"))
        #expect(!ActiveTranscriptTail.shouldShowFollowPill(tail: tail1, followingLive: followingLive))

        // 2. First partial published transcript batch arrives while still transcribing:
        // live transcript is replaced, but follow state and tail tracking continue!
        let partial1 = ActiveTranscriptTail.current(
            hasLiveTranscriptContent: false,
            lastLiveRowID: nil,
            isTranscribing: true,
            lastPublishedEntryID: "turn-0",
            turnsRevision: 1
        )
        #expect(partial1 == .publishedEntry("turn-0", revision: 1))
        #expect(ActiveTranscriptTail.shouldAutoScroll(from: tail1, to: partial1, followingLive: followingLive, findVisible: false))

        // 3. Second partial published batch extends the SAME final paragraph (unchanged entry ID,
        // incremented turnsRevision): must still trigger auto-scroll!
        let partial1Extended = ActiveTranscriptTail.current(
            hasLiveTranscriptContent: false,
            lastLiveRowID: nil,
            isTranscribing: true,
            lastPublishedEntryID: "turn-0",
            turnsRevision: 2
        )
        #expect(partial1Extended == .publishedEntry("turn-0", revision: 2))
        #expect(ActiveTranscriptTail.shouldAutoScroll(from: partial1, to: partial1Extended, followingLive: followingLive, findVisible: false))

        // 4. Third partial published batch adds a new paragraph while still transcribing: auto-scrolls.
        let partial2 = ActiveTranscriptTail.current(
            hasLiveTranscriptContent: false,
            lastLiveRowID: nil,
            isTranscribing: true,
            lastPublishedEntryID: "turn-3",
            turnsRevision: 3
        )
        #expect(ActiveTranscriptTail.shouldAutoScroll(from: partial1Extended, to: partial2, followingLive: followingLive, findVisible: false))

        // 5. User scrolls up while transcribing: Follow live pill appears and subsequent
        // same-entry extension does NOT auto-scroll.
        followingLive = false
        #expect(ActiveTranscriptTail.shouldShowFollowPill(tail: partial2, followingLive: followingLive))
        let partial3 = ActiveTranscriptTail.current(
            hasLiveTranscriptContent: false,
            lastLiveRowID: nil,
            isTranscribing: true,
            lastPublishedEntryID: "turn-3",
            turnsRevision: 4
        )
        #expect(!ActiveTranscriptTail.shouldAutoScroll(from: partial2, to: partial3, followingLive: followingLive, findVisible: false))
        #expect(ActiveTranscriptTail.shouldShowFollowPill(tail: partial3, followingLive: followingLive))

        // 6. User taps Follow live: resumes following on the next partial batch.
        followingLive = true
        let partial4 = ActiveTranscriptTail.current(
            hasLiveTranscriptContent: false,
            lastLiveRowID: nil,
            isTranscribing: true,
            lastPublishedEntryID: "turn-7",
            turnsRevision: 5
        )
        #expect(ActiveTranscriptTail.shouldAutoScroll(from: partial3, to: partial4, followingLive: followingLive, findVisible: false))

        // 7. Transcription completes: tail tracking ends and Follow live pill disappears.
        let completedTail = ActiveTranscriptTail.current(
            hasLiveTranscriptContent: false,
            lastLiveRowID: nil,
            isTranscribing: false,
            lastPublishedEntryID: "turn-7",
            turnsRevision: 5
        )
        #expect(completedTail == nil)
        #expect(!ActiveTranscriptTail.shouldShowFollowPill(tail: completedTail, followingLive: false))
    }

    @Test func renamingPublishedSpeakerWhileTranscribingPersistsAcrossSubsequentUpdate() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("zirmeto-rename-transcribing-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let session = try RecordingSession(parent: root, title: "Active transcribing meeting", source: "macos")
        try session.addTrack(id: "track-1", label: "Mic", kind: "microphone", sampleRate: 8000, channels: 1)
        try session.appendNative(id: "track-1", pcm: Data(repeating: 0, count: 160), offsetMs: 0)
        try session.finish()
        let folder = session.directory
        let id = session.manifest.id

        // Create a saved meeting currently in active Transcribing (`status == "running"`)
        // with one published partial speaker ("track-1").
        let partialItems: [[String: Any]] = [
            ["speaker": "track-1", "startMs": 1_000, "endMs": 4_000, "text": "Hello everyone."],
        ]
        try JSONSerialization.data(withJSONObject: ["items": partialItems])
            .write(to: folder.appendingPathComponent("transcript.json"))
        let writer = try MeetingMetadataWriter(directory: folder, id: id)
        try writer.createIfNeeded()
        try writer.transaction { doc in
            doc["speakers"] = [
                ["id": "track-1", "name": NSNull(), "provenance": "unnamed", "colourIndex": 0, "label": "Speaker 1"],
            ]
            doc["transcript"] = [
                "status": "running",
                "reference": ["kind": "sidecar", "file": "transcript.json", "format": "cassini.words.v1"],
            ]
            doc["etaMinutes"] = 2
        }

        let scanner = LibraryScanner(root: root)
        let runningMeeting = try #require(scanner.meeting(at: folder))
        #expect(runningMeeting.state.transcript == .running)
        #expect(runningMeeting.speaker(for: "track-1")?.provenance == .unnamed)

        // Rename the published speaker while transcription is actively running.
        try SpeakerEdits.apply(.name(speaker: "track-1", value: "Elena"), to: runningMeeting, roots: [root], scanner: scanner)
        let afterRename = try #require(scanner.meeting(at: folder))
        #expect(afterRename.speaker(for: "track-1")?.name == "Elena")
        #expect(afterRename.speaker(for: "track-1")?.provenance == .user)

        // Simulate a subsequent transcription update publishing additional words and completing.
        let existingJSON = try JSONSerialization.jsonObject(with: Data(contentsOf: folder.appendingPathComponent("meeting.json"))) as! [String: Any]
        let existingSpeakers = existingJSON["speakers"] as? [[String: Any]] ?? []
        let updatedOrdered: [LibraryTranscriptItem] = [
            .init(speaker: "track-1", startMs: 1_000, endMs: 4_000, text: "Hello everyone."),
            .init(speaker: "track-1", startMs: 5_000, endMs: 9_000, text: "Next agenda item."),
            .init(speaker: "track-2", startMs: 10_000, endMs: 14_000, text: "Sounds good."),
        ]
        let nextSpeakers = MeetingTranscriber.updatedSpeakerMetadata(
            existing: existingSpeakers,
            tracks: [
                .init(id: "track-1", name: nil),
                .init(id: "track-2", name: nil),
            ],
            ordered: updatedOrdered,
            status: "done",
            uiLanguage: .en,
            recognisedSpeakers: ["track-1": "AutoNameShouldNotOverwriteUser"]
        )
        let elenaEntry = try #require(nextSpeakers.first(where: { ($0["id"] as? String) == "track-1" }))
        #expect((elenaEntry["name"] as? String) == "Elena")
        #expect((elenaEntry["provenance"] as? String) == "user")
    }

    @Test func feedClearToTerminalFailureChangesEffectiveSnapshotIdentity() {
        let segs = [
            LiveTranscriptSegment(key: "s1", trackId: "mic", startMs: 1_000, endMs: 4_000, text: "Draft line one"),
            LiveTranscriptSegment(key: "s2", trackId: "mic", startMs: 5_000, endMs: 8_000, text: "Draft line two"),
        ]
        let liveSnapshot = LiveTranscriptSnapshot(revision: 2, segments: segs, speakers: [:])

        var transition = LiveTranscriptTransition()
        transition.update(
            meetingKey: "meeting-terminal",
            liveSnapshot: liveSnapshot,
            hasPublishedEntries: false,
            isLiveOrPreparing: true,
            followingLive: true,
            topVisibleTimestampMs: 5_000
        )
        let activeIdentity = transition.effectiveSnapshotIdentity(current: liveSnapshot, hasPublishedEntries: false)
        #expect(activeIdentity.hasContent)
        #expect(activeIdentity.segmentCount == 2)
        #expect(activeIdentity.lastSegmentID == "mic:s2")

        // Live feed clears while transcription is still settling: retained snapshot stays active,
        // so effective identity stays identical.
        transition.update(
            meetingKey: "meeting-terminal",
            liveSnapshot: .empty,
            hasPublishedEntries: false,
            isLiveOrPreparing: true,
            followingLive: true,
            topVisibleTimestampMs: nil
        )
        let retainedIdentity = transition.effectiveSnapshotIdentity(current: .empty, hasPublishedEntries: false)
        #expect(retainedIdentity == activeIdentity)

        // Later, terminal failure or no-speech releases the retained snapshot without changing turns:
        // effective identity MUST change to `.empty` so Find and moment-preview tasks rerun and clear.
        transition.update(
            meetingKey: "meeting-terminal",
            liveSnapshot: .empty,
            hasPublishedEntries: false,
            isLiveOrPreparing: false,
            followingLive: true,
            topVisibleTimestampMs: nil
        )
        let terminalIdentity = transition.effectiveSnapshotIdentity(current: .empty, hasPublishedEntries: false)
        #expect(terminalIdentity == .empty)
        #expect(terminalIdentity != retainedIdentity)
    }

    @Test func transitionDefersPartialPublishedHandoverUntilAnchorTimestampIsCovered() {
        let min45: Int64 = 45 * 60_000
        let liveSegs = [
            LiveTranscriptSegment(key: "s1", trackId: "mic", startMs: 60_000, endMs: 120_000, text: "Minute one"),
            LiveTranscriptSegment(key: "s2", trackId: "mic", startMs: min45, endMs: min45 + 10_000, text: "Minute forty-five decision"),
            LiveTranscriptSegment(key: "s3", trackId: "mic", startMs: 50 * 60_000, endMs: 50 * 60_000 + 8_000, text: "Minute fifty wrap-up"),
        ]
        let liveSnapshot = LiveTranscriptSnapshot(revision: 3, segments: liveSegs, speakers: [:])

        var transition = LiveTranscriptTransition()
        // Reader is reading minute 45 in the live transcript.
        transition.update(
            meetingKey: "meeting-long",
            liveSnapshot: liveSnapshot,
            hasPublishedEntries: false,
            isLiveOrPreparing: true,
            followingLive: false,
            topVisibleTimestampMs: min45
        )

        // Partial publication 1 arrives covering only 0–2 minutes while still transcribing:
        // must NOT consume the minute-45 anchor or swap away the retained live snapshot!
        let partial1Items: [LibraryTranscriptItem] = [
            .init(speaker: "sp1", startMs: 10_000, endMs: 60_000, text: "Minute one."),
            .init(speaker: "sp2", startMs: 65_000, endMs: 120_000, text: "Minute two."),
        ]
        let partial1Turns = MeetingPresentation.turns(partial1Items, gaps: [:], endsBoundedByAudio: false)
        let partial1Visible = MeetingPresentation.foregroundTurns(in: partial1Turns, background: [])
        #expect(!transition.publishedTurnsReadyForHandover(turns: partial1Turns, hasPublishedEntries: true, isTranscribing: true))
        let deferred = transition.consumeAnchorForPublishedTurns(
            turns: partial1Turns,
            visibleTurns: partial1Visible,
            background: [],
            isTranscribing: true
        )
        #expect(deferred == nil)
        #expect(transition.retainedSnapshot != nil)
        #expect(transition.anchorTimestampMs == min45)

        // Partial publication 2 arrives covering 0–50 minutes while still transcribing:
        // minute 45 is now covered, so handover succeeds and lands on the minute-45 turn!
        let partial2Items: [LibraryTranscriptItem] = [
            .init(speaker: "sp1", startMs: 10_000, endMs: 60_000, text: "Minute one."),
            .init(speaker: "sp2", startMs: 65_000, endMs: 120_000, text: "Minute two."),
            .init(speaker: "sp1", startMs: min45 - 500, endMs: min45 + 10_500, text: "Minute forty-five decision."),
            .init(speaker: "sp2", startMs: 50 * 60_000, endMs: 50 * 60_000 + 8_000, text: "Minute fifty wrap-up."),
        ]
        let partial2Turns = MeetingPresentation.turns(partial2Items, gaps: [:], endsBoundedByAudio: false)
        let partial2Visible = MeetingPresentation.foregroundTurns(in: partial2Turns, background: [])
        #expect(transition.publishedTurnsReadyForHandover(turns: partial2Turns, hasPublishedEntries: true, isTranscribing: true))
        let restored = transition.consumeAnchorForPublishedTurns(
            turns: partial2Turns,
            visibleTurns: partial2Visible,
            background: [],
            isTranscribing: true
        )
        #expect(restored == partial2Turns[2].id)
        #expect(transition.retainedSnapshot == nil)
    }

    @Test func activeTranscriptFollowDoesNotCompeteWithPlaybackOrExplicitNavigation() {
        let partial1 = ActiveTranscriptTail.publishedEntry("turn-0", revision: 1)
        let partial2 = ActiveTranscriptTail.publishedEntry("turn-1", revision: 2)
        let partial3 = ActiveTranscriptTail.publishedEntry("turn-2", revision: 3)

        // Starting playback disengages live following (`followingLive = false`):
        // tail updates do NOT auto-scroll, playback turn changes follow the playhead,
        // and the Follow live pill is shown.
        var followingLive = false
        #expect(!ActiveTranscriptTail.shouldAutoScroll(
            from: partial1,
            to: partial2,
            followingLive: followingLive,
            findVisible: false
        ))
        #expect(ActiveTranscriptTail.shouldFollowPlayback(tail: partial2, followingLive: followingLive))
        #expect(ActiveTranscriptTail.shouldShowFollowPill(tail: partial2, followingLive: followingLive))

        // Explicitly activating Follow live while playback continues (`followingLive = true`):
        // takes precedence over playback scrolling across multiple playback turns and multiple
        // transcript updates, keeping the tail followed and suppressing playhead snap-back.
        followingLive = true
        #expect(!ActiveTranscriptTail.shouldShowFollowPill(tail: partial2, followingLive: followingLive))
        #expect(!ActiveTranscriptTail.shouldFollowPlayback(tail: partial2, followingLive: followingLive))
        #expect(ActiveTranscriptTail.shouldAutoScroll(
            from: partial1,
            to: partial2,
            followingLive: followingLive,
            findVisible: false
        ))
        // Another playback turn change still does not pull away from the live tail, and the next
        // transcript update continues to auto-scroll to the tail.
        #expect(!ActiveTranscriptTail.shouldFollowPlayback(tail: partial3, followingLive: followingLive))
        #expect(ActiveTranscriptTail.shouldAutoScroll(
            from: partial2,
            to: partial3,
            followingLive: followingLive,
            findVisible: false
        ))

        // User seeks or switches back to playback following (`followingLive = false`):
        // playback scrolling resumes, live updates stop stealing scroll, and Follow live pill returns.
        followingLive = false
        #expect(ActiveTranscriptTail.shouldFollowPlayback(tail: partial3, followingLive: followingLive))
        #expect(!ActiveTranscriptTail.shouldAutoScroll(
            from: partial2,
            to: partial3,
            followingLive: followingLive,
            findVisible: false
        ))
        #expect(ActiveTranscriptTail.shouldShowFollowPill(tail: partial3, followingLive: followingLive))
    }

    @Test func findUsesLiveSourceAcrossDeferredPartialPublicationsUntilHandover() throws {
        let locale = Locale(identifier: "en_US")
        let min10: Int64 = 10 * 60_000
        let min45: Int64 = 45 * 60_000
        let min50: Int64 = 50 * 60_000
        let liveSegs = [
            LiveTranscriptSegment(key: "s1", trackId: "mic", startMs: 60_000, endMs: 120_000, text: "Minute one budget check"),
            LiveTranscriptSegment(key: "s2", trackId: "mic", startMs: min45, endMs: min45 + 10_000, text: "Minute forty-five budget signoff"),
            LiveTranscriptSegment(key: "s3", trackId: "mic", startMs: min50, endMs: min50 + 8_000, text: "Minute fifty budget wrap-up"),
        ]
        let liveSnapshot = LiveTranscriptSnapshot(revision: 3, segments: liveSegs, speakers: [:])

        var transition = LiveTranscriptTransition()
        transition.update(
            meetingKey: "meeting-find-deferred",
            liveSnapshot: liveSnapshot,
            hasPublishedEntries: false,
            isLiveOrPreparing: true,
            followingLive: false,
            topVisibleTimestampMs: min45
        )

        // Initial Find on live transcript selects the minute-45 match.
        let initialLive = try LiveTranscriptFind.search(
            segments: liveSegs,
            query: "budget",
            locale: locale,
            previousSelection: nil,
            isSameQueryRefresh: false
        )
        #expect(initialLive.matches.count == 3)
        let min45LiveMatch = initialLive.matches[1]
        #expect(min45LiveMatch.segmentID == "mic:s2")

        // Partial publication 1 (0–2 min) arrives while still transcribing: handover is deferred,
        // so Find MUST stay on the live source and preserve matches in minute 45 and minute 50.
        let partial1Turns = MeetingPresentation.turns([
            .init(speaker: "sp1", startMs: 60_000, endMs: 120_000, text: "Minute one budget check."),
        ], gaps: [:], endsBoundedByAudio: false)
        let ready1 = transition.publishedTurnsReadyForHandover(
            turns: partial1Turns,
            hasPublishedEntries: true,
            isTranscribing: true
        )
        #expect(!ready1)
        let source1 = LiveTranscriptFind.searchSource(
            publishedTurnsReady: ready1,
            hasPublishedTurns: !partial1Turns.isEmpty,
            hasLiveSegments: !liveSegs.isEmpty
        )
        #expect(source1 == .live)
        let refreshedLive1 = try LiveTranscriptFind.search(
            segments: liveSegs,
            query: "budget",
            locale: locale,
            previousSelection: min45LiveMatch,
            isSameQueryRefresh: true
        )
        #expect(refreshedLive1.matches.count == 3)
        #expect(refreshedLive1.selected == min45LiveMatch)

        // Partial publication 2 (0–10 min) still does not cover minute 45: Find remains on live.
        let partial2Turns = MeetingPresentation.turns([
            .init(speaker: "sp1", startMs: 60_000, endMs: 120_000, text: "Minute one budget check."),
            .init(speaker: "sp2", startMs: min10, endMs: min10 + 5_000, text: "Minute ten update."),
        ], gaps: [:], endsBoundedByAudio: false)
        let ready2 = transition.publishedTurnsReadyForHandover(
            turns: partial2Turns,
            hasPublishedEntries: true,
            isTranscribing: true
        )
        #expect(!ready2)
        #expect(LiveTranscriptFind.searchSource(
            publishedTurnsReady: ready2,
            hasPublishedTurns: !partial2Turns.isEmpty,
            hasLiveSegments: !liveSegs.isEmpty
        ) == .live)

        // Partial publication 3 (0–50 min) covers minute 45: handover becomes ready and Find
        // switches to published turns, preserving the minute-45 selection across handover.
        let partial3Turns = MeetingPresentation.turns([
            .init(speaker: "sp1", startMs: 60_000, endMs: 120_000, text: "Minute one budget check."),
            .init(speaker: "sp1", startMs: min45 - 200, endMs: min45 + 10_200, text: "Minute forty-five budget signoff."),
            .init(speaker: "sp1", startMs: min50, endMs: min50 + 8_000, text: "Minute fifty budget wrap-up."),
        ], gaps: [:], endsBoundedByAudio: false)
        let ready3 = transition.publishedTurnsReadyForHandover(
            turns: partial3Turns,
            hasPublishedEntries: true,
            isTranscribing: true
        )
        #expect(ready3)
        #expect(LiveTranscriptFind.searchSource(
            publishedTurnsReady: ready3,
            hasPublishedTurns: !partial3Turns.isEmpty,
            hasLiveSegments: !liveSegs.isEmpty
        ) == .published)

        let paragraphs = try TranscriptFind.paragraphs(
            in: partial3Turns,
            names: ["sp1": "Speaker 1"],
            background: [],
            locale: locale,
            language: .en
        )
        let publishedMatches = try TranscriptFind.matches(in: paragraphs, query: "budget", locale: locale)
        let resolved = LiveTranscriptFind.resolvePublishedSelection(
            matches: publishedMatches,
            paragraphs: paragraphs,
            turns: partial3Turns,
            previousTurnSelection: nil,
            previousLiveSelection: min45LiveMatch,
            isSameQueryRefresh: true,
            locale: locale
        )
        #expect(resolved.selectedIndex == 1)
        #expect(resolved.selected?.paragraph == partial3Turns[1].id)
        #expect(!resolved.shouldNavigate)
    }

    @Test func transitionDefersTerminalHandoverWhileFinalTurnsArePreparing() {
        let min45: Int64 = 45 * 60_000
        let min50: Int64 = 50 * 60_000
        let liveSegs = [
            LiveTranscriptSegment(key: "s1", trackId: "mic", startMs: 60_000, endMs: 120_000, text: "Minute one"),
            LiveTranscriptSegment(key: "s2", trackId: "mic", startMs: min45, endMs: min45 + 10_000, text: "Minute forty-five decision"),
            LiveTranscriptSegment(key: "s3", trackId: "mic", startMs: min50, endMs: min50 + 8_000, text: "Minute fifty wrap-up"),
        ]
        let liveSnapshot = LiveTranscriptSnapshot(revision: 3, segments: liveSegs, speakers: [:])

        var transition = LiveTranscriptTransition()
        transition.update(
            meetingKey: "meeting-terminal-prep",
            liveSnapshot: liveSnapshot,
            hasPublishedEntries: false,
            isLiveOrPreparing: true,
            followingLive: false,
            topVisibleTimestampMs: min45
        )

        // Stale partial turns (0–2 min) are in the model when transcription completes (`isTranscribing = false`),
        // while the final 0–50 min turns are still preparing asynchronously (`preparingTurns = true`).
        let stalePartialTurns = MeetingPresentation.turns([
            .init(speaker: "sp1", startMs: 10_000, endMs: 60_000, text: "Minute one."),
            .init(speaker: "sp2", startMs: 65_000, endMs: 120_000, text: "Minute two."),
        ], gaps: [:], endsBoundedByAudio: false)
        let staleVisible = MeetingPresentation.foregroundTurns(in: stalePartialTurns, background: [])

        // Must NOT hand over or consume the minute-45 anchor against stale partial turns while preparing!
        #expect(!transition.publishedTurnsReadyForHandover(
            turns: stalePartialTurns,
            hasPublishedEntries: true,
            isTranscribing: false,
            preparingTurns: true
        ))
        let premature = transition.consumeAnchorForPublishedTurns(
            turns: stalePartialTurns,
            visibleTurns: staleVisible,
            background: [],
            isTranscribing: false,
            preparingTurns: true
        )
        #expect(premature == nil)
        #expect(transition.retainedSnapshot != nil)
        #expect(transition.anchorTimestampMs == min45)

        // Once final 0–50 min turns finish preparing (`preparingTurns = false`), terminal handover
        // retries and restores the reader to the minute-45 turn.
        let finalTurns = MeetingPresentation.turns([
            .init(speaker: "sp1", startMs: 10_000, endMs: 60_000, text: "Minute one."),
            .init(speaker: "sp2", startMs: 65_000, endMs: 120_000, text: "Minute two."),
            .init(speaker: "sp1", startMs: min45 - 500, endMs: min45 + 10_500, text: "Minute forty-five decision."),
            .init(speaker: "sp2", startMs: min50, endMs: min50 + 8_000, text: "Minute fifty wrap-up."),
        ], gaps: [:], endsBoundedByAudio: false)
        let finalVisible = MeetingPresentation.foregroundTurns(in: finalTurns, background: [])

        #expect(transition.publishedTurnsReadyForHandover(
            turns: finalTurns,
            hasPublishedEntries: true,
            isTranscribing: false,
            preparingTurns: false
        ))
        let restored = transition.consumeAnchorForPublishedTurns(
            turns: finalTurns,
            visibleTurns: finalVisible,
            background: [],
            isTranscribing: false,
            preparingTurns: false
        )
        #expect(restored == finalTurns[2].id)
        #expect(transition.retainedSnapshot == nil)
    }

    @Test func scrollingBackIntoPublishedPrefixPreservesLiveTailForLaterBookmarksUntilFullCoverage() {
        let min1: Int64 = 60_000
        let min45: Int64 = 45 * 60_000
        let min50: Int64 = 50 * 60_000
        let liveSegs = [
            LiveTranscriptSegment(key: "s1", trackId: "mic", startMs: min1, endMs: min1 + 15_000, text: "Minute one intro"),
            LiveTranscriptSegment(key: "s2", trackId: "mic", startMs: min45, endMs: min45 + 10_000, text: "Minute forty-five decision"),
            LiveTranscriptSegment(key: "s3", trackId: "mic", startMs: min50, endMs: min50 + 8_000, text: "Minute fifty wrap-up"),
        ]
        let liveSnapshot = LiveTranscriptSnapshot(revision: 3, segments: liveSegs, speakers: [:])

        let partialTurns = MeetingPresentation.turns([
            .init(speaker: "sp1", startMs: 10_000, endMs: 50_000, text: "Opening."),
            .init(speaker: "sp2", startMs: min1, endMs: min1 + 15_000, text: "Minute one intro."),
            .init(speaker: "sp1", startMs: 100_000, endMs: 120_000, text: "Minute two."),
        ], gaps: [:], endsBoundedByAudio: false)
        let partialVisible = MeetingPresentation.foregroundTurns(in: partialTurns, background: [])

        var transition = LiveTranscriptTransition()
        // Live transcript is displayed first while reader is at minute 45 (before partial turns exist).
        transition.update(
            meetingKey: "meeting-scroll-back",
            liveSnapshot: liveSnapshot,
            hasPublishedEntries: false,
            isLiveOrPreparing: true,
            followingLive: false,
            topVisibleTimestampMs: min45
        )
        #expect(transition.retainedSnapshot != nil)

        // 0–2 min partial turns arrive while reader is at minute 45: handover stays deferred.
        let deferredAt45 = transition.updateAndAttemptHandover(
            meetingKey: "meeting-scroll-back",
            liveSnapshot: liveSnapshot,
            turns: partialTurns,
            visibleTurns: partialVisible,
            hasPublishedEntries: true,
            background: [],
            isLiveOrPreparing: true,
            isTranscribing: true,
            preparingTurns: false,
            followingLive: false,
            topVisibleTimestampMs: min45
        )
        #expect(deferredAt45 == nil)
        #expect(transition.retainedSnapshot != nil)

        // Reader scrolls back into the published prefix (minute 1 / Marked Moments card at the top):
        // handover MUST stay deferred because partial turns do not yet cover the 50-minute live tail!
        // The retained live snapshot stays intact and the reading anchor updates to minute 1.
        let deferredAt1 = transition.updateAndAttemptHandover(
            meetingKey: "meeting-scroll-back",
            liveSnapshot: liveSnapshot,
            turns: partialTurns,
            visibleTurns: partialVisible,
            hasPublishedEntries: true,
            background: [],
            isLiveOrPreparing: true,
            isTranscribing: true,
            preparingTurns: false,
            followingLive: false,
            topVisibleTimestampMs: min1
        )
        #expect(deferredAt1 == nil)
        #expect(transition.retainedSnapshot != nil)
        #expect(transition.anchorTimestampMs == min1)
        let readyWhilePartial = transition.publishedTurnsReadyForHandover(
            turns: partialTurns,
            hasPublishedEntries: true,
            isTranscribing: true,
            preparingTurns: false
        )
        #expect(!readyWhilePartial)
        #expect(LiveTranscriptFind.searchSource(
            publishedTurnsReady: readyWhilePartial,
            hasPublishedTurns: !partialTurns.isEmpty,
            hasLiveSegments: !liveSnapshot.segments.isEmpty
        ) == .live)

        // Reader now activates a minute-45 bookmark from the Marked Moments card:
        // preview and reveal resolve from the retained live snapshot (minute-45 speech, NOT minute-2 fallback).
        let bookmarkMs: Int64 = min45 + 2_000
        let coveringLive = liveSnapshot.coveringSegment(at: bookmarkMs)
        #expect(coveringLive?.id == "mic:s2")
        #expect(coveringLive?.text == "Minute forty-five decision")
        transition.recordReadingAnchor(timestampMs: coveringLive!.startMs)
        #expect(transition.anchorTimestampMs == min45)

        // Once published turns catch up to cover the 50-minute live tail, handover triggers atomically
        // and restores the reader to the minute-45 published turn!
        let fullTurns = MeetingPresentation.turns([
            .init(speaker: "sp1", startMs: 10_000, endMs: 50_000, text: "Opening."),
            .init(speaker: "sp2", startMs: min1, endMs: min1 + 15_000, text: "Minute one intro."),
            .init(speaker: "sp1", startMs: min45, endMs: min45 + 10_000, text: "Minute forty-five decision."),
            .init(speaker: "sp2", startMs: min50, endMs: min50 + 8_000, text: "Minute fifty wrap-up."),
        ], gaps: [:], endsBoundedByAudio: false)
        let fullVisible = MeetingPresentation.foregroundTurns(in: fullTurns, background: [])
        let handedOverTurnID = transition.updateAndAttemptHandover(
            meetingKey: "meeting-scroll-back",
            liveSnapshot: liveSnapshot,
            turns: fullTurns,
            visibleTurns: fullVisible,
            hasPublishedEntries: true,
            background: [],
            isLiveOrPreparing: true,
            isTranscribing: true,
            preparingTurns: false,
            followingLive: false,
            topVisibleTimestampMs: min45
        )
        #expect(handedOverTurnID == fullTurns[2].id)
        #expect(transition.retainedSnapshot == nil)
        #expect(transition.publishedTurnsReadyForHandover(
            turns: fullTurns,
            hasPublishedEntries: true,
            isTranscribing: true,
            preparingTurns: false
        ))
    }

    @Test func markedMomentPreviewAndRevealUseLiveSourceWhileHandoverIsDeferred() {
        let min45: Int64 = 45 * 60_000
        let min50: Int64 = 50 * 60_000
        let liveSegs = [
            LiveTranscriptSegment(key: "s1", trackId: "mic", startMs: 60_000, endMs: 120_000, text: "Minute one opening"),
            LiveTranscriptSegment(key: "s2", trackId: "mic", startMs: min45, endMs: min45 + 10_000, text: "Minute forty-five launch vote"),
            LiveTranscriptSegment(key: "s3", trackId: "mic", startMs: min50, endMs: min50 + 8_000, text: "Minute fifty closing"),
        ]
        let liveSnapshot = LiveTranscriptSnapshot(revision: 3, segments: liveSegs, speakers: [:])

        var transition = LiveTranscriptTransition()
        transition.update(
            meetingKey: "meeting-moment-deferred",
            liveSnapshot: liveSnapshot,
            hasPublishedEntries: false,
            isLiveOrPreparing: true,
            followingLive: false,
            topVisibleTimestampMs: min45
        )

        // Partial published turns only cover 0–2 min; handover is deferred.
        let partialTurns = MeetingPresentation.turns([
            .init(speaker: "sp1", startMs: 60_000, endMs: 120_000, text: "Minute one opening."),
        ], gaps: [:], endsBoundedByAudio: false)
        let readyPartial = transition.publishedTurnsReadyForHandover(
            turns: partialTurns,
            hasPublishedEntries: true,
            isTranscribing: true,
            preparingTurns: false
        )
        #expect(!readyPartial)
        #expect(LiveTranscriptFind.searchSource(
            publishedTurnsReady: readyPartial,
            hasPublishedTurns: !partialTurns.isEmpty,
            hasLiveSegments: !liveSnapshot.segments.isEmpty
        ) == .live)

        // A minute-45 bookmark resolves its preview and covering row from the live snapshot
        // (minute-45 speech), NOT from the 0–2 min partial published turns.
        let bookmarkMs: Int64 = min45 + 3_000
        let coveringLive = liveSnapshot.coveringSegment(at: bookmarkMs)
        #expect(coveringLive?.id == "mic:s2")
        #expect(coveringLive?.text == "Minute forty-five launch vote")

        // Once 0–50 min published turns arrive, handover becomes ready and moments switch to published.
        let fullTurns = MeetingPresentation.turns([
            .init(speaker: "sp1", startMs: 60_000, endMs: 120_000, text: "Minute one opening."),
            .init(speaker: "sp1", startMs: min45 - 500, endMs: min45 + 10_500, text: "Minute forty-five launch vote."),
            .init(speaker: "sp1", startMs: min50, endMs: min50 + 8_000, text: "Minute fifty closing."),
        ], gaps: [:], endsBoundedByAudio: false)
        let readyFull = transition.publishedTurnsReadyForHandover(
            turns: fullTurns,
            hasPublishedEntries: true,
            isTranscribing: true,
            preparingTurns: false
        )
        #expect(readyFull)
        #expect(LiveTranscriptFind.searchSource(
            publishedTurnsReady: readyFull,
            hasPublishedTurns: !fullTurns.isEmpty,
            hasLiveSegments: !liveSnapshot.segments.isEmpty
        ) == .published)
    }

    @Test func reopeningPopulatedRecordingScrollsToInitialTailWithoutNewSegment() {
        // Reopening an ongoing recording whose live transcript already has cached segments:
        // no new segment arrives after mount, so initial-mount handling must scroll to the tail.
        let cachedTail = ActiveTranscriptTail.current(
            hasLiveTranscriptContent: true,
            lastLiveRowID: "mic:s42",
            isTranscribing: false,
            lastPublishedEntryID: nil
        )
        #expect(cachedTail == .liveSegment("mic:s42"))
        #expect(ActiveTranscriptTail.shouldScrollOnInitialMount(
            tail: cachedTail,
            followingLive: true,
            findVisible: false,
            hasPendingReveal: false
        ))
        // Do not override an explicit pending reveal or open Find bar.
        #expect(!ActiveTranscriptTail.shouldScrollOnInitialMount(
            tail: cachedTail,
            followingLive: true,
            findVisible: true,
            hasPendingReveal: false
        ))
        #expect(!ActiveTranscriptTail.shouldScrollOnInitialMount(
            tail: cachedTail,
            followingLive: true,
            findVisible: false,
            hasPendingReveal: true
        ))
        #expect(!ActiveTranscriptTail.shouldScrollOnInitialMount(
            tail: nil,
            followingLive: true,
            findVisible: false,
            hasPendingReveal: false
        ))
    }

    @Test func activatingFollowLiveWhileFindIsOpenClosesFindAndFollowsNextSegment() {
        let seg1 = ActiveTranscriptTail.liveSegment("mic:s1")
        let seg2 = ActiveTranscriptTail.liveSegment("mic:s2")
        let seg3 = ActiveTranscriptTail.liveSegment("mic:s3")

        // User scrolled up with Find open: pill is shown and updates do not auto-scroll.
        var findVisible = true
        var followingLive = false
        #expect(ActiveTranscriptTail.shouldShowFollowPill(tail: seg1, followingLive: followingLive))
        #expect(!ActiveTranscriptTail.shouldAutoScroll(
            from: seg1,
            to: seg2,
            followingLive: followingLive,
            findVisible: findVisible
        ))

        // Clicking Follow live closes Find and re-enables live following.
        ActiveTranscriptTail.activateFollowLive(findVisible: &findVisible, followingLive: &followingLive)
        #expect(!findVisible)
        #expect(followingLive)
        #expect(!ActiveTranscriptTail.shouldShowFollowPill(tail: seg2, followingLive: followingLive))

        // Next segment arrival now auto-scrolls smoothly into view!
        #expect(ActiveTranscriptTail.shouldAutoScroll(
            from: seg2,
            to: seg3,
            followingLive: followingLive,
            findVisible: findVisible
        ))
    }

    @Test func speakerListeningDisabledDuringTranscriptionAndEnabledWhenDone() {
        let transcribing = MeetingState(transcript: .running, etaMinutes: 2)
        let queued = MeetingState(transcript: .queued)
        let done = MeetingState(transcript: .done)

        #expect(!TranscribingPresentation.canListenToSpeakers(state: transcribing, canPlay: true, isQueuedOrActive: true))
        #expect(!TranscribingPresentation.canListenToSpeakers(state: queued, canPlay: true, isQueuedOrActive: false))
        #expect(!TranscribingPresentation.canListenToSpeakers(state: done, canPlay: true, isQueuedOrActive: true))
        #expect(TranscribingPresentation.canListenToSpeakers(state: done, canPlay: true, isQueuedOrActive: false))
        #expect(!TranscribingPresentation.canListenToSpeakers(state: done, canPlay: false, isQueuedOrActive: false))
    }
}
