// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import Observation
import ZirmetoModels
import ZirmetoParakeet
import ZirmetoCohere
import ZirmetoTranscription

/// Persistent model choice and owned downloads survive Settings being closed.
/// Only an explicit Download action constructs a network client.
/// D-1662 / D-1666: Recommends Cohere Transcribe 2 Nano + Nemotron diarization +
/// CAM++ saved-voice recognition together in one explicit download; keeps weights
/// in per-user Application Support outside the app bundle across Mac updates;
/// retires Whistle and keeps Parakeet Ultra optional.
@MainActor @Observable final class SpeechModelController {
    static let shared = SpeechModelController()
    private static let preference = "ZirmetoSpeechModel"
    private static let adoptedPreference = "ZirmetoParakeetAdoptedRevision"
    private static let announcedPreference = "ZirmetoParakeetAnnouncedRevision"
    private static let pendingAnnouncementPreference = "ZirmetoParakeetPendingAnnouncement"
    private static let setupDismissedPreference = "ZirmetoDefaultSpeechSetupDismissed"

    private var adoption: SpeechModelAdoption
    private var setupDismissal: SpeechSetupDismissal

    var choice: SpeechModelAdoption.Choice { adoption.choice }
    var usesParakeet: Bool { adoption.choice == .parakeet }
    var usesCohereNano: Bool { adoption.choice == .cohereNano }
    var hasReadySpeechModel: Bool { adoption.hasReadySpeechModel }
    var canAnnounceDefault: Bool { adoption.canAnnounce }
    var hasAnnouncedDefault: Bool { adoption.announcedRevision == ParakeetPin.sourceSHA256 }

    private(set) var recommendationReady = false
    private(set) var recommendationMemoryBytes: UInt64 = 0
    private(set) var recommendationCapable = false
    private(set) var recommendationDiskAvailable = false

    private(set) var downloaded = false
    private(set) var busy = false
    private(set) var progress: Double?
    private(set) var message: String?
    private(set) var failedDownload = false
    private var removalConfirmation = ModelRemovalConfirmation()
    var confirmingRemoval: Bool {
        get { removalConfirmation.pending }
        set { if !newValue { removalConfirmation.cancel() } }
    }
    var canRemove: Bool { downloaded && !busy && !setupBusy && progress == nil }

    private(set) var cohereDownloaded = false
    private(set) var cohereBusy = false
    private(set) var cohereProgress: Double?
    private(set) var cohereFailedDownload = false
    private var cohereRemovalConfirmation = ModelRemovalConfirmation()
    var confirmingCohereRemoval: Bool {
        get { cohereRemovalConfirmation.pending }
        set { if !newValue { cohereRemovalConfirmation.cancel() } }
    }
    var canRemoveCohere: Bool { cohereDownloaded && !cohereBusy && !setupBusy && cohereProgress == nil }

    // Unified default setup (Cohere + Nemotron diarization + CAM++ saved voices)
    private(set) var setupPlan: DefaultSpeechSetupPlan = DefaultSpeechSetupPlan(components: [])
    private(set) var setupBusy = false
    private(set) var setupProgress: Double?
    private(set) var setupMessage: String?
    private(set) var setupFailed = false

    var showsSetupBanner: Bool {
        setupDismissal.showBanner(missingAny: !setupPlan.isComplete && !setupPlan.components.isEmpty, busy: setupBusy)
    }
    var anyBusy: Bool { busy || cohereBusy || setupBusy }

    @ObservationIgnored private var recommendationSerial: UInt64 = 0
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var cohereGeneration = UUID()
    @ObservationIgnored private var setupGeneration = UUID()
    @ObservationIgnored private var refreshed = false
    @ObservationIgnored private var client: ModelDownloadClient?
    @ObservationIgnored private var operation: Task<Void, Never>?
    @ObservationIgnored private var cohereClient: ModelDownloadClient?
    @ObservationIgnored private var cohereOperation: Task<Void, Never>?
    @ObservationIgnored private var setupClient: ModelDownloadClient?
    @ObservationIgnored private var setupOperation: Task<Void, Never>?
    @ObservationIgnored private var inventory: Task<(parakeetValid: Bool, parakeetExists: Bool, cohereValid: Bool, cohereExists: Bool, setupPlan: DefaultSpeechSetupPlan), Never>?

