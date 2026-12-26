// SPDX-License-Identifier: GPL-3.0-or-later
import CryptoKit
import Darwin
import Foundation
import ZirmetoModels

// MARK: - GGUF Model Store & SHA-256 Verification

public struct LocalLLMInstalledModel: Codable, Equatable, Sendable {
    public let tierID: String
    public let modelID: String
    public let filename: String
    public let bytes: UInt64
    public let sha256: String
    public let installedAtUtc: String
    public let verifiedPin: Bool?

    public init(
        tierID: String,
        modelID: String,
        filename: String,
        bytes: UInt64,
        sha256: String,
        installedAtUtc: String,
        verifiedPin: Bool? = nil
    ) {
        self.tierID = tierID
        self.modelID = modelID
        self.filename = filename
        self.bytes = bytes
        self.sha256 = sha256
        self.installedAtUtc = installedAtUtc
        self.verifiedPin = verifiedPin
    }

    /// Whether this model was installed against a verified SHA-256 pin (not an unverified local file).
    public var isVerifiedPin: Bool { verifiedPin == true }

    /// D123 canonical model identifier: `<dist id>@<source_sha256>`.
    public var canonicalModelId: String { "\(modelID)@\(sha256)" }
}

public struct LocalLLMDownloadSpec: Codable, Equatable, Sendable {
    public let tierID: String
    public let modelID: String
    public let filename: String
    public let url: URL
    public let expectedBytes: UInt64
    public let expectedSHA256: String

    public init(
        tierID: String,
        modelID: String,
        filename: String,
        url: URL,
        expectedBytes: UInt64,
        expectedSHA256: String
    ) {
        self.tierID = tierID
        self.modelID = modelID
        self.filename = filename
        self.url = url
        self.expectedBytes = expectedBytes
        self.expectedSHA256 = expectedSHA256.lowercased()
    }
}

public enum LocalLLMModelStoreError: Error, Equatable, Sendable {
    case invalidIdentifier(String)
    case unsafeOrigin(String)
    case directoryCreationFailed(String)
    case diskSpace(required: UInt64, available: UInt64)
    case httpError(statusCode: Int)
    case truncatedDownload(expected: UInt64, actual: UInt64)
    case checksumMismatch(expected: String, actual: String)
    case unverifiedModelIdentity(String)
    case fileNotFound(String)
    case installationFailed(String)
}

public protocol LocalLLMDownloadTransport: Sendable {
    func download(
        from url: URL,
        expectedBytes: UInt64,
        to destination: URL,
        progress: @escaping @Sendable (UInt64, UInt64) -> Void
    ) async throws -> UInt64
}

public final class URLSessionGGUFDownloadTransport: LocalLLMDownloadTransport, @unchecked Sendable {
    private let session: URLSession

    public init() {
        let config = URLSessionConfiguration.ephemeral
        config.waitsForConnectivity = false
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 3600
        self.session = URLSession(configuration: config)
    }

    deinit {
        session.invalidateAndCancel()
    }

    public func download(
        from url: URL,
        expectedBytes: UInt64,
        to destination: URL,
        progress: @escaping @Sendable (UInt64, UInt64) -> Void
    ) async throws -> UInt64 {
        try Task.checkCancellation()
        var request = URLRequest(url: url)
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw LocalLLMModelStoreError.httpError(statusCode: 0)
        }
        guard (200..<300).contains(http.statusCode) else {
            throw LocalLLMModelStoreError.httpError(statusCode: http.statusCode)
        }
        if let contentLength = http.value(forHTTPHeaderField: "Content-Length").flatMap(UInt64.init),
           expectedBytes > 0,
           contentLength != expectedBytes {
            throw LocalLLMModelStoreError.truncatedDownload(expected: expectedBytes, actual: contentLength)
        }

        let fd = open(destination.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            throw LocalLLMModelStoreError.installationFailed("cannot create staging file")
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }

        var received: UInt64 = 0
        var buffer = Data()
        buffer.reserveCapacity(256 * 1024)
        var lastReportedBucket = -1

