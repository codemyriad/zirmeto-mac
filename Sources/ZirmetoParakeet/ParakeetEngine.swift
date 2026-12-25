// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import ZirmetoLibrary
import ZirmetoSherpaBridge
import ZirmetoTranscription
import ZirmetoWhistle
import Darwin

public struct ParakeetToken: Sendable {
    public let text: String
    public let timestamp: Float
    public let duration: Float
    public init(text: String, timestamp: Float, duration: Float) { self.text = text; self.timestamp = timestamp; self.duration = duration }
}
public enum ParakeetWords {
    /// D16: keep the engine's float32 values, promote before arithmetic, and
    /// round half away from zero. Punctuation never extends a spoken word.
    private static func isLetterOrNumber(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
             .decimalNumber, .letterNumber, .otherNumber: return true
        default: return false
        }
    }
    public static func decode(_ tokens: [ParakeetToken]) throws -> [WhistleTranscript.Word] {
        struct Word { var text: String; let startMs: Int64; var alnumEndMs: Int64?; var allPiecesEndMs: Int64? }
        var current: Word?, output: [WhistleTranscript.Word] = []
        func flush() throws {
            guard let word = current else { return }
            let trimmed = word.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            let rawEnd = word.alnumEndMs ?? word.allPiecesEndMs ?? word.startMs
            let end = max(word.startMs, rawEnd)
            output.append(.init(word:trimmed,start:Double(word.startMs)/1000,end:Double(end)/1000,probability:1))
        }
        for token in tokens {
            let time = Double(token.timestamp), duration = Double(token.duration)
            guard time.isFinite, duration.isFinite, time >= 0, duration >= 0, time + duration <= 31 else { throw ParakeetFailure.invalidTokens }
            let startMs = Int64((time * 1000).rounded(.toNearestOrAwayFromZero))
            let endMs = Int64(((time + duration) * 1000).rounded(.toNearestOrAwayFromZero))
            let begins = token.text.hasPrefix("▁") || token.text.hasPrefix(" ")
            let piece = begins ? String(token.text.dropFirst()) : token.text
            if begins || current == nil { try flush(); current = Word(text:"",startMs:startMs) }
            current!.text += piece
            current!.allPiecesEndMs = max(current!.allPiecesEndMs ?? Int64.min, endMs)
            if piece.unicodeScalars.contains(where:{ isLetterOrNumber($0) }) {
                current!.alnumEndMs = max(current!.alnumEndMs ?? Int64.min, endMs)
            }
        }
        try flush(); return output
    }
}
/// Instantiated only in the Parakeet worker/golden process, never Zirmeto's UI
/// and never a process that has loaded the Whistle recognizer.
public final class ParakeetEngine {
    private let handle: OpaquePointer
    private let operations = NSLock()
    /// One thread for each performance core, from 2 to 4. Two is the count of every earlier version; on an M4, four
    /// were over 50% faster with the same words and times, and more than four were no faster.
    public static func threads(performanceCores: Int) -> Int32 { Int32(min(4,max(2,performanceCores))) }
    /// Intel Macs have no `perflevel0`: all of their cores count.
    public static func performanceCores() -> Int {
        for name in ["hw.perflevel0.physicalcpu","hw.physicalcpu"] {
            var count: Int32 = 0; var size = MemoryLayout<Int32>.size
            if sysctlbyname(name,&count,&size,nil,0) == 0, count > 0 { return Int(count) }
        }
        return 0
    }
    public static func defaultThreads() -> Int32 {
        threads(performanceCores: performanceCores())
    }
    public init(assets: ParakeetAssets) throws {
        guard let value = getenv("ORT_DISABLE_TELEMETRY"), String(cString:value) == "1" else { throw ParakeetFailure.privacy }
        var error = [CChar](repeating:0,count:4096)
        let threads = Self.threads(performanceCores:Self.performanceCores())
        let handle = assets.library.path.withCString { library in assets.ort.path.withCString { ort in assets.model.path.withCString { model in
            zirmeto_sherpa_create(library,ort,model,threads,&error,error.count)
        } } }
        guard let handle else { throw ParakeetFailure.runtime(String(decoding:error.prefix { $0 != 0 }.map { UInt8(bitPattern:$0) },as:UTF8.self)) }
        self.handle = handle
    }
    deinit { zirmeto_sherpa_destroy(handle) }
    public func transcribe(samples: [Float]) throws -> WhistleTranscript {
        guard !samples.isEmpty, samples.count <= 480000, samples.allSatisfy(\.isFinite) else { throw ParakeetFailure.invalidAudio }
        operations.lock(); defer { operations.unlock() }
        let result = samples.withUnsafeBufferPointer { zirmeto_sherpa_decode(handle,$0.baseAddress,Int32($0.count)) }
        guard let result else { throw ParakeetFailure.runtime("Segment decode failed") }
        defer { zirmeto_sherpa_result_destroy(handle,result) }
        guard let pointer = zirmeto_sherpa_text(result), let text = String(validatingCString:pointer) else { throw ParakeetFailure.invalidTokens }
        var tokens: [ParakeetToken] = []
        for index in 0..<zirmeto_sherpa_count(result) {
            guard let pointer = zirmeto_sherpa_token(result,index), let piece = String(validatingCString:pointer) else { throw ParakeetFailure.invalidTokens }
            tokens.append(.init(text:piece,timestamp:zirmeto_sherpa_timestamp(result,index),duration:zirmeto_sherpa_duration(result,index)))
        }
        return .init(text:text.trimmingCharacters(in:.whitespacesAndNewlines),language:"und",words:try ParakeetWords.decode(tokens))
    }
}

