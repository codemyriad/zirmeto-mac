// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Darwin
import ZirmetoKit

/// D116 (D-1289): a portable marked moment in a meeting's timeline.
public struct MeetingMoment: Equatable, Hashable, Sendable, Identifiable {
    public var id: String
    public var atMs: Int64
    public var label: String?

    public init(id: String, atMs: Int64, label: String? = nil) {
        self.id = id
        self.atMs = atMs
        self.label = label
    }
}

/// D116 (D-1289): normalization, deduplication, persistence, and preview helpers for marked moments.
public enum MeetingMoments {
    public static let dedupeWindowMs: Int64 = 1000
    public static let maxItems = 10_000

    /// Readers treat absent, empty/whitespace-only, and legacy iOS placeholder labels
    /// ("Marked moment", "Moment at m:ss", "Moment at h:mm:ss") as no label.
    public static func normalizedLabel(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if raw == "Marked moment" || isLegacyTimestampLabel(raw) { return nil }
        return raw
    }

    /// Pure non-regex check for legacy iOS default labels: "Moment at m:ss" or "Moment at h:mm:ss".
    public static func isLegacyTimestampLabel(_ value: String) -> Bool {
        let prefix = "Moment at "
        guard value.hasPrefix(prefix) else { return false }
        let rest = value.dropFirst(prefix.count)
        let parts = rest.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2 || parts.count == 3 else { return false }
        guard parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy { $0.isASCII && $0.isNumber } }) else { return false }
        if parts.count == 2 {
            return parts[1].count == 2
        } else {
            return parts[1].count == 2 && parts[2].count == 2
        }
    }

    /// Pure in-memory insert following D116: ascending by `atMs` (preserving tie order),
    /// 1 s dedupe window (`|existing.atMs - atMs| < 1000`), and normalized label.
    public static func mark(
        in moments: [MeetingMoment],
        atMs: Int64,
        id: String = UUID().uuidString.lowercased(),
        label: String? = nil
    ) -> (moments: [MeetingMoment], added: Bool) {
        let clamped = max(0, min(atMs, AppMetadata.safe))
        if moments.contains(where: { distance($0.atMs, clamped) < dedupeWindowMs }) {
            return (moments, false)
        }
        guard moments.count < maxItems else { return (moments, false) }
        var updated = moments
        let entry = MeetingMoment(id: id, atMs: clamped, label: normalizedLabel(label))
        let insertIndex = updated.firstIndex { $0.atMs > clamped } ?? updated.endIndex
        updated.insert(entry, at: insertIndex)
        return (updated, true)
    }

    /// Pure in-memory remove keying by `id`.
    public static func remove(id: String, from moments: [MeetingMoment]) -> [MeetingMoment] {
        moments.filter { $0.id != id }
    }

    /// Reads raw moments from `x["codemyriad.io"]`, preferring `meeting.moments` and falling back
    /// to pre-D116 `passthrough.moments` when `meeting.moments` is absent.
    public static func read(from namespace: JSON?) -> [JSON]? {
        guard namespace?["schema"]?.int == 1 else { return nil }
        if let meetingMoments = namespace?["meeting"]?["moments"]?.array {
            return meetingMoments
        }
        if let passthroughMoments = namespace?["passthrough"]?["moments"]?.array {
            return passthroughMoments
        }
        return nil
    }

    /// Normalizes a JSON array of moments for D116 writers:
    /// - preserves unknown fields on each object verbatim
    /// - assigns a UUID `id` when missing or empty
    /// - removes legacy placeholder or whitespace-only `label`
    /// - sorts ascending by `atMs` preserving existing order on ties
    public static func normalizedJSONArray(
        _ rawMoments: [JSON],
        makeID: () -> String = { UUID().uuidString.lowercased() }
    ) -> [JSON] {
        var entries: [(offset: Int, atMs: Int64, value: JSON)] = []
        entries.reserveCapacity(min(rawMoments.count, maxItems))
        for (offset, item) in rawMoments.enumerated() {
            guard let object = item.object,
                  let atMsInt = item["atMs"]?.int else { continue }
            let atMs = Int64(atMsInt)
            guard (0...AppMetadata.safe).contains(atMs) else { continue }
            var pairs: [(String, JSON)] = []
            pairs.reserveCapacity(object.count + 1)
            let existingID = item["id"]?.string
            let hasValidID = existingID.map { !$0.isEmpty && $0.unicodeScalars.count <= 256 } ?? false
            if !hasValidID {
                pairs.append(("id", .string(makeID())))
            }
            for (key, value) in object {
                if key == "id" {
                    if hasValidID { pairs.append((key, value)) }
                    continue
                }
                if key == "label" {
                    if let rawLabel = value.string,
                       rawLabel.unicodeScalars.count <= 500,
                       let cleaned = normalizedLabel(rawLabel) {
                        pairs.append((key, .string(cleaned)))
                    }
                    continue
                }
                pairs.append((key, value))
            }
            entries.append((offset, atMs, .object(pairs)))
            if entries.count == maxItems { break }
        }
        entries.sort { lhs, rhs in
            lhs.atMs == rhs.atMs ? lhs.offset < rhs.offset : lhs.atMs < rhs.atMs
        }
        return entries.map(\.value)
    }

    /// Decodes read-only in-memory moments from a JSON array (e.g. external `.opus` files).
    public static func decodedMoments(from rawMoments: [JSON]) -> [MeetingMoment] {
        var entries: [(offset: Int, moment: MeetingMoment)] = []
        entries.reserveCapacity(min(rawMoments.count, maxItems))
        for (offset, item) in rawMoments.enumerated() {
            guard let atMsInt = item["atMs"]?.int else { continue }
            let atMs = Int64(atMsInt)
            guard (0...AppMetadata.safe).contains(atMs) else { continue }
            let rawID = item["id"]?.string
            let id = (rawID?.isEmpty == false) ? rawID! : "missing-\(offset)-\(atMs)"
            let label = normalizedLabel(item["label"]?.string)
            entries.append((offset, MeetingMoment(id: id, atMs: atMs, label: label)))
            if entries.count == maxItems { break }
        }
        entries.sort { lhs, rhs in
            lhs.moment.atMs == rhs.moment.atMs ? lhs.offset < rhs.offset : lhs.moment.atMs < rhs.moment.atMs
        }
        return entries.map(\.moment)
    }

    /// Extracts and normalizes moments from `x["codemyriad.io"]` for `meeting.json` import.
    /// Returns `nil` when absent so absence is preserved.
    public static func importedMoments(
        from namespace: JSON?,
        makeID: () -> String = { UUID().uuidString.lowercased() }
    ) -> [[String: Any]]? {
        guard let raw = read(from: namespace) else { return nil }
        let normalized = normalizedJSONArray(raw, makeID: makeID)
        guard let data = try? JSON.array(normalized).encoded(maximumBytes: MeetingMetadataLimit.bytes),
              let array = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            return nil
        }
        return array
    }

    /// Convenience overload resolving the meeting UUID from the folder name (`Recording-<uuid>` / `Received-<uuid>`).
    @discardableResult
    public static func mark(
        atMs: Int64,
        in directory: URL,
        momentID: String = UUID().uuidString.lowercased(),
        label: String? = nil,
        makeID: () -> String = { UUID().uuidString.lowercased() }
    ) throws -> (moments: [MeetingMoment], added: Bool) {
        guard let id = LibraryScanner.identity(directory.lastPathComponent)?.0 else {
            throw MetadataError.invalid
        }
        return try mark(atMs: atMs, in: directory, id: id, momentID: momentID, label: label, makeID: makeID)
    }

    /// Persists a newly marked moment into `meeting.json` under the folder lock.
    /// Skips writing (and keeps revision unchanged) if an existing moment is within 1 s.
    /// For pre-D116 received meetings whose `meeting.json` has no `moments` key yet,
    /// hydrates absent local moments from the trusted `original.opus` before editing
    /// (preserving explicit `[]` as intentional deletion).
    @discardableResult
    public static func mark(
        atMs: Int64,
        in directory: URL,
        id meetingID: UUID,
        momentID: String = UUID().uuidString.lowercased(),
        label: String? = nil,
        makeID: () -> String = { UUID().uuidString.lowercased() }
    ) throws -> (moments: [MeetingMoment], added: Bool) {
        let clamped = max(0, min(atMs, AppMetadata.safe))
        var resultMoments: [MeetingMoment] = []
        var wasAdded = false
        try MeetingMetadataWriter(directory: directory, id: meetingID).transaction(skippingUnchanged: true) { document in
            let existingEntries = resolvedEntries(from: document, in: directory) ?? []
            let existing = existingEntries.map(\.dictionary)
            let existingTimes = existing.compactMap { ($0["atMs"] as? NSNumber)?.int64Value }
            if existingTimes.contains(where: { distance($0, clamped) < dedupeWindowMs }) || existing.count >= maxItems {
                resultMoments = decodeEntries(existingEntries)
                wasAdded = false
                return
            }
            var updated = normalizeDictionaries(existing, makeID: makeID)
            var entry: [String: Any] = ["id": momentID, "atMs": clamped]
            if let cleaned = normalizedLabel(label), cleaned.unicodeScalars.count <= 500 {
                entry["label"] = cleaned
            }
            updated.append(entry)
            updated = sortDictionaries(updated)
            document["moments"] = updated
            resultMoments = decodeDictionaries(updated)
            wasAdded = true
        }
        return (resultMoments, wasAdded)
    }

    /// Removes a marked moment by `id` (or scanner-assigned legacy `missing-<offset>-<atMs>`
    /// identity) from `meeting.json` under the folder lock.
    /// Hydrates absent local moments from the trusted `original.opus` for pre-D116 received
    /// meetings, persists UUIDs for remaining entries, and records explicit `[]` (received)
    /// or removes the `moments` key (own) when the last moment is deleted.
    @discardableResult
    public static func remove(
        momentID: String,
        in directory: URL,
        id meetingID: UUID,
        makeID: () -> String = { UUID().uuidString.lowercased() }
    ) throws -> [MeetingMoment] {
        var resultMoments: [MeetingMoment] = []
        try MeetingMetadataWriter(directory: directory, id: meetingID).transaction(skippingUnchanged: true) { document in
            guard let existingEntries = resolvedEntries(from: document, in: directory) else {
                resultMoments = []
                return
            }
            let filtered = existingEntries.filter { entry in
                effectiveID(for: entry.dictionary, offset: entry.offset) != momentID
            }
            guard filtered.count != existingEntries.count else {
                resultMoments = decodeEntries(existingEntries)
                return
            }
            if filtered.isEmpty {
                if document["received"] is [String: Any] {
                    document["moments"] = []
                } else {
                    document.removeValue(forKey: "moments")
                }
                resultMoments = []
            } else {
                let normalized = sortDictionaries(normalizeDictionaries(filtered.map(\.dictionary), makeID: makeID))
                document["moments"] = normalized
                resultMoments = decodeDictionaries(normalized)
            }
        }
        return resultMoments
    }

    /// Precomputed 1-line preview index for O(log N) per-moment lookup on long transcripts (D87 #1, #4, #6, #10).
    public struct PreviewIndex: Sendable {
        private struct WordAnchor: Sendable {
            let startMs: Int64
            let endMs: Int64
            let turnIndex: Int
            let wordIndex: Int
        }
        private struct TurnData: Sendable {
            let speaker: String
            let words: [String]
        }
        private let anchors: [WordAnchor]
        private let turns: [TurnData]

        public init(turns: [MeetingPresentation.Turn], names: [String: String], excluding background: Set<String> = []) {
            var builtTurns: [TurnData] = []
            var builtAnchors: [WordAnchor] = []
            builtTurns.reserveCapacity(turns.count)
            for turn in turns where !background.contains(turn.speaker) {
                let turnIndex = builtTurns.count
                let speakerName = names[turn.speaker] ?? ""
                builtTurns.append(TurnData(speaker: speakerName, words: turn.items.map(\.text)))
                for (wordIndex, item) in turn.items.enumerated() where item.endMs > item.startMs {
                    builtAnchors.append(WordAnchor(startMs: item.startMs, endMs: item.endMs, turnIndex: turnIndex, wordIndex: wordIndex))
                }
            }
            builtAnchors.sort { lhs, rhs in
                if lhs.startMs != rhs.startMs { return lhs.startMs < rhs.startMs }
                if lhs.turnIndex != rhs.turnIndex { return lhs.turnIndex < rhs.turnIndex }
                return lhs.wordIndex < rhs.wordIndex
            }
            self.turns = builtTurns
            self.anchors = builtAnchors
        }

        public func preview(for moment: MeetingMoment, maxWords: Int = 18) -> (speaker: String?, text: String)? {
            if let label = MeetingMoments.normalizedLabel(moment.label) {
                return (nil, label)
            }
            guard !anchors.isEmpty else { return nil }
            let target = moment.atMs
            // Binary search for the first anchor with startMs > target.
            var low = 0
            var high = anchors.count
            while low < high {
                let mid = low + (high - low) / 2
                if anchors[mid].startMs <= target {
                    low = mid + 1
                } else {
                    high = mid
                }
            }
            // Check backwards from low - 1 for a sounding word (startMs <= target < endMs).
            var chosen: WordAnchor?
            if low > 0 {
                // Scan a small window back in case an earlier longer word overlaps target.
                var probe = low - 1
                var steps = 0
                while probe >= 0 && steps < 32 {
                    let candidate = anchors[probe]
                    if candidate.startMs <= target && target < candidate.endMs {
                        chosen = candidate
                        break
                    }
                    if target - candidate.startMs > 60_000 { break }
                    probe -= 1
                    steps += 1
                }
            }
            // Otherwise prefer the nearest upcoming word (at `low`), or the final past word (`low - 1`).
            if chosen == nil {
                if low < anchors.count {
                    chosen = anchors[low]
                } else if low > 0 {
                    chosen = anchors[low - 1]
                }
            }
            guard let anchor = chosen else { return nil }
            let turn = turns[anchor.turnIndex]
            let sliceEnd = min(turn.words.count, anchor.wordIndex + maxWords)
            let snippet = turn.words[anchor.wordIndex..<sliceEnd].joined(separator: " ")
            guard !snippet.isEmpty else { return nil }
            return (turn.speaker.isEmpty ? nil : turn.speaker, snippet)
        }
    }

    private static func resolvedEntries(
        from document: [String: Any],
        in directory: URL
    ) -> [(offset: Int, dictionary: [String: Any])]? {
        if let stored = document["moments"] as? [[String: Any]] {
            return stored.enumerated().map { ($0.offset, $0.element) }
        }
        return hydratedOriginalMoments(from: document, in: directory)
    }

    private static func hydratedOriginalMoments(
        from document: [String: Any],
        in directory: URL
    ) -> [(offset: Int, dictionary: [String: Any])]? {
        guard let received = document["received"] as? [String: Any],
              let originalName = received["originalName"] as? String,
              let url = try? safeFile(originalName, in: directory),
              let (fd, _) = try? openRegular(url) else {
            return nil
        }
        defer { Darwin.close(fd) }
        guard let data = try? regularData(fd),
              let file = try? ZirmetoReader.read(data),
              file.state == .ok,
              let rawMoments = read(from: file.manifest?.raw["x"]?["codemyriad.io"]) else {
            return nil
        }
        var hydrated: [(offset: Int, dictionary: [String: Any])] = []
        hydrated.reserveCapacity(min(rawMoments.count, maxItems))
        for (offset, item) in rawMoments.enumerated() {
            guard item.object != nil,
                  let atMsInt = item["atMs"]?.int else { continue }
            let atMs = Int64(atMsInt)
            guard (0...AppMetadata.safe).contains(atMs) else { continue }
            guard let encoded = try? item.encoded(maximumBytes: MeetingMetadataLimit.bytes),
                  let dict = try? JSONSerialization.jsonObject(with: encoded) as? [String: Any] else { continue }
            hydrated.append((offset, dict))
            if hydrated.count == maxItems { break }
        }
        return hydrated
    }

    private static func effectiveID(for item: [String: Any], offset: Int) -> String? {
        if let rawID = item["id"] as? String, !rawID.isEmpty {
            return rawID
        }
        guard let atMs = (item["atMs"] as? NSNumber)?.int64Value else { return nil }
        return "missing-\(offset)-\(atMs)"
    }

    private static func distance(_ a: Int64, _ b: Int64) -> Int64 {
        a >= b ? a - b : b - a
    }

    private static func normalizeDictionaries(_ items: [[String: Any]], makeID: () -> String) -> [[String: Any]] {
        items.map { item in
            var copy = item
            let rawID = copy["id"] as? String
            if rawID == nil || rawID!.isEmpty || rawID!.unicodeScalars.count > 256 {
                copy["id"] = makeID()
            }
            if let rawLabel = copy["label"] as? String {
                if rawLabel.unicodeScalars.count <= 500, let cleaned = normalizedLabel(rawLabel) {
                    copy["label"] = cleaned
                } else {
                    copy.removeValue(forKey: "label")
                }
            } else if copy["label"] != nil {
                copy.removeValue(forKey: "label")
            }
            return copy
        }
    }

    private static func sortDictionaries(_ items: [[String: Any]]) -> [[String: Any]] {
        items.enumerated().sorted { lhs, rhs in
            let l = (lhs.element["atMs"] as? NSNumber)?.int64Value ?? 0
            let r = (rhs.element["atMs"] as? NSNumber)?.int64Value ?? 0
            return l == r ? lhs.offset < rhs.offset : l < r
        }.map(\.element)
    }

    private static func decodeDictionaries(_ items: [[String: Any]]) -> [MeetingMoment] {
        decodeEntries(items.enumerated().map { ($0.offset, $0.element) })
    }

    private static func decodeEntries(_ items: [(offset: Int, dictionary: [String: Any])]) -> [MeetingMoment] {
        var entries: [(Int, MeetingMoment)] = []
        entries.reserveCapacity(items.count)
        for (offset, item) in items {
            guard let atMs = (item["atMs"] as? NSNumber)?.int64Value,
                  let id = effectiveID(for: item, offset: offset) else { continue }
            let label = normalizedLabel(item["label"] as? String)
            entries.append((offset, MeetingMoment(id: id, atMs: atMs, label: label)))
        }
        entries.sort { lhs, rhs in
            lhs.1.atMs == rhs.1.atMs ? lhs.0 < rhs.0 : lhs.1.atMs < rhs.1.atMs
        }
        return entries.map(\.1)
    }
}
