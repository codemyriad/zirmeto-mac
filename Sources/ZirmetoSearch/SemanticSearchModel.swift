// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import ZirmetoModels
import ZirmetoVAD

/// Pinned desktop EmbeddingGemma 2 catalog identity (`contract/MODELS.md` / D119).
public enum EmbeddingGemmaPin {
    public static let modelPin = ModelPin.semanticSearch
    public static let id = modelPin.id
    public static let sourceSHA256 = modelPin.sourceSHA256

    public static let passagePrefix = "title: none | text: "
    public static let queryPrefix = "task: search result | query: "
    public static let bosID: Int64 = 2
    public static let eosID: Int64 = 1
    public static let padID: Int64 = 0
    public static let maxTokens = 512

    public static let modelFilename = "model_quantized.onnx"
    public static let weightsFilename = "model_quantized.onnx_data"
    public static let tokenizerFilename = "tokenizer.model"

    /// Validates the pinned receipt, lengths and both model/tokenizer hashes before inference.
    /// Call off the UI thread; a directory containing arbitrary files is not an installation.
    public static func installedDirectory(in appData: URL = ModelStorage.appData, manifest: Data) -> URL? {
        guard let plan = try? ModelManifest.plan(manifest, pin: modelPin),
              Set(plan.files.map(\.path)) == Set([modelFilename, weightsFilename, tokenizerFilename]),
              ModelStorage.isInstalled(plan, in: appData) else { return nil }
        let dir = appData
            .appendingPathComponent("models", isDirectory: true)
            .appendingPathComponent(id, isDirectory: true)
            .appendingPathComponent(sourceSHA256, isDirectory: true)
        return dir
    }
}

/// Abstract text embedder used by `SemanticPassageIndex` so offline tests can substitute
/// deterministic tokenizers and embeddings while production uses `EmbeddingGemmaRuntime`.
public protocol TextEmbedder: Sendable {
    var modelRevision: String { get }
    func tokenCount(forPassageText text: String) -> Int
    func tokenCount(forQueryText text: String) -> Int
    func embedPassage(_ text: String) throws -> [Float]?
    func embedQuery(_ text: String) throws -> [Float]?
    func releaseSession()
}

public enum SemanticEmbedderError: Error, Sendable {
    case invalidTokenizer(String)
    case runtime(String)
}

/// Minimal, zero-dependency SentencePiece BPE tokenizer reading `tokenizer.model` (`ModelProto`).
///
/// Supports SentencePiece BPE vocabularies with `add_dummy_prefix`, `escape_whitespaces`,
/// byte fallback (`<0xXX>`), and BOS/EOS framing (`BOS = 2`, `EOS = 1`).
public final class SentencePieceBPE: Sendable {
    private enum PieceType: Int {
        case normal = 1
        case unknown = 2
        case control = 3
        case userDefined = 4
        case unused = 5
        case byte = 6
    }

    private let pieceToID: [String: Int64]
    private let scores: [Float]
    private let byteTokens: [Int64] // 256 entries, -1 if absent
    private let unkID: Int64
    private let bosID: Int64
    private let eosID: Int64
    private let addDummyPrefix: Bool
    private let escapeWhitespaces: Bool
    private let byteFallback: Bool

