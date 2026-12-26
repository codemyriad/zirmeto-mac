// SPDX-License-Identifier: GPL-3.0-or-later
import Darwin
import Foundation
import Testing
@testable import ZirmetoLibrary
import ZirmetoKit

@Suite("D123 MeetingSummaryStore persistence, digest staleness, and auto-title protection")
struct MeetingSummaryStoreTests {
    private func makeRecordingMeeting(
        sessionTitle: String? = nil,
        metadataTitle: String? = nil,
        titleSource: String = "meeting-window",
        titleGeneration: String? = nil,
        speakers: [[String: Any]] = [
            ["id": "spk-1", "name": "Alice", "provenance": "user", "colourIndex": 0],
            ["id": "spk-2", "name": "Bob", "provenance": "user", "colourIndex": 1],
        ],
        words: [[String: Any]] = [
            ["speaker": "spk-1", "startMs": 0, "endMs": 500, "text": "Let us ship the release."],
            ["speaker": "spk-2", "startMs": 600, "endMs": 1200, "text": "Agreed, tests are green."],
        ]
    ) throws -> (root: URL, folder: URL, id: UUID, meeting: LibraryMeeting) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ZirmetoSummaryStoreTests-\(UUID().uuidString)", isDirectory: true)
        let id = UUID()
        let folder = root.appendingPathComponent("Recording-\(id.uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        var sessionObj: [String: Any] = [
            "version": 1,
            "id": id.uuidString.lowercased(),
            "createdAt": "2026-12-15T06:00:00Z",
            "state": "completed",
            "source": "macos",
            "tracks": [],
        ]
        if let sessionTitle {
            sessionObj["title"] = sessionTitle
        }
        try JSONSerialization.data(withJSONObject: sessionObj, options: [.sortedKeys])
            .write(to: folder.appendingPathComponent("session.json"))

        try JSONSerialization.data(withJSONObject: ["language": "en", "items": words], options: [.sortedKeys])
            .write(to: folder.appendingPathComponent("transcript.json"))

        try MeetingMetadataWriter(directory: folder, id: id).transaction { doc in
            doc["title"] = metadataTitle ?? NSNull()
            doc["titleSource"] = titleSource
            if let titleGeneration {
                doc["titleGeneration"] = titleGeneration
            }
            doc["speakers"] = speakers
            doc["transcript"] = [
                "status": "done",
                "reference": [
                    "kind": "sidecar",
                    "file": "transcript.json",
                    "format": "cassini.words.v1",
                ],
                "model": "whistle",
            ]
        }

