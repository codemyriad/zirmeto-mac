// SPDX-License-Identifier: GPL-3.0-or-later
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
}
