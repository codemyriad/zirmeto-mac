// SPDX-License-Identifier: GPL-3.0-or-later
import CryptoKit
import Darwin
import Foundation
import MachO

public enum CohereBenchmarkBackendRequest: String, Codable, Equatable, Sendable {
    case metal
    case cpu

    public var useMetal: Bool { self == .metal }

    /// Matches both generic names (`metal`, `cpu`) and ggml device identifiers (e.g. `mtl0`).
    public func matches(actualBackend: String) -> Bool {
        let normalized = actualBackend.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch self {
        case .metal:
            return normalized == "metal" || normalized.hasPrefix("mtl")
        case .cpu:
            return normalized == "cpu"
        }
    }
}

public struct CohereBenchmarkPatch: Codable, Equatable, Sendable {
    public let name: String
    public let sha256: String

    public init(name: String, sha256: String) {
        self.name = name
        self.sha256 = sha256
    }
}

public struct CohereBenchmarkHardware: Codable, Equatable, Sendable {
    public let platform: String
    public let chip: String
    public let machine: String
    public let modelIdentifier: String
    public let osName: String
    public let osVersion: String
    public let osBuild: String
    public let physicalCores: Int
    public let logicalCores: Int
    public let physicalMemoryBytes: UInt64
    public let rosettaTranslated: Bool

    public init(
        platform: String = "macos",
        chip: String,
        machine: String,
        modelIdentifier: String,
        osName: String = "macOS",
        osVersion: String,
        osBuild: String,
        physicalCores: Int,
        logicalCores: Int,
        physicalMemoryBytes: UInt64,
        rosettaTranslated: Bool
    ) {
        self.platform = platform
        self.chip = chip
        self.machine = machine
        self.modelIdentifier = modelIdentifier
        self.osName = osName
        self.osVersion = osVersion
        self.osBuild = osBuild
        self.physicalCores = physicalCores
        self.logicalCores = logicalCores
        self.physicalMemoryBytes = physicalMemoryBytes
        self.rosettaTranslated = rosettaTranslated
    }

    public static func current() -> CohereBenchmarkHardware {
        let os = ProcessInfo.processInfo.operatingSystemVersion
        let osVersion = "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"
        return CohereBenchmarkHardware(
            chip: sysctlString("machdep.cpu.brand_string") ?? "unknown",
            machine: sysctlString("hw.machine") ?? CoherePin.currentArchitecture,
            modelIdentifier: sysctlString("hw.model") ?? "unknown",
            osVersion: osVersion,
            osBuild: sysctlString("kern.osversion") ?? "unknown",
            physicalCores: CoherePin.physicalCoreCount(),
            logicalCores: Int(sysctlInt32("hw.logicalcpu") ?? Int32(ProcessInfo.processInfo.processorCount)),
            physicalMemoryBytes: ProcessInfo.processInfo.physicalMemory,
            rosettaTranslated: sysctlInt32("sysctl.proc_translated") == 1
        )
    }

    private static func sysctlString(_ name: String) -> String? {
        var size: Int = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return nil }
        let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        let value = String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    private static func sysctlInt32(_ name: String) -> Int32? {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname(name, &value, &size, nil, 0) == 0 else { return nil }
        return value
    }
}

public struct CohereBenchmarkRuntimeInfo: Codable, Equatable, Sendable {
    public let engine: String
    public let engineVersion: String
    public let engineRevision: String
    public let patches: [CohereBenchmarkPatch]
    public let librarySha256: String
    public let runtimeIdentity: String
    public let modelId: String
    public let modelFilename: String
    public let modelSha256: String
    public let language: String
    public let transcriptStyle: String
    public let timestamps: String

    public init(
        engine: String = "transcribe.cpp",
        engineVersion: String,
        engineRevision: String,
        patches: [CohereBenchmarkPatch],
        librarySha256: String,
        runtimeIdentity: String,
        modelId: String = CoherePin.id,
        modelFilename: String = CoherePin.modelFilename,
        modelSha256: String = CoherePin.sourceSHA256,
        language: String = "auto",
        transcriptStyle: String = "verbatim",
        timestamps: String = "word"
    ) {
        self.engine = engine
        self.engineVersion = engineVersion
        self.engineRevision = engineRevision
        self.patches = patches
        self.librarySha256 = librarySha256
        self.runtimeIdentity = runtimeIdentity
        self.modelId = modelId
        self.modelFilename = modelFilename
        self.modelSha256 = modelSha256
        self.language = language
        self.transcriptStyle = transcriptStyle
        self.timestamps = timestamps
    }
}

