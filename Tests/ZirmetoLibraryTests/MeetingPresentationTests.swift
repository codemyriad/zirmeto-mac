// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Testing
import ZirmetoKit
@testable import ZirmetoLibrary

struct MeetingPresentationTests {
    @Test func timestampRevelationUsesSoundingWordsAndAsideHostsRatherThanReadingOrder() throws {
        let turns = MeetingPresentation.turns([
            .init(speaker: "host", startMs: 0, endMs: 800, text: "Agreed."),
            .init(speaker: "guest", startMs: 750, endMs: 1100, text: "Yes."),
            .init(speaker: "host", startMs: 1000, endMs: 1800, text: "Thanks."),
            .init(speaker: "other", startMs: 2500, endMs: 3000, text: "Next."),
            .init(speaker: "silent", startMs: 2000, endMs: 2000, text: ".")])
        let aside = try #require(turns.first { $0.speaker == "guest" })
        let host = try #require(aside.host)
        let next = try #require(turns.first { $0.speaker == "other" })
        let reordered = Array(turns.reversed())
        #expect(MeetingPresentation.readingTurn(at: 900, in: reordered) == host)
        #expect(MeetingPresentation.readingTurn(at: 2000, in: reordered) == next.id)
        #expect(MeetingPresentation.readingTurn(at: 3500, in: reordered) == next.id)
        #expect(MeetingPresentation.readingTurn(at: 0, in: []) == nil)
    }
    @Test(arguments: [true, false]) func summariesRequireVerifiedAttachmentsForExternalAndImportedMeetings(trusted: Bool) throws {
        let f = try Fixture()
        let base = try Data(contentsOf: f.repository.appendingPathComponent("Tests/ZirmetoKitTests/Conformance/opus/001-minimal-v1.opus"))
        let parsed = try ZirmetoReader.read(base)
        let summary = "# Summary\n\nA decision at 00:00:04."
        var manifest = try #require(parsed.manifest?.raw)
        manifest = try manifest.setting("attachments", to: .array([.object([
            ("name", .string("summary.md")), ("mime", .string("text/markdown")),
            ("contentBase64", .string(Data(summary.utf8).base64EncodedString()))])]))
        if !trusted {
            manifest = try manifest.setting("integrity", to: #require(manifest["integrity"]).setting("matchPolicy", to: .string("future-policy")))
        }
        let speaker = try #require(parsed.manifest?.speakers.first?.id)
        let body = try JSONSerialization.data(withJSONObject: ["items": [["speaker": speaker, "startMs": 0, "endMs": 100, "text": "Decision."]]])
        let tags = try PortableMeetingTags.make(manifest: manifest, transcript: body, wordCount: 1)
        let url = f.root.appendingPathComponent("Summary.opus")
        _ = try OpusStreamFile.rewrite(base, tags: tags, to: url)
        let file = try ZirmetoReader.read(contentsOf: url)
        #expect(file.manifest?.summaryMarkdown == summary)
        let external = MeetingPresentation.external(file, url: url)
        let imported = try LibraryImport.copy(url, into: f.root.appendingPathComponent("Library"))
        #expect(external.summaryMarkdown == (trusted ? summary : nil))
        #expect(imported.summaryMarkdown == (trusted ? summary : nil))
    }
    @Test func openingVerifiedWordsKeepsTheirIdentityAndText() throws {
        let f = try Fixture()
        let base = try Data(contentsOf:f.repository.appendingPathComponent("Tests/ZirmetoKitTests/Conformance/opus/001-minimal-v1.opus"))
        let parsed = try ZirmetoReader.read(base), id = UUID()
        var manifest = try #require(parsed.manifest?.raw)
        manifest = try manifest.setting("meeting",to:#require(manifest["meeting"]).setting("id",to:.string(id.uuidString.lowercased())))
        let speaker = try #require(parsed.manifest?.speakers.first?.id)
        let body = try JSONSerialization.data(withJSONObject:["items":[["speaker":speaker,"startMs":0,"endMs":100,"text":"Verified words"]]])
        let tags = try PortableMeetingTags.make(manifest:manifest,transcript:body,wordCount:1)
        let url = f.root.appendingPathComponent("Verified.opus")
        _ = try OpusStreamFile.rewrite(base,tags:tags,to:url)
        let file = try ZirmetoReader.read(contentsOf:url)
        let meeting = MeetingPresentation.external(file,url:url)
        #expect(file.state == .ok && meeting.state.transcript == .done)
        #expect(meeting.transcriptItems.map(\.text) == ["Verified words"] && !meeting.canWriteDown)
        #expect(meeting.id == id)
    }
    @Test(arguments: ["[]", "null"]) func openingEmptyWordsKeepsWriteDownAvailable(items: String) throws {
        let f = try Fixture()
        let base = try Data(contentsOf:f.repository.appendingPathComponent("Tests/ZirmetoKitTests/Conformance/opus/001-minimal-v1.opus"))
        let manifest = try #require(ZirmetoReader.read(base).manifest?.raw)
        let tags = try PortableMeetingTags.make(manifest:manifest,transcript:Data("{\"items\":\(items)}".utf8),wordCount:0)
        let url = f.root.appendingPathComponent("No words.opus")
        _ = try OpusStreamFile.rewrite(base,tags:tags,to:url)
        let file = try ZirmetoReader.read(contentsOf:url)
        #expect(file.state == .ok)
        let meeting = MeetingPresentation.external(file,url:url)
        #expect(meeting.state.transcript == .none && meeting.canWriteDown)
        #expect(meeting.state.audioAvailable == true && meeting.audioFiles == [url])
        #expect(meeting.transcriptItems.isEmpty && meeting.speakers.isEmpty)
    }
    @Test func openingUnverifiedWordsDoesNotAuthenticateThem() throws {
        let f = try Fixture()
        let base = try Data(contentsOf:f.repository.appendingPathComponent("Tests/ZirmetoKitTests/Conformance/opus/001-minimal-v1.opus"))
        var manifest = try #require(ZirmetoReader.read(base).manifest?.raw)
        let id = UUID()
        manifest = try manifest.setting("meeting",to:#require(manifest["meeting"]).setting("id",to:.string(id.uuidString.lowercased())))
        manifest = try manifest.setting("integrity",to:#require(manifest["integrity"]).setting("matchPolicy",to:.string("future-policy")))
        let body = Data("{\"items\":[{\"speaker\":\"untrusted\",\"startMs\":0,\"endMs\":100,\"text\":\"Untrusted words\"}]}".utf8)
        let tags = try PortableMeetingTags.make(manifest:manifest,transcript:body,wordCount:1)
        let url = f.root.appendingPathComponent("Unknown policy.opus")
        _ = try OpusStreamFile.rewrite(base,tags:tags,to:url)
        let file = try ZirmetoReader.read(contentsOf:url)
        #expect(file.state == .unverified)
        let meeting = MeetingPresentation.external(file,url:url)
        #expect(meeting.state.transcript == .damaged && meeting.transcriptItems.isEmpty)
        #expect(meeting.speakers.isEmpty && meeting.state.audioAvailable == true)
        #expect(meeting.id != id)
    }
    @Test func captureSourceNamesAreAcceptedOnlyWithNames() throws {
        let f = try Fixture()
        try f.metadata { $0["speakers"] = [["id": "me", "name": "Me", "provenance": "source", "colourIndex": 0]] }
        let path = f.folder.appendingPathComponent("meeting.json")
        let parsed = try AppMetadata.parse(Data(contentsOf: path))
        #expect(parsed.speakers.first?.provenance == .source && parsed.speakers.first?.name == "Me")
        try f.metadata { $0["speakers"] = [["id": "me", "name": NSNull(), "provenance": "source", "colourIndex": 0]] }
        #expect(throws: MetadataError.self) { try AppMetadata.parse(Data(contentsOf: path)) }
    }
    /// #147 review: a gap-only manifest update (the same words and speakers) changes the turns'
    /// inputs, so the meeting page prepares its turns again (D63 #2).
    @Test func aGapOnlyUpdateChangesTheTurnInputs() {
        func track(_ gaps: [TrackPresence.Gap]?) -> LibraryAudioTrack {
            .init(url:URL(fileURLWithPath:"/fixture/track-x.wav"),startOffsetMs:0,frameCount:48000*30,sourceID:"x",sourceKind:"remote",sourceTrackID:"x",sampleRate:48000,gaps:gaps)
        }
        var old = LibraryMeeting(id: UUID(), folder: URL(fileURLWithPath: "/fixture"), state: .init(), title: nil,
            start: nil, durationMs: nil, speakers: [.init(id: "track-x", provenance: .unnamed, colourIndex: 0)], quote: nil, notes: [], audioFiles: [], issues: [])
        old.transcriptItems = [.init(speaker:"track-x",startMs:9700,endMs:9950,text:"one"),.init(speaker:"track-x",startMs:10300,endMs:10600,text:"two")]
        old.audioTracks = [track([])]
        var new = old
        #expect(!MeetingPresentation.turnInputsChanged(from:old,to:new),"nothing changed")
        new.audioTracks = [track([.init(atMs:10000,durationMs:300,frames:14400,kind:"jump")])]
        #expect(MeetingPresentation.turnInputsChanged(from:old,to:new),"only a gap range changed")
        #expect(MeetingPresentation.turns(old.transcriptItems,gaps:old.speakerGaps).count == 1)
        #expect(MeetingPresentation.turns(new.transcriptItems,gaps:new.speakerGaps).count == 2,"the gap splits the turn")
    }
    @Test func sharesUseLargestRemainderWithFirstSpeakingTies() {
        var meeting = LibraryMeeting(id: UUID(), folder: URL(fileURLWithPath: "/fixture"), state: .init(), title: nil,
            start: nil, durationMs: nil, speakers: ["a", "b", "c"].enumerated().map { .init(id: $0.element, provenance: .unnamed, colourIndex: $0.offset) }, quote: nil, notes: [], audioFiles: [], issues: [])
        meeting.transcriptItems = ["a", "b", "c"].map { .init(speaker: $0, startMs: 0, endMs: 1000, text: $0) }
        #expect(MeetingPresentation.shares(meeting) == ["a": 34, "b": 33, "c": 33])
        meeting.transcriptItems = [.init(speaker: "a", startMs: 0, endMs: 23000, text: "a"), .init(speaker: "b", startMs: 0, endMs: 19000, text: "b"), .init(speaker: "c", startMs: 0, endMs: 11000, text: "c")]
        #expect(MeetingPresentation.shares(meeting) == ["a": 43, "b": 36, "c": 21])
        meeting.transcriptItems = []
        #expect(MeetingPresentation.shares(meeting).values.allSatisfy { $0 == 0 })
    }
    @Test func turnsRetainExactSentenceAndWordBoundaries() {
        let items: [LibraryTranscriptItem] = [.init(speaker: "a", startMs: 0, endMs: 1000, text: "Sentence."), .init(speaker: "a", startMs: 4000, endMs: 4500, text: "One"), .init(speaker: "b", startMs: 4100, endMs: 4900, text: "yes")]
        let turns = MeetingPresentation.turns(items)
        #expect(turns.count == 2 && turns[0].items == Array(items.prefix(2)) && turns[1].startMs == 4100)
    }
}

struct TurnQuotePresentationTests {
    @Test func libraryPullQuotePreservesStoredPunctuationVerbatim() throws {
        let f = try Fixture()
        try f.metadata {
            $0["transcript"] = ["status":"done","reference":["kind":"sidecar","file":"transcript.json","format":"cassini.words.v1"]]
        }
        let text = "\"Yes, I can have a draught. He said \"no\".\""
        let body = try JSONSerialization.data(withJSONObject:["items":[["speaker":"me","startMs":0,"endMs":1000,"text":text]]])
        let file = f.folder.appendingPathComponent("transcript.json")
        try body.write(to:file)
        let quote = try #require(LibraryScanner(root:f.root).scan().meetings.first?.quote)
        #expect(quote.text == text && quote.displayText == "“" + text + "”","R8 retains verbatim model output")
        #expect(MeetingPresentation.pullQuote(quote) == text)
        #expect(try Data(contentsOf:file) == body)
        for stored in ["He said \"no\". Long turn.","“Already paired”","\"\"Repeated bookends\"\"",
                       "A 6\" screen","The size is 6\"","\"Unpaired opening","Unpaired closing”"] {
            let shown = MeetingPresentation.pullQuote(.init(atMs:0,text:stored))
            #expect(Array(shown.utf8) == Array(stored.utf8),"Display keeps every stored byte, including nested/unmatched quotes")
        }
    }
    @Test func quotePartnersNeverCrossTurnsAndRawWordsStayIntact() {
        let items: [LibraryTranscriptItem] = [
            .init(speaker:"a",startMs:0,endMs:10,text:"He said \"hello"),
            .init(speaker:"a",startMs:10,endMs:20,text:"world\"."),
            .init(speaker:"b",startMs:20,endMs:30,text:"\"Unpaired"),
            .init(speaker:"a",startMs:30,endMs:40,text:"Closing\"")]
        let turns = MeetingPresentation.turns(items)
        // D52 M11: a's "Closing" rejoins its touching run; stored quote bytes remain unchanged across every fragment.
        #expect(turns.map { $0.items.map(\.text).joined(separator:" ") } == ["He said \"hello world\". Closing\"","\"Unpaired"])
        #expect(turns.flatMap(\.items).map(\.startMs).sorted() == items.map(\.startMs))
        #expect(turns.flatMap(\.items).map(\.endMs).sorted() == items.map(\.endMs))
        #expect(items[0].text == "He said \"hello")
        #expect(LibraryTranscriptTurn.coalescing(items).map(\.text) == ["He said \"hello world\". (b: \"Unpaired) Closing\""])
        let markdown = MeetingMarkdown.render(title:"Test",start:nil,durationMs:nil,timeZone:TimeZone(secondsFromGMT:0)!,names:[:],items:items,notes:[])
        #expect(markdown.contains("He said \"hello world\".") && markdown.contains("\"Unpaired"))
    }
}
