// SPDX-License-Identifier: GPL-3.0-or-later
import XCTest
import Foundation
import CryptoKit
import Darwin
@testable import ZirmetoTranscription
import ZirmetoLibrary
import ZirmetoWhistle

/// Wave 0 shared head-start transcription vector conformance tests (D-1117 / D109 / D111 / D-1122).
final class HeadStartVectorTests: XCTestCase {
    private static func fixtureURL(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/HeadStart/\(name)")
    }

    private static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    func testVendoredHeadStartVectorsMatchPinnedChecksums() throws {
        let sumsText = try String(contentsOf: Self.fixtureURL("SHA256SUMS"), encoding: .utf8)
        var pinned: [String: String] = [:]
        for line in sumsText.split(separator: "\n") {
            let parts = line.split(separator: " ", omittingEmptySubsequences: true)
            if parts.count == 2 {
                pinned[String(parts[1])] = String(parts[0])
            }
        }
        for name in ["desktop-segment-cache-vectors.json", "transcription-mode-vectors.json"] {
            let expected = try XCTUnwrap(pinned[name], "missing SHA256SUMS entry for \(name)")
            let actual = Self.sha256Hex(try Data(contentsOf: Self.fixtureURL(name)))
            XCTAssertEqual(actual, expected, "vendored \(name) checksum mismatch")
        }
    }

    func testTranscriptionModeVectors() throws {
        let data = try Data(contentsOf: Self.fixtureURL("transcription-mode-vectors.json"))
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(TranscriptionMode.defaultMode, .transcribeWhileRecording)
        XCTAssertEqual(root["defaultMode"] as? String, TranscriptionMode.defaultMode.rawValue)
        let cases = try XCTUnwrap(root["cases"] as? [[String: Any]])
        XCTAssertGreaterThanOrEqual(cases.count, 10)

        for item in cases {
            let id = try XCTUnwrap(item["id"] as? String)
            let input = try XCTUnwrap(item["input"] as? [String: Any])
            let expected = try XCTUnwrap(item["expected"] as? [String: Any])

            let rawMode: Any? = input["rawMode"] is NSNull ? nil : input["rawMode"]
            let hasForeground = try XCTUnwrap(input["hasForegroundSavedJob"] as? Bool)
            let manualRequested = try XCTUnwrap(input["manualTranscribeRequested"] as? Bool)
            let supportsPrecompute = try XCTUnwrap(input["platformSupportsPrecompute"] as? Bool)

            let policy = TranscriptionMode.evaluate(
                rawMode: rawMode,
                hasForegroundSavedJob: hasForeground,
                manualTranscribeRequested: manualRequested,
                platformSupportsPrecompute: supportsPrecompute
            )

            XCTAssertEqual(policy.resolvedMode.rawValue, expected["resolvedMode"] as? String, id)
            XCTAssertEqual(policy.fellBackToDefault, expected["fellBackToDefault"] as? Bool, id)
            XCTAssertEqual(policy.spawnWorkerDuringRecording, expected["spawnWorkerDuringRecording"] as? Bool, id)
            XCTAssertEqual(policy.autoEnqueueOnStop, expected["autoEnqueueOnStop"] as? Bool, id)
            XCTAssertEqual(policy.savedTranscriptStateOnStop, expected["savedTranscriptStateOnStop"] as? String, id)
            XCTAssertEqual(policy.enqueueOnManualRequest, expected["enqueueOnManualRequest"] as? Bool, id)
            XCTAssertEqual(policy.preemptActiveFollower, expected["preemptActiveFollower"] as? Bool, id)
        }
    }

