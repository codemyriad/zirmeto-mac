// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// Canonical Cohere final transcription profile (`contract/TRANSCRIPTION-PARITY.md` §3.3, D120).
/// Missing, unknown, or retired profile preferences (`cohere-final-v1`) resolve to `.vadFinalV1`.
public enum CohereFinalProfile: String, Sendable, Equatable, CaseIterable {
    /// Canonical Cohere profile: preserve VAD speech spans and fallback, apply offline final text language label.
    case vadFinalV1 = "cohere-vad-final-v1"

    public static let defaultProfile: Self = .vadFinalV1

    /// Resolves a profile identifier per `contract/TRANSCRIPTION-PARITY.md` §3.3:
    /// `nil`, empty, unknown, or retired (`cohere-final-v1`) values resolve to `.vadFinalV1`.
    public static func resolve(_ raw: String?) -> Self {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              let parsed = Self(rawValue: trimmed) else {
            return .defaultProfile
        }
        return parsed
    }
}
