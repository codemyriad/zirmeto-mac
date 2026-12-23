// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import ZirmetoLibrary

/// D119 (`turn-1`) single-speaker passage extracted from raw `cassini.words.v1` items.
public struct SemanticPassage: Sendable, Equatable {
    public let recordingID: String
    public let ordinal: Int
    /// Original speaker ID from `cassini.words.v1` before `speakerMerges`.
    public let speaker: String
    /// Contributing source turn IDs (singleton `[turnID]` under `turn-1`).
    public let turns: [Int]
    /// Zero-based flat `items[]` indices of retained words.
    public let positions: [Int]
    public let text: String
    public let startMs: Int64
    public let endMs: Int64
    /// True when the passage fits within the 120-word and 512-token budgets.
    public let dense: Bool

    public init(
        recordingID: String,
        ordinal: Int,
        speaker: String,
        turns: [Int],
        positions: [Int],
        text: String,
        startMs: Int64,
        endMs: Int64,
        dense: Bool
    ) {
        self.recordingID = recordingID
        self.ordinal = ordinal
        self.speaker = speaker
        self.turns = turns
        self.positions = positions
        self.text = text
        self.startMs = startMs
        self.endMs = endMs
        self.dense = dense
    }
}

/// Raw word input for `turn-1` passage extraction.
public struct PassageWordInput: Sendable, Equatable {
    public let speaker: String
    public let startMs: Int64
    public let endMs: Int64
    public let text: String

    public init(speaker: String, startMs: Int64, endMs: Int64, text: String) {
        self.speaker = speaker
        self.startMs = startMs
        self.endMs = endMs
        self.text = text
    }

    public init(_ item: LibraryTranscriptItem) {
        self.speaker = item.speaker
        self.startMs = item.startMs
        self.endMs = item.endMs
        self.text = item.text
    }
}

/// D119 (`turn-1`) passage chunker.
///
/// Operates in file order over raw `cassini.words.v1` items using original speaker IDs
/// and spoken words only (never synthetic `(Name:` chip labels, BUG-CLASSES #9).
public enum PassageChunker {
    public static let maxWordsPerPassage = 120
    public static let maxTokensPerPassage = 512
    public static let pauseSplitThresholdMs: Int64 = 2000

    /// Trims only ASCII whitespace (`" \t\r\n\v\f"`) as specified by D119.
    public static func trimASCIIWhitespace(_ text: String) -> String {
        let bytes = Array(text.utf8)
        var start = 0
        var end = bytes.count
        while start < end && isASCIIWhitespace(bytes[start]) { start += 1 }
        while end > start && isASCIIWhitespace(bytes[end - 1]) { end -= 1 }
        if start == 0 && end == bytes.count { return text }
        if start >= end { return "" }
        return String(decoding: bytes[start..<end], as: UTF8.self)
    }

