// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import CryptoKit
import Darwin
import ZirmetoLibrary

/// Pure D24 / D121 speaker-diarization grouping, rejoin, turn normalization,
/// word assignment, inconclusive fallback, and `speaker-turns.json` persistence.
public enum D24Diarization {
    public static let sampleRate: Int = 16_000
    public static let minSamplesForModel: Int = 3_200

    public struct RawTurn: Equatable, Sendable {
        public let startSeconds: Double
        public let endSeconds: Double
        public let speaker: Int32

        public init(startSeconds: Double, endSeconds: Double, speaker: Int32) {
            self.startSeconds = startSeconds
            self.endSeconds = endSeconds
            self.speaker = speaker
        }
    }

    public struct Turn: Codable, Equatable, Sendable {
        public let speaker: Int32
        public let startMs: Int64
        public let endMs: Int64

        public init(speaker: Int32, startMs: Int64, endMs: Int64) {
            self.speaker = speaker
            self.startMs = startMs
            self.endMs = endMs
        }
    }

    public struct WordSpan: Equatable, Sendable {
        public let startMs: Int64
        public let endMs: Int64

        public init(startMs: Int64, endMs: Int64) {
            self.startMs = startMs
            self.endMs = endMs
        }
    }

    public struct AssignmentResult: Equatable, Sendable {
        public let nativeSpeakers: [Int32]
        public let candidateWordSpeakerIds: [String]
        public let nativeToOrdinal: [Int32: Int]
    }

    public struct GroupApplicationResult: Equatable, Sendable {
        public let nativeSpeakers: [Int32]?
        public let candidateWordSpeakerIds: [String]?
        public let wordSpeakerIds: [String]
        public let voiceIds: [String]
        public let conclusive: Bool
        /// For conclusive groups, maps `<groupId>~<n>` to its native speaker label.
        public let voiceIdToNativeSpeaker: [String: Int32]
    }

    public struct GroupTrackInput: Equatable, Sendable {
        public let id: String
        public let kind: String
        public let sourceTrackId: String?
        public let participantName: String?
        public let labelSource: String?
        public let startOffsetMs: Int64
        public let frames: Int64
        public let sampleRate: Int

        public init(
            id: String,
            kind: String,
            sourceTrackId: String? = nil,
            participantName: String? = nil,
            labelSource: String? = nil,
            startOffsetMs: Int64,
            frames: Int64,
            sampleRate: Int
        ) {
            self.id = id
            self.kind = kind
            self.sourceTrackId = sourceTrackId
            self.participantName = participantName
            self.labelSource = labelSource
            self.startOffsetMs = startOffsetMs
            self.frames = frames
            self.sampleRate = sampleRate
        }
    }

    public struct TrackGroup: Equatable, Sendable {
        public let id: String
        public let tracks: [String]
        public let eligible: Bool
        public let durationMs: Int64

        public init(id: String, tracks: [String], eligible: Bool, durationMs: Int64) {
            self.id = id
            self.tracks = tracks
            self.eligible = eligible
            self.durationMs = durationMs
        }
    }

    public struct RejoinPCMTrack: Equatable, Sendable {
        public let startOffsetMs: Int64
        public let sampleRate: Int
        public let pcm: [Int16]

        public init(startOffsetMs: Int64, sampleRate: Int = D24Diarization.sampleRate, pcm: [Int16]) {
            self.startOffsetMs = startOffsetMs
            self.sampleRate = sampleRate
            self.pcm = pcm
        }
    }

    public struct RejoinResult: Equatable, Sendable {
        public let sampleRate: Int
        public let samples: [Float]
        public let durationMs: Int64
        public let invokeModel: Bool
        public let turns: [Turn]
    }

    // MARK: - Turn Normalization (D24.3)

    private static func normalizeSingleTurn(
        startSeconds: Double,
        endSeconds: Double,
        speaker: Int32,
        durationMs: Int64
    ) -> Turn? {
        guard speaker >= 0, startSeconds.isFinite, endSeconds.isFinite else { return nil }
        let fStart = Float(startSeconds)
        let fEnd = Float(endSeconds)
        guard fStart.isFinite, fEnd.isFinite else { return nil }
        let maxMsDouble = Double(durationMs)
        let sDouble = Double(fStart) * 1000.0
        let eDouble = Double(fEnd) * 1000.0
        let startMs: Int64
        if sDouble <= 0 {
            startMs = 0
        } else if sDouble >= maxMsDouble {
            startMs = durationMs
        } else {
            startMs = Int64(sDouble)
        }
        let endMs: Int64
        if eDouble <= 0 {
            endMs = 0
        } else if eDouble >= maxMsDouble {
            endMs = durationMs
        } else {
            endMs = Int64(eDouble)
        }
        guard endMs > startMs else { return nil }
        return Turn(speaker: speaker, startMs: startMs, endMs: endMs)
    }

