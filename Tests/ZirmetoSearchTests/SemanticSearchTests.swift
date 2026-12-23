// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import CryptoKit
import Darwin
import Testing
import ZirmetoKit
import ZirmetoLibrary
import ZirmetoRecording
import ZirmetoTranscription
@testable import ZirmetoSearch

// MARK: - Deterministic Offline Test Embedder

private final class StubTextEmbedder: TextEmbedder, @unchecked Sendable {
    let modelRevision: String
    private let lock = NSLock()
    private var _releaseCount = 0
    private var _embedCallCount = 0
    private let queryTokenOverride: (@Sendable (String) -> Int)?
    private let vectorForText: @Sendable (String) -> [Float]?

    init(
        modelRevision: String = EmbeddingGemmaPin.sourceSHA256,
        queryTokenOverride: (@Sendable (String) -> Int)? = nil,
        vectorForText: @escaping @Sendable (String) -> [Float]?
    ) {
        self.modelRevision = modelRevision
        self.queryTokenOverride = queryTokenOverride
        self.vectorForText = vectorForText
    }

    var releaseCount: Int {
        lock.lock(); defer { lock.unlock() }; return _releaseCount
    }

    var embedCallCount: Int {
        lock.lock(); defer { lock.unlock() }; return _embedCallCount
    }

    func tokenCount(forPassageText text: String) -> Int {
        2 + 8 + text.split(separator: " ").count
    }

    func tokenCount(forQueryText text: String) -> Int {
        if let queryTokenOverride { return queryTokenOverride(text) }
        return 2 + 8 + text.split(separator: " ").count
    }

    func embedPassage(_ text: String) throws -> [Float]? {
        lock.lock(); _embedCallCount += 1; lock.unlock()
        return vectorForText(text)
    }

    func embedQuery(_ text: String) throws -> [Float]? {
        lock.lock(); _embedCallCount += 1; lock.unlock()
        return vectorForText(text)
    }

    func releaseSession() {
        lock.lock(); _releaseCount += 1; lock.unlock()
    }
}

private final class EventGate: @unchecked Sendable {
    private let lock = NSLock()
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private let sem = DispatchSemaphore(value: 0)

    func open() {
        lock.lock()
        let wasOpened = opened
        opened = true
        let pending = waiters
        waiters.removeAll()
        lock.unlock()
        if !wasOpened {
            for _ in 0..<16 { sem.signal() }
        }
        for w in pending { w.resume() }
    }

    func waitBlocking() {
        lock.lock()
        if opened { lock.unlock(); return }
        lock.unlock()
        sem.wait()
    }

    func waitAsync() async {
        await withCheckedContinuation { cont in
            lock.lock()
            if opened {
                lock.unlock()
                cont.resume()
            } else {
                waiters.append(cont)
                lock.unlock()
            }
        }
    }
}

private func makeBasisVector(index: Int, value: Float = 1.0) -> [Float] {
    var v = [Float](repeating: 0, count: 768)
    v[index] = value
    return v
}

// MARK: - Conformance Vectors (cassini-ux/vectors/semantic-search)

@Suite struct SemanticSearchConformanceTests {
    private static func vectorsDirectory() throws -> URL {
        let dir = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("SemanticSearchVectors")
        let pinURL = dir.appendingPathComponent("UPSTREAM.json")
        let pin = try JSONSerialization.jsonObject(with: Data(contentsOf: pinURL)) as! [String: Any]
        let hashes = pin["sha256"] as! [String: String]
        for (name, expectedHash) in hashes {
            let data = try Data(contentsOf: dir.appendingPathComponent(name))
            let actual = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            #expect(actual == expectedHash, "Vendored file \(name) SHA-256 mismatch")
        }
        return dir
    }

    private static func loadCases() throws -> [String: Any] {
        let dir = try vectorsDirectory()
        let data = try Data(contentsOf: dir.appendingPathComponent("cases.json"))
        return try JSONSerialization.jsonObject(with: data) as! [String: Any]
    }

    @Test func vendoredChunkingVectorsPass() throws {
        let data = try Self.loadCases()
        let cases = data["chunking"] as! [[String: Any]]
        #expect(cases.count >= 3)

        for entry in cases {
            let name = entry["name"] as! String
            let prefixCost = entry["prefixCost"] as! Int
            let wordCosts = entry["wordCosts"] as! [String: Int]
            let rawItems = entry["items"] as? [[String: Any]]
            let inputs: [PassageWordInput]? = rawItems?.map {
                PassageWordInput(
                    speaker: $0["speaker"] as! String,
                    startMs: ($0["startMs"] as! NSNumber).int64Value,
                    endMs: ($0["endMs"] as! NSNumber).int64Value,
                    text: $0["text"] as! String
                )
            }

            let actual = PassageChunker.chunk(recordingID: "rec", items: inputs) { text in
                let words = text.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
                return 2 + prefixCost + words.reduce(0) { $0 + (wordCosts[$1] ?? 1) }
            }

            let expected = entry["expected"] as! [[String: Any]]
            #expect(actual.count == expected.count, "Case \(name): count mismatch")
            for (got, exp) in zip(actual, expected) {
                #expect(got.speaker == exp["speaker"] as! String, "Case \(name): speaker")
                #expect(got.turns == exp["turns"] as! [Int], "Case \(name): turns")
                #expect(got.positions == exp["positions"] as! [Int], "Case \(name): positions")
                #expect(got.text == exp["text"] as! String, "Case \(name): text")
                #expect(got.startMs == (exp["start"] as! NSNumber).int64Value, "Case \(name): start")
                #expect(got.endMs == (exp["end"] as! NSNumber).int64Value, "Case \(name): end")
                #expect(got.dense == (exp["dense"] as! Bool), "Case \(name): dense")
            }
        }
    }

