// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Darwin
import SQLite3
import ZirmetoLibrary
import ZirmetoKit

/// Result returned by `search_passages(query, speaker?, date_from?, date_to?, recording_id?)`.
public struct PassageSearchResult: Sendable, Equatable {
    public let recordingID: String
    public let ordinal: Int
    /// Original speaker ID anchored to `cassini.words.v1`.
    public let sourceSpeaker: String
    /// Current speaker ID after replaying D24 `speakerMerges`.
    public let resolvedSpeaker: String
    public let turns: [Int]
    public let positions: [Int]
    public let text: String
    public let startMs: Int64
    public let endMs: Int64
    public let score: ExactRational
    public let lexicalScore: Double?
    public let denseScore: Double?

    public init(
        recordingID: String,
        ordinal: Int,
        sourceSpeaker: String,
        resolvedSpeaker: String,
        turns: [Int],
        positions: [Int],
        text: String,
        startMs: Int64,
        endMs: Int64,
        score: ExactRational,
        lexicalScore: Double?,
        denseScore: Double?
    ) {
        self.recordingID = recordingID
        self.ordinal = ordinal
        self.sourceSpeaker = sourceSpeaker
        self.resolvedSpeaker = resolvedSpeaker
        self.turns = turns
        self.positions = positions
        self.text = text
        self.startMs = startMs
        self.endMs = endMs
        self.score = score
        self.lexicalScore = lexicalScore
        self.denseScore = denseScore
    }
}

/// Coordinates embedding inference with ASR/diarization and system memory/thermal pressure (D119).
///
/// - Serializes the embedding session with ASR and diarization: atomically admits inference work,
///   awaits any already-admitted inference before releasing sessions on ASR/pressure handoff,
///   and blocks new inference while ASR or pressure is active.
/// - Suspends embedding under memory pressure or `.serious`/`.critical` thermal states.
/// - Resumes queued embedding work only after pressure clears.
public actor SemanticIndexCoordinator {
    public static let shared = SemanticIndexCoordinator(observeSystem: true)

    /// Idempotent exclusion lease held by an ASR/diarization worker (saved or live).
    /// Releases automatically if dropped without an explicit `await release()`.
    public final class ExclusionLease: @unchecked Sendable {
        private let coordinator: SemanticIndexCoordinator
        private let lock = NSLock()
        private var released = false

        fileprivate init(coordinator: SemanticIndexCoordinator) {
            self.coordinator = coordinator
        }

        private func takeRelease() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            let shouldRelease = !released
            released = true
            return shouldRelease
        }

        deinit {
            if takeRelease() {
                let coordinator = self.coordinator
                Task { await coordinator.endASROrDiarization() }
            }
        }

        public func release() async {
            if takeRelease() {
                await coordinator.endASROrDiarization()
            }
        }
    }

    private var asrActiveCount = 0
    private var memoryPressure = false
    private var thermalState: ProcessInfo.ThermalState
    private var activeInferenceIDs: Set<UUID> = []
    private var drainWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseHandlers: [UUID: @Sendable () -> Void] = [:]
    private var resumeHandlers: [UUID: @Sendable () async -> Void] = [:]
    private let memorySource: DispatchSourceMemoryPressure?
    private nonisolated(unsafe) var thermalObserver: NSObjectProtocol?

    public init(observeSystem: Bool = false) {
        self.thermalState = observeSystem ? ProcessInfo.processInfo.thermalState : .nominal
        if observeSystem {
            let source = DispatchSource.makeMemoryPressureSource(
                eventMask: [.normal, .warning, .critical],
                queue: DispatchQueue.global(qos: .utility)
            )
            self.memorySource = source
            source.setEventHandler { [weak self] in
                guard let coordinator = self else { return }
                let event = source.data
                let pressured = event.contains(.warning) || event.contains(.critical)
                Task { await coordinator.updateMemoryPressure(pressured) }
            }
            source.resume()
            self.thermalObserver = NotificationCenter.default.addObserver(
                forName: ProcessInfo.thermalStateDidChangeNotification,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                guard let coordinator = self else { return }
                let state = ProcessInfo.processInfo.thermalState
                Task { await coordinator.updateThermalState(state) }
            }
        } else {
            self.memorySource = nil
            self.thermalObserver = nil
        }
    }

    deinit {
        memorySource?.cancel()
        if let thermalObserver {
            NotificationCenter.default.removeObserver(thermalObserver)
        }
    }

    public var isEmbeddingAllowed: Bool {
        asrActiveCount == 0
            && !memoryPressure
            && thermalState != .serious
            && thermalState != .critical
    }

    @discardableResult
    public func register(
        onRelease: @escaping @Sendable () -> Void,
        onResume: @escaping @Sendable () async -> Void = {}
    ) -> UUID {
        let id = UUID()
        releaseHandlers[id] = onRelease
        resumeHandlers[id] = onResume
        return id
    }

    public func unregister(_ id: UUID) {
        releaseHandlers.removeValue(forKey: id)
        resumeHandlers.removeValue(forKey: id)
    }

    /// Atomically checks admission and registers an active inference permit.
    /// Returns `nil` when ASR/diarization or system pressure disallows embedding.
    private func acquireInferencePermit() -> UUID? {
        guard isEmbeddingAllowed else { return nil }
        let id = UUID()
        activeInferenceIDs.insert(id)
        return id
    }

    private func finishInferencePermit(_ id: UUID) {
        guard activeInferenceIDs.remove(id) != nil else { return }
        if activeInferenceIDs.isEmpty {
            let waiters = drainWaiters
            drainWaiters.removeAll()
            for waiter in waiters {
                waiter.resume()
            }
        }
    }

    private func waitForActiveInferencesToDrain() async {
        while !activeInferenceIDs.isEmpty {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                drainWaiters.append(continuation)
            }
        }
    }

    /// Runs `work` under an atomically admitted inference lease on a non-cooperative
    /// background queue, guaranteeing that ASR/diarization and pressure handoffs await
    /// completion before releasing sessions. Returns `nil` without invoking `work` if
    /// embedding is currently disallowed.
    public nonisolated func withEmbeddingPermit<T: Sendable>(
        _ work: @escaping @Sendable () throws -> T
    ) async throws -> T? {
        guard let permit = await acquireInferencePermit() else { return nil }
        do {
            let result: T = try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    do {
                        continuation.resume(returning: try work())
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
            await finishInferencePermit(permit)
            return result
        } catch {
            await finishInferencePermit(permit)
            throw error
        }
    }

    /// Acquires an idempotent exclusion lease for ASR/diarization, awaiting any
    /// admitted embedding inference and releasing embedding sessions before returning.
    public func acquireASRExclusion() async -> ExclusionLease {
        await beginASROrDiarization()
        return ExclusionLease(coordinator: self)
    }

    /// Call before ASR or diarization begins; blocks new embedding admission, awaits any
    /// already-admitted embedding inference, and then releases embedding sessions.
    public func beginASROrDiarization() async {
        asrActiveCount += 1
        await waitForActiveInferencesToDrain()
        if !isEmbeddingAllowed {
            releaseAllSessions()
        }
    }

    /// Call when ASR or diarization finishes.
    public func endASROrDiarization() async {
        asrActiveCount = max(0, asrActiveCount - 1)
        if isEmbeddingAllowed {
            await notifyResume()
        }
    }

    public func updateMemoryPressure(_ active: Bool) async {
        let wasAllowed = isEmbeddingAllowed
        memoryPressure = active
        if active {
            await waitForActiveInferencesToDrain()
            if !isEmbeddingAllowed {
                releaseAllSessions()
            }
        } else if !wasAllowed && isEmbeddingAllowed {
            await notifyResume()
        }
    }

    public func updateThermalState(_ state: ProcessInfo.ThermalState) async {
        let wasAllowed = isEmbeddingAllowed
        thermalState = state
        if state == .serious || state == .critical {
            await waitForActiveInferencesToDrain()
            if !isEmbeddingAllowed {
                releaseAllSessions()
            }
        } else if !wasAllowed && isEmbeddingAllowed {
            await notifyResume()
        }
    }

    private func releaseAllSessions() {
        for handler in releaseHandlers.values {
            handler()
        }
    }

    private func notifyResume() async {
        let handlers = Array(resumeHandlers.values)
        for handler in handlers {
            await handler()
        }
    }
}

