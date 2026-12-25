// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Darwin
import ZirmetoWhistle
import ZirmetoTranscription
import ZirmetoLibrary
import ZirmetoCohere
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
    let cohereProfile: String?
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
final class CohereVADBox: @unchecked Sendable {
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
    #if DEBUG
    if Array(CommandLine.arguments.dropFirst()) == ["--fixture-wait-for-cancellation"] {
        // The app's private queue fixtures need a real owned child that cannot
        // complete because a host-time sleep elapsed. Keep the owner watchdog
        // running, but load no model and open no audio device.
        DispatchSemaphore(value: 0).wait()
        exit(0)
    }
    if Array(CommandLine.arguments.dropFirst()) == ["--fixture-transcribe"] {
        // DEBUG-only UI test fixture for retry/quit-resume flows when no downloaded
        // Cohere weights are installed in the sandboxed test environment.
        final class FixtureVAD: SpeechProbabilityProvider {
            func reset() {}
            func probability(_ frame: [Float]) throws -> Float { 0.99 }
        }
        let lines = WhistleLineReader(fd: STDIN_FILENO)
        while let line = try lines.next() {
            let request = try JSONDecoder().decode(Request.self, from: line)
            requestID = request.id
            guard let meeting = request.meeting else { throw TranscriptionFailure.invalidMeeting }
            let language = ZirmetoLanguage(rawValue: request.uiLanguage ?? "") ?? .system
            try MeetingTranscriber.run(
                directory: URL(fileURLWithPath: meeting),
                detector: FixtureVAD(),
                model: "cohere-nano",
                initialETA: 0.15,
                initialLanguage: "en",
                me: request.me ?? request.you ?? "Me",
                others: request.others ?? "The others",
                uiLanguage: language,
                recognize: { pcm in
                    let dur = max(0.5, Double(pcm.count) / 16000.0)
                    return WhistleTranscript(
                        text: "Fixture transcript",
                        language: "en",
                        words: [
                            .init(word: "Fixture", start: 0.1, end: min(0.5, dur * 0.4), probability: 0.99),
                            .init(word: "transcript", start: min(0.55, dur * 0.5), end: min(1.0, dur - 0.05), probability: 0.99),
                        ]
                    )
                }
            )
            try emit(Response(id: request.id, error: nil, code: nil))
            break
        }
        exit(0)
    }
    #endif
    SegmentedAudio.removeAbandonedScratch()
    var arguments = Array(CommandLine.arguments.dropFirst())
    var standaloneVAD: URL?
    if arguments.count == 6, arguments[4] == "--vad" {
        standaloneVAD = URL(fileURLWithPath: arguments[5])
        arguments.removeLast(2)
    }
    let assets = try CohereAssets.forWorker(arguments: arguments)
    let vad: VADAssets
    if let bundle = assets.signedBundle {
        guard standaloneVAD == nil else { throw CohereFailure.invalidRuntime }
        vad = try VADAssets.bundled(bundle)
    } else {
        guard let standaloneVAD else { throw CohereFailure.invalidRuntime }
        vad = try VADAssets.pinned(directory: standaloneVAD)
    }
    let engine = try CohereEngine(assets: assets)
    let vadBox = CohereVADBox(vad)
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
                    voicesDirectoryPath: request.voicesDirectory
                )
                let diarizationCoordinator = loadedDiarization?.makeCoordinator(uiLanguage: uiLanguage)
                try follower.start(
                    directory: URL(fileURLWithPath: meeting),
                    modelIdentity: engine.cacheModelIdentity,
                    youLabel: youLabel,
                    othersLabel: othersLabel,
                    diarizationCoordinator: diarizationCoordinator,
                    makeDetector: { try SpeechDetector(assets: vadBox.assets) },
                    recognize: { try engine.transcribe(samples: $0) },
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
                    voicesDirectoryPath: request.voicesDirectory
                )
                let profile = CohereFinalProfile.resolve(request.cohereProfile)
                let emitProgress = request.progressEvents == true
                try MeetingTranscriber.run(
                    directory: meetingURL,
                    detector: detector,
                    model: CoherePin.transcriptModel,
                    modelIdentity: engine.cacheModelIdentity,
                    initialETA: request.initialETA ?? TranscriptionSpeedStore.defaultInitialETA(for: CoherePin.transcriptModel, hasDiarization: activeDiarization != nil),
                    initialLanguage: "und",
                    me: request.me ?? "Me",
                    others: request.others ?? "The others",
                    uiLanguage: request.uiLanguage.flatMap(ZirmetoLanguage.init(rawValue:)) ?? .system,
                    precomputedPrefixes: prefixes,
                    diarization: activeDiarization?.makeFinalContext(liveSnapshots: liveSnapshots),
                    cohereProfile: profile,
                    onProgress: { progress in
                        guard emitProgress else { return }
                        try? stdoutEmitter.writeLine(TranscriptionProgressEvent(progress: progress))
                    },
                    recognize: { try engine.transcribe(samples: $0) }
                )
                loadedDiarization = nil
                response = Response(id: request.id, error: nil, code: nil)
            } else {
                throw TranscriptionFailure.invalidMeeting
            }
        } catch {
            let code: String
            if case CohereFailure.invalidModel = error { code = "invalid-model" }
            else { code = "transcribe-failed" }
            response = Response(id: requestID, error: String(describing: error), code: code)
        }
        try emit(response)
        if shouldExit { break }
    }
} catch {
    let code: String
    if case CohereFailure.invalidModel = error { code = "invalid-model" }
    else { code = "transcribe-failed" }
    try? emit(Response(id: requestID, error: String(describing: error), code: code))
    exit(78)
}
