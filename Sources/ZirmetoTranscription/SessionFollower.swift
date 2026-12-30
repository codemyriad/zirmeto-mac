// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import CryptoKit
import Darwin
import ZirmetoLibrary
import ZirmetoRecording
import ZirmetoWhistle

/// Read-only, capture-isolated incremental session follower for `transcribeWhileRecording` (D-1117 / D-1122).
///
/// Opens `session.json` and `track-*.wav` strictly read-only (`O_RDONLY | O_NOFOLLOW`),
/// carries `MeetingResampler`, `SileroInputHighPass`, `SpeechDetector`, and `SpeechGate` state
/// per track across incremental reads without re-decoding prefixes, schedules ready blocks fairly
/// across simultaneous tracks in earliest-session-time order, and writes closed segment results
/// to the private v2 snapshot and journal without ever acquiring `.transcription.lock`.
public final class SessionFollower {
    public struct Stats: Equatable, Sendable {
        public var tracksFollowed: Int = 0
        public var blocksDecoded: Int = 0
        public var segmentsClosed: Int = 0
        public var segmentsRecognized: Int = 0
        public var cacheHits: Int = 0
    }

    private final class TrackState {
        let id: String
        let url: URL
        let canonicalPath: String
        let order: Int
        let header: MeetingAudioDecoder.CanonicalWAVHeader
        var startOffsetMs: Double?
        var consumedFrames: Int = 0
        var committedFrames = 0
        var unavailable = false
        var lastGrowth: TimeInterval?
        var lastFrameQuiet = false
        var pendingSince: TimeInterval?
        var prefixHasher = SHA256()
        var resampler: MeetingResampler
        let detector: any SpeechProbabilityProvider
        var gate = SpeechGate()
        let scratch: SpeechScratch
        let stream: FileHandle
        var sampleCount: Int = 0
        var segments: [SpeechSegment] = []
        var pendingSegments: [SpeechSegment] = []
        var pendingSegmentHead: Int = 0
        var retryingHead = false
        // A pause during a CPU retry can delay display. Keep just the pending
        // preview so resuming does not keep loading the extra model.
        var pendingPreview: (key: String, entry: SegmentRecognitionCache.Entry)?
        var transferred = false
        var trackSpeaker: LiveSpeakerInfo
        var isMixedTrack: Bool
        var isVoiceMatchEligible: Bool
        struct AwaitingDiarizationSegment {
            let segmentId: String
            let startSample: Int
            let endSample: Int
        }
        var awaitingDiarization: [AwaitingDiarizationSegment] = []
        /// Segment IDs emitted on this track while it carried a Tier 2 `live-...` speaker ID,
        /// keyed by their current speaker ID so both returning-speaker merges and late Tier 1
        /// DOM participant names can reassign them in-place.
        var diarizedSegmentIdsBySpeaker: [String: [String]] = [:]

        var haloFrames: Int { header.sampleRate == 48000 ? 48 : 0 }
        var nextSessionTimeMs: Double {
            (startOffsetMs ?? 0.0) + Double(consumedFrames) * 1000.0 / Double(header.sampleRate)
        }
        var hasPendingSegments: Bool { pendingSegmentHead < pendingSegments.count }
        var nextPendingSegmentSessionTimeMs: Double? {
            guard hasPendingSegments else { return nil }
            return (startOffsetMs ?? 0.0) + Double(pendingSegments[pendingSegmentHead].startSample) * 1000.0 / 16000.0
        }

        func consumePendingSegment() {
            retryingHead = false
            pendingPreview = nil
            pendingSegmentHead += 1
            if pendingSegmentHead >= pendingSegments.count {
                pendingSince = nil
                pendingSegments.removeAll(keepingCapacity: true)
                pendingSegmentHead = 0
            }
        }

        init(
            id: String,
            url: URL,
            canonicalPath: String,
            order: Int,
            header: MeetingAudioDecoder.CanonicalWAVHeader,
            startOffsetMs: Double?,
            trackSpeaker: LiveSpeakerInfo,
            isMixedTrack: Bool,
            isVoiceMatchEligible: Bool,
            detector: any SpeechProbabilityProvider
        ) throws {
            self.id = id
            self.url = url
            self.canonicalPath = canonicalPath
            self.order = order
            self.header = header
            self.startOffsetMs = startOffsetMs
            self.trackSpeaker = trackSpeaker
            self.isMixedTrack = isMixedTrack
            self.isVoiceMatchEligible = isVoiceMatchEligible
            self.resampler = try MeetingResampler(rate: header.sampleRate)
            self.detector = detector
            self.detector.reset()
            self.scratch = try SpeechScratch()
            let mono = scratch.directory.appendingPathComponent("mono.f32")
            guard FileManager.default.createFile(atPath: mono.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
                throw TranscriptionFailure.audioFormat
            }
            self.stream = try FileHandle(forUpdating: mono)
        }

        deinit {
            if !transferred { try? stream.close() }
        }