    public init(modelData: Data) throws {
        var pieceMap: [String: Int64] = [:]
        var scoreList: [Float] = []
        var bytes = [Int64](repeating: -1, count: 256)
        var unkID: Int64 = 0
        var bosID: Int64 = EmbeddingGemmaPin.bosID
        var eosID: Int64 = EmbeddingGemmaPin.eosID
        var byteFallback = true
        var addDummyPrefix = true
        var escapeWhitespaces = true

        try modelData.withUnsafeBytes { raw in
            let buf = raw.bindMemory(to: UInt8.self)
            var cursor = 0
            while cursor < buf.count {
                let (field, wire) = try Self.readTag(buf, &cursor)
                switch (field, wire) {
                case (1, 2): // repeated SentencePiece pieces
                    let slice = try Self.readBytes(buf, &cursor)
                    let (piece, score, type) = try Self.parseSentencePiece(slice)
                    let id = Int64(scoreList.count)
                    scoreList.append(score)
                    if type == .normal || type == .userDefined {
                        if pieceMap[piece] == nil {
                            pieceMap[piece] = id
                        }
                    } else if type == .byte, piece.count == 6, piece.hasPrefix("<0x"), piece.hasSuffix(">") {
                        let hex = piece.dropFirst(3).dropLast(1)
                        if let val = UInt8(hex, radix: 16) {
                            bytes[Int(val)] = id
                        }
                    }
                case (2, 2): // TrainerSpec trainer_spec
                    let slice = try Self.readBytes(buf, &cursor)
                    var c = 0
                    while c < slice.count {
                        let (f, w) = try Self.readTag(slice, &c)
                        switch (f, w) {
                        case (35, 0): byteFallback = try Self.readVarint(slice, &c) != 0
                        case (40, 0): unkID = Int64(bitPattern: try Self.readVarint(slice, &c))
                        case (41, 0): bosID = Int64(bitPattern: try Self.readVarint(slice, &c))
                        case (42, 0): eosID = Int64(bitPattern: try Self.readVarint(slice, &c))
                        default: try Self.skipField(slice, &c, wire: w)
                        }
                    }
                case (3, 2): // NormalizerSpec normalizer_spec
                    let slice = try Self.readBytes(buf, &cursor)
                    var c = 0
                    while c < slice.count {
                        let (f, w) = try Self.readTag(slice, &c)
                        switch (f, w) {
                        case (3, 0): addDummyPrefix = try Self.readVarint(slice, &c) != 0
                        case (5, 0): escapeWhitespaces = try Self.readVarint(slice, &c) != 0
                        default: try Self.skipField(slice, &c, wire: w)
                        }
                    }
                default:
                    try Self.skipField(buf, &cursor, wire: wire)
                }
            }
        }

        guard !scoreList.isEmpty else {
            throw SemanticEmbedderError.invalidTokenizer("Empty SentencePiece vocabulary")
        }
        self.pieceToID = pieceMap
        self.scores = scoreList
        self.byteTokens = bytes
        self.unkID = unkID
        self.bosID = bosID
        self.eosID = eosID
        self.addDummyPrefix = addDummyPrefix
        self.escapeWhitespaces = escapeWhitespaces
        self.byteFallback = byteFallback
    }

    public convenience init(contentsOf url: URL) throws {
        try self.init(modelData: Data(contentsOf: url))
    }

    /// Encodes `text` with SentencePiece BPE and wraps with `BOS = 2` and `EOS = 1`.
    public func encode(_ text: String, addBOS: Bool = true, addEOS: Bool = true) -> [Int64] {
        var ids: [Int64] = []
        ids.reserveCapacity(text.utf8.count / 3 + 4)
        if addBOS { ids.append(bosID) }

        if !text.isEmpty {
            let normalized: String
            if escapeWhitespaces {
                let escaped = text.replacingOccurrences(of: " ", with: "\u{2581}")
                normalized = addDummyPrefix ? "\u{2581}" + escaped : escaped
            } else {
                normalized = text
            }

            // Build initial symbol linked list (one Unicode scalar per node).
            struct Node {
                var text: String
                var prev: Int
                var next: Int
                var alive: Bool
            }
            var nodes: [Node] = []
            nodes.reserveCapacity(normalized.unicodeScalars.count)
            for scalar in normalized.unicodeScalars {
                let idx = nodes.count
                nodes.append(Node(text: String(scalar), prev: idx - 1, next: idx + 1, alive: true))
            }
            if !nodes.isEmpty {
                nodes[nodes.count - 1].next = -1
            }

            struct Candidate {
                let score: Float
                let left: Int
                let right: Int
                let merged: String
            }

            // Max-heap ordered by highest score, tie-breaking by leftmost position.
            var heap: [Candidate] = []
            func better(_ a: Candidate, _ b: Candidate) -> Bool {
                if a.score != b.score { return a.score > b.score }
                return a.left < b.left
            }
            func heapPush(_ item: Candidate) {
                heap.append(item)
                var i = heap.count - 1
                while i > 0 {
                    let parent = (i - 1) >> 1
                    if better(heap[i], heap[parent]) {
                        heap.swapAt(i, parent)
                        i = parent
                    } else {
                        break
                    }
                }
            }
            func heapPop() -> Candidate? {
                guard !heap.isEmpty else { return nil }
                let top = heap[0]
                let last = heap.removeLast()
                if !heap.isEmpty {
                    heap[0] = last
                    var i = 0
                    while true {
                        let l = 2 * i + 1
                        let r = l + 1
                        var best = i
                        if l < heap.count && better(heap[l], heap[best]) { best = l }
                        if r < heap.count && better(heap[r], heap[best]) { best = r }
                        if best == i { break }
                        heap.swapAt(i, best)
                        i = best
                    }
                }
                return top
            }

            func tryPushPair(_ left: Int, _ right: Int) {
                guard left >= 0, right >= 0, nodes[left].alive, nodes[right].alive else { return }
                let merged = nodes[left].text + nodes[right].text
                if let id = pieceToID[merged] {
                    heapPush(Candidate(score: scores[Int(id)], left: left, right: right, merged: merged))
                }
            }

            if nodes.count > 1 {
                for i in 0..<(nodes.count - 1) {
                    tryPushPair(i, i + 1)
                }
            }

            while let cand = heapPop() {
                guard nodes[cand.left].alive,
                      nodes[cand.right].alive,
                      nodes[cand.left].next == cand.right,
                      nodes[cand.left].text.utf8.count + nodes[cand.right].text.utf8.count == cand.merged.utf8.count
                else { continue }

                nodes[cand.left].text = cand.merged
                let nextRight = nodes[cand.right].next
                nodes[cand.left].next = nextRight
                if nextRight >= 0 {
                    nodes[nextRight].prev = cand.left
                }
                nodes[cand.right].alive = false

                if nodes[cand.left].prev >= 0 {
                    tryPushPair(nodes[cand.left].prev, cand.left)
                }
                if nextRight >= 0 {
                    tryPushPair(cand.left, nextRight)
                }
            }

            var idx = 0
            while idx >= 0 && idx < nodes.count {
                if nodes[idx].alive {
                    let token = nodes[idx].text
                    if let id = pieceToID[token] {
                        ids.append(id)
                    } else if byteFallback {
                        for byte in token.utf8 {
                            let bid = byteTokens[Int(byte)]
                            ids.append(bid >= 0 ? bid : unkID)
                        }
                    } else {
                        ids.append(unkID)
                    }
                }
                idx = nodes[idx].next
            }
        }

        if addEOS { ids.append(eosID) }
        return ids
    }

