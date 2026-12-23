// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import AVFoundation
import CryptoKit
import Observation
import ZirmetoLibrary
import ZirmetoPlayback
import ZirmetoModels
import ZirmetoParakeet
import ZirmetoTranscription
import ZirmetoWhistle

@MainActor @Observable final class SavedVoicesController {
    static let shared=SavedVoicesController()
    let store = SavedVoicesStore(appData:SpeechModelController.appData,
        migrationHome:SpeechModelController.appData == ModelStorage.appData ? LibraryLocation.userHome : nil)
    private(set) var snapshot: SavedVoicesSnapshot?
    private(set) var loaded=false
    private(set) var busy=false
    private(set) var modelReady=false
    private(set) var downloadBytes: Int64 = 0
    private(set) var installedBytes: Int64 = 0
    private(set) var downloading=false
    private(set) var progress: Double=0
    private(set) var message: String?
    private var modelRemovalConfirmation=ModelRemovalConfirmation()
    @ObservationIgnored private var modelGeneration=UUID()
    var confirmingModelRemoval: Bool {
        get { modelRemovalConfirmation.pending }
        set { if !newValue { modelRemovalConfirmation.cancel() } }
    }
    var canRemoveModel: Bool { modelReady && !busy && !downloading && !recording }
    private var playingID: String?
    var playing:String? { sample.active ? playingID:nil }
    private(set) var recording=false
    private(set) var sampleReady=false
    private(set) var savingEnrollment=false
    var enrollmentName=""
    var selectedExistingID: String?
    var enrollmentPresented=false
    @ObservationIgnored private var client: ModelDownloadClient?
    @ObservationIgnored private var downloadTask: Task<Void,Never>?
    @ObservationIgnored private let enrollmentOperation=VoiceEnrollmentOperation()
    @ObservationIgnored private var recorder: AVAudioRecorder?
    @ObservationIgnored private let recorderDelegate=VoiceRecorderDelegate()
    @ObservationIgnored private var recordingFile: URL?
    @ObservationIgnored private var prepared: (embedding:[Float], seconds:Double, generation:Int64)?
    @ObservationIgnored private let playback=SessionPlayback()
    @ObservationIgnored private lazy var sample=SpeakerSample(playback:playback)
    var readOnly: Bool { snapshot?.readOnly ?? true }
    var voices: [SavedVoice] { snapshot?.voices ?? [] }
    private(set) var meetingCounts:[String:Int]=[:]
    private var meetingsByKey:[String:LibraryMeeting]=[:]
    static var modelDirectory: URL {
        SpeechModelController.appData.appendingPathComponent("models/" + ModelPin.savedVoices.id + "/" + ModelPin.savedVoices.sourceSHA256)
    }
    func refresh() async {
        #if DEBUG
        do { try await SavedVoicesFixture.prepare(store) }
        catch { message=UXText.text("savedVoices.changeFailed") }
        #endif
        let manifest = Bundle.main.url(forResource:"voice-model-manifest",withExtension:"json",subdirectory:"UX")
        if let plan = await Task.detached(priority:.utility,operation:{
            manifest.flatMap { url in (try? Data(contentsOf:url)).flatMap { try? ModelManifest.plan($0,pin:.savedVoices) } }
        }).value {
            downloadBytes = Int64(plan.compressedBytes); installedBytes = Int64(plan.rawBytes)
        }
        do { snapshot=try await store.snapshot() }
        catch { message=UXText.text("savedVoices.changeFailed") }
        let meetings=LibraryStore.shared.meetings
        meetingsByKey=Dictionary(meetings.map { ($0.folder.lastPathComponent,$0) },uniquingKeysWith:{ first,_ in first })
        let keys=Set(meetingsByKey.keys), profiles=voices
        meetingCounts=await Task.detached(priority:.utility) {
            Dictionary(uniqueKeysWithValues:profiles.map { ($0.id,$0.meetings.filter { keys.contains($0) }.count) })
        }.value
        let file=Self.modelDirectory.appendingPathComponent("3dspeaker_speech_campplus_sv_en_voxceleb_16k.onnx")
        defer { loaded=true }
        modelReady=await Task.detached(priority:.utility) {
            guard let size=try? file.resourceValues(forKeys:[.fileSizeKey,.isSymbolicLinkKey]),
                  size.fileSize == 29_596_978, size.isSymbolicLink != true,
                  let data=try? Data(contentsOf:file,options:.mappedIfSafe) else { return false }
            return SHA256.hash(data:data).map { String(format:"%02x",$0) }.joined() == Voiceprint.model
        }.value
        if !modelReady { modelRemovalConfirmation.cancel() }
    }
    func open() {
        SettingsNavigation.shared.tab = .transcription
        SettingsNavigation.shared.savedVoices=true
        SettingsNavigation.shared.open?()
    }
    func download() {
        guard !downloading else { return }
        modelRemovalConfirmation.cancel(); modelGeneration=UUID()
        message=nil; downloading=true; progress=0
        let client=ModelDownloadClient { value in Task { @MainActor in Self.shared.progress=value } }
        self.client=client
        downloadTask=Task {
            do { _=try await client.install(appData:SpeechModelController.appData,voices:true) }
            catch is CancellationError {}
            catch {
                message=UXText.mac("models.downloadFailed",["model":UXText.text("models.recogniseVoices.name")])
            }
            downloading=false; self.client=nil; downloadTask=nil
            await refresh()
            await SpeechModelController.shared.refreshSetupPlanOnly()
        }
    }
    func cancelDownload() { downloadTask?.cancel(); client?.cancel() }
    func requestModelRemoval() {
        _ = modelRemovalConfirmation.request(removable:modelReady,idle:!busy && !downloading && !recording,generation:modelGeneration)
    }
    func cancelModelRemoval() {
        modelRemovalConfirmation.cancel()
    }
    func confirmModelRemoval() {
        guard modelRemovalConfirmation.confirm(removable:modelReady,idle:!busy && !downloading && !recording,generation:modelGeneration) else { return }
        removeModel()
    }
    func removeModel() {
        guard modelReady, !busy, !downloading, !recording else { return }
        modelRemovalConfirmation.cancel(); modelGeneration=UUID()
        busy=true
        Task {
            do {
                // The installer owns locking and removal of model revisions.
                try await ModelDownloader(appData:SpeechModelController.appData,userAgent:ModelUserAgent.app()).remove(.savedVoices)
                modelReady=false
                await SpeechModelController.shared.refreshSetupPlanOnly()
            } catch { message=UXText.text("savedVoices.changeFailed") }
            busy=false
        }
    }
    func rename(_ voice: SavedVoice, name: String) {
        mutate { try await self.store.rename(voice.id,to:name) }
    }
    func forget(_ voice: SavedVoice) {
        stopSample()
        mutate { try await self.store.forget(voice.id) }
    }
    func forgetEveryone() {
        stopSample()
        mutate { try await self.store.forgetEveryone() }
    }
    private func mutate(_ operation: @escaping @MainActor () async throws -> Void) {
        guard !busy, !readOnly else { return }
        busy=true; message=nil
        Task {
            do { try await operation(); snapshot=try await store.snapshot() }
            catch { message=UXText.text("savedVoices.changeFailed") }
            busy=false
        }
    }
    func playable(_ voice: SavedVoice) -> (LibraryMeeting,VoiceClip)? {
        guard let clip=snapshot?.clips[voice.id], let meeting=meetingsByKey[clip.meeting],
              meeting.canPlaySession, clip.startMs >= 0, clip.endMs > clip.startMs else { return nil }
        return (meeting,clip)
    }
    func play(_ voice: SavedVoice) {
        if playing == voice.id { stopSample(); return }
        guard let (_,clip)=playable(voice), let meeting=LibraryStore.shared.meetings.first(where: { $0.folder.lastPathComponent == clip.meeting }) else { return }
        stopSample()
        if sample.play(meeting,range:clip.startMs..<clip.endMs) { playingID=voice.id }
    }
    func stopSample() { sample.cancel(); playingID=nil }
    func beginEnrollment() {
        guard !readOnly else { return }
        cancelEnrollment(); enrollmentName=""; selectedExistingID=nil; message=nil
        enrollmentPresented=true
    }
    func cancelEnrollment() {
        enrollmentOperation.cancel(); busy=false
        recorder?.stop(); recorder=nil; recording=false; prepared=nil; sampleReady=false
        removeRecording()
    }
    private func removeRecording() {
        if let recordingFile { try? FileManager.default.removeItem(at:recordingFile.deletingLastPathComponent()) }
        recordingFile=nil
    }
    func startRecording() {
        guard !busy, modelReady, !readOnly, !recording,
              !RecordingController.shared.isRecording, !CaptureCollection.shared.isRecording else { return }
        prepared=nil; sampleReady=false; message=nil
        enrollmentOperation.requestPermission(request:{ await AVCaptureDevice.requestAccess(for:.audio) }, granted:{ [self] in
            guard enrollmentPresented else { return }
            let root=FileManager.default.temporaryDirectory.appendingPathComponent("voice-enrollment-"+UUID().uuidString,isDirectory:true)
            try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
            recordingFile=root.appendingPathComponent("sample.wav")
            let recorder=try AVAudioRecorder(url:recordingFile!,settings:[AVFormatIDKey:kAudioFormatLinearPCM,AVSampleRateKey:16000,
                AVNumberOfChannelsKey:1,AVLinearPCMBitDepthKey:16,AVLinearPCMIsFloatKey:false,AVLinearPCMIsBigEndianKey:false])
            recorder.delegate=recorderDelegate
            self.recorder=recorder
            guard recorder.record(forDuration:45) else { throw SavedVoicesError.invalidPrint }
            recording=true
        }, denied:{ self.message=UXText.text("errors.micPermission.line") }, stopRecording:{
            self.recorder?.stop();self.recorder=nil;self.recording=false
        }, failed:{ _ in
            self.removeRecording();self.message=UXText.text("savedVoices.changeFailed")
        })
    }
    func finishRecording() {
        guard recording, let file=recordingFile else { return }
        recorder?.stop(); recorder=nil; recording=false; busy=true
        enrollmentOperation.infer(read:{ [self] in
            let generation=try await store.snapshot().generation
            try Task.checkCancellation()
            let samples=try await VoiceEnrollmentWork.run { try Self.readGuidedAudio(file) }
            return (samples,generation)
        }, worker:{ input in
            (try await Self.embedding(input.0,guided:true),input.1)
        }, ready:{ [self] result in
            prepared=(result.0.embedding,result.0.seconds,result.1);sampleReady=true
        }, failed:{ [self] error in
            if case SavedVoicesError.invalidPrint = error { message=UXText.text("voices.enroll.tooShort") }
            else { message=UXText.text("savedVoices.changeFailed") }
        }, cleanup:{ self.busy=false;self.removeRecording() })
    }