        func readSegmentSamples(_ segment: SpeechSegment) throws -> [Float] {
            let count = segment.endSample - segment.startSample
            guard count > 0 && count <= 240512 else { throw TranscriptionFailure.audioFormat }
            try stream.seek(toOffset: UInt64(segment.startSample * 4))
            let data = try stream.read(upToCount: count * 4) ?? Data()
            guard data.count == count * 4 else { throw TranscriptionFailure.audioFormat }
            return data.withUnsafeBytes { bytes in
                (0..<count).map { bytes.loadUnaligned(fromByteOffset: $0 * 4, as: Float.self) }
            }
        }
    }

    public let directory: URL
    public let modelIdentity: String
    private let youLabel: String
    private let othersLabel: String
    private let makeDetector: () throws -> any SpeechProbabilityProvider
    private let recognize: ([Float]) throws -> WhistleTranscript
    private let diarizationCoordinator: LiveDiarizationCoordinator?
    private let onSegment: (@Sendable (LiveTranscriptSegment) -> Void)?
    private let onSpeakerUpdate: (@Sendable (LiveSpeakerInfo) -> Void)?
    private let onSegmentSpeakerReassignment: (@Sendable ([LiveSegmentSpeakerAssignment]) -> Void)?
    private let maxBlockFrames: Int

    private let condition = NSCondition()
    private enum StopRequest { case handoff, discard }
    private var stopRequest: StopRequest?
    // Read only with the condition held. Both ways of stopping end the live loop.
    private var cancelled: Bool { stopRequest != nil }
    private var paused = false
    private var sheddingLevel: LiveSheddingLevel = .full
    private var shedRequested = false
    private var resumeAfterPause = false
    private let backlog: LiveSpeechBacklog
    private var nextSpeakerTrack = 0
    private var deferredSpeakerResult: (track: TrackState, updates: [LiveSpeakerInfo])?

    public var speechDiagnostics: LiveSpeechDiagnostics {
        backlog.snapshot(resource: currentSheddingLevel)
    }

    private var tracks: [String: TrackState] = [:]
    private var trackColourSlots: [String: Int] = [:]
    private var nextTrackColourSlot: Int = 0
    private var cache: SegmentRecognitionCache.Store
    // Owned by the serial follower. A cache hit gives no evidence that the recognizer recovered.
    private var consecutiveFailedSegments = 0
    private static let backoff: [TimeInterval] = [5, 10, 20, 40, 60]
    private var suspendedUntil: TimeInterval? {
        didSet {
            if (oldValue == nil) != (suspendedUntil == nil) { backlog.setSuspended(suspendedUntil != nil) }
        }
    }
    private var recognitionSuspended: Bool { suspendedUntil != nil }
    private var retryOnNextPoll = false
    public private(set) var stats = Stats()

