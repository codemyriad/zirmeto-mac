// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import ZirmetoLibrary
import ZirmetoModels
import ZirmetoSummary
import Foundation
import Observation
import UniformTypeIdentifiers

/// Owns local GGUF summarization tier selection, hardware probing, SHA-256 verified
/// GGUF storage management, and user tier override persistence.
@MainActor @Observable final class LocalLLMModelController {
    static let shared = LocalLLMModelController()
    static let tierOverrideKey = "CassiniLocalLLMTierOverride"

    nonisolated static var appData: URL {
        #if DEBUG
        if let id = SettingsFixture.id {
            return SettingsFixture.temporaryDirectory.appendingPathComponent("CassiniLocalLLM-" + id.uuidString)
        }
        #endif
        return ModelStorage.appData
    }

    private(set) var catalog: LocalLLMTierCatalog?
    private(set) var hardware: HardwareProfile?
    private(set) var selection: LocalLLMTierSelection?
    private(set) var installedByTier: [String: LocalLLMInstalledModel] = [:]
    private(set) var ready = false
    private(set) var busy = false
    private(set) var progress: Double?
    private(set) var errorMessage: String?

    var overrideTierID: String? {
        didSet {
            if let overrideTierID, !overrideTierID.isEmpty {
                RecordingPreferences.defaults.set(overrideTierID, forKey: Self.tierOverrideKey)
            } else {
                RecordingPreferences.defaults.removeObject(forKey: Self.tierOverrideKey)
            }
            recomputeSelection()
        }
    }

    @ObservationIgnored private let store: LocalLLMModelStore
    @ObservationIgnored private let allowedPins: [ModelPin]
    @ObservationIgnored private var operation: Task<Void, Never>?
    @ObservationIgnored private var onBeforeModelChange: (@Sendable () async -> Void)?

    /// Published summary model pins per `MODELS.md`. Excludes `title_only_model` (Qwen 0.8B).
    static let defaultAllowedSummaryPins: [ModelPin] = []

    init(
        appData: URL = LocalLLMModelController.appData,
        allowedPins: [ModelPin] = LocalLLMModelController.defaultAllowedSummaryPins,
        onBeforeModelChange: (@Sendable () async -> Void)? = nil
    ) {
        self.store = LocalLLMModelStore(appData: appData)
        self.allowedPins = allowedPins
        self.onBeforeModelChange = onBeforeModelChange
        self.overrideTierID = RecordingPreferences.defaults.string(forKey: Self.tierOverrideKey)
    }

    func setBeforeModelChangeHandler(_ handler: @escaping @Sendable () async -> Void) {
        onBeforeModelChange = handler
    }

    var activeTierID: String? {
        guard let selection, selection.status == .selected else { return nil }
        return selection.tierID
    }

    var activeInstalledModel: LocalLLMInstalledModel? {
        guard let tierID = activeTierID,
              let installed = installedByTier[tierID],
              let catalog,
              installed.isVerifiedPin,
              catalog.isEligibleSummaryModel(id: installed.modelID, forTier: tierID),
              allowedPins.contains(ModelPin(id: installed.modelID, sourceSHA256: installed.sha256)) else {
            return nil
        }
        return installed
    }

    var hasAnyInstalledModel: Bool {
        !installedByTier.isEmpty
    }

    /// Raw installed model for the selected tier (even if no longer pinned), so old models remain removable.
    var installedModelForActiveTier: LocalLLMInstalledModel? {
        guard let tierID = activeTierID else { return nil }
        return installedByTier[tierID]
    }

    /// Whether at least one approved, catalog-eligible summary pin exists for the selected tier.
    var hasApprovedSummaryPinForSelectedTier: Bool {
        guard let catalog, let tierID = activeTierID else { return false }
        return allowedPins.contains { pin in
            catalog.isEligibleSummaryModel(id: pin.id, forTier: tierID)
        }
    }

    /// Whether any catalog tier has at least one approved, eligible summary pin.
    var hasAnyApprovedSummaryPin: Bool {
        guard let catalog else { return false }
        return allowedPins.contains { pin in
            catalog.isEligibleSummaryModel(id: pin.id)
        }
    }

    func installedModelURL(for tierID: String) async -> URL? {
        await store.installedModelURL(for: tierID)
    }

    func resolvedInferenceTarget() async -> (
        selection: LocalLLMTierSelection,
        model: LocalLLMInstalledModel,
        url: URL,
        modelId: String,
        promptVersion: String
    )? {
        if !ready {
            await refresh()
        }
        guard let catalog, let selection, selection.status == .selected else { return nil }
        guard let verified = await store.verifiedSummaryModel(
            for: selection.tierID,
            catalog: catalog,
            allowedPins: allowedPins,
            verifyHashOnDisk: true
        ) else {
            return nil
        }
        let promptVersion = catalog.summaryPrompt ?? PersistedMeetingSummary.currentPromptVersion
        return (selection, verified.model, verified.url, verified.model.canonicalModelId, promptVersion)
    }