    init() {
        let defaults = RecordingPreferences.defaults
        let saved = defaults.string(forKey: Self.preference)
        let initialChoice: SpeechModelAdoption.Choice
        if saved == ParakeetPin.transcriptModel {
            initialChoice = .parakeet
        } else {
            // Cohere Nano is the recommended default; legacy "whistle" migrates cleanly.
            initialChoice = .cohereNano
        }
        adoption = .init(
            choice: initialChoice,
            adoptedRevision: defaults.string(forKey: Self.adoptedPreference),
            announcedRevision: defaults.string(forKey: Self.announcedPreference),
            pendingAnnouncementRevision: defaults.string(forKey: Self.pendingAnnouncementPreference)
        )
        setupDismissal = .init(dismissed: defaults.bool(forKey: Self.setupDismissedPreference))
    }

    func dismissSetupBanner() {
        setupDismissal.dismiss()
        RecordingPreferences.defaults.set(true, forKey: Self.setupDismissedPreference)
    }

    func transcriptionFinished(engine: String, succeeded: Bool) {
        // Retained as a hook for telemetry-free post-transcription state if needed.
        _ = (engine, succeeded)
    }

    func takeDefaultAnnouncement() -> Bool {
        guard adoption.takeAnnouncement() else { return false }
        persistChoice()
        return true
    }

    private func persistChoice() {
        let defaults = RecordingPreferences.defaults
        let stored: String
        switch adoption.choice {
        case .parakeet: stored = ParakeetPin.transcriptModel
        case .cohereNano: stored = CoherePin.transcriptModel
        }
        defaults.set(stored, forKey: Self.preference)
        defaults.set(adoption.adoptedRevision, forKey: Self.adoptedPreference)
        defaults.set(adoption.announcedRevision, forKey: Self.announcedPreference)
        defaults.set(adoption.pendingAnnouncementRevision, forKey: Self.pendingAnnouncementPreference)
    }

    private func adoptVerifiedParakeetInstallation(adoptAsChoice: Bool) async {
        let token = generation
        adoption.verified(ParakeetPin.sourceSHA256, adoptAsChoice: adoptAsChoice)
        persistChoice()
        let legacy = ModelPin.parakeetUltraLegacy
        let old = Self.appData.appendingPathComponent("models/" + legacy.id + "/" + legacy.sourceSHA256)
        let partial = Self.appData.appendingPathComponent("model-downloads/" + legacy.id + "/" + legacy.sourceSHA256)
        guard FileManager.default.fileExists(atPath: old.path) || FileManager.default.fileExists(atPath: partial.path) else { return }
        do {
            let manifest = Bundle.main.url(forResource: "model-manifest", withExtension: "json", subdirectory: "Parakeet")!
            let plan = try ModelManifest.plan(Data(contentsOf: manifest), pin: .parakeetUltra)
            try await ModelDownloader(appData: Self.appData, userAgent: ModelUserAgent.app()).removeSuperseded(legacy, afterVerifying: plan)
        } catch {
            if generation == token { refreshed = false }
        }
    }

    func refreshRecommendation() async {
        recommendationSerial &+= 1
        let serial = recommendationSerial
        recommendationReady = false
        let appData = Self.appData
        let manifest = Bundle.main.url(forResource: "model-manifest", withExtension: "json", subdirectory: "Parakeet")!
        let app = Bundle.main.bundleURL
        #if DEBUG
        let memory = SettingsFixture.speechMemory ?? ProcessInfo.processInfo.physicalMemory
        #else
        let memory = ProcessInfo.processInfo.physicalMemory
        #endif
        #if arch(arm64) || arch(x86_64)
        let architecture = true
        #else
        let architecture = false
        #endif
        let status = await Task.detached(priority: .utility) {
            let files = FileManager.default
            let runtime = ["Contents/MacOS/zirmeto-parakeet-worker", "Contents/Frameworks/libsherpa-onnx-c-api.dylib", "Contents/Frameworks/libonnxruntime.dylib"]
                .allSatisfy { files.isReadableFile(atPath: app.appendingPathComponent($0).path) }
            var volume = appData
            while !files.fileExists(atPath: volume.path), volume.path != "/" { volume.deleteLastPathComponent() }
            let values = try? files.attributesOfFileSystem(forPath: volume.path)
            let disk = (values?[.systemFreeSize] as? NSNumber).flatMap { free in
                (values?[.systemSize] as? NSNumber).map { ModelDiskSpace(free: free.uint64Value, total: $0.uint64Value) }
            }
            let plan = try? ModelManifest.plan(Data(contentsOf: manifest), pin: .parakeetUltra)
            return ParakeetSuggestionEligibility(
                physicalMemory: memory,
                architectureSupported: architecture,
                runtimeAvailable: runtime,
                disk: disk,
                requiredStorage: plan?.spaceRequired ?? UInt64.max
            )
        }.value
        guard recommendationSerial == serial else { return }
        recommendationMemoryBytes = memory
        recommendationCapable = status.capable
        recommendationDiskAvailable = status.enoughDisk
        recommendationReady = true
    }

