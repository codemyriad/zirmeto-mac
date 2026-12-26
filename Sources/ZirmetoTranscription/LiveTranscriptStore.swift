// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// Provenance of a speaker label shown in `"Transcript so far"` during recording (D118 / D-1367).
public enum LiveSpeakerProvenance: String, Codable, Equatable, Sendable {
    /// Tier 1 zero-ML track label (`You`, Browser Companion participant name, or `Others`).
    case track
    /// Tier 2 provisional Sortformer label (`Speaker 1`, `Speaker 2`, …; `speaker-0` stone).
    case provisional
    /// Tier 2 saved-voice CAM++ match (named participant with `common.autoTag`; `speaker-1`..`speaker-6`).
    case auto
}

/// Resolved speaker metadata for `"Transcript so far"` headers and retroactive in-place relabeling.
public struct LiveSpeakerInfo: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let name: String
    public let provenance: LiveSpeakerProvenance
    public let colourIndex: Int
    public let voiceId: String?

    public var isProvisional: Bool { provenance == .provisional }
    public var isAutoRecognised: Bool { provenance == .auto }

    public init(
        id: String,
        name: String,
        provenance: LiveSpeakerProvenance,
        colourIndex: Int,
        voiceId: String? = nil
    ) {
        self.id = id
        self.name = name
        self.provenance = provenance
        self.colourIndex = colourIndex
        self.voiceId = voiceId
    }
}

/// One closed VAD segment recognised during active recording, ordered by session time.
public struct LiveTranscriptSegment: Codable, Equatable, Sendable, Identifiable {
    public let key: String
    public let trackId: String
    public let startMs: Int64
    public let endMs: Int64
    public let text: String
    public let speakerId: String?
    public let speaker: LiveSpeakerInfo?

    public var id: String { "\(trackId):\(key)" }

    public init(
        key: String,
        trackId: String,
        startMs: Int64,
        endMs: Int64,
        text: String,
        speakerId: String? = nil,
        speaker: LiveSpeakerInfo? = nil
    ) {
        self.key = key
        self.trackId = trackId
        self.startMs = startMs
        self.endMs = endMs
        self.text = text
        self.speakerId = speakerId ?? speaker?.id
        self.speaker = speaker
    }

    /// Strict session-time ordering: earliest `startMs` first, then `trackId`, then `key`.
    public static func precedes(_ lhs: LiveTranscriptSegment, _ rhs: LiveTranscriptSegment) -> Bool {
        if lhs.startMs != rhs.startMs { return lhs.startMs < rhs.startMs }
        if lhs.trackId != rhs.trackId { return lhs.trackId < rhs.trackId }
        return lhs.key < rhs.key
    }
}

/// Wire envelope emitted by warm workers on stdout when a closed VAD segment is recognised.
public struct LiveSegmentEvent: Codable, Equatable, Sendable {
    public static let eventName = "followSegment"

    public let event: String
    public let segment: LiveTranscriptSegment

    public init(segment: LiveTranscriptSegment) {
        self.event = Self.eventName
        self.segment = segment
    }
}

/// Wire envelope emitted by warm workers on stdout when a speaker is retroactively relabeled
/// (e.g. provisional `Speaker 1` -> saved voice `Alex`, or Browser Companion participant name update).
public struct LiveSpeakerUpdateEvent: Codable, Equatable, Sendable {
    public static let eventName = "followSpeakerUpdate"

    public let event: String
    public let speaker: LiveSpeakerInfo

    public init(speaker: LiveSpeakerInfo) {
        self.event = Self.eventName
        self.speaker = speaker
    }
}

/// One retroactive assignment binding an already-emitted live segment (by stable `segmentId`)
/// to a newly available diarized speaker (`live-<track>-spk-<n>`), preserving the segment ID.
public struct LiveSegmentSpeakerAssignment: Codable, Equatable, Sendable {
    public let segmentId: String
    public let speaker: LiveSpeakerInfo

    public init(segmentId: String, speaker: LiveSpeakerInfo) {
        self.segmentId = segmentId
        self.speaker = speaker
    }
}

/// Wire envelope emitted by warm workers on stdout when diarization catches up to segments
/// that were emitted before the latest Sortformer window completed.
public struct LiveSegmentSpeakerReassignmentEvent: Codable, Equatable, Sendable {
    public static let eventName = "followSegmentSpeakerUpdate"

    public let event: String
    public let assignments: [LiveSegmentSpeakerAssignment]

