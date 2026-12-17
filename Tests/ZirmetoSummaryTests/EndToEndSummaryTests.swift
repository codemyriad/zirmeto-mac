// SPDX-License-Identifier: GPL-3.0-or-later
import CryptoKit
import Foundation
import Testing
@testable import ZirmetoSummary

// MARK: - Deterministic Test Doubles (Offline, No Sleeps)

private final class FakeProcessHandle: LlamaServerProcessHandle, @unchecked Sendable {
    private let lock = NSLock()
    private var _isRunning = true
    private(set) var terminateCount = 0

    var isRunning: Bool {
        lock.lock(); defer { lock.unlock() }
        return _isRunning
    }
    var terminationStatus: Int32 { 0 }

    func terminate() {
        lock.lock()
        _isRunning = false
        terminateCount += 1
        lock.unlock()
    }
}

private final class FakeProcessLauncher: LlamaServerProcessLauncher, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var launchedExecutable: String?
    private(set) var launchedArguments: [String] = []
    private(set) var lastHandle: FakeProcessHandle?

    func launch(executablePath: String, arguments: [String]) throws -> any LlamaServerProcessHandle {
        let handle = FakeProcessHandle()
        lock.lock()
        launchedExecutable = executablePath
        launchedArguments = arguments
        lastHandle = handle
        lock.unlock()
        return handle
    }
}

private final class FakeHTTPTransport: LlamaServerHTTPTransport, @unchecked Sendable {
    private let handler: @Sendable (URLRequest) async throws -> (Data, Int)
    private let lock = NSLock()
    private(set) var recordedRequests: [URLRequest] = []

    init(_ handler: @escaping @Sendable (URLRequest) async throws -> (Data, Int)) {
        self.handler = handler
    }

    private func appendRequest(_ request: URLRequest) {
        lock.withLock { recordedRequests.append(request) }
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        appendRequest(request)
        let (data, status) = try await handler(request)
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
        return (data, response)
    }
}

private actor ScriptedLLMBackend: LocalLLMBackend {
    nonisolated let modelName: String
    private var responses: [LLMCompletionResponse]
    private(set) var recordedRequests: [LLMCompletionRequest] = []

    init(modelName: String = "gemma-4-e4b-it-q4_k_m-q8_0", responses: [LLMCompletionResponse]) {
        self.modelName = modelName
        self.responses = responses
    }

    func complete(_ request: LLMCompletionRequest) async throws -> LLMCompletionResponse {
        try Task.checkCancellation()
        recordedRequests.append(request)
        guard !responses.isEmpty else {
            return LLMCompletionResponse(content: "", finishReason: "stop", model: modelName)
        }
        return responses.removeFirst()
    }
}

private actor GatedCancellationBackend: LocalLLMBackend {
    nonisolated let modelName = "gemma-4-e4b-it-q4_k_m-q8_0"
    private let onEntered: @Sendable () -> Void

    init(onEntered: @escaping @Sendable () -> Void) {
        self.onEntered = onEntered
    }

    func complete(_ request: LLMCompletionRequest) async throws -> LLMCompletionResponse {
        final class ContinuationBox: @unchecked Sendable {
            private let lock = NSLock()
            private var continuation: CheckedContinuation<Void, Error>?
            private var cancelled = false
            func store(_ c: CheckedContinuation<Void, Error>) {
                lock.withLock {
                    if cancelled {
                        c.resume(throwing: CancellationError())
                    } else {
                        continuation = c
                    }
                }
            }
            func cancel() {
                let c: CheckedContinuation<Void, Error>? = lock.withLock {
                    cancelled = true
                    let current = continuation
                    continuation = nil
                    return current
                }
                c?.resume(throwing: CancellationError())
            }
        }
        let box = ContinuationBox()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                box.store(c)
                onEntered()
            }
        } onCancel: {
            box.cancel()
        }
        throw CancellationError()
    }
}

private struct FakeGGUFDownloadTransport: LocalLLMDownloadTransport {
    let payload: Data
    let reportedBytes: UInt64?

    init(payload: Data, reportedBytes: UInt64? = nil) {
        self.payload = payload
        self.reportedBytes = reportedBytes
    }

    func download(
        from url: URL,
        expectedBytes: UInt64,
        to destination: URL,
        progress: @escaping @Sendable (UInt64, UInt64) -> Void
    ) async throws -> UInt64 {
        try payload.write(to: destination)
        let count = reportedBytes ?? UInt64(payload.count)
        progress(count, expectedBytes)
        return count
    }
}

// MARK: - Tests