        let meeting = try #require(LibraryScanner(root: root).meeting(at: folder))
        return (root, folder, id, meeting)
    }

    @Test("D123 save commits into meeting.json (never summary.json), loads via LibraryScanner, and removes cleanly")
    func summaryPersistenceInMeetingJSONRoundTrip() throws {
        let (root, folder, id, meeting) = try makeRecordingMeeting()
        defer { try? FileManager.default.removeItem(at: root) }

        #expect(try MeetingSummaryStore.read(in: folder) == nil)
        #expect(meeting.canGenerateSummary == true)

        let digest = try #require(MeetingSummaryStore.transcriptDigest(for: meeting))
        let record = MeetingSummaryRecord(
            markdown: "# Meeting Summary\n\n## Overview\nSynced on macOS local LLM.",
            modelId: "gemma-4-e4b-it-q4_k_m@" + String(repeating: "a", count: 64),
            promptVersion: "strict-v3-act",
            generatedAtUtc: "2026-12-15T06:30:00Z",
            transcriptDigest: digest
        )
        let result = try MeetingSummaryStore.save(record, for: meeting)
        #expect(result.saved == true)
        #expect(result.expectedRevisionMatched == true)

        // Never creates a legacy summary.json sidecar.
        #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("summary.json").path))

        let loaded = try MeetingSummaryStore.read(in: folder)
        #expect(loaded == record)

        let scanned = try #require(LibraryScanner(root: root).meeting(at: folder))
        #expect(scanned.summaryRecord == record)
        #expect(scanned.summaryMarkdown == record.markdown)

        try MeetingSummaryStore.remove(in: folder, id: id)
        #expect(try MeetingSummaryStore.read(in: folder) == nil)
    }

    @Test("Hiding a speaker as background during generation rejects stale save and hides stale summary on reopen")
    func hidingBackgroundSpeakerInvalidatesDigestDuringAndAfterGeneration() throws {
        let (root, folder, _, snapshotBefore) = try makeRecordingMeeting()
        defer { try? FileManager.default.removeItem(at: root) }

        let digestBefore = try #require(MeetingSummaryStore.transcriptDigest(for: snapshotBefore))
        let record = MeetingSummaryRecord(
            markdown: "# Meeting Summary\n\n## Overview\nIncludes Alice and Bob.",
            modelId: "gemma-4-e4b-it-q4_k_m@" + String(repeating: "b", count: 64),
            promptVersion: "strict-v3-act",
            generatedAtUtc: "2026-12-15T06:30:00Z",
            transcriptDigest: digestBefore
        )

        // Hide Bob as background while summary generation is in flight.
        try SpeakerEdits.apply(.batch([.init(speaker: "spk-2", background: true)]), to: snapshotBefore, roots: [root])

        // Under-lock save recomputes the resolved transcript digest and rejects the stale record.
        let saveResult = try MeetingSummaryStore.save(record, for: snapshotBefore)
        #expect(saveResult.saved == false)
        #expect(try MeetingSummaryStore.read(in: folder) == nil)

        // Reopen: LibraryScanner shows no stale summary.
        let reopened = try #require(LibraryScanner(root: root).meeting(at: folder))
        #expect(reopened.summaryRecord == nil)
        #expect(reopened.summaryMarkdown == nil)

        // Now save a valid summary for the updated (Alice-only) transcript, then unhide Bob.
        let digestAfter = try #require(MeetingSummaryStore.transcriptDigest(for: reopened))
        #expect(digestAfter != digestBefore)
        let freshRecord = MeetingSummaryRecord(
            markdown: "# Meeting Summary\n\n## Overview\nAlice only.",
            modelId: "gemma-4-e4b-it-q4_k_m@" + String(repeating: "b", count: 64),
            promptVersion: "strict-v3-act",
            generatedAtUtc: "2026-12-15T06:35:00Z",
            transcriptDigest: digestAfter
        )
        #expect(try MeetingSummaryStore.save(freshRecord, for: reopened).saved == true)
        #expect(try #require(LibraryScanner(root: root).meeting(at: folder)).summaryMarkdown == freshRecord.markdown)

        // Unhide Bob -> digest changes -> LibraryScanner hides stale summary on reopen.
        try SpeakerEdits.apply(.batch([.init(speaker: "spk-2", background: false)]), to: reopened, roots: [root])
        let afterUnhide = try #require(LibraryScanner(root: root).meeting(at: folder))
        #expect(afterUnhide.summaryRecord == nil)
        #expect(afterUnhide.summaryMarkdown == nil)
    }

    @Test("D-1592 retranscription during generation rejects stale summary and title commits")
    func retranscriptionRejectsStaleSummaryAndTitle() throws {
        let (root, folder, _, snapshotBefore) = try makeRecordingMeeting()
        defer { try? FileManager.default.removeItem(at: root) }

        let digestBefore = try #require(MeetingSummaryStore.transcriptDigest(for: snapshotBefore))
        let record = MeetingSummaryRecord(
            markdown: "# Meeting Summary\n\n## Overview\nOld transcript summary.",
            modelId: "gemma-4-e4b-it-q4_k_m@" + String(repeating: "c", count: 64),
            promptVersion: "strict-v3-act",
            generatedAtUtc: "2026-12-15T06:30:00Z",
            transcriptDigest: digestBefore
        )

        // Retranscribe: replace transcript.json with new words.
        let newWords: [[String: Any]] = [
            ["speaker": "spk-1", "startMs": 0, "endMs": 500, "text": "Completely new retranscribed content."],
        ]
        try JSONSerialization.data(withJSONObject: ["language": "en", "items": newWords], options: [.sortedKeys])
            .write(to: folder.appendingPathComponent("transcript.json"))

        // Both summary save and automatic title commit reject stale input.
        #expect(try MeetingSummaryStore.save(record, for: snapshotBefore).saved == false)
        #expect(try GeneratedTitle.commit("Stale Title", stage: .instant, for: snapshotBefore) == nil)
        let after = try #require(LibraryScanner(root: root).meeting(at: folder))
        #expect(after.summaryRecord == nil)
        #expect(after.titleIsUntitled == true)
    }

    @Test("Finding 1: GeneratedTitle.commit protects captured, unmarked, user, and cleared-during-inference titles")
    func generatedTitleProtectsAllProtectedNames() throws {
        // 1. Capture-provided title in session.json is NEVER overwritten.
        do {
            let (root, folder, _, meeting) = try makeRecordingMeeting(sessionTitle: "Captured Board Sync")
            defer { try? FileManager.default.removeItem(at: root) }
            #expect(try GeneratedTitle.commit("Automated Replacement", stage: .instant, for: meeting) == nil)
            #expect(try GeneratedTitle.commit("Automated Refined", stage: .refined, for: meeting) == nil)
            let reloaded = try #require(LibraryScanner(root: root).meeting(at: folder))
            #expect(reloaded.title == "Captured Board Sync")
            #expect(reloaded.titleGeneration == nil)
        }

        // 2. Unmarked existing title (titleSource == meeting-window, title non-null, titleGeneration absent) is NEVER overwritten.
        do {
            let (root, folder, _, meeting) = try makeRecordingMeeting(metadataTitle: "Existing Unmarked Title")
            defer { try? FileManager.default.removeItem(at: root) }
            #expect(try GeneratedTitle.commit("Automated Draft", stage: .instant, for: meeting) == nil)
            #expect(try GeneratedTitle.commit("Automated Refined", stage: .refined, for: meeting) == nil)
            let reloaded = try #require(LibraryScanner(root: root).meeting(at: folder))
            #expect(reloaded.title == "Existing Unmarked Title")
            #expect(reloaded.titleGeneration == nil)
        }

        // 3. Clearing a title during inference bumps revision and rejects stale title commit.
        do {
            let (root, folder, _, snapshot) = try makeRecordingMeeting()
            defer { try? FileManager.default.removeItem(at: root) }
            // User renames then clears title while inference is running.
            try MeetingRename.apply("Temporary Name", to: snapshot)
            let renamed = try #require(LibraryScanner(root: root).meeting(at: folder))
            try MeetingRename.apply("", to: renamed)
            // Stale snapshot from before rename/clear must be rejected!
            #expect(try GeneratedTitle.commit("Late Generated Title", stage: .instant, for: snapshot) == nil)
            let finalMeeting = try #require(LibraryScanner(root: root).meeting(at: folder))
            #expect(finalMeeting.titleIsUntitled == true)
            #expect(finalMeeting.titleGeneration == nil)
        }

        // 4. Untitled recording commits instant -> refined with titleGeneration stage, then stops on user rename.
        do {
            let (root, folder, _, initial) = try makeRecordingMeeting()
            defer { try? FileManager.default.removeItem(at: root) }
            let rev1 = try GeneratedTitle.commit("Release Cutover", stage: .instant, for: initial)
            #expect(rev1 != nil)
            var current = try #require(LibraryScanner(root: root).meeting(at: folder))
            #expect(current.title == "Release Cutover")
            #expect(current.titleGeneration == .instant)

            let rev2 = try GeneratedTitle.commit("Release Cutover Plan", stage: .refined, for: current)
            #expect(rev2 != nil)
            current = try #require(LibraryScanner(root: root).meeting(at: folder))
            #expect(current.title == "Release Cutover Plan")
            #expect(current.titleGeneration == .refined)

            try MeetingRename.apply("User Chosen Name", to: current)
            current = try #require(LibraryScanner(root: root).meeting(at: folder))
            #expect(current.titleSource == "user")
            #expect(current.titleGeneration == nil)
            #expect(try GeneratedTitle.commit("Should Not Overwrite", stage: .refined, for: current) == nil)
        }
    }

    @Test("Invalid summary records and mismatched folder IDs are rejected")
    func rejectsInvalidRecordsAndFolderMismatch() throws {
        let (root, folder, _, meeting) = try makeRecordingMeeting()
        defer { try? FileManager.default.removeItem(at: root) }

        let invalidDigest = MeetingSummaryRecord(
            markdown: "# Meeting Summary\n\n## Overview\nTest.",
            modelId: "gemma-4-e4b",
            promptVersion: "strict-v3-act",
            generatedAtUtc: "2026-12-15T06:30:00Z",
            transcriptDigest: "not-a-sha256"
        )
        #expect(throws: MeetingSummaryStoreError.invalidRecord) {
            try MeetingSummaryStore.save(invalidDigest, for: meeting)
        }

        let invalidTimestamp = MeetingSummaryRecord(
            markdown: "# Meeting Summary\n\n## Overview\nTest.",
            modelId: "gemma-4-e4b",
            promptVersion: "strict-v3-act",
            generatedAtUtc: "2026-12-15T06:30:00.123Z",
            transcriptDigest: String(repeating: "b", count: 64)
        )
        #expect(invalidTimestamp.isValid == false)

        let valid = MeetingSummaryRecord(
            markdown: "# Meeting Summary\n\n## Overview\nTest.",
            modelId: "gemma-4-e4b",
            promptVersion: "strict-v3-act",
            generatedAtUtc: "2026-12-15T06:30:00Z",
            transcriptDigest: String(repeating: "b", count: 64)
        )
        #expect(throws: MeetingSummaryStoreError.invalidFolder) {
            try MeetingSummaryStore.remove(in: folder, id: UUID())
        }
        // Synthetic External-* folder is rejected.
        var external = meeting
        external.metadataReadOnly = true
        #expect(external.canGenerateSummary == false)
        #expect(throws: MeetingSummaryStoreError.invalidFolder) {
            try MeetingSummaryStore.save(valid, for: external)
        }
    }

    private final class AtomicFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Bool
        init(_ initial: Bool) { self.value = initial }
        func get() -> Bool { lock.lock(); defer { lock.unlock() }; return value }
        func set(_ next: Bool) { lock.lock(); value = next; lock.unlock() }
    }

    @Test("D123 save preserves unknown summary members and enforces prior-summary identity without rejecting unrelated metadata edits")
    func preservesUnknownSummaryMembersAndPriorSummaryIdentity() throws {
        let (root, folder, id, initial) = try makeRecordingMeeting()
        defer { try? FileManager.default.removeItem(at: root) }

        let digest = try #require(MeetingSummaryStore.transcriptDigest(for: initial))
        let firstRecord = MeetingSummaryRecord(
            markdown: "# Meeting Summary\n\n## Overview\nFirst summary.",
            modelId: "gemma-4-e4b-it-q4_k_m@" + String(repeating: "1", count: 64),
            promptVersion: "strict-v3-act",
            generatedAtUtc: "2026-12-16T10:00:00Z",
            transcriptDigest: digest
        )

        // Seed first summary with a nested unknown future field.
        try MeetingMetadataWriter(directory: folder, id: id).transaction { doc in
            var summary = firstRecord.dictionaryRepresentation
            summary["futureMeta"] = ["nested": ["flag": true, "count": 3]]
            doc["summary"] = summary
        }
        let snapshotWithFirst = try #require(LibraryScanner(root: root).meeting(at: folder))
        let revWithFirst = try #require(snapshotWithFirst.metadataRevision)

        // 1. Unrelated metadata edit (adding a note) while regenerating must NOT defeat the save.
        try MeetingMetadataWriter(directory: folder, id: id).transaction { doc in
            doc["notes"] = [["atMs": 200, "text": "Unrelated note"]]
        }
        let revAfterNote = try #require(LibraryScanner(root: root).meeting(at: folder)?.metadataRevision)
        #expect(revAfterNote == revWithFirst + 1)

        let secondRecord = MeetingSummaryRecord(
            markdown: "# Meeting Summary\n\n## Overview\nSecond summary.",
            modelId: "gemma-4-e4b-it-q4_k_m@" + String(repeating: "2", count: 64),
            promptVersion: "strict-v3-act",
            generatedAtUtc: "2026-12-16T10:05:00Z",
            transcriptDigest: digest
        )
        let saveAfterNote = try MeetingSummaryStore.save(
            secondRecord,
            for: snapshotWithFirst,
            expectedRevision: revWithFirst
        )
        #expect(saveAfterNote.saved == true)
        #expect(saveAfterNote.expectedRevisionMatched == false)
        #expect(saveAfterNote.revision == revAfterNote + 1)

        // Verify note, updated summary, and unknown nested future field all survived.
        let rawAfterSecond = try JSONParser.parse(Data(contentsOf: folder.appendingPathComponent("meeting.json")))
        #expect(rawAfterSecond["revision"]?.int == Int(revAfterNote + 1))
        #expect(rawAfterSecond["summary"]?["futureMeta"]?["nested"]?["flag"] == .bool(true))
        #expect(rawAfterSecond["summary"]?["futureMeta"]?["nested"]?["count"]?.int == 3)
        let reloaded = try #require(LibraryScanner(root: root).meeting(at: folder))
        #expect(reloaded.notes.map(\.text) == ["Unrelated note"])
        #expect(reloaded.summaryRecord == secondRecord)

        // 2. Stale regeneration still expecting `firstRecord` is rejected even though transcript digest matches!
        let staleRecord = MeetingSummaryRecord(
            markdown: "# Meeting Summary\n\n## Overview\nStale summary that must not overwrite.",
            modelId: "gemma-4-e4b-it-q4_k_m@" + String(repeating: "3", count: 64),
            promptVersion: "strict-v3-act",
            generatedAtUtc: "2026-12-16T10:06:00Z",
            transcriptDigest: digest
        )
        let staleResult = try MeetingSummaryStore.save(
            staleRecord,
            for: snapshotWithFirst
        )
        #expect(staleResult.saved == false)
        #expect(staleResult.revision == nil)
        #expect(try MeetingSummaryStore.read(in: folder) == secondRecord)
        let revAfterStale = try #require(LibraryScanner(root: root).meeting(at: folder)?.metadataRevision)
        #expect(revAfterStale == revAfterNote + 1)

        // 3. Stale first-time run (snapshot with summaryRecord == nil) is also rejected once a summary for the same transcript exists.
        let staleFirstRun = try MeetingSummaryStore.save(
            staleRecord,
            for: initial
        )
        #expect(staleFirstRun.saved == false)
        #expect(try MeetingSummaryStore.read(in: folder) == secondRecord)

        // 4. Saving an identical summary leaves revision untouched and reports the current revision accurately.
        let unchangedResult = try MeetingSummaryStore.save(
            secondRecord,
            for: reloaded,
            expectedRevision: revAfterStale
        )
        #expect(unchangedResult.saved == true)
        #expect(unchangedResult.revision == revAfterStale)
        #expect(try #require(LibraryScanner(root: root).meeting(at: folder)).metadataRevision == revAfterStale)
    }

    @Test("Cancellation and ownership loss while blocked on writer lock prevent stale summary and title writes (deterministic, no sleeps)")
    func blockedWriterLockRechecksCancellationAndOwnership() async throws {
        let (root, folder, _, meeting) = try makeRecordingMeeting()
        defer { try? FileManager.default.removeItem(at: root) }

        let digest = try #require(MeetingSummaryStore.transcriptDigest(for: meeting))
        let revBefore = try #require(meeting.metadataRevision)
        let record = MeetingSummaryRecord(
            markdown: "# Meeting Summary\n\n## Overview\nMust never persist after cancel.",
            modelId: "gemma-4-e4b-it-q4_k_m@" + String(repeating: "9", count: 64),
            promptVersion: "strict-v3-act",
            generatedAtUtc: "2026-12-16T12:00:00Z",
            transcriptDigest: digest
        )

        // Hold the directory exclusive lock so detached saves deterministically block on flock.
        let lockFD = open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        #expect(lockFD >= 0)
        defer {
            if lockFD >= 0 {
                _ = flock(lockFD, LOCK_UN)
                Darwin.close(lockFD)
            }
        }
        #expect(flock(lockFD, LOCK_EX) == 0)

        let summaryOwned = AtomicFlag(true)
        let titleOwned = AtomicFlag(true)
        let (summaryPreLockStream, summaryPreLockCont) = AsyncStream<Void>.makeStream()
        let (titlePreLockStream, titlePreLockCont) = AsyncStream<Void>.makeStream()
        let summarySignalled = AtomicFlag(false)
        let titleSignalled = AtomicFlag(false)

        let summaryTask = Task.detached(priority: .utility) {
            try MeetingSummaryStore.save(
                record,
                for: meeting,
                shouldCommit: {
                    if !summarySignalled.get() {
                        summarySignalled.set(true)
                        summaryPreLockCont.yield(())
                        summaryPreLockCont.finish()
                    }
                    return summaryOwned.get()
                }
            )
        }

        let titleTask = Task.detached(priority: .utility) {
            try GeneratedTitle.commit(
                "Must Never Persist Title",
                stage: .instant,
                for: meeting,
                shouldCommit: {
                    if !titleSignalled.get() {
                        titleSignalled.set(true)
                        titlePreLockCont.yield(())
                        titlePreLockCont.finish()
                    }
                    return titleOwned.get()
                }
            )
        }

        var sIter = summaryPreLockStream.makeAsyncIterator()
        _ = await sIter.next()
        var tIter = titlePreLockStream.makeAsyncIterator()
        _ = await tIter.next()

        // Cancel and revoke ownership while both writers are blocked on flock, then release the lock.
        summaryOwned.set(false)
        titleOwned.set(false)
        summaryTask.cancel()
        titleTask.cancel()
        #expect(flock(lockFD, LOCK_UN) == 0)

        await #expect(throws: CancellationError.self) {
            _ = try await summaryTask.value
        }
        let committedTitleRev = try await titleTask.value
        #expect(committedTitleRev == nil)

        let after = try #require(LibraryScanner(root: root).meeting(at: folder))
        #expect(after.summaryRecord == nil)
        #expect(after.titleIsUntitled == true)
        #expect(after.metadataRevision == revBefore)
    }

    @Test("Canonical speaker-label policy produces locale-independent digests and preserves background-speaker privacy")
    func canonicalSpeakerLabelsAreLocaleIndependentAndRespectBackgroundPrivacy() throws {
        let (root, folder, _, meeting) = try makeRecordingMeeting(
            speakers: [
                ["id": "spk-1", "name": NSNull(), "provenance": "unnamed", "colourIndex": 0],
                ["id": "spk-2", "name": NSNull(), "provenance": "unnamed", "colourIndex": 1, "background": true],
                ["id": "spk-3", "name": "Elena", "provenance": "user", "colourIndex": 2],
            ],
            words: [
                ["speaker": "spk-1", "startMs": 0, "endMs": 400, "text": "Reviewing Q4 roadmap."],
                ["speaker": "spk-2", "startMs": 500, "endMs": 900, "text": "Private hallway chatter."],
                ["speaker": "spk-3", "startMs": 1000, "endMs": 1500, "text": "Ship on Tuesday."],
            ]
        )
        defer { try? FileManager.default.removeItem(at: root) }

        let textEN = MeetingSummaryStore.transcriptText(for: meeting, language: .en, locale: Locale(identifier: "en_US_POSIX"))
        let textIT = MeetingSummaryStore.transcriptText(for: meeting, language: .it, locale: Locale(identifier: "it_IT"))
        let textFR = MeetingSummaryStore.transcriptText(for: meeting, language: .fr, locale: Locale(identifier: "fr_FR"))
        let textAR = MeetingSummaryStore.transcriptText(for: meeting, language: .en, locale: Locale(identifier: "ar_EG"))

        #expect(textEN == textIT)
        #expect(textEN == textFR)
        #expect(textEN == textAR)
        #expect(textEN.contains("Speaker 1: Reviewing Q4 roadmap."))
        #expect(textEN.contains("Elena: Ship on Tuesday."))
        // Background speaker's words and label must never leak into model input transcript.
        #expect(!textEN.contains("Private hallway chatter"))
        #expect(!textEN.contains("Speaker 2"))

        let digestEN = try #require(MeetingSummaryStore.transcriptDigest(for: meeting, language: .en, locale: Locale(identifier: "en_US_POSIX")))
        let digestIT = try #require(MeetingSummaryStore.transcriptDigest(for: meeting, language: .it, locale: Locale(identifier: "it_IT")))
        let digestDefault = try #require(MeetingSummaryStore.transcriptDigest(for: meeting))
        #expect(digestEN == digestIT)
        #expect(digestEN == digestDefault)

        // Saving with Italian language/locale still matches under-lock confirmation and LibraryScanner reopen!
        let record = MeetingSummaryRecord(
            markdown: "# Meeting Summary\n\n## Overview\nQ4 roadmap review.",
            modelId: "gemma-4-e4b-it-q4_k_m@" + String(repeating: "e", count: 64),
            promptVersion: "strict-v3-act",
            generatedAtUtc: "2026-12-16T13:00:00Z",
            transcriptDigest: digestIT
        )
        #expect(try MeetingSummaryStore.save(record, for: meeting, language: .it, locale: Locale(identifier: "it_IT")).saved == true)
        let reopened = try #require(LibraryScanner(root: root).meeting(at: folder))
        #expect(reopened.summaryRecord == record)
        #expect(reopened.summaryMarkdown == record.markdown)
    }

    @Test("Default save enforces prior-summary snapshot identity for edits and first writes while allowing stale-prior refreshes")
    func defaultSaveEnforcesPriorIdentityAndAllowsStaleRefresh() throws {
        let (root, folder, _, initialSnapshot) = try makeRecordingMeeting()
        defer { try? FileManager.default.removeItem(at: root) }

        let digest1 = try #require(MeetingSummaryStore.transcriptDigest(for: initialSnapshot))
        let recordA = MeetingSummaryRecord(
            markdown: "# Meeting Summary\n\n## Overview\nSummary A.",
            modelId: "gemma-4-e4b-it-q4_k_m@" + String(repeating: "a", count: 64),
            promptVersion: "strict-v3-act",
            generatedAtUtc: "2026-12-16T14:00:00Z",
            transcriptDigest: digest1
        )
        let recordCompetingFirst = MeetingSummaryRecord(
            markdown: "# Meeting Summary\n\n## Overview\nCompeting first write.",
            modelId: "gemma-4-e4b-it-q4_k_m@" + String(repeating: "9", count: 64),
            promptVersion: "strict-v3-act",
            generatedAtUtc: "2026-12-16T14:00:30Z",
            transcriptDigest: digest1
        )

        // 1. Default save called twice from one first-write snapshot (summaryRecord == nil):
        //    first succeeds, second older call must not overwrite A.
        let firstWrite = try MeetingSummaryStore.save(recordA, for: initialSnapshot)
        #expect(firstWrite.saved == true)
        let competingFirstWrite = try MeetingSummaryStore.save(recordCompetingFirst, for: initialSnapshot)
        #expect(competingFirstWrite.saved == false)
        #expect(try MeetingSummaryStore.read(in: folder) == recordA)

        // 2. Default save called twice from one snapshot whose summaryRecord contains A:
        //    first writes B, second older call must not overwrite newer B.
        let snapshotWithA = try #require(LibraryScanner(root: root).meeting(at: folder))
        #expect(snapshotWithA.summaryRecord == recordA)
        let revWithA = try #require(snapshotWithA.metadataRevision)

        let recordB = MeetingSummaryRecord(
            markdown: "# Meeting Summary\n\n## Overview\nNewer summary B.",
            modelId: "gemma-4-e4b-it-q4_k_m@" + String(repeating: "b", count: 64),
            promptVersion: "strict-v3-act",
            generatedAtUtc: "2026-12-16T14:05:00Z",
            transcriptDigest: digest1
        )
        let recordOlder = MeetingSummaryRecord(
            markdown: "# Meeting Summary\n\n## Overview\nOlder stale regeneration.",
            modelId: "gemma-4-e4b-it-q4_k_m@" + String(repeating: "c", count: 64),
            promptVersion: "strict-v3-act",
            generatedAtUtc: "2026-12-16T14:04:00Z",
            transcriptDigest: digest1
        )
        let saveB = try MeetingSummaryStore.save(recordB, for: snapshotWithA)
        #expect(saveB.saved == true)
        #expect(saveB.expectedRevisionMatched == true)
        #expect(saveB.revision == revWithA + 1)

        let saveOlder = try MeetingSummaryStore.save(recordOlder, for: snapshotWithA)
        #expect(saveOlder.saved == false)
        #expect(saveOlder.revision == nil)
        #expect(try MeetingSummaryStore.read(in: folder) == recordB)
        #expect(try #require(LibraryScanner(root: root).meeting(at: folder)).metadataRevision == revWithA + 1)

        // 3. Legitimate refresh when the on-disk prior record (B) is stale for the updated transcript:
        //    hiding Bob changes the digest so LibraryScanner sets summaryRecord == nil while meeting.json
        //    still holds stale B. Default save for the new transcript digest MUST succeed!
        let beforeHide = try #require(LibraryScanner(root: root).meeting(at: folder))
        try SpeakerEdits.apply(.batch([.init(speaker: "spk-2", background: true)]), to: beforeHide, roots: [root])
        let staleSnapshot = try #require(LibraryScanner(root: root).meeting(at: folder))
        #expect(staleSnapshot.summaryRecord == nil)
        #expect(try MeetingSummaryStore.read(in: folder) == recordB)

        let digest2 = try #require(MeetingSummaryStore.transcriptDigest(for: staleSnapshot))
        #expect(digest2 != digest1)
        let freshRecord = MeetingSummaryRecord(
            markdown: "# Meeting Summary\n\n## Overview\nRefreshed summary for updated transcript.",
            modelId: "gemma-4-e4b-it-q4_k_m@" + String(repeating: "d", count: 64),
            promptVersion: "strict-v3-act",
            generatedAtUtc: "2026-12-16T14:10:00Z",
            transcriptDigest: digest2
        )
        let refreshResult = try MeetingSummaryStore.save(freshRecord, for: staleSnapshot)
        #expect(refreshResult.saved == true)
        #expect(try MeetingSummaryStore.read(in: folder) == freshRecord)
        #expect(try #require(LibraryScanner(root: root).meeting(at: folder)).summaryRecord == freshRecord)
    }

    @Test("Schema-valid long modelId/promptVersion scan and edit cleanly; unusable summary does not reject meeting")
    func longSummaryIdentifiersAndIsolatedUnusableSummaryValidation() throws {
        let (root, folder, id, initial) = try makeRecordingMeeting(
            metadataTitle: "Architecture Review",
            titleSource: "user"
        )
        defer { try? FileManager.default.removeItem(at: root) }

        let digest = try #require(MeetingSummaryStore.transcriptDigest(for: initial))

        let longModelID = "custom-platform-model-" + String(repeating: "m", count: 300)
        let longPromptVersion = "custom-prompt-version-" + String(repeating: "p", count: 90)
        let longRecord = MeetingSummaryRecord(
            markdown: "# Meeting Summary\n\n## Overview\nCross-platform summary.",
            modelId: longModelID,
            promptVersion: longPromptVersion,
            generatedAtUtc: "2026-12-16T15:00:00Z",
            transcriptDigest: digest
        )
        #expect(longRecord.isValid == true)

        let saveResult = try MeetingSummaryStore.save(longRecord, for: initial)
        #expect(saveResult.saved == true)

        let scanned = try #require(LibraryScanner(root: root).meeting(at: folder))
        #expect(!scanned.issues.contains(.invalidMetadata))
        #expect(scanned.summaryRecord == longRecord)
        #expect(scanned.summaryMarkdown == longRecord.markdown)

        // Editing unrelated metadata (e.g. speaker name) succeeds with long valid summary identifiers present.
        try SpeakerEdits.apply(.name(speaker: "spk-1", value: "Alice"), to: scanned, roots: [root])
        let afterEdit = try #require(LibraryScanner(root: root).meeting(at: folder))
        #expect(!afterEdit.issues.contains(.invalidMetadata))
        #expect(afterEdit.speaker(for: "spk-1")?.name == "Alice")

        // Unusable summary that passes JSON schema regex (e.g., invalid calendar day Feb 31)
        // must be isolated rather than rejecting the entire meeting or blocking metadata edits.
        try MeetingMetadataWriter(directory: folder, id: id).transaction { doc in
            doc["summary"] = [
                "markdown": "# Meeting Summary\n\n## Overview\nBad date.",
                "modelId": longModelID,
                "promptVersion": longPromptVersion,
                "generatedAtUtc": "2026-02-31T00:00:00Z",
                "transcriptDigest": digest,
            ] as [String: Any]
        }
        let withBadSummary = try #require(LibraryScanner(root: root).meeting(at: folder))
        #expect(!withBadSummary.issues.contains(.invalidMetadata))
        #expect(withBadSummary.title == "Architecture Review")
        #expect(withBadSummary.speaker(for: "spk-1")?.name == "Alice")
        #expect(withBadSummary.summaryRecord == nil)

        // Metadata edits still work on a meeting containing an unusable summary.
        try SpeakerEdits.apply(.name(speaker: "spk-2", value: "Bob"), to: withBadSummary, roots: [root])
        let afterSecondEdit = try #require(LibraryScanner(root: root).meeting(at: folder))
        #expect(!afterSecondEdit.issues.contains(.invalidMetadata))
        #expect(afterSecondEdit.speaker(for: "spk-2")?.name == "Bob")
    }

    @Test("Ownership revocation after temporary-file fsync and before renameat blocks summary and title commits")
    func ownershipRevocationAfterTempSyncBlocksReplacementForSummaryAndTitle() async throws {
        let (root, folder, _, meeting) = try makeRecordingMeeting()
        defer { try? FileManager.default.removeItem(at: root) }

        let digest = try #require(MeetingSummaryStore.transcriptDigest(for: meeting))
        let revBefore = try #require(meeting.metadataRevision)
        let cancelledSummary = MeetingSummaryRecord(
            markdown: "# Meeting Summary\n\n## Overview\nCancelled right before renameat.",
            modelId: "gemma-4-e4b-it-q4_k_m@" + String(repeating: "7", count: 64),
            promptVersion: "strict-v3-act",
            generatedAtUtc: "2026-12-16T16:00:00Z",
            transcriptDigest: digest
        )

        // 1. Summary write: pause right after temp-file fsync and revoke ownership before renameat.
        let summaryOwned = AtomicFlag(true)
        let (summaryReachedStream, summaryReachedCont) = AsyncStream<Void>.makeStream()
        let summaryRelease = DispatchSemaphore(value: 0)
        let summaryTask = Task.detached(priority: .utility) {
            try MeetingSummaryStore.save(
                cancelledSummary,
                for: meeting,
                shouldCommit: { summaryOwned.get() },
                beforeReplaceHook: {
                    summaryReachedCont.yield(())
                    summaryReachedCont.finish()
                    summaryRelease.wait()
                }
            )
        }
        var summaryIter = summaryReachedStream.makeAsyncIterator()
        _ = await summaryIter.next()
        summaryOwned.set(false)
        summaryTask.cancel()
        summaryRelease.signal()

        do {
            _ = try await summaryTask.value
            Issue.record("Expected cancelled summary save to throw CancellationError at beforeReplace")
        } catch is CancellationError {
            // Expected.
        }
        #expect(try MeetingSummaryStore.read(in: folder) == nil)
        #expect(try #require(LibraryScanner(root: root).meeting(at: folder)).metadataRevision == revBefore)

        // 2. Title write: pause right after temp-file fsync and revoke ownership before renameat.
        let titleOwned = AtomicFlag(true)
        let (titleReachedStream, titleReachedCont) = AsyncStream<Void>.makeStream()
        let titleRelease = DispatchSemaphore(value: 0)
        let titleTask = Task.detached(priority: .utility) {
            try GeneratedTitle.commit(
                "Cancelled Title Before Rename",
                stage: .instant,
                for: meeting,
                shouldCommit: { titleOwned.get() },
                beforeReplaceHook: {
                    titleReachedCont.yield(())
                    titleReachedCont.finish()
                    titleRelease.wait()
                }
            )
        }
        var titleIter = titleReachedStream.makeAsyncIterator()
        _ = await titleIter.next()
        titleOwned.set(false)
        titleTask.cancel()
        titleRelease.signal()

        let titleResult = try await titleTask.value
        #expect(titleResult == nil)
        let afterTitleAbort = try #require(LibraryScanner(root: root).meeting(at: folder))
        #expect(afterTitleAbort.titleIsUntitled == true)
        #expect(afterTitleAbort.metadataRevision == revBefore)

        // Verify no leftover temp files remain and a replacement run's summary save succeeds cleanly.
        let entries = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        #expect(!entries.contains { $0.hasPrefix(".meeting-") && $0.hasSuffix(".tmp") })

        let replacementSummary = MeetingSummaryRecord(
            markdown: "# Meeting Summary\n\n## Overview\nReplacement run succeeded.",
            modelId: "gemma-4-e4b-it-q4_k_m@" + String(repeating: "8", count: 64),
            promptVersion: "strict-v3-act",
            generatedAtUtc: "2026-12-16T16:05:00Z",
            transcriptDigest: digest
        )
        let replacementSave = try MeetingSummaryStore.save(replacementSummary, for: meeting)
        #expect(replacementSave.saved == true)
        #expect(try MeetingSummaryStore.read(in: folder) == replacementSummary)
    }
}
