// SPDX-License-Identifier: GPL-3.0-or-later
import Darwin
import Foundation

// MARK: - Errors & Dependency Injection Protocols

public enum LocalLLMBackendError: Error, Equatable, Sendable {
    case binaryNotFound(searchedPaths: [String])
    case modelNotFound(path: String)
    case pausedByResources([LocalLLMPauseReason])
    case serverStartupFailed(String)
    case serverExited(status: Int32)
    case invalidResponse(String)
    case httpError(statusCode: Int, body: String)
}

public protocol LlamaServerHTTPTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

public final class URLSessionLlamaServerTransport: LlamaServerHTTPTransport, @unchecked Sendable {
    private let session: URLSession

    public init(requestTimeout: TimeInterval = 300) {
        let config = URLSessionConfiguration.ephemeral
        config.waitsForConnectivity = false
        config.timeoutIntervalForRequest = requestTimeout
        config.timeoutIntervalForResource = max(requestTimeout * 2, 600)
        config.httpShouldSetCookies = false
        config.urlCache = nil
        self.session = URLSession(configuration: config)
    }

    deinit {
        session.invalidateAndCancel()
    }

    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try Task.checkCancellation()
        final class TaskBox: @unchecked Sendable {
            private let lock = NSLock()
            var task: URLSessionDataTask?
            func set(_ t: URLSessionDataTask) {
                lock.lock(); task = t; lock.unlock()
            }
            func cancel() {
                lock.lock(); let t = task; lock.unlock()
                t?.cancel()
            }
        }
        let box = TaskBox()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let dataTask = session.dataTask(with: request) { data, response, error in
                    if let error {
                        if (error as? URLError)?.code == .cancelled {
                            continuation.resume(throwing: CancellationError())
                        } else {
                            continuation.resume(throwing: error)
                        }
                        return
                    }
                    guard let http = response as? HTTPURLResponse else {
                        continuation.resume(throwing: LocalLLMBackendError.invalidResponse("non-HTTP response"))
                        return
                    }
                    continuation.resume(returning: (data ?? Data(), http))
                }
                box.set(dataTask)
                dataTask.resume()
            }
        } onCancel: {
            box.cancel()
        }
    }
}

public protocol LlamaServerProcessHandle: Sendable {
    var isRunning: Bool { get }
    var terminationStatus: Int32 { get }
    func terminate()
}

public protocol LlamaServerProcessLauncher: Sendable {
    func launch(executablePath: String, arguments: [String]) throws -> any LlamaServerProcessHandle
}

private final class FoundationProcessHandle: LlamaServerProcessHandle, @unchecked Sendable {
    private let process: Process

    init(_ process: Process) {
        self.process = process
    }

    var isRunning: Bool { process.isRunning }
    var terminationStatus: Int32 { process.terminationStatus }

    func terminate() {
        guard process.isRunning else { return }
        process.terminate()
        // Wait briefly for graceful SIGTERM exit before escalating to SIGKILL.
        let pid = process.processIdentifier
        if pid > 0 {
            for _ in 0..<20 where process.isRunning {
                usleep(25_000)
            }
            if process.isRunning {
                kill(pid, SIGKILL)
            }
        }
    }
}

public struct FoundationLlamaServerLauncher: LlamaServerProcessLauncher, Sendable {
    public init() {}

    public func launch(executablePath: String, arguments: [String]) throws -> any LlamaServerProcessHandle {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        return FoundationProcessHandle(process)
    }
}

// MARK: - Configuration

public struct LlamaServerBackendConfig: Equatable, Sendable {
    public let modelURL: URL
    public let modelName: String
    public let ctxSize: Int
    public let kvCache: String
    public let flashAttn: Bool
    public let gpuLayers: Int
    public let threads: Int?
    public let thinkingBudget: Int
    public let binaryURL: URL?
    public let port: Int?
    public let extraArgs: [String]
    public let startupTimeoutSeconds: Double
    public let requestTimeoutSeconds: Double