@Suite("End-to-End Local LLM Backend, GGUF Store & Orchestrator")
struct EndToEndSummaryTests {
    private static let validSummaryMarkdown = """
    # Meeting Summary

    ## Overview
    Silvio and Anna finalized the Q3 release cutover plan for the macOS app.

    ## Key Points
    - Metal acceleration and q8_0 KV cache keep memory under 8 GiB.
    - Automated titles must never overwrite user-edited titles.

    ## Decisions
    - Ship local summarization with Gemma 4 E4B as the Tier 2 default.

    ## Action Items
    - [ ] Silvio - Wire llama.cpp backend and settings UI by Friday.

    ## Open Questions
    None.

    ## Next Step
    Run full offline unit tests and verify CI checks.
    """

    private static let sampleTranscript = """
    Silvio: Let's finalize the Q3 release cutover plan for the macOS app today.
    Anna: Sounds good. Metal acceleration with q8_0 KV cache keeps memory under 8 GiB.
    Silvio: Agreed, we will ship local summarization with Gemma 4 E4B as the Tier 2 default.
    Anna: I will verify that automatic titles never overwrite user-edited titles.
    Silvio: I will wire the llama.cpp backend and settings UI by Friday.
    """

    @Test("LlamaServerBackend launches with Metal, KV cache, and native reasoning flags")
    func llamaServerBackendLaunchAndCompletion() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("CassiniLlamaBackend-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fakeBinary = tempDir.appendingPathComponent("llama-server")
        let fakeModel = tempDir.appendingPathComponent("gemma-4-e4b.gguf")
        try Data("#!/bin/sh\n".utf8).write(to: fakeBinary)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeBinary.path)
        try Data("GGUF-test".utf8).write(to: fakeModel)

