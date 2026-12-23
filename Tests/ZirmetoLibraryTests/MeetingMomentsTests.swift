// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Testing
@testable import ZirmetoKit
@testable import ZirmetoLibrary
import ZirmetoRecording

@Suite struct MeetingMomentsTests {
    private struct MarkMomentVectors: Decodable {
        struct RawMoment: Decodable, Equatable {
            let id: String?
            let atMs: Int64
            let label: String?
        }
        struct MarkCase: Decodable {
            let name: String
            let existing: [RawMoment]
            let insert: RawMoment
            let expectedAdded: Bool
            let expectedMoments: [RawMoment]
        }
        struct NormalizationCase: Decodable {
            let name: String
            let input: RawMoment
            let expectedLabel: String?
            let requiresIdAssignmentOnWrite: Bool
        }
        struct RemoveCase: Decodable {
            let name: String
            let existing: [RawMoment]
            let removeId: String
            let expectedMoments: [RawMoment]
        }
        let dedupeWindowMs: Int64
        let markCases: [MarkCase]
        let readerNormalizationCases: [NormalizationCase]
        let removeCases: [RemoveCase]
    }

    private func loadVectors() throws -> MarkMomentVectors {
        let url = try #require(Bundle.module.url(forResource: "mark-moment", withExtension: "json", subdirectory: "Golden/round-trip"))
        return try JSONDecoder().decode(MarkMomentVectors.self, from: Data(contentsOf: url))
    }

    @Test func sharedMarkMomentVectorsPass() throws {
        let vectors = try loadVectors()
        #expect(vectors.dedupeWindowMs == MeetingMoments.dedupeWindowMs)

        for testCase in vectors.markCases {
            let existing = testCase.existing.map { MeetingMoment(id: $0.id ?? "", atMs: $0.atMs, label: $0.label) }
            let result = MeetingMoments.mark(
                in: existing,
                atMs: testCase.insert.atMs,
                id: testCase.insert.id ?? "fallback",
                label: testCase.insert.label
            )
            #expect(result.added == testCase.expectedAdded, "markCase \(testCase.name): added mismatch")
            let expected = testCase.expectedMoments.map { MeetingMoment(id: $0.id ?? "", atMs: $0.atMs, label: $0.label) }
            #expect(result.moments == expected, "markCase \(testCase.name): moments mismatch")
        }

        for testCase in vectors.readerNormalizationCases {
            let normalized = MeetingMoments.normalizedLabel(testCase.input.label)
            #expect(normalized == testCase.expectedLabel, "normalizationCase \(testCase.name)")
            var obj: [(String, JSON)] = [("atMs", .number(String(testCase.input.atMs)))]
            if let id = testCase.input.id { obj.append(("id", .string(id))) }
            if let label = testCase.input.label { obj.append(("label", .string(label))) }
            var assignedCount = 0
            let written = MeetingMoments.normalizedJSONArray([.object(obj)], makeID: {
                assignedCount += 1
                return "90000000-0000-4000-8000-000000000001"
            })
            #expect(written.count == 1)
            #expect((assignedCount > 0) == testCase.requiresIdAssignmentOnWrite, "normalizationCase \(testCase.name): id assignment")
            #expect(written[0]["id"]?.string?.isEmpty == false)
            #expect(written[0]["label"]?.string == testCase.expectedLabel)
        }

        for testCase in vectors.removeCases {
            let existing = testCase.existing.map { MeetingMoment(id: $0.id ?? "", atMs: $0.atMs, label: $0.label) }
            let remaining = MeetingMoments.remove(id: testCase.removeId, from: existing)
            let expected = testCase.expectedMoments.map { MeetingMoment(id: $0.id ?? "", atMs: $0.atMs, label: $0.label) }
            #expect(remaining == expected, "removeCase \(testCase.name)")
        }
    }