    public init(
        directory inputDirectory: URL,
        modelIdentity: String,
        maxBlockFrames: Int = 8192,
        youLabel: String = LibraryLocalization.shared.text("live.speaker.you"),
        othersLabel: String = LibraryLocalization.shared.text("live.speaker.others"),
        diarizationCoordinator: LiveDiarizationCoordinator? = nil,
        clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        makeDetector: @escaping () throws -> any SpeechProbabilityProvider,
        recognize: @escaping ([Float]) throws -> WhistleTranscript,
        onSegment: (@Sendable (LiveTranscriptSegment) -> Void)? = nil,
        onSpeakerUpdate: (@Sendable (LiveSpeakerInfo) -> Void)? = nil,
        onSegmentSpeakerReassignment: (@Sendable ([LiveSegmentSpeakerAssignment]) -> Void)? = nil
    ) throws {
        var info = stat()
        guard lstat(inputDirectory.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              let canonical = realpath(inputDirectory.path, nil) else {
            throw TranscriptionFailure.invalidMeeting
        }
        self.directory = URL(fileURLWithPath: String(cString: canonical), isDirectory: true)
        free(canonical)
        self.modelIdentity = modelIdentity
        self.youLabel = youLabel
        self.othersLabel = othersLabel
        self.diarizationCoordinator = diarizationCoordinator
        self.backlog = LiveSpeechBacklog(clock: clock)
        self.maxBlockFrames = max(512, maxBlockFrames)
        self.makeDetector = makeDetector
        self.recognize = recognize
        self.onSegment = onSegment
        self.onSpeakerUpdate = onSpeakerUpdate
        self.onSegmentSpeakerReassignment = onSegmentSpeakerReassignment
        self.cache = SegmentRecognitionCache.Store.load(directory: self.directory, modelIdentity: modelIdentity)
    }

    public var isCancelled: Bool {
        condition.lock()
        defer { condition.unlock() }
        return cancelled
    }

    public var isPaused: Bool {
        condition.lock()
        defer { condition.unlock() }
        return paused
    }

    public var currentSheddingLevel: LiveSheddingLevel {
        condition.lock()
        defer { condition.unlock() }
        return paused ? .paused : sheddingLevel
    }

    public func setSheddingLevel(_ level: LiveSheddingLevel) {
        condition.lock()
        sheddingLevel = level
        paused = (level == .paused)
        backlog.setPaused(paused)
        if paused { resumeAfterPause = true }
        if !level.allowsDiarization { shedRequested = true }
        condition.broadcast()
        condition.unlock()
    }

    public func pause() {
        setSheddingLevel(.paused)
    }

    public func resume() {
        condition.lock()
        paused = false
        backlog.setPaused(false)
        if sheddingLevel == .paused {
            sheddingLevel = .full
        }
        condition.broadcast()
        condition.unlock()
    }

    public func cancel() {
        stop(.discard)
    }

    /// The saved meeting can use a complete result from the call Stop is already waiting for.
    func stopForHandoff() {
        stop(.handoff)
    }

    private func stop(_ request: StopRequest) {
        condition.lock()
        // Once discarded, a later handoff cannot turn the result back into a cache write.
        if stopRequest != .discard { stopRequest = request }
        condition.broadcast()
        condition.unlock()
    }

    private var mayKeepRecognition: Bool {
        condition.lock()
        defer { condition.unlock() }
        return stopRequest != .discard
    }

    // A control callback must never wait for the coordinator lock held by a
    // native call. Apply the request on the follower, even after a rapid resume.
    private func applyRequestedShedding() {
        condition.lock()
        let requested = shedRequested
        shedRequested = false
        condition.unlock()
        if requested { diarizationCoordinator?.markShed() }
    }

    // On the worker, give a single failed call one normal poll interval.
    // After three failed spans, probe only fresh spans at increasing intervals.
    // Neither sleeping nor waiting for the engine ever touches the capture queue.
    func nextPollDelay(didWork: Bool, interval: TimeInterval) -> TimeInterval {
        if let suspendedUntil { return max(0, suspendedUntil - backlog.now) }
        return didWork && !retryOnNextPoll ? 0 : interval
    }

    private func readyForStep() -> Bool {
        condition.lock()
        defer { condition.unlock() }
        guard !cancelled && !paused else { return false }
        if resumeAfterPause {
            resumeAfterPause = false
            consecutiveFailedSegments = 0
        } else if let suspendedUntil, backlog.now < suspendedUntil {
            return false
        }
        suspendedUntil = nil
        retryOnNextPoll = false
        return true
    }

    /// Cancel and pause wake a sleeping worker immediately, even during backoff.
    public func runLoop(pollIntervalMs: Int = 100) {
        let interval = Double(max(10, pollIntervalMs)) / 1000.0
        while !isCancelled {
            condition.lock()
            while paused && !cancelled {
                condition.wait()
            }
            let shouldExit = cancelled
            condition.unlock()
            if shouldExit { break }

            let didWork: Bool
            do {
                didWork = try step()
            } catch {
                // Capture isolation: any transient/non-fatal read error never disturbs capture.
                // Stop if cancelled; otherwise retry on next poll tick.
                if isCancelled { break }
                didWork = false
            }
            let delay = nextPollDelay(didWork: didWork, interval: interval)
            if delay > 0 {
                condition.lock()
                if !cancelled && !paused && !resumeAfterPause {
                    _ = condition.wait(until: Date().addingTimeInterval(delay))
                }
                condition.unlock()
            }
        }
    }

    /// Performs one fair-scheduled block step across active tracks.
    /// Returns true for a block, recognition attempt or bounded speaker work.
    /// A suspended follower leaves the failed spans for Stop.
    @discardableResult
    public func step() throws -> Bool {
        guard readyForStep() else { return false }
        applyRequestedShedding()
        refreshManifest()
        if isCancelled || isPaused { return false }

        // Deliver an already finished call before new audio can age a waiting
        // line out of its window. Never replay a name saved before the pause.
        if let result = deferredSpeakerResult, let coordinator = diarizationCoordinator {
            deferredSpeakerResult = nil
            let current = coordinator.resumedUpdates(for: result.updates)
            publishSpeakerResult(current, for: result.track, using: coordinator)
            return true
        }

        // Find all tracks with committed physical frames beyond the FIR right-halo margin.
        var ready: [(state: TrackState, readableFrames: Int)] = []
        let now = backlog.now
        for state in tracks.values {
            guard let physicalFrames = physicalFrameCount(url: state.url, header: state.header) else {
                state.unavailable = true
                continue
            }
            state.unavailable = false
            if physicalFrames > state.committedFrames || state.lastGrowth == nil { state.lastGrowth = now }
            state.committedFrames = physicalFrames
            let readable = max(0, physicalFrames - state.haloFrames)
            if readable > state.consumedFrames {
                ready.append((state, readable))
            }
        }
        observeBacklog()
        if try drainPendingSegments() { return true }
        // Never start a second model call on the same input observation.
        // Re-read both tracks even when a catch-up window found no speakers.
        guard !ready.isEmpty else { return serviceSpeakerWork() }
        if isCancelled || isPaused { return false }

        // Fair scheduling: pick the ready track with the earliest session time (tie-break by manifest order).
        ready.sort { a, b in
            if a.state.nextSessionTimeMs != b.state.nextSessionTimeMs {
                return a.state.nextSessionTimeMs < b.state.nextSessionTimeMs
            }
            return a.state.order < b.state.order
        }
        let chosen = ready[0]
        let state = chosen.state
        let framesToRead = min(chosen.readableFrames - state.consumedFrames, maxBlockFrames)
        guard framesToRead > 0 else { return false }

        guard let rawBlock = readCommittedPCMBytes(
            url: state.url,
            header: state.header,
            fromFrame: state.consumedFrames,
            frameCount: framesToRead
        ) else { return false }

        let actualFrames = rawBlock.count / state.header.stride
        guard actualFrames > 0 else { return false }
        let exactBytes = actualFrames * state.header.stride
        let alignedBlock = rawBlock.count == exactBytes ? rawBlock : rawBlock.prefix(exactBytes)

        state.prefixHasher.update(data: alignedBlock)
        let mono = MeetingAudioDecoder.pcm16ToMonoFloat(Data(alignedBlock), channels: state.header.channels)
        let resampled = state.resampler.feed(mono, final: false)

        if !resampled.isEmpty {
            try state.stream.seekToEnd()
            try resampled.withUnsafeBytes { try state.stream.write(contentsOf: $0) }
            state.sampleCount += resampled.count
            let newlyClosed = try state.gate.feed(resampled) { frame in
                let probability = try state.detector.probability(frame)
                state.lastFrameQuiet = probability < 0.35
                return probability
            }
            state.segments.append(contentsOf: newlyClosed)
            stats.segmentsClosed += newlyClosed.count
            if !newlyClosed.isEmpty {
                state.pendingSince = state.pendingSince ?? backlog.now
                state.pendingSegments.append(contentsOf: newlyClosed)
            }
            if state.isMixedTrack, let diarizationCoordinator {
                diarizationCoordinator.stageSamples(resampled, for: state.id, resource: currentSheddingLevel)
                // A window can no longer reach older skipped lines. They keep
                // their track labels until final processing. Do not retry every
                // skipped line in the entire meeting on every later window.
                let earliest = diarizationCoordinator.earliestRetainedSample(for: state.id)
                if let first = state.awaitingDiarization.first, first.endSample <= earliest {
                    state.awaitingDiarization.removeAll { $0.endSample <= earliest }
                }
            }
        }

        state.consumedFrames += actualFrames
        stats.blocksDecoded += 1
        reportPending()
        observeBacklog()
        _ = try drainPendingSegments()
        return true
    }

    private func observeBacklog() {
        let now = backlog.now
        let readings = tracks.values.sorted { $0.order < $1.order }.map { state in
            let readable = max(0, state.committedFrames - state.haloFrames)
            let status: LiveSpeechDiagnostics.Track.State
            if state.unavailable { status = .stalled }
            else if readable > state.consumedFrames { status = .catchingUp }
            else if now - (state.lastGrowth ?? now) >= 2 { status = .stalled }
            else { status = state.lastFrameQuiet ? .quiet : .waiting }
            return LiveSpeechDiagnostics.Track(committedFrames: state.committedFrames, readableFrames: readable,
                                               consumedFrames: state.consumedFrames, sampleRate: state.header.sampleRate,
                                               state: status)
        }
        backlog.observe(readings)
    }

    private func reportPending() {
        let count = tracks.values.reduce(0) { $0 + $1.pendingSegments.count - $1.pendingSegmentHead }
        backlog.pending(count: count, since: tracks.values.compactMap(\.pendingSince).min())
    }

    private func serviceSpeakerWork() -> Bool {
        guard let coordinator = diarizationCoordinator, !isCancelled, !isPaused else { return false }
        for speaker in coordinator.refreshSavedVoices() { onSpeakerUpdate?(speaker) }
        let candidates = tracks.values.filter { $0.isMixedTrack || $0.isVoiceMatchEligible }
            .sorted { $0.order < $1.order }
        for offset in candidates.indices {
            let index = (nextSpeakerTrack + offset) % candidates.count
            let track = candidates[index]
            let level = speechDiagnostics.level
            guard !isCancelled, level.allowsDiarization else { return false }
            guard let updates = coordinator.serviceOneCall(for: track.id, level: level) else { continue }
            nextSpeakerTrack = index + 1
            applyRequestedShedding()
            // A pause during the call can otherwise lose the last assignment
            // permanently when no more samples arrive on this track.
            if !isCancelled {
                if isPaused { deferredSpeakerResult = (track, updates) }
                else { publishSpeakerResult(updates, for: track, using: coordinator) }
            }
            return true
        }
        return false
    }

    private func publishSpeakerResult(
        _ updates: [LiveSpeakerInfo], for track: TrackState, using coordinator: LiveDiarizationCoordinator
    ) {
        for speaker in updates { onSpeakerUpdate?(speaker) }
        if track.isMixedTrack {
            applySpeakerMerges(for: track, using: coordinator)
            reassignAwaitingSegments(for: track, using: coordinator)
        }
    }

    @discardableResult
    private func drainPendingSegments() throws -> Bool {
        var drainedAny = false
        while !isCancelled && !isPaused && !recognitionSuspended {
            var nextTrack: TrackState?
            var nextTimeMs = Double.infinity
            for state in tracks.values where state.hasPendingSegments {
                let timeMs = state.nextPendingSegmentSessionTimeMs ?? Double.infinity
                if let current = nextTrack {
                    if timeMs < nextTimeMs || (timeMs == nextTimeMs && state.order < current.order) {
                        nextTrack = state
                        nextTimeMs = timeMs
                    }
                } else {
                    nextTrack = state
                    nextTimeMs = timeMs
                }
            }
            guard let state = nextTrack else { break }
            let segment = state.pendingSegments[state.pendingSegmentHead]
            if try recognizeAndEmit(segment: segment, on: state) == .retryLater {
                // Yield between calls so a pressure change or Stop can preempt the one retry.
                return true
            }
            state.consumePendingSegment()
            reportPending()
            drainedAny = true
        }
        return drainedAny
    }

    private enum PendingDisposition { case advance, retryLater }

    private func recognizeAndEmit(segment: SpeechSegment, on state: TrackState) throws -> PendingDisposition {
        // A short read is not a recognition failure. Leave the cursor and retry budget untouched.
        let samples = try state.readSegmentSamples(segment)
        guard !isCancelled && !isPaused else { return .retryLater }
        let key: String
        let entry: SegmentRecognitionCache.Entry
        let cached = cache.probe(samples: samples)
        if let pending = state.pendingPreview, cached?.key == pending.key {
            key = pending.key
            entry = pending.entry
        } else if let cached, let hit = cached.entry {
            stats.cacheHits += 1
            key = cached.key
            entry = hit
        } else {
            // Stop or pause can arrive while we hash the samples.
            guard !isCancelled && !isPaused else { return .retryLater }
            let transcript: WhistleTranscript
            do {
                transcript = try backlog.decode(samples: samples.count) { try recognize(samples) }
            } catch {
                if isCancelled || isPaused { return .retryLater }
                if error is CancellationError { return .advance }
                if !state.retryingHead {
                    state.retryingHead = true
                    retryOnNextPoll = true
                    return .retryLater
                }
                // Only advance the live queue. state.segments and its exact PCM still go to Stop.
                consecutiveFailedSegments += 1
                if consecutiveFailedSegments >= 3 {
                    let index = min(consecutiveFailedSegments - 3, Self.backoff.count - 1)
                    suspendedUntil = backlog.now + Self.backoff[index]
                    diarizationCoordinator?.markShed()
                }
                return .advance
            }
            guard mayKeepRecognition else { return .advance }
            consecutiveFailedSegments = 0
            stats.segmentsRecognized += 1
            guard let derived = cached?.key,
                  let decoded = SegmentRecognitionCache.validated(transcript, sampleCount: samples.count)
            else { return .advance }
            key = derived
            entry = decoded
            if transcript.skipRecognitionCache == true {
                state.pendingPreview = (key, entry)
            } else {
                cache.record(key: key, entry: entry, in: directory)
            }
        }
        // Pause can defer delivery. A handoff can keep the cache entry but must never deliver a late line.
        guard !isCancelled && !isPaused else { return .retryLater }
        let startMs = Int64(((state.startOffsetMs ?? 0.0) + Double(segment.startSample) * 1000.0 / 16000.0).rounded())
        let endMs = max(startMs, Int64(((state.startOffsetMs ?? 0.0) + Double(segment.endSample) * 1000.0 / 16000.0).rounded()))
        // A saved voice may have been renamed or forgotten during the retry.
        // Single-speaker tracks do this inside appendSingleSpeakerVoiceSamples.
        if state.isMixedTrack, let diarizationCoordinator {
            for speaker in diarizationCoordinator.refreshSavedVoices() { onSpeakerUpdate?(speaker) }
        } else if state.isVoiceMatchEligible, let diarizationCoordinator {
            let updatedSpeakers = diarizationCoordinator.appendSingleSpeakerVoiceSamples(
                samples,
                for: state.id,
                speaker: state.trackSpeaker,
                sheddingLevel: max(.noVoiceMatch, currentSheddingLevel)
            )
            for speaker in updatedSpeakers {
                onSpeakerUpdate?(speaker)
            }
        }
        let diarizedSpeaker: LiveSpeakerInfo? = state.isMixedTrack
            ? diarizationCoordinator?.speakerForSegment(
                trackId: state.id,
                startSample: segment.startSample,
                endSample: segment.speechEndSample
            )
            : (state.isVoiceMatchEligible ? diarizationCoordinator?.singleSpeaker(for: state.id) : nil)
        guard !isCancelled else { return .advance }
        let emitted = emitLiveSegment(
            key: key, trackId: state.id, startMs: startMs, endMs: endMs,
            text: entry.text, speaker: diarizedSpeaker ?? state.trackSpeaker
        )
        if emitted, state.isMixedTrack, diarizationCoordinator != nil {
            let segId = "\(state.id):\(key)"
            if let diarizedSpeaker {
                state.diarizedSegmentIdsBySpeaker[diarizedSpeaker.id, default: []].append(segId)
            } else {
                state.awaitingDiarization.append(.init(
                    segmentId: segId,
                    startSample: segment.startSample,
                    endSample: segment.speechEndSample
                ))
            }
        }
        return .advance
    }

    /// Flushes any trailing un-diarized audio on mixed tracks (when not shed) and collects
    /// live diarization snapshots so Stop-time finalization can validate them via
    /// `LiveDiarizationBatchEquivalenceGate`.
    public func takeLiveDiarizationSnapshots() -> [String: LiveDiarizationSnapshot] {
        guard !recognitionSuspended, let diarizationCoordinator else { return [:] }
        applyRequestedShedding()
        let level = speechDiagnostics.level
        var result: [String: LiveDiarizationSnapshot] = [:]
        for state in tracks.values where state.isMixedTrack {
            // Stop hands incomplete windows to the verified offline pass. It must
            // never enqueue more model calls while draining a cancelled worker.
            if !isCancelled {
                let updates = diarizationCoordinator.flushTrack(state.id, sheddingLevel: level)
                publishSpeakerResult(updates, for: state, using: diarizationCoordinator)
            }
            if let snap = diarizationCoordinator.snapshot(for: state.id) {
                result[state.id] = snap
            }
        }
        return result
    }

    private func applySpeakerMerges(
        for state: TrackState,
        using coordinator: LiveDiarizationCoordinator
    ) {
        let merges = coordinator.drainSpeakerMerges(for: state.id)
        guard !merges.isEmpty else { return }
        var assignments: [LiveSegmentSpeakerAssignment] = []
        for merge in merges {
            guard let segmentIds = state.diarizedSegmentIdsBySpeaker.removeValue(forKey: merge.fromSpeakerId),
                  !segmentIds.isEmpty else { continue }
            state.diarizedSegmentIdsBySpeaker[merge.to.id, default: []].append(contentsOf: segmentIds)
            for segmentId in segmentIds {
                assignments.append(LiveSegmentSpeakerAssignment(segmentId: segmentId, speaker: merge.to))
            }
        }
        if !assignments.isEmpty {
            onSegmentSpeakerReassignment?(assignments)
        }
    }

    private func reassignAwaitingSegments(
        for state: TrackState,
        using coordinator: LiveDiarizationCoordinator
    ) {
        guard !state.awaitingDiarization.isEmpty else { return }
        var assignments: [LiveSegmentSpeakerAssignment] = []
        var remaining: [TrackState.AwaitingDiarizationSegment] = []
        remaining.reserveCapacity(state.awaitingDiarization.count)
        for pending in state.awaitingDiarization {
            if let speaker = coordinator.speakerForSegment(
                trackId: state.id,
                startSample: pending.startSample,
                endSample: pending.endSample
            ) {
                state.diarizedSegmentIdsBySpeaker[speaker.id, default: []].append(pending.segmentId)
                assignments.append(LiveSegmentSpeakerAssignment(segmentId: pending.segmentId, speaker: speaker))
            } else {
                remaining.append(pending)
            }
        }
        state.awaitingDiarization = remaining
        if !assignments.isEmpty {
            onSegmentSpeakerReassignment?(assignments)
        }
    }

    /// Transfers verified incremental track states to `MeetingTranscriber.run` for warm post-Stop handoff.
    /// Must be called after `runLoop()` has exited (after `cancel()`).
    public func takeVerifiedPrefixes() -> [String: PrecomputedTrackPrefix] {
        var result: [String: PrecomputedTrackPrefix] = [:]
        for (path, state) in tracks {
            guard !state.transferred, state.consumedFrames > 0 else { continue }
            state.transferred = true
            let digest = state.prefixHasher.finalize().map { String(format: "%02x", $0) }.joined()
            result[path] = PrecomputedTrackPrefix(
                url: state.url,
                header: state.header,
                consumedFrames: state.consumedFrames,
                wavPrefixSha256: digest,
                sampleCount: state.sampleCount,
                segments: state.segments,
                resampler: state.resampler,
                detector: state.detector,
                gate: state.gate,
                scratch: state.scratch,
                stream: state.stream
            )
        }
        tracks.removeAll()
        return result
    }

    @discardableResult
    private func emitLiveSegment(
        key: String,
        trackId: String,
        startMs: Int64,
        endMs: Int64,
        text: String,
        speaker: LiveSpeakerInfo?
    ) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        onSegment?(LiveTranscriptSegment(
            key: key,
            trackId: trackId,
            startMs: max(0, startMs),
            endMs: max(0, endMs),
            text: trimmed,
            speakerId: speaker?.id,
            speaker: speaker
        ))
        return true
    }

