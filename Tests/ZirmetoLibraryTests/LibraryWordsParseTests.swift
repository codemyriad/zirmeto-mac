// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Testing
import ZirmetoKit
@testable import ZirmetoLibrary

/// LibraryWords.parse must give what the strict check followed by JSONDecoder gives.
@Suite struct LibraryWordsParseTests {
    private func decoded(_ data: Data) throws -> LibraryWords {
        _ = try JSONParser.parse(data)
        return try JSONDecoder().decode(LibraryWords.self, from: data)
    }
    /// String equality ignores composed and decomposed forms, so compare the bytes.
    private func facts(_ words: LibraryWords) -> [String] {
        func bytes(_ text: String) -> String { String(describing: Array(text.utf8)) }
        var facts = [words.language.map(bytes) ?? "no language"]
        for item in words.items {
            let flag = String(describing: item.lowConfidenceSpeaker)
            facts.append("\(bytes(item.speaker)) \(item.startMs) \(item.endMs) \(bytes(item.text)) \(flag)")
        }
        return facts
    }
    private func expectSame(_ data: Data, _ name: String) {
        let new = (try? LibraryWords.parse(data)).map(facts)
        let old = (try? decoded(data)).map(facts)
        #expect(new == old, "\(name)")
    }
    private func item(speaker: String = #""mic""#, start: String = "10", end: String = "20", text: String = #""hello""#, more: String = "") -> String {
        #"{"speaker":\#(speaker),"startMs":\#(start),"endMs":\#(end),"text":\#(text)\#(more)}"#
    }
    private func document(_ items: String..., more: String = "") -> Data {
        Data(#"{"items":[\#(items.joined(separator: ","))]\#(more)}"#.utf8)
    }

    @Test func plainWordsNeedNoSecondParse() throws {
        let data = document(item(), item(text: #""\u00e9 e\u0301 \ud83d\ude00\u0000\n\/""#, more: #","lowConfidenceSpeaker":true"#),
                            item(start: "0", end: "9223372036854775807", more: #","lowConfidenceSpeaker":null,"other":[1e999,{}]"#),
                            more: #","format":"cassini.words.v1","language":"en""#)
        let value = try JSONParser.parse(data)
        let direct = try #require(LibraryWords(plain: value))
        #expect(direct.items.count == 3 && direct.language == "en")
        #expect(direct.items.map(\.lowConfidenceSpeaker) == [nil, true, nil])
        let old = try decoded(data), new = try LibraryWords.parse(data)
        #expect(facts(direct) == facts(old))
        #expect(facts(new) == facts(old))
    }

    /// How often parsing this document needs JSONDecoder, which reads the whole document again.
    private func decoderRuns(_ data: Data) throws -> Int {
        var runs = 0
        _ = try LibraryWords.parse(data) { runs += 1; return try JSONDecoder().decode(LibraryWords.self, from: $0) }
        return runs
    }
    private func transcript(words count: Int) throws -> Data {
        struct Body: Encodable { let format = "cassini.words.v1", language = "en"; let wordCount: Int; let items: [LibraryTranscriptItem] }
        var items: [LibraryTranscriptItem] = []
        items.reserveCapacity(count)
        for i in 0..<count {
            let speaker: Int = (i / 40) % 4, start = Int64(i) * 400
            let flag: Bool? = i % 50 == 0 ? true : nil
            items.append(LibraryTranscriptItem(speaker: "spk-\(speaker)", startMs: start, endMs: start + 350,
                                               text: "word\(i % 700)", lowConfidenceSpeaker: flag))
        }
        return try JSONEncoder().encode(Body(wordCount: count, items: items))
    }

    @Test func ordinaryTranscriptsNeverReachTheDecoder() throws {
        let golden = try #require(Bundle.module.resourceURL).appendingPathComponent("Golden/interjections")
        let files = try FileManager.default.contentsOfDirectory(at: golden, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasSuffix(".words.json") }
        #expect(!files.isEmpty)
        for file in files {
            let runs = try decoderRuns(Data(contentsOf: file))
            #expect(runs == 0, "\(file.lastPathComponent)")
        }
        #expect(try decoderRuns(transcript(words: 500)) == 0)
        // The count does see the decoder when a document needs it.
        #expect(try decoderRuns(document(item(start: "1e1"))) == 1)
    }

    /// An 11-hour meeting has about 100,000 words. Twice the words may take about twice the CPU time.
    @Test func parsingTimeGrowsInStepWithTheTranscript() throws {
        let half = try transcript(words: 50_000), whole = try transcript(words: 100_000)
        func cpuTime(_ data: Data, words: Int) throws -> UInt64 {
            let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            let parsed = try LibraryWords.parse(data)
            let time = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start
            #expect(parsed.items.count == words)
            return time
        }
        // The fastest of three runs of each, taken in turn, leaves out most of what other tests cause.
        var halfTime = UInt64.max, wholeTime = UInt64.max
        for _ in 0..<3 {
            halfTime = try min(halfTime, cpuTime(half, words: 50_000))
            wholeTime = try min(wholeTime, cpuTime(whole, words: 100_000))
        }
        print("LibraryWords.parse thread CPU ms: 50k words \(Double(halfTime) / 1e6), 100k words \(Double(wholeTime) / 1e6)")
        // In step is 2x and quadratic is 4x.
        #expect(Double(wholeTime) <= Double(halfTime) * 3, "50k words \(halfTime) ns, 100k words \(wholeTime) ns")
    }

    @Test func everyFormOfAFieldReadsAsBefore() {
        let values = ["null", "true", "false", "0", "-0", "7", "-7", "1.0", "1.5", "-0.0", "1e3", "1E+3", "15e-1", "1e-400", "1e400",
                      "9007199254740993", "9007199254740993.0", "9223372036854775807", "9223372036854775808", "-9223372036854775808",
                      "123456789012345678901234567890", "\"\"", #""7""#, #""é""#, "[]", "[1]", "{}",
                      "01", "+1", ".5", "1.", "1e", "NaN", "Infinity", "-", "tru", "", #""\ud800""#, #""\udc00\ud800""#, #""\x""#, "\"\u{1}\""]
        for value in values {
            expectSame(document(item(speaker: value)), "speaker \(value)")
            expectSame(document(item(start: value)), "startMs \(value)")
            expectSame(document(item(end: value)), "endMs \(value)")
            expectSame(document(item(text: value)), "text \(value)")
            expectSame(document(item(more: #","lowConfidenceSpeaker":\#(value)"#)), "lowConfidenceSpeaker \(value)")
            expectSame(document(item(more: #","other":\#(value)"#)), "extra field \(value)")
            expectSame(document(item(), more: #","language":\#(value)"#), "language \(value)")
            expectSame(document(item(), value), "item \(value)")
            expectSame(Data(#"{"items":\#(value)}"#.utf8), "items \(value)")
            expectSame(Data(value.utf8), "document \(value)")
        }
    }

    @Test func damagedAndUnusualDocumentsReadAsBefore() {
        let whole = String(decoding: document(item()), as: UTF8.self)
        func nested(_ depth: Int) -> Data {
            document(item(), more: #","other":"# + String(repeating: "[", count: depth) + String(repeating: "]", count: depth))
        }
        let marked = Data([0xEF, 0xBB, 0xBF]) + Data(whole.utf8)
        let invalid = Data(whole.utf8.dropLast(4)) + Data([0xFF]) + Data(whole.utf8.suffix(4))
        let documents: [(String, Data)] = [
            ("no items", Data("{}".utf8)), ("empty", document()), ("trailing data", Data("\(whole){}".utf8)),
            ("trailing comma", document(item(), "")), ("surrounding space", Data(" \t\r\n\(whole) \n".utf8)),
            ("other space", Data("\u{A0}\(whole)".utf8)), ("byte order mark", marked),
            ("UTF-16", whole.data(using: .utf16LittleEndian)!), ("cut short", Data(whole.utf8.dropLast())),
            ("invalid UTF-8", invalid),
            ("missing speaker", document(#"{"startMs":1,"endMs":2,"text":"a"}"#)),
            ("missing startMs", document(#"{"speaker":"mic","endMs":2,"text":"a"}"#)),
            ("missing endMs", document(#"{"speaker":"mic","startMs":1,"text":"a"}"#)),
            ("missing text", document(#"{"speaker":"mic","startMs":1,"endMs":2}"#)),
            ("repeated field", document(item(more: #","text":"again""#))),
            ("repeated by escape", document(item(more: #","\u0074ext":"again""#))),
            ("repeated items", document(item(), more: #","items":[]"#)),
            ("escaped name", document(#"{"speaker":"mic","startMs":1,"endMs":2,"\u0074ext":"a"}"#)),
            ("other case", document(#"{"Speaker":"mic","startMs":1,"endMs":2,"text":"a"}"#)),
            ("depth 63", nested(63)), ("depth 64", nested(64)), ("depth 600", nested(600)),
        ]
        for (name, data) in documents { expectSame(data, name) }
        #expect((try? LibraryWords.parse(nested(63))) != nil)
        #expect((try? LibraryWords.parse(nested(64))) == nil)
    }
}