    /// D24 `normalizeTurns`: coerce finite seconds to IEEE-754 float32, promote to Double,
    /// multiply by 1000, truncate toward zero, clamp to `[0, durationMs]`, drop invalid/empty/negative-speaker
    /// turns, and sort by `(startMs, endMs, speaker)`.
    public static func normalizeTurns(_ rawTurns: [RawTurn], durationMs: Int64) -> [Turn] {
        guard durationMs > 0 else { return [] }
        var out: [Turn] = []
        out.reserveCapacity(rawTurns.count)
        for raw in rawTurns {
            if let turn = normalizeSingleTurn(
                startSeconds: raw.startSeconds,
                endSeconds: raw.endSeconds,
                speaker: raw.speaker,
                durationMs: durationMs
            ) {
                out.append(turn)
            }
        }
        return sortTurns(out)
    }

    /// Converts diarizer `LiveDiarizationSpan`s on the group timeline into canonical D24
    /// integer-millisecond turns clamped to `[0, durationMs]`.
    /// When native float32 `startSeconds`/`endSeconds` are present, uses exact D24
    /// `truncate(Double(Float(seconds)) * 1000)` normalization without sample-rounding drift.
    public static func normalizeSpans(
        _ spans: [LiveDiarizationSpan],
        sampleRate: Int = D24Diarization.sampleRate,
        durationMs: Int64
    ) -> [Turn] {
        guard durationMs > 0, sampleRate > 0 else { return [] }
        var out: [Turn] = []
        out.reserveCapacity(spans.count)
        for span in spans {
            if let startSeconds = span.startSeconds, let endSeconds = span.endSeconds {
                if let turn = normalizeSingleTurn(
                    startSeconds: startSeconds,
                    endSeconds: endSeconds,
                    speaker: span.speakerCluster,
                    durationMs: durationMs
                ) {
                    out.append(turn)
                }
            } else {
                guard span.speakerCluster >= 0 else { continue }
                let startMs = max(0, min(durationMs, Int64(span.startSample) * 1000 / Int64(sampleRate)))
                let endMs = max(0, min(durationMs, Int64(span.endSample) * 1000 / Int64(sampleRate)))
                guard endMs > startMs else { continue }
                out.append(Turn(speaker: span.speakerCluster, startMs: startMs, endMs: endMs))
            }
        }
        return sortTurns(out)
    }

    public static func sortTurns(_ turns: [Turn]) -> [Turn] {
        turns.sorted { lhs, rhs in
            if lhs.startMs != rhs.startMs { return lhs.startMs < rhs.startMs }
            if lhs.endMs != rhs.endMs { return lhs.endMs < rhs.endMs }
            return lhs.speaker < rhs.speaker
        }
    }

    // MARK: - Word Assignment (D24.3, O(log T) per word)

    /// Indexed D24 word assigner over unioned per-speaker turns.
    /// Runs in O(T log T) build + O(log T) per word query (linear/near-linear on 11-hour transcripts).
    public struct WordAssigner: Sendable {
        public let groupId: String
        public let unionTurns: [Turn]
        public let nativeToOrdinal: [Int32: Int]
        private let prefixMaxEnd: [Int64]
        private let prefixBestEndIndex: [Int]

