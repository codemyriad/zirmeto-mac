// SPDX-License-Identifier: GPL-3.0-or-later
import XCTest
import Foundation
import ZirmetoKit
import ZirmetoLibrary
import ZirmetoRecording
import ZirmetoWhistle
@testable import ZirmetoTranscription

/// D-1220: Nextcloud Talk participant names from the browser extension (`labelSource: "dom"`)
/// name the transcript's speakers, with full contract parity to GNOME (#489).
final class ParticipantNamesTests: XCTestCase {
    private final class AlwaysSpeechDetector: SpeechProbabilityProvider {
        func reset() {}
        func probability(_ frame: [Float]) throws -> Float { 0.95 }
    }

    private func audiblePCM(seconds: Int = 2, sampleRate: Int = 16_000) -> Data {
        var bytes = [UInt8](repeating: 0, count: seconds * sampleRate * 2)
        for i in stride(from: 0, to: bytes.count, by: 2) {
            bytes[i] = 0x00
            bytes[i + 1] = 0x10 // +4096 Int16 LE, well above D56 silence threshold
        }
        return Data(bytes)
    }

    func testParticipantNameIsCleanedAndOnlyFromDOMLabels() {
        XCTAssertEqual(
            LibraryAudioTrack.participantName(label: " Ada\n\tLovelace\u{07} ", labelSource: "dom", kind: "remote"),
            "Ada Lovelace"
        )
        XCTAssertEqual(
            LibraryAudioTrack.participantName(label: "\u{202E}Ada", labelSource: "dom", kind: "remote"),
            "Ada"
        )
        XCTAssertEqual(
            LibraryAudioTrack.participantName(label: "Grace\u{200B}  Hopper", labelSource: "dom", kind: "remote"),
            "Grace Hopper"
        )
        XCTAssertEqual(
            LibraryAudioTrack.participantName(label: String(repeating: "é", count: 500), labelSource: "dom", kind: "remote"),
            String(repeating: "é", count: 200)
        )
        XCTAssertNil(LibraryAudioTrack.participantName(label: "Ada", labelSource: "browser", kind: "remote"))
        XCTAssertNil(LibraryAudioTrack.participantName(label: "Ada", labelSource: nil, kind: "remote"))
        XCTAssertNil(LibraryAudioTrack.participantName(label: " \u{200B} ", labelSource: "dom", kind: "remote"))
        XCTAssertNil(LibraryAudioTrack.participantName(label: nil, labelSource: "dom", kind: "remote"))
        for kind in ["microphone", "local", "system"] {
            XCTAssertNil(LibraryAudioTrack.participantName(label: "Ada", labelSource: "dom", kind: kind))
        }
    }

    func testTrackSpeakerUsesParticipantNameOnlyForOtherPeople() {
        let named = TranscriptSpeaker.fromTrack(id: "r", kind: "remote", participantName: "Ada")
        XCTAssertEqual(named.id, "track-r")
        XCTAssertEqual(named.name, "Ada")

        let unnamed = TranscriptSpeaker.fromTrack(id: "r", kind: "remote", participantName: nil)
        XCTAssertEqual(unnamed.id, "track-r")
        XCTAssertNil(unnamed.name)

        let mic = TranscriptSpeaker.fromTrack(id: "m", kind: "microphone", participantName: "Ada")
        XCTAssertEqual(mic.id, "me")
        XCTAssertEqual(mic.name, "Me")

        let local = TranscriptSpeaker.fromTrack(id: "l", kind: "local", participantName: "Ada")
        XCTAssertEqual(local.id, "me")
        XCTAssertEqual(local.name, "Me")

        let sys = TranscriptSpeaker.fromTrack(id: "s", kind: "system", participantName: "Ada")
        XCTAssertEqual(sys.id, "others")
        XCTAssertEqual(sys.name, "The others")

        let received = TranscriptSpeaker.fromTrack(id: "r", kind: "remote", received: true, participantName: "Ada")
        XCTAssertEqual(received.id, "track-original")
        XCTAssertNil(received.name)
    }

