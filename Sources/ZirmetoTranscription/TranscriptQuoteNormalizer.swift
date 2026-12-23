// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import ZirmetoLibrary

/// Write-time D47 / D38.5 straight-quote normalization (`contract/TRANSCRIPTION-PARITY.md` §4.3).
///
/// Within each consecutive run of one `speaker` id:
/// - Straight double quotes (`"`, U+0022) pair in reading order: odd occurrences become `“` (U+201C),
///   even occurrences become `”` (U+201D).
/// - Pairing never crosses a speaker boundary.
/// - If a speaker run has an odd number of straight double quotes, the final unpaired `"` is removed.
/// - If removing an orphan quote leaves an item empty or whitespace-only, that item is dropped.
/// - Existing curly quotes (`“`, `”`, `‘`, `’`) and apostrophes (`'`) remain verbatim.
public enum TranscriptQuoteNormalizer {
    public static func normalize(_ items: [LibraryTranscriptItem]) -> [LibraryTranscriptItem] {
        guard !items.isEmpty else { return [] }
        // Fast path: if no item contains ASCII straight double quote '"', return unchanged in O(N).
        guard items.contains(where: { $0.text.utf8.contains(0x22) }) else {
            return items
        }

        var output: [LibraryTranscriptItem] = []
        output.reserveCapacity(items.count)

        let count = items.count
        var index = 0
        while index < count {
            let speaker = items[index].speaker
            var runEnd = index + 1
            while runEnd < count && items[runEnd].speaker == speaker {
                runEnd += 1
            }

            var totalQuotes = 0
            for k in index..<runEnd {
                for byte in items[k].text.utf8 where byte == 0x22 {
                    totalQuotes += 1
                }
            }

            if totalQuotes == 0 {
                output.append(contentsOf: items[index..<runEnd])
                index = runEnd
                continue
            }

            let pairedLimit = totalQuotes - (totalQuotes & 1)
            var seen = 0
            for k in index..<runEnd {
                let item = items[k]
                if !item.text.utf8.contains(0x22) {
                    output.append(item)
                    continue
                }
                var rebuilt = String()
                rebuilt.reserveCapacity(item.text.utf8.count + 4)
                for scalar in item.text.unicodeScalars {
                    if scalar == "\"" {
                        seen += 1
                        if seen <= pairedLimit {
                            rebuilt.unicodeScalars.append(seen & 1 == 1 ? "\u{201C}" : "\u{201D}")
                        }
                    } else {
                        rebuilt.unicodeScalars.append(scalar)
                    }
                }
                let trimmed = rebuilt.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    output.append(LibraryTranscriptItem(
                        speaker: item.speaker,
                        startMs: item.startMs,
                        endMs: item.endMs,
                        text: trimmed
                    ))
                }
            }
            index = runEnd
        }

        return output
    }
}