    private func refreshManifest() {
        let sessionURL = directory.appendingPathComponent("session.json")
        guard let data = try? WhistleIO.readRegular(sessionURL, maximum: 16 * 1024 * 1024),
              let manifest = try? RecordingLoader.decode(data) else {
            return
        }
        let dirPrefix = directory.path.hasSuffix("/") ? directory.path : directory.path + "/"
        for (order, track) in manifest.tracks.enumerated() {
            guard track.file == URL(fileURLWithPath: track.file).lastPathComponent,
                  !track.file.contains("/"), track.file != ".", track.file != "..",
                  track.file.lowercased().hasSuffix(".wav"),
                  (8_000...192_000).contains(track.sampleRate),
                  [1, 2].contains(track.channels) else { continue }
            let url = directory.appendingPathComponent(track.file)
            var info = stat()
            guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { continue }
            guard let canonicalPtr = realpath(url.path, nil) else { continue }
            let canonicalPath = String(cString: canonicalPtr)
            free(canonicalPtr)
            guard canonicalPath.hasPrefix(dirPrefix) else { continue }

            let isMixed = LiveSpeakerTrackResolver.isMixedAudioTrack(track, in: manifest)
            let isVoiceMatchEligible = LiveSpeakerTrackResolver.isSingleSpeakerVoiceMatchEligible(track, in: manifest)
            let baseResolved = LiveSpeakerTrackResolver.resolveTrackSpeaker(
                track: track,
                youLabel: youLabel,
                othersLabel: othersLabel,
                colourIndex: 0
            )
            let colourSlot: Int
            if let existingSlot = trackColourSlots[baseResolved.id] {
                colourSlot = existingSlot
            } else {
                colourSlot = nextTrackColourSlot
                nextTrackColourSlot += 1
                trackColourSlots[baseResolved.id] = colourSlot
            }
            let resolvedSpeaker = LiveSpeakerInfo(
                id: baseResolved.id,
                name: baseResolved.name,
                provenance: baseResolved.provenance,
                colourIndex: colourSlot,
                voiceId: baseResolved.voiceId
            )

            if let existing = tracks[canonicalPath] {
                if existing.startOffsetMs == nil, let offset = track.startOffsetMs {
                    existing.startOffsetMs = offset
                }
                let wasMixed = existing.isMixedTrack
                let wasVoiceMatchEligible = existing.isVoiceMatchEligible
                existing.isMixedTrack = isMixed
                existing.isVoiceMatchEligible = isVoiceMatchEligible
                if wasMixed && !isMixed {
                    existing.awaitingDiarization.removeAll()
                    diarizationCoordinator?.discardTrack(existing.id)
                    let allDiarizedIds = existing.diarizedSegmentIdsBySpeaker.values.flatMap { $0 }
                    if !allDiarizedIds.isEmpty {
                        let assignments = allDiarizedIds.map {
                            LiveSegmentSpeakerAssignment(segmentId: $0, speaker: resolvedSpeaker)
                        }
                        existing.diarizedSegmentIdsBySpeaker.removeAll()
                        onSegmentSpeakerReassignment?(assignments)
                    }
                } else if wasVoiceMatchEligible && !isVoiceMatchEligible {
                    diarizationCoordinator?.discardTrack(existing.id)
                }
                if existing.trackSpeaker != resolvedSpeaker {
                    existing.trackSpeaker = resolvedSpeaker
                    onSpeakerUpdate?(resolvedSpeaker)
                }
                continue
            }

            guard let header = readCanonicalWAVHeader(url: url),
                  header.sampleRate == track.sampleRate,
                  header.channels == track.channels else { continue }
            guard let detector = try? makeDetector(),
                  let state = try? TrackState(
                    id: track.id,
                    url: url,
                    canonicalPath: canonicalPath,
                    order: order,
                    header: header,
                    startOffsetMs: track.startOffsetMs,
                    trackSpeaker: resolvedSpeaker,
                    isMixedTrack: isMixed,
                    isVoiceMatchEligible: isVoiceMatchEligible,
                    detector: detector
                  ) else { continue }
            tracks[canonicalPath] = state
            stats.tracksFollowed = tracks.count
        }
    }

