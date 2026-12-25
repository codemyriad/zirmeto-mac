// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import CryptoKit
import CoreFoundation
import Darwin
import ZirmetoKit
import ZirmetoLibrary
import ZirmetoWhistle

/// Wave 0 desktop pure segment-PCM recognition cache (`cassini.recognition-cache.v2`, D-1117 / D109).
/// Stores ONLY raw segment-relative recognizer output `(relativeWords, text, language)` strictly keyed
/// on `(modelIdentity, pcmF32Sha256, sampleCount)`. All placement (D55), clamping (G11), presence/ownership
/// midpoint filtering (D63 #3), and fallback filtering (R71) run strictly at post-Stop finalization.
public enum SegmentRecognitionCache {
    public static let format = RecognitionCacheFormat.version2
    public static let filename = ".recognition-cache.json"
    static let journalFilename = ".recognition-cache.journal"
    public static let maxCacheFileBytes = 16 * 1024 * 1024
    public static let maxCacheSegments = 100_000
    public static let maxCachedWords = 10_000
    public static let maxRelativeWordMs: Int64 = 86_400_000
    public static let maxSampleCount = 1_382_400_000
    public static let maxModelIdentityBytes = 256
    public static let maxLanguageBytes = 32

    public struct RelativeWord: Codable, Equatable, Sendable {
        public let startMs: Int64
        public let endMs: Int64
        public let text: String

        public init(startMs: Int64, endMs: Int64, text: String) {
            self.startMs = startMs
            self.endMs = endMs
            self.text = text
        }
    }

    public struct Entry: Codable, Equatable, Sendable {
        public let sampleCount: Int
        public let text: String
        public let language: String
        public let relativeWords: [RelativeWord]

        public init(sampleCount: Int, text: String, language: String, relativeWords: [RelativeWord]) {
            self.sampleCount = sampleCount
            self.text = text
            self.language = language
            self.relativeWords = relativeWords
        }
    }

    public enum RejectReason: String, Error, Equatable, Sendable {
        case unsupportedFormat
        case modelMismatch
        case invalidDocument
        case cacheMiss
        case sampleCountMismatch
        case invalidEntry
    }

    public struct LookupResult: Equatable, Sendable {
        public let derivedKey: String
        public let entry: Entry?
        public let rejectReason: RejectReason?

        public var isHit: Bool { entry != nil && rejectReason == nil }
    }

    public static func isValidModelIdentity(_ modelIdentity: String) -> Bool {
        let utf8 = modelIdentity.utf8
        guard !utf8.isEmpty, utf8.count <= maxModelIdentityBytes else { return false }
        return !utf8.contains(0x0A) && !utf8.contains(0x0D) && !utf8.contains(0x00)
    }