    func testDesktopSegmentCacheVectors() throws {
        let data = try Data(contentsOf: Self.fixtureURL("desktop-segment-cache-vectors.json"))
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(root["cacheFormat"] as? String, SegmentRecognitionCache.format)
        let cases = try XCTUnwrap(root["cases"] as? [[String: Any]])
        XCTAssertGreaterThanOrEqual(cases.count, 15)

        for item in cases {
            let id = try XCTUnwrap(item["id"] as? String)
            let cacheDocObj = try XCTUnwrap(item["cacheDocument"])
            let cacheDocData = try JSONSerialization.data(withJSONObject: cacheDocObj)
            let query = try XCTUnwrap(item["query"] as? [String: Any])
            let expected = try XCTUnwrap(item["expected"] as? [String: Any])

            let modelIdentity = try XCTUnwrap(query["modelIdentity"] as? String)
            let pcmSpec = try XCTUnwrap(query["pcmSpec"] as? [String: Any])
            let samples = try expandPCM(pcmSpec)
            let expectedPcmSha = try XCTUnwrap(query["pcmF32Sha256"] as? String)
            let sampleCount = try XCTUnwrap(query["sampleCount"] as? Int)

            let computedPcmSha = try XCTUnwrap(SegmentRecognitionCache.pcmF32Sha256(samples), id)
            XCTAssertEqual(computedPcmSha, expectedPcmSha, "\(id): pcmF32Sha256")

            let lookup = SegmentRecognitionCache.lookup(
                documentData: cacheDocData,
                modelIdentity: modelIdentity,
                pcmF32Sha256: computedPcmSha,
                sampleCount: sampleCount
            )
            XCTAssertEqual(lookup.derivedKey, expected["derivedKey"] as? String, "\(id): derivedKey")
            XCTAssertEqual(lookup.isHit, expected["cacheHit"] as? Bool, "\(id): cacheHit")
            let expectedReason = expected["rejectReason"] as? String
            XCTAssertEqual(lookup.rejectReason?.rawValue, expectedReason, "\(id): rejectReason")

            if let expectedFinalized = expected["finalized"] as? [String: Any] {
                let entry = try XCTUnwrap(lookup.entry, "\(id): expected cache hit")
                let segment = try XCTUnwrap(query["segment"] as? [String: Any])
                let startSample = try XCTUnwrap(segment["startSample"] as? Int)
                let endSample = try XCTUnwrap(segment["endSample"] as? Int)
                let offsetMs = query["offsetMs"] as? Double
                let audioEndMs = (query["audioEndMs"] as? NSNumber)?.int64Value

                // D55 (M9) placement through production MeetingTranscriber.placedStart / sessionMs.
                let offsetsAssumedZero = offsetMs == nil
                let trackFrame = MeetingTranscriber.placedStart(offsetMs: offsetMs)
                let baseMs = MeetingTranscriber.sessionMs(startSample: trackFrame, local: startSample)
                let segmentEndMs = baseMs + Int64(sampleCount) * 1000 / 16000
                let clampEndMs = audioEndMs.map { min(segmentEndMs, $0) } ?? segmentEndMs
                let clampLengthMs = max(0, clampEndMs - baseMs)

                XCTAssertEqual(baseMs, (expectedFinalized["baseMs"] as? NSNumber)?.int64Value, "\(id): baseMs")
                XCTAssertEqual(clampEndMs, (expectedFinalized["clampEndMs"] as? NSNumber)?.int64Value, "\(id): clampEndMs")
                XCTAssertEqual(offsetsAssumedZero, expectedFinalized["offsetsAssumedZero"] as? Bool, "\(id): offsetsAssumedZero")

                // G11 clamping through production MeetingTranscriber.clamped.
                var words = MeetingTranscriber.clamped(entry.relativeWords, startMs: baseMs, lengthMs: clampLengthMs)
                var text = entry.text

                // D63 #3 sessionPresence midpoint filter through production MeetingTranscriber.writes.
                if let presence = query["sessionPresence"] as? [[Int]] {
                    let keptRanges = presence.map { ($0[0] - trackFrame)..<($0[1] - trackFrame) }
                    let filtered = words.filter {
                        MeetingTranscriber.writes(startMs: $0.startMs, endMs: $0.endMs, kept: keptRanges, startSample: trackFrame)
                    }
                    if filtered.count != words.count {
                        text = filtered.map(\.text).joined(separator: " ")
                    }
                    words = filtered
                }

                // R71 noVadWindow energy gate and seam deduplication through production RecognitionFallback.
                if let r71 = query["r71Fallback"] as? [String: Any] {
                    XCTAssertEqual(endSample - startSample, sampleCount, id)
                    words = RecognitionFallback.energetic(words, samples: samples, baseMs: baseMs)
                    let prevRaw = try XCTUnwrap(r71["previousWords"] as? [[String: Any]])
                    let prevWords = try prevRaw.map { w -> RecognitionFallback.Word in
                        RecognitionFallback.Word(
                            text: try XCTUnwrap(w["text"] as? String),
                            startMs: try XCTUnwrap((w["startMs"] as? NSNumber)?.int64Value),
                            endMs: try XCTUnwrap((w["endMs"] as? NSNumber)?.int64Value)
                        )
                    }
                    let overlapMs = try XCTUnwrap((r71["overlapMs"] as? NSNumber)?.int64Value)
                    words = RecognitionFallback.mergeSeam(prevWords, words, windowStartMs: baseMs, overlapMs: overlapMs)
                    text = words.map(\.text).joined(separator: " ")
                }

                XCTAssertEqual(entry.language, expectedFinalized["language"] as? String, "\(id): language")
                XCTAssertEqual(text, expectedFinalized["text"] as? String, "\(id): text")
                let expectedWords = try XCTUnwrap(expectedFinalized["words"] as? [[String: Any]])
                XCTAssertEqual(words.count, expectedWords.count, "\(id): word count")
                for (actualWord, expectedWord) in zip(words, expectedWords) {
                    XCTAssertEqual(actualWord.startMs, (expectedWord["startMs"] as? NSNumber)?.int64Value, "\(id): word startMs")
                    XCTAssertEqual(actualWord.endMs, (expectedWord["endMs"] as? NSNumber)?.int64Value, "\(id): word endMs")
                    XCTAssertEqual(actualWord.text, expectedWord["text"] as? String, "\(id): word text")
                }
            } else {
                XCTAssertNil(lookup.entry, "\(id): expected cache miss/reject")
            }
        }
    }

