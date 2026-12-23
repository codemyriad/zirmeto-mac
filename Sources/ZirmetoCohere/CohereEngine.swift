// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import ZirmetoCohereBridge
import ZirmetoWhistle
import ZirmetoTranscription
import Darwin

public struct CohereWord: Sendable, Equatable {
    public let text: String
    public let t0Ms: Int64
    public let t1Ms: Int64
    public init(text: String, t0Ms: Int64, t1Ms: Int64) {
        self.text = text
        self.t0Ms = t0Ms
        self.t1Ms = t1Ms
    }
}

public struct CohereRawOutput: Sendable, Equatable {
    public let text: String
    public let words: [CohereWord]
    public let status: Int32
    public init(text: String, words: [CohereWord], status: Int32 = 0) {
        self.text = text
        self.words = words
        self.status = status
    }
}

public protocol CohereRuntimeBackend: Sendable {
    var selectedBackend: String { get }
    var runtimeIdentity: String { get }
    func decode(samples: [Float], language: String?) throws -> CohereRawOutput
}

public extension CohereRuntimeBackend {
    var selectedBackend: String { CohereEngine.defaultUseMetal ? "metal" : "cpu" }
    var runtimeIdentity: String { "stub" }
}

public enum CohereWords {
    /// Convert transcribe.cpp 10 ms word rows to WhistleTranscript.Word values.
    /// Rejects negative or inverted timestamps; trims whitespace-only tokens.
    public static func decode(_ words: [CohereWord], maxDurationMs: Int64 = 31_000) throws -> [WhistleTranscript.Word] {
        var output: [WhistleTranscript.Word] = []
        output.reserveCapacity(words.count)
        for word in words {
            let trimmed = word.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            guard word.t0Ms >= 0, word.t1Ms >= word.t0Ms, word.t1Ms <= maxDurationMs else {
                throw CohereFailure.invalidWords
            }
            output.append(.init(
                word: trimmed,
                start: Double(word.t0Ms) / 1000.0,
                end: Double(word.t1Ms) / 1000.0,
                probability: 1
            ))
        }
        return output
    }
}

final class NativeCohereBackend: CohereRuntimeBackend, @unchecked Sendable {
    private let handle: OpaquePointer
    private let operations = NSLock()
    private let assets: CohereAssets
    private let threads: Int
    let selectedBackend: String
    let runtimeIdentity: String