        let launcher = FakeProcessLauncher()
        let transport = FakeHTTPTransport { request in
            let path = request.url?.path ?? ""
            if path == "/health" {
                return (Data(#"{"status":"ok"}"#.utf8), 200)
            }
            if path == "/tokenize" {
                return (Data(#"{"tokens":[1,2,3,4,5]}"#.utf8), 200)
            }
            if path == "/v1/chat/completions" {
                let json: [String: Any] = [
                    "model": "gemma-4-e4b-it-q4_k_m-q8_0",
                    "choices": [[
                        "message": ["role": "assistant", "content": Self.validSummaryMarkdown],
                        "finish_reason": "stop",
                    ]],
                    "usage": ["prompt_tokens": 120, "completion_tokens": 90],
                ]
                return (try JSONSerialization.data(withJSONObject: json), 200)
            }
            return (Data(), 404)
        }

        let config = LlamaServerBackendConfig(
            modelURL: fakeModel,
            modelName: "gemma-4-e4b-it-q4_k_m-q8_0",
            ctxSize: 24576,
            kvCache: "q8_0",
            flashAttn: true,
            gpuLayers: -1,
            thinkingBudget: 0,
            binaryURL: fakeBinary,
            port: 18991
        )
        let backend = LlamaServerBackend(
            config: config,
            launcher: launcher,
            transport: transport,
            healthPollNanoseconds: 0
        )

        let tokenCount = await backend.countTokens("Hello world")
        #expect(tokenCount == 5)

        let response = try await backend.complete(
            LLMCompletionRequest(
                messages: [LLMChatMessage(role: "user", content: "Summarize")],
                maxTokens: 512,
                temperature: 0.0,
                thinkingBudget: 0,
                repeatPenalty: 1.12
            )
        )

        #expect(response.finishReason == "stop")
        #expect(response.promptTokens == 120)
        #expect(response.completionTokens == 90)
        #expect(response.content.contains("# Meeting Summary"))

        let args = await backend.launchedArguments
        #expect(args.contains("-ngl") && args.contains("-1"))
        #expect(args.contains("-ctk") && args.contains("q8_0"))
        #expect(args.contains("-ctv") && args.contains("q8_0"))
        #expect(args.contains("-fa") && args.contains("on"))
        #expect(args.contains("--reasoning") && args.contains("off"))
        #expect(args.contains("--reasoning-budget") && args.contains("0"))

        let completionReq = try #require(transport.recordedRequests.last { $0.url?.path == "/v1/chat/completions" })
        let bodyData = try #require(completionReq.httpBody)
        let bodyObj = try #require(JSONSerialization.jsonObject(with: bodyData) as? [String: Any])
        let kwargs = bodyObj["chat_template_kwargs"] as? [String: Bool]
        #expect(kwargs?["enable_thinking"] == false)
        #expect((bodyObj["repeat_penalty"] as? Double) == 1.12)

        await backend.shutdown()
        #expect(await backend.isServerRunning == false)
        #expect(launcher.lastHandle?.terminateCount == 1)
    }

    @Test("LlamaServerBackend honors lifecycle thermal/memory pressure and shuts down")
    func llamaServerBackendLifecyclePause() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("CassiniLlamaLifecycle-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fakeBinary = tempDir.appendingPathComponent("llama-server")
        let fakeModel = tempDir.appendingPathComponent("model.gguf")
        try Data("#!/bin/sh\n".utf8).write(to: fakeBinary)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeBinary.path)
        try Data("GGUF".utf8).write(to: fakeModel)

        let lifecycle = LocalLLMLifecycleController()
        await lifecycle.updateThermalState(.serious)

        let backend = LlamaServerBackend(
            config: LlamaServerBackendConfig(
                modelURL: fakeModel,
                binaryURL: fakeBinary,
                port: 18992
            ),
            lifecycle: lifecycle,
            launcher: FakeProcessLauncher(),
            transport: FakeHTTPTransport { _ in (Data(), 200) },
            healthPollNanoseconds: 0
        )

        await #expect(throws: LocalLLMBackendError.pausedByResources([.thermalState(.serious)])) {
            _ = try await backend.complete(
                LLMCompletionRequest(messages: [LLMChatMessage(role: "user", content: "Hi")])
            )
        }
    }

    @Test("LocalLLMModelStore verifies SHA-256, rejects mismatches, and installs atomically")
    func ggufModelStoreInstallVerifyAndRemove() async throws {
        let appData = FileManager.default.temporaryDirectory.appendingPathComponent("CassiniGGUFStore-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: appData, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: appData) }

        let store = LocalLLMModelStore(appData: appData, allowLoopbackOrigin: true)
        let payload = Data("GGUF-model-weights-v1-deterministic-bytes".utf8)
        let expectedSHA = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()

        // 1. Reject untrusted origin
        let badOriginSpec = LocalLLMDownloadSpec(
            tierID: "balanced",
            modelID: "gemma-4-e4b-it-q4_k_m-q8_0",
            filename: "gemma-4-e4b.gguf",
            url: URL(string: "https://example.com/model.gguf")!,
            expectedBytes: UInt64(payload.count),
            expectedSHA256: expectedSHA
        )
        await #expect(throws: LocalLLMModelStoreError.unsafeOrigin("https://example.com/model.gguf")) {
            _ = try await store.download(badOriginSpec, transport: FakeGGUFDownloadTransport(payload: payload))
        }

        // 2. Reject SHA-256 mismatch and leave no partial install
        let badHashSpec = LocalLLMDownloadSpec(
            tierID: "balanced",
            modelID: "gemma-4-e4b-it-q4_k_m-q8_0",
            filename: "gemma-4-e4b.gguf",
            url: URL(string: "https://dist.gocassini.com/models/gemma-4-e4b.gguf")!,
            expectedBytes: UInt64(payload.count),
            expectedSHA256: String(repeating: "0", count: 64)
        )
        await #expect(throws: LocalLLMModelStoreError.checksumMismatch(expected: String(repeating: "0", count: 64), actual: expectedSHA)) {
            _ = try await store.download(badHashSpec, transport: FakeGGUFDownloadTransport(payload: payload))
        }
        #expect(await store.installedModel(for: "balanced") == nil)

        // 3. Reject truncated download
        let truncatedSpec = LocalLLMDownloadSpec(
            tierID: "balanced",
            modelID: "gemma-4-e4b-it-q4_k_m-q8_0",
            filename: "gemma-4-e4b.gguf",
            url: URL(string: "https://dist.gocassini.com/models/gemma-4-e4b.gguf")!,
            expectedBytes: UInt64(payload.count + 10),
            expectedSHA256: expectedSHA
        )
        await #expect(throws: LocalLLMModelStoreError.truncatedDownload(expected: UInt64(payload.count + 10), actual: UInt64(payload.count))) {
            _ = try await store.download(truncatedSpec, transport: FakeGGUFDownloadTransport(payload: payload))
        }

        // 4. Valid download commits atomically
        let validSpec = LocalLLMDownloadSpec(
            tierID: "balanced",
            modelID: "gemma-4-e4b-it-q4_k_m-q8_0",
            filename: "gemma-4-e4b.gguf",
            url: URL(string: "https://dist.gocassini.com/models/gemma-4-e4b.gguf")!,
            expectedBytes: UInt64(payload.count),
            expectedSHA256: expectedSHA
        )
        let installed = try await store.download(validSpec, transport: FakeGGUFDownloadTransport(payload: payload))
        #expect(installed.sha256 == expectedSHA)
        #expect(installed.bytes == UInt64(payload.count))
        #expect(await store.installedModelURL(for: "balanced") != nil)