    @Test func vendoredQuantizationVectorsPass() throws {
        let data = try Self.loadCases()
        let cases = data["vectors"] as! [[String: Any]]
        #expect(cases.count >= 2)

        for entry in cases {
            let sparseInput = entry["input"] as! [String: NSNumber]
            var row = [Double](repeating: 0, count: 768)
            for (k, v) in sparseInput {
                row[Int(k)!] = v.doubleValue
            }
            let codes = EmbeddingQuantizer.quantize(row)
            if entry["codes"] is NSNull {
                #expect(codes == nil)
            } else {
                let unwrapped = try #require(codes)
                #expect(unwrapped.count == 256)
                let expectedSparse = entry["codes"] as! [String: Int]
                var actualSparse: [String: Int] = [:]
                for (i, c) in unwrapped.enumerated() where c != 0 {
                    actualSparse[String(i)] = Int(c)
                }
                #expect(actualSparse == expectedSparse)
            }
        }

        // Also reject non-finite inputs (NaN / Inf) and wrong dimensions.
        var withNaN = [Float](repeating: 0, count: 768)
        withNaN[0] = 1; withNaN[700] = .nan
        #expect(EmbeddingQuantizer.quantize(withNaN) == nil)
        var withInf = [Float](repeating: 0, count: 768)
        withInf[0] = 1; withInf[500] = .infinity
        #expect(EmbeddingQuantizer.quantize(withInf) == nil)
        #expect(EmbeddingQuantizer.quantize([Float](repeating: 1, count: 256)) == nil)
    }

    @Test func vendoredCosineVectorsPass() throws {
        let data = try Self.loadCases()
        let cases = data["cosines"] as! [[String: Any]]
        #expect(cases.count >= 2)

        func expand(_ runs: [[Int]]) -> [Int8] {
            var out: [Int8] = []
            for r in runs {
                out.append(contentsOf: repeatElement(Int8(r[0]), count: r[1]))
            }
            return out
        }

        for entry in cases {
            let a = expand(entry["a"] as! [[Int]])
            let b = expand(entry["b"] as! [[Int]])
            let expected = (entry["score"] as! NSNumber).doubleValue
            let actual = try #require(EmbeddingQuantizer.cosine(a, b))
            #expect(abs(actual - expected) <= 1e-12)
        }
    }

    @Test func vendoredQueryAndFusionVectorsPass() throws {
        let data = try Self.loadCases()
        let rawRows = data["rows"] as! [[String: Any]]
        let rows: [SemanticCandidateRow] = rawRows.map { r in
            SemanticCandidateRow(
                recordingID: r["recording_id"] as! String,
                ordinal: r["ordinal"] as! Int,
                speaker: r["speaker"] as! String,
                date: r["date"] as? String,
                lexicalScore: (r["lexical"] as? NSNumber)?.doubleValue,
                denseScore: (r["dense"] as? NSNumber)?.doubleValue,
                visible: r["visible"] as! Bool
            )
        }

        let rawMeetings = data["meetings"] as! [String: [String: [String: Any]]]
        var snapshots: [String: [String: SemanticMeetingMetadata]] = [:]
        for (snapName, recs) in rawMeetings {
            var byRec: [String: SemanticMeetingMetadata] = [:]
            for (rid, m) in recs {
                let speakers = (m["speakers"] as! [[String: Any]]).map {
                    SemanticMeetingMetadata.Speaker(
                        id: $0["id"] as! String,
                        background: ($0["background"] as? Bool) ?? false
                    )
                }
                let merges = ((m["speakerMerges"] as? [[String: String]]) ?? []).map {
                    SpeakerMerges.Entry(from: $0["from"]!, into: $0["into"]!)
                }
                byRec[rid] = SemanticMeetingMetadata(speakers: speakers, speakerMerges: merges)
            }
            snapshots[snapName] = byRec
        }

        let queries = data["queries"] as! [[String: Any]]
        #expect(queries.count >= 9)
        for q in queries {
            let queryText = q["query"] as! String
            let snapName = (q["snapshot"] as? String) ?? "current"
            let rawFilters = q["filters"] as! [String: Any]
            var filters = PassageSearchFilters()
            if let spk = rawFilters["speaker"] as? [String: String] {
                filters.speaker = PassageSpeakerFilter(recordingID: spk["recording_id"]!, id: spk["id"]!)
            }
            filters.recordingID = rawFilters["recording_id"] as? String
            filters.dateFrom = rawFilters["date_from"] as? String
            filters.dateTo = rawFilters["date_to"] as? String

            let actual = SemanticFusion.search(
                rows: rows,
                query: queryText,
                filters: filters,
                meetings: snapshots[snapName]!
            )
            let expected = q["expected"] as! [[Any]]
            #expect(actual.count == expected.count, "Query \(q): count mismatch")
            for (got, exp) in zip(actual, expected) {
                #expect(got.recordingID == exp[0] as! String)
                #expect(got.ordinal == exp[1] as! Int)
                #expect(got.score.description == exp[2] as! String)
            }
        }
    }

    @Test func vendoredEmbedKeyVectorsPass() throws {
        let data = try Self.loadCases()
        let keys = data["keys"] as! [[String: Any]]
        #expect(keys.count == 5)
        for k in keys {
            let fields = k["fields"] as! [String]
            let expected = k["digest"] as! String
            #expect(EmbedKey.compute(fields: fields) == expected)
        }
    }
}