    func testDOMParticipantNamesFlowFromSessionThroughScannerToTranscriptSpeakers() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("D1220-Names-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }

        let session = try RecordingSession(parent: root, title: "Talk call", source: "chromium")
        let spans: [(id: String, source: String, label: String, labelSource: String?, offsetMs: Double)] = [
            ("span-a", "receiver-a", "Ada Lovelace", "dom", 0),
            ("span-b", "receiver-b", "remote: janus-audio", nil, 3000),
            ("span-c", "receiver-c", "remote: janus-audio", "browser", 6000),
            ("span-d", "receiver-d", "Grace\u{200B}  Hopper", "dom", 9000),
        ]
        let pcm = audiblePCM()
        for span in spans {
            let source = RecordingSource(
                id: span.id,
                label: span.label,
                kind: "remote",
                sampleRate: 16_000,
                channels: 1,
                sourceTrackId: span.source,
                labelSource: span.labelSource
            )
            try session.transition(starting: [source])
            try session.append(id: span.id, pcm: pcm, offsetMs: span.offsetMs)
        }
        try session.finish()

        let scanner = LibraryScanner(root: root)
        let scanned = try XCTUnwrap(scanner.scan().meetings.first)
        XCTAssertEqual(
            scanned.audioTracks.map(\.participantName),
            ["Ada Lovelace", nil, nil, "Grace Hopper"]
        )

        try MeetingTranscriber.run(
            directory: session.directory,
            detector: AlwaysSpeechDetector(),
            model: "whistle",
            initialETA: 0.15
        ) { samples in
            .init(
                text: "Hello",
                language: "en",
                words: [.init(word: "Hello", start: 0, end: Double(samples.count) / 16_000, probability: 1)]
            )
        }

        let transcribed = try XCTUnwrap(scanner.scan().meetings.first)
        XCTAssertEqual(transcribed.state.transcript, .done)
        let byID = Dictionary(uniqueKeysWithValues: transcribed.speakers.map { ($0.id, $0) })
        XCTAssertEqual(byID["track-receiver-a"]?.name, "Ada Lovelace")
        XCTAssertEqual(byID["track-receiver-a"]?.provenance, .source)
        XCTAssertEqual(byID["track-receiver-d"]?.name, "Grace Hopper")
        XCTAssertEqual(byID["track-receiver-d"]?.provenance, .source)
        XCTAssertNil(byID["track-receiver-b"]?.name)
        XCTAssertEqual(byID["track-receiver-b"]?.provenance, .unnamed)
        XCTAssertNil(byID["track-receiver-c"]?.name)
        XCTAssertEqual(byID["track-receiver-c"]?.provenance, .unnamed)
        XCTAssertTrue(transcribed.speakers.allSatisfy { !($0.name ?? "").contains("janus") })

        // Speakers UI: a call-named participant (`source` on track-*) must not show "Not named yet".
        let ada = try XCTUnwrap(byID["track-receiver-a"])
        let adaTurns = SpeakerTurn.grouping(transcribed.transcriptItems).filter { $0.speaker == ada.id }
        let adaRow = SpeakerRowPresentation(speaker: ada, turns: adaTurns, percent: 25, language: .en)
        XCTAssertNil(adaRow.provenance)
        XCTAssertFalse((adaRow.caption ?? "").contains("Not named yet"))

        let unnamedSpeaker = try XCTUnwrap(byID["track-receiver-b"])
        let unnamedTurns = SpeakerTurn.grouping(transcribed.transcriptItems).filter { $0.speaker == unnamedSpeaker.id }
        let unnamedRow = SpeakerRowPresentation(speaker: unnamedSpeaker, turns: unnamedTurns, percent: 25, language: .en)
        XCTAssertEqual(unnamedRow.provenance, "Not named yet")
    }

    func testLaterSpanOfOneSourceCanCarryItsParticipantName() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("D1220-Spans-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }

        let session = try RecordingSession(parent: root, title: "Multi-span", source: "chromium")
        let pcm = audiblePCM()
        try session.transition(starting: [
            RecordingSource(id: "span-1", label: "remote: x", kind: "remote", sampleRate: 16_000, channels: 1, sourceTrackId: "receiver-a", labelSource: "browser")
        ])
        try session.append(id: "span-1", pcm: pcm, offsetMs: 0)
        try session.transition(starting: [
            RecordingSource(id: "span-2", label: "Ada", kind: "remote", sampleRate: 16_000, channels: 1, sourceTrackId: "receiver-a", labelSource: "dom")
        ], ending: ["span-1"])
        try session.append(id: "span-2", pcm: pcm, offsetMs: 3000)
        try session.finish()

        let scanner = LibraryScanner(root: root)
        let scanned = try XCTUnwrap(scanner.scan().meetings.first)
        let assigned = TranscriptSpeaker.assign(scanned.audioTracks, received: false)
        XCTAssertEqual(Set(assigned.map(\.speaker.id)), ["track-receiver-a"])
        XCTAssertEqual(assigned.map(\.speaker.name), ["Ada", "Ada"])

        try MeetingTranscriber.run(
            directory: session.directory,
            detector: AlwaysSpeechDetector(),
            model: "whistle",
            initialETA: 0.15
        ) { samples in
            .init(
                text: "Hi",
                language: "en",
                words: [.init(word: "Hi", start: 0, end: Double(samples.count) / 16_000, probability: 1)]
            )
        }

        let transcribed = try XCTUnwrap(scanner.scan().meetings.first)
        XCTAssertEqual(transcribed.speakers.count, 1)
        XCTAssertEqual(transcribed.speakers[0].id, "track-receiver-a")
        XCTAssertEqual(transcribed.speakers[0].name, "Ada")
        XCTAssertEqual(transcribed.speakers[0].provenance, .source)
    }

