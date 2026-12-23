// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import CryptoKit
import Testing
import ZirmetoModels
@testable import ZirmetoSearch

@Suite struct SemanticInstallationTests {
    @Test func inventoryRequiresReceiptExactLengthsHashesAndRegularFiles() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("SemanticInstall-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at:root) }
        let folder = root.appendingPathComponent("models/\(EmbeddingGemmaPin.id)/\(EmbeddingGemmaPin.sourceSHA256)")
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
        let names = [EmbeddingGemmaPin.modelFilename,EmbeddingGemmaPin.weightsFilename,EmbeddingGemmaPin.tokenizerFilename]
        var files: [[String:Any]] = [], artifacts: [[String:Any]] = []
        for name in names {
            let data = Data(name.utf8)
            try data.write(to:folder.appendingPathComponent(name))
            let digest = SHA256.hash(data:data).map { String(format:"%02x",$0) }.joined()
            let key = "models/files/\(digest)/\(name).zst"
            files.append(["path":name,"artifact":key,"required":true])
            artifacts.append(["key":key,"url":"https://dist.gocassini.com/" + key,
                              "sha256":digest,"uncompressed_sha256":digest,"size":data.count,"uncompressed_size":data.count,
                              "encoding":"zstd-seekable","format_version":"0.1.0"])
        }
        let manifest = try JSONSerialization.data(withJSONObject:["schema_version":2,"base_url":"https://dist.gocassini.com",
            "models":[["id":EmbeddingGemmaPin.id,"source_sha256":EmbeddingGemmaPin.sourceSHA256,"files":files]],"artifacts":artifacts])
        #expect(EmbeddingGemmaPin.installedDirectory(in:root,manifest:manifest) == nil)
        struct Receipt: Encodable { let pin: ModelPin; let files: [ModelAsset] }
        let plan = try ModelManifest.plan(manifest,pin:.semanticSearch)
        try JSONEncoder().encode(Receipt(pin:plan.pin,files:plan.files)).write(to:folder.appendingPathComponent("receipt.json"))
        try Data("fixture notice".utf8).write(to:folder.appendingPathComponent("NOTICE.txt"))
        #expect(EmbeddingGemmaPin.installedDirectory(in:root,manifest:manifest)?.path == folder.path)
        let weights = folder.appendingPathComponent(EmbeddingGemmaPin.weightsFilename)
        try Data(repeating:0,count:EmbeddingGemmaPin.weightsFilename.utf8.count).write(to:weights)
        #expect(EmbeddingGemmaPin.installedDirectory(in:root,manifest:manifest) == nil,"Same length but wrong SHA must not activate")
        try Data(EmbeddingGemmaPin.weightsFilename.utf8).write(to:weights)
        let tokenizer = folder.appendingPathComponent(EmbeddingGemmaPin.tokenizerFilename)
        try FileManager.default.removeItem(at:tokenizer)
        try FileManager.default.createSymbolicLink(at:tokenizer,withDestinationURL:weights)
        #expect(EmbeddingGemmaPin.installedDirectory(in:root,manifest:manifest) == nil)
    }

    @Test func desktopSnapshotMatchesTheSharedDownloadAndXPCPin() throws {
        let root = URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf:root.appendingPathComponent("Zirmeto/Resources/UX/voice-model-manifest.json"))
        let plan = try ModelManifest.plan(data,pin:.semanticSearch)
        #expect(plan.pin == EmbeddingGemmaPin.modelPin)
        #expect(plan.compressedBytes == 288_733_465)
        #expect(plan.rawBytes == 318_909_106)
        #expect(Set(plan.files.map(\.path)) == Set([EmbeddingGemmaPin.modelFilename,EmbeddingGemmaPin.weightsFilename,EmbeddingGemmaPin.tokenizerFilename]))
    }
}
