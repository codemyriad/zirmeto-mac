// SPDX-License-Identifier: GPL-3.0-or-later
import CryptoKit
import Foundation
import Testing
@testable import ZirmetoModels

private final class CancelGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?
    private var cancelled = false

    func wait() async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                lock.lock()
                if cancelled {
                    lock.unlock()
                    cont.resume(throwing: CancellationError())
                } else {
                    continuation = cont
                    lock.unlock()
                }
            }
        } onCancel: {
            lock.lock()
            cancelled = true
            let cont = continuation
            continuation = nil
            lock.unlock()
            cont?.resume(throwing: CancellationError())
        }
    }
}

private final class SignalGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Never>?
    private var released = false

    func wait() async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            lock.lock()
            if released {
                lock.unlock()
                cont.resume()
            } else {
                continuation = cont
                lock.unlock()
            }
        }
    }

    func release() {
        lock.lock()
        released = true
        let cont = continuation
        continuation = nil
        lock.unlock()
        cont?.resume()
    }
}

private final class LockedRecorder<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [T] = []
    func append(_ item: T) {
        lock.lock()
        items.append(item)
        lock.unlock()
    }
    var values: [T] {
        lock.lock()
        defer { lock.unlock() }
        return items
    }
}

@MainActor
private final class AdoptionHarness {
    var adoption = SpeechModelAdoption()
    var cohereDownloaded = false
    var speakersRefreshed = false
    var events: [String] = []
    var awaitingRecordings: [String] = []
    var enqueuedRecordings: [String] = []

    func onCohereVerified(_ valid: Bool) {
        cohereDownloaded = valid
        if valid {
            adoption.cohereVerified(ModelPin.cohereNano.sourceSHA256)
        } else {
            adoption.cohereUnavailable()
        }
    }

    func tryAutoEnqueue(controller: DefaultSpeechSetupController, recordingID: String) {
        awaitingRecordings.append(recordingID)
        if controller.allowsAutomaticTranscription {
            enqueuedRecordings.append(recordingID)
        }
    }

    func reconsiderQueue(controller: DefaultSpeechSetupController) {
        events.append("reconsiderQueue")
        guard controller.allowsAutomaticTranscription else { return }
        for id in awaitingRecordings where !enqueuedRecordings.contains(id) {
            enqueuedRecordings.append(id)
        }
    }
}

struct DefaultSpeechSetupTests {
    private static let cohereCompressed: UInt64 = 297_453_684
    private static let cohereRaw: UInt64 = 334_728_224
    private static let diarizationCompressed: UInt64 = 64_915_668
    private static let diarizationRaw: UInt64 = 103_967_426
    private static let camppCompressed: UInt64 = 27_138_478
    private static let camppRaw: UInt64 = 29_596_978

    private struct SyntheticBundle: @unchecked Sendable {
        let root: URL
        let appData: URL
        let cohereManifest: URL
        let voiceManifest: URL
        let cohereBytes: Data
        let diarizationBytes: Data
        let voicesBytes: Data
        let suiteName: String
        let defaults: UserDefaults