    // MARK: - Protobuf wire helpers

    private static func readVarint(_ buf: UnsafeBufferPointer<UInt8>, _ cursor: inout Int) throws -> UInt64 {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        while cursor < buf.count {
            let b = buf[cursor]
            cursor += 1
            result |= UInt64(b & 0x7F) << shift
            if (b & 0x80) == 0 { return result }
            shift += 7
            if shift >= 64 { throw SemanticEmbedderError.invalidTokenizer("Varint overflow") }
        }
        throw SemanticEmbedderError.invalidTokenizer("Truncated varint")
    }

    private static func readTag(_ buf: UnsafeBufferPointer<UInt8>, _ cursor: inout Int) throws -> (Int, Int) {
        let raw = try readVarint(buf, &cursor)
        return (Int(raw >> 3), Int(raw & 0x7))
    }

    private static func readBytes(_ buf: UnsafeBufferPointer<UInt8>, _ cursor: inout Int) throws -> UnsafeBufferPointer<UInt8> {
        let length = Int(try readVarint(buf, &cursor))
        guard length >= 0, cursor + length <= buf.count else {
            throw SemanticEmbedderError.invalidTokenizer("Truncated length-delimited field")
        }
        let slice = UnsafeBufferPointer(start: buf.baseAddress!.advanced(by: cursor), count: length)
        cursor += length
        return slice
    }

    private static func skipField(_ buf: UnsafeBufferPointer<UInt8>, _ cursor: inout Int, wire: Int) throws {
        switch wire {
        case 0: _ = try readVarint(buf, &cursor)
        case 1:
            guard cursor + 8 <= buf.count else { throw SemanticEmbedderError.invalidTokenizer("Truncated fixed64") }
            cursor += 8
        case 2: _ = try readBytes(buf, &cursor)
        case 5:
            guard cursor + 4 <= buf.count else { throw SemanticEmbedderError.invalidTokenizer("Truncated fixed32") }
            cursor += 4
        default:
            throw SemanticEmbedderError.invalidTokenizer("Unsupported protobuf wire type \(wire)")
        }
    }

    private static func parseSentencePiece(_ buf: UnsafeBufferPointer<UInt8>) throws -> (String, Float, PieceType) {
        var piece = ""
        var score: Float = 0
        var type: PieceType = .normal
        var cursor = 0
        while cursor < buf.count {
            let (field, wire) = try readTag(buf, &cursor)
            switch (field, wire) {
            case (1, 2):
                let s = try readBytes(buf, &cursor)
                piece = String(decoding: s, as: UTF8.self)
            case (2, 5):
                guard cursor + 4 <= buf.count else { throw SemanticEmbedderError.invalidTokenizer("Truncated float") }
                let bits = UInt32(buf[cursor])
                    | (UInt32(buf[cursor + 1]) << 8)
                    | (UInt32(buf[cursor + 2]) << 16)
                    | (UInt32(buf[cursor + 3]) << 24)
                score = Float(bitPattern: bits)
                cursor += 4
            case (3, 0):
                let raw = Int(try readVarint(buf, &cursor))
                type = PieceType(rawValue: raw) ?? .normal
            default:
                try skipField(buf, &cursor, wire: wire)
            }
        }
        return (piece, score, type)
    }
}