    public init(assignments: [LiveSegmentSpeakerAssignment]) {
        self.event = Self.eventName
        self.assignments = assignments
    }
}

/// Thread-safe, session-time-sorted, deduplicated store of live transcript segments and
/// speaker metadata per recording.
///
/// - Deduplicates by `(trackId, key)` so restarted followers or cache hits never produce duplicates.
/// - Inserts in session-time order via binary search (`O(log N)` locate, `O(1)` amortized append
///   for in-order arrivals).
/// - Maintains a per-recording speaker table so retroactive provisional -> named relabeling
///   updates existing turns in place in O(1) without changing segment IDs or jumping scroll.
/// - Keeps at most `maxRecordings` (default 4) active recordings, evicting the oldest-touched one.
/// - `snapshot(for:limit:)` returns at most the newest `limit` (default 300) segments in session
///   order so UI rendering stays bounded even on an 11-hour recording (BUG-CLASSES #1, #2).
public final class LiveTranscriptStore: @unchecked Sendable {
    public static let defaultMaxRecordings = 4
    public static let defaultSnapshotLimit = 300

    private struct Bucket {
        var segments: [LiveTranscriptSegment] = []
        var seenIDs: Set<String> = []
        var speakers: [String: LiveSpeakerInfo] = [:]
        var segmentSpeakerOverrides: [String: String] = [:]
        var touchOrder: UInt64 = 0
        var revision: UInt64 = 0
    }

    private let lock = NSLock()
    private let maxRecordings: Int
    private var buckets: [String: Bucket] = [:]
    private var touchCounter: UInt64 = 0

    public init(maxRecordings: Int = defaultMaxRecordings) {
        self.maxRecordings = max(1, maxRecordings)
    }

    /// Inserts `segment` for `folderPath`. Returns `true` if newly added, `false` if duplicate or blank.
    @discardableResult
    public func append(_ segment: LiveTranscriptSegment, for folderPath: String) -> Bool {
        let trimmed = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let normalized = trimmed == segment.text
            ? segment
            : LiveTranscriptSegment(
                key: segment.key,
                trackId: segment.trackId,
                startMs: segment.startMs,
                endMs: segment.endMs,
                text: trimmed,
                speakerId: segment.speakerId,
                speaker: segment.speaker
            )

        lock.lock()
        defer { lock.unlock() }

        touchCounter &+= 1
        var bucket = buckets[folderPath] ?? Bucket()
        if let info = normalized.speaker {
            mergeSpeakerLocked(info, into: &bucket)
        }
        guard bucket.seenIDs.insert(normalized.id).inserted else {
            buckets[folderPath] = bucket
            return false
        }
        bucket.touchOrder = touchCounter

        // Fast path: in-order arrival appends at the end in O(1).
        if let last = bucket.segments.last, !LiveTranscriptSegment.precedes(normalized, last) {
            bucket.segments.append(normalized)
        } else {
            // Binary search for exact session-time insertion index.
            var low = 0
            var high = bucket.segments.count
            while low < high {
                let mid = low + (high - low) / 2
                if LiveTranscriptSegment.precedes(bucket.segments[mid], normalized) {
                    low = mid + 1
                } else {
                    high = mid
                }
            }
            bucket.segments.insert(normalized, at: low)
        }

        bucket.revision &+= 1
        buckets[folderPath] = bucket
        evictIfNeededLocked()
        return true
    }

    /// Retroactively updates speaker metadata for `folderPath` in place (e.g. `Speaker 1` -> `Alex`).
    /// Returns `true` if the stored speaker changed.
    @discardableResult
    public func updateSpeaker(_ info: LiveSpeakerInfo, for folderPath: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }

