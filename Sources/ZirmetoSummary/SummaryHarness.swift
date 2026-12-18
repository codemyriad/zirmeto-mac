// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

// MARK: - LLM Backend Protocol & Request/Response Models

public struct LLMChatMessage: Codable, Equatable, Sendable {
    public let role: String
    public let content: String

    public init(role: String, content: String) {
        self.role = role
        self.content = content
    }
}

public struct LLMCompletionRequest: Equatable, Sendable {
    public let messages: [LLMChatMessage]
    public let maxTokens: Int
    public let temperature: Double
    public let thinkingBudget: Int?
    public let chatTemplateKwargs: [String: Bool]?
    public let responseFormatJSON: String?
    public let repeatPenalty: Double?

    public init(
        messages: [LLMChatMessage],
        maxTokens: Int = 1600,
        temperature: Double = 0.0,
        thinkingBudget: Int? = 0,
        chatTemplateKwargs: [String: Bool]? = nil,
        responseFormatJSON: String? = nil,
        repeatPenalty: Double? = nil
    ) {
        self.messages = messages
        self.maxTokens = maxTokens
        self.temperature = temperature
        self.thinkingBudget = thinkingBudget
        self.chatTemplateKwargs = chatTemplateKwargs ?? LlamaServerLaunchConfig.chatTemplateKwargs(thinkingBudget: thinkingBudget)
        self.responseFormatJSON = responseFormatJSON
        self.repeatPenalty = repeatPenalty
    }
}

public struct LLMCompletionResponse: Equatable, Sendable {
    public let content: String
    public let finishReason: String
    public let promptTokens: Int
    public let completionTokens: Int
    public let elapsedMs: Int
    public let model: String

    public init(
        content: String,
        finishReason: String = "stop",
        promptTokens: Int = 0,
        completionTokens: Int = 0,
        elapsedMs: Int = 0,
        model: String = ""
    ) {
        self.content = content
        self.finishReason = finishReason
        self.promptTokens = promptTokens
        self.completionTokens = completionTokens
        self.elapsedMs = elapsedMs
        self.model = model
    }
}

public protocol LocalLLMBackend: Sendable {
    var modelName: String { get }
    func countTokens(_ text: String) async -> Int?
    func complete(_ request: LLMCompletionRequest) async throws -> LLMCompletionResponse
}

public extension LocalLLMBackend {
    func countTokens(_ text: String) async -> Int? { nil }
}

// MARK: - Summary Contract & strict-v3 Prompt

public enum SummaryContract {
    public static let requiredHeadings: [String] = [
        "# Meeting Summary",
        "## Overview",
        "## Key Points",
        "## Decisions",
        "## Action Items",
        "## Open Questions",
        "## Next Step",
    ]

    public static let zirmetoTemplate: String = """
    Template:

    # Meeting Summary

    ## Overview

    One short paragraph covering the purpose of the meeting, the main outcome, and the current status.

    ## Key Points

    - Point 1
    - Point 2
    - Point 3

    ## Decisions

    - Decision 1
    - Decision 2

    ## Action Items

    - [ ] Owner - action item, due date if known
    - [ ] Owner - action item, due date if known

    ## Open Questions

    - Question 1
    - Question 2

    ## Next Step

    One short paragraph describing the most likely immediate follow-up.
    """