public struct CohereBenchmarkClipInput: Sendable {
    public let name: String
    public let fixtureSha256: String?
    public let sampleRateHz: Int
    public let samples: [Float]

    public init(
        name: String,
        fixtureSha256: String? = nil,
        sampleRateHz: Int = 16_000,
        samples: [Float]
    ) {
        self.name = name
        self.fixtureSha256 = fixtureSha256
        self.sampleRateHz = sampleRateHz
        self.samples = samples
    }

    public var audioDurationMs: Double {
        guard sampleRateHz > 0 else { return 0 }
        return Double(samples.count) * 1_000.0 / Double(sampleRateHz)
    }
}

public struct CohereBenchmarkClipResult: Codable, Equatable, Sendable {
    public let name: String
    public let fixtureSha256: String?
    public let sampleRateHz: Int
    public let sampleCount: Int
    public let audioDurationMs: Double
    public let warmupPasses: Int
    public let measuredPasses: Int
    public let passDurationsMs: [Double]
    public let medianMs: Double
    public let wordCount: Int
    public let outputSha256: String
    public let status: Int32
    public let stableAcrossPasses: Bool

    public init(
        name: String,
        fixtureSha256: String?,
        sampleRateHz: Int,
        sampleCount: Int,
        audioDurationMs: Double,
        warmupPasses: Int,
        measuredPasses: Int,
        passDurationsMs: [Double],
        medianMs: Double,
        wordCount: Int,
        outputSha256: String,
        status: Int32,
        stableAcrossPasses: Bool
    ) {
        self.name = name
        self.fixtureSha256 = fixtureSha256
        self.sampleRateHz = sampleRateHz
        self.sampleCount = sampleCount
        self.audioDurationMs = audioDurationMs
        self.warmupPasses = warmupPasses
        self.measuredPasses = measuredPasses
        self.passDurationsMs = passDurationsMs
        self.medianMs = medianMs
        self.wordCount = wordCount
        self.outputSha256 = outputSha256
        self.status = status
        self.stableAcrossPasses = stableAcrossPasses
    }
}

public struct CohereBenchmarkBackendResult: Codable, Equatable, Sendable {
    public let requestedBackend: CohereBenchmarkBackendRequest
    public let actualBackend: String
    public let backendMatchedRequest: Bool
    public let loadedSlice: String
    public let requestedThreads: Int
    public let actualThreads: Int
    public let loadMs: Double
    public let clips: [CohereBenchmarkClipResult]
    public let totalAudioDurationMs: Double
    public let sumClipMedianMs: Double
    public let throughputX: Double

    public init(
        requestedBackend: CohereBenchmarkBackendRequest,
        actualBackend: String,
        backendMatchedRequest: Bool,
        loadedSlice: String,
        requestedThreads: Int,
        actualThreads: Int,
        loadMs: Double,
        clips: [CohereBenchmarkClipResult],
        totalAudioDurationMs: Double,
        sumClipMedianMs: Double,
        throughputX: Double
    ) {
        self.requestedBackend = requestedBackend
        self.actualBackend = actualBackend
        self.backendMatchedRequest = backendMatchedRequest
        self.loadedSlice = loadedSlice
        self.requestedThreads = requestedThreads
        self.actualThreads = actualThreads
        self.loadMs = loadMs
        self.clips = clips
        self.totalAudioDurationMs = totalAudioDurationMs
        self.sumClipMedianMs = sumClipMedianMs
        self.throughputX = throughputX
    }
}

public struct CohereBenchmarkReport: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let protocolName: String
    public let recordedAtUtc: String
    public let hardware: CohereBenchmarkHardware
    public let runtime: CohereBenchmarkRuntimeInfo
    public let backends: [CohereBenchmarkBackendResult]

    public init(
        schemaVersion: Int = 1,
        protocolName: String = "zirmeto-cohere-device-benchmark-v1",
        recordedAtUtc: String,
        hardware: CohereBenchmarkHardware,
        runtime: CohereBenchmarkRuntimeInfo,
        backends: [CohereBenchmarkBackendResult]
    ) {
        self.schemaVersion = schemaVersion
        self.protocolName = protocolName
        self.recordedAtUtc = recordedAtUtc
        self.hardware = hardware
        self.runtime = runtime
        self.backends = backends
    }
}