    private func readCanonicalWAVHeader(url: URL) -> MeetingAudioDecoder.CanonicalWAVHeader? {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size >= 44 else {
            close(fd); return nil
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 44) else { return nil }
        return MeetingAudioDecoder.parseCanonicalWAVHeader(data)
    }

    private func physicalFrameCount(url: URL, header: MeetingAudioDecoder.CanonicalWAVHeader) -> Int? {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size >= 44 else { return nil }
        return Int((UInt64(info.st_size) - 44) / UInt64(header.stride))
    }

    private func readCommittedPCMBytes(
        url: URL,
        header: MeetingAudioDecoder.CanonicalWAVHeader,
        fromFrame: Int,
        frameCount: Int
    ) -> Data? {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            close(fd); return nil
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        let byteOffset = UInt64(44) + UInt64(fromFrame) * UInt64(header.stride)
        let byteCount = frameCount * header.stride
        guard UInt64(info.st_size) >= byteOffset + UInt64(byteCount) else { return nil }
        do {
            try handle.seek(toOffset: byteOffset)
            return try handle.read(upToCount: byteCount)
        } catch {
            return nil
        }
    }
}

/// Manages one background utility-QoS `SessionFollower` thread and hands off verified track prefixes
/// to `MeetingTranscriber.run` inside a warm worker process (`zirmeto-whistle-worker` / `zirmeto-parakeet-worker`).
public final class SessionFollowerController: @unchecked Sendable {
    private final class RunnerBox: @unchecked Sendable {
        let follower: SessionFollower
        let done = DispatchSemaphore(value: 0)
        init(_ follower: SessionFollower) { self.follower = follower }
    }