/// D119 derived local semantic passage index (`turn-1` + 256d MRL int8 + SQLite FTS5 Hybrid RRF `k=60`).
///
/// Never writes into `.meeting` bundles or `.opus` payloads; stores derived state in a private,
/// backup-excluded local cache directory.
public actor SemanticPassageIndex {
    private static let lexicalOnlyRevision = "lexical-only"

    private let database: SemanticPassageDatabase
    private let embedder: (any TextEmbedder)?
    private let coordinator: SemanticIndexCoordinator
    private let libraryID: String
    private var coordinatorToken: UUID?

    private struct CachedMeetingState {
        let meeting: LibraryMeeting
        let visible: Bool
        let embedKey: String
        let payloadSHA256: String
    }

    private struct StoredPassage {
        let recordingID: String
        let ordinal: Int
        let speaker: String
        let turns: [Int]
        let positions: [Int]
        let text: String
        let startMs: Int64
        let endMs: Int64
        let denseEligible: Bool
        var vector: [Int8]?
    }

    private var states: [String: CachedMeetingState] = [:]
    private var passagesByRecording: [String: [StoredPassage]] = [:]
    private var pendingDenseRecordings: Set<String> = []
    private var denseTask: Task<Void, Never>?
    private var stopped = false

    public init(
        cache: URL,
        libraryID: String = "default",
        embedder: (any TextEmbedder)? = nil,
        coordinator: SemanticIndexCoordinator = .shared
    ) throws {
        self.database = try SemanticPassageDatabase(cache: cache)
        self.libraryID = libraryID
        self.embedder = embedder
        self.coordinator = coordinator
    }

    deinit {
        denseTask?.cancel()
        if let embedder {
            embedder.releaseSession()
        }
    }

    /// Registers release/resume hooks with the coordinator so ASR/diarization and pressure
    /// events immediately release the ORT session and resume queued indexing when clear.
    public func attachCoordinator() async {
        guard !stopped, coordinatorToken == nil else { return }
        let embedderRef = embedder
        coordinatorToken = await coordinator.register(
            onRelease: {
                embedderRef?.releaseSession()
            },
            onResume: { [weak self] in
                await self?.resumePendingDenseIndexing()
            }
        )
    }

    public func detachCoordinator() async {
        if let token = coordinatorToken {
            await coordinator.unregister(token)
            coordinatorToken = nil
        }
    }

    /// Finish a handoff after the owner has drained foreground queries. Release the session
    /// before removing model files or opening a new index on this cache.
    public func shutdown() async {
        await stopDenseIndexing()
        embedder?.releaseSession()
        await detachCoordinator()
    }

    /// Begin a handoff while preserving ASR release hooks until `shutdown()`.
    public func stopDenseIndexing() async {
        stopped = true
        // Keep the release hook registered while the caller drains foreground queries.
        // ASR may acquire exclusion during that handoff and must release this session too.
        denseTask?.cancel()
        await denseTask?.value
        denseTask = nil
    }

    /// Updates the index from a read-only Library snapshot.
    ///
    /// Lexical passages are published atomically before returning so lexical-only search works
    /// immediately during download, rebuild, or suspended inference. If `embedSynchronously` is
    /// true (useful for deterministic tests), dense vectors are computed before returning;
    /// otherwise dense embedding runs off-actor in the background when allowed by `coordinator`.
    public func replace(
        _ meetings: [LibraryMeeting],
        visibleKeys: Set<String>? = nil,
        embedSynchronously: Bool = false
    ) async throws {
        let modelRevision = embedder?.modelRevision ?? Self.lexicalOnlyRevision
        let incomingKeys = Set(meetings.map(\.libraryKey))
        let removedKeys = Set(states.keys).subtracting(incomingKeys)

        try database.execute("BEGIN IMMEDIATE")
        do {
            for removed in removedKeys {
                try database.removeRecording(libraryID: libraryID, recordingID: removed)
                states.removeValue(forKey: removed)
                passagesByRecording.removeValue(forKey: removed)
                pendingDenseRecordings.remove(removed)
            }

            for meeting in meetings {
                let rid = meeting.libraryKey
                let visible = visibleKeys?.contains(rid) ?? true
                let rawItems = meeting.writtenTranscriptItems
                let payloadHash = EmbedKey.payloadSHA256(for: rawItems)
                let embedKey = EmbedKey.compute(payloadSHA256: payloadHash, modelRevision: modelRevision)

                let existingKey = try database.embedKey(libraryID: libraryID, recordingID: rid)
                let existingLexicalOnly = try database.isLexicalOnly(libraryID: libraryID, recordingID: rid)

                if existingKey == embedKey {
                    // Metadata (speaker merges, background flags, date, visibility) updates in memory
                    // without rebuilding cached passages or vectors.
                    states[rid] = CachedMeetingState(
                        meeting: meeting,
                        visible: visible,
                        embedKey: embedKey,
                        payloadSHA256: payloadHash
                    )
                    if passagesByRecording[rid] == nil {
                        passagesByRecording[rid] = try loadPassagesFromDB(recordingID: rid)
                    }
                    if embedder != nil && existingLexicalOnly {
                        pendingDenseRecordings.insert(rid)
                    }
                    continue
                }

                // Key changed or new recording: atomically replace old generation with lexical-only rows
                // so a prior generation is never served while rebuilding.
                let tokenCounter: (String) -> Int = { [embedder] text in
                    if let embedder {
                        return embedder.tokenCount(forPassageText: text)
                    }
                    // Conservative lexical-only fallback when no tokenizer is installed.
                    return 2 + 8 + text.split(separator: " ").count
                }
                let passages = PassageChunker.chunk(recordingID: rid, items: rawItems, tokenCount: tokenCounter)
                try database.replaceRecordingLexical(
                    libraryID: libraryID,
                    recordingID: rid,
                    embedKey: embedKey,
                    passages: passages
                )
                states[rid] = CachedMeetingState(
                    meeting: meeting,
                    visible: visible,
                    embedKey: embedKey,
                    payloadSHA256: payloadHash
                )
                passagesByRecording[rid] = passages.map {
                    StoredPassage(
                        recordingID: rid,
                        ordinal: $0.ordinal,
                        speaker: $0.speaker,
                        turns: $0.turns,
                        positions: $0.positions,
                        text: $0.text,
                        startMs: $0.startMs,
                        endMs: $0.endMs,
                        denseEligible: $0.dense,
                        vector: nil
                    )
                }
                if embedder != nil {
                    pendingDenseRecordings.insert(rid)
                } else {
                    pendingDenseRecordings.remove(rid)
                }
            }
            try database.execute("COMMIT")
        } catch {
            try? database.execute("ROLLBACK")
            throw error
        }

        if embedder != nil && !pendingDenseRecordings.isEmpty {
            if embedSynchronously {
                await embedPendingRecordings()
            } else {
                schedulePendingDenseIndexing()
            }
        }
    }

    /// Resumes any queued dense embedding work after pressure or ASR clears, rechecking `EmbedKey`.
    public func resumePendingDenseIndexing() async {
        guard embedder != nil, !pendingDenseRecordings.isEmpty else { return }
        schedulePendingDenseIndexing()
    }

    /// Waits for any in-flight background dense indexing task to settle.
    public func waitForDenseIndexing() async {
        await denseTask?.value
    }

    /// `search_passages(query, speaker?, date_from?, date_to?, recording_id?)` (D119).
    public func searchPassages(
        query: String,
        speaker: PassageSpeakerFilter? = nil,
        dateFrom: String? = nil,
        dateTo: String? = nil,
        recordingID: String? = nil,
        limit: Int? = nil,
        timeZone: TimeZone = .current
    ) async throws -> [PassageSearchResult] {
        let trimmed = PassageChunker.trimASCIIWhitespace(query)
        guard !trimmed.isEmpty else { return [] }
        if let dateFrom, let dateTo, dateFrom > dateTo { return [] }

        let filters = PassageSearchFilters(
            speaker: speaker,
            dateFrom: dateFrom,
            dateTo: dateTo,
            recordingID: recordingID
        )

        // Build current metadata snapshots for query-time D24 merge replay and background exclusion.
        var meetingMetadata: [String: SemanticMeetingMetadata] = [:]
        var datesByRecording: [String: String?] = [:]
        var resolvedMaps: [String: [String: String]] = [:]
        meetingMetadata.reserveCapacity(states.count)
        for (rid, state) in states {
            let meta = Self.meetingMetadata(for: state.meeting)
            meetingMetadata[rid] = meta
            resolvedMaps[rid] = SemanticFusion.resolveSpeakers(meta)
            datesByRecording[rid] = Self.localISODate(for: state.meeting, timeZone: timeZone)
        }

        // 1. Lexical FTS5 scores (larger = more relevant; SQLite bm25 is negative for better matches).
        let lexicalScores = try database.lexicalScores(libraryID: libraryID, query: trimmed)

        // 2. Dense query embedding (atomically admitted by coordinator, and <= 512 tokens).
        var queryCodes: [Int8]? = nil
        if let embedder,
           embedder.tokenCount(forQueryText: trimmed) <= EmbeddingGemmaPin.maxTokens {
            if let maybeRaw = try? await coordinator.withEmbeddingPermit({
                try embedder.embedQuery(trimmed)
            }), let raw = maybeRaw {
                queryCodes = EmbeddingQuantizer.quantize(raw)
            }
        }

        // 3. Assemble candidate rows and compute brute-force SIMD cosine over stored 256d int8 codes.
        struct PassageKey: Hashable {
            let recordingID: String
            let ordinal: Int
        }
        var rows: [SemanticCandidateRow] = []
        var lookup: [PassageKey: StoredPassage] = [:]
        var lexMap: [PassageKey: Double] = [:]
        var denseMap: [PassageKey: Double] = [:]

        for (rid, passages) in passagesByRecording {
            guard let state = states[rid] else { continue }
            let dateStr = datesByRecording[rid] ?? nil
            for passage in passages {
                let key = PassageKey(recordingID: rid, ordinal: passage.ordinal)
                let lex = lexicalScores[SemanticPassageDatabase.PassageID(recordingID: rid, ordinal: passage.ordinal)]
                var dense: Double? = nil
                if let qCodes = queryCodes, let pVec = passage.vector {
                    dense = EmbeddingQuantizer.cosine(qCodes, pVec)
                }
                if lex != nil || dense != nil {
                    rows.append(SemanticCandidateRow(
                        recordingID: rid,
                        ordinal: passage.ordinal,
                        speaker: passage.speaker,
                        date: dateStr,
                        lexicalScore: lex,
                        denseScore: dense,
                        visible: state.visible
                    ))
                    lookup[key] = passage
                    if let lex { lexMap[key] = lex }
                    if let dense { denseMap[key] = dense }
                }
            }
        }

        let fused = SemanticFusion.search(
            rows: rows,
            query: trimmed,
            filters: filters,
            meetings: meetingMetadata,
            limit: limit
        )

        return fused.compactMap { match in
            let key = PassageKey(recordingID: match.recordingID, ordinal: match.ordinal)
            guard let passage = lookup[key] else { return nil }
            let resolved = resolvedMaps[match.recordingID]?[passage.speaker] ?? passage.speaker
            return PassageSearchResult(
                recordingID: match.recordingID,
                ordinal: match.ordinal,
                sourceSpeaker: passage.speaker,
                resolvedSpeaker: resolved,
                turns: passage.turns,
                positions: passage.positions,
                text: passage.text,
                startMs: passage.startMs,
                endMs: passage.endMs,
                score: match.score,
                lexicalScore: lexMap[key],
                denseScore: denseMap[key]
            )
        }
    }

    /// Number of recordings currently awaiting dense vector generation.
    public var pendingDenseCount: Int { pendingDenseRecordings.count }

    /// Returns whether the recording has published dense vectors for its current `EmbedKey`.
    public func hasDenseVectors(for recordingID: String) -> Bool {
        guard let passages = passagesByRecording[recordingID] else { return false }
        let eligible = passages.filter(\.denseEligible)
        guard !eligible.isEmpty else { return true }
        return eligible.allSatisfy { $0.vector != nil }
    }

    // MARK: - Background dense indexing

    private func schedulePendingDenseIndexing() {
        guard !stopped, denseTask == nil else { return }
        denseTask = Task(priority: .utility) { [weak self] in
            await self?.runPendingDenseIndexing()
        }
    }

    private func runPendingDenseIndexing() async {
        defer { denseTask = nil }
        await embedPendingRecordings()
    }

    private func embedPendingRecordings() async {
        guard !stopped, let embedder else { return }
        // Refreshes can enqueue or replace meetings while inference is off-actor. Drain the
        // current queue without restarting work already admitted for an unchanged EmbedKey.
        // Failed recordings wait for an explicit retry, avoiding a busy loop on runtime/I/O errors.
        var failedRecordings: Set<String> = []
        while true {
            let targets = pendingDenseRecordings.subtracting(failedRecordings)
                .sorted(by: SemanticFusion.recordingIDPrecedes)
            guard !targets.isEmpty else { return }
            for rid in targets {
                guard !Task.isCancelled else { return }
                guard await coordinator.isEmbeddingAllowed else {
                    return
                }
                guard let state = states[rid], let passages = passagesByRecording[rid] else {
                    pendingDenseRecordings.remove(rid)
                    continue
                }
                let expectedKey = state.embedKey
                let workItems: [(ordinal: Int, text: String)] = passages
                    .filter(\.denseEligible)
                    .map { ($0.ordinal, $0.text) }

                var computed: [Int: [Int8]] = [:]
                computed.reserveCapacity(workItems.count)

                var interrupted = false
                var transientFailure = false
                for item in workItems {
                    if Task.isCancelled {
                        interrupted = true
                        break
                    }
                    // Recheck that the recording still exists with the same EmbedKey before each embed.
                    guard states[rid]?.embedKey == expectedKey else {
                        interrupted = true
                        break
                    }
                    do {
                        guard let maybeRaw = try await coordinator.withEmbeddingPermit({
                            try embedder.embedPassage(item.text)
                        }) else {
                            // Disallowed by coordinator (ASR/diarization or system pressure).
                            interrupted = true
                            break
                        }
                        if Task.isCancelled {
                            interrupted = true
                            break
                        }
                        if let raw = maybeRaw, let codes = EmbeddingQuantizer.quantize(raw) {
                            computed[item.ordinal] = codes
                        }
                        // When maybeRaw == nil or quantize(raw) == nil, this passage is deliberately
                        // excluded from dense scoring (over-budget or non-finite/zero-norm); continue.
                    } catch {
                        // Transient runtime/allocation error: never publish partial vectors or mark
                        // lexical_only = 0; retain this recording in pendingDenseRecordings for retry.
                        transientFailure = true
                        break
                    }
                }

                if transientFailure {
                    failedRecordings.insert(rid)
                    continue
                }

                if interrupted {
                    if states[rid]?.embedKey != expectedKey {
                        // Key changed mid-build; leave pending if still queued for new key.
                        continue
                    }
                    return
                }

                // Atomically publish complete vectors only if the recording still exists with the same key.
                guard !Task.isCancelled, states[rid]?.embedKey == expectedKey else { continue }
                do {
                    let published = try database.publishVectorsAtomically(
                        libraryID: libraryID,
                        recordingID: rid,
                        expectedEmbedKey: expectedKey,
                        vectors: computed
                    )
                    if published, var updated = passagesByRecording[rid] {
                        for i in updated.indices {
                            updated[i].vector = computed[updated[i].ordinal]
                        }
                        passagesByRecording[rid] = updated
                        pendingDenseRecordings.remove(rid)
                    } else {
                        failedRecordings.insert(rid)
                    }
                } catch {
                    // Keep lexical-only rows intact and leave recording pending for retry.
                    failedRecordings.insert(rid)
                    continue
                }
            }
        }
    }

    private func loadPassagesFromDB(recordingID: String) throws -> [StoredPassage] {
        try database.loadPassages(libraryID: libraryID, recordingID: recordingID).map { row in
            StoredPassage(
                recordingID: recordingID,
                ordinal: row.ordinal,
                speaker: row.speaker,
                turns: row.turns,
                positions: row.positions,
                text: row.text,
                startMs: row.startMs,
                endMs: row.endMs,
                denseEligible: row.denseEligible,
                vector: row.vector
            )
        }
    }

    // MARK: - Meeting metadata helpers

    private static func meetingMetadata(for meeting: LibraryMeeting) -> SemanticMeetingMetadata {
        var speakers = meeting.speakers.map {
            SemanticMeetingMetadata.Speaker(id: $0.id, background: $0.background)
        }
        var known = Set(speakers.map(\.id))
        // `meeting.mergedInto` holds D24-resolved final targets for merged-away IDs that
        // `LibraryScanner` may have omitted from `meeting.speakers`. Include them so
        // `SemanticFusion.resolveSpeakers` preserves every valid merge link.
        var merges: [SpeakerMerges.Entry] = []
        for (from, into) in meeting.mergedInto.sorted(by: { $0.key < $1.key }) {
            if known.insert(from).inserted {
                speakers.append(SemanticMeetingMetadata.Speaker(id: from, background: false))
            }
            if known.insert(into).inserted {
                speakers.append(SemanticMeetingMetadata.Speaker(id: into, background: false))
            }
            merges.append(SpeakerMerges.Entry(from: from, into: into))
        }
        return SemanticMeetingMetadata(speakers: speakers, speakerMerges: merges)
    }

    private static func localISODate(for meeting: LibraryMeeting, timeZone: TimeZone) -> String? {
        guard let time = meeting.meetingTime else { return nil }
        if let local = time.localComponents, let y = local.year, let m = local.month, let d = local.day {
            return String(format: "%04d-%02d-%02d", y, m, d)
        }
        guard let instant = time.instant else { return nil }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        let comps = cal.dateComponents([.year, .month, .day], from: instant)
        guard let y = comps.year, let m = comps.month, let d = comps.day else { return nil }
        return String(format: "%04d-%02d-%02d", y, m, d)
    }
}

