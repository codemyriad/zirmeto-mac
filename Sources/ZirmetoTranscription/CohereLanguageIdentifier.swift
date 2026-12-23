// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import CryptoKit

/// Offline final-text language identifier for Cohere transcripts (`docs/cohere-final.md`, step 5).
/// Narrow reader for the exact SHA-256-pinned unmodified `lid.176.ftz` fastText model.
/// No OS locale, external binary, or ASR language feedback ever enters the prediction.
public enum CohereLanguageIdentifier {
    public static let modelSHA256 = "8f3472cfe8738a7b6099e8e999c3cbfae0dcd15696aac7d7738a8039db603e83"
    public static let blockSize = 32
    public static let minBlockTokens = 4
    public static let maxTokenScalars = 128
    public static let confidenceThreshold = 0.8

    public enum Failure: Error, Equatable, Sendable {
        case missingModel
        case checksumMismatch
        case malformedModel
    }

    /// Signed-byte 32-bit FNV-1a hash matching fastText / GNOME `cohere_language.py`.
    static func fnvHash(_ bytes: some Collection<UInt8>) -> UInt32 {
        var value: UInt32 = 2166136261
        for byte in bytes {
            let signed = Int32(Int8(bitPattern: byte))
            value = (value ^ UInt32(bitPattern: signed)) &* 16777619
        }
        return value
    }

    public final class Classifier: Sendable {
        private let vocab: [Data: Int]
        private let buckets: [Int32: Int]
        private let labels: [String]
        private let dim: Int
        private let embeddings: [Float]
        private let output: [Float]
        private let tree: [(Int, Int)]

        public init(data blob: Data) throws {
            let digest = SHA256.hash(data: blob).map { String(format: "%02x", $0) }.joined()
            guard digest == CohereLanguageIdentifier.modelSHA256 else {
                throw Failure.checksumMismatch
            }
            var reader = BinaryReader(blob)
            // v12 header + training args = 64 bytes. All serialized numbers little-endian.
            try reader.seek(to: 64)
            let size = Int(try reader.readInt32())
            let nwords = Int(try reader.readInt32())
            let nlabels = Int(try reader.readInt32())
            _ = try reader.readInt64()
            let prune = Int(try reader.readInt64())
            guard size > 0, nwords >= 0, nlabels > 0, nwords + nlabels == size, prune >= 0 else {
                throw Failure.malformedModel
            }

            var vocab: [Data: Int] = [:]
            vocab.reserveCapacity(nwords)
            var labels: [String] = []
            labels.reserveCapacity(nlabels)
            var counts: [Int64] = []
            counts.reserveCapacity(max(0, 2 * nlabels - 1))

            for i in 0..<size {
                let token = try reader.readNullTerminatedData()
                let count = try reader.readInt64()
                _ = try reader.readUInt8() // entry type byte
                if i < nwords {
                    vocab[token] = i
                } else {
                    let raw = String(decoding: token, as: UTF8.self)
                    let stripped = raw.hasPrefix("__label__") ? String(raw.dropFirst("__label__".count)) : raw
                    labels.append(stripped)
                    counts.append(count)
                }
            }

            var buckets: [Int32: Int] = [:]
            buckets.reserveCapacity(prune)
            for _ in 0..<prune {
                let a = try reader.readInt32()
                let b = try reader.readInt32()
                buckets[a] = nwords + Int(b)
            }

            // Quant input, qnorm, 50k rows of 8 PQ codes, each centroid a pair of floats.
            _ = try reader.readUInt8() // qout
            _ = try reader.readUInt8() // qnorm
            let rows = Int(try reader.readInt64())
            let dim = Int(try reader.readInt64())
            let nbytes = Int(try reader.readInt32())
            guard rows > 0, dim == 16, nbytes == rows * 8 else {
                throw Failure.malformedModel
            }
            let codes = try reader.readBytes(nbytes)
            try reader.skip(16)
            let centroids = try reader.readFloat32Array(count: dim * 256)
            let norms = try reader.readBytes(rows)
            try reader.skip(16)
            let normScale = try reader.readFloat32Array(count: 256)

            var embeddings = [Float](repeating: 0, count: rows * dim)
            for r in 0..<rows {
                let scale = normScale[Int(norms[r])]
                let codeBase = r * 8
                let embBase = r * dim
                for s in 0..<8 {
                    let code = Int(codes[codeBase + s])
                    let cBase = (s * 256 + code) * 2
                    embeddings[embBase + s * 2] = centroids[cBase] * scale
                    embeddings[embBase + s * 2 + 1] = centroids[cBase + 1] * scale
                }
            }

            try reader.skip(1 + 16) // unquantized output flag and matrix shape
            let output = try reader.readFloat32Array(count: nlabels * dim)

            var tree: [(Int, Int)] = []
            tree.reserveCapacity(max(0, nlabels - 1))
            var leaf = nlabels - 1
            var node = nlabels
            for _ in 0..<(nlabels - 1) {
                var pair0 = 0
                var pair1 = 0
                for slot in 0..<2 {
                    let chosen: Int
                    if leaf >= 0 && (node >= counts.count || counts[leaf] < counts[node]) {
                        chosen = leaf
                        leaf -= 1
                    } else {
                        chosen = node
                        node += 1
                    }
                    if slot == 0 { pair0 = chosen } else { pair1 = chosen }
                }
                tree.append((pair0, pair1))
                counts.append(counts[pair0] + counts[pair1])
            }

            self.vocab = vocab
            self.buckets = buckets
            self.labels = labels
            self.dim = dim
            self.embeddings = embeddings
            self.output = output
            self.tree = tree
        }

