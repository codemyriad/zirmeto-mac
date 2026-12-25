// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Observation
import ZirmetoTranscription

/// Coalesced `@MainActor` feed bridging off-main `WarmSpeechWorker` live-segment
/// (`followSegment`) and retroactive speaker-relabel (`followSpeakerUpdate`) events
/// to SwiftUI views without per-segment UI churn or main-actor filesystem/snapshot work
/// (BUG-CLASSES #1, #2, D118 / D-1369 / D130).
@MainActor @Observable final class LiveTranscriptFeed {
    static let shared = LiveTranscriptFeed()

    private(set) var snapshotsByKey: [String: LiveTranscriptSnapshot] = [:]
    private(set) var revisionsByKey: [String: UInt64] = [:]
    private(set) var revision: UInt64 = 0

    private final class WeakFeed: @unchecked Sendable {
        weak var value: LiveTranscriptFeed?
    }

    /// In-memory cache mapping `folder.standardizedFileURL.path` -> canonical `realpath` key,
    /// populated off-main so rendering and clears avoid synchronous filesystem I/O.
    @ObservationIgnored private var canonicalKeyCache: [String: String] = [:]
    @ObservationIgnored private nonisolated let publisher: LiveTranscriptPublisher
    @ObservationIgnored private let weakFeed: WeakFeed

    init() {
        let weakFeed = WeakFeed()
        self.weakFeed = weakFeed
        self.publisher = LiveTranscriptPublisher { publications in
            await MainActor.run {
                weakFeed.value?.apply(publications)
            }
        }
        weakFeed.value = self
    }

    nonisolated static func canonicalPath(_ folder: URL) -> String {
        if let resolved = realpath(folder.path, nil) {
            defer { free(resolved) }
            return String(cString: resolved)
        }
        return folder.standardizedFileURL.path
    }

    /// Resolves `folder` to its canonical key off the main actor once and caches it.
    func resolveCanonicalKey(for folder: URL) async -> String {
        let standardized = folder.standardizedFileURL.path
        if let cached = canonicalKeyCache[standardized] {
            return cached
        }
        let resolved = await Task.detached(priority: .userInitiated) {
            Self.canonicalPath(folder)
        }.value
        canonicalKeyCache[standardized] = resolved
        return resolved
    }

    /// Pure in-memory lookup of an already-cached canonical key (zero filesystem I/O).
    func cachedCanonicalKey(for folder: URL) -> String? {
        canonicalKeyCache[folder.standardizedFileURL.path]
    }

    /// Pure in-memory snapshot lookup using a pre-resolved canonical folder key.
    func snapshot(forCanonicalKey key: String?) -> LiveTranscriptSnapshot {
        guard let key else { return .empty }
        return snapshotsByKey[key] ?? .empty
    }

    /// Pure in-memory per-recording revision lookup using a pre-resolved canonical folder key.
    func revision(forCanonicalKey key: String?) -> UInt64 {
        guard let key else { return 0 }
        return revisionsByKey[key] ?? 0
    }

    /// Parses and stores an unsolicited `followSegment` or `followSpeakerUpdate` JSON line
    /// off the main actor, assembling immutable snapshots off-main with revision protection.
    nonisolated func ingest(eventData: Data, for canonicalFolderPath: String) {
        publisher.ingest(eventData: eventData, for: canonicalFolderPath)
    }

    private func apply(_ publications: [LiveTranscriptPublisher.Publication]) {
        var didChange = false
        for publication in publications {
            guard publisher.isCurrent(publication) else { continue }
            let path = publication.folderPath
            if publication.snapshot.isEmpty {
                snapshotsByKey.removeValue(forKey: path)
            } else {
                snapshotsByKey[path] = publication.snapshot
            }
            revisionsByKey[path] = publication.folderGeneration
            didChange = true
        }
        if didChange {
            revision &+= 1
        }
    }

    func clear(folder: URL) {
        let standardized = folder.standardizedFileURL.path
        if let cached = canonicalKeyCache[standardized] {
            clear(canonicalPath: cached)
            return
        }
        // Clear any standardized-key entry immediately without blocking on `realpath`,
        // then also resolve off-main in case the folder was ingested under a symlinked realpath.
        clear(canonicalPath: standardized)
        Task.detached(priority: .userInitiated) { [weak self] in
            let resolved = Self.canonicalPath(folder)
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.canonicalKeyCache[standardized] = resolved
                if resolved != standardized {
                    self.clear(canonicalPath: resolved)
                }
            }
        }
    }

    func clear(canonicalPath path: String) {
        publisher.clear(folderPath: path)
        let hadSnapshot = snapshotsByKey.removeValue(forKey: path) != nil
        let hadRevision = revisionsByKey[path] != nil
        if hadSnapshot || hadRevision {
            revisionsByKey[path, default: 0] &+= 1
            revision &+= 1
        }
    }

    func clearAll() {
        publisher.clearAll()
        snapshotsByKey.removeAll()
        revisionsByKey.removeAll()
        revision &+= 1
    }

    #if DEBUG
    func seedForScreenshot(folder: URL, segments: [LiveTranscriptSegment], speakers: [LiveSpeakerInfo] = []) {
        let standardized = folder.standardizedFileURL.path
        let path = canonicalKeyCache[standardized] ?? Self.canonicalPath(folder)
        canonicalKeyCache[standardized] = path
        let snapshot = publisher.seed(folderPath: path, segments: segments, speakers: speakers)
        snapshotsByKey[path] = snapshot
        revisionsByKey[path, default: 0] &+= 1
        revision &+= 1
    }
    #endif
}