    func refresh() async {
        let store = self.store
        let root = Self.appData
        let (loadedCatalog, probedHardware, installedList) = await Task.detached(priority: .utility) {
            let catalog = try? LocalLLMTierCatalog.loadBundled(verifyPin: true)
            let hardware = MacOSHardwareProbe.probeSync(diskPath: root)
            let tierIDs = catalog?.tiers.map(\.id) ?? ["low-ram", "balanced", "quality"]
            let installed = await store.allInstalledModels(tierIDs: tierIDs)
            return (catalog, hardware, installed)
        }.value

        catalog = loadedCatalog
        hardware = probedHardware
        installedByTier = Dictionary(uniqueKeysWithValues: installedList.map { ($0.tierID, $0) })
        recomputeSelection()
        ready = true
    }

    private func recomputeSelection() {
        guard let catalog, let hardware else {
            selection = nil
            return
        }
        selection = LocalLLMTierSelector.select(
            hardware: hardware,
            catalog: catalog,
            overrideTierID: overrideTierID
        )
    }

    func chooseLocalGGUF() {
        guard !busy, hasApprovedSummaryPinForSelectedTier, let tierID = activeTierID else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        if let ggufType = UTType(filenameExtension: "gguf") {
            panel.allowedContentTypes = [ggufType]
        }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        importGGUF(from: url, tierID: tierID)
    }

    func importGGUF(from sourceURL: URL, tierID: String? = nil) {
        guard !busy else { return }
        let targetTierID = tierID ?? activeTierID ?? "balanced"
        let catalog = self.catalog
        let allowedPins = self.allowedPins
        busy = true
        progress = 0
        errorMessage = nil
        let store = self.store
        let beforeChange = self.onBeforeModelChange

        operation = Task { [weak self] in
            defer {
                self?.busy = false
                self?.progress = nil
                self?.operation = nil
            }
            do {
                // D123: A file selected under a tier name cannot establish model identity.
                // Hash the file and match it against a published summary model pin first.
                let actualSHA = try await Task.detached(priority: .userInitiated) {
                    try LocalLLMModelStore.sha256Hex(ofFileAt: sourceURL)
                }.value
                guard let catalog,
                      let matchedPin = allowedPins.first(where: {
                          $0.sourceSHA256 == actualSHA && catalog.isEligibleSummaryModel(id: $0.id, forTier: targetTierID)
                      }) else {
                    throw LocalLLMModelStoreError.unverifiedModelIdentity(sourceURL.lastPathComponent)
                }
                if let beforeChange {
                    await beforeChange()
                }
                let installed = try await store.installFromLocalFile(
                    sourceURL,
                    tierID: targetTierID,
                    modelID: matchedPin.id,
                    expectedSHA256: matchedPin.sourceSHA256
                ) { [weak self] value in
                    Task { @MainActor in
                        self?.progress = value
                    }
                }
                self?.installedByTier[installed.tierID] = installed
            } catch is CancellationError {
                // User cancelled; keep error message clear.
            } catch {
                self?.errorMessage = Self.describe(error)
            }
        }
    }

    func download(spec: LocalLLMDownloadSpec) {
        guard !busy else { return }
        busy = true
        progress = 0
        errorMessage = nil
        let store = self.store
        let beforeChange = self.onBeforeModelChange

        operation = Task { [weak self] in
            defer {
                self?.busy = false
                self?.progress = nil
                self?.operation = nil
            }
            do {
                if let beforeChange {
                    await beforeChange()
                }
                let installed = try await store.download(spec) { [weak self] value in
                    Task { @MainActor in
                        self?.progress = value
                    }
                }
                self?.installedByTier[installed.tierID] = installed
            } catch is CancellationError {
                // User cancelled.
            } catch let urlError as URLError where urlError.code == .cancelled {
                // User cancelled.
            } catch {
                self?.errorMessage = Self.describe(error)
            }
        }
    }

    func cancelOperation() {
        operation?.cancel()
    }

    func removeInstalled(tierID: String) {
        guard !busy else { return }
        busy = true
        errorMessage = nil
        let store = self.store
        let beforeChange = self.onBeforeModelChange

        operation = Task { [weak self] in
            defer {
                self?.busy = false
                self?.operation = nil
            }
            if let beforeChange {
                await beforeChange()
            }
            do {
                try await store.remove(tierID: tierID)
                self?.installedByTier.removeValue(forKey: tierID)
            } catch {
                self?.errorMessage = Self.describe(error)
            }
        }
    }

    static func describe(_ error: Error) -> String {
        if let storeError = error as? LocalLLMModelStoreError {
            switch storeError {
            case .diskSpace(let required, let available):
                return "Not enough disk space (\(LibraryFormat.size(bytes: Int64(required))) required, \(LibraryFormat.size(bytes: Int64(available))) available)."
            case .checksumMismatch:
                return "Downloaded model failed SHA-256 verification."
            case .unverifiedModelIdentity(let name):
                return UXText.text("errors.modelDownloadFailed.line", ["model": name])
            case .truncatedDownload:
                return "Model download was incomplete."
            case .unsafeOrigin:
                return "Model download URL is not from dist.gocassini.com."
            case .directoryCreationFailed:
                return "Could not create local model storage directory."
            case .fileNotFound:
                return "Selected GGUF model file could not be found."
            case .httpError(let status):
                return "Model download failed (HTTP \(status))."
            case .invalidIdentifier, .installationFailed:
                return "Could not install local model."
            }
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .timedOut:
                return "Model download timed out."
            case .notConnectedToInternet, .networkConnectionLost, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed:
                return "No internet connection available for model download."
            default:
                break
            }
        }
        return error.localizedDescription
    }
}
