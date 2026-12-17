// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Testing
@testable import ZirmetoLibrary

@Suite("MeetingSummaryStore persistence and auto-title protection")
struct MeetingSummaryStoreTests {
    private func makeMeetingFolder() throws -> (root: URL, folder: URL, id: UUID) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ZirmetoSummaryStoreTests-\(UUID().uuidString)", isDirectory: true)
        let id = UUID()
        let folder = root.appendingPathComponent("Recording-\(id.uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let sessionJSON = """
        {"version":1,"id":"\(id.uuidString.lowercased())","startedAt":"2026-12-15T06:00:00Z","finalized":true,"source":"macos","tracks":[]}
        """
        try Data(sessionJSON.utf8).write(to: folder.appendingPathComponent("session.json"))
        try MeetingMetadataWriter(directory: folder, id: id).createIfNeeded()
        return (root, folder, id)
    }

    @Test("Atomic save, read, LibraryScanner load, and remove round-trip")
    func summaryPersistenceRoundTrip() throws {
        let (root, folder, id) = try makeMeetingFolder()
        defer { try? FileManager.default.removeItem(at: root) }

        #expect(try MeetingSummaryStore.read(in: folder) == nil)

        let record = MeetingSummaryRecord(
            markdown: "# Meeting Summary\n\n## Overview\nSynced on macOS local LLM.",
            modelId: "gemma-4-e4b-it-q4_k_m-q8_0",
            promptVersion: "strict-v3",
            generatedAtUtc: "2026-12-15T06:30:00Z",
            transcriptDigest: String(repeating: "a", count: 64)
        )
        try MeetingSummaryStore.save(record, in: folder, id: id)

        let loaded = try MeetingSummaryStore.read(in: folder)
        #expect(loaded == record)

        let scanned = try LibraryScanner(root: root).scan().meetings
        let meeting = try #require(scanned.first { $0.id == id })
        #expect(meeting.summaryRecord == record)
        #expect(meeting.summaryMarkdown == record.markdown)
        #expect(meeting.titleSource == "meeting-window")

        try MeetingSummaryStore.remove(in: folder, id: id)
        #expect(try MeetingSummaryStore.read(in: folder) == nil)
    }

    @Test("applyAutomaticTitle updates meeting-window titles and NEVER overwrites user titles")
    func autoTitleRespectsUserTitleSource() throws {
        let (root, folder, id) = try makeMeetingFolder()
        defer { try? FileManager.default.removeItem(at: root) }

        // Stage 1: instant title applied when titleSource == "meeting-window"
        let appliedStage1 = try MeetingSummaryStore.applyAutomaticTitle("Draft Architecture Sync", in: folder, id: id)
        #expect(appliedStage1 == true)

        var meeting = try #require(try LibraryScanner(root: root).scan().meetings.first { $0.id == id })
        #expect(meeting.title == "Draft Architecture Sync")
        #expect(meeting.titleSource == "meeting-window")

        // Stage 2: refined title upgrades Stage 1 automatic title
        let appliedStage2 = try MeetingSummaryStore.applyAutomaticTitle("Metal KV Cache Architecture", in: folder, id: id)
        #expect(appliedStage2 == true)

        meeting = try #require(try LibraryScanner(root: root).scan().meetings.first { $0.id == id })
        #expect(meeting.title == "Metal KV Cache Architecture")
        #expect(meeting.titleSource == "meeting-window")

        // User edits the title -> titleSource becomes "user"
        try MeetingRename.apply("My Custom Board Review", to: meeting)
        meeting = try #require(try LibraryScanner(root: root).scan().meetings.first { $0.id == id })
        #expect(meeting.title == "My Custom Board Review")
        #expect(meeting.titleSource == "user")
        let revBefore = meeting.metadataRevision

        // Subsequent automatic title attempts MUST be rejected without bumping revision
        let overwritten = try MeetingSummaryStore.applyAutomaticTitle("Automated Overwrite Attempt", in: folder, id: id)
        #expect(overwritten == false)

        meeting = try #require(try LibraryScanner(root: root).scan().meetings.first { $0.id == id })
        #expect(meeting.title == "My Custom Board Review")
        #expect(meeting.titleSource == "user")
        #expect(meeting.metadataRevision == revBefore)
    }

    @Test("Invalid summary records and mismatched folder IDs are rejected")
    func rejectsInvalidRecordsAndFolderMismatch() throws {
        let (root, folder, id) = try makeMeetingFolder()
        defer { try? FileManager.default.removeItem(at: root) }

        let invalidDigest = MeetingSummaryRecord(
            markdown: "# Meeting Summary\n\n## Overview\nTest.",
            modelId: "gemma-4-e4b",
            promptVersion: "strict-v3",
            generatedAtUtc: "2026-12-15T06:30:00Z",
            transcriptDigest: "not-a-sha256"
        )
        #expect(throws: MeetingSummaryStoreError.invalidRecord) {
            try MeetingSummaryStore.save(invalidDigest, in: folder, id: id)
        }

        let valid = MeetingSummaryRecord(
            markdown: "# Meeting Summary\n\n## Overview\nTest.",
            modelId: "gemma-4-e4b",
            promptVersion: "strict-v3",
            generatedAtUtc: "2026-12-15T06:30:00Z",
            transcriptDigest: String(repeating: "b", count: 64)
        )
        #expect(throws: MeetingSummaryStoreError.invalidFolder) {
            try MeetingSummaryStore.save(valid, in: folder, id: UUID())
        }
    }
}
