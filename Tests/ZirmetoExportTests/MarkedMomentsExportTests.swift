// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Testing
@testable import ZirmetoKit
import ZirmetoLibrary
import ZirmetoRecording
@testable import ZirmetoExport

@Suite struct MarkedMomentsExportTests {
    private func fixtureURL(_ name: String, ext: String) throws -> URL {
        try #require(Bundle.module.url(forResource: name, withExtension: ext, subdirectory: "Fixtures/round-trip"))
    }

    @Test func markedMomentsOpusVectorImportsPresentsAndExportsInMeetingNamespace() throws {
        let opusURL = try fixtureURL("marked-moments", ext: "opus")
        let expectedURL = try fixtureURL("marked-moments.expected", ext: "json")
        let expected = try JSONParser.parse(Data(contentsOf: expectedURL))

        // External read-only presentation exposes all 3 moments sorted ascending.
        let externalFile = try ZirmetoReader.read(contentsOf: opusURL)
        #expect(externalFile.state == .ok)
        let externalMeeting = MeetingPresentation.external(externalFile, url: opusURL)
        #expect(externalMeeting.moments.map(\.atMs) == [0, 4500, 14000])
        #expect(externalMeeting.moments.map(\.label) == ["Kickoff", nil, "Action item"])

        // Library import persists moments in meeting.json, preserves futureMeta & legacy notes.
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("MomentsVector-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let imported = try LibraryImport.copy(opusURL, into: root)
        #expect(imported.moments.map(\.atMs) == [0, 4500, 14000])
        #expect(imported.moments.map(\.id) == [
            "10000000-0000-4000-8000-000000000001",
            "10000000-0000-4000-8000-000000000002",
            "10000000-0000-4000-8000-000000000003",
        ])
        #expect(imported.notes.count == 1)
        #expect(imported.notes[0].text == "Legacy note stays in gocassini.com")

        let stored = try JSONParser.parse(Data(contentsOf: imported.folder.appendingPathComponent("meeting.json")))
        let storedMoments = try #require(stored["moments"]?.array)
        #expect(storedMoments.count == 3)
        #expect(storedMoments[2]["futureMeta"]?["source"]?.string == "ios")
        let expectedMoments = try #require(expected["rebuiltMeetingJson"]?["moments"]?.array)
        let storedObj = try JSONSerialization.jsonObject(with: try JSON.array(storedMoments).encoded()) as? NSArray
        let expectedObj = try JSONSerialization.jsonObject(with: try JSON.array(expectedMoments).encoded()) as? NSArray
        #expect(storedObj?.isEqual(to: expectedObj as Any) == true)

