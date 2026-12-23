// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Testing
import ZirmetoLibrary
@testable import ZirmetoSummary

@Suite struct AppleTitleRefinerTests {
    typealias Model = AppleTitleRefiner.Model
    private static let draft = "Solar panels"
    private static let refined = "Solar panels installation"
    private static let transcript = #"{"language":"en","items":[{"speaker":"a","startMs":0,"endMs":100,"text":"Hello welcome. Solar panels installation. Solar panels installation. Project update and next steps."}]}"#

    private struct Meeting: Sendable {
        let id = UUID(uuidString: "9037a57c-c501-44e6-8f1a-56f4c9317695")!
        let folder: URL
        var sidecar: URL { folder.appendingPathComponent("transcript.json") }

        init(user: Bool = false) throws {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            folder = root.appendingPathComponent("Recording-" + id.uuidString.lowercased())
            let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: repo.appendingPathComponent("browser-protocol/conformance/native-session"), to: folder)
            let session = folder.appendingPathComponent("session.json")
            var capture = try JSONSerialization.jsonObject(with: Data(contentsOf: session)) as! [String: Any]
            capture["title"] = ""
            try JSONSerialization.data(withJSONObject: capture).write(to: session)
            try Data(transcript.utf8).write(to: sidecar)
            try MeetingMetadataWriter(directory: folder, id: id).transaction {
                $0["title"] = draft
                $0["titleSource"] = user ? "user" : "meeting-window"
                $0["titleGeneration"] = "instant"
                $0["transcript"] = ["status": "done", "reference": ["kind": "sidecar", "file": "transcript.json", "format": "cassini.words.v1"]]
            }
        }

        func cleanup() { try? FileManager.default.removeItem(at: folder.deletingLastPathComponent()) }
        func read() throws -> LibraryMeeting { try #require(LibraryScanner().meeting(at: folder)) }
        func run(_ model: Model) async {
            _ = await AppleTitleRefiner.refine(folder: folder, id: id, model: model)
        }
    }

    @Test(arguments: ["und", ""])
    func infersEnglishFromTranscript(_ language: String) async throws {
        let f = try Meeting()
        defer { f.cleanup() }
        let text = Self.transcript.replacingOccurrences(of: #""en""#, with: "\"\(language)\"")
            .replacingOccurrences(of: "Hello welcome.", with: "We are going to talk about the project today.")
        try Data(text.utf8).write(to: f.sidecar)
        await f.run(Model(availability: .available, supports: { $0.identifier == "en" }) { input in
            #expect(input.language == "en")
            return Self.refined
        })
        let result = try f.read()
        #expect(result.title == Self.refined)
        #expect(result.titleGeneration == .refined)
    }

    @Test @MainActor func scanSkipsRefusedDigestUntilTranscriptChanges() async throws {
        let f = try Meeting()
        defer { f.cleanup() }
        var attempts = 0
        let model = Model(availability: .available, supports: { _ in true }) { _ in "Sorry, I cannot" }
        let queue = TitleRefinementQueue(attempt: { folder, id, previous in
            attempts += 1
            return await AppleTitleRefiner.attempt(folder: folder, id: id, previous: previous, model: model)
        }, refresh: { _ in Issue.record("Refusal should preserve the draft") })
        queue.setIdle(true)
        queue.consider(try f.read())
        await queue.waitForCompletion()
        queue.setIdle(false)
        queue.consider(try f.read())
        queue.setIdle(true)
        await queue.waitForCompletion()
        #expect(attempts == 1)
        try Data((Self.transcript + " ").utf8).write(to: f.sidecar)
        queue.consider(try f.read())
        await queue.waitForCompletion()
        #expect(attempts == 2)
    }

    @Test func available() async throws {
        let f = try Meeting()
        defer { f.cleanup() }
        await f.run(Model(availability: .available, supports: { $0.identifier == "en" }) { input in
            #expect(input.language == "en")
            #expect(input.draft == Self.draft)
            #expect(input.evidence.contains("installation"))
            return Self.refined
        })
        let result = try f.read()
        #expect(result.title == Self.refined)
        #expect(result.titleGeneration == .refined)
    }

    @Test func publicRefinerPreservesDraftWhenFrameworkIsUnavailable() async throws {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) { return }
        #endif
        let f = try Meeting()
        defer { f.cleanup() }
        let revision = try f.read().metadataRevision
        let changed = await AppleTitleRefiner.refine(folder: f.folder, id: f.id)
        #expect(!changed)
        #expect(try f.read().metadataRevision == revision)
        #expect(try f.read().title == Self.draft)
    }

    @Test func groundedTitlesKeepAccentsAndCompounds() {
        for (title, language) in [("Qualità energia", "it"), ("Co-op rollout", "en")] {
            let input = AppleTitleRefiner.Input(draft: title, language: language, evidence: title)
            #expect(AppleTitleRefiner.validated(title, input: input, speakers: []) == title)
        }
    }