    public init(
        modelURL: URL,
        modelName: String? = nil,
        ctxSize: Int = 24576,
        kvCache: String = "q8_0",
        flashAttn: Bool = true,
        gpuLayers: Int = -1,
        threads: Int? = nil,
        thinkingBudget: Int = 0,
        binaryURL: URL? = nil,
        port: Int? = nil,
        extraArgs: [String] = [],
        startupTimeoutSeconds: Double = 60.0,
        requestTimeoutSeconds: Double = 300.0
    ) {
        self.modelURL = modelURL
        self.modelName = modelName ?? modelURL.deletingPathExtension().lastPathComponent
        self.ctxSize = ctxSize
        self.kvCache = kvCache
        self.flashAttn = flashAttn
        self.gpuLayers = gpuLayers
        self.threads = threads
        self.thinkingBudget = thinkingBudget
        self.binaryURL = binaryURL
        self.port = port
        self.extraArgs = extraArgs
        self.startupTimeoutSeconds = startupTimeoutSeconds
        self.requestTimeoutSeconds = requestTimeoutSeconds
    }

    public init(
        modelURL: URL,
        selection: LocalLLMTierSelection,
        binaryURL: URL? = nil,
        gpuLayers: Int = -1,
        threads: Int? = nil,
        port: Int? = nil,
        extraArgs: [String] = []
    ) {
        self.init(
            modelURL: modelURL,
            modelName: selection.recommendedModel ?? modelURL.deletingPathExtension().lastPathComponent,
            ctxSize: selection.ctxSize ?? 24576,
            kvCache: selection.kvCache ?? "q8_0",
            flashAttn: selection.flashAttn,
            gpuLayers: gpuLayers,
            threads: threads,
            thinkingBudget: selection.thinkingBudget,
            binaryURL: binaryURL,
            port: port,
            extraArgs: extraArgs
        )
    }
}

// MARK: - Production llama.cpp Backend