        static func create() throws -> SyntheticBundle {
            let suiteName = "io.codemyriad.zirmeto.setup-test." + UUID().uuidString
            let defaults = UserDefaults(suiteName: suiteName)!
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("ZirmetoSetupTest-\(UUID().uuidString)", isDirectory: true)
            let appData = root.appendingPathComponent("appData", isDirectory: true)
            try FileManager.default.createDirectory(at: appData, withIntermediateDirectories: true)

            let cohereBytes = Data("cohere-synthetic-weights-payload-v1".utf8)
            let diarizationBytes = Data("nemotron-diarization-synthetic-payload-v1".utf8)
            let voicesBytes = Data("campplus-saved-voices-synthetic-payload-v1".utf8)

            func sha(_ data: Data) -> String {
                SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            }

            func manifestJSON(models: [(pin: ModelPin, file: String, raw: Data)]) throws -> Data {
                var modelEntries: [[String: Any]] = []
                var artifactEntries: [[String: Any]] = []
                for entry in models {
                    let rawHash = sha(entry.raw)
                    let compHash = sha(Data("zst:".utf8) + entry.raw)
                    let key = "models/files/\(compHash)/\(entry.file).zst"
                    modelEntries.append([
                        "id": entry.pin.id,
                        "source_sha256": entry.pin.sourceSHA256,
                        "files": [["path": entry.file, "artifact": key, "required": true]],
                    ])
                    artifactEntries.append([
                        "key": key,
                        "url": "https://dist.gocassini.com/\(key)",
                        "size": entry.raw.count,
                        "sha256": compHash,
                        "uncompressed_size": entry.raw.count,
                        "uncompressed_sha256": rawHash,
                        "encoding": "zstd-seekable",
                        "format_version": "0.1.0",
                    ])
                }
                let doc: [String: Any] = [
                    "schema_version": 2,
                    "base_url": "https://dist.gocassini.com",
                    "models": modelEntries,
                    "artifacts": artifactEntries,
                ]
                return try JSONSerialization.data(withJSONObject: doc, options: [.sortedKeys])
            }

            let cohereManifest = root.appendingPathComponent("cohere-manifest.json")
            try manifestJSON(models: [
                (.cohereNano, "cohere-transcribe-2.0-nano-Q4_K_M.gguf", cohereBytes),
            ]).write(to: cohereManifest)

            let voiceManifest = root.appendingPathComponent("voice-manifest.json")
            try manifestJSON(models: [
                (.nemotronDiarization, "model.int8.onnx", diarizationBytes),
                (.savedVoices, "3dspeaker_speech_campplus_sv_en_voxceleb_16k.onnx", voicesBytes),
            ]).write(to: voiceManifest)

            return SyntheticBundle(
                root: root,
                appData: appData,
                cohereManifest: cohereManifest,
                voiceManifest: voiceManifest,
                cohereBytes: cohereBytes,
                diarizationBytes: diarizationBytes,
                voicesBytes: voicesBytes,
                suiteName: suiteName,
                defaults: defaults
            )
        }

        func installValid(_ kind: DefaultSpeechSetupPlan.ComponentKind) throws -> URL {
            let manifestURL: URL
            let pin: ModelPin
            let bytes: Data
            switch kind {
            case .cohereNano:
                manifestURL = cohereManifest
                pin = .cohereNano
                bytes = cohereBytes
            case .nemotronDiarization:
                manifestURL = voiceManifest
                pin = .nemotronDiarization
                bytes = diarizationBytes
            case .savedVoices:
                manifestURL = voiceManifest
                pin = .savedVoices
                bytes = voicesBytes
            }
            let plan = try ModelManifest.plan(Data(contentsOf: manifestURL), pin: pin)
            let dir = appData.appendingPathComponent("models/\(pin.id)/\(pin.sourceSHA256)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let file = dir.appendingPathComponent(plan.files[0].path)
            if FileManager.default.fileExists(atPath: file.path) {
                try FileManager.default.removeItem(at: file)
            }
            try bytes.write(to: file)
            try Data("Synthetic NOTICE\n".utf8).write(to: dir.appendingPathComponent("NOTICE.txt"))
            struct Receipt: Encodable { let pin: ModelPin; let files: [ModelAsset] }
            try JSONEncoder().encode(Receipt(pin: plan.pin, files: plan.files))
                .write(to: dir.appendingPathComponent("receipt.json"))
            return dir
        }

        @MainActor
        func makeController(
            harness: AdoptionHarness,
            installer: @escaping @Sendable (DefaultSpeechSetupPlan.ComponentKind, @escaping @Sendable (Double) -> Void) async throws -> Void,
            inspectHook: (@Sendable () async -> Void)? = nil
        ) -> DefaultSpeechSetupController {
            weak var weakController: DefaultSpeechSetupController?
            let controller = DefaultSpeechSetupController(
                appData: { appData },
                cohereManifest: { cohereManifest },
                voiceManifest: { voiceManifest },
                defaults: defaults,
                installer: installer,
                inspectHook: inspectHook,
                onRefreshSpeakers: {
                    harness.speakersRefreshed = true
                    harness.events.append("refreshSpeakers")
                },
                onCohereVerified: { valid in
                    harness.onCohereVerified(valid)
                },
                isSpeechReady: {
                    harness.adoption.hasReadySpeechModel
                },
                onReconsiderQueue: {
                    if let controller = weakController {
                        harness.reconsiderQueue(controller: controller)
                    }
                }
            )
            weakController = controller
            return controller
        }

        func cleanup() {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: root)
        }
    }

