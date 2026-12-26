// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import CryptoKit
import ZirmetoLibrary
import ZirmetoRecording

/// Tier 1 zero-ML track speaker resolution and Tier 2 mixed-audio eligibility (D118 / D-1369).
public enum LiveSpeakerTrackResolver {
    /// Resolves the Tier 1 speaker header for a track from `session.json` at zero ML cost:
    /// - Local microphone -> `"You"` (`live.speaker.you`)
    /// - Browser Companion remote participant (`labelSource == "dom"`) -> participant name
    /// - System audio / unseparated remote -> `"Others"` (`live.speaker.others`)
    public static func resolveTrackSpeaker(
        track: RecordingTrack,
        youLabel: String,
        othersLabel: String,
        colourIndex: Int
    ) -> LiveSpeakerInfo {
        if ["microphone", "local"].contains(track.kind) {
            return LiveSpeakerInfo(id: "me", name: youLabel, provenance: .track, colourIndex: colourIndex)
        }
        if track.kind == "system" {
            return LiveSpeakerInfo(id: "others", name: othersLabel, provenance: .track, colourIndex: colourIndex)
        }
        let participantName = LibraryAudioTrack.participantName(
            label: track.label,
            labelSource: track.labelSource,
            kind: track.kind
        )
        let speaker = TranscriptSpeaker.fromTrack(
            id: track.id,
            kind: track.kind,
            sourceTrackID: track.sourceTrackId,
            me: youLabel,
            others: othersLabel,
            participantName: participantName
        )
        return LiveSpeakerInfo(
            id: speaker.id,
            name: speaker.name ?? othersLabel,
            provenance: .track,
            colourIndex: colourIndex
        )
    }

    /// Returns `true` when `track` belongs to a D24 / D121 diarization-eligible group
    /// across the complete session layout in `manifest` (including silent tracks and
    /// `sourceTrackId` grouping).
    public static func isMixedAudioTrack(_ track: RecordingTrack, in manifest: RecordingManifest) -> Bool {
        func makeInput(_ t: RecordingTrack) -> D24Diarization.GroupTrackInput {
            let participantName = LibraryAudioTrack.participantName(
                label: t.label,
                labelSource: t.labelSource,
                kind: t.kind
            )
            return D24Diarization.GroupTrackInput(
                id: t.id,
                kind: t.kind,
                sourceTrackId: t.sourceTrackId,
                participantName: participantName,
                labelSource: t.labelSource,
                startOffsetMs: Int64((t.startOffsetMs ?? 0).rounded()),
                frames: Int64(t.frames),
                sampleRate: t.sampleRate
            )
        }
        var inputs = manifest.tracks.map(makeInput)
        if !manifest.tracks.contains(where: { $0.id == track.id }) {
            inputs.append(makeInput(track))
        }
        let groups = D24Diarization.groupTracks(origin: "own", tracks: inputs)
        return groups.first(where: { $0.tracks.contains(track.id) })?.eligible ?? false
    }

    /// Returns `true` when `track` is an unnamed non-`me` track eligible for
    /// single-speaker live CAM++ saved-voice matching even when Sortformer
    /// diarization is skipped (e.g. unnamed `remote` tracks in multi-remote SFU
    /// calls, HARMONY §3.1).
    public static func isSingleSpeakerVoiceMatchEligible(
        _ track: RecordingTrack,
        in manifest: RecordingManifest
    ) -> Bool {
        guard !isMixedAudioTrack(track, in: manifest) else { return false }
        if ["microphone", "local"].contains(track.kind) { return false }
        let participantName = LibraryAudioTrack.participantName(
            label: track.label,
            labelSource: track.labelSource,
            kind: track.kind
        )
        return participantName == nil
    }
}

/// Records that a tentatively created provisional diarization speaker (`fromSpeakerId`)
/// was reconciled back into an earlier speaker (`to`) once enough identity evidence arrived.
public struct LiveSpeakerMerge: Equatable, Sendable {
    public let fromSpeakerId: String
    public let to: LiveSpeakerInfo

    public init(fromSpeakerId: String, to: LiveSpeakerInfo) {
        self.fromSpeakerId = fromSpeakerId
        self.to = to
    }
}

/// One diarized speech span in 16 kHz mono track-local samples, optionally carrying
/// native float32 seconds from the diarizer backend for exact D24 turn normalization.
public struct LiveDiarizationSpan: Codable, Equatable, Sendable {
    public let startSample: Int
    public let endSample: Int
    public let speakerCluster: Int32
    /// Native backend start time in seconds (float32-precision), preserved verbatim for D24
    /// `truncate(Double(Float(seconds)) * 1000)` normalization without sample-rounding drift.
    public let startSeconds: Double?
    /// Native backend end time in seconds (float32-precision), preserved verbatim for D24
    /// `truncate(Double(Float(seconds)) * 1000)` normalization without sample-rounding drift.
    public let endSeconds: Double?

    public init(
        startSample: Int,
        endSample: Int,
        speakerCluster: Int32,
        startSeconds: Double? = nil,
        endSeconds: Double? = nil
    ) {
        self.startSample = startSample
        self.endSample = endSample
        self.speakerCluster = speakerCluster
        self.startSeconds = startSeconds
        self.endSeconds = endSeconds
    }
}

/// Abstraction over Nemotron/Sortformer diarization so `LiveDiarizationCoordinator`
/// is 100% deterministically unit-testable offline without native ONNX weights.
public protocol LiveDiarizerBackend: Sendable {
    var modelIdentity: String { get }
    func diarize(samples: [Float]) throws -> [LiveDiarizationSpan]
    /// Zero-copy buffer-pointer entry point used by file-backed offline finalization
    /// so long recordings are diarized without materializing a full-track `[Float]` copy.
    func diarize(samples: UnsafeBufferPointer<Float>) throws -> [LiveDiarizationSpan]
    /// Zero-copy entry point with optional chunk-level progress reporting `(processedChunks, totalChunks)`.
    func diarize(
        samples: UnsafeBufferPointer<Float>,
        onProgress: (@Sendable (_ processedChunks: Int32, _ totalChunks: Int32) -> Void)?
    ) throws -> [LiveDiarizationSpan]
}

public extension LiveDiarizerBackend {
    func diarize(samples: UnsafeBufferPointer<Float>) throws -> [LiveDiarizationSpan] {
        try diarize(samples: Array(samples))
    }

    func diarize(
        samples: UnsafeBufferPointer<Float>,
        onProgress: (@Sendable (_ processedChunks: Int32, _ totalChunks: Int32) -> Void)?
    ) throws -> [LiveDiarizationSpan] {
        try diarize(samples: samples)
    }
}

/// Abstraction over CAM++ 512-dim voiceprint extraction for opportunistic live matching.
public protocol LiveVoiceEmbeddingBackend: Sendable {
    func computeEmbedding(samples: [Float]) throws -> [Float]
}

/// Configuration for streaming Sortformer windows and opportunistic live CAM++ matching.
public struct LiveDiarizationConfig: Codable, Equatable, Sendable {
    /// Maximum input length (27.19 s at 16 kHz) that stays within a single Sortformer model chunk.
    public static let maxSingleChunkSamples = 435_040

    public var sampleRate: Int
    public var windowSamples: Int
    public var stepSamples: Int
    public var minCleanSpeechSamplesForVoiceMatch: Int
    public var maxVoiceClipSamples: Int
    public var minDurationOnSeconds: Float
    public var minDurationOffSeconds: Float

    public init(
        sampleRate: Int = 16_000,
        windowSamples: Int = LiveDiarizationConfig.maxSingleChunkSamples,
        stepSamples: Int = 14 * 16_000,
        minCleanSpeechSamplesForVoiceMatch: Int = 4 * 16_000,
        maxVoiceClipSamples: Int = 45 * 16_000,
        minDurationOnSeconds: Float = 0.0,
        minDurationOffSeconds: Float = 0.0
    ) {
        self.sampleRate = max(8_000, sampleRate)
        self.windowSamples = min(Self.maxSingleChunkSamples, max(16_000, windowSamples))
        self.stepSamples = max(8_000, min(stepSamples, self.windowSamples))
        self.minCleanSpeechSamplesForVoiceMatch = max(16_000, minCleanSpeechSamplesForVoiceMatch)
        self.maxVoiceClipSamples = max(self.minCleanSpeechSamplesForVoiceMatch, maxVoiceClipSamples)
        self.minDurationOnSeconds = max(0, minDurationOnSeconds)
        self.minDurationOffSeconds = max(0, minDurationOffSeconds)
    }
}