    static var appData: URL {
        #if DEBUG
        if let id = SettingsFixture.id {
            return SettingsFixture.temporaryDirectory.appendingPathComponent("ZirmetoSpeechModels-" + id.uuidString)
        }
        #endif
        return ModelStorage.appData
    }
    static var modelDirectory: URL { appData.appendingPathComponent("models/" + ParakeetPin.id + "/" + ParakeetPin.sourceSHA256) }
    static var cohereModelDirectory: URL { appData.appendingPathComponent("models/" + CoherePin.id + "/" + CoherePin.sourceSHA256) }
    static var jobsDirectory: URL { appData.appendingPathComponent("speech-jobs") }

    nonisolated static var downloadBytes: Int64 {
        let url = Bundle.main.url(forResource: "model-manifest", withExtension: "json", subdirectory: "Parakeet")!
        return Int64(try! ModelManifest.plan(Data(contentsOf: url), pin: .parakeetUltra).compressedBytes)
    }
    nonisolated static var installedBytes: Int64 {
        let url = Bundle.main.url(forResource: "model-manifest", withExtension: "json", subdirectory: "Parakeet")!
        return Int64(try! ModelManifest.plan(Data(contentsOf: url), pin: .parakeetUltra).rawBytes)
    }
    nonisolated static var cohereDownloadBytes: Int64 {
        if let url = Bundle.main.url(forResource: "model-manifest", withExtension: "json", subdirectory: "Cohere"),
           let data = try? Data(contentsOf: url),
           let plan = try? ModelManifest.plan(data, pin: .cohereNano) {
            return Int64(plan.compressedBytes)
        }
        return 297_453_684
    }
    nonisolated static var cohereInstalledBytes: Int64 {
        if let url = Bundle.main.url(forResource: "model-manifest", withExtension: "json", subdirectory: "Cohere"),
           let data = try? Data(contentsOf: url),
           let plan = try? ModelManifest.plan(data, pin: .cohereNano) {
            return Int64(plan.rawBytes)
        }
        return 334_728_224
    }

    /// Build the dynamic default setup plan off the main thread from local manifests and
    /// verified per-user installations (zero network calls).
    nonisolated static func computeSetupPlan(
        appData: URL,
        cohereManifest: URL?,
        voiceManifest: URL?,
        verifyCohereHashes: Bool
    ) -> (cohereValid: Bool, plan: DefaultSpeechSetupPlan) {
        var components: [DefaultSpeechSetupPlan.Component] = []

        let coherePlan = cohereManifest.flatMap { try? ModelManifest.plan(Data(contentsOf: $0), pin: .cohereNano) }
        let cohereValid = coherePlan.map { ModelStorage.isInstalled($0, in: appData, verifyHashes: verifyCohereHashes) } ?? false
        if let coherePlan {
            components.append(.init(kind: .cohereNano, plan: coherePlan, installed: cohereValid))
        }

        let voiceData = voiceManifest.flatMap { try? Data(contentsOf: $0) }
        if let diarizationPlan = voiceData.flatMap({ try? ModelManifest.plan($0, pin: .nemotronDiarization) }) {
            let diarizationValid = ModelStorage.isInstalled(diarizationPlan, in: appData, verifyHashes: false)
            components.append(.init(kind: .nemotronDiarization, plan: diarizationPlan, installed: diarizationValid))
        }
        if let voicesPlan = voiceData.flatMap({ try? ModelManifest.plan($0, pin: .savedVoices) }) {
            let voicesValid = ModelStorage.isInstalled(voicesPlan, in: appData, verifyHashes: false)
            components.append(.init(kind: .savedVoices, plan: voicesPlan, installed: voicesValid))
        }

        return (cohereValid, DefaultSpeechSetupPlan(components: components))
    }