    private func makePlan(cohere: Bool, diarization: Bool, voices: Bool) -> DefaultSpeechSetupPlan {
        DefaultSpeechSetupPlan(components: [
            .init(
                kind: .cohereNano,
                compressedBytes: Self.cohereCompressed,
                rawBytes: Self.cohereRaw,
                spaceRequired: Self.cohereCompressed + Self.cohereRaw + (8 << 20),
                installed: cohere
            ),
            .init(
                kind: .nemotronDiarization,
                compressedBytes: Self.diarizationCompressed,
                rawBytes: Self.diarizationRaw,
                spaceRequired: Self.diarizationCompressed + Self.diarizationRaw + (8 << 20),
                installed: diarization
            ),
            .init(
                kind: .savedVoices,
                compressedBytes: Self.camppCompressed,
                rawBytes: Self.camppRaw,
                spaceRequired: Self.camppCompressed + Self.camppRaw + (8 << 20),
                installed: voices
            ),
        ])
    }

    @Test func dynamicTotalRoundsUpOnceAcrossAllThreeComponents() {
        let fresh = makePlan(cohere: false, diarization: false, voices: false)
        #expect(!fresh.isComplete)
        #expect(fresh.missingComponents.count == 3)
        #expect(fresh.remainingCompressedBytes == 389_507_830)
        #expect(DefaultSpeechSetupPlan.roundedUpTransferBytes(fresh.remainingCompressedBytes) == 390_000_000)
        let en = DefaultSpeechSetupPlan.formatRoundedTransferSize(fresh.remainingCompressedBytes, locale: Locale(identifier: "en_US"))
        #expect(en == "390 MB")
        let fr = DefaultSpeechSetupPlan.formatRoundedTransferSize(fresh.remainingCompressedBytes, locale: Locale(identifier: "fr_FR"))
        #expect(fr.contains("390"))
    }

    @Test func partialInstallComputesOnlyMissingBytesAndPeakDiskSpace() {
        let onlyVoicesMissing = makePlan(cohere: true, diarization: true, voices: false)
        #expect(!onlyVoicesMissing.isComplete)
        #expect(onlyVoicesMissing.hasSpeechModel)
        #expect(onlyVoicesMissing.missingComponents.map(\.kind) == [.savedVoices])
        #expect(onlyVoicesMissing.remainingCompressedBytes == Self.camppCompressed)
        #expect(DefaultSpeechSetupPlan.roundedUpTransferBytes(onlyVoicesMissing.remainingCompressedBytes) == 28_000_000)
        #expect(DefaultSpeechSetupPlan.formatRoundedTransferSize(onlyVoicesMissing.remainingCompressedBytes, locale: Locale(identifier: "en_US")) == "28 MB")

        let complete = makePlan(cohere: true, diarization: true, voices: true)
        #expect(complete.isComplete)
        #expect(complete.missingComponents.isEmpty)
        #expect(complete.remainingCompressedBytes == 0)
        #expect(complete.peakSpaceRequired == 0)
        #expect(DefaultSpeechSetupPlan.roundedUpTransferBytes(0) == 0)

        let fresh = makePlan(cohere: false, diarization: false, voices: false)
        #expect(fresh.peakSpaceRequired > fresh.remainingRawBytes)
    }

    @Test func backupExclusionSetsExcludedResourceValueOnModelDirectory() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ZirmetoBackupExclusion-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let modelsDir = root.appendingPathComponent("models", isDirectory: true)
        try ModelFiles.directory(modelsDir)
        ModelFiles.excludeFromBackup(modelsDir)