        touchCounter &+= 1
        var bucket = buckets[folderPath] ?? Bucket()
        let changed = mergeSpeakerLocked(info, into: &bucket, allowOverwrite: true)
        guard changed else { return false }
        bucket.touchOrder = touchCounter
        bucket.revision &+= 1
        buckets[folderPath] = bucket
        evictIfNeededLocked()
        return true
    }

    /// Retroactively reassigns already-emitted segments (by stable segment ID) to newly
    /// available diarized speakers in O(K) without mutating segment IDs or ordering.
    /// Returns `true` if any segment or speaker metadata changed.
    @discardableResult
    public func reassignSegmentSpeakers(_ assignments: [LiveSegmentSpeakerAssignment], for folderPath: String) -> Bool {
        guard !assignments.isEmpty else { return false }
        lock.lock()
        defer { lock.unlock() }

        touchCounter &+= 1
        var bucket = buckets[folderPath] ?? Bucket()
        var changed = false
        for assignment in assignments {
            if mergeSpeakerLocked(assignment.speaker, into: &bucket) {
                changed = true
            }
            if bucket.segmentSpeakerOverrides[assignment.segmentId] != assignment.speaker.id {
                bucket.segmentSpeakerOverrides[assignment.segmentId] = assignment.speaker.id
                changed = true
            }
        }
        guard changed else { return false }
        bucket.touchOrder = touchCounter
        bucket.revision &+= 1
        buckets[folderPath] = bucket
        evictIfNeededLocked()
        return true
    }

    /// Returns the newest `limit` segments for `folderPath` in session-time order,
    /// with any retroactive segment-to-speaker reassignments applied while preserving IDs.
    public func snapshot(for folderPath: String, limit: Int = defaultSnapshotLimit) -> [LiveTranscriptSegment] {
        guard limit > 0 else { return [] }
        return resolveSegments(for: folderPath, limit: limit)
    }

    /// Returns all segments for `folderPath` in session-time order with retroactive speaker
    /// reassignments applied (D130 / D-1694: full-page lazy transcript without a 300-row cap).
    public func allSegments(for folderPath: String) -> [LiveTranscriptSegment] {
        resolveSegments(for: folderPath, limit: nil)
    }

    /// Builds an immutable `LiveTranscriptSnapshot` (resolved segments, precomputed speaker headers,
    /// and interval coverage index) while holding the store lock only for O(1) handle copies.
    /// Intended to be called off the main actor.
    public func buildSnapshot(for folderPath: String) -> LiveTranscriptSnapshot {
        let copied: (segments: [LiveTranscriptSegment], overrides: [String: String], speakers: [String: LiveSpeakerInfo], revision: UInt64)?
        lock.lock()
        if let bucket = buckets[folderPath], !bucket.segments.isEmpty {
            copied = (bucket.segments, bucket.segmentSpeakerOverrides, bucket.speakers, bucket.revision)
        } else {
            copied = nil
        }
        lock.unlock()

        guard let copied else { return .empty }
        let resolved = Self.applyOverrides(
            to: copied.segments,
            overrides: copied.overrides,
            speakers: copied.speakers
        )
        return LiveTranscriptSnapshot(revision: copied.revision, segments: resolved, speakers: copied.speakers)
    }

    private func resolveSegments(for folderPath: String, limit: Int?) -> [LiveTranscriptSegment] {
        let copied: (segments: [LiveTranscriptSegment], overrides: [String: String], speakers: [String: LiveSpeakerInfo])?
        lock.lock()
        if let bucket = buckets[folderPath], !bucket.segments.isEmpty {
            copied = (bucket.segments, bucket.segmentSpeakerOverrides, bucket.speakers)
        } else {
            copied = nil
        }
        lock.unlock()

        guard let copied else { return [] }
        let slice: [LiveTranscriptSegment]
        if let limit, copied.segments.count > limit {
            slice = Array(copied.segments.suffix(limit))
        } else {
            slice = copied.segments
        }
        return Self.applyOverrides(to: slice, overrides: copied.overrides, speakers: copied.speakers)
    }

    private static func applyOverrides(
        to segments: [LiveTranscriptSegment],
        overrides: [String: String],
        speakers: [String: LiveSpeakerInfo]
    ) -> [LiveTranscriptSegment] {
        guard !overrides.isEmpty else { return segments }
        return segments.map { segment in
            guard let overriddenId = overrides[segment.id],
                  overriddenId != segment.speakerId else {
                return segment
            }
            return LiveTranscriptSegment(
                key: segment.key,
                trackId: segment.trackId,
                startMs: segment.startMs,
                endMs: segment.endMs,
                text: segment.text,
                speakerId: overriddenId,
                speaker: speakers[overriddenId] ?? segment.speaker
            )
        }
    }

    /// Returns the current speaker table for `folderPath` (keyed by speaker ID).
    public func speakers(for folderPath: String) -> [String: LiveSpeakerInfo] {
        lock.lock()
        defer { lock.unlock() }
        return buckets[folderPath]?.speakers ?? [:]
    }

    /// Resolves the latest speaker info for `segment` in `folderPath`, reflecting any
    /// retroactive reassignment or relabeling without altering the segment's stable ID.
    public func resolvedSpeaker(for segment: LiveTranscriptSegment, in folderPath: String) -> LiveSpeakerInfo? {
        lock.lock()
        defer { lock.unlock() }
        if let bucket = buckets[folderPath] {
            if let overriddenId = bucket.segmentSpeakerOverrides[segment.id],
               let current = bucket.speakers[overriddenId] {
                return current
            }
            if let speakerId = segment.speakerId, let current = bucket.speakers[speakerId] {
                return current
            }
        }
        return segment.speaker
    }

    /// Total number of deduplicated segments stored for `folderPath`.
    public func count(for folderPath: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return buckets[folderPath]?.segments.count ?? 0
    }

    /// Number of recordings currently tracked in the store.
    public var recordingCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return buckets.count
    }

    /// Clears all live segments and speakers for `folderPath`.
    public func clear(folderPath: String) {
        lock.lock()
        buckets.removeValue(forKey: folderPath)
        lock.unlock()
    }

    /// Clears all recordings.
    public func clearAll() {
        lock.lock()
        buckets.removeAll()
        lock.unlock()
    }

    @discardableResult
    private func mergeSpeakerLocked(_ info: LiveSpeakerInfo, into bucket: inout Bucket, allowOverwrite: Bool = false) -> Bool {
        if let existing = bucket.speakers[info.id] {
            if existing == info { return false }
            // Never downgrade a named/auto speaker back to provisional on a late segment arrival;
            // authoritative speaker updates (`allowOverwrite: true`) are allowed to invalidate
            // automatic matches (e.g. when a saved voice is forgotten or its profile changes).
            if !allowOverwrite && !existing.isProvisional && info.isProvisional {
                return false
            }
        }
        bucket.speakers[info.id] = info
        return true
    }

    private func evictIfNeededLocked() {
        while buckets.count > maxRecordings {
            if let oldest = buckets.min(by: { $0.value.touchOrder < $1.value.touchOrder })?.key {
                buckets.removeValue(forKey: oldest)
            } else {
                break
            }
        }
    }
}