        // 5. Remove cleans up tier directory
        try await store.remove(tierID: "balanced")
        #expect(await store.installedModel(for: "balanced") == nil)
    }

    @Test("Orchestrator runs 2-stage auto-title lifecycle and persists summary when titleSource != user")
    func orchestratorAutoTitleLifecycle() async throws {
        let backend = ScriptedLLMBackend(responses: [
            LLMCompletionResponse(
                content: #"{"title_candidates":["Q3 Release Cutover Plan","macOS Local LLM Plan","Metal KV Cache Rollout"],"best_title":"Q3 Release Cutover Plan"}"#,
                finishReason: "stop"
            ),
            LLMCompletionResponse(content: Self.validSummaryMarkdown, finishReason: "stop"),
            LLMCompletionResponse(
                content: #"{"candidates":["Gemma 4 E4B Release Cutover Plan","Local Summarization Launch Plan","macOS Q3 Summarization Rollout"]}"#,
                finishReason: "stop"
            ),
        ])

        actor Recorder {
            var phases: [MeetingSummaryPhase] = []
            var titles: [String] = []
            var persisted: [PersistedMeetingSummary] = []
            func recordPhase(_ p: MeetingSummaryPhase) { phases.append(p) }
            func recordTitle(_ t: String) { titles.append(t) }
            func recordSummary(_ s: PersistedMeetingSummary) { persisted.append(s) }
        }
        let recorder = Recorder()
        let fixedDate = Date(timeIntervalSince1970: 1_765_780_000)

        let result = try await MeetingSummaryOrchestrator.run(
            transcript: Self.sampleTranscript,
            titleSource: "meeting-window",
            backend: backend,
            now: { fixedDate },
            callbacks: MeetingSummaryRunCallbacks(
                onPhaseChange: { await recorder.recordPhase($0) },
                onAutoTitle: { await recorder.recordTitle($0) },
                onPersistSummary: { await recorder.recordSummary($0) }
            )
        )

        #expect(result.instantTitle == "Metal KV Cache Rollout")
        #expect(result.refinedTitle == "Gemma 4 E4B Release Cutover Plan")
        #expect(result.titleApplied == true)
        #expect(result.summary.modelId == "gemma-4-e4b-it-q4_k_m-q8_0")
        #expect(result.summary.promptVersion == "strict-v3")
        #expect(result.summary.transcriptDigest == PersistedMeetingSummary.transcriptDigest(for: Self.sampleTranscript))

        let titles = await recorder.titles
        #expect(titles == ["Metal KV Cache Rollout", "Gemma 4 E4B Release Cutover Plan"])
        let persisted = await recorder.persisted
        #expect(persisted.count == 1)
        let phases = await recorder.phases
        #expect(phases.first == .generatingInstantTitle)
        #expect(phases.contains(.summarizing))
        #expect(phases.contains(.refiningTitle))
        #expect(phases.last == .ready(result.summary))
    }

    @Test("Orchestrator NEVER overwrites user-edited titles (titleSource == user)")
    func orchestratorProtectsUserTitle() async throws {
        let backend = ScriptedLLMBackend(responses: [
            LLMCompletionResponse(content: Self.validSummaryMarkdown, finishReason: "stop"),
        ])

        actor Recorder {
            var titles: [String] = []
            var persistedCount = 0
            func recordTitle(_ t: String) { titles.append(t) }
            func recordSummary() { persistedCount += 1 }
        }
        let recorder = Recorder()

        let result = try await MeetingSummaryOrchestrator.run(
            transcript: Self.sampleTranscript,
            titleSource: "user",
            backend: backend,
            callbacks: MeetingSummaryRunCallbacks(
                onAutoTitle: { await recorder.recordTitle($0) },
                onPersistSummary: { _ in await recorder.recordSummary() }
            )
        )

        #expect(result.instantTitle == nil)
        #expect(result.refinedTitle == nil)
        #expect(result.titleApplied == false)
        #expect(await recorder.titles.isEmpty)
        #expect(await recorder.persistedCount == 1)
        #expect(await backend.recordedRequests.count == 1)
    }

    @Test("Orchestrator cancellation stops promptly and never persists partial output")
    func orchestratorCancellationIsDeterministic() async {
        let (enteredStream, enteredContinuation) = AsyncStream<Void>.makeStream()
        let backend = GatedCancellationBackend {
            enteredContinuation.yield(())
            enteredContinuation.finish()
        }

        actor Recorder {
            var persisted = false
            func markPersisted() { persisted = true }
        }
        let recorder = Recorder()

        let task = Task {
            try await MeetingSummaryOrchestrator.run(
                transcript: Self.sampleTranscript,
                titleSource: "user",
                backend: backend,
                callbacks: MeetingSummaryRunCallbacks(
                    onPersistSummary: { _ in await recorder.markPersisted() }
                )
            )
        }

        for await _ in enteredStream { break }
        task.cancel()

        do {
            _ = try await task.value
            Issue.record("Expected CancellationError")
        } catch is CancellationError {
            // Expected
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
        #expect(await recorder.persisted == false)
    }
}