    func saveEnrollment() {
        guard let prepared, SavedVoicesStore.validName(enrollmentName), !busy, !readOnly else { return }
        busy=true; message=nil
        let name=enrollmentName, existing=selectedExistingID
        savingEnrollment=true
        enrollmentOperation.start(cleanup:{ self.busy=false; self.savingEnrollment=false }) { [self] in
            do {
                try Task.checkCancellation()
                _=try await store.enroll(name:name,embedding:prepared.embedding,seconds:prepared.seconds,generation:prepared.generation,into:existing)
                snapshot=try await store.snapshot(); self.prepared=nil; sampleReady=false; enrollmentPresented=false
            } catch { message=UXText.text("savedVoices.changeFailed") }
        }
    }
    /// AVAudioRecorder's WAV has Apple's JUNK/alignment chunks; the capture-owned
    /// checkpoint WAV decoder intentionally accepts only Zirmeto's own layout.
    nonisolated static func readGuidedAudio(_ url:URL) throws -> [Float] {
        let file=try AVAudioFile(forReading:url,commonFormat:.pcmFormatFloat32,interleaved:false)
        let format=file.processingFormat
        guard format.sampleRate == 16000, format.channelCount == 1, file.length <= 720000,
              let buffer=AVAudioPCMBuffer(pcmFormat:format,frameCapacity:8192) else { throw SavedVoicesError.invalidPrint }
        var samples:[Float]=[]
        while file.framePosition < file.length {
            try Task.checkCancellation();try file.read(into:buffer)
            guard buffer.frameLength > 0, let data=buffer.floatChannelData else { throw SavedVoicesError.invalidPrint }
            samples.append(contentsOf:UnsafeBufferPointer(start:data[0],count:Int(buffer.frameLength)))
        }
        guard samples.count >= 64000, samples.count <= 720000, samples.allSatisfy(\.isFinite) else { throw SavedVoicesError.invalidPrint }
        return samples
    }
    struct TranscriptEnrollment: Sendable {
        let embedding:[Float]
        let seconds:Double
        let generation:Int64
        let clip:VoiceClip
    }
    func prepare(_ meeting:LibraryMeeting,speaker:String) async throws -> TranscriptEnrollment? {
        guard modelReady, !readOnly else { return nil }
        let generation=try await store.snapshot().generation
        guard let selection=try await VoiceEnrollmentWork.run({
            try VoiceEnrollmentAudio.prepare(meeting,speaker:speaker)
        }) else { return nil }
        try Task.checkCancellation()
        let result=try await Self.embedding(selection.samples)
        try Task.checkCancellation()
        return .init(embedding:result.embedding,seconds:result.seconds,generation:generation,clip:selection.clip)
    }
    @discardableResult func enroll(_ prepared:TranscriptEnrollment,name:String,into id:String?) async throws -> SavedVoicesStore.ContributionBackup? {
        let result=try await store.enrollReturningBackup(name:name,embedding:prepared.embedding,seconds:prepared.seconds,generation:prepared.generation,into:id,clip:prepared.clip)
        snapshot=try await store.snapshot()
        return result.backup
    }
    struct EmbeddingResult: Decodable, Sendable { let embedding:[Float]; let seconds:Double }
    static func embedding(_ samples:[Float],guided:Bool=false) async throws -> EmbeddingResult {
        guard samples.count >= 64000, samples.count <= 720000 else { throw SavedVoicesError.invalidPrint }
        let data=samples.withUnsafeBytes { Data($0) }
        let worker=Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/zirmeto-parakeet-worker")
        let result=try await WhistleSubprocess.run(executable:worker,arguments:[guided ? "--voice-guided":"--voice","--model",modelDirectory.path],
            environment:WhistleEnvironment.worker(),input:data,timeout:60)
        guard result.status == 0, result.inputError == nil else {
            let code=(try? JSONSerialization.jsonObject(with:result.stdout) as? [String:Any])?["code"] as? String
            if code == "voice-too-short" { throw SavedVoicesError.invalidPrint }
            throw SavedVoicesError.unavailable
        }
        return try JSONDecoder().decode(EmbeddingResult.self,from:result.stdout)
    }
    func leaseForJob() async -> SavedVoiceModelLease? {
        if !loaded { await refresh() }
        guard modelReady else { return nil }
        let model = Self.modelDirectory, jobs = SpeechModelController.jobsDirectory
        return await Task.detached(priority: .userInitiated) {
            try? FileManager.default.createDirectory(at: jobs, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            return try? SavedVoiceModelLease(model: model, temporaryRoot: jobs)
        }.value
    }
}

/// Manages installation, verification, removal, and hard-link leasing of the
/// Nemotron-3-Diarization (`models.tellSpeakersApart.name`) Tier 2 speaker separation model.
@MainActor @Observable final class DiarizationModelController {
    static let shared = DiarizationModelController()
    private(set) var loaded = false
    private(set) var busy = false
    private(set) var modelReady = false
    private(set) var downloadBytes: Int64 = 0
    private(set) var installedBytes: Int64 = 0
    private(set) var downloading = false
    private(set) var progress: Double = 0
    private(set) var message: String?
    private var modelRemovalConfirmation = ModelRemovalConfirmation()
    @ObservationIgnored private var modelGeneration = UUID()
    @ObservationIgnored private var client: ModelDownloadClient?
    @ObservationIgnored private var downloadTask: Task<Void, Never>?

