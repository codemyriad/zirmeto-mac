// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Testing
@testable import ZirmetoLibrary

@Suite struct GeneratedTitleTests {
    private func word(_ text: String, _ speaker: String = "a") -> LibraryTranscriptItem {
        .init(speaker: speaker, startMs: 0, endMs: 100, text: text)
    }

    @Test func recurringTopics() {
        let english = word("I think we should, I think we should. Solar Panels launch. solar panels launch. Battery storage. Battery storage.")
        #expect(RecurringTopic.draft(items: [english], language: "en", day: nil) == "Solar Panels · Battery storage")
        let italian = word("Allora cioè sì, allora cioè sì, parliamo dell’energia solare e l'energia solare.")
        #expect(RecurringTopic.draft(items: [italian], language: "it", day: nil) == "energia solare")
        let labelled = word("12:45 Alex Smith: blue\n12:46 Alex Smith: bird\nblue\nbird")
        #expect(RecurringTopic.draft(items: [labelled], language: "en", day: nil) == nil)
        #expect(RecurringTopic.draft(items: [word("AI safety. ai safety. AI SAFETY.")], language: "en", day: nil) == "AI safety")
        #expect(RecurringTopic.draft(items: [word("co-op plan. CO-OP plan.")], language: "en", day: nil) == "co-op plan")
        let boundary = [word("Solar"), word("panels", "b"), word("Solar"), word("panels", "b")]
        #expect(RecurringTopic.draft(items: boundary, language: "en", day: nil) == nil)
        #expect(RecurringTopic.draft(items: [english], excluding: ["a"], language: "en", day: "2026-12-15") == "2026-12-15")
        #expect(RecurringTopic.draft(items: [word("I don't think. I don't think. Hello!")],
                                     language: "en", room: "  Blue   Room ", day: "2026-12-15") == "Blue Room · 2026-12-15")
    }

    @Test func languageGate() {
        let pair = "Solar panels. Solar panels."
        for language in ["de", "de-DE", "fr", "es"] {
            #expect(RecurringTopic.draft(items: [word("the and we are " + pair)], language: language,
                                         room: "Lab", day: "2026-12-15") == "Lab · 2026-12-15")
        }
        for language in ["en-GB", "it-IT", "IT_it"] {
            #expect(RecurringTopic.draft(items: [word(pair)], language: language, day: nil) == "Solar panels")
        }
        for language in [nil, "", "und", "UND_us"] {
            func draft(_ text: String) -> String? {
                RecurringTopic.draft(items: [word("Alex: 123 " + text + " " + pair)], language: language, day: nil)
            }
            #expect(draft("the and il la") == "Solar panels")
            #expect(draft("the and il la AI x") == "Solar panels")
            #expect(draft("the and il AI x y") == nil)
        }
    }

    @Test func unicodeTopics() {
        func draft(_ text: String) -> String? {
            RecurringTopic.draft(items: [word(text)], language: "it", day: nil)
        }
        #expect(draft("qualità dati. QUALITÀ dati.") == "qualità dati")
        #expect(draft("cafe\u{301} latte. café latte.")?.unicodeScalars.count == 10)
        #expect(draft("q\u{307}bit lab. Q\u{307}BIT lab.") == "q\u{307}bit lab")
        #expect(draft("Straße plan. STRASSE plan.") == nil)
        #expect(draft("東京 plan. 東京 plan.") == nil)
        #expect(draft("SS plan. SS plan.") == "SS plan")
    }

    @Test func standaloneEvidenceUsesBothFirstOccurrences() throws {
        let gap = String(repeating: "🌙", count: 1500)
        let text = "Alex: Solar panels. Solar panels. " + gap + " Battery storage. Battery storage."
        let topic = try #require(RecurringTopic.extract(items: [word(text)], language: "en"))
        #expect(topic.evidence.unicodeScalars.count == 1199)
        #expect(topic.evidence.hasPrefix("Solar panels"))
        #expect(topic.evidence.hasSuffix("Battery storage."))
    }

    @Test func longInput() {
        let items = Array(repeating: word("yeah okay Stripe Billing."), count: 25_000)
        #expect(RecurringTopic.draft(items: items, language: "en", day: nil) == "Stripe Billing")
    }

    @Test func draftRefinementAndConcurrentRename() throws {
        let f = try Fixture()
        try f.editCapture { $0["title"] = "" }
        try f.metadata {
            $0["title"] = NSNull()
            $0["titleSource"] = "meeting-window"
            $0["transcript"] = ["status":"done", "reference":["kind":"sidecar", "file":"transcript.json", "format":"cassini.words.v1"]]
        }
        let body = #"{"language":"en","items":[{"speaker":"a","startMs":0,"endMs":100,"text":"Solar panels. Solar panels."}]}"#
        try Data(body.utf8).write(to: f.folder.appendingPathComponent("transcript.json"))
        func read() throws -> LibraryMeeting {
            try #require(LibraryScanner(root: f.root).meeting(at: f.folder))
        }
        try GeneratedTitle.publishDraft(for: read())
        let draft = try read()
        #expect(draft.title == "Solar panels")
        let sidecar = f.folder.appendingPathComponent("transcript.json")
        try Data(body.replacingOccurrences(of: "Solar", with: "Other").utf8).write(to: sidecar)
        try GeneratedTitle.commit("Stale result", stage: .refined, for: draft)
        #expect(try read().title == "Solar panels")
        try Data(body.utf8).write(to: sidecar)
        try GeneratedTitle.commit("Solar panels rollout", stage: .refined, for: draft)
        let refined = try read()
        #expect(refined.title == "Solar panels rollout")
        try MeetingRename.apply("Personal name", to: refined)
        try GeneratedTitle.commit("Late model result", stage: .refined, for: read())
        #expect(try read().title == "Personal name")
        try MeetingRename.apply("", to: read())
        try GeneratedTitle.commit("Late model result", stage: .refined, for: refined)
        #expect(try read().titleIsUntitled)
        let cleared = try read()
        try f.editCapture { $0["title"] = "Restored name" }
        try GeneratedTitle.publishDraft(for: cleared)
        #expect(try read().title == "Restored name")
        let data = try Data(contentsOf: f.folder.appendingPathComponent("meeting.json"))
        let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(json["titleGeneration"] == nil)
    }
}