/// Precomputed row for lazy live transcript rendering with stable identity (`segment.id`),
/// off-main resolved speaker metadata, and speaker-header visibility (D130, BUG-CLASSES #1, #2).
public struct LiveTranscriptRow: Equatable, Sendable, Identifiable {
    public let id: String
    public let segment: LiveTranscriptSegment
    public let resolvedSpeaker: LiveSpeakerInfo?
    public let showSpeakerHeader: Bool
    public let rowIndex: Int

    public init(
        segment: LiveTranscriptSegment,
        resolvedSpeaker: LiveSpeakerInfo?,
        showSpeakerHeader: Bool,
        rowIndex: Int
    ) {
        self.id = segment.id
        self.segment = segment
        self.resolvedSpeaker = resolvedSpeaker
        self.showSpeakerHeader = showSpeakerHeader
        self.rowIndex = rowIndex
    }
}

/// Interval-aware coverage index for start-sorted live segments, supporting overlapping
/// tracks and rejecting uncovered gaps or trailing silence (D130, BUG-CLASSES #1, #4).
public struct LiveTranscriptCoverageIndex: Equatable, Sendable {
    public let prefixMaxEndMs: [Int64]

    public static let empty = LiveTranscriptCoverageIndex(segments: [])

    public init(segments: [LiveTranscriptSegment]) {
        var maxEnds: [Int64] = []
        maxEnds.reserveCapacity(segments.count)
        var runningMax: Int64 = Int64.min
        for segment in segments {
            if segment.endMs > runningMax { runningMax = segment.endMs }
            maxEnds.append(runningMax)
        }
        self.prefixMaxEndMs = maxEnds
    }

    /// Returns the index of the latest-starting segment whose interval `[startMs, endMs]`
    /// actually covers `atMs`, or `nil` if `atMs` falls in a gap, before speech, or in trailing silence.
    public func coveringIndex(at atMs: Int64, in segments: [LiveTranscriptSegment]) -> Int? {
        guard !segments.isEmpty, prefixMaxEndMs.count == segments.count else { return nil }
        var low = 0
        var high = segments.count
        while low < high {
            let mid = low + (high - low) / 2
            if segments[mid].startMs <= atMs { low = mid + 1 } else { high = mid }
        }
        var idx = low - 1
        while idx >= 0 && prefixMaxEndMs[idx] >= atMs {
            let seg = segments[idx]
            if seg.startMs <= atMs && atMs <= seg.endMs {
                return idx
            }
            idx -= 1
        }
        return nil
    }