public enum CohereBenchmarkError: Error, Equatable, Sendable {
    case emptyClips
    case invalidWarmupPasses(Int)
    case invalidMeasuredPasses(Int)
    case invalidThreadCount(Int)
    case invalidClip(String)
    case invalidWAV(String)
    case fixtureDigestMismatch(clip: String, expected: String, actual: String)
    case missingRuntimeMetadata(String)
    case runtimePinMismatch(String)
    case runtimeDigestMismatch(expected: String, actual: String)
    case unexpectedBackend(requested: CohereBenchmarkBackendRequest, actual: String)
    case unknownLoadedSlice
    case emptyTranscript(clip: String)
    case emptyWords(clip: String)
    case unstableOutput(clip: String, pass: Int)
    case nonPositiveDuration(String)
    case invalidMetrics
}

public enum CohereMachOSlice {
    /// Classify a 64-bit Mach-O header into its slice name (`arm64`, `arm64e`, `x86_64`, `x86_64h`).
    public static func sliceName(magic: UInt32, cpuType: cpu_type_t, cpuSubtype: cpu_subtype_t) -> String? {
        guard magic == MH_MAGIC_64 else { return nil }
        let subtype = cpuSubtype & 0x00FF_FFFF
        switch cpuType {
        case CPU_TYPE_X86_64:
            switch subtype {
            case CPU_SUBTYPE_X86_64_ALL: return "x86_64"
            case CPU_SUBTYPE_X86_64_H: return "x86_64h"
            default: return nil
            }
        case CPU_TYPE_ARM64:
            switch subtype {
            case CPU_SUBTYPE_ARM64_ALL: return "arm64"
            case CPU_SUBTYPE_ARM64E: return "arm64e"
            default: return nil
            }
        default:
            return nil
        }
    }

    /// Inspect the in-memory Mach-O header of the loaded `libtranscribe.dylib` image, matching
    /// the shared `tools/benchmark_mac.py` slice check for both Apple Silicon and Intel slices.
    public static func loadedSlice(forLibraryAt url: URL) -> String? {
        let resolved = url.resolvingSymlinksInPath().path
        let rawPath = url.path
        let count = _dyld_image_count()
        for index in 0..<count {
            guard let namePtr = _dyld_get_image_name(index) else { continue }
            let imagePath = String(cString: namePtr)
            if imagePath == resolved || imagePath == rawPath ||
                URL(fileURLWithPath: imagePath).resolvingSymlinksInPath().path == resolved {
                guard let header = _dyld_get_image_header(index) else { continue }
                return header.withMemoryRebound(to: mach_header_64.self, capacity: 1) { ptr in
                    sliceName(
                        magic: ptr.pointee.magic,
                        cpuType: ptr.pointee.cputype,
                        cpuSubtype: ptr.pointee.cpusubtype
                    )
                }
            }
        }
        guard let handle = dlopen(resolved, RTLD_NOLOAD | RTLD_LOCAL) else { return nil }
        defer { dlclose(handle) }
        guard let symbol = dlsym(handle, "transcribe_version") else { return nil }
        var info = Dl_info()
        guard dladdr(symbol, &info) != 0, let base = info.dli_fbase else { return nil }
        let header = base.assumingMemoryBound(to: mach_header_64.self)
        return sliceName(
            magic: header.pointee.magic,
            cpuType: header.pointee.cputype,
            cpuSubtype: header.pointee.cpusubtype
        )
    }
}

public enum CohereBenchmarkWAV {
    /// Pinned SHA-256 digests for the public `transcribe.cpp` `fcdf11ce` WAV fixtures.
    public static let pinnedPublicFixtures: [String: String] = [
        "fleurs-en.wav": "7835bd6ffb54ce38a2a9bcde3905ba424faed94d50a474f21a9cbe9209b869df",
        "jfk.wav": "59dfb9a4acb36fe2a2affc14bacbee2920ff435cb13cc314a08c13f66ba7860e",
    ]

