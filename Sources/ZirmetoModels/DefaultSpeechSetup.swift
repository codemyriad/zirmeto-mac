// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Observation

/// D-1662 / D-1666: Unified default setup plan covering Cohere Transcribe 2 Nano,
/// Nemotron 3 Diarization ("Tell speakers apart"), and CAM++ saved-voice recognition
/// ("Recognize saved voices"). Remaining bytes are always computed dynamically from
/// local manifests minus verified existing installations.
public struct DefaultSpeechSetupPlan: Sendable, Equatable {
    public enum ComponentKind: String, CaseIterable, Sendable, Equatable {
        case cohereNano
        case nemotronDiarization
        case savedVoices

        public var pin: ModelPin {
            switch self {
            case .cohereNano: return .cohereNano
            case .nemotronDiarization: return .nemotronDiarization
            case .savedVoices: return .savedVoices
            }
        }
    }

    public struct Component: Sendable, Equatable {
        public let kind: ComponentKind
        public let compressedBytes: UInt64
        public let rawBytes: UInt64
        public let spaceRequired: UInt64
        public let installed: Bool

        public init(
            kind: ComponentKind,
            compressedBytes: UInt64,
            rawBytes: UInt64,
            spaceRequired: UInt64,
            installed: Bool
        ) {
            self.kind = kind
            self.compressedBytes = compressedBytes
            self.rawBytes = rawBytes
            self.spaceRequired = spaceRequired
            self.installed = installed
        }

        public init(kind: ComponentKind, plan: ModelPlan, installed: Bool) {
            self.init(
                kind: kind,
                compressedBytes: plan.compressedBytes,
                rawBytes: plan.rawBytes,
                spaceRequired: plan.spaceRequired,
                installed: installed
            )
        }
    }

    public let components: [Component]

    public init(components: [Component]) {
        self.components = components
    }

    public var missingComponents: [Component] {
        components.filter { !$0.installed }
    }

    public var installedComponents: [Component] {
        components.filter(\.installed)
    }

    public var isComplete: Bool {
        missingComponents.isEmpty
    }

    public var hasSpeechModel: Bool {
        components.contains { $0.kind == .cohereNano && $0.installed }
    }

    /// Exact sum of compressed bytes remaining to download across missing components.
    public var remainingCompressedBytes: UInt64 {
        missingComponents.reduce(0) { $0 + $1.compressedBytes }
    }

    /// Exact sum of decoded installed bytes for missing components.
    public var remainingRawBytes: UInt64 {
        missingComponents.reduce(0) { $0 + $1.rawBytes }
    }

    /// Peak free disk space needed when downloading missing components sequentially:
    /// each step holds previously installed missing raw bytes plus the current
    /// component's compressed + decoded staging reserve.
    public var peakSpaceRequired: UInt64 {
        var accumulatedRaw: UInt64 = 0
        var peak: UInt64 = 0
        for component in missingComponents {
            peak = max(peak, accumulatedRaw + component.spaceRequired)
            accumulatedRaw += component.rawBytes
        }
        return peak
    }

    /// Round the total remaining compressed bytes up once to whole megabytes (decimal,
    /// matching macOS ByteCountFormatter `.file` style):
    /// - 389,507,830 bytes -> 390,000,000 bytes (390 MB)
    /// - 27,138,478 bytes -> 28,000,000 bytes (28 MB)
    /// - 0 bytes -> 0 bytes
    public static func roundedUpTransferBytes(_ bytes: UInt64) -> Int64 {
        guard bytes > 0 else { return 0 }
        let megabyte: UInt64 = 1_000_000
        let rounded = ((bytes + megabyte - 1) / megabyte) * megabyte
        return Int64(min(rounded, UInt64(Int64.max)))
    }