    /// Standalone interval-aware lookup over start-sorted `segments` without a prebuilt index.
    public static func coveringIndex(at atMs: Int64, in segments: [LiveTranscriptSegment]) -> Int? {
        guard !segments.isEmpty else { return nil }
        var low = 0
        var high = segments.count
        while low < high {
            let mid = low + (high - low) / 2
            if segments[mid].startMs <= atMs { low = mid + 1 } else { high = mid }
        }
        var idx = low - 1
        while idx >= 0 {
            let seg = segments[idx]
            if seg.startMs <= atMs && atMs <= seg.endMs {
                return idx
            }
            idx -= 1
        }
        return nil
    }
}

/// Immutable snapshot of a recording's live transcript built off the main actor.
public struct LiveTranscriptSnapshot: Equatable, Sendable {
    public let revision: UInt64
    public let segments: [LiveTranscriptSegment]
    public let rows: [LiveTranscriptRow]
    public let speakers: [String: LiveSpeakerInfo]
    public let coverageIndex: LiveTranscriptCoverageIndex

    public static let empty = LiveTranscriptSnapshot(revision: 0, segments: [], speakers: [:])

    public init(revision: UInt64, segments: [LiveTranscriptSegment], speakers: [String: LiveSpeakerInfo]) {
        self.revision = revision
        self.segments = segments
        self.speakers = speakers
        self.coverageIndex = LiveTranscriptCoverageIndex(segments: segments)
        var builtRows: [LiveTranscriptRow] = []
        builtRows.reserveCapacity(segments.count)
        var previousSpeakerID: String?
        for (index, segment) in segments.enumerated() {
            let speaker: LiveSpeakerInfo?
            if let speakerId = segment.speakerId, let updated = speakers[speakerId] {
                speaker = updated
            } else {
                speaker = segment.speaker
            }
            let showHeader: Bool
            if let speaker {
                showHeader = (index == 0) || (previousSpeakerID != speaker.id)
                previousSpeakerID = speaker.id
            } else {
                showHeader = false
                previousSpeakerID = nil
            }
            builtRows.append(
                LiveTranscriptRow(
                    segment: segment,
                    resolvedSpeaker: speaker,
                    showSpeakerHeader: showHeader,
                    rowIndex: index
                )
            )
        }
        self.rows = builtRows
    }

    public var isEmpty: Bool { segments.isEmpty }

    public func resolvedSpeaker(for segment: LiveTranscriptSegment) -> LiveSpeakerInfo? {
        if let speakerId = segment.speakerId, let updated = speakers[speakerId] {
            return updated
        }
        return segment.speaker
    }

    public func coveringSegment(at atMs: Int64) -> LiveTranscriptSegment? {
        coverageIndex.coveringIndex(at: atMs, in: segments).map { segments[$0] }
    }
}

/// Off-main coalescing publisher that builds immutable `LiveTranscriptSnapshot`s outside
/// the main actor and guards delivery with monotonic per-folder and global generations.
public final class LiveTranscriptPublisher: @unchecked Sendable {
    public struct Publication: Sendable {
        public let folderPath: String
        public let snapshot: LiveTranscriptSnapshot
        public let folderGeneration: UInt64
        public let globalGeneration: UInt64
    }

    private let store: LiveTranscriptStore
    private let lock = NSLock()
    private var dirtyFolders: Set<String> = []
    private var folderGenerations: [String: UInt64] = [:]
    private var globalGeneration: UInt64 = 0
    private var workerRunning = false
    private let deliver: @Sendable ([Publication]) async -> Void

    public init(
        store: LiveTranscriptStore = LiveTranscriptStore(),
        deliver: @escaping @Sendable ([Publication]) async -> Void
    ) {
        self.store = store
        self.deliver = deliver
    }

    /// Parses and ingests an event line off-main, scheduling coalesced off-main snapshot assembly.
    @discardableResult
    public func ingest(eventData: Data, for canonicalFolderPath: String) -> Bool {
        struct EventKind: Decodable { let event: String }
        guard let kind = try? JSONDecoder().decode(EventKind.self, from: eventData) else { return false }

        var changed = false
        if kind.event == LiveSegmentEvent.eventName,
           let envelope = try? JSONDecoder().decode(LiveSegmentEvent.self, from: eventData) {
            changed = store.append(envelope.segment, for: canonicalFolderPath)
        } else if kind.event == LiveSpeakerUpdateEvent.eventName,
                  let envelope = try? JSONDecoder().decode(LiveSpeakerUpdateEvent.self, from: eventData) {
            changed = store.updateSpeaker(envelope.speaker, for: canonicalFolderPath)
        } else if kind.event == LiveSegmentSpeakerReassignmentEvent.eventName,
                  let envelope = try? JSONDecoder().decode(LiveSegmentSpeakerReassignmentEvent.self, from: eventData) {
            changed = store.reassignSegmentSpeakers(envelope.assignments, for: canonicalFolderPath)
        }
        guard changed else { return false }
        schedulePublish(for: canonicalFolderPath)
        return true
    }