public enum VoiceEmbeddingEngine {
    public static func compute(assets: ParakeetAssets, samples: [Float]) throws -> [Float] {
        guard samples.count >= 64000, samples.count <= 720000, samples.allSatisfy(\.isFinite) else { throw ParakeetFailure.invalidAudio }
        var output=[Float](repeating:0,count:512)
        let ok=assets.library.path.withCString { library in assets.ort.path.withCString { ort in assets.model.path.withCString { model in
            samples.withUnsafeBufferPointer { zirmeto_voice_embedding(library,ort,model,$0.baseAddress,Int32($0.count),&output) }
        } } }
        guard ok == 1, output.allSatisfy(\.isFinite) else { throw ParakeetFailure.invalidAudio }
        return output
    }
}

/// One diarized speech span emitted by Nemotron/Sortformer over a 16 kHz mono PCM buffer.
public struct SherpaDiarizationSpan: Equatable, Sendable {
    public let startSeconds: Double
    public let endSeconds: Double
    public let speakerIndex: Int32

    public init(startSeconds: Double, endSeconds: Double, speakerIndex: Int32) {
        self.startSeconds = startSeconds
        self.endSeconds = endSeconds
        self.speakerIndex = speakerIndex
    }
}

/// Worker-process wrapper around Nemotron-3-Diarization (Sortformer) via `ZirmetoSherpaBridge`.
public final class NemotronDiarizationEngine: LiveDiarizerBackend, @unchecked Sendable {
    private let handle: OpaquePointer
    private let operations = NSLock()
    public let modelIdentity: String

    public static func defaultNumThreads(performanceCores: Int = ParakeetEngine.performanceCores()) -> Int32 {
        ParakeetEngine.threads(performanceCores: performanceCores)
    }

    public init(
        assets: ParakeetAssets,
        numThreads: Int32 = NemotronDiarizationEngine.defaultNumThreads(),
        minDurationOn: Float = 0.0,
        minDurationOff: Float = 0.0,
        modelIdentity: String = NemotronDiarizationPin.modelIdentity
    ) throws {
        guard let value = getenv("ORT_DISABLE_TELEMETRY"), String(cString: value) == "1" else {
            throw ParakeetFailure.privacy
        }
        var error = [CChar](repeating: 0, count: 4096)
        let handle = assets.library.path.withCString { library in
            assets.ort.path.withCString { ort in
                assets.model.path.withCString { model in
                    zirmeto_diarizer_create(library, ort, model, numThreads, minDurationOn, minDurationOff, &error, error.count)
                }
            }
        }
        guard let handle else {
            throw ParakeetFailure.runtime(String(decoding: error.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self))
        }
        self.handle = handle
        self.modelIdentity = modelIdentity
    }