    /// Load a mono 16 kHz 16-bit signed PCM WAV (up to 30 seconds), matching `tools/benchmark_mac.py`.
    /// When `expectedSHA256` is provided, the file digest is verified before WAV decoding.
    public static func loadClip(
        at url: URL,
        name: String? = nil,
        expectedSHA256: String? = nil
    ) throws -> CohereBenchmarkClipInput {
        let clipName = name ?? url.lastPathComponent
        let data = try Data(contentsOf: url)
        let sha256 = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        if let expected = expectedSHA256, sha256 != expected {
            throw CohereBenchmarkError.fixtureDigestMismatch(
                clip: clipName,
                expected: expected,
                actual: sha256
            )
        }
        let samples = try decodePCM16Mono16k(data)
        return CohereBenchmarkClipInput(
            name: clipName,
            fixtureSha256: sha256,
            sampleRateHz: 16_000,
            samples: samples
        )
    }

    public static func decodePCM16Mono16k(_ data: Data) throws -> [Float] {
        guard data.count >= 12 else { throw CohereBenchmarkError.invalidWAV("Truncated RIFF header") }
        guard data[0..<4] == Data("RIFF".utf8), data[8..<12] == Data("WAVE".utf8) else {
            throw CohereBenchmarkError.invalidWAV("Expected RIFF/WAVE")
        }
        func u16(_ offset: Int) -> UInt16 {
            data.withUnsafeBytes { UInt16(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt16.self)) }
        }
        func u32(_ offset: Int) -> UInt32 {
            data.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self)) }
        }

        var foundFmt = false
        var pcmDataRange: Range<Int>?
        var offset = 12
        while offset + 8 <= data.count {
            let chunkID = data[offset..<(offset + 4)]
            let chunkSize = Int(u32(offset + 4))
            let bodyStart = offset + 8
            let bodyEnd = bodyStart + chunkSize
            guard bodyEnd <= data.count else {
                throw CohereBenchmarkError.invalidWAV("Truncated WAV chunk")
            }
            if chunkID == Data("fmt ".utf8) {
                guard chunkSize >= 16 else {
                    throw CohereBenchmarkError.invalidWAV("Short fmt chunk")
                }
                let audioFormat = u16(bodyStart)
                let channels = u16(bodyStart + 2)
                let sampleRate = u32(bodyStart + 4)
                let bitsPerSample = u16(bodyStart + 14)
                guard audioFormat == 1, channels == 1, sampleRate == 16_000, bitsPerSample == 16 else {
                    throw CohereBenchmarkError.invalidWAV("Expected mono 16 kHz 16-bit PCM WAV")
                }
                foundFmt = true
            } else if chunkID == Data("data".utf8) {
                pcmDataRange = bodyStart..<bodyEnd
            }
            offset = bodyEnd + (chunkSize & 1)
        }

        guard foundFmt, let range = pcmDataRange else {
            throw CohereBenchmarkError.invalidWAV("Missing fmt or data chunk")
        }
        guard range.count > 0, range.count.isMultiple(of: 2) else {
            throw CohereBenchmarkError.invalidWAV("Invalid PCM byte length")
        }
        let sampleCount = range.count / 2
        guard sampleCount <= 480_000 else {
            throw CohereBenchmarkError.invalidWAV("Clip exceeds 30 second bridge limit")
        }

        var samples = [Float]()
        samples.reserveCapacity(sampleCount)
        data.withUnsafeBytes { raw in
            for i in 0..<sampleCount {
                let sample = Int16(littleEndian: raw.loadUnaligned(fromByteOffset: range.lowerBound + i * 2, as: Int16.self))
                samples.append(Float(sample) / 32768.0)
            }
        }
        return samples
    }
}

public enum CohereDeviceBenchmark {
    public static let minimumMeasuredPasses = 3

    public struct VerifiedRuntimePins: Equatable, Sendable {
        public let engineVersion: String
        public let engineRevision: String
        public let patches: [CohereBenchmarkPatch]

        public init(engineVersion: String, engineRevision: String, patches: [CohereBenchmarkPatch]) {
            self.engineVersion = engineVersion
            self.engineRevision = engineRevision
            self.patches = patches
        }
    }

    public struct LoadedSession: Sendable {
        public let backend: any CohereRuntimeBackend
        public let actualThreads: Int
        private let sliceResolver: @Sendable () throws -> String