    func refresh() async {
        await refreshRecommendation()
        guard !refreshed, !busy, !cohereBusy, !setupBusy else { return }
        if inventory == nil {
            let model = Self.modelDirectory
            let cohereModel = Self.cohereModelDirectory
            let jobs = Self.jobsDirectory
            let appData = Self.appData
            let parakeetManifest = Bundle.main.url(forResource: "model-manifest", withExtension: "json", subdirectory: "Parakeet")!
            let cohereManifest = Bundle.main.url(forResource: "model-manifest", withExtension: "json", subdirectory: "Cohere")
            let voiceManifest = Bundle.main.url(forResource: "voice-model-manifest", withExtension: "json", subdirectory: "UX")
            let verifyParakeetHashes = adoption.adoptedRevision != ParakeetPin.sourceSHA256
            let verifyCohereHashes = adoption.cohereVerifiedRevision != CoherePin.sourceSHA256
            inventory = Task.detached(priority: .utility) {
                SpeechScratch.removeAbandoned(in: jobs)
                let parakeetPlan = try? ModelManifest.plan(Data(contentsOf: parakeetManifest), pin: .parakeetUltra)
                let parakeetValid = parakeetPlan.map { ModelStorage.isInstalled($0, in: appData, verifyHashes: verifyParakeetHashes) } ?? false
                let computed = Self.computeSetupPlan(
                    appData: appData,
                    cohereManifest: cohereManifest,
                    voiceManifest: voiceManifest,
                    verifyCohereHashes: verifyCohereHashes
                )
                return (
                    parakeetValid,
                    FileManager.default.fileExists(atPath: model.path),
                    computed.cohereValid,
                    FileManager.default.fileExists(atPath: cohereModel.path),
                    computed.plan
                )
            }
        }
        let token = generation
        let cohereToken = cohereGeneration
        let status = await inventory!.value
        guard token == generation, cohereToken == cohereGeneration else { return }
        inventory = nil
        refreshed = true
        downloaded = status.parakeetValid
        cohereDownloaded = status.cohereValid
        setupPlan = status.setupPlan

        if status.parakeetValid {
            await adoptVerifiedParakeetInstallation(adoptAsChoice: false)
        } else if usesParakeet || status.parakeetExists {
            removalConfirmation.cancel()
            await invalidModel(generation: token)
        } else {
            removalConfirmation.cancel()
            adoption.unavailable()
            persistChoice()
        }

        if status.cohereValid {
            adoption.cohereVerified(CoherePin.sourceSHA256)
            persistChoice()
        } else if status.cohereExists {
            cohereRemovalConfirmation.cancel()
            await invalidCohereModel(generation: cohereToken)
        } else {
            cohereRemovalConfirmation.cancel()
            adoption.cohereUnavailable()
            persistChoice()
        }
    }

    /// Recomputes `setupPlan` after individual diarization/voices downloads or removals.
    func refreshSetupPlanOnly() async {
        let appData = Self.appData
        let cohereManifest = Bundle.main.url(forResource: "model-manifest", withExtension: "json", subdirectory: "Cohere")
        let voiceManifest = Bundle.main.url(forResource: "voice-model-manifest", withExtension: "json", subdirectory: "UX")
        let verifyCohereHashes = adoption.cohereVerifiedRevision != CoherePin.sourceSHA256
        let computed = await Task.detached(priority: .utility) {
            Self.computeSetupPlan(
                appData: appData,
                cohereManifest: cohereManifest,
                voiceManifest: voiceManifest,
                verifyCohereHashes: verifyCohereHashes
            )
        }.value
        setupPlan = computed.plan
    }

