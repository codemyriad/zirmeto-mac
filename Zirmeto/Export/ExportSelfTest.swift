// SPDX-License-Identifier: GPL-3.0-or-later
#if DEBUG
import AppKit
import ZirmetoKit
import ZirmetoLibrary
import ZirmetoRecording
import ZirmetoExport
import Darwin

/// Packaging proof using generated RAM audio and this app's private temporary
/// directory. No device, user Library or Documents access is involved.
@MainActor enum ExportSelfTest {
    static func run() async {
        let env = ProcessInfo.processInfo.environment
        guard env["ZIRMETO_HOSTED_EXPORT"] == "1",
              (env["GITHUB_ACTIONS"] == "true" && env["RUNNER_ENVIRONMENT"] == "github-hosted") || env["ZIRMETO_LOCAL_WORKFLOW_TESTS"] == "1" else { exit(78) }
        do {
            let bundle = Bundle.main.bundleURL
            var report = try await Task.detached {
                let root = FileManager.default.temporaryDirectory.appendingPathComponent("ZirmetoExportProbe-" + UUID().uuidString)
                try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
                defer { try? FileManager.default.removeItem(at:root) }
                let session = try RecordingSession(parent:root.appendingPathComponent("Library"),title:"Offline tone",source:"macos")
                try session.addTrack(id:"mic",label:"Microphone",kind:"microphone",sampleRate:16000,channels:1)
                var pcm = Data()
                for n in 0..<16000 {
                    var value = Int16(6000 * sin(Double(n) * 2 * .pi * 440 / 16000)).littleEndian
                    withUnsafeBytes(of:&value) { pcm.append(contentsOf:$0) }
                }
                try session.appendNative(id:"mic",pcm:pcm,offsetMs:0); try session.finish()
                let writer = try MeetingMetadataWriter(directory:session.directory,id:session.manifest.id)
                try writer.transaction { $0["notes"] = [["atMs":200,"text":"Generated tone"]] }
                guard let meeting = try LibraryScanner(root:root.appendingPathComponent("Library")).scan().meetings.first else { throw MeetingExportError.invalidSource }
                let artifact = try MeetingFileExporter.zirmeto(meeting,assets:OpusAssets.bundled(app:bundle))
                let output = root.appendingPathComponent("Output")
                try FileManager.default.createDirectory(at:output,withIntermediateDirectories:false)
                let saved = try ExportDestination.folder(artifact,directory:output,title:"Offline tone",extension:"opus")
                let imported = try LibraryImport.copy(saved,into:root.appendingPathComponent("Received"))
                guard imported.state.transcript == .none, imported.canWriteDown, imported.notes.first?.text == "Generated tone" else { throw MeetingExportError.invalidSource }
                let again = try MeetingFileExporter.zirmeto(imported,assets:nil)
                let first = try ZirmetoReader.read(contentsOf:saved), second = try ZirmetoReader.read(contentsOf:again.url)
                guard first.state == .ok, second.state == .ok, try first.audioDigest?.get() == second.audioDigest?.get(), first.manifest?.audio.sampleCount == 48000 else { throw MeetingExportError.invalidSource }
                return ["sealedBundledOpus":true,"sandboxExport":true,"emptyWordsReadyToWriteDown":true,"notesRoundTrip":true,"opusDigestPreserved":true]
            }.value
            try await verifyBulkZipFailureReleasesPowerLeaseBeforeErrorPresentation()
            report["bulkZipFailureReleasesPowerLeaseBeforeError"] = true
            let data = try JSONSerialization.data(withJSONObject:report,options:[.sortedKeys])
            FileHandle.standardOutput.write(data + Data([10])); exit(0)
        } catch {
            FileHandle.standardError.write(Data("Export packaging self-test failed: \(error)\n".utf8)); exit(1)
        }
    }

    private static func verifyBulkZipFailureReleasesPowerLeaseBeforeErrorPresentation() async throws {
        let coordinator = BulkZipExportCoordinator.shared
        let powerGuard = PowerActivityGuard.shared
        guard !powerGuard.isHeld, powerGuard.activeCount == 0 else {
            throw NSError(domain: "ExportSelfTest", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Expected no active power lease before bulk ZIP failure test (held=\(powerGuard.isHeld), activeCount=\(powerGuard.activeCount))"
            ])
        }

        let failureDestination = FileManager.default.temporaryDirectory
            .appendingPathComponent("ZirmetoBulkZipFailureProbe-\(UUID().uuidString).zip")
        var presentedError: Error?
        var heldAtErrorPresentation: Bool?
        var activeCountAtErrorPresentation: Int?

        coordinator.fixtureOnPresentError = { error in
            presentedError = error
            heldAtErrorPresentation = powerGuard.isHeld
            activeCountAtErrorPresentation = powerGuard.activeCount
        }
        defer {
            coordinator.fixtureOnPresentError = nil
            try? FileManager.default.removeItem(at: failureDestination)
        }

        // Passing no exportable meetings deterministically fails with MeetingExportError.invalidSource
        // after BulkZipExportCoordinator acquires its power lease.
        coordinator.startExportForTesting([], to: failureDestination)
        guard powerGuard.isHeld, powerGuard.activeCount == 1 else {
            throw NSError(domain: "ExportSelfTest", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "Expected bulk ZIP export to hold power lease while running (held=\(powerGuard.isHeld), activeCount=\(powerGuard.activeCount))"
            ])
        }

        await coordinator.waitForShutdown()

        guard presentedError != nil else {
            throw NSError(domain: "ExportSelfTest", code: 3, userInfo: [
                NSLocalizedDescriptionKey: "Expected failed bulk ZIP export to present an error"
            ])
        }
        guard heldAtErrorPresentation == false, activeCountAtErrorPresentation == 0 else {
            throw NSError(domain: "ExportSelfTest", code: 4, userInfo: [
                NSLocalizedDescriptionKey: "Power lease was still held when error presentation began (held=\(String(describing: heldAtErrorPresentation)), activeCount=\(String(describing: activeCountAtErrorPresentation)))"
            ])
        }
        guard !powerGuard.isHeld, powerGuard.activeCount == 0, !coordinator.isBusy, coordinator.progress == nil else {
            throw NSError(domain: "ExportSelfTest", code: 5, userInfo: [
                NSLocalizedDescriptionKey: "Bulk ZIP export left stale power or busy state after failure"
            ])
        }
    }
}
#endif