        public init(backend: any CohereRuntimeBackend, actualThreads: Int, loadedSlice: String) {
            self.backend = backend
            self.actualThreads = actualThreads
            self.sliceResolver = { loadedSlice }
        }

        public init(
            backend: any CohereRuntimeBackend,
            actualThreads: Int,
            resolveLoadedSlice: @escaping @Sendable () throws -> String
        ) {
            self.backend = backend
            self.actualThreads = actualThreads
            self.sliceResolver = resolveLoadedSlice
        }

        public func resolveLoadedSlice() throws -> String {
            try sliceResolver()
        }
    }

    /// Verify that a runtime directory's `pins.json` and `unsigned-sha256.json` match the
    /// expected checkout pins and the loaded `libtranscribe.dylib` digest.
    public static func verifyRuntime(
        at runtimeDirectory: URL,
        librarySHA256: String,
        expectedPinsData: Data
    ) throws -> VerifiedRuntimePins {
        let expectedJSON: Any
        do {
            expectedJSON = try JSONSerialization.jsonObject(with: expectedPinsData)
        } catch {
            throw CohereBenchmarkError.missingRuntimeMetadata("Invalid expected Cohere/pins.json")
        }
        guard let expectedDict = expectedJSON as? [String: Any] else {
            throw CohereBenchmarkError.missingRuntimeMetadata("Expected Cohere/pins.json must be a JSON object")
        }

        let runtimePinsURL = runtimeDirectory.appendingPathComponent("pins.json")
        guard FileManager.default.fileExists(atPath: runtimePinsURL.path) else {
            throw CohereBenchmarkError.missingRuntimeMetadata("Missing pins.json in \(runtimeDirectory.path)")
        }
        let runtimePinsData: Data
        let runtimePinsJSON: Any
        do {
            runtimePinsData = try Data(contentsOf: runtimePinsURL)
            runtimePinsJSON = try JSONSerialization.jsonObject(with: runtimePinsData)
        } catch {
            throw CohereBenchmarkError.missingRuntimeMetadata("Unreadable pins.json in \(runtimeDirectory.path)")
        }
        guard let runtimePinsDict = runtimePinsJSON as? [String: Any] else {
            throw CohereBenchmarkError.missingRuntimeMetadata("Runtime pins.json must be a JSON object")
        }
        guard NSDictionary(dictionary: runtimePinsDict).isEqual(to: expectedDict) else {
            throw CohereBenchmarkError.runtimePinMismatch(
                "Runtime pins.json in \(runtimeDirectory.path) does not match checkout Cohere/pins.json"
            )
        }

        let hashesURL = runtimeDirectory.appendingPathComponent("unsigned-sha256.json")
        guard FileManager.default.fileExists(atPath: hashesURL.path) else {
            throw CohereBenchmarkError.missingRuntimeMetadata(
                "Missing unsigned-sha256.json in \(runtimeDirectory.path)"
            )
        }
        let hashesJSON: Any
        do {
            let hashesData = try Data(contentsOf: hashesURL)
            hashesJSON = try JSONSerialization.jsonObject(with: hashesData)
        } catch {
            throw CohereBenchmarkError.missingRuntimeMetadata(
                "Unreadable unsigned-sha256.json in \(runtimeDirectory.path)"
            )
        }
        guard let hashesDict = hashesJSON as? [String: String],
              let expectedLibrarySHA = hashesDict["libtranscribe.dylib"],
              !expectedLibrarySHA.isEmpty else {
            throw CohereBenchmarkError.missingRuntimeMetadata(
                "Missing libtranscribe.dylib entry in unsigned-sha256.json"
            )
        }
        guard expectedLibrarySHA == librarySHA256 else {
            throw CohereBenchmarkError.runtimeDigestMismatch(
                expected: expectedLibrarySHA,
                actual: librarySHA256
            )
        }

        guard let engineVersion = expectedDict["version"] as? String,
              let source = expectedDict["source"] as? [String: Any],
              let engineRevision = source["commit"] as? String,
              let rawPatches = expectedDict["patches"] as? [[String: Any]] else {
            throw CohereBenchmarkError.missingRuntimeMetadata("Incomplete Cohere/pins.json metadata")
        }
        let patches: [CohereBenchmarkPatch] = try rawPatches.map { entry in
            guard let name = entry["name"] as? String,
                  let sha256 = entry["sha256"] as? String else {
                throw CohereBenchmarkError.missingRuntimeMetadata("Invalid patch entry in Cohere/pins.json")
            }
            return CohereBenchmarkPatch(name: name, sha256: sha256)
        }
        return VerifiedRuntimePins(
            engineVersion: engineVersion,
            engineRevision: engineRevision,
            patches: patches
        )
    }