    func choose(_ target: SpeechModelAdoption.Choice) {
        switch target {
        case .parakeet:
            guard downloaded else { return }
            adoption.choose(.parakeet)
        case .cohereNano:
            guard cohereDownloaded else { return }
            adoption.choose(.cohereNano)
        }
        persistChoice()
        TranscriptionQueue.shared.preemptFollowerForModelChange()
    }

    func chooseParakeet(_ value: Bool) {
        choose(value ? .parakeet : .cohereNano)
    }

    /// Single explicit user-initiated download covering all missing default components:
    /// Cohere Transcribe 2 Nano + Nemotron diarization + CAM++ saved-voice recognition.
    func downloadDefaultSetup() {
        guard !setupBusy, !cohereBusy else { return }
        setupDismissal.reset()
        RecordingPreferences.defaults.set(false, forKey: Self.setupDismissedPreference)
        cohereRemovalConfirmation.cancel()
        invalidateInventory()
        setupGeneration = UUID()
        let token = setupGeneration
        setupBusy = true
        setupProgress = 0
        setupMessage = nil
        setupFailed = false

        setupOperation = Task {
            defer {
                if setupGeneration == token {
                    setupBusy = false
                    setupProgress = nil
                    setupClient = nil
                    setupOperation = nil
                }
            }

            // Recompute exact missing components right before transfer so verified installs are never re-fetched.
            let appData = Self.appData
            let cohereManifest = Bundle.main.url(forResource: "model-manifest", withExtension: "json", subdirectory: "Cohere")
            let voiceManifest = Bundle.main.url(forResource: "voice-model-manifest", withExtension: "json", subdirectory: "UX")
            let initial = await Task.detached(priority: .utility) {
                Self.computeSetupPlan(appData: appData, cohereManifest: cohereManifest, voiceManifest: voiceManifest, verifyCohereHashes: false)
            }.value
            guard setupGeneration == token else { return }
            setupPlan = initial.plan
            let missing = initial.plan.missingComponents
            let totalBytes = Double(max(1, initial.plan.remainingCompressedBytes))

            if missing.isEmpty {
                cohereDownloaded = true
                adoption.cohereVerified(CoherePin.sourceSHA256)
                persistChoice()
                refreshed = true
                await DiarizationModelController.shared.refresh()
                await SavedVoicesController.shared.refresh()
                TranscriptionQueue.shared.consider(LibraryStore.shared.meetings, automatic: true)
                return
            }

            var completedBytes: Double = 0
            var failedModelName: String?

            for component in missing {
                if Task.isCancelled { break }
                let componentBytes = Double(component.compressedBytes)
                let baseBytes = completedBytes
                let client = ModelDownloadClient { [weak self] fraction in
                    Task { @MainActor in
                        guard let self, self.setupGeneration == token else { return }
                        let current = baseBytes + fraction * componentBytes
                        self.setupProgress = min(1.0, max(0.0, current / totalBytes))
                    }
                }
                self.setupClient = client
                let target: ModelDownloadClient.Target
                let localizedName: String
                switch component.kind {
                case .cohereNano:
                    target = .cohereNano
                    localizedName = UXText.text("models.cohereNano.name")
                case .nemotronDiarization:
                    target = .nemotronDiarization
                    localizedName = UXText.text("models.tellSpeakersApart.name")
                case .savedVoices:
                    target = .savedVoices
                    localizedName = UXText.text("models.recogniseVoices.name")
                }

                do {
                    _ = try await client.install(appData: appData, target: target)
                    guard setupGeneration == token else { return }
                    completedBytes += componentBytes
                    setupProgress = min(1.0, completedBytes / totalBytes)
                    if component.kind == .cohereNano {
                        cohereDownloaded = true
                        adoption.cohereVerified(CoherePin.sourceSHA256)
                        persistChoice()
                    }
                } catch is CancellationError {
                    // Classify cancellation separately from failure (BUG-CLASSES #15).
                    break
                } catch {
                    guard setupGeneration == token else { return }
                    if failedModelName == nil { failedModelName = localizedName }
                    // Continue with remaining components so partial failures keep working parts.
                }
            }

            guard setupGeneration == token else { return }
            self.setupClient = nil
            await DiarizationModelController.shared.refresh()
            await SavedVoicesController.shared.refresh()
            await refreshSetupPlanOnly()
            refreshed = true
            if let failedModelName {
                setupFailed = true
                setupMessage = UXText.mac("setup.partialFailure", ["model": failedModelName])
            }
            if hasReadySpeechModel {
                TranscriptionQueue.shared.consider(LibraryStore.shared.meetings, automatic: true)
            }
        }
    }