        let values = try modelsDir.resourceValues(forKeys: [.isExcludedFromBackupKey])
        #expect(values.isExcludedFromBackup == true)
    }

    /// R1 Finding 3: Existing installations predating backup exclusion receive
    /// `isExcludedFromBackup = true` on offline inventory with zero network requests.
    @Test @MainActor func existingInstallGetsBackupExclusionOnOfflineInventoryWithoutNetwork() async throws {
        let bundle = try SyntheticBundle.create()
        defer { bundle.cleanup() }

        let cohereDir = try bundle.installValid(.cohereNano)
        let diarDir = try bundle.installValid(.nemotronDiarization)
        let voicesDir = try bundle.installValid(.savedVoices)
        let modelsRoot = bundle.appData.appendingPathComponent("models", isDirectory: true)
        let stagingRoot = bundle.appData.appendingPathComponent("model-downloads", isDirectory: true)
        try FileManager.default.createDirectory(at: stagingRoot, withIntermediateDirectories: true)

        for var dir in [modelsRoot, stagingRoot, cohereDir, diarDir, voicesDir] {
            var values = URLResourceValues()
            values.isExcludedFromBackup = false
            try dir.setResourceValues(values)
            #expect(try dir.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == false)
        }

        let installerCalls = LockedRecorder<DefaultSpeechSetupPlan.ComponentKind>()
        let harness = AdoptionHarness()
        let controller = bundle.makeController(harness: harness, installer: { kind, _ in
            installerCalls.append(kind)
        })

        await controller.refreshInventory()
        #expect(installerCalls.values.isEmpty)
        #expect(controller.plan.isComplete)
        #expect(harness.adoption.hasReadySpeechModel)

        for dir in [modelsRoot, stagingRoot, cohereDir, diarDir, voicesDir] {
            let freshURL = URL(fileURLWithPath: dir.path, isDirectory: true)
            #expect(try freshURL.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
        }
    }

    /// R1 Finding 2: Same-size corruption in CAM++ is detected by `refreshInventory()` and
    /// `downloadDefaultSetup()` repairs ONLY the damaged component.
    @Test @MainActor func sameSizeCorruptSpeakerModelIsDetectedAndOnlyDamagedComponentIsRetried() async throws {
        let bundle = try SyntheticBundle.create()
        defer { bundle.cleanup() }

        _ = try bundle.installValid(.cohereNano)
        _ = try bundle.installValid(.nemotronDiarization)
        let voicesDir = try bundle.installValid(.savedVoices)

        let camppFile = voicesDir.appendingPathComponent("3dspeaker_speech_campplus_sv_en_voxceleb_16k.onnx")
        try Data(repeating: 0xAA, count: bundle.voicesBytes.count).write(to: camppFile)

        let requested = LockedRecorder<DefaultSpeechSetupPlan.ComponentKind>()
        let harness = AdoptionHarness()
        let controller = bundle.makeController(harness: harness, installer: { kind, progress in
            requested.append(kind)
            progress(0.5)
            _ = try bundle.installValid(kind)
            progress(1.0)
        })

        await controller.refreshInventory()
        #expect(!controller.plan.isComplete)
        #expect(controller.plan.missingComponents.map(\.kind) == [.savedVoices])

        controller.downloadDefaultSetup()
        await controller.waitForOperation()

        #expect(requested.values == [.savedVoices])
        #expect(controller.plan.isComplete)
        #expect(controller.failedComponent == nil)
    }

    /// R2 Finding 2: Exercises `DefaultSpeechSetupController` directly for consent,
    /// persisted dismissal (zero transfers), full download, and reuse across restart.
    @Test @MainActor func consentDismissalAndVerifiedReuseAcrossRestart() async throws {
        let bundle = try SyntheticBundle.create()
        defer { bundle.cleanup() }

        let downloaded = LockedRecorder<DefaultSpeechSetupPlan.ComponentKind>()
        let harness = AdoptionHarness()
        let controller = bundle.makeController(harness: harness, installer: { kind, progress in
            downloaded.append(kind)
            progress(0.5)
            _ = try bundle.installValid(kind)
            progress(1.0)
        })

        await controller.refreshInventory()
        #expect(downloaded.values.isEmpty)
        #expect(controller.showsBanner)
        #expect(!controller.allowsAutomaticTranscription)

        // Dismissal suppresses banner with 0 transfers and persists across restart.
        controller.dismissBanner()
        #expect(!controller.showsBanner)
        #expect(downloaded.values.isEmpty)

        let relaunchedBeforeSetup = bundle.makeController(harness: AdoptionHarness(), installer: { kind, _ in
            downloaded.append(kind)
        })
        await relaunchedBeforeSetup.refreshInventory()
        #expect(!relaunchedBeforeSetup.showsBanner)
        #expect(downloaded.values.isEmpty)

        // Explicit user consent downloads all 3 components and activates Cohere.
        controller.downloadDefaultSetup()
        await controller.waitForOperation()
        #expect(downloaded.values == [.cohereNano, .nemotronDiarization, .savedVoices])
        #expect(controller.plan.isComplete)
        #expect(controller.allowsAutomaticTranscription)
        #expect(harness.adoption.choice == .cohereNano)

        // Restart with verified models on disk: 0 transfers on refresh and downloadDefaultSetup.
        let afterRestartCalls = LockedRecorder<DefaultSpeechSetupPlan.ComponentKind>()
        let restartedHarness = AdoptionHarness()
        let restarted = bundle.makeController(harness: restartedHarness, installer: { kind, _ in
            afterRestartCalls.append(kind)
        })
        await restarted.refreshInventory()
        #expect(restarted.plan.isComplete)
        #expect(restarted.allowsAutomaticTranscription)
        restarted.downloadDefaultSetup()
        await restarted.waitForOperation()
        #expect(afterRestartCalls.values.isEmpty)
    }

    /// R2 Finding 1: Recording stopped mid-setup (after Cohere finishes, while Nemotron/CAM++
    /// are still downloading) must NOT be auto-enqueued without speaker leases. Automatic
    /// transcription stays gated until setup finishes AND speaker controllers refresh.
    @Test @MainActor func recordingStoppedMidSetupWaitsUntilSpeakersRefreshBeforeEnqueuing() async throws {
        let bundle = try SyntheticBundle.create()
        defer { bundle.cleanup() }

        let enteredNemotron = SignalGate()
        let releaseNemotron = SignalGate()
        let harness = AdoptionHarness()
        let controller = bundle.makeController(harness: harness, installer: { kind, progress in
            if kind == .cohereNano {
                _ = try bundle.installValid(.cohereNano)
                progress(1.0)
                return
            }
            if kind == .nemotronDiarization {
                enteredNemotron.release()
                await releaseNemotron.wait()
                _ = try bundle.installValid(.nemotronDiarization)
                progress(1.0)
                return
            }
            _ = try bundle.installValid(.savedVoices)
            progress(1.0)
        })

        controller.downloadDefaultSetup()
        await enteredNemotron.wait()

        // Cohere is already on disk, but Nemotron/CAM++ are still downloading.
        // A recording stopping right now must NOT be auto-enqueued yet.
        #expect(controller.busy)
        #expect(!controller.allowsAutomaticTranscription)
        harness.tryAutoEnqueue(controller: controller, recordingID: "mid-setup-recording")
        #expect(harness.enqueuedRecordings.isEmpty)

        // Let Nemotron + CAM++ complete.
        releaseNemotron.release()
        await controller.waitForOperation()

        // Speakers refreshed BEFORE queue reconsideration, and recording is now enqueued.
        #expect(controller.plan.isComplete)
        #expect(controller.allowsAutomaticTranscription)
        #expect(harness.events == ["refreshSpeakers", "reconsiderQueue"])
        #expect(harness.enqueuedRecordings == ["mid-setup-recording"])
    }

    /// R1 Finding 1 + R2 Finding 2: Offline restart where Library scan finishes BEFORE
    /// `DefaultSpeechSetupController.refreshInventory()` completes — awaiting recordings are
    /// immediately reconsidered when inventory establishes readiness.
    @Test @MainActor func offlineRestartScanBeforeInventoryReconsidersAwaitingRecordings() async throws {
        let bundle = try SyntheticBundle.create()
        defer { bundle.cleanup() }

        _ = try bundle.installValid(.cohereNano)
        _ = try bundle.installValid(.nemotronDiarization)
        _ = try bundle.installValid(.savedVoices)

        let enteredInventory = SignalGate()
        let releaseInventory = SignalGate()
        let harness = AdoptionHarness()
        let controller = bundle.makeController(
            harness: harness,
            installer: { _, _ in },
            inspectHook: {
                enteredInventory.release()
                await releaseInventory.wait()
            }
        )

        let inventoryTask = Task { await controller.refreshInventory() }
        await enteredInventory.wait()

        // Library scan completes first while inventory is still running -> not enqueued yet.
        #expect(!controller.allowsAutomaticTranscription)
        harness.tryAutoEnqueue(controller: controller, recordingID: "offline-recording-1")
        #expect(harness.enqueuedRecordings.isEmpty)

        // Inventory finishes -> controller invokes `onReconsiderQueue` -> recording enqueued!
        releaseInventory.release()
        await inventoryTask.value
        #expect(controller.allowsAutomaticTranscription)
        #expect(harness.enqueuedRecordings == ["offline-recording-1"])
    }

    /// R2 Finding 2: Event-gated cancellation via `downloadDefaultSetup()` + `cancelDefaultSetup()`.
    /// Classifies cancellation separately from failure, preserves Cohere, and unlocks queue.
    @Test @MainActor func eventGatedCancellationClassifiesSeparatelyAndPreservesCohere() async throws {
        let bundle = try SyntheticBundle.create()
        defer { bundle.cleanup() }

        let enteredSecond = SignalGate()
        let cancelGate = CancelGate()
        let harness = AdoptionHarness()
        let controller = bundle.makeController(harness: harness, installer: { kind, progress in
            if kind == .cohereNano {
                _ = try bundle.installValid(.cohereNano)
                progress(1.0)
                return
            }
            enteredSecond.release()
            try await cancelGate.wait()
        })

        harness.tryAutoEnqueue(controller: controller, recordingID: "waiting-rec")
        controller.downloadDefaultSetup()
        await enteredSecond.wait()
        #expect(!controller.allowsAutomaticTranscription)

        controller.cancelDefaultSetup()
        await controller.waitForOperation()

        #expect(controller.failedComponent == nil)
        #expect(harness.adoption.hasReadySpeechModel)
        #expect(controller.allowsAutomaticTranscription)
        #expect(harness.enqueuedRecordings == ["waiting-rec"])
        #expect(controller.plan.missingComponents.map(\.kind) == [.nemotronDiarization, .savedVoices])
    }

    /// R2 Finding 2: Partial failure via `downloadDefaultSetup()` keeps working components
    /// and subsequent retry downloads ONLY the missing component.
    @Test @MainActor func partialFailureKeepsWorkingComponentsAndRetryDownloadsOnlyMissing() async throws {
        let bundle = try SyntheticBundle.create()
        defer { bundle.cleanup() }

        struct SimulatedNetworkError: Error {}
        let shouldFailNemotron = LockedRecorder<Bool>()
        let retryCalls = LockedRecorder<DefaultSpeechSetupPlan.ComponentKind>()
        let harness = AdoptionHarness()

        let controller = bundle.makeController(harness: harness, installer: { kind, progress in
            if shouldFailNemotron.values.isEmpty && kind == .nemotronDiarization {
                throw SimulatedNetworkError()
            }
            if !shouldFailNemotron.values.isEmpty {
                retryCalls.append(kind)
            }
            _ = try bundle.installValid(kind)
            progress(1.0)
        })

        controller.downloadDefaultSetup()
        await controller.waitForOperation()

        #expect(controller.failedComponent == .nemotronDiarization)
        #expect(controller.plan.missingComponents.map(\.kind) == [.nemotronDiarization])
        #expect(harness.adoption.hasReadySpeechModel)

        // Retry repairs ONLY Nemotron diarization.
        shouldFailNemotron.append(true)
        controller.downloadDefaultSetup()
        await controller.waitForOperation()

        #expect(retryCalls.values == [.nemotronDiarization])
        #expect(controller.failedComponent == nil)
        #expect(controller.plan.isComplete)
    }

    /// R3 Finding 1: Parakeet installed -> remove Cohere -> recording awaits -> select Parakeet
    /// -> queue is immediately reconsidered (while still respecting the setup gate if setup is busy).
    @Test @MainActor func selectingInstalledParakeetAfterRemovingCohereReconsidersWaitingRecordings() async throws {
        let bundle = try SyntheticBundle.create()
        defer { bundle.cleanup() }

        let harness = AdoptionHarness()
        let controller = bundle.makeController(harness: harness, installer: { _, _ in })

        // Both Cohere and Parakeet verified; Cohere is currently active.
        harness.adoption.cohereVerified(ModelPin.cohereNano.sourceSHA256)
        harness.adoption.verified(ModelPin.parakeetUltra.sourceSHA256, adoptAsChoice: false)
        #expect(harness.adoption.choice == .cohereNano)
        #expect(controller.allowsAutomaticTranscription)

        // Remove Cohere: never silently switches to Parakeet, so auto-transcription pauses.
        harness.adoption.cohereUnavailable()
        #expect(!controller.allowsAutomaticTranscription)

        // A recording finishes while no active model is ready -> stays unqueued.
        harness.tryAutoEnqueue(controller: controller, recordingID: "waiting-after-cohere-removal")
        #expect(harness.enqueuedRecordings.isEmpty)

        // User explicitly selects installed Parakeet -> queue is reconsidered immediately.
        harness.adoption.choose(.parakeet)
        controller.reconsiderQueueIfAllowed()
        #expect(controller.allowsAutomaticTranscription)
        #expect(harness.enqueuedRecordings == ["waiting-after-cohere-removal"])
    }

    /// Claude R1 Major #1 (a & d): When `!speechReady`, `SpeechTranscriptionGate` skips ALL
    /// automatic candidates (`.none`, `.queued`, `.running`) so pre-update or pauseForResume
    /// recordings never launch without a model or become `.failed`. Once `refreshInventory()`
    /// verifies Cohere, `onReconsiderQueue` fires and all waiting recordings are enqueued.
    @Test @MainActor func automaticGateSkipsNoneQueuedAndRunningUntilInventoryReady() async throws {
        let bundle = try SyntheticBundle.create()
        defer { bundle.cleanup() }
        _ = try bundle.installValid(.cohereNano)

        let statuses: [SpeechTranscriptionGate.TranscriptStatus] = [.none, .queued, .running]
        for status in statuses {
            #expect(SpeechTranscriptionGate.automaticDecision(status: status, recordOnly: false, speechReady: false) == .waitForSpeechModel)
            #expect(SpeechTranscriptionGate.automaticDecision(status: status, recordOnly: true, speechReady: false) == .waitForSpeechModel)
        }

        let harness = AdoptionHarness()
        var waiting: [(id: String, status: SpeechTranscriptionGate.TranscriptStatus)] = [
            ("rec-none", .none),
            ("rec-queued", .queued),
            ("rec-running", .running)
        ]
        var enqueued: [String] = []
        let controller = DefaultSpeechSetupController(
            appData: { bundle.appData },
            cohereManifest: { bundle.cohereManifest },
            voiceManifest: { bundle.voiceManifest },
            defaults: bundle.defaults,
            installer: { _, _ in },
            onRefreshSpeakers: {},
            onCohereVerified: { valid in
                if valid {
                    harness.adoption.cohereVerified(ModelPin.cohereNano.sourceSHA256)
                } else {
                    harness.adoption.cohereUnavailable()
                }
            },
            isSpeechReady: { harness.adoption.hasReadySpeechModel },
            onReconsiderQueue: {
                for item in waiting {
                    if SpeechTranscriptionGate.automaticDecision(
                        status: item.status,
                        recordOnly: false,
                        speechReady: harness.adoption.hasReadySpeechModel
                    ) == .enqueue {
                        enqueued.append(item.id)
                    }
                }
                waiting.removeAll { enqueued.contains($0.id) }
            }
        )

        // Before inventory finishes, none of .none/.queued/.running may enqueue.
        for item in waiting {
            #expect(SpeechTranscriptionGate.automaticDecision(
                status: item.status,
                recordOnly: false,
                speechReady: controller.allowsAutomaticTranscription
            ) == .waitForSpeechModel)
        }
        #expect(enqueued.isEmpty)

        // Inventory verifies Cohere -> reconsider fires -> all three waiting states enqueue.
        await controller.refreshInventory()
        #expect(controller.allowsAutomaticTranscription)
        #expect(enqueued == ["rec-none", "rec-queued", "rec-running"])

        // When ready + recordOnly, `.none` is skipped while `.queued`/`.running` proceed.
        #expect(SpeechTranscriptionGate.automaticDecision(status: .none, recordOnly: true, speechReady: true) == .skipRecordOnly)
        #expect(SpeechTranscriptionGate.automaticDecision(status: .queued, recordOnly: true, speechReady: true) == .enqueue)
        #expect(SpeechTranscriptionGate.automaticDecision(status: .running, recordOnly: true, speechReady: true) == .enqueue)
    }

    /// Claude R1 Major #1 (b & c): Explicit Write down / import before setup surfaces the
    /// unified setup prompt (clearing prior "Not now" dismissal) instead of queueing a failing
    /// job, and missing-model worker launch defers for setup instead of marking `.failed`.
    @Test @MainActor func explicitWriteDownWithoutModelPromptsSetupAndMissingModelDefers() async throws {
        let bundle = try SyntheticBundle.create()
        defer { bundle.cleanup() }

        let downloads = LockedRecorder<DefaultSpeechSetupPlan.ComponentKind>()
        let harness = AdoptionHarness()
        let controller = bundle.makeController(harness: harness, installer: { kind, _ in
            downloads.append(kind)
        })

        await controller.refreshInventory()
        #expect(controller.showsBanner)

        // User previously tapped "Not now".
        controller.dismissBanner()
        #expect(!controller.showsBanner)
        #expect(bundle.defaults.bool(forKey: DefaultSpeechSetupController.dismissedPreferenceKey))

        // User explicitly taps Write down (or imports with write-down) while no model is ready.
        let decision = SpeechTranscriptionGate.explicitWriteDownDecision(
            hasReadySpeechModel: harness.adoption.hasReadySpeechModel
        )
        #expect(decision == .promptSetup)
        if decision == .promptSetup {
            controller.presentBanner()
        }

        // Banner reappears, dismissal cleared, and zero unsolicited downloads started.
        #expect(controller.showsBanner)
        #expect(!bundle.defaults.bool(forKey: DefaultSpeechSetupController.dismissedPreferenceKey))
        #expect(downloads.values.isEmpty)

        // Missing-model worker disposition defers for setup (unless debug fixture overrides worker).
        #expect(SpeechTranscriptionGate.missingModelDisposition(fixtureOverridesWorker: false) == .deferForSetup)
        #expect(SpeechTranscriptionGate.missingModelDisposition(fixtureOverridesWorker: true) == .runFixtureWorker)

        // Once a speech model is ready, explicit Write down proceeds to enqueue.
        harness.adoption.cohereVerified(ModelPin.cohereNano.sourceSHA256)
        #expect(SpeechTranscriptionGate.explicitWriteDownDecision(
            hasReadySpeechModel: harness.adoption.hasReadySpeechModel
        ) == .enqueue)
    }
}