    /// Open the production `NativeCohereBackend` through the unmodified app bridge and defer
    /// loaded Mach-O slice inspection until outside the timed load interval.
    public static func openNative(
        assets: CohereAssets,
        threads: Int,
        useMetal: Bool
    ) throws -> LoadedSession {
        let actualThreads = max(1, min(4, threads))
        let native = try NativeCohereBackend(assets: assets, threads: actualThreads, useMetal: useMetal)
        let libraryURL = assets.library
        return LoadedSession(backend: native, actualThreads: actualThreads) {
            guard let slice = CohereMachOSlice.loadedSlice(forLibraryAt: libraryURL) else {
                throw CohereBenchmarkError.unknownLoadedSlice
            }
            return slice
        }
    }

    public static func median(_ values: [Double]) throws -> Double {
        guard !values.isEmpty, values.allSatisfy({ $0.isFinite && $0 > 0 }) else {
            throw CohereBenchmarkError.invalidMetrics
        }
        let sorted = values.sorted()
        let mid = sorted.count / 2
        if sorted.count.isMultiple(of: 2) {
            return (sorted[mid - 1] + sorted[mid]) / 2.0
        }
        return sorted[mid]
    }

    public static func throughput(totalAudioDurationMs: Double, sumClipMedianMs: Double) throws -> Double {
        guard totalAudioDurationMs.isFinite, totalAudioDurationMs > 0,
              sumClipMedianMs.isFinite, sumClipMedianMs > 0 else {
            throw CohereBenchmarkError.invalidMetrics
        }
        return totalAudioDurationMs / sumClipMedianMs
    }

