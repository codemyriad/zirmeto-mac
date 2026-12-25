// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Darwin
import ZirmetoWhistle
import ZirmetoTranscription
import ZirmetoLibrary
import ZirmetoParakeet

struct Request: Decodable {
    let id: String
    let action: String?
    let meeting: String?
    let me: String?
    let you: String?
    let others: String?
    let uiLanguage: String?
    let initialETA: Double?
    let sheddingLevel: Int?
    let diarizationModel: String?
    let voiceModel: String?
    let voicesDirectory: String?
    let progressEvents: Bool?
}
struct Response: Encodable {
    let id: String?
    let error: String?
    let code: String?
}
final class StdoutEmitter: @unchecked Sendable {
    private let lock = NSLock()
    func writeLine<T: Encodable>(_ value: T) throws {
        let payload = try JSONEncoder().encode(value) + Data([10])
        lock.lock()
        defer { lock.unlock() }
        try WhistleIO.write(payload, to: STDOUT_FILENO)
    }
}
let stdoutEmitter = StdoutEmitter()
func emit(_ response: Response) throws {
    try stdoutEmitter.writeLine(response)
}
final class ParakeetEngineBox: @unchecked Sendable {
    let engine: ParakeetEngine
    init(_ engine: ParakeetEngine) { self.engine = engine }
}
final class ParakeetVADBox: @unchecked Sendable {
    let assets: VADAssets
    init(_ assets: VADAssets) { self.assets = assets }
}
var requestID: String?
do {
    try WhistleEnvironment.validateLive()
    #if DEBUG
    if try SpeechNetworkProbe.run(arguments: Array(CommandLine.arguments.dropFirst())) { exit(0) }
    #endif
    let owner = getppid()
    guard owner > 1 else { exit(0) }
    let watchdog = DispatchSource.makeTimerSource(queue: .global())
    watchdog.schedule(deadline: .now() + .milliseconds(200), repeating: .milliseconds(200))
    #if DEBUG
    // Private inherited-FD acknowledgement for event-driven owner-lifetime tests.
    // No stdout/protocol message or release-worker behavior changes.
    let ownerTickFD = Int32(ProcessInfo.processInfo.environment["ZIRMETO_TEST_OWNER_TICK_FD"] ?? "")
    #endif
    watchdog.setEventHandler { @Sendable in
        if getppid() != owner { exit(0) }
        #if DEBUG
        if let fd = ownerTickFD, fd >= 3 {
            var tick: UInt8 = 1
            _ = write(fd, &tick, 1)
        }
        #endif
    }
    watchdog.resume(); defer { watchdog.cancel() }
    SegmentedAudio.removeAbandonedScratch()
    var arguments = Array(CommandLine.arguments.dropFirst()), standaloneVAD: URL?
    if arguments.count == 6, arguments[4] == "--vad" {
        standaloneVAD = URL(fileURLWithPath: arguments[5]); arguments.removeLast(2)
    }
    if arguments.count == 3, ["--voice", "--voice-guided"].contains(arguments[0]), arguments[1] == "--model" {
        let assets = try ParakeetAssets.voiceWorker(model: URL(fileURLWithPath: arguments[2]))
        // Raw little-endian float32 PCM from the parent, bounded to 45 seconds.
        var data = Data()
        while let part = try FileHandle.standardInput.read(upToCount: 65536), !part.isEmpty {
            guard data.count + part.count <= 720000 * 4 else { throw ParakeetFailure.invalidAudio }
            data.append(part)
        }
        guard data.count % 4 == 0 else { throw ParakeetFailure.invalidAudio }
        var samples = data.withUnsafeBytes { bytes in stride(from: 0, to: data.count, by: 4).map { Float(bitPattern: UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: $0, as: UInt32.self))) } }
        if arguments[0] == "--voice-guided" {
            let detector = try SpeechDetector(assets: VADAssets.bundled(assets.signedBundle!))
            var gate = SpeechGate(), voiced = 0
            var segments = try gate.feed(samples) { frame in
                let probability = try detector.probability(frame)
                if probability >= 0.5 { voiced += 512 }
                return probability
            }
            segments += gate.flush()
            guard voiced >= 64000 else { throw ParakeetFailure.invalidAudio }
            var selected: [Float] = []
            for segment in segments {
                let a = segment.startSample + 3200, b = min(samples.count, segment.endSample - 3200)
                if b - a >= 24000 { selected.append(contentsOf: samples[a..<b]) }
            }
            samples = Array(selected.prefix(720000))
        }
        let embedding = try VoiceEmbeddingEngine.compute(assets: assets, samples: samples)
        struct VoiceResult: Encodable { let embedding: [Float]; let seconds: Double }
        try WhistleIO.write(JSONEncoder().encode(VoiceResult(embedding: embedding, seconds: Double(samples.count) / 16000)), to: STDOUT_FILENO)
        exit(0)
    }
    let assets = try ParakeetAssets.forWorker(arguments: arguments)
    let vad: VADAssets
    if let bundle = assets.signedBundle {
        guard standaloneVAD == nil else { throw ParakeetFailure.invalidRuntime }
        vad = try VADAssets.bundled(bundle)
    } else {
        guard let standaloneVAD else { throw ParakeetFailure.invalidRuntime }
        vad = try VADAssets.pinned(directory: standaloneVAD)
    }
    let engine = try ParakeetEngine(assets: assets)
    let engineBox = ParakeetEngineBox(engine)
    let vadBox = ParakeetVADBox(vad)
    let detector = try SpeechDetector(assets: vad)
    let follower = SessionFollowerController()
    var loadedDiarization: WorkerDiarizationSupport.Loaded?
    defer { follower.stop(savePrefixes: false) }
    let lines = WhistleLineReader(fd: STDIN_FILENO)
    while let line = try lines.next() {
        requestID = nil
        var shouldExit = false
        let response: Response
        do {
            let request = try JSONDecoder().decode(Request.self, from: line)
            requestID = request.id
            let action = request.action
            if action == "shutdown" {
                follower.stop(savePrefixes: false)
                response = Response(id: request.id, error: nil, code: nil)
                shouldExit = true
            } else if action == "stopFollow" {
                follower.stop(savePrefixes: true)
                response = Response(id: request.id, error: nil, code: nil)
            } else if action == "followPause" {
                follower.pause()
                response = Response(id: request.id, error: nil, code: nil)
            } else if action == "followResume" {
                follower.resume()
                response = Response(id: request.id, error: nil, code: nil)
            } else if action == "followLevel" {
                if let raw = request.sheddingLevel, let level = LiveSheddingLevel(rawValue: raw) {
                    follower.setSheddingLevel(level)
                }
                response = Response(id: request.id, error: nil, code: nil)
            } else if action == "follow" {
                guard let meeting = request.meeting else { throw TranscriptionFailure.invalidMeeting }
                let uiLanguage = request.uiLanguage.flatMap(ZirmetoLanguage.init(rawValue:)) ?? .system
                let youLabel = request.you ?? LibraryLocalization.shared.text("live.speaker.you", language: uiLanguage)
                let othersLabel = request.others ?? LibraryLocalization.shared.text("live.speaker.others", language: uiLanguage)
                loadedDiarization = WorkerDiarizationSupport.load(
                    diarizationModelPath: request.diarizationModel,
                    voiceModelPath: request.voiceModel,
                    voicesDirectoryPath: request.voicesDirectory,
                    existingAssets: assets
                )
                let diarizationCoordinator = loadedDiarization?.makeCoordinator(uiLanguage: uiLanguage)
                try follower.start(
                    directory: URL(fileURLWithPath: meeting),
                    modelIdentity: ParakeetPin.transcriptModel,
                    youLabel: youLabel,
                    othersLabel: othersLabel,
                    diarizationCoordinator: diarizationCoordinator,
                    makeDetector: { try SpeechDetector(assets: vadBox.assets) },
                    recognize: { try engineBox.engine.transcribe(samples: $0) },
                    onSegment: { segment in
                        try? stdoutEmitter.writeLine(LiveSegmentEvent(segment: segment))
                    },
                    onSpeakerUpdate: { speaker in
                        try? stdoutEmitter.writeLine(LiveSpeakerUpdateEvent(speaker: speaker))
                    },
                    onSegmentSpeakerReassignment: { assignments in
                        try? stdoutEmitter.writeLine(LiveSegmentSpeakerReassignmentEvent(assignments: assignments))
                    }
                )
                if let raw = request.sheddingLevel, let level = LiveSheddingLevel(rawValue: raw) {
                    follower.setSheddingLevel(level)
                }
                response = Response(id: request.id, error: nil, code: nil)
            } else if (action == nil || action == "transcribeMeeting"), let meeting = request.meeting {
                let meetingURL = URL(fileURLWithPath: meeting)
                let prefixes = follower.takePrefixes(for: meetingURL)
                let liveSnapshots = follower.takeDiarizationSnapshots(for: meetingURL)
                let activeDiarization = loadedDiarization ?? WorkerDiarizationSupport.load(
                    diarizationModelPath: request.diarizationModel,
                    voiceModelPath: request.voiceModel,
                    voicesDirectoryPath: request.voicesDirectory,
                    existingAssets: assets
                )
                let emitProgress = request.progressEvents == true
                try MeetingTranscriber.run(
                    directory: meetingURL,
                    detector: detector,
                    model: ParakeetPin.transcriptModel,
                    modelIdentity: ParakeetPin.transcriptModel,
                    initialETA: request.initialETA ?? TranscriptionSpeedStore.defaultInitialETA(for: ParakeetPin.transcriptModel, hasDiarization: activeDiarization != nil),
                    initialLanguage: "und",
                    me: request.me ?? "Me",
                    others: request.others ?? "The others",
                    uiLanguage: request.uiLanguage.flatMap(ZirmetoLanguage.init(rawValue:)) ?? .system,
                    precomputedPrefixes: prefixes,
                    diarization: activeDiarization?.makeFinalContext(liveSnapshots: liveSnapshots),
                    onProgress: { progress in
                        guard emitProgress else { return }
                        try? stdoutEmitter.writeLine(TranscriptionProgressEvent(progress: progress))
                    },
                    recognize: engine.transcribe
                )
                loadedDiarization = nil
                response = Response(id: request.id, error: nil, code: nil)
            } else {
                throw TranscriptionFailure.invalidMeeting
            }
        } catch {
            let code: String
            if case ParakeetFailure.invalidModel = error { code = "invalid-model" }
            else { code = "transcribe-failed" }
            response = Response(id: requestID, error: String(describing: error), code: code)
        }
        try emit(response)
        if shouldExit { break }
    }
} catch {
    let code: String
    if case ParakeetFailure.invalidModel = error { code = "invalid-model" }
    else if case ParakeetFailure.invalidAudio = error, ["--voice", "--voice-guided"].contains(CommandLine.arguments.dropFirst().first ?? "") { code = "voice-too-short" }
    else { code = "transcribe-failed" }
    try? emit(Response(id: requestID, error: String(describing: error), code: code)); exit(78)
}
