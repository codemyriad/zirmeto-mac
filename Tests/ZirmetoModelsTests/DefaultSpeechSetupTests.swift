// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Testing
@testable import ZirmetoModels

struct DefaultSpeechSetupTests {
    private static let cohereCompressed: UInt64 = 297_453_684
    private static let cohereRaw: UInt64 = 334_728_224
    private static let diarizationCompressed: UInt64 = 64_915_668
    private static let diarizationRaw: UInt64 = 103_967_426
    private static let camppCompressed: UInt64 = 27_138_478
    private static let camppRaw: UInt64 = 29_596_978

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
        // Exact sum from D-1662: 297,453,684 + 64,915,668 + 27,138,478 = 389,507,830
        #expect(fresh.remainingCompressedBytes == 389_507_830)
        #expect(DefaultSpeechSetupPlan.roundedUpTransferBytes(fresh.remainingCompressedBytes) == 390_000_000)
        let en = DefaultSpeechSetupPlan.formatRoundedTransferSize(fresh.remainingCompressedBytes, locale: Locale(identifier: "en_US"))
        #expect(en == "390 MB")
        let fr = DefaultSpeechSetupPlan.formatRoundedTransferSize(fresh.remainingCompressedBytes, locale: Locale(identifier: "fr_FR"))
        #expect(fr.contains("390"))
    }

    @Test func partialInstallComputesOnlyMissingBytesAndPeakDiskSpace() {
        // Only CAM++ voice recognition missing -> 27,138,478 bytes -> 28 MB.
        let onlyVoicesMissing = makePlan(cohere: true, diarization: true, voices: false)
        #expect(!onlyVoicesMissing.isComplete)
        #expect(onlyVoicesMissing.hasSpeechModel)
        #expect(onlyVoicesMissing.missingComponents.map(\.kind) == [.savedVoices])
        #expect(onlyVoicesMissing.remainingCompressedBytes == Self.camppCompressed)
        #expect(DefaultSpeechSetupPlan.roundedUpTransferBytes(onlyVoicesMissing.remainingCompressedBytes) == 28_000_000)
        #expect(DefaultSpeechSetupPlan.formatRoundedTransferSize(onlyVoicesMissing.remainingCompressedBytes, locale: Locale(identifier: "en_US")) == "28 MB")

        // All three verified -> 0 bytes, complete, never prompts.
        let complete = makePlan(cohere: true, diarization: true, voices: true)
        #expect(complete.isComplete)
        #expect(complete.missingComponents.isEmpty)
        #expect(complete.remainingCompressedBytes == 0)
        #expect(complete.peakSpaceRequired == 0)
        #expect(DefaultSpeechSetupPlan.roundedUpTransferBytes(0) == 0)

        // Sequential peak space is at least the largest single step and exceeds raw sum.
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
}
