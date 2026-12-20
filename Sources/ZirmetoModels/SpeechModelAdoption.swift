// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// D-1662 / D-1663 / D-1666: Two-model speech selection (Cohere Transcribe 2 Nano
/// recommended default; Parakeet Ultra optional by explicit consent; Whistle retired).
/// Explicit choices survive inventory refresh and relaunch until that installation
/// goes away. Missing/corrupt Cohere never silently switches to Parakeet.
public struct SpeechModelAdoption: Sendable, Equatable {
    public enum Choice: String, Sendable { case cohereNano, parakeet }
    public private(set) var choice: Choice
    public private(set) var adoptedRevision: String?
    public private(set) var verifiedRevision: String?
    public private(set) var cohereVerifiedRevision: String?
    public private(set) var announcedRevision: String?
    public private(set) var pendingAnnouncementRevision: String?

    public var hasReadySpeechModel: Bool {
        switch choice {
        case .cohereNano: return cohereVerifiedRevision != nil
        case .parakeet: return verifiedRevision != nil
        }
    }

    public var canAnnounce: Bool {
        choice == .parakeet && verifiedRevision != nil && pendingAnnouncementRevision == verifiedRevision && announcedRevision != verifiedRevision
    }

    public init(choice: Choice = .cohereNano, adoptedRevision: String? = nil,
                announcedRevision: String? = nil, pendingAnnouncementRevision: String? = nil,
                cohereVerifiedRevision: String? = nil) {
        self.choice = choice
        self.adoptedRevision = adoptedRevision
        self.announcedRevision = announcedRevision
        self.pendingAnnouncementRevision = pendingAnnouncementRevision
        self.cohereVerifiedRevision = cohereVerifiedRevision
    }

    /// Parakeet Ultra verified on disk. Preserves an explicit Parakeet choice without
    /// overriding an explicit/default Cohere choice on inventory refresh.
    public mutating func verified(_ revision: String, adoptAsChoice: Bool = false) {
        verifiedRevision = revision
        if adoptAsChoice {
            if adoptedRevision != revision {
                pendingAnnouncementRevision = choice != .parakeet && announcedRevision != revision ? revision : nil
                adoptedRevision = revision
            }
            choice = .parakeet
        } else if choice == .parakeet {
            adoptedRevision = revision
        }
    }

    /// Cohere Transcribe 2 Nano verified on disk. Becomes active unless the user
    /// explicitly chose an available Parakeet installation.
    public mutating func cohereVerified(_ revision: String) {
        cohereVerifiedRevision = revision
        if choice != .parakeet || verifiedRevision == nil {
            choice = .cohereNano
            pendingAnnouncementRevision = nil
        }
    }

    public mutating func choose(_ value: Choice) {
        switch value {
        case .cohereNano:
            guard cohereVerifiedRevision != nil else { return }
            choice = .cohereNano
            pendingAnnouncementRevision = nil
        case .parakeet:
            guard let verified = verifiedRevision else { return }
            choice = .parakeet
            adoptedRevision = verified
        }
    }

    /// Parakeet removed or invalid: fall back to Cohere Nano (ready if installed,
    /// otherwise waiting for setup).
    public mutating func unavailable() {
        if choice == .parakeet { choice = .cohereNano }
        adoptedRevision = nil
        verifiedRevision = nil
        pendingAnnouncementRevision = nil
    }

    /// Cohere Nano removed or invalid: never silently switch to Parakeet.
    public mutating func cohereUnavailable() {
        cohereVerifiedRevision = nil
    }

    public mutating func takeAnnouncement() -> Bool {
        guard canAnnounce else { return false }
        announcedRevision = verifiedRevision
        pendingAnnouncementRevision = nil
        return true
    }
}

/// D-1662 / D-1666: Persisted dismissal for the unified default setup banner.
/// Dismissal never triggers a download and suppresses the non-Settings banner until
/// the user explicitly returns to Settings or starts a download.
public struct SpeechSetupDismissal: Sendable, Equatable {
    public private(set) var dismissed: Bool
    public init(dismissed: Bool = false) {
        self.dismissed = dismissed
    }
    public mutating func dismiss() { dismissed = true }
    public mutating func reset() { dismissed = false }
    public func showBanner(missingAny: Bool, busy: Bool) -> Bool {
        missingAny && !busy && !dismissed
    }
}

/// D78's Mac suggestion threshold and the existing model downloader disk reserve.
public struct ParakeetSuggestionEligibility: Sendable {
    public static let minimumPhysicalMemory: UInt64 = 8 << 30
    public let capable: Bool
    public let enoughDisk: Bool
    public init(physicalMemory: UInt64, architectureSupported: Bool, runtimeAvailable: Bool,
                disk: ModelDiskSpace?, requiredStorage: UInt64) {
        capable = physicalMemory >= Self.minimumPhysicalMemory && architectureSupported && runtimeAvailable
        enoughDisk = disk.map { (try? $0.check(required:requiredStorage)) != nil } ?? false
    }
}

/// D117 (HARMONY §7 confirmation 6): downloaded model removal is always two steps.
/// Step 1 (`request`) opens the confirmation without deleting files; step 2 (`confirm`)
/// succeeds only if the confirmation is still pending for the same idle, removable model.
public struct ModelRemovalConfirmation: Sendable, Equatable {
    public private(set) var pendingGeneration: UUID?
    public var pending: Bool { pendingGeneration != nil }
    public init() {}
    @discardableResult
    public mutating func request(removable: Bool, idle: Bool, generation: UUID) -> Bool {
        guard removable, idle else { pendingGeneration = nil; return false }
        pendingGeneration = generation
        return true
    }
    public mutating func cancel() {
        pendingGeneration = nil
    }
    public mutating func confirm(removable: Bool, idle: Bool, generation: UUID) -> Bool {
        defer { pendingGeneration = nil }
        guard let expected = pendingGeneration, expected == generation, removable, idle else { return false }
        return true
    }
}