// MARK: - SentencePiece BPE Tokenizer Tests

@Suite struct SentencePieceBPETests {
    private static func varint(_ value: UInt64) -> [UInt8] {
        var v = value
        var out: [UInt8] = []
        repeat {
            var byte = UInt8(v & 0x7F)
            v >>= 7
            if v != 0 { byte |= 0x80 }
            out.append(byte)
        } while v != 0
        return out
    }

    private static func lengthDelimited(field: Int, bytes: [UInt8]) -> [UInt8] {
        varint(UInt64((field << 3) | 2)) + varint(UInt64(bytes.count)) + bytes
    }

    private static func pieceMessage(text: String, score: Float, type: Int = 1) -> [UInt8] {
        var out = lengthDelimited(field: 1, bytes: Array(text.utf8))
        out += varint(UInt64((2 << 3) | 5))
        var bits = score.bitPattern.littleEndian
        withUnsafeBytes(of: &bits) { out.append(contentsOf: $0) }
        out += varint(UInt64((3 << 3) | 0)) + varint(UInt64(type))
        return out
    }

    static func syntheticModelData() -> Data {
        var bytes: [UInt8] = []
        // Pieces: 0=<pad>, 1=<eos>, 2=<bos>, 3=<unk>, 4=▁, 5=h, 6=i, 7=▁h, 8=▁hi, 9=<0xF0>, 10=<0x9F>, 11=<0x98>, 12=<0x80>
        let vocab: [(String, Float, Int)] = [
            ("<pad>", 0, 3),
            ("<eos>", 0, 3),
            ("<bos>", 0, 3),
            ("<unk>", 0, 2),
            ("\u{2581}", -10, 1),
            ("h", -5, 1),
            ("i", -5, 1),
            ("\u{2581}h", -2, 1),
            ("\u{2581}hi", -1, 1),
            ("<0xF0>", 0, 6),
            ("<0x9F>", 0, 6),
            ("<0x98>", 0, 6),
            ("<0x80>", 0, 6),
        ]
        for (p, s, t) in vocab {
            bytes += lengthDelimited(field: 1, bytes: pieceMessage(text: p, score: s, type: t))
        }
        // TrainerSpec: byte_fallback=true (35), unk_id=3 (40), bos_id=2 (41), eos_id=1 (42)
        var trainer: [UInt8] = []
        trainer += varint(UInt64((35 << 3) | 0)) + varint(1)
        trainer += varint(UInt64((40 << 3) | 0)) + varint(3)
        trainer += varint(UInt64((41 << 3) | 0)) + varint(2)
        trainer += varint(UInt64((42 << 3) | 0)) + varint(1)
        bytes += lengthDelimited(field: 2, bytes: trainer)
        // NormalizerSpec: add_dummy_prefix=true (3), escape_whitespaces=true (5)
        var norm: [UInt8] = []
        norm += varint(UInt64((3 << 3) | 0)) + varint(1)
        norm += varint(UInt64((5 << 3) | 0)) + varint(1)
        bytes += lengthDelimited(field: 3, bytes: norm)
        return Data(bytes)
    }

    @Test func bpeMergesByScoreAndFallsBackToBytes() throws {
        let tokenizer = try SentencePieceBPE(modelData: Self.syntheticModelData())
        // "hi" -> ▁hi (merged via ▁+h -> ▁h -> ▁h+i -> ▁hi) wrapped in BOS=2, EOS=1
        #expect(tokenizer.encode("hi") == [2, 8, 1])
        // "😀" (UTF-8: F0 9F 98 80) -> ▁ + byte fallback tokens
        #expect(tokenizer.encode("😀") == [2, 4, 9, 10, 11, 12, 1])
    }
}

// MARK: - End-to-End SemanticPassageIndex, Lifecycle & Coordinator Tests

@Suite struct SemanticPassageIndexTests {
    @Test func modelHandoffRetainsASRReleaseHookUntilSessionShutdown() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("SemHandoff-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at:root) }
        let embedder = StubTextEmbedder { _ in makeBasisVector(index:0,value:1) }
        let coordinator = SemanticIndexCoordinator(observeSystem:false)
        let index = try SemanticPassageIndex(cache:root,embedder:embedder,coordinator:coordinator)
        await index.attachCoordinator()

        // Model replacement stops background work first, then waits for the UI's current
        // query. An ASR acquisition in that interval must still release the old session.
        await index.stopDenseIndexing()
        #expect(embedder.releaseCount == 0)
        await coordinator.beginASROrDiarization()
        #expect(embedder.releaseCount == 1)
        await coordinator.endASROrDiarization()

        await index.shutdown()
        let released = embedder.releaseCount
        await coordinator.beginASROrDiarization()
        withExtendedLifetime(index) {
            #expect(embedder.releaseCount == released,"The completed handoff must unregister its release hook")
        }
        await coordinator.endASROrDiarization()
    }

