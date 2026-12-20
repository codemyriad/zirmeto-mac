// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Testing
@testable import ZirmetoModels

struct SpeechModelAdoptionTests {
    @Test func cohereIsDefaultAndExplicitParakeetChoiceSurvivesRelaunch() {
        var model = SpeechModelAdoption()
        #expect(model.choice == .cohereNano)
        #expect(!model.hasReadySpeechModel)

        // Cannot choose unverified models.
        model.choose(.parakeet)
        #expect(model.choice == .cohereNano)

        // Verifying Cohere makes it ready and active.
        model.cohereVerified("cohere-A")
        #expect(model.choice == .cohereNano)
        #expect(model.hasReadySpeechModel)

        // Discovering Parakeet on disk does NOT override Cohere unless explicitly chosen.
        model.verified("parakeet-A", adoptAsChoice: false)
        #expect(model.choice == .cohereNano)

        // Explicit Parakeet choice survives relaunch and inventory refresh, and records adoptedRevision.
        model.choose(.parakeet)
        #expect(model.choice == .parakeet)
        #expect(model.adoptedRevision == "parakeet-A")
        #expect(model.hasReadySpeechModel)

        var relaunched = SpeechModelAdoption(choice: model.choice, adoptedRevision: model.adoptedRevision)
        relaunched.verified("parakeet-A", adoptAsChoice: false)
        relaunched.cohereVerified("cohere-A")
        #expect(relaunched.choice == .parakeet)
        #expect(relaunched.hasReadySpeechModel)

        // Explicit switch back to Cohere works.
        relaunched.choose(.cohereNano)
        #expect(relaunched.choice == .cohereNano)
    }

    @Test func parakeetRemovalFallsBackToCohereAndCohereRemovalNeverSilentlySwitchesToParakeet() {
        var model = SpeechModelAdoption()
        model.cohereVerified("cohere-A")
        model.verified("parakeet-A", adoptAsChoice: true)
        #expect(model.choice == .parakeet)

        // Removing Parakeet falls back to Cohere Nano (which is ready).
        model.unavailable()
        #expect(model.choice == .cohereNano)
        #expect(model.adoptedRevision == nil)
        #expect(model.hasReadySpeechModel)

        // Re-verifying Parakeet while Cohere is active keeps Cohere.
        model.verified("parakeet-A", adoptAsChoice: false)
        #expect(model.choice == .cohereNano)

        // Removing/invalidating Cohere NEVER silently switches to Parakeet (D-1663).
        model.cohereUnavailable()
        #expect(model.choice == .cohereNano)
        #expect(!model.hasReadySpeechModel)

        // User can explicitly switch to installed Parakeet.
        model.choose(.parakeet)
        #expect(model.choice == .parakeet)
        #expect(model.hasReadySpeechModel)
    }

    @Test func setupDismissalSuppressesBannerAndNeverShowsWhenCompleteOrBusy() {
        var dismissal = SpeechSetupDismissal()
        #expect(dismissal.showBanner(missingAny: true, busy: false))
        #expect(!dismissal.showBanner(missingAny: false, busy: false))
        #expect(!dismissal.showBanner(missingAny: true, busy: true))

        dismissal.dismiss()
        #expect(!dismissal.showBanner(missingAny: true, busy: false))

        let relaunched = SpeechSetupDismissal(dismissed: dismissal.dismissed)
        #expect(!relaunched.showBanner(missingAny: true, busy: false))

        dismissal.reset()
        #expect(dismissal.showBanner(missingAny: true, busy: false))
    }

    @Test func announcementIsClaimedOnceAndNeverOverridesExplicitChoice() {
        var existing = SpeechModelAdoption(choice: .parakeet)
        existing.verified("pin-A", adoptAsChoice: true)
        #expect(!existing.canAnnounce)

        var model = SpeechModelAdoption()
        model.verified("pin-A", adoptAsChoice: true)
        #expect(model.canAnnounce)

        var relaunched = SpeechModelAdoption(
            choice: model.choice,
            adoptedRevision: model.adoptedRevision,
            announcedRevision: model.announcedRevision,
            pendingAnnouncementRevision: model.pendingAnnouncementRevision
        )
        #expect(!relaunched.canAnnounce)
        relaunched.verified("pin-A", adoptAsChoice: false)
        let firstAnnouncement = relaunched.takeAnnouncement()
        let repeatedAnnouncement = relaunched.takeAnnouncement()
        #expect(firstAnnouncement)
        #expect(!repeatedAnnouncement)
        relaunched.unavailable()
        relaunched.verified("pin-A", adoptAsChoice: true)
        #expect(!relaunched.canAnnounce)
        relaunched.unavailable()
        relaunched.verified("pin-B", adoptAsChoice: true)
        #expect(relaunched.canAnnounce)
        relaunched.cohereVerified("cohere-A")
        relaunched.choose(.cohereNano)
        let declinedAnnouncement = relaunched.takeAnnouncement()
        #expect(!declinedAnnouncement)
    }

