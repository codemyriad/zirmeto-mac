// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import CryptoKit
import Darwin
import ZirmetoLibrary
import ZirmetoKit
import ZirmetoRecording
import ZirmetoWhistle

/// Persists per-model EMA whole-job transcription speed (`processing.speed.<model>`) in wall-seconds
/// per audio-second (including planning, ASR, and diarization) so ETA is available immediately at
/// queue/start time rather than showing `"—"` until planning finishes.
public enum TranscriptionSpeedStore {
    public static let emaAlpha: Double = 0.3
    public static let minSampleAudioSeconds: Double = 5.0
    public static let minSpeed: Double = 0.01
    public static let maxSpeed: Double = 10.0
    public static let diarizationOverhead: Double = 0.05

    public static func key(for model: String) -> String {
        "processing.speed.\(model)"
    }

    public static func defaultInitialETA(for model: String, hasDiarization: Bool = false) -> Double {
        let base: Double
        switch model {
        case "whistle": base = 0.15
        case "cohere-nano": base = 0.25
        case "parakeet": base = 0.3
        default: base = 0.25
        }
        return base + (hasDiarization ? diarizationOverhead : 0.0)
    }

    public static func persistedSpeed(for model: String, defaults: UserDefaults) -> Double? {
        guard !model.isEmpty,
              let number = defaults.object(forKey: key(for: model)) as? NSNumber else { return nil }
        let value = number.doubleValue
        guard value.isFinite, value >= minSpeed, value <= maxSpeed else { return nil }
        return value
    }

    public static func initialETA(for model: String, hasDiarization: Bool = false, defaults: UserDefaults) -> Double {
        if let persisted = persistedSpeed(for: model, defaults: defaults) {
            return persisted
        }
        return defaultInitialETA(for: model, hasDiarization: hasDiarization)
    }

    @discardableResult
    public static func recordJob(
        model: String,
        audioDurationSeconds: Double,
        wallElapsedSeconds: Double,
        defaults: UserDefaults
    ) -> Double? {
        guard !model.isEmpty,
              audioDurationSeconds.isFinite,
              wallElapsedSeconds.isFinite,
              audioDurationSeconds >= minSampleAudioSeconds,
              wallElapsedSeconds > 0 else { return nil }
        let observed = min(maxSpeed, max(minSpeed, wallElapsedSeconds / audioDurationSeconds))
        let updated: Double
        if let previous = persistedSpeed(for: model, defaults: defaults) {
            updated = (1.0 - emaAlpha) * previous + emaAlpha * observed
        } else {
            updated = observed
        }
        defaults.set(updated, forKey: key(for: model))
        return updated
    }

    public static func estimatedMinutes(durationMs: Int64?, secondsPerAudioSecond: Double) -> Int64? {
        guard let durationMs, durationMs > Int64(0),
              secondsPerAudioSecond.isFinite, secondsPerAudioSecond > 0 else { return nil }
        let estimatedSeconds = (Double(durationMs) / 1000.0) * secondsPerAudioSecond
        if estimatedSeconds < 60.0 {
            return Int64(0)
        }
        return Int64(ceil(estimatedSeconds / 60.0))
    }
}

public enum MeetingTranscriber {
    /// Cadence for coalescing running `transcript.json` + `meeting.json` publishes so long meetings
    /// do not re-sort and fsync on every VAD segment. The first segment publishes immediately and
    /// completion (`status == "done"`) always flushes unconditionally.
    public struct RunningPublishThrottle: Sendable, Equatable {
        public var minIntervalSeconds: Double
        public var maxSegments: Int

        public init(minIntervalSeconds: Double = 2.0, maxSegments: Int = 16) {
            self.minIntervalSeconds = max(0, minIntervalSeconds)
            self.maxSegments = max(1, maxSegments)
        }
    }

    struct RunningPublishCoalescer: Sendable {
        let throttle: RunningPublishThrottle
        private var publishedFirstSegment = false
        private var pendingSegments = 0
        private var lastPublishTime: Double?

        init(throttle: RunningPublishThrottle = .init()) {
            self.throttle = throttle
        }

        mutating func recordBaselinePublish(at now: Double) {
            lastPublishTime = now
            pendingSegments = 0
        }

        mutating func shouldPublishSegment(at now: Double) -> Bool {
            pendingSegments += 1
            if !publishedFirstSegment {
                publishedFirstSegment = true
                pendingSegments = 0
                lastPublishTime = now
                return true
            }
            let elapsed = lastPublishTime.map { now - $0 } ?? throttle.minIntervalSeconds
            if pendingSegments >= throttle.maxSegments || elapsed >= throttle.minIntervalSeconds {
                pendingSegments = 0
                lastPublishTime = now
                return true
            }
            return false
        }

        mutating func shouldPublishTrackBoundary(at now: Double) -> Bool {
            guard pendingSegments > 0 else { return false }
            let elapsed = lastPublishTime.map { now - $0 } ?? throttle.minIntervalSeconds
            if pendingSegments >= throttle.maxSegments || elapsed >= throttle.minIntervalSeconds {
                pendingSegments = 0
                lastPublishTime = now
                return true
            }
            return false
        }
    }
    /// Controls whether offline speaker diarization overlaps with ASR on a background queue.
    public enum DiarizationConcurrency: Sendable, Equatable {
        /// Overlap offline diarization with ASR when ASR runs on Metal GPU (`cohere-nano`),
        /// avoiding CPU contention with CPU-heavy ASR backends (`parakeet`, `whistle`).
        case automatic
        /// Always overlap eligible offline diarization with ASR on a background queue.
        case concurrent
        /// Always run offline diarization sequentially after ASR.
        case sequential

        func shouldOverlap(model: String, cohereProfile: CohereFinalProfile?) -> Bool {
            switch self {
            case .concurrent:
                return true
            case .sequential:
                return false
            case .automatic:
                return model == "cohere-nano" || cohereProfile != nil
            }
        }
    }

    /// Maximum total bytes of decoded 16 kHz float32 track scratch retained across planning -> ASR -> Step 3b.
    /// Holds ~4.6 hours of mono float32 audio so normal multi-track meetings decode each track once,
    /// while bounding temporary disk usage on extreme multi-hour many-track sessions.
    public static let defaultMaxRetainedScratchBytes = 1 << 30

    private enum GroupDiarizationOutcome: Sendable {
        case success(turns: [D24Diarization.Turn], reusedLive: Bool, inputSHA256: String?)
        case failure
    }

    private static func resolveGroupDiarization(
        groupId: String,
        groupBuffer: D24Diarization.GroupPCMBuffer,
        snapshot: LiveDiarizationSnapshot?,
        diarizer: any LiveDiarizerBackend,
        config: LiveDiarizationConfig,
        modelParams: D24Diarization.SpeakerTurnsDocument.Params,
        existingTurnsDoc: D24Diarization.SpeakerTurnsDocument?,
        onPartialProgress: @escaping @Sendable (_ doneChunks: Int32, _ totalChunks: Int32) -> Void
    ) -> GroupDiarizationOutcome {
        do {
            var cachedSHA256: String?
            func resolveInputSHA256() throws -> String {
                if let cachedSHA256 { return cachedSHA256 }
                let digest = try groupBuffer.pcmSha256()
                cachedSHA256 = digest
                return digest
            }

            let turns: [D24Diarization.Turn]
            let reusedLive: Bool

            var matchedCachedTurns: [D24Diarization.Turn]?
            if let cachedDoc = existingTurnsDoc,
               cachedDoc.model == diarizer.modelIdentity,
               cachedDoc.params == modelParams {
                let candidates = cachedDoc.groups.filter {
                    $0.id == groupId && $0.durationMs == groupBuffer.durationMs && $0.inputSHA256 != nil
                }
                if !candidates.isEmpty {
                    let sha = try resolveInputSHA256()
                    if let cachedGroup = candidates.first(where: { $0.inputSHA256 == sha }) {
                        matchedCachedTurns = D24Diarization.sortTurns(cachedGroup.turns)
                    }
                }
            }

            if let matchedCachedTurns {
                turns = matchedCachedTurns
                reusedLive = false
            } else {
                let resolved = try LiveDiarizationBatchEquivalenceGate.resolveFinalSpans(
                    snapshot: snapshot,
                    expectedModelIdentity: diarizer.modelIdentity,
                    expectedConfig: config,
                    groupedPCMSampleCount: groupBuffer.sampleCount,
                    computePCMSha256: { try resolveInputSHA256() },
                    runOffline: {
                        try groupBuffer.withMappedSamples { buffer in
                            try diarizer.diarize(samples: buffer, onProgress: onPartialProgress)
                        }
                    }
                )
                turns = D24Diarization.normalizeSpans(resolved.spans, durationMs: groupBuffer.durationMs)
                reusedLive = resolved.reusedLive
            }

            // Skip `pcmSha256()` when no turns were produced and no cache/live-snapshot check needed it.
            let inputSHA256: String? = turns.isEmpty ? nil : try resolveInputSHA256()
            return .success(turns: turns, reusedLive: reusedLive, inputSHA256: inputSHA256)
        } catch {
            return .failure
        }
    }

    private final class ConcurrentDiarizationRunner: @unchecked Sendable {
        struct Job: @unchecked Sendable {
            let groupId: String
            let groupBuffer: D24Diarization.GroupPCMBuffer
            let snapshot: LiveDiarizationSnapshot?
            let groupSpanMs: Int64
        }

        private let lock = NSLock()
        private var cancelled = false
        private var inSpeakerStage = false
        private var completedBaseMs: Int64 = 0
        private var latestReportedMs: Int64 = 0
        private var results: [String: GroupDiarizationOutcome] = [:]
        private let group = DispatchGroup()
        private let onSpeakerProgress: @Sendable (Int64) -> Void

        init(
            jobs: [Job],
            diarizer: any LiveDiarizerBackend,
            config: LiveDiarizationConfig,
            existingTurnsDoc: D24Diarization.SpeakerTurnsDocument?,
            onSpeakerProgress: @escaping @Sendable (Int64) -> Void
        ) {
            self.onSpeakerProgress = onSpeakerProgress
            let modelParams = D24Diarization.SpeakerTurnsDocument.Params(
                minDurationOn: Double(config.minDurationOnSeconds),
                minDurationOff: Double(config.minDurationOffSeconds)
            )
            let queue = DispatchQueue(label: "dev.zirmeto.transcription.diarization", qos: .userInitiated)
            group.enter()
            queue.async { [self] in
                defer { self.group.leave() }
                for job in jobs {
                    if self.isCancelled() { return }
                    let baseMs = self.lock.withLock { self.completedBaseMs }
                    let outcome = MeetingTranscriber.resolveGroupDiarization(
                        groupId: job.groupId,
                        groupBuffer: job.groupBuffer,
                        snapshot: job.snapshot,
                        diarizer: diarizer,
                        config: config,
                        modelParams: modelParams,
                        existingTurnsDoc: existingTurnsDoc,
                        onPartialProgress: { doneChunks, totalChunks in
                            guard totalChunks > 0, job.groupSpanMs > Int64(0) else { return }
                            let ratio = min(1.0, max(0.0, Double(doneChunks) / Double(totalChunks)))
                            let partialMs = Int64((ratio * Double(job.groupSpanMs)).rounded())
                            self.recordProgress(baseMs + partialMs)
                        }
                    )
                    self.lock.withLock {
                        self.results[job.groupId] = outcome
                        self.completedBaseMs = baseMs + job.groupSpanMs
                        if self.completedBaseMs > self.latestReportedMs {
                            self.latestReportedMs = self.completedBaseMs
                        }
                        if self.inSpeakerStage {
                            self.onSpeakerProgress(self.latestReportedMs)
                        }
                    }
                }
            }
        }

        private func isCancelled() -> Bool {
            lock.withLock { cancelled }
        }

        private func recordProgress(_ ms: Int64) {
            lock.withLock {
                if ms > latestReportedMs {
                    latestReportedMs = ms
                }
                if inSpeakerStage {
                    onSpeakerProgress(latestReportedMs)
                }
            }
        }

        func enterSpeakerStage() {
            lock.withLock {
                inSpeakerStage = true
                onSpeakerProgress(latestReportedMs)
            }
        }

        func waitAndCollect() -> [String: GroupDiarizationOutcome] {
            group.wait()
            return lock.withLock { results }
        }

        func cancelAndWait() {
            lock.withLock { cancelled = true }
            group.wait()
        }
    }