    @Test func persistencePreservesUnknownFieldsDedupesWithoutRevisionBumpAndCleansAbsence() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("MomentsPersist-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let session = try RecordingSession(parent: root, title: "Design sync", source: "macos")
        try session.addTrack(id: "mic", label: "Me", kind: "microphone", sampleRate: 16000, channels: 1)
        try session.appendNative(id: "mic", pcm: Data(repeating: 1, count: 16000), offsetMs: 0)
        try session.finish()

        // Seed a legacy moment with missing id, placeholder label, and unknown futureMeta.
        try MeetingMetadataWriter(directory: session.directory, id: session.manifest.id).transaction { doc in
            doc["moments"] = [
                ["atMs": 5000, "label": "Moment at 0:05", "futureMeta": ["origin": "legacy"]]
            ]
        }

        let initial = try #require(LibraryScanner(root: root).meeting(at: session.directory))
        #expect(initial.moments.count == 1)
        #expect(initial.moments[0].atMs == 5000)
        #expect(initial.moments[0].label == nil)
        let revBeforeDedupe = initial.metadataRevision

        // Within 1 s (999 ms) -> deduped, no revision bump.
        let deduped = try MeetingMoments.mark(atMs: 5999, in: session.directory, id: session.manifest.id)
        #expect(!deduped.added)
        let afterDedupe = try #require(LibraryScanner(root: root).meeting(at: session.directory))
        #expect(afterDedupe.metadataRevision == revBeforeDedupe)

        // At 1000 ms distance -> accepted, sorted ascending, missing id assigned, placeholder stripped, futureMeta kept.
        let added = try MeetingMoments.mark(
            atMs: 4000,
            in: session.directory,
            id: session.manifest.id,
            momentID: "20000000-0000-4000-8000-000000000004",
            makeID: { "20000000-0000-4000-8000-000000000005" }
        )
        #expect(added.added)
        #expect(added.moments.map(\.atMs) == [4000, 5000])

        let rawJSON = try JSONParser.parse(Data(contentsOf: session.directory.appendingPathComponent("meeting.json")))
        let rawMoments = try #require(rawJSON["moments"]?.array)
        #expect(rawMoments.count == 2)
        #expect(rawMoments[0]["id"]?.string == "20000000-0000-4000-8000-000000000004")
        #expect(rawMoments[0]["label"] == nil)
        #expect(rawMoments[1]["id"]?.string == "20000000-0000-4000-8000-000000000005")
        #expect(rawMoments[1]["label"] == nil)
        #expect(rawMoments[1]["futureMeta"]?["origin"]?.string == "legacy")

        // Remove both -> moments key is removed (absence preserved).
        _ = try MeetingMoments.remove(momentID: "20000000-0000-4000-8000-000000000004", in: session.directory, id: session.manifest.id)
        let remaining = try MeetingMoments.remove(momentID: "20000000-0000-4000-8000-000000000005", in: session.directory, id: session.manifest.id)
        #expect(remaining.isEmpty)
        let finalJSON = try JSONParser.parse(Data(contentsOf: session.directory.appendingPathComponent("meeting.json")))
        #expect(finalJSON["moments"] == nil)
    }

    @Test func removingScannerReturnedLegacyMomentWithoutIDsRemovesEntryAndPersistsUUIDs() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("MomentsLegacyRemove-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let session = try RecordingSession(parent: root, title: "Legacy marks", source: "macos")
        try session.addTrack(id: "mic", label: "Me", kind: "microphone", sampleRate: 16000, channels: 1)
        try session.appendNative(id: "mic", pcm: Data(repeating: 1, count: 16000), offsetMs: 0)
        try session.finish()

        // Seed two unsorted legacy moments with no IDs, before any write normalizes them.
        try MeetingMetadataWriter(directory: session.directory, id: session.manifest.id).transaction { doc in
            doc["moments"] = [
                ["atMs": 9000, "label": "Keep me", "futureMeta": ["origin": "legacy-keep"]],
                ["atMs": 5000, "label": "Moment at 0:05"],
            ]
        }

        let scanned = try #require(LibraryScanner(root: root).meeting(at: session.directory))
        #expect(scanned.moments.map(\.atMs) == [5000, 9000])
        #expect(scanned.moments[0].id == "missing-1-5000")
        #expect(scanned.moments[1].id == "missing-0-9000")

        // Removing the scanner-returned synthetic ID removes that entry and assigns a UUID to the remaining one.
        let remaining = try MeetingMoments.remove(
            momentID: scanned.moments[0].id,
            in: session.directory,
            id: session.manifest.id,
            makeID: { "30000000-0000-4000-8000-000000000009" }
        )
        #expect(remaining.count == 1)
        #expect(remaining[0] == MeetingMoment(id: "30000000-0000-4000-8000-000000000009", atMs: 9000, label: "Keep me"))

        let afterFirstRemove = try JSONParser.parse(Data(contentsOf: session.directory.appendingPathComponent("meeting.json")))
        let persisted = try #require(afterFirstRemove["moments"]?.array)
        #expect(persisted.count == 1)
        #expect(persisted[0]["id"]?.string == "30000000-0000-4000-8000-000000000009")
        #expect(persisted[0]["atMs"]?.int == 9000)
        #expect(persisted[0]["label"]?.string == "Keep me")
        #expect(persisted[0]["futureMeta"]?["origin"]?.string == "legacy-keep")

        // Removing a sole legacy moment (no prior normalization) removes the moments key cleanly.
        try MeetingMetadataWriter(directory: session.directory, id: session.manifest.id).transaction { doc in
            doc["moments"] = [["atMs": 5000]]
        }
        let soleScanned = try #require(LibraryScanner(root: root).meeting(at: session.directory))
        #expect(soleScanned.moments.map(\.id) == ["missing-0-5000"])
        let afterSoleRemove = try MeetingMoments.remove(momentID: soleScanned.moments[0].id, in: session.directory, id: session.manifest.id)
        #expect(afterSoleRemove.isEmpty)
        let finalJSON = try JSONParser.parse(Data(contentsOf: session.directory.appendingPathComponent("meeting.json")))
        #expect(finalJSON["moments"] == nil)
    }