    @Test func sanitizedRepliesAndNumericGrounding() {
        let input = AppleTitleRefiner.Input(draft: Self.draft, language: "en", evidence: "Solar panels at 12 sites")
        for reply in ["“Solar panels.”", "**Solar panels**!", "`Solar panels`"] {
            #expect(AppleTitleRefiner.validated(reply, input: input, speakers: []) == Self.draft)
        }
        #expect(AppleTitleRefiner.validated("12 Solar panels", input: input, speakers: []) == "12 Solar panels")
        for reply in ["15 Solar panels 2029", "12 Solar panels 2029", "2 Solar panels"] {
            #expect(AppleTitleRefiner.validated(reply, input: input, speakers: []) == nil)
        }
    }

    @Test func rejectsEvenGroundedCJK() {
        for title in ["データベース移行と解雇", "会議 議事録", "Solar panels 会議", "Solar panels 한국"] {
            let input = AppleTitleRefiner.Input(draft: title, language: "en", evidence: title)
            #expect(AppleTitleRefiner.validated(title, input: input, speakers: []) == nil)
        }
    }

    @Test func unavailableUnsupportedLanguageAndUserOwnership() async throws {
        for user in [false, true] {
            let f = try Meeting(user: user)
            defer { f.cleanup() }
            let revision = try f.read().metadataRevision
            for state: AppleTitleRefiner.Availability in [.disabled, .unsupported, .notReady, .unavailable, .available] {
                await f.run(Model(availability: state, supports: { _ in
                    #expect(state == .available && !user)
                    return user
                }) { _ in
                    Issue.record("Ineligible request reached generation")
                    return Self.refined
                })
            }
            #expect(try f.read().metadataRevision == revision)
        }
    }

    @Test func weakRefusedOrFailed() async throws {
        let f = try Meeting()
        defer { f.cleanup() }
        let revision = try f.read().metadataRevision
        for reply in ["", "Project update", "Next steps", "Hello welcome", "Solar update",
                      "Lunar panels installation", "Sorry, I cannot title Solar panels", "Solar panels\nNext steps",
                      "Thinking Process: Solar panels", "Solar panels…", "<think>Solar panels</think>",
                      "Solar panels installation and solar panels installation"] {
            await f.run(Model(availability: .available, supports: { _ in true }) { _ in reply })
        }
        enum Failure: Error { case refusal, inference }
        for error in [Failure.refusal, Failure.inference] {
            await f.run(Model(availability: .available, supports: { _ in true }) { _ in throw error })
        }
        #expect(try f.read().title == Self.draft)
        #expect(try f.read().metadataRevision == revision)
    }

    @Test func staleCancelledRenamedAndDeleted() async throws {
        let f = try Meeting()
        defer { f.cleanup() }
        let task = Task {
            await f.run(Model(availability: .available, supports: { _ in true }) { _ in
                withUnsafeCurrentTask { $0?.cancel() }
                return Self.refined
            })
        }
        await task.value
        #expect(try f.read().title == Self.draft)
        await f.run(Model(availability: .available, supports: { _ in true }) { _ in
            try Data((Self.transcript + " ").utf8).write(to: f.sidecar, options: .atomic)
            return Self.refined
        })
        #expect(try f.read().title == Self.draft)
        await f.run(Model(availability: .available, supports: { _ in true }) { _ in
            try MeetingRename.apply("Personal", to: f.read())
            return Self.refined
        })
        #expect(try f.read().title == "Personal")

        let deleted = try Meeting()
        defer { deleted.cleanup() }
        await deleted.run(Model(availability: .available, supports: { _ in true }) { _ in
            try FileManager.default.removeItem(at: deleted.folder)
            return Self.refined
        })
        #expect(!FileManager.default.fileExists(atPath: deleted.folder.path))
    }

    @Test func scalarBudgetAndSpeakerFiltering() throws {
        let padding = String(repeating: "🌍 ", count: 1000)
        let items: [LibraryTranscriptItem] = [
            .init(speaker: "hidden", startMs: 0, endMs: 1, text: "hidden topic. hidden topic. hidden topic."),
            .init(speaker: "a", startMs: 1, endMs: 1, text: "silent test. silent test. silent test."),
            .init(speaker: "a", startMs: 1, endMs: 2, text: padding + "Solar panels. Solar panels. " + padding)
        ]
        let topic = try #require(RecurringTopic.extract(items: items, excluding: ["hidden"], language: "en"))
        #expect(topic.draft == Self.draft)
        #expect(topic.evidence.unicodeScalars.count == 1200)
        #expect(topic.evidence.contains("Solar panels"))
    }

    @Test func unrelatedTopicCannotReplaceDraft() {
        let input = AppleTitleRefiner.Input(draft: Self.draft, language: "en",
                                            evidence: "Solar panels. Battery storage.")
        #expect(AppleTitleRefiner.validated("Battery storage", input: input, speakers: []) == nil)
        #expect(AppleTitleRefiner.validated("Solar battery storage", input: input, speakers: []) != nil)
    }
}