/// Production desktop runtime for `embeddinggemma-2-text-int8` using ONNX Runtime 1.23.2.
public final class EmbeddingGemmaRuntime: TextEmbedder, @unchecked Sendable {
    public let modelRevision: String
    private let ortLibraryURL: URL
    private let modelURL: URL
    private let tokenizer: SentencePieceBPE
    private let intraOpThreads: Int
    private let lock = NSLock()
    private var session: OpaquePointer?

    public init(
        ortLibraryURL: URL,
        modelDirectory: URL,
        modelRevision: String = EmbeddingGemmaPin.sourceSHA256,
        intraOpThreads: Int = max(1, min(4, ProcessInfo.processInfo.activeProcessorCount / 2))
    ) throws {
        self.ortLibraryURL = ortLibraryURL
        self.modelURL = modelDirectory.appendingPathComponent(EmbeddingGemmaPin.modelFilename)
        self.modelRevision = modelRevision
        self.intraOpThreads = intraOpThreads
        let tokenizerURL = modelDirectory.appendingPathComponent(EmbeddingGemmaPin.tokenizerFilename)
        self.tokenizer = try SentencePieceBPE(contentsOf: tokenizerURL)
    }

    deinit {
        releaseSession()
    }

    public func tokenCount(forPassageText text: String) -> Int {
        tokenizer.encode(EmbeddingGemmaPin.passagePrefix + text, addBOS: true, addEOS: true).count
    }

    public func tokenCount(forQueryText text: String) -> Int {
        let trimmed = PassageChunker.trimASCIIWhitespace(text)
        return tokenizer.encode(EmbeddingGemmaPin.queryPrefix + trimmed, addBOS: true, addEOS: true).count
    }

    public func embedPassage(_ text: String) throws -> [Float]? {
        let tokens = tokenizer.encode(EmbeddingGemmaPin.passagePrefix + text, addBOS: true, addEOS: true)
        guard tokens.count <= EmbeddingGemmaPin.maxTokens else { return nil }
        return try run(tokens: tokens)
    }

    public func embedQuery(_ text: String) throws -> [Float]? {
        let trimmed = PassageChunker.trimASCIIWhitespace(text)
        guard !trimmed.isEmpty else { return nil }
        let tokens = tokenizer.encode(EmbeddingGemmaPin.queryPrefix + trimmed, addBOS: true, addEOS: true)
        guard tokens.count <= EmbeddingGemmaPin.maxTokens else { return nil }
        return try run(tokens: tokens)
    }

    public func releaseSession() {
        lock.lock()
        defer { lock.unlock() }
        if let s = session {
            zirmeto_embedder_destroy(s)
            session = nil
        }
    }

    private func run(tokens: [Int64]) throws -> [Float] {
        lock.lock()
        defer { lock.unlock() }
        setenv("ORT_DISABLE_TELEMETRY", "1", 1)
        if session == nil {
            var error = [CChar](repeating: 0, count: 2048)
            guard let created = zirmeto_embedder_create(
                ortLibraryURL.path,
                modelURL.path,
                Int32(intraOpThreads),
                &error,
                error.count
            ) else {
                let end = error.firstIndex(of: 0) ?? error.count
                let msg = String(decoding: error[..<end].map { UInt8(bitPattern: $0) }, as: UTF8.self)
                throw SemanticEmbedderError.runtime(msg)
            }
            session = created
        }
        let mask = [Int64](repeating: 1, count: tokens.count)
        var output = [Float](repeating: 0, count: EmbeddingQuantizer.inputDimension)
        var error = [CChar](repeating: 0, count: 2048)
        let ok = tokens.withUnsafeBufferPointer { idBuf in
            mask.withUnsafeBufferPointer { maskBuf in
                output.withUnsafeMutableBufferPointer { outBuf in
                    zirmeto_embedder_embed(
                        session,
                        idBuf.baseAddress,
                        maskBuf.baseAddress,
                        tokens.count,
                        outBuf.baseAddress,
                        &error,
                        error.count
                    )
                }
            }
        }
        guard ok != 0 else {
            let end = error.firstIndex(of: 0) ?? error.count
            let msg = String(decoding: error[..<end].map { UInt8(bitPattern: $0) }, as: UTF8.self)
            throw SemanticEmbedderError.runtime(msg)
        }
        return output
    }
}
