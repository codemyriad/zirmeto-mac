// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import CryptoKit
import Testing
import ZirmetoKit
@testable import ZirmetoLibrary

final class Fixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString.lowercased())
    let id = UUID(uuidString: "9037a57c-c501-44e6-8f1a-56f4c9317695")!
    var folder: URL { root.appendingPathComponent("Recording-" + id.uuidString.lowercased()) }
    let repository = URL(fileURLWithPath: #filePath).resolvingSymlinksInPath().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    init() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: repository.appendingPathComponent("browser-protocol/conformance/native-session"), to: folder)
    }
    deinit { try? FileManager.default.removeItem(at: root) }
    func editCapture(_ edit: (inout [String: Any]) -> Void) throws {
        let file = folder.appendingPathComponent("session.json")
        var json = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as! [String: Any]
        edit(&json); try JSONSerialization.data(withJSONObject: json).write(to: file, options: .atomic)
    }
    func metadata(in directory: URL? = nil, received: [String: Any]? = nil, edit: (inout [String: Any]) -> Void = { _ in }) throws {
        var json: [String: Any] = ["version": 1, "revision": 0, "id": id.uuidString, "title": "Renamed", "titleSource": "user", "notes": [], "speakers": [], "transcript": ["status": "none", "reference": NSNull()], "etaMinutes": NSNull(), "error": NSNull(), "quoteOverride": NSNull(), "received": received.map { $0 as Any } ?? NSNull()]
        edit(&json); try JSONSerialization.data(withJSONObject: json).write(to: (directory ?? folder).appendingPathComponent("meeting.json"), options: .atomic)
    }
    func received(plain: Bool = false) throws -> URL {
        try FileManager.default.removeItem(at: folder)
        let received = root.appendingPathComponent("Received-" + id.uuidString.lowercased())
        try FileManager.default.createDirectory(at: received, withIntermediateDirectories: true)
        let source = repository.appendingPathComponent("Tests/ZirmetoKitTests/Conformance/opus/\(plain ? "002-plain-audio" : "001-minimal-v1").opus")
        try FileManager.default.copyItem(at: source, to: received.appendingPathComponent("original.opus"))
        return received
    }
}

