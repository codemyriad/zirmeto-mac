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

/// HTTP/1.1 client over an `AF_UNIX` domain socket. Works inside macOS App Sandbox
/// without `com.apple.security.network.client` or `com.apple.security.network.server`.
public final class UnixSocketLlamaServerTransport: LlamaServerHTTPTransport, Sendable {
    public let socketPath: String
    public let requestTimeout: TimeInterval

    public init(socketPath: String, requestTimeout: TimeInterval = 300) {
        self.socketPath = socketPath
        self.requestTimeout = requestTimeout
    }

    private final class SocketCancelState: @unchecked Sendable {
        private let lock = NSLock()
        private var fd: Int32 = -1
        private var cancelled = false

        var isCancelled: Bool {
            lock.withLock { cancelled }
        }

        func checkCancellation() throws {
            if Task.isCancelled || isCancelled {
                throw CancellationError()
            }
        }

        func register(fd: Int32) -> Bool {
            lock.withLock {
                if cancelled { return false }
                self.fd = fd
                return true
            }
        }

        func cancel() {
            lock.withLock {
                cancelled = true
                if fd >= 0 {
                    _ = Darwin.shutdown(fd, SHUT_RDWR)
                }
            }
        }

        func close() {
            let toClose: Int32 = lock.withLock {
                let current = fd
                fd = -1
                return current
            }
            if toClose >= 0 {
                Darwin.close(toClose)
            }
        }
    }

    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try Task.checkCancellation()
        let path = self.socketPath
        let timeout = request.timeoutInterval > 0 ? request.timeoutInterval : self.requestTimeout
        let reqCopy = request
        let cancelState = SocketCancelState()
        let task = Task.detached(priority: .userInitiated) {
            try Self.performBlocking(
                request: reqCopy,
                socketPath: path,
                timeout: timeout,
                cancelState: cancelState
            )
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            cancelState.cancel()
            task.cancel()
        }
    }

    private static func performBlocking(
        request: URLRequest,
        socketPath: String,
        timeout: TimeInterval,
        cancelState: SocketCancelState
    ) throws -> (Data, HTTPURLResponse) {
        try cancelState.checkCancellation()
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw LocalLLMBackendError.serverStartupFailed("AF_UNIX socket() failed with errno \(errno)")
        }
        guard cancelState.register(fd: fd) else {
            Darwin.close(fd)
            throw CancellationError()
        }
        defer { cancelState.close() }

        var noSigPipe: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(socketPath.utf8)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard pathBytes.count < maxLen else {
            throw LocalLLMBackendError.serverStartupFailed("Unix socket path exceeds \(maxLen - 1) bytes")
        }
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: UInt8.self, capacity: maxLen) { dst in
                for (i, b) in pathBytes.enumerated() { dst[i] = b }
                dst[pathBytes.count] = 0
            }
        }

        let connectRes = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        try cancelState.checkCancellation()
        guard connectRes == 0 else {
            throw LocalLLMBackendError.serverStartupFailed("AF_UNIX connect() failed with errno \(errno)")
        }

        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }

        let method = request.httpMethod ?? "GET"
        let url = request.url ?? URL(string: "http://localhost/")!
        var target = url.path.isEmpty ? "/" : url.path
        if let query = url.query, !query.isEmpty {
            target += "?\(query)"
        }
        let body = request.httpBody ?? Data()
        var headerText = "\(method) \(target) HTTP/1.1\r\n"
        headerText += "Host: localhost\r\n"
        headerText += "Connection: close\r\n"
        if !body.isEmpty || method == "POST" || method == "PUT" {
            headerText += "Content-Length: \(body.count)\r\n"
        }
        if let headers = request.allHTTPHeaderFields {
            for (k, v) in headers {
                let lower = k.lowercased()
                if lower == "host" || lower == "connection" || lower == "content-length" { continue }
                headerText += "\(k): \(v)\r\n"
            }
        }
        headerText += "\r\n"

        var outgoing = Data(headerText.utf8)
        outgoing.append(body)

        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(max(0.5, timeout) * 1_000_000_000)

        try writeAll(fd: fd, data: outgoing, deadline: deadline, cancelState: cancelState)
        let rawResponse = try readAll(fd: fd, deadline: deadline, cancelState: cancelState)
        return try parseHTTPResponse(raw: rawResponse, url: url)
    }

    private static func writeAll(
        fd: Int32,
        data: Data,
        deadline: UInt64,
        cancelState: SocketCancelState
    ) throws {
        var offset = 0
        try data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            while offset < data.count {
                try cancelState.checkCancellation()
                let now = DispatchTime.now().uptimeNanoseconds
                if now >= deadline {
                    throw URLError(.timedOut)
                }
                let remainingMs = Int32(min(50, max(1, (deadline - now) / 1_000_000)))
                var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                let ready = Darwin.poll(&pfd, 1, remainingMs)
                try cancelState.checkCancellation()
                if ready < 0 {
                    if errno == EINTR { continue }
                    throw LocalLLMBackendError.invalidResponse("poll(POLLOUT) failed: \(errno)")
                }
                if ready == 0 { continue }
                let written = Darwin.write(fd, base.advanced(by: offset), data.count - offset)
                try cancelState.checkCancellation()
                if written < 0 {
                    if errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR { continue }
                    throw LocalLLMBackendError.invalidResponse("AF_UNIX write() failed: \(errno)")
                }
                offset += written
            }
        }
    }

    private static func readAll(
        fd: Int32,
        deadline: UInt64,
        cancelState: SocketCancelState
    ) throws -> Data {
        var result = Data()
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while true {
            try cancelState.checkCancellation()
            let now = DispatchTime.now().uptimeNanoseconds
            if now >= deadline {
                throw URLError(.timedOut)
            }
            let remainingMs = Int32(min(50, max(1, (deadline - now) / 1_000_000)))
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = Darwin.poll(&pfd, 1, remainingMs)
            try cancelState.checkCancellation()
            if ready < 0 {
                if errno == EINTR { continue }
                throw LocalLLMBackendError.invalidResponse("poll(POLLIN) failed: \(errno)")
            }
            if ready == 0 { continue }
            let n = Darwin.read(fd, &buffer, buffer.count)
            try cancelState.checkCancellation()
            if n < 0 {
                if errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR { continue }
                throw LocalLLMBackendError.invalidResponse("AF_UNIX read() failed: \(errno)")
            }
            if n == 0 { break }
            result.append(contentsOf: buffer[0..<n])
        }
        return result
    }

    static func parseHTTPResponse(raw: Data, url: URL) throws -> (Data, HTTPURLResponse) {
        let separator = Data("\r\n\r\n".utf8)
        guard let range = raw.range(of: separator) else {
            throw LocalLLMBackendError.invalidResponse("malformed HTTP response over AF_UNIX")
        }
        let headerData = raw[..<range.lowerBound]
        var bodyData = Data(raw[range.upperBound...])
        guard let headerString = String(data: headerData, encoding: .utf8) else {
            throw LocalLLMBackendError.invalidResponse("non-UTF8 HTTP headers")
        }
        let lines = headerString.components(separatedBy: "\r\n")
        guard let statusLine = lines.first else {
            throw LocalLLMBackendError.invalidResponse("empty HTTP status line")
        }
        let parts = statusLine.split(separator: " ", maxSplits: 2)
        guard parts.count >= 2, let statusCode = Int(parts[1]) else {
            throw LocalLLMBackendError.invalidResponse("invalid HTTP status line: \(statusLine)")
        }
        var headers: [String: String] = [:]
        var isChunked = false
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces)
            let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[key] = val
            if key.lowercased() == "transfer-encoding", val.lowercased().contains("chunked") {
                isChunked = true
            }
        }
        if isChunked {
            bodyData = try decodeChunked(bodyData)
        }
        guard let http = HTTPURLResponse(
            url: url,
            statusCode: statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: headers
        ) else {
            throw LocalLLMBackendError.invalidResponse("could not construct HTTPURLResponse")
        }
        return (bodyData, http)
    }

    private static func decodeChunked(_ data: Data) throws -> Data {
        var output = Data()
        var index = data.startIndex
        let crlf = Data("\r\n".utf8)
        while index < data.endIndex {
            guard let lineEnd = data[index...].range(of: crlf) else {
                throw LocalLLMBackendError.invalidResponse("malformed chunked HTTP body")
            }
            let sizeStr = String(decoding: data[index..<lineEnd.lowerBound], as: UTF8.self)
                .split(separator: ";", maxSplits: 1)[0]
                .trimmingCharacters(in: .whitespaces)
            guard let chunkSize = Int(sizeStr, radix: 16) else {
                throw LocalLLMBackendError.invalidResponse("invalid chunk size: \(sizeStr)")
            }
            index = lineEnd.upperBound
            if chunkSize == 0 { break }
            guard let chunkEnd = data.index(index, offsetBy: chunkSize, limitedBy: data.endIndex) else {
                throw LocalLLMBackendError.invalidResponse("truncated chunked HTTP body")
            }
            output.append(data[index..<chunkEnd])
            index = chunkEnd
            if data[index...].starts(with: crlf) {
                index = data.index(index, offsetBy: 2)
            }
        }
        return output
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
    public let socketPath: String?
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
        socketPath: String? = nil,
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
        self.socketPath = socketPath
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
        socketPath: String? = nil,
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
            socketPath: socketPath,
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
    private let injectedTransport: (any LlamaServerHTTPTransport)?
    private let healthPollNanoseconds: UInt64

    private enum ActiveEndpoint: Sendable {
        case unixSocket(path: String, transport: any LlamaServerHTTPTransport)
        case tcpPort(port: Int, transport: any LlamaServerHTTPTransport)

        var baseURLString: String {
            switch self {
            case .unixSocket: return "http://localhost"
            case .tcpPort(let port, _): return "http://127.0.0.1:\(port)"
            }
        }

        var transport: any LlamaServerHTTPTransport {
            switch self {
            case .unixSocket(_, let t), .tcpPort(_, let t): return t
            }
        }
    }

    private var process: (any LlamaServerProcessHandle)?
    private var activeEndpoint: ActiveEndpoint?
    private var ownedSocketPath: String?
    private var lastLaunchArguments: [String] = []
    private var startupTask: Task<ActiveEndpoint, Error>?
    private var startupGeneration: UInt64 = 0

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
        self.injectedTransport = transport
        self.healthPollNanoseconds = healthPollNanoseconds
    }

    deinit {
        process?.terminate()
        if let socketPath = ownedSocketPath {
            Darwin.unlink(socketPath)
        }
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
        if let envPath = environment["ZIRMETO_LLAMA_SERVER"], !envPath.isEmpty {
            candidates.append(envPath)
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
        startupGeneration &+= 1
        startupTask?.cancel()
        startupTask = nil
        if let proc = process {
            proc.terminate()
        }
        process = nil
        activeEndpoint = nil
        if let socketPath = ownedSocketPath {
            Darwin.unlink(socketPath)
            ownedSocketPath = nil
        }
    }

    public func countTokens(_ text: String) async -> Int? {
        do {
            let endpoint = try await ensureServerRunning()
            guard let url = URL(string: "\(endpoint.baseURLString)/tokenize") else { return nil }
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: ["content": text])
            let (data, http) = try await endpoint.transport.send(req)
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
        let endpoint = try await ensureServerRunning()
        try Task.checkCancellation()

        guard let url = URL(string: "\(endpoint.baseURLString)/v1/chat/completions") else {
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
        let (data, http) = try await endpoint.transport.send(urlRequest)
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

    private func ensureServerRunning() async throws -> ActiveEndpoint {
        try await checkLifecycleAllowed()
        if let proc = process, proc.isRunning, let endpoint = activeEndpoint {
            return endpoint
        }
        if let pending = startupTask {
            let endpoint = try await pending.value
            try await checkLifecycleAllowed()
            return endpoint
        }
        shutdown()
        let generation = startupGeneration

        guard FileManager.default.fileExists(atPath: config.modelURL.path) else {
            throw LocalLLMBackendError.modelNotFound(path: config.modelURL.path)
        }
        let resolved = Self.resolveBinaryURL(explicit: config.binaryURL)
        guard let binaryURL = resolved.url else {
            throw LocalLLMBackendError.binaryNotFound(searchedPaths: resolved.searched)
        }

        let host: String
        let port: Int
        let endpoint: ActiveEndpoint

        if let explicitPort = config.port {
            host = "127.0.0.1"
            port = explicitPort
            let transport = injectedTransport ?? URLSessionLlamaServerTransport(requestTimeout: config.requestTimeoutSeconds)
            endpoint = .tcpPort(port: port, transport: transport)
        } else {
            let socketPath = try config.socketPath ?? Self.allocateSandboxUnixSocketPath()
            Darwin.unlink(socketPath)
            ownedSocketPath = socketPath
            host = socketPath
            port = 8080
            let transport = injectedTransport ?? UnixSocketLlamaServerTransport(
                socketPath: socketPath,
                requestTimeout: config.requestTimeoutSeconds
            )
            endpoint = .unixSocket(path: socketPath, transport: transport)
        }

        let fullCommand = LlamaServerLaunchConfig.buildArguments(
            binary: binaryURL.path,
            modelPath: config.modelURL.path,
            port: port,
            host: host,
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
        // Keep `activeEndpoint` nil until `waitUntilHealthy` succeeds so concurrent callers
        // await `startupTask` instead of sending requests to an unready server.
        let task = Task<ActiveEndpoint, Error> {
            do {
                try await self.waitUntilHealthy(endpoint: endpoint, handle: handle)
                return try self.finishStartup(endpoint: endpoint, handle: handle, generation: generation)
            } catch {
                self.failStartup(generation: generation)
                throw error
            }
        }
        self.startupTask = task
        let readyEndpoint = try await task.value
        try await checkLifecycleAllowed()
        return readyEndpoint
    }

    private func finishStartup(
        endpoint: ActiveEndpoint,
        handle: any LlamaServerProcessHandle,
        generation: UInt64
    ) throws -> ActiveEndpoint {
        guard generation == startupGeneration, handle.isRunning else {
            throw CancellationError()
        }
        self.activeEndpoint = endpoint
        self.startupTask = nil
        return endpoint
    }

    private func failStartup(generation: UInt64) {
        guard generation == startupGeneration else { return }
        self.startupTask = nil
        shutdown()
    }

    private func waitUntilHealthy(endpoint: ActiveEndpoint, handle: any LlamaServerProcessHandle) async throws {
        guard let healthURL = URL(string: "\(endpoint.baseURLString)/health") else {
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
            if let (_, http) = try? await endpoint.transport.send(req), http.statusCode == 200 {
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

    /// Allocate a short `.sock` path inside the app's sandbox temporary directory
    /// that stays strictly below macOS's 104-byte `sockaddr_un.sun_path` limit.
    public static func allocateSandboxUnixSocketPath(
        directory: String = NSTemporaryDirectory()
    ) throws -> String {
        let token = String(UUID().uuidString.prefix(8)).lowercased()
        let candidate = (directory as NSString).appendingPathComponent("l-\(token).sock")
        let maxLen = MemoryLayout.size(ofValue: sockaddr_un().sun_path)
        guard candidate.utf8.count < maxLen else {
            throw LocalLLMBackendError.serverStartupFailed("temporary directory path too long for AF_UNIX socket (\(candidate.utf8.count) >= \(maxLen))")
        }
        return candidate
    }
}