    public static func buildStrictV3SystemPrompt(
        speakers: [String],
        languageName: String
    ) -> String {
        let rosterLine: String
        if !speakers.isEmpty {
            rosterLine = "Known speakers (use these exact labels when attributing commitments): \(speakers.joined(separator: ", "))."
        } else {
            rosterLine = "Use only speaker labels present in the transcript, or 'Unassigned' if unclear."
        }
        return """
        You are a precise meeting-summary editor. Given a meeting transcript, write a faithful, concise Markdown summary that follows the template below verbatim.

        Rules:
        - Preserve EVERY heading verbatim and in the exact order shown.
        - Write all body text in the primary language of the transcript (\(languageName)), while keeping the 7 English headings verbatim.
        - Grounding (CRITICAL): state ONLY facts, numbers, dates, decisions, and names explicitly present in the transcript. Never invent, extrapolate, or assume unstated details.
        - Speakers: \(rosterLine)
        - Decisions & Reversals: list concrete agreements and choices. If an earlier proposal is later cancelled, postponed, or reversed, record ONLY the final outcome (briefly noting the change) — never list cancelled plans as active decisions or tasks.
        - Action Items: list ONLY concrete tasks that a speaker explicitly agreed to do or was explicitly asked and accepted to do (`- [ ] Owner - action item, due date if stated`). If no concrete tasks were explicitly committed, write `None.` — NEVER infer or invent tasks from general discussion.
        - Coverage: read through the entire transcript including the wrap-up so late decisions and commitments are not missed.
        - If a section has no grounded content, write `None.` on a single line under its heading. Never omit a heading.
        - Output ONLY the filled Markdown starting with `# Meeting Summary`. No preamble, no commentary, no code fences.

        \(zirmetoTemplate)
        """
    }
}

// MARK: - Deterministic Transcript Compiler

public struct CompiledTranscript: Equatable, Sendable {
    public let text: String
    public let speakers: [String]
    public let language: String
    public let languageName: String
    public let estimatedTokens: Int
    public let compressed: Bool
    public let originalEstimatedTokens: Int
}

public enum SummaryHarnessError: Error, Equatable, Sendable {
    case insufficientContextBudget(ctxSize: Int, requiredTokens: Int)
    case compressionBudgetExceeded(estimatedTokens: Int, tokenBudget: Int)
    case verificationFailed([String])
}

public enum TranscriptCompiler {
    private static let ignoredSpeakerLabels: Set<String> = [
        "http", "https", "ftp", "mailto", "note", "date", "time", "subject", "title",
    ]

    public static let languageNames: [String: String] = [
        "en": "English",
        "it": "Italian",
        "fr": "French",
        "de": "German",
        "es": "Spanish",
        "pt": "Portuguese",
    ]

    private static let languageMarkers: [(String, Set<String>)] = [
        ("en", ["the", "and", "is", "are", "was", "with", "that", "this", "have", "you", "we", "they", "what", "which"]),
        ("it", ["il", "della", "che", "non", "sono", "gli", "delle", "anche", "perché", "questo", "abbiamo", "cioè", "allora", "però"]),
        ("fr", ["les", "des", "est", "une", "avec", "pour", "nous", "vous", "dans", "pas", "c'est", "être", "sont", "cette", "alors"]),
        ("de", ["der", "die", "das", "und", "ist", "nicht", "ich", "wir", "sie", "mit", "auch", "auf", "für", "eine", "dass", "haben"]),
        ("es", ["el", "los", "las", "y", "es", "una", "con", "para", "por", "pero", "está", "están", "hay", "también", "nosotros", "muy"]),
        ("pt", ["os", "não", "uma", "com", "para", "isso", "está", "você", "são", "também", "então", "muito", "nós", "já"]),
    ]

    /// Conservative UTF-8 byte upper-bound token estimator (matches `summary_harness.py`).
    public static func estimateTokens(_ text: String) -> Int {
        text.utf8.count
    }