    /// Localized rounded-up transfer size string (e.g. "390 MB", "28 MB").
    public static func formatRoundedTransferSize(_ bytes: UInt64, locale: Locale = .autoupdatingCurrent) -> String {
        let rounded = roundedUpTransferBytes(bytes)
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.allowedUnits = rounded >= 1_000_000_000 ? [.useGB] : [.useMB]
        formatter.allowsNonnumericFormatting = false
        formatter.includesUnit = true
        formatter.zeroPadsFractionDigits = false
        if locale.identifier == Locale.autoupdatingCurrent.identifier {
            return formatter.string(fromByteCount: rounded)
        }
        let mf = MeasurementFormatter()
        mf.locale = locale
        mf.unitStyle = .medium
        mf.unitOptions = .providedUnit
        mf.numberFormatter.maximumFractionDigits = rounded >= 1_000_000_000 ? 1 : 0
        if rounded >= 1_000_000_000 {
            return mf.string(from: Measurement(value: Double(rounded) / 1_000_000_000.0, unit: UnitInformationStorage.gigabytes))
        }
        return mf.string(from: Measurement(value: Double(rounded) / 1_000_000.0, unit: UnitInformationStorage.megabytes))
    }

    /// Offline inspection of all three default setup components from bundled manifests.
    /// Applies backup exclusion to any existing model/staging directories without network I/O,
    /// and verifies speaker model hashes by default so same-size corruption is detected and
    /// offered for unified retry.
    public static func inspect(
        appData: URL,
        cohereManifest: URL?,
        voiceManifest: URL?,
        verifyCohereHashes: Bool = true,
        verifySpeakerHashes: Bool = true
    ) -> (cohereValid: Bool, plan: DefaultSpeechSetupPlan) {
        ModelStorage.applyBackupExclusionToExistingStorage(in: appData)
        var components: [Component] = []

        let coherePlan = cohereManifest.flatMap { try? ModelManifest.plan(Data(contentsOf: $0), pin: .cohereNano) }
        let cohereValid = coherePlan.map { ModelStorage.isInstalled($0, in: appData, verifyHashes: verifyCohereHashes) } ?? false
        if let coherePlan {
            components.append(.init(kind: .cohereNano, plan: coherePlan, installed: cohereValid))
        }

        let voiceData = voiceManifest.flatMap { try? Data(contentsOf: $0) }
        if let diarizationPlan = voiceData.flatMap({ try? ModelManifest.plan($0, pin: .nemotronDiarization) }) {
            let diarizationValid = ModelStorage.isInstalled(diarizationPlan, in: appData, verifyHashes: verifySpeakerHashes)
            components.append(.init(kind: .nemotronDiarization, plan: diarizationPlan, installed: diarizationValid))
        }
        if let voicesPlan = voiceData.flatMap({ try? ModelManifest.plan($0, pin: .savedVoices) }) {
            let voicesValid = ModelStorage.isInstalled(voicesPlan, in: appData, verifyHashes: verifySpeakerHashes)
            components.append(.init(kind: .savedVoices, plan: voicesPlan, installed: voicesValid))
        }

        return (cohereValid, DefaultSpeechSetupPlan(components: components))
    }
}

/// D-1662 / D-1666: Sequential installer execution for unified default setup.
public enum DefaultSpeechSetupCoordinator {
    public enum Outcome: Sendable, Equatable {
        case alreadyComplete
        case completed
        case cancelled
        case partialFailure(firstFailed: DefaultSpeechSetupPlan.ComponentKind)
    }