    @inline(__always)
    private static func isASCIIWhitespace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D || byte == 0x0B || byte == 0x0C
    }

    private static func endsWithSentenceBoundary(_ text: String) -> Bool {
        guard let last = text.unicodeScalars.last else { return false }
        switch last {
        case ".", "!", "?", "\u{3002}", "\u{FF01}", "\u{FF1F}":
            return true
        default:
            return false
        }
    }

    private struct RetainedWord {
        let text: String
        let startMs: Int64
        let endMs: Int64
        let index: Int
        let turnID: Int
    }

    /// Extracts `turn-1` passages from `LibraryTranscriptItem`s.
    /// `tokenCount` receives the passage text (space-joined retained words) and must return
    /// the total prompt-inclusive token count (BOS + prompt prefix + passage + EOS).
    public static func chunk(
        recordingID: String,
        items: [LibraryTranscriptItem]?,
        tokenCount: (String) -> Int
    ) -> [SemanticPassage] {
        guard let items, !items.isEmpty else { return [] }
        return chunk(recordingID: recordingID, items: items.map(PassageWordInput.init), tokenCount: tokenCount)
    }

    /// Extracts `turn-1` passages from raw `PassageWordInput`s.
    public static func chunk(
        recordingID: String,
        items: [PassageWordInput]?,
        tokenCount: (String) -> Int
    ) -> [SemanticPassage] {
        guard let items, !items.isEmpty else { return [] }

        var passages: [SemanticPassage] = []

        func joinedText(_ words: [RetainedWord], _ range: Range<Int>) -> String {
            if range.count == 1 { return words[range.lowerBound].text }
            var result = ""
            var totalUTF8 = range.count - 1
            for i in range { totalUTF8 += words[i].text.utf8.count }
            result.reserveCapacity(totalUTF8)
            for i in range {
                if i > range.lowerBound { result.append(" ") }
                result.append(words[i].text)
            }
            return result
        }

        func fits(_ words: [RetainedWord], _ range: Range<Int>) -> Bool {
            guard range.count <= maxWordsPerPassage else { return false }
            return tokenCount(joinedText(words, range)) <= maxTokensPerPassage
        }

        func emit(speaker: String, words: [RetainedWord], range: Range<Int>, dense: Bool) {
            let slice = words[range]
            var minStart = slice[range.lowerBound].startMs
            var maxEnd = slice[range.lowerBound].endMs
            var turns: [Int] = []
            var positions: [Int] = []
            positions.reserveCapacity(range.count)
            for w in slice {
                if w.startMs < minStart { minStart = w.startMs }
                if w.endMs > maxEnd { maxEnd = w.endMs }
                if turns.last != w.turnID && !turns.contains(w.turnID) {
                    turns.append(w.turnID)
                }
                positions.append(w.index)
            }
            passages.append(SemanticPassage(
                recordingID: recordingID,
                ordinal: passages.count,
                speaker: speaker,
                turns: turns,
                positions: positions,
                text: joinedText(words, range),
                startMs: minStart,
                endMs: maxEnd,
                dense: dense
            ))
        }

        func partition(speaker: String, words: [RetainedWord]) {
            var first = 0
            while first < words.count {
                let maxEnd = min(words.count, first + maxWordsPerPassage)
                let stop: Int
                if !fits(words, first..<(first + 1)) {
                    stop = first
                } else if fits(words, first..<maxEnd) {
                    stop = maxEnd
                } else {
                    // Binary search for the largest fitting prefix in [first + 1, maxEnd - 1].
                    var lo = first + 1
                    var hi = maxEnd - 1
                    while lo < hi {
                        let mid = (lo + hi + 1) / 2
                        if fits(words, first..<mid) {
                            lo = mid
                        } else {
                            hi = mid - 1
                        }
                    }
                    stop = lo
                }

                let cut: Int
                let dense: Bool
                if stop == words.count {
                    cut = words.count
                    dense = true
                } else {
                    var boundary: Int? = nil
                    if stop > first {
                        var candidate = stop
                        while candidate > first {
                            if endsWithSentenceBoundary(words[candidate - 1].text)
                                || words[candidate].startMs - words[candidate - 1].endMs >= pauseSplitThresholdMs {
                                boundary = candidate
                                break
                            }
                            candidate -= 1
                        }
                    }
                    cut = boundary ?? max(stop, first + 1)
                    dense = stop > first && cut <= stop
                }

                emit(speaker: speaker, words: words, range: first..<cut, dense: dense)
                first = cut
            }
        }

        var index = 0
        while index < items.count {
            let speaker = items[index].speaker
            let turnID = index
            var group: [RetainedWord] = []
            var maxEnd: Int64? = nil

            while index < items.count && items[index].speaker == speaker {
                let item = items[index]
                let trimmed = trimASCIIWhitespace(item.text)
                if !trimmed.isEmpty {
                    if let previousEnd = maxEnd, item.startMs - previousEnd > pauseSplitThresholdMs {
                        partition(speaker: speaker, words: group)
                        group.removeAll(keepingCapacity: true)
                        maxEnd = nil
                    }
                    group.append(RetainedWord(
                        text: trimmed,
                        startMs: item.startMs,
                        endMs: item.endMs,
                        index: index,
                        turnID: turnID
                    ))
                    maxEnd = maxEnd.map { max($0, item.endMs) } ?? item.endMs
                }
                index += 1
            }

            if !group.isEmpty {
                partition(speaker: speaker, words: group)
            }
        }

        return passages
    }
}
