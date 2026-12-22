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

    private func resolveSegments(for folderPath: String, limit: Int?) -> [LiveTranscriptSegment] {
        lock.lock()
        defer { lock.unlock() }
        guard let bucket = buckets[folderPath], !bucket.segments.isEmpty else { return [] }
        let slice: [LiveTranscriptSegment]
        if let limit, bucket.segments.count > limit {
            slice = Array(bucket.segments.suffix(limit))
        } else {
            slice = bucket.segments
        }
        guard !bucket.segmentSpeakerOverrides.isEmpty else { return slice }
        return slice.map { segment in
            guard let overriddenId = bucket.segmentSpeakerOverrides[segment.id],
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
                speaker: bucket.speakers[overriddenId] ?? segment.speaker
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
