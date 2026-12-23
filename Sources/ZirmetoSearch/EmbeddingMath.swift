// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import CryptoKit
import ZirmetoLibrary

/// D119 (`r2`) MRL 256d int8 quantization and exact SIMD brute-force cosine similarity.
public enum EmbeddingQuantizer {
    public static let inputDimension = 768
    public static let mrlDimension = 256

    /// Truncates a 768d float32 embedding to 256d and symmetrically quantizes to signed int8
    /// (`round(127 * x / max(|x|))`, halves away from zero). Returns `nil` if input length is
    /// not 768, any component is non-finite, or the 256d prefix is all zeros.
    public static func quantize(_ vector: [Float]) -> [Int8]? {
        guard vector.count == inputDimension else { return nil }
        for v in vector {
            guard v.isFinite else { return nil }
        }
        var peak: Double = 0
        for i in 0..<mrlDimension {
            let a = abs(Double(vector[i]))
            if a > peak { peak = a }
        }
        guard peak > 0 else { return nil }
        var codes = [Int8](repeating: 0, count: mrlDimension)
        for i in 0..<mrlDimension {
            let x = Double(vector[i])
            let mag = Int(min(127.0, floor(127.0 * abs(x) / peak + 0.5)))
            codes[i] = Int8(x < 0 ? -mag : mag)
        }
        return codes
    }

    /// Double-precision overload for deterministic vector conformance testing.
    public static func quantize(_ vector: [Double]) -> [Int8]? {
        guard vector.count == inputDimension else { return nil }
        for v in vector {
            guard v.isFinite else { return nil }
        }
        var peak: Double = 0
        for i in 0..<mrlDimension {
            let a = abs(vector[i])
            if a > peak { peak = a }
        }
        guard peak > 0 else { return nil }
        var codes = [Int8](repeating: 0, count: mrlDimension)
        for i in 0..<mrlDimension {
            let x = vector[i]
            let mag = Int(min(127.0, floor(127.0 * abs(x) / peak + 0.5)))
            codes[i] = Int8(x < 0 ? -mag : mag)
        }
        return codes
    }

    /// Exact SIMD cosine similarity over 256d signed int8 codes using `Int32` dot and
    /// squared-norm accumulators, widening to `Double` before multiplying squared norms.
    public static func cosine(_ a: [Int8], _ b: [Int8]) -> Double? {
        guard a.count == mrlDimension, b.count == mrlDimension else { return nil }
        return a.withUnsafeBufferPointer { aBuf in
            b.withUnsafeBufferPointer { bBuf in
                cosine(aBuf.baseAddress!, bBuf.baseAddress!)
            }
        }
    }

    /// Pointer-based SIMD cosine for tight brute-force scans over packed 256-byte buffers.
    @inline(__always)
    public static func cosine(_ a: UnsafePointer<Int8>, _ b: UnsafePointer<Int8>) -> Double? {
        var dotVec = SIMD16<Int32>.zero
        var normAVec = SIMD16<Int32>.zero
        var normBVec = SIMD16<Int32>.zero
        var offset = 0
        while offset < mrlDimension {
            let va = SIMD16<Int32>(
                Int32(a[offset + 0]), Int32(a[offset + 1]), Int32(a[offset + 2]), Int32(a[offset + 3]),
                Int32(a[offset + 4]), Int32(a[offset + 5]), Int32(a[offset + 6]), Int32(a[offset + 7]),
                Int32(a[offset + 8]), Int32(a[offset + 9]), Int32(a[offset + 10]), Int32(a[offset + 11]),
                Int32(a[offset + 12]), Int32(a[offset + 13]), Int32(a[offset + 14]), Int32(a[offset + 15])
            )
            let vb = SIMD16<Int32>(
                Int32(b[offset + 0]), Int32(b[offset + 1]), Int32(b[offset + 2]), Int32(b[offset + 3]),
                Int32(b[offset + 4]), Int32(b[offset + 5]), Int32(b[offset + 6]), Int32(b[offset + 7]),
                Int32(b[offset + 8]), Int32(b[offset + 9]), Int32(b[offset + 10]), Int32(b[offset + 11]),
                Int32(b[offset + 12]), Int32(b[offset + 13]), Int32(b[offset + 14]), Int32(b[offset + 15])
            )
            dotVec &+= va &* vb
            normAVec &+= va &* va
            normBVec &+= vb &* vb
            offset += 16
        }
        let dot = dotVec.wrappedSum()
        let normA = normAVec.wrappedSum()
        let normB = normBVec.wrappedSum()
        guard normA > 0, normB > 0 else { return nil }
        return Double(dot) / sqrt(Double(normA) * Double(normB))
    }
}

