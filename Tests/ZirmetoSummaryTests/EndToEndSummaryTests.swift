// SPDX-License-Identifier: GPL-3.0-or-later
import CryptoKit
import Darwin
import Foundation
import Observation
import Testing
import ZirmetoLibrary
import ZirmetoModels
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
    private(set) var launchedCount = 0

    func launch(executablePath: String, arguments: [String]) throws -> any LlamaServerProcessHandle {
        let handle = FakeProcessHandle()
        lock.lock()
        launchedExecutable = executablePath
        launchedArguments = arguments
        lastHandle = handle
        launchedCount += 1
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

@MainActor @Observable
private final class ObservableSummaryWrapper {
    private let runController = MeetingSummaryRunController()
    func phase(for meetingID: UUID, persisted: PersistedMeetingSummary?) -> MeetingSummaryPhase {
        runController.phase(for: meetingID, persisted: persisted)
    }
    @discardableResult
    func startRun(
        meetingID: UUID,
        work: @escaping @MainActor (_ runID: UUID) async -> Void
    ) -> Task<Void, Never>? {
        runController.startRun(meetingID: meetingID, existingSummary: nil, regenerate: true, work: work)
    }
    func cancel(meetingID: UUID) {
        runController.cancel(meetingID: meetingID, restoreExisting: nil)
    }
    func updatePhase(_ phase: MeetingSummaryPhase, for meetingID: UUID, runID: UUID) {
        runController.updatePhase(phase, for: meetingID, runID: runID)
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
            LLMCompletionResponse(content: Self.validSummaryMarkdown, finishReason: "stop"),
            LLMCompletionResponse(
                content: #"{"candidates":["Gemma 4 E4B Release Cutover Plan","Local Summarization Launch Plan","macOS Q3 Summarization Rollout"]}"#,
                finishReason: "stop"
            ),
        ])

        actor Recorder {
            var phases: [MeetingSummaryPhase] = []
            var titles: [(String, GeneratedTitle.Stage)] = []
            var persisted: [PersistedMeetingSummary] = []
            func recordPhase(_ p: MeetingSummaryPhase) { phases.append(p) }
            func recordTitle(_ t: String, _ stage: GeneratedTitle.Stage) { titles.append((t, stage)) }
            func recordSummary(_ s: PersistedMeetingSummary) -> Bool { persisted.append(s); return true }
        }
        let recorder = Recorder()
        let fixedDate = Date(timeIntervalSince1970: 1_765_780_000)
        let verifiedModelId = "gemma-4-e4b-it-q4_k_m@" + String(repeating: "a", count: 64)

        let result = try await MeetingSummaryOrchestrator.run(
            transcript: Self.sampleTranscript,
            titleSource: "meeting-window",
            instantTitleDraft: "Metal KV Cache Rollout",
            backend: backend,
            modelId: verifiedModelId,
            now: { fixedDate },
            callbacks: MeetingSummaryRunCallbacks(
                onPhaseChange: { await recorder.recordPhase($0) },
                onAutoTitle: { title, stage in await recorder.recordTitle(title, stage) },
                onPersistSummary: { await recorder.recordSummary($0) }
            )
        )

        #expect(result.instantTitle == "Metal KV Cache Rollout")
        #expect(result.refinedTitle == "Gemma 4 E4B Release Cutover Plan")
        #expect(result.titleApplied == true)
        #expect(result.summary.modelId == verifiedModelId)
        #expect(result.summary.promptVersion == "strict-v3-act")
        #expect(result.summary.transcriptDigest == PersistedMeetingSummary.transcriptDigest(for: Self.sampleTranscript))

        let titles = await recorder.titles
        #expect(titles.count == 2)
        #expect(titles[0].0 == "Metal KV Cache Rollout" && titles[0].1 == .instant)
        #expect(titles[1].0 == "Gemma 4 E4B Release Cutover Plan" && titles[1].1 == .refined)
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
            func recordSummary() -> Bool { persistedCount += 1; return true }
        }
        let recorder = Recorder()

        let result = try await MeetingSummaryOrchestrator.run(
            transcript: Self.sampleTranscript,
            titleSource: "user",
            backend: backend,
            callbacks: MeetingSummaryRunCallbacks(
                onAutoTitle: { title, _ in await recorder.recordTitle(title) },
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
            func markPersisted() -> Bool { persisted = true; return true }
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

    // MARK: 6. AF_UNIX Sandbox IPC Transport (No Loopback Network Needed)

    @Test("LlamaServerBackend defaults to AF_UNIX socket IPC and parses HTTP/1.1 + chunked responses")
    func unixSocketTransportRoundTrip() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("uds-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let sockPath = dir.appendingPathComponent("l.sock").path
        Darwin.unlink(sockPath)

        // Start a real in-process AF_UNIX HTTP/1.1 server (no TCP sockets).
        let serverFD = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        #expect(serverFD >= 0)
        var addr = try Self.makeUnixSocketAddress(path: sockPath)
        let bindRes = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(serverFD, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        #expect(bindRes == 0)
        #expect(Darwin.listen(serverFD, 4) == 0)

        let serverTask = Task.detached {
            defer { Darwin.close(serverFD) }
            // Serve 3 requests: /health, /tokenize (chunked), /v1/chat/completions
            for _ in 0..<3 {
                let clientFD = Darwin.accept(serverFD, nil, nil)
                guard clientFD >= 0 else { break }
                var buf = [UInt8](repeating: 0, count: 8192)
                let n = Darwin.read(clientFD, &buf, buf.count)
                let req = String(decoding: buf.prefix(max(0, n)), as: UTF8.self)
                let reply: String
                if req.contains("GET /health ") {
                    let body = #"{"status":"ok"}"#
                    reply = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
                } else if req.contains("POST /tokenize ") {
                    let body = #"{"tokens":[1,2,3,4]}"#
                    let hexLen = String(body.utf8.count, radix: 16)
                    reply = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n\(hexLen)\r\n\(body)\r\n0\r\n\r\n"
                } else {
                    let body = #"{"model":"gemma-4-e4b","choices":[{"message":{"role":"assistant","content":"Unix socket summary"},"finish_reason":"stop"}],"usage":{"prompt_tokens":10,"completion_tokens":5}}"#
                    reply = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
                }
                _ = reply.withCString { Darwin.write(clientFD, $0, strlen($0)) }
                Darwin.close(clientFD)
            }
        }

        let transport = UnixSocketLlamaServerTransport(socketPath: sockPath, requestTimeout: 10)
        let (healthData, healthHTTP) = try await transport.send(URLRequest(url: URL(string: "http://localhost/health")!))
        #expect(healthHTTP.statusCode == 200)
        #expect(String(decoding: healthData, as: UTF8.self).contains("ok"))

        var tokReq = URLRequest(url: URL(string: "http://localhost/tokenize")!)
        tokReq.httpMethod = "POST"
        tokReq.httpBody = Data(#"{"content":"hello"}"#.utf8)
        let (tokData, tokHTTP) = try await transport.send(tokReq)
        #expect(tokHTTP.statusCode == 200)
        #expect(String(decoding: tokData, as: UTF8.self).contains("[1,2,3,4]"))

        var compReq = URLRequest(url: URL(string: "http://localhost/v1/chat/completions")!)
        compReq.httpMethod = "POST"
        compReq.httpBody = Data(#"{"messages":[]}"#.utf8)
        let (compData, compHTTP) = try await transport.send(compReq)
        #expect(compHTTP.statusCode == 200)
        let decoded = try LlamaServerBackend.decodeChatCompletionResponse(data: compData)
        #expect(decoded.content == "Unix socket summary")
        #expect(decoded.promptTokens == 10)
        #expect(decoded.completionTokens == 5)

        await serverTask.value

        // Verify LlamaServerBackend launches with --host <path>.sock by default (no port specified).
        let modelFile = dir.appendingPathComponent("model.gguf")
        let fakeBin = dir.appendingPathComponent("llama-server")
        try Data("gguf".utf8).write(to: modelFile)
        try Data("#!/bin/sh\n".utf8).write(to: fakeBin)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeBin.path)

        let launcher = FakeProcessLauncher()
        let fakeTransport = FakeHTTPTransport { req in
            if req.url?.path == "/health" { return (Data(#"{"status":"ok"}"#.utf8), 200) }
            return (Data(#"{"tokens":[1,2]}"#.utf8), 200)
        }
        let backend = LlamaServerBackend(
            config: LlamaServerBackendConfig(
                modelURL: modelFile,
                binaryURL: fakeBin,
                port: nil,
                socketPath: sockPath
            ),
            launcher: launcher,
            transport: fakeTransport,
            healthPollNanoseconds: 0
        )
        let count = await backend.countTokens("test")
        #expect(count == 2)
        let hostIndex = launcher.launchedArguments.firstIndex(of: "--host")
        #expect(hostIndex != nil)
        #expect(launcher.launchedArguments[hostIndex! + 1] == sockPath)
        await backend.shutdown()
    }

    // MARK: 7. LocalLLMModelStore Atomic Replacement (RENAME_SWAP) & Interruption Safety

    @Test("LocalLLMModelStore replaces existing tier atomically via RENAME_SWAP and survives interruption")
    func ggufModelStoreAtomicReplacementSurvivesInterruption() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ZirmetoModelSwap-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let v1Payload = Data("GGUF-V1-EXISTING-MODEL".utf8)
        let v1File = dir.appendingPathComponent("v1.gguf")
        try v1Payload.write(to: v1File)

        let v2Payload = Data("GGUF-V2-REPLACEMENT-MODEL-LONGER".utf8)
        let v2File = dir.appendingPathComponent("v2.gguf")
        try v2Payload.write(to: v2File)
        let v2Hash = SHA256.hash(data: v2Payload).map { String(format: "%02x", $0) }.joined()

        // 1. Install v1 cleanly.
        let store1 = LocalLLMModelStore(appData: dir, diskReserveBytes: 0)
        let installedV1 = try await store1.installFromLocalFile(v1File, tierID: "balanced", modelID: "model-v1")
        #expect(installedV1.modelID == "model-v1")

        // 2. Failed replacement before swap (checksum mismatch) must keep v1 intact.
        do {
            _ = try await store1.installFromLocalFile(
                v2File,
                tierID: "balanced",
                modelID: "model-v2",
                expectedSHA256: String(repeating: "0", count: 64)
            )
            Issue.record("Expected checksumMismatch")
        } catch LocalLLMModelStoreError.checksumMismatch {
            // Expected
        }
        #expect(await store1.installedModel(for: "balanced")?.modelID == "model-v1")

        // 3. Simulated process interruption immediately after RENAME_SWAP (before old-dir cleanup):
        //    destination must ALREADY contain v2, and the swapped-out old dir holds v1.
        enum SimulatedCrash: Error { case exitedBeforeCleanup }
        final class HookState: @unchecked Sendable {
            private let lock = NSLock()
            var sawDestinationV2 = false
            var sawSwappedOutV1 = false
            func record(destV2: Bool, oldV1: Bool) {
                lock.lock(); sawDestinationV2 = destV2; sawSwappedOutV1 = oldV1; lock.unlock()
            }
        }
        let hookState = HookState()
        let rootDir = dir.appendingPathComponent("llm-models", isDirectory: true)
        let storeWithCrash = LocalLLMModelStore(
            appData: dir,
            diskReserveBytes: 0,
            afterAtomicSwapBeforeCleanup: { swappedOldDir in
                let destReceipt = rootDir.appendingPathComponent("balanced/receipt.json")
                let oldReceipt = swappedOldDir.appendingPathComponent("receipt.json")
                let destModel = (try? JSONDecoder().decode(LocalLLMInstalledModel.self, from: Data(contentsOf: destReceipt)))?.modelID
                let oldModel = (try? JSONDecoder().decode(LocalLLMInstalledModel.self, from: Data(contentsOf: oldReceipt)))?.modelID
                hookState.record(destV2: destModel == "model-v2", oldV1: oldModel == "model-v1")
                throw SimulatedCrash.exitedBeforeCleanup
            }
        )

        do {
            _ = try await storeWithCrash.installFromLocalFile(
                v2File,
                tierID: "balanced",
                modelID: "model-v2",
                expectedSHA256: v2Hash
            )
            Issue.record("Expected SimulatedCrash")
        } catch SimulatedCrash.exitedBeforeCleanup {
            // Expected
        }

        #expect(hookState.sawDestinationV2 == true)
        #expect(hookState.sawSwappedOutV1 == true)

        // Fresh store instance (simulating restart) still discovers v2 cleanly.
        let restartedStore = LocalLLMModelStore(appData: dir, diskReserveBytes: 0)
        let afterRestart = await restartedStore.installedModel(for: "balanced")
        #expect(afterRestart?.modelID == "model-v2")
        #expect(afterRestart?.sha256 == v2Hash)

        // Orphaned .replace-* / .install-* directories are reclaimed cleanly.
        let orphan = rootDir.appendingPathComponent(".replace-orphan", isDirectory: true)
        try FileManager.default.createDirectory(at: orphan, withIntermediateDirectories: true)
        await restartedStore.cleanupOrphanedStagingDirectories()
        #expect(!FileManager.default.fileExists(atPath: orphan.path))
    }

    // MARK: 8. MeetingSummaryRunController Regenerate -> Cancel -> Retry (Event-Gated, No Sleeps)

    @Test("MeetingSummaryRunController preserves existing summary on cancel and gates stale runs by runID")
    @MainActor
    func controllerRegenerateCancelRetryPreservesSummaryAndGatesStaleRun() async {
        let meetingID = UUID()
        let existingSummary = PersistedMeetingSummary(
            markdown: "### Executive Summary\n- Existing summary must survive cancel.",
            modelId: "gemma-4-e4b",
            promptVersion: "strict-v3",
            generatedAtUtc: "2026-12-17T00:00:00Z",
            transcriptDigest: "digest-existing"
        )
        let replacementSummary = PersistedMeetingSummary(
            markdown: "### Executive Summary\n- Fresh regenerated summary.",
            modelId: "gemma-4-e4b",
            promptVersion: "strict-v3",
            generatedAtUtc: "2026-12-18T00:00:00Z",
            transcriptDigest: "digest-new"
        )

        let controller = MeetingSummaryRunController()
        #expect(controller.phase(for: meetingID, persisted: existingSummary) == .ready(existingSummary))

        // Event gates for Run 1 (cancelled regeneration) and Run 2 (replacement retry).
        let (run1Entered, run1EnteredCont) = AsyncStream<Void>.makeStream()
        let (run1Release, run1ReleaseCont) = AsyncStream<Void>.makeStream()
        let (run1Finished, run1FinishedCont) = AsyncStream<Void>.makeStream()

        let (run2Entered, run2EnteredCont) = AsyncStream<Void>.makeStream()
        let (run2Release, run2ReleaseCont) = AsyncStream<Void>.makeStream()
        let (run2Finished, run2FinishedCont) = AsyncStream<Void>.makeStream()

        // 1. Start regeneration (Run 1).
        let task1 = controller.startRun(
            meetingID: meetingID,
            existingSummary: existingSummary,
            regenerate: true
        ) { runID in
            run1EnteredCont.yield(())
            run1EnteredCont.finish()
            for await _ in run1Release { break }
            // Simulate stale callbacks & cancellation unwinding AFTER cancel + replacement run started.
            controller.updatePhase(.cancelled, for: meetingID, runID: runID)
            controller.handleCancellation(meetingID: meetingID, runID: runID)
            run1FinishedCont.yield(())
            run1FinishedCont.finish()
        }
        #expect(task1 != nil)
        for await _ in run1Entered { break }
        #expect(controller.phase(for: meetingID, persisted: existingSummary) == .summarizing)
        #expect(controller.isRunning(for: meetingID) == true)

        // 2. Cancel regeneration -> must immediately restore existing summary, NOT .cancelled.
        controller.cancel(meetingID: meetingID, restoreExisting: existingSummary)
        #expect(controller.phase(for: meetingID, persisted: existingSummary) == .ready(existingSummary))
        #expect(controller.isRunning(for: meetingID) == false)

        // 3. Immediately start replacement retry (Run 2) BEFORE Run 1 finishes unwinding.
        let task2 = controller.startRun(
            meetingID: meetingID,
            existingSummary: existingSummary,
            regenerate: true
        ) { runID in
            run2EnteredCont.yield(())
            run2EnteredCont.finish()
            for await _ in run2Release { break }
            controller.updatePhase(.ready(replacementSummary), for: meetingID, runID: runID)
            run2FinishedCont.yield(())
            run2FinishedCont.finish()
        }
        #expect(task2 != nil)
        for await _ in run2Entered { break }
        #expect(controller.phase(for: meetingID, persisted: existingSummary) == .summarizing)
        #expect(controller.isRunning(for: meetingID) == true)

        // 4. Unwind Run 1 -> must NOT clobber Run 2's phase or clear Run 2's active-run state.
        run1ReleaseCont.yield(())
        run1ReleaseCont.finish()
        for await _ in run1Finished { break }
        await task1?.value

        #expect(controller.phase(for: meetingID, persisted: existingSummary) == .summarizing)
        #expect(controller.isRunning(for: meetingID) == true)

        // 5. Complete Run 2 -> reaches .ready(replacementSummary).
        run2ReleaseCont.yield(())
        run2ReleaseCont.finish()
        for await _ in run2Finished { break }
        await task2?.value

        #expect(controller.phase(for: meetingID, persisted: existingSummary) == .ready(replacementSummary))
        #expect(controller.isRunning(for: meetingID) == false)
    }

    // MARK: 9. SwiftUI Observation Tracking (Start -> Cancel -> Retry -> Fail -> Ready)

    @Test("MeetingSummaryRunController notifies Observation tracking across start -> cancel -> retry")
    @MainActor
    func controllerObservationStartCancelRetry() async {
        final class ChangeFlag: @unchecked Sendable {
            private let lock = NSLock()
            private var fired = false
            var didFire: Bool { lock.withLock { fired } }
            func markFired() { lock.withLock { fired = true } }
        }

        func expectObservationChange(
            on wrapper: ObservableSummaryWrapper,
            meetingID: UUID,
            performing mutation: () -> Void
        ) -> MeetingSummaryPhase {
            let flag = ChangeFlag()
            let before = withObservationTracking {
                wrapper.phase(for: meetingID, persisted: nil)
            } onChange: {
                flag.markFired()
            }
            _ = before
            mutation()
            #expect(flag.didFire == true)
            return wrapper.phase(for: meetingID, persisted: nil)
        }

        let meetingID = UUID()
        let wrapper = ObservableSummaryWrapper()
        #expect(wrapper.phase(for: meetingID, persisted: nil) == .idle)

        // 1. Start -> .summarizing must notify Observation.
        let (run1Entered, run1EnteredCont) = AsyncStream<Void>.makeStream()
        let (run1Release, run1ReleaseCont) = AsyncStream<Void>.makeStream()
        var task1: Task<Void, Never>?
        let afterStart = expectObservationChange(on: wrapper, meetingID: meetingID) {
            task1 = wrapper.startRun(meetingID: meetingID) { _ in
                run1EnteredCont.yield(())
                run1EnteredCont.finish()
                for await _ in run1Release { break }
            }
        }
        #expect(afterStart == .summarizing)
        for await _ in run1Entered { break }

        // 2. Cancel -> .cancelled must notify Observation.
        let afterCancel = expectObservationChange(on: wrapper, meetingID: meetingID) {
            wrapper.cancel(meetingID: meetingID)
        }
        #expect(afterCancel == .cancelled)
        run1ReleaseCont.yield(())
        run1ReleaseCont.finish()
        await task1?.value

        // 3. Retry -> .summarizing must notify Observation.
        let (run2Entered, run2EnteredCont) = AsyncStream<Void>.makeStream()
        let (run2FailGate, run2FailCont) = AsyncStream<Void>.makeStream()
        let (run2Done, run2DoneCont) = AsyncStream<Void>.makeStream()
        var task2: Task<Void, Never>?
        var capturedRun2ID: UUID?
        let afterRetry = expectObservationChange(on: wrapper, meetingID: meetingID) {
            task2 = wrapper.startRun(meetingID: meetingID) { runID in
                capturedRun2ID = runID
                run2EnteredCont.yield(())
                run2EnteredCont.finish()
                for await _ in run2FailGate { break }
                run2DoneCont.yield(())
                run2DoneCont.finish()
            }
        }
        #expect(afterRetry == .summarizing)
        for await _ in run2Entered { break }

        // 4. Failure transition -> .failed must notify Observation.
        let run2ID = capturedRun2ID!
        let afterFailure = expectObservationChange(on: wrapper, meetingID: meetingID) {
            wrapper.updatePhase(.failed("backend error"), for: meetingID, runID: run2ID)
        }
        #expect(afterFailure == .failed("backend error"))
        run2FailCont.yield(())
        run2FailCont.finish()
        for await _ in run2Done { break }
        await task2?.value
    }

    // MARK: 10. AF_UNIX Transport Cancellation & Prompt Disconnect (Event-Gated, No Sleeps)

    @Test("UnixSocketLlamaServerTransport cancels pending response and disconnects client socket promptly")
    func unixSocketTransportCancelsPendingResponseAndDisconnects() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("uds-c-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let sockPath = dir.appendingPathComponent("c.sock").path
        Darwin.unlink(sockPath)

        let serverFD = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        #expect(serverFD >= 0)
        var addr = try Self.makeUnixSocketAddress(path: sockPath)
        let bindRes = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(serverFD, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        #expect(bindRes == 0)
        #expect(Darwin.listen(serverFD, 4) == 0)

        let (requestReceived, requestReceivedCont) = AsyncStream<Void>.makeStream()
        let (peerDisconnected, peerDisconnectedCont) = AsyncStream<Bool>.makeStream()

        let serverTask = Task.detached {
            defer { Darwin.close(serverFD) }
            let clientFD = Darwin.accept(serverFD, nil, nil)
            guard clientFD >= 0 else {
                requestReceivedCont.finish()
                peerDisconnectedCont.yield(false)
                peerDisconnectedCont.finish()
                return
            }
            defer { Darwin.close(clientFD) }

            // Read the incoming HTTP request so we know the transport is now blocked awaiting response.
            var buf = [UInt8](repeating: 0, count: 4096)
            _ = Darwin.read(clientFD, &buf, buf.count)
            requestReceivedCont.yield(())
            requestReceivedCont.finish()

            // Hold response indefinitely until the cancelled client closes/shuts down its socket.
            var eofBuf = [UInt8](repeating: 0, count: 64)
            let n = Darwin.read(clientFD, &eofBuf, eofBuf.count)
            peerDisconnectedCont.yield(n <= 0)
            peerDisconnectedCont.finish()
        }

        let transport = UnixSocketLlamaServerTransport(socketPath: sockPath, requestTimeout: 300)
        var req = URLRequest(url: URL(string: "http://localhost/v1/chat/completions")!)
        req.httpMethod = "POST"
        req.httpBody = Data(#"{"messages":[]}"#.utf8)

        let clientTask = Task {
            try await transport.send(req)
        }

        // Wait until the server has received the request and the transport is waiting for the response.
        for await _ in requestReceived { break }

        // Cancel the parent task -> must propagate to the detached socket task and disconnect promptly.
        clientTask.cancel()

        do {
            _ = try await clientTask.value
            Issue.record("Expected CancellationError")
        } catch is CancellationError {
            // Expected
        } catch {
            Issue.record("Expected CancellationError, got \(error)")
        }

        var sawDisconnect = false
        for await disconnected in peerDisconnected {
            sawDisconnect = disconnected
            break
        }
        await serverTask.value
        #expect(sawDisconnect == true)
    }

    // MARK: - Darwin sun_path Guard Helper & Coverage

    private enum UnixSocketAddressError: Error, Equatable {
        case pathTooLong(length: Int, maxLength: Int)
    }

    private static func makeUnixSocketAddress(path: String) throws -> sockaddr_un {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard bytes.count < maxLen else {
            throw UnixSocketAddressError.pathTooLong(length: bytes.count, maxLength: maxLen)
        }
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: UInt8.self, capacity: maxLen) { dst in
                for (i, b) in bytes.enumerated() { dst[i] = b }
                dst[bytes.count] = 0
            }
        }
        return addr
    }

    @Test("Darwin sun_path length guard rejects paths at or above sun_path capacity")
    func darwinSunPathLengthGuardRejectsOversizedPaths() throws {
        let maxLen = MemoryLayout.size(ofValue: sockaddr_un().sun_path)
        let exactLimit = String(repeating: "a", count: maxLen)
        #expect(throws: UnixSocketAddressError.pathTooLong(length: maxLen, maxLength: maxLen)) {
            _ = try Self.makeUnixSocketAddress(path: exactLimit)
        }
        let shortPath = "/tmp/z.sock"
        let valid = try Self.makeUnixSocketAddress(path: shortPath)
        #expect(valid.sun_family == sa_family_t(AF_UNIX))
    }

    // MARK: - Finding 3: Concurrent Startup Readiness

    @Test("Finding 3: Two concurrent callers wait for event-gated /health before sending completions")
    func concurrentCallersAwaitSharedStartupReadiness() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ZirmetoConcurrentStartup-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let modelURL = dir.appendingPathComponent("model.gguf")
        let binaryURL = dir.appendingPathComponent("llama-server")
        try Data("weights".utf8).write(to: modelURL)
        try Data("#!/bin/sh\n".utf8).write(to: binaryURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binaryURL.path)

        let (healthEntered, healthEnteredCont) = AsyncStream<Void>.makeStream()
        let (releaseHealth, releaseHealthCont) = AsyncStream<Void>.makeStream()

        actor GatedTransport: LlamaServerHTTPTransport {
            var healthReady = false
            var completionBeforeHealth = false
            var completionCount = 0
            let onHealthEntered: @Sendable () -> Void
            let waitForRelease: @Sendable () async -> Void

            init(
                onHealthEntered: @escaping @Sendable () -> Void,
                waitForRelease: @escaping @Sendable () async -> Void
            ) {
                self.onHealthEntered = onHealthEntered
                self.waitForRelease = waitForRelease
            }

            func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
                let url = request.url ?? URL(string: "http://127.0.0.1:8080")!
                if url.path == "/health" {
                    onHealthEntered()
                    await waitForRelease()
                    healthReady = true
                    let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
                    return (Data(#"{"status":"ok"}"#.utf8), resp)
                }
                if !healthReady {
                    completionBeforeHealth = true
                }
                completionCount += 1
                let body = Data(#"{"choices":[{"message":{"content":"ok"},"finish_reason":"stop"}]}"#.utf8)
                let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (body, resp)
            }
        }

        let transport = GatedTransport(
            onHealthEntered: {
                healthEnteredCont.yield(())
                healthEnteredCont.finish()
            },
            waitForRelease: {
                for await _ in releaseHealth { break }
            }
        )
        let launcher = FakeProcessLauncher()
        let backend = LlamaServerBackend(
            config: LlamaServerBackendConfig(
                modelURL: modelURL,
                binaryURL: binaryURL,
                port: 18089,
                startupTimeoutSeconds: 5
            ),
            launcher: launcher,
            transport: transport,
            healthPollNanoseconds: 0
        )

        let req = LLMCompletionRequest(messages: [LLMChatMessage(role: "user", content: "hi")])
        let caller1 = Task { try await backend.complete(req) }
        // Wait deterministically until caller1 is blocked inside /health.
        for await _ in healthEntered { break }

        // Start caller2 while startup is in progress; it must NOT send /v1/chat/completions yet.
        let caller2 = Task { try await backend.complete(req) }
        await Task.yield()
        #expect(await transport.completionBeforeHealth == false)
        #expect(await transport.completionCount == 0)

        // Release /health -> both callers complete against the single launched server.
        releaseHealthCont.yield(())
        releaseHealthCont.finish()

        let r1 = try await caller1.value
        let r2 = try await caller2.value
        #expect(r1.content == "ok")
        #expect(r2.content == "ok")
        #expect(await transport.completionBeforeHealth == false)
        #expect(await transport.completionCount == 2)
        #expect(launcher.launchedCount == 1)
    }

    // MARK: - D123: Second Invalid Response & Model Identity Verification

    @Test("D123: After a second invalid summary response, orchestrator skips persistence and hybrid title generation")
    func secondInvalidSummaryResponseSkipsPersistenceAndHybridTitle() async throws {
        let backend = ScriptedLLMBackend(responses: [
            LLMCompletionResponse(content: "Invalid response 1 without headings", finishReason: "stop"),
            LLMCompletionResponse(content: "Invalid response 2 still missing headings", finishReason: "stop"),
        ])

        actor Recorder {
            var persisted = 0
            var refinedTitles = 0
            func markPersisted() -> Bool { persisted += 1; return true }
            func markTitle(_ stage: GeneratedTitle.Stage) {
                if stage == .refined { refinedTitles += 1 }
            }
        }
        let recorder = Recorder()

        do {
            _ = try await MeetingSummaryOrchestrator.run(
                transcript: Self.sampleTranscript,
                titleSource: "meeting-window",
                instantTitleDraft: "Metal KV Cache Rollout",
                backend: backend,
                callbacks: MeetingSummaryRunCallbacks(
                    onAutoTitle: { _, stage in await recorder.markTitle(stage) },
                    onPersistSummary: { _ in await recorder.markPersisted() }
                )
            )
            Issue.record("Expected SummaryHarnessError.verificationFailed")
        } catch SummaryHarnessError.verificationFailed(let reasons) {
            #expect(!reasons.isEmpty)
        } catch {
            Issue.record("Unexpected error: \(error)")
        }

        #expect(await recorder.persisted == 0)
        #expect(await recorder.refinedTitles == 0)
        // Only 2 LLM calls (initial summary + 1 bounded repair); no hybrid title call.
        #expect(await backend.recordedRequests.count == 2)
    }

    @Test("D123: Model identity verification rejects unverified local files and title-only Qwen, accepts verified pin")
    func modelIdentityVerificationEnforcesCatalogAndPins() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ZirmetoModelIdentity-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let catalog = try LocalLLMTierCatalog.loadBundled(verifyPin: true)
        #expect(catalog.summaryPrompt == "strict-v3-act")
        #expect(catalog.isEligibleSummaryModel(id: "qwen3.5-0.8b-q4_k_m") == false)
        #expect(catalog.isEligibleSummaryModel(id: "gemma-4-e4b-it-q4_k_m") == true)

        let weightsFile = dir.appendingPathComponent("weights.gguf")
        let payload = Data("verified-summary-weights".utf8)
        try payload.write(to: weightsFile)
        let sha = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()

        let store = LocalLLMModelStore(appData: dir, diskReserveBytes: 0)

        // 1. Unverified local file selected under a tier name (expectedSHA256 == nil) MUST be rejected.
        let unverified = try await store.installFromLocalFile(
            weightsFile,
            tierID: "balanced",
            modelID: "gemma-4-e4b-it-q4_k_m",
            expectedSHA256: nil
        )
        #expect(unverified.isVerifiedPin == false)
        #expect(await store.verifiedSummaryModel(for: "balanced", catalog: catalog) == nil)

        // 2. Title-only Qwen installed even with a matching SHA-256 MUST be rejected for summaries.
        _ = try await store.installFromLocalFile(
            weightsFile,
            tierID: "low-ram",
            modelID: "qwen3.5-0.8b-q4_k_m",
            expectedSHA256: sha
        )
        let qwenPin = ModelPin(id: "qwen3.5-0.8b-q4_k_m", sourceSHA256: sha)
        #expect(await store.verifiedSummaryModel(for: "low-ram", catalog: catalog, allowedPins: [qwenPin]) == nil)

        // 3. Verified summary model matching catalog and pin policy succeeds with `<dist id>@<source_sha256>`.
        let verified = try await store.installFromLocalFile(
            weightsFile,
            tierID: "balanced",
            modelID: "gemma-4-e4b-it-q4_k_m",
            expectedSHA256: sha
        )
        #expect(verified.isVerifiedPin == true)
        let summaryPin = ModelPin(id: "gemma-4-e4b-it-q4_k_m", sourceSHA256: sha)
        let resolved = await store.verifiedSummaryModel(for: "balanced", catalog: catalog, allowedPins: [summaryPin])
        #expect(resolved?.model.canonicalModelId == "gemma-4-e4b-it-q4_k_m@\(sha)")
        // Empty pin policy rejects even an otherwise valid install.
        #expect(await store.verifiedSummaryModel(for: "balanced", catalog: catalog, allowedPins: []) == nil)

        // 4. Approved quality-only model installed under `low-ram` with a valid hash MUST be rejected
        //    for `low-ram` (wrong tier), while the same model under `quality` succeeds.
        let qualityModelID = try #require(catalog.tiers.first { $0.id == "quality" }?.defaultModel.id)
        #expect(catalog.isEligibleSummaryModel(id: qualityModelID, forTier: "low-ram") == false)
        #expect(catalog.isEligibleSummaryModel(id: qualityModelID, forTier: "quality") == true)
        _ = try await store.installFromLocalFile(
            weightsFile,
            tierID: "low-ram",
            modelID: qualityModelID,
            expectedSHA256: sha
        )
        let qualityPin = ModelPin(id: qualityModelID, sourceSHA256: sha)
        #expect(await store.verifiedSummaryModel(for: "low-ram", catalog: catalog, allowedPins: [qualityPin]) == nil)
        _ = try await store.installFromLocalFile(
            weightsFile,
            tierID: "quality",
            modelID: qualityModelID,
            expectedSHA256: sha
        )
        let qualityResolved = await store.verifiedSummaryModel(for: "quality", catalog: catalog, allowedPins: [qualityPin])
        #expect(qualityResolved?.model.canonicalModelId == "\(qualityModelID)@\(sha)")
    }

    @Test("D123: MeetingSummaryRunController invalidates stale cached summary when digest changes and preserves existing on failure")
    @MainActor
    func runControllerDigestInvalidationAndFailurePreservation() async {
        let controller = MeetingSummaryRunController()
        let meetingID = UUID()
        let digestA = String(repeating: "a", count: 64)
        let digestB = String(repeating: "b", count: 64)
        let summaryA = PersistedMeetingSummary(
            markdown: "# Meeting Summary\n\n## Overview\nSummary A.",
            modelId: "gemma-4-e4b-it-q4_k_m@" + digestA,
            promptVersion: "strict-v3-act",
            generatedAtUtc: "2026-12-15T10:00:00Z",
            transcriptDigest: digestA
        )

        let task = controller.startRun(meetingID: meetingID, existingSummary: summaryA, regenerate: true) { runID in
            controller.handleFailure("verification failed", for: meetingID, runID: runID)
        }
        await task?.value
        // Existing summary preserved on failure while digest still matches.
        #expect(controller.phase(for: meetingID, persisted: summaryA, currentDigest: digestA) == .ready(summaryA))
        // When transcript digest changes (e.g., speaker hidden as background), cached .ready is invalidated.
        #expect(controller.phase(for: meetingID, persisted: nil, currentDigest: digestB) == .idle)
    }
}
