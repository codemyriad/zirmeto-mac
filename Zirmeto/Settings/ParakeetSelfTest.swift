// SPDX-License-Identifier: GPL-3.0-or-later
#if DEBUG
import AppKit
import ZirmetoRecording
import ZirmetoLibrary
import ZirmetoParakeet
import ZirmetoWhistle
import Darwin
import ZirmetoModels

/// Private generated-file proof over the actual queue and signed helpers. Model
/// bytes arrive through stdin, not a sandbox exemption or a network download.
@MainActor enum ParakeetSelfTest {
    private static func phase(_ name: String) {
        FileHandle.standardError.write(Data("Parakeet app phase: \(name), uptime \(ProcessInfo.processInfo.systemUptime)\n".utf8))
    }
    static func run() async {
        let env = ProcessInfo.processInfo.environment
        guard SettingsFixture.id != nil,
              env["ZIRMETO_LOCAL_WORKFLOW_TESTS"] == "1" || env["GITHUB_ACTIONS"] == "true" && env["RUNNER_ENVIRONMENT"] == "github-hosted" else { exit(78) }
        phase("initializing controllers")
        let dataRoot = SpeechModelController.appData
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ZirmetoParakeetProbe-" + UUID().uuidString)
        let backup = dataRoot.appendingPathComponent("private-input")
        let models = SpeechModelController.shared, queue = TranscriptionQueue.shared
        do {
            try FileManager.default.createDirectory(at:root,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
            defer {
                try? FileManager.default.removeItem(at:root); try? FileManager.default.removeItem(at:dataRoot)
                if let id = SettingsFixture.id { SettingsFixture.defaults?.removePersistentDomain(forName:"io.codemyriad.zirmeto.settings-fixture." + id.uuidString) }
            }
            phase("receiving pinned model bytes")
            try await Task.detached(priority:.utility) {
                try FileManager.default.createDirectory(at:backup,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
                for (name,pin) in ParakeetPin.files.sorted(by:{ $0.key < $1.key }) {
                    let file = backup.appendingPathComponent(name)
                    guard FileManager.default.createFile(atPath:file.path,contents:nil,attributes:[.posixPermissions:0o600]) else { throw POSIXError(.EIO) }
                    let stream = try FileHandle(forWritingTo:file); defer { try? stream.close() }
                    var remaining = pin.bytes
                    while remaining > 0 {
                        let bytes = try FileHandle.standardInput.read(upToCount:Int(min(remaining,1 << 20))) ?? Data()
                        guard !bytes.isEmpty else { throw POSIXError(.EIO) }
                        try stream.write(contentsOf:bytes); remaining -= UInt64(bytes.count)
                    }
                }
                guard try FileHandle.standardInput.read(upToCount:1)?.isEmpty != false else { throw POSIXError(.EINVAL) }
            }.value
            // The previous shipped id is deliberately independent of the new
            // production constant: only verified v2 may retire this exact copy.
            let legacy = dataRoot.appendingPathComponent("models/parakeet-ultra-0.6b-int8/18cb623004dd6c15999b93cb70b14d8a1f6e8f3a2a97ff733f104bfc3494f6a9")
            try FileManager.default.createDirectory(at:legacy,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
            let legacyBytes = Data("Private legacy model sentinel".utf8)
            try legacyBytes.write(to:legacy.appendingPathComponent("legacy-model"))
            phase("initial inventory")
            await models.reloadInventory()
            guard try Data(contentsOf:legacy.appendingPathComponent("legacy-model")) == legacyBytes else { throw POSIXError(.EINVAL) }
            let recommendationEligible = models.recommendationCapable && models.recommendationDiskAvailable
            guard !models.downloaded, !models.usesParakeet else { throw POSIXError(.EINVAL) }
            models.dismissSetupBanner()
            guard !models.showsSetupBanner else { throw POSIXError(.EINVAL) }
            let relaunchedSuggestion = SpeechModelController()
            await relaunchedSuggestion.refresh()
            guard !relaunchedSuggestion.showsSetupBanner else { throw POSIXError(.EINVAL) }
            phase("installing and verifying model")
            try install(backup)
            await models.reloadInventory()
            guard !FileManager.default.fileExists(atPath:legacy.path) else { throw POSIXError(.EINVAL) }
            guard models.downloaded else { throw POSIXError(.EINVAL) }
            models.chooseParakeet(true)
            let relaunchedChoice = SpeechModelController(); await relaunchedChoice.refresh()
            guard models.usesParakeet, relaunchedChoice.usesParakeet else { throw POSIXError(.EINVAL) }
            // A broken unused installation must not hide Remove and wedge
            // Download/Try again. Inventory cleans it without a network client.
            for name in ["tokens.txt","receipt.json","NOTICE.txt"] {
                phase("unused damaged installation: " + name)
                try FileManager.default.removeItem(at:SpeechModelController.modelDirectory.appendingPathComponent(name))
                await models.reloadInventory()
                guard !models.downloaded,!models.usesParakeet,!models.busy,
                      !FileManager.default.fileExists(atPath:SpeechModelController.modelDirectory.path) else { throw POSIXError(.EINVAL) }
                try install(backup)
                await models.reloadInventory()
                guard models.downloaded else { throw POSIXError(.EINVAL) }
                models.chooseParakeet(true)
            }
            let first = try meeting(root:root,title:"Parakeet active")
            let second = try meeting(root:root,title:"Whistle queued")
            phase("accepting Parakeet queue job")
            let (acceptedEvents,accepted) = AsyncStream<(URL,String)>.makeStream(bufferingPolicy:.bufferingNewest(1))
            let (workerEvents,workerRelease) = AsyncStream<Void>.makeStream(bufferingPolicy:.bufferingNewest(1))
            defer { queue.fixtureAcceptance = nil; accepted.finish(); workerRelease.yield(()); workerRelease.finish() }
            queue.fixtureAcceptance = { folder,engine in
                accepted.yield((folder,engine))
                var next = workerEvents.makeAsyncIterator(); _ = await next.next()
            }
            queue.enqueue(first)
            var acceptance = acceptedEvents.makeAsyncIterator()
            guard let firstAccepted = await acceptance.next(), firstAccepted.0 == first.folder,
                  firstAccepted.1 == "parakeet",queue.activeModel == "parakeet" else { throw POSIXError(.EINVAL) }
            queue.fixtureAcceptance = nil; accepted.finish()
            await models.reloadInventory()
            guard models.downloaded,models.usesParakeet,
                  FileManager.default.fileExists(atPath:SpeechModelController.modelDirectory.path) else { throw POSIXError(.EINVAL) }
            // This is after the production queue accepts and retains the lease,
            // before this worker necessarily finishes hashing/loading the model.
            let lockFile = SpeechModelController.modelDirectory.deletingLastPathComponent().appendingPathComponent("." + ParakeetPin.sourceSHA256 + ".lock")
            let held = open(lockFile.path,O_RDWR | O_CREAT | O_CLOEXEC,0o600)
            guard held >= 0,flock(held,LOCK_EX | LOCK_NB) == 0 else { if held >= 0 { close(held) }; throw POSIXError(.EIO) }
            let previousMessage = models.message
            let release = DispatchSemaphore(value:0)
            defer { release.signal() }
            Thread.detachNewThread { release.wait(); flock(held,LOCK_UN); close(held) }
            phase("two-step model removal confirmation before delete")
            models.requestRemoval()
            guard models.confirmingRemoval, !models.busy, models.downloaded, models.usesParakeet,
                  FileManager.default.fileExists(atPath:SpeechModelController.modelDirectory.path) else { throw POSIXError(.EINVAL) }
            models.cancelRemoval()
            guard !models.confirmingRemoval, !models.busy, models.downloaded, models.usesParakeet,
                  FileManager.default.fileExists(atPath:SpeechModelController.modelDirectory.path) else { throw POSIXError(.EINVAL) }
            models.confirmRemoval()
            guard !models.busy, models.downloaded, models.usesParakeet,
                  FileManager.default.fileExists(atPath:SpeechModelController.modelDirectory.path) else { throw POSIXError(.EINVAL) }
            phase("removing accepted model while lock held")
            let (lockEvents,lockWaiting) = AsyncStream<Void>.makeStream(bufferingPolicy:.bufferingNewest(1))
            models.fixtureRemovalLockWaiting = { lockWaiting.yield(()) }
            defer { models.fixtureRemovalLockWaiting = nil; lockWaiting.finish() }
            models.requestRemoval()
            guard models.confirmingRemoval else { throw POSIXError(.EINVAL) }
            models.confirmRemoval()
            guard !models.confirmingRemoval else { throw POSIXError(.EINVAL) }
            try FileManager.default.removeItem(at:SpeechModelController.modelDirectory.appendingPathComponent("NOTICE.txt"))
            var waiting = lockEvents.makeAsyncIterator()
            guard await waiting.next() != nil else { throw POSIXError(.EINVAL) }
            models.fixtureRemovalLockWaiting = nil; lockWaiting.finish()
            await models.reloadInventory() // Reopening Settings cannot start a second cleanup during Remove.
            guard models.busy,models.downloaded,models.message == previousMessage else { throw POSIXError(.EINVAL) }
            release.signal()
            phase("waiting for Remove disk commit")
            await models.waitForOperation()
            guard !models.usesParakeet, !models.downloaded,
                  !FileManager.default.fileExists(atPath:SpeechModelController.modelDirectory.path),
                  models.message == UXText.mac("models.parakeetUltra.removedFallback.none") else { throw POSIXError(.EINVAL) }
            guard queue.activeModel == "parakeet",queue.active == first.folder else { throw POSIXError(.EINVAL) }
            phase("waiting for Parakeet and post-remove queued meeting")
            workerRelease.yield(()); workerRelease.finish()
            let secondSucceeded = try await completionStatus(of:second,queue:queue) { queue.enqueue(second) }
            phase("Parakeet and post-remove queued meeting finished")
            let firstDone = try checked(first,model:ParakeetPin.transcriptModel,language:"und")
            guard !secondSucceeded,
                  let secondScanned = try LibraryScanner(root:root).scan().meetings.first(where:{ $0.id == second.id }),
                  secondScanned.title == second.title, secondScanned.notes == second.notes,
                  !secondScanned.audioFiles.isEmpty else { throw POSIXError(.EINVAL) }
            // Same-size corrupt tokens pass inventory, then fail the worker's
            // pinned hash check. The real queue must fail cleanly (no Whistle fallback),
            // delete the invalid model, and preserve metadata + audio.
            try install(backup)
            let tokens = SpeechModelController.modelDirectory.appendingPathComponent("tokens.txt")
            try FileManager.default.removeItem(at:tokens)
            try Data(repeating:0,count:Int(ParakeetPin.files["tokens.txt"]!.bytes)).write(to:tokens)
            await models.reloadInventory()
            guard !models.downloaded, !models.usesParakeet,
                  !FileManager.default.fileExists(atPath:SpeechModelController.modelDirectory.path) else { throw POSIXError(.EINVAL) }
            try install(backup); await models.reloadInventory()
            models.chooseParakeet(true)
            guard models.downloaded, models.usesParakeet else { throw POSIXError(.EINVAL) }
            // Once verified, inventory can stay cheap; the worker must still
            // reject files changed after that verification and clean up safely.
            try FileManager.default.removeItem(at:tokens)
            try Data(repeating:0,count:Int(ParakeetPin.files["tokens.txt"]!.bytes)).write(to:tokens)
            await models.reloadInventory(); models.chooseParakeet(true)
            guard models.usesParakeet else { throw POSIXError(.EINVAL) }
            phase("invalid-model rejection without Whistle fallback")
            let third = try meeting(root:root,title:"Invalid model rejection")
            let thirdSucceeded = try await completionStatus(of:third,queue:queue) { queue.enqueue(third) }
            guard !thirdSucceeded, !models.usesParakeet, !models.downloaded,
                  models.message == UXText.mac("models.parakeetUltra.invalidFallback.none"),
                  !FileManager.default.fileExists(atPath:SpeechModelController.modelDirectory.path),
                  let thirdScanned = try LibraryScanner(root:root).scan().meetings.first(where:{ $0.id == third.id }),
                  thirdScanned.title == third.title, thirdScanned.notes == third.notes,
                  !thirdScanned.audioFiles.isEmpty else { throw POSIXError(.EINVAL) }
            // Reinstall verified Parakeet for DC-only empty transcript check.
            try install(backup); await models.reloadInventory(); models.chooseParakeet(true)
            guard models.downloaded, models.usesParakeet else { throw POSIXError(.EINVAL) }
            phase("DC-only empty transcript")
            let quiet = try meeting(root:root,title:"DC-only empty transcript",dcOnly:true)
            try await completion(of:quiet,queue:queue) { queue.enqueue(quiet) }
            let empty = try LibraryScanner(root:root).scan().meetings.first(where:{ $0.id == quiet.id })
            guard let empty,empty.hasNoSpeech,empty.canWriteDown,!empty.canQueueAutomatically else { throw POSIXError(.EINVAL) }
            let before = try Data(contentsOf:quiet.folder.appendingPathComponent("meeting.json"))
            let detail = MeetingDetailModel(meeting:empty,frozen:true)
            phase("empty-transcript explicit retry")
            try await completion(of:quiet,queue:queue) {
                queue.writeDown(detail); queue.writeDown(detail)
                guard queue.isBusy else { throw POSIXError(.EINVAL) } // Must clear the prior completed job's known key.
            }
            guard try LibraryScanner(root:root).scan().meetings.first(where:{ $0.id == quiet.id })?.hasNoSpeech == true,
                  try Data(contentsOf:quiet.folder.appendingPathComponent("meeting.json")) != before else { throw POSIXError(.EINVAL) }
            phase("all assertions completed")
            let report: [String:Any] = ["physicalMemoryBytes":ProcessInfo.processInfo.physicalMemory,"suggestionMemoryBytes":models.recommendationMemoryBytes,"suggestionEligible":recommendationEligible,
                "sandboxedBundledParakeet":true,"parakeetWords":firstDone.transcriptItems.count,
                "legacyIdRetiredOnlyAfterV2Verifies":true,"suggestionDismissalPersists":true,"removePreservesAcceptedJob":true,
                "invalidModelDeleted":true,"choicePersisted":true,
                "metadataAndAudioPreserved":true,"audioDevicesOpened":false,
                "unusedDamagedInstallationRecovers":true,"removeMessageFollowsDiskCommit":true,
                "inventoryPreservesAcceptedModel":true,"emptyTranscriptRetryRequeues":true,
                "removeLockObserved":true,"acceptedJobHeldDuringRemove":true,"queueCompletionEvents":true]
            FileHandle.standardOutput.write(try JSONSerialization.data(withJSONObject:report,options:[.sortedKeys]) + Data([10])); exit(0)
        } catch {
            // Retain the initiating failure even if shutdown itself stalls.
            FileHandle.standardError.write(Data("Parakeet app proof failed: \(error)\n".utf8))
            phase("waiting for shutdown after failure")
            queue.beginShutdown(); await queue.waitForShutdown()
            exit(1)
        }
    }
    private static func install(_ input: URL) throws {
        let target = SpeechModelController.modelDirectory
        try FileManager.default.createDirectory(at:target,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        for name in ParakeetPin.files.keys {
            let source = input.appendingPathComponent(name), output = target.appendingPathComponent(name)
            if clonefile(source.path,output.path,0) != 0 { try FileManager.default.copyItem(at:source,to:output) }
        }
        struct FixtureReceipt: Encodable { let pin: ModelPin; let files: [ModelAsset] }
        let manifest = Bundle.main.url(forResource:"model-manifest",withExtension:"json",subdirectory:"Parakeet")!
        let plan = try ModelManifest.plan(Data(contentsOf:manifest),pin:.parakeetUltra)
        try JSONEncoder().encode(FixtureReceipt(pin:plan.pin,files:plan.files)).write(to:target.appendingPathComponent("receipt.json"))
        try Data("Private model fixture: moondream/parakeet-ultra, CC-BY-4.0.\nhttps://huggingface.co/moondream/parakeet-ultra\n".utf8).write(to:target.appendingPathComponent("NOTICE.txt"))
    }
    private static func meeting(root: URL,title: String,dcOnly: Bool = false) throws -> LibraryMeeting {
        let session = try RecordingSession(parent:root,title:title,source:"macos")
        try session.addTrack(id:"microphone",label:"Microphone",kind:"microphone",sampleRate:16000,channels:1)
        let pcm: Data
        if dcOnly {
            var sample = Int16(-2060).littleEndian
            let pair = withUnsafeBytes(of:&sample) { Data($0) }
            pcm = (0..<16000).reduce(into:Data()) { result,_ in result.append(pair) }
        } else { pcm = Data(try Data(contentsOf:Bundle.main.resourceURL!.appendingPathComponent("Whistle/jfk.wav")).dropFirst(44)) }
        for at in stride(from:0,to:pcm.count,by:64000) {
            let start = pcm.startIndex + at, end = min(pcm.endIndex,start + 64000)
            try session.append(id:"microphone",pcm:Data(pcm[start..<end]),offsetMs:Double(at)/32)
        }
        try session.finish()
        let writer = try MeetingMetadataWriter(directory:session.directory,id:session.manifest.id)
        try writer.transaction {
            $0["title"] = title; $0["titleSource"] = "user"
            $0["notes"] = [["atMs":0,"text":"Keep this note"]]
        }
        guard let meeting = try LibraryScanner(root:root).scan().meetings.first(where:{ $0.id == session.manifest.id }) else { throw POSIXError(.EINVAL) }
        return meeting
    }
    private static func checked(_ original: LibraryMeeting,model: String,language: String?) throws -> LibraryMeeting {
        guard let found = try LibraryScanner(root:original.folder.deletingLastPathComponent()).scan().meetings.first(where:{ $0.id == original.id }),
              found.state.transcript == .done, found.transcriptModel == model, !found.transcriptItems.isEmpty,
              found.title == original.title, found.notes == original.notes else { throw POSIXError(.EINVAL) }
        let body = try JSONSerialization.jsonObject(with:Data(contentsOf:original.folder.appendingPathComponent("transcript.json"))) as! [String:Any]
        if let language { guard body["language"] as? String == language else { throw POSIXError(.EINVAL) } }
        let pcm = try Data(contentsOf:Bundle.main.resourceURL!.appendingPathComponent("Whistle/jfk.wav")).dropFirst(44)
        guard let audio = original.audioFiles.first, try Data(contentsOf:audio).dropFirst(44) == pcm,
              found.transcriptItems.allSatisfy({ $0.speaker == "me" }) else { throw POSIXError(.EINVAL) }
        return found
    }
    private static func completionStatus(of meeting: LibraryMeeting,queue: TranscriptionQueue,start: () throws -> Void) async throws -> Bool {
        let succeeded: Bool = try await withCheckedThrowingContinuation { continuation in
            queue.fixtureCompletion = { folder,_,succeeded in
                guard folder == meeting.folder else { return }
                queue.fixtureCompletion = nil; continuation.resume(returning:succeeded)
            }
            do { try start() }
            catch { queue.fixtureCompletion = nil; continuation.resume(throwing:error) }
        }
        guard !queue.isBusy else { throw POSIXError(.EINVAL) }
        return succeeded
    }
    private static func completion(of meeting: LibraryMeeting,queue: TranscriptionQueue,start: () throws -> Void) async throws {
        let succeeded = try await completionStatus(of:meeting,queue:queue,start:start)
        guard succeeded else { throw POSIXError(.EINVAL) }
    }
}
#endif