    public static func isHex64(_ value: String) -> Bool {
        guard value.utf8.count == 64 else { return false }
        return value.utf8.allSatisfy { ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66) }
    }

    /// 64-char lowercase hex SHA-256 over the exact 16 kHz mono IEEE-754 little-endian `<f4` PCM bytes.
    /// Returns nil if `samples` is empty, exceeds 24 h, or contains any non-finite value.
    public static func pcmF32Sha256(_ samples: [Float]) -> String? {
        guard !samples.isEmpty, samples.count <= maxSampleCount else { return nil }
        for sample in samples {
            guard sample.isFinite else { return nil }
        }
        var hasher = SHA256()
        #if _endian(little)
        // On both Mac architectures the array already contains the exact cache bytes.
        samples.withUnsafeBytes { hasher.update(bufferPointer: $0) }
        #else
        var chunk = [UInt32](repeating: 0, count: min(samples.count, 4096))
        var index = 0
        while index < samples.count {
            let count = min(chunk.count, samples.count - index)
            for i in 0..<count {
                chunk[i] = samples[index + i].bitPattern.littleEndian
            }
            chunk.withUnsafeBytes { raw in
                hasher.update(bufferPointer: UnsafeRawBufferPointer(start: raw.baseAddress, count: count * 4))
            }
            index += count
        }
        #endif
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Derives the canonical `cassini.recognition-cache.v2` 64-hex key.
    public static func deriveKey(modelIdentity: String, pcmF32Sha256: String, sampleCount: Int) -> String? {
        guard isValidModelIdentity(modelIdentity),
              isHex64(pcmF32Sha256),
              sampleCount >= 1, sampleCount <= maxSampleCount else { return nil }
        let preimage = "\(format)\n\(modelIdentity)\n\(pcmF32Sha256)\n\(sampleCount)"
        return SHA256.hash(data: Data(preimage.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    public static func deriveKey(modelIdentity: String, samples: [Float]) -> String? {
        guard let pcmHash = pcmF32Sha256(samples) else { return nil }
        return deriveKey(modelIdentity: modelIdentity, pcmF32Sha256: pcmHash, sampleCount: samples.count)
    }

    /// Converts raw recognizer output into a validated pure cache entry using IEEE round-to-nearest-even.
    public static func entry(from transcript: WhistleTranscript, sampleCount: Int) -> Entry? {
        guard transcript.skipRecognitionCache != true else { return nil }
        return validated(transcript, sampleCount: sampleCount)
    }

    static func validated(_ transcript: WhistleTranscript, sampleCount: Int) -> Entry? {
        guard sampleCount >= 1, sampleCount <= maxSampleCount else { return nil }
        let normalizedLanguage = TranscriptLanguage.written(transcript.language)
        guard !normalizedLanguage.isEmpty, normalizedLanguage.utf8.count <= maxLanguageBytes else { return nil }
        let rawWords = transcript.words ?? []
        guard rawWords.count <= maxCachedWords else { return nil }
        var relativeWords: [RelativeWord] = []
        relativeWords.reserveCapacity(rawWords.count)
        for word in rawWords {
            guard word.start.isFinite, word.end.isFinite,
                  word.start >= 0, word.end >= word.start, word.end <= 86400.0,
                  !word.word.isEmpty else { return nil }
            let startMs = Int64((word.start * 1000.0).rounded(.toNearestOrEven))
            let endMs = max(startMs, Int64((word.end * 1000.0).rounded(.toNearestOrEven)))
            guard startMs >= 0, endMs >= startMs, endMs <= maxRelativeWordMs else { return nil }
            relativeWords.append(RelativeWord(startMs: startMs, endMs: endMs, text: word.word))
        }
        return Entry(sampleCount: sampleCount, text: transcript.text, language: normalizedLanguage, relativeWords: relativeWords)
    }

    /// Strict exact-integer JSON extraction (rejects booleans and floating-point numbers such as `120.5`).
    private static func exactInt64(_ raw: Any?) -> Int64? {
        guard let number = raw as? NSNumber else { return nil }
        if CFGetTypeID(number) == CFBooleanGetTypeID() { return nil }
        if CFNumberIsFloatType(number) { return nil }
        let value = number.int64Value
        // Double-check against out-of-range unsigned values.
        if number.doubleValue < Double(Int64.min) || number.doubleValue > Double(Int64.max) { return nil }
        return value
    }

    private static func validateEntry(_ raw: Any, expectedSampleCount: Int?) -> Result<Entry, RejectReason> {
        guard let dict = raw as? [String: Any] else { return .failure(.invalidEntry) }
        guard let sampleCount64 = exactInt64(dict["sampleCount"]),
              sampleCount64 >= 1, sampleCount64 <= Int64(maxSampleCount) else {
            return .failure(.invalidEntry)
        }
        let sampleCount = Int(sampleCount64)
        if let expectedSampleCount, sampleCount != expectedSampleCount {
            return .failure(.sampleCountMismatch)
        }
        guard let text = dict["text"] as? String,
              let language = dict["language"] as? String,
              !language.isEmpty, language.utf8.count <= maxLanguageBytes,
              let rawWords = dict["relativeWords"] as? [Any],
              rawWords.count <= maxCachedWords else {
            return .failure(.invalidEntry)
        }
        var words: [RelativeWord] = []
        words.reserveCapacity(rawWords.count)
        for item in rawWords {
            guard let wordDict = item as? [String: Any],
                  let startMs = exactInt64(wordDict["startMs"]),
                  let endMs = exactInt64(wordDict["endMs"]),
                  startMs >= 0, endMs >= startMs, endMs <= maxRelativeWordMs,
                  let wordText = wordDict["text"] as? String,
                  !wordText.isEmpty else {
                return .failure(.invalidEntry)
            }
            words.append(RelativeWord(startMs: startMs, endMs: endMs, text: wordText))
        }
        return .success(Entry(sampleCount: sampleCount, text: text, language: language, relativeWords: words))
    }

    /// Validates a serialized JSON cache document and looks up one query.
    public static func lookup(
        documentData: Data,
        modelIdentity: String,
        pcmF32Sha256: String,
        sampleCount: Int
    ) -> LookupResult {
        guard let derivedKey = deriveKey(modelIdentity: modelIdentity, pcmF32Sha256: pcmF32Sha256, sampleCount: sampleCount) else {
            return LookupResult(derivedKey: "", entry: nil, rejectReason: .invalidDocument)
        }
        guard documentData.count <= maxCacheFileBytes,
              let root = (try? JSONSerialization.jsonObject(with: documentData)) as? [String: Any] else {
            return LookupResult(derivedKey: derivedKey, entry: nil, rejectReason: .invalidDocument)
        }
        guard let docFormat = root["format"] as? String, docFormat == format else {
            return LookupResult(derivedKey: derivedKey, entry: nil, rejectReason: .unsupportedFormat)
        }
        guard let docModel = root["model"] as? String, docModel == modelIdentity else {
            return LookupResult(derivedKey: derivedKey, entry: nil, rejectReason: .modelMismatch)
        }
        guard let segments = root["segments"] as? [String: Any], segments.count <= maxCacheSegments else {
            return LookupResult(derivedKey: derivedKey, entry: nil, rejectReason: .invalidDocument)
        }
        guard let rawEntry = segments[derivedKey] else {
            return LookupResult(derivedKey: derivedKey, entry: nil, rejectReason: .cacheMiss)
        }
        switch validateEntry(rawEntry, expectedSampleCount: sampleCount) {
        case .success(let entry):
            return LookupResult(derivedKey: derivedKey, entry: entry, rejectReason: nil)
        case .failure(let reason):
            return LookupResult(derivedKey: derivedKey, entry: nil, rejectReason: reason)
        }
    }

    /// The first result is a conventional v2 snapshot, also used by LibraryScanner.
    /// Further unique results append to a bounded log tied to the exact snapshot bytes.
    public struct Store: Sendable {
        public let modelIdentity: String
        private var segments: [String: Entry] = [:]
        private var journal: Journal?
        private var retainedBytes = 0
        private var full = false
        private var writeFailed = false
        private(set) var bytesWritten = 0
        private(set) var snapshotEncodes = 0

        public init(modelIdentity: String, segments: [String: Entry] = [:]) {
            self.modelIdentity = modelIdentity
            for (key, entry) in segments {
                insert(key: key, entry: entry)
                if full { break }
            }
        }

        public var count: Int { segments.count }

        /// Both regular files together must fit the v2 byte and entry budgets.
        /// Any legacy version (`v1`), model mismatch, symlink, or corrupt JSON is ignored as an empty cache.
        public static func load(directory: URL, modelIdentity: String) -> Store {
            guard isValidModelIdentity(modelIdentity) else { return Store(modelIdentity: modelIdentity) }
            let url = directory.appendingPathComponent(filename)
            var info = stat()
            guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
                  let data = try? WhistleIO.readRegular(url, maximum: maxCacheFileBytes),
                  let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  (root["format"] as? String) == format,
                  (root["model"] as? String) == modelIdentity,
                  let rawSegments = root["segments"] as? [String: Any],
                  rawSegments.count <= maxCacheSegments else {
                return Store(modelIdentity: modelIdentity)
            }
            var store = Store(modelIdentity: modelIdentity)
            store.segments.reserveCapacity(rawSegments.count)
            for (key, rawEntry) in rawSegments where isHex64(key) {
                if case .success(let entry) = validateEntry(rawEntry, expectedSampleCount: nil) {
                    store.segments[key] = entry
                }
            }
            var log = Journal(snapshot: data)
            if log.replay(in: directory, limit: maxCacheFileBytes - data.count, into: &store.segments) {
                store.journal = log
            }
            // A torn or stale suffix leaves journal nil. The next miss checkpoints only the
            // validated prefix and the new entry. Loading a cache never modifies its files.
            store.retainedBytes = data.count + log.size
            return store
        }

        public func lookup(samples: [Float]) -> (key: String, entry: Entry)? {
            guard let result = probe(samples: samples), let entry = result.entry else { return nil }
            return (result.key, entry)
        }

        /// A cacheable miss keeps its key for insertion after recognition. Invalid inputs have no key.
        func probe(samples: [Float]) -> (key: String, entry: Entry?)? {
            guard let key = SegmentRecognitionCache.deriveKey(modelIdentity: modelIdentity, samples: samples) else { return nil }
            guard let entry = segments[key], entry.sampleCount == samples.count else { return (key, nil) }
            return (key, entry)
        }

        /// Encode one new or replacement entry only. Bound large raw inputs before making an encoded copy.
        private mutating func prepare(key: String, entry: Entry, replacing existing: Entry?) -> (payload: Data, existingBytes: Int)? {
            guard isValidModelIdentity(modelIdentity), isHex64(key),
                  existing != entry,
                  (1...maxSampleCount).contains(entry.sampleCount),
                  (1...maxLanguageBytes).contains(entry.language.utf8.count),
                  entry.relativeWords.count <= maxCachedWords else { return nil }
            let replacingEntry = existing != nil
            guard !full || replacingEntry else { return nil }
            let existingBytes = existing.flatMap { try? JSONEncoder().encode([key: $0]) }?.count ?? 0
            let room = maxCacheFileBytes - max(0, retainedBytes - existingBytes) - (replacingEntry ? 0 : Journal.overhead)
            guard (replacingEntry ? segments.count <= maxCacheSegments : segments.count < maxCacheSegments), room > 0 else {
                full = true
                return nil
            }
            var rawBytes = entry.text.utf8.count
            for word in entry.relativeWords {
                guard !word.text.isEmpty, word.startMs >= 0, word.endMs >= word.startMs,
                      word.endMs <= maxRelativeWordMs else { return nil }
                guard word.text.utf8.count <= room - rawBytes else { full = true; return nil }
                rawBytes += word.text.utf8.count
            }
            guard rawBytes <= room,
                  let payload = try? JSONEncoder().encode([key: entry]), payload.count <= room else {
                full = true
                return nil
            }
            return (payload, existingBytes)
        }

        public mutating func insert(key: String, entry: Entry) {
            let previous = segments[key]
            guard let prepared = prepare(key: key, entry: entry, replacing: previous) else { return }
            if previous == nil {
                retainedBytes += prepared.payload.count + Journal.overhead
            } else {
                retainedBytes = max(0, retainedBytes - prepared.existingBytes) + prepared.payload.count
            }
            segments[key] = entry
            journal = nil
        }

        /// Best effort. An I/O error cannot interfere with recognition or trigger repeated
        /// full encodes on each following segment. Stop can always decode a cache miss.
        mutating func record(key: String, entry: Entry, in directory: URL) {
            let previous = segments[key]
            guard !writeFailed, let prepared = prepare(key: key, entry: entry, replacing: previous) else { return }
            do {
                if previous == nil, var log = journal {
                    try log.append(prepared.payload, in: directory)
                    journal = log
                    segments[key] = entry
                    retainedBytes += prepared.payload.count + Journal.overhead
                    bytesWritten += prepared.payload.count + Journal.overhead
                } else {
                    segments[key] = entry
                    try saveAtomically(to: directory)
                }
            } catch {
                if let previous {
                    segments[key] = previous
                } else {
                    segments.removeValue(forKey: key)
                }
                writeFailed = true
            }
        }

        public func encodedData() throws -> Data {
            struct Envelope: Encodable {
                let format: String
                let model: String
                let segments: [String: Entry]
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let data = try encoder.encode(Envelope(format: SegmentRecognitionCache.format, model: modelIdentity, segments: segments))
            guard data.count <= maxCacheFileBytes else { throw TranscriptionFailure.runtime("recognition cache size limit") }
            return data
        }

        /// Atomically writes `.recognition-cache.json` without acquiring `.transcription.lock`.
        public mutating func saveAtomically(to directory: URL) throws {
            guard isValidModelIdentity(modelIdentity) else { return }
            snapshotEncodes += 1
            let data = try encodedData()
            try Self.installSnapshot(data, in: directory)
            journal = Journal(snapshot: data)
            retainedBytes = data.count
            bytesWritten += data.count
        }

        private static func installSnapshot(_ data: Data, in directory: URL) throws {
            let target = directory.appendingPathComponent(filename)
            var existing = stat()
            if lstat(target.path, &existing) == 0 {
                guard existing.st_mode & S_IFMT == S_IFREG, existing.st_nlink == 1 else {
                    throw POSIXError(.EINVAL)
                }
            } else if errno != ENOENT {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            let temp = directory.appendingPathComponent(".recognition-cache-" + UUID().uuidString + ".tmp")
            let fd = open(temp.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            defer { _ = unlink(temp.path) }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            try handle.write(contentsOf: data)
            try handle.synchronize()
            try handle.close()
            guard rename(temp.path, target.path) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            // A crash between rename and unlink leaves an old log whose checksums no longer match.
            removeRegular(directory.appendingPathComponent(journalFilename))
        }

        public static func remove(in directory: URL) {
            removeRegular(directory.appendingPathComponent(journalFilename))
            removeRegular(directory.appendingPathComponent(filename))
        }

        private static func removeRegular(_ target: URL) {
            var info = stat()
            if lstat(target.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 {
                _ = unlink(target.path)
            }
        }
    }

    /// A frame is a little-endian UInt32 length, a one-entry JSON object, then
    /// SHA-256(snapshot digest || JSON). Only complete, validated frames can be hits.
    private struct Journal: Sendable {
        static let overhead = 4 + 32
        let snapshotDigest: Data
        private(set) var size = 0
        private var inode: ino_t?

        init(snapshot: Data) {
            snapshotDigest = Data(SHA256.hash(data: snapshot))
        }

        private func checksum(_ payload: Data) -> Data {
            var hash = SHA256()
            hash.update(data: snapshotDigest)
            hash.update(data: payload)
            return Data(hash.finalize())
        }

        private static func privateFile(_ info: stat) -> Bool {
            info.st_mode & S_IFMT == S_IFREG && info.st_nlink == 1 &&
                info.st_uid == geteuid() && info.st_mode & 0o077 == 0
        }

        mutating func replay(in directory: URL, limit: Int, into segments: inout [String: Entry]) -> Bool {
            let url = directory.appendingPathComponent(journalFilename)
            var info = stat()
            guard lstat(url.path, &info) == 0 else { return errno == ENOENT }
            guard Self.privateFile(info), let data = try? WhistleIO.readRegular(url, maximum: limit) else { return false }
            inode = info.st_ino
            while size < data.count {
                guard data.count - size >= Self.overhead, segments.count < maxCacheSegments else { return false }
                let length = Int(UInt32(littleEndian: data.withUnsafeBytes {
                    $0.loadUnaligned(fromByteOffset: size, as: UInt32.self)
                }))
                guard length > 0, length <= data.count - size - Self.overhead else { return false }
                let end = size + 4 + length
                let payload = data.subdata(in: size + 4..<end)
                guard data[end..<end + 32] == checksum(payload),
                      let row = (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any],
                      row.count == 1, let (key, raw) = row.first, isHex64(key), segments[key] == nil,
                      case .success(let entry) = validateEntry(raw, expectedSampleCount: nil) else { return false }
                segments[key] = entry
                size = end + 32
            }
            return true
        }

        mutating func append(_ payload: Data, in directory: URL) throws {
            let path = directory.appendingPathComponent(journalFilename).path
            let create = inode == nil ? O_CREAT | O_EXCL : 0
            let fd = open(path, O_WRONLY | O_APPEND | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK | create, 0o600)
            guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? handle.close() }
            var info = stat()
            guard fstat(fd, &info) == 0, Self.privateFile(info), info.st_size == size,
                  inode == nil || inode == info.st_ino else { throw POSIXError(.EINVAL) }
            var length = UInt32(payload.count).littleEndian
            var frame = withUnsafeBytes(of: &length) { Data($0) }
            frame.append(payload)
            frame.append(checksum(payload))
            try handle.write(contentsOf: frame)
            inode = info.st_ino
            size += frame.count
        }
    }
}
