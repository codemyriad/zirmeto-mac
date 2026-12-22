// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Observation
import ZirmetoTranscription

/// Coalesced `@MainActor` feed bridging off-main `WarmSpeechWorker` live-segment
/// (`followSegment`) and retroactive speaker-relabel (`followSpeakerUpdate`) events
/// to SwiftUI views without per-segment UI churn (BUG-CLASSES #2, D118 / D-1369).
@MainActor @Observable final class LiveTranscriptFeed {
    static let shared = LiveTranscriptFeed()

    private final class PendingState: @unchecked Sendable {
        private let lock = NSLock()
        private var folders = Set<String>()
        private var scheduled = false

        func markDirty(_ path: String) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            folders.insert(path)
            if scheduled { return false }
            scheduled = true
            return true
        }

        func drain() -> Set<String> {
            lock.lock()
            defer { lock.unlock() }
            let result = folders
            folders.removeAll()
            scheduled = false
            return result
        }

        func remove(_ path: String) {
            lock.lock()
            folders.remove(path)
            lock.unlock()
        }

        func removeAll() {
            lock.lock()
            folders.removeAll()
            lock.unlock()
        }
    }

    private(set) var snapshots: [String: [LiveTranscriptSegment]] = [:]
    private(set) var speakersByFolder: [String: [String: LiveSpeakerInfo]] = [:]
    private(set) var revision: Int = 0

    @ObservationIgnored private nonisolated let store = LiveTranscriptStore()
    @ObservationIgnored private nonisolated let pending = PendingState()

    init() {}

    nonisolated static func canonicalPath(_ folder: URL) -> String {
        if let resolved = realpath(folder.path, nil) {
            defer { free(resolved) }
            return String(cString: resolved)
        }
        return folder.standardizedFileURL.path
    }

    func segments(for folder: URL) -> [LiveTranscriptSegment] {
        snapshots[Self.canonicalPath(folder)] ?? []
    }

    func speakers(for folder: URL) -> [String: LiveSpeakerInfo] {
        speakersByFolder[Self.canonicalPath(folder)] ?? [:]
    }

    /// Parses and stores an unsolicited `followSegment` or `followSpeakerUpdate` JSON line
    /// off the main actor, coalescing UI publication to at most one bounded main-actor snapshot per burst.
    nonisolated func ingest(eventData: Data, for canonicalFolderPath: String) {
        struct EventKind: Decodable { let event: String }
        guard let kind = try? JSONDecoder().decode(EventKind.self, from: eventData) else { return }

        var changed = false
        if kind.event == LiveSegmentEvent.eventName,
           let envelope = try? JSONDecoder().decode(LiveSegmentEvent.self, from: eventData) {
            changed = store.append(envelope.segment, for: canonicalFolderPath)
        } else if kind.event == LiveSpeakerUpdateEvent.eventName,
                  let envelope = try? JSONDecoder().decode(LiveSpeakerUpdateEvent.self, from: eventData) {
            changed = store.updateSpeaker(envelope.speaker, for: canonicalFolderPath)
        } else if kind.event == LiveSegmentSpeakerReassignmentEvent.eventName,
                  let envelope = try? JSONDecoder().decode(LiveSegmentSpeakerReassignmentEvent.self, from: eventData) {
            changed = store.reassignSegmentSpeakers(envelope.assignments, for: canonicalFolderPath)
        }

        guard changed else { return }
        if pending.markDirty(canonicalFolderPath) {
            Task { @MainActor [weak self] in
                self?.flushPendingPublishes()
            }
        }
    }

    private func flushPendingPublishes() {
        let dirty = pending.drain()
        guard !dirty.isEmpty else { return }
        for path in dirty {
            let next = store.allSegments(for: path)
            let nextSpeakers = store.speakers(for: path)
            if next.isEmpty {
                snapshots.removeValue(forKey: path)
            } else {
                snapshots[path] = next
            }
            if nextSpeakers.isEmpty {
                speakersByFolder.removeValue(forKey: path)
            } else {
                speakersByFolder[path] = nextSpeakers
            }
        }
        revision &+= 1
    }

    func clear(folder: URL) {
        let path = Self.canonicalPath(folder)
        store.clear(folderPath: path)
        pending.remove(path)
        snapshots.removeValue(forKey: path)
        speakersByFolder.removeValue(forKey: path)
        revision &+= 1
    }

    func clearAll() {
        store.clearAll()
        pending.removeAll()
        snapshots.removeAll()
        speakersByFolder.removeAll()
        revision &+= 1
    }

    #if DEBUG
    func seedForScreenshot(folder: URL, segments: [LiveTranscriptSegment], speakers: [LiveSpeakerInfo] = []) {
        let path = Self.canonicalPath(folder)
        store.clear(folderPath: path)
        for speaker in speakers {
            store.updateSpeaker(speaker, for: path)
        }
        for segment in segments {
            store.append(segment, for: path)
        }
        snapshots[path] = store.allSegments(for: path)
        speakersByFolder[path] = store.speakers(for: path)
        revision &+= 1
    }
    #endif
}
