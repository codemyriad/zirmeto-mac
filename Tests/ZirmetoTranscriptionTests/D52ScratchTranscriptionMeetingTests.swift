// SPDX-License-Identifier: GPL-3.0-or-later
import XCTest
import Foundation
import ZirmetoLibrary
import ZirmetoRecording
import ZirmetoWhistle
@testable import ZirmetoTranscription

/// D52 M15: temporary disk does not grow with the number of spans. Planning and
/// recognition each keep one track's 16 kHz scratch at a time.
final class D52ScratchTranscriptionMeetingTests: XCTestCase {
    private static func scratchNames() throws -> Set<String> {
        let prefix = "ZirmetoSpeech-\(getpid())-"
        let files = try FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path)
        return Set(files.filter { $0.hasPrefix(prefix) })
    }

    private final class PlanningProbe: SpeechProbabilityProvider {
        var scratch: Set<String>?
        func reset() {}
        func probability(_ frame: [Float]) throws -> Float {
            if scratch == nil { scratch = try D52ScratchTranscriptionMeetingTests.scratchNames() }
            return 0.99
        }
    }

    private final class SpeakerProbe: LiveDiarizerBackend, @unchecked Sendable {
        let modelIdentity = "scratch-test"
        private let lock = NSLock()
        private var captured: (names: Set<String>, samples: Int)?
        var observation: (names: Set<String>, samples: Int)? { lock.withLock { captured } }
        func diarize(samples: [Float]) throws -> [LiveDiarizationSpan] {
            let names = try D52ScratchTranscriptionMeetingTests.scratchNames()
            lock.withLock { captured = (names, samples.count) }
            return [.init(startSample: 0, endSample: samples.count, speakerCluster: 0)]
        }
    }

    private func checkSingleSource(offsetMs: Int, fail: Bool = false) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try RecordingSession(parent: root, title: "Test", source: "macos")
        try session.addTrack(id: "sys", label: "System", kind: "system", sampleRate: 16_000, channels: 1)
        let count = 8 * 16_000
        let tone = (0..<count).map { Int16(8_000 * sin(Double($0) * (2 * .pi * 300 / 16_000))).littleEndian }
        try session.appendNative(id: "sys", pcm: tone.withUnsafeBytes { Data($0) }, offsetMs: Double(offsetMs))
        try session.finish()

        let original = try Self.scratchNames()
        let detector = PlanningProbe()
        let speakers = SpeakerProbe()
        var recognition: [Set<String>] = []
        func run() throws {
            try MeetingTranscriber.run(
                directory: session.directory, detector: detector, model: "whistle", initialETA: 0.15,
                diarization: .init(diarizer: speakers), recognize: { _ in
                    recognition.append(try Self.scratchNames().subtracting(original))
                    if fail { throw TranscriptionFailure.audioFormat }
                    return .init(text: "Hello", language: "en", words: [
                        .init(word: "Hello", start: 0.1, end: 0.6, probability: 1)
                    ])
                }
            )
        }
        if fail { XCTAssertThrowsError(try run()) } else { try run() }
        XCTAssertEqual(try Self.scratchNames(), original)
        let planning = try XCTUnwrap(detector.scratch).subtracting(original)
        XCTAssertEqual(planning.count, 1)
        XCTAssertFalse(recognition.isEmpty)
        for files in recognition {
            XCTAssertEqual(files.count, 1)
            XCTAssertEqual(files, planning)
        }
        if fail {
            XCTAssertNil(speakers.observation)
        } else {
            let result = try XCTUnwrap(speakers.observation)
            XCTAssertEqual(result.samples, count + 16 * offsetMs)
            XCTAssertEqual(result.names.subtracting(original) == planning, offsetMs == 0)
        }
    }

    func testOneSourceSharesDecodedAudioThroughSpeakerDetection() throws {
        try checkSingleSource(offsetMs: 0)
    }

    func testDelayedSourceStillGetsAnAlignedSpeakerMix() throws {
        try checkSingleSource(offsetMs: 500)
    }

    func testOneSourceReleasesItsAudioIfRecognitionThrows() throws {
        try checkSingleSource(offsetMs: 0, fail: true)
    }

    func testManySpansNeverHoldMoreThanOneScratch() throws {
        guard let assets = ProcessInfo.processInfo.environment["ZIRMETO_PIPELINE_ASSETS"] else { throw XCTSkip("Pinned offline VAD supplied by pipeline CI") }
        let detector = try SpeechDetector(assets:(try? VADAssets.forWorker(arguments:["--assets",assets])) ?? VADAssets.pinned(directory:URL(fileURLWithPath:assets)))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("D52Scratch-"+UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let session = try RecordingSession(parent:root,title:"Many spans",source:"chromium")
        // Real speech (the bundled JFK golden, 16 kHz mono) so the VAD plans segments on every track.
        let speech = try Data(contentsOf:XCTUnwrap(Bundle.module.url(forResource:"jfk",withExtension:"wav",subdirectory:"Goldens"))).dropFirst(44)
        let pcm = Data(speech.prefix(160000))
        var sources: [RecordingSource] = [.init(id:"mic",label:"Mic",kind:"microphone",sampleRate:16000,channels:1),
                                          .init(id:"system",label:"System",kind:"system",sampleRate:16000,channels:1)]
        sources += (0..<12).map { .init(id:"r\($0)",label:"Guest \($0)",kind:"remote",sampleRate:16000,channels:1,sourceTrackId:"guest-\($0)") }
        try session.transition(starting:sources)
        for (index, source) in sources.enumerated() {
            // Shift each span slightly so every span has distinct PCM and invokes `recognize`
            // (with pure segment caching, byte-identical tracks legitimately reuse cached output).
            let start = index * 64
            let spanPCM = Data(speech[speech.startIndex.advanced(by: start)..<speech.startIndex.advanced(by: start + pcm.count)])
            try session.appendNative(id: source.id, pcm: spanPCM, offsetMs: 0)
        }
        try session.finish()
        let before = try Self.scratchNames().count
        var peak = 0, calls = 0, observedCounts: [Int] = []
        try MeetingTranscriber.run(directory:session.directory,detector:detector,model:"whistle",initialETA:0.15,recognize:{ _ in
            calls += 1
            let active = try Self.scratchNames().count - before
            peak = max(peak, active)
            observedCounts.append(active)
            return .init(text:"",language:"en",words:[])
        })
        XCTAssertGreaterThanOrEqual(calls,sources.count,"every span was recognised")
        XCTAssertLessThanOrEqual(peak,sources.count,"retained scratch never exceeds the planned tracks")
        if let first = observedCounts.first, let last = observedCounts.last {
            XCTAssertLessThan(last, first, "retained track scratches are released progressively as tracks finish")
        }
        XCTAssertEqual(try Self.scratchNames().count,before,"every scratch is released")
    }
}