    var confirmingModelRemoval: Bool {
        get { modelRemovalConfirmation.pending }
        set { if !newValue { modelRemovalConfirmation.cancel() } }
    }
    var canRemoveModel: Bool { modelReady && !busy && !downloading }

    static var modelDirectory: URL {
        SpeechModelController.appData.appendingPathComponent(
            "models/" + ModelPin.nemotronDiarization.id + "/" + ModelPin.nemotronDiarization.sourceSHA256
        )
    }

    func refresh() async {
        let manifest = Bundle.main.url(forResource: "voice-model-manifest", withExtension: "json", subdirectory: "UX")
        if let plan = await Task.detached(priority: .utility, operation: {
            manifest.flatMap { url in
                (try? Data(contentsOf: url)).flatMap { try? ModelManifest.plan($0, pin: .nemotronDiarization) }
            }
        }).value {
            downloadBytes = Int64(plan.compressedBytes)
            installedBytes = Int64(plan.rawBytes)
        }
        let file = Self.modelDirectory.appendingPathComponent(NemotronDiarizationPin.fileName)
        defer { loaded = true }
        modelReady = await Task.detached(priority: .utility) {
            guard let values = try? file.resourceValues(forKeys: [.fileSizeKey, .isSymbolicLinkKey]),
                  values.fileSize == Int(NemotronDiarizationPin.fileBytes),
                  values.isSymbolicLink != true,
                  let data = try? Data(contentsOf: file, options: .mappedIfSafe) else { return false }
            return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() == NemotronDiarizationPin.fileSHA256
        }.value
        if !modelReady { modelRemovalConfirmation.cancel() }
    }