// MARK: - Private SQLite FTS5 + Vector Cache

private enum SemanticDatabaseError: Error {
    case sqlite(Int32)
}

private final class SemanticPassageDatabase: @unchecked Sendable {
    private static let schemaVersion: Int32 = 1

    struct PassageID: Hashable {
        let recordingID: String
        let ordinal: Int
    }

    struct LoadedPassage {
        let ordinal: Int
        let speaker: String
        let turns: [Int]
        let positions: [Int]
        let text: String
        let startMs: Int64
        let endMs: Int64
        let denseEligible: Bool
        let vector: [Int8]?
    }

    let handle: OpaquePointer

    init(cache: URL) throws {
        try FileManager.default.createDirectory(
            at: cache,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        var info = stat()
        guard lstat(cache.path, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFDIR,
              info.st_uid == getuid()
        else { throw POSIXError(.EACCES) }
        guard chmod(cache.path, 0o700) == 0 else { throw POSIXError(.EACCES) }

        // Exclude derived semantic cache from backups (D119).
        var mutableCache = cache
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? mutableCache.setResourceValues(values)

        guard let canonical = realpath(cache.path, nil) else { throw POSIXError(.ENOENT) }
        let path = String(cString: canonical) + "/semantic-passages.sqlite"
        free(canonical)

        var existing = stat()
        if lstat(path, &existing) == 0 {
            guard (existing.st_mode & S_IFMT) == S_IFREG,
                  existing.st_uid == getuid(),
                  existing.st_nlink == 1
            else { throw POSIXError(.EACCES) }
        } else if errno != ENOENT {
            throw POSIXError(.EIO)
        }

        do {
            handle = try Self.connect(path)
        } catch SemanticDatabaseError.sqlite(let code) where [SQLITE_CORRUPT, SQLITE_NOTADB].contains(code & 0xFF) {
            try Self.removeDatabaseFiles(path)
            handle = try Self.connect(path)
        }
    }

    deinit {
        sqlite3_close(handle)
    }

    private static func removeDatabaseFiles(_ path: String) throws {
        for name in [path, path + "-journal", path + "-wal", path + "-shm"] {
            var file = stat()
            if lstat(name, &file) == 0 {
                guard (file.st_mode & S_IFMT) == S_IFREG,
                      file.st_uid == getuid(),
                      file.st_nlink == 1
                else { throw POSIXError(.EACCES) }
                guard unlink(name) == 0 else { throw POSIXError(.EIO) }
            } else if errno != ENOENT {
                throw POSIXError(.EIO)
            }
        }
    }

    private static func connect(_ path: String) throws -> OpaquePointer {
        var db: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX | SQLITE_OPEN_NOFOLLOW
        let result = sqlite3_open_v2(path, &db, flags, nil)
        guard result == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            throw SemanticDatabaseError.sqlite(result)
        }
        _ = chmod(path, 0o600)
        var dbURL = URL(fileURLWithPath: path)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? dbURL.setResourceValues(values)

        sqlite3_busy_timeout(db, 2000)

        let pragmas = """
        PRAGMA journal_mode=DELETE;
        PRAGMA synchronous=NORMAL;
        PRAGMA secure_delete=ON;
        PRAGMA trusted_schema=OFF;
        PRAGMA temp_store=MEMORY;
        """
        let pragmaCode = sqlite3_exec(db, pragmas, nil, nil, nil)
        guard pragmaCode == SQLITE_OK else {
            sqlite3_close(db)
            throw SemanticDatabaseError.sqlite(pragmaCode)
        }

        // Check schema version; rebuild tables if mismatched.
        var version: Int32 = 0
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "PRAGMA user_version", -1, &stmt, nil) == SQLITE_OK, let stmt {
            if sqlite3_step(stmt) == SQLITE_ROW {
                version = sqlite3_column_int(stmt, 0)
            }
            sqlite3_finalize(stmt)
        }

        if version != schemaVersion {
            let resetSQL = """
            DROP TABLE IF EXISTS passages_fts;
            DROP TABLE IF EXISTS passages;
            DROP TABLE IF EXISTS recording_state;
            CREATE TABLE recording_state (
                library_id TEXT NOT NULL,
                recording_id TEXT NOT NULL,
                embed_key TEXT NOT NULL,
                lexical_only INTEGER NOT NULL,
                PRIMARY KEY (library_id, recording_id)
            );
            CREATE TABLE passages (
                library_id TEXT NOT NULL,
                recording_id TEXT NOT NULL,
                ordinal INTEGER NOT NULL,
                speaker TEXT NOT NULL,
                turns TEXT NOT NULL,
                positions TEXT NOT NULL,
                text TEXT NOT NULL,
                start_ms INTEGER NOT NULL,
                end_ms INTEGER NOT NULL,
                dense_eligible INTEGER NOT NULL,
                vector BLOB,
                PRIMARY KEY (library_id, recording_id, ordinal)
            );
            CREATE VIRTUAL TABLE passages_fts USING fts5(
                text,
                library_id UNINDEXED,
                recording_id UNINDEXED,
                ordinal UNINDEXED,
                tokenize='unicode61 remove_diacritics 2'
            );
            PRAGMA user_version = \(schemaVersion);
            """
            let code = sqlite3_exec(db, resetSQL, nil, nil, nil)
            guard code == SQLITE_OK else {
                sqlite3_close(db)
                throw SemanticDatabaseError.sqlite(code)
            }
        }
        return db
    }