        public init?(groupId: String, turns: [Turn]) {
            let valid = turns.filter { $0.speaker >= 0 && $0.startMs >= 0 && $0.endMs > $0.startMs }
            guard !valid.isEmpty else { return nil }
            let sorted = D24Diarization.sortTurns(valid)

            var ordinals: [Int32: Int] = [:]
            var bySpeaker: [Int32: [Turn]] = [:]
            for turn in sorted {
                if ordinals[turn.speaker] == nil {
                    ordinals[turn.speaker] = ordinals.count + 1
                }
                bySpeaker[turn.speaker, default: []].append(turn)
            }

            var merged: [Turn] = []
            merged.reserveCapacity(sorted.count)
            for (speaker, list) in bySpeaker {
                var currentStart = list[0].startMs
                var currentEnd = list[0].endMs
                for turn in list.dropFirst() {
                    if turn.startMs <= currentEnd {
                        if turn.endMs > currentEnd { currentEnd = turn.endMs }
                    } else {
                        merged.append(Turn(speaker: speaker, startMs: currentStart, endMs: currentEnd))
                        currentStart = turn.startMs
                        currentEnd = turn.endMs
                    }
                }
                merged.append(Turn(speaker: speaker, startMs: currentStart, endMs: currentEnd))
            }
            let sortedUnion = D24Diarization.sortTurns(merged)

            var maxEnds: [Int64] = []
            var bestEndIndices: [Int] = []
            maxEnds.reserveCapacity(sortedUnion.count)
            bestEndIndices.reserveCapacity(sortedUnion.count)
            var runningMax = Int64.min
            var runningBestIdx = 0
            for (idx, turn) in sortedUnion.enumerated() {
                if turn.endMs > runningMax {
                    runningMax = turn.endMs
                    runningBestIdx = idx
                }
                maxEnds.append(runningMax)
                bestEndIndices.append(runningBestIdx)
            }

            self.groupId = groupId
            self.unionTurns = sortedUnion
            self.nativeToOrdinal = ordinals
            self.prefixMaxEnd = maxEnds
            self.prefixBestEndIndex = bestEndIndices
        }