    func cancelDefaultSetup() {
        setupOperation?.cancel()
        setupClient?.cancel()
    }

    func download() {
        guard !busy else { return }
        removalConfirmation.cancel()
        invalidateInventory()
        generation = UUID()
        let token = generation
        busy = true
        progress = 0
        message = nil
        failedDownload = false
        let client = ModelDownloadClient { [weak self] value in
            Task { @MainActor in guard let self, self.generation == token else { return }; self.progress = value }
        }
        self.client = client
        operation = Task {
            defer {
                if self.client === client { progress = nil; self.client = nil; operation = nil }
                if generation == token { busy = false }
            }
            do {
                _ = try await client.install(appData: Self.appData, target: .parakeetUltra)
                guard generation == token else { return }
                downloaded = true
                refreshed = true
                // Explicit user download of optional Parakeet Ultra: adopt if user has no Cohere or chose Parakeet.
                await adoptVerifiedParakeetInstallation(adoptAsChoice: !cohereDownloaded || usesParakeet)
                if hasReadySpeechModel {
                    TranscriptionQueue.shared.consider(LibraryStore.shared.meetings, automatic: true)
                }
            } catch is CancellationError { }
            catch {
                guard generation == token else { return }
                failedDownload = true
                message = UXText.mac("models.downloadFailed", ["model": UXText.text("models.parakeetUltra.name")])
            }
        }
    }
    func cancelDownload() { operation?.cancel(); client?.cancel() }

    func downloadCohereNano() {
        guard !cohereBusy, !setupBusy else { return }
        cohereRemovalConfirmation.cancel()
        invalidateInventory()
        cohereGeneration = UUID()
        let token = cohereGeneration
        cohereBusy = true
        cohereProgress = 0
        message = nil
        cohereFailedDownload = false
        let client = ModelDownloadClient { [weak self] value in
            Task { @MainActor in guard let self, self.cohereGeneration == token else { return }; self.cohereProgress = value }
        }
        self.cohereClient = client
        cohereOperation = Task {
            defer {
                if self.cohereClient === client { cohereProgress = nil; self.cohereClient = nil; cohereOperation = nil }
                if cohereGeneration == token { cohereBusy = false }
            }
            do {
                _ = try await client.install(appData: Self.appData, target: .cohereNano)
                guard cohereGeneration == token else { return }
                cohereDownloaded = true
                refreshed = true
                adoption.cohereVerified(CoherePin.sourceSHA256)
                persistChoice()
                await refreshSetupPlanOnly()
                if hasReadySpeechModel {
                    TranscriptionQueue.shared.consider(LibraryStore.shared.meetings, automatic: true)
                }
            } catch is CancellationError { }
            catch {
                guard cohereGeneration == token else { return }
                cohereFailedDownload = true
                message = UXText.mac("models.downloadFailed", ["model": UXText.text("models.cohereNano.name")])
            }
        }
    }
    func cancelCohereDownload() { cohereOperation?.cancel(); cohereClient?.cancel() }

    #if DEBUG
    @ObservationIgnored var fixtureRemovalLockWaiting: (@Sendable () -> Void)?
    #endif