    func execute(_ sql: String) throws {
        let code = sqlite3_exec(handle, sql, nil, nil, nil)
        guard code == SQLITE_OK else { throw SemanticDatabaseError.sqlite(code) }
    }

    func embedKey(libraryID: String, recordingID: String) throws -> String? {
        let s = try Statement(db: handle, sql: "SELECT embed_key FROM recording_state WHERE library_id = ? AND recording_id = ?")
        try s.bindText(1, libraryID)
        try s.bindText(2, recordingID)
        guard try s.step() else { return nil }
        return s.text(0)
    }

    func isLexicalOnly(libraryID: String, recordingID: String) throws -> Bool {
        let s = try Statement(db: handle, sql: "SELECT lexical_only FROM recording_state WHERE library_id = ? AND recording_id = ?")
        try s.bindText(1, libraryID)
        try s.bindText(2, recordingID)
        guard try s.step() else { return true }
        return s.int64(0) != 0
    }

    func removeRecording(libraryID: String, recordingID: String) throws {
        for sql in [
            "DELETE FROM passages_fts WHERE library_id = ? AND recording_id = ?",
            "DELETE FROM passages WHERE library_id = ? AND recording_id = ?",
            "DELETE FROM recording_state WHERE library_id = ? AND recording_id = ?",
        ] {
            let s = try Statement(db: handle, sql: sql)
            try s.bindText(1, libraryID)
            try s.bindText(2, recordingID)
            _ = try s.step()
        }
    }