    deinit {
        zirmeto_diarizer_destroy(handle)
    }

    public func diarize(samples: [Float]) throws -> [SherpaDiarizationSpan] {
        try samples.withUnsafeBufferPointer { try diarize(samples: $0) }
    }

    public func diarize(samples: UnsafeBufferPointer<Float>) throws -> [SherpaDiarizationSpan] {
        try diarize(samples: samples, onProgress: nil)
    }

    public func diarize(
        samples: UnsafeBufferPointer<Float>,
        onProgress: (@Sendable (_ processedChunks: Int32, _ totalChunks: Int32) -> Void)?
    ) throws -> [SherpaDiarizationSpan] {
        guard !samples.isEmpty, samples.count <= Int(Int32.max), let base = samples.baseAddress else {
            throw ParakeetFailure.invalidAudio
        }
        operations.lock()
        defer { operations.unlock() }
        var rawSegments: UnsafeMutablePointer<ZirmetoDiarizerSegment>?
        final class ProgressBox {
            let handler: @Sendable (Int32, Int32) -> Void
            init(_ handler: @escaping @Sendable (Int32, Int32) -> Void) { self.handler = handler }
        }
        let count: Int32
        if let onProgress {
            let box = ProgressBox(onProgress)
            count = withExtendedLifetime(box) {
                let ptr = Unmanaged.passUnretained(box).toOpaque()
                return zirmeto_diarizer_process_with_progress(
                    handle,
                    base,
                    Int32(samples.count),
                    { done, total, userData in
                        guard let userData else { return }
                        let box = Unmanaged<ProgressBox>.fromOpaque(userData).takeUnretainedValue()
                        box.handler(done, total)
                    },
                    ptr,
                    &rawSegments
                )
            }
        } else {
            count = zirmeto_diarizer_process(handle, base, Int32(samples.count), &rawSegments)
        }
        guard count >= 0 else {
            throw ParakeetFailure.runtime("Nemotron/Sortformer diarization failed")
        }
        defer {
            if let rawSegments {
                zirmeto_diarizer_free_segments(rawSegments)
            }
        }
        guard count > 0, let rawSegments else { return [] }
        var spans: [SherpaDiarizationSpan] = []
        spans.reserveCapacity(Int(count))
        for i in 0..<Int(count) {
            let seg = rawSegments[i]
            let start = Double(seg.start)
            let end = Double(seg.end)
            guard start.isFinite, end.isFinite, end >= start else { continue }
            spans.append(SherpaDiarizationSpan(startSeconds: max(0, start), endSeconds: max(0, end), speakerIndex: seg.speaker))
        }
        return spans
    }

    public func diarize(samples: [Float]) throws -> [LiveDiarizationSpan] {
        try samples.withUnsafeBufferPointer { try diarize(samples: $0) }
    }

    public static func convertToLiveSpans(
        _ raw: [SherpaDiarizationSpan],
        sampleCount: Int,
        sampleRate: Int = 16_000
    ) -> [LiveDiarizationSpan] {
        let rate = Double(sampleRate)
        return raw.compactMap { span in
            guard span.speakerIndex >= 0,
                  span.startSeconds.isFinite,
                  span.endSeconds.isFinite,
                  span.endSeconds > span.startSeconds else { return nil }
            let s = max(0, min(sampleCount, Int((span.startSeconds * rate).rounded())))
            let e = max(s, min(sampleCount, Int((span.endSeconds * rate).rounded())))
            return LiveDiarizationSpan(
                startSample: s,
                endSample: e,
                speakerCluster: span.speakerIndex,
                startSeconds: span.startSeconds,
                endSeconds: span.endSeconds
            )
        }
    }