    func requestRemoval() {
        _ = removalConfirmation.request(removable: downloaded, idle: !busy && !setupBusy && progress == nil, generation: generation)
    }
    func cancelRemoval() {
        removalConfirmation.cancel()
    }
    func confirmRemoval() {
        guard removalConfirmation.confirm(removable: downloaded, idle: !busy && !setupBusy && progress == nil, generation: generation) else { return }
        remove()
    }
    func remove() {
        guard downloaded, !busy, !setupBusy, progress == nil else { return }
        removalConfirmation.cancel()
        invalidateInventory()
        let previousAdoption = adoption
        let wasSelected = usesParakeet
        generation = UUID()
        busy = true
        adoption.unavailable()
        persistChoice()
        if wasSelected { TranscriptionQueue.shared.preemptFollowerForModelChange() }
        operation = Task {
            defer { busy = false; operation = nil }
            do {
                let downloader: ModelDownloader
                #if DEBUG
                if SettingsFixture.id != nil, let waiting = fixtureRemovalLockWaiting {
                    downloader = ModelDownloader(appData: Self.appData, userAgent: ModelUserAgent.app(), fixtureRemovalLockWaiting: waiting)
                } else {
                    downloader = ModelDownloader(appData: Self.appData, userAgent: ModelUserAgent.app())
                }
                #else
                downloader = ModelDownloader(appData: Self.appData, userAgent: ModelUserAgent.app())
                #endif
                try await downloader.remove(.parakeetUltra)
                downloaded = false
                refreshed = true
                failedDownload = false
                if wasSelected {
                    message = UXText.mac(cohereDownloaded ? "models.parakeetUltra.removedFallback.cohere" : "models.parakeetUltra.removedFallback.none")
                }
            } catch {
                adoption = previousAdoption
                persistChoice()
                refreshed = false
                NSApp.presentError(error)
            }
        }
    }

    func requestCohereRemoval() {
        _ = cohereRemovalConfirmation.request(removable: cohereDownloaded, idle: !cohereBusy && !setupBusy && cohereProgress == nil, generation: cohereGeneration)
    }
    func cancelCohereRemoval() {
        cohereRemovalConfirmation.cancel()
    }
    func confirmCohereRemoval() {
        guard cohereRemovalConfirmation.confirm(removable: cohereDownloaded, idle: !cohereBusy && !setupBusy && cohereProgress == nil, generation: cohereGeneration) else { return }
        removeCohereNano()
    }
    func removeCohereNano() {
        guard cohereDownloaded, !cohereBusy, !setupBusy, cohereProgress == nil else { return }
        cohereRemovalConfirmation.cancel()
        invalidateInventory()
        let previousAdoption = adoption
        let wasSelected = usesCohereNano
        cohereGeneration = UUID()
        cohereBusy = true
        adoption.cohereUnavailable()
        persistChoice()
        if wasSelected { TranscriptionQueue.shared.preemptFollowerForModelChange() }
        cohereOperation = Task {
            defer { cohereBusy = false; cohereOperation = nil }
            do {
                try await ModelDownloader(appData: Self.appData, userAgent: ModelUserAgent.app()).remove(.cohereNano)
                cohereDownloaded = false
                refreshed = true
                cohereFailedDownload = false
                await refreshSetupPlanOnly()
                if wasSelected {
                    message = UXText.mac("models.cohereNano.removedFallback")
                }
            } catch {
                adoption = previousAdoption
                persistChoice()
                refreshed = false
                NSApp.presentError(error)
            }
        }
    }

    enum JobEngine: Sendable { case parakeet, cohereNano }
    enum JobLease: Sendable {
        case parakeet(ParakeetModelLease)
        case cohereNano(CohereModelLease)
        var directory: URL {
            switch self {
            case .parakeet(let lease): return lease.directory
            case .cohereNano(let lease): return lease.directory
            }
        }
    }
    struct JobModel: Sendable {
        let engine: JobEngine
        let lease: JobLease
        let generation: UUID
        var workerExecutableName: String {
            switch engine {
            case .parakeet: return "zirmeto-parakeet-worker"
            case .cohereNano: return "zirmeto-cohere-worker"
            }
        }
        var engineName: String {
            switch engine {
            case .parakeet: return "parakeet"
            case .cohereNano: return "cohere-nano"
            }
        }
    }

