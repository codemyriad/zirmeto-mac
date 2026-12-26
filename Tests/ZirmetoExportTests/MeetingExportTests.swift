// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import AVFoundation
import Testing
@testable import ZirmetoKit
import ZirmetoLibrary
import ZirmetoRecording
@testable import ZirmetoExport

struct MeetingExportTests {
    // The local reader can recover older files with descriptor-only fields.
    // Check the actual chunk body against the published words format too.
    private func verifyTimedBody(_ file: ZirmetoFile, count: Int) throws {
        let ref = try #require(file.defaultTranscript?.entry.payloadRef)
        let tags = try #require(file.tags)
        let descriptor = ZirmetoReader.ChunkDescriptor(prefix:ref.prefix, chunkCount:ref.chunkCount,
            sha256:ref.sha256, rawBytes:ref.rawBytes, gzipBytes:ref.gzipBytes, encoding:ref.encoding)
        let raw = try ZirmetoReader.decodeChunkSet(descriptor, tags:tags).get()
        #expect(raw["format"]?.string == ZirmetoReader.wordsFormat)
        #expect(raw["wordCount"]?.int == count)
        #expect(raw["items"]?.array?.count == count)
        #expect(file.defaultTranscript?.entry.wordCount == count)
    }

    @Test func aPlainRecordingExportsATypedEmptyWordsBody() throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at:root) }
        let original = try #require(Bundle.module.url(forResource:"stereo-tone",withExtension:"opus",subdirectory:"Fixtures"))
        let imported = try LibraryImport.copy(original,into:root.appendingPathComponent("Library"))
        let meeting = try #require(LibraryScanner(root:imported.folder.deletingLastPathComponent()).scan().meetings.first)
        let artifact = try MeetingFileExporter.zirmeto(meeting,assets:nil,temporaryRoot:root)
        try verifyTimedBody(ZirmetoReader.read(contentsOf:artifact.url),count:0)
    }

    @Test func portableExportUsesSharedCatalogKeys() {
        let prefix = "export.\(MeetingExportKind.zirmeto.catalogName)"
        #expect(LibraryLocalization.shared.contains("\(prefix).label"))
        #expect(LibraryLocalization.shared.contains("\(prefix).description.short"))
    }

    @Test(.enabled(if:ProcessInfo.processInfo.environment["ZIRMETO_OPUS_ASSETS"] != nil))
    func recordingSurvivesSealingNineMinutesLaterAndRoundTrip() throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at:root) }
        let started = try #require(MeetingTime.parseInstant("2026-11-09T09:31:48.250Z"))
        let sealed = MeetingTime.utcString(started.addingTimeInterval(9 * 60))
        let zone = try #require(TimeZone(identifier:"Europe/Rome"))
        let session = try RecordingSession(parent:root.appendingPathComponent("Own"),title:"Recording and packing",source:"macos",timeZone:zone)
        #expect(session.manifest.startedAtUtcOffsetMinutes == zone.secondsFromGMT(for:session.manifest.createdAt) / 60)
        try session.addTrack(id:"mic",label:"Mic",kind:"microphone",sampleRate:16000,channels:1)
        try session.appendNative(id:"mic",pcm:Data(repeating:0,count:3200),offsetMs:0); try session.finish()
        let path = session.directory.appendingPathComponent("session.json")
        var capture = try #require(JSONSerialization.jsonObject(with:Data(contentsOf:path)) as? [String:Any])
        capture["createdAt"] = MeetingTime.utcString(started)
        capture["startedAtUtcOffsetMinutes"] = zone.secondsFromGMT(for:started) / 60
        try JSONSerialization.data(withJSONObject:capture).write(to:path,options:.atomic)
        let own = try #require(LibraryScanner(root:session.directory.deletingLastPathComponent()).scan().meetings.first)
        let first = try MeetingFileExporter.zirmeto(own,assets:assets(),temporaryRoot:root,timeZone:TimeZone(identifier:"Asia/Tokyo")!)
        let original = try ZirmetoReader.read(contentsOf:first.url)
        #expect(original.manifest?.meeting.recordedAtLocal == "2026-11-09T10:31:48","The site offset survives a different export zone")
        // Older own export lacks UTC and carries the later pack stamp in DATE.
        // The app's trustworthy capture start must win over this file's label.
        var legacyManifest = try #require(original.manifest?.raw)
        var legacyInfo = try #require(legacyManifest["meeting"])
        legacyInfo = try legacyInfo.setting("recordedAtUtc",to:nil).setting("createdAtUtc",to:.string(sealed))
        legacyInfo = try legacyInfo.setting("recordedAtLocal",to:.string("2001-02-03T04:05:06"))
        legacyManifest = try legacyManifest.setting("meeting",to:legacyInfo)
        let oldExport = own.folder.appendingPathComponent("legacy-export.opus")
        _ = try OpusStreamFile.rewrite(Data(contentsOf:first.url),tags:PortableMeetingTags.make(manifest:legacyManifest,
            transcripts:PortableMeetingTags.transcripts(own:nil,carried:original)),to:oldExport)
        let ownedAgain = try #require(LibraryScanner(root:own.folder.deletingLastPathComponent()).scan().meetings.first)
        #expect(ownedAgain.meetingTime?.instant == started)
        let refreshed = try MeetingFileExporter.zirmeto(ownedAgain,assets:assets(),temporaryRoot:root)
        let refreshedFile = try ZirmetoReader.read(contentsOf:refreshed.url)
        #expect(refreshedFile.manifest?.meeting.recordedAtUtc == MeetingTime.utcString(started))
        #expect(refreshedFile.tags?["DATE"] == MeetingTime.utcString(started))
        #expect(refreshedFile.tags?["CASSINI_RECORDED_AT_UTC"] == MeetingTime.utcString(started))
        #expect(refreshedFile.manifest?.meeting.id == original.manifest?.meeting.id)
        #expect(try refreshedFile.audioDigest?.get() == original.audioDigest?.get())
        var manifest = try #require(original.manifest?.raw)
        manifest = try manifest.setting("meeting",to:try #require(manifest["meeting"]).setting("createdAtUtc",to:.string(sealed)))
        let tags = try PortableMeetingTags.make(manifest:manifest,transcripts:PortableMeetingTags.transcripts(own:nil,carried:original))
        let packed = root.appendingPathComponent("Packed later.opus")
        _ = try OpusStreamFile.rewrite(Data(contentsOf:first.url),tags:tags,to:packed)
        let received = try LibraryImport.copy(packed,into:root.appendingPathComponent("Received"))
        #expect(received.start == started)
        let exported = try MeetingFileExporter.zirmeto(received,assets:nil,temporaryRoot:root)
        let file = try ZirmetoReader.read(contentsOf:exported.url)
        #expect(file.manifest?.meeting.createdAtUtc == sealed)
        #expect(file.manifest?.meeting.recordedAtUtc == MeetingTime.utcString(started))
        #expect(file.tags?["DATE"] == MeetingTime.utcString(started))
        #expect(file.tags?["CASSINI_RECORDED_AT_UTC"] == MeetingTime.utcString(started))
        #expect(file.manifest?.meeting.id == original.manifest?.meeting.id)
        #expect(file.manifest?.integrity.opusAudioSha256 == original.manifest?.integrity.opusAudioSha256)
        let importedAgain = try LibraryImport.copy(exported.url,into:root.appendingPathComponent("Again"))
        #expect(importedAgain.start == started)
        let markdown = MeetingMarkdown.render(importedAgain,timeZone:zone,locale:Locale(identifier:"en_GB"),language:.en)
        #expect(markdown.contains("10:31") && !markdown.contains("10:40"))
        // Legacy captures have a trustworthy instant but no known site zone.
        capture.removeValue(forKey:"startedAtUtcOffsetMinutes")
        try JSONSerialization.data(withJSONObject:capture).write(to:path,options:.atomic)
        let legacy = try #require(LibraryScanner(root:session.directory.deletingLastPathComponent()).scan().meetings.first)
        let legacyArtifact = try MeetingFileExporter.zirmeto(legacy,assets:assets(),temporaryRoot:root,timeZone:zone)
        let legacyFile = try ZirmetoReader.read(contentsOf:legacyArtifact.url)
        #expect(legacyFile.manifest?.meeting.recordedAtLocal == nil)
        #expect(legacyFile.manifest?.meeting.recordedAtUtc == MeetingTime.utcString(started))
    }
    @Test func markdownArtifactUsesItsExplicitLanguage() throws {
        let root=try root();defer {try? FileManager.default.removeItem(at:root)}
        let source=try #require(Bundle.module.url(forResource:"stereo-tone",withExtension:"opus",subdirectory:"Fixtures"))
        let before=try Data(contentsOf:source)
        let meeting=try LibraryImport.copy(source,into:root.appendingPathComponent("Library"))
        let artifact=try MeetingFileExporter.markdown(meeting,timeZone:TimeZone(secondsFromGMT:0)!,locale:Locale(identifier:"en_US"),language:.fr,temporaryRoot:root)
        let text=try String(contentsOf:artifact.url,encoding:.utf8)
        #expect(text.contains("## Transcription\n"))
        #expect(!text.contains("## Transcript\n"))
        #expect(try Data(contentsOf:source)==before)
    }
    @Test func legacyEchoFieldsCannotDropWordsFromExports() throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at:root) }
        let original = try #require(Bundle.module.url(forResource:"stereo-tone",withExtension:"opus",subdirectory:"Fixtures"))
        let imported = try LibraryImport.copy(original,into:root.appendingPathComponent("Library"))
        let words: [[String:Any]] = [
            ["speaker":"one","startMs":0,"endMs":100,"text":"Keep"],
            ["speaker":"one","startMs":100,"endMs":200,"text":"discard-echo","echo":true]
        ]
        let body = try JSONSerialization.data(withJSONObject:["language":"en","items":words])
        let sidecar = imported.folder.appendingPathComponent("transcript.json")
        try body.write(to:sidecar)
        try MeetingMetadataWriter(directory:imported.folder,id:imported.id).transaction {
            $0["transcript"] = ["status":"done","reference":["kind":"sidecar","file":"transcript.json","format":"cassini.words.v1"]]
        }
        let meeting = try #require(LibraryScanner(root:imported.folder.deletingLastPathComponent()).scan().meetings.first)
        #expect(meeting.transcriptItems.count == 2)
        let markdown = try MeetingFileExporter.markdown(meeting,timeZone:TimeZone(secondsFromGMT:0)!,temporaryRoot:root)
        #expect(try String(contentsOf:markdown.url,encoding:.utf8).contains("discard-echo"))
        let artifact = try MeetingFileExporter.zirmeto(meeting,assets:nil,temporaryRoot:root)
        let reopened = try ZirmetoReader.read(contentsOf:artifact.url)
        #expect(reopened.state == .ok)
        #expect(reopened.defaultTranscript?.load.transcript?.items.map(\.text) == ["Keep","discard-echo"])
        try verifyTimedBody(reopened,count:2)
        #expect(try Data(contentsOf:sidecar) == body)
    }

    @Test(arguments:[8000,11025,16000,22050,24000,44100,48000,96000])
    func resamplerEOFProducesTheExactTimelineEvenForFractionalAndShortInputs(rate: Int) throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at:root) }
        for count in [1,2,3,17,127,511,512,1023,1024,rate / 5 + 1,rate * 3 + 17] {
            let session = try RecordingSession(parent:root,title:"Fractional tail",source:"macos")
            try session.addTrack(id:"mic",label:"Mic",kind:"microphone",sampleRate:rate,channels:1)
            for at in stride(from:0,to:count,by:8192) {
                try session.appendNative(id:"mic",pcm:Data(repeating:1,count:min(8192,count - at) * 2),offsetMs:Double(at) * 1000 / Double(rate))
            }
            try session.finish()
            let track = LibraryAudioTrack(url:session.directory.appendingPathComponent(session.manifest.tracks[0].file),startOffsetMs:0,frameCount:UInt64(count))
            let input = try PCMInput(track)
            let expected = Int64(ceil(Double(count) * 48000 / Double(rate)))
            #expect(input.outputFrames == expected)
            var position: Int64 = 0
            while position < expected {
                var block = [Float](repeating:0,count:Int(min(127,expected - position)))
                try input.add(to:&block,position:position)
                #expect(block.allSatisfy { $0.isFinite })
                position += Int64(block.count)
            }
            #expect(position == expected)
        }
    }
    @Test(.enabled(if:ProcessInfo.processInfo.environment["ZIRMETO_OPUS_ASSETS"] != nil))
    func salvagedSessionExportsWithoutInventingADateOrOffset() throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at:root) }
        let session = try RecordingSession(parent:root,title:"Lost manifest",source:"macos")
        try session.addTrack(id:"mic",label:"Mic",kind:"microphone",sampleRate:16000,channels:1)
        try session.appendNative(id:"mic",pcm:Data(repeating:0,count:32000),offsetMs:100); try session.finish()
        try FileManager.default.removeItem(at:session.directory.appendingPathComponent("session.json"))
        let recovered = try #require(LibraryScanner(root:root).scan().meetings.first)
        #expect(recovered.start == nil && recovered.audioTracks.first?.startOffsetMs == nil)
        let expected = "2026-02-03T04:05:06.125Z"
        let iso = ISO8601DateFormatter(); iso.formatOptions = [.withInternetDateTime,.withFractionalSeconds]
        let exportTime = try #require(iso.date(from:expected))
        let artifact = try MeetingFileExporter.zirmeto(recovered,assets:assets(),temporaryRoot:root,
            timeZone:TimeZone(secondsFromGMT:0)!,shouldCancel:{ false },exportTime:{ exportTime },afterRead:nil)
        try evidence(artifact,name:"salvaged")
        let file = try ZirmetoReader.read(contentsOf:artifact.url)
        #expect(file.state == .ok && file.manifest?.audio.sampleCount == 48000)
        #expect(file.manifest?.meeting.recordedAtLocal == nil)
        #expect(file.manifest?.meeting.recordedAtUtc == nil)
        #expect(file.tags?["DATE"] == nil)
        #expect(file.manifest?.raw["meeting"]?["recordedAtUtc"] == nil)
        #expect(file.manifest?.raw["x"]?["gocassini.com"]?["recovery"]?["offsetsAssumedZero"] == .bool(true))
        #expect(file.manifest?.meeting.createdAtUtc == expected)
    }
    @Test(arguments:[false,true]) func nonOKDocumentsArePreservedByteForByte(unverified: Bool) throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at:root) }
        let source = try #require(Bundle.module.url(forResource:"stereo-tone",withExtension:"opus",subdirectory:"Fixtures"))
        let imported = try LibraryImport.copy(source,into:root.appendingPathComponent("Original"))
        let valid = try MeetingFileExporter.zirmeto(imported,assets:nil,temporaryRoot:root)
        let bytes = try Data(contentsOf:valid.url), parsed = try ZirmetoReader.read(bytes)
        var manifest = try #require(parsed.manifest?.raw)
        let integrity = try #require(manifest["integrity"])
        manifest = try manifest.setting("integrity",to:integrity.setting(unverified ? "matchPolicy" : "opusAudioSha256",to:.string(unverified ? "future-policy" : String(repeating:"0",count:64))))
        let info = try #require(manifest["meeting"])
        var untrustedInfo = try info.setting("id",to:.string("untrusted-id"))
        untrustedInfo = try untrustedInfo.setting("title",to:.string("Untrusted title"))
        untrustedInfo = try untrustedInfo.setting("recordedAtLocal",to:.string("2001-02-03T04:05:06"))
        manifest = try manifest.setting("meeting",to:untrustedInfo)
        manifest = try manifest.setting("x",to:.object([("untrusted.example",.object([("claim",.bool(true))]))]))
        let tags = try PortableMeetingTags.make(manifest:manifest,transcript:Data("{\"items\":[]}".utf8),wordCount:0)
        let damaged = root.appendingPathComponent("Untrusted.opus")
        _ = try OpusStreamFile.rewrite(bytes,tags:tags,to:damaged)
        let damagedBytes = try Data(contentsOf:damaged)
        let suspect = try ZirmetoReader.read(damagedBytes)
        #expect(suspect.state == (unverified ? .unverified : .staleAudio))
        #expect(suspect.manifest?.raw["x"]?["untrusted.example"]?["claim"] == .bool(true))
        let importedSuspect = try LibraryImport.copy(damaged,into:root.appendingPathComponent("Imported"))
        try MeetingMetadataWriter(directory:importedSuspect.folder,id:importedSuspect.id).transaction { $0["title"] = NSNull() }
        let received = try #require(LibraryScanner(root:importedSuspect.folder.deletingLastPathComponent()).scan().meetings.first)
        #expect(received.title == "Untrusted title") // R6 display fallback remains.
        let external = MeetingPresentation.external(suspect,url:damaged)
        let direct = try MeetingFileExporter.zirmeto(external,assets:nil,temporaryRoot:root)
        let directFile = try ZirmetoReader.read(contentsOf:direct.url)
        let result = try MeetingFileExporter.zirmeto(received,assets:nil,temporaryRoot:root)
        let exported = try ZirmetoReader.read(contentsOf:result.url)
        for (artifact,reopened) in [(direct,directFile),(result,exported)] {
            #expect(try Data(contentsOf:artifact.url)==damagedBytes)
            #expect(reopened.state==suspect.state)
            #expect(reopened.manifest?.raw==suspect.manifest?.raw)
            #expect(reopened.manifest?.meeting.id=="untrusted-id")
            #expect(reopened.manifest?.meeting.recordedAtLocal=="2001-02-03T04:05:06")
            #expect(reopened.tags?.comments==suspect.tags?.comments)
            #expect(reopened.defaultTranscript?.load.transcript?.items==suspect.defaultTranscript?.load.transcript?.items)
        }
        #expect(try exported.audioDigest?.get() == suspect.audioDigest?.get())
        for meeting in [external,received] {
            #expect(throws:MeetingExportError.invalidSource) {
                _ = try MeetingFileExporter.zirmeto(meeting,assets:nil,temporaryRoot:root,includePrivateData:false)
            }
            #expect(throws:CancellationError.self) {
                _ = try MeetingFileExporter.zirmeto(meeting,assets:nil,temporaryRoot:root,includePrivateData:false,shouldCancel:{ true })
            }
        }
        let importedAudio = try #require(received.audioFiles.first)
        #expect(try Data(contentsOf:damaged) == damagedBytes)
        #expect(try Data(contentsOf:importedAudio) == damagedBytes)
    }
    @Test(arguments:["005-duplicate-chunk-tag","010-stale-audio","011-tag-manifest-disagreement","015-unknown-major-version"])
    func nonOKConformanceFilesExportUnchanged(_ vector:String) throws {
        let root=try root();defer {try? FileManager.default.removeItem(at:root)}
        let repository=URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let input=repository.appendingPathComponent("Tests/ZirmetoKitTests/Conformance/opus/"+vector+".opus")
        let bytes=try Data(contentsOf:input),file=try ZirmetoReader.read(bytes)
        #expect(file.state != .ok && file.state != .plainAudio)
        if vector.hasPrefix("010") {#expect(file.defaultTranscript?.load.transcript?.items.count==900)}
        let imported=try LibraryImport.copy(input,into:root.appendingPathComponent("Library"))
        try MeetingRename.apply("Local title must not repair the document",to:imported)
        let metadata=imported.folder.appendingPathComponent("meeting.json")
        let before=try Data(contentsOf:metadata)
        for meeting in [MeetingPresentation.external(file,url:input),imported] {
            let artifact=try MeetingFileExporter.zirmeto(meeting,assets:nil,temporaryRoot:root)
            #expect(try Data(contentsOf:artifact.url)==bytes)
            let reopened=try ZirmetoReader.read(contentsOf:artifact.url)
            #expect(reopened.state==file.state)
            #expect(reopened.manifest?.raw==file.manifest?.raw)
            #expect(reopened.defaultTranscript?.load.transcript?.items==file.defaultTranscript?.load.transcript?.items)
            #expect(reopened.tags?.comments==file.tags?.comments)
            #expect(throws:MeetingExportError.invalidSource) {
                _ = try MeetingFileExporter.zirmeto(meeting,assets:nil,temporaryRoot:root,includePrivateData:false)
            }
            #expect(throws:CancellationError.self) {
                _ = try MeetingFileExporter.zirmeto(meeting,assets:nil,temporaryRoot:root,includePrivateData:false,shouldCancel:{ true })
            }
        }
        #expect(try Data(contentsOf:input)==bytes)
        #expect(try Data(contentsOf:metadata)==before)
    }
    @Test(arguments:["2001-02-02t19:05:06.125Z","2001-02-02T19:05:06.125z","2001-02-02t19:05:06.125z","2001-02-02T19:05:06.125Z"],[false,true])
    func lowercaseRecordingUTCReexportsAndReimports(_ recorded:String,lowercaseCreation:Bool) throws {
        let root=try root();defer {try? FileManager.default.removeItem(at:root)}
        let source=try #require(Bundle.module.url(forResource:"stereo-tone",withExtension:"opus",subdirectory:"Fixtures"))
        let plain=try LibraryImport.copy(source,into:root.appendingPathComponent("Plain"))
        let encoded=try MeetingFileExporter.zirmeto(plain,assets:nil,temporaryRoot:root)
        let base=try ZirmetoReader.read(contentsOf:encoded.url)
        var manifest=try #require(base.manifest?.raw),info=try #require(base.manifest?.raw["meeting"])
        info=try info.setting("recordedAtUtc",to:.string(recorded)).setting("createdAtUtc",to:.string(lowercaseCreation ? "2026-11-09t10:47:02z" : "2026-11-09T10:47:02Z"))
        manifest=try manifest.setting("meeting",to:info)
        let input=root.appendingPathComponent("Lowercase.opus")
        _ = try OpusStreamFile.rewrite(Data(contentsOf:encoded.url),tags:PortableMeetingTags.make(manifest:manifest,transcripts:PortableMeetingTags.transcripts(own:nil,carried:base)),to:input)
        let parsed=try ZirmetoReader.read(contentsOf:input)
        #expect(parsed.state == .ok)
        let expected=try #require(MeetingTime.parseInstant("2001-02-02T19:05:06.125Z"))
        #expect(parsed.meetingTime?.instant==expected)
        let imported=try LibraryImport.copy(input,into:root.appendingPathComponent("Library"))
        try MeetingRename.apply("Edited title",to:imported)
        let opened=MeetingPresentation.external(parsed,url:input)
        for (index,meeting) in [opened,imported].enumerated() {
            let artifact=try MeetingFileExporter.zirmeto(meeting,assets:nil,temporaryRoot:root)
            let file=try ZirmetoReader.read(contentsOf:artifact.url)
            #expect(file.state == .ok)
            #expect(file.meetingTime?.instant==expected)
            #expect(file.manifest?.meeting.recordedAtUtc=="2001-02-02T19:05:06.125Z")
            #expect(file.tags?["DATE"]==file.manifest?.meeting.recordedAtUtc)
            #expect(file.tags?["CASSINI_RECORDED_AT_UTC"]==file.manifest?.meeting.recordedAtUtc)
            #expect(file.manifest?.meeting.createdAtUtc=="2026-11-09T10:47:02Z")
            let again=try LibraryImport.copy(artifact.url,into:root.appendingPathComponent(UUID().uuidString))
            #expect(again.meetingTime?.instant==expected)
            if let output=ProcessInfo.processInfo.environment["ZIRMETO_D95_R2_CASES"] {
                let folder=URL(fileURLWithPath:output);try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
                let name="canonical-\(recorded.contains("t"))-\(recorded.hasSuffix("z"))-\(lowercaseCreation)-\(index)-export.opus"
                try Data(contentsOf:artifact.url).write(to:folder.appendingPathComponent(name))
            }
        }
    }
    @Test(arguments:[false,true])
    func fractionalDATEPreservesItsMeaningThroughExportAndReimport(equivalent:Bool) throws {
        let root=try root();defer {try? FileManager.default.removeItem(at:root)}
        let repo=URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source=repo.appendingPathComponent("Tests/ZirmetoKitTests/Conformance/opus/027-recorded-at-utc.opus")
        let bytes=try Data(contentsOf:source),base=try ZirmetoReader.read(bytes)
        var manifest=try #require(base.manifest?.raw),info=try #require(manifest["meeting"])
        let created="2026-11-09T09:31:48.0001Z"
        let date=equivalent ? "2026-11-09T10:31:48.000100+01:00" : "2026-11-09T09:31:48.0009Z"
        info=try info.setting("recordedAtUtc",to:nil).setting("recordedAtLocal",to:nil).setting("createdAtUtc",to:.string(created))
        manifest=try manifest.setting("meeting",to:info)
        var tags=try TagSet.parse(PortableMeetingTags.make(manifest:manifest,transcripts:PortableMeetingTags.transcripts(own:nil,carried:base)))
        tags.comments.removeAll {$0.name.uppercased()=="DATE"};tags.comments.append(.init(name:"DATE",value:date))
        let input=root.appendingPathComponent("fraction.opus")
        _=try OpusStreamFile.rewrite(bytes,tags:PortableMeetingTags.packet(comments:tags.comments),to:input)
        let file=try ZirmetoReader.read(contentsOf:input)
        #expect(file.state == .ok)
        #expect(file.meetingTime?.value==(equivalent ? nil : date))
        let imported=try LibraryImport.copy(input,into:root.appendingPathComponent("Imported"))
        let direct=MeetingPresentation.external(file,url:input)
        for (index,m) in [direct,imported].enumerated() {
            let artifact=try MeetingFileExporter.zirmeto(m,assets:nil,temporaryRoot:root)
            let result=try ZirmetoReader.read(contentsOf:artifact.url)
            #expect(result.tags?["DATE"]==(equivalent ? nil : date))
            #expect(result.manifest?.meeting.createdAtUtc==created)
            #expect(result.meetingTime?.value==(equivalent ? nil : date))
            let again=try LibraryImport.copy(artifact.url,into:root.appendingPathComponent("Again-"+String(index)))
            #expect(again.meetingTime?.value==(equivalent ? nil : date))
            if let output=ProcessInfo.processInfo.environment["ZIRMETO_D95_R2_CASES"] {
                let folder=URL(fileURLWithPath:output);try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
                try Data(contentsOf:artifact.url).write(to:folder.appendingPathComponent("fraction-\(equivalent)-\(index).opus"))
            }
        }
    }
    @Test(arguments:[nil,.string("2026-02-30T10:00:00"),.string("2026-11-09T24:00:00"),.string("2001-02-03T04:05:06"),.string("2001-02-03T04:05:06.125+09:00"),
                     .string("2001-02-03T04:05:06+09:00"),.string("2001-02-03T04:05:06Z"),
                     .string("2001-02-03T04:05:06.125"),.string("2001-02-03T04:05:06\n"),
                     .number("123"),.bool(true),.null] as [JSON?])
    func receivedExportsPreserveOnlyTheKnownRecordingTime(recorded: JSON?) throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at:root) }
        let source = try #require(Bundle.module.url(forResource:"stereo-tone",withExtension:"opus",subdirectory:"Fixtures"))
        let imported = try LibraryImport.copy(source,into:root.appendingPathComponent("Plain"))
        #expect(imported.start == nil) // Import time is only a sorting fallback.
        let plainExport = try MeetingFileExporter.zirmeto(imported,assets:nil,temporaryRoot:root)
        let plain = try ZirmetoReader.read(contentsOf:plainExport.url)
        #expect(plain.manifest?.meeting.recordedAtLocal == nil)
        #expect(plain.manifest?.raw["meeting"]?["recordedAtUtc"] == nil)
        var manifest = try #require(plain.manifest?.raw)
        var info = try #require(manifest["meeting"])
        info = try info.setting("createdAtUtc",to:.string("2020-01-02T03:04:05Z"))
        info = try info.setting("recordedAtUtc",to:.string("2001-02-02T19:05:06.125Z"))
        info = try info.setting("recordedAtLocal",to:recorded)
        manifest = try manifest.setting("meeting",to:info)
        if let x = manifest["x"], let ns = x["codemyriad.io"] {
            manifest = try manifest.setting("x",to:x.setting("codemyriad.io",to:ns.setting("namePrefixSource",to:.string("recorded"))))
        }
        let changed = manifest
        let tagged = root.appendingPathComponent("Known-or-unknown.opus")
        _ = try OpusStreamFile.rewrite(Data(contentsOf:plainExport.url),tags:PortableMeetingTags.make(manifest:changed,transcript:Data("{\"items\":[]}".utf8),wordCount:0),to:tagged)
        let received = try LibraryImport.copy(tagged,into:root.appendingPathComponent("Received"))
        #expect(received.start != nil)
        let exported = try MeetingFileExporter.zirmeto(received,assets:nil,temporaryRoot:root)
        let result = try ZirmetoReader.read(contentsOf:exported.url)
        #expect(result.state == .ok)
        #expect(result.tags?["CASSINI_RECORDED_AT_UTC"] == "2001-02-02T19:05:06.125Z")
        #expect(result.tags?["DATE"] == "2001-02-02T19:05:06.125Z")
        let expected = recorded == .string("2001-02-03T04:05:06") ? recorded?.string : nil
        #expect(result.manifest?.meeting.recordedAtLocal == expected)
        #expect(result.manifest?.raw["meeting"]?["recordedAtUtc"]?.string == "2001-02-02T19:05:06.125Z")
        try expectLocalRecordingSchema(result.manifest?.meeting.recordedAtLocal)
        // Direct-open copies with our namespace also sanitize an invalid label.
        let direct = try MeetingFileExporter.zirmeto(MeetingPresentation.external(try ZirmetoReader.read(contentsOf:tagged),url:tagged),assets:nil,temporaryRoot:root)
        let directFile = try ZirmetoReader.read(contentsOf:direct.url)
        #expect(directFile.manifest?.meeting.recordedAtLocal == expected)
        try expectLocalRecordingSchema(directFile.manifest?.meeting.recordedAtLocal)
        #expect(directFile.tags?["DATE"] == directFile.manifest?.meeting.recordedAtUtc)
        #expect(directFile.tags?["CASSINI_RECORDED_AT_UTC"] == directFile.manifest?.meeting.recordedAtUtc)
        // D65 (MAPPING): a received file keeps its own creation time, never the export time.
        #expect(result.manifest?.meeting.createdAtUtc == "2020-01-02T03:04:05Z")
    }
    @Test(arguments:[.string("2026-02-30T09:00:00Z"),.string("2026-11-09T24:00:00Z"),.string("2001-02-03T04:05:06+01:00"),.string("not UTC"),.number("123"),.null] as [JSON])
    func receivedExportsDropMalformedUTC(recorded: JSON) throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at:root) }
        let source = try #require(Bundle.module.url(forResource:"stereo-tone",withExtension:"opus",subdirectory:"Fixtures"))
        let imported = try LibraryImport.copy(source,into:root.appendingPathComponent("Plain"))
        let plain = try MeetingFileExporter.zirmeto(imported,assets:nil,temporaryRoot:root)
        let original = try ZirmetoReader.read(contentsOf:plain.url)
        var manifest = try #require(original.manifest?.raw)
        var info = try #require(manifest["meeting"])
        let created = "2020-01-02T03:04:05Z", local = "2001-02-03T04:05:06"
        info = try info.setting("createdAtUtc",to:.string(created))
        info = try info.setting("recordedAtUtc",to:recorded)
        info = try info.setting("recordedAtLocal",to:.string(local))
        manifest = try manifest.setting("meeting",to:info)
        if let x = manifest["x"], let ns = x["codemyriad.io"] {
            manifest = try manifest.setting("x",to:x.setting("codemyriad.io",to:ns.setting("namePrefixSource",to:.string("recorded"))))
        }
        let tagged = root.appendingPathComponent("Invalid UTC.opus")
        // The generic packer intentionally allows adversarial optional fields for reader fixtures.
        let tags = try PortableMeetingTags.make(manifest:manifest,transcript:Data("{\"items\":[]}".utf8),wordCount:0)
        _ = try OpusStreamFile.rewrite(Data(contentsOf:plain.url),tags:tags,to:tagged)
        let before = try Data(contentsOf:tagged), file = try ZirmetoReader.read(before)
        let received = try LibraryImport.copy(tagged,into:root.appendingPathComponent("Received"))
        let direct = MeetingPresentation.external(file,url:tagged)
        for meeting in [received,direct] {
            let exported = try MeetingFileExporter.zirmeto(meeting,assets:nil,temporaryRoot:root)
            let result = try ZirmetoReader.read(contentsOf:exported.url)
            #expect(result.state == .ok)
            #expect(result.manifest?.raw["meeting"]?["recordedAtUtc"] == nil)
            #expect(result.tags?["CASSINI_RECORDED_AT_UTC"] == nil)
            #expect(result.manifest?.meeting.recordedAtLocal == local)
            // An offset DATE supplied by the original remains a legitimate legacy instant; unknown starts omit DATE (D112).
            let expectedDate: String? = recorded == .string("2001-02-03T04:05:06+01:00") ? recorded.string : nil
            #expect(result.tags?["DATE"] == expectedDate)
            #expect(result.manifest?.meeting.createdAtUtc == created)
            #expect(result.manifest?.meeting.id == file.manifest?.meeting.id)
            #expect(try result.audioDigest?.get() == file.audioDigest?.get())
        }
        #expect(try Data(contentsOf:tagged) == before)
    }
    @Test(.enabled(if:ProcessInfo.processInfo.environment["ZIRMETO_OPUS_ASSETS"] != nil),
          arguments:[("2026-11-10T08:30:00.999Z","2026-11-10T09:30:00"),
                     ("2026-03-29T00:59:59.999Z","2026-03-29T01:59:59"),
                     ("2026-03-29T01:00:00.001Z","2026-03-29T03:00:00"),
                     ("2026-10-25T00:30:00.123Z","2026-10-25T02:30:00"),
                     ("2026-10-25T01:30:00.123Z","2026-10-25T02:30:00")])
    func ownExportSeparatesLocalLabelFromRecordingInstant(instant: String, label: String) throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at:root) }
        let session = try RecordingSession(parent:root.appendingPathComponent("Library"),title:"Recording time",source:"macos")
        try session.addTrack(id:"mic",label:"Mic",kind:"microphone",sampleRate:16000,channels:1)
        try session.appendNative(id:"mic",pcm:Data(repeating:0,count:3200),offsetMs:0)
        try session.finish()
        let url = session.directory.appendingPathComponent("session.json")
        var stored = try #require(JSONSerialization.jsonObject(with:Data(contentsOf:url)) as? [String:Any])
        stored["createdAt"] = instant
        let start = try #require(MeetingTime.parseInstant(instant))
        stored["startedAtUtcOffsetMinutes"] = try #require(TimeZone(identifier:"Europe/Berlin")).secondsFromGMT(for:start) / 60
        try JSONSerialization.data(withJSONObject:stored).write(to:url)
        let meeting = try #require(LibraryScanner(root:session.directory.deletingLastPathComponent()).scan().meetings.first)
        let artifact = try MeetingFileExporter.zirmeto(meeting,assets:assets(),temporaryRoot:root,timeZone:#require(TimeZone(identifier:"Europe/Berlin")))
        let file = try ZirmetoReader.read(contentsOf:artifact.url)
        #expect(file.state == .ok)
        #expect(file.manifest?.meeting.recordedAtLocal == label)
        try expectLocalRecordingSchema(file.manifest?.meeting.recordedAtLocal)
        let utc = try #require(file.manifest?.raw["meeting"]?["recordedAtUtc"]?.string)
        #expect(utc == instant)
        #expect(file.tags?["CASSINI_RECORDED_AT_UTC"] == utc)
        #expect(file.tags?["DATE"] == utc)
        #expect(utc.range(of:#"^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\.[0-9]+)?Z$"#,options:.regularExpression) != nil)
    }
    private func expectLocalRecordingSchema(_ label: String?) throws {
        guard let label else { return } // Optional in the v1 manifest schema.
        #expect(label.utf8.count == 19)
        #expect(label.range(of:#"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}$"#,options:.regularExpression) != nil)
    }
    @Test func ordinaryAudioTitleTagsStillSurviveBothOpenAndImport() throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at:root) }
        let source = try #require(Bundle.module.url(forResource:"stereo-tone",withExtension:"opus",subdirectory:"Fixtures"))
        var packet = Data("OpusTags".utf8)
        func number(_ value: UInt32) { var value = value.littleEndian; withUnsafeBytes(of:&value) { packet.append(contentsOf:$0) } }
        number(0); number(1)
        let comment = Data("TITLE=Ordinary audio title".utf8); number(UInt32(comment.count)); packet.append(comment)
        let input = root.appendingPathComponent("Ordinary.opus")
        _ = try OpusStreamFile.rewrite(Data(contentsOf:source),tags:packet,to:input)
        let file = try ZirmetoReader.read(contentsOf:input)
        #expect(file.state == .plainAudio)
        let external = MeetingPresentation.external(file,url:input)
        let imported = try LibraryImport.copy(input,into:root.appendingPathComponent("Library"))
        for meeting in [external,imported] {
            let artifact = try MeetingFileExporter.zirmeto(meeting,assets:nil,temporaryRoot:root)
            let exported = try ZirmetoReader.read(contentsOf:artifact.url)
            #expect(exported.manifest?.meeting.title == "Ordinary audio title")
            #expect(exported.manifest?.meeting.recordedAtLocal == nil)
        }
    }
    private func evidence(_ artifact: ExportArtifact, name: String) throws {
        guard let path = ProcessInfo.processInfo.environment["ZIRMETO_EXPORT_REPORT_DIR"] else { return }
        let root = URL(fileURLWithPath:path)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        try Data(contentsOf:artifact.url).write(to:root.appendingPathComponent(name + ".opus"),options:.atomic)
    }
    private func root() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true); return root
    }
    private func assets() throws -> OpusAssets {
        let path = try #require(ProcessInfo.processInfo.environment["ZIRMETO_OPUS_ASSETS"])
        let dir = URL(fileURLWithPath:path)
        let hashes = try JSONDecoder().decode([String:String].self,from:Data(contentsOf:dir.appendingPathComponent("unsigned-sha256.json")))
        return try .builtForTests(directory:dir,expectedBinarySHA256:#require(hashes["libopus.0.dylib"]))
    }
    @Test func existingNotesSurviveTitleAndSpeakerEditsAndStillExport() throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at:root) }
        let original = try #require(Bundle.module.url(forResource:"stereo-tone",withExtension:"opus",subdirectory:"Fixtures"))
        let first = try LibraryImport.copy(original,into:root.appendingPathComponent("Library"))
        let writer = try MeetingMetadataWriter(directory:first.folder,id:first.id)
        let notes: [[String:Any]] = [["atMs":120,"text":" Keep this note\nwith its whitespace. "],["atMs":10,"text":"Earlier note — café"]]
        let expected = try JSONSerialization.data(withJSONObject:notes,options:.sortedKeys)
        try writer.transaction { $0["notes"] = notes }
        let beforeRename = try #require(LibraryScanner(root:first.folder.deletingLastPathComponent()).scan().meetings.first)
        try MeetingRename.apply("Edited title",to:beforeRename)
        try writer.transaction { $0["speakers"] = [["id":"track-original","name":"Ana","provenance":"user","colourIndex":0]] }
        let metadata = try JSONSerialization.jsonObject(with:Data(contentsOf:first.folder.appendingPathComponent("meeting.json"))) as! [String:Any]
        #expect(try JSONSerialization.data(withJSONObject:metadata["notes"]!,options:.sortedKeys) == expected)
        let edited = try #require(LibraryScanner(root:first.folder.deletingLastPathComponent()).scan().meetings.first)
        let exported = try MeetingFileExporter.zirmeto(edited,assets:nil,temporaryRoot:root)
        let file = try ZirmetoReader.read(contentsOf:exported.url)
        #expect(file.state == .ok && file.manifest?.meeting.title == "Edited title")
        let carried = try #require(file.manifest?.raw["x"]?["gocassini.com"]?["notes"])
        #expect(try JSONParser.parse(expected) == carried)
        let imported = try LibraryImport.copy(exported.url,into:root.appendingPathComponent("RoundTrip"))
        #expect(imported.notes == edited.notes && imported.notes.map(\.atMs) == [120,10])
    }
    @Test func stereoOpusRetagKeepsDigestChannelsNotesAndOtherExtensions() throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at:root) }
        let original = try #require(Bundle.module.url(forResource:"stereo-tone",withExtension:"opus",subdirectory:"Fixtures"))
        let originalBytes = try Data(contentsOf:original)
        let digest = try #require(try ZirmetoReader.read(originalBytes).audioDigest?.get())
        #expect(digest.channels == 2)
        let first = try LibraryImport.copy(original,into:root.appendingPathComponent("Library"))
        let metadata = try MeetingMetadataWriter(directory:first.folder,id:first.id)
        try metadata.transaction { $0["notes"] = [["atMs":120,"text":"Later note"],["atMs":10,"text":"Earlier note"]] }
        let meeting = try #require(LibraryScanner(root:first.folder.deletingLastPathComponent()).scan().meetings.first)
        let exported = try MeetingFileExporter.zirmeto(meeting,assets:nil,temporaryRoot:root)
        try evidence(exported,name:"stereo")
        let file = try ZirmetoReader.read(contentsOf:exported.url)
        #expect(file.state == .ok && file.manifest?.audio.channels == 2)
        #expect(try file.audioDigest?.get() == digest)
        #expect(file.manifest?.raw["x"]?["gocassini.com"]?["notes"]?.array?.compactMap { $0["atMs"]?.int } == [120,10])
        let imported = try LibraryImport.copy(exported.url,into:root.appendingPathComponent("RoundTrip"))
        #expect(imported.state.transcript == .none && imported.canWriteDown)
        #expect(imported.state.error == nil && imported.state.audioAvailable == true)
        #expect(imported.notes.map(\.atMs) == [120,10])
        let decoder = try AVAudioFile(forReading:exported.url,commonFormat:.pcmFormatFloat32,interleaved:false)
        #expect(decoder.processingFormat.channelCount == 2 && decoder.length > 47000)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat:decoder.processingFormat,frameCapacity:48000))
        try decoder.read(into:buffer)
        #expect(buffer.frameLength > 47000)
        // Both channels contain real decoded sound, not only a stereo header.
        let samples = try #require(buffer.floatChannelData)
        for channel in 0..<2 { #expect((0..<Int(buffer.frameLength)).contains { abs(samples[channel][$0]) > 0.05 }) }
        let opaque = try JSONParser.parse(Data("{\"other.example\":{\"integer\":9007199254740993},\"gocassini.com\":{\"future\":true,\"notes\":[]}}".utf8))
        let withX = try #require(file.manifest?.raw).setting("x",to:opaque)
        let tags = try PortableMeetingTags.make(manifest:withX,transcript:Data("{\"items\":[]}".utf8),wordCount:0)
        let inputX = root.appendingPathComponent("extension.opus")
        _ = try OpusStreamFile.rewrite(originalBytes,tags:tags,to:inputX)
        let fromX = try LibraryImport.copy(inputX,into:root.appendingPathComponent("OtherLibrary"))
        let rewritten = try MeetingFileExporter.zirmeto(fromX,assets:nil,temporaryRoot:root)
        try evidence(rewritten,name:"opaque-x")
        let result = try ZirmetoReader.read(contentsOf:rewritten.url)
        #expect(result.manifest?.raw["x"]?["other.example"] == opaque["other.example"])
        #expect(result.manifest?.raw["x"]?["gocassini.com"]?["future"] == .bool(true))
        #expect(result.manifest?.raw["x"]?["gocassini.com"]?["notes"] == nil)
        #expect(try Data(contentsOf:original) == originalBytes)
    }
    @Test(.enabled(if:ProcessInfo.processInfo.environment["ZIRMETO_OPUS_ASSETS"] != nil), arguments:[8000,16000,48000])
    func pcmFramesOffsetsAndMatchSourceSurviveExport(rate: Int) throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at:root) }
        let session = try RecordingSession(parent:root.appendingPathComponent("Library"),title:"Offset tone",source:"macos")
        try session.addTrack(id:"mic",label:"Mic",kind:"microphone",sampleRate:rate,channels:2)
        let count = rate / 2
        var pcm = Data()
        for frame in 0..<count {
            let sample = 0.2 * sin(Double(frame) * 2 * .pi * 440 / Double(rate))
            for gain in [1.0,0.5] {
                var value = Int16(sample * gain * 32767).littleEndian
                withUnsafeBytes(of:&value) { pcm.append(contentsOf:$0) }
            }
        }
        try session.appendNative(id:"mic",pcm:pcm,offsetMs:125); try session.finish()
        let meeting = try #require(LibraryScanner(root:session.directory.deletingLastPathComponent()).scan().meetings.first)
        let artifact = try MeetingFileExporter.zirmeto(meeting,assets:assets(),temporaryRoot:root)
        try evidence(artifact,name:"pcm-\(rate)")
        let file = try ZirmetoReader.read(contentsOf:artifact.url)
        let digest = try #require(try file.audioDigest?.get())
        #expect(file.state == .ok && digest.channels == 1 && digest.sampleCount == 30000)
        #expect(file.manifest?.raw["x"]?["gocassini.com"]?["recovery"] == nil)
        #expect(file.manifest?.meeting.recordedAtLocal != nil)
        #expect(file.manifest?.raw["audioEncode"]?["bitrateBps"]?.int == (rate == 48000 ? 64000 : rate == 16000 ? 32000 : 16000))
        let decoder = try AVAudioFile(forReading:artifact.url,commonFormat:.pcmFormatFloat32,interleaved:false)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat:decoder.processingFormat,frameCapacity:40000))
        try decoder.read(into:buffer)
        #expect(buffer.frameLength == 30000)
        let data = try #require(buffer.floatChannelData)[0]
        let early = (0..<4500).reduce(0.0) { $0 + Double(data[$1] * data[$1]) }
        let voice = (10000..<20000).reduce(0.0) { $0 + Double(data[$1] * data[$1]) }
        #expect(early < 0.01 && voice > 30)
        let roundTrip = try LibraryImport.copy(artifact.url,into:root.appendingPathComponent("Received"))
        #expect(roundTrip.state.transcript == .none && roundTrip.canWriteDown && roundTrip.state.audioAvailable == true)
        #expect(roundTrip.state.error == nil)
    }
    @Test func peakLimiterIsBoundedAndPreservesQuietSamplesAndFrameCount() throws {
        var limiter = PeakLimiter()
        let input: [Float] = [Float](repeating:0.1,count:1000) + [Float](repeating:1.6,count:500) + [Float](repeating:0.1,count:1000)
        var output = try limiter.feed(Array(input.prefix(1200)))
        output += try limiter.feed(Array(input.dropFirst(1200))); output += try limiter.finish()
        #expect(output.count == input.count)
        #expect(output.allSatisfy { $0.isFinite && abs($0) <= 0.950001 })
        #expect(abs(output[0] - 0.1) < 0.00001)
    }
    @Test(.enabled(if:ProcessInfo.processInfo.environment["ZIRMETO_OPUS_ASSETS"] != nil))
    func completeWordsExportButFailedOrRunningPartialWordsDoNot() throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at:root) }
        let session = try RecordingSession(parent:root.appendingPathComponent("Library"),title:"Words",source:"macos")
        try session.addTrack(id:"mic",label:"Mic",kind:"microphone",sampleRate:48000,channels:1)
        try session.appendNative(id:"mic",pcm:Data(repeating:0,count:96000),offsetMs:0); try session.finish()
        let writer = try MeetingMetadataWriter(directory:session.directory,id:session.manifest.id)
        try Data("{\"language\":\"en\",\"items\":[{\"speaker\":\"mic\",\"startMs\":10,\"endMs\":100,\"text\":\"Only export when complete\"}]}".utf8).write(to:session.directory.appendingPathComponent("transcript.json"))
        for status in ["running","failed","done"] {
            try writer.transaction {
                $0["speakers"] = [["id":"mic","name":"Ana","provenance":"recognised","colourIndex":3]]
                $0["transcript"] = ["status":status,"reference":["kind":"sidecar","file":"transcript.json","format":"cassini.words.v1"]]
            }
            let meeting = try #require(LibraryScanner(root:session.directory.deletingLastPathComponent()).scan().meetings.first)
            #expect(meeting.transcriptItems.count == 1 && meeting.transcriptLanguage == "en")
            let artifact = try MeetingFileExporter.zirmeto(meeting,assets:assets(),temporaryRoot:root)
            try evidence(artifact,name:"words-\(status)")
            let file = try ZirmetoReader.read(contentsOf:artifact.url)
            #expect(file.defaultTranscript?.load.transcript?.items.count == (status == "done" ? 1 : 0))
            try verifyTimedBody(file,count:status == "done" ? 1 : 0)
            #expect(file.manifest?.transcripts.count == 1 && file.manifest?.raw["readableTranscripts"] == nil)
            #expect(file.manifest?.raw["provenance"]?["speechToText"] == nil)
            // D65: the speakers listed are those of the exported words, so none while the words
            // aren't exported (running, failed).
            #expect(file.manifest?.raw["speakers"]?.array?.first?.keys == (status == "done" ? ["id","label"] : nil))
            #expect(file.manifest?.raw["speakers"]?.array?.count == (status == "done" ? 1 : 0))
            let markdown = MeetingMarkdown.render(meeting,timeZone:TimeZone(secondsFromGMT:0)!)
            #expect(markdown.contains("Only export when complete") == (status == "done"))
        }
    }
    @Test(.enabled(if:ProcessInfo.processInfo.environment["ZIRMETO_OPUS_ASSETS"] != nil))
    func physicalFramesSurviveStaleCheckpointAndEmptyWideTrackSetsTheBand() throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at:root) }
        let session = try RecordingSession(parent:root.appendingPathComponent("Library"),title:"Recovered",source:"macos")
        try session.addTrack(id:"mic",label:"Mic",kind:"microphone",sampleRate:16000,channels:1)
        try session.addTrack(id:"wide",label:"Empty",kind:"system",sampleRate:48000,channels:1)
        try session.appendNative(id:"mic",pcm:Data(repeating:0,count:32000),offsetMs:0); try session.finish()
        let wave = session.directory.appendingPathComponent(try #require(session.manifest.tracks.first(where:{ $0.id == "mic" })?.file))
        var bytes = try Data(contentsOf:wave)
        bytes.replaceSubrange(4..<8,with:[UInt8](repeating:0,count:4)); bytes.replaceSubrange(40..<44,with:[UInt8](repeating:0,count:4))
        try bytes.write(to:wave)
        let meeting = try #require(LibraryScanner(root:session.directory.deletingLastPathComponent()).scan().meetings.first)
        let artifact = try MeetingFileExporter.zirmeto(meeting,assets:assets(),temporaryRoot:root)
        try evidence(artifact,name:"stale-checkpoint")
        let file = try ZirmetoReader.read(contentsOf:artifact.url)
        #expect(file.manifest?.audio.sampleCount == 48000)
        #expect(!meeting.issues.contains(.unknownStartOffset))
        #expect(file.manifest?.raw["x"]?["gocassini.com"]?["recovery"] == nil)
        #expect(file.manifest?.raw["audioEncode"]?["cutoffHz"]?.int == 20000)
        #expect(file.manifest?.raw["audioEncode"]?["bitrateBps"]?.int == 64000)
        #expect(try Data(contentsOf:wave) == bytes)
    }
}
