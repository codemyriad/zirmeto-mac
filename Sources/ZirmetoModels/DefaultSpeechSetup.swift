// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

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
        // ByteCountFormatter respects Locale.autoupdatingCurrent when formatting,
        // and we apply MeasurementFormatter for explicit locale overrides in tests.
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

/// D-1662 / D-1666: Production sequential installer orchestration for unified default setup.
/// Shared between `SpeechModelController.downloadDefaultSetup()` and `DefaultSpeechSetupTests`
/// so consent, cancellation, partial-failure retry, and verified-install reuse are directly tested.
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
                // Continue remaining components so working parts stay installed.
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

/// D-1666: Coordinates asynchronous Library scan completion with asynchronous speech model
/// inventory verification so recordings scanned before inventory finishes are never stranded.
public final class SpeechReadinessQueueGate: @unchecked Sendable {
    private let lock = NSLock()
    private var speechReady = false
    private var awaitingRecordings: [String] = []

    public init() {}

    /// Called when Library scan delivers recordings with `transcript == .none`.
    /// Returns recordings that can be enqueued immediately (empty if speech model is not yet ready).
    public func libraryScanned(untranscribedIDs: [String]) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        awaitingRecordings = untranscribedIDs
        return speechReady ? untranscribedIDs : []
    }

    /// Called when offline inventory verification establishes speech model readiness.
    /// Returns recordings to reconsider immediately on the false -> true transition.
    public func inventoryUpdated(speechReady nowReady: Bool) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        let transitionedToReady = !speechReady && nowReady
        speechReady = nowReady
        return transitionedToReady ? awaitingRecordings : []
    }
}