        private func appendFeatures(of token: String, into ids: inout [Int]) {
            if let idx = vocab[Data(token.utf8)] {
                ids.append(idx)
            }
            if token == "</s>" {
                return
            }
            let marked = Array(("<" + token + ">").unicodeScalars)
            let count = marked.count
            for i in 0..<count {
                let maxN = min(count - i, 4)
                guard maxN >= 2 else { continue }
                var utf8: [UInt8] = []
                utf8.reserveCapacity(16)
                for scalar in marked[i] .utf8 { utf8.append(scalar) }
                for n in 2...maxN {
                    for scalar in marked[i + n - 1].utf8 { utf8.append(scalar) }
                    let bucket = Int32(CohereLanguageIdentifier.fnvHash(utf8) % 2_000_000)
                    if let idx = buckets[bucket] {
                        ids.append(idx)
                    }
                }
            }
        }

        /// Classify one block of tokens. Returns ISO language code if posterior >= 0.8, else nil.
        public func label(_ words: [String]) -> String? {
            var ids: [Int] = []
            ids.reserveCapacity(words.count * 8)
            for word in words {
                appendFeatures(of: word, into: &ids)
            }
            appendFeatures(of: "</s>", into: &ids)
            guard !ids.isEmpty else { return nil }

            var hidden = [Double](repeating: 0, count: dim)
            for idx in ids {
                let base = idx * dim
                for d in 0..<dim {
                    hidden[d] += Double(embeddings[base + d])
                }
            }
            let invCount = 1.0 / Double(ids.count)
            for d in 0..<dim {
                hidden[d] *= invCount
            }

            let n = labels.count
            var node = 2 * n - 2
            var probability = 1.0
            while node >= n {
                let rowBase = (node - n) * dim
                var logit = 0.0
                for d in 0..<dim {
                    logit += Double(output[rowBase + d]) * hidden[d]
                }
                probability /= 1.0 + exp(-abs(logit))
                if probability < CohereLanguageIdentifier.confidenceThreshold {
                    return nil
                }
                let children = tree[node - n]
                node = logit >= 0 ? children.1 : children.0
            }
            return labels[node]
        }
    }

    private static let cacheLock = NSLock()
    nonisolated(unsafe) private static var cachedDefault: Result<Classifier, Failure>?

    public static func defaultModelURL() -> URL? {
        Bundle.module.url(forResource: "lid.176", withExtension: "ftz", subdirectory: "Resources")
    }

    public static func defaultClassifier() -> Classifier? {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        if let cachedDefault {
            return try? cachedDefault.get()
        }
        guard let url = defaultModelURL(),
              let data = try? Data(contentsOf: url) else {
            cachedDefault = .failure(.missingModel)
            return nil
        }
        do {
            let classifier = try Classifier(data: data)
            cachedDefault = .success(classifier)
            return classifier
        } catch let failure as Failure {
            cachedDefault = .failure(failure)
            return nil
        } catch {
            cachedDefault = .failure(.malformedModel)
            return nil
        }
    }

