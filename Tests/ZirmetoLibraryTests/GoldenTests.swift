// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import CryptoKit
import Testing
@testable import ZirmetoLibrary

private struct FormatInput: Decodable {
    var ms: Int64?; var atMs: Int64?; var durationMs: Int64?; var received: Bool?; var positionMs: Int64?
    var names: [String]?; var minutes: Int64?; var places: Int64?; var meetings: Int64?; var bytes: Int64?; var approx: Bool?
}
private struct FormatCase: Sendable {
    var group: String; var id: String; var data: Data; var expected: String
}
private enum Golden {
    static func data(_ name: String) throws -> Data {
        let url = try #require(Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Golden"))
        return try Data(contentsOf: url)
    }
    static let formats: [FormatCase] = {
        let root = try! JSONSerialization.jsonObject(with: data("format-vectors")) as! [String: Any]
        return root.keys.sorted().flatMap { key -> [FormatCase] in
            guard let cases = root[key] as? [[String: Any]] else { return [] }
            return cases.enumerated().map { index, value in .init(group: key, id: "\(key)-\(index)", data: try! JSONSerialization.data(withJSONObject: value), expected: value["out"] as! String) }
        }
    }()
    static let states: [Data] = {
        let root = try! JSONSerialization.jsonObject(with: data("states-vectors")) as! [String: Any]
        return (root["vectors"] as! [[String: Any]]).map { try! JSONSerialization.data(withJSONObject: $0) }
    }()
    static let entryStates: [Data] = {
        let root = try! JSONSerialization.jsonObject(with: data("states-vectors")) as! [String: Any]
        return (root["entryVectors"] as! [[String: Any]]).map { try! JSONSerialization.data(withJSONObject: $0) }
    }()
}

@Suite struct LibraryGoldenTests {
    @Test func importedSubtitleUsesVerifiedOriginWithoutInventingMissingDates() {
        let format = LibraryFormat(timeZone: TimeZone(secondsFromGMT: 0)!, now: Date(timeIntervalSince1970: 0), locale: Locale(identifier: "en_GB"), language: .en)
        let date = Date(timeIntervalSince1970: 0)
        #expect(format.previewSubtitle(date, durationMs: 60000, received: true, transcribedOnAnotherDevice: true) == "Today, 00:00 · 1 min · Imported · Transcribed on another device")
        #expect(format.previewSubtitle(nil, durationMs: nil, received: true, transcribedOnAnotherDevice: true) == "Date unknown · Imported · Transcribed on another device")
        #expect(format.previewSubtitle(date, durationMs: nil, received: true) == "Today, 00:00 · Imported")
        #expect(format.previewSubtitle(date, durationMs: nil, transcribedOnAnotherDevice: true) == "Today, 00:00")
        for language in ZirmetoLanguage.allCases where language != .en {
            let localized = LibraryFormat(timeZone: format.timeZone, now: date, locale: format.locale, language: language)
            let subtitle = localized.previewSubtitle(nil, durationMs: nil, received: true, transcribedOnAnotherDevice: true)
            #expect(!subtitle.contains("Imported") && !subtitle.contains("{") && !subtitle.contains(" ·  · "))
        }
    }