    init(assets: CohereAssets, threads: Int, useMetal: Bool) throws {
        guard let value = getenv("DO_NOT_TRACK"), String(cString: value) == "1" else {
            throw CohereFailure.privacy
        }
        var error = [CChar](repeating: 0, count: 4096)
        let handle = assets.library.path.withCString { library in
            assets.modelFile.path.withCString { model in
                zirmeto_cohere_create(library, model, Int32(threads), useMetal ? 1 : 0, &error, error.count)
            }
        }
        guard let handle else {
            let message = String(decoding: error.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            throw CohereFailure.runtime(message)
        }
        self.handle = handle
        self.assets = assets
        self.threads = threads
        let rawBackend = zirmeto_cohere_backend(handle).flatMap { String(validatingCString: $0) }?.lowercased()
        self.selectedBackend = (rawBackend?.isEmpty == false ? rawBackend! : (useMetal ? "metal" : "cpu"))
        let rawVersion = zirmeto_cohere_version(handle).flatMap { String(validatingCString: $0) } ?? "unknown"
        self.runtimeIdentity = "\(rawVersion)@\(assets.librarySHA256)"
    }

    deinit {
        zirmeto_cohere_destroy(handle)
    }

    func openCPU() throws -> any CohereRuntimeBackend {
        try NativeCohereBackend(assets: assets, threads: threads, useMetal: false)
    }

    func decode(samples: [Float], language: String?) throws -> CohereRawOutput {
        operations.lock()
        defer { operations.unlock() }
        var error = [CChar](repeating: 0, count: 4096)
        let result: UnsafeMutablePointer<ZirmetoCohereResult>? = samples.withUnsafeBufferPointer { buffer in
            if let language {
                return language.withCString { langPtr in
                    zirmeto_cohere_decode(handle, buffer.baseAddress, Int32(buffer.count), langPtr, &error, error.count)
                }
            }
            return zirmeto_cohere_decode(handle, buffer.baseAddress, Int32(buffer.count), nil, &error, error.count)
        }
        guard let result else {
            let message = String(decoding: error.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            throw CohereFailure.runtime(message.isEmpty ? "Segment decode failed" : message)
        }
        defer { zirmeto_cohere_result_destroy(result) }
        guard let ptr = result.pointee.text, let fullText = String(validatingCString: ptr) else {
            throw CohereFailure.invalidWords
        }
        var words: [CohereWord] = []
        let count = Int(result.pointee.count)
        if count > 0, let rawWords = result.pointee.words {
            words.reserveCapacity(count)
            for index in 0..<count {
                let item = rawWords[index]
                guard let ptr = item.text, let text = String(validatingCString: ptr) else {
                    throw CohereFailure.invalidWords
                }
                words.append(.init(text: text, t0Ms: item.t0_ms, t1Ms: item.t1_ms))
            }
        }
        return CohereRawOutput(text: fullText, words: words, status: result.pointee.status)
    }
}

/// Instantiated only in the Cohere worker/test process, never in Zirmeto's UI.
public final class CohereEngine: Sendable {
    private let backend: any CohereRuntimeBackend
    private let recovery = NSLock()
    public let threads: Int
    public let selectedBackend: String
    public let runtimeIdentity: String
    public let architecture: String
    public let defaultLanguage: String?

    /// ggml names individual Metal devices MTL0, MTL1, etc. Preserve that name in the cache key.
    public var usesMetal: Bool {
        selectedBackend == "metal" || selectedBackend.wholeMatch(of: /mtl[0-9]+/) != nil
    }

    /// Canonical cache identity for `cassini.recognition-cache.v2`, shared by both the live follower
    /// and final transcription so mismatched runtime/arch/backend caches always force fresh decoding.
    public var cacheModelIdentity: String {
        CoherePin.cacheModelIdentity(
            runtimeIdentity: runtimeIdentity,
            architecture: architecture,
            backend: selectedBackend
        )
    }

    public static var defaultUseMetal: Bool {
        #if arch(arm64)
        return true
        #else
        return false
        #endif
    }

    public init(
        assets: CohereAssets,
        threads: Int = CoherePin.recommendedThreads(physicalCores: CoherePin.physicalCoreCount()),
        useMetal: Bool = CohereEngine.defaultUseMetal,
        defaultLanguage: String? = nil
    ) throws {
        let capped = max(1, min(4, threads))
        let native = try NativeCohereBackend(assets: assets, threads: capped, useMetal: useMetal)
        self.threads = capped
        self.backend = native
        self.selectedBackend = native.selectedBackend
        self.runtimeIdentity = native.runtimeIdentity
        self.architecture = CoherePin.currentArchitecture
        self.defaultLanguage = CoherePin.resolvedLanguage(defaultLanguage)
    }

    /// Dependency-injection initializer for deterministic offline unit tests.
    public init(
        backend: any CohereRuntimeBackend,
        threads: Int = 4,
        useMetal: Bool? = nil,
        defaultLanguage: String? = nil,
        runtimeIdentity: String? = nil,
        architecture: String = CoherePin.currentArchitecture,
        selectedBackend: String? = nil
    ) {
        self.backend = backend
        self.threads = max(1, min(4, threads))
        self.selectedBackend = (selectedBackend ?? useMetal.map { $0 ? "metal" : "cpu" } ?? backend.selectedBackend).lowercased()
        self.runtimeIdentity = runtimeIdentity ?? backend.runtimeIdentity
        self.architecture = architecture.lowercased()
        self.defaultLanguage = CoherePin.resolvedLanguage(defaultLanguage)
    }

    public func transcribe(samples: [Float]) throws -> WhistleTranscript {
        try transcribe(samples: samples, language: defaultLanguage)
    }

    public func transcribe(samples: [Float], language: String?) throws -> WhistleTranscript {
        guard !samples.isEmpty, samples.count <= 480_000, samples.allSatisfy(\.isFinite) else {
            throw CohereFailure.invalidAudio
        }
        return try transcribeSegment(
            samples: samples, language: CoherePin.resolvedLanguage(language),
            memory: LiveSystemResourceProbe.readAvailableMemoryBytes,
            openCPU: { try (self.backend as? NativeCohereBackend)?.openCPU() }
        )
    }

    /// Keep a timed prefix when the decoder reaches its output limit. A passage with
    /// text but no timings would otherwise silently disappear from the saved words.
    private static func timed(_ raw: CohereRawOutput, language: String?, retry: Bool) throws -> WhistleTranscript {
        let words = try CohereWords.decode(raw.words)
        let text = raw.text.trimmingCharacters(in: .whitespacesAndNewlines)
        // Alignment has nothing to time in "..." and returns no words for it. That is
        // a complete result. Letters or digits without a word are a loss.
        let speech = text.unicodeScalars.contains(where: CharacterSet.alphanumerics.contains)
        guard words.isEmpty ? !speech : !text.isEmpty, raw.status == 0 || !words.isEmpty else {
            throw CohereFailure.invalidWords
        }
        var result = WhistleTranscript(text: text, language: language ?? "und", words: words)
        if retry || raw.status != 0 { result.skipRecognitionCache = true }
        return result
    }

    func transcribeSegment(
        samples: [Float], language: String?, memory: () -> UInt64,
        openCPU: () throws -> (any CohereRuntimeBackend)?
    ) throws -> WhistleTranscript {
        var raw: CohereRawOutput?
        do {
            let decoded = try backend.decode(samples: samples, language: language)
            raw = decoded
            return try Self.timed(decoded, language: language, retry: false)
        } catch let failure as CohereFailure {
            switch failure {
            case .invalidWords, .runtime: break
            default: throw failure
            }
            // The engine can recognize text that it cannot place in the audio, for example
            // too many tokens for a very short passage. The CPU can give the same answer.
            // One such passage must not fail the whole meeting, or fail it again on every retry.
            let untimed = raw.flatMap { Self.untimed($0, language: language) }
            func giveUp() throws -> WhistleTranscript {
                guard let untimed else { throw failure }
                return untimed
            }
            guard usesMetal else { return try giveUp() }
            // Only one extra decoder may be alive. Use the same memory thresholds
            // as live transcription and release the CPU model after this segment.
            recovery.lock()
            defer { recovery.unlock() }
            let limits = LiveTranscriptionGate.Config()
            try Task.checkCancellation()
            guard memory() >= limits.startAvailableMemoryBytes else { return try giveUp() }
            do {
                guard let cpu = try openCPU() else { return try giveUp() }
                try Task.checkCancellation()
                guard cpu.selectedBackend.lowercased() == "cpu",
                      memory() >= limits.pauseAvailableMemoryBytes else { return try giveUp() }
                let again = try cpu.decode(samples: samples, language: language)
                try Task.checkCancellation()
                if let result = try? Self.timed(again, language: language, retry: true) { return result }
                if let result = Self.untimed(again, language: language) { return result }
                return try giveUp()
            } catch is CohereFailure {
                return try giveUp()
            }
        }
    }

    /// Text without a single timed word, or nil when the engine returned word rows that are damaged.
    /// It has no words to save and stays out of the cache, so a later run can try the passage again.
    private static func untimed(_ raw: CohereRawOutput, language: String?) -> WhistleTranscript? {
        guard let words = try? CohereWords.decode(raw.words), words.isEmpty else { return nil }
        var result = WhistleTranscript(
            text: raw.text.trimmingCharacters(in: .whitespacesAndNewlines), language: language ?? "und", words: [])
        result.skipRecognitionCache = true
        return result
    }
}