    public static func classifier(at url: URL) -> Classifier? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? Classifier(data: data)
    }

    /// Independent per-track blocks; order of interleaving tracks is irrelevant.
    public struct Evidence: Sendable {
        private let classifierProvider: @Sendable () -> Classifier?
        private var pending: [Int: [String]] = [:]
        private var labels: Set<String> = []

        public init(classifier: Classifier? = CohereLanguageIdentifier.defaultClassifier()) {
            self.classifierProvider = { classifier }
        }

        public init(modelURL: URL?) {
            if let modelURL {
                let loaded = CohereLanguageIdentifier.classifier(at: modelURL)
                self.classifierProvider = { loaded }
            } else {
                let loaded = CohereLanguageIdentifier.defaultClassifier()
                self.classifierProvider = { loaded }
            }
        }

        private mutating func vote(_ block: [String]) {
            guard block.count >= CohereLanguageIdentifier.minBlockTokens,
                  labels.count < 2,
                  let model = classifierProvider(),
                  let code = model.label(block) else {
                return
            }
            labels.insert(code)
        }

        public mutating func add(track: Int, words: [String]) {
            guard labels.count < 2 else { return }
            var block = pending[track] ?? []
            for word in words {
                for slice in word.unicodeScalars.split(whereSeparator: \.properties.isWhitespace) {
                    if slice.count > CohereLanguageIdentifier.maxTokenScalars { continue }
                    let token = String(slice)
                    if token == "</s>" || token.hasPrefix("__label__") { continue }
                    block.append(token)
                    if block.count == CohereLanguageIdentifier.blockSize {
                        vote(block)
                        block.removeAll(keepingCapacity: true)
                    }
                }
            }
            pending[track] = block
        }

        public mutating func finish() -> String {
            let remaining = Array(pending.values)
            pending.removeAll()
            for block in remaining {
                vote(block)
            }
            return labels.count == 1 ? labels.first! : "und"
        }
    }

    private struct BinaryReader {
        private let bytes: [UInt8]
        private var offset = 0

        init(_ data: Data) {
            self.bytes = Array(data)
        }

        mutating func seek(to position: Int) throws {
            guard position >= 0, position <= bytes.count else { throw Failure.malformedModel }
            offset = position
        }

        mutating func skip(_ count: Int) throws {
            guard count >= 0, offset + count <= bytes.count else { throw Failure.malformedModel }
            offset += count
        }

        mutating func readUInt8() throws -> UInt8 {
            guard offset + 1 <= bytes.count else { throw Failure.malformedModel }
            defer { offset += 1 }
            return bytes[offset]
        }

        mutating func readInt32() throws -> Int32 {
            guard offset + 4 <= bytes.count else { throw Failure.malformedModel }
            var value: UInt32 = 0
            for i in 0..<4 {
                value |= UInt32(bytes[offset + i]) << (i * 8)
            }
            offset += 4
            return Int32(bitPattern: value)
        }

        mutating func readInt64() throws -> Int64 {
            guard offset + 8 <= bytes.count else { throw Failure.malformedModel }
            var value: UInt64 = 0
            for i in 0..<8 {
                value |= UInt64(bytes[offset + i]) << (i * 8)
            }
            offset += 8
            return Int64(bitPattern: value)
        }

        mutating func readNullTerminatedData() throws -> Data {
            var end = offset
            while end < bytes.count && bytes[end] != 0 {
                end += 1
            }
            guard end < bytes.count else { throw Failure.malformedModel }
            let slice = Data(bytes[offset..<end])
            offset = end + 1
            return slice
        }

        mutating func readBytes(_ count: Int) throws -> [UInt8] {
            guard count >= 0, offset + count <= bytes.count else { throw Failure.malformedModel }
            let slice = Array(bytes[offset..<(offset + count)])
            offset += count
            return slice
        }

        mutating func readFloat32Array(count: Int) throws -> [Float] {
            let byteCount = count * 4
            guard count >= 0, offset + byteCount <= bytes.count else { throw Failure.malformedModel }
            var out = [Float](repeating: 0, count: count)
            for i in 0..<count {
                let base = offset + i * 4
                let bits = UInt32(bytes[base])
                    | (UInt32(bytes[base + 1]) << 8)
                    | (UInt32(bytes[base + 2]) << 16)
                    | (UInt32(bytes[base + 3]) << 24)
                out[i] = Float(bitPattern: bits)
            }
            offset += byteCount
            return out
        }
    }
}