        /// Smallest index `i` where `prefixMaxEnd[i] > target`, or `unionTurns.count`.
        private func firstIndexWithEndAfter(_ target: Int64) -> Int {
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

        /// Smallest index `i` where `prefixMaxEnd[i] >= target`, or `unionTurns.count`.
        private func firstIndexWithEndAtOrAfter(_ target: Int64) -> Int {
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

        /// Smallest index `i` where `unionTurns[i].startMs > target`, or `unionTurns.count`.
        private func firstIndexWithStartAfter(_ target: Int64) -> Int {
            var lo = 0
            var hi = unionTurns.count
            while lo < hi {
                let mid = lo + (hi - lo) / 2
                if unionTurns[mid].startMs <= target {
                    lo = mid + 1
                } else {
                    hi = mid
                }
            }
            return lo
        }

        public func assign(startMs: Int64, endMs: Int64) -> (nativeSpeaker: Int32, candidateSpeakerId: String) {
            let wStart = startMs
            let wEnd = max(startMs, endMs)

            // 1. Majority overlap over unioned per-speaker turns; ties go to the first overlapping turn encountered.
            if wEnd > wStart {
                var overlapBySpeaker: [Int32: Int64] = [:]
                var encounterOrder: [Int32] = []
                var idx = firstIndexWithEndAfter(wStart)
                while idx < unionTurns.count {
                    let turn = unionTurns[idx]
                    if turn.startMs >= wEnd { break }
                    let ov = min(wEnd, turn.endMs) - max(wStart, turn.startMs)
                    if ov > 0 {
                        if let existing = overlapBySpeaker[turn.speaker] {
                            overlapBySpeaker[turn.speaker] = existing + ov
                        } else {
                            overlapBySpeaker[turn.speaker] = ov
                            encounterOrder.append(turn.speaker)
                        }
                    }
                    idx += 1
                }
                if !encounterOrder.isEmpty {
                    var bestSpeaker = encounterOrder[0]
                    var bestOverlap = overlapBySpeaker[bestSpeaker]!
                    for speaker in encounterOrder.dropFirst() {
                        let overlap = overlapBySpeaker[speaker]!
                        if overlap > bestOverlap {
                            bestSpeaker = speaker
                            bestOverlap = overlap
                        }
                    }
                    let ordinal = nativeToOrdinal[bestSpeaker]!
                    return (bestSpeaker, "\(groupId)~\(ordinal)")
                }
            }

            // 2. No positive overlap (gap or zero-length word): pick nearest union turn,
            //    breaking ties by sorted turn order, with NO distance cutoff.
            //    First check for any zero-gap turn (touching or containing a zero-length word).
            var zeroIdx = firstIndexWithEndAtOrAfter(wStart)
            while zeroIdx < unionTurns.count {
                let turn = unionTurns[zeroIdx]
                if turn.startMs > wEnd { break }
                if turn.endMs >= wStart {
                    let ordinal = nativeToOrdinal[turn.speaker]!
                    return (turn.speaker, "\(groupId)~\(ordinal)")
                }
                zeroIdx += 1
            }

            // Otherwise, every turn in `0..<afterIdx` has `endMs < wStart` and every turn
            // at `>= afterIdx` has `startMs > wEnd`.
            let afterIdx = firstIndexWithStartAfter(wEnd)
            let beforeTurn: Turn? = afterIdx > 0 ? unionTurns[prefixBestEndIndex[afterIdx - 1]] : nil
            let afterTurn: Turn? = afterIdx < unionTurns.count ? unionTurns[afterIdx] : nil

            let chosen: Turn
            switch (beforeTurn, afterTurn) {
            case let (b?, a?):
                let beforeGap = wStart - b.endMs
                let afterGap = a.startMs - wEnd
                // `beforeTurn` precedes `afterTurn` in sorted turn order, so ties go to `beforeTurn`.
                chosen = beforeGap <= afterGap ? b : a
            case let (b?, nil):
                chosen = b
            case let (nil, a?):
                chosen = a
            case (nil, nil):
                chosen = unionTurns[0]
            }
            let ordinal = nativeToOrdinal[chosen.speaker]!
            return (chosen.speaker, "\(groupId)~\(ordinal)")
        }
    }

    public static func assignWords(
        groupId: String,
        turns: [Turn],
        words: [WordSpan]
    ) -> AssignmentResult? {
        guard let assigner = WordAssigner(groupId: groupId, turns: turns) else { return nil }
        var nativeSpeakers: [Int32] = []
        var candidateIds: [String] = []
        nativeSpeakers.reserveCapacity(words.count)
        candidateIds.reserveCapacity(words.count)
        for word in words {
            let assigned = assigner.assign(startMs: word.startMs, endMs: word.endMs)
            nativeSpeakers.append(assigned.nativeSpeaker)
            candidateIds.append(assigned.candidateSpeakerId)
        }
        return AssignmentResult(
            nativeSpeakers: nativeSpeakers,
            candidateWordSpeakerIds: candidateIds,
            nativeToOrdinal: assigner.nativeToOrdinal
        )
    }

    /// Applies D24 word assignment + the D24 inconclusive-group rule:
    /// unless at least 2 distinct voices receive words, effective word IDs and voice IDs
    /// remain at the original `groupId`.
    public static func applyGroup(
        groupId: String,
        turns: [Turn],
        words: [WordSpan]
    ) -> GroupApplicationResult {
        guard let assigned = assignWords(groupId: groupId, turns: turns, words: words) else {
            return GroupApplicationResult(
                nativeSpeakers: nil,
                candidateWordSpeakerIds: nil,
                wordSpeakerIds: Array(repeating: groupId, count: words.count),
                voiceIds: [groupId],
                conclusive: false,
                voiceIdToNativeSpeaker: [:]
            )
        }
        var ordinalToNative: [Int: Int32] = [:]
        for (native, ordinal) in assigned.nativeToOrdinal {
            ordinalToNative[ordinal] = native
        }
        let usedOrdinals = Set(assigned.nativeSpeakers.compactMap { assigned.nativeToOrdinal[$0] }).sorted()
        let usedVoiceIds = usedOrdinals.map { "\(groupId)~\($0)" }
        let conclusive = usedVoiceIds.count >= 2
        if conclusive {
            var map: [String: Int32] = [:]
            for ordinal in usedOrdinals {
                if let native = ordinalToNative[ordinal] {
                    map["\(groupId)~\(ordinal)"] = native
                }
            }
            return GroupApplicationResult(
                nativeSpeakers: assigned.nativeSpeakers,
                candidateWordSpeakerIds: assigned.candidateWordSpeakerIds,
                wordSpeakerIds: assigned.candidateWordSpeakerIds,
                voiceIds: usedVoiceIds,
                conclusive: true,
                voiceIdToNativeSpeaker: map
            )
        } else {
            return GroupApplicationResult(
                nativeSpeakers: assigned.nativeSpeakers,
                candidateWordSpeakerIds: assigned.candidateWordSpeakerIds,
                wordSpeakerIds: Array(repeating: groupId, count: words.count),
                voiceIds: [groupId],
                conclusive: false,
                voiceIdToNativeSpeaker: [:]
            )
        }
    }

    // MARK: - Track Grouping & Eligibility (D24 + D121)

    /// Groups tracks by their D11/D24 speaker identity and determines D24 + D121 diarization
    /// eligibility in first-occurrence order.
    public static func groupTracks(
        origin: String,
        tracks: [GroupTrackInput],
        layoutRemoteGroups: Set<String>? = nil
    ) -> [TrackGroup] {
        struct Builder {
            let id: String
            let kind: String
            var tracks: [String] = []
            var durationMs: Int64 = 0
            var hasDomParticipant = false
        }
        var builders: [Builder] = []
        var indexById: [String: Int] = [:]

        for track in tracks {
            let gid: String
            let gkind: String
            if origin == "received" {
                gid = "track-original"
                gkind = "received"
            } else if ["microphone", "local"].contains(track.kind) {
                gid = "me"
                gkind = "microphone"
            } else if track.kind == "system" {
                gid = "others"
                gkind = "system"
            } else {
                let sourceId = (track.sourceTrackId?.isEmpty == false) ? track.sourceTrackId! : track.id
                gid = "track-\(sourceId)"
                gkind = track.kind
            }
            let endMs: Int64
            if track.sampleRate > 0 {
                endMs = track.startOffsetMs + (track.frames * 1000) / Int64(track.sampleRate)
            } else {
                endMs = track.startOffsetMs
            }
            let hasDom = (track.participantName?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
                || track.labelSource == "dom"

            let idx: Int
            if let existing = indexById[gid] {
                idx = existing
            } else {
                idx = builders.count
                indexById[gid] = idx
                builders.append(Builder(id: gid, kind: gkind))
            }
            builders[idx].tracks.append(track.id)
            if endMs > builders[idx].durationMs {
                builders[idx].durationMs = endMs
            }
            if hasDom {
                builders[idx].hasDomParticipant = true
            }
        }

        var remoteIds = Set(builders.filter { $0.kind == "remote" }.map(\.id))
        if let layoutRemoteGroups {
            remoteIds.formUnion(layoutRemoteGroups)
        }
        let remoteGroupCount = remoteIds.count
        let hasOtherLayoutGroup = !remoteIds.isEmpty

        return builders.map { g in
            let eligible: Bool
            if g.kind == "received" || g.id == "others" || ["tab", "media", "application"].contains(g.kind) {
                eligible = true
            } else if g.id == "me" {
                eligible = builders.count == 1 && !hasOtherLayoutGroup
            } else if g.kind == "remote" {
                eligible = remoteGroupCount == 1 && !g.hasDomParticipant
            } else {
                eligible = false
            }
            return TrackGroup(id: g.id, tracks: g.tracks, eligible: eligible, durationMs: g.durationMs)
        }
    }

    // MARK: - Rejoin (D24.2)

    /// Rejoins 16 kHz s16 PCM tracks onto the meeting timeline starting at 0,
    /// inserting leading/gap silence and summing overlapping samples (`s16 / 32768.0`) without clipping.
    public static func rejoinPCM(_ tracks: [RejoinPCMTrack]) -> RejoinResult {
        var totalSamples = 0
        for track in tracks {
            let start = max(0, Int(track.startOffsetMs * Int64(sampleRate) / 1000))
            let end = start + track.pcm.count
            if end > totalSamples { totalSamples = end }
        }
        var samples = [Float](repeating: 0, count: totalSamples)
        for track in tracks {
            let start = max(0, Int(track.startOffsetMs * Int64(sampleRate) / 1000))
            for (i, sample) in track.pcm.enumerated() {
                samples[start + i] += Float(sample) / 32768.0
            }
        }
        let durationMs = Int64(totalSamples) * 1000 / Int64(sampleRate)
        let invokeModel = totalSamples >= minSamplesForModel
        return RejoinResult(
            sampleRate: sampleRate,
            samples: samples,
            durationMs: durationMs,
            invokeModel: invokeModel,
            turns: []
        )
    }

    // MARK: - File-Backed Bounded-Memory Group PCM Buffer

    /// File-backed timeline-aligned 16 kHz mono float32 PCM buffer for one D24 speaker group.
    /// Zero-copy wraps a single `SegmentedAudio` when `tracks.count == 1 && startSample == 0`;
    /// otherwise streams all member tracks into a temporary `SpeechScratch` file in fixed-size chunks
    /// so peak RAM stays bounded even on 11-hour multi-track meetings.
    /// Immutable after `init`; all reads use stateless `pread` / `mmap(PROT_READ)`.
    public final class GroupPCMBuffer: @unchecked Sendable {
        public struct MemberSource: @unchecked Sendable {
            public let url: URL
            public let startSample: Int
            public let sampleCount: Int
            public let predecoded: SegmentedAudio?

            public init(url: URL, startSample: Int, sampleCount: Int, predecoded: SegmentedAudio? = nil) {
                self.url = url
                self.startSample = startSample
                self.sampleCount = sampleCount
                self.predecoded = predecoded
            }
        }

        private enum Backing {
            case single(SegmentedAudio)
            case file(scratch: SpeechScratch, url: URL, handle: FileHandle, count: Int)
        }

        private let backing: Backing
        private let shaLock = NSLock()
        private var cachedSha256: String?
        public let sampleCount: Int
        public var durationMs: Int64 { Int64(sampleCount) * 1000 / Int64(D24Diarization.sampleRate) }

        public init(singleAudio: SegmentedAudio) {
            self.backing = .single(singleAudio)
            self.sampleCount = singleAudio.sampleCount
        }

        public convenience init(members: [(url: URL, startSample: Int, sampleCount: Int)]) throws {
            try self.init(memberSources: members.map {
                MemberSource(url: $0.url, startSample: $0.startSample, sampleCount: $0.sampleCount)
            })
        }

        public init(memberSources: [MemberSource]) throws {
            var maxEnd = 0
            for member in memberSources {
                let end = max(0, member.startSample) + max(0, member.sampleCount)
                if end > maxEnd { maxEnd = end }
            }
            let scratch = try SpeechScratch()
            let fileURL = scratch.directory.appendingPathComponent("group-mono.f32")
            guard FileManager.default.createFile(atPath: fileURL.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
                throw TranscriptionFailure.audioFormat
            }
            let handle = try FileHandle(forUpdating: fileURL)
            if maxEnd > 0 {
                // Zero-initialize the file to `maxEnd * 4` bytes without allocating `maxEnd` in RAM.
                try handle.truncate(atOffset: UInt64(maxEnd) * 4)
            }

            let chunkSamples = 65_536
            var sumScratch = [Float](repeating: 0, count: chunkSamples)
            var writtenRanges: [Range<Int>] = []

            for member in memberSources where member.sampleCount > 0 {
                let audio = try member.predecoded ?? SegmentedAudio(url: member.url)
                let count = min(audio.sampleCount, member.sampleCount)
                let baseStart = max(0, member.startSample)
                let memberRange = baseStart..<(baseStart + count)
                let overlapsExisting = writtenRanges.contains { $0.overlaps(memberRange) }

                var offset = 0
                while offset < count {
                    let take = min(chunkSamples, count - offset)
                    let part = try audio.readSamples(in: offset..<(offset + take))
                    let byteOffset = UInt64(baseStart + offset) * 4
                    if overlapsExisting {
                        try handle.seek(toOffset: byteOffset)
                        let existingData = try handle.read(upToCount: take * 4) ?? Data()
                        if existingData.count == take * 4 {
                            existingData.withUnsafeBytes { raw in
                                for i in 0..<take {
                                    sumScratch[i] = raw.loadUnaligned(fromByteOffset: i * 4, as: Float.self) + part[i]
                                }
                            }
                            try handle.seek(toOffset: byteOffset)
                            try sumScratch.withUnsafeBytes { raw in
                                try handle.write(contentsOf: UnsafeRawBufferPointer(start: raw.baseAddress, count: take * 4))
                            }
                        } else {
                            try handle.seek(toOffset: byteOffset)
                            try part.withUnsafeBytes { try handle.write(contentsOf: $0) }
                        }
                    } else {
                        try handle.seek(toOffset: byteOffset)
                        try part.withUnsafeBytes { try handle.write(contentsOf: $0) }
                    }
                    offset += take
                }
                writtenRanges.append(memberRange)
            }
            try handle.synchronize()
            self.backing = .file(scratch: scratch, url: fileURL, handle: handle, count: maxEnd)
            self.sampleCount = maxEnd
        }

        deinit {
            if case .file(_, _, let handle, _) = backing {
                try? handle.close()
            }
        }

        public func pcmSha256() throws -> String {
            if let cached = shaLock.withLock({ cachedSha256 }) {
                return cached
            }
            let digest: String
            switch backing {
            case .single(let audio):
                digest = try audio.pcmSha256()
            case .file(_, _, let handle, let count):
                var hasher = SHA256()
                if count > 0 {
                    let fd = handle.fileDescriptor
                    guard fd >= 0 else { throw TranscriptionFailure.audioFormat }
                    let chunkBytes = 65_536 * MemoryLayout<Float>.stride
                    var buffer = [UInt8](repeating: 0, count: chunkBytes)
                    var remaining = count * MemoryLayout<Float>.stride
                    var fileOffset: off_t = 0
                    try buffer.withUnsafeMutableBytes { raw in
                        guard let base = raw.baseAddress else { throw TranscriptionFailure.audioFormat }
                        while remaining > 0 {
                            let take = min(chunkBytes, remaining)
                            var got = 0
                            while got < take {
                                let n = pread(fd, base.advanced(by: got), take - got, fileOffset + off_t(got))
                                guard n > 0 else { throw TranscriptionFailure.audioFormat }
                                got += n
                            }
                            hasher.update(data: UnsafeRawBufferPointer(start: base, count: take))
                            fileOffset += off_t(take)
                            remaining -= take
                        }
                    }
                }
                digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
            }
            shaLock.withLock { cachedSha256 = digest }
            return digest
        }

        public func withMappedSamples<T>(_ body: (UnsafeBufferPointer<Float>) throws -> T) throws -> T {
            switch backing {
            case .single(let audio):
                return try audio.withMappedSamples(body)
            case .file(_, _, let handle, let count):
                guard count > 0 else {
                    return try body(UnsafeBufferPointer<Float>(start: nil, count: 0))
                }
                let byteCount = count * MemoryLayout<Float>.stride
                let mapped = mmap(nil, byteCount, PROT_READ, MAP_PRIVATE, handle.fileDescriptor, 0)
                guard mapped != MAP_FAILED, let ptr = mapped else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                defer { _ = munmap(ptr, byteCount) }
                _ = madvise(ptr, byteCount, MADV_SEQUENTIAL)
                let typed = ptr.bindMemory(to: Float.self, capacity: count)
                return try body(UnsafeBufferPointer(start: typed, count: count))
            }
        }

        public func readSamples(in range: Range<Int>) throws -> [Float] {
            switch backing {
            case .single(let audio):
                return try audio.readSamples(in: range)
            case .file(_, _, let handle, let count):
                let clampedStart = max(0, min(count, range.lowerBound))
                let clampedEnd = max(clampedStart, min(count, range.upperBound))
                let n = clampedEnd - clampedStart
                guard n > 0 else { return [] }
                let fd = handle.fileDescriptor
                guard fd >= 0 else { throw TranscriptionFailure.audioFormat }
                var result = [Float](repeating: 0, count: n)
                let totalBytes = n * MemoryLayout<Float>.stride
                let fileOffset = off_t(clampedStart * MemoryLayout<Float>.stride)
                var bytesRead = 0
                try result.withUnsafeMutableBytes { raw in
                    guard let base = raw.baseAddress else { throw TranscriptionFailure.audioFormat }
                    while bytesRead < totalBytes {
                        let got = pread(fd, base.advanced(by: bytesRead), totalBytes - bytesRead, fileOffset + off_t(bytesRead))
                        guard got > 0 else { throw TranscriptionFailure.audioFormat }
                        bytesRead += got
                    }
                }
                return result
            }
        }
    }

    // MARK: - D56 `voiceSource` Identity Stamp

    /// D56 (`speakers[].voiceSource`): fingerprints the grouped PCM input and canonical turns
    /// that produced a diarized voice ID (`<group>~<n>`), so re-diarization preserves user names
    /// and merges only for unchanged identities and resets them when identities change.
    public struct VoiceSource: Codable, Equatable, Sendable {
        public let inputSHA256: String
        public let turnsSHA256: String

        public init(inputSHA256: String, turnsSHA256: String) {
            self.inputSHA256 = inputSHA256
            self.turnsSHA256 = turnsSHA256
        }

        public init?(json: Any?) {
            guard let dict = json as? [String: Any],
                  let input = dict["inputSHA256"] as? String,
                  let turns = dict["turnsSHA256"] as? String else {
                return nil
            }
            self.inputSHA256 = input
            self.turnsSHA256 = turns
        }

        public var json: [String: Any] {
            ["inputSHA256": inputSHA256, "turnsSHA256": turnsSHA256]
        }
    }

    /// Computes the canonical G12/D56 64-char lowercase hex SHA-256 over a group's usable turns,
    /// matching GNOME `turns_sha256` (`zirmeto_talk/diarization.py`):
    /// usable turns (`speaker >= 0 && 0 <= startMs < endMs`) sorted by `(startMs, endMs, speaker)`,
    /// serialized as compact JSON `[[startMs,endMs,ordinal],...]` where `ordinal` is each speaker's
    /// 1-based first-turn rank (never native speaker IDs or voice IDs).
    public static func turnsSha256(_ turns: [Turn]) -> String {
        let usableSorted = sortTurns(turns.filter { $0.speaker >= 0 && $0.startMs >= 0 && $0.endMs > $0.startMs })
        var ordinals: [Int32: Int] = [:]
        var rows: [String] = []
        rows.reserveCapacity(usableSorted.count)
        for turn in usableSorted {
            let ordinal: Int
            if let existing = ordinals[turn.speaker] {
                ordinal = existing
            } else {
                ordinal = ordinals.count + 1
                ordinals[turn.speaker] = ordinal
            }
            rows.append("[\(turn.startMs),\(turn.endMs),\(ordinal)]")
        }
        let payload = "[\(rows.joined(separator: ","))]"
        return SHA256.hash(data: Data(payload.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Canonical `speaker-turns.json` Persistence (D24.3)

    public struct SpeakerTurnsDocument: Codable, Equatable, Sendable {
        public static let formatVersion = "cassini.speaker-turns.v1"
        public static let fileName = "speaker-turns.json"

        public struct Params: Codable, Equatable, Sendable {
            public let minDurationOn: Double
            public let minDurationOff: Double

            public init(minDurationOn: Double, minDurationOff: Double) {
                self.minDurationOn = minDurationOn
                self.minDurationOff = minDurationOff
            }
        }

        public struct GroupEntry: Codable, Equatable, Sendable {
            public let id: String
            public let durationMs: Int64
            public let inputSHA256: String?
            public let turns: [Turn]

            public init(id: String, durationMs: Int64, inputSHA256: String? = nil, turns: [Turn]) {
                self.id = id
                self.durationMs = durationMs
                self.inputSHA256 = inputSHA256
                self.turns = turns
            }
        }

        public let format: String
        public let model: String
        public let params: Params
        public let groups: [GroupEntry]

        public init(model: String, params: Params, groups: [GroupEntry]) {
            self.format = Self.formatVersion
            self.model = model
            self.params = params
            self.groups = groups
        }

        public static func load(from directory: URL) -> SpeakerTurnsDocument? {
            let fileURL = directory.appendingPathComponent(fileName)
            let fd = open(fileURL.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { return nil }
            var info = stat()
            guard fstat(fd, &info) == 0,
                  info.st_mode & S_IFMT == S_IFREG,
                  info.st_size > 0,
                  info.st_size <= 32 << 20 else {
                close(fd)
                return nil
            }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? handle.close() }
            guard let data = try? handle.readToEnd(),
                  let doc = try? JSONDecoder().decode(SpeakerTurnsDocument.self, from: data),
                  doc.format == Self.formatVersion else {
                return nil
            }
            return doc
        }

        public func saveAtomically(to directory: URL) throws {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let data = try encoder.encode(self)
            let temp = directory.appendingPathComponent(".speaker-turns-" + UUID().uuidString + ".tmp")
            guard FileManager.default.createFile(atPath: temp.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
                throw TranscriptionFailure.invalidMeeting
            }
            defer { try? FileManager.default.removeItem(at: temp) }
            let handle = try FileHandle(forWritingTo: temp)
            defer { try? handle.close() }
            try handle.write(contentsOf: data)
            try handle.synchronize()
            let dest = directory.appendingPathComponent(Self.fileName)
            guard rename(temp.path, dest.path) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
    }
}