    func download() {
        guard !downloading else { return }
        modelRemovalConfirmation.cancel()
        modelGeneration = UUID()
        message = nil
        downloading = true
        progress = 0
        let client = ModelDownloadClient { value in
            Task { @MainActor in Self.shared.progress = value }
        }
        self.client = client
        downloadTask = Task {
            do {
                _ = try await client.install(appData: SpeechModelController.appData, target: .nemotronDiarization)
            } catch is CancellationError {}
            catch {
                message = UXText.mac(
                    "models.downloadFailed",
                    ["model": UXText.text("models.tellSpeakersApart.name")]
                )
            }
            downloading = false
            self.client = nil
            downloadTask = nil
            await refresh()
            await SpeechModelController.shared.refreshSetupPlanOnly()
        }
    }

    func cancelDownload() {
        downloadTask?.cancel()
        client?.cancel()
    }

    func requestModelRemoval() {
        _ = modelRemovalConfirmation.request(removable: modelReady, idle: !busy && !downloading, generation: modelGeneration)
    }

    func cancelModelRemoval() {
        modelRemovalConfirmation.cancel()
    }

    func confirmModelRemoval() {
        guard modelRemovalConfirmation.confirm(removable: modelReady, idle: !busy && !downloading, generation: modelGeneration) else { return }
        removeModel()
    }