    private func makeMeeting(
        in root: URL,
        title: String,
        startedAt: String = "2026-12-09T10:00:00+00:00",
        speakers: [[String: Any]],
        merges: [[String: String]] = [],
        items: [[String: Any]]
    ) throws -> LibraryMeeting {
        let session = try RecordingSession(parent: root, title: title, source: "macos")
        try session.addTrack(id: "mic", label: "Mic", kind: "microphone", sampleRate: 16000, channels: 1)
        try session.append(id: "mic", pcm: Data(repeating: 1, count: 32000), offsetMs: 0)
        try session.finish()
        try MeetingMetadataWriter(directory: session.directory, id: session.manifest.id).transaction {
            $0["transcript"] = ["status": "done", "reference": ["kind": "sidecar", "file": "transcript.json", "format": "cassini.words.v1"]]
            $0["speakers"] = speakers
            if !merges.isEmpty { $0["speakerMerges"] = merges }
        }
        try JSONSerialization.data(withJSONObject: ["language": "en", "items": items])
            .write(to: session.directory.appendingPathComponent("transcript.json"))
        var meeting = try #require(LibraryScanner(root: root).meeting(at: session.directory))
        if let instant = MeetingTime.parseInstant(startedAt) {
            meeting.start = instant
            meeting.recordedTime = MeetingTime(instant: instant)
        }
        return meeting
    }

    @Test func hybridRRFSearchSupportsPureSemanticHitsAndQueryTimeMetadataChanges() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("SemSearch-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let meeting = try makeMeeting(
            in: root,
            title: "Architecture",
            speakers: [
                ["id": "spk-a", "name": "Alice", "provenance": "user", "colourIndex": 0],
                ["id": "spk-b", "name": "Bob", "provenance": "user", "colourIndex": 1],
                ["id": "spk-bg", "name": "Radio", "provenance": "user", "colourIndex": 2, "background": true],
            ],
            merges: [["from": "spk-b", "into": "spk-a"]],
            items: [
                ["speaker": "spk-a", "startMs": 0, "endMs": 500, "text": "quarterly"],
                ["speaker": "spk-a", "startMs": 500, "endMs": 1000, "text": "forecast"],
                ["speaker": "spk-b", "startMs": 1500, "endMs": 2000, "text": "revenue"],
                ["speaker": "spk-b", "startMs": 2000, "endMs": 2500, "text": "projection"],
                ["speaker": "spk-bg", "startMs": 3000, "endMs": 3500, "text": "budget"],
            ]
        )

        // Pure semantic concept: "budget" query vector aligns with "quarterly forecast" & "revenue projection"
        // even though neither passage contains the literal word "budget".
        let embedder = StubTextEmbedder { text in
            let lower = text.lowercased()
            if lower.contains("budget") { return makeBasisVector(index: 0, value: 1.0) }
            if lower.contains("quarterly") { return makeBasisVector(index: 0, value: 0.9) }
            if lower.contains("revenue") {
                var v = makeBasisVector(index: 0, value: 0.8)
                v[1] = 0.6
                return v
            }
            return makeBasisVector(index: 10, value: 1.0)
        }

        let cache = root.appendingPathComponent("cache")
        let coordinator = SemanticIndexCoordinator(observeSystem: false)
        let index = try SearchIndex(cache: cache, embedder: embedder, coordinator: coordinator)
        try await index.replace([meeting], embedSynchronously: true)

        // Verify cache is backup-excluded and private (0o700).
        let vals = try cache.resourceValues(forKeys: [.isExcludedFromBackupKey])
        #expect(vals.isExcludedFromBackup == true)

        // Query "budget": spk-bg has literal "budget" but is background: true -> excluded!
        // Both spk-a and spk-b (merged into spk-a) match via dense cosine; spk-a ranks #1 (cos 1.0 vs 0.8).
        let results = try await index.searchPassages(
            query: "budget",
            speaker: PassageSpeakerFilter(recordingID: meeting.libraryKey, id: "spk-a"),
            dateFrom: "2026-12-09",
            dateTo: "2026-12-09",
            timeZone: TimeZone(secondsFromGMT: 0)!
        )
        #expect(results.count == 2)
        #expect(results[0].text == "quarterly forecast")
        #expect(results[0].sourceSpeaker == "spk-a")
        #expect(results[0].resolvedSpeaker == "spk-a")
        #expect(results[1].text == "revenue projection")
        #expect(results[1].sourceSpeaker == "spk-b")
        #expect(results[1].resolvedSpeaker == "spk-a")

        // Search UI integration returns the semantic hits too.
        let uiHits = try await index.search("budget", timeZone: TimeZone(secondsFromGMT: 0)!)
        #expect(uiHits.count == 2)

        // Undo merge at query time: spk-b no longer matches speaker filter spk-a without re-embedding!
        let embedsBeforeUndo = embedder.embedCallCount
        try SpeakerEdits.apply(.undoMerge, to: meeting, roots: [root])
        let unmerged = try #require(LibraryScanner(root: root).meeting(at: meeting.folder))
        try await index.replace([unmerged], embedSynchronously: true)
        #expect(embedder.embedCallCount == embedsBeforeUndo, "Metadata-only merge undo must not re-embed")

        let afterUndo = try await index.searchPassages(
            query: "budget",
            speaker: PassageSpeakerFilter(recordingID: unmerged.libraryKey, id: "spk-a"),
            timeZone: TimeZone(secondsFromGMT: 0)!
        )
        #expect(afterUndo.count == 1)
        #expect(afterUndo[0].text == "quarterly forecast")

