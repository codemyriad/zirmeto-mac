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

struct DefaultSpeechSetupTests {
    private static let cohereCompressed: UInt64 = 297_453_684
    private static let cohereRaw: UInt64 = 334_728_224
    private static let diarizationCompressed: UInt64 = 64_915_668
    private static let diarizationRaw: UInt64 = 103_967_426
    private static let camppCompressed: UInt64 = 27_138_478
    private static let camppRaw: UInt64 = 29_596_978

    private struct SyntheticBundle {
        let root: URL
        let appData: URL
        let cohereManifest: URL
        let voiceManifest: URL
        let cohereBytes: Data
        let diarizationBytes: Data
        let voicesBytes: Data

        static func create() throws -> SyntheticBundle {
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
                voicesBytes: voicesBytes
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

        func cleanup() {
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

    /// Finding 3 regression: Existing installations predating backup exclusion receive
    /// `isExcludedFromBackup = true` on offline inventory with zero network requests.
    @Test func existingInstallGetsBackupExclusionOnOfflineInventoryWithoutNetwork() throws {
        let bundle = try SyntheticBundle.create()
        defer { bundle.cleanup() }

        let cohereDir = try bundle.installValid(.cohereNano)
        let diarDir = try bundle.installValid(.nemotronDiarization)
        let voicesDir = try bundle.installValid(.savedVoices)
        let modelsRoot = bundle.appData.appendingPathComponent("models", isDirectory: true)
        let stagingRoot = bundle.appData.appendingPathComponent("model-downloads", isDirectory: true)
        try FileManager.default.createDirectory(at: stagingRoot, withIntermediateDirectories: true)

        // Simulate a pre-update installation that does not have backup exclusion set yet.
        for var dir in [modelsRoot, stagingRoot, cohereDir, diarDir, voicesDir] {
            var values = URLResourceValues()
            values.isExcludedFromBackup = false
            try dir.setResourceValues(values)
            #expect(try dir.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == false)
        }

        // Offline inventory initialization (zero network requests).
        let inspected = DefaultSpeechSetupPlan.inspect(
            appData: bundle.appData,
            cohereManifest: bundle.cohereManifest,
            voiceManifest: bundle.voiceManifest
        )
        #expect(inspected.cohereValid)
        #expect(inspected.plan.isComplete)

        for dir in [modelsRoot, stagingRoot, cohereDir, diarDir, voicesDir] {
            let freshURL = URL(fileURLWithPath: dir.path, isDirectory: true)
            #expect(try freshURL.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
        }
    }

    /// Finding 2 regression: Same-size corruption in a speaker model (CAM++ or Nemotron)
    /// is detected by unified setup inspection and only the damaged component is retried.
    @Test func sameSizeCorruptSpeakerModelIsDetectedAndOnlyDamagedComponentIsRetried() async throws {
        let bundle = try SyntheticBundle.create()
        defer { bundle.cleanup() }

        _ = try bundle.installValid(.cohereNano)
        _ = try bundle.installValid(.nemotronDiarization)
        let voicesDir = try bundle.installValid(.savedVoices)

        let healthy = DefaultSpeechSetupPlan.inspect(
            appData: bundle.appData,
            cohereManifest: bundle.cohereManifest,
            voiceManifest: bundle.voiceManifest
        )
        #expect(healthy.plan.isComplete)

        // Overwrite CAM++ with exact same-size corrupt bytes (keeping receipt + NOTICE intact).
        let camppFile = voicesDir.appendingPathComponent("3dspeaker_speech_campplus_sv_en_voxceleb_16k.onnx")
        let corruptBytes = Data(repeating: 0xAA, count: bundle.voicesBytes.count)
        try corruptBytes.write(to: camppFile)

        let damaged = DefaultSpeechSetupPlan.inspect(
            appData: bundle.appData,
            cohereManifest: bundle.cohereManifest,
            voiceManifest: bundle.voiceManifest
        )
        #expect(!damaged.plan.isComplete)
        #expect(damaged.plan.missingComponents.map(\.kind) == [.savedVoices])

        let requested = LockedRecorder<DefaultSpeechSetupPlan.ComponentKind>()
        let outcome = await DefaultSpeechSetupCoordinator.run(
            plan: damaged.plan,
            install: { kind, progress in
                requested.append(kind)
                progress(0.5)
                _ = try bundle.installValid(kind)
                progress(1.0)
            },
            onProgress: { _ in },
            onComponentInstalled: { _ in }
        )
        #expect(outcome == .completed)
        #expect(requested.values == [.savedVoices])

        let repaired = DefaultSpeechSetupPlan.inspect(
            appData: bundle.appData,
            cohereManifest: bundle.cohereManifest,
            voiceManifest: bundle.voiceManifest
        )
        #expect(repaired.plan.isComplete)
    }

    /// Finding 4 regression: Consent, dismissal (0 transfers), and reuse of verified installs.
    @Test func dismissalTriggersZeroTransfersAndVerifiedInstallsAreReusedWithoutRedownload() async throws {
        let bundle = try SyntheticBundle.create()
        defer { bundle.cleanup() }

        let fresh = DefaultSpeechSetupPlan.inspect(
            appData: bundle.appData,
            cohereManifest: bundle.cohereManifest,
            voiceManifest: bundle.voiceManifest
        )
        #expect(fresh.plan.missingComponents.map(\.kind) == [.cohereNano, .nemotronDiarization, .savedVoices])

        // Dismissal suppresses banner without transferring anything.
        var dismissal = SpeechSetupDismissal()
        #expect(dismissal.showBanner(missingAny: !fresh.plan.isComplete, busy: false))
        dismissal.dismiss()
        #expect(!dismissal.showBanner(missingAny: !fresh.plan.isComplete, busy: false))

        // Explicit consent downloads all 3 components and activates Cohere.
        let downloaded = LockedRecorder<DefaultSpeechSetupPlan.ComponentKind>()
        let installedEvents = LockedRecorder<DefaultSpeechSetupPlan.ComponentKind>()
        let progressEvents = LockedRecorder<Double>()

        let firstOutcome = await DefaultSpeechSetupCoordinator.run(
            plan: fresh.plan,
            install: { kind, progress in
                downloaded.append(kind)
                progress(0.5)
                _ = try bundle.installValid(kind)
                progress(1.0)
            },
            onProgress: { progressEvents.append($0) },
            onComponentInstalled: { kind in
                installedEvents.append(kind)
            }
        )
        #expect(firstOutcome == .completed)
        #expect(downloaded.values == [.cohereNano, .nemotronDiarization, .savedVoices])
        #expect(installedEvents.values == [.cohereNano, .nemotronDiarization, .savedVoices])
        #expect(progressEvents.values.last == 1.0)
        var adoption = SpeechModelAdoption()
        if installedEvents.values.contains(.cohereNano) {
            adoption.cohereVerified(ModelPin.cohereNano.sourceSHA256)
        }
        #expect(adoption.choice == .cohereNano)
        #expect(adoption.hasReadySpeechModel)

        // Simulate app restart / update with same models on disk: reuse with 0 transfers.
        let afterRestart = DefaultSpeechSetupPlan.inspect(
            appData: bundle.appData,
            cohereManifest: bundle.cohereManifest,
            voiceManifest: bundle.voiceManifest
        )
        #expect(afterRestart.plan.isComplete)
        let secondCalls = LockedRecorder<DefaultSpeechSetupPlan.ComponentKind>()
        let secondOutcome = await DefaultSpeechSetupCoordinator.run(
            plan: afterRestart.plan,
            install: { kind, _ in secondCalls.append(kind) },
            onProgress: { _ in },
            onComponentInstalled: { _ in }
        )
        #expect(secondOutcome == .alreadyComplete)
        #expect(secondCalls.values.isEmpty)
    }

    /// Finding 4 regression: Event-gated cancellation classifies cancel separately from failure,
    /// preserves already-verified components, and subsequent retry downloads only remaining ones.
    @Test func eventGatedCancellationPreservesVerifiedComponentsAndClassifiesSeparately() async throws {
        let bundle = try SyntheticBundle.create()
        defer { bundle.cleanup() }

        let initial = DefaultSpeechSetupPlan.inspect(
            appData: bundle.appData,
            cohereManifest: bundle.cohereManifest,
            voiceManifest: bundle.voiceManifest
        )
        let enteredSecond = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let requested = LockedRecorder<DefaultSpeechSetupPlan.ComponentKind>()

        let task = Task {
            await DefaultSpeechSetupCoordinator.run(
                plan: initial.plan,
                install: { kind, progress in
                    requested.append(kind)
                    if kind == .cohereNano {
                        _ = try bundle.installValid(.cohereNano)
                        progress(1.0)
                        return
                    }
                    // Signal test when second download starts, then wait for cancellation.
                    let cancelGate = CancelGate()
                    enteredSecond.continuation.yield(())
                    try await cancelGate.wait()
                },
                onProgress: { _ in },
                onComponentInstalled: { _ in }
            )
        }

        var iter = enteredSecond.stream.makeAsyncIterator()
        _ = await iter.next()
        task.cancel()
        let outcome = await task.value
        #expect(outcome == .cancelled)
        #expect(requested.values == [.cohereNano, .nemotronDiarization])

        // Re-inspect after cancel: Cohere is preserved; only diarization + CAM++ remain.
        let afterCancel = DefaultSpeechSetupPlan.inspect(
            appData: bundle.appData,
            cohereManifest: bundle.cohereManifest,
            voiceManifest: bundle.voiceManifest
        )
        #expect(afterCancel.cohereValid)
        #expect(afterCancel.plan.missingComponents.map(\.kind) == [.nemotronDiarization, .savedVoices])
    }

    /// Finding 4 regression: Partial failure keeps working components and retry fetches only missing.
    @Test func partialFailureKeepsWorkingComponentsAndRetryDownloadsOnlyMissing() async throws {
        let bundle = try SyntheticBundle.create()
        defer { bundle.cleanup() }

        struct SimulatedNetworkError: Error {}

        let initial = DefaultSpeechSetupPlan.inspect(
            appData: bundle.appData,
            cohereManifest: bundle.cohereManifest,
            voiceManifest: bundle.voiceManifest
        )
        let firstRun = await DefaultSpeechSetupCoordinator.run(
            plan: initial.plan,
            install: { kind, progress in
                if kind == .nemotronDiarization { throw SimulatedNetworkError() }
                _ = try bundle.installValid(kind)
                progress(1.0)
            },
            onProgress: { _ in },
            onComponentInstalled: { _ in }
        )
        #expect(firstRun == .partialFailure(firstFailed: .nemotronDiarization))

        let afterPartial = DefaultSpeechSetupPlan.inspect(
            appData: bundle.appData,
            cohereManifest: bundle.cohereManifest,
            voiceManifest: bundle.voiceManifest
        )
        #expect(afterPartial.cohereValid)
        #expect(afterPartial.plan.missingComponents.map(\.kind) == [.nemotronDiarization])

        let retryCalls = LockedRecorder<DefaultSpeechSetupPlan.ComponentKind>()
        let retryOutcome = await DefaultSpeechSetupCoordinator.run(
            plan: afterPartial.plan,
            install: { kind, progress in
                retryCalls.append(kind)
                _ = try bundle.installValid(kind)
                progress(1.0)
            },
            onProgress: { _ in },
            onComponentInstalled: { _ in }
        )
        #expect(retryOutcome == .completed)
        #expect(retryCalls.values == [.nemotronDiarization])
    }

    /// Finding 1 regression: Event-gated offline restart where Library scan finishes BEFORE
    /// asynchronous model inventory verification — awaiting recordings must be reconsidered
    /// as soon as inventory establishes readiness.
    @Test func offlineRestartReconsidersAwaitingRecordingsWhenInventoryFinishesAfterLibraryScan() async {
        let gate = SpeechReadinessQueueGate()
        let libraryScanned = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let allowInventoryFinish = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))

        // 1. Library scan finishes first while speech model inventory is still in progress.
        let immediate = gate.libraryScanned(untranscribedIDs: ["offline-meeting-1", "offline-meeting-2"])
        #expect(immediate.isEmpty)
        libraryScanned.continuation.yield(())

        // 2. Inventory finishes asynchronously after Library scan.
        let inventoryTask = Task<[String], Never> {
            var scanIter = libraryScanned.stream.makeAsyncIterator()
            _ = await scanIter.next()
            var allowIter = allowInventoryFinish.stream.makeAsyncIterator()
            _ = await allowIter.next()
            return gate.inventoryUpdated(speechReady: true)
        }

        allowInventoryFinish.continuation.yield(())
        let reconsidered = await inventoryTask.value
        #expect(reconsidered == ["offline-meeting-1", "offline-meeting-2"])

        // Subsequent refresh while already ready does not spuriously re-trigger.
        #expect(gate.inventoryUpdated(speechReady: true).isEmpty)
    }
}
