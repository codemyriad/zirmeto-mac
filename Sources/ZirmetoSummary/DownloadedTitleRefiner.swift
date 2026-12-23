// SPDX-License-Identifier: GPL-3.0-or-later
import ZirmetoLibrary
import ZirmetoModels
import Foundation

/// Supplied by an explicit optional model download. Inventory only: this path
/// cannot fetch a manifest, install a model or fall back to a hosted service.
public struct DownloadedTitleRefiner: Sendable {
    private let plan: ModelPlan
    private let open: @Sendable (URL, LocalLLMTierSelection) async throws -> any LocalLLMBackend

    public init(explicitDownload plan: ModelPlan,
                openLocalBackend: @escaping @Sendable (URL, LocalLLMTierSelection) async throws -> any LocalLLMBackend) {
        self.plan = plan
        self.open = openLocalBackend
    }

    static func selection(for modelID: String, hardware: HardwareProfile) throws -> LocalLLMTierSelection? {
        let catalog = try LocalLLMTierCatalog.loadBundled()
        guard let tier = catalog.tiers.first(where: {
            $0.defaultModel.id == modelID || $0.defaultModel.idHighRam == modelID
        }), LocalLLMTierSelector.isEligible(tier, for: hardware) else { return nil }
        var selected = LocalLLMTierSelector.select(hardware: hardware, catalog: catalog, overrideTierID: tier.id)
        selected.thinkingBudget = 0 // Disable reasoning at server launch as well as in the request.
        return selected.recommendedModel == modelID ? selected : nil
    }

    public func refine(folder: URL, id: UUID) async throws {
        let root = ModelStorage.appData
        let hardware = await MacOSHardwareProbe.probe(diskPath: root)
        guard !Task.isCancelled,
              let selection = try Self.selection(for: plan.pin.id, hardware: hardware),
              let asset = plan.files.first(where: { $0.path.hasSuffix(".gguf") && $0.rawSHA256 == plan.pin.sourceSHA256 }),
              let meeting = LibraryScanner().meeting(at: folder), meeting.id == id,
              meeting.state.transcript == .done, meeting.titleGeneration == .instant,
              let topic = RecurringTopic.extract(items: meeting.transcriptItems,
                  excluding: meeting.backgroundSpeakerIDs, language: meeting.transcriptLanguage),
              topic.draft == meeting.title, !Task.isCancelled,
              ModelStorage.isInstalled(plan, in: root, verifyHashes: true), !Task.isCancelled else { return }

        let weights = root.appendingPathComponent("models").appendingPathComponent(plan.pin.id)
            .appendingPathComponent(plan.pin.sourceSHA256).appendingPathComponent(asset.path)
        let backend = try await open(weights, selection)
        try Task.checkCancellation()
        let result = try await ProgressiveTitleEngine.refineTranscript(
            backend: backend, topic: topic, language: meeting.transcriptLanguage,
            ctxSize: selection.ctxSize ?? 24576)
        try Task.checkCancellation()
        if let title = result.refinedTitle {
            try GeneratedTitle.commit(title, stage: .refined, for: meeting)
        }
    }
}
