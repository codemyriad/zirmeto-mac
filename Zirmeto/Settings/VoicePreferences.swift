// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Observation
import ZirmetoLibrary

/// D-1662 / D-1666: CAM++ saved-voice recognition is included in the default setup
/// with no separate recognition opt-in prompt. Naming a speaker defaults to saving
/// their voice unless the user explicitly opted out (`false`) in Settings or turned
/// off the toggle for that recording.
@MainActor @Observable final class VoicePreferences {
    static let key = "ZirmetoRememberNamedVoices"
    @ObservationIgnored private let defaults: UserDefaults
    private(set) var answer: Bool?
    init(defaults: UserDefaults, fallback: Bool? = nil) {
        self.defaults = defaults
        answer = defaults.object(forKey:Self.key) as? Bool ?? fallback
    }
    var remember: Bool {
        get { answer ?? true }
        set { defaults.set(newValue,forKey:Self.key); answer = newValue }
    }
    func choice(existing: Bool) -> SpeakerVoiceChoice { SpeakerVoiceChoice(existing:existing,enabled:remember) }
    /// No second opt-in modal sheet (D-1662 / D-1666).
    func shouldAsk(speakerCount: Int) -> Bool { false }
}
