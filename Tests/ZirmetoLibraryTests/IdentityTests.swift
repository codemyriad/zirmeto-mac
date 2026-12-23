// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Testing
@testable import ZirmetoKit

struct IdentityTests {
    @Test func identityFamiliesAndEdits() throws {
        let directory = try #require(Bundle.module.url(forResource:"LibraryVectors",withExtension:nil))
        func fixture(_ name: String) throws -> Data {
            try Data(contentsOf:directory.appendingPathComponent("round-trip/identity-\(name).opus"))
        }
        let audio = try fixture("zirmeto")
        func rewrite(_ packet: Data) throws -> ZirmetoFile {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at:url) }
            _ = try OpusStreamFile.rewrite(audio,tags:packet,to:url)
            return try ZirmetoReader.read(contentsOf:url)
        }
        for variant in ["legacy","zirmeto","edited"] {
            let file = try ZirmetoReader.read(fixture(variant))
            #expect(file.state == .ok)
            let manifest = try #require(file.manifest)
            #expect(manifest.meeting.id == "mtg_" + manifest.integrity.opusAudioSha256)
            #expect(manifest.meeting.createdAtUtc == "2026-11-23T13:37:00Z")
            #expect(manifest.raw["speakers"]?.array?.first?["label"]?.string == "Sam")
            let word = try #require(file.defaultTranscript?.load.transcript?.items.first)
            #expect(word.startMs == 1000 && word.endMs == 4000)
            #expect(word.text == (variant == "edited" ? "Buongiorno, José!" : "Ciao, José!"))
            let set = try PortableMeetingTags.transcripts(own:nil,carried:file)
            let tags = try PortableMeetingTags.make(manifest:manifest.raw,transcripts:set,
                carriedTags:[ZirmetoKit.Comment(name:"ZiRmEtO_future",value:"old"),ZirmetoKit.Comment(name:"cassini_future",value:"old")])
            let result = try rewrite(tags)
            #expect(result.state == .ok)
            #expect(result.tags?["CASSINI_FORMAT"] != nil)
            #expect(result.tags?["CASSINI_FUTURE"] == nil)
            #expect(result.tags?.comments.contains { $0.name.uppercased().hasPrefix("ZIRMETO_") } == false)
            #expect(result.defaultTranscript?.load.transcript?.items.first?.text == word.text)
        }
        let newer = try #require(try ZirmetoReader.read(audio).tags?.comments)
        func current(_ comments: [ZirmetoKit.Comment]) throws -> ZirmetoFile {
            try rewrite(PortableMeetingTags.packet(comments:comments))
        }
        let missing = try current(newer.filter { $0.name != "ZIRMETO_TX_MAIN_PAYLOAD_000" })
        #expect(missing.state == .ok)
        #expect(missing.errors.contains { $0.code == "chunk-missing" })
        let zero = String(repeating:"0",count:64)
        func replacing(_ name: String) -> [ZirmetoKit.Comment] {
            newer.filter { $0.name != name } + [ZirmetoKit.Comment(name:name,value:zero)]
        }
        let corrupt = try current(replacing("ZIRMETO_PAYLOAD_SHA256"))
        #expect(corrupt.state == .invalidZirmetoMetadata)
        #expect(corrupt.payloadTrust == "mismatched")
        let disagreement = try current(replacing("ZIRMETO_AUDIO_OPUS_SHA256"))
        #expect(disagreement.state == .unverified)
        #expect(disagreement.defaultTranscript?.load.transcript != nil)

        let original = try #require(try ZirmetoReader.read(audio).manifest?.raw)
        func withManifest(_ manifest: JSON) throws -> ZirmetoFile {
            let (_,payload) = try PortableMeetingTags.chunkSet(manifest.encoded(),prefix:"ZIRMETO_PAYLOAD_",
                mime:"application/vnd.cassini.portable-meeting+json",shouldCancel:{ false })
            return try current(newer.filter { (!$0.name.hasPrefix("ZIRMETO_PAYLOAD_") || $0.name == "ZIRMETO_PAYLOAD_SCHEMA") && $0.name != "ZIRMETO_AUDIO_OPUS_SHA256" } + payload)
        }
        let integrity = try #require(original["integrity"])
        let stale = try withManifest(original.setting("integrity",to:integrity.setting("opusAudioSha256",to:.string(zero))))
        #expect(stale.state == .staleAudio)
        #expect(stale.defaultTranscript?.load.transcript != nil)
        var entries = try #require(original["transcripts"]?.array)
        entries.append(.object([("id",.string("extra")),("format",.string("future.words")),("default",.bool(false))]))
        let extra = try withManifest(original.setting("transcripts",to:.array(entries)))
        #expect(extra.state == .ok)
        #expect(extra.errors.contains { $0.code == "unsupported-transcript-format" })
        #expect(extra.defaultTranscript?.load.transcript != nil)

        let older = try #require(try ZirmetoReader.read(fixture("edited")).tags?.comments)
        for comments in [newer + older, older + newer] {
            let preferred = try rewrite(PortableMeetingTags.packet(comments:comments))
            #expect(preferred.manifest?.meeting.title == "Project sync")
            let incomplete = comments.filter { $0.name != "ZIRMETO_TX_MAIN_PAYLOAD_000" }
            let fallback = try rewrite(PortableMeetingTags.packet(comments:incomplete))
            #expect(fallback.manifest?.meeting.title == "Revised schedule")
            #expect(fallback.defaultTranscript?.load.transcript?.items.first?.text == "Buongiorno, José!")
        }
    }
}