    /// Configuration and runtime backends for Stop-time speaker separation (D118 / D-1369).
    /// When provided, `MeetingTranscriber.run` validates any live diarization snapshot via
    /// `LiveDiarizationBatchEquivalenceGate` (reusing it only on exact batch equivalence) and
    /// otherwise runs standard offline diarization while preserving valid ASR cache entries.
    public struct FinalDiarizationContext: Sendable {
        public let diarizer: any LiveDiarizerBackend
        public let config: LiveDiarizationConfig
        public let voiceBackend: (any LiveVoiceEmbeddingBackend)?
        public let savedVoices: [SavedVoice]
        public let voicesDirectory: URL?
        public let liveSnapshots: [String: LiveDiarizationSnapshot]

        public init(
            diarizer: any LiveDiarizerBackend,
            config: LiveDiarizationConfig = LiveDiarizationConfig(),
            voiceBackend: (any LiveVoiceEmbeddingBackend)? = nil,
            savedVoices: [SavedVoice] = [],
            voicesDirectory: URL? = nil,
            liveSnapshots: [String: LiveDiarizationSnapshot] = [:]
        ) {
            self.diarizer = diarizer
            self.config = config
            self.voiceBackend = voiceBackend
            self.savedVoices = savedVoices
            self.voicesDirectory = voicesDirectory
            self.liveSnapshots = liveSnapshots
        }

        /// Returns the current saved-voice profiles, re-reading `voicesDirectory` on demand
        /// so renames or forgets made during a long recording are always respected at finalization.
        public func currentSavedVoices() -> [SavedVoice] {
            if let voicesDirectory {
                return SavedVoicesStore.readVoicesReadOnly(directory: voicesDirectory)
            }
            return savedVoices
        }
    }

