// SPDX-License-Identifier: GPL-3.0-or-later
import CryptoKit
import Foundation

// MARK: - Persisted Summary Payload Contract

public struct PersistedMeetingSummary: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1
    public static let currentPromptVersion = "strict-v3"

    public let schemaVersion: Int
    public let markdown: String
    public let modelId: String
    public let promptVersion: String
    public let generatedAtUtc: String
    public let transcriptDigest: String

    public init(
        schemaVersion: Int = PersistedMeetingSummary.currentSchemaVersion,
        markdown: String,
        modelId: String,
        promptVersion: String = PersistedMeetingSummary.currentPromptVersion,
        generatedAtUtc: String,
        transcriptDigest: String
    ) {
        self.schemaVersion = schemaVersion
        self.markdown = markdown
        self.modelId = modelId
        self.promptVersion = promptVersion
        self.generatedAtUtc = generatedAtUtc
        self.transcriptDigest = transcriptDigest
    }

    public static func transcriptDigest(for transcript: String) -> String {
        let normalized = transcript
            .replacingOccurrences(of: "\r\n", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return SHA256.hash(data: Data(normalized.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }

    public static func utcTimestamp(for date: Date = Date()) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter.string(from: date)
    }
}

// MARK: - ViewModel / Orchestration States

public enum MeetingSummaryPhase: Equatable, Sendable {
    case idle
    case generatingInstantTitle
    case summarizing
    case refiningTitle
    case ready(PersistedMeetingSummary)
    case modelUnavailable
    case pausedByResources([LocalLLMPauseReason])
    case cancelled
    case failed(String)

    public var isRunning: Bool {
        switch self {
        case .generatingInstantTitle, .summarizing, .refiningTitle:
            return true
        default:
            return false
        }
    }

    public var summary: PersistedMeetingSummary? {
        if case .ready(let record) = self { return record }
        return nil
    }
}

public struct MeetingSummaryRunCallbacks: Sendable {
    public let onPhaseChange: @Sendable (MeetingSummaryPhase) async -> Void
    public let onAutoTitle: @Sendable (String) async throws -> Void
    public let onPersistSummary: @Sendable (PersistedMeetingSummary) async throws -> Void

    public init(
        onPhaseChange: @escaping @Sendable (MeetingSummaryPhase) async -> Void = { _ in },
        onAutoTitle: @escaping @Sendable (String) async throws -> Void = { _ in },
        onPersistSummary: @escaping @Sendable (PersistedMeetingSummary) async throws -> Void = { _ in }
    ) {
        self.onPhaseChange = onPhaseChange
        self.onAutoTitle = onAutoTitle
        self.onPersistSummary = onPersistSummary
    }
}

public struct MeetingSummaryExecutionResult: Equatable, Sendable {
    public let summary: PersistedMeetingSummary
    public let instantTitle: String?
    public let refinedTitle: String?
    public let titleApplied: Bool
}

// MARK: - End-to-End Orchestrator (Testable Offline)

public enum MeetingSummaryOrchestrator {
    /// Run 2-stage progressive title generation + `strict-v3` summarization and atomic persistence.
    /// Respects `titleSource`: when `titleSource == "user"`, auto-titles are NEVER applied.
    public static func run(
        transcript: String,
        titleSource: String,
        backend: any LocalLLMBackend,
        selection: LocalLLMTierSelection? = nil,
        lifecycle: LocalLLMLifecycleController? = nil,
        promptVersion: String = PersistedMeetingSummary.currentPromptVersion,
        now: @Sendable () -> Date = { Date() },
        callbacks: MeetingSummaryRunCallbacks = MeetingSummaryRunCallbacks()
    ) async throws -> MeetingSummaryExecutionResult {
        try Task.checkCancellation()
        if let lifecycle {
            let reasons = await lifecycle.pauseReasons
            if !reasons.isEmpty {
                await callbacks.onPhaseChange(.pausedByResources(reasons))
                throw LocalLLMBackendError.pausedByResources(reasons)
            }
        }

        let resolvedCtx = selection?.ctxSize ?? 24576
        let resolvedTemp = selection?.temperature ?? 0.0
        let resolvedThinking = selection?.thinkingBudget ?? 0
        let shouldGenerateTitles = titleSource != "user"

        let compiled = try TranscriptCompiler.compile(
            transcript,
            ctxSize: resolvedCtx,
            maxOutputTokens: 1600,
            thinkingBudget: resolvedThinking
        )

        var precomputedInstant: (title: String?, elapsedMs: Int)?
        var appliedAnyTitle = false

        if shouldGenerateTitles {
            await callbacks.onPhaseChange(.generatingInstantTitle)
            try Task.checkCancellation()
            let instant = try await ProgressiveTitleEngine.generateInstantTitle(
                backend: backend,
                compiled: compiled,
                ctxSize: resolvedCtx
            )
            precomputedInstant = instant
            if let instantTitle = instant.title {
                try Task.checkCancellation()
                try await callbacks.onAutoTitle(instantTitle)
                appliedAnyTitle = true
            }
        }

        if let lifecycle {
            let reasons = await lifecycle.pauseReasons
            if !reasons.isEmpty {
                await callbacks.onPhaseChange(.pausedByResources(reasons))
                throw LocalLLMBackendError.pausedByResources(reasons)
            }
        }

        await callbacks.onPhaseChange(.summarizing)
        try Task.checkCancellation()
        let summaryResult = try await SummaryHarness.summarize(
            backend: backend,
            compiled: compiled,
            ctxSize: resolvedCtx,
            maxTokens: 1600,
            temperature: resolvedTemp,
            thinkingBudget: resolvedThinking
        )

        let record = PersistedMeetingSummary(
            markdown: summaryResult.summaryMarkdown,
            modelId: backend.modelName,
            promptVersion: promptVersion,
            generatedAtUtc: PersistedMeetingSummary.utcTimestamp(for: now()),
            transcriptDigest: PersistedMeetingSummary.transcriptDigest(for: transcript)
        )
        try Task.checkCancellation()
        try await callbacks.onPersistSummary(record)

        var refinedTitle: String?
        if shouldGenerateTitles {
            if let lifecycle {
                let reasons = await lifecycle.pauseReasons
                if !reasons.isEmpty {
                    // Summary is already persisted; skip title refinement under resource pressure.
                    await callbacks.onPhaseChange(.ready(record))
                    return MeetingSummaryExecutionResult(
                        summary: record,
                        instantTitle: precomputedInstant?.title,
                        refinedTitle: precomputedInstant?.title,
                        titleApplied: appliedAnyTitle
                    )
                }
            }
            await callbacks.onPhaseChange(.refiningTitle)
            try Task.checkCancellation()
            let titleResult = try await ProgressiveTitleEngine.generateTitles(
                backend: backend,
                compiled: compiled,
                summaryMarkdown: summaryResult.summaryMarkdown,
                ctxSize: resolvedCtx,
                runInstantTitle: false,
                precomputedInstant: precomputedInstant
            )
            refinedTitle = titleResult.refinedTitle
            if let best = titleResult.refinedTitle, best != precomputedInstant?.title {
                try Task.checkCancellation()
                try await callbacks.onAutoTitle(best)
                appliedAnyTitle = true
            }
        }

        await callbacks.onPhaseChange(.ready(record))
        return MeetingSummaryExecutionResult(
            summary: record,
            instantTitle: precomputedInstant?.title,
            refinedTitle: refinedTitle,
            titleApplied: appliedAnyTitle
        )
    }
}