    @discardableResult
    public func append(_ segment: LiveTranscriptSegment, for canonicalFolderPath: String) -> Bool {
        guard store.append(segment, for: canonicalFolderPath) else { return false }
        schedulePublish(for: canonicalFolderPath)
        return true
    }

    @discardableResult
    public func updateSpeaker(_ info: LiveSpeakerInfo, for canonicalFolderPath: String) -> Bool {
        guard store.updateSpeaker(info, for: canonicalFolderPath) else { return false }
        schedulePublish(for: canonicalFolderPath)
        return true
    }

    @discardableResult
    public func reassignSegmentSpeakers(_ assignments: [LiveSegmentSpeakerAssignment], for canonicalFolderPath: String) -> Bool {
        guard store.reassignSegmentSpeakers(assignments, for: canonicalFolderPath) else { return false }
        schedulePublish(for: canonicalFolderPath)
        return true
    }

    /// Clears a single recording and invalidates any in-flight off-main snapshot builds for it.
    public func clear(folderPath: String) {
        store.clear(folderPath: folderPath)
        lock.lock()
        dirtyFolders.remove(folderPath)
        folderGenerations[folderPath, default: 0] &+= 1
        lock.unlock()
    }

    /// Clears all recordings and invalidates all in-flight off-main snapshot builds.
    public func clearAll() {
        store.clearAll()
        lock.lock()
        dirtyFolders.removeAll()
        folderGenerations.removeAll()
        globalGeneration &+= 1
        lock.unlock()
    }

    /// Returns true iff the given publication's generations are still current (no newer
    /// mutation or clear has occurred for that folder or globally).
    public func isCurrent(_ publication: Publication) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard globalGeneration == publication.globalGeneration else { return false }
        return (folderGenerations[publication.folderPath] ?? 0) == publication.folderGeneration
    }

    /// Seeds a folder synchronously (DEBUG screenshot fixtures only) and returns its built snapshot.
    public func seed(folderPath: String, segments: [LiveTranscriptSegment], speakers: [LiveSpeakerInfo]) -> LiveTranscriptSnapshot {
        clear(folderPath: folderPath)
        for speaker in speakers {
            store.updateSpeaker(speaker, for: folderPath)
        }
        for segment in segments {
            store.append(segment, for: folderPath)
        }
        lock.lock()
        folderGenerations[folderPath, default: 0] &+= 1
        lock.unlock()
        return store.buildSnapshot(for: folderPath)
    }

    private func schedulePublish(for folderPath: String) {
        lock.lock()
        folderGenerations[folderPath, default: 0] &+= 1
        dirtyFolders.insert(folderPath)
        let shouldStart = !workerRunning
        if shouldStart { workerRunning = true }
        lock.unlock()

        guard shouldStart else { return }
        Task.detached(priority: .userInitiated) { [weak self] in
            await self?.runPublishLoop()
        }
    }

    private func drainNextBatch() -> [(path: String, folderGen: UInt64, globalGen: UInt64)]? {
        lock.lock()
        defer { lock.unlock() }
        if dirtyFolders.isEmpty {
            workerRunning = false
            return nil
        }
        let currentGlobal = globalGeneration
        let batch = dirtyFolders.map { path in
            (path: path, folderGen: folderGenerations[path] ?? 0, globalGen: currentGlobal)
        }
        dirtyFolders.removeAll()
        return batch
    }

    private func runPublishLoop() async {
        while let batch = drainNextBatch() {
            var publications: [Publication] = []
            publications.reserveCapacity(batch.count)
            for item in batch {
                let snapshot = store.buildSnapshot(for: item.path)
                let pub = Publication(
                    folderPath: item.path,
                    snapshot: snapshot,
                    folderGeneration: item.folderGen,
                    globalGeneration: item.globalGen
                )
                if isCurrent(pub) {
                    publications.append(pub)
                }
            }
            if !publications.isEmpty {
                await deliver(publications)
            }
        }
    }
}