    public static func run(
        plan: DefaultSpeechSetupPlan,
        install: @escaping @Sendable (DefaultSpeechSetupPlan.ComponentKind, @escaping @Sendable (Double) -> Void) async throws -> Void,
        onProgress: @escaping @Sendable (Double) -> Void,
        onComponentInstalled: @escaping @Sendable (DefaultSpeechSetupPlan.ComponentKind) async -> Void
    ) async -> Outcome {
        let missing = plan.missingComponents
        if missing.isEmpty {
            return .alreadyComplete
        }
        let totalBytes = Double(max(1, plan.remainingCompressedBytes))
        var completedBytes: Double = 0
        var firstFailed: DefaultSpeechSetupPlan.ComponentKind?
        var cancelled = false

        for component in missing {
            if Task.isCancelled {
                cancelled = true
                break
            }
            let componentBytes = Double(component.compressedBytes)
            let baseBytes = completedBytes
            do {
                try await install(component.kind) { fraction in
                    let clamped = min(1.0, max(0.0, fraction))
                    let overall = min(1.0, max(0.0, (baseBytes + clamped * componentBytes) / totalBytes))
                    onProgress(overall)
                }
                completedBytes += componentBytes
                onProgress(min(1.0, completedBytes / totalBytes))
                await onComponentInstalled(component.kind)
            } catch is CancellationError {
                cancelled = true
                break
            } catch {
                if firstFailed == nil {
                    firstFailed = component.kind
                }
            }
        }

        if cancelled {
            return .cancelled
        }
        if let firstFailed {
            return .partialFailure(firstFailed: firstFailed)
        }
        return .completed
    }
}

/// D-1662 / D-1666: Production unified default-setup state machine & controller with
/// injectable installer, speaker-refresh, and queue-reconsideration dependencies.
///
/// Key invariants:
/// - Zero transfers on init, offline inventory, or dismissal.
/// - While `downloadDefaultSetup()` is running, `deferringAutomaticTranscription` stays
///   true until setup finishes/cancels/fails AND speaker controllers have refreshed, so
///   recordings stopped between Cohere and speaker downloads are never transcribed without
///   speaker separation/recognition.
/// - When offline inventory establishes readiness (including after an earlier Library scan),
///   `onReconsiderQueue` is invoked immediately so awaiting recordings are never stranded.
@MainActor @Observable public final class DefaultSpeechSetupController {
    public static let dismissedPreferenceKey = "ZirmetoDefaultSpeechSetupDismissed"

    public private(set) var plan: DefaultSpeechSetupPlan = DefaultSpeechSetupPlan(components: [])
    public private(set) var busy = false
    public private(set) var progress: Double?
    public private(set) var failedComponent: DefaultSpeechSetupPlan.ComponentKind?
    public private(set) var deferringAutomaticTranscription = false
    public private(set) var dismissal: SpeechSetupDismissal

    public var showsBanner: Bool {
        dismissal.showBanner(missingAny: !plan.isComplete && !plan.components.isEmpty, busy: busy)
    }

    @ObservationIgnored private let appDataProvider: @Sendable () -> URL
    @ObservationIgnored private let cohereManifestProvider: @Sendable () -> URL?
    @ObservationIgnored private let voiceManifestProvider: @Sendable () -> URL?
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let installer: @Sendable (DefaultSpeechSetupPlan.ComponentKind, @escaping @Sendable (Double) -> Void) async throws -> Void
    @ObservationIgnored private let cancelActiveInstall: @Sendable () -> Void
    @ObservationIgnored private let inspectHook: (@Sendable () async -> Void)?
    @ObservationIgnored private let onRefreshSpeakers: @MainActor () async -> Void
    @ObservationIgnored private let onCohereVerified: @MainActor (Bool) -> Void
    @ObservationIgnored private let isSpeechReady: @MainActor () -> Bool
    @ObservationIgnored private let onReconsiderQueue: @MainActor () -> Void
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var operation: Task<Void, Never>?

    public var allowsAutomaticTranscription: Bool {
        isSpeechReady() && !deferringAutomaticTranscription
    }