    @Test func searchOmitsUnknownDurationWithoutLosingTheHitPosition() {
        let date = Date(timeIntervalSince1970:0)
        let format = LibraryFormat(timeZone:TimeZone(secondsFromGMT:0)!,now:date,locale:Locale(identifier:"en_GB"),language:.en)
        #expect(format.searchContext(date,durationMs:nil,positionMs:300000) == "Today, 00:00 · at 00:05:00")
        #expect(format.searchContext(date,durationMs:0,positionMs:300000) == "Today, 00:00 · under 1 min · at 00:05:00")
    }
    @Test func goldenBytesAndCounts() throws {
        let hashes = ["format-vectors": "e418d48c7e551a90756699f42e939c7dd918f444deb302e4410af312afc32279",
                      "states-vectors": "2b946da58459452cb9fd17cacef58a3f10585a69142796cdd693e2f90fd9f497",
                      "meeting.schema": "aae0161a811f30f0f822486754f99790de3aedad8747bc8e059ea808c47cd0e6"]
        for (name, expected) in hashes {
            #expect(SHA256.hash(data: try Golden.data(name)).map { String(format: "%02x", $0) }.joined() == expected)
        }
        #expect(MetadataSchema.bytes == (try Golden.data("meeting.schema")))
        let rules = try #require(Bundle.module.url(forResource: "LIBRARY-RULES", withExtension: "md", subdirectory: "Golden"))
        #expect(SHA256.hash(data: try Data(contentsOf: rules)).map { String(format: "%02x", $0) }.joined() == "1525db1ac89d2bf4cbe6ca8c1d2bf8d912bed4011b827ab2bda832c4a18465ea")
        #expect(Golden.formats.count == 76)
        #expect(Golden.states.count == 18)
        #expect(Golden.entryStates.count == 1)
    }
    @Test(arguments: Golden.formats) private func formatVector(vector: FormatCase) throws {
        let value = try JSONDecoder().decode(FormatInput.self, from: vector.data)
        let header = try JSONSerialization.jsonObject(with: Golden.data("format-vectors")) as! [String: Any]
        let format = LibraryFormat(timeZone: try #require(TimeZone(identifier: header["tz"] as! String)), now: Date(timeIntervalSince1970: (header["nowMs"] as! NSNumber).doubleValue / 1000),locale:Locale(identifier:"en_GB"),language:.en)
        let at = Date(timeIntervalSince1970: Double(value.atMs ?? 0) / 1000)
        let actual: String
        switch vector.group {
        case "position": actual = LibraryFormat.position(try #require(value.ms),locale:Locale(identifier:"en_GB"),language:.en)
        case "liveBadge": actual = LibraryFormat.liveBadge(try #require(value.ms),locale:Locale(identifier:"en_GB"),language:.en)
        case "liveBig": actual = LibraryFormat.liveBig(try #require(value.ms),locale:Locale(identifier:"en_GB"),language:.en)
        case "meetingDuration": actual = LibraryFormat.meetingDuration(try #require(value.ms),locale:Locale(identifier:"en_GB"),language:.en)
        case "talkTime": actual = LibraryFormat.talkTime(try #require(value.ms),locale:Locale(identifier:"en_GB"),language:.en)
        case "confirmedSpeech": actual = LibraryFormat.confirmedSpeech(try #require(value.ms),locale:Locale(identifier:"en_GB"),language:.en)
        case "dayGroup": actual = format.dayGroup(at)
        case "rowTime": actual = format.rowTime(at)
        case "previewSubtitle": actual = format.previewSubtitle(at, durationMs: try #require(value.durationMs), received: value.received ?? false)
        case "searchDate": actual = format.searchDate(at)
        case "searchContext": actual = format.searchContext(at, durationMs: try #require(value.durationMs), positionMs: try #require(value.positionMs))
        case "rowMeta": actual = LibraryFormat.rowMeta(durationMs: try #require(value.durationMs), names: try #require(value.names),locale:Locale(identifier:"en_GB"),language:.en)
        case "eta": actual = LibraryFormat.eta(try #require(value.minutes),locale:Locale(identifier:"en_GB"),language:.en)
        case "searchCount": actual = LibraryFormat.searchCount(places: try #require(value.places), meetings: try #require(value.meetings),locale:Locale(identifier:"en_GB"),language:.en)
        case "size": actual = LibraryFormat.size(bytes: try #require(value.bytes), approximate: value.approx ?? false,locale:Locale(identifier:"en_GB"),language:.en)
        default: throw TestError.unknownGroup
        }
        #expect(actual == vector.expected, "\(vector.id): \(actual) != \(vector.expected)")
    }
    @Test(arguments: Golden.states) func stateVector(data: Data) throws {
        struct Vector: Decodable { var id: String; var fields: MeetingState; var badge: MeetingBadge?; var canWriteDown: Bool? }
        let vector = try JSONDecoder().decode(Vector.self, from: data)
        #expect(vector.fields.badge == vector.badge, "\(vector.id)")
        if let expected = vector.canWriteDown { #expect(vector.fields.canWriteDown == expected, "\(vector.id)") }
    }
    @Test(arguments: Golden.entryStates) func entryStateVector(data: Data) throws {
        struct EntryFields: Decodable { var importing: Bool }
        struct EntryVector: Decodable { var id: String; var fields: EntryFields; var badge: MeetingBadge }
        let vector = try JSONDecoder().decode(EntryVector.self, from: data)
        #expect(vector.fields.importing)
        #expect(MeetingState.importingEntryBadge(language: .en, locale: Locale(identifier: "en_GB")) == vector.badge, "\(vector.id)")
    }
    @Test func timeZoneUsesCalendarDaysAcrossDSTAndIgnoresTheProcessLocale() throws {
        let zone = try #require(TimeZone(identifier: "America/New_York"))
        let now = try #require(ISO8601DateFormatter().date(from: "2026-11-02T05:30:00Z"))
        let before = try #require(ISO8601DateFormatter().date(from: "2026-11-01T04:30:00Z"))
        let format = LibraryFormat(timeZone: zone, now: now,locale:Locale(identifier:"en_GB"),language:.en)
        #expect(format.dayGroup(before) == "Yesterday")
        #expect(format.rowTime(before) == "00:30")
        #expect(LibraryFormat.position(Int64.max) == "2562047788015:12:55")
    }
    enum TestError: Error { case unknownGroup }
}