@Suite struct LibraryScannerTests {
    @Test func captureSourceSurvivesScanningWithoutChangingCaptureValidity() throws {
        let f = try Fixture()
        try f.editCapture { $0["source"] = "chromium" }
        let browser = try #require(LibraryScanner(root: f.root).scan().meetings.first)
        #expect(browser.captureSource == "chromium" && browser.isBrowserCapture)
        try f.editCapture { $0["source"] = "gnome" }
        let native = try #require(LibraryScanner(root: f.root).scan().meetings.first)
        #expect(native.captureSource == "gnome" && !native.isBrowserCapture)
        // Source is presentation metadata: an unrecognised representation must
        // not discard otherwise-readable tracks or create an interruption.
        try f.editCapture { $0["source"] = 42 }
        let unknown = try #require(LibraryScanner(root: f.root).scan().meetings.first)
        #expect(unknown.captureSource == nil && !unknown.isBrowserCapture)
        #expect(unknown.audioFiles.count == browser.audioFiles.count)
        #expect(unknown.state.interruptedAtMs == nil)
    }
    @Test func absentLibraryIsEmptyAndScanNeverCreatesIt() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString.lowercased())
        #expect(try LibraryScanner(root: root).scan().meetings.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: root.path))
        #expect(LibraryScanner().root.path == LibraryLocation.standardRoot.path)
    }
    @Test func captureMetadataAndWaveBytesRemainUntouched() throws {
        let f = try Fixture()
        try f.metadata { $0["notes"] = [["atMs": 400, "text": "A note"]] }
        let manifest = try Data(contentsOf: f.folder.appendingPathComponent("session.json"))
        let sidecar = try Data(contentsOf: f.folder.appendingPathComponent("meeting.json"))
        let waveFiles = ["track-microphone.wav", "track-system.wav"]
        let waves = try waveFiles.map { try Data(contentsOf: f.folder.appendingPathComponent($0)) }
        let result = try #require(LibraryScanner(root: f.root).scan().meetings.first)
        #expect(result.title == "Renamed")
        #expect(result.durationMs == 1125)
        #expect(result.state.lifecycle == .saved && result.state.interruptedAtMs == nil)
        #expect(result.audioFiles.count == 2)
        #expect(result.notes.first?.text == "A note")
        #expect(try Data(contentsOf: f.folder.appendingPathComponent("session.json")) == manifest)
        #expect(try Data(contentsOf: f.folder.appendingPathComponent("meeting.json")) == sidecar)
        #expect(try waveFiles.map { try Data(contentsOf: f.folder.appendingPathComponent($0)) } == waves)
    }
    @Test func abandonedAndLiveAndSavingAreIndependentFromMetadataAndMtime() throws {
        let f = try Fixture(); try f.editCapture { $0["state"] = "recording" }
        let inactive = try #require(LibraryScanner(root: f.root).scan().meetings.first)
        #expect(inactive.state.lifecycle == .saved && inactive.state.interruptedAtMs == 1125)
        let active = LibraryScanner(root: f.root, activity: CaptureActivitySnapshot([f.id: .recording]))
        let now = try #require(inactive.start).addingTimeInterval(768)
        #expect(try active.scan(now: now).meetings.first?.state.badge?.text == "Recording 12:48")
        let saving = LibraryScanner(root: f.root, activity: CaptureActivitySnapshot([f.id: .saving]))
        #expect(try saving.scan().meetings.first?.state.badge?.text == "Saving…")
        try f.editCapture { $0["problemKind"] = "gap" }
        let gap = try #require(active.scan(now: now).meetings.first)
        #expect(gap.state.interruptedAtMs == 1125)
        #expect(gap.state.badge?.kind == "recording")
    }
    @Test func unreadableCaptureKeepsItsRowAndUsesDisplayOnlyZeroOffsets() throws {
        let f = try Fixture()
        let original = Data("broken".utf8)
        try original.write(to: f.folder.appendingPathComponent("session.json"))
        let result = try #require(LibraryScanner(root: f.root).scan().meetings.first)
        #expect(result.durationMs == 1000)
        #expect(result.state.interruptedAtMs == 1000)
        #expect(result.state.badge?.text == "Interrupted")
        #expect(result.issues.contains(.unknownStartOffset))
        #expect(result.start == nil && result.audioFiles.count == 2)
        #expect(try Data(contentsOf: f.folder.appendingPathComponent("session.json")) == original)
    }
    @Test func staleHeaderAndManifestCannotHideCompleteFrames() throws {
        let f = try Fixture()
        var wave = try Data(contentsOf: f.folder.appendingPathComponent("track-system.wav"))
        wave.replaceSubrange(40..<44, with: [0, 0, 0, 0])
        try wave.write(to: f.folder.appendingPathComponent("track-system.wav"))
        #expect(try LibraryScanner(root: f.root).scan().meetings.first?.durationMs == 1125)
    }
    @Test func oneMissingWaveDoesNotHideTheOtherSource() throws {
        let f = try Fixture(); try FileManager.default.removeItem(at: f.folder.appendingPathComponent("track-microphone.wav"))
        let result = try #require(LibraryScanner(root: f.root).scan().meetings.first)
        #expect(result.audioFiles.count == 1 && result.durationMs == 1125)
        #expect(result.issues.contains(.invalidAudio))
        #expect(result.state.interruptedAtMs == nil)
    }
    @Test func emptyCaptureTracksKeepHistoryButDoNotEnablePlaybackAlone() throws {
        let f = try Fixture()
        let microphone = try FileHandle(forWritingTo: f.folder.appendingPathComponent("track-microphone.wav"))
        try microphone.truncate(atOffset: 44); try microphone.close()
        let partial = try #require(LibraryScanner(root: f.root).scan().meetings.first)
        #expect(partial.canPlaySession)
        #expect(partial.audioTracks.contains { $0.frameCount == 0 })
        let system = try FileHandle(forWritingTo: f.folder.appendingPathComponent("track-system.wav"))
        try system.truncate(atOffset: 44); try system.close()
        let empty = try #require(LibraryScanner(root: f.root).scan().meetings.first)
        #expect(!empty.canPlaySession)
        #expect(empty.audioFiles.count == 2 && empty.state.interruptedAtMs == nil)
    }
    @Test func speakerOrderQuoteSelectionAndOverrideUseTranscriptNotCaptureSources() throws {
        let f = try Fixture()
        try f.metadata {
            $0["transcript"] = ["status": "done", "reference": ["kind": "sidecar", "file": "transcript.json", "format": "cassini.words.v1"]]
            $0["speakers"] = [["id": "b", "name": "Dario", "provenance": "recognised", "colourIndex": 1]]
        }
        let words: [String: Any] = ["language": "en", "items": [
            ["speaker": "b", "startMs": 11000, "endMs": 21000, "text": "Longest turn"],
            ["speaker": "a", "startMs": 0, "endMs": 2000, "text": "First speaker"],
            ["speaker": "c", "startMs": 610000, "endMs": 900000, "text": "Outside the quote window"]]]
        try JSONSerialization.data(withJSONObject: words).write(to: f.folder.appendingPathComponent("transcript.json"))
        let result = try #require(LibraryScanner(root: f.root).scan().meetings.first)
        #expect(result.speakerNames == ["Speaker 1", "Dario", "Speaker 3"])
        #expect(result.transcriptItems.map(\.startMs) == [11000, 0, 610000])
        #expect(result.quote?.text == "Longest turn")
        #expect(result.quote?.displayText == "“Longest turn”")
        try f.metadata {
            $0["transcript"] = ["status": "done", "reference": ["kind": "sidecar", "file": "transcript.json", "format": "cassini.words.v1"]]
            $0["quoteOverride"] = ["atMs": 400, "text": "Last played"]
        }
        #expect(try LibraryScanner(root: f.root).scan().meetings.first?.quote?.text == "Last played")
    }
    @Test func transcriptPreviewsShareViewerTurnsWithInlineInterjections() {
        let items: [LibraryTranscriptItem] = [
            .init(speaker:"a",startMs:0,endMs:100,text:"First"),
            .init(speaker:"a",startMs:100,endMs:150,text:"word"),
            .init(speaker:"a",startMs:150,endMs:200,text:"here"),
            .init(speaker:"b",startMs:200,endMs:300,text:"Yes"),
            .init(speaker:"a",startMs:300,endMs:400,text:"Again")]
        let turns = LibraryTranscriptTurn.coalescing(items)
        #expect(turns.map(\.speaker) == ["a"])
        #expect(turns.map(\.text) == ["First word here (b: Yes) Again"])
        #expect(turns.map(\.startMs) == [0])
        #expect(turns.map(\.endMs) == [400])
        #expect(turns.first?.over.isEmpty == true)
    }
    @Test(arguments: [false, true]) func receivedTranscriptAndPlainAudioHaveDifferentActions(plain: Bool) throws {
        let f = try Fixture(); let received = try f.received(plain: plain)
        let data = try Data(contentsOf: received.appendingPathComponent("original.opus"))
        try f.metadata(in: received, received: ["originalName": "original.opus", "originalFolderName": "Downloads", "sha256": SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined(), "importedAtMs": 1793107080000]) { json in
            if !plain { json["transcript"] = ["status": "done", "reference": ["kind": "embedded", "file": "original.opus"]] }
        }
        let result = try #require(LibraryScanner(root: f.root).scan().meetings.first)
        #expect(result.state.origin == .received && result.state.badge?.kind == "received")
        #expect(result.state.canWriteDown == plain)
        #expect(result.state.transcript == (plain ? .none : .done))
        #expect(result.durationMs != nil)
        #expect(try Data(contentsOf: received.appendingPathComponent("original.opus")) == data)
    }
    @Test func damagedSidecarDoesNotClaimDoneOrDropAudio() throws {
        let f = try Fixture()
        try f.metadata {
            $0["transcript"] = ["status": "done", "reference": ["kind": "sidecar", "file": "transcript.json", "format": "cassini.words.v1"]]
            $0["quoteOverride"] = ["atMs": 0, "text": "Must not show"]
        }
        try Data("broken".utf8).write(to: f.folder.appendingPathComponent("transcript.json"))
        let result = try #require(LibraryScanner(root: f.root).scan().meetings.first)
        #expect(result.state.transcript == .damaged && result.state.error?.id == "transcript-damaged")
        #expect(result.state.badge == nil && result.audioFiles.count == 2 && result.quote == nil)
    }
    @Test func escapingFoldersAndSidecarPathsAreRejectedWithoutReadingThem() throws {
        let f = try Fixture()
        let outside = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString.lowercased())
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: outside) }
        let link = f.root.appendingPathComponent("Recording-" + UUID().uuidString.lowercased())
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
        try f.metadata { $0["transcript"] = ["status": "done", "reference": ["kind": "sidecar", "file": "../outside.json", "format": "cassini.words.v1"]] }
        let result = try LibraryScanner(root: f.root).scan()
        #expect(result.meetings.count == 1 && result.issues.contains(.unsafePath))
        #expect(try #require(result.meetings.first).issues.contains(.invalidMetadata))
    }
    @Test func storedSpeakerColourSlotsTakePrecedenceOverTranscriptOrderWhileUnnamedNumberingStaysSpeakingOrder() throws {
        let f = try Fixture()
        try f.metadata {
            $0["transcript"] = ["status": "done", "reference": ["kind": "sidecar", "file": "transcript.json", "format": "cassini.words.v1"]]
            $0["speakers"] = [
                ["id": "a", "name": "Marta", "provenance": "user", "colourIndex": 4],
                ["id": "b", "name": NSNull(), "provenance": "unnamed", "colourIndex": 9],
                ["id": "silent", "name": "Zoe", "provenance": "user", "colourIndex": 0],
            ]
        }
        let words: [String: Any] = ["language": "en", "items": [
            ["speaker": "b", "startMs": 1000, "endMs": 1400, "text": "Unnamed speaks first."],
            ["speaker": "a", "startMs": 2000, "endMs": 2400, "text": "Marta speaks second."],
            ["speaker": "c", "startMs": 3000, "endMs": 3400, "text": "Unstored speaker speaks third."],
        ]]
        try JSONSerialization.data(withJSONObject: words).write(to: f.folder.appendingPathComponent("transcript.json"))
        let result = try #require(LibraryScanner(root: f.root).scan().meetings.first)
        #expect(result.speakers.map(\.id) == ["b", "a", "c"])
        // Stored colourIndex values win over transcript order; unstored c falls back to speaking order (2).
        #expect(result.speakers.map(\.colourIndex) == [9, 4, 2])
        // Unnamed numbering follows speaking order (1, 3), completely independent of stored colourIndex (9).
        #expect(result.speakers.map { $0.displayName(language: .en) } == ["Speaker 1", "Marta", "Speaker 3"])
        #expect(result.speakerNames == ["Speaker 1", "Marta", "Speaker 3"])
    }
    enum FolderKind: String, CaseIterable, Sendable {
        case own, received, receivedPlainAudio, damagedTrack, damagedCapture, damagedMetadata, newerMetadata, damagedWords, paused, trashed, hidden
    }
    /// One folder read alone, and the same folder picked out of a scan of its parent.
    private func bothReads(of folder: URL) throws -> (alone: LibraryMeeting?, scanned: LibraryMeeting?) {
        let parent = try physicalURL(folder.deletingLastPathComponent())
        let directory = URL(fileURLWithPath: parent.path + "/" + folder.lastPathComponent, isDirectory: true)
        let alone = LibraryScanner(root: parent).meeting(at: directory)
        let scanned = try LibraryScanner(root: parent).scan().meetings.first { $0.folder.path == directory.path }
        return (alone, scanned)
    }
    /// Every stored value, so a new field is compared too. The two folder URLs may differ
    /// in their trailing slash, so that one is compared by path.
    private func storedValues(_ meeting: LibraryMeeting) -> [String] {
        Mirror(reflecting: meeting).children.map { child -> String in
            let name = child.label ?? ""
            return name + " = " + (name == "folder" ? meeting.folder.path : String(reflecting: child.value))
        }
    }
    @Test(arguments: FolderKind.allCases) func oneFolderReadAloneMatchesItsScanEntry(kind: FolderKind) throws {
        let f = try Fixture()
        var folder = f.folder
        let sidecar = ["kind": "sidecar", "file": "transcript.json", "format": "cassini.words.v1"]
        let words: [String: Any] = ["language": "en", "items": [["speaker": "a", "startMs": 0, "endMs": 400, "text": "Hello"]]]
        let wordsData = try JSONSerialization.data(withJSONObject: words)
        let broken = Data("broken".utf8)
        switch kind {
        case .own, .damagedWords:
            try f.metadata { $0["transcript"] = ["status": "done", "reference": sidecar] as [String: Any] }
            try (kind == .own ? wordsData : broken).write(to: folder.appendingPathComponent("transcript.json"))
        case .paused:
            try f.metadata { $0["transcript"] = ["status": "none", "paused": true, "reference": sidecar] as [String: Any] }
            try wordsData.write(to: folder.appendingPathComponent("transcript.json"))
        case .received, .receivedPlainAudio:
            folder = try f.received(plain: kind == .receivedPlainAudio)
            try f.metadata(in: folder, received: ["originalName": "original.opus", "sha256": String(repeating: "0", count: 64), "importedAtMs": 0]) { json in
                if kind == .received { json["transcript"] = ["status": "done", "reference": ["kind": "embedded", "file": "original.opus"]] as [String: Any] }
            }
        case .damagedTrack: try broken.write(to: folder.appendingPathComponent("track-system.wav"))
        case .damagedCapture: try broken.write(to: folder.appendingPathComponent("session.json"))
        case .damagedMetadata: try broken.write(to: folder.appendingPathComponent("meeting.json"))
        case .newerMetadata: try f.metadata { $0["version"] = 2 }
        case .trashed:
            let trash = f.root.appendingPathComponent(".cassini/trash")
            try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
            folder = trash.appendingPathComponent(f.folder.lastPathComponent)
            try FileManager.default.moveItem(at: f.folder, to: folder)
        case .hidden:
            var values = URLResourceValues(); values.isHidden = true
            try folder.setResourceValues(values)
        }
        let reads = try bothReads(of: folder)
        let alone = try #require(reads.alone), scanned = try #require(reads.scanned)
        #expect(storedValues(alone) == storedValues(scanned))
        switch kind {
        case .own: #expect(alone.state.transcript == .done && alone.transcriptItems.count == 1)
        case .damagedWords: #expect(alone.state.transcript == .damaged)
        case .paused: #expect(alone.transcriptPaused && alone.transcriptItems.count == 1)
        case .received: #expect(alone.state.origin == .received && alone.state.transcript == .done)
        case .receivedPlainAudio: #expect(alone.state.origin == .received && alone.audioFiles.count == 1)
        case .damagedTrack: #expect(alone.audioFiles.count == 1 && alone.issues.contains(.invalidAudio))
        case .damagedCapture: #expect(alone.issues.contains(.invalidCapture))
        case .damagedMetadata: #expect(alone.issues.contains(.invalidMetadata))
        case .newerMetadata: #expect(alone.metadataReadOnly)
        case .trashed, .hidden: #expect(alone.audioFiles.count == 2)
        }
    }
    @Test func foldersTheScanSkipsAreNotReadAloneEither() throws {
        let f = try Fixture()
        let prefix = "9037a57c-c501-44e6-8f1a-56f4c931769"
        let copies: [String] = ["\(prefix)6", ".Recording-\(prefix)6", "recording-\(prefix)6",
                                "Recording-\(prefix.uppercased())7", "Recording-\(prefix)8.partial", "Recording-1"]
        for name in copies { try FileManager.default.copyItem(at: f.folder, to: f.root.appendingPathComponent(name)) }
        let link = "Recording-\(prefix)9", file = "Recording-\(prefix)a", missing = "Recording-\(prefix)b"
        try FileManager.default.createSymbolicLink(at: f.root.appendingPathComponent(link), withDestinationURL: f.folder)
        try Data().write(to: f.root.appendingPathComponent(file))
        // An import without its meeting.json has not finished.
        let unfinished = "Received-\(prefix)c"
        try FileManager.default.createDirectory(at: f.root.appendingPathComponent(unfinished), withIntermediateDirectories: true)
        for name in copies + [link, file, missing, unfinished] {
            let reads = try bothReads(of: f.root.appendingPathComponent(name))
            let alone = reads.alone != nil, scanned = reads.scanned != nil
            #expect(!alone, "\(name)")
            #expect(!scanned, "\(name)")
        }
    }
}