    /// Privacy-preserving digest of complete decode output (status, trimmed text, and every timed word).
    /// Transcript text is never logged or persisted in benchmark reports.
    public static func outputDigest(_ output: CohereRawOutput) -> String {
        var hasher = SHA256()
        func feed(_ string: String) {
            let bytes = Array(string.utf8)
            var count = UInt64(bytes.count).littleEndian
            withUnsafeBytes(of: &count) { hasher.update(data: $0) }
            hasher.update(data: bytes)
        }
        func feedInt64(_ value: Int64) {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { hasher.update(data: $0) }
        }
        feedInt64(Int64(output.status))
        feed(output.text.trimmingCharacters(in: .whitespacesAndNewlines))
        feedInt64(Int64(output.words.count))
        for word in output.words {
            feed(word.text)
            feedInt64(word.t0Ms)
            feedInt64(word.t1Ms)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Run warm device timing for one backend: separate load measurement, warm-up + measured passes
    /// per clip, decode timed through word retrieval, output stability verified without logging text.
    public static func measureBackend(
        requestedBackend: CohereBenchmarkBackendRequest,
        requestedThreads: Int = 4,
        clips: [CohereBenchmarkClipInput],
        warmupPasses: Int = 1,
        measuredPasses: Int = 3,
        requireRequestedBackend: Bool = false,
        clock: () -> UInt64 = { DispatchTime.now().uptimeNanoseconds },
        load: (_ useMetal: Bool, _ threads: Int) throws -> LoadedSession
    ) throws -> CohereBenchmarkBackendResult {
        guard !clips.isEmpty else { throw CohereBenchmarkError.emptyClips }
        guard warmupPasses >= 1 else { throw CohereBenchmarkError.invalidWarmupPasses(warmupPasses) }
        guard measuredPasses >= minimumMeasuredPasses else {
            throw CohereBenchmarkError.invalidMeasuredPasses(measuredPasses)
        }
        guard requestedThreads >= 1 else {
            throw CohereBenchmarkError.invalidThreadCount(requestedThreads)
        }
        for clip in clips {
            guard !clip.name.isEmpty, clip.sampleRateHz > 0, !clip.samples.isEmpty,
                  clip.samples.count <= 480_000, clip.samples.allSatisfy(\.isFinite) else {
                throw CohereBenchmarkError.invalidClip(clip.name)
            }
        }

        let loadStart = clock()
        let session = try load(requestedBackend.useMetal, requestedThreads)
        let loadEnd = clock()
        guard loadEnd >= loadStart else { throw CohereBenchmarkError.nonPositiveDuration("load") }
        let loadMs = Double(loadEnd &- loadStart) / 1_000_000.0
        guard session.actualThreads >= 1 else {
            throw CohereBenchmarkError.invalidThreadCount(session.actualThreads)
        }
        let loadedSlice = try session.resolveLoadedSlice()
        guard !loadedSlice.isEmpty else {
            throw CohereBenchmarkError.unknownLoadedSlice
        }

        let actualBackend = session.backend.selectedBackend.lowercased()
        let backendMatched = requestedBackend.matches(actualBackend: actualBackend)
        if requestedBackend == .cpu && !backendMatched {
            throw CohereBenchmarkError.unexpectedBackend(requested: requestedBackend, actual: actualBackend)
        }
        if requireRequestedBackend && !backendMatched {
            throw CohereBenchmarkError.unexpectedBackend(requested: requestedBackend, actual: actualBackend)
        }

        var clipResults: [CohereBenchmarkClipResult] = []
        clipResults.reserveCapacity(clips.count)

        for clip in clips {
            var reference: CohereRawOutput?
            for _ in 0..<warmupPasses {
                let output = try session.backend.decode(samples: clip.samples, language: nil)
                guard !output.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw CohereBenchmarkError.emptyTranscript(clip: clip.name)
                }
                let words = try CohereWords.decode(output.words)
                guard !words.isEmpty else {
                    throw CohereBenchmarkError.emptyWords(clip: clip.name)
                }
                if let expected = reference {
                    guard output == expected else {
                        throw CohereBenchmarkError.unstableOutput(clip: clip.name, pass: 0)
                    }
                } else {
                    reference = output
                }
            }
            guard let expected = reference else {
                throw CohereBenchmarkError.emptyTranscript(clip: clip.name)
            }
            let digest = outputDigest(expected)

            var passDurationsMs: [Double] = []
            passDurationsMs.reserveCapacity(measuredPasses)
            for pass in 1...measuredPasses {
                let start = clock()
                let output = try session.backend.decode(samples: clip.samples, language: nil)
                _ = try CohereWords.decode(output.words)
                let end = clock()
                guard end > start else {
                    throw CohereBenchmarkError.nonPositiveDuration(clip.name)
                }
                guard output == expected else {
                    throw CohereBenchmarkError.unstableOutput(clip: clip.name, pass: pass)
                }
                passDurationsMs.append(Double(end &- start) / 1_000_000.0)
            }

            let medianMs = try median(passDurationsMs)
            clipResults.append(CohereBenchmarkClipResult(
                name: clip.name,
                fixtureSha256: clip.fixtureSha256,
                sampleRateHz: clip.sampleRateHz,
                sampleCount: clip.samples.count,
                audioDurationMs: clip.audioDurationMs,
                warmupPasses: warmupPasses,
                measuredPasses: measuredPasses,
                passDurationsMs: passDurationsMs,
                medianMs: medianMs,
                wordCount: expected.words.count,
                outputSha256: digest,
                status: expected.status,
                stableAcrossPasses: true
            ))
        }

        let totalAudioDurationMs = clipResults.reduce(0.0) { $0 + $1.audioDurationMs }
        let sumClipMedianMs = clipResults.reduce(0.0) { $0 + $1.medianMs }
        let throughputX = try throughput(totalAudioDurationMs: totalAudioDurationMs, sumClipMedianMs: sumClipMedianMs)

        return CohereBenchmarkBackendResult(
            requestedBackend: requestedBackend,
            actualBackend: actualBackend,
            backendMatchedRequest: backendMatched,
            loadedSlice: loadedSlice,
            requestedThreads: requestedThreads,
            actualThreads: session.actualThreads,
            loadMs: loadMs,
            clips: clipResults,
            totalAudioDurationMs: totalAudioDurationMs,
            sumClipMedianMs: sumClipMedianMs,
            throughputX: throughputX
        )
    }

    public static func encodeReport(_ report: CohereBenchmarkReport) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(report)
    }
}
