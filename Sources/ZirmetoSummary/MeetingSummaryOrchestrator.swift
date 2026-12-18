// SPDX-License-Identifier: GPL-3.0-or-later
import CryptoKit
import Foundation
import ZirmetoLibrary

// MARK: - Persisted Summary Payload Contract

public struct PersistedMeetingSummary: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1
    public static let currentPromptVersion = "strict-v3-act"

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

    /// D123 digest: lowercase SHA-256 of the UTF-8 bytes of the complete model input
    /// transcript before compression or prompting. LF line endings, no BOM, no trimming
    /// or Unicode normalization.
    public static func transcriptDigest(for transcript: String) -> String {
        MeetingSummaryStore.transcriptDigest(for: transcript)
    }

    public static func utcTimestamp(for date: Date = Date()) -> String {
        let floored = Date(timeIntervalSince1970: floor(date.timeIntervalSince1970))
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter.string(from: floored)
    }
}

public enum MeetingSummaryOrchestratorError: Error, Equatable, Sendable {
    case staleTranscript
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
    public let onAutoTitle: @Sendable (String, GeneratedTitle.Stage) async throws -> Void
    public let onPersistSummary: @Sendable (PersistedMeetingSummary) async throws -> Bool

    public init(
        onPhaseChange: @escaping @Sendable (MeetingSummaryPhase) async -> Void = { _ in },
        onAutoTitle: @escaping @Sendable (String, GeneratedTitle.Stage) async throws -> Void = { _, _ in },
        onPersistSummary: @escaping @Sendable (PersistedMeetingSummary) async throws -> Bool = { _ in true }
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
    /// Run 2-stage progressive title generation (using the deterministic recurring-topic draft
    /// for Stage 1 and hybrid refinement for Stage 2) + `strict-v3-act` summarization and atomic
    /// D123 persistence.
    ///
    /// - After a second invalid summary response, throws `SummaryHarnessError.verificationFailed`
    ///   and skips persistence and hybrid title generation.
    /// - If `onPersistSummary` rejects stale input (returns `false`), throws
    ///   `MeetingSummaryOrchestratorError.staleTranscript` and skips hybrid title generation.
    public static func run(
        transcript: String,
        titleSource: String,
        canGenerateTitles: Bool? = nil,
        instantTitleDraft: String? = nil,
        backend: any LocalLLMBackend,
        modelId: String? = nil,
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
        let shouldGenerateTitles = canGenerateTitles ?? (titleSource != "user")

        let compiled = try TranscriptCompiler.compile(
            transcript,
            ctxSize: resolvedCtx,
            maxOutputTokens: 1600,
            thinkingBudget: resolvedThinking
        )

        var appliedAnyTitle = false
        let normalizedDraft = instantTitleDraft?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveDraft = (normalizedDraft?.isEmpty == false) ? normalizedDraft : nil

        if shouldGenerateTitles, let draft = effectiveDraft {
            await callbacks.onPhaseChange(.generatingInstantTitle)
            try Task.checkCancellation()
            try await callbacks.onAutoTitle(draft, .instant)
            appliedAnyTitle = true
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

        // D123: after a second invalid response, skip persistence and hybrid title generation.
        guard summaryResult.verification.ok else {
            throw SummaryHarnessError.verificationFailed(summaryResult.verification.reasons)
        }

        let resolvedModelId = (modelId?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? modelId!
            : backend.modelName

        let record = PersistedMeetingSummary(
            markdown: summaryResult.summaryMarkdown,
            modelId: resolvedModelId,
            promptVersion: promptVersion,
            generatedAtUtc: PersistedMeetingSummary.utcTimestamp(for: now()),
            transcriptDigest: PersistedMeetingSummary.transcriptDigest(for: transcript)
        )
        try Task.checkCancellation()
        let persisted = try await callbacks.onPersistSummary(record)
        guard persisted else {
            throw MeetingSummaryOrchestratorError.staleTranscript
        }

        var refinedTitle: String?
        if shouldGenerateTitles {
            if let lifecycle {
                let reasons = await lifecycle.pauseReasons
                if !reasons.isEmpty {
                    // Summary is already persisted; skip title refinement under resource pressure.
                    await callbacks.onPhaseChange(.ready(record))
                    return MeetingSummaryExecutionResult(
                        summary: record,
                        instantTitle: effectiveDraft,
                        refinedTitle: effectiveDraft,
                        titleApplied: appliedAnyTitle
                    )
                }
            }
            await callbacks.onPhaseChange(.refiningTitle)
            do {
                try Task.checkCancellation()
                let titleResult = try await ProgressiveTitleEngine.generateTitles(
                    backend: backend,
                    compiled: compiled,
                    summaryMarkdown: summaryResult.summaryMarkdown,
                    ctxSize: resolvedCtx,
                    runInstantTitle: false,
                    precomputedInstant: effectiveDraft.map { ($0, 0) }
                )
                refinedTitle = titleResult.refinedTitle
                if let best = titleResult.refinedTitle, best != effectiveDraft {
                    try Task.checkCancellation()
                    try await callbacks.onAutoTitle(best, .refined)
                    appliedAnyTitle = true
                }
            } catch is CancellationError {
                // Summary is already durably committed; keep it displayed even on cancellation during title refinement.
                await callbacks.onPhaseChange(.ready(record))
                throw CancellationError()
            } catch {
                // D123: a failed title stage leaves the title alone and keeps the newly committed summary.
            }
        }

        await callbacks.onPhaseChange(.ready(record))
        return MeetingSummaryExecutionResult(
            summary: record,
            instantTitle: effectiveDraft,
            refinedTitle: refinedTitle,
            titleApplied: appliedAnyTitle
        )
    }
}