        // CodemyriadNamespace.make places moments in meeting.moments, never in passthrough.
        let ns = try #require(try CodemyriadNamespace.make(
            imported,
            stored: stored,
            dateTag: nil,
            originalTitle: imported.title,
            now: Date(timeIntervalSince1970: 1_796_724_000),
            zone: TimeZone(secondsFromGMT: 0)!
        ))
        #expect(ns["meeting"]?["moments"]?.array == storedMoments)
        #expect(ns["passthrough"]?["moments"] == nil)

        // Markdown export keeps marked moments out while keeping legacy notes.
        let md = MeetingMarkdown.render(imported, timeZone: TimeZone(secondsFromGMT: 0)!, locale: Locale(identifier: "en_GB"), language: .en)
        #expect(!md.contains("Kickoff"))
        #expect(!md.contains("Action item"))
        #expect(md.contains("Legacy note stays in gocassini.com"))
    }

    @Test func preD116PassthroughMomentsVectorMigratesToMeetingMomentsOnWrite() throws {
        let opusURL = try fixtureURL("marked-moments-passthrough", ext: "opus")
        let file = try ZirmetoReader.read(contentsOf: opusURL)
        #expect(file.state == .ok)
        let originalNS = try #require(file.manifest?.raw["x"]?["codemyriad.io"])
        #expect(originalNS["meeting"]?["moments"] == nil)
        #expect(originalNS["passthrough"]?["moments"]?.array?.count == 3)

        // External presentation reads passthrough.moments and normalizes legacy placeholder label.
        let externalMeeting = MeetingPresentation.external(file, url: opusURL)
        #expect(externalMeeting.moments.map(\.atMs) == [1200, 6000, 12000])
        #expect(externalMeeting.moments.map(\.label) == [nil, nil, "Follow-up"])

        // Library import reads passthrough.moments, assigns UUID id, strips "Marked moment", preserves futureMeta.
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("MomentsPassthrough-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let imported = try LibraryImport.copy(opusURL, into: root)
        #expect(imported.moments.map(\.atMs) == [1200, 6000, 12000])
        #expect(imported.moments.map(\.label) == [nil, nil, "Follow-up"])
        #expect(UUID(uuidString: imported.moments[0].id) != nil)

        // Re-export merge migrates passthrough.moments -> meeting.moments and preserves passthrough.legacyAppKey.
        let merged = try CodemyriadNamespace.merged(originalNS, with: imported, originalNotes: nil)
        #expect(merged.namespace["passthrough"]?["moments"] == nil)
        #expect(merged.namespace["passthrough"]?["legacyAppKey"]?.int == 42)
        let migratedMoments = try #require(merged.namespace["meeting"]?["moments"]?.array)
        #expect(migratedMoments.count == 3)
        #expect(migratedMoments[0]["id"]?.string.flatMap(UUID.init(uuidString:)) != nil)
        #expect(migratedMoments[0]["futureMeta"]?["origin"]?.string == "legacy-ios")
        #expect(migratedMoments[1]["label"] == nil)
        #expect(migratedMoments[2]["label"]?.string == "Follow-up")
    }

    @Test func removingAllMomentsOnReceivedMeetingClearsMomentsOnReexport() throws {
        let opusURL = try fixtureURL("marked-moments", ext: "opus")
        let file = try ZirmetoReader.read(contentsOf: opusURL)
        let originalNS = try #require(file.manifest?.raw["x"]?["codemyriad.io"])

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("MomentsClear-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let imported = try LibraryImport.copy(opusURL, into: root)
        for moment in imported.moments {
            _ = try MeetingMoments.remove(momentID: moment.id, in: imported.folder, id: imported.id)
        }
        let reloaded = try #require(LibraryScanner(root: root).meeting(at: imported.folder))
        #expect(reloaded.moments.isEmpty)

        let merged = try CodemyriadNamespace.merged(originalNS, with: reloaded, originalNotes: file.manifest?.raw["x"]?["gocassini.com"]?["notes"])
        #expect(merged.namespace["meeting"]?["moments"] == nil)
        #expect(merged.namespace["passthrough"]?["moments"] == nil)
    }

    @Test func prePRImportedMeetingHydratesOriginalMomentsOnMarkAndReexportWhilePreservingExplicitEmpty() throws {
        let opusURL = try fixtureURL("marked-moments", ext: "opus")
        let file = try ZirmetoReader.read(contentsOf: opusURL)
        let originalNS = try #require(file.manifest?.raw["x"]?["codemyriad.io"])

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("MomentsPrePRUpgrade-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        // Simulate a meeting imported before this PR: original.opus has moments, meeting.json has no `moments` field.
        let imported = try LibraryImport.copy(opusURL, into: root)
        try MeetingMetadataWriter(directory: imported.folder, id: imported.id).transaction { doc in
            doc.removeValue(forKey: "moments")
        }

        // Scanner hydrates original moments when local `moments` is absent.
        let scanned = try #require(LibraryScanner(root: root).meeting(at: imported.folder))
        #expect(scanned.moments.map(\.atMs) == [0, 4500, 14000])
        let revBeforeDedupe = scanned.metadataRevision

        // Marking within 1 s of an original moment dedupes without rewriting meeting.json.
        let deduped = try MeetingMoments.mark(atMs: 4900, in: imported.folder, id: imported.id)
        #expect(!deduped.added)
        #expect(deduped.moments.map(\.atMs) == [0, 4500, 14000])
        let afterDedupe = try #require(LibraryScanner(root: root).meeting(at: imported.folder))
        #expect(afterDedupe.metadataRevision == revBeforeDedupe)

        // Adding a new mark hydrates all original moments plus the new one and re-exports all four.
        let marked = try MeetingMoments.mark(
            atMs: 9000,
            in: imported.folder,
            id: imported.id,
            momentID: "50000000-0000-4000-8000-000000000009"
        )
        #expect(marked.added)
        #expect(marked.moments.map(\.atMs) == [0, 4500, 9000, 14000])

        let reloaded = try #require(LibraryScanner(root: root).meeting(at: imported.folder))
        #expect(reloaded.moments.map(\.atMs) == [0, 4500, 9000, 14000])

        let merged = try CodemyriadNamespace.merged(
            originalNS,
            with: reloaded,
            originalNotes: file.manifest?.raw["x"]?["gocassini.com"]?["notes"]
        )
        let exportedMoments = try #require(merged.namespace["meeting"]?["moments"]?.array)
        #expect(exportedMoments.map { $0["atMs"]?.int } == [0, 4500, 9000, 14000])
        #expect(exportedMoments[3]["futureMeta"]?["source"]?.string == "ios")
        #expect(merged.namespace["passthrough"]?["moments"] == nil)

        // Deleting all moments writes explicit `[]`, which is preserved as intentional deletion on scan and subsequent mark.
        for moment in reloaded.moments {
            _ = try MeetingMoments.remove(momentID: moment.id, in: imported.folder, id: imported.id)
        }
        let afterClear = try #require(LibraryScanner(root: root).meeting(at: imported.folder))
        #expect(afterClear.moments.isEmpty)

        let afterReMark = try MeetingMoments.mark(
            atMs: 7000,
            in: imported.folder,
            id: imported.id,
            momentID: "50000000-0000-4000-8000-000000000007"
        )
        #expect(afterReMark.added)
        #expect(afterReMark.moments.map(\.atMs) == [7000])
    }

    @Test func prePRImportedPassthroughMeetingSupportsRemovingLegacyMomentAndReexporting() throws {
        let opusURL = try fixtureURL("marked-moments-passthrough", ext: "opus")
        let file = try ZirmetoReader.read(contentsOf: opusURL)
        let originalNS = try #require(file.manifest?.raw["x"]?["codemyriad.io"])

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("MomentsPrePRPassthrough-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let imported = try LibraryImport.copy(opusURL, into: root)
        try MeetingMetadataWriter(directory: imported.folder, id: imported.id).transaction { doc in
            doc.removeValue(forKey: "moments")
        }

        let scanned = try #require(LibraryScanner(root: root).meeting(at: imported.folder))
        #expect(scanned.moments.map(\.atMs) == [1200, 6000, 12000])
        #expect(scanned.moments[0].id.hasPrefix("missing-"))

        // Remove the scanner-returned legacy moment without an ID before any normalization has happened.
        let remaining = try MeetingMoments.remove(momentID: scanned.moments[0].id, in: imported.folder, id: imported.id)
        #expect(remaining.map(\.atMs) == [6000, 12000])
        #expect(remaining.allSatisfy { UUID(uuidString: $0.id) != nil })

        let added = try MeetingMoments.mark(
            atMs: 20000,
            in: imported.folder,
            id: imported.id,
            momentID: "60000000-0000-4000-8000-000000000020"
        )
        #expect(added.added)
        #expect(added.moments.map(\.atMs) == [6000, 12000, 20000])

        let reloaded = try #require(LibraryScanner(root: root).meeting(at: imported.folder))
        let merged = try CodemyriadNamespace.merged(originalNS, with: reloaded, originalNotes: nil)
        #expect(merged.namespace["passthrough"]?["moments"] == nil)
        #expect(merged.namespace["passthrough"]?["legacyAppKey"]?.int == 42)
        let exportedMoments = try #require(merged.namespace["meeting"]?["moments"]?.array)
        #expect(exportedMoments.map { $0["atMs"]?.int } == [6000, 12000, 20000])
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["ZIRMETO_OPUS_ASSETS"] != nil))
    func realOpusRoundTripPreservesMarkedMomentsAndExcludesPassthrough() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("MomentsRealOpus-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let session = try RecordingSession(parent: root, title: "Round trip", source: "macos")
        try session.addTrack(id: "mic", label: "Me", kind: "microphone", sampleRate: 16000, channels: 1)
        try session.appendNative(id: "mic", pcm: Data(repeating: 1, count: 64000), offsetMs: 0)
        try session.finish()

        _ = try MeetingMoments.mark(atMs: 3000, in: session.directory, id: session.manifest.id, momentID: "40000000-0000-4000-8000-000000000002")
        _ = try MeetingMoments.mark(atMs: 500, in: session.directory, id: session.manifest.id, momentID: "40000000-0000-4000-8000-000000000001")

        let meeting = try #require(LibraryScanner(root: root).meeting(at: session.directory))
        let directory = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["ZIRMETO_OPUS_ASSETS"]))
        let hashes = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: directory.appendingPathComponent("unsigned-sha256.json")))
        let assets = try OpusAssets.builtForTests(directory: directory, expectedBinarySHA256: try #require(hashes["libopus.0.dylib"]))
        let artifact = try MeetingFileExporter.zirmeto(meeting, assets: assets, temporaryRoot: root, timeZone: TimeZone(secondsFromGMT: 0)!, shouldCancel: { false })
        let exported = try withExtendedLifetime(artifact) { try ZirmetoReader.read(contentsOf: artifact.url) }
        #expect(exported.state == .ok)
        let x = try #require(exported.manifest?.raw["x"]?["codemyriad.io"])
        let exportedMoments = try #require(x["meeting"]?["moments"]?.array)
        #expect(exportedMoments.map { $0["atMs"]?.int } == [500, 3000])
        #expect(x["passthrough"]?["moments"] == nil)

        let reimported = try LibraryImport.copy(artifact.url, into: root.appendingPathComponent("Imported"))
        #expect(reimported.moments.map(\.atMs) == [500, 3000])
        #expect(reimported.moments.map(\.id) == [
            "40000000-0000-4000-8000-000000000001",
            "40000000-0000-4000-8000-000000000002",
        ])
    }
}