    @Test func suggestionUsesEightGiBArchitectureRuntimeAndTheExistingReserve() {
        func eligibility(_ memory: UInt64 = 8 << 30, arch: Bool = true, runtime: Bool = true,
                         disk: ModelDiskSpace? = .init(free: 4 << 30, total: 100 << 30)) -> ParakeetSuggestionEligibility {
            .init(physicalMemory: memory, architectureSupported: arch, runtimeAvailable: runtime, disk: disk, requiredStorage: 1 << 30)
        }
        #expect(eligibility().capable && eligibility().enoughDisk)
        #expect(!eligibility((8 << 30) - 1).capable)
        #expect(!eligibility(arch: false).capable)
        #expect(!eligibility(runtime: false).capable)
        #expect(!eligibility(disk: nil).enoughDisk)
        #expect(!eligibility(disk: .init(free: 2 << 30, total: 100 << 30)).enoughDisk)
    }

    @Test func twoStepModelRemovalKeepsFilesUntilConfirmedAndGuardsStaleConfirmation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ZirmetoRemovalGate-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        func installDummy(_ pin: ModelPin) throws -> URL {
            let dir = root.appendingPathComponent("models/\(pin.id)/\(pin.sourceSHA256)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data("weights".utf8).write(to: dir.appendingPathComponent("weights.bin"))
            return dir
        }

        let downloader = ModelDownloader(appData: root, userAgent: "ZirmetoTest/1.0")

        // 1. Speech model (Parakeet Ultra): first step opens confirmation without deleting;
        //    Cancel and stale confirmations keep files intact; second step deletes and falls back to Cohere.
        let parakeetDir = try installDummy(.parakeetUltra)
        var adoption = SpeechModelAdoption()
        adoption.cohereVerified(ModelPin.cohereNano.sourceSHA256)
        adoption.verified(ModelPin.parakeetUltra.sourceSHA256, adoptAsChoice: true)
        #expect(adoption.choice == .parakeet)

        let gen = UUID()
        var gate = ModelRemovalConfirmation()
        let notRemovable = gate.request(removable: false, idle: true, generation: gen)
        let notIdle = gate.request(removable: true, idle: false, generation: gen)
        #expect(!notRemovable)
        #expect(!notIdle)
        #expect(!gate.pending)

        let opened = gate.request(removable: true, idle: true, generation: gen)
        #expect(opened)
        #expect(gate.pending)
        #expect(FileManager.default.fileExists(atPath: parakeetDir.appendingPathComponent("weights.bin").path))
        #expect(adoption.choice == .parakeet)

        gate.cancel()
        #expect(!gate.pending)
        let afterCancel = gate.confirm(removable: true, idle: true, generation: gen)
        #expect(!afterCancel)
        #expect(FileManager.default.fileExists(atPath: parakeetDir.appendingPathComponent("weights.bin").path))

        let r1 = gate.request(removable: true, idle: true, generation: gen)
        #expect(r1)
        let c1 = gate.confirm(removable: false, idle: true, generation: gen)
        #expect(!c1)
        let r2 = gate.request(removable: true, idle: true, generation: gen)
        #expect(r2)
        let c2 = gate.confirm(removable: true, idle: false, generation: gen)
        #expect(!c2)
        let r3 = gate.request(removable: true, idle: true, generation: gen)
        #expect(r3)
        let c3 = gate.confirm(removable: true, idle: true, generation: UUID())
        #expect(!c3)
        #expect(FileManager.default.fileExists(atPath: parakeetDir.appendingPathComponent("weights.bin").path))

        let r4 = gate.request(removable: true, idle: true, generation: gen)
        #expect(r4)
        let confirmed = gate.confirm(removable: true, idle: true, generation: gen)
        #expect(confirmed)
        #expect(!gate.pending)
        try await downloader.remove(.parakeetUltra)
        adoption.unavailable()
        #expect(!FileManager.default.fileExists(atPath: parakeetDir.path))
        #expect(adoption.choice == .cohereNano)
        #expect(adoption.hasReadySpeechModel)

        // 2. Speakers / voice recognition model (.savedVoices): same two-step contract.
        let voicesDir = try installDummy(.savedVoices)
        let voicesGen = UUID()
        var voicesGate = ModelRemovalConfirmation()
        let vOpened = voicesGate.request(removable: true, idle: true, generation: voicesGen)
        #expect(vOpened)
        #expect(FileManager.default.fileExists(atPath: voicesDir.appendingPathComponent("weights.bin").path))
        voicesGate.cancel()
        #expect(FileManager.default.fileExists(atPath: voicesDir.appendingPathComponent("weights.bin").path))
        let vReopened = voicesGate.request(removable: true, idle: true, generation: voicesGen)
        #expect(vReopened)
        let vConfirmed = voicesGate.confirm(removable: true, idle: true, generation: voicesGen)
        #expect(vConfirmed)
        try await downloader.remove(.savedVoices)
        #expect(!FileManager.default.fileExists(atPath: voicesDir.path))
    }
}