    /// The caller retains this lease until the worker exits. A concurrent Remove
    /// unlinks the installation, while this accepted job keeps its exact files.
    func modelForNewJob() async throws -> JobModel? {
        await refresh()
        if usesCohereNano, cohereDownloaded {
            let token = cohereGeneration
            let model = Self.cohereModelDirectory
            let jobs = Self.jobsDirectory
            do {
                let lease = try await Task.detached(priority: .userInitiated) {
                    try FileManager.default.createDirectory(at: jobs, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                    return try CohereModelLease(model: model, temporaryRoot: jobs)
                }.value
                return JobModel(engine: .cohereNano, lease: .cohereNano(lease), generation: token)
            } catch CohereFailure.invalidModel {
                await invalidCohereModel(generation: token)
                return nil
            }
        }
        guard usesParakeet, downloaded else { return nil }
        let token = generation
        let model = Self.modelDirectory
        let jobs = Self.jobsDirectory
        do {
            let lease = try await Task.detached(priority: .userInitiated) {
                try FileManager.default.createDirectory(at: jobs, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                return try ParakeetModelLease(model: model, temporaryRoot: jobs)
            }.value
            return JobModel(engine: .parakeet, lease: .parakeet(lease), generation: token)
        } catch ParakeetFailure.invalidModel {
            await invalidModel(generation: token)
            return nil
        }
    }

    func invalidModel(engine: JobEngine, generation token: UUID) async {
        switch engine {
        case .parakeet: await invalidModel(generation: token)
        case .cohereNano: await invalidCohereModel(generation: token)
        }
    }

    func invalidModel(generation token: UUID) async {
        guard token == generation else { return }
        removalConfirmation.cancel()
        invalidateInventory()
        let wasSelected = usesParakeet
        let previousAdoption = adoption
        generation = UUID()
        adoption.unavailable()
        persistChoice()
        if wasSelected { TranscriptionQueue.shared.preemptFollowerForModelChange() }
        let cleanupGeneration = generation
        busy = true
        defer { if cleanupGeneration == generation { busy = false } }
        do {
            let manifest = Bundle.main.url(forResource: "model-manifest", withExtension: "json", subdirectory: "Parakeet")!
            let plan = try ModelManifest.plan(Data(contentsOf: manifest), pin: .parakeetUltra)
            let removed = try await ModelDownloader(appData: Self.appData, userAgent: ModelUserAgent.app()).removeInvalid(plan)
            guard cleanupGeneration == generation else { return }
            downloaded = !removed
            refreshed = true
            failedDownload = false
            if !removed {
                adoption = previousAdoption
                await adoptVerifiedParakeetInstallation(adoptAsChoice: wasSelected)
            } else if wasSelected {
                message = UXText.mac(cohereDownloaded ? "models.parakeetUltra.invalidFallback.cohere" : "models.parakeetUltra.invalidFallback.none")
            }
        } catch {
            guard cleanupGeneration == generation else { return }
            refreshed = false
            NSApp.presentError(error)
        }
    }

    func invalidCohereModel(generation token: UUID) async {
        guard token == cohereGeneration else { return }
        cohereRemovalConfirmation.cancel()
        invalidateInventory()
        let wasSelected = usesCohereNano
        let previousAdoption = adoption
        cohereGeneration = UUID()
        adoption.cohereUnavailable()
        persistChoice()
        if wasSelected { TranscriptionQueue.shared.preemptFollowerForModelChange() }
        let cleanupGeneration = cohereGeneration
        cohereBusy = true
        defer { if cleanupGeneration == cohereGeneration { cohereBusy = false } }
        do {
            guard let manifest = Bundle.main.url(forResource: "model-manifest", withExtension: "json", subdirectory: "Cohere") else {
                cohereDownloaded = false
                refreshed = true
                cohereFailedDownload = false
                if wasSelected { message = UXText.mac("models.cohereNano.invalidFallback") }
                return
            }
            let plan = try ModelManifest.plan(Data(contentsOf: manifest), pin: .cohereNano)
            let removed = try await ModelDownloader(appData: Self.appData, userAgent: ModelUserAgent.app()).removeInvalid(plan)
            guard cleanupGeneration == cohereGeneration else { return }
            cohereDownloaded = !removed
            refreshed = true
            cohereFailedDownload = false
            if !removed {
                adoption = previousAdoption
                adoption.cohereVerified(CoherePin.sourceSHA256)
                persistChoice()
            } else if wasSelected {
                message = UXText.mac("models.cohereNano.invalidFallback")
            }
            await refreshSetupPlanOnly()
        } catch {
            guard cleanupGeneration == cohereGeneration else { return }
            refreshed = false
            NSApp.presentError(error)
        }
    }

    private func invalidateInventory() {
        inventory?.cancel()
        inventory = nil
        refreshed = false
    }

    #if DEBUG
    func waitForOperation() async {
        await operation?.value
        await cohereOperation?.value
        await setupOperation?.value
    }
    func reloadInventory() async {
        refreshed = false
        await refresh()
    }
    #endif
}