    public init(
        appData: @escaping @Sendable () -> URL,
        cohereManifest: @escaping @Sendable () -> URL?,
        voiceManifest: @escaping @Sendable () -> URL?,
        defaults: UserDefaults,
        installer: @escaping @Sendable (DefaultSpeechSetupPlan.ComponentKind, @escaping @Sendable (Double) -> Void) async throws -> Void,
        cancelActiveInstall: @escaping @Sendable () -> Void = {},
        inspectHook: (@Sendable () async -> Void)? = nil,
        onRefreshSpeakers: @escaping @MainActor () async -> Void,
        onCohereVerified: @escaping @MainActor (Bool) -> Void,
        isSpeechReady: @escaping @MainActor () -> Bool,
        onReconsiderQueue: @escaping @MainActor () -> Void
    ) {
        self.appDataProvider = appData
        self.cohereManifestProvider = cohereManifest
        self.voiceManifestProvider = voiceManifest
        self.defaults = defaults
        self.installer = installer
        self.cancelActiveInstall = cancelActiveInstall
        self.inspectHook = inspectHook
        self.onRefreshSpeakers = onRefreshSpeakers
        self.onCohereVerified = onCohereVerified
        self.isSpeechReady = isSpeechReady
        self.onReconsiderQueue = onReconsiderQueue
        self.dismissal = .init(dismissed: defaults.bool(forKey: Self.dismissedPreferenceKey))
    }

    public func dismissBanner() {
        dismissal.dismiss()
        defaults.set(true, forKey: Self.dismissedPreferenceKey)
    }

    /// Surfaces the unified setup banner (for example when the user explicitly triggers
    /// Write down or import-with-write-down before any speech model is installed),
    /// clearing any prior "Not now" dismissal.
    public func presentBanner() {
        dismissal.reset()
        defaults.set(false, forKey: Self.dismissedPreferenceKey)
    }

    public func updatePlan(_ newPlan: DefaultSpeechSetupPlan) {
        plan = newPlan
    }

    /// Reconsiders awaiting Library recordings whenever automatic transcription is allowed
    /// (for example after explicitly selecting an installed speech model while not mid-setup).
    public func reconsiderQueueIfAllowed() {
        if allowsAutomaticTranscription {
            onReconsiderQueue()
        }
    }

    /// Offline inventory refresh (zero network calls). Updates plan and Cohere verification
    /// state, and reconsiders queued recordings if automatic transcription just became allowed.
    public func refreshInventory(verifyCohereHashes: Bool = true, verifySpeakerHashes: Bool = true) async {
        let wasAllowed = allowsAutomaticTranscription
        let appData = appDataProvider()
        let cohereManifest = cohereManifestProvider()
        let voiceManifest = voiceManifestProvider()
        let hook = inspectHook
        let computed = await Task.detached(priority: .utility) {
            if let hook { await hook() }
            return DefaultSpeechSetupPlan.inspect(
                appData: appData,
                cohereManifest: cohereManifest,
                voiceManifest: voiceManifest,
                verifyCohereHashes: verifyCohereHashes,
                verifySpeakerHashes: verifySpeakerHashes
            )
        }.value
        plan = computed.plan
        onCohereVerified(computed.cohereValid)
        if !wasAllowed && allowsAutomaticTranscription {
            onReconsiderQueue()
        }
    }

