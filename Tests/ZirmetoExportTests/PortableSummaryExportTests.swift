// SPDX-License-Identifier: GPL-3.0-or-later
import CryptoKit
import Foundation
import Testing
@testable import ZirmetoKit
import ZirmetoLibrary
@testable import ZirmetoExport

/// D123 / Findings 2 & 4:
/// - Verified local summaries persist in `meeting.json` and travel in `x["codemyriad.io"].meeting.summary`.
/// - Local summaries NEVER overwrite public `summary.md` or public `summary` provenance.
/// - Public-only export (`includePrivateData: false`) strips all of `x` while preserving public `summary.md`.
/// - Reimport restores the private summary; stale digests fall back to public `summary.md` (or none).
/// - Directly opened external `.opus` documents (with or without summaries) cannot trigger generation.
struct PortableSummaryExportTests {
    private func makeReceivedOpusWithPublicSummary(
        in directory: URL,
        filename: String = "received.opus",
        publicSummary: String? = "# Public Summary\n\nOriginal portable summary attachment."
    ) throws -> URL {
        let fixture = try #require(Bundle.module.url(forResource: "stereo-tone", withExtension: "opus", subdirectory: "Fixtures"))
        let plain = try LibraryImport.copy(fixture, into: directory.appendingPathComponent("Seed-\(UUID().uuidString)"))
        let seed = try MeetingFileExporter.zirmeto(plain, assets: nil, temporaryRoot: directory)
        let bytes = try Data(contentsOf: seed.url)
        var manifest = try #require(ZirmetoReader.read(bytes).manifest?.raw)
        manifest = try manifest.setting("x", to: nil)
        manifest = try manifest.setting("meeting", to: manifest["meeting"]!.setting("title", to: .string("Original Received Title")))
        manifest = try manifest.setting("speakers", to: .array([
            .object([("id", .string("spk-1")), ("label", .string("Alice"))]),
            .object([("id", .string("spk-2")), ("label", .string("Bob"))]),
        ]))
        if let publicSummary {
            manifest = try manifest.setting("attachments", to: .array([.object([
                ("name", .string("summary.md")),
                ("mime", .string("text/markdown")),
                ("contentBase64", .string(Data(publicSummary.utf8).base64EncodedString())),
            ])]))
            manifest = try manifest.setting("summary", to: .object([
                ("provenance", .string("public-origin")),
            ]))
        }
        let wordsBody = Data("""
        {"items":[{"endMs":400,"speaker":"spk-1","startMs":0,"text":"Hello team"},{"endMs":900,"speaker":"spk-2","startMs":500,"text":"Background noise"},{"endMs":1400,"speaker":"spk-1","startMs":1000,"text":"Ship Friday"}],"language":"en"}
        """.utf8)
        let tags = try PortableMeetingTags.make(manifest: manifest, transcript: wordsBody, wordCount: 3)
        let outURL = directory.appendingPathComponent(filename)
        _ = try OpusStreamFile.rewrite(bytes, tags: tags, to: outURL)
        return outURL
    }

    @Test("Private export carries x.meeting.summary without altering public summary.md; public-only strips x; reimport & stale fallback work")
    func privateAndPublicExportReimportAndStaleFallback() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("PortableSummaryExport-\(UUID().uuidString)", isDirectory: true)
        let library1 = root.appendingPathComponent("Lib1", isDirectory: true)
        let library2 = root.appendingPathComponent("Lib2", isDirectory: true)
        try FileManager.default.createDirectory(at: library1, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: library2, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let publicText = "# Public Summary\n\nOriginal portable summary attachment."
        let sourceURL = try makeReceivedOpusWithPublicSummary(in: root, publicSummary: publicText)

        // Import into Library 1.
        let imported = try LibraryImport.copy(sourceURL, into: library1)
        #expect(imported.publicSummaryMarkdown == publicText)
        #expect(imported.summaryMarkdown == publicText)
        #expect(imported.summaryRecord == nil)
        #expect(imported.canGenerateSummary == true)

        // Received titles must NEVER be overwritten by GeneratedTitle.commit.
        #expect(try GeneratedTitle.commit("Overwritten Received Title", stage: .instant, for: imported) == nil)

        // Save a verified D123 local summary into meeting.json.
        let digest = try #require(MeetingSummaryStore.transcriptDigest(for: imported))
        let localRecord = MeetingSummaryRecord(
            markdown: "# Meeting Summary\n\n## Overview\nLocal verified summary.\n\n## Key Points\n- Ship Friday.\n\n## Decisions\nNone.\n\n## Action Items\nNone.\n\n## Open Questions\nNone.\n\n## Next Step\nShip Friday.",
            modelId: "gemma-4-e4b-it-q4_k_m@" + String(repeating: "d", count: 64),
            promptVersion: "strict-v3-act",
            generatedAtUtc: "2026-12-15T09:00:00Z",
            transcriptDigest: digest
        )
        #expect(try MeetingSummaryStore.save(localRecord, for: imported).saved == true)

        let updated = try #require(LibraryScanner(root: library1).meeting(at: imported.folder))
        #expect(updated.summaryRecord == localRecord)
        #expect(updated.summaryMarkdown == localRecord.markdown)
        #expect(updated.publicSummaryMarkdown == publicText)

        // 1. Private export (default includePrivateData: true).
        let privateExport = try MeetingFileExporter.zirmeto(updated, assets: nil, temporaryRoot: root, includePrivateData: true)
        let privateFile = try ZirmetoReader.read(contentsOf: privateExport.url)
        #expect(privateFile.state == .ok)
        // Public summary.md attachment and provenance MUST remain unchanged!
        #expect(privateFile.manifest?.summaryMarkdown == publicText)
        #expect(privateFile.manifest?.raw["summary"]?["provenance"]?.string == "public-origin")
        // Local verified summary travels in x["codemyriad.io"].meeting.summary (never passthrough).
        let exportedX = try #require(privateFile.manifest?.raw["x"]?[CodemyriadNamespace.key])
        #expect(exportedX["passthrough"]?["summary"] == nil)
        let exportedSummary = try #require(MeetingSummaryStore.read(from: exportedX))
        #expect(exportedSummary == localRecord)

        // 2. Public-only export (includePrivateData: false) strips ALL of x, preserving public summary.md.
        let publicExport = try MeetingFileExporter.zirmeto(updated, assets: nil, temporaryRoot: root, includePrivateData: false)
        let publicFile = try ZirmetoReader.read(contentsOf: publicExport.url)
        #expect(publicFile.state == .ok)
        #expect(publicFile.manifest?.raw["x"] == nil)
        #expect(publicFile.manifest?.summaryMarkdown == publicText)
        #expect(publicFile.manifest?.raw["summary"]?["provenance"]?.string == "public-origin")

        // 3. Reimport private export into Library 2 -> restores local summary and displays it.
        let reimported = try LibraryImport.copy(privateExport.url, into: library2)
        #expect(reimported.summaryRecord == localRecord)
        #expect(reimported.summaryMarkdown == localRecord.markdown)
        #expect(reimported.publicSummaryMarkdown == publicText)

        // 4. Stale-digest fallback: hiding spk-2 as background changes the digest ->
        //    LibraryScanner falls back to the public summary.md attachment!
        try SpeakerEdits.apply(.batch([.init(speaker: "spk-2", background: true)]), to: reimported, roots: [library2])
        let stale = try #require(LibraryScanner(root: library2).meeting(at: reimported.folder))
        #expect(stale.summaryRecord == nil)
        #expect(stale.summaryMarkdown == publicText)
        #expect(stale.publicSummaryMarkdown == publicText)
    }

    @Test("Finding 4: Directly opened external .opus documents (with and without summaries) disable generation")
    func externalDocumentsDisableGenerationWithAndWithoutSummary() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ExternalSummary-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let withSummaryURL = try makeReceivedOpusWithPublicSummary(
            in: root,
            filename: "with-summary.opus",
            publicSummary: "# Public Summary\n\nExisting portable summary."
        )
        let withSummaryFile = try ZirmetoReader.read(contentsOf: withSummaryURL)
        let externalWith = MeetingPresentation.external(withSummaryFile, url: withSummaryURL)
        #expect(externalWith.canGenerateSummary == false)
        #expect(externalWith.summaryMarkdown == "# Public Summary\n\nExisting portable summary.")
        #expect(externalWith.publicSummaryMarkdown == "# Public Summary\n\nExisting portable summary.")