    public func diarize(samples: UnsafeBufferPointer<Float>) throws -> [LiveDiarizationSpan] {
        try diarize(samples: samples, onProgress: nil)
    }

    public func diarize(
        samples: UnsafeBufferPointer<Float>,
        onProgress: (@Sendable (_ processedChunks: Int32, _ totalChunks: Int32) -> Void)?
    ) throws -> [LiveDiarizationSpan] {
        let raw: [SherpaDiarizationSpan] = try diarize(samples: samples, onProgress: onProgress)
        return Self.convertToLiveSpans(raw, sampleCount: samples.count)
    }
}

/// Reusable CAM++ voiceprint extractor session for opportunistic live speaker matching.
public final class VoiceEmbeddingSession: LiveVoiceEmbeddingBackend, @unchecked Sendable {
    private let handle: OpaquePointer
    private let operations = NSLock()

    public static func defaultNumThreads(performanceCores: Int = ParakeetEngine.performanceCores()) -> Int32 {
        ParakeetEngine.threads(performanceCores: performanceCores)
    }

    public init(assets: ParakeetAssets, numThreads: Int32 = VoiceEmbeddingSession.defaultNumThreads()) throws {
        guard let value = getenv("ORT_DISABLE_TELEMETRY"), String(cString: value) == "1" else {
            throw ParakeetFailure.privacy
        }
        var error = [CChar](repeating: 0, count: 4096)
        let handle = assets.library.path.withCString { library in
            assets.ort.path.withCString { ort in
                assets.model.path.withCString { model in
                    zirmeto_voice_extractor_create(library, ort, model, numThreads, &error, error.count)
                }
            }
        }
        guard let handle else {
            throw ParakeetFailure.runtime(String(decoding: error.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self))
        }
        self.handle = handle
    }

    deinit {
        zirmeto_voice_extractor_destroy(handle)
    }

    public func computeEmbedding(samples: [Float]) throws -> [Float] {
        guard samples.count >= 64000, samples.count <= 720000, samples.allSatisfy(\.isFinite) else {
            throw ParakeetFailure.invalidAudio
        }
        operations.lock()
        defer { operations.unlock() }
        var output = [Float](repeating: 0, count: 512)
        let ok = samples.withUnsafeBufferPointer { buffer in
            zirmeto_voice_extractor_compute(handle, buffer.baseAddress, Int32(buffer.count), &output)
        }
        guard ok == 1, output.allSatisfy(\.isFinite) else {
            throw ParakeetFailure.invalidAudio
        }
        return output
    }
}

/// ASR-independent loader for Tier 2 Nemotron diarization + optional CAM++ voice matching,
/// shared by `zirmeto-whistle-worker`, `zirmeto-parakeet-worker`, and `zirmeto-cohere-worker`.
public enum WorkerDiarizationSupport {
    public final class Loaded: @unchecked Sendable {
        public let diarizer: any LiveDiarizerBackend
        public let voiceBackend: (any LiveVoiceEmbeddingBackend)?
        public let savedVoices: [SavedVoice]
        public let voicesDirectory: URL?
        public let voicesGeneration: Int64
        public let voicesSignature: String?
        public let config: LiveDiarizationConfig

        public init(
            diarizer: any LiveDiarizerBackend,
            voiceBackend: (any LiveVoiceEmbeddingBackend)?,
            savedVoices: [SavedVoice],
            voicesDirectory: URL? = nil,
            voicesGeneration: Int64 = 0,
            voicesSignature: String? = nil,
            config: LiveDiarizationConfig = LiveDiarizationConfig()
        ) {
            self.diarizer = diarizer
            self.voiceBackend = voiceBackend
            self.savedVoices = savedVoices
            self.voicesDirectory = voicesDirectory
            self.voicesGeneration = voicesGeneration
            self.voicesSignature = voicesSignature
            self.config = config
        }