    /// Single explicit user-initiated setup covering Cohere + Nemotron diarization + CAM++.
    /// Defers automatic transcription until setup completes/cancels/fails AND speaker
    /// controllers have refreshed, so recordings stopped mid-setup get full speaker features.
    public func downloadDefaultSetup() {
        guard !busy else { return }
        dismissal.reset()
        defaults.set(false, forKey: Self.dismissedPreferenceKey)
        generation = UUID()
        let token = generation
        busy = true
        deferringAutomaticTranscription = true
        progress = 0
        failedComponent = nil

        let appData = appDataProvider()
        let cohereManifest = cohereManifestProvider()
        let voiceManifest = voiceManifestProvider()
        let installer = self.installer

        operation = Task { [weak self] in
            defer {
                if let self, self.generation == token {
                    self.busy = false
                    self.progress = nil
                    self.deferringAutomaticTranscription = false
                    self.operation = nil
                }
            }

            let initial = await Task.detached(priority: .utility) {
                DefaultSpeechSetupPlan.inspect(
                    appData: appData,
                    cohereManifest: cohereManifest,
                    voiceManifest: voiceManifest,
                    verifyCohereHashes: true,
                    verifySpeakerHashes: true
                )
            }.value
            guard let self, self.generation == token else { return }
            self.plan = initial.plan

            let outcome = await DefaultSpeechSetupCoordinator.run(
                plan: initial.plan,
                install: installer,
                onProgress: { [weak self] overall in
                    Task { @MainActor in
                        guard let self, self.generation == token else { return }
                        self.progress = overall
                    }
                },
                onComponentInstalled: { _ in
                    // Do not activate automatic transcription mid-setup while speaker
                    // models are still downloading; activate once setup finishes and
                    // speaker controllers have refreshed.
                }
            )
            guard self.generation == token else { return }

            // Refresh speaker controllers first so diarization + CAM++ leases are ready
            // before any awaiting recordings are reconsidered.
            await self.onRefreshSpeakers()
            guard self.generation == token else { return }

            let finalState = await Task.detached(priority: .utility) {
                DefaultSpeechSetupPlan.inspect(
                    appData: appData,
                    cohereManifest: cohereManifest,
                    voiceManifest: voiceManifest,
                    verifyCohereHashes: true,
                    verifySpeakerHashes: true
                )
            }.value
            guard self.generation == token else { return }

            self.plan = finalState.plan
            self.onCohereVerified(finalState.cohereValid)
            if case .partialFailure(let failed) = outcome {
                self.failedComponent = failed
            }
            self.deferringAutomaticTranscription = false
            if self.allowsAutomaticTranscription {
                self.onReconsiderQueue()
            }
        }
    }

    public func cancelDefaultSetup() {
        operation?.cancel()
        cancelActiveInstall()
    }

    public func waitForOperation() async {
        await operation?.value
    }
}

/// D-1662 / D-1666: Production queue-gating and no-model decision rules shared by
/// `TranscriptionQueue` and `LibraryImportCoordinator` so recordings wait for setup
/// instead of being marked `.failed` when no speech model is installed.
public enum SpeechTranscriptionGate {
    public enum TranscriptStatus: String, Sendable, Equatable, CaseIterable {
        case none
        case queued
        case running
        case done
        case failed
        case damaged
    }

    public enum AutomaticDecision: Sendable, Equatable {
        case enqueue
        case skipRecordOnly
        case waitForSpeechModel
    }

    public enum ExplicitWriteDownDecision: Sendable, Equatable {
        case enqueue
        case promptSetup
    }

    public enum MissingModelDisposition: Sendable, Equatable {
        case deferForSetup
        case runFixtureWorker
    }

    /// Automatic scheduling rule for `TranscriptionQueue.consider(_:automatic:)`:
    /// when `!speechReady`, skip all automatic candidates (`.none`, `.queued`, `.running`)
    /// so pre-update or pause-for-resume recordings wait until a speech model is ready.
    public static func automaticDecision(
        status: TranscriptStatus,
        recordOnly: Bool,
        speechReady: Bool
    ) -> AutomaticDecision {
        if !speechReady {
            return .waitForSpeechModel
        }
        if recordOnly, status == .none {
            return .skipRecordOnly
        }
        return .enqueue
    }

    /// Explicit user action (`writeDown` / import with write-down):
    /// when no speech model is ready, surface the unified setup prompt instead of
    /// enqueueing a job that has no model to run.
    public static func explicitWriteDownDecision(hasReadySpeechModel: Bool) -> ExplicitWriteDownDecision {
        hasReadySpeechModel ? .enqueue : .promptSetup
    }

    /// Worker launch fallback if a queued job reaches execution without a ready model
    /// (for example after a model was removed while queued): defer back to waiting
    /// instead of marking the recording `.failed`.
    public static func missingModelDisposition(fixtureOverridesWorker: Bool) -> MissingModelDisposition {
        fixtureOverridesWorker ? .runFixtureWorker : .deferForSetup
    }
}
