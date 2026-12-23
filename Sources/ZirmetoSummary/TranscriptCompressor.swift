// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// Deterministic decision-preserving transcript compressor ported from
/// `codemyriad/cassini-summary-llm` (`bin/transcript_compress.py`).
///
/// Preserves protected turns (questions, decisions, commitments, cancellations,
/// reversals, deadlines, dates, unlabeled/multi-line blocks, and replies to
/// decision/commitment cues), trims edge small-talk/fillers, ranks optional turns
/// by mean TF-IDF under the token budget, restores source order, and throws
/// `SummaryHarnessError.compressionBudgetExceeded` if required content alone
/// cannot fit inside the requested budget.
public enum TranscriptCompressor {
    public static let supportedLanguages: Set<String> = ["en", "it"]

    public struct Turn: Equatable, Sendable {
        public let index: Int
        public let prefix: String
        public let speaker: String
        public let body: String
        public let protected: Bool
        public let preferred: Bool
        public let replyToPrevious: Bool

        public init(
            index: Int,
            prefix: String,
            speaker: String,
            body: String,
            protected: Bool = false,
            preferred: Bool = false,
            replyToPrevious: Bool = false
        ) {
            self.index = index
            self.prefix = prefix
            self.speaker = speaker
            self.body = body
            self.protected = protected
            self.preferred = preferred
            self.replyToPrevious = replyToPrevious
        }

        public func render() -> String {
            prefix + body
        }
    }

    private static let fillers: Set<String> = [
        "um", "uh", "erm", "hmm", "uh huh", "mm hmm", "mhm",
    ]

    private static let smallTalk: Set<String> = [
        "hello", "hi", "hi everyone", "hello everyone", "good morning",
        "good afternoon", "thanks everyone", "see you", "bye", "goodbye",
    ]

    private static let edgeChat: Set<String> = smallTalk.union(fillers)

    private static let replies: Set<String> = [
        "yes", "no", "yep", "nope", "yeah", "sure", "okay", "ok", "right",
        "absolutely", "agreed", "correct", "uh huh", "mm hmm", "mhm", "sì", "certo",
    ]

