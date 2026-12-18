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
}
