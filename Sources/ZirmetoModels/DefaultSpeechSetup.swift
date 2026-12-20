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
}