/// Production `LocalLLMBackend` backed by a local `llama-server` subprocess with
/// Metal acceleration (`-ngl -1`), quantized KV cache (`q8_0`/`q4_0`), flash attention,
/// native reasoning control (`--reasoning off --reasoning-budget 0` when `tb == 0`),
/// and thermal/memory-pressure lifecycle integration.
public actor LlamaServerBackend: LocalLLMBackend {
    public nonisolated let modelName: String
    public let config: LlamaServerBackendConfig

    private let lifecycle: LocalLLMLifecycleController?
    private let launcher: any LlamaServerProcessLauncher
    private let transport: any LlamaServerHTTPTransport
    private let healthPollNanoseconds: UInt64

    private var process: (any LlamaServerProcessHandle)?
    private var activePort: Int?
    private var lastLaunchArguments: [String] = []

    public init(
        config: LlamaServerBackendConfig,
        lifecycle: LocalLLMLifecycleController? = nil,
        launcher: any LlamaServerProcessLauncher = FoundationLlamaServerLauncher(),
        transport: (any LlamaServerHTTPTransport)? = nil,
        healthPollNanoseconds: UInt64 = 100_000_000
    ) {
        self.config = config
        self.modelName = config.modelName
        self.lifecycle = lifecycle
        self.launcher = launcher
        self.transport = transport ?? URLSessionLlamaServerTransport(requestTimeout: config.requestTimeoutSeconds)
        self.healthPollNanoseconds = healthPollNanoseconds
    }

    deinit {
        process?.terminate()
    }

    public var isServerRunning: Bool {
        process?.isRunning ?? false
    }

    public var launchedArguments: [String] {
        lastLaunchArguments
    }

    /// Resolve a `llama-server` executable from explicit override, environment variable,
    /// app bundle, or standard Homebrew locations.
    public static func resolveBinaryURL(explicit: URL? = nil, environment: [String: String] = ProcessInfo.processInfo.environment) -> (url: URL?, searched: [String]) {
        var candidates: [String] = []
        if let explicit {
            candidates.append(explicit.path)
        }
        if let envPath = environment["CASSINI_LLAMA_SERVER"], !envPath.isEmpty {
            candidates.append(envPath)
        }
        if let bundleExecutable = Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("llama-server") {
            candidates.append(bundleExecutable.path)
        }
        if let resourceURL = Bundle.main.resourceURL?.appendingPathComponent("llama-server") {
            candidates.append(resourceURL.path)
        }
        candidates.append(contentsOf: [
            "/opt/homebrew/bin/llama-server",
            "/usr/local/bin/llama-server",
        ])

        let fm = FileManager.default
        for path in candidates where fm.isExecutableFile(atPath: path) {
            return (URL(fileURLWithPath: path), candidates)
        }
        return (nil, candidates)
    }

    /// Stop `llama-server` and release model weights and Metal KV-cache memory immediately.
    public func shutdown() {
        if let proc = process {
            proc.terminate()
        }
        process = nil
        activePort = nil
    }

    public func countTokens(_ text: String) async -> Int? {
        do {
            let port = try await ensureServerRunning()
            guard let url = URL(string: "http://127.0.0.1:\(port)/tokenize") else { return nil }
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: ["content": text])
            let (data, http) = try await transport.send(req)
            guard (200..<300).contains(http.statusCode),
                  let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let tokens = obj["tokens"] as? [Any] else {
                return nil
            }
            return tokens.count
        } catch {
            return nil
        }
    }

    public func complete(_ request: LLMCompletionRequest) async throws -> LLMCompletionResponse {
        try await checkLifecycleAllowed()
        let port = try await ensureServerRunning()
        try Task.checkCancellation()

        guard let url = URL(string: "http://127.0.0.1:\(port)/v1/chat/completions") else {
            throw LocalLLMBackendError.invalidResponse("invalid completion URL")
        }
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = "POST"
        urlRequest.timeoutInterval = config.requestTimeoutSeconds
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.httpBody = try Self.encodeChatCompletionBody(
            request: request,
            modelName: modelName
        )

        let start = DispatchTime.now().uptimeNanoseconds
        let (data, http) = try await transport.send(urlRequest)
        let elapsedMs = Int((DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)

        try await checkLifecycleAllowed()
        guard (200..<300).contains(http.statusCode) else {
            let body = String(data: data.prefix(512), encoding: .utf8) ?? ""
            throw LocalLLMBackendError.httpError(statusCode: http.statusCode, body: body)
        }
        return try Self.decodeChatCompletionResponse(data: data, elapsedMs: elapsedMs, fallbackModel: modelName)
    }

    // MARK: - Pure Request/Response Encoding (Testable Offline)

    public static func encodeChatCompletionBody(
        request: LLMCompletionRequest,
        modelName: String
    ) throws -> Data {
        var payload: [String: Any] = [
            "model": modelName,
            "messages": request.messages.map { ["role": $0.role, "content": $0.content] },
            "max_tokens": request.maxTokens,
            "temperature": request.temperature,
            "stream": false,
        ]
        if let kwargs = request.chatTemplateKwargs {
            payload["chat_template_kwargs"] = kwargs
        }
        if let repeatPenalty = request.repeatPenalty {
            payload["repeat_penalty"] = repeatPenalty
        }
        if let formatJSON = request.responseFormatJSON,
           let formatData = formatJSON.data(using: .utf8),
           let formatObject = try? JSONSerialization.jsonObject(with: formatData) {
            payload["response_format"] = formatObject
        }
        return try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
    }

    public static func decodeChatCompletionResponse(
        data: Data,
        elapsedMs: Int = 0,
        fallbackModel: String = ""
    ) throws -> LLMCompletionResponse {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = root["choices"] as? [[String: Any]],
              let first = choices.first,
              let message = first["message"] as? [String: Any] else {
            throw LocalLLMBackendError.invalidResponse("missing choices[0].message")
        }
        let content = (message["content"] as? String) ?? ""
        let finishReason = (first["finish_reason"] as? String) ?? "stop"
        let usage = root["usage"] as? [String: Any]
        let promptTokens = (usage?["prompt_tokens"] as? Int) ?? 0
        let completionTokens = (usage?["completion_tokens"] as? Int) ?? 0
        let model = (root["model"] as? String) ?? fallbackModel

        return LLMCompletionResponse(
            content: content,
            finishReason: finishReason,
            promptTokens: promptTokens,
            completionTokens: completionTokens,
            elapsedMs: elapsedMs,
            model: model
        )
    }

    // MARK: - Server Lifecycle

    private func checkLifecycleAllowed() async throws {
        try Task.checkCancellation()
        if let lifecycle {
            let reasons = await lifecycle.pauseReasons
            if !reasons.isEmpty {
                shutdown()
                throw LocalLLMBackendError.pausedByResources(reasons)
            }
        }
    }

    private func ensureServerRunning() async throws -> Int {
        try await checkLifecycleAllowed()
        if let proc = process, proc.isRunning, let port = activePort {
            return port
        }
        shutdown()

        guard FileManager.default.fileExists(atPath: config.modelURL.path) else {
            throw LocalLLMBackendError.modelNotFound(path: config.modelURL.path)
        }
        let resolved = Self.resolveBinaryURL(explicit: config.binaryURL)
        guard let binaryURL = resolved.url else {
            throw LocalLLMBackendError.binaryNotFound(searchedPaths: resolved.searched)
        }

        let port = try config.port ?? Self.allocateEphemeralLoopbackPort()
        let fullCommand = LlamaServerLaunchConfig.buildArguments(
            binary: binaryURL.path,
            modelPath: config.modelURL.path,
            port: port,
            ctxSize: config.ctxSize,
            kvCache: config.kvCache,
            flashAttn: config.flashAttn,
            gpuLayers: config.gpuLayers,
            threads: config.threads,
            thinkingBudget: config.thinkingBudget,
            extraArgs: config.extraArgs
        )
        let args = Array(fullCommand.dropFirst())
        lastLaunchArguments = args

        let handle = try launcher.launch(executablePath: binaryURL.path, arguments: args)
        self.process = handle
        self.activePort = port

        do {
            try await waitUntilHealthy(port: port, handle: handle)
            return port
        } catch {
            shutdown()
            throw error
        }
    }

    private func waitUntilHealthy(port: Int, handle: any LlamaServerProcessHandle) async throws {
        guard let healthURL = URL(string: "http://127.0.0.1:\(port)/health") else {
            throw LocalLLMBackendError.serverStartupFailed("invalid health URL")
        }
        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(max(1.0, config.startupTimeoutSeconds) * 1_000_000_000)

        while DispatchTime.now().uptimeNanoseconds < deadline {
            try await checkLifecycleAllowed()
            if !handle.isRunning {
                throw LocalLLMBackendError.serverExited(status: handle.terminationStatus)
            }
            var req = URLRequest(url: healthURL)
            req.httpMethod = "GET"
            req.timeoutInterval = 2.0
            if let (_, http) = try? await transport.send(req), http.statusCode == 200 {
                return
            }
            if healthPollNanoseconds > 0 {
                try await Task.sleep(nanoseconds: healthPollNanoseconds)
            } else {
                await Task.yield()
            }
        }
        throw LocalLLMBackendError.serverStartupFailed("llama-server did not become healthy within \(Int(config.startupTimeoutSeconds))s")
    }

    private static func allocateEphemeralLoopbackPort() throws -> Int {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw LocalLLMBackendError.serverStartupFailed("socket() failed") }
        defer { Darwin.close(fd) }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")

        let bindResult = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else {
            throw LocalLLMBackendError.serverStartupFailed("bind() failed with errno \(errno)")
        }

        var bound = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(fd, $0, &len)
            }
        }
        guard nameResult == 0 else {
            throw LocalLLMBackendError.serverStartupFailed("getsockname() failed")
        }
        return Int(UInt16(bigEndian: bound.sin_port))
    }
}
