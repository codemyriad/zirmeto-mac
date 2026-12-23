// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import CryptoKit
import ZirmetoKit
import Testing
@testable import ZirmetoLibrary

struct LibraryImportTests {
    @Test func confirmationOnlyForNewCopiesAndUsesFolderFallback() throws {
        let f = try Fixture(), library = f.root.appendingPathComponent("Library")
        let source = f.repository.appendingPathComponent("Tests/ZirmetoKitTests/Conformance/opus/001-minimal-v1.opus")
        let first = try LibraryImport.copyWithOutcome(source, into: library)
        let locale = Locale(identifier: "en_GB")
        #expect(first.confirmation(language: .en, locale: locale) == "Imported from opus. A copy is kept in your Meeting Library.")
        let duplicate = try LibraryImport.copyWithOutcome(source, into: library)
        #expect(duplicate.confirmation(language: .en, locale: locale) == nil)
        var noFolder = first.meeting
        noFolder.received = nil
        #expect(LibraryImportOutcome.imported(noFolder).confirmation(language: .en, locale: locale) == "Imported. A copy is kept in your Meeting Library.")
        for language in ZirmetoLanguage.allCases {
            let text = try #require(first.confirmation(language: language, locale: locale))
            #expect(text.contains("opus") && !text.contains("{folder}"))
            if language != .en { #expect(!text.hasPrefix("Imported")) }
        }
    }

    @Test func localReplacementAndUnreadableTranscriptDoNotCreditAnotherDevice() throws {
        let f = try Fixture(), root = f.root.appendingPathComponent("Library")
        let source = f.repository.appendingPathComponent("Tests/ZirmetoKitTests/Conformance/opus/001-minimal-v1.opus")
        let imported = try LibraryImport.copy(source, into: root)
        #expect(imported.transcribedOnAnotherDevice)
        let writer = try MeetingMetadataWriter(directory: imported.folder, id: imported.id)
        try writer.transaction { $0["transcript"] = ["status": "running", "reference": ["kind": "embedded", "file": "original.opus"]] }
        #expect(try LibraryScanner(root: root).scan().meetings.first?.transcribedOnAnotherDevice == false)
        let body = Data(#"{"items":[{"speaker":"local","startMs":0,"endMs":100,"text":"Local words"}]}"#.utf8)
        try body.write(to: imported.folder.appendingPathComponent("transcript.json"))
        try writer.transaction { $0["transcript"] = ["status": "done", "reference": ["kind": "sidecar", "file": "transcript.json", "format": "cassini.words.v1"]] }
        let local = try #require(LibraryScanner(root: root).scan().meetings.first)
        #expect(local.state.transcript == .done && !local.transcribedOnAnotherDevice)
        try writer.transaction { $0["transcript"] = ["status": "done", "reference": ["kind": "embedded", "file": "original.opus", "transcriptId": "missing"]] }
        let damaged = try #require(LibraryScanner(root: root).scan().meetings.first)
        #expect(damaged.state.transcript == .damaged && !damaged.transcribedOnAnotherDevice)
    }

    @Test func intactHeadersDoNotMakeATruncatedOrCorruptStreamImportable() throws {
        let f = try Fixture(), library = f.root.appendingPathComponent("Library")
        let input = f.repository.appendingPathComponent("Tests/ZirmetoKitTests/Conformance/opus/002-plain-audio.opus")
        let original = try Data(contentsOf:input)
        var corrupt = original; corrupt[corrupt.count - 1] ^= 1
        for (index,bytes) in [Data(original.dropLast()),corrupt].enumerated() {
            let source = f.root.appendingPathComponent("Damaged-\(index).opus"); try bytes.write(to:source)
            let parsed = try ZirmetoReader.read(bytes)
            if case .success? = parsed.audioDigest { Issue.record("Corrupt fixture unexpectedly has valid audio") }
            #expect(throws:(any Error).self) { try LibraryImport.copy(source,into:library) }
            #expect(try FileManager.default.contentsOfDirectory(atPath:library.path).isEmpty)
        }
    }
    @Test func unverifiedMetadataCannotSupplyWordsNotesNamesOrAnEmbeddedReference() throws {
        let f = try Fixture(), library = f.root.appendingPathComponent("Library")
        let base = try Data(contentsOf:f.repository.appendingPathComponent("Tests/ZirmetoKitTests/Conformance/opus/001-minimal-v1.opus"))
        let parsed = try ZirmetoReader.read(base)
        var manifest = try #require(parsed.manifest?.raw)
        let integrity = try #require(manifest["integrity"]).setting("matchPolicy",to:.string("future-policy"))
        manifest = try manifest.setting("integrity",to:integrity).setting("x",to:.object([("gocassini.com",.object([("notes",.array([.object([("atMs",.number("0")),("text",.string("Untrusted note"))])]))]))]))
        let body = Data("{\"items\":[{\"speaker\":\"untrusted\",\"startMs\":0,\"endMs\":100,\"text\":\"Untrusted words\"}]}".utf8)
        let tags = try PortableMeetingTags.make(manifest:manifest,transcript:body,wordCount:1)
        let source = f.root.appendingPathComponent("Unknown policy.opus")
        _ = try OpusStreamFile.rewrite(base,tags:tags,to:source)
        #expect(try ZirmetoReader.read(contentsOf:source).state == .unverified)
        let imported = try LibraryImport.copy(source,into:library)
        #expect(imported.state.audioAvailable == true && imported.state.transcript == .damaged)
        #expect(imported.transcriptItems.isEmpty && imported.notes.isEmpty && imported.speakers.isEmpty)
        #expect(!imported.transcribedOnAnotherDevice)
        #expect(imported.title == "Unknown policy")
        // A legacy importer may have persisted an embedded done reference.
        try MeetingMetadataWriter(directory:imported.folder,id:imported.id).transaction {
            $0["transcript"] = ["status":"done","reference":["kind":"embedded","file":"original.opus","transcriptId":"script"]]
        }
        let legacy = try #require(LibraryScanner(root:library).scan().meetings.first)
        #expect(legacy.state.transcript == .damaged && legacy.transcriptItems.isEmpty)
    }
    @Test func anUnrepresentableParentNameDoesNotRejectValidAudio() throws {
        let f = try Fixture(), folder = f.root.appendingPathComponent("2026\\04")
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:false)
        let source = folder.appendingPathComponent("Lesson.opus")
        try FileManager.default.copyItem(at:f.repository.appendingPathComponent("Tests/ZirmetoKitTests/Conformance/opus/002-plain-audio.opus"),to:source)
        let imported = try LibraryImport.copy(source,into:f.root.appendingPathComponent("Library"))
        #expect(imported.state.audioAvailable == true && imported.received?.originalFolderName == nil)
    }
    @Test(arguments:[true,false]) func privateCopyKeepsOriginalAndEmbeddedTranscript(plain: Bool) throws {
        let f = try Fixture(), downloads = f.root.appendingPathComponent("Downloads"), library = f.root.appendingPathComponent("Library")
        try FileManager.default.createDirectory(at:downloads,withIntermediateDirectories:true)
        let source = downloads.appendingPathComponent("Meeting.opus")
        let fixture = f.repository.appendingPathComponent("Tests/ZirmetoKitTests/Conformance/opus/\(plain ? "002-plain-audio" : "001-minimal-v1").opus")
        try FileManager.default.copyItem(at:fixture,to:source)
        let original = try Data(contentsOf:source)
        let meeting = try LibraryImport.copy(source,into:library)
        #expect(meeting.state.origin == .received && meeting.state.lifecycle == .saved)
        #expect(meeting.state.transcript == (plain ? .none : .done))
        #expect(meeting.canWriteDown == plain)
        #expect(meeting.transcribedOnAnotherDevice == !plain)
        #expect(meeting.received?.originalFolderName == "Downloads")
        #expect(meeting.received?.sha256 == SHA256.hash(data:original).map { String(format:"%02x",$0) }.joined())
        #expect(try Data(contentsOf:source) == original)
        let copied = try #require(meeting.audioFiles.first)
        #expect(try Data(contentsOf:copied) == original)
        #expect((try FileManager.default.attributesOfItem(atPath:meeting.folder.path)[.posixPermissions] as? NSNumber)?.intValue == 0o700)
        for file in [copied,meeting.folder.appendingPathComponent("meeting.json")] {
            #expect((try FileManager.default.attributesOfItem(atPath:file.path)[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        }
        try FileManager.default.removeItem(at:source)
        #expect(try Data(contentsOf:copied) == original)
        #expect(try LibraryScanner(root:library).scan().meetings.first?.state.audioAvailable == true)
        #expect(plain || !meeting.transcriptItems.isEmpty)
    }
    @Test func duplicateBytesSelectTheExistingMeetingAndKeepEdits() throws {
        let f = try Fixture(), library = f.root.appendingPathComponent("Library")
        let source = f.repository.appendingPathComponent("Tests/ZirmetoKitTests/Conformance/opus/001-minimal-v1.opus")
        let first = try LibraryImport.copy(source,into:library)
        try MeetingMetadataWriter(directory:first.folder,id:first.id).transaction {
            $0["title"] = "Renamed by the person"; $0["titleSource"] = "user"
            $0["notes"] = [["atMs":120,"text":"A note to keep"]]
        }
        let renamed = f.root.appendingPathComponent("Another name.opus")
        try FileManager.default.copyItem(at:source,to:renamed)
        let second = try LibraryImport.copy(renamed,into:library)
        #expect(second.folder == first.folder && second.id == first.id)
        #expect(second.title == "Renamed by the person" && second.notes.first?.text == "A note to keep")
        #expect(try FileManager.default.contentsOfDirectory(atPath:library.path).filter { $0.hasPrefix("Received-") }.count == 1)
    }
    @Test func duplicateInRetainedRootSelectsOriginalAfterPartialMove() throws {
        let f = try Fixture(), old = f.root.appendingPathComponent("Old"), next = f.root.appendingPathComponent("New")
        let source = f.repository.appendingPathComponent("Tests/ZirmetoKitTests/Conformance/opus/001-minimal-v1.opus")
        let first = try LibraryImport.copy(source,into:old)
        try MeetingMetadataWriter(directory:first.folder,id:first.id).transaction { $0["title"] = "Keep the original title"; $0["titleSource"] = "user" }
        let bytes = try Data(contentsOf:first.folder.appendingPathComponent("meeting.json"))
        let again = try LibraryImport.copy(source,into:next,additionalRoots:[old])
        #expect(again.folder == first.folder && again.title == "Keep the original title")
        #expect(try FileManager.default.contentsOfDirectory(atPath:next.path).isEmpty)
        #expect(try Data(contentsOf:first.folder.appendingPathComponent("meeting.json")) == bytes)
    }
    @Test func invalidLinkedAndCancelledImportsPublishNothing() throws {
        let f = try Fixture(), library = f.root.appendingPathComponent("Library")
        try FileManager.default.createDirectory(at:library,withIntermediateDirectories:true)
        let source = f.repository.appendingPathComponent("Tests/ZirmetoKitTests/Conformance/opus/002-plain-audio.opus")
        #expect(throws:CancellationError.self) { try LibraryImport.copy(source,into:library,shouldCancel:{ true }) }
        let link = f.root.appendingPathComponent("Linked.opus")
        try FileManager.default.createSymbolicLink(at:link,withDestinationURL:source)
        #expect(throws:(any Error).self) { try LibraryImport.copy(link,into:library) }
        let invalid = f.root.appendingPathComponent("Invalid.opus"); try Data("invalid".utf8).write(to:invalid)
        #expect(throws:(any Error).self) { try LibraryImport.copy(invalid,into:library) }
        #expect(try FileManager.default.contentsOfDirectory(atPath:library.path).isEmpty)
    }
}