    nonisolated(unsafe) private static let labelRegex = /^(\[(?:\d+:)?\d{1,2}:\d{2}\]\s*)?([\p{L}\p{N}_'’-]{1,40}(?: [A-ZÀ-Þ0-9][\p{L}\p{N}_'’-]{0,39}){0,2}):[ \t]+/
    nonisolated(unsafe) private static let questionRegex = /(?i)^(?:do|does|did|can|could|would|should|will|are|is|have|has|who|what|when|where|why|how)\b/
    nonisolated(unsafe) private static let strongCueRegex = #/(?i)[?？]|\b(?:decid\w*|decision\w*|agreed?|approv\w*|reject\w*|commit\w*|cancel\w*|abort\w*|revert\w*|rollback|roll back|revers\w*|postpon\w*|delay\w*|defer\w*|scrapp\w*|call(?:ed)? off|hold off|is off|action|owner|deadline|due|assign\w*|today|tomorrow|yesterday|next week|monday|tuesday|wednesday|thursday|friday|saturday|sunday|january|february|april|june|july|august|september|october|november|december|(?:may|march) \d{1,2}|\d{1,2} (?:may|march)|\d{1,4}[-/]\d{1,2}|deciso|decisione|concordato|approvato|annull\w*|rimand\w*|sospes\w*|scadenza|responsabile|entro|domani|lunedì|martedì|mercoledì|giovedì|venerdì|sabato|domenica)\b/#
    nonisolated(unsafe) private static let weakCueRegex = /(?i)\d|\b(?:will|shall|must|may|please|promise\w*|need to|going to|let['’]s)\b|['’]ll\b/
    nonisolated(unsafe) private static let stutterRegex = /(?i)\b(i think|we should|i mean|we need to|i|we|the|um|uh)(?:,?[ \t]+\1\b)+/
    nonisolated(unsafe) private static let parentheticalRegex = /(?i),[ \t]*you know,[ \t]*/
    nonisolated(unsafe) private static let inlineFillerRegex = /(?i)\b(?:um+|uh+(?![- ]huh\b)|erm)\b,?[ \t]*/

    private static func matchLabel(_ line: String) -> (prefix: String, speaker: String)? {
        guard let match = line.prefixMatch(of: labelRegex) else {
            return nil
        }
        return (String(match.0), String(match.2))
    }

    private static func isQuestionStart(_ body: String) -> Bool {
        body.prefixMatch(of: questionRegex) != nil
    }

    private static func matchesStrongCue(_ body: String) -> Bool {
        body.firstMatch(of: strongCueRegex) != nil
    }

    private static func matchesWeakCue(_ body: String) -> Bool {
        body.firstMatch(of: weakCueRegex) != nil
    }

    private static func cleanBodyDisfluencies(_ body: String) -> String {
        // Restrict repairs to common disfluencies. Repeated quantities, quoted names
        // and constructions such as "had had" or "very very" can be meaningful.
        let unstuttered = body.replacing(stutterRegex, with: { String($0.1) })
        // Keep lexical "you know" (e.g. "do you know") and affirmative "uh huh".
        let noParenthetical = unstuttered.replacing(parentheticalRegex, with: ", ")
        let cleaned = noParenthetical
            .replacing(inlineFillerRegex, with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // Retain a standalone hesitation until its exchange is classified.
        return extractWords(cleaned).isEmpty ? unstuttered : cleaned
    }

    /// Extract words matching Python `[^\W_]+(?:['’][^\W_]+)*` in linear time.
    static func extractWords(_ text: String) -> [String] {
        var words: [String] = []
        var current = ""
        let scalars = Array(text.unicodeScalars)
        var i = 0
        while i < scalars.count {
            let s = scalars[i]
            let isWord = CharacterSet.letters.contains(s) || CharacterSet.decimalDigits.contains(s)
            if isWord {
                current.unicodeScalars.append(s)
            } else if (s == "'" || s == "\u{2019}") && !current.isEmpty {
                if i + 1 < scalars.count {
                    let next = scalars[i + 1]
                    if CharacterSet.letters.contains(next) || CharacterSet.decimalDigits.contains(next) {
                        current.unicodeScalars.append(s)
                        i += 1
                        continue
                    }
                }
                words.append(current)
                current.removeAll(keepingCapacity: true)
            } else if !current.isEmpty {
                words.append(current)
                current.removeAll(keepingCapacity: true)
            }
            i += 1
        }
        if !current.isEmpty {
            words.append(current)
        }
        return words
    }

    public static func parseTurns(_ text: String) -> [Turn] {
        // Keep continuations attached to their attribution. Leave multi-line and
        // unlabeled blocks opaque, including timestamp-only VTT exports.
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        if normalized.isEmpty { return [] }
        let lines = normalized.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "\n" }).map(String.init)
        var turns: [Turn] = []
        var start = 0
        while start < lines.count {
            let label = matchLabel(lines[start])
            var end = start + 1
            while end < lines.count && matchLabel(lines[end]) == nil {
                end += 1
            }
            let prefix = label?.prefix ?? ""
            let firstBody = String(lines[start].dropFirst(prefix.count))
            let body: String
            if end > start + 1 {
                body = ([firstBody] + Array(lines[(start + 1)..<end])).joined(separator: "\n")
            } else {
                body = firstBody
            }
            turns.append(
                Turn(
                    index: turns.count,
                    prefix: prefix,
                    speaker: label?.speaker ?? "",
                    body: body,
                    protected: label == nil || end > start + 1
                )
            )
            start = end
        }
        return turns
    }

    public static func cleanTurns(_ turns: [Turn], trimSmallTalk: Bool = true) -> [Turn] {
        // Mark exchanges against original adjacency before deleting any turns.
        var marked: [Turn] = []
        marked.reserveCapacity(turns.count)
        var phrases: [String] = []
        phrases.reserveCapacity(turns.count)
        var previousCue = false

        for turn in turns {
            let body = turn.protected ? turn.body : cleanBodyDisfluencies(turn.body)
            let phrase = extractWords(body.lowercased()).joined(separator: " ")
            phrases.append(phrase)
            let strong = matchesStrongCue(body) || isQuestionStart(body)
            let preferred = matchesWeakCue(body)
            let reply = previousCue && replies.contains(phrase)
            marked.append(
                Turn(
                    index: turn.index,
                    prefix: turn.prefix,
                    speaker: turn.speaker,
                    body: body,
                    protected: turn.protected || strong,
                    preferred: preferred,
                    replyToPrevious: reply
                )
            )
            previousCue = strong || preferred
        }

        var edges = Set<Int>()
        if trimSmallTalk {
            for i in 0..<marked.count {
                if marked[i].protected || marked[i].replyToPrevious || !edgeChat.contains(phrases[i]) {
                    break
                }
                edges.insert(i)
            }
            for i in stride(from: marked.count - 1, through: 0, by: -1) {
                if marked[i].protected || marked[i].replyToPrevious || !edgeChat.contains(phrases[i]) {
                    break
                }
                edges.insert(i)
            }
        }

        var result: [Turn] = []
        result.reserveCapacity(marked.count)
        for (i, turn) in marked.enumerated() {
            if !(turn.protected || turn.replyToPrevious) && (edges.contains(i) || fillers.contains(phrases[i])) {
                continue
            }
            result.append(turn)
        }
        return result
    }

    public static func selectSalient(
        _ turns: [Turn],
        tokenBudget: Int,
        tokenCounter: (String) -> Int = TranscriptCompiler.estimateTokens
    ) -> [Turn] {
        var terms: [[String: Int]] = []
        terms.reserveCapacity(turns.count)
        var docFreq: [String: Int] = [:]

        for turn in turns {
            var counts: [String: Int] = [:]
            for word in extractWords(turn.body.lowercased()) {
                counts[word, default: 0] += 1
            }
            terms.append(counts)
            for word in counts.keys {
                docFreq[word, default: 0] += 1
            }
        }

        var idf: [String: Double] = [:]
        idf.reserveCapacity(docFreq.count)
        let numerator = Double(1 + turns.count)
        for (word, freq) in docFreq {
            idf[word] = 1.0 + log(numerator / Double(1 + freq))
        }

        var groups: [[Int]] = []
        for (i, turn) in turns.enumerated() {
            if turn.replyToPrevious, !groups.isEmpty {
                groups[groups.count - 1].append(i)
            } else {
                groups.append([i])
            }
        }

        struct RankedGroup {
            let notPreferred: Bool
            let negativeScore: Double
            let firstIndex: Int
            let indices: [Int]
            let tokens: Int
        }

        var kept = Set<Int>()
        var usedTokens = 0
        var ranked: [RankedGroup] = []

        for group in groups {
            let rendered = group.map { turns[$0].render() }.joined(separator: "\n") + "\n"
            let groupTokens = tokenCounter(rendered)
            if group.contains(where: { turns[$0].protected }) {
                for idx in group { kept.insert(idx) }
                usedTokens += groupTokens
            } else {
                let first = group[0]
                let counts = terms[first]
                let totalCount = max(1, counts.values.reduce(0, +))
                var weightedSum = 0.0
                for (word, n) in counts {
                    weightedSum += Double(n) * (idf[word] ?? 1.0)
                }
                let score = weightedSum / Double(totalCount)
                ranked.append(
                    RankedGroup(
                        notPreferred: !turns[first].preferred,
                        negativeScore: -score,
                        firstIndex: first,
                        indices: group,
                        tokens: groupTokens
                    )
                )
            }
        }

        ranked.sort { lhs, rhs in
            if lhs.notPreferred != rhs.notPreferred {
                return !lhs.notPreferred
            }
            if lhs.negativeScore != rhs.negativeScore {
                return lhs.negativeScore < rhs.negativeScore
            }
            return lhs.firstIndex < rhs.firstIndex
        }

        for item in ranked {
            if usedTokens + item.tokens <= tokenBudget {
                for idx in item.indices { kept.insert(idx) }
                usedTokens += item.tokens
            }
        }

        return turns.enumerated().compactMap { kept.contains($0.offset) ? $0.element : nil }
    }

    public static func mergeMicroTurns(_ turns: [Turn]) -> String {
        var lines: [[String]] = []
        var previous: Turn?
        for turn in turns {
            let wordCount = turn.body.split(whereSeparator: \.isWhitespace).count
            let micro = !turn.speaker.isEmpty && !turn.body.contains("\n") && wordCount <= 12
            if micro,
               let prev = previous,
               prev.speaker == turn.speaker,
               prev.index + 1 == turn.index {
                lines[lines.count - 1].append(turn.body)
            } else {
                lines.append([turn.render()])
            }
            previous = micro ? turn : nil
        }
        return lines.map { $0.joined(separator: " ") }.joined(separator: "\n")
    }

    /// Return compressed transcript text, or throw `SummaryHarnessError.compressionBudgetExceeded`
    /// if protected/required turns alone exceed `tokenBudget`.
    public static func compressTranscript(
        _ text: String,
        trimSmallTalk: Bool = true,
        tokenBudget: Int? = nil,
        tokenCounter: (String) -> Int = TranscriptCompiler.estimateTokens
    ) throws -> String {
        if let tokenBudget, tokenBudget < 1 {
            throw SummaryHarnessError.compressionBudgetExceeded(
                estimatedTokens: tokenCounter(text),
                tokenBudget: tokenBudget
            )
        }
        let turns = cleanTurns(parseTurns(text), trimSmallTalk: trimSmallTalk)
        var result = mergeMicroTurns(turns)
        if let tokenBudget, tokenCounter(result) > tokenBudget {
            result = mergeMicroTurns(selectSalient(turns, tokenBudget: tokenBudget, tokenCounter: tokenCounter))
            let size = tokenCounter(result)
            if size > tokenBudget {
                throw SummaryHarnessError.compressionBudgetExceeded(
                    estimatedTokens: size,
                    tokenBudget: tokenBudget
                )
            }
        }
        return result
    }

    /// Compress transcript using decision/cancellation-preserving turn protection with a single
    /// token counter. For languages outside `supportedLanguages` (`en`, `it`), overflowing
    /// transcripts throw `SummaryHarnessError.compressionBudgetExceeded` rather than risking
    /// silent removal of native-language decisions or cancellations.
    public static func compressPreservingDecisions(
        _ text: String,
        tokenBudget: Int,
        countTokens: (String) -> Int = TranscriptCompiler.estimateTokens,
        language: String = "en"
    ) throws -> String {
        let est = countTokens(text)
        if est <= tokenBudget {
            return text
        }
        if tokenBudget < 1 || !supportedLanguages.contains(language) {
            throw SummaryHarnessError.compressionBudgetExceeded(
                estimatedTokens: est,
                tokenBudget: tokenBudget
            )
        }
        let out = try compressTranscript(
            text,
            tokenBudget: tokenBudget,
            tokenCounter: countTokens
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        if out.isEmpty {
            // Only happens for a single oversized non-protected turn; safe to bound.
            return TranscriptCompiler.trimToTokenBudget(
                text,
                maxTokens: tokenBudget,
                countTokens: countTokens
            )
        }
        return out
    }
}