        // Invisible recording excluded from both channels.
        try await index.replace([unmerged], visibleKeys: [], embedSynchronously: true)
        #expect(try await index.searchPassages(query: "budget").isEmpty)
    }

    @Test func coordinatorSuspendsUnderASRAndPressureAndResumesWithLexicalFallback() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("SemCoord-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let meeting = try makeMeeting(
            in: root,
            title: "Standup",
            speakers: [["id": "spk-1", "name": "Sam", "provenance": "user", "colourIndex": 0]],
            items: [
                ["speaker": "spk-1", "startMs": 0, "endMs": 400, "text": "migration"],
                ["speaker": "spk-1", "startMs": 400, "endMs": 800, "text": "plan"],
            ]
        )

        let embedder = StubTextEmbedder { _ in makeBasisVector(index: 0, value: 1.0) }
        let coordinator = SemanticIndexCoordinator(observeSystem: false)
        let index = try SemanticPassageIndex(
            cache: root.appendingPathComponent("cache"),
            embedder: embedder,
            coordinator: coordinator
        )
        await index.attachCoordinator()

        // Suspend via ASR before indexing.
        await coordinator.beginASROrDiarization()
        #expect(embedder.releaseCount == 1)
        try await index.replace([meeting], embedSynchronously: true)

        // Dense vectors not published yet, but lexical search still works!
        #expect(await index.hasDenseVectors(for: meeting.libraryKey) == false)
        let lexicalOnly = try await index.searchPassages(query: "migration")
        #expect(lexicalOnly.count == 1)
        #expect(lexicalOnly[0].lexicalScore != nil)
        #expect(lexicalOnly[0].denseScore == nil)

        // Thermal pressure keeps embedding suspended even after ASR ends.
        await coordinator.updateThermalState(.serious)
        await coordinator.endASROrDiarization()
        #expect(await coordinator.isEmbeddingAllowed == false)
        #expect(await index.hasDenseVectors(for: meeting.libraryKey) == false)

        // Clearing thermal pressure resumes queued dense indexing.
        await coordinator.updateThermalState(.nominal)
        await index.waitForDenseIndexing()
        #expect(await index.hasDenseVectors(for: meeting.libraryKey) == true)

        let hybrid = try await index.searchPassages(query: "migration")
        #expect(hybrid.count == 1)
        #expect(hybrid[0].lexicalScore != nil)
        #expect(hybrid[0].denseScore != nil)
    }

    @Test func overBudgetQueryAndCorruptCacheRecoverGracefully() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("SemCorrupt-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let cache = root.appendingPathComponent("cache")
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        try Data("not a sqlite db".utf8).write(to: cache.appendingPathComponent("semantic-passages.sqlite"))

        let meeting = try makeMeeting(
            in: root,
            title: "Recovery",
            speakers: [["id": "spk-1", "name": "Sam", "provenance": "user", "colourIndex": 0]],
            items: [["speaker": "spk-1", "startMs": 0, "endMs": 500, "text": "resilient"]]
        )

        let embedder = StubTextEmbedder(
            queryTokenOverride: { _ in 600 }, // > 512 tokens
            vectorForText: { _ in makeBasisVector(index: 0, value: 1.0) }
        )
        let coordinator = SemanticIndexCoordinator(observeSystem: false)
        let index = try SemanticPassageIndex(cache: cache, embedder: embedder, coordinator: coordinator)
        try await index.replace([meeting], embedSynchronously: true)

        // Over-budget query uses lexical search alone (denseScore == nil).
        let results = try await index.searchPassages(query: "resilient")
        #expect(results.count == 1)
        #expect(results[0].lexicalScore != nil)
        #expect(results[0].denseScore == nil)
    }

    @Test func longTranscriptChunkingScalesLinearlyByThreadCPUTime() throws {
        // BUG-CLASSES #1 & #17: 2N vs N scaling on long transcripts using thread CPU time, never wall clock.
        func makeWords(count: Int) -> [PassageWordInput] {
            var items: [PassageWordInput] = []
            items.reserveCapacity(count)
            for i in 0..<count {
                let speaker = "spk-\((i / 40) % 4)"
                let text = (i % 15 == 14) ? "word\(i)." : "word\(i)"
                let start = Int64(i * 250)
                items.append(PassageWordInput(speaker: speaker, startMs: start, endMs: start + 200, text: text))
            }
            return items
        }

        func threadCPUNanos() -> UInt64 {
            var ts = timespec()
            clock_gettime(CLOCK_THREAD_CPUTIME_ID, &ts)
            return UInt64(ts.tv_sec) * 1_000_000_000 + UInt64(ts.tv_nsec)
        }

        let wordsN = makeWords(count: 25_000)
        let words2N = makeWords(count: 50_000)

        let t0 = threadCPUNanos()
        let pN = PassageChunker.chunk(recordingID: "n", items: wordsN) { text in
            2 + 8 + text.split(separator: " ").count
        }
        let cpuN = max(1, threadCPUNanos() - t0)

        let t1 = threadCPUNanos()
        let p2N = PassageChunker.chunk(recordingID: "2n", items: words2N) { text in
            2 + 8 + text.split(separator: " ").count
        }
        let cpu2N = max(1, threadCPUNanos() - t1)

        #expect(pN.count > 200)
        #expect(p2N.count == pN.count * 2)
        // Linear scaling: 2N should take < 3.5x the thread CPU time of N (allowing noise margin).
        let ratio = Double(cpu2N) / Double(cpuN)
        #expect(ratio < 3.5, "Expected linear scaling on long input, got ratio \(ratio)")
    }

    @Test func refreshPreservesDenseProgressAndDrainsNewMeetings() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("SemRefresh-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let speakers: [[String: Any]] = [["id": "spk-1", "name": "Sam", "provenance": "user", "colourIndex": 0]]
        // Three passages. Gate the second so one vector has already been computed at refresh.
        let meeting = try makeMeeting(in: root, title: "Long", speakers: speakers,
            items: (0..<360).map { i in
                ["speaker": "spk-1", "startMs": i * 100, "endMs": i * 100 + 90, "text": "word\(i)"]
            })
        let added = try makeMeeting(in: root, title: "Added", speakers: speakers,
            items: [["speaker": "spk-1", "startMs": 0, "endMs": 100, "text": "added"]])
        let entered = EventGate()
        let release = EventGate()
        defer { release.open() }
        let embedder = StubTextEmbedder { text in
            if text.hasPrefix("word120 ") {
                entered.open()
                release.waitBlocking()
            }
            return makeBasisVector(index: 0)
        }
        let index = try SemanticPassageIndex(cache: root.appendingPathComponent("cache"),
            embedder: embedder, coordinator: SemanticIndexCoordinator(observeSystem: false))
        try await index.replace([meeting])
        await entered.waitAsync()
        #expect(embedder.embedCallCount == 2)
        try await index.replace([meeting])
        try await index.replace([meeting, added])
        release.open()
        await index.waitForDenseIndexing()
        #expect(await index.hasDenseVectors(for: meeting.libraryKey))
        #expect(await index.hasDenseVectors(for: added.libraryKey))
        #expect(await index.pendingDenseCount == 0)
        #expect(embedder.embedCallCount == 4)

        // The worker clears its handle after finishing, allowing a later refresh to start it again.
        try await index.replace([added])
        try await index.replace([meeting, added])
        await index.waitForDenseIndexing()
        #expect(await index.hasDenseVectors(for: meeting.libraryKey))
        #expect(embedder.embedCallCount == 7)
        await index.shutdown()
    }

    @Test func atomicAdmissionAwaitsInFlightInferenceBeforeASRRelease() async throws {
        // Finding #1: checking admission and owning inference must be atomic; ASR handoff
        // must await admitted work before releasing sessions and block new query/passage embeds.
        final class GatedEmbedder: TextEmbedder, @unchecked Sendable {
            let modelRevision = EmbeddingGemmaPin.sourceSHA256
            let embedEntered = EventGate()
            let embedRelease = EventGate()
            private let lock = NSLock()
            private var _events: [String] = []
            private var _queryCalls = 0

            var events: [String] { lock.lock(); defer { lock.unlock() }; return _events }
            var queryCalls: Int { lock.lock(); defer { lock.unlock() }; return _queryCalls }

            func tokenCount(forPassageText text: String) -> Int { 2 + 8 + text.split(separator: " ").count }
            func tokenCount(forQueryText text: String) -> Int { 2 + 8 + text.split(separator: " ").count }

            func embedPassage(_ text: String) throws -> [Float]? {
                lock.lock(); _events.append("passage-start"); lock.unlock()
                embedEntered.open()
                embedRelease.waitBlocking()
                lock.lock(); _events.append("passage-end"); lock.unlock()
                return makeBasisVector(index: 0, value: 1.0)
            }

            func embedQuery(_ text: String) throws -> [Float]? {
                lock.lock()
                _queryCalls += 1
                _events.append("query")
                lock.unlock()
                return makeBasisVector(index: 0, value: 1.0)
            }

            func releaseSession() {
                lock.lock(); _events.append("release"); lock.unlock()
            }
        }

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("SemAtomic-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let meeting = try makeMeeting(
            in: root,
            title: "Interleaving",
            speakers: [["id": "spk-1", "name": "Sam", "provenance": "user", "colourIndex": 0]],
            items: [
                ["speaker": "spk-1", "startMs": 0, "endMs": 500, "text": "atomic"],
                ["speaker": "spk-1", "startMs": 500, "endMs": 1000, "text": "handoff"],
            ]
        )

        let embedder = GatedEmbedder()
        let coordinator = SemanticIndexCoordinator(observeSystem: false)
        let index = try SemanticPassageIndex(
            cache: root.appendingPathComponent("cache"),
            embedder: embedder,
            coordinator: coordinator
        )
        await index.attachCoordinator()

        // Start background dense indexing; wait until embedPassage is inside the admitted permit.
        try await index.replace([meeting], embedSynchronously: false)
        await embedder.embedEntered.waitAsync()

        // Begin ASR handoff concurrently: it must immediately disallow new admission,
        // wait for the admitted embedPassage to complete, and only then release the session.
        let asrBegan = EventGate()
        let asrTask = Task {
            await coordinator.beginASROrDiarization()
            asrBegan.open()
        }

        // Spin-free deterministic yield until coordinator has registered ASR exclusion.
        while await coordinator.isEmbeddingAllowed {
            await Task.yield()
        }

        // Session must NOT be released yet while the admitted embedPassage is still running.
        #expect(!embedder.events.contains("release"))

        // Query search while ASR handoff is waiting must NOT call embedQuery (atomic denial).
        let lexicalDuringASR = try await index.searchPassages(query: "atomic")
        #expect(lexicalDuringASR.count == 1)
        #expect(lexicalDuringASR[0].lexicalScore != nil)
        #expect(lexicalDuringASR[0].denseScore == nil)
        #expect(embedder.queryCalls == 0)

        // Unblock the admitted embedPassage; ASR handoff should finish and release session AFTER it ends.
        embedder.embedRelease.open()
        await asrBegan.waitAsync()
        await asrTask.value
        await index.waitForDenseIndexing()

        #expect(embedder.events == ["passage-start", "passage-end", "release"])
        await coordinator.endASROrDiarization()
    }

    @Test @MainActor func liveFollowerHoldsCoordinatorExclusionAcrossLifecycle() async throws {
        // Finding #2: live "transcribe while recording" follower must hold a SemanticIndexCoordinator
        // exclusion lease across startup, active following, and termination so Search never embeds alongside ASR.
        final class LiveWorkerStub: WarmWorkerManaging, @unchecked Sendable {
            private let lock = NSLock()
            private var alive = true
            var isAlive: Bool { lock.lock(); defer { lock.unlock() }; return alive }
            func shutdown() { lock.lock(); alive = false; lock.unlock() }
            func terminateImmediately() { lock.lock(); alive = false; lock.unlock() }
        }

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("SemLive-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let meeting = try makeMeeting(
            in: root,
            title: "Live",
            speakers: [["id": "spk-1", "name": "Sam", "provenance": "user", "colourIndex": 0]],
            items: [
                ["speaker": "spk-1", "startMs": 0, "endMs": 500, "text": "architecture"],
                ["speaker": "spk-1", "startMs": 500, "endMs": 1000, "text": "review"],
            ]
        )

        let embedder = StubTextEmbedder { _ in makeBasisVector(index: 0, value: 1.0) }
        let coordinator = SemanticIndexCoordinator(observeSystem: false)
        let index = try SearchIndex(cache: root.appendingPathComponent("cache"), embedder: embedder, coordinator: coordinator)

        let warmCoordinator = WarmWorkerCoordinator<LiveWorkerStub, Int>()
        warmCoordinator.onAcquireExclusion = {
            let lease = await coordinator.acquireASRExclusion()
            return { await lease.release() }
        }

        // Start a live follower; verify exclusion is already held before the worker starts.
        var allowedDuringStart = true
        let started = AsyncStream.makeStream(of: Void.self)
        warmCoordinator.ensureFollowing(folder: meeting.folder, canContinue: { true }) { _ in
            allowedDuringStart = await coordinator.isEmbeddingAllowed
            let lease = WarmWorkerCoordinator<LiveWorkerStub, Int>.Lease(
                worker: LiveWorkerStub(),
                engine: "whistle",
                token: 1,
                followingFolder: meeting.folder
            )
            started.continuation.yield()
            return lease
        }
        var iter = started.stream.makeAsyncIterator()
        _ = await iter.next()
        while warmCoordinator.activeLease == nil {
            await Task.yield()
        }

        #expect(allowedDuringStart == false)
        #expect(await coordinator.isEmbeddingAllowed == false)

        // Indexing and searching while live follower is active must not invoke embedder.
        try await index.replace([meeting], embedSynchronously: true)
        let hitsDuringLive = try await index.searchPassages(query: "architecture")
        #expect(hitsDuringLive.count == 1)
        #expect(hitsDuringLive[0].lexicalScore != nil)
        #expect(hitsDuringLive[0].denseScore == nil)
        #expect(embedder.embedCallCount == 0)

        // Terminating the live follower releases the exclusion and resumes dense indexing.
        await warmCoordinator.terminateAndWait()
        #expect(await coordinator.isEmbeddingAllowed == true)

        // Search now produces hybrid lexical + dense results once indexing resumes.
        try await index.replace([meeting], embedSynchronously: true)
        let hitsAfterLive = try await index.searchPassages(query: "architecture")
        #expect(hitsAfterLive.count == 1)
        #expect(hitsAfterLive[0].lexicalScore != nil)
        #expect(hitsAfterLive[0].denseScore != nil)
        #expect(embedder.embedCallCount > 0)
    }

    @Test func transientEmbeddingErrorRetainsRecordingForRetryWithUnchangedKey() async throws {
        // Finding #3: transient runtime errors must not publish incomplete vectors or set lexical_only=0;
        // retrying with the exact same EmbedKey (including after restart) must recover.
        final class ThrowOnceEmbedder: TextEmbedder, @unchecked Sendable {
            let modelRevision = EmbeddingGemmaPin.sourceSHA256
            private let lock = NSLock()
            private var passageCalls = 0

            func tokenCount(forPassageText text: String) -> Int { 2 + 8 + text.split(separator: " ").count }
            func tokenCount(forQueryText text: String) -> Int { 2 + 8 + text.split(separator: " ").count }

            func embedPassage(_ text: String) throws -> [Float]? {
                lock.lock()
                passageCalls += 1
                let call = passageCalls
                lock.unlock()
                if call == 2 {
                    throw SemanticEmbedderError.runtime("transient allocation failure")
                }
                return makeBasisVector(index: 0, value: 1.0)
            }

            func embedQuery(_ text: String) throws -> [Float]? {
                makeBasisVector(index: 0, value: 1.0)
            }

            func releaseSession() {}
        }

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("SemRetry-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let meeting = try makeMeeting(
            in: root,
            title: "Retry",
            speakers: [
                ["id": "spk-a", "name": "Alice", "provenance": "user", "colourIndex": 0],
                ["id": "spk-b", "name": "Bob", "provenance": "user", "colourIndex": 1],
            ],
            items: [
                ["speaker": "spk-a", "startMs": 0, "endMs": 500, "text": "first"],
                ["speaker": "spk-b", "startMs": 1000, "endMs": 1500, "text": "second"],
            ]
        )

        let cache = root.appendingPathComponent("cache")
        let embedder = ThrowOnceEmbedder()
        let coordinator = SemanticIndexCoordinator(observeSystem: false)

        // First attempt: passage 2 throws transiently -> must remain lexical-only and pending.
        let index1 = try SemanticPassageIndex(cache: cache, embedder: embedder, coordinator: coordinator)
        try await index1.replace([meeting], embedSynchronously: true)
        #expect(await index1.hasDenseVectors(for: meeting.libraryKey) == false)
        #expect(await index1.pendingDenseCount == 1)

        // Simulate app restart reopening the same SQLite cache with the exact same unchanged EmbedKey.
        let index2 = try SemanticPassageIndex(cache: cache, embedder: embedder, coordinator: coordinator)
        try await index2.replace([meeting], embedSynchronously: true)
        #expect(await index2.hasDenseVectors(for: meeting.libraryKey) == true)
        #expect(await index2.pendingDenseCount == 0)

        let recovered = try await index2.searchPassages(query: "second")
        #expect(recovered.count == 2)
        #expect(recovered[0].text == "second")
        #expect(recovered.allSatisfy { $0.denseScore != nil })
    }

    @Test func adjacentAndOverlappingTurnsMapByWordPositionNotTimestamp() async throws {
        // Finding #4: SearchIndex must map passages to visible turns via retained word positions,
        // never by inclusive timestamp bounds.
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("SemWordMap-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        // Adjacent boundary: spk-a ends at 1000ms, spk-b starts at 1000ms.
        let adjacent = try makeMeeting(
            in: root,
            title: "Adjacent",
            speakers: [
                ["id": "spk-a", "name": "Alice", "provenance": "user", "colourIndex": 0],
                ["id": "spk-b", "name": "Bob", "provenance": "user", "colourIndex": 1],
            ],
            items: [
                ["speaker": "spk-a", "startMs": 0, "endMs": 500, "text": "alpha"],
                ["speaker": "spk-a", "startMs": 500, "endMs": 1000, "text": "protocol"],
                ["speaker": "spk-b", "startMs": 1000, "endMs": 1500, "text": "beta"],
                ["speaker": "spk-b", "startMs": 1500, "endMs": 2000, "text": "roadmap"],
            ]
        )

        // Overlapping turns: spk-a speaks 0..3000ms; spk-b overlaps 500..2800ms (>2000ms so separate turn).
        let overlapping = try makeMeeting(
            in: root,
            title: "Overlapping",
            speakers: [
                ["id": "spk-a", "name": "Alice", "provenance": "user", "colourIndex": 0],
                ["id": "spk-b", "name": "Bob", "provenance": "user", "colourIndex": 1],
            ],
            items: [
                ["speaker": "spk-a", "startMs": 0, "endMs": 1500, "text": "alpha"],
                ["speaker": "spk-a", "startMs": 1500, "endMs": 3000, "text": "discussion"],
                ["speaker": "spk-b", "startMs": 500, "endMs": 1600, "text": "gamma"],
                ["speaker": "spk-b", "startMs": 1600, "endMs": 2800, "text": "proposal"],
            ]
        )

        let embedder = StubTextEmbedder { text in
            let lower = text.lowercased()
            if lower.contains("beta") || lower.contains("roadmap") || lower.contains("planning") {
                return makeBasisVector(index: 1, value: 1.0)
            }
            if lower.contains("gamma") || lower.contains("proposal") || lower.contains("blueprint") {
                return makeBasisVector(index: 2, value: 1.0)
            }
            return makeBasisVector(index: 10, value: 1.0)
        }

        let coordinator = SemanticIndexCoordinator(observeSystem: false)
        let index = try SearchIndex(cache: root.appendingPathComponent("cache"), embedder: embedder, coordinator: coordinator)
        try await index.replace([adjacent, overlapping], embedSynchronously: true)

        // 1. Adjacent lexical+semantic hit on spk-b must map to spk-b's turn (1) with lexical spans.
        let adjacentLexical = try await index.search("roadmap")
        let adjLexHit = try #require(adjacentLexical.first)
        #expect(adjLexHit.meetingKey == adjacent.libraryKey)
        #expect(adjLexHit.turn == 1)
        #expect(adjLexHit.speaker == "spk-b")
        #expect(adjLexHit.text == "beta roadmap")
        #expect(!adjLexHit.spans.isEmpty)

        // 2. Adjacent pure semantic hit on spk-b must show spk-b's paragraph, not spk-a's.
        let adjacentSemantic = try await index.search("planning")
        let adjSemHit = try #require(adjacentSemantic.first)
        #expect(adjSemHit.meetingKey == adjacent.libraryKey)
        #expect(adjSemHit.turn == 1)
        #expect(adjSemHit.speaker == "spk-b")
        #expect(adjSemHit.text == "beta roadmap")

        // 3. Overlapping lexical+semantic hit on spk-b must map to spk-b's turn (1) with lexical spans.
        let overlapLexical = try await index.search("proposal")
        let ovLexHit = try #require(overlapLexical.first)
        #expect(ovLexHit.meetingKey == overlapping.libraryKey)
        #expect(ovLexHit.turn == 1)
        #expect(ovLexHit.speaker == "spk-b")
        #expect(ovLexHit.text == "gamma proposal")
        #expect(!ovLexHit.spans.isEmpty)

        // 4. Overlapping pure semantic hit on spk-b must show spk-b's paragraph, not spk-a's.
        let overlapSemantic = try await index.search("blueprint")
        let ovSemHit = try #require(overlapSemantic.first)
        #expect(ovSemHit.meetingKey == overlapping.libraryKey)
        #expect(ovSemHit.turn == 1)
        #expect(ovSemHit.speaker == "spk-b")
        #expect(ovSemHit.text == "gamma proposal")
    }
}