    func testTranscribeAgainFillsUnnamedSpeakersButKeepsChoices() {
        let existing: [[String: Any]] = [
            ["id": "track-a", "name": NSNull(), "provenance": "unnamed", "colourIndex": 0],
            ["id": "track-b", "name": NSNull(), "provenance": "unnamed", "colourIndex": 1, "nameCleared": true],
            ["id": "track-c", "name": "Edited", "provenance": "user", "colourIndex": 2],
            ["id": "track-d", "name": "Voice", "provenance": "recognised", "colourIndex": 3],
            ["id": "track-e", "name": "Old", "provenance": "source", "colourIndex": 4],
            ["id": "me", "name": NSNull(), "provenance": "unnamed", "colourIndex": 5],
            ["id": "others", "name": NSNull(), "provenance": "unnamed", "colourIndex": 6],
        ]
        let planned: [TranscriptSpeaker] = [
            .init(id: "track-a", name: "Call a"),
            .init(id: "track-b", name: "Call b"),
            .init(id: "track-c", name: "Call c"),
            .init(id: "track-d", name: "Call d"),
            .init(id: "track-e", name: "Call e"),
            .init(id: "me", name: "Me"),
            .init(id: "others", name: "The others"),
        ]
        let words: [LibraryTranscriptItem] = planned.enumerated().map { idx, speaker in
            .init(speaker: speaker.id, startMs: Int64(idx * 1000), endMs: Int64(idx * 1000 + 500), text: "Hi")
        }

        let updated = MeetingTranscriber.updatedSpeakerMetadata(
            existing: existing,
            tracks: planned,
            ordered: words,
            status: "done",
            uiLanguage: .en
        )
        let byID = Dictionary(uniqueKeysWithValues: updated.compactMap { entry in
            (entry["id"] as? String).map { ($0, entry) }
        })

        XCTAssertEqual(byID["track-a"]?["name"] as? String, "Call a")
        XCTAssertEqual(byID["track-a"]?["provenance"] as? String, "source")
        XCTAssertEqual(byID["track-a"]?["label"] as? String, "Call a")

        XCTAssertNil(byID["track-b"]?["name"] as? String)
        XCTAssertEqual(byID["track-b"]?["provenance"] as? String, "unnamed")

        XCTAssertEqual(byID["track-c"]?["name"] as? String, "Edited")
        XCTAssertEqual(byID["track-c"]?["provenance"] as? String, "user")

        XCTAssertEqual(byID["track-d"]?["name"] as? String, "Voice")
        XCTAssertEqual(byID["track-d"]?["provenance"] as? String, "recognised")

        XCTAssertEqual(byID["track-e"]?["name"] as? String, "Call e")
        XCTAssertEqual(byID["track-e"]?["provenance"] as? String, "source")

        XCTAssertNil(byID["me"]?["name"] as? String)
        XCTAssertEqual(byID["me"]?["provenance"] as? String, "unnamed")

        XCTAssertNil(byID["others"]?["name"] as? String)
        XCTAssertEqual(byID["others"]?["provenance"] as? String, "unnamed")
    }

    func testSavedVoiceMayRecogniseGuardProtectsCallNamedParticipants() {
        XCTAssertFalse(VoiceMatcher.mayRecognise(id: "track-a", provenance: .source))
        XCTAssertFalse(VoiceMatcher.mayRecognise(id: "track-a", provenance: .user))
        XCTAssertFalse(VoiceMatcher.mayRecognise(id: "track-a", provenance: .unnamed, nameCleared: true))
        XCTAssertFalse(VoiceMatcher.mayRecognise(id: "track-a", provenance: .unnamed, background: true))
        XCTAssertTrue(VoiceMatcher.mayRecognise(id: "track-a", provenance: .unnamed))
        XCTAssertTrue(VoiceMatcher.mayRecognise(id: "track-a", provenance: nil))
        // Me and The others keep their existing behaviour.
        XCTAssertTrue(VoiceMatcher.mayRecognise(id: "others", provenance: .source))
        XCTAssertTrue(VoiceMatcher.mayRecognise(id: "me", provenance: .source))
        XCTAssertFalse(VoiceMatcher.mayRecognise(id: "others", provenance: .source, background: true))
    }
}