    /// Extract canonical speaker labels in order of first appearance (Unicode & apostrophe aware).
    public static func extractSpeakers(_ transcript: String, maxSpeakers: Int = 24) -> [String] {
        var seen: [String] = []
        var seenFolded: Set<String> = []

        for rawLine in transcript.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            var line = Substring(rawLine).drop(while: { $0 == " " || $0 == "\t" })
            // Optional leading timestamp `[MM:SS]` or `[HH:MM:SS]`
            if line.first == "[",
               let closeIdx = line.firstIndex(of: "]") {
                let inner = line[line.index(after: line.startIndex)..<closeIdx]
                if inner.allSatisfy({ $0.isASCII && ($0.isNumber || $0 == ":" || $0 == "." || $0 == ",") }),
                   inner.contains(":") {
                    line = line[line.index(after: closeIdx)...].drop(while: { $0 == " " || $0 == "\t" })
                }
            }

            guard let colonIdx = line.firstIndex(of: ":") else { continue }
            let afterColon = line[line.index(after: colonIdx)...]
            guard let firstAfter = afterColon.first,
                  firstAfter == " " || firstAfter == "\t",
                  afterColon.contains(where: { !$0.isWhitespace }) else {
                continue
            }

            let rawLabel = String(line[..<colonIdx])
                .split(whereSeparator: \.isWhitespace)
                .joined(separator: " ")
                .trimmingCharacters(in: .whitespaces)
            guard !rawLabel.isEmpty, rawLabel.count <= 48 else { continue }
            guard let firstScalar = rawLabel.unicodeScalars.first,
                  CharacterSet.letters.contains(firstScalar) else {
                continue
            }
            guard rawLabel.unicodeScalars.allSatisfy({ scalar in
                CharacterSet.letters.contains(scalar)
                    || CharacterSet.decimalDigits.contains(scalar)
                    || scalar == " "
                    || scalar == "."
                    || scalar == "'"
                    || scalar == "\u{2019}"
                    || scalar == "-"
                    || scalar == "/"
            }) else {
                continue
            }

            let folded = rawLabel.lowercased()
            if ignoredSpeakerLabels.contains(folded) { continue }
            if seenFolded.insert(folded).inserted {
                seen.append(rawLabel)
                if seen.count >= maxSpeakers { break }
            }
        }
        return seen
    }

    public static func detectLanguage(_ text: String, maxWords: Int = 5000) -> String? {
        var counts: [String: Int] = [:]
        var inspected = 0
        for token in extractLowercasedWords(text) {
            if inspected >= maxWords { break }
            inspected += 1
            for (lang, markers) in languageMarkers where markers.contains(token) {
                counts[lang, default: 0] += 1
            }
        }
        guard !counts.isEmpty else { return nil }
        let ranked = counts.sorted { lhs, rhs in
            if lhs.value != rhs.value { return lhs.value > rhs.value }
            return lhs.key < rhs.key
        }
        let best = ranked[0]
        let runnerUp = ranked.count > 1 ? ranked[1].value : 0
        guard best.value >= 5, Double(best.value) >= 1.2 * Double(runnerUp) else {
            return nil
        }
        return best.key
    }

    public static func languageName(for code: String?) -> String? {
        guard let code else { return nil }
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let capitalized = trimmed.prefix(1).uppercased() + trimmed.dropFirst().lowercased()
        if languageNames.values.contains(capitalized) {
            return capitalized
        }
        let base = trimmed.split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map { String($0).lowercased() } ?? ""
        return languageNames[base]
    }

    /// Deterministically trim text (70% head / 30% tail) to fit `maxTokens`.
    public static func trimToTokenBudget(
        _ text: String,
        maxTokens: Int,
        countTokens: (String) -> Int = estimateTokens
    ) -> String {
        guard maxTokens > 0 else { return "" }
        if countTokens(text) <= maxTokens {
            return text
        }
        let chars = Array(text)
        let marker = "\n\n[... middle omitted to fit context budget ...]\n\n"
        let markerTokens = countTokens(marker)
        if maxTokens <= markerTokens + 8 {
            var lo = 0
            var hi = chars.count
            var best = ""
            while lo <= hi {
                let mid = (lo + hi) / 2
                let candidate = String(chars[0..<mid])
                if countTokens(candidate) <= maxTokens {
                    best = candidate
                    lo = mid + 1
                } else {
                    hi = mid - 1
                }
            }
            return best.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        var lo = 0
        var hi = chars.count
        var best = ""
        while lo <= hi {
            let mid = (lo + hi) / 2
            let headLen = Int(Double(mid) * 0.7)
            let tailLen = mid - headLen
            let head = String(chars[0..<headLen]).trimmingCharacters(in: .whitespacesAndNewlines)
            let candidate: String
            if tailLen > 0 {
                let tail = String(chars[(chars.count - tailLen)...]).trimmingCharacters(in: .whitespacesAndNewlines)
                candidate = "\(head)\(marker)\(tail)"
            } else {
                candidate = head
            }
            if countTokens(candidate) <= maxTokens {
                best = candidate
                lo = mid + 1
            } else {
                hi = mid - 1
            }
        }
        return best.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func compile(
        _ transcript: String,
        ctxSize: Int = 24576,
        maxOutputTokens: Int = 1600,
        thinkingBudget: Int? = 0,
        tokenCounter: ((String) -> Int)? = nil
    ) throws -> CompiledTranscript {
        let counter = tokenCounter ?? estimateTokens
        let cleaned = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        let speakers = extractSpeakers(cleaned)
        let lang = detectLanguage(cleaned) ?? "unknown"
        let langName = languageName(for: lang) ?? "the same language as the transcript"
        let originalTokens = counter(cleaned)
        let effectiveOutput = LlamaServerLaunchConfig.effectiveMaxTokens(
            baseMaxTokens: maxOutputTokens,
            thinkingBudget: thinkingBudget
        )
        let measuredOverhead =
            counter(SummaryContract.buildStrictV3SystemPrompt(speakers: speakers, languageName: langName))
            + counter("Transcript:\n\n")
            + 128
        let safeBudget = ctxSize - effectiveOutput - measuredOverhead
        guard safeBudget > 0 else {
            throw SummaryHarnessError.insufficientContextBudget(
                ctxSize: ctxSize,
                requiredTokens: effectiveOutput + measuredOverhead
            )
        }

        if originalTokens <= safeBudget {
            return CompiledTranscript(
                text: cleaned,
                speakers: speakers,
                language: lang,
                languageName: langName,
                estimatedTokens: originalTokens,
                compressed: false,
                originalEstimatedTokens: originalTokens
            )
        }

        let compressedText = try TranscriptCompressor.compressPreservingDecisions(
            cleaned,
            tokenBudget: safeBudget,
            countTokens: counter,
            language: lang
        )
        return CompiledTranscript(
            text: compressedText,
            speakers: speakers,
            language: lang,
            languageName: langName,
            estimatedTokens: counter(compressedText),
            compressed: true,
            originalEstimatedTokens: originalTokens
        )
    }

    static func extractLowercasedWords(_ text: String) -> [String] {
        var words: [String] = []
        var current = ""
        for scalar in text.unicodeScalars {
            let isWordChar = CharacterSet.letters.contains(scalar)
                || CharacterSet.decimalDigits.contains(scalar)
                || scalar == "'"
                || scalar == "\u{2019}"
            if isWordChar {
                current.unicodeScalars.append(scalar == "\u{2019}" ? "'" : scalar)
            } else if !current.isEmpty {
                let trimmed = current.trimmingCharacters(in: CharacterSet(charactersIn: "'"))
                if !trimmed.isEmpty {
                    words.append(trimmed.lowercased())
                }
                current.removeAll(keepingCapacity: true)
            }
        }
        if !current.isEmpty {
            let trimmed = current.trimmingCharacters(in: CharacterSet(charactersIn: "'"))
            if !trimmed.isEmpty {
                words.append(trimmed.lowercased())
            }
        }
        return words
    }
}

// MARK: - Sanitizer

public enum SummarySanitizer {
    public static func stripReasoningAndFences(_ raw: String, structured: Bool = false) -> String {
        var text = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")

        // Remove ANSI escape codes
        text = text.replacing(/\u{1B}\[[0-9;]*[A-Za-z]/, with: "")

        // Remove closed reasoning blocks first so internal drafts cannot survive
        text = text.replacing(/(?is)\[Start thinking\].*?\[End thinking\]\s*/, with: "")
        text = text.replacing(/(?is)<(?:think|thought)>.*?<\/(?:think|thought)>\s*/, with: "")
        text = text.replacing(/(?is)<\|thought\|>.*?<\|\/thought\|>\s*/, with: "")
        text = text.replacing(/(?s)(?:<\|message_model\|>)?<\|content_thinking\|>.*?(?:<\|end_message\|>|<\|content_text\|>)\s*/, with: "")

        // Remove unclosed reasoning blocks if truncated mid-thought
        text = text.replacing(/(?is)(?:\[Start thinking\]|<(?:think|thought)>|<\|thought\|>|(?:<\|message_model\|>)?<\|content_thinking\|>).*\z/, with: "")
        text = text.replacing(/<\|(?:message_model|content_text|end_message|content_model_end_sampling)\|>\s*/, with: "")

        text = text.trimmingCharacters(in: .whitespacesAndNewlines)

        // Strip outer Markdown code fence if present
        if text.firstMatch(of: /(?i)^\s*```(?:markdown|md|json)?\s*\n?/) != nil {
            text = text.replacing(/(?i)^\s*```(?:markdown|md|json)?\s*\n?/, with: "")
            text = text.replacing(/\n?\s*```\s*\z/, with: "")
        }

        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func sanitizeSummary(_ raw: String) -> String {
        var text = stripReasoningAndFences(raw, structured: false)
        if let match = text.firstMatch(of: /(?:^|\n)(# Meeting Summary[ \t]*(?:\n|$))/) {
            text = String(text[match.1.startIndex...])
        } else if let range = text.range(of: "# Meeting Summary"), range.lowerBound > text.startIndex {
            text = String(text[range.lowerBound...])
        }
        // Strip trailing closing fence if a preamble preceded an opening code fence.
        text = text.replacing(/\n?\s*```\s*\z/, with: "")
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - 7-Heading Verifier, Placeholder Echo Rejection & Repetition Loop Guard

public struct SummaryVerification: Equatable, Sendable {
    public let ok: Bool
    public let missingHeadings: [String]
    public let duplicateHeadings: [String]
    public let outOfOrder: Bool
    public let truncated: Bool
    public let degenerateLoop: String?
    public let echoedPlaceholders: Bool
    public let reasons: [String]
}

public enum SummaryVerifier {
    private static let requiredSet = Set(SummaryContract.requiredHeadings)

    private static func isPlaceholderLine(_ trimmed: String) -> Bool {
        trimmed.firstMatch(of: /(?i)^- (?:Point|Decision|Question) \d+$/) != nil
            || trimmed.firstMatch(of: /(?i)^- \[ \] Owner - action item, due date if known$/) != nil
            || trimmed.firstMatch(of: /(?i)^One short paragraph covering the purpose of the meeting, the main outcome, and the current status\.$/) != nil
            || trimmed.firstMatch(of: /(?i)^One short paragraph describing the most likely immediate follow-up\.$/) != nil
    }

    public static func detectRepetitionLoop(_ text: String) -> String? {
        var lineCounts: [String: Int] = [:]
        for rawLine in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            guard trimmed.count >= 24 else { continue }
            if trimmed.hasPrefix("#") { continue }
            let normalized = trimmed
                .lowercased()
                .split(whereSeparator: \.isWhitespace)
                .joined(separator: " ")
            if normalized == "none." { continue }
            let count = (lineCounts[normalized] ?? 0) + 1
            lineCounts[normalized] = count
            if count >= 4 {
                return "repeated line \(count)x"
            }
        }

        let words = extractAlphaNumWords(text)
        let n = words.count
        if n >= 12 {
            let maxSpan = min(24, n / 3)
            for span in 4...maxSpan {
                let limit = n - span * 3
                var i = 0
                while i <= limit {
                    var matches = true
                    for offset in 0..<span {
                        let w = words[i + offset]
                        if words[i + span + offset] != w || words[i + span * 2 + offset] != w {
                            matches = false
                            break
                        }
                    }
                    if matches {
                        return "consecutive \(span)-word repetition loop (3x+)"
                    }
                    i += 1
                }
            }
        }
        return nil
    }

    public static func verify(
        _ summaryMarkdown: String,
        finishReason: String = "stop"
    ) -> SummaryVerification {
        var reasons: [String] = []
        let truncated = finishReason == "length"
        if truncated {
            reasons.append("finish_reason=length (output truncated)")
        }

        let lines = summaryMarkdown
            .replacingOccurrences(of: "\r\n", with: "\n")
            .split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            .map(String.init)

        var foundPositions: [(String, Int)] = []
        for (idx, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("#") else { continue }
            let collapsed = trimmed.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            if requiredSet.contains(collapsed) {
                foundPositions.append((collapsed, idx))
            }
        }

        let foundNames = foundPositions.map(\.0)
        let missing = SummaryContract.requiredHeadings.filter { !foundNames.contains($0) }
        if !missing.isEmpty {
            reasons.append("missing headings: \(missing.joined(separator: ", "))")
        }

        var counts: [String: Int] = [:]
        for h in foundNames { counts[h, default: 0] += 1 }
        let duplicates = SummaryContract.requiredHeadings.filter { (counts[$0] ?? 0) > 1 }
        if !duplicates.isEmpty {
            reasons.append("duplicate headings: \(duplicates.joined(separator: ", "))")
        }

        var firstIdx: [String: Int] = [:]
        for (h, idx) in foundPositions where firstIdx[h] == nil {
            firstIdx[h] = idx
        }
        let presentInOrder = SummaryContract.requiredHeadings.filter { firstIdx[$0] != nil }
        var outOfOrder = false
        if presentInOrder.count >= 2 {
            for i in 0..<(presentInOrder.count - 1) {
                if firstIdx[presentInOrder[i]]! > firstIdx[presentInOrder[i + 1]]! {
                    outOfOrder = true
                    break
                }
            }
        }
        if outOfOrder {
            reasons.append("required headings out of order")
        }

        let sectionHeadings = Array(SummaryContract.requiredHeadings.dropFirst())
        if missing.isEmpty && duplicates.isEmpty && !outOfOrder {
            var emptySections: [String] = []
            var nonTrivialSections = 0
            for (i, heading) in sectionHeadings.enumerated() {
                let startLine = firstIdx[heading]! + 1
                let endLine = (i + 1 < sectionHeadings.count) ? firstIdx[sectionHeadings[i + 1]]! : lines.count
                let body = (startLine < endLine ? lines[startLine..<endLine].joined(separator: "\n") : "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if body.isEmpty {
                    emptySections.append(heading)
                } else {
                    let strippedNone = body.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
                    if strippedNone != "none" {
                        nonTrivialSections += 1
                    }
                }
            }
            if !emptySections.isEmpty {
                reasons.append("empty sections: \(emptySections.joined(separator: ", "))")
            } else if nonTrivialSections == 0 {
                reasons.append("all sections are 'None.' with no summary content")
            }
        } else if summaryMarkdown.trimmingCharacters(in: .whitespacesAndNewlines).count < 80 {
            reasons.append("summary too short (<80 chars)")
        }

        let loopReason = detectRepetitionLoop(summaryMarkdown)
        if let loopReason {
            reasons.append("degenerate loop: \(loopReason)")
        }

        let echoedPlaceholders = lines.contains { rawLine in
            isPlaceholderLine(rawLine.trimmingCharacters(in: .whitespaces))
        }
        if echoedPlaceholders {
            reasons.append("template placeholders echoed")
        }

        return SummaryVerification(
            ok: reasons.isEmpty,
            missingHeadings: missing,
            duplicateHeadings: duplicates,
            outOfOrder: outOfOrder,
            truncated: truncated,
            degenerateLoop: loopReason,
            echoedPlaceholders: echoedPlaceholders,
            reasons: reasons
        )
    }

    private static func extractAlphaNumWords(_ text: String) -> [String] {
        var words: [String] = []
        var current = ""
        for scalar in text.unicodeScalars {
            if CharacterSet.letters.contains(scalar) || CharacterSet.decimalDigits.contains(scalar) {
                current.unicodeScalars.append(scalar)
            } else if !current.isEmpty {
                words.append(current.lowercased())
                current.removeAll(keepingCapacity: true)
            }
        }
        if !current.isEmpty {
            words.append(current.lowercased())
        }
        return words
    }
}

// MARK: - Single-Pass Summary + 0-Overhead Conditional Repair Guard

public struct SummaryResult: Equatable, Sendable {
    public let summaryMarkdown: String
    public let verification: SummaryVerification
    public let repaired: Bool
    public let passes: Int
    public let promptTokens: Int
    public let completionTokens: Int
    public let elapsedMs: Int
}

public enum SummaryHarness {
    public static func buildSummaryMessages(compiled: CompiledTranscript) -> [LLMChatMessage] {
        [
            LLMChatMessage(
                role: "system",
                content: SummaryContract.buildStrictV3SystemPrompt(
                    speakers: compiled.speakers,
                    languageName: compiled.languageName
                )
            ),
            LLMChatMessage(role: "user", content: "Transcript:\n\n\(compiled.text)"),
        ]
    }

    public static func buildRepairMessages(
        compiled: CompiledTranscript,
        draft: String,
        verification: SummaryVerification,
        ctxSize: Int = 24576,
        maxOutputTokens: Int = 1600,
        framingOverheadTokens: Int = 300,
        tokenCounter: ((String) -> Int)? = nil
    ) throws -> [LLMChatMessage] {
        let counter = tokenCounter ?? TranscriptCompiler.estimateTokens
        let issues = verification.reasons.joined(separator: "; ")
        let systemPrompt =
            "You are repairing a meeting summary that failed structural validation. "
            + "Output ONLY the corrected Markdown following all 7 verbatim headings in exact order: "
            + SummaryContract.requiredHeadings.joined(separator: ", ")
            + ". Stay strictly grounded in the transcript, eliminate any repetition loops, "
            + "and write the body in \(compiled.languageName). Do not invent details."

        let fixedTokens = counter(systemPrompt) + counter(issues) + framingOverheadTokens
        let availableTokens = ctxSize - maxOutputTokens - fixedTokens
        guard availableTokens > 0 else {
            throw SummaryHarnessError.insufficientContextBudget(
                ctxSize: ctxSize,
                requiredTokens: maxOutputTokens + fixedTokens
            )
        }

        // Source transcript always takes strict priority over the failed draft.
        // Shrink or omit the failed draft before compressing any source evidence,
        // and use protection-aware compression if the transcript itself overflows.
        let sourceText = try TranscriptCompressor.compressPreservingDecisions(
            compiled.text,
            tokenBudget: availableTokens,
            countTokens: counter,
            language: compiled.language
        )
        let remainingForDraft = availableTokens - counter(sourceText)
        let draftBudget = remainingForDraft >= 64 ? min(1500, remainingForDraft) : 0
        let boundedDraft = draftBudget > 0
            ? TranscriptCompiler.trimToTokenBudget(
                draft.trimmingCharacters(in: .whitespacesAndNewlines),
                maxTokens: draftBudget,
                countTokens: counter
            )
            : ""

        let userPrompt: String
        if !boundedDraft.isEmpty {
            userPrompt = """
            Validation issues to fix: \(issues)

            Previous draft:
            \(boundedDraft)

            Source transcript:
            \(sourceText)
            """
        } else {
            userPrompt = """
            Validation issues to fix: \(issues)

            Source transcript:
            \(sourceText)
            """
        }

        return [
            LLMChatMessage(role: "system", content: systemPrompt),
            LLMChatMessage(role: "user", content: userPrompt),
        ]
    }

    /// Run the `strict-v3` grounded summary pass (`temp=0.0`, no `repeat_penalty`),
    /// returning immediately on valid output (0 extra calls) or running at most 1 bounded
    /// surgical repair pass on failure.
    public static func summarize(
        backend: any LocalLLMBackend,
        compiled: CompiledTranscript,
        ctxSize: Int = 24576,
        maxTokens: Int = 1600,
        temperature: Double = 0.0,
        thinkingBudget: Int? = 0,
        tokenCounter: ((String) -> Int)? = nil
    ) async throws -> SummaryResult {
        let counter = tokenCounter ?? TranscriptCompiler.estimateTokens
        let effectiveMaxTokens = LlamaServerLaunchConfig.effectiveMaxTokens(
            baseMaxTokens: maxTokens,
            thinkingBudget: thinkingBudget
        )
        // Revalidate compiled transcript against effectiveMaxTokens so standalone
        // summarize() callers with thinkingBudget > 0 cannot overflow ctxSize.
        let measuredOverhead =
            counter(
                SummaryContract.buildStrictV3SystemPrompt(
                    speakers: compiled.speakers,
                    languageName: compiled.languageName
                )
            )
            + counter("Transcript:\n\n")
            + 128
        let safeBudget = ctxSize - effectiveMaxTokens - measuredOverhead
        guard safeBudget > 0 else {
            throw SummaryHarnessError.insufficientContextBudget(
                ctxSize: ctxSize,
                requiredTokens: effectiveMaxTokens + measuredOverhead
            )
        }
        var activeCompiled = compiled
        if counter(activeCompiled.text) > safeBudget {
            let recompressed = try TranscriptCompressor.compressPreservingDecisions(
                activeCompiled.text,
                tokenBudget: safeBudget,
                countTokens: counter,
                language: activeCompiled.language
            )
            activeCompiled = CompiledTranscript(
                text: recompressed,
                speakers: activeCompiled.speakers,
                language: activeCompiled.language,
                languageName: activeCompiled.languageName,
                estimatedTokens: counter(recompressed),
                compressed: true,
                originalEstimatedTokens: activeCompiled.originalEstimatedTokens
            )
        }
        let messages = buildSummaryMessages(compiled: activeCompiled)
        let resp1 = try await backend.complete(
            LLMCompletionRequest(
                messages: messages,
                maxTokens: effectiveMaxTokens,
                temperature: temperature,
                thinkingBudget: thinkingBudget,
                repeatPenalty: nil
            )
        )
        let summary1 = SummarySanitizer.sanitizeSummary(resp1.content)
        let ver1 = SummaryVerifier.verify(summary1, finishReason: resp1.finishReason)

        if ver1.ok {
            return SummaryResult(
                summaryMarkdown: summary1,
                verification: ver1,
                repaired: false,
                passes: 1,
                promptTokens: resp1.promptTokens,
                completionTokens: resp1.completionTokens,
                elapsedMs: resp1.elapsedMs
            )
        }

        let repairMessages = try buildRepairMessages(
            compiled: activeCompiled,
            draft: summary1,
            verification: ver1,
            ctxSize: ctxSize,
            maxOutputTokens: effectiveMaxTokens,
            tokenCounter: counter
        )
        let resp2 = try await backend.complete(
            LLMCompletionRequest(
                messages: repairMessages,
                maxTokens: effectiveMaxTokens,
                temperature: 0.0,
                thinkingBudget: thinkingBudget,
                repeatPenalty: ver1.degenerateLoop != nil ? 1.12 : nil
            )
        )
        let summary2 = SummarySanitizer.sanitizeSummary(resp2.content)
        let ver2 = SummaryVerifier.verify(summary2, finishReason: resp2.finishReason)

        let useRepaired = ver2.ok || ver2.reasons.count < ver1.reasons.count
        return SummaryResult(
            summaryMarkdown: useRepaired ? summary2 : summary1,
            verification: useRepaired ? ver2 : ver1,
            repaired: useRepaired,
            passes: 2,
            promptTokens: resp1.promptTokens + resp2.promptTokens,
            completionTokens: resp1.completionTokens + resp2.completionTokens,
            elapsedMs: resp1.elapsedMs + resp2.elapsedMs
        )
    }
}