    // Lifecycle commands are serialized by the worker. A diagnostics reader
    // can take a strong reference without waiting for a model call or Stop.
    private let activeLock = NSLock()
    private var runner: (meetingPath: String, box: RunnerBox)?
    private var active: (meetingPath: String, box: RunnerBox)? {
        get { activeLock.withLock { runner } }
        set { activeLock.withLock { runner = newValue } }
    }
    private var savedPrefixes: (meetingPath: String, prefixes: [String: PrecomputedTrackPrefix])?
    private var savedDiarizationSnapshots: (meetingPath: String, snapshots: [String: LiveDiarizationSnapshot])?

    public init() {}

    public var speechDiagnostics: LiveSpeechDiagnostics? { active?.box.follower.speechDiagnostics }

    public func start(
        directory: URL,
        modelIdentity: String,
        youLabel: String = LibraryLocalization.shared.text("live.speaker.you"),
        othersLabel: String = LibraryLocalization.shared.text("live.speaker.others"),
        diarizationCoordinator: LiveDiarizationCoordinator? = nil,
        makeDetector: @escaping @Sendable () throws -> any SpeechProbabilityProvider,
        recognize: @escaping @Sendable ([Float]) throws -> WhistleTranscript,
        onSegment: (@Sendable (LiveTranscriptSegment) -> Void)? = nil,
        onSpeakerUpdate: (@Sendable (LiveSpeakerInfo) -> Void)? = nil,
        onSegmentSpeakerReassignment: (@Sendable ([LiveSegmentSpeakerAssignment]) -> Void)? = nil
    ) throws {
        stop(savePrefixes: false)
        savedPrefixes = nil
        savedDiarizationSnapshots = nil
        let follower = try SessionFollower(
            directory: directory,
            modelIdentity: modelIdentity,
            youLabel: youLabel,
            othersLabel: othersLabel,
            diarizationCoordinator: diarizationCoordinator,
            makeDetector: makeDetector,
            recognize: recognize,
            onSegment: onSegment,
            onSpeakerUpdate: onSpeakerUpdate,
            onSegmentSpeakerReassignment: onSegmentSpeakerReassignment
        )
        let box = RunnerBox(follower)
        let thread = Thread {
            box.follower.runLoop(pollIntervalMs: 100)
            box.done.signal()
        }
        thread.qualityOfService = .utility
        thread.name = "zirmeto.session-follower"
        active = (follower.directory.path, box)
        thread.start()
    }