    func replaceRecordingLexical(
        libraryID: String,
        recordingID: String,
        embedKey: String,
        passages: [SemanticPassage]
    ) throws {
        try removeRecording(libraryID: libraryID, recordingID: recordingID)

        let stateStmt = try Statement(
            db: handle,
            sql: "INSERT INTO recording_state(library_id, recording_id, embed_key, lexical_only) VALUES(?,?,?,1)"
        )
        try stateStmt.bindText(1, libraryID)
        try stateStmt.bindText(2, recordingID)
        try stateStmt.bindText(3, embedKey)
        _ = try stateStmt.step()

        let insertPassage = try Statement(
            db: handle,
            sql: """
            INSERT INTO passages(library_id, recording_id, ordinal, speaker, turns, positions, text, start_ms, end_ms, dense_eligible, vector)
            VALUES(?,?,?,?,?,?,?,?,?,?,NULL)
            """
        )
        let insertFTS = try Statement(
            db: handle,
            sql: "INSERT INTO passages_fts(text, library_id, recording_id, ordinal) VALUES(?,?,?,?)"
        )

        for p in passages {
            insertPassage.reset()
            try insertPassage.bindText(1, libraryID)
            try insertPassage.bindText(2, recordingID)
            try insertPassage.bindInt64(3, Int64(p.ordinal))
            try insertPassage.bindText(4, p.speaker)
            try insertPassage.bindText(5, p.turns.map(String.init).joined(separator: ","))
            try insertPassage.bindText(6, p.positions.map(String.init).joined(separator: ","))
            try insertPassage.bindText(7, p.text)
            try insertPassage.bindInt64(8, p.startMs)
            try insertPassage.bindInt64(9, p.endMs)
            try insertPassage.bindInt64(10, p.dense ? 1 : 0)
            _ = try insertPassage.step()

            insertFTS.reset()
            try insertFTS.bindText(1, p.text)
            try insertFTS.bindText(2, libraryID)
            try insertFTS.bindText(3, recordingID)
            try insertFTS.bindInt64(4, Int64(p.ordinal))
            _ = try insertFTS.step()
        }
    }