    public enum AttemptPrecheck: Sendable, Equatable {
        case eligible
        case alreadySettled
        case lockContended
    }
    private static func withNonBlockingTranscriptionLock<T>(directory inputDirectory: URL, body: (URL) throws -> T) throws -> AttemptPrecheckResult<T> {
        var folderInfo = stat()
        guard lstat(inputDirectory.path, &folderInfo) == 0, folderInfo.st_mode & S_IFMT == S_IFDIR,
              let canonical = realpath(inputDirectory.path, nil) else { return .missing }
        let directory = URL(fileURLWithPath: String(cString: canonical), isDirectory: true); free(canonical)
        let lockFD = open(directory.appendingPathComponent(".transcription.lock").path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard lockFD >= 0 else { return .missing }
        defer { close(lockFD) }
        if flock(lockFD, LOCK_EX | LOCK_NB) != 0 {
            if errno == EWOULDBLOCK || errno == EAGAIN { return .contended }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { flock(lockFD, LOCK_UN) }
        return .acquired(try body(directory))
    }
    private enum AttemptPrecheckResult<T> {
        case acquired(T)
        case contended
        case missing
    }
    public static func setStatus(directory: URL, id: UUID, status: String, etaMinutes: Int64? = nil) throws {
        var clearCache = false
        try MeetingMetadataWriter(directory: directory, id: id).transaction { metadata in
            var transcript = metadata["transcript"] as! [String:Any]
            if status == "queued", (transcript["status"] as? String) == "failed" {
                // Retry is a fresh recognition, not a resume of failed output.
                transcript["reference"] = NSNull()
                clearCache = true
            }
            // D67.2: a failed write-down references no words. Its partial transcript.json stays in the
            // folder, unreferenced, so no reader (or a published copy) shows partial words as stored.
            if status == "failed" { transcript["reference"] = NSNull() }
            if status != "none" { transcript.removeValue(forKey: "paused") }
            transcript["status"] = status; metadata["transcript"] = transcript
            if (status == "queued" || status == "running"), let etaMinutes, etaMinutes >= Int64(0) {
                metadata["etaMinutes"] = etaMinutes
            } else {
                metadata["etaMinutes"] = NSNull()
            }
            metadata["error"] = status == "failed" ? ["id":"transcribe-failed", "action":"Try again"] : NSNull()
        }
        if clearCache { SegmentRecognitionCache.Store.remove(in: directory) }
    }
    /// Prepares a pending queue entry without clobbering a transcript completed or paused elsewhere.
    public static func queueIfEligible(directory: URL, id: UUID, automatic: Bool, explicitRetry: Bool, initialETAMinutes: Int64? = nil) throws -> Bool {
        var eligible = false
        var clearCache = false
        try MeetingMetadataWriter(directory: directory, id: id).transaction(skippingUnchanged: true) { metadata in
            guard var transcript = metadata["transcript"] as? [String:Any],
                  let status = transcript["status"] as? String else { return }
            let isPaused = transcript["paused"] as? Bool == true
            if status == "queued" || status == "running" {
                eligible = !(automatic && isPaused)
                return
            }
            if status == "done" {
                guard explicitRetry, !automatic else { return }
                clearCache = true
            } else if status == "failed" {
                guard explicitRetry, !automatic else { return }
                transcript["reference"] = NSNull()
                clearCache = true
            } else if status == "none" {
                if automatic && isPaused { return }
            } else {
                return
            }
            transcript.removeValue(forKey: "paused")
            transcript["status"] = "queued"
            metadata["transcript"] = transcript
            if let initialETAMinutes, initialETAMinutes >= Int64(0) {
                metadata["etaMinutes"] = initialETAMinutes
            } else {
                metadata["etaMinutes"] = NSNull()
            }
            metadata["error"] = NSNull()
            eligible = true
        }
        if clearCache { SegmentRecognitionCache.Store.remove(in: directory) }
        return eligible
    }
    /// Revalidates eligibility under `.transcription.lock` before spawning a worker.
    public static func precheckAttempt(directory inputDirectory: URL) throws -> AttemptPrecheck {
        switch try withNonBlockingTranscriptionLock(directory: inputDirectory, body: { directory -> Bool in
            let scanner = LibraryScanner(root: directory.deletingLastPathComponent())
            // Read only this folder: the wait must not grow with the rest of the Library.
            guard let meeting = scanner.meeting(at: directory),
                  !meeting.metadataReadOnly, meeting.state.lifecycle == .saved, !meeting.audioFiles.isEmpty,
                  !meeting.transcriptPaused,
                  [.none,.queued,.running,.failed].contains(meeting.state.transcript) else { return false }
            return true
        }) {
        case .acquired(let ok): return ok ? .eligible : .alreadySettled
        case .contended: return .lockContended
        case .missing: return .alreadySettled
        }
    }
    /// Marks a failed worker attempt only if no other process owns the lock or already settled the transcript.
    @discardableResult
    public static func failAttemptIfOwnedAndUnsettled(directory inputDirectory: URL, id: UUID) throws -> AttemptPrecheck {
        switch try withNonBlockingTranscriptionLock(directory: inputDirectory, body: { directory -> Bool in
            var markedFailed = false
            try failAttemptUnderHeldLock(directory: directory, id: id, markedFailed: &markedFailed)
            return markedFailed
        }) {
        case .acquired(let marked): return marked ? .eligible : .alreadySettled
        case .contended: return .lockContended
        case .missing: return .alreadySettled
        }
    }
    private static func failAttemptUnderHeldLock(directory: URL, id: UUID, markedFailed: inout Bool) throws {
        try MeetingMetadataWriter(directory: directory, id: id).transaction(skippingUnchanged: true) { metadata in
            guard var transcript = metadata["transcript"] as? [String:Any],
                  let status = transcript["status"] as? String,
                  ["none","queued","running"].contains(status),
                  transcript["paused"] as? Bool != true else { return }
            transcript["reference"] = NSNull()
            transcript["status"] = "failed"
            metadata["transcript"] = transcript
            metadata["etaMinutes"] = NSNull()
            metadata["error"] = ["id":"transcribe-failed", "action":"Try again"]
            markedFailed = true
        }
    }
    public static func pauseForResume(directory: URL, id: UUID) throws {
        _ = try withNonBlockingTranscriptionLock(directory: directory) { canonical in
            try MeetingMetadataWriter(directory: canonical, id: id).transaction(skippingUnchanged: true) { metadata in
                guard var transcript = metadata["transcript"] as? [String:Any],
                      let status = transcript["status"] as? String,
                      ["queued","running"].contains(status),
                      transcript["paused"] as? Bool != true else { return }
                transcript.removeValue(forKey: "paused")
                transcript["status"] = "queued"; metadata["transcript"] = transcript
                metadata["etaMinutes"] = NSNull(); metadata["error"] = NSNull()
            }
        }
    }
    /// D-1666: Keeps an unsettled queued/running meeting in unpaused `queued` state (clearing
    /// `paused`, `etaMinutes`, and `error`) when no speech model is installed so it is never
    /// marked `.failed`, waits behind the readiness gate while `!speechReady`, and resumes
    /// automatically once setup completes — including received recordings and explicitly
    /// queued own recordings in record-only mode.
    public static func revertToWaitingIfOwnedAndUnsettled(directory: URL, id: UUID) throws {
        _ = try withNonBlockingTranscriptionLock(directory: directory) { canonical in
            try MeetingMetadataWriter(directory: canonical, id: id).transaction(skippingUnchanged: true) { metadata in
                guard var transcript = metadata["transcript"] as? [String: Any],
                      let status = transcript["status"] as? String,
                      ["queued", "running"].contains(status),
                      transcript["paused"] as? Bool != true else { return }
                transcript.removeValue(forKey: "paused")
                transcript["status"] = "queued"
                metadata["transcript"] = transcript
                metadata["etaMinutes"] = NSNull()
                metadata["error"] = NSNull()
            }
        }
    }
    @discardableResult
    public static func stopForUser(directory: URL, id: UUID) throws -> Int64? {
        var stoppedRevision: Int64?
        try MeetingMetadataWriter(directory:directory,id:id).transaction(skippingUnchanged:true) { metadata in
            guard var transcript = metadata["transcript"] as? [String:Any],
                  let status = transcript["status"] as? String, ["none","queued","running"].contains(status) else { return }
            transcript["status"] = "none"; transcript["paused"] = true
            metadata["transcript"] = transcript
            metadata["etaMinutes"] = NSNull(); metadata["error"] = NSNull()
            stoppedRevision = (metadata["revision"] as? NSNumber)?.int64Value ?? 0
        }
        return stoppedRevision
    }
    /// One worker owns a meeting lock through both segmentation and recognition.
    /// Capture-owned session/audio files are only opened for reading.
    /// G11: one recognized range's word times, relative to its audio, clamped to that audio.
    /// A word starting past the end, or crossing it, keeps its text and ends at the end; it is
    /// never dropped. Non-finite, negative or reversed times are a recognizer failure.
    /// D55 (M9): the one placement at 16 kHz, the session sample where a track's recognizer input
    /// starts; an unknown offset is placed at 0 (and flagged as offsetsAssumedZero).
    static func placedStart(offsetMs: Double?) -> Int { Int(TrackPlacement.frame(ms:offsetMs ?? 0,rate:16000)) }
    /// Session milliseconds of a track-local 16 kHz sample (word times add the segment start here,
    /// and each word's start inside the segment in clamped).
    struct DiarizedSpeakerMetadata {
        let name: String?
        let provenance: String
        let voiceSource: D24Diarization.VoiceSource
    }

    static func updatedSpeakerMetadata(existing: [[String: Any]], tracks: [TranscriptSpeaker],
                                       ordered: [LibraryTranscriptItem], status: String,
                                       uiLanguage: ZirmetoLanguage,
                                       diarizedSpeakers: [String: DiarizedSpeakerMetadata] = [:],
                                       recognisedSpeakers: [String: String] = [:],
                                       diarizedGroups: Set<String> = [],
                                       conclusivelySplitGroups: Set<String> = []) -> [[String: Any]] {
        updatedSpeakerMetadataWithInvalidations(
            existing: existing,
            tracks: tracks,
            ordered: ordered,
            status: status,
            uiLanguage: uiLanguage,
            diarizedSpeakers: diarizedSpeakers,
            recognisedSpeakers: recognisedSpeakers,
            diarizedGroups: diarizedGroups,
            conclusivelySplitGroups: conclusivelySplitGroups
        ).speakers
    }

    static func updatedSpeakerMetadataWithInvalidations(
        existing: [[String: Any]],
        tracks: [TranscriptSpeaker],
        ordered: [LibraryTranscriptItem],
        status: String,
        uiLanguage: ZirmetoLanguage,
        diarizedSpeakers: [String: DiarizedSpeakerMetadata] = [:],
        recognisedSpeakers: [String: String] = [:],
        diarizedGroups: Set<String> = [],
        conclusivelySplitGroups: Set<String> = []
    ) -> (speakers: [[String: Any]], invalidatedVoiceIDs: Set<String>) {
        let spokenIDs = Set(ordered.map(\.speaker))
        var invalidatedVoiceIDs = Set<String>()
        var speakers = status == "done" && (!conclusivelySplitGroups.isEmpty || !diarizedGroups.isEmpty)
            ? existing.filter { entry in
                guard let id = entry["id"] as? String else { return true }
                if conclusivelySplitGroups.contains(id),
                   !spokenIDs.contains(id),
                   (entry["provenance"] as? String) != "user" {
                    return false
                }
                // D56: Drop stale `<group>~<n>` entries from prior diarization runs of any
                // group that was re-diarized in this attempt and no longer produces that ID.
                if let tildeIndex = id.firstIndex(of: "~") {
                    let parentGroup = String(id[..<tildeIndex])
                    if diarizedGroups.contains(parentGroup), diarizedSpeakers[id] == nil {
                        invalidatedVoiceIDs.insert(id)
                        return false
                    }
                }
                return true
            }
            : existing
        var usedSlots = Set<Int>()
        for entry in speakers {
            if let slot = entry["colourIndex"] as? Int, slot >= 0 { usedSlots.insert(slot) }
        }
        func nextFreeSlot() -> Int {
            var candidate = 0
            while usedSlots.contains(candidate) { candidate += 1 }
            usedSlots.insert(candidate)
            return candidate
        }
        func plannedSpeaker(for id: String) -> TranscriptSpeaker? {
            tracks.first(where: { $0.id == id && $0.name != nil }) ?? tracks.first(where: { $0.id == id })
        }
        func applyPlannedName(_ entry: inout [String: Any], planned: TranscriptSpeaker) {
            guard let plannedName = planned.name else { return }
            let previousProvenance = entry["provenance"] as? String
            let previousName = entry["name"] as? String
            let nameCleared = entry["nameCleared"] as? Bool == true
            // D-1220: a call name fills a participant speaker (not me/others) that is still
            // unnamed with no name and no nameCleared, or updates an existing `source` name.
            // User-typed, recognised, and explicitly cleared names are always preserved.
            let mayUpgradeUnnamed = planned.id != "me" && planned.id != "others"
                && previousProvenance == "unnamed"
                && previousName == nil
                && !nameCleared
            if previousProvenance == "source" || mayUpgradeUnnamed {
                entry["name"] = plannedName
                entry["provenance"] = "source"
            }
        }
        func applyDiarizedName(_ entry: inout [String: Any], diarized: DiarizedSpeakerMetadata) {
            guard diarized.provenance == "recognised", let recognisedName = diarized.name, !recognisedName.isEmpty else { return }
            let previousProvenance = entry["provenance"] as? String
            let nameCleared = entry["nameCleared"] as? Bool == true
            guard !nameCleared, previousProvenance != "user" else { return }
            entry["name"] = recognisedName
            entry["provenance"] = "recognised"
        }
        func applyRecognisedUndividedName(_ entry: inout [String: Any], recognisedName: String, trackSpeaker: TranscriptSpeaker) {
            guard !recognisedName.isEmpty, trackSpeaker.id != "me" else { return }
            let previousProvenance = entry["provenance"] as? String
            let nameCleared = entry["nameCleared"] as? Bool == true
            guard !nameCleared, previousProvenance != "user" else { return }
            // Preserve authoritative call/DOM participant names (non-`others` tracks with a planned name).
            let hasAuthoritativeSourceName = (trackSpeaker.name != nil) && trackSpeaker.id != "others"
            guard !hasAuthoritativeSourceName else { return }
            entry["name"] = recognisedName
            entry["provenance"] = "recognised"
        }
        // D47/D50 + L-41: producing words writes their labels in the writer's language,
        // recomputing unnamed label numbers as partials gain earlier turns, while
        // preserving established colourIndex slots across publishes, resume and retry.
        var seen = Set<String>()
        let spoken = ordered.compactMap { seen.insert($0.speaker).inserted ? $0.speaker : nil }
        for (number, id) in spoken.enumerated() {
            let defaultLabel = LibraryLocalization.shared.text("common.speaker.unnamed", ["n": String(number + 1)], language: uiLanguage)
            if let index = speakers.firstIndex(where: { $0["id"] as? String == id }) {
                if let slot = speakers[index]["colourIndex"] as? Int, slot >= 0 {
                    // Keep established persistent slot untouched.
                } else {
                    speakers[index]["colourIndex"] = nextFreeSlot()
                }
                if let diarized = diarizedSpeakers[id] {
                    let existingVoiceSource = D24Diarization.VoiceSource(json: speakers[index]["voiceSource"])
                    if existingVoiceSource == diarized.voiceSource {
                        // D56: unchanged diarized voice identity — keep user name, nameCleared,
                        // voiceSource, and merges intact; still allow automatic recognition on unnamed voices.
                        applyDiarizedName(&speakers[index], diarized: diarized)
                    } else {
                        // D56: voiceSource differs (or absent on legacy entry) — reset identity-bound
                        // name, nameCleared, background, and associated merges, and stamp the new voiceSource.
                        invalidatedVoiceIDs.insert(id)
                        speakers[index]["name"] = diarized.name as Any? ?? NSNull()
                        speakers[index]["provenance"] = diarized.provenance
                        speakers[index].removeValue(forKey: "nameCleared")
                        speakers[index].removeValue(forKey: "background")
                        speakers[index]["voiceSource"] = diarized.voiceSource.json
                    }
                } else if let trackSpeaker = plannedSpeaker(for: id) {
                    applyPlannedName(&speakers[index], planned: trackSpeaker)
                    if let recognisedName = recognisedSpeakers[id] {
                        applyRecognisedUndividedName(&speakers[index], recognisedName: recognisedName, trackSpeaker: trackSpeaker)
                    }
                }
                speakers[index]["label"] = (speakers[index]["name"] as? String) ?? defaultLabel
            } else if let diarized = diarizedSpeakers[id] {
                speakers.append([
                    "id": id,
                    "name": diarized.name as Any? ?? NSNull(),
                    "provenance": diarized.provenance,
                    "colourIndex": nextFreeSlot(),
                    "label": diarized.name ?? defaultLabel,
                    "voiceSource": diarized.voiceSource.json,
                ])
            } else if let trackSpeaker = plannedSpeaker(for: id) {
                let hasAuthoritativeSourceName = (trackSpeaker.name != nil) && trackSpeaker.id != "others" && trackSpeaker.id != "me"
                if !hasAuthoritativeSourceName,
                   trackSpeaker.id != "me",
                   let recognisedName = recognisedSpeakers[id],
                   !recognisedName.isEmpty {
                    speakers.append([
                        "id": id,
                        "name": recognisedName,
                        "provenance": "recognised",
                        "colourIndex": nextFreeSlot(),
                        "label": recognisedName,
                    ])
                } else {
                    speakers.append([
                        "id": id,
                        "name": trackSpeaker.name as Any? ?? NSNull(),
                        "provenance": trackSpeaker.name == nil ? "unnamed" : "source",
                        "colourIndex": nextFreeSlot(),
                        "label": trackSpeaker.name ?? defaultLabel,
                    ])
                }
            }
        }
        if status == "done" {
            var seenTrackIDs = Set<String>()
            for rawTrack in tracks where seenTrackIDs.insert(rawTrack.id).inserted {
                guard let trackSpeaker = plannedSpeaker(for: rawTrack.id) else { continue }
                if let index = speakers.firstIndex(where: { ($0["id"] as? String) == trackSpeaker.id }) {
                    applyPlannedName(&speakers[index], planned: trackSpeaker)
                    if let updatedName = speakers[index]["name"] as? String, speakers[index]["label"] != nil {
                        speakers[index]["label"] = updatedName
                    }
                } else {
                    speakers.append([
                        "id": trackSpeaker.id,
                        "name": trackSpeaker.name as Any? ?? NSNull(),
                        "provenance": trackSpeaker.name == nil ? "unnamed" : "source",
                        "colourIndex": nextFreeSlot(),
                    ])
                }
            }
        }
        return (speakers, invalidatedVoiceIDs)
    }
    static func sessionMs(startSample: Int, local: Int) -> Int64 { Int64(startSample + local) * 1000 / 16000 }
    static func clamped(_ words: [WhistleTranscript.Word], startMs: Int64, lengthMs: Int64) throws -> [RecognitionFallback.Word] {
        try words.map { word in
            guard word.start.isFinite, word.end.isFinite, word.start >= 0, word.end >= word.start else { throw TranscriptionFailure.runtime("invalid recognizer word timestamp") }
            let a = Int64((min(word.start,1e9) * 1000).rounded(.toNearestOrEven)), b = Int64((min(word.end,1e9) * 1000).rounded(.toNearestOrEven))
            let from = min(a,lengthMs)
            return .init(text:word.word,startMs:startMs + from,endMs:startMs + min(max(b,from),lengthMs))
        }
    }
    static func clamped(_ words: [SegmentRecognitionCache.RelativeWord], startMs: Int64, lengthMs: Int64) -> [RecognitionFallback.Word] {
        words.map { word in
            let from = min(max(0, word.startMs), lengthMs)
            return .init(text: word.text, startMs: startMs + from, endMs: startMs + min(max(word.endMs, from), lengthMs))
        }
    }
    /// Called synchronously after each committed transcript sidecar, before the next publication.
    public static func run(directory inputDirectory: URL, engine: WhistleEngine, detector: SpeechDetector, initialETA: Double = 0.15, me: String = "Me", others: String = "The others", uiLanguage: ZirmetoLanguage = .system, precomputedPrefixes: [String: PrecomputedTrackPrefix] = [:], diarization: FinalDiarizationContext? = nil, runningPublishThrottle: RunningPublishThrottle = .init(), onProgress: @escaping @Sendable (TranscriptionStageProgress) -> Void = { _ in }, sidecarWritten: () -> Void = {}) throws {
        try run(directory:inputDirectory,detector:detector,model:"whistle",modelIdentity:WhistleAssets.modelIdentity,initialETA:initialETA,me:me,others:others,uiLanguage:uiLanguage,precomputedPrefixes:precomputedPrefixes,diarization:diarization,runningPublishThrottle:runningPublishThrottle,onProgress:onProgress,sidecarWritten:sidecarWritten,recognize:engine.transcribe)
    }
    public static func run(directory inputDirectory: URL, detector: any SpeechProbabilityProvider, model: String,
                           modelIdentity: String? = nil,
                           initialETA: Double, initialLanguage: String = "auto", me: String = "Me", others: String = "The others", uiLanguage: ZirmetoLanguage = .system,
                           precomputedPrefixes: [String: PrecomputedTrackPrefix] = [:],
                           diarization: FinalDiarizationContext? = nil,
                           diarizationConcurrency: DiarizationConcurrency = .automatic,
                           maxRetainedScratchBytes: Int = defaultMaxRetainedScratchBytes,
                           cohereProfile: CohereFinalProfile? = nil,
                           cohereLanguageModelURL: URL? = nil,
                           runningPublishThrottle: RunningPublishThrottle = .init(),
                           onProgress: @escaping @Sendable (TranscriptionStageProgress) -> Void = { _ in },
                           sidecarWritten: () -> Void = {},
                           recognize: ([Float]) throws -> WhistleTranscript) throws {
        var folderInfo = stat()
        guard lstat(inputDirectory.path, &folderInfo) == 0, folderInfo.st_mode & S_IFMT == S_IFDIR else { throw TranscriptionFailure.invalidMeeting }
        guard let canonical = realpath(inputDirectory.path, nil) else { throw TranscriptionFailure.invalidMeeting }
        let directory = URL(fileURLWithPath: String(cString: canonical), isDirectory: true); free(canonical)
        let lockFD = open(directory.appendingPathComponent(".transcription.lock").path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard lockFD >= 0 else { throw TranscriptionFailure.invalidMeeting }
        defer { flock(lockFD, LOCK_UN); close(lockFD) }
        guard flock(lockFD, LOCK_EX | LOCK_NB) == 0 else { throw TranscriptionFailure.runtime("meeting is already being written down") }
        let scanner = LibraryScanner(root: directory.deletingLastPathComponent())
        // Read only this folder: the wait must not grow with the rest of the Library.
        guard let meeting = scanner.meeting(at: directory),
              !meeting.metadataReadOnly, meeting.state.lifecycle == .saved, !meeting.audioFiles.isEmpty else { throw TranscriptionFailure.invalidMeeting }
        if meeting.state.transcript == .done || meeting.transcriptPaused { return }
        guard [.none,.queued,.running,.failed].contains(meeting.state.transcript) else { throw TranscriptionFailure.invalidMeeting }
        let writer = try MeetingMetadataWriter(directory: directory, id: meeting.id)
        do {
            let attemptStarted = ProcessInfo.processInfo.systemUptime
            let initialEstimatedMinutes = TranscriptionSpeedStore.estimatedMinutes(
                durationMs: meeting.durationMs,
                secondsPerAudioSecond: initialETA
            )
            try setStatus(directory: directory, id: meeting.id, status: "running", etaMinutes: initialEstimatedMinutes)
            let received = meeting.state.origin == .received
            let cacheModelIdentity = modelIdentity ?? (model == "whistle" ? WhistleAssets.modelIdentity : model)
            var recognitionCache = SegmentRecognitionCache.Store.load(directory: directory, modelIdentity: cacheModelIdentity)
            // A new model must regenerate partial output rather than attribute
            // another/unknown recognizer's words to the selected model.
            let resumes = ([.queued,.running].contains(meeting.state.transcript) || meeting.transcriptPaused) && meeting.transcriptModel == model
            let previous = resumes ? meeting.writtenTranscriptItems : [] // D24: never merged ids
            let canMatchVoices = diarization?.voiceBackend != nil && diarization?.currentSavedVoices().isEmpty == false

            let initialLayoutInputs: [D24Diarization.GroupTrackInput]
            if received {
                initialLayoutInputs = [
                    D24Diarization.GroupTrackInput(
                        id: "original",
                        kind: "original",
                        startOffsetMs: 0,
                        frames: Int64(meeting.durationMs ?? 0) * Int64(D24Diarization.sampleRate) / 1000,
                        sampleRate: D24Diarization.sampleRate
                    )
                ]
            } else {
                initialLayoutInputs = meeting.audioTracks.map { track in
                    let id = TranscriptSpeaker.trackID(track)
                    return D24Diarization.GroupTrackInput(
                        id: id,
                        kind: track.sourceKind ?? "media",
                        sourceTrackId: track.sourceTrackID,
                        participantName: track.participantName,
                        labelSource: track.labelSource ?? (track.participantName != nil ? "dom" : nil),
                        startOffsetMs: Int64((track.startOffsetMs ?? 0).rounded()),
                        frames: Int64(track.frameCount ?? 0),
                        sampleRate: track.sampleRate ?? D24Diarization.sampleRate
                    )
                }
            }
            let d24Groups = D24Diarization.groupTracks(origin: received ? "received" : "own", tracks: initialLayoutInputs)
            let eligibleBaseGroupIDs = Set(d24Groups.filter(\.eligible).map(\.id))

            final class ProgressEmitter: @unchecked Sendable {
                private let lock = NSLock()
                private var tracker: TranscriptionProgressTracker
                private let emit: @Sendable (TranscriptionStageProgress) -> Void

                init(tracker: TranscriptionProgressTracker, emit: @escaping @Sendable (TranscriptionStageProgress) -> Void) {
                    self.tracker = tracker
                    self.emit = emit
                }

                func emitCurrent() {
                    lock.withLock {
                        emit(tracker.snapshot())
                    }
                }

                func markResuming() {
                    lock.withLock {
                        tracker.markResuming()
                    }
                }

                func updatePreparing(completedTracks: Int, totalTracks: Int) {
                    lock.withLock {
                        emit(tracker.updatePreparing(completedTracks: completedTracks, totalTracks: totalTracks))
                    }
                }

                func configureAfterPlanning(meetingDurationMs: Int64, hasSpeakerStage: Bool, speakersTotalMs: Int64) {
                    lock.withLock {
                        tracker.configureAfterPlanning(meetingDurationMs: meetingDurationMs, hasSpeakerStage: hasSpeakerStage, speakersTotalMs: speakersTotalMs)
                    }
                }

                func updateWords(processedSeconds: Double, totalSpeechSeconds: Double) {
                    lock.withLock {
                        emit(tracker.updateWords(processedSeconds: processedSeconds, totalSpeechSeconds: totalSpeechSeconds))
                    }
                }

                func updateSpeakers(doneMs: Int64) {
                    lock.withLock {
                        emit(tracker.updateSpeakers(doneMs: doneMs))
                    }
                }

                func enterSaving() {
                    lock.withLock {
                        emit(tracker.enterSaving())
                    }
                }

                func finish() {
                    lock.withLock {
                        emit(tracker.finish())
                    }
                }
            }

            let initialHasSpeakerStage = (diarization != nil && d24Groups.contains(where: { $0.eligible && (received || $0.durationMs > 0) }))
                || (canMatchVoices && d24Groups.contains(where: { $0.id != "me" && (received || $0.durationMs > 0) }))
            let retainedAudioDoneMs = previous.map(\.endMs).max() ?? 0
            let progressEmitter = ProgressEmitter(
                tracker: TranscriptionProgressTracker(
                    hasSpeakerStage: initialHasSpeakerStage,
                    resuming: !previous.isEmpty || recognitionCache.count > 0,
                    meetingDurationMs: meeting.durationMs ?? 0,
                    retainedAudioDoneMs: retainedAudioDoneMs
                ),
                emit: onProgress
            )
            progressEmitter.emitCurrent()
            struct Track {
                /// D52 M15: planned from a first pass whose scratch is already released.
                /// D55 (M9): the session 16 kHz sample where the track starts (TrackPlacement).
                let url: URL; let sampleCount: Int; let speaker: TranscriptSpeaker; let startSample: Int
                /// Session milliseconds of a track-local 16 kHz sample.
                func ms(_ local: Int) -> Int64 { MeetingTranscriber.sessionMs(startSample:startSample,local:local) }
                /// Speech segments clipped to the half-open ranges this source owns.
                let segments: [SpeechSegment]
                let id: String
                /// Track-local 16 kHz sample ranges inside D52.2 presence and ownership.
                let kept: [Range<Int>]
                /// D52.4 R71 activity inside `kept`, measured while planning, and its whole active frames.
                let active: [Bool]; var activeFrames: Int { active.filter { $0 }.count }
                /// D56/D57: under 32 non-zero native 32 ms frames: never decoded or recognized.
                var silent = false
            }
            var tracks: [Track] = []
            var diarizedSpeakerMeta: [String: DiarizedSpeakerMetadata] = [:]
            var recognisedUndividedSpeakers: [String: String] = [:]
            var diarizedGroups = Set<String>()
            var conclusivelySplitGroups = Set<String>()
            var hadMixedTracks = false
            var separationRan = false
            var separationFailed = false
            var allReusedLiveDiarization = true
            var separatedSpeakerIDs = Set<String>()
            let sources: [(URL, String, String, Double?, String?, Double?, [TrackPresence.Gap]?, String?)]
            if received { sources = [(meeting.audioFiles[0], "original", "original", 0, nil, nil, nil, nil)] }
            else {
                // The Library scanner already isolates damaged tracks and
                // safely salvages unsupported/missing manifests. Reuse those
                // exact sources instead of reopening every raw manifest path.
                sources = meeting.audioTracks.compactMap { track in
                    guard track.frameCount != 0 else { return nil }
                    let filenameID = String(track.url.deletingPathExtension().lastPathComponent.dropFirst("track-".count))
                    return (track.url,track.sourceID ?? filenameID,track.sourceKind ?? "media",track.startOffsetMs,track.sourceTrackID,track.endOffsetMs,presenceGaps(track),track.participantName)
                }
            }
            // D52 M1: one source becomes one speaker only while its spans are disjoint. Readers
            // derive the same speakers from the same tracks (TranscriptSpeaker.assign, D63 #2).
            let assigned = received ? [] : TranscriptSpeaker.assign(meeting.audioTracks,received:false,me:me,others:others)
            let speakerOf = Dictionary(assigned.map { ($0.track.url,$0.speaker) },uniquingKeysWith:{ first,_ in first })
            let separated = assigned.contains { $0.speaker.id.contains(":overlap:") }
            let ownership = received ? nil : OthersOwnership(events:meeting.captureEvents)
            // D56 and D67.3: the tracks left out as silent, a 0-frame (never-captured) track included,
            // in the meeting's track order.
            var silentTracks: [String] = []
            let trackOrder = meeting.audioTracks.map { $0.sourceID ?? String($0.url.deletingPathExtension().lastPathComponent.dropFirst("track-".count)) }
            if !received { silentTracks = meeting.audioTracks.filter { $0.frameCount == 0 }.map { $0.sourceID ?? String($0.url.deletingPathExtension().lastPathComponent.dropFirst("track-".count)) } }
            // D55 (M9): an unknown offset is placed at 0 and flagged on this attempt. D57: a silent
            // track is never placed, so it never sets the flag.
            var assumedZero = false
            // Retain decoded 16 kHz mono.f32 scratch per track across planning, ASR, fallback,
            // and GroupPCMBuffer mixing (bounded by `defaultMaxRetainedScratchBytes`), releasing
            // each track's scratch as soon as it is no longer needed.
            var retainedAudio: [Int: SegmentedAudio] = [:]
            var retainedScratchBytes = 0
            var prebuiltGroupBuffers: [String: D24Diarization.GroupPCMBuffer] = [:]
            var backgroundDiarization: ConcurrentDiarizationRunner?
            defer {
                backgroundDiarization?.cancelAndWait()
                prebuiltGroupBuffers.removeAll()
                retainedAudio.removeAll()
            }
            progressEmitter.updatePreparing(completedTracks: 0, totalTracks: sources.count)
            for (sourceIndex, (url, id, kind, recorded, sourceTrackID, _, gaps, participantName)) in sources.enumerated() {
                defer {
                    progressEmitter.updatePreparing(completedTracks: sourceIndex + 1, totalTracks: sources.count)
                }
                if recorded == nil { fputs("Zirmeto transcription: unknownStartOffset; using 0 for word times\n", stderr) }
                // The one placement at 16 kHz; presence and ownership edges are measured from it.
                let startSample = Self.placedStart(offsetMs:recorded)
                let offset = recorded.map { _ in Double(startSample) / 16 }
                let speaker = speakerOf[url] ?? TranscriptSpeaker.fromTrack(id: id, kind: kind, sourceTrackID:sourceTrackID, received: received, me: me, others: others, participantName: participantName)
                // D56/D57 (GNOME R76): each session.json track entry is judged on its own native
                // samples. A silent one is left out of recognition and its fallback; it stays in
                // the meeting and the mixdown, and captureOutcome is unchanged.
                if !received, Self.isSilent(wav:url) {
                    silentTracks.append(id)
                    var track = Track(url: url, sampleCount: 0, speaker: speaker, startSample: startSample, segments: [], id: id, kept: [], active: [])
                    track.silent = true; tracks.append(track)
                    continue
                }
                if !received && recorded == nil { assumedZero = true }
                let canonicalTrackPath: String? = realpath(url.path, nil).map { ptr in
                    defer { free(ptr) }
                    return String(cString: ptr)
                }
                let prefix = canonicalTrackPath.flatMap { precomputedPrefixes[$0] } ?? precomputedPrefixes[url.path]
                let audio = try SegmentedAudio(url: url, detector: detector, precomputedPrefix: prefix)
                let trackIndex = tracks.count
                var segments = audio.segments
                var kept = audio.sampleCount > 0 ? [0..<audio.sampleCount] : []
                // D49/D33 seams and D52.2 presence: audio outside this source's ownership,
                // or inside a stored gap range, is not recognized.
                if let offset, let owned = ownedWindows(offsetMs:offset,sampleCount:audio.sampleCount,kind:kind,gaps:gaps,ownership:ownership) {
                    kept = keptRanges(owned,offsetMs:offset,sampleCount:audio.sampleCount)
                    segments = segments.flatMap { segment in
                        owned.compactMap { range -> SpeechSegment? in
                            // D52.2 presence grid: [a,b) ms covers samples [ceil(16a-1e-6), ceil(16b-1e-6)).
                            let a = max(segment.startSample,Int(((range.0-offset)*16 - 1e-6).rounded(.up)))
                            let b = min(segment.endSample,Int(((range.1-offset)*16 - 1e-6).rounded(.up)))
                            return b > a ? .init(startSample:a,endSample:b,reason:segment.reason) : nil
                        }
                    }
                }
                // D52.4 R71: activity inside this track's present, owned time (never the mix).
                let meter = try activity(audio,kept:kept)
                let active = meter.active()
                let plannedTrack = Track(url: url, sampleCount: audio.sampleCount, speaker: speaker, startSample: startSample, segments: segments, id: id, kept: kept, active: active)
                tracks.append(plannedTrack)
                let audioBytes = audio.sampleCount * MemoryLayout<Float>.stride
                if (sources.count == 1 && startSample == 0) || retainedScratchBytes + audioBytes <= maxRetainedScratchBytes {
                    retainedAudio[trackIndex] = audio
                    retainedScratchBytes += audioBytes
                }
            }
            let silent = Set(silentTracks)
            var listed = Set<String>()
            silentTracks = trackOrder.filter { silent.contains($0) && listed.insert($0).inserted }
            // D67.2 (#139 review): a failed attempt's partial words wait, unreferenced, in
            // transcript.json. Until this attempt has written as many words, a running publish
            // must not replace them, so a retry that fails early never loses the longer snapshot;
            // a completed attempt replaces it. Only an unreferenced body is retained: a referenced
            // one is resumed through `previous` (same model) or regenerated (a new model).
            let retained = meeting.transcriptReferenced ? 0 : LibraryScanner.sidecarWordCount(folder:directory)
            // Whether this attempt has written transcript.json yet. Until it has, the stored
            // reference stays as it was (null after a failure), so the retained words of a failed
            // attempt never become visible again under this attempt's model.
            var wroteSidecar = false
            var progress = TranscriptProgress(previous:previous,speakers:tracks.map { $0.speaker.id })
            var items: [TranscriptProgress.Item] = [], language = initialLanguage, elapsed: Double = 0, processed: Double = 0
            var cohereEvidence: CohereLanguageIdentifier.Evidence? = cohereProfile != nil
                ? CohereLanguageIdentifier.Evidence(modelURL: cohereLanguageModelURL)
                : nil
            if resumes, cohereProfile == nil, initialLanguage == "auto", let previousLanguage = meeting.transcriptLanguage { language = previousLanguage }
            var remaining = tracks.reduce(0.0) { sum, track in sum + track.segments.reduce(0.0) { $0 + Double($1.endSample - $1.startSample) / 16000 } }
            let reference: [String:Any] = ["kind":"sidecar", "file":"transcript.json", "format":ZirmetoReader.wordsFormat]
            var fallbackDecisions: [[String:Any]] = []
            var untimedPassages: [[String:Any]] = []
            var completedRevision: Int64?
            var itemsAtLastPublish = 0
            func publish(status: String) throws {
                itemsAtLastPublish = items.count
                let ordered = TranscriptQuoteNormalizer.normalize(progress.published(items,complete:status == "done"))
                struct Body: Encodable { let language: String; let items: [LibraryTranscriptItem] }
                // D53.2: an unknown language is written as "und", never the "auto" request.
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys]
                let data = try encoder.encode(Body(language: TranscriptLanguage.written(language), items: ordered))
                guard data.count <= 64 * 1024 * 1024 else { throw TranscriptionFailure.runtime("transcript size limit") }
                if status == "done" || ordered.count >= retained { try atomicTranscript(data, directory: directory); wroteSidecar = true; sidecarWritten() }
                let factor = processed > 0 ? elapsed / processed : initialETA
                let eta = Int64(ceil(max(0, remaining) * factor / 60))
                try writer.transaction { metadata in
                    // D47/D56: edit the stored transcript object, so members this app does
                    // not know survive; the reference is this attempt's own sidecar.
                    var transcript = metadata["transcript"] as? [String:Any] ?? [:]
                    transcript.removeValue(forKey: "paused")
                    transcript["status"] = status; transcript["model"] = model
                    if wroteSidecar { transcript["reference"] = reference }
                    metadata["transcript"] = transcript
                    metadata["etaMinutes"] = status == "running" ? eta : NSNull()
                    metadata["error"] = NSNull()
                    let metadataTracks = status == "done"
                        ? tracks.filter { !conclusivelySplitGroups.contains($0.speaker.id) }.map(\.speaker)
                        : tracks.map(\.speaker)
                    let updated = Self.updatedSpeakerMetadataWithInvalidations(
                        existing: metadata["speakers"] as? [[String:Any]] ?? [],
                        tracks: metadataTracks,
                        ordered: ordered,
                        status: status,
                        uiLanguage: uiLanguage,
                        diarizedSpeakers: diarizedSpeakerMeta,
                        recognisedSpeakers: status == "done" ? recognisedUndividedSpeakers : [:],
                        diarizedGroups: status == "done" ? diarizedGroups : [],
                        conclusivelySplitGroups: status == "done" ? conclusivelySplitGroups : []
                    )
                    metadata["speakers"] = updated.speakers
                    if status == "done", !updated.invalidatedVoiceIDs.isEmpty,
                       let existingMerges = metadata["speakerMerges"] as? [[String: Any]] {
                        let filtered = existingMerges.filter { merge in
                            let from = merge["from"] as? String ?? ""
                            let into = merge["into"] as? String ?? ""
                            return !updated.invalidatedVoiceIDs.contains(from) && !updated.invalidatedVoiceIDs.contains(into)
                        }
                        if filtered.isEmpty {
                            metadata.removeValue(forKey: "speakerMerges")
                        } else {
                            metadata["speakerMerges"] = filtered
                        }
                    }
                    if status == "done" {
                        completedRevision = metadata["revision"] as? Int64
                        // D28 writingDown facts of this successful attempt (the schema requires
                        // wallDurationMs, resumed and speakerSeparation). Known facts are replaced by
                        // each completed attempt; unknown fields survive.
                        var details = metadata["recordingDetails"] as? [String:Any] ?? [:]
                        var writing = details["writingDown"] as? [String:Any] ?? [:]
                        writing["wallDurationMs"] = Int64(max(0,ProcessInfo.processInfo.systemUptime - attemptStarted) * 1000)
                        writing["resumed"] = resumes
                        writing["speechSegments"] = tracks.reduce(0) { $0 + $1.segments.count }
                        if separationRan, let diarization {
                            let parsed = Self.parseDiarizationModelIdentity(diarization.diarizer.modelIdentity)
                            writing["speakerSeparation"] = [
                                "status": "completed",
                                "modelId": parsed.modelId,
                                "modelRevision": parsed.modelRevision,
                                "speakersFound": separatedSpeakerIDs.count,
                                "reused": allReusedLiveDiarization,
                            ]
                        } else if separationFailed {
                            writing["speakerSeparation"] = ["status": "failed", "reason": "processingFailed"]
                        } else if !hadMixedTracks {
                            writing["speakerSeparation"] = ["status": "skipped", "reason": "notApplicable"]
                        } else if diarization != nil {
                            writing["speakerSeparation"] = ["status": "skipped", "reason": "tooShort"]
                        } else {
                            writing["speakerSeparation"] = ["status": "skipped", "reason": "unavailable"]
                        }
                        // D52.3d: set only when separation actually ran.
                        if separated { writing["sourceSpansSeparated"] = true } else { writing.removeValue(forKey:"sourceSpansSeparated") }
                        // D52.4 R71: this attempt's per-track fallback decisions (additive, not displayed).
                        if fallbackDecisions.isEmpty { writing.removeValue(forKey:"recognitionFallback") }
                        else {
                            writing["recognitionFallback"] = ["method":"vadFreeWindows","windowMs":RecognitionFallback.window*1000/RecognitionFallback.rate,
                                "overlapMs":RecognitionFallback.overlap*1000/RecognitionFallback.rate,"tracks":fallbackDecisions]
                        }
                        // Passages with recognized text but no word times: their words can be missing from the
                        // transcript. Additive, not displayed; replaced each attempt, omitted when empty.
                        if untimedPassages.isEmpty { writing.removeValue(forKey:"untimedPassages") } else { writing["untimedPassages"] = untimedPassages }
                        // D56: the tracks this attempt left out as silent; replaced each attempt, omitted when empty.
                        if silentTracks.isEmpty { writing.removeValue(forKey:"silentTracks") } else { writing["silentTracks"] = silentTracks }
                        // D55 (M9): replaced with each attempt; absent unless an offset was assumed.
                        if assumedZero { writing["offsetsAssumedZero"] = true } else { writing.removeValue(forKey:"offsetsAssumedZero") }
                        // D120 / D-1392: Canonical Cohere final transcription profile; omitted for non-Cohere models.
                        if let cohereProfile { writing["recognitionProfile"] = cohereProfile.rawValue }
                        else { writing.removeValue(forKey:"recognitionProfile") }
                        details["writingDown"] = writing
                        metadata["recordingDetails"] = details
                    }
                }
            }
            var groupOrder: [String] = []
            var trackIndicesByGroup: [String: [Int]] = [:]
            for (index, track) in tracks.enumerated() where !track.silent && track.sampleCount > 0 {
                let gid = track.speaker.id
                if trackIndicesByGroup[gid] == nil { groupOrder.append(gid) }
                trackIndicesByGroup[gid, default: []].append(index)
            }
            var speakerStageDurationByGroup: [String: Int64] = [:]
            var speakersTotalMs: Int64 = 0
            for groupId in groupOrder {
                guard let memberIndices = trackIndicesByGroup[groupId], !memberIndices.isEmpty else { continue }
                let baseGroupId = groupId.components(separatedBy: ":overlap:").first ?? groupId
                let isDiarizationEligible = eligibleBaseGroupIDs.contains(baseGroupId)
                let maxSample = memberIndices.map { tracks[$0].startSample + tracks[$0].sampleCount }.max() ?? 0
                let groupDurationMs = Int64(maxSample) * Int64(1000) / Int64(D24Diarization.sampleRate)
                let willRunDiarization = diarization != nil && isDiarizationEligible && maxSample >= D24Diarization.minSamplesForModel
                let willRunVoiceMatch = canMatchVoices && groupId != "me"
                if willRunDiarization || willRunVoiceMatch {
                    let countedMs = max(Int64(1), groupDurationMs)
                    speakerStageDurationByGroup[groupId] = countedMs
                    speakersTotalMs += countedMs
                }
            }
            let hasSpeakerStage = !speakerStageDurationByGroup.isEmpty
            let plannedMeetingDurationMs = max(
                meeting.durationMs ?? Int64(0),
                tracks.map { $0.ms($0.sampleCount) }.max() ?? Int64(0)
            )
            progressEmitter.configureAfterPlanning(
                meetingDurationMs: plannedMeetingDurationMs,
                hasSpeakerStage: hasSpeakerStage,
                speakersTotalMs: speakersTotalMs
            )

            func makeGroupBuffer(for memberIndices: [Int]) throws -> D24Diarization.GroupPCMBuffer {
                if memberIndices.count == 1, tracks[memberIndices[0]].startSample == 0 {
                    let idx = memberIndices[0]
                    let singleAudio = try retainedAudio[idx] ?? SegmentedAudio(url: tracks[idx].url)
                    return D24Diarization.GroupPCMBuffer(singleAudio: singleAudio)
                } else {
                    return try D24Diarization.GroupPCMBuffer(
                        memberSources: memberIndices.map { idx in
                            let t = tracks[idx]
                            return D24Diarization.GroupPCMBuffer.MemberSource(
                                url: t.url,
                                startSample: t.startSample,
                                sampleCount: t.sampleCount,
                                predecoded: retainedAudio[idx]
                            )
                        }
                    )
                }
            }

            let existingTurnsDoc = D24Diarization.SpeakerTurnsDocument.load(from: directory)
            var prebuiltGroupBufferFailed = Set<String>()
            var tracksNeededForStep3b = Set<Int>()
            let overlapDiarization = diarization != nil
                && diarizationConcurrency.shouldOverlap(model: model, cohereProfile: cohereProfile)

            if let diarization {
                var concurrentJobs: [ConcurrentDiarizationRunner.Job] = []
                for groupId in groupOrder {
                    guard let memberIndices = trackIndicesByGroup[groupId], !memberIndices.isEmpty else { continue }
                    let baseGroupId = groupId.components(separatedBy: ":overlap:").first ?? groupId
                    let isDiarizationEligible = eligibleBaseGroupIDs.contains(baseGroupId)
                    let shouldBuildBuffer = isDiarizationEligible || (canMatchVoices && groupId != "me")
                    guard shouldBuildBuffer else { continue }
                    let maxSample = memberIndices.map { tracks[$0].startSample + tracks[$0].sampleCount }.max() ?? 0
                    let canRunOfflineDiarization = isDiarizationEligible && maxSample >= D24Diarization.minSamplesForModel
                    let reusesSingleRetained = memberIndices.count == 1
                        && tracks[memberIndices[0]].startSample == 0
                        && retainedAudio[memberIndices[0]] != nil
                    let additionalGroupBytes = reusesSingleRetained ? 0 : (maxSample * MemoryLayout<Float>.stride)
                    let fitsScratchBudget = reusesSingleRetained || (retainedScratchBytes + additionalGroupBytes <= maxRetainedScratchBytes)
                    if overlapDiarization && canRunOfflineDiarization && fitsScratchBudget {
                        do {
                            let buffer = try makeGroupBuffer(for: memberIndices)
                            prebuiltGroupBuffers[groupId] = buffer
                            retainedScratchBytes += additionalGroupBytes
                            let snapshot: LiveDiarizationSnapshot? = diarization.liveSnapshots[groupId]
                                ?? (memberIndices.count == 1 ? diarization.liveSnapshots[tracks[memberIndices[0]].id] : nil)
                            concurrentJobs.append(.init(
                                groupId: groupId,
                                groupBuffer: buffer,
                                snapshot: snapshot,
                                groupSpanMs: speakerStageDurationByGroup[groupId] ?? Int64(0)
                            ))
                        } catch {
                            prebuiltGroupBufferFailed.insert(groupId)
                        }
                    } else {
                        for idx in memberIndices { tracksNeededForStep3b.insert(idx) }
                    }
                }
                if !concurrentJobs.isEmpty {
                    backgroundDiarization = ConcurrentDiarizationRunner(
                        jobs: concurrentJobs,
                        diarizer: diarization.diarizer,
                        config: diarization.config,
                        existingTurnsDoc: existingTurnsDoc,
                        onSpeakerProgress: { doneMs in
                            progressEmitter.updateSpeakers(doneMs: doneMs)
                        }
                    )
                }
            }

            func releaseTrackAudioIfDone(_ index: Int) {
                guard !tracksNeededForStep3b.contains(index) else { return }
                retainedAudio.removeValue(forKey: index)
            }
            var totalSpeechSeconds = remaining
            var publishCoalescer = RunningPublishCoalescer(throttle: runningPublishThrottle)
            try publish(status: "running")
            publishCoalescer.recordBaselinePublish(at: ProcessInfo.processInfo.systemUptime)
            progressEmitter.updateWords(processedSeconds: processed, totalSpeechSeconds: totalSpeechSeconds)
            /// Recognise one range of a track; word times are clamped to its own audio (G11).
            func words(_ track: Track, _ audio: SegmentedAudio, _ segment: SpeechSegment) throws -> [RecognitionFallback.Word] {
                let began = ProcessInfo.processInfo.systemUptime, samples = try audio.samples(segment)
                let start = track.ms(segment.startSample), length = Int64(samples.count) * 1000 / 16000
                let out: [RecognitionFallback.Word]
                let cached = recognitionCache.probe(samples: samples)
                if let entry = cached?.entry {
                    if cohereProfile == nil, ["auto","und",""].contains(language) { language = entry.language }
                    out = Self.clamped(entry.relativeWords, startMs: start, lengthMs: length)
                } else {
                    let result = try recognize(samples)
                    if cohereProfile == nil, ["auto","und",""].contains(language) { language = result.language }
                    out = try Self.clamped(result.words ?? [], startMs: start, lengthMs: length)
                    if result.lostEveryWord, untimedPassages.count < 1000 {
                        untimedPassages.append(["trackId": track.id, "startMs": start, "durationMs": length])
                    }
                    if let key = cached?.key,
                       let entry = SegmentRecognitionCache.entry(from: result, sampleCount: samples.count) {
                        recognitionCache.record(key: key, entry: entry, in: directory)
                    }
                }
                let speech = Double(samples.count) / 16000
                processed += speech; remaining = max(0,remaining - speech); elapsed += max(0, ProcessInfo.processInfo.systemUptime - began)
                totalSpeechSeconds = max(totalSpeechSeconds, processed + remaining)
                progressEmitter.updateWords(processedSeconds: processed, totalSpeechSeconds: totalSpeechSeconds)
                return out
            }
            /// D63 #3: on every path (VAD and fallback), a word is written only when its midpoint lies
            /// in its track's kept time; a word clamped to zero length at the end of presence is not.
            func append(_ words: [RecognitionFallback.Word], track index: Int) {
                var emittedTexts: [String] = []
                let track = tracks[index]
                for word in words where Self.writes(startMs:word.startMs,endMs:word.endMs,kept:track.kept,startSample:track.startSample) {
                    items.append(.init(word: .init(speaker: track.speaker.id, startMs: word.startMs, endMs: word.endMs, text: word.text), track: index, ordinal: items.count))
                    if cohereEvidence != nil { emittedTexts.append(word.text) }
                }
                if !emittedTexts.isEmpty {
                    cohereEvidence?.add(track: index, words: emittedTexts)
                }
            }
            // D63 #1: the R71 tests pool every non-silent track of one person (the same speaker id
            // across rejoins; an R64 overlap lane is its own). A person with enough pooled active audio
            // holds its VAD words until they reach FEW_WORDS over all its tracks; if they never do, its
            // last track decides, and each of its tracks is decoded in windows with its own margin.
            var personTracks: [String:[Int]] = [:]
            for (index,track) in tracks.enumerated() where !track.silent { personTracks[track.speaker.id,default:[]].append(index) }
            let candidate = personTracks.mapValues { indices in indices.reduce(0) { $0 + tracks[$1].activeFrames } >= RecognitionFallback.minActiveFrames }
            var personVad: [String:Int] = [:], released = Set<String>(), trackVad = [Int](repeating:0,count:tracks.count)
            var held: [Int:[RecognitionFallback.Word]] = [:], heldEnd: [Int:Int64] = [:], waiting = Set<Int>()
            var decisions: [(index: Int, track: RecognitionFallback.PersonTrack)] = [], fallbackOf: [Int:[RecognitionFallback.Word]] = [:]
            /// A person reached FEW_WORDS: its held VAD words are written, and its finished tracks finish.
            func release(_ person: String) {
                released.insert(person)
                for index in personTracks[person] ?? [] {
                    if let words = held.removeValue(forKey:index) { append(words,track:index) }
                    if let end = heldEnd[index] { progress.advance(track:index,to:end) }
                    if waiting.remove(index) != nil {
                        progress.finish(track:index)
                        releaseTrackAudioIfDone(index)
                    }
                }
            }
            /// One track's VAD pass, reusing the planned scratch audio when retained.
            func vadPass(_ index: Int) throws {
                let track = tracks[index], person = track.speaker.id
                let audio = try retainedAudio[index] ?? SegmentedAudio(url: track.url)
                guard audio.sampleCount == track.sampleCount else { throw TranscriptionFailure.audioFormat }
                if candidate[person] == true && !released.contains(person) { held[index] = [] }
                for segment in track.segments {
                    let found = try words(track, audio, segment)
                    // Stage 4.1 (D52.2 / D63 #3): count only post-presence/ownership words for fallback.
                    let count = found.reduce(0) { $0 + (Self.writes(startMs: $1.startMs, endMs: $1.endMs, kept: track.kept, startSample: track.startSample) ? 1 : 0) }
                    trackVad[index] += count; personVad[person,default:0] += count
                    let end = track.ms(segment.endSample)
                    if held[index] == nil {
                        append(found,track:index)
                        progress.advance(track:index,to:end)
                        if publishCoalescer.shouldPublishSegment(at: ProcessInfo.processInfo.systemUptime) {
                            try publish(status: "running")
                        }
                        continue
                    }
                    held[index]! += found; heldEnd[index] = end
                    if personVad[person]! >= RecognitionFallback.fewWords {
                        release(person)
                        if publishCoalescer.shouldPublishSegment(at: ProcessInfo.processInfo.systemUptime) {
                            try publish(status: "running")
                        }
                    }
                }
            }
            /// R71 windows of one track of a firing person, decoded and merged across seams.
            func fallbackWords(_ index: Int) throws -> [RecognitionFallback.Word] {
                let track = tracks[index]
                let audio = try retainedAudio[index] ?? SegmentedAudio(url: track.url)
                guard audio.sampleCount == track.sampleCount else { throw TranscriptionFailure.audioFormat }
                let windows = RecognitionFallback.fallbackWindows(kept:track.kept,active:track.active)
                remaining += Double(windows.reduce(0) { $0 + $1.count }) / 16000
                var fallback: [RecognitionFallback.Word] = [], previousEnd: Int?
                for window in windows {
                    let segment = SpeechSegment(startSample:window.lowerBound,endSample:window.upperBound,reason:"noVadWindow")
                    let base = track.ms(window.lowerBound)
                    let kept = RecognitionFallback.energetic(try words(track,audio,segment),samples:try audio.samples(segment),baseMs:base)
                    if let previousEnd, window.lowerBound < previousEnd {
                        fallback = RecognitionFallback.mergeSeam(fallback,kept,windowStartMs:base,overlapMs:Int64((previousEnd - window.lowerBound) * 1000 / 16000))
                    } else { fallback += kept }
                    previousEnd = window.upperBound
                }
                // Stage 4.1 (D52.2 / D63 #3): presence-filter fallback words before replacement decisions and provenance counts.
                return fallback.filter { Self.writes(startMs: $0.startMs, endMs: $0.endMs, kept: track.kept, startSample: track.startSample) }
            }
            for (index, track) in tracks.enumerated() {
                if track.silent { progress.finish(track:index); continue }
                try vadPass(index)
                let person = track.speaker.id
                guard held[index] != nil else {
                    progress.finish(track:index)
                    releaseTrackAudioIfDone(index)
                    if publishCoalescer.shouldPublishTrackBoundary(at: ProcessInfo.processInfo.systemUptime) {
                        try publish(status:"running")
                    }
                    continue
                }
                waiting.insert(index)
                guard index == personTracks[person]?.last else { continue }
                // The person's last track, still under FEW_WORDS pooled: it fires. Each of its tracks
                // is decoded in windows (reusing planned scratch when retained) and keeps its own margin.
                for member in personTracks[person] ?? [] { fallbackOf[member] = try fallbackWords(member) }
                let verdict = RecognitionFallback.decide((personTracks[person] ?? []).map { member in
                    .init(trackId:tracks[member].id,speaker:person,activeFrames:tracks[member].activeFrames,vadWords:trackVad[member],fallbackWords:fallbackOf[member]!.count)
                })
                for (member,entry) in zip(personTracks[person] ?? [],verdict.entries) {
                    append(entry.used ? fallbackOf[member]! : held.removeValue(forKey:member) ?? [],track:member)
                    held[member] = nil
                    if let end = heldEnd[member] { progress.advance(track:member,to:end) }
                    waiting.remove(member); progress.finish(track:member)
                    releaseTrackAudioIfDone(member)
                }
                decisions += (personTracks[person] ?? []).map { member in
                    (member,.init(trackId:tracks[member].id,speaker:person,activeFrames:tracks[member].activeFrames,vadWords:trackVad[member],fallbackWords:fallbackOf[member]!.count))
                }
                fallbackOf = [:]
                if publishCoalescer.shouldPublishSegment(at: ProcessInfo.processInfo.systemUptime) {
                    try publish(status:"running")
                }
            }
            // D52.4 R71 provenance (additive, not displayed): every firing person's tracks, in track order.
            fallbackDecisions = RecognitionFallback.decide(decisions.sorted { $0.index < $1.index }.map(\.track)).entries.map(\.json)
            if var evidence = cohereEvidence {
                language = evidence.finish()
            }
            // No more segments will trigger a check for pending words while we wait for
            // speakers. Imports have no live speaker names to preserve during the handover.
            if received && hasSpeakerStage && items.count > itemsAtLastPublish {
                try publish(status: "running")
            }
            // Step 3b (D24 + D121): group timeline-aligned audio by speaker identity, run (or join)
            // diarization per eligible group, apply chronological word assignment + inconclusive rule,
            // match current saved voices, and persist canonical `speaker-turns.json`.
            var persistedGroupEntries: [D24Diarization.SpeakerTurnsDocument.GroupEntry] = []
            var voiceMatchPrints: [VoiceMatcher.Print] = []
            var voiceMatchVoiceSourceBySpeaker: [String: D24Diarization.VoiceSource] = [:]

            var itemIndicesByGroup: [String: [Int]] = [:]
            for idx in items.indices {
                itemIndicesByGroup[items[idx].word.speaker, default: []].append(idx)
            }
            if hasSpeakerStage {
                if let backgroundDiarization {
                    backgroundDiarization.enterSpeakerStage()
                } else {
                    progressEmitter.updateSpeakers(doneMs: Int64(0))
                }
            }
            let backgroundDiarizationResults = backgroundDiarization?.waitAndCollect() ?? [:]
            backgroundDiarization = nil
            var completedSpeakersMs: Int64 = 0

            func extractVoicePrint(
                speakerId: String,
                groupBuffer: D24Diarization.GroupPCMBuffer,
                groupItemIndices: [Int],
                otherRanges: [Range<Int64>]?,
                voiceBackend: any LiveVoiceEmbeddingBackend,
                config: LiveDiarizationConfig
            ) -> VoiceMatcher.Print? {
                guard !groupItemIndices.isEmpty else { return nil }
                let groupTranscriptItems = groupItemIndices.map { idx in
                    LibraryTranscriptItem(
                        speaker: items[idx].word.speaker,
                        startMs: items[idx].word.startMs,
                        endMs: items[idx].word.endMs,
                        text: items[idx].word.text
                    )
                }
                let windows = VoiceSelection.windows(
                    speaker: speakerId,
                    words: groupTranscriptItems,
                    durationMs: groupBuffer.durationMs,
                    otherRanges: otherRanges
                )
                guard !windows.isEmpty else { return nil }
                let samplesPerMs = D24Diarization.sampleRate / 1000
                let maxClipSamples = min(
                    45 * D24Diarization.sampleRate,
                    config.maxVoiceClipSamples
                )
                let plannedSamples = windows.reduce(0) { acc, w in
                    let lo = max(0, min(groupBuffer.sampleCount, Int(w.lowerBound) * samplesPerMs))
                    let hi = max(lo, min(groupBuffer.sampleCount, Int(w.upperBound) * samplesPerMs))
                    return acc + (hi - lo)
                }
                var clip: [Float] = []
                clip.reserveCapacity(min(plannedSamples, maxClipSamples))
                for window in windows {
                    let remaining = maxClipSamples - clip.count
                    guard remaining > 0 else { break }
                    let lo = max(0, min(groupBuffer.sampleCount, Int(window.lowerBound) * samplesPerMs))
                    let hi = max(lo, min(groupBuffer.sampleCount, Int(window.upperBound) * samplesPerMs))
                    let bounded = lo..<min(hi, lo + remaining)
                    guard !bounded.isEmpty else { continue }
                    if let part = try? groupBuffer.readSamples(in: bounded) {
                        clip.append(contentsOf: part)
                    }
                }
                guard clip.count >= config.minCleanSpeechSamplesForVoiceMatch,
                      let rawEmb = try? voiceBackend.computeEmbedding(samples: clip),
                      let normalized = Voiceprint.normalized(rawEmb) else { return nil }
                return VoiceMatcher.Print(speaker: speakerId, embedding: normalized)
            }

            for groupId in groupOrder {
                guard let memberIndices = trackIndicesByGroup[groupId], !memberIndices.isEmpty else { continue }
                let baseGroupId = groupId.components(separatedBy: ":overlap:").first ?? groupId
                let isDiarizationEligible = eligibleBaseGroupIDs.contains(baseGroupId)
                if isDiarizationEligible {
                    hadMixedTracks = true
                }
                guard let diarization else { continue }

                let shouldBuildBuffer = isDiarizationEligible || (canMatchVoices && groupId != "me")
                guard shouldBuildBuffer else { continue }
                let groupSpeakerDurationMs = speakerStageDurationByGroup[groupId] ?? Int64(0)
                defer {
                    prebuiltGroupBuffers.removeValue(forKey: groupId)
                    if groupSpeakerDurationMs > Int64(0) {
                        completedSpeakersMs += groupSpeakerDurationMs
                        progressEmitter.updateSpeakers(doneMs: completedSpeakersMs)
                    }
                }

                let groupBuffer: D24Diarization.GroupPCMBuffer
                if let prebuilt = prebuiltGroupBuffers[groupId] {
                    groupBuffer = prebuilt
                } else if prebuiltGroupBufferFailed.contains(groupId) {
                    if isDiarizationEligible {
                        separationFailed = true
                    }
                    continue
                } else {
                    do {
                        groupBuffer = try makeGroupBuffer(for: memberIndices)
                    } catch {
                        for idx in memberIndices {
                            tracksNeededForStep3b.remove(idx)
                            retainedAudio.removeValue(forKey: idx)
                        }
                        if isDiarizationEligible {
                            separationFailed = true
                        }
                        continue
                    }
                    for idx in memberIndices {
                        tracksNeededForStep3b.remove(idx)
                        retainedAudio.removeValue(forKey: idx)
                    }
                }

                let groupItemIndices = itemIndicesByGroup[groupId] ?? []
                var groupSplitConclusively = false

                if isDiarizationEligible, groupBuffer.sampleCount >= D24Diarization.minSamplesForModel {
                    let outcome: GroupDiarizationOutcome
                    if let precomputed = backgroundDiarizationResults[groupId] {
                        outcome = precomputed
                    } else {
                        let modelParams = D24Diarization.SpeakerTurnsDocument.Params(
                            minDurationOn: Double(diarization.config.minDurationOnSeconds),
                            minDurationOff: Double(diarization.config.minDurationOffSeconds)
                        )
                        let snapshot: LiveDiarizationSnapshot? = diarization.liveSnapshots[groupId]
                            ?? (memberIndices.count == 1 ? diarization.liveSnapshots[tracks[memberIndices[0]].id] : nil)
                        let baseDoneMs = completedSpeakersMs
                        let groupSpanMs = groupSpeakerDurationMs
                        outcome = Self.resolveGroupDiarization(
                            groupId: groupId,
                            groupBuffer: groupBuffer,
                            snapshot: snapshot,
                            diarizer: diarization.diarizer,
                            config: diarization.config,
                            modelParams: modelParams,
                            existingTurnsDoc: existingTurnsDoc,
                            onPartialProgress: { doneChunks, totalChunks in
                                guard totalChunks > 0, groupSpanMs > Int64(0) else { return }
                                let ratio = min(1.0, max(0.0, Double(doneChunks) / Double(totalChunks)))
                                let partialMs = Int64((ratio * Double(groupSpanMs)).rounded())
                                progressEmitter.updateSpeakers(doneMs: baseDoneMs + partialMs)
                            }
                        )
                    }

                    switch outcome {
                    case .failure:
                        separationFailed = true
                    case .success(let turns, let reusedLive, let groupInputSHA256):
                        diarizedGroups.insert(groupId)
                        if !turns.isEmpty, let groupInputSHA256 {
                            separationRan = true
                            allReusedLiveDiarization = allReusedLiveDiarization && reusedLive
                            persistedGroupEntries.append(.init(
                                id: groupId,
                                durationMs: groupBuffer.durationMs,
                                inputSHA256: groupInputSHA256,
                                turns: turns
                            ))

                            let groupWords = groupItemIndices.map {
                                D24Diarization.WordSpan(startMs: items[$0].word.startMs, endMs: items[$0].word.endMs)
                            }
                            let applied = D24Diarization.applyGroup(groupId: groupId, turns: turns, words: groupWords)
                            if applied.conclusive {
                                groupSplitConclusively = true
                                conclusivelySplitGroups.insert(groupId)
                                for (itemIdx, voiceId) in zip(groupItemIndices, applied.wordSpeakerIds) {
                                    let old = items[itemIdx]
                                    items[itemIdx] = .init(
                                        word: .init(speaker: voiceId, startMs: old.word.startMs, endMs: old.word.endMs, text: old.word.text),
                                        track: old.track,
                                        ordinal: old.ordinal
                                    )
                                }
                                let groupVoiceSource = D24Diarization.VoiceSource(
                                    inputSHA256: groupInputSHA256,
                                    turnsSHA256: D24Diarization.turnsSha256(turns)
                                )
                                for voiceId in applied.voiceIds {
                                    separatedSpeakerIDs.insert(voiceId)
                                    diarizedSpeakerMeta[voiceId] = DiarizedSpeakerMetadata(
                                        name: nil,
                                        provenance: "unnamed",
                                        voiceSource: groupVoiceSource
                                    )
                                }
                                if canMatchVoices, let voiceBackend = diarization.voiceBackend {
                                    for voiceId in applied.voiceIds {
                                        guard let cluster = applied.voiceIdToNativeSpeaker[voiceId] else { continue }
                                        let otherRanges = turns
                                            .filter { $0.speaker != cluster && $0.endMs > $0.startMs }
                                            .map { $0.startMs..<$0.endMs }
                                        if let print = extractVoicePrint(
                                            speakerId: voiceId,
                                            groupBuffer: groupBuffer,
                                            groupItemIndices: groupItemIndices,
                                            otherRanges: otherRanges,
                                            voiceBackend: voiceBackend,
                                            config: diarization.config
                                        ) {
                                            voiceMatchPrints.append(print)
                                            voiceMatchVoiceSourceBySpeaker[voiceId] = groupVoiceSource
                                        }
                                    }
                                }
                            } else {
                                // D24 inconclusive rule: fewer than 2 voices received words; retain original
                                // D11 group ID and name untouched.
                                separatedSpeakerIDs.insert(groupId)
                            }
                        }
                    }
                }

                // D25 / D-1369: Undivided speakers (skipped diarization groups such as multi-remote
                // participant tracks, inconclusive diarization groups, empty turns, etc.) except
                // undivided `me` also contribute voiceprints for meeting-wide saved-voice matching.
                if !groupSplitConclusively,
                   groupId != "me",
                   canMatchVoices,
                   let voiceBackend = diarization.voiceBackend {
                    if let print = extractVoicePrint(
                        speakerId: groupId,
                        groupBuffer: groupBuffer,
                        groupItemIndices: groupItemIndices,
                        otherRanges: nil,
                        voiceBackend: voiceBackend,
                        config: diarization.config
                    ) {
                        voiceMatchPrints.append(print)
                    }
                }
            }

            // D25: Run saved-voice matching once across all collected prints in the meeting so
            // rivalry protection spans across groups.
            // The person using the app may have renamed or forgotten someone while
            // this worker was transcribing. Only match against voices still saved.
            if !voiceMatchPrints.isEmpty, let currentSavedVoices = diarization?.currentSavedVoices(),
               !currentSavedVoices.isEmpty {
                let voicesById = Dictionary(uniqueKeysWithValues: currentSavedVoices.map { ($0.id, $0) })
                for match in VoiceMatcher.assign(voiceMatchPrints, voices: currentSavedVoices) where match.automatic {
                    guard let voice = voicesById[match.voiceID] else { continue }
                    if let groupVoiceSource = voiceMatchVoiceSourceBySpeaker[match.speaker] {
                        diarizedSpeakerMeta[match.speaker] = DiarizedSpeakerMetadata(
                            name: voice.name,
                            provenance: "recognised",
                            voiceSource: groupVoiceSource
                        )
                    } else {
                        recognisedUndividedSpeakers[match.speaker] = voice.name
                    }
                }
            }
            progressEmitter.enterSaving()
            if !persistedGroupEntries.isEmpty, let diarization {
                let doc = D24Diarization.SpeakerTurnsDocument(
                    model: diarization.diarizer.modelIdentity,
                    params: .init(
                        minDurationOn: Double(diarization.config.minDurationOnSeconds),
                        minDurationOff: Double(diarization.config.minDurationOffSeconds)
                    ),
                    groups: persistedGroupEntries
                )
                try doc.saveAtomically(to: directory)
            }
            try publish(status: "done")
            // Separate best-effort revision: a title failure must never fail ASR.
            // Read only this folder so merged and hidden speakers are resolved.
            if !received, let completedRevision,
               let completed = scanner.meeting(at: directory),
               completed.titleIsUntitled, completed.metadataRevision == completedRevision {
                try? GeneratedTitle.publishDraft(for: completed)
            }
            SegmentRecognitionCache.Store.remove(in: directory)
            progressEmitter.finish()
        } catch {
            var markedFailed = false
            try? failAttemptUnderHeldLock(directory: directory, id: meeting.id, markedFailed: &markedFailed)
            throw error
        }
    }
    /// D56/D57 (GNOME R76): a track is silent with fewer than 32 non-zero frames. Frames are
    /// floor(rate × 32 / 1000) native samples, non-overlapping from the file's first sample, and a
    /// trailing partial frame never counts; a frame is non-zero if any sample on any channel is
    /// != 0 (DC counts). Reads the WAV directly and stops at the 32nd frame. A file this reader
    /// does not understand is never called silent.
    ///
    /// Like the decoder and the Library scanner, a Zirmeto WAV (the canonical 44-byte header)
    /// is judged on its physical complete frames: a recovered track's checkpoint header can
    /// declare fewer bytes than were written, or more than exist. Other layouts keep their
    /// declared size, bounded by what is on disk.
    static let silentFrameLimit = 32
    static func isSilent(wav url: URL) -> Bool {
        guard let count = countNonZeroD56Frames(wav: url, limit: silentFrameLimit) else { return false }
        return count < silentFrameLimit
    }
    /// D56 rotated-span verdict: each physical span file is framed from its own first sample
    /// (discarding trailing partial frames) and complete non-zero frame counts are summed.
    static func isSilent(wavs urls: [URL]) -> Bool {
        var found = 0
        for url in urls {
            guard let count = countNonZeroD56Frames(wav: url, limit: silentFrameLimit - found) else { return false }
            found += count
            if found >= silentFrameLimit { return false }
        }
        return true
    }
    static func countNonZeroD56Frames(wav url: URL, limit: Int = silentFrameLimit) -> Int? {
        guard limit > 0 else { return 0 }
        guard let handle = try? FileHandle(forReadingFrom:url) else { return nil }
        defer { try? handle.close() }
        guard let header = try? handle.read(upToCount:12), header.count == 12,
              header.prefix(4) == Data("RIFF".utf8), header[8..<12] == Data("WAVE".utf8) else { return nil }
        func u32(_ d: Data, _ at: Int) -> Int { Int(d[d.startIndex+at]) | Int(d[d.startIndex+at+1]) << 8 | Int(d[d.startIndex+at+2]) << 16 | Int(d[d.startIndex+at+3]) << 24 }
        func u16(_ d: Data, _ at: Int) -> Int { Int(d[d.startIndex+at]) | Int(d[d.startIndex+at+1]) << 8 }
        var channels = 0, rate = 0, bits = 0, fmtSize = 0, offset: UInt64 = 12
        while let chunk = try? { try handle.seek(toOffset:offset); return try handle.read(upToCount:8) }(), chunk.count == 8 {
            let size = u32(chunk,4), body = offset + 8
            if chunk.prefix(4) == Data("fmt ".utf8) {
                guard size >= 16, let fmt = try? handle.read(upToCount:16), fmt.count == 16, u16(fmt,0) == 1 || u16(fmt,0) == 0xFFFE else { return nil }
                channels = u16(fmt,2); rate = u32(fmt,4); bits = u16(fmt,14); fmtSize = size
            } else if chunk.prefix(4) == Data("data".utf8) {
                guard channels > 0, rate > 0, bits == 16 else { return nil }
                let frameBytes = rate * 32 / 1000 * channels * 2
                guard frameBytes > 0 else { return nil }
                // nil: read to the end of the file, as the decoder does for a Zirmeto WAV.
                var remaining: Int? = fmtSize == 16 && body == 44 ? nil : size / frameBytes
                var found = 0
                while remaining.map({ $0 > 0 }) ?? true {
                    let count = min(remaining ?? 256,256)
                    guard let block = try? handle.read(upToCount:count * frameBytes) else { break }
                    // A short read still holds complete frames; only a trailing partial frame is dropped.
                    let complete = block.count / frameBytes
                    found += block.withUnsafeBytes { raw -> Int in
                        let samples = raw.bindMemory(to:Int16.self), per = frameBytes / 2
                        return (0..<complete).filter { f in samples[(f*per)..<((f+1)*per)].contains { $0 != 0 } }.count
                    }
                    if found >= limit { return found }
                    if complete < count { break }
                    remaining = remaining.map { $0 - count }
                }
                return found
            }
            offset = body + UInt64(size) + UInt64(size & 1)
        }
        return nil
    }
    /// Stored gap ranges as presence gaps. Gap frames are at the track's own rate;
    /// they are carried as milliseconds.
    static func presenceGaps(_ track: LibraryAudioTrack) -> [TrackPresence.Gap]? { presenceGaps(track.gaps,sampleRate:track.sampleRate) }
    static func presenceGaps(_ gaps: [TrackPresence.Gap]?, sampleRate: Int?) -> [TrackPresence.Gap]? {
        let rate = Double(sampleRate ?? 48000)
        return gaps?.map { TrackPresence.Gap(atMs:$0.atMs,durationMs:$0.frames.map { Double($0)*1000/rate } ?? $0.durationMs,frames:nil,kind:$0.kind) }
    }
    /// The session-millisecond windows of a 16 kHz track that are recognized: owned
    /// time (D49/D33) minus stored gap ranges (D52.2; prefix and padding are absence).
    /// Unknown time is kept because its audio exists. nil keeps the whole track.
    static func ownedWindows(offsetMs offset: Double, sampleCount: Int, kind: String, gaps: [TrackPresence.Gap]?, ownership: OthersOwnership?) -> [(Double,Double)]? {
        let end = offset + Double(sampleCount)/16
        let mask = ownership.map { $0.owned(kind:kind,startMs:offset,endMs:end).map { (start:$0.0,end:$0.1) } }
        return ownedWindows(offsetMs:offset,sampleCount:sampleCount,gaps:gaps,mask:mask)
    }
    /// The same, with the ownership already resolved to session-millisecond windows.
    static func ownedWindows(offsetMs offset: Double, sampleCount: Int, gaps: [TrackPresence.Gap]?, mask: [TrackPresence.Window]?) -> [(Double,Double)]? {
        guard mask != nil || gaps?.isEmpty == false else { return nil }
        let presence = TrackPresence.windows(startOffsetMs:offset,sampleRate:16000,frames:UInt64(sampleCount),gaps:gaps,ownership:mask)
        // Present and unknown windows are disjoint; together they are the kept time.
        return (presence.present + presence.unknown).sorted { $0.start < $1.start }.map { ($0.start,$0.end) }
    }
    /// D63 #3: a word is written only when its exact midpoint M = 8 × (startMs + endMs), in 16 kHz
    /// session samples, lies in one of its track's kept ranges (owned present-or-unknown time,
    /// track-local from the D55 placement `startSample`), compared in session samples. A word
    /// clamped to zero length at the end of presence (G11) lands on the end and is not written.
    static func writes(startMs: Int64, endMs: Int64, kept: [Range<Int>], startSample: Int) -> Bool {
        let m = 8 * (Int(startMs) + Int(endMs))
        return kept.contains { startSample + $0.lowerBound <= m && m < startSample + $0.upperBound }
    }
    /// Track-local 16 kHz sample ranges of `owned`, on the D52.2 presence grid.
    static func keptRanges(_ owned: [(Double,Double)], offsetMs offset: Double, sampleCount: Int) -> [Range<Int>] {
        owned.compactMap { range -> Range<Int>? in
            let a = max(0,Int(((range.0-offset)*16 - 1e-6).rounded(.up))), b = min(sampleCount,Int(((range.1-offset)*16 - 1e-6).rounded(.up)))
            return b > a ? a..<b : nil
        }
    }
    /// D52.4 R71 activity of one track: time outside `kept` is fed as silence.
    static func activity(_ audio: SegmentedAudio, kept: [Range<Int>]) throws -> RecognitionFallback.ActivityMeter {
        var meter = RecognitionFallback.ActivityMeter(), cursor = 0
        for range in kept {
            if range.lowerBound > cursor { meter.feedSilence(range.lowerBound - cursor) }
            var at = range.lowerBound
            while at < range.upperBound {
                let end = min(range.upperBound,at + 240000)
                meter.feed(try audio.samples(.init(startSample:at,endSample:end,reason:"activity"))); at = end
            }
            cursor = range.upperBound
        }
        return meter
    }
    private static func atomicTranscript(_ data: Data, directory: URL) throws {
        let temp = directory.appendingPathComponent(".transcript-" + UUID().uuidString + ".tmp")
        guard FileManager.default.createFile(atPath: temp.path, contents: nil, attributes: [.posixPermissions: 0o600]) else { throw TranscriptionFailure.invalidMeeting }
        defer { try? FileManager.default.removeItem(at: temp) }
        let stream = try FileHandle(forWritingTo: temp); defer { try? stream.close() }
        try stream.write(contentsOf: data); try stream.synchronize()
        guard rename(temp.path, directory.appendingPathComponent("transcript.json").path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    /// Start-sorted diarization span index with prefix-max ends for O(log S) overlap,
    /// unrestricted nearest-turn fallback, and clean-clip queries on long (11-hour) recordings.
    struct DiarizationSpanIndex {
        let spans: [LiveDiarizationSpan]
        let prefixMaxEnd: [Int]
        let prefixBestEndIndex: [Int]
        let firstAppearanceOrder: [Int32: Int]

        init(sortedSpans: [LiveDiarizationSpan]) {
            self.spans = sortedSpans
            var maxEnds: [Int] = []
            var bestEndIndices: [Int] = []
            var order: [Int32: Int] = [:]
            maxEnds.reserveCapacity(sortedSpans.count)
            bestEndIndices.reserveCapacity(sortedSpans.count)
            var running = Int.min
            var runningBestIdx = 0
            for (idx, span) in sortedSpans.enumerated() {
                if order[span.speakerCluster] == nil {
                    order[span.speakerCluster] = order.count
                }
                if span.endSample > running {
                    running = span.endSample
                    runningBestIdx = idx
                }
                maxEnds.append(running)
                bestEndIndices.append(runningBestIdx)
            }
            self.prefixMaxEnd = maxEnds
            self.prefixBestEndIndex = bestEndIndices
            self.firstAppearanceOrder = order
        }

        /// Returns the smallest index `i` such that `prefixMaxEnd[i] > target`, or `spans.count`.
        func firstIndexWithEndAfter(_ target: Int) -> Int {
            var lo = 0
            var hi = prefixMaxEnd.count
            while lo < hi {
                let mid = lo + (hi - lo) / 2
                if prefixMaxEnd[mid] <= target {
                    lo = mid + 1
                } else {
                    hi = mid
                }
            }
            return lo
        }

        private func firstIndexWithEndAtOrAfter(_ target: Int) -> Int {
            var lo = 0
            var hi = prefixMaxEnd.count
            while lo < hi {
                let mid = lo + (hi - lo) / 2
                if prefixMaxEnd[mid] < target {
                    lo = mid + 1
                } else {
                    hi = mid
                }
            }
            return lo
        }

        private func firstIndexWithStartAfter(_ target: Int) -> Int {
            var lo = 0
            var hi = spans.count
            while lo < hi {
                let mid = lo + (hi - lo) / 2
                if spans[mid].startSample <= target {
                    lo = mid + 1
                } else {
                    hi = mid
                }
            }
            return lo
        }

        func resolveSpeakerID(
            range: Range<Int>,
            clusterMap: [Int32: String],
            fallback: String
        ) -> String {
            guard !spans.isEmpty else { return fallback }
            var overlapByCluster: [Int32: Int] = [:]
            var encounterOrder: [Int32] = []
            var idx = firstIndexWithEndAfter(range.lowerBound)
            while idx < spans.count {
                let span = spans[idx]
                if span.startSample >= range.upperBound { break }
                let overlap = min(range.upperBound, span.endSample) - max(range.lowerBound, span.startSample)
                if overlap > 0 {
                    if let existing = overlapByCluster[span.speakerCluster] {
                        overlapByCluster[span.speakerCluster] = existing + overlap
                    } else {
                        overlapByCluster[span.speakerCluster] = overlap
                        encounterOrder.append(span.speakerCluster)
                    }
                }
                idx += 1
            }
            if !encounterOrder.isEmpty {
                var bestCluster = encounterOrder[0]
                var bestOverlap = overlapByCluster[bestCluster]!
                for cluster in encounterOrder.dropFirst() {
                    let overlap = overlapByCluster[cluster]!
                    if overlap > bestOverlap {
                        bestCluster = cluster
                        bestOverlap = overlap
                    }
                }
                if let id = clusterMap[bestCluster] { return id }
            }
            // D24 unrestricted nearest-turn fallback, breaking ties in sorted turn order.
            var zeroIdx = firstIndexWithEndAtOrAfter(range.lowerBound)
            while zeroIdx < spans.count {
                let span = spans[zeroIdx]
                if span.startSample > range.upperBound { break }
                if span.endSample >= range.lowerBound, let id = clusterMap[span.speakerCluster] {
                    return id
                }
                zeroIdx += 1
            }
            let afterIdx = firstIndexWithStartAfter(range.upperBound)
            let beforeSpan: LiveDiarizationSpan? = afterIdx > 0 ? spans[prefixBestEndIndex[afterIdx - 1]] : nil
            let afterSpan: LiveDiarizationSpan? = afterIdx < spans.count ? spans[afterIdx] : nil
            let chosen: LiveDiarizationSpan
            switch (beforeSpan, afterSpan) {
            case let (b?, a?):
                let beforeGap = range.lowerBound - b.endSample
                let afterGap = a.startSample - range.upperBound
                chosen = beforeGap <= afterGap ? b : a
            case let (b?, nil):
                chosen = b
            case let (nil, a?):
                chosen = a
            case (nil, nil):
                return fallback
            }
            return clusterMap[chosen.speakerCluster] ?? fallback
        }
    }

    private static func parseDiarizationModelIdentity(_ identity: String) -> (modelId: String, modelRevision: String) {
        let parts = identity.split(separator: "@", maxSplits: 1).map(String.init)
        let id = parts.first.flatMap { $0.isEmpty ? nil : $0 } ?? "nemotron-3-diarization-int8"
        let rawRev = parts.count > 1 ? parts[1] : ""
        let isValidHex = rawRev.utf8.count == 64 && rawRev.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
        let rev = isValidHex ? rawRev : String(repeating: "0", count: 64)
        return (id, rev)
    }
}