    public func setSheddingLevel(_ level: LiveSheddingLevel) {
        active?.box.follower.setSheddingLevel(level)
    }

    public func pause() {
        active?.box.follower.pause()
    }

    public func resume() {
        active?.box.follower.resume()
    }

    public func stop(savePrefixes: Bool) {
        guard let current = active else { return }
        active = nil
        if savePrefixes {
            current.box.follower.stopForHandoff()
        } else {
            current.box.follower.cancel()
        }
        // The final pass can open or remove the same work files immediately
        // after this returns. Finish any live append before handing them over.
        current.box.done.wait()
        if savePrefixes {
            let snapshots = current.box.follower.takeLiveDiarizationSnapshots()
            savedDiarizationSnapshots = snapshots.isEmpty ? nil : (current.meetingPath, snapshots)
            let prefixes = current.box.follower.takeVerifiedPrefixes()
            savedPrefixes = prefixes.isEmpty ? nil : (current.meetingPath, prefixes)
        } else {
            _ = current.box.follower.takeVerifiedPrefixes()
            savedPrefixes = nil
            savedDiarizationSnapshots = nil
        }
    }

    /// Returns any saved live diarization snapshots iff they belong to `directory`.
    public func takeDiarizationSnapshots(for directory: URL) -> [String: LiveDiarizationSnapshot] {
        defer { savedDiarizationSnapshots = nil }
        guard let saved = savedDiarizationSnapshots else { return [:] }
        let canonical = realpath(directory.path, nil).map { ptr -> String in
            defer { free(ptr) }
            return String(cString: ptr)
        } ?? directory.standardizedFileURL.path
        return saved.meetingPath == canonical ? saved.snapshots : [:]
    }

    /// Stops any active follower and returns verified prefixes iff they belong to `directory`.
    public func takePrefixes(for directory: URL) -> [String: PrecomputedTrackPrefix] {
        let canonical = realpath(directory.path, nil).map { ptr -> String in
            defer { free(ptr) }
            return String(cString: ptr)
        } ?? directory.standardizedFileURL.path
        stop(savePrefixes: active?.meetingPath == canonical)
        defer { savedPrefixes = nil }
        guard let saved = savedPrefixes, saved.meetingPath == canonical else { return [:] }
        return saved.prefixes
    }

    deinit {
        stop(savePrefixes: false)
    }
}