    func publishVectorsAtomically(
        libraryID: String,
        recordingID: String,
        expectedEmbedKey: String,
        vectors: [Int: [Int8]]
    ) throws -> Bool {
        try execute("BEGIN IMMEDIATE")
        do {
            guard try embedKey(libraryID: libraryID, recordingID: recordingID) == expectedEmbedKey else {
                try execute("ROLLBACK")
                return false
            }
            let updateVec = try Statement(
                db: handle,
                sql: "UPDATE passages SET vector = ? WHERE library_id = ? AND recording_id = ? AND ordinal = ?"
            )
            for (ordinal, codes) in vectors {
                guard codes.count == EmbeddingQuantizer.mrlDimension else { continue }
                updateVec.reset()
                try updateVec.bindInt8Blob(1, codes)
                try updateVec.bindText(2, libraryID)
                try updateVec.bindText(3, recordingID)
                try updateVec.bindInt64(4, Int64(ordinal))
                _ = try updateVec.step()
            }
            let markDone = try Statement(
                db: handle,
                sql: "UPDATE recording_state SET lexical_only = 0 WHERE library_id = ? AND recording_id = ? AND embed_key = ?"
            )
            try markDone.bindText(1, libraryID)
            try markDone.bindText(2, recordingID)
            try markDone.bindText(3, expectedEmbedKey)
            _ = try markDone.step()
            try execute("COMMIT")
            return true
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    func loadPassages(libraryID: String, recordingID: String) throws -> [LoadedPassage] {
        let s = try Statement(
            db: handle,
            sql: """
            SELECT ordinal, speaker, turns, positions, text, start_ms, end_ms, dense_eligible, vector
            FROM passages
            WHERE library_id = ? AND recording_id = ?
            ORDER BY ordinal ASC
            """
        )
        try s.bindText(1, libraryID)
        try s.bindText(2, recordingID)
        var result: [LoadedPassage] = []
        while try s.step() {
            let turns = s.text(2).split(separator: ",").compactMap { Int($0) }
            let positions = s.text(3).split(separator: ",").compactMap { Int($0) }
            result.append(LoadedPassage(
                ordinal: Int(s.int64(0)),
                speaker: s.text(1),
                turns: turns,
                positions: positions,
                text: s.text(4),
                startMs: s.int64(5),
                endMs: s.int64(6),
                denseEligible: s.int64(7) != 0,
                vector: s.int8Blob(8)
            ))
        }
        return result
    }

    func lexicalScores(libraryID: String, query: String) throws -> [PassageID: Double] {
        guard let ftsQuery = Self.buildFTS5Query(query) else { return [:] }
        let s = try Statement(
            db: handle,
            sql: """
            SELECT recording_id, ordinal, -bm25(passages_fts)
            FROM passages_fts
            WHERE passages_fts MATCH ? AND library_id = ?
            """
        )
        try s.bindText(1, ftsQuery)
        try s.bindText(2, libraryID)
        var scores: [PassageID: Double] = [:]
        while try s.step() {
            let rid = s.text(0)
            let ord = Int(s.int64(1))
            let score = s.double(2)
            scores[PassageID(recordingID: rid, ordinal: ord)] = score
        }
        return scores
    }

    /// Builds a safe FTS5 MATCH expression by quoting each non-empty word token and joining with OR
    /// so user punctuation/operators cannot trigger FTS5 syntax errors while BM25 ranks multi-term
    /// matches highest.
    private static func buildFTS5Query(_ raw: String) -> String? {
        let cleaned = raw.replacingOccurrences(of: "\0", with: " ")
        var terms: [String] = []
        var current = ""
        for scalar in cleaned.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                current.unicodeScalars.append(scalar)
            } else if !current.isEmpty {
                terms.append(current)
                current.removeAll(keepingCapacity: true)
            }
        }
        if !current.isEmpty { terms.append(current) }
        guard !terms.isEmpty else { return nil }
        return terms.map { "\"" + $0.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }.joined(separator: " OR ")
    }