/// Serialized live diarization & embedding state handed off at Stop time,
/// subject to `LiveDiarizationBatchEquivalenceGate` before reuse (D118 / HARMONY §3.1).
public struct LiveDiarizationSnapshot: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1

    public let schemaVersion: Int
    public let trackId: String
    public let modelIdentity: String
    public let config: LiveDiarizationConfig
    public let groupedPCMSha256: String
    public let groupedPCMSampleCount: Int
    public let wasShed: Bool
    public let wasInterrupted: Bool
    /// `true` ONLY when the live diarizer preserved exact offline streaming/batch state
    /// across the entire track. Rolling independent window calls reset the backend speaker
    /// cache and therefore always record `false`, forcing deterministic offline diarization
    /// at Stop time until batch equivalence is demonstrated.
    public let isBatchEquivalent: Bool
    public let spans: [LiveDiarizationSpan]
    public let speakerEmbeddings: [Int32: [Float]]
    public let stateChecksum: String

    public init(
        schemaVersion: Int = LiveDiarizationSnapshot.currentSchemaVersion,
        trackId: String,
        modelIdentity: String,
        config: LiveDiarizationConfig,
        groupedPCMSha256: String,
        groupedPCMSampleCount: Int,
        wasShed: Bool,
        wasInterrupted: Bool,
        isBatchEquivalent: Bool = false,
        spans: [LiveDiarizationSpan],
        speakerEmbeddings: [Int32: [Float]],
        stateChecksum: String? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.trackId = trackId
        self.modelIdentity = modelIdentity
        self.config = config
        self.groupedPCMSha256 = groupedPCMSha256
        self.groupedPCMSampleCount = groupedPCMSampleCount
        self.wasShed = wasShed
        self.wasInterrupted = wasInterrupted
        self.isBatchEquivalent = isBatchEquivalent
        self.spans = spans
        self.speakerEmbeddings = speakerEmbeddings
        self.stateChecksum = stateChecksum ?? Self.computeChecksum(
            schemaVersion: schemaVersion,
            trackId: trackId,
            modelIdentity: modelIdentity,
            config: config,
            groupedPCMSha256: groupedPCMSha256,
            groupedPCMSampleCount: groupedPCMSampleCount,
            isBatchEquivalent: isBatchEquivalent,
            spans: spans
        )
    }

    public func computedStateChecksum() -> String {
        Self.computeChecksum(
            schemaVersion: schemaVersion,
            trackId: trackId,
            modelIdentity: modelIdentity,
            config: config,
            groupedPCMSha256: groupedPCMSha256,
            groupedPCMSampleCount: groupedPCMSampleCount,
            isBatchEquivalent: isBatchEquivalent,
            spans: spans
        )
    }

    public static func computeChecksum(
        schemaVersion: Int,
        trackId: String,
        modelIdentity: String,
        config: LiveDiarizationConfig,
        groupedPCMSha256: String,
        groupedPCMSampleCount: Int,
        isBatchEquivalent: Bool = false,
        spans: [LiveDiarizationSpan]
    ) -> String {
        var hasher = SHA256()
        func feed(_ s: String) { hasher.update(data: Data(s.utf8)); hasher.update(data: Data([0])) }
        feed("v\(schemaVersion)")
        feed(trackId)
        feed(modelIdentity)
        feed("\(config.sampleRate):\(config.windowSamples):\(config.stepSamples):\(config.minDurationOnSeconds.bitPattern):\(config.minDurationOffSeconds.bitPattern)")
        feed(groupedPCMSha256)
        feed("\(groupedPCMSampleCount)")
        feed(isBatchEquivalent ? "batch-eq:1" : "batch-eq:0")
        for span in spans {
            if let s = span.startSeconds, let e = span.endSeconds {
                feed("\(span.startSample):\(span.endSample):\(span.speakerCluster):\(s.bitPattern):\(e.bitPattern)")
            } else {
                feed("\(span.startSample):\(span.endSample):\(span.speakerCluster)")
            }
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Computes canonical SHA-256 of 16 kHz mono float32 PCM samples (little-endian IEEE-754)
    /// without allocating a full-size temporary buffer.
    public static func pcmSha256(_ samples: [Float]) -> String {
        var hasher = SHA256()
        updatePCMHasher(&hasher, samples: samples)
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    public static func updatePCMHasher(_ hasher: inout SHA256, samples: [Float]) {
        guard !samples.isEmpty else { return }
        #if _endian(little)
        samples.withUnsafeBytes { hasher.update(data: $0) }
        #else
        let chunkSize = 16_384
        var buffer = [UInt32](repeating: 0, count: min(chunkSize, samples.count))
        var offset = 0
        while offset < samples.count {
            let take = min(chunkSize, samples.count - offset)
            for i in 0..<take {
                buffer[i] = samples[offset + i].bitPattern.littleEndian
            }
            buffer.withUnsafeBytes { raw in
                hasher.update(data: UnsafeRawBufferPointer(start: raw.baseAddress, count: take * MemoryLayout<UInt32>.stride))
            }
            offset += take
        }
        #endif
    }
}

/// D118 / HARMONY §3.1 Stop-time batch-equivalence gate for desktop live-diarization reuse.
///
/// Live diarization state is reused at Stop ONLY when:
/// 1. Schema version matches `LiveDiarizationSnapshot.currentSchemaVersion`.
/// 2. Live diarization was never shed or interrupted during recording.
/// 3. Model identity and diarization config match the offline batch config exactly.
/// 4. Grouped PCM SHA-256 and sample count match the finalized track audio exactly.
/// 5. Serialized state checksum validates cleanly.
///
/// Any validation miss falls back deterministically to offline diarization while
/// retaining valid `cassini.recognition-cache.v2` ASR cache entries.
public enum LiveDiarizationBatchEquivalenceGate {
    public enum FallbackReason: String, Equatable, Sendable {
        case missingSnapshot
        case schemaMismatch
        case shedDuringRecording
        case interrupted
        case batchEquivalenceUnverified
        case modelMismatch
        case configMismatch
        case pcmMismatch
        case checksumMismatch
    }

    public enum ValidationResult: Equatable, Sendable {
        case reuse(LiveDiarizationSnapshot)
        case fallbackToOffline(FallbackReason)
    }

    /// Cheap metadata pre-check run before streaming/hashing PCM so ineligible snapshots
    /// never pay an unnecessary full-track SHA-256 pass.
    private static func validatePreconditions(
        snapshot: LiveDiarizationSnapshot?,
        expectedModelIdentity: String,
        expectedConfig: LiveDiarizationConfig,
        groupedPCMSampleCount: Int
    ) -> ValidationResult {
        guard let snapshot else { return .fallbackToOffline(.missingSnapshot) }
        guard snapshot.schemaVersion == LiveDiarizationSnapshot.currentSchemaVersion else {
            return .fallbackToOffline(.schemaMismatch)
        }
        guard !snapshot.wasShed else { return .fallbackToOffline(.shedDuringRecording) }
        guard !snapshot.wasInterrupted else { return .fallbackToOffline(.interrupted) }
        guard snapshot.isBatchEquivalent else { return .fallbackToOffline(.batchEquivalenceUnverified) }
        guard snapshot.modelIdentity == expectedModelIdentity else {
            return .fallbackToOffline(.modelMismatch)
        }
        guard snapshot.config == expectedConfig else {
            return .fallbackToOffline(.configMismatch)
        }
        guard snapshot.groupedPCMSampleCount == groupedPCMSampleCount else {
            return .fallbackToOffline(.pcmMismatch)
        }
        return .reuse(snapshot)
    }

    public static func validate(
        snapshot: LiveDiarizationSnapshot?,
        expectedModelIdentity: String,
        expectedConfig: LiveDiarizationConfig,
        groupedPCMSha256: String,
        groupedPCMSampleCount: Int
    ) -> ValidationResult {
        switch validatePreconditions(
            snapshot: snapshot,
            expectedModelIdentity: expectedModelIdentity,
            expectedConfig: expectedConfig,
            groupedPCMSampleCount: groupedPCMSampleCount
        ) {
        case .fallbackToOffline(let reason):
            return .fallbackToOffline(reason)
        case .reuse(let valid):
            guard valid.groupedPCMSha256 == groupedPCMSha256 else {
                return .fallbackToOffline(.pcmMismatch)
            }
            guard valid.stateChecksum == valid.computedStateChecksum() else {
                return .fallbackToOffline(.checksumMismatch)
            }
            return .reuse(valid)
        }
    }

    /// Resolves final diarization spans at Stop time using bounded/file-backed PCM callbacks:
    /// checks cheap metadata preconditions before hashing PCM, reuses validated batch-equivalent
    /// live state only when verified, and otherwise deterministically runs offline diarization.
    public static func resolveFinalSpans(
        snapshot: LiveDiarizationSnapshot?,
        expectedModelIdentity: String,
        expectedConfig: LiveDiarizationConfig,
        groupedPCMSampleCount: Int,
        computePCMSha256: () throws -> String,
        runOffline: () throws -> [LiveDiarizationSpan]
    ) throws -> (spans: [LiveDiarizationSpan], reusedLive: Bool, fallbackReason: FallbackReason?) {
        switch validatePreconditions(
            snapshot: snapshot,
            expectedModelIdentity: expectedModelIdentity,
            expectedConfig: expectedConfig,
            groupedPCMSampleCount: groupedPCMSampleCount
        ) {
        case .fallbackToOffline(let reason):
            let offlineSpans = try runOffline()
            return (offlineSpans, false, reason)
        case .reuse(let candidate):
            let pcmHash = try computePCMSha256()
            switch validate(
                snapshot: candidate,
                expectedModelIdentity: expectedModelIdentity,
                expectedConfig: expectedConfig,
                groupedPCMSha256: pcmHash,
                groupedPCMSampleCount: groupedPCMSampleCount
            ) {
            case .reuse(let valid):
                return (valid.spans, true, nil)
            case .fallbackToOffline(let reason):
                let offlineSpans = try runOffline()
                return (offlineSpans, false, reason)
            }
        }
    }

    /// Convenience overload for in-memory test buffers.
    public static func resolveFinalSpans(
        snapshot: LiveDiarizationSnapshot?,
        expectedModelIdentity: String,
        expectedConfig: LiveDiarizationConfig,
        groupedPCM: [Float],
        runOffline: ([Float]) throws -> [LiveDiarizationSpan]
    ) throws -> (spans: [LiveDiarizationSpan], reusedLive: Bool, fallbackReason: FallbackReason?) {
        try resolveFinalSpans(
            snapshot: snapshot,
            expectedModelIdentity: expectedModelIdentity,
            expectedConfig: expectedConfig,
            groupedPCMSampleCount: groupedPCM.count,
            computePCMSha256: { LiveDiarizationSnapshot.pcmSha256(groupedPCM) },
            runOffline: { try runOffline(groupedPCM) }
        )
    }
}

/// Coordinates Tier 2 streaming Sortformer diarization and opportunistic live CAM++
/// voiceprint matching for mixed audio tracks during recording (D118 / D-1369).
///
/// Designed to run strictly off `@MainActor` inside the utility-QoS `SessionFollower` thread.
public final class LiveDiarizationCoordinator: @unchecked Sendable {
    private final class TrackDiarizationState {
        let trackId: String
        var pcmBuffer: [Float] = []
        var pcmBufferStartSample: Int = 0
        var totalSamples: Int = 0
        var pcmHasher = SHA256()
        var processedUpToSample: Int = 0
        var continuousFromSample: Int = 0
        func finishedWindow(start: Int, end: Int) {
            if start > processedUpToSample {
                continuousFromSample = start
                wasInterrupted = true
            }
            processedUpToSample = end
        }
        var nextWindowEndSample: Int
        var wasShed = false
        var wasInterrupted = false

        var spans: [LiveDiarizationSpan] = []
        var nextSpeakerOrdinal: Int32 = 1
        var speakersByCluster: [Int32: LiveSpeakerInfo] = [:]
        var lastActiveSampleByCluster: [Int32: Int] = [:]
        var voiceClipsByCluster: [Int32: [Float]] = [:]
        var lastVoiceMatchClipCount: [Int32: Int] = [:]
        var embeddingsByCluster: [Int32: [Float]] = [:]
        var pendingMerges: [LiveSpeakerMerge] = []

        init(trackId: String, windowSamples: Int) {
            self.trackId = trackId
            self.nextWindowEndSample = windowSamples
        }
    }

    private final class SingleSpeakerVoiceState {
        let speakerId: String
        var trackIds: Set<String>
        var baseSpeaker: LiveSpeakerInfo
        var currentSpeaker: LiveSpeakerInfo
        var voiceClip: [Float] = []
        var lastVoiceMatchClipCount: Int = 0
        var embedding: [Float]?

        init(speaker: LiveSpeakerInfo, trackId: String) {
            self.speakerId = speaker.id
            self.trackIds = [trackId]
            self.baseSpeaker = speaker
            self.currentSpeaker = speaker
        }
    }

    private struct DiarizerAnchor {
        let globalCluster: Int32
        let startSample: Int
        let endSample: Int
    }

    private static let sameSpeakerMinCosine: Float = 0.72
    private static let sameSpeakerMinRivalMargin: Float = 0.08
    private static let maxConcurrentDiarizerSpeakers = 4

    public let config: LiveDiarizationConfig
    private let diarizer: (any LiveDiarizerBackend)?
    private let voiceBackend: (any LiveVoiceEmbeddingBackend)?
    private let voicesDirectory: URL?
    private var savedVoices: [SavedVoice]
    private var savedVoicesGeneration: Int64
    private var savedVoicesSignature: String?
    private let uiLanguage: ZirmetoLanguage
    private let lock = NSLock()
    private var tracks: [String: TrackDiarizationState] = [:]
    /// Keyed by logical speaker ID (e.g. `track-<sourceTrackId>`) so resumed Browser
    /// Companion spans sharing a `sourceTrackId` pool clips and submit one voiceprint.
    private var singleSpeakerStates: [String: SingleSpeakerVoiceState] = [:]
    private var singleSpeakerIdByTrackId: [String: String] = [:]
    private var nextNamedColourIndex = 0

    public init(
        config: LiveDiarizationConfig = LiveDiarizationConfig(),
        diarizer: (any LiveDiarizerBackend)? = nil,
        voiceBackend: (any LiveVoiceEmbeddingBackend)? = nil,
        savedVoices: [SavedVoice] = [],
        voicesDirectory: URL? = nil,
        voicesGeneration: Int64 = 0,
        voicesSignature: String? = nil,
        uiLanguage: ZirmetoLanguage = .system
    ) {
        self.config = config
        self.diarizer = diarizer
        self.voiceBackend = voiceBackend
        self.voicesDirectory = voicesDirectory
        if let voicesDirectory, savedVoices.isEmpty, voicesSignature == nil {
            let snap = SavedVoicesStore.readSnapshotReadOnly(directory: voicesDirectory)
            self.savedVoices = snap.voices
            self.savedVoicesGeneration = snap.generation
            self.savedVoicesSignature = snap.fileSignature
        } else {
            self.savedVoices = savedVoices
            self.savedVoicesGeneration = voicesGeneration
            self.savedVoicesSignature = voicesSignature
        }
        self.uiLanguage = uiLanguage
    }

    /// Discards live diarization and voice-matching state for `trackId` (e.g., when a late
    /// DOM participant name makes the track an authoritative single-speaker Tier 1 track).
    public func discardTrack(_ trackId: String) {
        lock.lock()
        defer { lock.unlock() }
        tracks.removeValue(forKey: trackId)
        if let speakerId = singleSpeakerIdByTrackId.removeValue(forKey: trackId),
           let state = singleSpeakerStates[speakerId] {
            state.trackIds.remove(trackId)
            if state.trackIds.isEmpty {
                singleSpeakerStates.removeValue(forKey: speakerId)
            }
        }
    }

    /// Returns and clears any pending returning-speaker merges recorded for `trackId`.
    public func drainSpeakerMerges(for trackId: String) -> [LiveSpeakerMerge] {
        lock.lock()
        defer { lock.unlock() }
        guard let state = tracks[trackId], !state.pendingMerges.isEmpty else { return [] }
        let merges = state.pendingMerges
        state.pendingMerges.removeAll(keepingCapacity: true)
        // A voice can change while an assignment is waiting for resume.
        return merges.map { merge in
            guard let current = state.speakersByCluster.values.first(where: { $0.id == merge.to.id }) else {
                return merge
            }
            return LiveSpeakerMerge(fromSpeakerId: merge.fromSpeakerId, to: current)
        }
    }

    /// Returns the current live speaker (possibly `.auto` matched via CAM++) for a
    /// single-speaker voice-match track, or `nil` if the track has not been registered.
    public func singleSpeaker(for trackId: String) -> LiveSpeakerInfo? {
        lock.lock()
        defer { lock.unlock() }
        if let speakerId = singleSpeakerIdByTrackId[trackId] {
            return singleSpeakerStates[speakerId]?.currentSpeaker
        }
        return singleSpeakerStates[trackId]?.currentSpeaker
    }

    /// Appends 16 kHz mono speech samples for an unnamed single-speaker non-`me` track
    /// (e.g. a remote participant in a multi-remote SFU call) for opportunistic CAM++
    /// saved-voice matching without invoking Sortformer diarization (HARMONY §3.1).
    /// Clips and embeddings are pooled by logical speaker identity (`speaker.id`) so
    /// successive spans sharing a `sourceTrackId` never compete against themselves.
    /// Returns any newly matched, renamed, or retracted speakers across tracked participants.
    public func appendSingleSpeakerVoiceSamples(
        _ samples: [Float],
        for trackId: String,
        speaker: LiveSpeakerInfo,
        sheddingLevel: LiveSheddingLevel
    ) -> [LiveSpeakerInfo] {
        guard !samples.isEmpty else { return [] }
        lock.lock()
        defer { lock.unlock() }

        let speakerId = speaker.id
        if let previousSpeakerId = singleSpeakerIdByTrackId[trackId],
           previousSpeakerId != speakerId,
           let previousState = singleSpeakerStates[previousSpeakerId] {
            previousState.trackIds.remove(trackId)
            if previousState.trackIds.isEmpty {
                singleSpeakerStates.removeValue(forKey: previousSpeakerId)
            }
        }
        singleSpeakerIdByTrackId[trackId] = speakerId

        let state = singleSpeakerStates[speakerId] ?? {
            let created = SingleSpeakerVoiceState(speaker: speaker, trackId: trackId)
            singleSpeakerStates[speakerId] = created
            return created
        }()
        state.trackIds.insert(trackId)
        state.baseSpeaker = speaker
        if state.currentSpeaker.provenance != .auto {
            state.currentSpeaker = speaker
        }

        let remainingCapacity = config.maxVoiceClipSamples - state.voiceClip.count
        if remainingCapacity > 0 {
            let take = min(samples.count, remainingCapacity)
            state.voiceClip.append(contentsOf: samples.prefix(take))
        }

        var updated: [LiveSpeakerInfo] = refreshSavedVoicesLocked()
        guard sheddingLevel.allowsVoiceMatching, let voiceBackend else {
            return updated
        }

        _ = matchSingleVoiceLocked(state, voiceBackend: voiceBackend)
        if !savedVoices.isEmpty {
            updated.append(contentsOf: recomputeGlobalVoiceAssignmentsLocked())
        }
        return updated
    }

    private func matchSingleVoiceLocked(
        _ state: SingleSpeakerVoiceState,
        voiceBackend: any LiveVoiceEmbeddingBackend
    ) -> Bool {
        let minimum = config.minCleanSpeechSamplesForVoiceMatch
        guard state.voiceClip.count >= minimum, state.lastVoiceMatchClipCount == 0
            || state.voiceClip.count - state.lastVoiceMatchClipCount >= minimum else { return false }
        state.lastVoiceMatchClipCount = state.voiceClip.count
        if let raw = try? voiceBackend.computeEmbedding(samples: state.voiceClip),
           let embedding = Voiceprint.normalized(raw) {
            state.embedding = embedding
        }
        return true
    }

    /// Checks `voicesDirectory` for saved-voice renames, forgets, or additions and
    /// immediately updates or reverts any affected live `.auto` speakers.
    @discardableResult
    public func refreshSavedVoices() -> [LiveSpeakerInfo] {
        lock.lock()
        defer { lock.unlock() }
        return refreshSavedVoicesLocked()
    }

    /// Read the current names for a deferred result without another model
    /// call. The assignment can span tracks, some of which may have changed.
    func resumedUpdates(for deferred: [LiveSpeakerInfo]) -> [LiveSpeakerInfo] {
        lock.lock()
        defer { lock.unlock() }
        let changed = refreshSavedVoicesLocked()
        var current: [String: LiveSpeakerInfo] = [:]
        for state in tracks.values {
            for speaker in state.speakersByCluster.values { current[speaker.id] = speaker }
        }
        for state in singleSpeakerStates.values { current[state.currentSpeaker.id] = state.currentSpeaker }
        return (deferred + changed).compactMap { current.removeValue(forKey: $0.id) }
    }

    /// Appends newly resampled 16 kHz mono samples for a mixed track, running rolling
    /// Sortformer windows and opportunistic CAM++ matching according to `sheddingLevel`.
    /// Returns any newly created or retroactively relabeled speakers.
    public func appendSamples(
        _ samples: [Float],
        for trackId: String,
        sheddingLevel: LiveSheddingLevel
    ) -> [LiveSpeakerInfo] {
        guard !samples.isEmpty else { return [] }
        lock.lock()
        defer { lock.unlock() }
        guard let diarizer else { return [] }
        let state = ingestLocked(samples, for: trackId)
        guard sheddingLevel.allowsDiarization else {
            state.wasShed = true
            trimPCMBufferLocked(state)
            return []
        }
        var updatedSpeakers = runWindowsLocked(state, diarizer: diarizer, sheddingLevel: sheddingLevel, oneWindow: false)
        trimPCMBufferLocked(state)
        if sheddingLevel.allowsVoiceMatching, let voiceBackend {
            updateClusterEmbeddingsLocked(state: state, voiceBackend: voiceBackend)
            reconcileReturningClustersLocked(state: state)
            if !savedVoices.isEmpty {
                updatedSpeakers.append(contentsOf: recomputeGlobalVoiceAssignmentsLocked())
            }
        }

        return updatedSpeakers
    }

    private func ingestLocked(_ samples: [Float], for trackId: String) -> TrackDiarizationState {
        let state = tracks[trackId] ?? {
            let created = TrackDiarizationState(trackId: trackId, windowSamples: config.windowSamples)
            tracks[trackId] = created
            return created
        }()

        LiveDiarizationSnapshot.updatePCMHasher(&state.pcmHasher, samples: samples)
        state.pcmBuffer.append(contentsOf: samples)
        state.totalSamples += samples.count

        return state
    }

    /// No later window can reach audio before this sample.
    func earliestRetainedSample(for trackId: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return tracks[trackId]?.pcmBufferStartSample ?? 0
    }

    /// Keep a full window and one extra stride while speech catches up, or the
    /// whole pending window when the track holds at most two windows after it starts.
    func stageSamples(_ samples: [Float], for trackId: String, resource: LiveSheddingLevel) {
        lock.lock()
        defer { lock.unlock() }
        guard diarizer != nil, !samples.isEmpty else { return }
        let state = ingestLocked(samples, for: trackId)
        trimPCMBufferLocked(state, extra: config.stepSamples)
        // A short wait can leave every window available. Mark an explicit
        // resource restriction or an actual gap, even if Stop arrives now.
        if !resource.allowsDiarization || state.pcmBufferStartSample > state.nextWindowEndSample - config.windowSamples {
            state.wasShed = true
        }
    }

    /// nil means no work. A non-nil result consumes the entire poll's optional
    /// budget, including a failed call or a call that found no new speakers.
    func serviceOneCall(for trackId: String, level: LiveSheddingLevel) -> [LiveSpeakerInfo]? {
        lock.lock()
        defer { lock.unlock() }
        guard level.allowsDiarization else { return nil }
        if let state = tracks[trackId], let diarizer, state.totalSamples >= state.nextWindowEndSample {
            // Inline returning-speaker probes would run multiple embeddings here.
            // Reconcile those identities later, one bounded clip per poll.
            let updates = runWindowsLocked(state, diarizer: diarizer, sheddingLevel: .noVoiceMatch, oneWindow: true)
            trimPCMBufferLocked(state, extra: config.stepSamples)
            return updates
        }
        guard level.allowsVoiceMatching, let voiceBackend else { return nil }
        if let state = tracks[trackId] {
            guard updateClusterEmbeddingsLocked(state: state, voiceBackend: voiceBackend, maxCalls: 1) else { return nil }
            reconcileReturningClustersLocked(state: state)
        } else if let speaker = singleSpeakerIdByTrackId[trackId], let single = singleSpeakerStates[speaker] {
            guard matchSingleVoiceLocked(single, voiceBackend: voiceBackend) else { return nil }
        } else {
            return nil
        }
        return savedVoices.isEmpty ? [] : recomputeGlobalVoiceAssignmentsLocked()
    }

    private func runWindowsLocked(
        _ state: TrackDiarizationState, diarizer: any LiveDiarizerBackend,
        sheddingLevel: LiveSheddingLevel, oneWindow: Bool
    ) -> [LiveSpeakerInfo] {
        var updatedSpeakers: [LiveSpeakerInfo] = refreshSavedVoicesLocked()
        while state.totalSamples >= state.nextWindowEndSample {
            let windowEnd = state.nextWindowEndSample
            let windowStart = max(0, windowEnd - config.windowSamples)
            if windowStart < state.pcmBufferStartSample {
                // Buffer was trimmed while diarization was shed; record interruption so
                // Stop-time batch-equivalence falls back to offline diarization, and
                // advance to the earliest available full window to resume live diarization.
                state.wasInterrupted = true
                let earliestAvailableEnd = state.pcmBufferStartSample + config.windowSamples
                state.nextWindowEndSample = max(windowEnd + config.stepSamples, earliestAvailableEnd)
                continue
            }
            let localStart = windowStart - state.pcmBufferStartSample
            let localEnd = windowEnd - state.pcmBufferStartSample
            guard localStart >= 0, localEnd <= state.pcmBuffer.count, localEnd > localStart else {
                state.wasInterrupted = true
                if oneWindow { state.nextWindowEndSample = windowEnd + config.stepSamples }
                break
            }
            let slice = Array(state.pcmBuffer[localStart..<localEnd])
            do {
                let created = try runWindowDiarizationLocked(
                    diarizer: diarizer,
                    windowStart: windowStart,
                    windowEnd: windowEnd,
                    windowPCM: slice,
                    state: state,
                    sheddingLevel: sheddingLevel
                )
                updatedSpeakers.append(contentsOf: created)
                state.finishedWindow(start: windowStart, end: windowEnd)
                state.nextWindowEndSample = windowEnd + config.stepSamples
                if oneWindow { break }
            } catch {
                // Capture isolation: diarizer failure never propagates to capture or ASR.
                state.wasInterrupted = true
                if oneWindow { state.nextWindowEndSample = windowEnd + config.stepSamples }
                break
            }
        }

        return updatedSpeakers
    }

    /// Flushes any trailing un-diarized audio on Stop (when not shed) so the snapshot covers
    /// the complete track if the caller chooses to finalize live state.
    public func flushTrack(_ trackId: String, sheddingLevel: LiveSheddingLevel) -> [LiveSpeakerInfo] {
        lock.lock()
        defer { lock.unlock() }
        guard let diarizer, let state = tracks[trackId] else { return [] }
        guard sheddingLevel.allowsDiarization else {
            state.wasShed = true
            return []
        }
        guard state.totalSamples > state.processedUpToSample else { return [] }
        let windowEnd = state.totalSamples
        let windowStart = max(state.pcmBufferStartSample, windowEnd - config.windowSamples)
        let localStart = windowStart - state.pcmBufferStartSample
        let localEnd = windowEnd - state.pcmBufferStartSample
        guard localStart >= 0, localEnd <= state.pcmBuffer.count, localEnd > localStart else {
            state.wasInterrupted = true
            return []
        }
        let slice = Array(state.pcmBuffer[localStart..<localEnd])
        var updated: [LiveSpeakerInfo] = refreshSavedVoicesLocked()
        do {
            updated.append(contentsOf: try runWindowDiarizationLocked(
                diarizer: diarizer,
                windowStart: windowStart,
                windowEnd: windowEnd,
                windowPCM: slice,
                state: state,
                sheddingLevel: sheddingLevel
            ))
            state.finishedWindow(start: windowStart, end: windowEnd)
        } catch {
            state.wasInterrupted = true
            return []
        }
        if sheddingLevel.allowsVoiceMatching, let voiceBackend {
            updateClusterEmbeddingsLocked(state: state, voiceBackend: voiceBackend)
            reconcileReturningClustersLocked(state: state)
            if !savedVoices.isEmpty {
                updated.append(contentsOf: recomputeGlobalVoiceAssignmentsLocked())
            }
        }
        return updated
    }

    /// Marks `trackId` as shed (e.g., if the resource gate stepped down to `.asrOnly` or `.paused`).
    public func markShed(trackId: String? = nil) {
        lock.lock()
        defer { lock.unlock() }
        if let trackId {
            tracks[trackId]?.wasShed = true
        } else {
            for state in tracks.values { state.wasShed = true }
        }
    }

    /// Returns the best-matching diarized speaker for `[startSample, endSample)` on `trackId`,
    /// or `nil` until the entire line has been examined. One window may
    /// contain only the first speaker of a longer line.
    public func speakerForSegment(trackId: String, startSample: Int, endSample: Int) -> LiveSpeakerInfo? {
        guard endSample > startSample else { return nil }
        lock.lock()
        defer { lock.unlock() }
        guard let state = tracks[trackId], !state.spans.isEmpty,
              state.continuousFromSample <= startSample, state.processedUpToSample >= endSample else { return nil }

        var overlapByCluster: [Int32: Int] = [:]
        for span in state.spans {
            if span.endSample <= startSample { continue }
            if span.startSample >= endSample { break }
            let overlap = min(endSample, span.endSample) - max(startSample, span.startSample)
            if overlap > 0 {
                overlapByCluster[span.speakerCluster, default: 0] += overlap
            }
        }
        guard let best = overlapByCluster.max(by: { lhs, rhs in
            if lhs.value != rhs.value { return lhs.value < rhs.value }
            return lhs.key > rhs.key
        }) else {
            return nil
        }
        return state.speakersByCluster[best.key]
    }

    /// Produces a validated-checksum Stop-time snapshot for `trackId`.
    public func snapshot(for trackId: String) -> LiveDiarizationSnapshot? {
        lock.lock()
        defer { lock.unlock() }
        guard let diarizer, let state = tracks[trackId], state.totalSamples > 0 else { return nil }
        let pcmHash = state.pcmHasher.finalize().map { String(format: "%02x", $0) }.joined()
        return LiveDiarizationSnapshot(
            trackId: trackId,
            modelIdentity: diarizer.modelIdentity,
            config: config,
            groupedPCMSha256: pcmHash,
            groupedPCMSampleCount: state.totalSamples,
            wasShed: state.wasShed,
            wasInterrupted: state.wasInterrupted || state.processedUpToSample < state.totalSamples,
            isBatchEquivalent: false,
            spans: state.spans,
            speakerEmbeddings: state.embeddingsByCluster
        )
    }

    // MARK: - Private helpers

    private func refreshSavedVoicesLocked() -> [LiveSpeakerInfo] {
        guard let voicesDirectory else { return [] }
        guard let snapshot = SavedVoicesStore.readSnapshotIfChanged(
            directory: voicesDirectory,
            previousSignature: savedVoicesSignature
        ) else {
            return []
        }
        savedVoicesSignature = snapshot.fileSignature
        guard snapshot.generation != savedVoicesGeneration || snapshot.voices != savedVoices else {
            return []
        }
        let previousById = Dictionary(uniqueKeysWithValues: savedVoices.map { ($0.id, $0) })
        let currentById = Dictionary(uniqueKeysWithValues: snapshot.voices.map { ($0.id, $0) })
        savedVoices = snapshot.voices
        savedVoicesGeneration = snapshot.generation

        var updated: [LiveSpeakerInfo] = []
        for state in tracks.values {
            for (cluster, info) in state.speakersByCluster {
                if info.provenance == .auto {
                    if let voiceId = info.voiceId,
                       let currentVoice = currentById[voiceId],
                       previousById[voiceId]?.mean == currentVoice.mean {
                        if currentVoice.name != info.name {
                            let renamed = LiveSpeakerInfo(
                                id: info.id,
                                name: currentVoice.name,
                                provenance: .auto,
                                colourIndex: info.colourIndex,
                                voiceId: currentVoice.id
                            )
                            state.speakersByCluster[cluster] = renamed
                            updated.append(renamed)
                        }
                    } else {
                        // Voice was forgotten or its profile changed: revert to provisional
                        // "Speaker N" and allow re-matching against current saved voices.
                        let label = LibraryLocalization.shared.text(
                            "common.speaker.unnamed",
                            ["n": String(cluster)],
                            language: uiLanguage
                        )
                        let reverted = LiveSpeakerInfo(
                            id: info.id,
                            name: label,
                            provenance: .provisional,
                            colourIndex: 0,
                            voiceId: nil
                        )
                        state.speakersByCluster[cluster] = reverted
                        state.lastVoiceMatchClipCount.removeValue(forKey: cluster)
                        updated.append(reverted)
                    }
                } else if info.isProvisional {
                    // Allow previously unmatched speakers to re-match newly added/updated voices.
                    state.lastVoiceMatchClipCount.removeValue(forKey: cluster)
                }
            }
        }
        for speakerId in singleSpeakerStates.keys.sorted() {
            guard let single = singleSpeakerStates[speakerId] else { continue }
            let info = single.currentSpeaker
            if info.provenance == .auto {
                if let voiceId = info.voiceId,
                   let currentVoice = currentById[voiceId],
                   previousById[voiceId]?.mean == currentVoice.mean {
                    if currentVoice.name != info.name {
                        let renamed = LiveSpeakerInfo(
                            id: info.id,
                            name: currentVoice.name,
                            provenance: .auto,
                            colourIndex: info.colourIndex,
                            voiceId: currentVoice.id
                        )
                        single.currentSpeaker = renamed
                        updated.append(renamed)
                    }
                } else {
                    single.currentSpeaker = single.baseSpeaker
                    single.lastVoiceMatchClipCount = 0
                    updated.append(single.baseSpeaker)
                }
            } else {
                single.lastVoiceMatchClipCount = 0
            }
        }
        if !savedVoices.isEmpty {
            updated.append(contentsOf: recomputeGlobalVoiceAssignmentsLocked())
        }
        return updated
    }

    private func trimPCMBufferLocked(_ state: TrackDiarizationState, extra: Int = 0) {
        // Deferred polls can retain one additional stride.
        var keepFrom = max(0, state.totalSamples - config.windowSamples - extra)
        // Speech goes first, so a short catch-up can finish reading before the next
        // window gets its turn. Keep that window whole, up to two windows of audio.
        let pendingStart = max(0, state.nextWindowEndSample - config.windowSamples)
        if extra > 0, state.totalSamples - pendingStart <= 2 * config.windowSamples {
            keepFrom = min(keepFrom, pendingStart)
        }
        let dropCount = keepFrom - state.pcmBufferStartSample
        if dropCount > 0 && dropCount <= state.pcmBuffer.count {
            state.pcmBuffer.removeFirst(dropCount)
            state.pcmBufferStartSample += dropCount
        }
    }

    private func runWindowDiarizationLocked(
        diarizer: any LiveDiarizerBackend,
        windowStart: Int,
        windowEnd: Int,
        windowPCM: [Float],
        state: TrackDiarizationState,
        sheddingLevel: LiveSheddingLevel
    ) throws -> [LiveSpeakerInfo] {
        // Identify global clusters already present in the retained temporal overlap region
        // [effectiveWindowStart, processedUpToSample). Any previously seen speaker absent from
        // that overlap gets a bounded reference anchor prepended to the diarizer input so
        // Sortformer preserves returning-speaker identities even without CAM++ or when voice
        // matching is shed at `.noVoiceMatch`.
        //
        // When prepending anchors would exceed one Sortformer model chunk (<= 27.19 s / 435_040
        // samples), we trim from the oldest edge of the overlap while preserving the full
        // uncommitted tail and re-check which speakers remain in the retained overlap so an
        // evicted overlap speaker is promoted into the rebalanced anchor set instead of losing
        // both overlap and anchor evidence.
        let overlapEnd = state.processedUpToSample
        let minAnchorSamples = max(1, min(config.sampleRate / 2, config.windowSamples / 8))
        let anchorSamplesPerSpeaker = min(4 * config.sampleRate, max(config.sampleRate, config.windowSamples / 4))
        let maxSingleChunk = LiveDiarizationConfig.maxSingleChunkSamples
        let uncommittedCount = max(0, min(windowPCM.count, windowEnd - overlapEnd))
        let overlapCount = max(0, windowPCM.count - uncommittedCount)
        let minOverlapToKeep = min(overlapCount, 4 * config.sampleRate)
        let maxTotalAnchorSamples = max(0, maxSingleChunk - uncommittedCount - minOverlapToKeep)

        func speakersPresent(from startSample: Int) -> Set<Int32> {
            var present = Set<Int32>()
            if overlapEnd > startSample && !state.spans.isEmpty {
                for span in state.spans.reversed() {
                    if span.endSample <= startSample { break }
                    if span.startSample < overlapEnd {
                        present.insert(span.speakerCluster)
                    }
                }
            }
            return present
        }

        var retainedWindowStart = windowStart
        var plannedAnchors: [(global: Int32, length: Int)] = []
        for _ in 0...(Self.maxConcurrentDiarizerSpeakers + 1) {
            let presentInRetainedOverlap = speakersPresent(from: retainedWindowStart)
            let maxAnchors = max(0, Self.maxConcurrentDiarizerSpeakers - presentInRetainedOverlap.count)
            let absentCandidates: [Int32]
            if maxAnchors > 0 {
                absentCandidates = Array(state.speakersByCluster.keys
                    .filter { global in
                        !presentInRetainedOverlap.contains(global)
                            && (state.voiceClipsByCluster[global]?.count ?? 0) >= minAnchorSamples
                    }
                    .sorted { lhs, rhs in
                        let lhsLast = state.lastActiveSampleByCluster[lhs] ?? 0
                        let rhsLast = state.lastActiveSampleByCluster[rhs] ?? 0
                        if lhsLast != rhsLast { return lhsLast > rhsLast }
                        return lhs < rhs
                    }
                    .prefix(maxAnchors)
                    .sorted())
            } else {
                absentCandidates = []
            }

            if absentCandidates.isEmpty {
                plannedAnchors = []
                break
            }

            let perSpeakerBudget = min(anchorSamplesPerSpeaker, maxTotalAnchorSamples / absentCandidates.count)
            var candidateAnchors: [(global: Int32, length: Int)] = []
            var totalAnchorSamples = 0
            if perSpeakerBudget >= minAnchorSamples {
                for global in absentCandidates {
                    guard let clip = state.voiceClipsByCluster[global] else { continue }
                    let remainingAnchorBudget = maxTotalAnchorSamples - totalAnchorSamples
                    let take = min(clip.count, min(perSpeakerBudget, remainingAnchorBudget))
                    guard take >= minAnchorSamples else { continue }
                    candidateAnchors.append((global: global, length: take))
                    totalAnchorSamples += take
                }
            }
            plannedAnchors = candidateAnchors

            let requiredTrim = min(overlapCount, max(0, (totalAnchorSamples + windowPCM.count) - maxSingleChunk))
            let nextRetainedStart = max(retainedWindowStart, windowStart + requiredTrim)
            let nextPresent = speakersPresent(from: nextRetainedStart)
            retainedWindowStart = nextRetainedStart
            if nextPresent == presentInRetainedOverlap {
                break
            }
        }

        var anchors: [DiarizerAnchor] = []
        let diarizerInput: [Float]
        let windowOffset: Int
        var effectiveWindowStart = windowStart
        var effectiveWindowPCM = windowPCM

        if plannedAnchors.isEmpty {
            diarizerInput = effectiveWindowPCM
            windowOffset = 0
        } else {
            let totalAnchorSamples = plannedAnchors.reduce(0) { $0 + $1.length }
            let trimFromStart = min(
                overlapCount,
                max(retainedWindowStart - windowStart, max(0, (totalAnchorSamples + effectiveWindowPCM.count) - maxSingleChunk))
            )
            if trimFromStart > 0 {
                effectiveWindowStart += trimFromStart
                effectiveWindowPCM = Array(effectiveWindowPCM.dropFirst(trimFromStart))
            }
            var combined: [Float] = []
            combined.reserveCapacity(totalAnchorSamples + effectiveWindowPCM.count)
            for item in plannedAnchors {
                guard let clip = state.voiceClipsByCluster[item.global] else { continue }
                let anchorStart = combined.count
                combined.append(contentsOf: clip.prefix(item.length))
                anchors.append(DiarizerAnchor(
                    globalCluster: item.global,
                    startSample: anchorStart,
                    endSample: anchorStart + item.length
                ))
            }
            windowOffset = combined.count
            combined.append(contentsOf: effectiveWindowPCM)
            diarizerInput = combined
        }

        let rawSpans = try diarizer.diarize(samples: diarizerInput)
        return integrateWindowSpansLocked(
            rawSpans,
            windowStart: effectiveWindowStart,
            windowEnd: windowEnd,
            windowOffset: windowOffset,
            anchors: anchors,
            windowPCM: effectiveWindowPCM,
            state: state,
            sheddingLevel: sheddingLevel
        )
    }

    private func integrateWindowSpansLocked(
        _ rawSpans: [LiveDiarizationSpan],
        windowStart: Int,
        windowEnd: Int,
        windowOffset: Int = 0,
        anchors: [DiarizerAnchor] = [],
        windowPCM: [Float],
        state: TrackDiarizationState,
        sheddingLevel: LiveSheddingLevel
    ) -> [LiveSpeakerInfo] {
        let shifted = rawSpans.compactMap { span -> LiveDiarizationSpan? in
            let clippedStart = max(windowOffset, span.startSample)
            let clippedEnd = span.endSample
            guard clippedEnd > clippedStart else { return nil }
            let s = max(windowStart, windowStart + (clippedStart - windowOffset))
            let e = min(windowEnd, windowStart + (clippedEnd - windowOffset))
            guard e > s else { return nil }
            return LiveDiarizationSpan(startSample: s, endSample: e, speakerCluster: span.speakerCluster)
        }
        guard !shifted.isEmpty else { return [] }

        // Phase 1: Align local window clusters to existing global clusters via temporal
        // overlap in [windowStart, processedUpToSample).
        let overlapEnd = state.processedUpToSample
        var overlapTable: [Int32: [Int32: Int]] = [:]
        if overlapEnd > windowStart && !state.spans.isEmpty {
            for local in shifted where local.startSample < overlapEnd {
                let lEnd = min(local.endSample, overlapEnd)
                for existing in state.spans {
                    if existing.endSample <= local.startSample { continue }
                    if existing.startSample >= lEnd { break }
                    let ov = min(lEnd, existing.endSample) - max(local.startSample, existing.startSample)
                    if ov > 0 {
                        overlapTable[local.speakerCluster, default: [:]][existing.speakerCluster, default: 0] += ov
                    }
                }
            }
        }

        // Greedy 1-to-1 assignment by largest overlap.
        struct Pair { let local: Int32; let global: Int32; let overlap: Int }
        var pairs: [Pair] = []
        for (local, globals) in overlapTable {
            for (global, ov) in globals {
                pairs.append(Pair(local: local, global: global, overlap: ov))
            }
        }
        pairs.sort {
            if $0.overlap != $1.overlap { return $0.overlap > $1.overlap }
            if $0.local != $1.local { return $0.local < $1.local }
            return $0.global < $1.global
        }
        var localToGlobal: [Int32: Int32] = [:]
        var usedGlobals = Set<Int32>()
        for pair in pairs {
            if localToGlobal[pair.local] == nil && !usedGlobals.contains(pair.global) {
                localToGlobal[pair.local] = pair.global
                usedGlobals.insert(pair.global)
            }
        }

        // Phase 2: Align remaining unmatched local clusters via diarizer anchor overlap
        // (independent of CAM++ and `.noVoiceMatch`).
        if !anchors.isEmpty {
            var anchorOverlap: [Int32: [Int32: Int]] = [:]
            for span in rawSpans {
                guard span.startSample < windowOffset else { continue }
                let spanEnd = min(span.endSample, windowOffset)
                guard spanEnd > span.startSample else { continue }
                for anchor in anchors {
                    if anchor.endSample <= span.startSample { continue }
                    if anchor.startSample >= spanEnd { break }
                    let ov = min(spanEnd, anchor.endSample) - max(span.startSample, anchor.startSample)
                    if ov > 0 {
                        anchorOverlap[span.speakerCluster, default: [:]][anchor.globalCluster, default: 0] += ov
                    }
                }
            }
            let anchorLengths = Dictionary(uniqueKeysWithValues: anchors.map { ($0.globalCluster, $0.endSample - $0.startSample) })
            struct AnchorPair { let local: Int32; let global: Int32; let overlap: Int; let fraction: Double }
            var candidates: [AnchorPair] = []
            var ownedAnchorsByLocal: [Int32: Int] = [:]
            for (local, globals) in anchorOverlap where localToGlobal[local] == nil {
                for (global, ov) in globals where !usedGlobals.contains(global) {
                    guard let len = anchorLengths[global], len > 0 else { continue }
                    let fraction = Double(ov) / Double(len)
                    if fraction >= 0.5 {
                        ownedAnchorsByLocal[local, default: 0] += 1
                        candidates.append(AnchorPair(local: local, global: global, overlap: ov, fraction: fraction))
                    }
                }
            }
            // Reject any local cluster that collapsed two distinct speaker anchors.
            let unambiguous = candidates.filter { (ownedAnchorsByLocal[$0.local] ?? 0) == 1 }
                .sorted {
                    if $0.fraction != $1.fraction { return $0.fraction > $1.fraction }
                    if $0.overlap != $1.overlap { return $0.overlap > $1.overlap }
                    if $0.local != $1.local { return $0.local < $1.local }
                    return $0.global < $1.global
                }
            for pair in unambiguous {
                if localToGlobal[pair.local] == nil && !usedGlobals.contains(pair.global) {
                    localToGlobal[pair.local] = pair.global
                    usedGlobals.insert(pair.global)
                }
            }
        }

        var newlyCreated: [LiveSpeakerInfo] = []
        let distinctLocals = Set(shifted.map(\.speakerCluster)).sorted()

        // Reconcile returning speakers that have no temporal overlap in the current window
        // against retained speaker embeddings before minting new provisional identities.
        if sheddingLevel.allowsVoiceMatching, let voiceBackend, !state.embeddingsByCluster.isEmpty {
            for local in distinctLocals where localToGlobal[local] == nil {
                let clean = extractCleanSamples(
                    for: local,
                    in: shifted,
                    windowStart: windowStart,
                    windowPCM: windowPCM,
                    maxSamples: config.maxVoiceClipSamples
                )
                guard clean.count >= config.minCleanSpeechSamplesForVoiceMatch,
                      let rawEmb = try? voiceBackend.computeEmbedding(samples: clean),
                      let emb = Voiceprint.normalized(rawEmb) else { continue }
                var bestGlobal: Int32?
                var bestScore: Float = -.infinity
                var rivalScore: Float = -.infinity
                for (global, existingEmb) in state.embeddingsByCluster {
                    guard let score = VoiceMatcher.cosine(emb, existingEmb) else { continue }
                    if score > bestScore {
                        rivalScore = bestScore
                        bestScore = score
                        bestGlobal = global
                    } else if score > rivalScore {
                        rivalScore = score
                    }
                }
                if let matched = bestGlobal,
                   !usedGlobals.contains(matched),
                   bestScore >= Self.sameSpeakerMinCosine,
                   (bestScore - rivalScore) >= Self.sameSpeakerMinRivalMargin {
                    localToGlobal[local] = matched
                    usedGlobals.insert(matched)
                }
            }
        }

        for local in distinctLocals where localToGlobal[local] == nil {
            let global = state.nextSpeakerOrdinal
            state.nextSpeakerOrdinal += 1
            localToGlobal[local] = global
            let label = LibraryLocalization.shared.text(
                "common.speaker.unnamed",
                ["n": String(global)],
                language: uiLanguage
            )
            let info = LiveSpeakerInfo(
                id: "live-\(state.trackId)-spk-\(global)",
                name: label,
                provenance: .provisional,
                colourIndex: 0
            )
            state.speakersByCluster[global] = info
            newlyCreated.append(info)
        }

        // Commit only the new non-overlapping tail [processedUpToSample, windowEnd).
        let commitStart = state.processedUpToSample
        let committed: [LiveDiarizationSpan] = shifted.compactMap { span in
            let s = max(commitStart, span.startSample)
            let e = span.endSample
            guard e > s, let global = localToGlobal[span.speakerCluster] else { return nil }
            return LiveDiarizationSpan(startSample: s, endSample: e, speakerCluster: global)
        }.sorted {
            if $0.startSample != $1.startSample { return $0.startSample < $1.startSample }
            return $0.endSample < $1.endSample
        }

        for span in committed {
            state.lastActiveSampleByCluster[span.speakerCluster] = max(
                state.lastActiveSampleByCluster[span.speakerCluster] ?? 0,
                span.endSample
            )
            if let last = state.spans.last,
               last.speakerCluster == span.speakerCluster,
               last.endSample >= span.startSample {
                state.spans[state.spans.count - 1] = LiveDiarizationSpan(
                    startSample: last.startSample,
                    endSample: max(last.endSample, span.endSample),
                    speakerCluster: last.speakerCluster
                )
            } else {
                state.spans.append(span)
            }
        }

        // Accumulate clean (non-overlapping) speech samples into each speaker's VoiceClipCache.
        for (idx, span) in committed.enumerated() {
            var clipStart = span.startSample
            var clipEnd = span.endSample
            for (otherIdx, other) in committed.enumerated() where otherIdx != idx && other.speakerCluster != span.speakerCluster {
                if other.endSample <= clipStart || other.startSample >= clipEnd { continue }
                if other.startSample <= clipStart && other.endSample >= clipEnd {
                    clipEnd = clipStart
                    break
                } else if other.startSample <= clipStart {
                    clipStart = max(clipStart, other.endSample)
                } else if other.endSample >= clipEnd {
                    clipEnd = min(clipEnd, other.startSample)
                } else {
                    // Other speaker lies strictly inside; keep the longer clean half.
                    let leftLen = other.startSample - clipStart
                    let rightLen = clipEnd - other.endSample
                    if leftLen >= rightLen {
                        clipEnd = other.startSample
                    } else {
                        clipStart = other.endSample
                    }
                }
            }
            guard clipEnd > clipStart else { continue }
            let existingCount = state.voiceClipsByCluster[span.speakerCluster]?.count ?? 0
            let remainingCapacity = config.maxVoiceClipSamples - existingCount
            guard remainingCapacity > 0 else { continue }
            let localStart = clipStart - windowStart
            let localEnd = min(clipEnd - windowStart, localStart + remainingCapacity)
            guard localStart >= 0, localEnd <= windowPCM.count, localEnd > localStart else { continue }
            state.voiceClipsByCluster[span.speakerCluster, default: []].append(contentsOf: windowPCM[localStart..<localEnd])
        }

        return newlyCreated
    }

    private func extractCleanSamples(
        for cluster: Int32,
        in spans: [LiveDiarizationSpan],
        windowStart: Int,
        windowPCM: [Float],
        maxSamples: Int
    ) -> [Float] {
        var result: [Float] = []
        for (idx, span) in spans.enumerated() where span.speakerCluster == cluster {
            let remaining = maxSamples - result.count
            guard remaining > 0 else { break }
            var clipStart = span.startSample
            var clipEnd = span.endSample
            for (otherIdx, other) in spans.enumerated() where otherIdx != idx && other.speakerCluster != cluster {
                if other.endSample <= clipStart || other.startSample >= clipEnd { continue }
                if other.startSample <= clipStart && other.endSample >= clipEnd {
                    clipEnd = clipStart
                    break
                } else if other.startSample <= clipStart {
                    clipStart = max(clipStart, other.endSample)
                } else if other.endSample >= clipEnd {
                    clipEnd = min(clipEnd, other.startSample)
                } else {
                    let leftLen = other.startSample - clipStart
                    let rightLen = clipEnd - other.endSample
                    if leftLen >= rightLen {
                        clipEnd = other.startSample
                    } else {
                        clipStart = other.endSample
                    }
                }
            }
            guard clipEnd > clipStart else { continue }
            let localStart = clipStart - windowStart
            let localEnd = min(clipEnd - windowStart, localStart + remaining)
            guard localStart >= 0, localEnd <= windowPCM.count, localEnd > localStart else { continue }
            result.append(contentsOf: windowPCM[localStart..<localEnd])
        }
        return result
    }

    @discardableResult
    private func updateClusterEmbeddingsLocked(
        state: TrackDiarizationState,
        voiceBackend: any LiveVoiceEmbeddingBackend, maxCalls: Int = .max
    ) -> Bool {
        var calls = 0
        let retryDelta = config.minCleanSpeechSamplesForVoiceMatch
        for cluster in state.speakersByCluster.keys.sorted() {
            if calls >= maxCalls { break }
            guard let clip = state.voiceClipsByCluster[cluster],
                  clip.count >= config.minCleanSpeechSamplesForVoiceMatch else { continue }
            let lastTried = state.lastVoiceMatchClipCount[cluster] ?? 0
            if lastTried > 0 && clip.count - lastTried < retryDelta { continue }
            calls += 1
            state.lastVoiceMatchClipCount[cluster] = clip.count

            let bounded = clip.count <= config.maxVoiceClipSamples
                ? clip
                : Array(clip.prefix(config.maxVoiceClipSamples))
            guard let rawEmbedding = try? voiceBackend.computeEmbedding(samples: bounded),
                  let embedding = Voiceprint.normalized(rawEmbedding) else { continue }
            state.embeddingsByCluster[cluster] = embedding
        }
        return calls > 0
    }

    private func clustersOverlapInTime(_ a: Int32, _ b: Int32, spans: [LiveDiarizationSpan]) -> Bool {
        var activeAEnd = Int.min
        var activeBEnd = Int.min
        for span in spans {
            if span.speakerCluster == a {
                if activeBEnd > span.startSample { return true }
                activeAEnd = max(activeAEnd, span.endSample)
            } else if span.speakerCluster == b {
                if activeAEnd > span.startSample { return true }
                activeBEnd = max(activeBEnd, span.endSample)
            }
        }
        return false
    }

    private func reconcileReturningClustersLocked(state: TrackDiarizationState) {
        let sortedClusters = state.speakersByCluster.keys.sorted()
        guard sortedClusters.count >= 2 else { return }

        for newer in sortedClusters {
            guard let newerEmb = state.embeddingsByCluster[newer],
                  let newerInfo = state.speakersByCluster[newer] else { continue }
            let earlierCandidates = state.speakersByCluster.keys.filter { $0 < newer }.sorted()
            guard !earlierCandidates.isEmpty else { continue }

            var bestOlder: Int32?
            var bestScore: Float = -.infinity
            var rivalScore: Float = -.infinity
            for other in state.speakersByCluster.keys where other != newer {
                guard let otherEmb = state.embeddingsByCluster[other],
                      let score = VoiceMatcher.cosine(newerEmb, otherEmb) else { continue }
                if score > bestScore {
                    rivalScore = bestScore
                    bestScore = score
                    bestOlder = other
                } else if score > rivalScore {
                    rivalScore = score
                }
            }

            guard let target = bestOlder,
                  target < newer,
                  bestScore >= Self.sameSpeakerMinCosine,
                  (bestScore - rivalScore) >= Self.sameSpeakerMinRivalMargin,
                  !clustersOverlapInTime(target, newer, spans: state.spans),
                  let targetInfo = state.speakersByCluster[target] else {
                continue
            }

            // Rewrite spans from `newer` to `target` and coalesce adjacent touching spans.
            var mergedSpans: [LiveDiarizationSpan] = []
            mergedSpans.reserveCapacity(state.spans.count)
            for span in state.spans {
                let rewritten = span.speakerCluster == newer
                    ? LiveDiarizationSpan(
                        startSample: span.startSample,
                        endSample: span.endSample,
                        speakerCluster: target,
                        startSeconds: span.startSeconds,
                        endSeconds: span.endSeconds
                    )
                    : span
                if let last = mergedSpans.last,
                   last.speakerCluster == rewritten.speakerCluster,
                   last.endSample >= rewritten.startSample {
                    mergedSpans[mergedSpans.count - 1] = LiveDiarizationSpan(
                        startSample: last.startSample,
                        endSample: max(last.endSample, rewritten.endSample),
                        speakerCluster: last.speakerCluster
                    )
                } else {
                    mergedSpans.append(rewritten)
                }
            }
            state.spans = mergedSpans

            // Fold the returning speaker's clip into the original cluster's bounded cache.
            if let extraClip = state.voiceClipsByCluster.removeValue(forKey: newer), !extraClip.isEmpty {
                let existingCount = state.voiceClipsByCluster[target]?.count ?? 0
                let remaining = config.maxVoiceClipSamples - existingCount
                if remaining > 0 {
                    state.voiceClipsByCluster[target, default: []].append(contentsOf: extraClip.prefix(remaining))
                }
            }
            state.speakersByCluster.removeValue(forKey: newer)
            if let newerLast = state.lastActiveSampleByCluster.removeValue(forKey: newer) {
                state.lastActiveSampleByCluster[target] = max(state.lastActiveSampleByCluster[target] ?? 0, newerLast)
            }
            state.embeddingsByCluster.removeValue(forKey: newer)
            state.lastVoiceMatchClipCount.removeValue(forKey: newer)
            if newer == state.nextSpeakerOrdinal - 1 {
                state.nextSpeakerOrdinal = newer
            }

            // Update any transitive merges that targeted `newerInfo` and record the merge.
            for idx in state.pendingMerges.indices where state.pendingMerges[idx].to.id == newerInfo.id {
                state.pendingMerges[idx] = LiveSpeakerMerge(
                    fromSpeakerId: state.pendingMerges[idx].fromSpeakerId,
                    to: targetInfo
                )
            }
            state.pendingMerges.append(LiveSpeakerMerge(fromSpeakerId: newerInfo.id, to: targetInfo))
        }
    }

    private func recomputeGlobalVoiceAssignmentsLocked() -> [LiveSpeakerInfo] {
        guard !savedVoices.isEmpty else { return [] }
        var allPrints: [VoiceMatcher.Print] = []
        for trackId in tracks.keys.sorted() {
            guard let state = tracks[trackId] else { continue }
            for cluster in state.speakersByCluster.keys.sorted() {
                guard let info = state.speakersByCluster[cluster],
                      let embedding = state.embeddingsByCluster[cluster] else { continue }
                allPrints.append(VoiceMatcher.Print(speaker: info.id, embedding: embedding))
            }
        }
        for speakerId in singleSpeakerStates.keys.sorted() {
            guard let single = singleSpeakerStates[speakerId],
                  let embedding = single.embedding else { continue }
            allPrints.append(VoiceMatcher.Print(speaker: speakerId, embedding: embedding))
        }
        guard !allPrints.isEmpty else { return [] }

        let matches = VoiceMatcher.assign(allPrints, voices: savedVoices)
        let automaticBySpeakerId = Dictionary(
            uniqueKeysWithValues: matches.filter(\.automatic).map { ($0.speaker, $0) }
        )
        let voicesById = Dictionary(uniqueKeysWithValues: savedVoices.map { ($0.id, $0) })
        var relabeled: [LiveSpeakerInfo] = []

        for trackId in tracks.keys.sorted() {
            guard let state = tracks[trackId] else { continue }
            for cluster in state.speakersByCluster.keys.sorted() {
                guard let info = state.speakersByCluster[cluster],
                      state.embeddingsByCluster[cluster] != nil else { continue }
                if let match = automaticBySpeakerId[info.id],
                   let voice = voicesById[match.voiceID] {
                    if info.provenance != .auto || info.voiceId != voice.id || info.name != voice.name {
                        let colourIndex: Int
                        if info.provenance == .auto {
                            colourIndex = info.colourIndex
                        } else {
                            colourIndex = nextNamedColourIndex
                            nextNamedColourIndex += 1
                        }
                        let upgraded = LiveSpeakerInfo(
                            id: info.id,
                            name: voice.name,
                            provenance: .auto,
                            colourIndex: colourIndex,
                            voiceId: voice.id
                        )
                        state.speakersByCluster[cluster] = upgraded
                        relabeled.append(upgraded)
                        for idx in state.pendingMerges.indices where state.pendingMerges[idx].to.id == upgraded.id {
                            state.pendingMerges[idx] = LiveSpeakerMerge(
                                fromSpeakerId: state.pendingMerges[idx].fromSpeakerId,
                                to: upgraded
                            )
                        }
                    }
                } else if info.provenance == .auto {
                    // Rival evidence made this previously automatic match ambiguous; retract
                    // back to provisional "Speaker N" (D25 rivalry margin).
                    let label = LibraryLocalization.shared.text(
                        "common.speaker.unnamed",
                        ["n": String(cluster)],
                        language: uiLanguage
                    )
                    let retracted = LiveSpeakerInfo(
                        id: info.id,
                        name: label,
                        provenance: .provisional,
                        colourIndex: 0,
                        voiceId: nil
                    )
                    state.speakersByCluster[cluster] = retracted
                    relabeled.append(retracted)
                    for idx in state.pendingMerges.indices where state.pendingMerges[idx].to.id == retracted.id {
                        state.pendingMerges[idx] = LiveSpeakerMerge(
                            fromSpeakerId: state.pendingMerges[idx].fromSpeakerId,
                            to: retracted
                        )
                    }
                }
            }
        }

        for speakerId in singleSpeakerStates.keys.sorted() {
            guard let single = singleSpeakerStates[speakerId],
                  single.embedding != nil else { continue }
            let info = single.currentSpeaker
            if let match = automaticBySpeakerId[speakerId],
               let voice = voicesById[match.voiceID] {
                if info.provenance != .auto || info.voiceId != voice.id || info.name != voice.name {
                    let upgraded = LiveSpeakerInfo(
                        id: info.id,
                        name: voice.name,
                        provenance: .auto,
                        colourIndex: info.colourIndex,
                        voiceId: voice.id
                    )
                    single.currentSpeaker = upgraded
                    relabeled.append(upgraded)
                }
            } else if info.provenance == .auto {
                single.currentSpeaker = single.baseSpeaker
                relabeled.append(single.baseSpeaker)
            }
        }

        return relabeled
    }
}