    @Test func previewIndexHandlesUnsortedTurnsZeroDurationAndPositionZero() {
        let items: [LibraryTranscriptItem] = [
            // Out-of-order canonical items + zero-duration item at 0
            .init(speaker: "spk-2", startMs: 5000, endMs: 5600, text: "Later"),
            .init(speaker: "spk-2", startMs: 5600, endMs: 6200, text: "words"),
            .init(speaker: "spk-1", startMs: 0, endMs: 0, text: "Silent"),
            .init(speaker: "spk-1", startMs: 200, endMs: 700, text: "Opening"),
            .init(speaker: "spk-1", startMs: 700, endMs: 1200, text: "line"),
        ]
        let turns = MeetingPresentation.turns(items)
        let names = ["spk-1": "Speaker 1", "spk-2": "Sam"]
        let index = MeetingMoments.PreviewIndex(turns: turns, names: names)

        // Position 0 picks the first audible word (ignores zero-duration item).
        let atZero = index.preview(for: MeetingMoment(id: "m0", atMs: 0))
        #expect(atZero?.speaker == "Speaker 1")
        #expect(atZero?.text == "Opening line")

        // Position inside second turn picks that speaker and words.
        let atFive = index.preview(for: MeetingMoment(id: "m1", atMs: 5100))
        #expect(atFive?.speaker == "Sam")
        #expect(atFive?.text == "Later words")

        // User-authored label takes precedence; legacy placeholder does not.
        let labeled = index.preview(for: MeetingMoment(id: "m2", atMs: 5100, label: "Key decision"))
        #expect(labeled?.speaker == nil)
        #expect(labeled?.text == "Key decision")

        let legacyPlaceholder = index.preview(for: MeetingMoment(id: "m3", atMs: 5100, label: "Marked moment"))
        #expect(legacyPlaceholder?.speaker == "Sam")
        #expect(legacyPlaceholder?.text == "Later words")
    }

    @Test func markdownExportExcludesMarkedMomentsAndKeepsLegacyNotes() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("MomentsMD-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let session = try RecordingSession(parent: root, title: "Design review", source: "macos")
        try session.addTrack(id: "mic", label: "Me", kind: "microphone", sampleRate: 16000, channels: 1)
        try session.appendNative(id: "mic", pcm: Data(repeating: 1, count: 16000), offsetMs: 0)
        try session.finish()
        try JSONSerialization.data(withJSONObject: [
            "language": "en",
            "items": [
                ["speaker": "spk-1", "startMs": 0, "endMs": 500, "text": "Hello"],
                ["speaker": "spk-1", "startMs": 500, "endMs": 1000, "text": "world"],
            ]
        ], options: [.sortedKeys]).write(to: session.directory.appendingPathComponent("transcript.json"))
        try MeetingMetadataWriter(directory: session.directory, id: session.manifest.id).transaction { doc in
            doc["transcript"] = ["status": "done", "reference": ["kind": "sidecar", "file": "transcript.json", "format": "cassini.words.v1"]]
            doc["speakers"] = [["id": "spk-1", "name": "Sam", "provenance": "user", "colourIndex": 0]]
            doc["notes"] = [["atMs": 2000, "text": "Legacy note stays in gocassini.com"]]
            doc["moments"] = [["id": "10000000-0000-4000-8000-000000000001", "atMs": 0, "label": "Secret moment label"]]
        }

        let meeting = try #require(LibraryScanner(root: root).meeting(at: session.directory))
        #expect(meeting.moments.count == 1)
        let markdown = MeetingMarkdown.render(meeting, timeZone: TimeZone(secondsFromGMT: 0)!, locale: Locale(identifier: "en_GB"), language: .en)
        #expect(markdown.contains("Legacy note stays in gocassini.com"))
        #expect(!markdown.contains("Secret moment label"))
        #expect(!markdown.contains("Marked moment"))
    }
}