    func testCacheHashesExactFloatBitsAcrossChunkBoundary() {
        // SHA-256 of 4,095 little-endian 0.25 samples followed by -0, the smallest
        // positive subnormal, and the most negative finite Float.
        var samples = [Float](repeating: 0.25, count: 4095)
        samples.append(contentsOf: [Float(bitPattern: 0x80000000), .leastNonzeroMagnitude, -Float.greatestFiniteMagnitude])
        XCTAssertEqual(
            SegmentRecognitionCache.pcmF32Sha256(samples),
            "e465428514ee5ae5f56289b4e8ac25f97d3a7fcf00f52fdbde4913a036e2f290"
        )
    }

    func testCacheProbeKeepsKeyOnlyForCacheableSamples() throws {
        let model = WhistleAssets.modelIdentity
        var store = SegmentRecognitionCache.Store(modelIdentity: model)
        let samples: [Float] = [0.25, -0.5]
        XCTAssertNil(store.probe(samples: []))
        XCTAssertNil(store.probe(samples: [.infinity]))
        XCTAssertNil(store.probe(samples: [.nan]))
        XCTAssertNil(SegmentRecognitionCache.Store(modelIdentity: "").probe(samples: samples))

        let miss = try XCTUnwrap(store.probe(samples: samples))
        XCTAssertEqual(miss.key, SegmentRecognitionCache.deriveKey(modelIdentity: model, samples: samples))
        XCTAssertNil(miss.entry)
        XCTAssertNil(store.lookup(samples: samples))

        // Treat a mismatched entry as a miss, so fresh recognition can repair it.
        store.insert(key: miss.key, entry: .init(sampleCount: 1, text: "bad", language: "en", relativeWords: []))
        let mismatch = try XCTUnwrap(store.probe(samples: samples))
        XCTAssertEqual(mismatch.key, miss.key)
        XCTAssertNil(mismatch.entry)
        XCTAssertNil(store.lookup(samples: samples))

        let entry = SegmentRecognitionCache.Entry(sampleCount: samples.count, text: "ok", language: "en", relativeWords: [])
        store.insert(key: mismatch.key, entry: entry)
        let hit = try XCTUnwrap(store.probe(samples: samples))
        XCTAssertEqual(hit.key, miss.key)
        XCTAssertEqual(hit.entry, entry)
        XCTAssertEqual(store.lookup(samples: samples)?.entry, entry)
    }

