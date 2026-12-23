// SPDX-License-Identifier: GPL-3.0-or-later
import Testing
@testable import ZirmetoKit

struct TranscriptTextTests {
    @Test func quotesPairAcrossWordBoundariesAndDropOnlyTheUnpairedLastMark() {
        #expect(TranscriptText.quotes(["He", "said", "\"hello", "there\".", "Then\""]) == ["He","said","“hello","there”.","Then"])
        #expect(TranscriptText.quotes(["\"alone"]) == ["alone"])
        #expect(TranscriptText.quotes(["No quotes", "‘apostrophes’", "“already curly”"]) == ["No quotes", "‘apostrophes’", "“already curly”"])
        #expect(TranscriptText.quotes(["\"one\" then \"two\" and \""]) == ["“one” then “two” and "])
    }

    @Test func wordSeparatorOmitsSpacesOnlyInsideCJKRuns() {
        #expect(TranscriptText.join(["Over", "lunch.", "越", "南", "一", "碗", "面。", "co-working", "again."])
            == "Over lunch. 越南一碗面。 co-working again.")
        #expect(TranscriptText.join(["北", "京,", "您", "好!"]) == "北京,您好!")
        #expect(TranscriptText.join(["一", "碗", "面。", "鸡", "肉"]) == "一碗面。鸡肉")
        #expect(TranscriptText.join(["We", "agree.", "Thanks."]) == "We agree. Thanks.")
        #expect(TranscriptText.join(["", "越", "", "南", ""]) == "越南")
    }

    @Test func timelineTextJoinsMandarinUnitsWithoutSpacesAndKeepsAsidesSpaced() {
        let words: [Word] = [
            .init(speaker: "a", startMs: 0, endMs: 400, text: "lunch."),
            .init(speaker: "a", startMs: 500, endMs: 700, text: "越"),
            .init(speaker: "a", startMs: 700, endMs: 900, text: "南"),
            .init(speaker: "b", startMs: 850, endMs: 1100, text: "对"),
            .init(speaker: "b", startMs: 1100, endMs: 1300, text: "呀"),
            .init(speaker: "a", startMs: 1200, endMs: 1500, text: "一"),
            .init(speaker: "a", startMs: 1500, endMs: 1800, text: "碗"),
            .init(speaker: "a", startMs: 1800, endMs: 2100, text: "面。"),
        ]
        let timeline = Timeline(words, endsBoundedByAudio: true)
        let host = timeline.turns.first { $0.speaker == "a" }!
        #expect(timeline.text(host, names: ["b": "Lin"]) == "lunch. 越南 (Lin: 对呀) 一碗面。")
    }
}

/// D53.2: an unknown recognizer language is written as "und", never "auto" or "".
struct D53TranscriptLanguageTests {
    @Test func unknownLanguageIsWrittenAsUnd() {
        #expect(TranscriptLanguage.written(nil) == "und")
        #expect(TranscriptLanguage.written("auto") == "und")
        #expect(TranscriptLanguage.written("") == "und")
        #expect(TranscriptLanguage.written("it-IT") == "it-IT")
        #expect(TranscriptLanguage.written("en") == "en")
    }
}