/// D119 EmbedKey derivation.
public enum EmbedKey {
    public static let chunkerVersion = "turn-1"
    public static let recipeVersion = "r2"

    /// Lowercase hex SHA-256 of UTF-8 LF-joined fields without trailing LF:
    /// `payloadSHA256`, `modelRevision`, `chunkerVersion`, `recipeVersion`.
    public static func compute(
        payloadSHA256: String,
        modelRevision: String,
        chunkerVersion: String = chunkerVersion,
        recipeVersion: String = recipeVersion
    ) -> String {
        compute(fields: [payloadSHA256, modelRevision, chunkerVersion, recipeVersion])
    }

    public static func compute(fields: [String]) -> String {
        let joined = fields.joined(separator: "\n")
        return SHA256.hash(data: Data(joined.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Deterministic SHA-256 of the source transcript payload bytes (words, original speaker IDs, timing).
    public static func payloadSHA256(for items: [LibraryTranscriptItem]) -> String {
        var hasher = SHA256()
        var countLE = UInt64(items.count).littleEndian
        withUnsafeBytes(of: &countLE) { hasher.update(bufferPointer: $0) }
        for item in items {
            var spkLen = UInt32(item.speaker.utf8.count).littleEndian
            withUnsafeBytes(of: &spkLen) { hasher.update(bufferPointer: $0) }
            hasher.update(data: Data(item.speaker.utf8))
            var startLE = item.startMs.littleEndian
            withUnsafeBytes(of: &startLE) { hasher.update(bufferPointer: $0) }
            var endLE = item.endMs.littleEndian
            withUnsafeBytes(of: &endLE) { hasher.update(bufferPointer: $0) }
            var txtLen = UInt32(item.text.utf8.count).littleEndian
            withUnsafeBytes(of: &txtLen) { hasher.update(bufferPointer: $0) }
            hasher.update(data: Data(item.text.utf8))
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

/// Exact reduced rational number for tie-free RRF (`k = 60`) score comparison.
public struct ExactRational: Sendable, Equatable, Hashable, Comparable, CustomStringConvertible {
    public let num: Int64
    public let den: Int64

    public static let zero = ExactRational(0, 1)

    public init(_ num: Int64, _ den: Int64) {
        precondition(den != 0, "Denominator must be non-zero")
        let sign: Int64 = den < 0 ? -1 : 1
        let n = num * sign
        let d = abs(den)
        let g = Self.gcd(abs(n), d)
        self.num = n / g
        self.den = d / g
    }

    public static func + (lhs: ExactRational, rhs: ExactRational) -> ExactRational {
        if lhs.num == 0 { return rhs }
        if rhs.num == 0 { return lhs }
        let g = gcd(lhs.den, rhs.den)
        let num = lhs.num * (rhs.den / g) + rhs.num * (lhs.den / g)
        let den = (lhs.den / g) * rhs.den
        return ExactRational(num, den)
    }

    public static func < (lhs: ExactRational, rhs: ExactRational) -> Bool {
        Int128(lhs.num) * Int128(rhs.den) < Int128(rhs.num) * Int128(lhs.den)
    }

    public var doubleValue: Double { Double(num) / Double(den) }

    public var description: String {
        den == 1 ? "\(num)" : "\(num)/\(den)"
    }

    private static func gcd(_ a: Int64, _ b: Int64) -> Int64 {
        var x = a
        var y = b
        while y != 0 {
            let t = x % y
            x = y
            y = t
        }
        return x == 0 ? 1 : x
    }
}

/// Speaker filter naming a current speaker in one recording (`{"recording_id": "...", "id": "..."}`).
public struct PassageSpeakerFilter: Sendable, Equatable, Hashable {
    public let recordingID: String
    public let id: String

    public init(recordingID: String, id: String) {
        self.recordingID = recordingID
        self.id = id
    }
}

/// Filters for `search_passages(query, speaker?, date_from?, date_to?, recording_id?)`.
public struct PassageSearchFilters: Sendable, Equatable {
    public var speaker: PassageSpeakerFilter?
    public var dateFrom: String?
    public var dateTo: String?
    public var recordingID: String?

    public init(
        speaker: PassageSpeakerFilter? = nil,
        dateFrom: String? = nil,
        dateTo: String? = nil,
        recordingID: String? = nil
    ) {
        self.speaker = speaker
        self.dateFrom = dateFrom
        self.dateTo = dateTo
        self.recordingID = recordingID
    }
}

/// Current speaker metadata snapshot used for query-time D24 merge replay and background exclusion.
public struct SemanticMeetingMetadata: Sendable, Equatable {
    public struct Speaker: Sendable, Equatable {
        public let id: String
        public let background: Bool

        public init(id: String, background: Bool = false) {
            self.id = id
            self.background = background
        }
    }

    public let speakers: [Speaker]
    public let speakerMerges: [SpeakerMerges.Entry]

    public init(speakers: [Speaker], speakerMerges: [SpeakerMerges.Entry] = []) {
        self.speakers = speakers
        self.speakerMerges = speakerMerges
    }
}

/// Candidate passage row for D119 hybrid RRF fusion.
public struct SemanticCandidateRow: Sendable, Equatable {
    public let recordingID: String
    public let ordinal: Int
    public let speaker: String
    public let date: String?
    public let lexicalScore: Double?
    public let denseScore: Double?
    public let visible: Bool

    public init(
        recordingID: String,
        ordinal: Int,
        speaker: String,
        date: String?,
        lexicalScore: Double?,
        denseScore: Double?,
        visible: Bool
    ) {
        self.recordingID = recordingID
        self.ordinal = ordinal
        self.speaker = speaker
        self.date = date
        self.lexicalScore = lexicalScore
        self.denseScore = denseScore
        self.visible = visible
    }
}

/// Fused passage ranking output from `SemanticFusion.search`.
public struct SemanticFusedMatch: Sendable, Equatable {
    public let recordingID: String
    public let ordinal: Int
    public let score: ExactRational

    public init(recordingID: String, ordinal: Int, score: ExactRational) {
        self.recordingID = recordingID
        self.ordinal = ordinal
        self.score = score
    }
}

/// D119 Hybrid RRF (`k = 60`) filtering, speaker merge replay, and fusion.
public enum SemanticFusion {
    public static let rrfK: Int64 = 60

    /// Replays D24 ordered `speakerMerges`, resolving chains to their final target and
    /// ignoring unknown or cyclic entries.
    public static func resolveSpeakers(_ metadata: SemanticMeetingMetadata) -> [String: String] {
        var parents = Dictionary(uniqueKeysWithValues: metadata.speakers.map { ($0.id, $0.id) })

        func resolve(_ speaker: String) -> String {
            var current = speaker
            while let next = parents[current], next != current {
                if let grand = parents[next] { parents[current] = grand }
                current = parents[current] ?? next
            }
            return current
        }

        for merge in metadata.speakerMerges {
            guard parents[merge.from] != nil, parents[merge.into] != nil else { continue }
            if merge.from == resolve(merge.from) {
                let target = resolve(merge.into)
                if target != merge.from {
                    parents[merge.from] = target
                }
            }
        }

        return Dictionary(uniqueKeysWithValues: parents.keys.map { ($0, resolve($0)) })
    }

    /// Unsigned UTF-8 byte ascending comparison for recording IDs (D119 tie-breaking).
    @inline(__always)
    public static func recordingIDPrecedes(_ lhs: String, _ rhs: String) -> Bool {
        lhs.utf8.lexicographicallyPrecedes(rhs.utf8)
    }

    @inline(__always)
    public static func identityPrecedes(
        _ lhs: (recordingID: String, ordinal: Int),
        _ rhs: (recordingID: String, ordinal: Int)
    ) -> Bool {
        if lhs.recordingID != rhs.recordingID {
            return recordingIDPrecedes(lhs.recordingID, rhs.recordingID)
        }
        return lhs.ordinal < rhs.ordinal
    }

    public static func search(
        rows: [SemanticCandidateRow],
        query: String,
        filters: PassageSearchFilters = .init(),
        meetings: [String: SemanticMeetingMetadata],
        limit: Int? = nil
    ) -> [SemanticFusedMatch] {
        guard !PassageChunker.trimASCIIWhitespace(query).isEmpty else { return [] }
        if let from = filters.dateFrom, let to = filters.dateTo, from > to {
            return []
        }

        var resolvedByRecording: [String: [String: String]] = [:]
        var backgroundByRecording: [String: Set<String>] = [:]
        resolvedByRecording.reserveCapacity(meetings.count)
        backgroundByRecording.reserveCapacity(meetings.count)
        for (rid, meta) in meetings {
            resolvedByRecording[rid] = resolveSpeakers(meta)
            backgroundByRecording[rid] = Set(meta.speakers.filter(\.background).map(\.id))
        }

        let candidates = rows.filter { row in
            guard row.visible else { return false }
            let rid = row.recordingID
            let resolvedSpeaker = resolvedByRecording[rid]?[row.speaker] ?? row.speaker
            if backgroundByRecording[rid]?.contains(resolvedSpeaker) == true {
                return false
            }
            if let spkFilter = filters.speaker {
                guard spkFilter.recordingID == rid && spkFilter.id == resolvedSpeaker else { return false }
            }
            if let recFilter = filters.recordingID {
                guard rid == recFilter else { return false }
            }
            if let from = filters.dateFrom {
                guard let date = row.date, !date.isEmpty, date >= from else { return false }
            }
            if let to = filters.dateTo {
                guard let date = row.date, !date.isEmpty, date <= to else { return false }
            }
            return true
        }

        struct Key: Hashable {
            let recordingID: String
            let ordinal: Int
        }

        var scores: [Key: ExactRational] = [:]

        let lexicalRanked = candidates
            .filter { $0.lexicalScore != nil }
            .sorted { a, b in
                let sa = a.lexicalScore!, sb = b.lexicalScore!
                if sa != sb { return sa > sb }
                return identityPrecedes((a.recordingID, a.ordinal), (b.recordingID, b.ordinal))
            }
        for (idx, row) in lexicalRanked.enumerated() {
            let key = Key(recordingID: row.recordingID, ordinal: row.ordinal)
            let contribution = ExactRational(1, rrfK + Int64(idx + 1))
            scores[key] = (scores[key] ?? .zero) + contribution
        }

        let denseRanked = candidates
            .filter { $0.denseScore != nil }
            .sorted { a, b in
                let sa = a.denseScore!, sb = b.denseScore!
                if sa != sb { return sa > sb }
                return identityPrecedes((a.recordingID, a.ordinal), (b.recordingID, b.ordinal))
            }
        for (idx, row) in denseRanked.enumerated() {
            let key = Key(recordingID: row.recordingID, ordinal: row.ordinal)
            let contribution = ExactRational(1, rrfK + Int64(idx + 1))
            scores[key] = (scores[key] ?? .zero) + contribution
        }

        var fused = scores.map { SemanticFusedMatch(recordingID: $0.key.recordingID, ordinal: $0.key.ordinal, score: $0.value) }
        fused.sort { a, b in
            if a.score != b.score { return a.score > b.score }
            return identityPrecedes((a.recordingID, a.ordinal), (b.recordingID, b.ordinal))
        }

        if let limit {
            return Array(fused.prefix(max(0, limit)))
        }
        return fused
    }
}