    /// ZIRMETO_BENCHMARK_SEGMENT_CACHE=1 swift test -c release -Xswiftc -DDEBUG --filter testSegmentCacheMissCPU
    /// Both paths use the same zero-copy digest to isolate the cost of deriving the key twice.
    func testSegmentCacheMissCPU() throws {
        guard ProcessInfo.processInfo.environment["ZIRMETO_BENCHMARK_SEGMENT_CACHE"] == "1" else {
            throw XCTSkip("Opt-in segment cache benchmark")
        }
        let store = SegmentRecognitionCache.Store(modelIdentity: WhistleAssets.modelIdentity)
        for seconds in [1, 15] {
            let samples = [Float](repeating: 0.25, count: seconds * 16_000)
            let expected = try XCTUnwrap(store.probe(samples: samples)?.key)
            func timePerMiss(reuse: Bool) -> UInt64 {
                let iterations = 16
                let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
                for _ in 0..<iterations {
                    let key: String?
                    if reuse {
                        key = store.probe(samples: samples)?.key
                    } else {
                        key = store.lookup(samples: samples)?.key
                            ?? SegmentRecognitionCache.deriveKey(modelIdentity: store.modelIdentity, samples: samples)
                    }
                    XCTAssertEqual(key, expected)
                }
                return (clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start) / UInt64(iterations)
            }
            var repeated: [UInt64] = [], reused: [UInt64] = []
            for round in 0..<9 {
                if round.isMultiple(of: 2) { repeated.append(timePerMiss(reuse: false)) }
                reused.append(timePerMiss(reuse: true))
                if !round.isMultiple(of: 2) { repeated.append(timePerMiss(reuse: false)) }
            }
            print("SEGMENT_CACHE_CPU seconds=\(seconds) repeat_ns=\(repeated.sorted()[4]) reuse_ns=\(reused.sorted()[4])")
        }
    }