        for try await byte in bytes {
            try Task.checkCancellation()
            buffer.append(byte)
            received += 1
            if expectedBytes > 0 && received > expectedBytes {
                throw LocalLLMModelStoreError.truncatedDownload(expected: expectedBytes, actual: received)
            }
            if buffer.count >= 256 * 1024 {
                try handle.write(contentsOf: buffer)
                buffer.removeAll(keepingCapacity: true)
                let bucket = expectedBytes > 0 ? Int((Double(received) / Double(expectedBytes)) * 100) : 0
                if bucket != lastReportedBucket {
                    lastReportedBucket = bucket
                    progress(received, expectedBytes)
                }
            }
            // BUG-CLASSES #14: complete as soon as the expected byte count arrives without waiting for stalled EOF.
            if expectedBytes > 0 && received == expectedBytes {
                break
            }
        }
        if !buffer.isEmpty {
            try handle.write(contentsOf: buffer)
            buffer.removeAll()
        }
        try handle.synchronize()
        progress(received, expectedBytes)

        if expectedBytes > 0 && received != expectedBytes {
            throw LocalLLMModelStoreError.truncatedDownload(expected: expectedBytes, actual: received)
        }
        return received
    }
}

/// Manages local GGUF tier weights under `<appData>/llm-models/<tierID>/` with
/// SHA-256 verification, disk-space checks, and atomic staging/swap installation.
public actor LocalLLMModelStore {
    public let rootDirectory: URL
    private let allowLoopbackOrigin: Bool
    private let diskReserveBytes: UInt64
    private let afterAtomicSwapBeforeCleanup: (@Sendable (URL) throws -> Void)?

    public init(
        appData: URL,
        allowLoopbackOrigin: Bool = false,
        diskReserveBytes: UInt64 = 64 * 1024 * 1024,
        afterAtomicSwapBeforeCleanup: (@Sendable (URL) throws -> Void)? = nil
    ) {
        self.rootDirectory = appData.appendingPathComponent("llm-models", isDirectory: true)
        self.allowLoopbackOrigin = allowLoopbackOrigin
        self.diskReserveBytes = diskReserveBytes
        self.afterAtomicSwapBeforeCleanup = afterAtomicSwapBeforeCleanup
    }

    public static func isValidIdentifier(_ value: String) -> Bool {
        !value.isEmpty
            && value.utf8.count <= 128
            && !value.hasPrefix(".")
            && !value.contains("..")
            && !value.contains("/")
            && !value.contains("\\")
            && value.utf8.allSatisfy { b in
                (48...57).contains(b) || (65...90).contains(b) || (97...122).contains(b) || b == 45 || b == 95 || b == 46
            }
    }

    public static func isValidSHA256(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    public func tierDirectory(for tierID: String) throws -> URL {
        guard Self.isValidIdentifier(tierID) else {
            throw LocalLLMModelStoreError.invalidIdentifier(tierID)
        }
        return rootDirectory.appendingPathComponent(tierID, isDirectory: true)
    }

    public func installedModel(for tierID: String) -> LocalLLMInstalledModel? {
        guard let dir = try? tierDirectory(for: tierID) else { return nil }
        let receiptURL = dir.appendingPathComponent("receipt.json")
        guard let data = try? Data(contentsOf: receiptURL),
              let receipt = try? JSONDecoder().decode(LocalLLMInstalledModel.self, from: data),
              receipt.tierID == tierID,
              Self.isValidIdentifier(receipt.filename),
              Self.isValidSHA256(receipt.sha256) else {
            return nil
        }
        let weightsURL = dir.appendingPathComponent(receipt.filename)
        guard let values = try? weightsURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              values.isRegularFile == true,
              values.isSymbolicLink != true,
              UInt64(values.fileSize ?? 0) == receipt.bytes else {
            return nil
        }
        return receipt
    }

    public func installedModelURL(for tierID: String) -> URL? {
        guard let receipt = installedModel(for: tierID),
              let dir = try? tierDirectory(for: tierID) else {
            return nil
        }
        return dir.appendingPathComponent(receipt.filename)
    }

    public func allInstalledModels(tierIDs: [String] = ["low-ram", "balanced", "quality"]) -> [LocalLLMInstalledModel] {
        tierIDs.compactMap { installedModel(for: $0) }
    }

    /// Verify that the installed model for `tierID` has a verified SHA-256 pin, is an
    /// eligible summary model in `catalog` (excluding title-only Qwen), satisfies `allowedPins`
    /// when provided, and matches its SHA-256 on disk.
    public func verifiedSummaryModel(
        for tierID: String,
        catalog: LocalLLMTierCatalog,
        allowedPins: [ModelPin]? = nil,
        verifyHashOnDisk: Bool = true
    ) -> (model: LocalLLMInstalledModel, url: URL)? {
        guard let receipt = installedModel(for: tierID),
              let url = installedModelURL(for: tierID),
              receipt.isVerifiedPin,
              catalog.isEligibleSummaryModel(id: receipt.modelID, forTier: tierID) else {
            return nil
        }
        if let allowedPins {
            guard allowedPins.contains(ModelPin(id: receipt.modelID, sourceSHA256: receipt.sha256)) else {
                return nil
            }
        }
        if verifyHashOnDisk {
            guard let actualHash = try? Self.sha256Hex(ofFileAt: url), actualHash == receipt.sha256 else {
                return nil
            }
        }
        return (receipt, url)
    }

    /// Atomically install and SHA-256 verify a local GGUF file into `<appData>/llm-models/<tierID>/`.
    public func installFromLocalFile(
        _ sourceURL: URL,
        tierID: String,
        modelID: String,
        expectedSHA256: String? = nil,
        progress: @escaping @Sendable (Double) -> Void = { _ in }
    ) async throws -> LocalLLMInstalledModel {
        guard Self.isValidIdentifier(tierID) else { throw LocalLLMModelStoreError.invalidIdentifier(tierID) }
        guard Self.isValidIdentifier(modelID) else { throw LocalLLMModelStoreError.invalidIdentifier(modelID) }
        let filename = "\(modelID).gguf"
        guard Self.isValidIdentifier(filename) else { throw LocalLLMModelStoreError.invalidIdentifier(filename) }

        let fm = FileManager.default
        guard fm.fileExists(atPath: sourceURL.path) else {
            throw LocalLLMModelStoreError.fileNotFound(sourceURL.path)
        }
        let attrs = try fm.attributesOfItem(atPath: sourceURL.path)
        let fileSize = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        guard fileSize > 0 else {
            throw LocalLLMModelStoreError.truncatedDownload(expected: 1, actual: 0)
        }

        try ensureRootDirectory()
        cleanupOrphanedStagingDirectories()
        try checkDiskSpace(required: fileSize + diskReserveBytes)

        let staging = rootDirectory.appendingPathComponent(".install-\(UUID().uuidString)", isDirectory: true)
        try createDirectoryChecked(staging)
        defer { try? fm.removeItem(at: staging) }

        let stagedWeights = staging.appendingPathComponent(filename)
        let digest = try copyAndHashFile(from: sourceURL, to: stagedWeights, totalBytes: fileSize, progress: progress)
        if let expected = expectedSHA256?.lowercased() {
            guard Self.isValidSHA256(expected) else { throw LocalLLMModelStoreError.invalidIdentifier(expected) }
            guard digest == expected else {
                throw LocalLLMModelStoreError.checksumMismatch(expected: expected, actual: digest)
            }
        }

        return try commitStaging(
            staging: staging,
            tierID: tierID,
            modelID: modelID,
            filename: filename,
            bytes: fileSize,
            sha256: digest,
            verifiedPin: expectedSHA256 != nil
        )
    }

    /// Download a GGUF model from `https://dist.gocassini.com` (or loopback in tests),
    /// verify exact byte length and SHA-256, and commit atomically.
    public func download(
        _ spec: LocalLLMDownloadSpec,
        transport: any LocalLLMDownloadTransport = URLSessionGGUFDownloadTransport(),
        progress: @escaping @Sendable (Double) -> Void = { _ in }
    ) async throws -> LocalLLMInstalledModel {
        guard Self.isValidIdentifier(spec.tierID) else { throw LocalLLMModelStoreError.invalidIdentifier(spec.tierID) }
        guard Self.isValidIdentifier(spec.modelID) else { throw LocalLLMModelStoreError.invalidIdentifier(spec.modelID) }
        guard Self.isValidIdentifier(spec.filename) else { throw LocalLLMModelStoreError.invalidIdentifier(spec.filename) }
        guard Self.isValidSHA256(spec.expectedSHA256) else { throw LocalLLMModelStoreError.invalidIdentifier(spec.expectedSHA256) }
        guard isPermittedOrigin(spec.url) else {
            throw LocalLLMModelStoreError.unsafeOrigin(spec.url.absoluteString)
        }

        try ensureRootDirectory()
        cleanupOrphanedStagingDirectories()
        try checkDiskSpace(required: spec.expectedBytes + diskReserveBytes)

        let fm = FileManager.default
        let staging = rootDirectory.appendingPathComponent(".install-\(UUID().uuidString)", isDirectory: true)
        try createDirectoryChecked(staging)
        defer { try? fm.removeItem(at: staging) }

        let stagedWeights = staging.appendingPathComponent(spec.filename)
        let received = try await transport.download(
            from: spec.url,
            expectedBytes: spec.expectedBytes,
            to: stagedWeights
        ) { done, total in
            if total > 0 {
                progress(min(1.0, max(0.0, Double(done) / Double(total))))
            }
        }
        try Task.checkCancellation()

        guard received == spec.expectedBytes else {
            throw LocalLLMModelStoreError.truncatedDownload(expected: spec.expectedBytes, actual: received)
        }
        let actualSHA = try Self.sha256Hex(ofFileAt: stagedWeights)
        guard actualSHA == spec.expectedSHA256 else {
            throw LocalLLMModelStoreError.checksumMismatch(expected: spec.expectedSHA256, actual: actualSHA)
        }

        return try commitStaging(
            staging: staging,
            tierID: spec.tierID,
            modelID: spec.modelID,
            filename: spec.filename,
            bytes: received,
            sha256: actualSHA,
            verifiedPin: true
        )
    }

    public func remove(tierID: String) throws {
        let dir = try tierDirectory(for: tierID)
        let fm = FileManager.default
        guard fm.fileExists(atPath: dir.path) else { return }
        let retired = rootDirectory.appendingPathComponent(".remove-\(UUID().uuidString)", isDirectory: true)
        guard rename(dir.path, retired.path) == 0 else {
            throw LocalLLMModelStoreError.installationFailed("failed to retire \(tierID)")
        }
        try fm.removeItem(at: retired)
    }

    // MARK: - Helpers

    private func isPermittedOrigin(_ url: URL) -> Bool {
        if url.scheme == "https", url.host == "dist.gocassini.com", url.port == nil {
            return true
        }
        if allowLoopbackOrigin, url.scheme == "http", url.host == "127.0.0.1" {
            return true
        }
        return false
    }

    private func ensureRootDirectory() throws {
        try createDirectoryChecked(rootDirectory)
    }

    /// Reclaim any `.install-*`, `.replace-*`, or `.remove-*` staging directories
    /// left behind by a previous process that exited mid-install or right after `RENAME_SWAP`.
    public func cleanupOrphanedStagingDirectories() {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(at: rootDirectory, includingPropertiesForKeys: nil) else {
            return
        }
        for entry in entries {
            let name = entry.lastPathComponent
            if name.hasPrefix(".install-") || name.hasPrefix(".replace-") || name.hasPrefix(".remove-") {
                try? fm.removeItem(at: entry)
            }
        }
    }

    private func createDirectoryChecked(_ url: URL) throws {
        do {
            try FileManager.default.createDirectory(
                at: url,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        } catch {
            throw LocalLLMModelStoreError.directoryCreationFailed(url.path)
        }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else {
            throw LocalLLMModelStoreError.directoryCreationFailed(url.path)
        }
    }

    private func checkDiskSpace(required: UInt64) throws {
        let values = try FileManager.default.attributesOfFileSystem(forPath: rootDirectory.path)
        guard let free = (values[.systemFreeSize] as? NSNumber)?.uint64Value else {
            throw LocalLLMModelStoreError.installationFailed("cannot determine free disk space")
        }
        guard free >= required else {
            throw LocalLLMModelStoreError.diskSpace(required: required, available: free)
        }
    }

    private func copyAndHashFile(
        from source: URL,
        to destination: URL,
        totalBytes: UInt64,
        progress: @escaping @Sendable (Double) -> Void
    ) throws -> String {
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }

        let fd = open(destination.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            throw LocalLLMModelStoreError.installationFailed("cannot create staged weights")
        }
        let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? output.close() }

        var hasher = SHA256()
        var copied: UInt64 = 0
        while true {
            try Task.checkCancellation()
            let chunk = try input.read(upToCount: 1024 * 1024) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
            try output.write(contentsOf: chunk)
            copied += UInt64(chunk.count)
            if totalBytes > 0 {
                progress(min(1.0, Double(copied) / Double(totalBytes)))
            }
        }
        try output.synchronize()
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    public static func sha256Hex(ofFileAt url: URL) throws -> String {
        let input = try FileHandle(forReadingFrom: url)
        defer { try? input.close() }
        var hasher = SHA256()
        while true {
            let chunk = try input.read(upToCount: 1024 * 1024) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private func commitStaging(
        staging: URL,
        tierID: String,
        modelID: String,
        filename: String,
        bytes: UInt64,
        sha256: String,
        verifiedPin: Bool
    ) throws -> LocalLLMInstalledModel {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        let record = LocalLLMInstalledModel(
            tierID: tierID,
            modelID: modelID,
            filename: filename,
            bytes: bytes,
            sha256: sha256,
            installedAtUtc: formatter.string(from: Date()),
            verifiedPin: verifiedPin
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let receiptData = try encoder.encode(record)
        let receiptURL = staging.appendingPathComponent("receipt.json")
        let rfd = open(receiptURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard rfd >= 0 else { throw LocalLLMModelStoreError.installationFailed("cannot write receipt") }
        let receiptHandle = FileHandle(fileDescriptor: rfd, closeOnDealloc: true)
        try receiptHandle.write(contentsOf: receiptData)
        try receiptHandle.synchronize()
        try receiptHandle.close()

        let sfd = open(staging.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if sfd >= 0 {
            _ = fsync(sfd)
            close(sfd)
        }

        let destination = try tierDirectory(for: tierID)
        let fm = FileManager.default
        var swappedExisting = false

        // Atomic single-syscall directory exchange when replacing an existing tier so
        // there is never a window where the tier directory is missing on crash/restart.
        if renameatx_np(AT_FDCWD, staging.path, AT_FDCWD, destination.path, UInt32(RENAME_SWAP)) == 0 {
            swappedExisting = true
        } else if errno == ENOENT {
            // Fresh install: destination does not exist yet.
            if renameatx_np(AT_FDCWD, staging.path, AT_FDCWD, destination.path, UInt32(RENAME_EXCL)) != 0 {
                if errno == EEXIST,
                   renameatx_np(AT_FDCWD, staging.path, AT_FDCWD, destination.path, UInt32(RENAME_SWAP)) == 0 {
                    swappedExisting = true
                } else {
                    throw LocalLLMModelStoreError.installationFailed("cannot move staged tier into place (errno \(errno))")
                }
            }
        } else {
            throw LocalLLMModelStoreError.installationFailed("cannot atomically swap staged tier into place (errno \(errno))")
        }

        let rootFD = open(rootDirectory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if rootFD >= 0 {
            _ = fsync(rootFD)
            close(rootFD)
        }

        if swappedExisting {
            if let hook = afterAtomicSwapBeforeCleanup {
                try hook(staging)
            }
            try? fm.removeItem(at: staging)
        }
        return record
    }
}