    func removeModel() {
        guard modelReady, !busy, !downloading else { return }
        modelRemovalConfirmation.cancel()
        modelGeneration = UUID()
        busy = true
        Task {
            do {
                try await ModelDownloader(appData: SpeechModelController.appData, userAgent: ModelUserAgent.app()).remove(.nemotronDiarization)
                modelReady = false
                await SpeechModelController.shared.refreshSetupPlanOnly()
            } catch {
                message = UXText.mac(
                    "models.downloadFailed",
                    ["model": UXText.text("models.tellSpeakersApart.name")]
                )
            }
            busy = false
        }
    }

    func leaseForJob() async -> NemotronDiarizationModelLease? {
        if !loaded { await refresh() }
        guard modelReady else { return nil }
        let model = Self.modelDirectory, jobs = SpeechModelController.jobsDirectory
        return await Task.detached(priority: .userInitiated) {
            try? FileManager.default.createDirectory(at: jobs, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            return try? NemotronDiarizationModelLease(model: model, temporaryRoot: jobs)
        }.value
    }
}

#if DEBUG
@MainActor enum SavedVoicesSelfTest {
    static func run() async {
        guard SettingsFixture.id != nil, ProcessInfo.processInfo.environment["ZIRMETO_LOCAL_WORKFLOW_TESTS"] == "1" else { exit(78) }
        let root=SpeechModelController.appData
        do {
            try FileManager.default.createDirectory(at:SavedVoicesController.modelDirectory,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
            defer { try? FileManager.default.removeItem(at:root) }
            let model=SavedVoicesController.modelDirectory.appendingPathComponent("3dspeaker_speech_campplus_sv_en_voxceleb_16k.onnx")
            try await Task.detached(priority:.utility) {
                var bytes=Data()
                while bytes.count < 29_596_978 {
                    let part=try FileHandle.standardInput.read(upToCount:min(1 << 20,29_596_978-bytes.count)) ?? Data()
                    guard !part.isEmpty else { throw SavedVoicesError.invalidPrint }
                    bytes.append(part)
                }
                try bytes.write(to:model,options:.atomic)
            }.value
            let samples=(0..<80000).map { Float(sin(Double($0)*0.12)*0.1) }
            let appleWAV=root.appendingPathComponent("apple-recorder-layout.wav")
            do {
                let writer=try AVAudioFile(forWriting:appleWAV,settings:[AVFormatIDKey:kAudioFormatLinearPCM,AVSampleRateKey:16000,
                    AVNumberOfChannelsKey:1,AVLinearPCMBitDepthKey:16,AVLinearPCMIsFloatKey:false,AVLinearPCMIsBigEndianKey:false])
                let buffer=AVAudioPCMBuffer(pcmFormat:writer.processingFormat,frameCapacity:80000)!
                buffer.frameLength=80000
                samples.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from:$0.baseAddress!,count:samples.count) }
                try writer.write(from:buffer)
            }
            let appleSamples=try SavedVoicesController.readGuidedAudio(appleWAV)
            guard appleSamples.count == samples.count,
                  zip(appleSamples,samples).allSatisfy({abs($0-$1) <= 1.0/32768}) else { throw SavedVoicesError.invalidPrint }
            let result=try await SavedVoicesController.embedding(appleSamples)
            guard let normalized=Voiceprint.normalized(result.embedding), result.seconds == 5 else { throw SavedVoicesError.invalidPrint }
            let store=SavedVoicesStore(directory:root.appendingPathComponent("voices"))
            let generation=try await store.snapshot().generation
            let id=try await store.enroll(name:"Fixture voice",embedding:normalized,seconds:5,generation:generation)
            guard try await store.snapshot().voices.count == 1 else { throw SavedVoicesError.invalidPrint }
            try await store.forget(id)
            var silenceRejected=false
            do { _=try await SavedVoicesController.embedding([Float](repeating:0,count:80000),guided:true) }
            catch { silenceRejected=true }
            guard silenceRejected else { throw SavedVoicesError.invalidPrint }
            var report:[String:Any] = ["appleRecorderWAVDecoded":true,"dimension":normalized.count,"selectedSeconds":result.seconds,"guidedSilenceRejected":silenceRejected,
                "signedWorkerInference":true,"privateEnrollmentAndForget":true,"audioDevicesOpened":false]
            var pcm=Data()
            while let part=try FileHandle.standardInput.read(upToCount:65536), !part.isEmpty {
                guard pcm.count+part.count <= 1_303_680 else { throw SavedVoicesError.invalidPrint }
                pcm.append(part)
            }
            if !pcm.isEmpty { report["golden"]=try await golden(pcm) }
            FileHandle.standardOutput.write(try JSONSerialization.data(withJSONObject:report,options:.sortedKeys)+Data([10]))
            exit(0)
        } catch {
            FileHandle.standardError.write(Data("Saved voices proof failed: \(error)\n".utf8)); exit(1)
        }
    }
    private static func golden(_ data:Data) async throws -> [String:Any] {
        guard data.count == 651840*2,
              SHA256.hash(data:data).map({String(format:"%02x",$0)}).joined() == "2726c250b0998b9a28c3cf442e34025e41fe2d568fdcbdbdfce2df6a9cff500e",
              let url=Bundle.main.url(forResource:"golden",withExtension:"json",subdirectory:"Fixtures/voices"),
              let spec=try JSONSerialization.jsonObject(with:Data(contentsOf:url)) as? [String:Any] else { throw SavedVoicesError.invalidPrint }
        let samples=data.withUnsafeBytes { bytes in stride(from:0,to:data.count,by:2).map { Float(Int16(littleEndian:bytes.loadUnaligned(fromByteOffset:$0,as:Int16.self)))/32768 } }
        var prints:[String:[Float]]=[:]
        for item in spec["prints"] as! [[String:Any]] {
            var selected:[Float]=[]
            for pair in item["windows"] as! [[Int]] { selected.append(contentsOf:samples[pair[0]..<pair[1]]) }
            let hash=selected.withUnsafeBytes { SHA256.hash(data:Data($0)).map {String(format:"%02x",$0)}.joined() }
            guard hash == item["inputSHA256"] as? String else { throw SavedVoicesError.invalidPrint }
            let result=try await SavedVoicesController.embedding(selected)
            guard let normalized=Voiceprint.normalized(result.embedding) else { throw SavedVoicesError.invalidPrint }
            prints[item["id"] as! String]=normalized
        }
        var comparisons:[[String:Any]]=[]
        for pair in spec["comparisons"] as! [[String:Any]] {
            let a=pair["a"] as! String,b=pair["b"] as! String
            guard let score=VoiceMatcher.cosine(prints[a]!,prints[b]!), abs(Double(score)-(pair["cosine"] as! Double)) <= 0.02 else { throw SavedVoicesError.invalidPrint }
            comparisons.append(["a":a,"b":b,"cosine":Double(score)])
        }
        // The full and second-window matches are verified by the production matcher.
        var matchReport:[String:Any]=[:]
        for scenario in spec["matches"] as! [[String:Any]] {
            let root=FileManager.default.temporaryDirectory.appendingPathComponent("golden-voices-"+UUID().uuidString)
            defer {try? FileManager.default.removeItem(at:root)}
            let store=SavedVoicesStore(directory:root), g=try await store.snapshot().generation
            var aliases:[String:String]=[:]
            for (id,printID) in scenario["voices"] as! [String:String] {
                let actualID=try await store.enroll(name:id,embedding:prints[printID]!,seconds:5,generation:g)
                aliases[actualID]=id
            }
            let speakers=(scenario["speakers"] as! [String:String]).sorted { $0.key < $1.key }.map { VoiceMatcher.Print(speaker:$0.key,embedding:prints[$0.value]!) }
            var actual:[String:[String:String]]=[:]
            for match in VoiceMatcher.assign(speakers,voices:try await store.snapshot().voices) {
                actual[match.speaker]=["voiceId":aliases[match.voiceID]!,"state":match.automatic ? "auto":"suggested"]
            }
            guard actual == scenario["expected"] as! [String:[String:String]] else { throw SavedVoicesError.invalidPrint }
            matchReport[scenario["id"] as! String]=actual
        }
        return ["dimension":512,"prints":prints.count,"comparisons":comparisons,"matches":matchReport]
    }

}
#endif

private final class VoiceRecorderDelegate:NSObject,AVAudioRecorderDelegate {
    func audioRecorderDidFinishRecording(_ recorder:AVAudioRecorder,successfully flag:Bool) {
        Task { @MainActor in SavedVoicesController.shared.finishRecording() }
    }
}