    func testCacheStoreRejectsSymlinksAndNonFiniteSamplesAndCleansUp() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("zirmeto-cache-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let model = WhistleAssets.modelIdentity
        let samples: [Float] = [0.25, -0.25, 0.5, -0.5]
        XCTAssertNil(SegmentRecognitionCache.pcmF32Sha256([0.1, .nan, 0.2]))
        XCTAssertNil(SegmentRecognitionCache.pcmF32Sha256([0.1, .infinity]))
        XCTAssertNil(SegmentRecognitionCache.pcmF32Sha256([]))

        var store = SegmentRecognitionCache.Store(modelIdentity: model)
        let key = try XCTUnwrap(SegmentRecognitionCache.deriveKey(modelIdentity: model, samples: samples))
        let entry = try XCTUnwrap(SegmentRecognitionCache.entry(
            from: WhistleTranscript(text: "hello", language: "en", words: [.init(word: "hello", start: 0.1, end: 0.4, probability: 1)]),
            sampleCount: samples.count
        ))
        store.insert(key: key, entry: entry)
        try store.saveAtomically(to: dir)

        let loaded = SegmentRecognitionCache.Store.load(directory: dir, modelIdentity: model)
        XCTAssertEqual(loaded.lookup(samples: samples)?.entry, entry)

        // Model switch ignores previous cache cleanly.
        let otherModel = SegmentRecognitionCache.Store.load(directory: dir, modelIdentity: "parakeet-ultra-0.6b-int8-v2@deadbeef")
        XCTAssertEqual(otherModel.count, 0)

        // Remove cleans up regular cache file.
        SegmentRecognitionCache.Store.remove(in: dir)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent(SegmentRecognitionCache.filename).path))

        // Symlink at `.recognition-cache.json` is never followed on read or write.
        let decoy = dir.appendingPathComponent("decoy.json")
        try store.encodedData().write(to: decoy)
        try FileManager.default.createSymbolicLink(at: dir.appendingPathComponent(SegmentRecognitionCache.filename), withDestinationURL: decoy)
        let symlinkLoad = SegmentRecognitionCache.Store.load(directory: dir, modelIdentity: model)
        XCTAssertEqual(symlinkLoad.count, 0)
    }

    private typealias Cache = SegmentRecognitionCache
    private let cacheModel = "test-live-v2"
    private let cacheEntry = Cache.Entry(
        sampleCount: 16000, text: "hello world", language: "en", relativeWords: [
            .init(startMs: 120, endMs: 350, text: "hello"),
            .init(startMs: 400, endMs: 910, text: "world")
        ]
    )

    private func cacheDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func cacheKey(_ index: Int) -> String {
        String(format: "%064llx", UInt64(index))
    }

    func testIncrementalCacheWritesOnlyOneSnapshotAndLinearBytes() throws {
        let dir = try cacheDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        var store = Cache.Store(modelIdentity: cacheModel)
        let empty = try store.encodedData().count
        var first = 0
        for n in 1...1000 {
            store.record(key: cacheKey(n), entry: cacheEntry, in: dir)
            if n == 1 { first = store.bytesWritten }
            if [100, 500, 1000].contains(n) {
                let snapshot = try Data(contentsOf: dir.appendingPathComponent(Cache.filename))
                let journal = try Data(contentsOf: dir.appendingPathComponent(Cache.journalFilename))
                XCTAssertEqual(snapshot.count, first)
                XCTAssertEqual(store.snapshotEncodes, 1)
                XCTAssertEqual(store.bytesWritten, snapshot.count + journal.count)
                XCTAssertLessThanOrEqual(store.bytesWritten, first * n)
                XCTAssertEqual(Cache.Store.load(directory: dir, modelIdentity: cacheModel).count, n)
                // Fixed-width entries add one comma after the first. Reproduce the old
                // counting sink's total without doing half a million encodes in CI.
                let previousBytes = n * (empty - 1) + (first - empty + 1) * (n * (n + 1) / 2)
                XCTAssertGreaterThan(previousBytes, store.bytesWritten * (n / 3))
                print("cache n=\(n) before=\(previousBytes) bytes/\(n) snapshots after=\(store.bytesWritten) bytes/\(store.snapshotEncodes) snapshot")
            }
        }
    }

    func testCacheReplaysOnlyCompleteFramesAndRepairsTheTailOnAMiss() throws {
        let dir = try cacheDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let snapshot = dir.appendingPathComponent(Cache.filename)
        let journal = dir.appendingPathComponent(Cache.journalFilename)
        var store = Cache.Store(modelIdentity: cacheModel)
        // A pre-upgrade v2 file can seed a fresh journal.
        store.insert(key: cacheKey(1), entry: cacheEntry)
        try store.saveAtomically(to: dir)
        let original = try Data(contentsOf: snapshot)
        store = Cache.Store.load(directory: dir, modelIdentity: cacheModel)
        store.record(key: cacheKey(2), entry: cacheEntry, in: dir)
        let first = try Data(contentsOf: journal)
        store = Cache.Store.load(directory: dir, modelIdentity: cacheModel)
        store.record(key: cacheKey(3), entry: cacheEntry, in: dir)
        XCTAssertEqual(try Data(contentsOf: snapshot), original)
        let complete = try Data(contentsOf: journal)
        XCTAssertEqual(Cache.Store.load(directory: dir, modelIdentity: cacheModel).count, 3)
        XCTAssertEqual(Cache.Store.load(directory: dir, modelIdentity: "other").count, 0)
        for file in [snapshot, journal] {
            let permissions = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber
            XCTAssertEqual(permissions?.intValue, 0o600)
        }
        var corrupt = complete
        corrupt[corrupt.count - 1] ^= 0x80
        for partial in [corrupt, first + Data([1]), complete.dropLast(1), first + Data(repeating: 255, count: 40)] {
            try partial.write(to: journal)
            XCTAssertEqual(Cache.Store.load(directory: dir, modelIdentity: cacheModel).count, 2)
        }
        var recovered = Cache.Store.load(directory: dir, modelIdentity: cacheModel)
        recovered.record(key: cacheKey(4), entry: cacheEntry, in: dir)
        XCTAssertEqual(recovered.snapshotEncodes, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: journal.path))
        recovered.record(key: cacheKey(5), entry: cacheEntry, in: dir)
        XCTAssertEqual(Cache.Store.load(directory: dir, modelIdentity: cacheModel).count, 4)
        // Crash between installing the new snapshot and removing the old journal.
        try complete.write(to: journal)
        XCTAssertEqual(Cache.Store.load(directory: dir, modelIdentity: cacheModel).count, 3)
        Cache.Store.remove(in: dir)
        XCTAssertFalse(FileManager.default.fileExists(atPath: snapshot.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: journal.path))
    }

    func testCacheRejectsLinksAndStopsAfterAFailedWrite() throws {
        let dir = try cacheDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fm = FileManager.default
        let decoy = dir.appendingPathComponent("unrelated")
        let journal = dir.appendingPathComponent(Cache.journalFilename)
        let snapshot = dir.appendingPathComponent(Cache.filename)
        let original = Data("untouched".utf8)
        try original.write(to: decoy)
        for hardLink in [false, true] {
            var store = Cache.Store(modelIdentity: cacheModel)
            store.record(key: cacheKey(1), entry: cacheEntry, in: dir)
            store.record(key: cacheKey(2), entry: cacheEntry, in: dir)
            try fm.removeItem(at: journal)
            if hardLink {
                try fm.linkItem(at: decoy, to: journal)
            } else {
                try fm.createSymbolicLink(at: journal, withDestinationURL: decoy)
            }
            store.record(key: cacheKey(3), entry: cacheEntry, in: dir)
            XCTAssertEqual(store.count, 2)
            XCTAssertEqual(Cache.Store.load(directory: dir, modelIdentity: cacheModel).count, 1)
            Cache.Store.remove(in: dir)
            XCTAssertEqual(try Data(contentsOf: decoy), original)
            try fm.removeItem(at: journal)
        }
        try fm.createSymbolicLink(at: snapshot, withDestinationURL: decoy)
        var unavailable = Cache.Store(modelIdentity: cacheModel)
        for i in 1...100 { unavailable.record(key: cacheKey(i), entry: cacheEntry, in: dir) }
        XCTAssertEqual(unavailable.snapshotEncodes, 1)
        XCTAssertEqual(unavailable.bytesWritten, 0)
        XCTAssertEqual(unavailable.count, 0)
        XCTAssertEqual(try Data(contentsOf: decoy), original)
    }

    func testFailedRepairLeavesBothPriorFilesAlone() throws {
        let dir = try cacheDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let snapshot = dir.appendingPathComponent(Cache.filename)
        let journal = dir.appendingPathComponent(Cache.journalFilename)
        var store = Cache.Store(modelIdentity: cacheModel)
        for i in 1...3 { store.record(key: cacheKey(i), entry: cacheEntry, in: dir) }
        let original = try Data(contentsOf: snapshot)
        let torn = try Data(contentsOf: journal).dropLast()
        try torn.write(to: journal)
        var recovering = Cache.Store.load(directory: dir, modelIdentity: cacheModel)
        XCTAssertEqual(recovering.count, 2)
        // A second link makes replacement unsafe, independently of the test user's privileges.
        let link = dir.appendingPathComponent("second-link")
        try FileManager.default.linkItem(at: snapshot, to: link)
        recovering.record(key: cacheKey(4), entry: cacheEntry, in: dir)
        recovering.record(key: cacheKey(5), entry: cacheEntry, in: dir)
        XCTAssertEqual(recovering.snapshotEncodes, 1)
        XCTAssertEqual(recovering.count, 2)
        XCTAssertEqual(try Data(contentsOf: snapshot), original)
        XCTAssertEqual(try Data(contentsOf: journal), torn)
        try FileManager.default.removeItem(at: link)
        XCTAssertEqual(Cache.Store.load(directory: dir, modelIdentity: cacheModel).count, 2)
    }

    func testCacheRejectsInvalidOrOversizedEntriesAndBoundsCombinedFiles() throws {
        let dir = try cacheDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        var store = Cache.Store(modelIdentity: cacheModel)
        store.record(key: "bad", entry: cacheEntry, in: dir)
        let invalid = Cache.Entry(sampleCount: -1, text: "bad", language: "und", relativeWords: [])
        store.record(key: cacheKey(1), entry: invalid, in: dir)
        XCTAssertEqual(store.count, 0)
        store.record(key: cacheKey(1), entry: cacheEntry, in: dir)
        store.record(key: cacheKey(2), entry: cacheEntry, in: dir)
        let used = store.bytesWritten
        let large = Cache.Entry(sampleCount: 16000, text: String(repeating: "x", count: Cache.maxCacheFileBytes - used),
                                language: "en", relativeWords: [])
        for i in 3...100 { store.record(key: cacheKey(i), entry: large, in: dir) }
        XCTAssertEqual(store.count, 2)
        XCTAssertEqual(store.snapshotEncodes, 1)
        XCTAssertEqual(store.bytesWritten, used)
        let size = try Data(contentsOf: dir.appendingPathComponent(Cache.filename)).count
        let handle = try FileHandle(forWritingTo: dir.appendingPathComponent(Cache.journalFilename))
        try handle.truncate(atOffset: UInt64(Cache.maxCacheFileBytes - size + 1))
        try handle.close()
        XCTAssertEqual(Cache.Store.load(directory: dir, modelIdentity: cacheModel).count, 1)
    }

    private func expandPCM(_ spec: [String: Any]) throws -> [Float] {
        let encoding = try XCTUnwrap(spec["encoding"] as? String)
        if encoding == "f32le-patterns" {
            let patterns = try XCTUnwrap(spec["patterns"] as? [[String: Any]])
            var out: [Float] = []
            for p in patterns {
                let values = try XCTUnwrap(p["values"] as? [Double]).map { Float($0) }
                let repeatCount = try XCTUnwrap(p["repeat"] as? Int)
                for _ in 0..<repeatCount { out.append(contentsOf: values) }
            }
            return out
        } else if encoding == "f32le-base64" {
            let b64 = try XCTUnwrap(spec["base64"] as? String)
            let bytes = try XCTUnwrap(Data(base64Encoded: b64))
            XCTAssertEqual(bytes.count % 4, 0)
            return bytes.withUnsafeBytes { raw in
                stride(from: 0, to: bytes.count, by: 4).map {
                    Float(bitPattern: UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: $0, as: UInt32.self)))
                }
            }
        }
        XCTFail("unsupported pcmSpec encoding: \(encoding)")
        return []
    }
}
