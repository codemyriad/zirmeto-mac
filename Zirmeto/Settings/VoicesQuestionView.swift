// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI
import Observation
import ZirmetoLibrary

extension VoicePreferences {
    static let shared: VoicePreferences = {
        VoicePreferences(defaults: RecordingPreferences.defaults)
    }()
}

/// D-1662 / D-1666: No separate recognition opt-in sheet. Kept as a pass-through
/// modifier so call sites remain clean.
struct VoicesQuestionPresentation: ViewModifier {
    func body(content: Content) -> some View {
        content
    }
}

#if DEBUG
@MainActor enum VoicePreferencesSelfTest {
    static func run() {
        guard SettingsFixture.id != nil,
              ProcessInfo.processInfo.environment["ZIRMETO_LOCAL_WORKFLOW_TESTS"] == "1" || ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true" else { exit(78) }
        let suite = "io.codemyriad.zirmeto.voice-preference-proof." + UUID().uuidString
        let defaults = UserDefaults(suiteName:suite)!
        defer { defaults.removePersistentDomain(forName:suite) }
        func check(_ value: Bool) { if !value { FileHandle.standardError.write(Data("Voice preference proof failed\n".utf8)); exit(1) } }
        let first = VoicePreferences(defaults:defaults)
        // Default is enabled without a second opt-in prompt.
        check(first.answer == nil && first.remember)
        check(!first.shouldAsk(speakerCount:0) && !first.shouldAsk(speakerCount:1) && !first.shouldAsk(speakerCount:2))
        // Explicit opt-out persists and disables default enrollment.
        first.remember = false
        let declined = VoicePreferences(defaults:defaults)
        check(declined.answer == false && !declined.remember && !declined.shouldAsk(speakerCount:3) && !declined.choice(existing:false).remember)
        // Explicit re-enable persists.
        declined.remember = true
        let enabled = VoicePreferences(defaults:defaults)
        check(enabled.answer == true && enabled.remember && !enabled.shouldAsk(speakerCount:3) && enabled.choice(existing:false).remember)
        check(enabled.choice(existing:false).update(prepared:false) == .preserve)
        check(enabled.choice(existing:false).update(prepared:true) == .enroll)
        enabled.remember = false
        let disabled = VoicePreferences(defaults:defaults)
        check(disabled.answer == false && !disabled.remember && !disabled.shouldAsk(speakerCount:3))
        check(disabled.choice(existing:true).remember && disabled.choice(existing:true).update(prepared:false) == .preserve)
        check(disabled.choice(existing:false).update(prepared:true) == .preserve)
        defaults.removePersistentDomain(forName:suite)
        FileHandle.standardOutput.write(Data("{\"noSecondOptIn\":true,\"defaultEnabled\":true,\"optOutPersists\":true,\"enablePersists\":true,\"existingVoicesPreserved\":true,\"missingPreparationPreserved\":true}\n".utf8))
        exit(0)
    }
}
#endif