        let withoutSummaryURL = try makeReceivedOpusWithPublicSummary(
            in: root,
            filename: "without-summary.opus",
            publicSummary: nil
        )
        let withoutSummaryFile = try ZirmetoReader.read(contentsOf: withoutSummaryURL)
        let externalWithout = MeetingPresentation.external(withoutSummaryFile, url: withoutSummaryURL)
        #expect(externalWithout.canGenerateSummary == false)
        #expect(externalWithout.summaryMarkdown == nil)
        #expect(externalWithout.summaryRecord == nil)
    }

    @Test("D123 bulk ZIP export preserves added, regenerated, and deleted private summary without losing byte-identical unedited copy or unverified safety")
    func bulkZipExportPreservesSummaryAddRegenerateDeleteAndUnverifiedSafety() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("BulkZipSummaryRegression-\(UUID().uuidString)", isDirectory: true)
        let lib1 = root.appendingPathComponent("Lib1", isDirectory: true)
        let lib2 = root.appendingPathComponent("Lib2", isDirectory: true)
        let lib3 = root.appendingPathComponent("Lib3", isDirectory: true)
        let stage = root.appendingPathComponent("Stage", isDirectory: true)
        try FileManager.default.createDirectory(at: lib1, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: lib2, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: lib3, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let publicText = "# Public Summary\n\nPublic portable summary."
        let sourceURL = try makeReceivedOpusWithPublicSummary(in: root, publicSummary: publicText)
        let imported = try LibraryImport.copy(sourceURL, into: lib1)

        // Unedited trusted received original must still use byte-identical direct copy.
        #expect(try BulkZipExporter.directCopySourceURL(for: imported) != nil)

        // 1. Add a newly generated D123 private summary as the ONLY local edit.
        let digest = try #require(MeetingSummaryStore.transcriptDigest(for: imported))
        let firstRecord = MeetingSummaryRecord(
            markdown: "# Meeting Summary\n\n## Overview\nFirst private summary.\n\n## Key Points\n- Point 1.\n\n## Decisions\nNone.\n\n## Action Items\nNone.\n\n## Open Questions\nNone.\n\n## Next Step\nShip Friday.",
            modelId: "gemma-4-e4b-it-q4_k_m@" + String(repeating: "1", count: 64),
            promptVersion: "strict-v3-act",
            generatedAtUtc: "2026-12-16T10:00:00Z",
            transcriptDigest: digest
        )
        #expect(try MeetingSummaryStore.save(firstRecord, for: imported).saved == true)
        let withFirst = try #require(LibraryScanner(root: lib1).meeting(at: imported.folder))
        #expect(try BulkZipExporter.directCopySourceURL(for: withFirst) == nil)

        let zip1 = root.appendingPathComponent("added-summary.zip")
        #expect(try BulkZipExporter.export([withFirst], to: zip1, assets: nil, temporaryRoot: stage) == 1)

        var importSummary1 = LibraryImportSummary()
        _ = try ZipArchiveImport.importArchive(zip1, into: lib2, temporaryRoot: stage, summary: &importSummary1)
        #expect(importSummary1.imported == 1 && importSummary1.failed == 0)
        let reimported1 = try #require(LibraryScanner(root: lib2).scan().meetings.first)
        #expect(reimported1.summaryRecord == firstRecord)
        #expect(reimported1.summaryMarkdown == firstRecord.markdown)
        #expect(reimported1.publicSummaryMarkdown == publicText)
        // Public summary.md inside the exported .opus must NEVER contain generated text.
        let exportedOpus1 = try ZirmetoReader.read(contentsOf: #require(reimported1.audioFiles.first))
        #expect(exportedOpus1.manifest?.summaryMarkdown == publicText)
        #expect(exportedOpus1.manifest?.raw["summary"]?["provenance"]?.string == "public-origin")

        // Unedited re-imported meeting (whose embedded private summary matches meeting.json) stays byte-identical!
        #expect(try BulkZipExporter.directCopySourceURL(for: reimported1) != nil)

        // 2. Regenerate the private summary as the ONLY edit on the re-imported meeting.
        let secondRecord = MeetingSummaryRecord(
            markdown: "# Meeting Summary\n\n## Overview\nRegenerated private summary.\n\n## Key Points\n- Point 2.\n\n## Decisions\nNone.\n\n## Action Items\nNone.\n\n## Open Questions\nNone.\n\n## Next Step\nShip Monday.",
            modelId: "gemma-4-e4b-it-q4_k_m@" + String(repeating: "2", count: 64),
            promptVersion: "strict-v3-act",
            generatedAtUtc: "2026-12-16T11:00:00Z",
            transcriptDigest: digest
        )
        #expect(try MeetingSummaryStore.save(secondRecord, for: reimported1).saved == true)
        let withSecond = try #require(LibraryScanner(root: lib2).meeting(at: reimported1.folder))
        #expect(try BulkZipExporter.directCopySourceURL(for: withSecond) == nil)

        let zip2 = root.appendingPathComponent("regenerated-summary.zip")
        #expect(try BulkZipExporter.export([withSecond], to: zip2, assets: nil, temporaryRoot: stage) == 1)

        var importSummary2 = LibraryImportSummary()
        _ = try ZipArchiveImport.importArchive(zip2, into: lib3, temporaryRoot: stage, summary: &importSummary2)
        #expect(importSummary2.imported == 1 && importSummary2.failed == 0)
        let reimported2 = try #require(LibraryScanner(root: lib3).scan().meetings.first)
        #expect(reimported2.summaryRecord == secondRecord)
        #expect(reimported2.publicSummaryMarkdown == publicText)

        // 3. Delete the private summary locally as the ONLY edit -> directCopy must be bypassed and export drops x.meeting.summary.
        try MeetingSummaryStore.remove(in: reimported2.folder, id: reimported2.id)
        let afterDelete = try #require(LibraryScanner(root: lib3).meeting(at: reimported2.folder))
        #expect(afterDelete.summaryRecord == nil)
        #expect(afterDelete.summaryMarkdown == publicText)
        #expect(try BulkZipExporter.directCopySourceURL(for: afterDelete) == nil)

        let zip3 = root.appendingPathComponent("deleted-summary.zip")
        #expect(try BulkZipExporter.export([afterDelete], to: zip3, assets: nil, temporaryRoot: stage) == 1)
        let lib4 = root.appendingPathComponent("Lib4", isDirectory: true)
        try FileManager.default.createDirectory(at: lib4, withIntermediateDirectories: true)
        var importSummary3 = LibraryImportSummary()
        _ = try ZipArchiveImport.importArchive(zip3, into: lib4, temporaryRoot: stage, summary: &importSummary3)
        #expect(importSummary3.imported == 1 && importSummary3.failed == 0)
        let reimported3 = try #require(LibraryScanner(root: lib4).scan().meetings.first)
        #expect(reimported3.summaryRecord == nil)
        #expect(reimported3.summaryMarkdown == publicText)
        let exportedOpus3 = try ZirmetoReader.read(contentsOf: #require(reimported3.audioFiles.first))
        #expect(exportedOpus3.manifest?.raw["x"]?[CodemyriadNamespace.key]?["meeting"]?["summary"] == nil)
        #expect(exportedOpus3.manifest?.summaryMarkdown == publicText)

        // 4. Unverified source safety: even with a local summary edit, non-OK source still direct-copies byte-for-byte.
        let rawBytes = try Data(contentsOf: sourceURL)
        var unverifiedManifest = try #require(ZirmetoReader.read(rawBytes).manifest?.raw)
        let unverifiedIntegrity = try #require(unverifiedManifest["integrity"]).setting("matchPolicy", to: .string("future-v2"))
        unverifiedManifest = try unverifiedManifest.setting("integrity", to: unverifiedIntegrity)
        let wordsBody = Data("""
        {"items":[{"endMs":400,"speaker":"spk-1","startMs":0,"text":"Hello team"}],"language":"en"}
        """.utf8)
        let unverifiedTags = try PortableMeetingTags.make(manifest: unverifiedManifest, transcript: wordsBody, wordCount: 1)
        let unverifiedURL = root.appendingPathComponent("unverified.opus")
        _ = try OpusStreamFile.rewrite(rawBytes, tags: unverifiedTags, to: unverifiedURL)
        #expect(try ZirmetoReader.read(contentsOf: unverifiedURL).state == .unverified)

        let unverifiedLib = root.appendingPathComponent("UnverifiedLib", isDirectory: true)
        try FileManager.default.createDirectory(at: unverifiedLib, withIntermediateDirectories: true)
        let importedUnverified = try LibraryImport.copy(unverifiedURL, into: unverifiedLib)
        try MeetingMetadataWriter(directory: importedUnverified.folder, id: importedUnverified.id).transaction { doc in
            doc["summary"] = [
                "markdown": "# Meeting Summary\n\n## Overview\nLocal edit.",
                "modelId": "gemma-4-e4b-it-q4_k_m@" + String(repeating: "a", count: 64),
                "promptVersion": "strict-v3-act",
                "generatedAtUtc": "2026-12-16T12:00:00Z",
                "transcriptDigest": String(repeating: "f", count: 64),
            ]
        }
        let reloadedUnverified = try #require(LibraryScanner(root: unverifiedLib).meeting(at: importedUnverified.folder))
        #expect(try BulkZipExporter.directCopySourceURL(for: reloadedUnverified) != nil)
    }

    @Test("D123 preserves unknown nested summary fields and speakerMerges across private export and both LibraryImport paths")
    func unknownSummaryFieldsAndSpeakerMergesRoundTripAndSafety() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("PortableSummaryUnknownAndMerges-\(UUID().uuidString)", isDirectory: true)
        let lib1 = root.appendingPathComponent("Lib1", isDirectory: true)
        let libCopy = root.appendingPathComponent("LibCopy", isDirectory: true)
        let libZip = root.appendingPathComponent("LibZip", isDirectory: true)
        let stage = root.appendingPathComponent("Stage", isDirectory: true)
        for dir in [lib1, libCopy, libZip, stage] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        defer { try? FileManager.default.removeItem(at: root) }

        let publicText = "# Public Summary\n\nOriginal public text."
        let sourceURL = try makeReceivedOpusWithPublicSummary(in: root, publicSummary: publicText)
        let imported = try LibraryImport.copy(sourceURL, into: lib1)

        // Merge spk-2 into spk-1 and seed a summary with a nested unknown future member.
        try MeetingMetadataWriter(directory: imported.folder, id: imported.id).transaction { doc in
            doc["speakerMerges"] = [["from": "spk-2", "into": "spk-1"]]
        }
        let mergedMeeting = try #require(LibraryScanner(root: lib1).meeting(at: imported.folder))
        #expect(mergedMeeting.mergedInto == ["spk-2": "spk-1"])

        let mergedDigest = try #require(MeetingSummaryStore.transcriptDigest(for: mergedMeeting))
        try MeetingMetadataWriter(directory: mergedMeeting.folder, id: mergedMeeting.id).transaction { doc in
            doc["summary"] = [
                "markdown": "# Meeting Summary\n\n## Overview\nInitial merged summary.",
                "modelId": "gemma-4-e4b-it-q4_k_m@" + String(repeating: "a", count: 64),
                "promptVersion": "strict-v3-act",
                "generatedAtUtc": "2026-12-16T08:00:00Z",
                "transcriptDigest": mergedDigest,
                "futureExtension": ["nestedFlag": true, "rank": 42],
            ] as [String: Any]
        }

        // Updating the 5 canonical fields via MeetingSummaryStore.save must preserve `futureExtension`.
        let updatedRecord = MeetingSummaryRecord(
            markdown: "# Meeting Summary\n\n## Overview\nUpdated merged summary.\n\n## Key Points\n- Merged speakers kept.\n\n## Decisions\nNone.\n\n## Action Items\nNone.\n\n## Open Questions\nNone.\n\n## Next Step\nNone.",
            modelId: "gemma-4-e4b-it-q4_k_m@" + String(repeating: "b", count: 64),
            promptVersion: "strict-v3-act",
            generatedAtUtc: "2026-12-16T09:00:00Z",
            transcriptDigest: mergedDigest
        )
        let beforeSave = try #require(LibraryScanner(root: lib1).meeting(at: imported.folder))
        #expect(try MeetingSummaryStore.save(updatedRecord, for: beforeSave).saved == true)

        let rawAfterSave = try JSONParser.parse(Data(contentsOf: imported.folder.appendingPathComponent("meeting.json")))
        #expect(rawAfterSave["summary"]?["futureExtension"]?["nestedFlag"] == .bool(true))
        #expect(rawAfterSave["summary"]?["futureExtension"]?["rank"]?.int == 42)

        let readyToExport = try #require(LibraryScanner(root: lib1).meeting(at: imported.folder))
        #expect(readyToExport.summaryRecord == updatedRecord)

        // Private export carries both unknown nested summary fields and speakerMerges,
        // and Q2 projects Alice's label onto merged spk-2 while preserving raw word IDs.
        let privateExport = try MeetingFileExporter.zirmeto(readyToExport, assets: nil, temporaryRoot: root, includePrivateData: true)
        let privateParsed = try ZirmetoReader.read(contentsOf: privateExport.url)
        let exportedX = try #require(privateParsed.manifest?.raw["x"]?[CodemyriadNamespace.key])
        #expect(exportedX["meeting"]?["summary"]?["futureExtension"]?["nestedFlag"] == .bool(true))
        #expect(exportedX["meeting"]?["summary"]?["futureExtension"]?["rank"]?.int == 42)
        #expect(exportedX["meeting"]?["speakerMerges"]?.array?.count == 1)
        let privateLabels = Dictionary(uniqueKeysWithValues: (privateParsed.manifest?.speakers ?? []).map { ($0.id, $0.label) })
        #expect(privateLabels["spk-1"] == "Alice")
        #expect(privateLabels["spk-2"] == "Alice")
        #expect(privateParsed.defaultTranscript?.load.transcript?.items.map(\.speaker) == ["spk-1", "spk-2", "spk-1"])

        // Public-only export strips all of x (both summary + unknown fields + speakerMerges) while keeping public summary.md
        // AND projecting Alice's public label onto merged spk-2 (Q2).
        let publicExport = try MeetingFileExporter.zirmeto(readyToExport, assets: nil, temporaryRoot: root, includePrivateData: false)
        let publicParsed = try ZirmetoReader.read(contentsOf: publicExport.url)
        #expect(publicParsed.manifest?.raw["x"] == nil)
        #expect(publicParsed.manifest?.summaryMarkdown == publicText)
        let publicLabels = Dictionary(uniqueKeysWithValues: (publicParsed.manifest?.speakers ?? []).map { ($0.id, $0.label) })
        #expect(publicLabels["spk-1"] == "Alice")
        #expect(publicLabels["spk-2"] == "Alice")
        #expect(publicParsed.defaultTranscript?.load.transcript?.items.map(\.speaker) == ["spk-1", "spk-2", "spk-1"])

        // Path 1: Direct LibraryImport.copy restores speakerMerges + summary + unknown nested field, and digest survives!
        let reimportedCopy = try LibraryImport.copy(privateExport.url, into: libCopy)
        #expect(reimportedCopy.mergedInto == ["spk-2": "spk-1"])
        #expect(reimportedCopy.summaryRecord == updatedRecord)
        #expect(reimportedCopy.summaryMarkdown == updatedRecord.markdown)
        let copyRaw = try JSONParser.parse(Data(contentsOf: reimportedCopy.folder.appendingPathComponent("meeting.json")))
        #expect(copyRaw["summary"]?["futureExtension"]?["nestedFlag"] == .bool(true))
        #expect(copyRaw["summary"]?["futureExtension"]?["rank"]?.int == 42)
        // Unedited re-imported meeting with speakerMerges + summary still qualifies for byte-identical direct copy!
        #expect(try BulkZipExporter.directCopySourceURL(for: reimportedCopy) != nil)

        // Path 2: Archive import (stageArchiveMember) also restores speakerMerges + summary + unknown nested field!
        let zipURL = root.appendingPathComponent("merged-roundtrip.zip")
        #expect(try BulkZipExporter.export([readyToExport], to: zipURL, assets: nil, temporaryRoot: stage) == 1)
        var zipSummary = LibraryImportSummary()
        _ = try ZipArchiveImport.importArchive(zipURL, into: libZip, temporaryRoot: stage, summary: &zipSummary)
        #expect(zipSummary.imported == 1 && zipSummary.failed == 0)
        let reimportedZip = try #require(LibraryScanner(root: libZip).scan().meetings.first)
        #expect(reimportedZip.mergedInto == ["spk-2": "spk-1"])
        #expect(reimportedZip.summaryRecord == updatedRecord)
        #expect(reimportedZip.summaryMarkdown == updatedRecord.markdown)
        let zipRaw = try JSONParser.parse(Data(contentsOf: reimportedZip.folder.appendingPathComponent("meeting.json")))
        #expect(zipRaw["summary"]?["futureExtension"]?["nestedFlag"] == .bool(true))
        let zipOpus = try ZirmetoReader.read(contentsOf: #require(reimportedZip.audioFiles.first))
        let zipLabels = Dictionary(uniqueKeysWithValues: (zipOpus.manifest?.speakers ?? []).map { ($0.id, $0.label) })
        #expect(zipLabels["spk-1"] == "Alice")
        #expect(zipLabels["spk-2"] == "Alice")
        #expect(zipOpus.defaultTranscript?.load.transcript?.items.map(\.speaker) == ["spk-1", "spk-2", "spk-1"])

        // Malformed speakerMerges in an otherwise trusted file are rejected cleanly without failing import.
        let malformedBytes = try Data(contentsOf: privateExport.url)
        var malformedManifest = try #require(privateParsed.manifest?.raw)
        let badMeeting = try #require(exportedX["meeting"]).setting("speakerMerges", to: .array([.object([("from", .string("")), ("into", .string("spk-1"))])]))
        let badX = try #require(malformedManifest["x"]).setting(CodemyriadNamespace.key, to: try exportedX.setting("meeting", to: badMeeting))
        malformedManifest = try malformedManifest.setting("x", to: badX)
        let wordsBody = Data("""
        {"items":[{"endMs":400,"speaker":"spk-1","startMs":0,"text":"Hello team"},{"endMs":900,"speaker":"spk-2","startMs":500,"text":"Background noise"},{"endMs":1400,"speaker":"spk-1","startMs":1000,"text":"Ship Friday"}],"language":"en"}
        """.utf8)
        let malformedTags = try PortableMeetingTags.make(manifest: malformedManifest, transcript: wordsBody, wordCount: 3)
        let malformedURL = root.appendingPathComponent("malformed-merges.opus")
        _ = try OpusStreamFile.rewrite(malformedBytes, tags: malformedTags, to: malformedURL)
        let malformedLib = root.appendingPathComponent("MalformedLib", isDirectory: true)
        try FileManager.default.createDirectory(at: malformedLib, withIntermediateDirectories: true)
        let importedMalformed = try LibraryImport.copy(malformedURL, into: malformedLib)
        #expect(importedMalformed.mergedInto.isEmpty)
        let malformedRaw = try JSONParser.parse(Data(contentsOf: importedMalformed.folder.appendingPathComponent("meeting.json")))
        #expect(malformedRaw["speakerMerges"] == nil)
    }

    @Test("Explicit local removal stays distinct from untouched pre-feature Mac imports across scan, export/ZIP, and under-lock save")
    func explicitLocalRemovalVsPreFeatureEmbeddedOnlyImport() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("RemovalVsPreFeature-\(UUID().uuidString)", isDirectory: true)
        let seedLib = root.appendingPathComponent("SeedLib", isDirectory: true)
        let preFeatureLib = root.appendingPathComponent("PreFeatureLib", isDirectory: true)
        let removalLib = root.appendingPathComponent("RemovalLib", isDirectory: true)
        let reimportPreLib = root.appendingPathComponent("ReimportPreLib", isDirectory: true)
        let reimportRemovedLib = root.appendingPathComponent("ReimportRemovedLib", isDirectory: true)
        let stage = root.appendingPathComponent("Stage", isDirectory: true)
        for dir in [seedLib, preFeatureLib, removalLib, reimportPreLib, reimportRemovedLib, stage] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        defer { try? FileManager.default.removeItem(at: root) }

        let publicText = "# Public Summary\n\nPublic portable summary."
        let baseURL = try makeReceivedOpusWithPublicSummary(in: root, publicSummary: publicText)
        let seeded = try LibraryImport.copy(baseURL, into: seedLib)
        let digest = try #require(MeetingSummaryStore.transcriptDigest(for: seeded))
        let embeddedRecord = MeetingSummaryRecord(
            markdown: "# Meeting Summary\n\n## Overview\nEmbedded private summary.",
            modelId: "gemma-4-e4b-it-q4_k_m@" + String(repeating: "a", count: 64),
            promptVersion: "strict-v3-act",
            generatedAtUtc: "2026-12-16T09:00:00Z",
            transcriptDigest: digest
        )
        #expect(try MeetingSummaryStore.save(embeddedRecord, for: seeded).saved == true)
        let seededUpdated = try #require(LibraryScanner(root: seedLib).meeting(at: seeded.folder))
        let portableWithPrivate = try MeetingFileExporter.zirmeto(seededUpdated, assets: nil, temporaryRoot: root, includePrivateData: true)

        // Path A: Simulate a pre-feature Mac import (meeting.json has no `summary` and no `received.summaryRemoved`).
        let preFeature = try LibraryImport.copy(portableWithPrivate.url, into: preFeatureLib)
        try MeetingMetadataWriter(directory: preFeature.folder, id: preFeature.id).transaction { doc in
            doc.removeValue(forKey: "summary")
            if var received = doc["received"] as? [String: Any] {
                received["customReceiptTag"] = "keep-me"
                doc["received"] = received
            }
        }
        let scannedPreFeature = try #require(LibraryScanner(root: preFeatureLib).meeting(at: preFeature.folder))
        #expect(scannedPreFeature.summaryRecord == embeddedRecord)
        #expect(scannedPreFeature.summaryMarkdown == embeddedRecord.markdown)

        // Untouched pre-feature import qualifies for byte-identical direct copy and keeps embedded summary on export.
        #expect(try BulkZipExporter.directCopySourceURL(for: scannedPreFeature) != nil)
        let exportedPre = try MeetingFileExporter.zirmeto(scannedPreFeature, assets: nil, temporaryRoot: root, includePrivateData: true)
        let exportedPreFile = try ZirmetoReader.read(contentsOf: exportedPre.url)
        #expect(MeetingSummaryStore.read(from: exportedPreFile.manifest?.raw["x"]?[CodemyriadNamespace.key]) == embeddedRecord)

        let preZip = root.appendingPathComponent("pre-feature.zip")
        #expect(try BulkZipExporter.export([scannedPreFeature], to: preZip, assets: nil, temporaryRoot: stage) == 1)
        var preZipSummary = LibraryImportSummary()
        _ = try ZipArchiveImport.importArchive(preZip, into: reimportPreLib, temporaryRoot: stage, summary: &preZipSummary)
        #expect(preZipSummary.imported == 1 && preZipSummary.failed == 0)
        let reimportedPre = try #require(LibraryScanner(root: reimportPreLib).scan().meetings.first)
        #expect(reimportedPre.summaryRecord == embeddedRecord)

        // Under-lock prior identity on pre-feature embedded-only import: legitimate regeneration succeeds once,
        // second stale call from the same snapshot is rejected.
        let regeneratedRecord = MeetingSummaryRecord(
            markdown: "# Meeting Summary\n\n## Overview\nRegenerated over embedded-only import.",
            modelId: "gemma-4-e4b-it-q4_k_m@" + String(repeating: "b", count: 64),
            promptVersion: "strict-v3-act",
            generatedAtUtc: "2026-12-16T09:10:00Z",
            transcriptDigest: digest
        )
        let staleSecondRecord = MeetingSummaryRecord(
            markdown: "# Meeting Summary\n\n## Overview\nStale duplicate regeneration.",
            modelId: "gemma-4-e4b-it-q4_k_m@" + String(repeating: "c", count: 64),
            promptVersion: "strict-v3-act",
            generatedAtUtc: "2026-12-16T09:09:00Z",
            transcriptDigest: digest
        )
        #expect(try MeetingSummaryStore.save(regeneratedRecord, for: scannedPreFeature).saved == true)
        #expect(try MeetingSummaryStore.save(staleSecondRecord, for: scannedPreFeature).saved == false)
        #expect(try MeetingSummaryStore.read(in: preFeature.folder) == regeneratedRecord)

        // Path B: Explicit local removal in a Received folder must NOT resurrect embedded summary on scan,
        // must preserve unrelated receipt fields, must strip x.meeting.summary on export/ZIP without
        // propagating the local marker, and must clear the marker on fresh save.
        let importedForRemove = try LibraryImport.copy(portableWithPrivate.url, into: removalLib)
        try MeetingMetadataWriter(directory: importedForRemove.folder, id: importedForRemove.id).transaction { doc in
            if var received = doc["received"] as? [String: Any] {
                received["customReceiptTag"] = "keep-me"
                doc["received"] = received
            }
        }
        try MeetingSummaryStore.remove(in: importedForRemove.folder, id: importedForRemove.id)

        let rawAfterRemove = try JSONParser.parse(Data(contentsOf: importedForRemove.folder.appendingPathComponent("meeting.json")))
        #expect(rawAfterRemove["summary"] == nil)
        #expect(rawAfterRemove["received"]?[MeetingSummaryStore.localSummaryRemovedKey] == .bool(true))
        #expect(rawAfterRemove["received"]?["customReceiptTag"]?.string == "keep-me")

        let scannedAfterRemove = try #require(LibraryScanner(root: removalLib).meeting(at: importedForRemove.folder))
        #expect(scannedAfterRemove.summaryRecord == nil)
        #expect(scannedAfterRemove.summaryMarkdown == publicText)
        #expect(try BulkZipExporter.directCopySourceURL(for: scannedAfterRemove) == nil)

        let exportedAfterRemove = try MeetingFileExporter.zirmeto(scannedAfterRemove, assets: nil, temporaryRoot: root, includePrivateData: true)
        let exportedRemovedFile = try ZirmetoReader.read(contentsOf: exportedAfterRemove.url)
        let exportedRemovedX = try #require(exportedRemovedFile.manifest?.raw["x"]?[CodemyriadNamespace.key])
        #expect(exportedRemovedX["meeting"]?["summary"] == nil)
        #expect(exportedRemovedX["meeting"]?["received"]?[MeetingSummaryStore.localSummaryRemovedKey] == nil)

        let removedZip = root.appendingPathComponent("removed.zip")
        #expect(try BulkZipExporter.export([scannedAfterRemove], to: removedZip, assets: nil, temporaryRoot: stage) == 1)
        var removedZipSummary = LibraryImportSummary()
        _ = try ZipArchiveImport.importArchive(removedZip, into: reimportRemovedLib, temporaryRoot: stage, summary: &removedZipSummary)
        #expect(removedZipSummary.imported == 1 && removedZipSummary.failed == 0)
        let reimportedRemoved = try #require(LibraryScanner(root: reimportRemovedLib).scan().meetings.first)
        #expect(reimportedRemoved.summaryRecord == nil)
        #expect(reimportedRemoved.summaryMarkdown == publicText)

        // Fresh save clears the local removal marker while preserving unrelated receipt fields.
        let freshAfterRemove = MeetingSummaryRecord(
            markdown: "# Meeting Summary\n\n## Overview\nFreshly generated after removal.",
            modelId: "gemma-4-e4b-it-q4_k_m@" + String(repeating: "d", count: 64),
            promptVersion: "strict-v3-act",
            generatedAtUtc: "2026-12-16T09:20:00Z",
            transcriptDigest: digest
        )
        #expect(try MeetingSummaryStore.save(freshAfterRemove, for: scannedAfterRemove).saved == true)
        let rawAfterFresh = try JSONParser.parse(Data(contentsOf: importedForRemove.folder.appendingPathComponent("meeting.json")))
        #expect(rawAfterFresh["received"]?[MeetingSummaryStore.localSummaryRemovedKey] == nil)
        #expect(rawAfterFresh["received"]?["customReceiptTag"]?.string == "keep-me")
        let scannedAfterFresh = try #require(LibraryScanner(root: removalLib).meeting(at: importedForRemove.folder))
        #expect(scannedAfterFresh.summaryRecord == freshAfterRemove)
    }

    @Test("BulkZipExporter detects opaque-only nested summary edits and unnamed background-flag-only edits without breaking key-reordered or legacy passthrough direct copies")
    func bulkZipOpaqueOnlySummaryEditAndBackgroundFlagOnlyEdit() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("BulkZipOpaqueAndBg-\(UUID().uuidString)", isDirectory: true)
        let lib1 = root.appendingPathComponent("Lib1", isDirectory: true)
        let lib2 = root.appendingPathComponent("Lib2", isDirectory: true)
        let lib3 = root.appendingPathComponent("Lib3", isDirectory: true)
        let libBg = root.appendingPathComponent("LibBg", isDirectory: true)
        let libBgOut = root.appendingPathComponent("LibBgOut", isDirectory: true)
        let stage = root.appendingPathComponent("Stage", isDirectory: true)
        for dir in [lib1, lib2, lib3, libBg, libBgOut, stage] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        defer { try? FileManager.default.removeItem(at: root) }

        let publicText = "# Public Summary\n\nPublic summary fallback."
        let baseURL = try makeReceivedOpusWithPublicSummary(in: root, publicSummary: publicText)
        let baseBytes = try Data(contentsOf: baseURL)
        let baseFile = try ZirmetoReader.read(baseBytes)
        let seeded = try LibraryImport.copy(baseURL, into: root.appendingPathComponent("SeedDigest"))
        let digest = try #require(MeetingSummaryStore.transcriptDigest(for: seeded))

        // 1. Build a trusted .opus whose x.meeting.summary has non-alphabetical key order and nested unknown fields.
        let summaryUnsorted: JSON = .object([
            ("transcriptDigest", .string(digest)),
            ("promptVersion", .string("strict-v3-act")),
            ("markdown", .string("# Meeting Summary\n\n## Overview\nOpaque metadata test.")),
            ("generatedAtUtc", .string("2026-12-16T10:00:00Z")),
            ("modelId", .string("gemma-4-e4b-it-q4_k_m@" + String(repeating: "1", count: 64))),
            ("futureExtension", .object([("zeta", .bool(true)), ("alpha", .number("42"))])),
        ])
        let baseX: JSON = .object([
            ("schema", .number("1")),
            ("sessionId", .string(UUID().uuidString.lowercased())),
            ("origin", .string("Recording")),
            ("namePrefix", .string("2026-12-16--10.00-")),
            ("namePrefixSource", .string("recorded")),
            ("revision", .number("2")),
            ("meeting", .object([
                ("version", .number("1")),
                ("title", .string("Original Received Title")),
                ("titleSource", .string("meeting-window")),
                ("speakers", .array([])),
                ("transcript", .object([("status", .string("done")), ("reference", .null)])),
                ("summary", summaryUnsorted),
            ])),
            ("automaticTitle", .string("Original Received Title")),
        ])
        let wordsBody = Data("""
        {"items":[{"endMs":400,"speaker":"spk-1","startMs":0,"text":"Hello team"},{"endMs":900,"speaker":"spk-2","startMs":500,"text":"Background noise"},{"endMs":1400,"speaker":"spk-1","startMs":1000,"text":"Ship Friday"}],"language":"en"}
        """.utf8)
        let manifestWithOpaque = try #require(baseFile.manifest?.raw).setting("x", to: .object([(CodemyriadNamespace.key, baseX)]))
        let opaqueURL = root.appendingPathComponent("opaque-unsorted.opus")
        _ = try OpusStreamFile.rewrite(
            baseBytes,
            tags: try PortableMeetingTags.make(manifest: manifestWithOpaque, transcript: wordsBody, wordCount: 3),
            to: opaqueURL
        )

        // Ordinary import sorts keys in meeting.json; key reordering alone must NOT defeat direct copy!
        let importedOpaque = try LibraryImport.copy(opaqueURL, into: lib1)
        #expect(try BulkZipExporter.directCopySourceURL(for: importedOpaque) != nil)

        // Edit ONLY the nested unknown member `futureExtension.alpha` (42 -> 99), leaving all 5 canonical fields identical.
        try MeetingMetadataWriter(directory: importedOpaque.folder, id: importedOpaque.id).transaction { doc in
            var summary = try #require(doc["summary"] as? [String: Any])
            summary["futureExtension"] = ["alpha": 99, "zeta": true]
            doc["summary"] = summary
        }
        let editedOpaque = try #require(LibraryScanner(root: lib1).meeting(at: importedOpaque.folder))
        #expect(try BulkZipExporter.directCopySourceURL(for: editedOpaque) == nil)

        let opaqueZip = root.appendingPathComponent("opaque-edited.zip")
        #expect(try BulkZipExporter.export([editedOpaque], to: opaqueZip, assets: nil, temporaryRoot: stage) == 1)
        var opaqueImportSummary = LibraryImportSummary()
        _ = try ZipArchiveImport.importArchive(opaqueZip, into: lib2, temporaryRoot: stage, summary: &opaqueImportSummary)
        #expect(opaqueImportSummary.imported == 1 && opaqueImportSummary.failed == 0)
        let reimportedOpaque = try #require(LibraryScanner(root: lib2).scan().meetings.first)
        let reimportedRaw = try JSONParser.parse(Data(contentsOf: reimportedOpaque.folder.appendingPathComponent("meeting.json")))
        #expect(reimportedRaw["summary"]?["futureExtension"]?["alpha"]?.int == 99)
        #expect(reimportedRaw["summary"]?["futureExtension"]?["zeta"] == .bool(true))

        // 2. Trusted legacy passthrough.summary without local edits still qualifies for byte-identical direct copy.
        let legacyMeetingObj = try #require(baseX["meeting"]).setting("summary", to: nil)
        let legacyX = try baseX.setting("meeting", to: legacyMeetingObj)
            .setting("passthrough", to: .object([("summary", summaryUnsorted)]))
        let legacyManifest = try #require(baseFile.manifest?.raw).setting("x", to: .object([(CodemyriadNamespace.key, legacyX)]))
        let legacyURL = root.appendingPathComponent("legacy-passthrough.opus")
        _ = try OpusStreamFile.rewrite(
            baseBytes,
            tags: try PortableMeetingTags.make(manifest: legacyManifest, transcript: wordsBody, wordCount: 3),
            to: legacyURL
        )
        let importedLegacy = try LibraryImport.copy(legacyURL, into: lib3)
        #expect(try BulkZipExporter.directCopySourceURL(for: importedLegacy) != nil)

        // 3. Background-flag-only toggle on an unnamed speaker ("Speaker 2", provenance "unnamed") must bypass
        //    direct copy so the hidden background voice does not reappear in ZIP and reactivate a stale summary!
        var bgManifest = try #require(baseFile.manifest?.raw)
        bgManifest = try bgManifest.setting("speakers", to: .array([
            .object([("id", .string("spk-1")), ("label", .string("Speaker 1"))]),
            .object([("id", .string("spk-2")), ("label", .string("Speaker 2"))]),
        ]))
        let unnamedDigest = MeetingSummaryStore.transcriptDigest(
            for: "Speaker 1: Hello team\nSpeaker 2: Background noise\nSpeaker 1: Ship Friday"
        )
        let bgSummary: JSON = .object([
            ("markdown", .string("# Meeting Summary\n\n## Overview\nIncludes Speaker 2.")),
            ("modelId", .string("gemma-4-e4b-it-q4_k_m@" + String(repeating: "2", count: 64))),
            ("promptVersion", .string("strict-v3-act")),
            ("generatedAtUtc", .string("2026-12-16T10:30:00Z")),
            ("transcriptDigest", .string(unnamedDigest)),
        ])
        let bgX: JSON = .object([
            ("schema", .number("1")),
            ("sessionId", .string(UUID().uuidString.lowercased())),
            ("origin", .string("Recording")),
            ("namePrefix", .string("2026-12-16--10.30-")),
            ("namePrefixSource", .string("recorded")),
            ("revision", .number("2")),
            ("meeting", .object([
                ("version", .number("1")),
                ("title", .string("Original Received Title")),
                ("titleSource", .string("meeting-window")),
                ("speakers", .array([
                    .object([("id", .string("spk-1")), ("name", .null), ("provenance", .string("unnamed")), ("colourIndex", .number("0"))]),
                    .object([("id", .string("spk-2")), ("name", .null), ("provenance", .string("unnamed")), ("colourIndex", .number("1"))]),
                ])),
                ("transcript", .object([("status", .string("done")), ("reference", .null)])),
                ("summary", bgSummary),
            ])),
            ("automaticTitle", .string("Original Received Title")),
        ])
        bgManifest = try bgManifest.setting("x", to: .object([(CodemyriadNamespace.key, bgX)]))
        let bgSourceURL = root.appendingPathComponent("unnamed-bg-source.opus")
        _ = try OpusStreamFile.rewrite(
            baseBytes,
            tags: try PortableMeetingTags.make(manifest: bgManifest, transcript: wordsBody, wordCount: 3),
            to: bgSourceURL
        )

        let importedBg = try LibraryImport.copy(bgSourceURL, into: libBg)
        #expect(importedBg.summaryRecord != nil)
        #expect(try BulkZipExporter.directCopySourceURL(for: importedBg) != nil)

        // Toggle ONLY background: true on unnamed spk-2 (provenance stays "unnamed").
        try SpeakerEdits.apply(.batch([.init(speaker: "spk-2", background: true)]), to: importedBg, roots: [libBg])
        let afterBgToggle = try #require(LibraryScanner(root: libBg).meeting(at: importedBg.folder))
        #expect(afterBgToggle.backgroundSpeakerIDs == ["spk-2"])
        #expect(afterBgToggle.summaryRecord == nil)
        #expect(try BulkZipExporter.directCopySourceURL(for: afterBgToggle) == nil)

        let bgZip = root.appendingPathComponent("bg-toggled.zip")
        #expect(try BulkZipExporter.export([afterBgToggle], to: bgZip, assets: nil, temporaryRoot: stage) == 1)
        var bgImportSummary = LibraryImportSummary()
        _ = try ZipArchiveImport.importArchive(bgZip, into: libBgOut, temporaryRoot: stage, summary: &bgImportSummary)
        #expect(bgImportSummary.imported == 1 && bgImportSummary.failed == 0)
        let reimportedBg = try #require(LibraryScanner(root: libBgOut).scan().meetings.first)
        #expect(reimportedBg.backgroundSpeakerIDs == ["spk-2"])
        #expect(reimportedBg.summaryRecord == nil)
        #expect(reimportedBg.summaryMarkdown == publicText)
    }

    @Test("Localized Q2 manifest labels for explicitly unnamed x.meeting.speakers preserve canonical digest across scan, direct open, and under-lock save")
    func unnamedLocalizedManifestLabelPreservesVerifiedSummaryAcrossScanDirectOpenAndSave() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("LocalizedUnnamedSpeaker-\(UUID().uuidString)", isDirectory: true)
        let lib = root.appendingPathComponent("Lib", isDirectory: true)
        try FileManager.default.createDirectory(at: lib, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let publicText = "# Public Summary\n\nPublic fallback."
        let baseURL = try makeReceivedOpusWithPublicSummary(in: root, publicSummary: publicText)
        let baseBytes = try Data(contentsOf: baseURL)
        let baseFile = try ZirmetoReader.read(baseBytes)

        // Canonical digest as generated on the exporting Mac before Q2 Italian manifest projection:
        // - spk-1: unnamed (no label) -> "Speaker 1" (manifest carries localized "Voce 1")
        // - spk-2: unnamed with explicit D48 track label -> "Parlante 19"
        // - spk-3: user-named -> "Alice"
        // - spk-4: recognised -> "Bob"
        // - spk-5: source -> "Me"
        // - spk-6: unnamed background -> excluded from foreground transcript
        let canonicalTranscript = [
            "Speaker 1: First point.",
            "Parlante 19: Track label point.",
            "Alice: User named point.",
            "Bob: Recognised point.",
            "Me: Source named point.",
        ].joined(separator: "\n")
        let canonicalDigest = MeetingSummaryStore.transcriptDigest(for: canonicalTranscript)
        let verifiedRecord = MeetingSummaryRecord(
            markdown: "# Meeting Summary\n\n## Overview\nVerified summary from Italian export.",
            modelId: "gemma-4-e4b-it-q4_k_m@" + String(repeating: "7", count: 64),
            promptVersion: "strict-v3-act",
            generatedAtUtc: "2026-12-16T11:00:00Z",
            transcriptDigest: canonicalDigest
        )

        let wordsBody = Data("""
        {"items":[
            {"endMs":200,"speaker":"spk-1","startMs":0,"text":"First point."},
            {"endMs":500,"speaker":"spk-2","startMs":300,"text":"Track label point."},
            {"endMs":800,"speaker":"spk-3","startMs":600,"text":"User named point."},
            {"endMs":1100,"speaker":"spk-4","startMs":900,"text":"Recognised point."},
            {"endMs":1400,"speaker":"spk-5","startMs":1200,"text":"Source named point."},
            {"endMs":1700,"speaker":"spk-6","startMs":1500,"text":"Hidden hallway noise."}
        ],"language":"it"}
        """.utf8)

        let xSpeakers: JSON = .array([
            .object([("id", .string("spk-1")), ("name", .null), ("provenance", .string("unnamed")), ("colourIndex", .number("0"))]),
            .object([("id", .string("spk-2")), ("name", .null), ("provenance", .string("unnamed")), ("colourIndex", .number("1")), ("label", .string("Parlante 19"))]),
            .object([("id", .string("spk-3")), ("name", .string("Alice")), ("provenance", .string("user")), ("colourIndex", .number("2"))]),
            .object([("id", .string("spk-4")), ("name", .string("Bob")), ("provenance", .string("recognised")), ("colourIndex", .number("3"))]),
            .object([("id", .string("spk-5")), ("name", .string("Me")), ("provenance", .string("source")), ("colourIndex", .number("4"))]),
            .object([("id", .string("spk-6")), ("name", .null), ("provenance", .string("unnamed")), ("colourIndex", .number("5")), ("background", .bool(true))]),
        ])
        let manifestSpeakers: JSON = .array([
            .object([("id", .string("spk-1")), ("label", .string("Voce 1"))]),
            .object([("id", .string("spk-2")), ("label", .string("Parlante 19"))]),
            .object([("id", .string("spk-3")), ("label", .string("Alice"))]),
            .object([("id", .string("spk-4")), ("label", .string("Bob"))]),
            .object([("id", .string("spk-5")), ("label", .string("Me"))]),
            .object([("id", .string("spk-6")), ("label", .string("Voce 6"))]),
        ])
        let summaryJSON: JSON = .object([
            ("markdown", .string(verifiedRecord.markdown)),
            ("modelId", .string(verifiedRecord.modelId)),
            ("promptVersion", .string(verifiedRecord.promptVersion)),
            ("generatedAtUtc", .string(verifiedRecord.generatedAtUtc)),
            ("transcriptDigest", .string(verifiedRecord.transcriptDigest)),
        ])
        let xNamespace: JSON = .object([
            ("schema", .number("1")),
            ("sessionId", .string(UUID().uuidString.lowercased())),
            ("origin", .string("Recording")),
            ("namePrefix", .string("2026-12-16--11.00-")),
            ("namePrefixSource", .string("recorded")),
            ("revision", .number("3")),
            ("meeting", .object([
                ("version", .number("1")),
                ("title", .string("Italian Export")),
                ("titleSource", .string("user")),
                ("speakers", xSpeakers),
                ("transcript", .object([("status", .string("done")), ("reference", .null)])),
                ("summary", summaryJSON),
            ])),
            ("automaticTitle", .string("Italian Export")),
        ])

        var manifest = try #require(baseFile.manifest?.raw)
        manifest = try manifest.setting("speakers", to: manifestSpeakers)
        manifest = try manifest.setting("x", to: .object([(CodemyriadNamespace.key, xNamespace)]))
        let italianExportURL = root.appendingPathComponent("italian-export.opus")
        _ = try OpusStreamFile.rewrite(
            baseBytes,
            tags: try PortableMeetingTags.make(manifest: manifest, transcript: wordsBody, wordCount: 6),
            to: italianExportURL
        )

        // 1. Direct open (MeetingPresentation.external) honors x.meeting.speakers and preserves the verified summary.
        let parsedFile = try ZirmetoReader.read(contentsOf: italianExportURL)
        let external = MeetingPresentation.external(parsedFile, url: italianExportURL)
        #expect(external.summaryRecord == verifiedRecord)
        #expect(external.summaryMarkdown == verifiedRecord.markdown)
        #expect(external.speaker(for: "spk-1")?.name == nil)
        #expect(external.speaker(for: "spk-1")?.provenance == .unnamed)
        #expect(external.speaker(for: "spk-1")?.label == nil)
        #expect(external.speaker(for: "spk-2")?.label == "Parlante 19")
        #expect(external.speaker(for: "spk-3")?.name == "Alice")
        #expect(external.speaker(for: "spk-4")?.name == "Bob")
        #expect(external.speaker(for: "spk-5")?.name == "Me")
        #expect(external.backgroundSpeakerIDs == ["spk-6"])

        // 2. Re-import + LibraryScanner preserves the verified summary and canonical digest.
        let imported = try LibraryImport.copy(italianExportURL, into: lib)
        #expect(imported.summaryRecord == verifiedRecord)
        #expect(imported.summaryMarkdown == verifiedRecord.markdown)
        #expect(imported.speaker(for: "spk-1")?.name == nil)
        #expect(imported.speaker(for: "spk-1")?.provenance == .unnamed)
        #expect(imported.speaker(for: "spk-1")?.label == nil)
        #expect(imported.speaker(for: "spk-2")?.label == "Parlante 19")
        #expect(imported.speaker(for: "spk-3")?.name == "Alice")
        #expect(imported.speaker(for: "spk-4")?.name == "Bob")
        #expect(imported.speaker(for: "spk-5")?.name == "Me")
        #expect(imported.backgroundSpeakerIDs == ["spk-6"])
        #expect(MeetingSummaryStore.transcriptDigest(for: imported) == canonicalDigest)

        // 3. Under-lock save recomputes the identical canonical digest and allows regeneration.
        let regenerated = MeetingSummaryRecord(
            markdown: "# Meeting Summary\n\n## Overview\nRegenerated after Italian re-import.",
            modelId: "gemma-4-e4b-it-q4_k_m@" + String(repeating: "8", count: 64),
            promptVersion: "strict-v3-act",
            generatedAtUtc: "2026-12-16T11:15:00Z",
            transcriptDigest: canonicalDigest
        )
        #expect(try MeetingSummaryStore.save(regenerated, for: imported).saved == true)
        let rescanned = try #require(LibraryScanner(root: lib).meeting(at: imported.folder))
        #expect(rescanned.summaryRecord == regenerated)
        #expect(rescanned.summaryMarkdown == regenerated.markdown)
    }

    @Test("Batch clear removes former personal names from resolved labels, model input, digest, and private export while preserving genuine D48 track labels")
    func batchClearRemovesPersonalNameAcrossImmediateToggleAndRenameWhilePreservingD48Labels() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("BatchClearPrivacy-\(UUID().uuidString)", isDirectory: true)
        let lib = root.appendingPathComponent("Lib", isDirectory: true)
        let libOut = root.appendingPathComponent("LibOut", isDirectory: true)
        let libForeign = root.appendingPathComponent("LibForeign", isDirectory: true)
        try FileManager.default.createDirectory(at: lib, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: libOut, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: libForeign, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let publicText = "# Public Summary\n\nPublic fallback."
        let baseURL = try makeReceivedOpusWithPublicSummary(in: root, publicSummary: publicText)
        let baseBytes = try Data(contentsOf: baseURL)
        let baseFile = try ZirmetoReader.read(baseBytes)

        let canonicalTranscript = [
            "Speaker 1: First point.",
            "Parlante 19: Track label point.",
            "Alice: User named point.",
            "Bob: Recognised point.",
            "Me: Source named point.",
        ].joined(separator: "\n")
        let canonicalDigest = MeetingSummaryStore.transcriptDigest(for: canonicalTranscript)
        let verifiedRecord = MeetingSummaryRecord(
            markdown: "# Meeting Summary\n\n## Overview\nVerified summary naming Alice.",
            modelId: "gemma-4-e4b-it-q4_k_m@" + String(repeating: "7", count: 64),
            promptVersion: "strict-v3-act",
            generatedAtUtc: "2026-12-16T11:00:00Z",
            transcriptDigest: canonicalDigest
        )

        let wordsBody = Data("""
        {"items":[
            {"endMs":200,"speaker":"spk-1","startMs":0,"text":"First point."},
            {"endMs":500,"speaker":"spk-2","startMs":300,"text":"Track label point."},
            {"endMs":800,"speaker":"spk-3","startMs":600,"text":"User named point."},
            {"endMs":1100,"speaker":"spk-4","startMs":900,"text":"Recognised point."},
            {"endMs":1400,"speaker":"spk-5","startMs":1200,"text":"Source named point."},
            {"endMs":1700,"speaker":"spk-6","startMs":1500,"text":"Hidden hallway noise."}
        ],"language":"it"}
        """.utf8)

        let xSpeakers: JSON = .array([
            .object([("id", .string("spk-1")), ("name", .null), ("provenance", .string("unnamed")), ("colourIndex", .number("0"))]),
            .object([("id", .string("spk-2")), ("name", .null), ("provenance", .string("unnamed")), ("colourIndex", .number("1")), ("label", .string("Parlante 19"))]),
            .object([("id", .string("spk-3")), ("name", .string("Alice")), ("provenance", .string("user")), ("colourIndex", .number("2"))]),
            .object([("id", .string("spk-4")), ("name", .string("Bob")), ("provenance", .string("recognised")), ("colourIndex", .number("3"))]),
            .object([("id", .string("spk-5")), ("name", .string("Me")), ("provenance", .string("source")), ("colourIndex", .number("4"))]),
            .object([("id", .string("spk-6")), ("name", .null), ("provenance", .string("unnamed")), ("colourIndex", .number("5")), ("background", .bool(true))]),
        ])
        let manifestSpeakers: JSON = .array([
            .object([("id", .string("spk-1")), ("label", .string("Voce 1"))]),
            .object([("id", .string("spk-2")), ("label", .string("Parlante 19"))]),
            .object([("id", .string("spk-3")), ("label", .string("Alice"))]),
            .object([("id", .string("spk-4")), ("label", .string("Bob"))]),
            .object([("id", .string("spk-5")), ("label", .string("Me"))]),
            .object([("id", .string("spk-6")), ("label", .string("Voce 6"))]),
        ])
        let summaryJSON: JSON = .object([
            ("markdown", .string(verifiedRecord.markdown)),
            ("modelId", .string(verifiedRecord.modelId)),
            ("promptVersion", .string(verifiedRecord.promptVersion)),
            ("generatedAtUtc", .string(verifiedRecord.generatedAtUtc)),
            ("transcriptDigest", .string(verifiedRecord.transcriptDigest)),
        ])
        let xNamespace: JSON = .object([
            ("schema", .number("1")),
            ("sessionId", .string(UUID().uuidString.lowercased())),
            ("origin", .string("Recording")),
            ("namePrefix", .string("2026-12-16--11.00-")),
            ("namePrefixSource", .string("recorded")),
            ("revision", .number("3")),
            ("meeting", .object([
                ("version", .number("1")),
                ("title", .string("Italian Export")),
                ("titleSource", .string("user")),
                ("speakers", xSpeakers),
                ("transcript", .object([("status", .string("done")), ("reference", .null)])),
                ("summary", summaryJSON),
            ])),
            ("automaticTitle", .string("Italian Export")),
        ])

        var manifest = try #require(baseFile.manifest?.raw)
        manifest = try manifest.setting("speakers", to: manifestSpeakers)
        manifest = try manifest.setting("x", to: .object([(CodemyriadNamespace.key, xNamespace)]))
        let italianExportURL = root.appendingPathComponent("italian-export.opus")
        _ = try OpusStreamFile.rewrite(
            baseBytes,
            tags: try PortableMeetingTags.make(manifest: manifest, transcript: wordsBody, wordCount: 6),
            to: italianExportURL
        )

        let imported = try LibraryImport.copy(italianExportURL, into: lib)
        #expect(imported.summaryRecord == verifiedRecord)
        #expect(imported.speaker(for: "spk-3")?.name == "Alice")
        #expect(imported.speaker(for: "spk-3")?.label == nil)

        let originalOpusURL = try #require(imported.audioFiles.first)
        let originalOpusBytes = try Data(contentsOf: originalOpusURL)
        let originalWordsSnapshot = imported.writtenTranscriptItems.map { "\($0.speaker):\($0.text)" }

        // 1. Immediate .batch clear of Alice (spk-3), matching performBatchSpeakerSave with an empty draft.
        try SpeakerEdits.apply(.batch([.init(speaker: "spk-3", name: "")]), to: imported, roots: [lib])
        let afterImmediateClear = try #require(LibraryScanner(root: lib).meeting(at: imported.folder))
        let clearedAlice = try #require(afterImmediateClear.speaker(for: "spk-3"))
        #expect(clearedAlice.name == nil)
        #expect(clearedAlice.provenance == .unnamed)
        #expect(clearedAlice.label == nil)
        #expect(!clearedAlice.displayName.contains("Alice"))

        let immediateModelInput = MeetingSummaryStore.transcriptText(for: afterImmediateClear)
        #expect(!immediateModelInput.contains("Alice"))
        #expect(immediateModelInput.contains("Speaker 3: User named point."))
        #expect(immediateModelInput.contains("Parlante 19: Track label point."))

        let immediateDigest = try #require(MeetingSummaryStore.transcriptDigest(for: afterImmediateClear))
        #expect(immediateDigest != canonicalDigest)
        #expect(afterImmediateClear.summaryRecord == nil)
        #expect(afterImmediateClear.summaryMarkdown == publicText)
        #expect(afterImmediateClear.publicSummaryMarkdown == publicText)
        #expect(try Data(contentsOf: originalOpusURL) == originalOpusBytes)
        #expect(afterImmediateClear.writtenTranscriptItems.map { "\($0.speaker):\($0.text)" } == originalWordsSnapshot)

        let privateExport1 = try MeetingFileExporter.zirmeto(afterImmediateClear, assets: nil, temporaryRoot: root, includePrivateData: true)
        let exportedFile1 = try ZirmetoReader.read(contentsOf: privateExport1.url)
        #expect(exportedFile1.state == .ok)
        #expect(exportedFile1.manifest?.summaryMarkdown == publicText)
        #expect(exportedFile1.manifest?.raw["summary"]?["provenance"]?.string == "public-origin")
        let exportedManifestSpeakers1 = Dictionary(uniqueKeysWithValues: (exportedFile1.manifest?.speakers ?? []).map { ($0.id, $0.label) })
        #expect(exportedManifestSpeakers1["spk-1"] == "Voce 1")
        #expect(exportedManifestSpeakers1["spk-2"] == "Parlante 19")
        #expect(exportedManifestSpeakers1["spk-3"]?.contains("Alice") == false)
        let exportedXSpeakers1 = try #require(exportedFile1.manifest?.raw["x"]?[CodemyriadNamespace.key]?["meeting"]?["speakers"]?.array)
        let exportedXSpk3 = try #require(exportedXSpeakers1.first { $0["id"]?.string == "spk-3" })
        #expect(exportedXSpk3["name"] == .null)
        #expect(exportedXSpk3["provenance"] == .string("unnamed"))
        #expect(exportedXSpk3["nameCleared"] == .bool(true))
        #expect(exportedXSpk3["label"] == nil)

        let reimported1 = try LibraryImport.copy(privateExport1.url, into: libOut)
        #expect(reimported1.speaker(for: "spk-3")?.name == nil)
        #expect(reimported1.speaker(for: "spk-3")?.label == nil)
        #expect(reimported1.speaker(for: "spk-3")?.displayName.contains("Alice") == false)
        #expect(reimported1.speaker(for: "spk-2")?.label == "Parlante 19")
        #expect(reimported1.summaryRecord == nil)
        #expect(reimported1.summaryMarkdown == publicText)

        // 2. Toggle background first, then un-background and clear (spk-4 Bob).
        try SpeakerEdits.apply(.batch([.init(speaker: "spk-4", background: true)]), to: afterImmediateClear, roots: [lib])
        let afterBgToggle = try #require(LibraryScanner(root: lib).meeting(at: imported.folder))
        #expect(afterBgToggle.speaker(for: "spk-4")?.background == true)
        try SpeakerEdits.apply(.batch([.init(speaker: "spk-4", name: "", background: false)]), to: afterBgToggle, roots: [lib])
        let afterBgThenClear = try #require(LibraryScanner(root: lib).meeting(at: imported.folder))
        let clearedBob = try #require(afterBgThenClear.speaker(for: "spk-4"))
        #expect(clearedBob.name == nil)
        #expect(clearedBob.provenance == .unnamed)
        #expect(clearedBob.label == nil)
        #expect(!clearedBob.background)
        #expect(!clearedBob.displayName.contains("Bob"))
        let afterBobInput = MeetingSummaryStore.transcriptText(for: afterBgThenClear)
        #expect(!afterBobInput.contains("Bob"))
        #expect(afterBobInput.contains("Speaker 4: Recognised point."))

        // 3. Rename first, then clear (spk-5 Me -> Maya -> "").
        try SpeakerEdits.apply(.batch([.init(speaker: "spk-5", name: "Maya")]), to: afterBgThenClear, roots: [lib])
        let afterRename = try #require(LibraryScanner(root: lib).meeting(at: imported.folder))
        #expect(afterRename.speaker(for: "spk-5")?.name == "Maya")
        try SpeakerEdits.apply(.batch([.init(speaker: "spk-5", name: "")]), to: afterRename, roots: [lib])
        let afterRenameThenClear = try #require(LibraryScanner(root: lib).meeting(at: imported.folder))
        let clearedMe = try #require(afterRenameThenClear.speaker(for: "spk-5"))
        #expect(clearedMe.name == nil)
        #expect(clearedMe.provenance == .unnamed)
        #expect(clearedMe.label == nil)
        #expect(!clearedMe.displayName.contains("Me"))
        #expect(!clearedMe.displayName.contains("Maya"))
        let afterMeInput = MeetingSummaryStore.transcriptText(for: afterRenameThenClear)
        #expect(!afterMeInput.contains("Me:"))
        #expect(!afterMeInput.contains("Maya"))
        #expect(afterMeInput.contains("Speaker 5: Source named point."))

        // 4. Genuine separate D48 track label survives rename + clear (spk-2 Parlante 19 -> Carla -> "").
        try SpeakerEdits.apply(.batch([.init(speaker: "spk-2", name: "Carla")]), to: afterRenameThenClear, roots: [lib])
        let afterD48Rename = try #require(LibraryScanner(root: lib).meeting(at: imported.folder))
        #expect(afterD48Rename.speaker(for: "spk-2")?.name == "Carla")
        #expect(afterD48Rename.speaker(for: "spk-2")?.label == "Parlante 19")
        try SpeakerEdits.apply(.batch([.init(speaker: "spk-2", name: "")]), to: afterD48Rename, roots: [lib])
        let afterD48Clear = try #require(LibraryScanner(root: lib).meeting(at: imported.folder))
        let clearedD48 = try #require(afterD48Clear.speaker(for: "spk-2"))
        #expect(clearedD48.name == nil)
        #expect(clearedD48.provenance == .unnamed)
        #expect(clearedD48.label == "Parlante 19")
        #expect(clearedD48.displayName == "Parlante 19")
        let finalModelInput = MeetingSummaryStore.transcriptText(for: afterD48Clear)
        #expect(!finalModelInput.contains("Carla"))
        #expect(finalModelInput.contains("Parlante 19: Track label point."))

        let privateExport2 = try MeetingFileExporter.zirmeto(afterD48Clear, assets: nil, temporaryRoot: root, includePrivateData: true)
        let exportedFile2 = try ZirmetoReader.read(contentsOf: privateExport2.url)
        let exportedManifestSpeakers2 = Dictionary(uniqueKeysWithValues: (exportedFile2.manifest?.speakers ?? []).map { ($0.id, $0.label) })
        #expect(exportedManifestSpeakers2["spk-1"] == "Voce 1")
        #expect(exportedManifestSpeakers2["spk-2"] == "Parlante 19")
        #expect(exportedManifestSpeakers2["spk-3"]?.contains("Alice") == false)
        #expect(exportedManifestSpeakers2["spk-4"]?.contains("Bob") == false)
        #expect(exportedManifestSpeakers2["spk-5"]?.contains("Me") == false)
        #expect(exportedManifestSpeakers2["spk-5"]?.contains("Maya") == false)
        let exportedXSpeakers2 = try #require(exportedFile2.manifest?.raw["x"]?[CodemyriadNamespace.key]?["meeting"]?["speakers"]?.array)
        let exportedXSpk2 = try #require(exportedXSpeakers2.first { $0["id"]?.string == "spk-2" })
        #expect(exportedXSpk2["name"] == .null)
        #expect(exportedXSpk2["nameCleared"] == .bool(true))
        #expect(exportedXSpk2["label"] == .string("Parlante 19"))
        for id in ["spk-3", "spk-4", "spk-5"] {
            let entry = try #require(exportedXSpeakers2.first { $0["id"]?.string == id })
            #expect(entry["name"] == .null)
            #expect(entry["nameCleared"] == .bool(true))
            #expect(entry["label"] == nil)
        }

        // 5. Foreign manifest without x namespace never persists manifest names as private fallback labels.
        let foreignImported = try LibraryImport.copy(baseURL, into: libForeign)
        let foreignDigest = try #require(MeetingSummaryStore.transcriptDigest(for: foreignImported))
        let foreignSummary = MeetingSummaryRecord(
            markdown: "# Meeting Summary\n\n## Overview\nForeign verified summary.",
            modelId: "gemma-4-e4b-it-q4_k_m@" + String(repeating: "9", count: 64),
            promptVersion: "strict-v3-act",
            generatedAtUtc: "2026-12-16T12:00:00Z",
            transcriptDigest: foreignDigest
        )
        #expect(try MeetingSummaryStore.save(foreignSummary, for: foreignImported).saved == true)
        let foreignWithSummary = try #require(LibraryScanner(root: libForeign).meeting(at: foreignImported.folder))
        #expect(foreignWithSummary.summaryRecord == foreignSummary)

        // Immediate clear on spk-1 (Alice) + toggle-background-then-clear on spk-2 (Bob).
        try SpeakerEdits.apply(.batch([.init(speaker: "spk-1", name: ""), .init(speaker: "spk-2", background: true)]), to: foreignWithSummary, roots: [libForeign])
        let foreignStep1 = try #require(LibraryScanner(root: libForeign).meeting(at: foreignImported.folder))
        #expect(foreignStep1.speaker(for: "spk-1")?.name == nil)
        #expect(foreignStep1.speaker(for: "spk-1")?.label == nil)
        #expect(foreignStep1.summaryRecord == nil)
        #expect(foreignStep1.summaryMarkdown == publicText)

        try SpeakerEdits.apply(.batch([.init(speaker: "spk-2", name: "", background: false)]), to: foreignStep1, roots: [libForeign])
        let foreignStep2 = try #require(LibraryScanner(root: libForeign).meeting(at: foreignImported.folder))
        #expect(foreignStep2.speaker(for: "spk-1")?.name == nil)
        #expect(foreignStep2.speaker(for: "spk-1")?.label == nil)
        #expect(foreignStep2.speaker(for: "spk-2")?.name == nil)
        #expect(foreignStep2.speaker(for: "spk-2")?.label == nil)
        let foreignModelInput = MeetingSummaryStore.transcriptText(for: foreignStep2)
        #expect(!foreignModelInput.contains("Alice"))
        #expect(!foreignModelInput.contains("Bob"))
        #expect(MeetingSummaryStore.transcriptDigest(for: foreignStep2) != foreignDigest)

        let foreignMetadata = try JSONParser.parse(Data(contentsOf: foreignImported.folder.appendingPathComponent("meeting.json")))
        let foreignStoredSpeakers = try #require(foreignMetadata["speakers"]?.array)
        for id in ["spk-1", "spk-2"] {
            let entry = try #require(foreignStoredSpeakers.first { $0["id"]?.string == id })
            #expect(entry["label"] == nil)
            #expect(entry["nameCleared"] == .bool(true))
        }
    }

    @Test("Upgraded-library legacy projected labels on received speakers are ignored across scan, digest, save, and private/public export while preserving D48 and own labels")
    func upgradedLibraryUntrustedReceivedLabelsIgnoredAcrossScanSaveAndExports() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("UpgradedLegacyLabelPrivacy-\(UUID().uuidString)", isDirectory: true)
        let libBatch = root.appendingPathComponent("LibBatch", isDirectory: true)
        let libName = root.appendingPathComponent("LibName", isDirectory: true)
        let libCleared = root.appendingPathComponent("LibCleared", isDirectory: true)
        let libReimport = root.appendingPathComponent("LibReimport", isDirectory: true)
        let libForeign = root.appendingPathComponent("LibForeign", isDirectory: true)
        for dir in [libBatch, libName, libCleared, libReimport, libForeign] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        defer { try? FileManager.default.removeItem(at: root) }

        let publicText = "# Public Summary\n\nPublic fallback."
        let baseURL = try makeReceivedOpusWithPublicSummary(in: root, publicSummary: publicText)
        let baseBytes = try Data(contentsOf: baseURL)
        let baseFile = try ZirmetoReader.read(baseBytes)

        let canonicalTranscript = [
            "Speaker 1: First point.",
            "Parlante 19: Track label point.",
            "Alice: User named point.",
            "Bob: Recognised point.",
            "Me: Source named point.",
        ].joined(separator: "\n")
        let canonicalDigest = MeetingSummaryStore.transcriptDigest(for: canonicalTranscript)
        let oldRecord = MeetingSummaryRecord(
            markdown: "# Meeting Summary\n\n## Overview\nVerified summary naming Alice.",
            modelId: "gemma-4-e4b-it-q4_k_m@" + String(repeating: "7", count: 64),
            promptVersion: "strict-v3-act",
            generatedAtUtc: "2026-12-16T11:00:00Z",
            transcriptDigest: canonicalDigest
        )
        let wordsBody = Data("""
        {"items":[
            {"endMs":200,"speaker":"spk-1","startMs":0,"text":"First point."},
            {"endMs":500,"speaker":"spk-2","startMs":300,"text":"Track label point."},
            {"endMs":800,"speaker":"spk-3","startMs":600,"text":"User named point."},
            {"endMs":1100,"speaker":"spk-4","startMs":900,"text":"Recognised point."},
            {"endMs":1400,"speaker":"spk-5","startMs":1200,"text":"Source named point."},
            {"endMs":1700,"speaker":"spk-6","startMs":1500,"text":"Hidden hallway noise."}
        ],"language":"it"}
        """.utf8)
        let xSpeakers: JSON = .array([
            .object([("id", .string("spk-1")), ("name", .null), ("provenance", .string("unnamed")), ("colourIndex", .number("0"))]),
            .object([("id", .string("spk-2")), ("name", .null), ("provenance", .string("unnamed")), ("colourIndex", .number("1")), ("label", .string("Parlante 19"))]),
            .object([("id", .string("spk-3")), ("name", .string("Alice")), ("provenance", .string("user")), ("colourIndex", .number("2")), ("futureTag", .string("keep-x"))]),
            .object([("id", .string("spk-4")), ("name", .string("Bob")), ("provenance", .string("recognised")), ("colourIndex", .number("3"))]),
            .object([("id", .string("spk-5")), ("name", .string("Me")), ("provenance", .string("source")), ("colourIndex", .number("4"))]),
            .object([("id", .string("spk-6")), ("name", .null), ("provenance", .string("unnamed")), ("colourIndex", .number("5")), ("background", .bool(true))]),
        ])
        let manifestSpeakers: JSON = .array([
            .object([("id", .string("spk-1")), ("label", .string("Voce 1"))]),
            .object([("id", .string("spk-2")), ("label", .string("Parlante 19"))]),
            .object([("id", .string("spk-3")), ("label", .string("Alice")), ("futureManifest", .bool(true))]),
            .object([("id", .string("spk-4")), ("label", .string("Bob"))]),
            .object([("id", .string("spk-5")), ("label", .string("Me"))]),
            .object([("id", .string("spk-6")), ("label", .string("Voce 6"))]),
        ])
        let summaryJSON: JSON = .object([
            ("markdown", .string(oldRecord.markdown)),
            ("modelId", .string(oldRecord.modelId)),
            ("promptVersion", .string(oldRecord.promptVersion)),
            ("generatedAtUtc", .string(oldRecord.generatedAtUtc)),
            ("transcriptDigest", .string(oldRecord.transcriptDigest)),
        ])
        let xNamespace: JSON = .object([
            ("schema", .number("1")),
            ("sessionId", .string(UUID().uuidString.lowercased())),
            ("origin", .string("Recording")),
            ("namePrefix", .string("2026-12-16--11.00-")),
            ("namePrefixSource", .string("recorded")),
            ("revision", .number("3")),
            ("meeting", .object([
                ("version", .number("1")),
                ("title", .string("Italian Export")),
                ("titleSource", .string("user")),
                ("speakers", xSpeakers),
                ("transcript", .object([("status", .string("done")), ("reference", .null)])),
                ("summary", summaryJSON),
            ])),
            ("automaticTitle", .string("Italian Export")),
        ])
        var manifest = try #require(baseFile.manifest?.raw)
        manifest = try manifest.setting("speakers", to: manifestSpeakers)
        manifest = try manifest.setting("x", to: .object([(CodemyriadNamespace.key, xNamespace)]))
        let italianURL = root.appendingPathComponent("italian-upgraded.opus")
        _ = try OpusStreamFile.rewrite(
            baseBytes,
            tags: try PortableMeetingTags.make(manifest: manifest, transcript: wordsBody, wordCount: 6),
            to: italianURL
        )

        func verifyClearedAndExports(_ meeting: LibraryMeeting, reimportInto: URL?) throws {
            let spk3 = try #require(meeting.speaker(for: "spk-3"))
            #expect(spk3.name == nil)
            #expect(spk3.provenance == .unnamed)
            #expect(spk3.label == nil)
            #expect(!spk3.displayName.contains("Alice"))
            #expect(!spk3.displayName.contains("Maya"))

            let spk2 = try #require(meeting.speaker(for: "spk-2"))
            #expect(spk2.label == "Parlante 19")
            #expect(spk2.displayName == "Parlante 19")

            let modelInput = MeetingSummaryStore.transcriptText(for: meeting)
            #expect(!modelInput.contains("Alice"))
            #expect(!modelInput.contains("Maya"))
            #expect(modelInput.contains("Speaker 3: User named point."))
            #expect(modelInput.contains("Parlante 19: Track label point."))

            let freshDigest = try #require(MeetingSummaryStore.transcriptDigest(for: meeting))
            #expect(freshDigest != canonicalDigest)
            #expect(meeting.summaryRecord == nil)
            #expect(meeting.summaryMarkdown == publicText)

            // Under-lock digest check rejects stale summary naming Alice and accepts fresh summary.
            #expect(try MeetingSummaryStore.save(oldRecord, for: meeting).saved == false)
            let freshRecord = MeetingSummaryRecord(
                markdown: "# Meeting Summary\n\n## Overview\nRefreshed without Alice.",
                modelId: "gemma-4-e4b-it-q4_k_m@" + String(repeating: "8", count: 64),
                promptVersion: "strict-v3-act",
                generatedAtUtc: "2026-12-16T12:00:00Z",
                transcriptDigest: freshDigest
            )
            #expect(try MeetingSummaryStore.save(freshRecord, for: meeting).saved == true)
            let savedMeeting = try #require(LibraryScanner(root: meeting.folder.deletingLastPathComponent()).meeting(at: meeting.folder))
            #expect(savedMeeting.summaryRecord == freshRecord)

            // Private export omits untrusted Alice from manifest and x.meeting.speakers, preserving D48, Q2, unknowns, and public summary.
            let privateExport = try MeetingFileExporter.zirmeto(savedMeeting, assets: nil, temporaryRoot: root, includePrivateData: true)
            let privateFile = try ZirmetoReader.read(contentsOf: privateExport.url)
            #expect(privateFile.state == .ok)
            #expect(privateFile.manifest?.summaryMarkdown == publicText)
            #expect(privateFile.manifest?.raw["summary"]?["provenance"]?.string == "public-origin")
            let privateManifestSpeakers = try #require(privateFile.manifest?.raw["speakers"]?.array)
            let privateManifestMap = Dictionary(uniqueKeysWithValues: (privateFile.manifest?.speakers ?? []).map { ($0.id, $0.label) })
            #expect(privateManifestMap["spk-1"] == "Voce 1")
            #expect(privateManifestMap["spk-2"] == "Parlante 19")
            #expect(privateManifestMap["spk-3"]?.contains("Alice") == false)
            #expect(privateManifestSpeakers.first { $0["id"]?.string == "spk-3" }?["futureManifest"] == .bool(true))
            let privateXSpeakers = try #require(privateFile.manifest?.raw["x"]?[CodemyriadNamespace.key]?["meeting"]?["speakers"]?.array)
            let privateXSpk3 = try #require(privateXSpeakers.first { $0["id"]?.string == "spk-3" })
            #expect(privateXSpk3["name"] == .null)
            #expect(privateXSpk3["provenance"] == .string("unnamed"))
            #expect(privateXSpk3["nameCleared"] == .bool(true))
            #expect(privateXSpk3["label"] == nil)
            #expect(privateXSpk3["futureTag"] == .string("keep-x"))
            #expect(privateXSpeakers.first { $0["id"]?.string == "spk-2" }?["label"] == .string("Parlante 19"))

            // Public export strips x and also omits untrusted Alice while preserving Q2, D48, and public summary.
            let publicExport = try MeetingFileExporter.zirmeto(savedMeeting, assets: nil, temporaryRoot: root, includePrivateData: false)
            let publicFile = try ZirmetoReader.read(contentsOf: publicExport.url)
            #expect(publicFile.state == .ok)
            #expect(publicFile.manifest?.raw["x"] == nil)
            #expect(publicFile.manifest?.summaryMarkdown == publicText)
            #expect(publicFile.manifest?.raw["summary"]?["provenance"]?.string == "public-origin")
            let publicManifestMap = Dictionary(uniqueKeysWithValues: (publicFile.manifest?.speakers ?? []).map { ($0.id, $0.label) })
            #expect(publicManifestMap["spk-1"] == "Voce 1")
            #expect(publicManifestMap["spk-2"] == "Parlante 19")
            #expect(publicManifestMap["spk-3"]?.contains("Alice") == false)

            if let reimportInto {
                let reimported = try LibraryImport.copy(privateExport.url, into: reimportInto)
                #expect(reimported.speaker(for: "spk-3")?.name == nil)
                #expect(reimported.speaker(for: "spk-3")?.label == nil)
                #expect(reimported.speaker(for: "spk-3")?.displayName.contains("Alice") == false)
                #expect(reimported.speaker(for: "spk-2")?.label == "Parlante 19")
                #expect(reimported.summaryRecord == freshRecord)
            }
        }

        // 1. Seed legacy rename entry and clear Maya via .batch (also verify authentic D48 label survives clear).
        let importedBatch = try LibraryImport.copy(italianURL, into: libBatch)
        let originalBytes = try Data(contentsOf: #require(importedBatch.audioFiles.first))
        let originalWords = importedBatch.writtenTranscriptItems.map { "\($0.speaker):\($0.text)" }
        try MeetingMetadataWriter(directory: importedBatch.folder, id: importedBatch.id).transaction { doc in
            doc["speakers"] = [
                ["id": "spk-2", "name": "Carla", "label": "Parlante 19", "provenance": "user", "colourIndex": 1],
                ["id": "spk-3", "name": "Maya", "label": "Alice", "provenance": "user", "colourIndex": 2],
            ]
        }
        let seededBatch = try #require(LibraryScanner(root: libBatch).meeting(at: importedBatch.folder))
        #expect(seededBatch.speaker(for: "spk-3")?.name == "Maya")
        #expect(seededBatch.speaker(for: "spk-3")?.label == nil)
        #expect(seededBatch.speaker(for: "spk-2")?.label == "Parlante 19")
        try SpeakerEdits.apply(.batch([.init(speaker: "spk-2", name: ""), .init(speaker: "spk-3", name: "")]), to: seededBatch, roots: [libBatch])
        let afterBatchClear = try #require(LibraryScanner(root: libBatch).meeting(at: importedBatch.folder))
        try verifyClearedAndExports(afterBatchClear, reimportInto: libReimport)
        #expect(try Data(contentsOf: #require(afterBatchClear.audioFiles.first)) == originalBytes)
        #expect(afterBatchClear.writtenTranscriptItems.map { "\($0.speaker):\($0.text)" } == originalWords)

        // 2. Seed legacy rename entry and clear Maya via .name.
        let importedName = try LibraryImport.copy(italianURL, into: libName)
        try MeetingMetadataWriter(directory: importedName.folder, id: importedName.id).transaction { doc in
            doc["speakers"] = [
                ["id": "spk-3", "name": "Maya", "label": "Alice", "provenance": "user", "colourIndex": 2],
            ]
        }
        let seededName = try #require(LibraryScanner(root: libName).meeting(at: importedName.folder))
        try SpeakerEdits.apply(.name(speaker: "spk-3", value: ""), to: seededName, roots: [libName])
        let afterNameClear = try #require(LibraryScanner(root: libName).meeting(at: importedName.folder))
        try verifyClearedAndExports(afterNameClear, reimportInto: nil)

        // 3. Already-cleared saved name on newly scanned meeting without further edits.
        let importedCleared = try LibraryImport.copy(italianURL, into: libCleared)
        try MeetingMetadataWriter(directory: importedCleared.folder, id: importedCleared.id).transaction { doc in
            doc["speakers"] = [
                ["id": "spk-3", "name": NSNull(), "label": "Alice", "provenance": "unnamed", "nameCleared": true, "colourIndex": 2],
            ]
        }
        let scannedAlreadyCleared = try #require(LibraryScanner(root: libCleared).meeting(at: importedCleared.folder))
        try verifyClearedAndExports(scannedAlreadyCleared, reimportInto: nil)

        // 4. Foreign .opus without x namespace strips untrusted label on CodemyriadNamespace.make while keeping unknown fields,
        //    and own-recording labels remain trusted.
        let importedForeign = try LibraryImport.copy(baseURL, into: libForeign)
        try MeetingMetadataWriter(directory: importedForeign.folder, id: importedForeign.id).transaction { doc in
            doc["speakers"] = [
                ["id": "spk-1", "name": NSNull(), "label": "Alice", "provenance": "unnamed", "nameCleared": true, "colourIndex": 0, "unknownLocal": "stay"],
            ]
        }
        let scannedForeign = try #require(LibraryScanner(root: libForeign).meeting(at: importedForeign.folder))
        #expect(scannedForeign.speaker(for: "spk-1")?.label == nil)
        #expect(scannedForeign.speaker(for: "spk-1")?.displayName.contains("Alice") == false)
        let foreignPrivate = try MeetingFileExporter.zirmeto(scannedForeign, assets: nil, temporaryRoot: root, includePrivateData: true)
        let foreignPrivateFile = try ZirmetoReader.read(contentsOf: foreignPrivate.url)
        let foreignXSpk1 = try #require(foreignPrivateFile.manifest?.raw["x"]?[CodemyriadNamespace.key]?["meeting"]?["speakers"]?.array?.first { $0["id"]?.string == "spk-1" })
        #expect(foreignXSpk1["label"] == nil)
        #expect(foreignXSpk1["unknownLocal"] == .string("stay"))
        #expect(foreignPrivateFile.manifest?.speakers.first { $0.id == "spk-1" }?.label.contains("Alice") == false)
        let foreignPublic = try MeetingFileExporter.zirmeto(scannedForeign, assets: nil, temporaryRoot: root, includePrivateData: false)
        let foreignPublicFile = try ZirmetoReader.read(contentsOf: foreignPublic.url)
        #expect(foreignPublicFile.manifest?.raw["x"] == nil)
        #expect(foreignPublicFile.manifest?.speakers.first { $0.id == "spk-1" }?.label.contains("Alice") == false)

        #expect(MeetingSummaryStore.trustedOverrideLabel("Microphone", isReceived: false, manifestLabel: "Microphone", authenticLabel: nil, embeddedName: nil) == "Microphone")
    }

    @Test("Upgraded import with omitted speakerMerges resolves trusted embedded merges on scan, save, and re-export while respecting explicit empty Undo")
    func upgradedImportEmbeddedSpeakerMergesFallbackAndExplicitUndo() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("UpgradedImportMerges-\(UUID().uuidString)", isDirectory: true)
        let lib1 = root.appendingPathComponent("Lib1", isDirectory: true)
        let libUpgraded = root.appendingPathComponent("LibUpgraded", isDirectory: true)
        let libReexport = root.appendingPathComponent("LibReexport", isDirectory: true)
        let stage = root.appendingPathComponent("Stage", isDirectory: true)
        for dir in [lib1, libUpgraded, libReexport, stage] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        defer { try? FileManager.default.removeItem(at: root) }

        let publicText = "# Public Summary\n\nPortable text."
        let sourceURL = try makeReceivedOpusWithPublicSummary(in: root, publicSummary: publicText)
        let seed = try LibraryImport.copy(sourceURL, into: lib1)
        try MeetingMetadataWriter(directory: seed.folder, id: seed.id).transaction { doc in
            doc["speakerMerges"] = [["from": "spk-2", "into": "spk-1"]]
        }
        let mergedSeed = try #require(LibraryScanner(root: lib1).meeting(at: seed.folder))
        let mergedDigest = try #require(MeetingSummaryStore.transcriptDigest(for: mergedSeed))
        let embeddedRecord = MeetingSummaryRecord(
            markdown: "# Meeting Summary\n\n## Overview\nMerged private summary.",
            modelId: "gemma-4-e4b-it-q4_k_m@" + String(repeating: "c", count: 64),
            promptVersion: "strict-v3-act",
            generatedAtUtc: "2026-12-16T10:00:00Z",
            transcriptDigest: mergedDigest
        )
        #expect(try MeetingSummaryStore.save(embeddedRecord, for: mergedSeed).saved == true)
        let readySeed = try #require(LibraryScanner(root: lib1).meeting(at: seed.folder))
        let portableExport = try MeetingFileExporter.zirmeto(readySeed, assets: nil, temporaryRoot: root, includePrivateData: true)

        // Direct open resolves embedded merges and preserves the private summary.
        let directOpened = MeetingPresentation.external(try ZirmetoReader.read(contentsOf: portableExport.url), url: portableExport.url)
        #expect(directOpened.mergedInto == ["spk-2": "spk-1"])
        #expect(directOpened.summaryRecord == embeddedRecord)

        // Simulate an older importer that omitted both `speakerMerges` and `summary` from meeting.json.
        let imported = try LibraryImport.copy(portableExport.url, into: libUpgraded)
        try MeetingMetadataWriter(directory: imported.folder, id: imported.id).transaction { doc in
            doc.removeValue(forKey: "speakerMerges")
            doc.removeValue(forKey: "summary")
        }

        // 1. Scan falls back to trusted embedded merges and matches direct open + keeps valid private summary.
        let upgraded = try #require(LibraryScanner(root: libUpgraded).meeting(at: imported.folder))
        #expect(upgraded.mergedInto == ["spk-2": "spk-1"])
        #expect(upgraded.speakerMergeCount == 1)
        #expect(upgraded.speakers.map(\.id) == ["spk-1"])
        #expect(upgraded.summaryRecord == embeddedRecord)
        #expect(upgraded.summaryMarkdown == embeddedRecord.markdown)
        // Untouched upgraded import still qualifies for byte-identical ZIP direct copy.
        #expect(try BulkZipExporter.directCopySourceURL(for: upgraded) != nil)

        // 2. Under-lock save resolves the same embedded merges and accepts a regenerated summary for mergedDigest.
        let refreshed = MeetingSummaryRecord(
            markdown: "# Meeting Summary\n\n## Overview\nRegenerated on upgraded import.",
            modelId: "gemma-4-e4b-it-q4_k_m@" + String(repeating: "d", count: 64),
            promptVersion: "strict-v3-act",
            generatedAtUtc: "2026-12-16T11:00:00Z",
            transcriptDigest: mergedDigest
        )
        #expect(try MeetingSummaryStore.save(refreshed, for: upgraded).saved == true)
        let afterSave = try #require(LibraryScanner(root: libUpgraded).meeting(at: imported.folder))
        #expect(afterSave.summaryRecord == refreshed)

        // 3. Re-export (private + public-only + ZIP) preserves merges, Q2 labels, and refreshed private summary.
        let rePrivate = try MeetingFileExporter.zirmeto(afterSave, assets: nil, temporaryRoot: root, includePrivateData: true)
        let rePrivateFile = try ZirmetoReader.read(contentsOf: rePrivate.url)
        let rePrivateLabels = Dictionary(uniqueKeysWithValues: (rePrivateFile.manifest?.speakers ?? []).map { ($0.id, $0.label) })
        #expect(rePrivateLabels["spk-1"] == "Alice")
        #expect(rePrivateLabels["spk-2"] == "Alice")
        let rePrivateX = try #require(rePrivateFile.manifest?.raw["x"]?[CodemyriadNamespace.key])
        #expect(rePrivateX["meeting"]?["speakerMerges"]?.array?.count == 1)
        #expect(MeetingSummaryStore.read(from: rePrivateX) == refreshed)

        let rePublic = try MeetingFileExporter.zirmeto(afterSave, assets: nil, temporaryRoot: root, includePrivateData: false)
        let rePublicFile = try ZirmetoReader.read(contentsOf: rePublic.url)
        #expect(rePublicFile.manifest?.raw["x"] == nil)
        let rePublicLabels = Dictionary(uniqueKeysWithValues: (rePublicFile.manifest?.speakers ?? []).map { ($0.id, $0.label) })
        #expect(rePublicLabels["spk-1"] == "Alice")
        #expect(rePublicLabels["spk-2"] == "Alice")

        let reZip = root.appendingPathComponent("upgraded-reexport.zip")
        #expect(try BulkZipExporter.export([afterSave], to: reZip, assets: nil, temporaryRoot: stage) == 1)
        var reSummary = LibraryImportSummary()
        _ = try ZipArchiveImport.importArchive(reZip, into: libReexport, temporaryRoot: stage, summary: &reSummary)
        #expect(reSummary.imported == 1 && reSummary.failed == 0)
        let reimported = try #require(LibraryScanner(root: libReexport).scan().meetings.first)
        #expect(reimported.mergedInto == ["spk-2": "spk-1"])
        #expect(reimported.summaryRecord == refreshed)

        // 4. Actual SpeakerEdits.apply(.undoMerge) on an upgraded import whose meeting.json omits
        //    `speakerMerges` initializes from trusted embedded history and persists explicit `[]`.
        let rawBeforeUndo = try JSONParser.parse(Data(contentsOf: imported.folder.appendingPathComponent("meeting.json")))
        #expect(rawBeforeUndo["speakerMerges"] == nil)
        try SpeakerEdits.apply(.undoMerge, to: afterSave, roots: [libUpgraded])
        let rawAfterUndo = try JSONParser.parse(Data(contentsOf: imported.folder.appendingPathComponent("meeting.json")))
        #expect(rawAfterUndo["speakerMerges"]?.array == [])
        let afterUndo = try #require(LibraryScanner(root: libUpgraded).meeting(at: imported.folder))
        #expect(afterUndo.mergedInto.isEmpty)
        #expect(afterUndo.speakers.map(\.id) == ["spk-1", "spk-2"])
        #expect(afterUndo.summaryRecord == nil)
        #expect(afterUndo.summaryMarkdown == publicText)
        #expect(try BulkZipExporter.directCopySourceURL(for: afterUndo) == nil)
        // Save with old mergedDigest is rejected under lock because explicit Undo cleared the merge.
        #expect(try MeetingSummaryStore.save(refreshed, for: afterUndo).saved == false)

        // Subsequent merge after Undo works normally on the persisted empty history.
        try SpeakerEdits.apply(.merge(from: "spk-2", into: "spk-1"), to: afterUndo, roots: [libUpgraded])
        let afterRemerge = try #require(LibraryScanner(root: libUpgraded).meeting(at: imported.folder))
        #expect(afterRemerge.mergedInto == ["spk-2": "spk-1"])
        #expect(afterRemerge.speakers.map(\.id) == ["spk-1"])

        // 5. Adding another merge on an upgraded import whose meeting.json omits `speakerMerges`
        //    preserves the embedded merge history rather than discarding it and restoring spk-2.
        let libThreeSeed = root.appendingPathComponent("LibThreeSeed", isDirectory: true)
        let libThreeUpgraded = root.appendingPathComponent("LibThreeUpgraded", isDirectory: true)
        try FileManager.default.createDirectory(at: libThreeSeed, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: libThreeUpgraded, withIntermediateDirectories: true)
        let baseBytes3 = try Data(contentsOf: sourceURL)
        var manifest3 = try #require(ZirmetoReader.read(baseBytes3).manifest?.raw)
        manifest3 = try manifest3.setting("speakers", to: .array([
            .object([("id", .string("spk-1")), ("label", .string("Alice"))]),
            .object([("id", .string("spk-2")), ("label", .string("Bob"))]),
            .object([("id", .string("spk-3")), ("label", .string("Carol"))]),
        ]))
        let words3 = Data("""
        {"items":[{"endMs":400,"speaker":"spk-1","startMs":0,"text":"Hello"},{"endMs":900,"speaker":"spk-2","startMs":500,"text":"Hi"},{"endMs":1400,"speaker":"spk-3","startMs":1000,"text":"Ship it"}],"language":"en"}
        """.utf8)
        let threeURL = root.appendingPathComponent("three-speakers.opus")
        _ = try OpusStreamFile.rewrite(baseBytes3, tags: try PortableMeetingTags.make(manifest: manifest3, transcript: words3, wordCount: 3), to: threeURL)
        let threeSeed = try LibraryImport.copy(threeURL, into: libThreeSeed)
        try SpeakerEdits.apply(.merge(from: "spk-2", into: "spk-1"), to: threeSeed, roots: [libThreeSeed])
        let threeMergedSeed = try #require(LibraryScanner(root: libThreeSeed).meeting(at: threeSeed.folder))
        let threeExport = try MeetingFileExporter.zirmeto(threeMergedSeed, assets: nil, temporaryRoot: root, includePrivateData: true)

        let threeImported = try LibraryImport.copy(threeExport.url, into: libThreeUpgraded)
        try MeetingMetadataWriter(directory: threeImported.folder, id: threeImported.id).transaction { doc in
            doc.removeValue(forKey: "speakerMerges")
        }
        let threeUpgraded = try #require(LibraryScanner(root: libThreeUpgraded).meeting(at: threeImported.folder))
        #expect(threeUpgraded.mergedInto == ["spk-2": "spk-1"])
        #expect(threeUpgraded.speakers.map(\.id) == ["spk-1", "spk-3"])

        // Merge spk-3 into spk-1 directly on the upgraded import -> BOTH spk-2 and spk-3 stay merged!
        try SpeakerEdits.apply(.merge(from: "spk-3", into: "spk-1"), to: threeUpgraded, roots: [libThreeUpgraded])
        let afterSecondMerge = try #require(LibraryScanner(root: libThreeUpgraded).meeting(at: threeImported.folder))
        #expect(afterSecondMerge.speakerMergeCount == 2)
        #expect(afterSecondMerge.mergedInto == ["spk-2": "spk-1", "spk-3": "spk-1"])
        #expect(afterSecondMerge.speakers.map(\.id) == ["spk-1"])

        // First Undo pops spk-3 -> spk-1 while keeping spk-2 -> spk-1; second Undo writes explicit [].
        try SpeakerEdits.apply(.undoMerge, to: afterSecondMerge, roots: [libThreeUpgraded])
        let afterFirstUndo = try #require(LibraryScanner(root: libThreeUpgraded).meeting(at: threeImported.folder))
        #expect(afterFirstUndo.speakerMergeCount == 1)
        #expect(afterFirstUndo.mergedInto == ["spk-2": "spk-1"])
        #expect(afterFirstUndo.speakers.map(\.id) == ["spk-1", "spk-3"])

        try SpeakerEdits.apply(.undoMerge, to: afterFirstUndo, roots: [libThreeUpgraded])
        let afterSecondUndo = try #require(LibraryScanner(root: libThreeUpgraded).meeting(at: threeImported.folder))
        #expect(afterSecondUndo.speakerMergeCount == 0)
        #expect(afterSecondUndo.mergedInto.isEmpty)
        #expect(afterSecondUndo.speakers.map(\.id) == ["spk-1", "spk-2", "spk-3"])
        let threeRawFinal = try JSONParser.parse(Data(contentsOf: threeImported.folder.appendingPathComponent("meeting.json")))
        #expect(threeRawFinal["speakerMerges"]?.array == [])
    }

    @Test("Undoing an imported merge reprojects restored speaker labels in single-file, public-only, and ZIP exports and reimport")
    func undoImportedMergeReprojectsPublicLabelsAcrossExportsAndReimport() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("UndoImportedMergeLabels-\(UUID().uuidString)", isDirectory: true)
        let libImported = root.appendingPathComponent("LibImported", isDirectory: true)
        let libReimportPrivate = root.appendingPathComponent("LibReimportPrivate", isDirectory: true)
        let libReimportPublic = root.appendingPathComponent("LibReimportPublic", isDirectory: true)
        let libReimportZip = root.appendingPathComponent("LibReimportZip", isDirectory: true)
        let stage = root.appendingPathComponent("Stage", isDirectory: true)
        for dir in [libImported, libReimportPrivate, libReimportPublic, libReimportZip, stage] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        defer { try? FileManager.default.removeItem(at: root) }

        let sourceURL = try makeReceivedOpusWithPublicSummary(in: root, publicSummary: nil)
        let baseBytes = try Data(contentsOf: sourceURL)
        var manifest = try #require(ZirmetoReader.read(baseBytes).manifest?.raw)
        // Simulate a portable file exported with Bob (spk-2) merged into Alice (spk-1):
        // public manifest has both spk-1 and spk-2 labeled "Alice", while private x.meeting.speakers
        // retains spk-2's restored identity "Bob" and x.meeting.speakerMerges records spk-2 -> spk-1.
        manifest = try manifest.setting("speakers", to: .array([
            .object([("id", .string("spk-1")), ("label", .string("Alice"))]),
            .object([("id", .string("spk-2")), ("label", .string("Alice"))]),
        ]))
        let xNamespace: JSON = .object([
            ("schema", .number("1")),
            ("sessionId", .string(UUID().uuidString.lowercased())),
            ("origin", .string("Recording")),
            ("namePrefix", .string("2026-12-16--12.00-")),
            ("namePrefixSource", .string("recorded")),
            ("revision", .number("2")),
            ("meeting", .object([
                ("version", .number("1")),
                ("title", .string("Merged Import")),
                ("titleSource", .string("user")),
                ("speakers", .array([
                    .object([("id", .string("spk-1")), ("name", .string("Alice")), ("provenance", .string("user")), ("colourIndex", .number("0"))]),
                    .object([("id", .string("spk-2")), ("name", .string("Bob")), ("provenance", .string("user")), ("colourIndex", .number("1"))]),
                ])),
                ("speakerMerges", .array([
                    .object([("from", .string("spk-2")), ("into", .string("spk-1"))]),
                ])),
                ("transcript", .object([("status", .string("done")), ("reference", .null)])),
            ])),
            ("automaticTitle", .string("Merged Import")),
        ])
        manifest = try manifest.setting("x", to: .object([(CodemyriadNamespace.key, xNamespace)]))
        let wordsBody = Data("""
        {"items":[{"endMs":400,"speaker":"spk-1","startMs":0,"text":"Hello team"},{"endMs":900,"speaker":"spk-2","startMs":500,"text":"Bob speaking"},{"endMs":1400,"speaker":"spk-1","startMs":1000,"text":"Ship Friday"}],"language":"en"}
        """.utf8)
        let mergedImportURL = root.appendingPathComponent("merged-alice-bob.opus")
        _ = try OpusStreamFile.rewrite(baseBytes, tags: try PortableMeetingTags.make(manifest: manifest, transcript: wordsBody, wordCount: 3), to: mergedImportURL)

        let imported = try LibraryImport.copy(mergedImportURL, into: libImported)
        #expect(imported.mergedInto == ["spk-2": "spk-1"])

        // Undo the imported merge locally -> Bob is restored!
        try SpeakerEdits.apply(.undoMerge, to: imported, roots: [libImported])
        let afterUndo = try #require(LibraryScanner(root: libImported).meeting(at: imported.folder))
        #expect(afterUndo.mergedInto.isEmpty)
        #expect(afterUndo.speaker(for: "spk-1")?.displayName == "Alice")
        #expect(afterUndo.speaker(for: "spk-2")?.displayName == "Bob")

        // 1. Single-file private export reprojects spk-2 back to "Bob" in public manifest and clears x.meeting.speakerMerges.
        let privateExport = try MeetingFileExporter.zirmeto(afterUndo, assets: nil, temporaryRoot: root, includePrivateData: true)
        let privateFile = try ZirmetoReader.read(contentsOf: privateExport.url)
        let privateLabels = Dictionary(uniqueKeysWithValues: (privateFile.manifest?.speakers ?? []).map { ($0.id, $0.label) })
        #expect(privateLabels["spk-1"] == "Alice")
        #expect(privateLabels["spk-2"] == "Bob")
        #expect(privateFile.manifest?.raw["x"]?[CodemyriadNamespace.key]?["meeting"]?["speakerMerges"] == nil)
        let reimportedPrivate = try LibraryImport.copy(privateExport.url, into: libReimportPrivate)
        #expect(reimportedPrivate.mergedInto.isEmpty)
        #expect(reimportedPrivate.speaker(for: "spk-1")?.displayName == "Alice")
        #expect(reimportedPrivate.speaker(for: "spk-2")?.displayName == "Bob")

        // 2. Public-only export strips x and also exports spk-1="Alice", spk-2="Bob".
        let publicExport = try MeetingFileExporter.zirmeto(afterUndo, assets: nil, temporaryRoot: root, includePrivateData: false)
        let publicFile = try ZirmetoReader.read(contentsOf: publicExport.url)
        #expect(publicFile.manifest?.raw["x"] == nil)
        let publicLabels = Dictionary(uniqueKeysWithValues: (publicFile.manifest?.speakers ?? []).map { ($0.id, $0.label) })
        #expect(publicLabels["spk-1"] == "Alice")
        #expect(publicLabels["spk-2"] == "Bob")
        let reimportedPublic = try LibraryImport.copy(publicExport.url, into: libReimportPublic)
        #expect(reimportedPublic.speaker(for: "spk-1")?.displayName == "Alice")
        #expect(reimportedPublic.speaker(for: "spk-2")?.displayName == "Bob")

        // 3. Bulk ZIP export and reimport also preserve spk-1="Alice", spk-2="Bob" and no merges.
        let zipURL = root.appendingPathComponent("undo-reprojected.zip")
        #expect(try BulkZipExporter.export([afterUndo], to: zipURL, assets: nil, temporaryRoot: stage) == 1)
        var zipSummary = LibraryImportSummary()
        _ = try ZipArchiveImport.importArchive(zipURL, into: libReimportZip, temporaryRoot: stage, summary: &zipSummary)
        #expect(zipSummary.imported == 1 && zipSummary.failed == 0)
        let reimportedZip = try #require(LibraryScanner(root: libReimportZip).scan().meetings.first)
        #expect(reimportedZip.mergedInto.isEmpty)
        #expect(reimportedZip.speaker(for: "spk-1")?.displayName == "Alice")
        #expect(reimportedZip.speaker(for: "spk-2")?.displayName == "Bob")
        let zipOpus = try ZirmetoReader.read(contentsOf: #require(reimportedZip.audioFiles.first))
        let zipLabels = Dictionary(uniqueKeysWithValues: (zipOpus.manifest?.speakers ?? []).map { ($0.id, $0.label) })
        #expect(zipLabels["spk-1"] == "Alice")
        #expect(zipLabels["spk-2"] == "Bob")
    }

    @Test("Name-only edit or clear on an imported background speaker preserves embedded background flag across summary input, export, and reimport")
    func nameOnlyEditOnImportedBackgroundSpeakerPreservesBackgroundFlag() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("BackgroundNameOnlyEdit-\(UUID().uuidString)", isDirectory: true)
        let libBatch = root.appendingPathComponent("LibBatch", isDirectory: true)
        let libName = root.appendingPathComponent("LibName", isDirectory: true)
        let libReimport = root.appendingPathComponent("LibReimport", isDirectory: true)
        for dir in [libBatch, libName, libReimport] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        defer { try? FileManager.default.removeItem(at: root) }

        let sourceURL = try makeReceivedOpusWithPublicSummary(in: root, publicSummary: nil)
        let baseBytes = try Data(contentsOf: sourceURL)
        var manifest = try #require(ZirmetoReader.read(baseBytes).manifest?.raw)
        let xNamespace: JSON = .object([
            ("schema", .number("1")),
            ("sessionId", .string(UUID().uuidString.lowercased())),
            ("origin", .string("Recording")),
            ("namePrefix", .string("2026-12-16--13.00-")),
            ("namePrefixSource", .string("recorded")),
            ("revision", .number("1")),
            ("meeting", .object([
                ("version", .number("1")),
                ("title", .string("Background Speaker Import")),
                ("titleSource", .string("user")),
                ("speakers", .array([
                    .object([("id", .string("spk-1")), ("name", .string("Alice")), ("provenance", .string("user")), ("colourIndex", .number("0"))]),
                    .object([("id", .string("spk-2")), ("name", .string("Bob")), ("provenance", .string("user")), ("colourIndex", .number("1")), ("background", .bool(true))]),
                ])),
                ("transcript", .object([("status", .string("done")), ("reference", .null)])),
            ])),
            ("automaticTitle", .string("Background Speaker Import")),
        ])
        manifest = try manifest.setting("x", to: .object([(CodemyriadNamespace.key, xNamespace)]))
        let wordsBody = Data("""
        {"items":[{"endMs":400,"speaker":"spk-1","startMs":0,"text":"Hello team"},{"endMs":900,"speaker":"spk-2","startMs":500,"text":"Hallway chatter"},{"endMs":1400,"speaker":"spk-1","startMs":1000,"text":"Ship Friday"}],"language":"en"}
        """.utf8)
        let bgURL = root.appendingPathComponent("imported-bg.opus")
        _ = try OpusStreamFile.rewrite(baseBytes, tags: try PortableMeetingTags.make(manifest: manifest, transcript: wordsBody, wordCount: 3), to: bgURL)

        // 1. Batch name-only edit (background: nil) when no local speaker entry exists in meeting.json.
        let importedBatch = try LibraryImport.copy(bgURL, into: libBatch)
        try MeetingMetadataWriter(directory: importedBatch.folder, id: importedBatch.id).transaction { doc in
            doc["speakers"] = []
        }
        let beforeBatch = try #require(LibraryScanner(root: libBatch).meeting(at: importedBatch.folder))
        #expect(beforeBatch.speaker(for: "spk-2")?.background == true)

        try SpeakerEdits.apply(.batch([.init(speaker: "spk-2", name: "Hallway")]), to: beforeBatch, roots: [libBatch])
        let afterBatch = try #require(LibraryScanner(root: libBatch).meeting(at: importedBatch.folder))
        #expect(afterBatch.speaker(for: "spk-2")?.name == "Hallway")
        #expect(afterBatch.speaker(for: "spk-2")?.background == true)
        #expect(!MeetingSummaryStore.transcriptText(for: afterBatch).contains("Hallway chatter"))

        // Private export and reimport keep spk-2 hidden in background with the new name.
        let exported = try MeetingFileExporter.zirmeto(afterBatch, assets: nil, temporaryRoot: root, includePrivateData: true)
        let reimported = try LibraryImport.copy(exported.url, into: libReimport)
        #expect(reimported.speaker(for: "spk-2")?.name == "Hallway")
        #expect(reimported.speaker(for: "spk-2")?.background == true)
        #expect(!MeetingSummaryStore.transcriptText(for: reimported).contains("Hallway chatter"))

        // 2. Direct .name clear when no local speaker entry exists also preserves background: true.
        let importedName = try LibraryImport.copy(bgURL, into: libName)
        try MeetingMetadataWriter(directory: importedName.folder, id: importedName.id).transaction { doc in
            doc["speakers"] = []
        }
        let beforeName = try #require(LibraryScanner(root: libName).meeting(at: importedName.folder))
        try SpeakerEdits.apply(.name(speaker: "spk-2", value: ""), to: beforeName, roots: [libName])
        let afterName = try #require(LibraryScanner(root: libName).meeting(at: importedName.folder))
        #expect(afterName.speaker(for: "spk-2")?.name == nil)
        #expect(afterName.speaker(for: "spk-2")?.background == true)
        #expect(!MeetingSummaryStore.transcriptText(for: afterName).contains("Hallway chatter"))
    }
}