    private final class Statement {
        let handle: OpaquePointer
        private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

        init(db: OpaquePointer, sql: String) throws {
            var stmt: OpaquePointer?
            let code = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
            guard code == SQLITE_OK, let stmt else { throw SemanticDatabaseError.sqlite(code) }
            self.handle = stmt
        }

        deinit {
            sqlite3_finalize(handle)
        }

        func reset() {
            sqlite3_reset(handle)
            sqlite3_clear_bindings(handle)
        }

        func bindText(_ index: Int32, _ value: String) throws {
            let data = Array(value.utf8CString)
            let code = data.withUnsafeBufferPointer {
                sqlite3_bind_text(handle, index, $0.baseAddress, Int32(data.count - 1), Self.transient)
            }
            guard code == SQLITE_OK else { throw SemanticDatabaseError.sqlite(code) }
        }

        func bindInt64(_ index: Int32, _ value: Int64) throws {
            let code = sqlite3_bind_int64(handle, index, value)
            guard code == SQLITE_OK else { throw SemanticDatabaseError.sqlite(code) }
        }

        func bindInt8Blob(_ index: Int32, _ value: [Int8]) throws {
            let code = value.withUnsafeBytes { raw in
                sqlite3_bind_blob(handle, index, raw.baseAddress, Int32(raw.count), Self.transient)
            }
            guard code == SQLITE_OK else { throw SemanticDatabaseError.sqlite(code) }
        }

        func step() throws -> Bool {
            let code = sqlite3_step(handle)
            guard code == SQLITE_ROW || code == SQLITE_DONE else {
                throw SemanticDatabaseError.sqlite(code)
            }
            return code == SQLITE_ROW
        }

        func text(_ col: Int32) -> String {
            guard let ptr = sqlite3_column_text(handle, col) else { return "" }
            return String(decoding: UnsafeBufferPointer(start: ptr, count: Int(sqlite3_column_bytes(handle, col))), as: UTF8.self)
        }

        func int64(_ col: Int32) -> Int64 {
            sqlite3_column_int64(handle, col)
        }

        func double(_ col: Int32) -> Double {
            sqlite3_column_double(handle, col)
        }

        func int8Blob(_ col: Int32) -> [Int8]? {
            guard sqlite3_column_type(handle, col) == SQLITE_BLOB,
                  let ptr = sqlite3_column_blob(handle, col)
            else { return nil }
            let count = Int(sqlite3_column_bytes(handle, col))
            guard count == EmbeddingQuantizer.mrlDimension else { return nil }
            let typed = ptr.assumingMemoryBound(to: Int8.self)
            return Array(UnsafeBufferPointer(start: typed, count: count))
        }
    }
}
