// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import CryptoKit
import ZirmetoWhistle
import ZirmetoModels
import ZirmetoTranscription
import MachO
import Darwin

public enum CohereFailure: Error, Equatable, Sendable {
    case privacy, runtime(String), invalidModel, invalidRuntime, invalidAudio, invalidWords
}

public enum CoherePin {
    public static let id = ModelPin.cohereNano.id
    public static let sourceSHA256 = ModelPin.cohereNano.sourceSHA256
    public static let transcriptModel = id + "@" + sourceSHA256
    public static let modelFilename = "cohere-transcribe-2.0-nano-Q4_K_M.gguf"
    public static let modelBytes: UInt64 = 334_728_224
    public static let files: [String: (bytes: UInt64, sha256: String)] = [
        modelFilename: (modelBytes, sourceSHA256)
    ]
    public static let supportedLanguages: Set<String> = [
        "ar", "de", "el", "en", "es", "fr", "it", "ja", "ko", "nl", "pl", "pt", "vi", "zh"
    ]

    /// Cap CPU threads to min(4, physical_cores) to avoid ggml spin-wait barrier oversubscription.
    public static func recommendedThreads(physicalCores: Int) -> Int {
        max(1, min(4, physicalCores))
    }

    public static func physicalCoreCount() -> Int {
        var count: Int32 = 0
        var size = MemoryLayout<Int32>.size
        if sysctlbyname("hw.physicalcpu", &count, &size, nil, 0) == 0, count > 0 {
            return Int(count)
        }
        return max(1, ProcessInfo.processInfo.activeProcessorCount)
    }

    /// Current CPU architecture string included in the Cohere segment recognition cache identity.
    public static var currentArchitecture: String {
        #if arch(arm64)
        return "arm64"
        #elseif arch(x86_64)
        return "x86_64"
        #else
        return "unknown"
        #endif
    }

    /// Cache identity for `cassini.recognition-cache.v2`: binds checkpoint, runtime identity
    /// (`<version>@<libtranscribe-sha256>`), architecture, and actual selected backend (`metal` / `cpu`)
    /// so resuming across runtime replacements, architectures, or CPU/Metal backends never reuses
    /// incompatible word timings or text.
    public static func cacheModelIdentity(
        transcriptModel: String = CoherePin.transcriptModel,
        runtimeIdentity: String,
        architecture: String = CoherePin.currentArchitecture,
        backend: String
    ) -> String {
        func clean(_ value: String, lowercase: Bool) -> String {
            let filtered = value
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .filter { $0 != "\n" && $0 != "\r" && $0 != "\0" && $0 != ";" }
            let normalized = lowercase ? filtered.lowercased() : filtered
            return normalized.isEmpty ? "unknown" : normalized
        }
        let modelPart = clean(transcriptModel, lowercase: false)
        let runtimePart = clean(runtimeIdentity, lowercase: false)
        let archPart = clean(architecture, lowercase: true)
        let backendPart = clean(backend, lowercase: true)
        // Earlier sessions cached partial output and skipped unreadable word rows.
        return "\(modelPart);runtime=\(runtimePart);arch=\(archPart);backend=\(backendPart);words=2"
    }

    /// Normalize a BCP-47 tag (e.g. "en-US", "pt-BR") to one of Cohere Nano's 14 ISO codes, or nil.
    public static func resolvedLanguage(_ language: String?) -> String? {
        guard let raw = language?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        let base = raw.lowercased().split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map(String.init) ?? ""
        return supportedLanguages.contains(base) ? base : nil
    }
}

/// Validated before dlopen or GGUF loading.
public struct CohereAssets {
    public let library: URL
    public let librarySHA256: String
    public let modelFile: URL
    public let signedBundle: SignedSpeechBundle?

    private init(library: URL, librarySHA256: String, modelFile: URL, signedBundle: SignedSpeechBundle? = nil) {
        self.library = library
        self.librarySHA256 = librarySHA256
        self.modelFile = modelFile
        self.signedBundle = signedBundle
    }

