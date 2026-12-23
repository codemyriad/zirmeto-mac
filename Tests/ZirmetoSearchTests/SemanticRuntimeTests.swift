// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Testing
@testable import ZirmetoSearch

@Suite struct SemanticRuntimeTests {
    private static var runtimeURL: URL {
        let root = URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let assets = ProcessInfo.processInfo.environment["ZIRMETO_PIPELINE_ASSETS"].map { URL(fileURLWithPath:$0) } ?? root.appendingPathComponent("build/Whistle")
        return assets.appendingPathComponent("libonnxruntime.1.23.2.dylib")
    }
    @Test(.enabled(if:ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true" || FileManager.default.fileExists(atPath:SemanticRuntimeTests.runtimeURL.path)))
    func requiredEmptyFeaturesSentenceOutputAndMRLQuantization() throws {
        let ort = Self.runtimeURL
        #expect(FileManager.default.fileExists(atPath:ort.path),"CI must provide the pinned private runtime")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("SemanticRuntime-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at:root) }
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        try SentencePieceBPETests.syntheticModelData().write(to:root.appendingPathComponent(EmbeddingGemmaPin.tokenizerFilename))
        let graph = try #require(Bundle.module.url(forResource:"constant-768",withExtension:"onnx",subdirectory:"RuntimeFixtures"))
        try FileManager.default.copyItem(at:graph,to:root.appendingPathComponent(EmbeddingGemmaPin.modelFilename))
        let embedder = try EmbeddingGemmaRuntime(ortLibraryURL:ort,modelDirectory:root)
        let vector = try #require(try embedder.embedPassage("hi"))
        #expect(vector.count == 768)
        #expect(Array(vector.prefix(3)) == [1,-2,3])
        #expect(vector[256] == 999)
        let codes = try #require(EmbeddingQuantizer.quantize(vector))
        #expect(codes.count == 256)
        #expect(Array(codes.prefix(3)) == [42,-85,127])
        embedder.releaseSession()
        #expect(try embedder.embedQuery("hi") == vector,"Session can be recreated after ASR handoff")
        #expect(try embedder.embedQuery("  \t\n") == nil)
        #expect(try embedder.embedQuery(String(repeating:"hi ",count:600)) == nil)
        embedder.releaseSession()
        try FileManager.default.removeItem(at:root.appendingPathComponent(EmbeddingGemmaPin.modelFilename))
        let invalid = try #require(Bundle.module.url(forResource:"constant-256",withExtension:"onnx",subdirectory:"RuntimeFixtures"))
        try FileManager.default.copyItem(at:invalid,to:root.appendingPathComponent(EmbeddingGemmaPin.modelFilename))
        #expect(throws:SemanticEmbedderError.self) { try embedder.embedPassage("hi") }
    }

    /// Opt-in integration check against a pre-downloaded, fully verified desktop bundle.
    /// The normal test suite remains offline and uses the synthetic graph above.
    @Test(.enabled(if:ProcessInfo.processInfo.environment["ZIRMETO_SEMANTIC_MODEL"] != nil))
    func liveDesktopTokenizerParityAndRetrievalOutput() throws {
        let path = try #require(ProcessInfo.processInfo.environment["ZIRMETO_SEMANTIC_MODEL"])
        let ort = Self.runtimeURL
        let source = URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let manifest = try Data(contentsOf:source.appendingPathComponent("Zirmeto/Resources/UX/voice-model-manifest.json"))
        let folder = try #require(EmbeddingGemmaPin.installedDirectory(in:URL(fileURLWithPath:path),manifest:manifest))
        let tokenizer = try SentencePieceBPE(contentsOf:folder.appendingPathComponent(EmbeddingGemmaPin.tokenizerFilename))
        // gocassini@6828ceb360603bf4adaa2f21125b06d3c35d5b17 internal/topics/probe_golden.json
        let text = "The weekly planning meeting reviewed the release schedule and the open support tickets."
        #expect(tokenizer.encode("task: clustering | query: " + text) ==
            [2,8071,236787,48527,1109,7609,236787,669,16789,6995,5395,20301,506,5588,10368,532,506,1932,1894,16677,236761,1])
        let japanese = "週次の計画会議では、リリースの日程と未解決のサポート依頼を確認しました。"
        #expect(tokenizer.encode("task: clustering | query: " + japanese) ==
            [2,8071,236787,48527,1109,7609,236787,226759,60070,62404,106265,9450,236951,237207,7688,69235,186988,237032,238195,64740,236945,74752,133532,94902,23080,236924,1])
        let embedder = try EmbeddingGemmaRuntime(ortLibraryURL:ort,modelDirectory:folder)
        let passage = try #require(try embedder.embedPassage(text))
        let query = try #require(try embedder.embedQuery("release schedule"))
        #expect(passage.count == 768 && query.count == 768)
        #expect(EmbeddingQuantizer.quantize(passage)?.count == 256)
        #expect(EmbeddingQuantizer.quantize(query)?.count == 256)
    }
}