        public func makeCoordinator(uiLanguage: ZirmetoLanguage) -> LiveDiarizationCoordinator {
            if let voicesDirectory {
                let snap = SavedVoicesStore.readSnapshotReadOnly(directory: voicesDirectory)
                return LiveDiarizationCoordinator(
                    config: config,
                    diarizer: diarizer,
                    voiceBackend: voiceBackend,
                    savedVoices: snap.voices,
                    voicesDirectory: voicesDirectory,
                    voicesGeneration: snap.generation,
                    voicesSignature: snap.fileSignature,
                    uiLanguage: uiLanguage
                )
            }
            return LiveDiarizationCoordinator(
                config: config,
                diarizer: diarizer,
                voiceBackend: voiceBackend,
                savedVoices: savedVoices,
                uiLanguage: uiLanguage
            )
        }

        public func makeFinalContext(
            liveSnapshots: [String: LiveDiarizationSnapshot]
        ) -> MeetingTranscriber.FinalDiarizationContext {
            let currentVoices = voicesDirectory.map { SavedVoicesStore.readVoicesReadOnly(directory: $0) } ?? savedVoices
            return MeetingTranscriber.FinalDiarizationContext(
                diarizer: diarizer,
                config: config,
                voiceBackend: voiceBackend,
                savedVoices: currentVoices,
                voicesDirectory: voicesDirectory,
                liveSnapshots: liveSnapshots
            )
        }
    }

    /// Loads verified Nemotron diarization + optional CAM++ voice matching.
    /// Pass `existingAssets` when called from `zirmeto-parakeet-worker` so standalone
    /// `--runtime` invocations reuse the already-verified Sherpa/ORT libraries;
    /// Whistle and Cohere workers omit `existingAssets` and verify against the signed bundle.
    public static func load(
        diarizationModelPath: String?,
        voiceModelPath: String?,
        voicesDirectoryPath: String?,
        existingAssets: ParakeetAssets? = nil
    ) -> Loaded? {
        guard let diarDir = diarizationModelPath, !diarDir.isEmpty else { return nil }
        let diarURL = URL(fileURLWithPath: diarDir)
        let diarAssets: ParakeetAssets
        if let existingAssets {
            guard let verified = try? existingAssets.verifiedDiarizationModel(in: diarURL) else { return nil }
            diarAssets = verified
        } else {
            guard let verified = try? ParakeetAssets.bundledDiarizationModel(in: diarURL) else { return nil }
            diarAssets = verified
        }
        let threads = ParakeetEngine.defaultThreads()
        guard let diarEngine = try? NemotronDiarizationEngine(assets: diarAssets, numThreads: threads) else { return nil }

        var voiceSession: VoiceEmbeddingSession?
        var voicesDirURL: URL?
        var savedVoices: [SavedVoice] = []
        var voicesGeneration: Int64 = 0
        var voicesSignature: String?
        if let voicesDir = voicesDirectoryPath, !voicesDir.isEmpty {
            let dirURL = URL(fileURLWithPath: voicesDir)
            voicesDirURL = dirURL
            let snap = SavedVoicesStore.readSnapshotReadOnly(directory: dirURL)
            savedVoices = snap.voices
            voicesGeneration = snap.generation
            voicesSignature = snap.fileSignature
        }
        if let voiceDir = voiceModelPath, !voiceDir.isEmpty {
            let voiceURL = URL(fileURLWithPath: voiceDir)
            let voiceAssets: ParakeetAssets?
            if let existingAssets {
                voiceAssets = try? existingAssets.verifiedVoiceModel(in: voiceURL)
            } else {
                voiceAssets = try? ParakeetAssets.bundledVoiceModel(in: voiceURL)
            }
            if let voiceAssets, let session = try? VoiceEmbeddingSession(assets: voiceAssets, numThreads: threads) {
                voiceSession = session
            }
        }
        return Loaded(
            diarizer: diarEngine,
            voiceBackend: voiceSession,
            savedVoices: savedVoices,
            voicesDirectory: voicesDirURL,
            voicesGeneration: voicesGeneration,
            voicesSignature: voicesSignature
        )
    }
}