    public static func forWorker(arguments: [String]) throws -> Self {
        var count: UInt32 = 0
        _ = _NSGetExecutablePath(nil, &count)
        var buffer = [CChar](repeating: 0, count: Int(count))
        guard _NSGetExecutablePath(&buffer, &count) == 0 else { throw CohereFailure.invalidRuntime }
        let executable = URL(fileURLWithPath: String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)).resolvingSymlinksInPath()
        let contents = executable.deletingLastPathComponent().deletingLastPathComponent()
        if executable.deletingLastPathComponent().lastPathComponent == "MacOS",
           contents.lastPathComponent == "Contents",
           contents.deletingLastPathComponent().pathExtension == "app" {
            guard arguments.count == 2, arguments[0] == "--model" else { throw CohereFailure.invalidRuntime }
            return try bundled(app: contents.deletingLastPathComponent(), executable: executable, model: URL(fileURLWithPath: arguments[1]))
        }
        guard arguments.count == 4, arguments[0] == "--runtime", arguments[2] == "--model" else { throw CohereFailure.invalidRuntime }
        return try standalone(runtime: URL(fileURLWithPath: arguments[1]), model: URL(fileURLWithPath: arguments[3]))
    }

    public static func standalone(runtime: URL, model: URL) throws -> Self {
        let root = runtime.resolvingSymlinksInPath()
        let library = try contained("libtranscribe.dylib", in: root)
        guard FileManager.default.isReadableFile(atPath: library.path) else { throw CohereFailure.invalidRuntime }
        return try validated(library: library, librarySHA256: digestLibrary(library), model: model)
    }

    private static func bundled(app: URL, executable: URL, model: URL) throws -> Self {
        let seal = try SignedSpeechBundle.currentWorker()
        guard seal.app.path == app.path, seal.executable.path == executable.path else { throw CohereFailure.invalidRuntime }
        let framework = try seal.checkedFramework("libtranscribe.dylib", manifest: "Cohere")
        try Task.checkCancellation()
        return try validated(library: framework.url, librarySHA256: framework.sha256, model: model, signedBundle: seal)
    }

    private static func validated(library: URL, librarySHA256: String, model: URL, signedBundle: SignedSpeechBundle? = nil) throws -> Self {
        let root = model.resolvingSymlinksInPath()
        let file: URL
        do {
            file = try contained(CoherePin.modelFilename, in: root)
            let appData = ModelStorage.appData
            let leased = signedBundle != nil &&
                SpeechScratch.isJobLease(model, in: appData.appendingPathComponent("speech-jobs")) &&
                ModelStorage.isInstalledLink(file, to: .cohereNano, in: appData)
            try verifyModel(file, leased: leased)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw CohereFailure.invalidModel
        }
        return .init(library: library, librarySHA256: librarySHA256, modelFile: file, signedBundle: signedBundle)
    }

    private static func contained(_ name: String, in root: URL) throws -> URL {
        let url = root.appendingPathComponent(name).standardizedFileURL
        guard url.path.hasPrefix(root.path + "/"), url.resolvingSymlinksInPath().path == url.path else {
            throw CohereFailure.invalidRuntime
        }
        return url
    }

    private static func opened(_ url: URL, maximum: UInt64, exact: UInt64? = nil) throws -> FileHandle {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw CohereFailure.invalidModel }
        var info = stat()
        guard fstat(fd, &info) == 0,
              info.st_mode & S_IFMT == S_IFREG,
              info.st_size >= 0,
              UInt64(info.st_size) <= maximum,
              exact.map({ UInt64(info.st_size) == $0 }) ?? true else {
            close(fd)
            throw CohereFailure.invalidModel
        }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    private static func digestLibrary(_ url: URL, maximum: UInt64 = 128 * 1024 * 1024) throws -> String {
        let file: FileHandle
        do {
            file = try opened(url, maximum: maximum)
        } catch {
            throw CohereFailure.invalidRuntime
        }
        defer { try? file.close() }
        var hash = SHA256()
        var total: UInt64 = 0
        while let bytes = try file.read(upToCount: 1 << 20), !bytes.isEmpty {
            try Task.checkCancellation()
            total += UInt64(bytes.count)
            guard total <= maximum else { throw CohereFailure.invalidRuntime }
            hash.update(data: bytes)
        }
        guard total > 0 else { throw CohereFailure.invalidRuntime }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func verifyModel(_ url: URL, leased: Bool) throws {
        try Task.checkCancellation()
        let size = CoherePin.modelBytes
        let file = try opened(url, maximum: size, exact: size)
        defer { try? file.close() }
        if !leased, try ModelDigest.sha256(file, size: size) != CoherePin.sourceSHA256 {
            throw CohereFailure.invalidModel
        }
    }
}
